`timescale 1ns/1ps
// Runs cmdproc on a memory image from gctri (SIMDUMP build) and writes the picture and depth back out.
module tb;
reg clk = 0, reset = 1;
always #5 clk = ~clk;
wire [28:0] a; wire [7:0] bl; wire rd, we; wire [63:0] din; wire [7:0] be;
reg busy = 0; reg [63:0] dout = 0; reg dr = 0;
cmdproc dut(.clk(clk), .reset(reset), .ddr_addr(a), .ddr_burst(bl), .ddr_rd(rd), .ddr_we(we), .ddr_din(din),
            .ddr_be(be), .ddr_busy(busy), .ddr_dout(dout), .ddr_dout_ready(dr),
            .fb_en(), .fb_base(), .fb_width(), .fb_height(), .fb_stride());
reg [63:0] mem [0:1048575];
integer qa [0:255], ql [0:255];
integer qh = 0, qt = 0, cur_a = 0, cur_n = 0, lat = 0, wcnt = 0, waddr = 0;
integer cyc = 0, busyrate = 8;
always @(posedge clk) begin
	cyc = cyc + 1;
	dr <= 0;
	if (rd && !busy) begin qa[qt % 256] = a - 29'h06000000; ql[qt % 256] = bl; qt = qt + 1; end
	if (we && !busy) begin
		if (wcnt == 0) begin waddr = a - 29'h06000000; wcnt = bl; end
		if (waddr >= 0 && waddr < 1048576) mem[waddr] = din;
		waddr = waddr + 1; wcnt = wcnt - 1;
	end
	if (cur_n == 0 && qh != qt) begin cur_a = qa[qh % 256]; cur_n = ql[qh % 256]; qh = qh + 1; lat = 6 + ($urandom % 6); end
	else if (cur_n > 0) begin
		if (lat > 0) lat = lat - 1;
		else if (($urandom % 16) != 0) begin
			dout <= (cur_a >= 0 && cur_a < 1048576) ? mem[cur_a] : 64'd0; dr <= 1; cur_a = cur_a + 1; cur_n = cur_n - 1;
		end
	end
	busy <= ($urandom % busyrate) == 0;
end
integer f, r, seq = 1, start, limit = 40000000;
initial if ($value$plusargs("limit=%d", limit)) ;
reg [63:0] c5, c6, c7, c9, c1;
initial begin
	$readmemh("sim_mem.hex", mem);
	repeat (20) @(posedge clk);
	mem[0] = 0; mem[4] = 0;
	reset = 0;
	while (mem[4][63:32] == 0) @(posedge clk);   // the first poll only looks
	f = $fopen("sim_cmds.txt", "r");
	while (!$feof(f)) begin
		r = $fscanf(f, "%h %h %h %h %h\n", c5, c6, c7, c9, c1);
		if (r == 5) begin
			mem[5] = c5; mem[6] = c6; mem[7] = c7; mem[9] = c9; mem[1] = c1; mem[10] = 0; mem[0] = {32'h47434457, seq[31:0]};
			start = cyc;
			while (mem[4][31:0] != seq) begin
				@(posedge clk);
				if ((cyc - start) % 500000 == 0) $display("  ... %0d clocks: st %0d tile %0d,%0d k %0d of %0d py %0d", cyc - start, dut.st, dut.tx, dut.ty, dut.k, dut.ntl, dut.py);
				if (cyc - start > limit) begin
					$display("TIMEOUT part %0d: st %0d px %0d py %0d gx0 %0d gx1 %0d gy1 %0d k %0d ntl %0d tx %0d ty %0d",
					         seq, dut.st, dut.px, dut.py, dut.gx0, dut.gx1, dut.gy1, dut.k, dut.ntl, dut.tx, dut.ty);
					$display("  bend %0d issuing %0d sc_done %0d fq_n %0d run %0d stall %0d rf_st %0d cand_cur %0d cand_next %0d sc_go %0d",
					         dut.bend, dut.issuing, dut.sc_done, dut.fq_n, dut.run, dut.stall, dut.rf_st, dut.cand_cur, dut.cand_next, dut.sc_go);
					$display("  vt3 %0d tex_on %0d hit %0d tmode %0d v1 %0d v4 %0d", dut.vt3, dut.tex_on, dut.hit, dut.tmode, dut.v1, dut.v4);
					$finish;
				end
			end
			$display("part %0d done in %0d clocks (core counted %0d)", seq, cyc - start, mem[8][31:0]);
			seq = seq + 1;
		end
	end
	$writememh("sim_pic.hex", mem, 'h20000, 'h20000 + 153600 - 1);
	$writememh("sim_zb.hex", mem, 'h80000, 'h80000 + 153600 - 1);
	$finish;
end
endmodule
