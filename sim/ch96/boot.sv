// One simulation tick represents one 57.273 MHz video cycle.
module pll(input refclk, rst, output outclk_0, outclk_1);
    reg [1:0] div=0;
    always @(posedge refclk) div <= rst ? 0 : div+1'b1;
    assign outclk_0=refclk;
    assign outclk_1=div[1];
endmodule

// Synchronous, same-port write-through model of the VHDL memory.
module dpram #(parameter AW=8, DW=8) (
    input [AW-1:0] address_a, address_b,
    input clock_a, clock_b, enable_a, enable_b, wren_a, wren_b,
    input [DW-1:0] data_a,data_b,
    output reg [DW-1:0] q_a,q_b
);
    reg [DW-1:0] mem[0:(1<<AW)-1];
    always @(posedge clock_a) if(enable_a) begin
        if(wren_a) mem[address_a]<=data_a;
        q_a<=wren_a ? data_a : mem[address_a];
    end
    always @(posedge clock_b) if(enable_b) begin
        if(wren_b) mem[address_b]<=data_b;
        q_b<=wren_b ? data_b : mem[address_b];
    end
endmodule

module boot (
    input clk, reset, uio, strobe, mark,
    input [15:0] word, inspect,
    output [7:0] screen,
    output [15:0] addr,
    output power, pixel, hs, vs, de, cpu, idle,
    output [7:0] green, track1, track2,
    output [1:0] mounted, wp,
    output [2:0] requests,
    output [15:0] reply,
    output busy,
    output [31:0] writes, reads, saved_text, size
);
    wire [45:0] hb;
    assign hb[35:33]={1'b0,uio,strobe};
    assign hb[31:16]=word;
    // The full-core test uses slot 1. Icarus covers all four slots
    // and variable response latencies in tb_states.sv.
    wire memclk, we, rd;
    wire [63:0] din;
    wire [28:0] daddr;
    wire [7:0] be,burst;
    reg [63:0] mem[0:16415];
    reg [63:0] q;
    reg valid;
    localparam TEXT = 32 + (16'h0400 >> 3);
    assign size = mem[0][63:32];
    assign saved_text = mem[TEXT][31:0];
    always @(posedge memclk) begin
        valid <= rd;
        if(rd || we) begin
            if(daddr < 29'h3000000 || daddr >= 29'h3000000 + 16416 ||
               be!=255 || burst!=1 || (rd && we)) $fatal(1,"invalid DDR request");
            if(we) begin
                writes <= writes+1;
                mem[daddr[14:0]] <= din;
            end
            if(rd) begin
                reads <= reads+1;
                q <= mem[daddr[14:0]];
                // Mark the saved text page to prove F5 writes it into BRAM.
                if(mark && daddr[14:0]==TEXT) q[31:0] <= 32'hc4c1cfcc;
            end
        end
    end
    emu dut(.CLK_50M(clk),.RESET(reset),.HPS_BUS(hb),
            .DDRAM_BUSY(1'b0),.DDRAM_DOUT_READY(valid),.DDRAM_DOUT(q),
            .DDRAM_CLK(memclk),.DDRAM_RD(rd),.DDRAM_WE(we),.DDRAM_ADDR(daddr),
            .DDRAM_BE(be),.DDRAM_DIN(din),.DDRAM_BURSTCNT(burst),
            .CE_PIXEL(pixel),.VGA_HS(hs),.VGA_VS(vs),.VGA_DE(de),.VGA_G(green));
    assign screen=dut.main_ram.mem[inspect];
    assign addr=dut.apple2_top.ADDR;
    assign power=dut.apple2_top.power_on_reset;
    assign reply=hb[15:0];
    assign requests=dut.sd_rd;
    assign mounted={dut.apple2_top.disk.drive_g[1].mounted, dut.apple2_top.disk.drive_g[0].mounted};
    assign wp={dut.apple2_top.disk.drive_g[1].wp, dut.apple2_top.disk.drive_g[0].wp};
    assign track1=dut.apple2_top.disk.drive_g[0].ctrl.track_ram_side0.mem[inspect[14:0]];
    assign track2=dut.apple2_top.disk.drive_g[1].ctrl.track_ram_side0.mem[inspect[14:0]];
    assign cpu=dut.active_cpu;
    assign busy=dut.ss_busy;
    assign idle=dut.PSRAM_CE_N && dut.PSRAM2_CE_N && !dut.PSRAM_SIO_OE &&
                !dut.PSRAM2_SIO_OE && !dut.PSRAM_SCLK && !dut.PSRAM2_SCLK &&
                (busy || (!we && !rd));
endmodule
