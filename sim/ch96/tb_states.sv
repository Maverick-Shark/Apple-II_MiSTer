module tb_states;
    reg clk=0, reset=1, allow_save_state=1, cpu_type=0;
    always #5 clk=~clk;
    initial #45000000 $fatal(1,"timeout");

    reg [10:0] filtered_ps2_key=0;
    wire [10:0] core_ps2_key;
    wire save_request,load_request;
    savestate_hotkeys hotkeys(.*);

    reg [1:0] osd_slot=0;
    reg osd_save=0,osd_restore=0;
    wire [1:0] ss_slot,error_code;
    wire ss_save_req,ss_load_req,info_req,busy,done,error;
    wire [7:0] info;
    wire [15:0] status_menumask;
    savestate_ui ui(.allow_ss(allow_save_state && !busy),.ss_busy(busy),.ss_done(done),
        .ss_error(error),.ss_error_code(error_code),.hk_save(save_request),.hk_load(load_request),.*);

    wire stall,machine_ce,locked_cpu_type,ss_wren;
    wire [9:0] ss_addr;
    wire [63:0] ss_wdata;
    reg [63:0] registers[0:10];
    wire [63:0] ss_rdata=registers[ss_addr];
    wire ram_bank,ram_rd,ram_wr,slot_rd,slot_wr,slot_ready;
    wire [15:0] ram_addr;
    wire [7:0] ram_wdata;
    reg [7:0] ram_rdata;
    reg [7:0] ram[0:131071];
    wire [14:0] slot_addr;
    wire [63:0] slot_wdata,slot_rdata;
    savestate_manager #(.COMMIT_LAST(1)) manager(.request_save(ss_save_req),
        .request_load(ss_load_req),.cpu_frozen(stall),.*);
    integer restored=0;
    always @(posedge clk) begin
        ram_rdata <= ram[{ram_bank,ram_addr}];
        if (ram_wr) begin
            if (machine_ce) $fatal(1,"CPU running while loading");
            ram[{ram_bank,ram_addr}] <= ram_wdata;
            restored<=restored+1;
        end
        if (ss_wren) registers[ss_addr]<=ss_wdata;
    end

    wire ddram_clk,ddram_rd,ddram_we;
    wire [28:0] ddram_addr;
    wire [63:0] ddram_din;
    wire [7:0] ddram_be,ddram_burstcnt;
    reg [63:0] ddram_dout;
    reg ddram_dout_ready=0;
    integer cycle=0,delay=0,writes=0,reads=0,expected=0;
    wire ddram_busy=(cycle%13<3) || ddram_dout_ready;
    savestate_ddr #(.BASE_ADDR(29'h03000000)) bridge(.slot_sel(ss_slot),.*);

    // Allocate just the used 16,416 words at each physical 2 MiB stride.
    reg [63:0] memory[0:65663];
    wire [14:0] offset=ddram_addr[14:0];
    wire [1:0] bank=ddram_addr[19:18];
    wire [16:0] index=bank*16416+offset;
    reg held=0;
    wire [94:0] command={ddram_rd,ddram_we,ddram_addr,ddram_din};
    reg [94:0] previous;
    always @(posedge clk) begin
        cycle<=cycle+1;
        if (!reset && held && command!==previous) $fatal(1,"DDR command changed during stall");
        previous<=command;
        held<=!reset && ddram_busy && (ddram_rd || ddram_we);
        ddram_dout_ready<=0;
        if (delay>0) begin
            delay<=delay-1;
            if (delay==1) ddram_dout_ready<=1;
        end
        if ((ddram_rd || ddram_we) && !ddram_busy) begin
            if (ddram_addr !== 29'h03000000 + (expected<<18) + offset ||
                offset>=16416 || ddram_be!==255 || ddram_burstcnt!==1 || ddram_rd==ddram_we)
                $fatal(1,"DDR range/format failure at %x",ddram_addr);
            if (ddram_we) begin
                if (offset==0 && writes==0 && ddram_din!==0) $fatal(1,"missing invalidation");
                if (offset==0 && writes>0 && (writes!=16427 || ddram_din[63:32]!=32830))
                    $fatal(1,"premature publication or wrong byte length");
                memory[index]<=ddram_din;
                writes<=writes+1;
            end else begin
                if (delay) $fatal(1,"two reads outstanding");
                reads<=reads+1;
                ddram_dout<=memory[index];
                delay<=2+cycle%5;
            end
        end
    end

    function automatic [7:0] pattern(input integer i,input integer n);
        pattern=(i*17)^(i>>8)^(i>>16)^(n*57);
    endfunction
    task step;
        @(negedge clk);
    endtask
    task start(input integer n,input load);
        begin
            expected=n;
            writes=0;reads=0;restored=0;
            osd_slot=n;
            if (n[0]) begin
                filtered_ps2_key={~filtered_ps2_key[10],2'b10,load?8'h03:8'h0b};
                step();
                filtered_ps2_key={~filtered_ps2_key[10],2'b00,load?8'h03:8'h0b};
            end else begin
                osd_save=!load;
                osd_restore=load;
            end
            step(); osd_save=0;osd_restore=0;
            // Move the menu while the registered request is reaching the manager.
            osd_slot=(n+1)%4;
            step();
        end
    endtask
    task finish(input integer msg);
        begin
            while(!done) step();
            step();
            if (!info_req || info!==msg || busy) $fatal(1,"OSD feedback %d expected %d",info,msg);
            step();
        end
    endtask
    integer n,i;
    initial begin
        repeat(5) step(); reset=0; step();
        for(n=0;n<4;n=n+1) begin
            cpu_type=n[0];
            for(i=0;i<131072;i=i+1) ram[i]=pattern(i,n);
            for(i=0;i<11;i=i+1) registers[i]=64'hfaceabcd_00000000+n*16+i;
            start(n,0);finish(5+2*n);
            if(writes!=16428 || reads || restored) $fatal(1,"save word count");
            for(i=27;i<32;i=i+1) if(memory[n*16416+i]!==0) $fatal(1,"reserved byte leak");
        end
        $display("PASS four save slots, F6 and OSD, DDR stalls, fixed stride and final header");
        for(n=3;n>=0;n=n-1) begin
            cpu_type=n[0];
            for(i=0;i<131072;i=i+1) ram[i]=0;
            for(i=0;i<11;i=i+1) registers[i]=0;
            if (n==3) memory[n*16416][63:32]=32832; // Original MiSTer v1 header
            start(n,1);finish(6+2*n);
            if(writes || reads!=16397 || restored!=131072) $fatal(1,"restore count");
            for(i=0;i<131072;i=i+1) if(ram[i]!==pattern(i,n)) $fatal(1,"RAM mismatch %d",i);
            for(i=0;i<11;i=i+1) if(registers[i]!==64'hfaceabcd_00000000+n*16+i) $fatal(1,"register mismatch");
        end
        $display("PASS F5 and OSD restore, both CPUs, all RAM bytes, registers and legacy format");
        allow_save_state=0;start(0,0);finish(13);
        if(writes || reads) $fatal(1,"access with Saturn enabled");
        allow_save_state=1;cpu_type=1;start(0,1);finish(15);
        if(restored) $fatal(1,"wrong CPU accepted");
        cpu_type=0;memory[0][63:32]=32'd1;start(0,1);finish(14);
        if(restored) $fatal(1,"bad size accepted");
        start(0,0);while(writes<40) step();
        reset=1;repeat(5)step();reset=0;step();
        start(0,1);finish(14);
        if(restored) $fatal(1,"partial state accepted");
        $display("PASS Saturn exclusion, incompatible CPU, bad size and interrupted save");
        $finish;
    end
endmodule
