// GCDraw: talks to Dolphin on the ARM through a control block in shared DDR, and draws triangles.
//
// Control block at byte address 0x30000000, 64-bit words:
//   word 0 (ARM)  [31:0] command number; a new number starts a command, [63:32] 0x47434457: without this
//                  signature everything here is ignored (memory holds rubbish after power-on)
//   word 1 (ARM)  [31:0] picture address (bytes), [32] show picture, [33] fill, [34] draw list, [35] copy
//   copy: word 2 [31:0] from, word 3 [31:0] to (bytes, 8-aligned), word 5 [9:0] words a row (a multiple
//         of 64, at most 512), [25:16] rows; word 6 [47:32] stride from, [63:48] stride to
//         word 1 [36]: "from" is a depth buffer, and "to" becomes the texture Dolphin makes of it with copy format
//         RG8 (Z16R) read back as IA8: red, green and blue are depth bits 23:16, alpha is bits 15:8.
//         The list after it must have word 5 [48] clear, or it may find old texels in the cache.
//         word 1 [37]: "from" is a colour picture, and "to" becomes the texture Dolphin makes of it. [38] half size (the
//         mean of 2x2 pixels), [39] RGB565 (else RGBA8), [40] the picture has 8 bits a channel (else 6).
//         Then word 5 [41:32] is the words a row to write (a multiple of 64) and [25:16] the rows to write.
//   word 2 (ARM)  fill rectangle: x0 [11:0], y0 [27:16], x1 [43:32], y1 [59:48] (x even, end exclusive)
//   word 3 (ARM)  [31:0] fill colour, as stored in memory
//   word 4 (FPGA) [31:0] last command done, [63:32] heartbeat (counts every poll)
//   word 5 (ARM)  draw list: [31:0] triangle list address (bytes), [47:32] triangle count (1..512)
//                 [48] the cached texels are still good (no texture memory was used again since the last list)
//   word 6 (ARM)  draw target: [31:0] address (bytes), [47:32] stride (bytes), [55:48] tiles across, [63:56] tiles down
//   word 7 (ARM)  [31:0] clear colour, [55:32] clear depth
//   word 8 (FPGA) last command: [31:0] clock cycles at 100 MHz, [63:32] pixels written
//   word 11 (FPGA) last command, in units of 256 clocks: [15:0] drawing, [31:16] waiting for textures,
//                  [47:32] loading tiles, [63:48] storing tiles
//   word 12 (FPGA) last command: [31:0] texture lookups, [63:32] cache misses
//   word 13 (FPGA) last command: [31:0] clocks times texture reads under way (over the misses: how long one takes),
//                  [63:32] clocks loading the triangle records
//   word 14 (FPGA) last command: [31:0] triangles drawn, counted once for each tile, [63:32] clocks emptying the cache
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
//       [58] textured (else the texel is all ones)
//   w17..w19 q, dq/dx, dq/dy   w20..w22 s, ds/dx, ds/dy   w23..w25 t, dt/dx, dt/dy   (16 fraction bits)
//       texel u = (s >> 16) / (q >> 16) with 8 fraction bits, and the same for v; q >> 16 must be 1..2^31-1
//   w26 alpha test and blending: [2:0] compare 0, [10:3] reference 0, [13:11] compare 1, [21:14] reference 1,
//       [23:22] how they join (and, or, xor, xnor), [24] alpha test on, [27:25] source factor,
//       [30:28] destination factor (GX order), [31] blending on, [32] subtract
//   w27 shading (TEV) stage: [23:0] colour combiner, [47:24] alpha combiner (GX register layout),
//       [55:48] vertex colour swap, [63:56] texel swap (2 bits a channel, R first)
//   w28 [31:0] konst colour, [32] first stage, [33] last stage, [34] depth is tested before alpha,
//       [35] keep the old alpha, [36] keep the old colour, [37] write a fixed alpha, [45:38] that alpha
//   w29..w31 the four shading registers (PREV, C0, C1, C2; R G B A; 11 bits signed each) before the first stage
// A triangle with several shading stages is several records in a row in the same list; the registers of each
// pixel stay on the chip between them, and only the last one touches colour and depth.
// The picture is drawn in 32x32 tiles kept on the chip, then written out. Pixels are R,G,B,A bytes.

