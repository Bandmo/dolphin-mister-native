// GCDraw bring-up: talks to Dolphin on the ARM through a control block in shared DDR.
//
// Control block at byte address 0x30000000, 64-bit words:
//   word 0 (ARM)  [31:0] command number; a new number starts a command
//   word 1 (ARM)  [31:0] picture address (bytes), [32] show picture, [33] command is a fill
//   word 2 (ARM)  fill rectangle: x0 [11:0], y0 [27:16], x1 [43:32], y1 [59:48] (x even, end exclusive)
//   word 3 (ARM)  [31:0] fill colour, as stored in memory
//   word 4 (FPGA) [31:0] last command done, [63:32] heartbeat (counts every poll)
// The picture is 640x480, 4 bytes a pixel, 2560 bytes a line.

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

localparam [28:0] CTRL   = 29'h06000000;   // 0x30000000 >> 3
localparam [31:0] STRIDE = 32'd2560;

localparam S_WAIT = 0, S_RD = 1, S_RDATA = 2, S_CHECK = 3, S_FILLSET = 4, S_FILL = 5,
           S_REPORT = 6, S_RPT2 = 7;

reg  [2:0] st;
reg [15:0] timer;
reg  [1:0] rcnt;
reg [63:0] w0, w1, w2, w3;
reg [31:0] done_seq, beat;
reg [11:0] x, y;
reg [31:0] rowbase;

always @(posedge clk) begin
	if (reset) begin
		st <= S_WAIT;
		ddr_rd <= 0;
		ddr_we <= 0;
		fb_en <= 0;
		fb_base <= 32'h30100000;
		done_seq <= 0;
		beat <= 0;
		timer <= 0;
	end
	else case (st)
		S_WAIT: begin
			timer <= timer + 1'd1;
			if (&timer) begin
				ddr_addr <= CTRL;
				ddr_burst <= 8'd4;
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
			endcase
			rcnt <= rcnt + 1'd1;
			if (rcnt == 2'd3) st <= S_CHECK;
		end

		S_CHECK: begin
			fb_base <= w1[31:0];
			fb_en <= w1[32];
			beat <= beat + 1'd1;
			if (w0[31:0] != done_seq && w1[33] &&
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

		S_FILLSET: begin
			ddr_addr <= rowbase[31:3] + x[11:1];   // two pixels per 64-bit word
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
					rowbase <= rowbase + STRIDE;
					st <= S_FILLSET;
				end
			end
			else begin
				x <= x + 12'd2;
				st <= S_FILLSET;
			end
		end

		S_REPORT: begin
			ddr_addr <= CTRL + 29'd4;
			ddr_burst <= 8'd1;
			ddr_din <= {beat, done_seq};
			ddr_we <= 1;
			st <= S_RPT2;
		end

		S_RPT2: if (!ddr_busy) begin
			ddr_we <= 0;
			st <= S_WAIT;
		end
	endcase
end

endmodule
