// GCDraw: talks to Dolphin on the ARM through a control block in shared DDR, and draws triangles.
//
// Control block at byte address 0x30000000, 64-bit words:
//   word 0 (ARM)  [31:0] command number; a new number starts a command
//   word 1 (ARM)  [31:0] picture address (bytes), [32] show picture, [33] fill, [34] draw list
//   word 2 (ARM)  fill rectangle: x0 [11:0], y0 [27:16], x1 [43:32], y1 [59:48] (x even, end exclusive)
//   word 3 (ARM)  [31:0] fill colour, as stored in memory
//   word 4 (FPGA) [31:0] last command done, [63:32] heartbeat (counts every poll)
//   word 5 (ARM)  draw list: [31:0] triangle list address (bytes), [47:32] triangle count (1..512)
//   word 6 (ARM)  draw target: [31:0] address (bytes), [47:32] stride (bytes), [55:48] tiles across, [63:56] tiles down
//   word 7 (ARM)  [31:0] clear colour, [55:32] clear depth
//   word 8 (FPGA) last command: [31:0] clock cycles at 100 MHz, [63:32] pixels written
//
// Triangle record, 16 words (128 bytes). Edge i is A*x + B*y + C with x, y whole pixels;
// a pixel is drawn when all three are >= 0. Values are given at pixel (bx0, by0) and stepped per pixel.
//   w0 {B0,A0} w1 C0  w2 {B1,A1} w3 C1  w4 {B2,A2} w5 C2   (A, B 32-bit signed; C 64-bit signed)
//   w6 bbox x0 [11:0] y0 [23:12] x1 [35:24] y1 [47:36] (inclusive), [48] depth test, [51:49] depth
//      compare (GX order: never, <, ==, <=, >, !=, >=, always), [52] depth write, [53] colour write
//   w7 z, w8 dz/dx, w9 dz/dy            (signed, 24 fraction bits; depth is 24 bits)
//   w10..w13 {dc/dx, c} for R, G, B, A  (signed 32-bit, 16 fraction bits)
//   w14 {dG/dy, dR/dy}  w15 {dA/dy, dB/dy}
// The picture is drawn in 32x32 tiles kept on the chip, then written out. Pixels are R,G,B,A bytes.

module cmdproc
(
	input             clk,
	input             reset,

	output reg [28:0] ddr_addr,
	output reg  [7:0] ddr_burst,
	output reg        ddr_rd,
	output reg        ddr_we,
	output reg [63:0] ddr_din,
	output      [7:0] ddr_be,
	input             ddr_busy,
	input      [63:0] ddr_dout,
	input             ddr_dout_ready,

	output reg        fb_en,
	output reg [31:0] fb_base
);

assign ddr_be = 8'hFF;

localparam [28:0] CTRL = 29'h06000000;   // 0x30000000 >> 3

localparam S_WAIT = 0, S_RD = 1, S_RDATA = 2, S_CHECK = 3, S_FILLSET = 4, S_FILL = 5,
           S_REPORT = 6, S_RPT2 = 7, S_RPT3 = 8, S_RPT4 = 9,
           S_LOADRD = 10, S_LOADDATA = 11, S_CLEAR = 12, S_SCANA = 13, S_SCANW = 14, S_SCANB = 15,
           S_TRILOAD = 16, S_RASTER = 17, S_DRAIN = 18, S_OUTPRE = 19, S_OUTSTART = 20, S_OUTRUN = 21,
           S_NEXTTILE = 22;

reg  [4:0] st;
reg [15:0] timer;
reg  [2:0] rcnt;
reg [63:0] w0, w1, w2, w3, w5, w6, w7;
reg [31:0] done_seq, beat, cycles, pixels;
reg [11:0] x, y;
reg [31:0] rowbase;

// ---------------------------------------------------------------- memories
reg [63:0] tri_mem [0:8191];   // 512 triangles x 16 words
reg [12:0] tri_wa, tri_ra;
reg        tri_we;
reg [63:0] tri_wd, tri_q;
always @(posedge clk) begin
	if (tri_we) tri_mem[tri_wa] <= tri_wd;
	tri_q <= tri_mem[tri_ra];
end

reg [47:0] bb_mem [0:511];     // bounding box of each triangle
reg  [8:0] bb_wa, bb_ra;
reg        bb_we;
reg [47:0] bb_q;
always @(posedge clk) begin
	if (bb_we) bb_mem[bb_wa] <= tri_wd[47:0];
	bb_q <= bb_mem[bb_ra];
