#include "Vboot.h"
#include <iostream>
#include <cstring>
#include <string>
#include <stdexcept>
using namespace std;

static void run(Vboot &b, int count) {
    while (count--) {
        b.clk=0; b.eval();
        b.clk=1; b.eval();
        if (!b.idle) throw runtime_error("unexpected PSRAM/DDR access");
    }
}
static void word(Vboot &b, int v) {
    b.word=v;
    b.strobe=1; run(b,4);
    b.strobe=0; run(b,16); // hps_io increments sd_buff_addr three sys ticks later
}

static void boot(bool cmos) {
    Vboot b;
    b.reset=1;
    run(b,64);
    b.uio=1;
    word(b,0x1e);
    word(b,cmos ? 0 : 32|16); // 65C02 RGB, 6502 composite
    for(int i=1;i<8;i++) word(b,0);
    b.uio=0;
    run(b,64);
    if(!b.power || b.cpu!=cmos) throw runtime_error("reset or CPU select");
    b.reset=0;
    run(b,22000000);
    if(b.power) throw runtime_error("power-on timeout");
    int lines=0, frames=0, active=0, bright=0, dark=0;
    for(int i=0;i<3000000;i++) {
        bool hs=b.hs,vs=b.vs;
        run(b,1);
        lines+=!hs && b.hs;
        frames+=!vs && b.vs;
        if(b.de && b.pixel) {
            active++;
            // The composite decoder can put near-black pixels above
            // zero. Check both ends of the range in the active picture.
            if(b.green>=160) bright++;
            if(b.green<=32) dark++;
        }
    }
    string text;
    for(int i=0;i<40;i++) {
        b.inspect=0x400+i;
        b.eval();
        int c=b.screen&127;
        text+=char(c<32 ? c+64 : c);
    }
    cout<<(cmos ? "65C02" : "6502")<<" ["<<text<<"] address "<<hex<<b.addr<<dec
        <<" lines "<<lines<<" frames "<<frames<<" active "<<active<<" bright "<<bright<<" dark "<<dark<<endl;
    if(b.reads || b.writes || text.find("Apple //e")==string::npos || lines<700 || frames<3 || active<200000 ||
       bright<100 || dark<100) throw runtime_error("ROM or video check failed");
    b.final();
}

static void end_command(Vboot &b) {
    b.uio=0;
    run(b,16);
}

static void mount(Vboot &b, int channel, int size, bool ro=false) {
    b.uio=1;
    word(b,0x1d);
    word(b,size&65535);
    word(b,size>>16);
    word(b,0);
    word(b,0);
    end_command(b);
    b.uio=1;
    word(b,0x1c);
    word(b,(1<<channel) | (ro ? 128 : 0));
    end_command(b);
}

// The first stage at $0801 writes CH96 into the top left of text
// page 1 and loops at $0815.
static void program(unsigned char *page) {
    page[0]=1;
    for(int i=0;i<4;i++) {
        const unsigned char code[]={0xa9,(unsigned char)("CH96"[i]|128),0x8d,(unsigned char)i,4};
        memcpy(page+1+5*i,code,5);
    }
    page[21]=0x4c; page[22]=21; page[23]=8;
}

