// GCDraw: talks to Dolphin on the ARM through a control block in shared DDR, and draws triangles.
//
// Control block at byte address 0x30000000, 64-bit words:
//   word 0 (ARM)  [31:0] command number; a new number starts a command
//   word 1 (ARM)  [31:0] picture address (bytes), [32] show picture, [33] fill, [34] draw list, [35] copy
//   copy: word 2 [31:0] from, word 3 [31:0] to (bytes, 8-aligned), word 5 [9:0] words a row (a multiple
//         of 64, at most 512), [25:16] rows; word 6 [47:32] stride from, [63:48] stride to
//   word 2 (ARM)  fill rectangle: x0 [11:0], y0 [27:16], x1 [43:32], y1 [59:48] (x even, end exclusive)
//   word 3 (ARM)  [31:0] fill colour, as stored in memory
//   word 4 (FPGA) [31:0] last command done, [63:32] heartbeat (counts every poll)
//   word 5 (ARM)  draw list: [31:0] triangle list address (bytes), [47:32] triangle count (1..512)
//   word 6 (ARM)  draw target: [31:0] address (bytes), [47:32] stride (bytes), [55:48] tiles across, [63:56] tiles down
//   word 7 (ARM)  [31:0] clear colour, [55:32] clear depth
//   word 8 (FPGA) last command: [31:0] clock cycles at 100 MHz, [63:32] pixels written
//   word 11 (FPGA) last command, in units of 256 clocks: [15:0] drawing, [31:16] waiting for textures,
//                  [47:32] loading tiles, [63:48] storing tiles
//   word 9 (ARM)  [31:0] depth buffer address (bytes; 4 bytes a pixel, same stride as colour),
//                 [32] load each tile from memory first (else clear every tile, with or without triangles,
//                 to word 7), [33] store depth too
//   word 10 (ARM) picture size: [11:0] width, [27:16] height, [45:32] stride in bytes (0: 640x480)
// Tiles no triangle touches are left alone in memory.
//
// Triangle record, 32 words (256 bytes). Edge i is A*x + B*y + C with x, y whole pixels;
// a pixel is drawn when all three are >= 0. Values are given at pixel (bx0, by0) and stepped per pixel.
//   w0 {B0,A0} w1 C0  w2 {B1,A1} w3 C1  w4 {B2,A2} w5 C2   (A, B 32-bit signed; C 64-bit signed)
//   w6 bbox x0 [11:0] y0 [23:12] x1 [35:24] y1 [47:36] (inclusive), [48] depth test, [51:49] depth
//      compare (GX order: never, <, ==, <=, >, !=, >=, always), [52] depth write, [53] colour write,
//      [54] fills its whole box (a clear: when it is a tile's first, the tile is not loaded)
//   w7 z, w8 dz/dx, w9 dz/dy            (signed, 24 fraction bits; depth is 24 bits)
//   w10..w13 {dc/dx, c} for R, G, B, A  (signed 32-bit, 16 fraction bits)
//   w14 {dG/dy, dR/dy}  w15 {dA/dy, dB/dy}
//   w16 texture: [31:0] address (RGBA8, rows packed), [42:32] width-1, [53:43] height-1,
//       [55:54] wrap s, [57:56] wrap t (0 clamp, 1 repeat, 2 mirror),
//       [59:58] mode (0 colour, 1 colour x texture, 2 texture)
//   w17..w19 q, dq/dx, dq/dy   w20..w22 s, ds/dx, ds/dy   w23..w25 t, dt/dx, dt/dy   (16 fraction bits)
//       texel u = (s >> 16) / (q >> 16) with 8 fraction bits, and the same for v; q >> 16 must be 1..2^31-1
//   w26 alpha test and blending: [2:0] compare 0, [10:3] reference 0, [13:11] compare 1, [21:14] reference 1,
//       [23:22] how they join (and, or, xor, xnor), [24] alpha test on, [27:25] source factor,
//       [30:28] destination factor (GX order), [31] blending on, [32] subtract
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
	output reg [31:0] fb_base,
	output reg [11:0] fb_width,
	output reg [11:0] fb_height,
	output reg [13:0] fb_stride
);

assign ddr_be = 8'hFF;

localparam [28:0] CTRL = 29'h06000000;   // 0x30000000 >> 3
localparam DIVL = 24;                    // divider pipeline length

localparam S_WAIT = 0, S_RD = 1, S_RDATA = 2, S_CHECK = 3, S_FILLSET = 4, S_FILL = 5,
           S_REPORT = 6, S_RPT2 = 7, S_RPT3 = 8, S_RPT4 = 9,
           S_LOADRD = 10, S_LOADDATA = 11, S_CLEAR = 12, S_SCANA = 13, S_SCANW = 14, S_SCANB = 15,
           S_TRILOAD = 16, S_RASTER = 17, S_DRAIN = 18, S_OUTPRE = 19, S_OUTSTART = 20, S_OUTRUN = 21,
           S_NEXTTILE = 22, S_TAGCLR = 23, S_ROWSCAN = 24, S_TILESCAN = 25, S_TLOAD = 26, S_CPRD = 27, S_CPW0 = 28, S_CPW1 = 29, S_CPW2 = 30, S_RPTA = 31, S_RPTB = 32;

reg  [5:0] st;
reg [23:0] k_rast, k_stall, k_load, k_out;   // where the time went, for the ARM
reg  [9:0] ciss, crcv, cidx, cwcnt;
reg  [5:0] cwbeat;
reg [31:0] csrc, cdst, cwaddr;
reg  [9:0] crow;
wire       cacc = (st == S_CPW2) && ddr_we && !ddr_busy;
wire [9:0] cidx_n = (st == S_CPW0) ? 10'd0 : (st == S_CPW1 || cacc) ? cidx + 1'd1 : cidx;
reg [15:0] timer;
reg  [3:0] rcnt;
reg [63:0] w0, w1, w2, w3, w5, w6, w7, w9, w10;
reg [31:0] done_seq, beat, cycles, pixels;
reg [11:0] x, y;
reg [31:0] rowbase;