end

// tile colour and depth, even and odd pixels apart so two pixels can leave per clock
reg [31:0] col_e [0:511];
reg [31:0] col_o [0:511];
reg [23:0] z_e [0:511];
reg [23:0] z_o [0:511];
reg  [8:0] c_wa, z_wa;
reg        ce_we, co_we, ze_we, zo_we;
reg [31:0] c_wd;
reg [23:0] z_wd;
wire [8:0] out_ra;
wire [8:0] z_ra;
reg [31:0] ce_q, co_q;
reg [23:0] ze_q, zo_q;
always @(posedge clk) begin
	if (ce_we) col_e[c_wa] <= c_wd;
	if (co_we) col_o[c_wa] <= c_wd;
	if (ze_we) z_e[z_wa] <= z_wd;
	if (zo_we) z_o[z_wa] <= z_wd;
	ce_q <= col_e[out_ra];
	co_q <= col_o[out_ra];
	ze_q <= z_e[z_ra];
	zo_q <= z_o[z_ra];
end

// ---------------------------------------------------------------- draw list state
reg  [8:0] ntri, t;
reg  [3:0] lw;          // word within a triangle while loading
reg  [4:0] li;          // counter while reading a triangle from the chip memory
wire [3:0] lword = li[3:0] - 4'd1;   // word arriving now
reg  [7:0] tx, ty, ntx, nty;
reg [31:0] tilerow;     // address of the first pixel of this row of tiles
reg  [9:0] clr;
reg  [3:0] drain;

reg signed [31:0] A0, B0, A1, B1, A2, B2;
reg signed [63:0] C0, C1, C2, Z0, DZX, DZY;
reg signed [31:0] CR, CG, CB, CA, DRX, DGX, DBX, DAX, DRY, DGY, DBY, DAY;
reg [11:0] bx0, by0, gx0, gx1, gy1, px, py;
reg        zen, zwr, cwr;
reg  [2:0] zfn;

