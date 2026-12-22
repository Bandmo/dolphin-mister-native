`timescale 1ns/1ps
// Power-on check: memory holds rubbish, and the core must touch nothing but its control block.
module boot_tb;
reg clk = 0, reset = 1;
always #5 clk = ~clk;
wire [28:0] a; wire [7:0] bl; wire rd, we; wire [63:0] din; wire [7:0] be; wire fb_en;
reg [63:0] dout = 0; reg dr = 0;
cmdproc dut(.clk(clk), .reset(reset), .ddr_addr(a), .ddr_burst(bl), .ddr_rd(rd), .ddr_we(we), .ddr_din(din),
            .ddr_be(be), .ddr_busy(1'b0), .ddr_dout(dout), .ddr_dout_ready(dr),
            .fb_en(fb_en), .fb_base(), .fb_width(), .fb_height(), .fb_stride());
reg [63:0] c [0:15];
integer n = 0, ra = 0, wn = 0, wa = 0, strayr = 0, strayw = 0, beats = 0, shown = 0, seed = 1, i;
integer o;
always @(posedge clk) if (!reset) begin
	dr <= 0;
	if (fb_en) shown = 1;
	if (n > 0) begin dout <= (ra >= 0 && ra < 16) ? c[ra] : {$urandom(seed), $urandom(seed)}; dr <= 1; ra = ra + 1; n = n - 1; end
	if (rd) begin o = a - 29'h06000000; if (o < 0 || o > 15) strayr = strayr + 1; ra = o; n = bl; end
	if (we) begin
		if (wn == 0) begin wa = a - 29'h06000000; wn = bl; end
		if (wa < 0 || wa > 15) strayw = strayw + 1;
		else begin c[wa] = din; if (wa == 4) beats = beats + 1; end
		wa = wa + 1; wn = wn - 1;
	end
end
initial begin
	if ($value$plusargs("s=%d", seed)) ;
	for (i = 0; i < 16; i = i + 1) c[i] = {$urandom(seed), $urandom(seed)};
	repeat (20) @(posedge clk); reset = 0;
	repeat (20000) @(posedge clk);
	$display("heartbeats %0d, stray reads %0d, stray writes %0d, picture on %0d", beats, strayr, strayw, shown);
	$finish;
end
endmodule