module cmdproc
(
	input             clk,
	input             reset,

	output     [28:0] ddr_addr,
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

// Every access stays between 0x20000000 and 0x3fffffff, the half of the memory Linux does not use,
// so that not even a bad command can reach Linux's memory or addresses that do not exist.
reg [28:0] addr_r;
assign ddr_addr = {3'b001, addr_r[25:0]};
reg first;      // no poll yet: a command that is there already is an earlier run's, so not to be done
localparam [31:0] MAGIC = 32'h47434457;  // "GCDW"
localparam [28:0] CTRL = 29'h06000000;   // 0x30000000 >> 3
localparam DIVL = 24;                    // divider pipeline length

localparam S_WAIT = 0, S_RD = 1, S_RDATA = 2, S_CHECK = 3, S_FILLSET = 4, S_FILL = 5,
           S_REPORT = 6, S_RPT2 = 7, S_RPT3 = 8, S_RPT4 = 9,
           S_LOADRD = 10, S_LOADDATA = 11, S_CLEAR = 12, S_SCANA = 13, S_SCANW = 14, S_SCANB = 15,
           S_TRILOAD = 16, S_RASTER = 17, S_DRAIN = 18, S_OUTPRE = 19, S_OUTSTART = 20, S_OUTRUN = 21,
           S_NEXTTILE = 22, S_TAGCLR = 23, S_ROWSCAN = 24, S_TILESCAN = 25, S_TLOAD = 26, S_CPRD = 27, S_CPW0 = 28, S_CPW1 = 29, S_CPW2 = 30, S_RPTA = 31, S_RPTB = 32, S_CPDR = 33;

reg  [5:0] st;
reg [23:0] k_rast, k_stall, k_load, k_out;   // where the time went, for the ARM
reg [31:0] k_look, k_miss, k_occ, k_recs, k_tris, k_flush;
reg  [1:0] rpt_n;
reg        tags_ok;     // the cache's tags have been cleared since the core started
reg  [9:0] ciss, crcv, cidx, cwcnt;
reg  [5:0] cwbeat;
reg [31:0] csrc, cdst, cwaddr;
reg  [9:0] crow;
reg        czt;         // this copy turns depth into texels
wire [63:0] cp_in = czt ? {ddr_dout[47:40], {3{ddr_dout[55:48]}}, ddr_dout[15:8], {3{ddr_dout[23:16]}}} : ddr_dout;
// The same for colour. Half size: the first of two rows is kept as sums of two neighbours, and the second is added to it as it
// comes in. A sum of four 6-bit values s becomes 8 bits as s + (s >> 6), and one of 8-bit values as s >> 2, as in Dolphin.
reg        cco, chalf, c565, cc8, cph;
reg  [9:0] cwn;
reg  [2:0] cdr;
function [31:0] ctex(input [31:0] v);   // the texel of an 8-bit colour
	ctex = c565 ? {8'hff, v[23:19], v[23:21], v[15:10], v[15:14], v[7:3], v[7:5]} : {cc8 ? 8'hff : v[31:24], v[23:0]};
endfunction
function [31:0] cwide(input [31:0] v);  // 6 bits a channel to 8
	cwide = cc8 ? v : {v[31:26], v[31:30], v[23:18], v[23:22], v[15:10], v[15:14], v[7:2], v[7:6]};
endfunction
function [8:0] cadd(input [7:0] a, input [7:0] b);
	cadd = cc8 ? {1'b0, a} + {1'b0, b} : {3'd0, a[7:2]} + {3'd0, b[7:2]};
endfunction
function [7:0] cmean(input [9:0] v);
	cmean = cc8 ? v[9:2] : v[7:0] + {6'd0, v[7:6]};
endfunction
wire [35:0] chs = {cadd(ddr_dout[31:24], ddr_dout[63:56]), cadd(ddr_dout[23:16], ddr_dout[55:48]),
                   cadd(ddr_dout[15:8], ddr_dout[47:40]), cadd(ddr_dout[7:0], ddr_dout[39:32])};
wire [63:0] cc_in = chalf ? {28'd0, chs} : {ctex(cwide(ddr_dout[63:32])), ctex(cwide(ddr_dout[31:0]))};
reg         p1v, p2v, p3v, p4v;
reg   [9:0] p1i, p2i, p3i, p4i;
reg  [63:0] p4t;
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
	tri_q <= tri_mem[(st == S_CPW0 || st == S_CPW1 || st == S_CPW2) ? {4'd0, cidx_n} :
	                 (st == S_CPRD || st == S_CPDR) ? {4'd0, p1i} : tri_ra];
end
reg  [35:0] p1h, p2h;
reg  [39:0] p3s;
always @(posedge clk) begin
	p1v <= (st == S_CPRD) && ddr_dout_ready && chalf && cph;
	p1i <= crcv; p1h <= chs;
	p2v <= p1v; p2i <= p1i; p2h <= p1h;        // the first row's sums are in tri_q now
	p3v <= p2v; p3i <= p2i;
	p3s <= {{1'b0, p2h[35:27]} + {1'b0, tri_q[35:27]}, {1'b0, p2h[26:18]} + {1'b0, tri_q[26:18]},
	        {1'b0, p2h[17:9]} + {1'b0, tri_q[17:9]}, {1'b0, p2h[8:0]} + {1'b0, tri_q[8:0]}};
	p4v <= p3v && p3i[0]; p4i <= p3i;
	if (p3v) p4t <= {ctex({cmean(p3s[39:30]), cmean(p3s[29:20]), cmean(p3s[19:10]), cmean(p3s[9:0])}), p4t[63:32]};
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
reg [63:0] tc_mem [0:16383];
reg [17:0] tg_mem [0:4095];    // [17] valid, [16:0] line address bits 26:10
reg  [11:0] tg_wa;               // for emptying the cache
reg        tg_we;
reg [63:0] tc_q;
reg [17:0] tg_q;
// Texels are looked up in two steps. The tags are checked early, and a miss asks for its line and claims the tag
// at once; the pixel then waits in a queue. Its line goes into the cache only when the pixel is at the head of
// the queue, so pixels before it still find the old line. Up to 32 lines are under way at a time, and pixels go
// on through the tag check meanwhile.
reg        vt4, vt5;
reg        tmode;               // this triangle has a texture
reg [28:0] wa3, wa4;
reg [25:0] ln5;                 // line of the pixel before T4's
reg        tm4, sa4, se4, sb4, sf4;
wire       hit4 = !tmode || (sa4 ? se4 : sb4 ? sf4 : tm4);   // the newest pixel with the same tag decides
reg        run;
wire       miss4 = run && vt4 && !hit4;
wire [28:0] wa3_n;
always @(posedge clk) begin
	if (tg_we) tg_mem[tg_wa] <= 18'd0;
	else if (miss4) tg_mem[wa4[14:3]] <= {1'b1, wa4[28:12]};
	if (run) tg_q <= tg_mem[wa3_n[14:3]];
end
// lines to ask for
reg [25:0] mq_mem [0:31];
reg  [5:0] mq_wp, mq_rp;
wire       mq_any = mq_wp != mq_rp;
wire [25:0] mq_q = mq_mem[mq_rp[4:0]];
always @(posedge clk) if (miss4) mq_mem[mq_wp[4:0]] <= wa4[28:3];
// lines that have arrived
reg [63:0] rq_mem [0:127];
reg [63:0] rq_wd, rq_q;
reg  [7:0] rq_wp, rq_rp;
reg        rq_we, rq_v;
// The triangle on its way: registers change in three steps after ld_take, which are the position and slopes at once, the texture
// 28 steps of the front part later (the old triangle's last pixel is past the tag check then, the new one's first has not
// reached the wrap), and the back part once all the old triangle's pixels have been through it.
reg        tpend, bpend;  // texture, back part still to change
reg  [4:0] tj;            // steps since ld_take
reg        ttog, btog;    // which of two triangles in turn the tag check and the back part are at
reg  [4:0] bidle;         // clocks since a pixel went into the back part (it needs 16 at most)
reg [31:0] m_tbase;
reg [10:0] m_twm, m_thm;
reg  [1:0] m_twrs, m_twrt;
reg        m_tmode;
reg  [7:0] m_flags;
reg [63:0] m_w26, m_w27, m_w28;
reg [175:0] m_tcon;
// pixels waiting for their texel: {miss, texel address, what goes with the pixel}
localparam QW = 1 + 15 + 67;  // (and the triangle, one of two in turn, on top)
reg [QW:0] pq_mem [0:63];
reg [QW:0] pq_q, pq_wd;
reg  [6:0] pq_wp, pq_rp;
reg        pq_we, pq_v;
reg  [2:0] fc;                  // words of the head's line put into the cache
wire       pq_miss = pq_q[QW-1];
wire [14:0] pq_wa = pq_q[QW-2 -: 15];
wire       fill = pq_v && pq_miss && !fc[2] && rq_v;
wire       pop = pq_v && pq_q[QW] == btog && (!pq_miss || fc[2]);
wire [7:0] rq_rpn = rq_rp + fill;
wire [6:0] pq_rpn = pq_rp + pop;
reg  [6:0] pq_n;                // pixels in the queue
reg  [5:0] ml_n;                // lines asked for and not yet used up
wire       pq_empty = pq_n == 0 && !pq_we;
always @(posedge clk) begin
	if (rq_we) rq_mem[rq_wp[6:0]] <= rq_wd;
	rq_q <= rq_mem[rq_rpn[6:0]];
	if (pq_we) pq_mem[pq_wp[5:0]] <= pq_wd;
	pq_q <= pq_mem[pq_rpn[5:0]];
	if (fill) tc_mem[{pq_wa[14:3], fc[1:0]}] <= rq_q;
	tc_q <= tc_mem[pq_wa[14:1]];
end

// ---------------------------------------------------------------- draw list state
reg  [8:0] ntri, t;
reg  [4:0] lw;          // word within a triangle while loading
reg  [9:0] rqn;         // records asked for
reg [28:0] rq_ad;       // address of the next one
reg        rq_go;       // there is a next one, and room for it
reg  [5:0] li;          // counter while reading a triangle from the chip memory
wire [4:0] lword = li[4:0] - 5'd1;   // word arriving now
reg  [7:0] tx, ty, ntx, nty;
reg [12:0] clr;
reg  [5:0] drain;
reg  [9:0] ri, nrow, ntl;
reg  [6:0] ly0, ly1;    // first and last row of tiles that this list's triangles touch
reg  [6:0] rx0, rx1_;   // first and last tile that this row's triangles touch
reg        rowout;      // this row of tiles is outside of them
reg        rv1, rv2, sv1, sv2, sv3, sv4;
reg  [8:0] ri1, ri2, si3, si4;
reg  [8:0] k;
reg [31:0] toff, tilebase, zdelta;
reg [31:0] tileadr;     // where this tile starts, and the scan's last step: both steady by the end of a scan
reg  [9:0] nrow4;
reg  [9:0] lrcv;        // words received while loading a tile: {depth, row, word}
reg  [4:0] tlo, thi;    // first and last row that this tile's triangles may draw on
reg        tuc, tuz;    // one of them writes colour, uses depth
reg  [1:0] lph;         // tile load: 0..2 working out the addresses, 3 loading
reg        lip, lidone; // asking for depth rows; all asked for
reg  [4:0] lirow;       // row being asked for
(* multstyle = "logic" *) reg [20:0] lofs;
reg [31:0] lzaddr;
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
wire signed [63:0] tc0 = ec0 + kp0, tc1 = ec1 + kp1, tc2 = ec2 + kp2;   // best pixel of this group
wire signed [63:0] tn0 = ec0 + kn0, tn1 = ec1 + kn1, tn2 = ec2 + kn2;   // best pixel of the next group
wire cand_cur = !tc0[63] && !tc1[63] && !tc2[63];
wire cand_next = !tn0[63] && !tn1[63] && !tn2[63];
wire issue_now = issuing || cand_cur;
reg        zen, zwr, cwr;
reg  [2:0] zfn;
reg [31:0] tbase;
reg [10:0] twm, thm;
reg  [1:0] twrs, twrt;
reg [23:0] tcc, tac;
reg  [7:0] trsw, ttsw;
reg [31:0] tkon;
reg        tfirst, tlast, tearly, akeep, ckeep, afix;
reg  [7:0] afixv;
reg [175:0] tcon;
reg  [2:0] acmp0, acmp1, bsf, bdf;
reg  [7:0] aref0, aref1;
reg  [1:0] alog;
reg        aon, bon, bsub;


// The next triangle: its words arrive here while the present one is drawn.
reg signed [63:0] n_C0, n_C1, n_C2, n_Z0, n_DZX, n_DZY, n_Q0, n_DQX, n_DQY, n_S0, n_DSX, n_DSY, n_T0, n_DTX, n_DTY;
reg signed [31:0] n_A0, n_B0, n_A1, n_B1, n_A2, n_B2, n_CR, n_CG, n_CB, n_CA, n_DRX, n_DGX, n_DBX, n_DAX, n_DRY, n_DGY, n_DBY, n_DAY;
reg signed [63:0] n_er0, n_er1, n_er2, n_k4_0, n_k4_1, n_k4_2, n_kp0, n_kp1, n_kp2, n_kn0, n_kn1, n_kn2;
reg [11:0] n_bx0, n_by0, n_gx0, n_gx1, n_gy1, n_py, n_bend;
reg [31:0] n_tbase;
reg [10:0] n_twm, n_thm;
reg  [1:0] n_twrs, n_twrt;
reg        n_tmode;
reg  [7:0] n_flags;       // {cwr, zwr, zfn, zen}
reg [63:0] n_w26, n_w27, n_w28;
reg [175:0] n_tcon;
reg        btmode;        // tmode for the back part
reg  [2:0] ls;            // loader: 0 nothing to do, 1..3 reading the tile's list, 4 the words
reg        ld_rdy;        // the next triangle is complete
reg  [8:0] ldk, lt;
reg        kmore;         // the present triangle is not the tile's last
reg        n_mon;
reg  [3:0] n_mcnt;
// word 6 last: its flags belong to the back part, which may still need the ones before
function [4:0] wseq(input [4:0] i);
	wseq = i < 5'd6 ? i : i == 5'd31 ? 5'd6 : i + 5'd1;
endfunction
wire ld_take = ld_rdy && !tpend && !bpend && (st == S_SCANA || (st == S_DRAIN && drain >= 6'd5 && drain <= 6'd36 && kmore));
wire [8:0] k_take = st == S_SCANA ? 9'd0 : k + 9'd1;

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

// stage T1: wrap; T2: address; T3: cache read; T4: hit known, from registers since it stops everything
reg        vt1, vt2, vt3;
reg [PW-2:0] pt1, pt2, pt3, pt4;
reg [10:0] ui1, vi1;
reg [21:0] lin2;
wire       tex_on = btmode;
assign wa3_n = tbase[31:2] + lin2;
// after the queue: the texel is read, then registered
reg        vtx, vty;
reg        wtx, wty;
reg [66:0] ptx, pty;
reg [63:0] tcy;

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
wire zdraw = vb2 && inb2 && (apass || tearly) && zpass;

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
wire [31:0] bmix = !bon ? s6 :
	{bsum(s6[31:24], d6[31:24], ps6[31:24], pd6[31:24]), bsum(s6[23:16], d6[23:16], ps6[23:16], pd6[23:16]),
	 bsum(s6[15:8], d6[15:8], ps6[15:8], pd6[15:8]), bsum(s6[7:0], d6[7:0], ps6[7:0], pd6[7:0])};
wire [31:0] bcol = {akeep ? d6[31:24] : afix ? afixv : bmix[31:24], ckeep ? d6[23:0] : bmix[23:0]};


always @(posedge clk) begin
	if (fq_push) begin
		fq_x[fq_wp] <= px; fq_y[fq_wp] <= py;
		fq_wp <= fq_wp + 1'd1;
	end
	if (fq_pop) fq_rp <= fq_rp + 1'd1;
	fq_n <= fq_n + fq_push - fq_pop;
	if (reset) begin fq_wp <= 0; fq_rp <= 0; fq_n <= 0; end
end

wire [31:0] texel = !tex_on ? 32'hFFFFFFFF : wty ? tcy[63:32] : tcy[31:0];
wire [31:0] cvt = pty[31:0];

// ---------------------------------------------------------------- shading (one TEV stage a pass)
function [31:0] swap4(input [31:0] c, input [7:0] sw);
	swap4 = {c[8*sw[7:6] +: 8], c[8*sw[5:4] +: 8], c[8*sw[3:2] +: 8], c[8*sw[1:0] +: 8]};
endfunction
// one channel of a colour argument, 11 bits signed; ch 0..2 is R, G, B
function [10:0] carg(input [3:0] sel, input [1:0] ch, input [175:0] r, input [31:0] tx, input [31:0] ra, input [31:0] ko);
	case (sel)
		0:  carg = r[11*ch +: 11];
		1:  carg = r[33 +: 11];
		2:  carg = r[44 + 11*ch +: 11];
		3:  carg = r[77 +: 11];
		4:  carg = r[88 + 11*ch +: 11];
		5:  carg = r[121 +: 11];
		6:  carg = r[132 + 11*ch +: 11];
		7:  carg = r[165 +: 11];
		8:  carg = {3'd0, tx[8*ch +: 8]};
		9:  carg = {3'd0, tx[31:24]};
		10: carg = {3'd0, ra[8*ch +: 8]};
		11: carg = {3'd0, ra[31:24]};
		12: carg = 11'd255;
		13: carg = 11'd128;
		14: carg = {3'd0, ko[8*ch +: 8]};
		default: carg = 11'd0;
	endcase
endfunction
function [10:0] aarg(input [2:0] sel, input [175:0] r, input [31:0] tx, input [31:0] ra, input [31:0] ko);
	case (sel)
		0: aarg = r[33 +: 11];
		1: aarg = r[77 +: 11];
		2: aarg = r[121 +: 11];
		3: aarg = r[165 +: 11];
		4: aarg = {3'd0, tx[31:24]};
		5: aarg = {3'd0, ra[31:24]};
		6: aarg = {3'd0, ko[31:24]};
		default: aarg = 11'd0;
	endcase
endfunction

reg [175:0] tv_mem [0:1023];     // shading registers of each pixel of the tile
reg [175:0] tv_q, tv_wd;
reg   [9:0] tv_wa;
reg         tv_we;
always @(posedge clk) begin
	if (tv_we) tv_mem[tv_wa] <= tv_wd;
	tv_q <= tv_mem[{pty[64:56], pty[65]}];
end

reg         vn1, vn2, vn3, vn4, vn5, vn6;
reg  [34:0] qn1, qn2, qn3, qn4, qn5, qn6;       // {inside, odd, address, depth}
reg [175:0] rn2, rn3, rn4, rn5, rn6;
reg  [31:0] txl1, ras1;
wire [175:0] rn1 = tfirst ? tcon : tv_q;
reg  [10:0] ia [0:3], ib [0:3], ic [0:3];
reg signed [10:0] id2 [0:3], id3 [0:3], id4 [0:3], id5 [0:3];
reg   [7:0] ia3 [0:3], ia4 [0:3], ic3 [0:3], ic4 [0:3], ic5 [0:3];
reg signed  [9:0] idf [0:3], icp [0:3];
reg signed [19:0] ipr [0:3];
reg signed [20:0] it5 [0:3];
reg signed [13:0] ibd [0:3];
reg signed [14:0] ir6 [0:3];
reg         ccmp3, acmp3, ccmp4, acmp4, ccmp5, acmp5;   // compare results (R8, GR16, BGR24; and alpha)
reg   [2:0] cch3, cch4, cch5;                           // compare results channel by channel
// combiner settings
wire        cisc = tcc[17:16] == 2'd3, aisc = tac[17:16] == 2'd3;
function signed [10:0] bias11(input [1:0] b);
	bias11 = b == 2'd1 ? 11'sd128 : b == 2'd2 ? -11'sd128 : 11'sd0;
endfunction
function [1:0] lsh(input [1:0] sc);
	lsh = sc == 2'd1 ? 2'd1 : sc == 2'd2 ? 2'd2 : 2'd0;
endfunction
function signed [10:0] tclamp(input signed [14:0] v, input c8);
	if (c8) tclamp = v < 0 ? 11'sd0 : v > 255 ? 11'sd255 : v[10:0];
	else    tclamp = v < -1024 ? -11'sd1024 : v > 1023 ? 11'sd1023 : v[10:0];
endfunction
function cmpop(input eq, input [23:0] a, input [23:0] b);
	cmpop = eq ? a == b : a > b;
endfunction
function cmpsel(input [1:0] m, input eq, input [23:0] a, input [23:0] b);
	case (m)
		0: cmpsel = cmpop(eq, {16'd0, a[7:0]}, {16'd0, b[7:0]});
		1: cmpsel = cmpop(eq, {8'd0, a[15:0]}, {8'd0, b[15:0]});
		default: cmpsel = cmpop(eq, a, b);
	endcase
endfunction
wire [23:0] ca24 = {ia[2][7:0], ia[1][7:0], ia[0][7:0]}, cb24 = {ib[2][7:0], ib[1][7:0], ib[0][7:0]};
integer ni;
always @(posedge clk) begin
	// 1: the texel and the vertex colour, swapped; the registers arrive
	vn1 <= vty;
	qn1 <= {pty[66], pty[65], pty[64:56], pty[55:32]};
	txl1 <= swap4(texel, ttsw);
	ras1 <= swap4(cvt, trsw);
	// 2: pick the arguments
	vn2 <= vn1; qn2 <= qn1; rn2 <= rn1;
	for (ni = 0; ni < 3; ni = ni + 1) begin
		ia[ni] <= carg(tcc[15:12], ni[1:0], rn1, txl1, ras1, tkon);
		ib[ni] <= carg(tcc[11:8],  ni[1:0], rn1, txl1, ras1, tkon);
		ic[ni] <= carg(tcc[7:4],   ni[1:0], rn1, txl1, ras1, tkon);
		id2[ni] <= carg(tcc[3:0],  ni[1:0], rn1, txl1, ras1, tkon);
	end
	ia[3] <= aarg(tac[15:13], rn1, txl1, ras1, tkon);
	ib[3] <= aarg(tac[12:10], rn1, txl1, ras1, tkon);
	ic[3] <= aarg(tac[9:7],   rn1, txl1, ras1, tkon);
	id2[3] <= aarg(tac[6:4],  rn1, txl1, ras1, tkon);
	// 3: differences and compares
	vn3 <= vn2; qn3 <= qn2; rn3 <= rn2;
	for (ni = 0; ni < 4; ni = ni + 1) begin
		idf[ni] <= $signed({2'b0, ib[ni][7:0]}) - $signed({2'b0, ia[ni][7:0]});
		icp[ni] <= {2'b0, ic[ni][7:0]} + ic[ni][7];
		ia3[ni] <= ia[ni][7:0]; ic3[ni] <= ic[ni][7:0]; id3[ni] <= id2[ni];
	end
	ccmp3 <= cmpsel(tcc[21:20], tcc[18], ca24, cb24);
	for (ni = 0; ni < 3; ni = ni + 1)
		cch3[ni] <= cmpop(tcc[18], {16'd0, ia[ni][7:0]}, {16'd0, ib[ni][7:0]});
	acmp3 <= tac[21:20] == 2'd3 ? cmpop(tac[18], {16'd0, ia[3][7:0]}, {16'd0, ib[3][7:0]})
	                            : cmpsel(tac[21:20], tac[18], ca24, cb24);
	// 4: products
	vn4 <= vn3; qn4 <= qn3; rn4 <= rn3; ccmp4 <= ccmp3; acmp4 <= acmp3; cch4 <= cch3;
	for (ni = 0; ni < 4; ni = ni + 1) begin
		ipr[ni] <= idf[ni] * icp[ni];
		ia4[ni] <= ia3[ni]; ic4[ni] <= ic3[ni]; id4[ni] <= id3[ni];
	end
	// 5: the blend of a and b, scaled and rounded; d with its bias, scaled
	vn5 <= vn4; qn5 <= qn4; rn5 <= rn4; ccmp5 <= ccmp4; acmp5 <= acmp4; cch5 <= cch4;
	for (ni = 0; ni < 4; ni = ni + 1) begin
		ic5[ni] <= ic4[ni]; id5[ni] <= id4[ni];
	end
	for (ni = 0; ni < 3; ni = ni + 1) begin
		it5[ni] <= (($signed({5'd0, ia4[ni], 8'd0}) + ipr[ni]) <<< lsh(tcc[21:20])) +
		           (tcc[21:20] == 2'd3 ? 21'sd0 : tcc[18] ? 21'sd127 : 21'sd128);
		ibd[ni] <= (id4[ni] + bias11(tcc[17:16])) <<< lsh(tcc[21:20]);
	end
	it5[3] <= (($signed({5'd0, ia4[3], 8'd0}) + ipr[3]) <<< lsh(tac[21:20])) +
	          (tac[21:20] == 2'd3 ? 21'sd0 : tac[18] ? 21'sd127 : 21'sd128);
	ibd[3] <= (id4[3] + bias11(tac[17:16])) <<< lsh(tac[21:20]);
	// 6: the sum
	vn6 <= vn5; qn6 <= qn5; rn6 <= rn5;
	for (ni = 0; ni < 3; ni = ni + 1)
		ir6[ni] <= cisc ? id5[ni] + $signed({7'd0, (tcc[21:20] == 2'd3 ? cch5[ni] : ccmp5) ? ic5[ni] : 8'd0}) :
		           (ibd[ni] + (tcc[18] ? -(it5[ni] >>> 8) : (it5[ni] >>> 8))) >>> (tcc[21:20] == 2'd3);
	ir6[3] <= aisc ? id5[3] + $signed({7'd0, acmp5 ? ic5[3] : 8'd0}) :
	          (ibd[3] + ((tac[18] ? -it5[3] : it5[3]) >>> 8)) >>> (tac[21:20] == 2'd3);
	if (reset) begin vn1 <= 0; vn2 <= 0; vn3 <= 0; vn4 <= 0; vn5 <= 0; vn6 <= 0; end
end
// 7: clamp; the registers go back to the tile, the colour goes on to the depth and alpha tests
wire signed [10:0] or7 = tclamp(ir6[0], tcc[19]), og7 = tclamp(ir6[1], tcc[19]), ob7 = tclamp(ir6[2], tcc[19]);
wire signed [10:0] oa7 = tclamp(ir6[3], tac[19]);
reg [175:0] rn7;
reg   [3:0] cwhich, awhich;          // which register this stage writes, one bit each; steady during a triangle
integer     rgi;
always @(posedge clk) begin
	cwhich <= 4'd1 << tcc[23:22];
	awhich <= 4'd1 << tac[23:22];
end
always @* begin
	rn7 = rn6;
	for (rgi = 0; rgi < 4; rgi = rgi + 1) begin
		if (cwhich[rgi]) rn7[44*rgi +: 33] = {ob7, og7, or7};
		if (awhich[rgi]) rn7[44*rgi + 33 +: 11] = oa7;
	end
end
always @(posedge clk) begin
	tv_we <= vn6 && !tlast;
	tv_wa <= {qn6[32:24], qn6[33]};
	tv_wd <= rn7;
end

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
		// T4
		vt4 <= vt3; pt4 <= pt3;
		wa4 <= wa3;
		tm4 <= tg_q == {1'b1, wa3[28:12]};
		// the two pixels before, whose tags the read above came too early for
		sa4 <= vt4 && wa3[14:3] == wa4[14:3]; se4 <= wa3[28:15] == wa4[28:15];
		sb4 <= vt5 && wa3[14:3] == ln5[11:0];  sf4 <= wa3[28:15] == ln5[25:12];
		vt5 <= vt4; ln5 <= wa4[28:3];
	end
	// into the queue; the pixels and lines on their way are counted, with room for the few still coming
	pq_we <= run && vt4;
	pq_wd <= {ttog, !hit4, wa4[14:0], pt4};
	run <= pq_n < 7'd56 && ml_n < 6'd26;
	if (miss4) mq_wp <= mq_wp + 1'd1;
	if (pq_we) pq_wp <= pq_wp + 1'd1;
	pq_n <= pq_n + (run && vt4) - pop;
	ml_n <= ml_n + miss4 - (pop && pq_miss);
	rq_we <= ddr_dout_ready && (st == S_RASTER || st == S_DRAIN);
	rq_wd <= ddr_dout;
	if (rq_we) rq_wp <= rq_wp + 1'd1;
	rq_rp <= rq_rpn;
	rq_v <= rq_rpn != rq_wp;
	pq_rp <= pq_rpn;
	pq_v <= pq_rpn != pq_wp;
	fc <= pop ? 3'd0 : fc + fill;
	vtx <= pop; ptx <= pq_q[66:0]; wtx <= pq_wa[0];
	vty <= vtx; pty <= ptx; wty <= wtx; tcy <= tc_q;
	if (reset) begin
		run <= 0; mq_wp <= 0; pq_we <= 0; pq_wp <= 0; pq_rp <= 0; pq_v <= 0; pq_n <= 0; ml_n <= 0;
		rq_we <= 0; rq_wp <= 0; rq_rp <= 0; rq_v <= 0; fc <= 0; vtx <= 0; vty <= 0; vt5 <= 0;
	end

	// back stage 1: the shaded pixel; only a triangle's last stage goes further
	vb1 <= vn6;
	inb1 <= qn6[34] && tlast;
	ob1 <= qn6[33];
	ab1 <= qn6[32:24];
	zb1 <= qn6[23:0];
	cb1 <= {oa7[7:0], ob7[7:0], og7[7:0], or7[7:0]};
	// back stage 2: old depth arrives; write on the next clock
	vb2 <= vb1; inb2 <= inb1; ob2 <= ob1; ab2 <= ab1; zb2 <= zb1; cb2 <= cb1;
	// back stage 3: the old colour arrives for blending
	vb3 <= draw && cwr; ob3 <= ob2; ab3 <= ab2; cb3 <= cb2;
	if (reset) begin
		v1 <= 0; v2 <= 0; v3 <= 0; v4 <= 0; vt1 <= 0; vt2 <= 0; vt3 <= 0; vt4 <= 0;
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
// rows of the tile that differ from memory: all after a clear, else those drawn on
reg [31:0] cdirty, zdirty;
wire [31:0] odirty = owhich ? zdirty : cdirty;
reg        odn;          // the row after this one is to be written too (steady long before the row ends)
wire       zwrite = zdraw && zen && zwr;
always @(posedge clk) begin
	odn <= orow != 5'd31 && odirty[orow + 5'd1];
	if (st == S_CLEAR) begin cdirty <= 32'hFFFFFFFF; zdirty <= 32'hFFFFFFFF; end
	else if (st == S_TLOAD) begin cdirty <= 0; zdirty <= 0; end
	else begin
		if (vb6) cdirty[ab6[8:4]] <= 1'b1;
		if (zwrite) zdirty[ab2[8:4]] <= 1'b1;
	end
end
assign out_ra = (st == S_OUTPRE) ? {orow, 4'd0} : (oacc || st == S_OUTSTART) ? out_idx + 1'd1 : out_idx;

reg  [5:0] infl;         // texture lines asked for and not yet arrived
reg  [1:0] ibt;

// ---------------------------------------------------------------- main state machine
always @(posedge clk) begin
	tri_we <= 0;
	bb_we <= 0;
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
		ze_we <= zdraw && zen && zwr && !ob2;
		zo_we <= zdraw && zen && zwr &&  ob2;
	end
	if (vb6) pixels <= pixels + 1'd1;

	if (st != S_WAIT && st != S_RD && st != S_RDATA && st != S_CHECK && st != S_REPORT && st != S_RPTA && st != S_RPTB &&
	    st != S_RPT2 && st != S_RPT3 && st != S_RPT4) cycles <= cycles + 1'd1;
	if (st == S_RASTER || st == S_DRAIN) begin
		if (pq_v && !pop) k_stall <= k_stall + 1'd1;
		else k_rast <= k_rast + 1'd1;
	end
	if (st == S_TLOAD) k_load <= k_load + 1'd1;
	if (cout) k_out <= k_out + 1'd1;
	// (the last command's numbers stay until the next one, so the ARM may read them late)
	if (st == S_CHECK && w0[31:0] != done_seq) begin
		k_rast <= 0; k_stall <= 0; k_load <= 0; k_out <= 0;
		k_look <= 0; k_miss <= 0; k_occ <= 0; k_recs <= 0; k_tris <= 0; k_flush <= 0;
	end
	else begin
		if (vt4 && run && tex_on) k_look <= k_look + 1'd1;
		if (miss4) k_miss <= k_miss + 1'd1;
		k_occ <= k_occ + infl;
		if (st == S_LOADRD || st == S_LOADDATA) k_recs <= k_recs + 1'd1;
		if (ld_take) k_tris <= k_tris + 1'd1;
		if (st == S_TAGCLR) k_flush <= k_flush + 1'd1;
	end

	// texture lines: asked for as they are missed, without waiting for the ones before
	if (st == S_RASTER || st == S_DRAIN) begin
		if (!ddr_rd || !ddr_busy) begin
			ddr_rd <= mq_any;
			if (mq_any) begin
				addr_r <= {1'b0, mq_q, 2'b00};
				ddr_burst <= 8'd4;
				mq_rp <= mq_rp + 1'd1;
			end
		end
		if (ddr_dout_ready) ibt <= ibt + 1'd1;
		infl <= infl + (ddr_rd && !ddr_busy) - (ddr_dout_ready && ibt == 2'd3);
	end

	if (reset) begin
		st <= S_WAIT;
		mq_rp <= 0; infl <= 0; ibt <= 0;
		ddr_rd <= 0;
		ddr_we <= 0;
		fb_en <= 0;
		fb_base <= 32'h30100000;
		fb_width <= 12'd640;
		fb_height <= 12'd480;
		fb_stride <= 14'd2560;
		done_seq <= 0;
		first <= 1;
		tags_ok <= 0;
		beat <= 0;
		timer <= 0;
		cycles <= 0;
		pixels <= 0;
	end
	else case (st)
		S_WAIT: begin
			timer <= timer + 1'd1;
			if (&timer[9:0]) begin
				addr_r <= CTRL;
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
			fb_en <= w1[32] && w0[63:32] == MAGIC;
			fb_width <= w10[11:0] != 0 ? w10[11:0] : 12'd640;
			fb_height <= w10[27:16] != 0 ? w10[27:16] : 12'd480;
			fb_stride <= w10[45:32] != 0 ? w10[45:32] : 14'd2560;
			beat <= beat + 1'd1;
			if (w0[31:0] != done_seq) begin cycles <= 0; pixels <= 0; end
			first <= 0;
			if (w0[63:32] != MAGIC) st <= S_REPORT;
			else if (first) begin
				done_seq <= w0[31:0];
				st <= S_REPORT;
			end
			else if (w0[31:0] != done_seq && w1[34] && w5[47:32] != 0 && w5[47:32] <= 16'd512 &&
			    w6[55:48] != 0 && w6[63:56] != 0) begin
				ntri <= w5[40:32] - 1'd1;   // index of the last triangle
				t <= 0;
				tx <= 0; ty <= 0;
				ntx <= w6[55:48]; nty <= w6[63:56];
				toff <= 0;
				zdelta <= w9[31:0] - w6[31:0];
				clr <= 0;
				st <= (w5[48] && tags_ok) ? S_LOADRD : S_TAGCLR;
			end
			else if (w0[31:0] != done_seq && w1[35] && w5[9:0] != 0 && w5[25:16] != 0) begin
				csrc <= w2[31:0]; cdst <= w3[31:0];
				crow <= 0; ciss <= 0; crcv <= 0;
				czt <= w1[36];
				cco <= w1[37]; chalf <= w1[37] && w1[38]; c565 <= w1[39]; cc8 <= w1[40];
				cph <= 0; cdr <= 0;
				cwn <= w1[37] ? w5[41:32] : w5[9:0];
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
			addr_r <= rowbase[31:3] + x[11:1];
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
			tg_wa <= clr[11:0];
				tg_we <= 1;
			clr <= clr + 1'd1;
			if (clr == 13'd4095) begin tags_ok <= 1; st <= S_LOADRD; end
		end

		S_LOADRD: begin
			lw <= 0;
			rqn <= 0;
			ly0 <= 7'h7f; ly1 <= 0;
			rq_ad <= w5[31:3];
			rq_go <= 0;
			st <= S_LOADDATA;
		end

		// the records are asked for ahead, at most 16 under way, while the earlier ones arrive
		S_LOADDATA: begin
			rq_go <= rqn <= {1'b0, ntri} && rqn - {1'b0, t} < 10'd16;
			if (ddr_rd) begin
				if (!ddr_busy) begin
					ddr_rd <= 0;
					rqn <= rqn + 1'd1;
					rq_ad <= rq_ad + 29'd32;
					rq_go <= 0;       // worked out again for the next one
				end
			end
			else if (rq_go) begin
				addr_r <= rq_ad;
				ddr_burst <= 8'd32;
				ddr_rd <= 1;
			end
			if (ddr_dout_ready) begin
				tri_wa <= {t, lw};
				tri_wd <= ddr_dout;
				tri_we <= 1;
				bb_wa <= t;
				bb_we <= (lw == 5'd6);
				lw <= lw + 1'd1;
				if (lw == 5'd6) begin
					if (ddr_dout[23:17] < ly0) ly0 <= ddr_dout[23:17];
					if (ddr_dout[47:41] > ly1) ly1 <= ddr_dout[47:41];
				end
				if (lw == 5'd31) begin
					if (t == ntri) begin
						ri <= 0; nrow <= 0; rv1 <= 0; rv2 <= 0;
						st <= S_ROWSCAN;
					end
					else t <= t + 1'd1;
				end
			end
		end

		// ---- triangles touching this row of tiles (one a clock)
		S_ROWSCAN: if (w9[32] && ri == 1 && rowout) st <= S_NEXTTILE;   // nothing in it (a clear visits every tile)
		else begin
			rowout <= ty[6:0] < ly0 || ty[6:0] > ly1;
			if (ri == 0) begin rx0 <= 7'h7f; rx1_ <= 0; end
			bb_ra <= ri[8:0];
			rv1 <= ri <= {1'b0, ntri}; ri1 <= ri[8:0];
			rv2 <= rv1; ri2 <= ri1;
			if (rv2 && sb_y0 <= tl_y1 && sb_y1 >= tl_y0) begin
				rl_wa <= nrow[8:0]; rl_wd <= ri2; rl_we <= 1;
				nrow <= nrow + 1'd1;
				if (sb_x0[11:5] < rx0) rx0 <= sb_x0[11:5];
				if (sb_x1[11:5] > rx1_) rx1_ <= sb_x1[11:5];
			end
			ri <= ri + 1'd1;
			if (ri == {1'b0, ntri} + 10'd3) begin
				tx <= w9[32] ? {1'b0, rx0} : 8'd0;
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
				if (ntl == 0) begin
					tlo <= sb_y0 > tl_y0 ? sb_y0[4:0] : 5'd0; thi <= sb_y1 < tl_y1 ? sb_y1[4:0] : 5'd31;
					tuc <= bb_q[53]; tuz <= bb_q[48];
				end
				else begin
					if (sb_y0 <= tl_y0) tlo <= 0; else if (sb_y0[4:0] < tlo) tlo <= sb_y0[4:0];
					if (sb_y1 >= tl_y1) thi <= 5'd31; else if (sb_y1[4:0] > thi) thi <= sb_y1[4:0];
					tuc <= tuc | bb_q[53]; tuz <= tuz | bb_q[48];
				end
				ntl <= ntl + 1'd1;
				if (ntl == 0)
					firstclr <= bb_q[54] && bb_q[48] && bb_q[51:49] == 3'd7 && bb_q[52] && bb_q[53] &&
					            sb_x0 <= tl_x0 && sb_x1 >= tl_x1 && sb_y0 <= tl_y0 && sb_y1 >= tl_y1;
			end
			ri <= ri + 1'd1;
			tileadr <= w6[31:0] + toff + {tx, 7'd0};
			nrow4 <= nrow + 10'd4;
			if (ri != 0 && ri == nrow4) begin
				tilebase <= tileadr;
				rowbase <= tileadr;
				k <= 0;
				clr <= 0;
				lph <= 0;
				if (ntl == 0 && w9[32]) st <= S_NEXTTILE;
				else if (ntl != 0 && firstclr) st <= S_SCANA;   // the clear covers it all
				else if (w9[32]) st <= S_TLOAD;
				else st <= S_CLEAR;
			end
		end

		// ---- bring the tile in from memory: ask for the rows needed (colour, then depth) without waiting
		S_TLOAD: case (lph)
			0: begin lofs <= w6[47:32] * tlo; lph <= 1; end
			1: begin lissaddr <= tilebase + lofs; lph <= 2; end
			2: begin
				lzaddr <= lissaddr + zdelta;
				if (!tuc) lissaddr <= lissaddr + zdelta;
				lip <= !tuc; lidone <= 0; lirow <= tlo;
				lrcv <= {!tuc, tlo, 4'd0};
				lph <= 3;
				if (!tuc && !tuz) st <= S_SCANA;
			end
			3: begin
				if (ddr_rd && !ddr_busy) begin
					lirow <= lirow + 1'd1;
					lissaddr <= lissaddr + w6[47:32];
					addr_r <= (lissaddr + w6[47:32]) >> 3;
					if (lirow == thi) begin
						if (!lip && tuz) begin
							lip <= 1; lirow <= tlo;
							lissaddr <= lzaddr; addr_r <= lzaddr >> 3;
						end
						else begin ddr_rd <= 0; lidone <= 1; end
					end
				end
				else if (!ddr_rd && !lidone) begin
					addr_r <= lissaddr >> 3;
					ddr_burst <= 8'd16;
					ddr_rd <= 1;
				end
				if (ddr_dout_ready) begin
					lrcv <= lrcv + 1'd1;
					if (lrcv[8:0] == {thi, 4'd15}) begin
						if (!lwhich && tuz) lrcv <= {1'b1, tlo, 4'd0};
						else st <= S_SCANA;
					end
				end
			end
		endcase

		// ---- copy a picture, a row at a time through the triangle memory
		S_CPRD: begin
			if (ddr_rd && !ddr_busy) begin
				ciss <= ciss + 10'd64;
				addr_r <= (csrc + {ciss + 10'd64, 3'd0}) >> 3;
				if (ciss + 10'd64 >= w5[9:0]) ddr_rd <= 0;
			end
			else if (!ddr_rd && ciss < w5[9:0]) begin
				addr_r <= (csrc + {ciss, 3'd0}) >> 3;
				ddr_burst <= 8'd64;
				ddr_rd <= 1;
			end
			if (ddr_dout_ready) begin
				tri_wa <= {4'd0, crcv};
				tri_wd <= cco ? cc_in : cp_in;
				tri_we <= !cph;
				crcv <= crcv + 1'd1;
				if (crcv + 1'd1 == w5[9:0]) begin
					if (!chalf) st <= S_CPW0;
					else if (cph) st <= S_CPDR;
					else begin
						cph <= 1;
						csrc <= csrc + w6[47:32];
						ciss <= 0; crcv <= 0;
					end
				end
			end
			if (p4v) begin   // (only in a second row, which does not store what comes in)
				tri_wa <= {5'd0, p4i[9:1]}; tri_wd <= p4t; tri_we <= 1;
			end
		end

		// the last texels of a half size row are on their way
		S_CPDR: begin
			cdr <= cdr + 1'd1;
			if (p4v) begin
				tri_wa <= {5'd0, p4i[9:1]}; tri_wd <= p4t; tri_we <= 1;
			end
			if (cdr == 3'd7) st <= S_CPW0;
		end

		S_CPW0: begin
			cidx <= 0;
			st <= S_CPW1;
		end

		S_CPW1: begin
			ddr_din <= tri_q;
			addr_r <= cdst >> 3;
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
				addr_r <= (cwaddr + 32'd512) >> 3;
			end
			if (cwcnt + 1'd1 == cwn) begin
				ddr_we <= 0;
				csrc <= csrc + w6[47:32];
				cdst <= cdst + w6[63:48];
				crow <= crow + 1'd1;
				ciss <= 0; crcv <= 0; cph <= 0;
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
					rowbase <= tilebase; orow <= 0;
					st <= S_OUTPRE;
				end
				else st <= S_SCANA;
			end
		end

		// ---- draw this tile's triangles: the first one is on its way already (see the loader)
		S_SCANA: ;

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

		// The next triangle starts as soon as the first three stages are empty (ld_take). After the last one the front part,
		// the queue and the back part are given time to empty, then the tile is written out.
		S_DRAIN: begin
			if (drain < 6'd36) begin
				if (run) drain <= drain + 1'd1;
			end
			else if (drain == 6'd36) begin
				if (pq_empty && !tpend && !bpend) begin
					if (!kmore) drain <= drain + 1'd1;
					// else: goes on when ld_take
				end
			end
			else begin
				drain <= drain + 1'd1;
				if (drain == 6'd58) begin
					owhich <= 0;
					rowbase <= tilebase; orow <= 0;
					st <= S_OUTPRE;
				end
			end
		end

		// ---- write the tile out: 32 rows of 16 words
		S_OUTPRE: begin
			out_idx <= {orow, 4'd0};
			obeat <= 0;
			if (odirty[orow]) st <= S_OUTSTART;
			else if (orow == 5'd31 || odirty == 0) begin
				if (!owhich && w9[33]) begin
					owhich <= 1; orow <= 0;
					rowbase <= tilebase + zdelta;
				end
				else st <= S_NEXTTILE;
			end
			else begin
				orow <= orow + 1'd1;
				rowbase <= rowbase + w6[47:32];
			end
		end

		S_OUTSTART: begin
			ddr_din <= owhich ? {8'd0, zo_q, 8'd0, ze_q} : {co_q, ce_q};
			addr_r <= rowbase[31:3];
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
				addr_r <= (rowbase + w6[47:32]) >> 3;
			end
			if (obeat == 4'd15 && !olast && !odn) begin
				ddr_we <= 0;
				st <= S_OUTPRE;      // over the rows that nothing was drawn on
			end
			if (olast) begin
				ddr_we <= 0;
				if (!owhich && w9[33]) begin
					owhich <= 1; orow <= 0;
					rowbase <= tilebase + zdelta;
					st <= S_OUTPRE;
				end
				else st <= S_NEXTTILE;
			end
		end

		S_NEXTTILE: begin
			ri <= 0; ntl <= 0; sv1 <= 0; sv2 <= 0; sv3 <= 0; sv4 <= 0;
			if ((nrow != 0 && tx[6:0] < rx1_ || !w9[32]) && tx + 1'd1 < ntx) begin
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
			addr_r <= CTRL + 29'd11;
			ddr_burst <= 8'd4;
			rpt_n <= 0;
			ddr_din <= {k_out[23:8], k_load[23:8], k_stall[23:8], k_rast[23:8]};
			ddr_we <= 1;
			st <= S_RPTA;
		end

		S_RPTA: if (!ddr_busy) begin
			rpt_n <= rpt_n + 1'd1;
			ddr_din <= rpt_n == 0 ? {k_miss, k_look} : rpt_n == 1 ? {k_recs, k_occ} : {k_flush, k_tris};
			if (rpt_n == 2'd3) begin
				ddr_we <= 0;
				st <= S_RPTB;
			end
		end

		S_RPTB: begin
			addr_r <= CTRL + 29'd8;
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
			addr_r <= CTRL + 29'd4;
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
	// ---- the loader
	if (n_mon) begin
		// er += A * gx0 + B * gy0, one bit of each a clock
		n_er0 <= n_er0 + (n_gx0[n_mcnt] ? ($signed({{32{n_A0[31]}}, n_A0}) <<< n_mcnt) : 64'sd0) + (n_py[n_mcnt] ? ($signed({{32{n_B0[31]}}, n_B0}) <<< n_mcnt) : 64'sd0);
		n_er1 <= n_er1 + (n_gx0[n_mcnt] ? ($signed({{32{n_A1[31]}}, n_A1}) <<< n_mcnt) : 64'sd0) + (n_py[n_mcnt] ? ($signed({{32{n_B1[31]}}, n_B1}) <<< n_mcnt) : 64'sd0);
		n_er2 <= n_er2 + (n_gx0[n_mcnt] ? ($signed({{32{n_A2[31]}}, n_A2}) <<< n_mcnt) : 64'sd0) + (n_py[n_mcnt] ? ($signed({{32{n_B2[31]}}, n_B2}) <<< n_mcnt) : 64'sd0);
		n_mcnt <= n_mcnt + 1'd1;
		if (n_mcnt == 4'd11) n_mon <= 0;
		// steps of the scanner
		n_k4_0 <= $signed({{32{n_A0[31]}}, n_A0}) <<< 2;
		n_kp0 <= n_A0 > 0 ? $signed({{32{n_A0[31]}}, n_A0}) * 3 : 64'sd0;
		n_k4_1 <= $signed({{32{n_A1[31]}}, n_A1}) <<< 2;
		n_kp1 <= n_A1 > 0 ? $signed({{32{n_A1[31]}}, n_A1}) * 3 : 64'sd0;
		n_k4_2 <= $signed({{32{n_A2[31]}}, n_A2}) <<< 2;
		n_kp2 <= n_A2 > 0 ? $signed({{32{n_A2[31]}}, n_A2}) * 3 : 64'sd0;
	end
	else begin
		n_kn0 <= n_k4_0 + n_kp0; n_kn1 <= n_k4_1 + n_kp1; n_kn2 <= n_k4_2 + n_kp2;
	end
	case (ls)
		1: begin tl_ra <= ldk; ls <= 2; end
		2: ls <= 3;
		3: begin
			lt <= tl_q[63:55];
			n_gx0 <= lb_x0 > tl_x0 ? lb_x0 : tl_x0;
			n_gx1 <= lb_x1 < tl_x1 ? lb_x1 : tl_x1;
			n_py  <= lb_y0 > tl_y0 ? lb_y0 : tl_y0;
			n_gy1 <= lb_y1 < tl_y1 ? lb_y1 : tl_y1;
			li <= 0;
			tri_ra <= {tl_q[63:55], 5'd0};
			ls <= 4;
		end
		4: begin
			li <= li + 1'd1;
			tri_ra <= {lt, wseq(li[4:0] + 5'd1)};
			n_bend <= (n_gx0 + 12'd3 < n_gx1) ? n_gx0 + 12'd3 : n_gx1;
			if (li != 0) begin
				case (wseq(lword))
					0:  {n_B0, n_A0} <= tri_q;
					1:  n_C0 <= tri_q;
					2:  {n_B1, n_A1} <= tri_q;
					3:  n_C1 <= tri_q;
					4:  {n_B2, n_A2} <= tri_q;
					5:  n_C2 <= tri_q;
					7:  begin
					    	n_Z0 <= tri_q;
					    	n_mon <= 1; n_mcnt <= 0;
					    	n_er0 <= n_C0; n_er1 <= n_C1; n_er2 <= n_C2;
					    end
					8:  n_DZX <= tri_q;
					9:  n_DZY <= tri_q;
					10: {n_DRX, n_CR} <= tri_q;
					11: {n_DGX, n_CG} <= tri_q;
					12: {n_DBX, n_CB} <= tri_q;
					13: {n_DAX, n_CA} <= tri_q;
					14: {n_DGY, n_DRY} <= tri_q;
					15: {n_DAY, n_DBY} <= tri_q;
					16: begin
					    	n_tbase <= tri_q[31:0]; n_twm <= tri_q[42:32]; n_thm <= tri_q[53:43];
					    	n_twrs <= tri_q[55:54]; n_twrt <= tri_q[57:56]; n_tmode <= tri_q[58];
					    end
					17: n_Q0 <= tri_q;
					18: n_DQX <= tri_q;
					19: n_DQY <= tri_q;
					20: n_S0 <= tri_q;
					21: n_DSX <= tri_q;
					22: n_DSY <= tri_q;
					23: n_T0 <= tri_q;
					24: n_DTX <= tri_q;
					25: n_DTY <= tri_q;
					26: n_w26 <= tri_q;
					27: n_w27 <= tri_q;
					28: n_w28 <= tri_q;
					29: n_tcon[63:0] <= tri_q;
					30: n_tcon[127:64] <= tri_q;
					31: n_tcon[175:128] <= tri_q[47:0];
					6:  begin
					    	n_bx0 <= tri_q[11:0]; n_by0 <= tri_q[23:12];
					    	n_flags <= {2'd0, tri_q[53:48]};
					    	ld_rdy <= 1;
					    	ls <= 0;
					    end
				endcase
			end
		end
		default: ;
	endcase
	if (st == S_TILESCAN && ri != 0 && ri == nrow4 && ntl != 0) begin
		ldk <= 0;
		ls <= 1;
	end
	if (ld_take) begin
		k <= k_take;
		st <= S_RASTER;
		C0 <= n_C0;
		C1 <= n_C1;
		C2 <= n_C2;
		Z0 <= n_Z0;
		DZX <= n_DZX;
		DZY <= n_DZY;
		Q0 <= n_Q0;
		DQX <= n_DQX;
		DQY <= n_DQY;
		S0 <= n_S0;
		DSX <= n_DSX;
		DSY <= n_DSY;
		T0 <= n_T0;
		DTX <= n_DTX;
		DTY <= n_DTY;
		A0 <= n_A0;
		B0 <= n_B0;
		A1 <= n_A1;
		B1 <= n_B1;
		A2 <= n_A2;
		B2 <= n_B2;
		CR <= n_CR;
		CG <= n_CG;
		CB <= n_CB;
		CA <= n_CA;
		DRX <= n_DRX;
		DGX <= n_DGX;
		DBX <= n_DBX;
		DAX <= n_DAX;
		DRY <= n_DRY;
		DGY <= n_DGY;
		DBY <= n_DBY;
		DAY <= n_DAY;
		er0 <= n_er0;
		er1 <= n_er1;
		er2 <= n_er2;
		k4_0 <= n_k4_0;
		k4_1 <= n_k4_1;
		k4_2 <= n_k4_2;
		kp0 <= n_kp0;
		kp1 <= n_kp1;
		kp2 <= n_kp2;
		kn0 <= n_kn0;
		kn1 <= n_kn1;
		kn2 <= n_kn2;
		bx0 <= n_bx0;
		by0 <= n_by0;
		gx0 <= n_gx0;
		gx1 <= n_gx1;
		gy1 <= n_gy1;
		py <= n_py;
		bend <= n_bend;
		m_tbase <= n_tbase; m_twm <= n_twm; m_thm <= n_thm; m_twrs <= n_twrs; m_twrt <= n_twrt; m_tmode <= n_tmode;
		m_flags <= n_flags; m_w26 <= n_w26; m_w27 <= n_w27; m_w28 <= n_w28; m_tcon <= n_tcon;
		tpend <= 1; bpend <= 1; tj <= 0;
		kmore <= {1'b0, k_take} + 10'd1 != ntl;
		ec0 <= n_er0; ec1 <= n_er1; ec2 <= n_er2;
		px <= n_gx0; bxs <= n_gx0;
		issuing <= 0; sc_done <= 0;
		ld_rdy <= 0;
		ldk <= k_take + 1'd1;
		ls <= ({1'b0, k_take} + 10'd1 != ntl) ? 3'd1 : 3'd0;
	end
	if (tpend && run) begin
		tj <= tj + 1'd1;
		if (tj == 5'd27) begin
			tpend <= 0;
			ttog <= !ttog;
			tbase <= m_tbase; twm <= m_twm; thm <= m_thm; twrs <= m_twrs; twrt <= m_twrt; tmode <= m_tmode;
		end
	end
	if (pop) bidle <= 0;
	else if (!bidle[4]) bidle <= bidle + 1'd1;
	// all of the old triangle's pixels are through: the queue is empty, or its next pixel is one of the new triangle's
	if (bpend && !tpend && bidle[4] && (pq_empty || (pq_v && pq_q[QW] != btog))) begin
		bpend <= 0;
		btog <= !btog;
		btmode <= m_tmode;
		{cwr, zwr, zfn, zen} <= m_flags[5:0];
		acmp0 <= m_w26[2:0]; aref0 <= m_w26[10:3]; acmp1 <= m_w26[13:11]; aref1 <= m_w26[21:14];
		alog <= m_w26[23:22]; aon <= m_w26[24]; bsf <= m_w26[27:25]; bdf <= m_w26[30:28];
		bon <= m_w26[31]; bsub <= m_w26[32];
		{ttsw, trsw, tac, tcc} <= m_w27;
		tkon <= m_w28[31:0]; tfirst <= m_w28[32]; tlast <= m_w28[33]; tearly <= m_w28[34];
		akeep <= m_w28[35]; ckeep <= m_w28[36]; afix <= m_w28[37]; afixv <= m_w28[45:38];
		tcon <= m_tcon;
	end
	if (reset) begin
		ls <= 0; ld_rdy <= 0; n_mon <= 0; tpend <= 0; bpend <= 0; ttog <= 0; btog <= 0; bidle <= 0; kmore <= 0;
	end
end

endmodule