// A single-track 16-sector disk with a bootable sector zero.
static void boot_track(unsigned char *disk) {
    unsigned char page[256]={};
    program(page);
    static const unsigned char gcr[]={
        0x96,0x97,0x9a,0x9b,0x9d,0x9e,0x9f,0xa6,0xa7,0xab,0xac,0xad,0xae,0xaf,0xb2,0xb3,
        0xb4,0xb5,0xb6,0xb7,0xb9,0xba,0xbb,0xbc,0xbd,0xbe,0xbf,0xcb,0xcd,0xce,0xcf,0xd3,
        0xd6,0xd7,0xd9,0xda,0xdb,0xdc,0xdd,0xde,0xdf,0xe5,0xe6,0xe7,0xe9,0xea,0xeb,0xec,
        0xed,0xee,0xef,0xf2,0xf3,0xf4,0xf5,0xf6,0xf7,0xf9,0xfa,0xfb,0xfc,0xfd,0xfe,0xff
    };
    int bits=0;
    auto put=[&](int byte, int width=8) {
        while(width--) {
            if(bits>=6656*8) throw runtime_error("track overflow");
            disk[1536+(bits>>3)]|=((byte>>width)&1)<<(7-(bits&7));
            bits++;
        }
    };
    for(int sector=0;sector<16;sector++) {
        for(int i=0;i<18;i++) put(0x3fc,10); // ten-bit sync
        put(0xd5); put(0xaa); put(0x96);
        for(int v:{254,0,sector,254^sector}) {
            put((v>>1)|0xaa);
            put(v|0xaa);
        }
        put(0xde); put(0xaa); put(0xeb);
        for(int i=0;i<6;i++) put(0x3fc,10);
        put(0xd5); put(0xaa); put(0xad);
        // Apple 6-and-2 encoding, differential checksum at the end.
        unsigned char values[343]={};
        if(!sector) for(int i=0;i<256;i++) {
            int pair=((page[i]&1)<<1)|((page[i]&2)>>1);
            values[i%86] |= pair<<(2*(i/86));
            values[86+i]=page[i]>>2;
        }
        int last=0;
        for(int v:values) { put(gcr[v^last]); last=v; }
        put(0xde); put(0xaa); put(0xeb);
    }
    disk[260]=bits&255;
    disk[261]=bits>>8;
}

static void sector(Vboot &b, int channel, int expected, const unsigned char *data) {
    b.uio=1;
    word(b,0x16);
    int status=b.reply;
    word(b,0);
    word(b,0);
    int lba=b.reply;
    word(b,0);
    lba |= b.reply<<16;
    end_command(b);
    if(status!=(0x8081 | (channel<<2)) || lba!=expected)
        throw runtime_error("unexpected SD request "+to_string(status)+" at "+to_string(lba));
    b.uio=1;
    word(b,0x17 | (channel<<8));
    for(int j=0;j<512;j++) word(b,data[j]);
    end_command(b);
}

static void load_track(Vboot &b, int channel, int seed) {
    // One 13-block WOZ2 track. Nonzero first/last bytes catch shifted
    // transfers and verify that the two BRAMs are independent.
    unsigned char disk[8192]={};
    memcpy(disk,"WOZ2\xff\x0a\x0d\x0a",8);
    memcpy(disk+12,"INFO",4);
    disk[16]=60; disk[20]=2; disk[21]=1; disk[57]=1; disk[59]=32; disk[64]=13;
    memcpy(disk+80,"TMAP",4);
    disk[84]=160;
    memcpy(disk+248,"TRKS",4);
    disk[253]=31;
    disk[256]=3; disk[258]=13; disk[261]=208;
    if(!seed) boot_track(disk);
    else for(int i=1536;i<8192;i++) disk[i]=(i*19+seed)&255;
    mount(b,channel,sizeof disk,channel==2);
    int next=0;
    for(int i=0;i<10000 && next<16;i++) {
        run(b,64);
        if(!b.requests) continue;
        sector(b,channel,next,disk+512*next);
        next++;
    }
    run(b,256);
    if(next!=16) throw runtime_error("WOZ timeout on channel "+to_string(channel)+" at sector "+to_string(next));
    for(int i=0;i<6656;i++) {
        b.inspect=i; b.eval();
        if((channel ? b.track2 : b.track1)!=disk[1536+i])
            throw runtime_error("track mismatch at "+to_string(i)+" got "+to_string(channel ? b.track2 : b.track1)+" expected "+to_string(disk[1536+i]));
    }
}

static void configuration(Vboot &b) {
    b.uio=1;
    word(b,0x14);
    string conf;
    int fields=1;
    for(int i=0;i<10000;i++) {
        word(b,0);
        if(!b.reply) break;
        fields+=b.reply==';';
        conf+=char(b.reply);
    }
    end_command(b);
    size_t v=conf.find(";V,v");
    if(conf.find("Apple-II;SS18000000:200000,UART")!=0 ||
       conf.find(";S0,NIBDSKDO PO WOZ,")==string::npos ||
       conf.find(";S2,NIBDSKDO PO WOZ,")==string::npos ||
       conf.find(";S1,HDV;")==string::npos ||
       fields<=50 || v==string::npos || stoi(conf.substr(v+4,4))<2607)
        throw runtime_error("invalid Main disk/save-state configuration");
    cout<<"PASS HPS reports Apple-II, "<<fields<<" fields, build "<<conf.substr(v+4,6)
        <<" and DDR byte base 0x18000000"<<endl;
}