wire [11:0] sb_x0 = bb_q[11:0];
wire [11:0] sb_y0 = bb_q[23:12];
wire [11:0] sb_x1 = bb_q[35:24];
wire [11:0] sb_y1 = bb_q[47:36];
wire [11:0] tl_x0 = {tx[6:0], 5'd0};
wire [11:0] tl_y0 = {ty[6:0], 5'd0};
wire [11:0] tl_x1 = tl_x0 + 12'd31;
wire [11:0] tl_y1 = tl_y0 + 12'd31;

// ---------------------------------------------------------------- pixel pipeline
reg        v1, v2, v3, v4, v5;
reg [11:0] x1, y1, x2, y2, x3, y3, x4, y4, x5;
reg [12:0] rx1, ry1;
reg signed [63:0] ea0, eb0, ea1, eb1, ea2, eb2, zx, zy;
reg signed [63:0] crx, cgx, cbx, cax, cry, cgy, cby, cay;
reg signed [63:0] e0, e1, e2, zs, rs, gs, bs, as;
reg        in4, in5;
reg [23:0] z4, z5;
reg [31:0] c4, c5;
reg  [8:0] a4, a5;

function [7:0] clamp8(input signed [63:0] v);
	reg signed [63:0] s;
	begin
		s = v >>> 16;
		clamp8 = s < 0 ? 8'd0 : s > 255 ? 8'd255 : s[7:0];
	end
endfunction

function [23:0] clamp24(input signed [63:0] v);
	reg signed [63:0] s;
	begin
		s = v >>> 24;
		clamp24 = s < 0 ? 24'd0 : s > 64'shFFFFFF ? 24'hFFFFFF : s[23:0];
	end
endfunction

wire [23:0] zold = x5[0] ? zo_q : ze_q;
reg zpass;
always @* begin
	case (zfn)
		0: zpass = 0;
		1: zpass = z5 <  zold;
		2: zpass = z5 == zold;
		3: zpass = z5 <= zold;
		4: zpass = z5 >  zold;
		5: zpass = z5 != zold;
		6: zpass = z5 >= zold;
		default: zpass = 1;
	endcase
end
wire draw5 = v5 && in5 && (!zen || zpass);

always @(posedge clk) begin
	// stage 1: pixel position
	v1 <= (st == S_RASTER);
	x1 <= px; y1 <= py;
	rx1 <= {1'b0, px - bx0};
	ry1 <= {1'b0, py - by0};
	// stage 2: products
	v2 <= v1; x2 <= x1; y2 <= y1;
	ea0 <= A0 * $signed({1'b0, x1}); eb0 <= B0 * $signed({1'b0, y1});
	ea1 <= A1 * $signed({1'b0, x1}); eb1 <= B1 * $signed({1'b0, y1});
	ea2 <= A2 * $signed({1'b0, x1}); eb2 <= B2 * $signed({1'b0, y1});
	zx  <= DZX * $signed(rx1);       zy  <= DZY * $signed(ry1);
	crx <= DRX * $signed(rx1);       cry <= DRY * $signed(ry1);
	cgx <= DGX * $signed(rx1);       cgy <= DGY * $signed(ry1);
	cbx <= DBX * $signed(rx1);       cby <= DBY * $signed(ry1);
	cax <= DAX * $signed(rx1);       cay <= DAY * $signed(ry1);
	// stage 3: sums
	v3 <= v2; x3 <= x2; y3 <= y2;
	e0 <= ea0 + eb0 + C0;
	e1 <= ea1 + eb1 + C1;
	e2 <= ea2 + eb2 + C2;
	zs <= Z0 + zx + zy;
	rs <= CR + crx + cry;
	gs <= CG + cgx + cgy;
	bs <= CB + cbx + cby;
	as <= CA + cax + cay;
	// stage 4: inside test, clamp, read old depth
	v4 <= v3; x4 <= x3; y4 <= y3;
	in4 <= !e0[63] && !e1[63] && !e2[63];
	z4 <= clamp24(zs);
	c4 <= {clamp8(as), clamp8(bs), clamp8(gs), clamp8(rs)};
	a4 <= {y3[4:0], x3[4:1]};
	// stage 5: depth compare (old depth arrives now), write next clock
	v5 <= v4; x5 <= x4; in5 <= in4; z5 <= z4; c5 <= c4; a5 <= a4;
end
assign z_ra = a4;

// ---------------------------------------------------------------- tile output read pointer
reg  [8:0] out_idx;
reg  [4:0] orow;
reg  [3:0] obeat;
wire       oacc = (st == S_OUTRUN) && ddr_we && !ddr_busy;
wire       olast = (orow == 5'd31) && (obeat == 4'd15);
assign out_ra = (st == S_OUTPRE) ? 9'd0 : (oacc || st == S_OUTSTART) ? out_idx + 1'd1 : out_idx;

// ---------------------------------------------------------------- main state machine
always @(posedge clk) begin
	tri_we <= 0;
	bb_we <= 0;

	if (st == S_CLEAR) begin
		c_wa <= clr[8:0]; z_wa <= clr[8:0];
		c_wd <= w7[31:0]; z_wd <= w7[55:32];
		ce_we <= 1; co_we <= 1; ze_we <= 1; zo_we <= 1;
	end
	else begin
		c_wa <= a5; z_wa <= a5;
		c_wd <= c5; z_wd <= z5;
		ce_we <= draw5 && cwr && !x5[0];
		co_we <= draw5 && cwr &&  x5[0];
		ze_we <= draw5 && zen && zwr && !x5[0];
		zo_we <= draw5 && zen && zwr &&  x5[0];
	end
	if (draw5 && cwr) pixels <= pixels + 1'd1;

	if (st != S_WAIT && st != S_RD && st != S_RDATA && st != S_CHECK) cycles <= cycles + 1'd1;

	if (reset) begin
		st <= S_WAIT;
		ddr_rd <= 0;
		ddr_we <= 0;
		fb_en <= 0;
		fb_base <= 32'h30100000;
		done_seq <= 0;
		beat <= 0;
		timer <= 0;
		cycles <= 0;
		pixels <= 0;
	end
	else case (st)
		S_WAIT: begin
			timer <= timer + 1'd1;
			if (&timer) begin
				ddr_addr <= CTRL;
				ddr_burst <= 8'd8;
				ddr_rd <= 1;
				rcnt <= 0;
				st <= S_RD;
			end
		end

		S_RD: if (!ddr_busy) begin
			ddr_rd <= 0;
			st <= S_RDATA;
		end

		S_RDATA: if (ddr_dout_ready) begin
			case (rcnt)
				0: w0 <= ddr_dout;
				1: w1 <= ddr_dout;
				2: w2 <= ddr_dout;
				3: w3 <= ddr_dout;
				5: w5 <= ddr_dout;
				6: w6 <= ddr_dout;
				7: w7 <= ddr_dout;
				default: ;
			endcase
			rcnt <= rcnt + 1'd1;
			if (rcnt == 3'd7) st <= S_CHECK;
		end

		S_CHECK: begin
			fb_base <= w1[31:0];
			fb_en <= w1[32];
			beat <= beat + 1'd1;
			cycles <= 0;
			pixels <= 0;
			if (w0[31:0] != done_seq && w1[34] && w5[47:32] != 0 && w5[47:32] <= 16'd512 &&
			    w6[55:48] != 0 && w6[63:56] != 0) begin
				ntri <= w5[40:32] - 1'd1;   // index of the last triangle
				t <= 0;
				tx <= 0; ty <= 0;
				ntx <= w6[55:48]; nty <= w6[63:56];
				tilerow <= w6[31:0];
				st <= S_LOADRD;
			end
			else if (w0[31:0] != done_seq && w1[33] &&
			    w2[43:32] > w2[11:0] && w2[59:48] > w2[27:16]) begin
				x <= w2[11:0];
				y <= w2[27:16];
				rowbase <= w1[31:0] + {w2[27:16], 11'b0} + {w2[27:16], 9'b0};   // y * 2560
				st <= S_FILLSET;
			end
			else begin
				done_seq <= w0[31:0];
				st <= S_REPORT;
			end
		end

		// ---- fill (step 1)
		S_FILLSET: begin
			ddr_addr <= rowbase[31:3] + x[11:1];
			ddr_din <= {w3[31:0], w3[31:0]};
			ddr_burst <= 8'd1;
			ddr_we <= 1;
			st <= S_FILL;
		end

		S_FILL: if (!ddr_busy) begin
			ddr_we <= 0;
			if (x + 12'd2 >= w2[43:32]) begin
				x <= w2[11:0];
				if (y + 12'd1 >= w2[59:48]) begin
					done_seq <= w0[31:0];
					st <= S_REPORT;
				end
				else begin
					y <= y + 1'd1;
					rowbase <= rowbase + 32'd2560;
					st <= S_FILLSET;
				end
			end
			else begin
				x <= x + 12'd2;
				st <= S_FILLSET;
			end
		end

		// ---- draw list: copy every triangle onto the chip
		S_LOADRD: begin
			ddr_addr <= w5[31:3] + {t, 4'd0};
			ddr_burst <= 8'd16;
			ddr_rd <= 1;
			lw <= 0;
			if (ddr_rd && !ddr_busy) begin
				ddr_rd <= 0;
				st <= S_LOADDATA;
			end
		end

		S_LOADDATA: if (ddr_dout_ready) begin
			tri_wa <= {t, lw};
			tri_wd <= ddr_dout;
			tri_we <= 1;
			bb_wa <= t;
			bb_we <= (lw == 4'd6);
			lw <= lw + 1'd1;
			if (lw == 4'd15) begin
				if (t == ntri) begin
					clr <= 0;
					st <= S_CLEAR;
				end
				else begin
					t <= t + 1'd1;
					st <= S_LOADRD;
				end
			end
		end

		// ---- one tile
		S_CLEAR: begin
			clr <= clr + 1'd1;
			if (clr == 10'd511) begin
				t <= 0;
				st <= S_SCANA;
			end
		end

		S_SCANA: begin
			bb_ra <= t;
			st <= S_SCANW;
		end

		S_SCANW: st <= S_SCANB;

		S_SCANB: begin
			if (sb_x0 <= tl_x1 && sb_x1 >= tl_x0 && sb_y0 <= tl_y1 && sb_y1 >= tl_y0) begin
				gx0 <= sb_x0 > tl_x0 ? sb_x0 : tl_x0;
				gx1 <= sb_x1 < tl_x1 ? sb_x1 : tl_x1;
				py  <= sb_y0 > tl_y0 ? sb_y0 : tl_y0;
				gy1 <= sb_y1 < tl_y1 ? sb_y1 : tl_y1;
				li <= 0;
				tri_ra <= {t, 4'd0};
				st <= S_TRILOAD;
			end
			else if (t == ntri) begin
				drain <= 0;
				st <= S_DRAIN;
			end
			else begin
				t <= t + 1'd1;
				st <= S_SCANA;
			end
		end

		S_TRILOAD: begin
			li <= li + 1'd1;
			tri_ra <= {t, li[3:0] + 4'd1};
			if (li != 0) begin
				case (lword)
					0:  {B0, A0} <= tri_q;
					1:  C0 <= tri_q;
					2:  {B1, A1} <= tri_q;
					3:  C1 <= tri_q;
					4:  {B2, A2} <= tri_q;
					5:  C2 <= tri_q;
					6:  begin
					    	bx0 <= tri_q[11:0]; by0 <= tri_q[23:12];
					    	zen <= tri_q[48]; zfn <= tri_q[51:49]; zwr <= tri_q[52]; cwr <= tri_q[53];
					    end
					7:  Z0 <= tri_q;
					8:  DZX <= tri_q;
					9:  DZY <= tri_q;
					10: {DRX, CR} <= tri_q;
					11: {DGX, CG} <= tri_q;
					12: {DBX, CB} <= tri_q;
					13: {DAX, CA} <= tri_q;
					14: {DGY, DRY} <= tri_q;
					15: begin
					    	{DAY, DBY} <= tri_q;
					    	px <= gx0;
					    	st <= S_RASTER;
					    end
				endcase
			end
		end

		S_RASTER: begin
			if (px == gx1) begin
				px <= gx0;
				if (py == gy1) begin
					drain <= 0;
					st <= S_DRAIN;
				end
				else py <= py + 1'd1;
			end
			else px <= px + 1'd1;
		end

		// let the pipeline finish, then the next triangle, or write the tile out
		S_DRAIN: begin
			drain <= drain + 1'd1;
			if (drain == 4'd8) begin
				if (t == ntri) st <= S_OUTPRE;
				else begin
					t <= t + 1'd1;
					st <= S_SCANA;
				end
			end
		end

		// ---- write the tile out: 32 rows of 16 words
		S_OUTPRE: begin
			out_idx <= 0;
			orow <= 0;
			obeat <= 0;
			rowbase <= tilerow + {tx, 7'd0};
			st <= S_OUTSTART;
		end

		S_OUTSTART: begin
			ddr_din <= {co_q, ce_q};
			ddr_addr <= rowbase[31:3];
			ddr_burst <= 8'd16;
			ddr_we <= 1;
			out_idx <= out_idx + 1'd1;
			st <= S_OUTRUN;
		end

		S_OUTRUN: if (oacc) begin
			ddr_din <= {co_q, ce_q};
			out_idx <= out_idx + 1'd1;
			obeat <= obeat + 1'd1;
			if (obeat == 4'd15) begin
				orow <= orow + 1'd1;
				rowbase <= rowbase + w6[47:32];
				ddr_addr <= (rowbase + w6[47:32]) >> 3;
			end
			if (olast) begin
				ddr_we <= 0;
				st <= S_NEXTTILE;
			end
		end

		S_NEXTTILE: begin
			clr <= 0;
			if (tx + 1'd1 < ntx) begin
				tx <= tx + 1'd1;
				st <= S_CLEAR;
			end
			else begin
				tx <= 0;
				tilerow <= tilerow + {w6[47:32], 5'd0};
				if (ty + 1'd1 < nty) begin
					ty <= ty + 1'd1;
					st <= S_CLEAR;
				end
				else begin
					done_seq <= w0[31:0];
					st <= S_REPORT;
				end
			end
		end

		// ---- tell the ARM
		S_REPORT: begin
			ddr_addr <= CTRL + 29'd4;
			ddr_burst <= 8'd1;
			ddr_din <= {beat, done_seq};
			ddr_we <= 1;
			st <= S_RPT2;
		end

		S_RPT2: if (!ddr_busy) begin
			ddr_we <= 0;
			st <= S_RPT3;
		end

		S_RPT3: begin
			ddr_addr <= CTRL + 29'd8;
			ddr_burst <= 8'd1;
			ddr_din <= {pixels, cycles};
			ddr_we <= 1;
			st <= S_RPT4;
		end

		S_RPT4: if (!ddr_busy) begin
			ddr_we <= 0;
			st <= S_WAIT;
		end

		default: st <= S_WAIT;
	endcase
end

endmodule
