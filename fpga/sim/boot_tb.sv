`timescale 1ns/1ps
// Start-up check: the core must touch nothing but its control block until it gets a new command.
// Memory holds rubbish (as after power-on), or with +warm=1 an earlier run's finished draw command
// whose list has been overwritten since (as when the core is loaded a second time).
module boot_tb;
reg clk = 0, reset = 1;
always #5 clk = ~clk;
wire [28:0] a; wire [7:0] bl; wire rd, we; wire [63:0] din; wire [7:0] be; wire fb_en;
reg [63:0] dout = 0; reg dr = 0;
cmdproc dut(.clk(clk), .reset(reset), .ddr_addr(a), .ddr_burst(bl), .ddr_rd(rd), .ddr_we(we), .ddr_din(din),
            .ddr_be(be), .ddr_busy(1'b0), .ddr_dout(dout), .ddr_dout_ready(dr),
            .fb_en(fb_en), .fb_base(), .fb_width(), .fb_height(), .fb_stride());
reg [63:0] c [0:15];
integer n = 0, ra = 0, wn = 0, wa = 0, strayr = 0, strayw = 0, beats = 0, shown = 0, seed = 1, i, warm = 0, high = 0;
integer o;
always @(posedge clk) if (!reset) begin
	dr <= 0;
	if (fb_en) shown = 1;
	if (n > 0) begin dout <= (ra >= 0 && ra < 16) ? c[ra] : {$urandom(seed), $urandom(seed)}; dr <= 1; ra = ra + 1; n = n - 1; end
	if ((rd || we) && a >= 29'h08000000) high = high + 1;   // beyond the board's 1 GB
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
	if ($value$plusargs("warm=%d", warm) && warm != 0) begin
		c[0] = {32'h47434457, 32'd5000}; c[4] = {32'd77, 32'd5000};
		c[1] = 64'h5_22001000; c[5] = {32'd300, 32'h22300000}; c[6] = {8'd15, 8'd20, 16'd2560, 32'h22200000};
		c[7] = 64'h00FFFFFF_00000000; c[9] = 64'h3_30100000; c[10] = 0;
	end
	repeat (20) @(posedge clk); reset = 0;
	repeat (20000) @(posedge clk);
	$display("heartbeats %0d, stray reads %0d, stray writes %0d, picture on %0d, beyond 1 GB %0d", beats, strayr, strayw, shown, high);
	$finish;
end
endmodule
