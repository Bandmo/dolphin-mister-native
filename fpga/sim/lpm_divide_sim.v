// Plain stand-in for Altera's lpm_divide, for simulation: signed, truncates toward zero, LPM_PIPELINE clocks late.
module lpm_divide #(parameter LPM_WIDTHN = 48, LPM_WIDTHD = 32, LPM_NREPRESENTATION = "SIGNED",
                    LPM_DREPRESENTATION = "SIGNED", LPM_PIPELINE = 1, LPM_HINT = "")
(
	input clock, clken, aclr,
	input  signed [LPM_WIDTHN-1:0] numer,
	input  signed [LPM_WIDTHD-1:0] denom,
	output signed [LPM_WIDTHN-1:0] quotient,
	output        [LPM_WIDTHD-1:0] remain
);
reg signed [LPM_WIDTHN-1:0] p [0:LPM_PIPELINE-1];
wire signed [LPM_WIDTHN-1:0] dn = denom;
integer i;
always @(posedge clock) if (clken) begin
	p[0] <= (denom == 0) ? 0 : numer / dn;
	for (i = 1; i < LPM_PIPELINE; i = i + 1) p[i] <= p[i - 1];
end
assign quotient = p[LPM_PIPELINE-1];
assign remain = 0;
endmodule