static void disks() {
    Vboot b;
    b.reset=1;
    run(b,64);
    b.reset=0;
    run(b,64);
    configuration(b);
    load_track(b,0,9);
    load_track(b,2,43);
    cout<<"PASS both WOZ drives over HPS, all 6656 bytes per track"<<endl;
    load_track(b,0,31);
    if(b.mounted!=3 || b.wp!=2 || b.track2!=((b.inspect*19+43)&255)) throw runtime_error("drive isolation");
    mount(b,2,0);
    if(b.mounted!=1) throw runtime_error("eject failed");
    b.reset=1; run(b,64); b.reset=0; run(b,64);
    if(b.mounted!=1 || b.requests!=1) throw runtime_error("incorrect drive after reset");
    cout<<"PASS disk replacement, read-only isolation, eject and cold reset"<<endl;
    b.final();
}

static void key(Vboot &b, int scan) {
    b.uio=1;
    word(b,5);
    word(b,scan);
    end_command(b);
    run(b,64);
    if(!b.busy) throw runtime_error("save-state hotkey ignored");
    b.uio=1;
    word(b,5);
    word(b,0xf0);
    word(b,scan);
    end_command(b);
    for(int i=0;b.busy && i<3000;i++) run(b,1024);
    if(b.busy) throw runtime_error("save-state timeout");
}

static void restore(Vboot &b) {
    if(b.reads || b.writes) throw runtime_error("DDR used during disk boot");
    key(b,0x0b); // F6
    if(b.writes!=16428 || b.size!=32830 || b.saved_text!=0xb6b9c8c3)
        throw runtime_error("wrong saved page or header");
    b.mark=1;
    key(b,0x03); // F5
    run(b,1024);
    string text;
    for(int i=0;i<4;i++) {
        b.inspect=0x400+i; b.eval();
        text+=char(b.screen&127);
    }
    if(!b.reads || text!="LOAD" || b.addr<0x815 || b.addr>0x817)
        throw runtime_error("CPU or RAM failed to restore");
    cout<<"PASS F6 captured CH96, F5 restored LOAD and resumed the sector program"<<endl;
}

static void media_boot(bool hd) {
    Vboot b;
    b.reset=1;
    run(b,64);
    b.reset=0;
    run(b,64);
    if(hd) {
        mount(b,1,32*1024*1024);
        for(int i=0;i<30000 && !b.requests;i++) run(b,1024);
        if(b.requests!=2) throw runtime_error("missing slot 7 hard disk read");
        unsigned char block[512]={};
        program(block);
        for(int i=24;i<512;i++) block[i]=i*23+1;
        sector(b,1,0,block);
        for(int i=0;i<1500;i++) {
            run(b,1000);
            if(b.requests) throw runtime_error("repeated hard-disk request");
        }
        for(int i=0;i<512;i++) {
            b.inspect=0x800+i;
            b.eval();
            if(b.screen!=block[i]) throw runtime_error("HDV block mismatch at "+to_string(i));
        }
    } else load_track(b,0,0);
    for(int i=0;i<160;i++) {
        run(b,1000000);
        string text;
        for(int j=0;j<4;j++) {
            b.inspect=0x400+j;
            b.eval();
            text+=char(b.screen&127);
        }
        if(text=="CH96" && b.addr>=0x815 && b.addr<=0x817) {
            cout<<"PASS "<<(hd ? "HDV" : "WOZ2")<<" booted a synthetic sector and printed "<<text<<endl;
            restore(b);
            b.final();
            return;
        }
    }
    throw runtime_error("media boot timeout");
}

int main(int argc, char **argv) {
    if(argc==2 && string(argv[1])=="floppy") { media_boot(false); return 0; }
    if(argc==2 && string(argv[1])=="hdv") { media_boot(true); return 0; }
    if(argc==2 && string(argv[1])=="disk") { disks(); return 0; }
    boot(true);
    boot(false);
    cout<<"PASS both CPU modes, ROM cold boot, active video and idle external RAM\n";
}