// ---------------------------------------------------------------- triangle memories
reg [63:0] tri_mem [0:16383];  // 512 triangles x 32 words
reg [13:0] tri_wa, tri_ra;
reg        tri_we;
reg [63:0] tri_wd, tri_q;
always @(posedge clk) begin
	if (tri_we) tri_mem[tri_wa] <= tri_wd;
	tri_q <= tri_mem[(st == S_CPW0 || st == S_CPW1 || st == S_CPW2) ? {4'd0, cidx_n} : tri_ra];
end

reg [54:0] bb_mem [0:511];     // bounding box and flags of each triangle
reg  [8:0] bb_wa, bb_ra;
reg        bb_we;
reg [54:0] bb_q;
always @(posedge clk) begin
	if (bb_we) bb_mem[bb_wa] <= tri_wd[54:0];
	bb_q <= bb_mem[bb_ra];
end

// ---------------------------------------------------------------- tile colour and depth (even and odd pixels apart)
reg [31:0] col_e [0:511];
reg [31:0] col_o [0:511];
reg [23:0] z_e [0:511];
reg [23:0] z_o [0:511];
reg  [8:0] c_wa, z_wa;
reg        ce_we, co_we, ze_we, zo_we;
reg [31:0] c_wd, c_wd_o;
reg [23:0] z_wd, z_wd_o;
wire [8:0] out_ra;
wire [8:0] c_ra;
wire [8:0] z_ra;
reg [31:0] ce_q, co_q;
reg [23:0] ze_q, zo_q;
always @(posedge clk) begin
	if (ce_we) col_e[c_wa] <= c_wd;
	if (co_we) col_o[c_wa] <= c_wd_o;
	if (ze_we) z_e[z_wa] <= z_wd;
	if (zo_we) z_o[z_wa] <= z_wd_o;
	ce_q <= col_e[c_ra];
	co_q <= col_o[c_ra];
	ze_q <= z_e[z_ra];
	zo_q <= z_o[z_ra];
end

// ---------------------------------------------------------------- triangles of this row of tiles, and of this tile
reg  [8:0] rl_mem [0:511];
reg  [8:0] rl_wa, rl_ra, rl_q, rl_wd;
reg        rl_we;
reg [63:0] tl_mem [0:511];     // {triangle, bounding box and flags}
reg  [8:0] tl_wa, tl_ra;
reg [63:0] tl_wd, tl_q;
reg        tl_we;
always @(posedge clk) begin
	if (rl_we) rl_mem[rl_wa] <= rl_wd;
	rl_q <= rl_mem[rl_ra];
	if (tl_we) tl_mem[tl_wa] <= tl_wd;
	tl_q <= tl_mem[tl_ra];
end

// ---------------------------------------------------------------- texture cache: 1024 lines of 4 words (8 texels)
reg [63:0] tc_mem [0:4095];
reg [17:0] tg_mem [0:1023];    // [17] valid, [16:0] line address bits 26:10
reg [11:0] tc_wa;
reg  [9:0] tg_wa;
reg        tc_we, tg_we;
reg [63:0] tc_wd;
reg [17:0] tg_wd;
reg [11:0] tc_ra;              // set by the pipeline (stage T2 address)
reg [63:0] tc_q;
reg [17:0] tg_q;
always @(posedge clk) begin
	if (tc_we) tc_mem[tc_wa] <= tc_wd;
	if (tg_we) tg_mem[tg_wa] <= tg_wd;
	tc_q <= tc_mem[tc_ra];
	tg_q <= tg_mem[tc_ra[11:2]];
end

// ---------------------------------------------------------------- draw list state
reg  [8:0] ntri, t;
reg  [4:0] lw;          // word within a triangle while loading
reg  [5:0] li;          // counter while reading a triangle from the chip memory
wire [4:0] lword = li[4:0] - 5'd1;   // word arriving now
reg  [7:0] tx, ty, ntx, nty;
reg [10:0] clr;
reg  [5:0] drain;
reg  [9:0] ri, nrow, ntl;
reg        rv1, rv2, sv1, sv2, sv3, sv4;
reg  [8:0] ri1, ri2, si3, si4;
reg  [8:0] k;
reg [31:0] toff, tilebase, zdelta;
reg  [9:0] lrcv;        // words received while loading a tile: {depth, row, word}
reg  [6:0] liss;        // row reads asked for
reg [31:0] lissaddr;
reg        firstclr;
wire       lwhich = lrcv[9];
wire [11:0] lb_x0 = tl_q[11:0];
wire [11:0] lb_y0 = tl_q[23:12];
wire [11:0] lb_x1 = tl_q[35:24];
wire [11:0] lb_y1 = tl_q[47:36];

reg signed [31:0] A0, B0, A1, B1, A2, B2;
reg signed [63:0] C0, C1, C2, Z0, DZX, DZY;
reg signed [31:0] CR, CG, CB, CA, DRX, DGX, DBX, DAX, DRY, DGY, DBY, DAY;
reg signed [63:0] Q0, DQX, DQY, S0, DSX, DSY, T0, DTX, DTY;
reg [11:0] bx0, by0, gx0, gx1, gy1, px, py;
// Scanner: edge values at the start of the row (er) and of the current group of 4 pixels (ec);
// a group whose best pixel is outside some edge is skipped, and a row ends once it has left the triangle.
reg signed [63:0] er0, er1, er2, ec0, ec1, ec2, k4_0, k4_1, k4_2, kp0, kp1, kp2, kn0, kn1, kn2;
reg [11:0] bxs, bend;
reg        issuing, sc_done;
reg  [3:0] mcnt;
reg        mon;
wire signed [63:0] tc0 = ec0 + kp0, tc1 = ec1 + kp1, tc2 = ec2 + kp2;   // best pixel of this group
wire signed [63:0] tn0 = ec0 + kn0, tn1 = ec1 + kn1, tn2 = ec2 + kn2;   // best pixel of the next group
wire cand_cur = !tc0[63] && !tc1[63] && !tc2[63];
wire cand_next = !tn0[63] && !tn1[63] && !tn2[63];
wire issue_now = issuing || cand_cur;
reg        zen, zwr, cwr;
reg  [2:0] zfn;
reg [31:0] tbase;
reg [10:0] twm, thm;
reg  [1:0] twrs, twrt, tmode;
reg  [2:0] acmp0, acmp1, bsf, bdf;
reg  [7:0] aref0, aref1;
reg  [1:0] alog;
reg        aon, bon, bsub;

wire [11:0] sb_x0 = bb_q[11:0];
wire [11:0] sb_y0 = bb_q[23:12];
wire [11:0] sb_x1 = bb_q[35:24];
wire [11:0] sb_y1 = bb_q[47:36];
wire [11:0] tl_x0 = {tx[6:0], 5'd0};
wire [11:0] tl_y0 = {ty[6:0], 5'd0};
wire [11:0] tl_x1 = tl_x0 + 12'd31;
wire [11:0] tl_y1 = tl_y0 + 12'd31;

// ---------------------------------------------------------------- pixel pipeline
// Front part (position .. texture cache) stops while the cache fetches a line ("run" low);
// the back part (combine, depth, write) keeps going and gets empty slots meanwhile.
wire run;
// pixels from the scanner wait here for the pipeline, so that a texture stall does not reach the scanner
reg [11:0] fq_x [0:3], fq_y [0:3];
reg  [1:0] fq_wp, fq_rp;
reg  [2:0] fq_n;
wire       sc_go = (st == S_RASTER) && !sc_done && fq_n <= 3'd2;
wire       fq_push = sc_go && issue_now;
wire       fq_pop = run && fq_n != 0;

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

function [10:0] wrap(input signed [39:0] i, input [10:0] m, input [1:0] mode);
	begin
		case (mode)
			1: wrap = i[10:0] & m;
			2: wrap = (i[10:0] & (m + 1'd1)) ? m - (i[10:0] & m) : (i[10:0] & m);
			default: wrap = i < 0 ? 11'd0 : i > $signed({29'd0, m}) ? m : i[10:0];
		endcase
	end
endfunction

function [7:0] mul8(input [7:0] a, input [7:0] b);
	reg [16:0] p;
	begin
		p = a * (b + b[7]);
		mul8 = p[15:8];
	end
endfunction

reg        v1, v2, v3, v4;
reg [11:0] x1, y1, x2, y2, x3, y3;
reg [12:0] rx1, ry1;
reg signed [63:0] ea0, eb0, ea1, eb1, ea2, eb2, zx, zy;
reg signed [63:0] crx, cgx, cbx, cax, cry, cgy, cby, cay;
reg signed [63:0] qx, qy, sx, sy, tx_, ty_;
reg signed [63:0] e0, e1, e2, zs, rs, gs, bs, as, qs, ss, ts;
// stage 4: values ready for the divider
reg        in4;
reg [23:0] z4;
reg [31:0] c4;
reg  [8:0] a4;
reg        o4;          // odd pixel
reg signed [47:0] sn4, tn4;
reg signed [31:0] qd4;

// the two dividers
wire signed [47:0] uq, vq;
lpm_divide #(.LPM_WIDTHN(48), .LPM_WIDTHD(32), .LPM_NREPRESENTATION("SIGNED"), .LPM_DREPRESENTATION("SIGNED"),
             .LPM_PIPELINE(DIVL), .LPM_HINT("LPM_REMAINDERPOSITIVE=FALSE"))
	div_u (.clock(clk), .clken(run), .aclr(1'b0), .numer(sn4), .denom(qd4), .quotient(uq), .remain());
lpm_divide #(.LPM_WIDTHN(48), .LPM_WIDTHD(32), .LPM_NREPRESENTATION("SIGNED"), .LPM_DREPRESENTATION("SIGNED"),
             .LPM_PIPELINE(DIVL), .LPM_HINT("LPM_REMAINDERPOSITIVE=FALSE"))
	div_v (.clock(clk), .clken(run), .aclr(1'b0), .numer(tn4), .denom(qd4), .quotient(vq), .remain());

// everything else rides along beside the dividers
localparam PW = 1 + 1 + 1 + 9 + 24 + 32;
reg [PW-1:0] dl [0:DIVL-1];
wire [PW-1:0] dl_in = {v4, in4, o4, a4, z4, c4};
integer di;
always @(posedge clk) begin
	if (run) begin
		dl[0] <= dl_in;
		for (di = 1; di < DIVL; di = di + 1) dl[di] <= dl[di - 1];
	end
	if (reset) for (di = 0; di < DIVL; di = di + 1) dl[di][PW-1] <= 1'b0;
end
wire [PW-1:0] dl_out = dl[DIVL-1];

// stage T1: wrap; T2: address; T3: cache read; T4: hit check
reg        vt1, vt2, vt3;
reg [PW-2:0] pt1, pt2, pt3;
reg [10:0] ui1, vi1;
reg [21:0] lin2;
reg [28:0] wa3;
wire       tex_on = tmode != 2'd0;
wire [28:0] wa3_n = tbase[31:2] + lin2;
always @* tc_ra = run ? wa3_n[12:1] : wa3[12:1];
wire       hit = tg_q == {1'b1, wa3[28:12]};
wire       stall = vt3 && tex_on && !hit;
assign run = !stall;

// back part
reg        vb1, vb2, vb3;
reg        ob3;
reg  [8:0] ab3;
reg [31:0] cb3;
reg        inb1, ob1, inb2, ob2;
reg  [8:0] ab1, ab2;
reg [23:0] zb1, zb2;
reg [31:0] cb1, cb2;

wire [23:0] zold = ob2 ? zo_q : ze_q;
reg zpass;
always @* begin
	case (zfn)
		0: zpass = 0;
		1: zpass = zb2 <  zold;
		2: zpass = zb2 == zold;
		3: zpass = zb2 <= zold;
		4: zpass = zb2 >  zold;
		5: zpass = zb2 != zold;
		6: zpass = zb2 >= zold;
		default: zpass = 1;
	endcase
end
function acomp(input [2:0] f, input [7:0] a, input [7:0] r);
	case (f)
		0: acomp = 0;
		1: acomp = a <  r;
		2: acomp = a == r;
		3: acomp = a <= r;
		4: acomp = a >  r;
		5: acomp = a != r;
		6: acomp = a >= r;
		default: acomp = 1;
	endcase
endfunction
wire ap0 = acomp(acmp0, cb2[31:24], aref0), ap1 = acomp(acmp1, cb2[31:24], aref1);
wire apass = !aon || (alog == 0 ? ap0 & ap1 : alog == 1 ? ap0 | ap1 : alog == 2 ? ap0 ^ ap1 : !(ap0 ^ ap1));
wire draw = vb2 && inb2 && apass && (!zen || zpass);

// blending, in back stage 3 (the old colour arrives then)
wire [31:0] dcol = ob3 ? co_q : ce_q;
function [7:0] bfac(input [2:0] f, input [7:0] own, input [7:0] other, input [7:0] sa, input [7:0] da);
	case (f)
		0: bfac = 8'd0;
		1: bfac = 8'd255;
		2: bfac = other;
		3: bfac = 8'd255 - other;
		4: bfac = sa;
		5: bfac = 8'd255 - sa;
		6: bfac = da;
		default: bfac = 8'd255 - da;
	endcase
endfunction
// stage 4: source and old colour; stage 5: the factors; then the blend goes to the write port
reg        vb4, vb5, ob4, ob5;
reg  [8:0] ab4, ab5;
reg [31:0] s4, d4, s5, d5, sf5, df5;
integer bk;
always @(posedge clk) begin
	vb4 <= vb3; ob4 <= ob3; ab4 <= ab3; s4 <= cb3; d4 <= dcol;
	vb5 <= vb4; ob5 <= ob4; ab5 <= ab4; s5 <= s4; d5 <= d4;
	for (bk = 0; bk < 4; bk = bk + 1) begin
		sf5[8*bk +: 8] <= bfac(bsf, s4[8*bk +: 8], d4[8*bk +: 8], s4[31:24], d4[31:24]);
		df5[8*bk +: 8] <= bfac(bdf, d4[8*bk +: 8], s4[8*bk +: 8], s4[31:24], d4[31:24]);
	end
end
// stage 6: the products
reg        vb6, ob6;
reg  [8:0] ab6;
reg [31:0] s6, d6, ps6, pd6;
always @(posedge clk) begin
	vb6 <= vb5; ob6 <= ob5; ab6 <= ab5; s6 <= s5; d6 <= d5;
	for (bk = 0; bk < 4; bk = bk + 1) begin
		ps6[8*bk +: 8] <= mul8(s5[8*bk +: 8], sf5[8*bk +: 8]);
		pd6[8*bk +: 8] <= mul8(d5[8*bk +: 8], df5[8*bk +: 8]);
	end
end
function [7:0] bsum(input [7:0] sc, input [7:0] dc, input [7:0] ps, input [7:0] pd);
	reg [8:0] sum;
	begin
		sum = ps + pd;
		bsum = bsub ? (dc > sc ? dc - sc : 8'd0) : (sum[8] ? 8'd255 : sum[7:0]);
	end
endfunction
wire [31:0] bcol = !bon ? s6 :
	{bsum(s6[31:24], d6[31:24], ps6[31:24], pd6[31:24]), bsum(s6[23:16], d6[23:16], ps6[23:16], pd6[23:16]),
	 bsum(s6[15:8], d6[15:8], ps6[15:8], pd6[15:8]), bsum(s6[7:0], d6[7:0], ps6[7:0], pd6[7:0])};


always @(posedge clk) begin
	if (fq_push) begin
		fq_x[fq_wp] <= px; fq_y[fq_wp] <= py;
		fq_wp <= fq_wp + 1'd1;
	end
	if (fq_pop) fq_rp <= fq_rp + 1'd1;
	fq_n <= fq_n + fq_push - fq_pop;
	if (reset) begin fq_wp <= 0; fq_rp <= 0; fq_n <= 0; end
end

wire [31:0] texel = wa3[0] ? tc_q[63:32] : tc_q[31:0];   // wa3[0] holds the texel within the word
wire [31:0] cvt = pt3[31:0];

always @(posedge clk) begin
	if (run) begin
		// stage 1: pixel position
		v1 <= fq_n != 0;
		x1 <= fq_x[fq_rp]; y1 <= fq_y[fq_rp];
		rx1 <= {1'b0, fq_x[fq_rp] - bx0};
		ry1 <= {1'b0, fq_y[fq_rp] - by0};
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
		qx  <= DQX * $signed(rx1);       qy  <= DQY * $signed(ry1);
		sx  <= DSX * $signed(rx1);       sy  <= DSY * $signed(ry1);
		tx_ <= DTX * $signed(rx1);       ty_ <= DTY * $signed(ry1);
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
		qs <= Q0 + qx + qy;
		ss <= S0 + sx + sy;
		ts <= T0 + tx_ + ty_;
		// stage 4: inside test, clamp, divider inputs
		v4 <= v3;
		in4 <= !e0[63] && !e1[63] && !e2[63];
		z4 <= clamp24(zs);
		c4 <= {clamp8(as), clamp8(bs), clamp8(gs), clamp8(rs)};
		a4 <= {y3[4:0], x3[4:1]};
		o4 <= x3[0];
		sn4 <= ss >>> 16;
		tn4 <= ts >>> 16;
		qd4 <= ($signed(qs >>> 16) < 1) ? 32'sd1 : (qs >>> 16);
		// T1: texel position
		vt1 <= dl_out[PW-1];
		pt1 <= dl_out[PW-2:0];
		ui1 <= wrap(uq >>> 8, twm, twrs);
		vi1 <= wrap(vq >>> 8, thm, twrt);
		// T2: texel number in the texture
		vt2 <= vt1; pt2 <= pt1;
		lin2 <= vi1 * (twm + 1'd1) + ui1;
		// T3: word address; the cache is read during this stage
		vt3 <= vt2; pt3 <= pt2;
		wa3 <= wa3_n;   // in texels (4 bytes); [0] picks the half of a word
	end

	// back stage 1: combine with the texture; empty slot while the front is stopped
	vb1 <= vt3 && run;
	inb1 <= pt3[PW-2];
	ob1 <= pt3[PW-3];
	ab1 <= pt3[PW-4 -: 9];
	zb1 <= pt3[55:32];
	case (tmode)
		1: cb1 <= {mul8(texel[31:24], cvt[31:24]), mul8(texel[23:16], cvt[23:16]),
		           mul8(texel[15:8], cvt[15:8]), mul8(texel[7:0], cvt[7:0])};
		2: cb1 <= texel;
		default: cb1 <= cvt;
	endcase
	// back stage 2: old depth arrives; write on the next clock
	vb2 <= vb1; inb2 <= inb1; ob2 <= ob1; ab2 <= ab1; zb2 <= zb1; cb2 <= cb1;
	// back stage 3: the old colour arrives for blending
	vb3 <= draw && cwr; ob3 <= ob2; ab3 <= ab2; cb3 <= cb2;
	if (reset) begin
		v1 <= 0; v2 <= 0; v3 <= 0; v4 <= 0; vt1 <= 0; vt2 <= 0; vt3 <= 0;
		vb1 <= 0; vb2 <= 0; vb3 <= 0;
	end
end
// cache address for the read during T3 (the word address before T3 registers it)
reg  owhich;   // writing depth rather than colour
wire cout = (st == S_OUTPRE || st == S_OUTSTART || st == S_OUTRUN);
wire zout = cout && owhich;
assign c_ra = cout ? out_ra : ab2;
assign z_ra = zout ? out_ra : ab1;

// ---------------------------------------------------------------- tile output read pointer
reg  [8:0] out_idx;
reg  [4:0] orow;
reg  [3:0] obeat;
wire       oacc = (st == S_OUTRUN) && ddr_we && !ddr_busy;
wire       olast = (orow == 5'd31) && (obeat == 4'd15);
assign out_ra = (st == S_OUTPRE) ? 9'd0 : (oacc || st == S_OUTSTART) ? out_idx + 1'd1 : out_idx;

// ---------------------------------------------------------------- cache refill
reg  [1:0] rf_st;
reg  [1:0] rf_cnt;
reg  [2:0] rf_wait;

// ---------------------------------------------------------------- main state machine
always @(posedge clk) begin
	tri_we <= 0;
	bb_we <= 0;
	tc_we <= 0;
	tg_we <= 0;

	rl_we <= 0;
	tl_we <= 0;
	if (st == S_CLEAR) begin
		c_wa <= clr[8:0]; z_wa <= clr[8:0];
		c_wd <= w7[31:0]; z_wd <= w7[55:32];
		c_wd_o <= w7[31:0]; z_wd_o <= w7[55:32];
		ce_we <= 1; co_we <= 1; ze_we <= 1; zo_we <= 1;
	end
	else if (st == S_TLOAD) begin
		c_wa <= lrcv[8:0]; z_wa <= lrcv[8:0];
		c_wd <= ddr_dout[31:0]; c_wd_o <= ddr_dout[63:32];
		z_wd <= ddr_dout[23:0]; z_wd_o <= ddr_dout[55:32];
		ce_we <= ddr_dout_ready && !lwhich; co_we <= ddr_dout_ready && !lwhich;
		ze_we <= ddr_dout_ready &&  lwhich; zo_we <= ddr_dout_ready &&  lwhich;
	end
	else begin
		c_wa <= ab6; z_wa <= ab2;
		c_wd <= bcol; z_wd <= zb2;
		c_wd_o <= bcol; z_wd_o <= zb2;
		ce_we <= vb6 && !ob6;
		co_we <= vb6 &&  ob6;
		ze_we <= draw && zen && zwr && !ob2;
		zo_we <= draw && zen && zwr &&  ob2;
	end
	if (vb6) pixels <= pixels + 1'd1;

	if (st != S_WAIT && st != S_RD && st != S_RDATA && st != S_CHECK) cycles <= cycles + 1'd1;
	if (st == S_RASTER || st == S_DRAIN) begin
		if (stall) k_stall <= k_stall + 1'd1;
		else k_rast <= k_rast + 1'd1;
	end
	if (st == S_TLOAD) k_load <= k_load + 1'd1;
	if (cout) k_out <= k_out + 1'd1;
	if (st == S_CHECK) begin k_rast <= 0; k_stall <= 0; k_load <= 0; k_out <= 0; end

	// texture cache refill: runs while the front of the pipeline is stopped
	case (rf_st)
		0: if (stall) begin
			ddr_addr <= {wa3[28:3], 3'b000} >> 1;   // line of 8 texels = 4 words
			ddr_burst <= 8'd4;
			ddr_rd <= 1;
			rf_cnt <= 0;
			rf_st <= 1;
		end
		1: if (!ddr_busy) begin
			ddr_rd <= 0;
			rf_st <= 2;
		end
		2: if (ddr_dout_ready) begin
			tc_wa <= {wa3[12:3], rf_cnt};
			tc_wd <= ddr_dout;
			tc_we <= 1;
			rf_cnt <= rf_cnt + 1'd1;
			if (rf_cnt == 2'd3) begin
				tg_wa <= wa3[12:3];
				tg_wd <= {1'b1, wa3[28:12]};
				tg_we <= 1;
				rf_wait <= 0;
				rf_st <= 3;
			end
		end
		3: begin
			rf_wait <= rf_wait + 1'd1;
			if (rf_wait == 3'd4) rf_st <= 0;
		end
	endcase

	if (reset) begin
		st <= S_WAIT;
		rf_st <= 0;
		ddr_rd <= 0;
		ddr_we <= 0;
		fb_en <= 0;
		fb_base <= 32'h30100000;
		fb_width <= 12'd640;
		fb_height <= 12'd480;
		fb_stride <= 14'd2560;
		done_seq <= 0;
		beat <= 0;
		timer <= 0;
		cycles <= 0;
		pixels <= 0;
	end
	else case (st)
		S_WAIT: begin
			timer <= timer + 1'd1;
			if (&timer[9:0]) begin
				ddr_addr <= CTRL;
				ddr_burst <= 8'd11;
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
				9: w9 <= ddr_dout;
				10: w10 <= ddr_dout;
				default: ;
			endcase
			rcnt <= rcnt + 1'd1;
			if (rcnt == 4'd10) st <= S_CHECK;
		end

		S_CHECK: begin
			fb_base <= w1[31:0];
			fb_en <= w1[32];
			fb_width <= w10[11:0] != 0 ? w10[11:0] : 12'd640;
			fb_height <= w10[27:16] != 0 ? w10[27:16] : 12'd480;
			fb_stride <= w10[45:32] != 0 ? w10[45:32] : 14'd2560;
			beat <= beat + 1'd1;
			cycles <= 0;
			pixels <= 0;
			if (w0[31:0] != done_seq && w1[34] && w5[47:32] != 0 && w5[47:32] <= 16'd512 &&
			    w6[55:48] != 0 && w6[63:56] != 0) begin
				ntri <= w5[40:32] - 1'd1;   // index of the last triangle
				t <= 0;
				tx <= 0; ty <= 0;
				ntx <= w6[55:48]; nty <= w6[63:56];
				toff <= 0;
				zdelta <= w9[31:0] - w6[31:0];
				clr <= 0;
				st <= S_TAGCLR;
			end
			else if (w0[31:0] != done_seq && w1[35] && w5[9:0] != 0 && w5[25:16] != 0) begin
				csrc <= w2[31:0]; cdst <= w3[31:0];
				crow <= 0; ciss <= 0; crcv <= 0;
				st <= S_CPRD;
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

		// ---- draw list: forget cached texels (the ARM may have changed them), copy the triangles in
		S_TAGCLR: begin
			tg_wa <= clr[9:0];
			tg_wd <= 0;
			tg_we <= 1;
			clr <= clr + 1'd1;
			if (clr == 11'd1023) st <= S_LOADRD;
		end

		S_LOADRD: begin
			ddr_addr <= w5[31:3] + {t, 5'd0};
			ddr_burst <= 8'd32;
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
			bb_we <= (lw == 5'd6);
			lw <= lw + 1'd1;
			if (lw == 5'd31) begin
				if (t == ntri) begin
					ri <= 0; nrow <= 0; rv1 <= 0; rv2 <= 0;
					st <= S_ROWSCAN;
				end
				else begin
					t <= t + 1'd1;
					st <= S_LOADRD;
				end
			end
		end

		// ---- triangles touching this row of tiles (one a clock)
		S_ROWSCAN: begin
			bb_ra <= ri[8:0];
			rv1 <= ri <= {1'b0, ntri}; ri1 <= ri[8:0];
			rv2 <= rv1; ri2 <= ri1;
			if (rv2 && sb_y0 <= tl_y1 && sb_y1 >= tl_y0) begin
				rl_wa <= nrow[8:0]; rl_wd <= ri2; rl_we <= 1;
				nrow <= nrow + 1'd1;
			end
			ri <= ri + 1'd1;
			if (ri == {1'b0, ntri} + 10'd3) begin
				tx <= 0;
				if (nrow == 0 && w9[32]) st <= S_NEXTTILE;   // goes on to the next row (a clear visits every tile)
				else begin
					ri <= 0; ntl <= 0; sv1 <= 0; sv2 <= 0; sv3 <= 0; sv4 <= 0;
					st <= S_TILESCAN;
				end
			end
		end

		// ---- of those, the ones touching this tile
		S_TILESCAN: begin
			rl_ra <= ri[8:0];
			sv1 <= ri < nrow;
			sv2 <= sv1;
			bb_ra <= rl_q; si3 <= rl_q; sv3 <= sv2;
			si4 <= si3; sv4 <= sv3;
			if (sv4 && sb_x0 <= tl_x1 && sb_x1 >= tl_x0) begin
				tl_wa <= ntl[8:0]; tl_wd <= {si4, bb_q}; tl_we <= 1;
				ntl <= ntl + 1'd1;
				if (ntl == 0)
					firstclr <= bb_q[54] && bb_q[48] && bb_q[51:49] == 3'd7 && bb_q[52] && bb_q[53] &&
					            sb_x0 <= tl_x0 && sb_x1 >= tl_x1 && sb_y0 <= tl_y0 && sb_y1 >= tl_y1;
			end
			ri <= ri + 1'd1;
			if (ri == nrow + 10'd4) begin
				tilebase <= w6[31:0] + toff + {tx, 7'd0};
				rowbase <= w6[31:0] + toff + {tx, 7'd0};
				k <= 0;
				clr <= 0;
				lrcv <= 0; liss <= 0;
				lissaddr <= w6[31:0] + toff + {tx, 7'd0};
				if (ntl == 0 && w9[32]) st <= S_NEXTTILE;
				else if (ntl != 0 && firstclr) st <= S_SCANA;   // the clear covers it all
				else if (w9[32]) st <= S_TLOAD;
				else st <= S_CLEAR;
			end
		end

		// ---- bring the tile in from memory: colour rows, then depth rows
		// ---- bring the tile in from memory: ask for all 64 rows (colour, then depth) without waiting
		S_TLOAD: begin
			if (ddr_rd && !ddr_busy) begin
				liss <= liss + 1'd1;
				lissaddr <= (liss == 7'd31) ? tilebase + zdelta : lissaddr + w6[47:32];
				ddr_addr <= ((liss == 7'd31) ? tilebase + zdelta : lissaddr + w6[47:32]) >> 3;
				if (liss == 7'd63) ddr_rd <= 0;
			end
			else if (!ddr_rd && liss < 7'd64) begin
				ddr_addr <= lissaddr >> 3;
				ddr_burst <= 8'd16;
				ddr_rd <= 1;
			end
			if (ddr_dout_ready) begin
				lrcv <= lrcv + 1'd1;
				if (lrcv == 10'd1023) st <= S_SCANA;
			end
		end

		// ---- copy a picture, a row at a time through the triangle memory
		S_CPRD: begin
			if (ddr_rd && !ddr_busy) begin
				ciss <= ciss + 10'd64;
				ddr_addr <= (csrc + {ciss + 10'd64, 3'd0}) >> 3;
				if (ciss + 10'd64 >= w5[9:0]) ddr_rd <= 0;
			end
			else if (!ddr_rd && ciss < w5[9:0]) begin
				ddr_addr <= (csrc + {ciss, 3'd0}) >> 3;
				ddr_burst <= 8'd64;
				ddr_rd <= 1;
			end
			if (ddr_dout_ready) begin
				tri_wa <= {4'd0, crcv};
				tri_wd <= ddr_dout;
				tri_we <= 1;
				crcv <= crcv + 1'd1;
				if (crcv + 1'd1 == w5[9:0]) st <= S_CPW0;
			end
		end

		S_CPW0: begin
			cidx <= 0;
			st <= S_CPW1;
		end

		S_CPW1: begin
			ddr_din <= tri_q;
			ddr_addr <= cdst >> 3;
			cwaddr <= cdst;
			ddr_burst <= 8'd64;
			ddr_we <= 1;
			cidx <= cidx + 1'd1;
			cwbeat <= 0;
			cwcnt <= 0;
			st <= S_CPW2;
		end

		S_CPW2: if (cacc) begin
			ddr_din <= tri_q;
			cidx <= cidx + 1'd1;
			cwbeat <= cwbeat + 1'd1;
			cwcnt <= cwcnt + 1'd1;
			if (cwbeat == 6'd63) begin
				cwaddr <= cwaddr + 32'd512;
				ddr_addr <= (cwaddr + 32'd512) >> 3;
			end
			if (cwcnt + 1'd1 == w5[9:0]) begin
				ddr_we <= 0;
				csrc <= csrc + w6[47:32];
				cdst <= cdst + w6[63:48];
				crow <= crow + 1'd1;
				ciss <= 0; crcv <= 0;
				if (crow + 1'd1 == w5[25:16]) begin
					done_seq <= w0[31:0];
					st <= S_REPORT;
				end
				else st <= S_CPRD;
			end
		end

		S_CLEAR: begin
			clr <= clr + 1'd1;
			if (clr == 11'd511) begin
				if (ntl == 0) begin
					// no triangles here: write the cleared tile straight out
					owhich <= 0;
					rowbase <= tilebase;
					st <= S_OUTPRE;
				end
				else st <= S_SCANA;
			end
		end

		// ---- draw this tile's triangles
		S_SCANA: begin
			tl_ra <= k;
			st <= S_SCANW;
		end

		S_SCANW: st <= S_SCANB;

		S_SCANB: begin
			t <= tl_q[63:55];
			gx0 <= lb_x0 > tl_x0 ? lb_x0 : tl_x0;
			gx1 <= lb_x1 < tl_x1 ? lb_x1 : tl_x1;
			py  <= lb_y0 > tl_y0 ? lb_y0 : tl_y0;
			gy1 <= lb_y1 < tl_y1 ? lb_y1 : tl_y1;
			li <= 0;
			tri_ra <= {tl_q[63:55], 5'd0};
			st <= S_TRILOAD;
		end
		S_TRILOAD: begin
			li <= li + 1'd1;
			if (mon) begin
				// er += A * gx0 + B * gy0, one bit of each a clock
				er0 <= er0 + (gx0[mcnt] ? ($signed({{32{A0[31]}}, A0}) <<< mcnt) : 64'sd0) + (py[mcnt] ? ($signed({{32{B0[31]}}, B0}) <<< mcnt) : 64'sd0);
				er1 <= er1 + (gx0[mcnt] ? ($signed({{32{A1[31]}}, A1}) <<< mcnt) : 64'sd0) + (py[mcnt] ? ($signed({{32{B1[31]}}, B1}) <<< mcnt) : 64'sd0);
				er2 <= er2 + (gx0[mcnt] ? ($signed({{32{A2[31]}}, A2}) <<< mcnt) : 64'sd0) + (py[mcnt] ? ($signed({{32{B2[31]}}, B2}) <<< mcnt) : 64'sd0);
				mcnt <= mcnt + 1'd1;
				if (mcnt == 4'd11) mon <= 0;
				// steps of the scanner
				k4_0 <= $signed({{32{A0[31]}}, A0}) <<< 2; k4_1 <= $signed({{32{A1[31]}}, A1}) <<< 2; k4_2 <= $signed({{32{A2[31]}}, A2}) <<< 2;
				kp0 <= A0 > 0 ? $signed({{32{A0[31]}}, A0}) * 3 : 64'sd0;
				kp1 <= A1 > 0 ? $signed({{32{A1[31]}}, A1}) * 3 : 64'sd0;
				kp2 <= A2 > 0 ? $signed({{32{A2[31]}}, A2}) * 3 : 64'sd0;
			end
			else begin
				kn0 <= k4_0 + kp0; kn1 <= k4_1 + kp1; kn2 <= k4_2 + kp2;
			end
			tri_ra <= {t, li[4:0] + 5'd1};
			if (li != 0) begin
				case (lword)
					0:  {B0, A0} <= tri_q;
					1:  C0 <= tri_q;
					2:  {B1, A1} <= tri_q;
					3:  C1 <= tri_q;
					4:  {B2, A2} <= tri_q;
					5:  C2 <= tri_q;
					6:  begin
					    	mon <= 1; mcnt <= 0;
					    	er0 <= C0; er1 <= C1; er2 <= C2;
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
					15: {DAY, DBY} <= tri_q;
					16: begin
					    	tbase <= tri_q[31:0]; twm <= tri_q[42:32]; thm <= tri_q[53:43];
					    	twrs <= tri_q[55:54]; twrt <= tri_q[57:56]; tmode <= tri_q[59:58];
					    end
					17: Q0 <= tri_q;
					18: DQX <= tri_q;
					19: DQY <= tri_q;
					20: S0 <= tri_q;
					21: DSX <= tri_q;
					22: DSY <= tri_q;
					23: T0 <= tri_q;
					24: DTX <= tri_q;
					25: DTY <= tri_q;
					26: begin
					    	acmp0 <= tri_q[2:0]; aref0 <= tri_q[10:3]; acmp1 <= tri_q[13:11]; aref1 <= tri_q[21:14];
					    	alog <= tri_q[23:22]; aon <= tri_q[24]; bsf <= tri_q[27:25]; bdf <= tri_q[30:28];
					    	bon <= tri_q[31]; bsub <= tri_q[32];
					    	px <= gx0; bxs <= gx0;
					    	bend <= (gx0 + 12'd3 < gx1) ? gx0 + 12'd3 : gx1;
					    	ec0 <= er0; ec1 <= er1; ec2 <= er2;
					    	issuing <= 0; sc_done <= 0;
					    	st <= S_RASTER;
					    end
					default: ;
				endcase
			end
		end

		S_RASTER: if (sc_done) begin
			if (fq_n == 0) begin
				drain <= 0;
				st <= S_DRAIN;
			end
		end
		else if (sc_go) begin
			if (issue_now && px != bend) begin
				// the next pixel of this group
				issuing <= 1;
				px <= px + 1'd1;
			end
			else if (issue_now ? (bend == gx1 || !cand_next) : (bend == gx1)) begin
				// this row is done: nothing more of the triangle on it
				issuing <= 0;
				px <= gx0; bxs <= gx0;
				bend <= (gx0 + 12'd3 < gx1) ? gx0 + 12'd3 : gx1;
				er0 <= er0 + B0; er1 <= er1 + B1; er2 <= er2 + B2;
				ec0 <= er0 + B0; ec1 <= er1 + B1; ec2 <= er2 + B2;
				if (py == gy1) sc_done <= 1;
				else py <= py + 1'd1;
			end
			else begin
				// the next group: issued if it may hold the triangle, else tested next clock
				issuing <= issue_now;   // (issue_now here means cand_next was true)
				px <= bend + 1'd1; bxs <= bend + 1'd1;
				bend <= (bend + 12'd4 < gx1) ? bend + 12'd4 : gx1;
				ec0 <= ec0 + k4_0; ec1 <= ec1 + k4_1; ec2 <= ec2 + k4_2;
			end
		end

		// let the pipeline empty, then the next triangle, or write the tile out
		S_DRAIN: if (run) begin
			drain <= drain + 1'd1;
			if (drain == DIVL + 17) begin
				if ({1'b0, k} + 10'd1 == ntl) begin
					owhich <= 0;
					rowbase <= tilebase;
					st <= S_OUTPRE;
				end
				else begin
					k <= k + 1'd1;
					st <= S_SCANA;
				end
			end
		end

		// ---- write the tile out: 32 rows of 16 words
		S_OUTPRE: begin
			out_idx <= 0;
			orow <= 0;
			obeat <= 0;
			st <= S_OUTSTART;
		end

		S_OUTSTART: begin
			ddr_din <= owhich ? {8'd0, zo_q, 8'd0, ze_q} : {co_q, ce_q};
			ddr_addr <= rowbase[31:3];
			ddr_burst <= 8'd16;
			ddr_we <= 1;
			out_idx <= out_idx + 1'd1;
			st <= S_OUTRUN;
		end

		S_OUTRUN: if (oacc) begin
			ddr_din <= owhich ? {8'd0, zo_q, 8'd0, ze_q} : {co_q, ce_q};
			out_idx <= out_idx + 1'd1;
			obeat <= obeat + 1'd1;
			if (obeat == 4'd15) begin
				orow <= orow + 1'd1;
				rowbase <= rowbase + w6[47:32];
				ddr_addr <= (rowbase + w6[47:32]) >> 3;
			end
			if (olast) begin
				ddr_we <= 0;
				if (!owhich && w9[33]) begin
					owhich <= 1;
					rowbase <= tilebase + zdelta;
					st <= S_OUTPRE;
				end
				else st <= S_NEXTTILE;
			end
		end

		S_NEXTTILE: begin
			ri <= 0; ntl <= 0; sv1 <= 0; sv2 <= 0; sv3 <= 0; sv4 <= 0;
			if ((nrow != 0 || !w9[32]) && tx + 1'd1 < ntx) begin
				tx <= tx + 1'd1;
				st <= S_TILESCAN;
			end
			else begin
				tx <= 0;
				toff <= toff + {w6[47:32], 5'd0};
				nrow <= 0; rv1 <= 0; rv2 <= 0;
				if (ty + 1'd1 < nty) begin
					ty <= ty + 1'd1;
					st <= S_ROWSCAN;
				end
				else begin
					done_seq <= w0[31:0];
					st <= S_REPORT;
				end
			end
		end

		// ---- tell the ARM
		S_REPORT: begin
			ddr_addr <= CTRL + 29'd11;
			ddr_burst <= 8'd1;
			ddr_din <= {k_out[23:8], k_load[23:8], k_stall[23:8], k_rast[23:8]};
			ddr_we <= 1;
			st <= S_RPTA;
		end

		S_RPTA: if (!ddr_busy) begin
			ddr_we <= 0;
			st <= S_RPTB;
		end

		S_RPTB: begin
			ddr_addr <= CTRL + 29'd8;
			ddr_burst <= 8'd1;
			ddr_din <= {pixels, cycles};
			ddr_we <= 1;
			st <= S_RPT2;
		end

		S_RPT2: if (!ddr_busy) begin
			ddr_we <= 0;
			st <= S_RPT3;
		end

		S_RPT3: begin
			ddr_addr <= CTRL + 29'd4;
			ddr_burst <= 8'd1;
			ddr_din <= {beat, done_seq};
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
