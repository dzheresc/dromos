// FCS speculation bookkeeping (tx_clk), between the RX front end (tr_rx) and the order back end (tr_tx).
// Self-contained so that it can move to another trader shell (e.g. a KU5P one): the RX side reports
// speculative datagrams by an 8-bit number sq, the core copies the dependency tag dep = {1, sq} of the
// last market input it took into every order it fires, and the TX side asks here what to do with an order.
//
// RX side: sp_open (sq) when a speculative datagram's header is released; sp_close (sq, sp_bad) at its
// frame end; sp_cur_v / sp_cur_sq / sp_left: the speculative frame still arriving and its beats to come.
// Verdicts are kept per sq (256 x 2 bits: pending / good / bad), read asynchronously.
// TX side, for the dependency q_dep of the order at hand (dep[8] = 0: no speculative input, clean):
//   q_go:    send now: clean, or the datagram is good, or it is pending but its frame ends within EARLY
//            beats, so its verdict is known before the order's last beat (12-beat order frame; the TX
//            side checks again on the last beat and kills the frame if the verdict is not good by then)
//   q_spec:  q_go only by the early rule (the verdict still pending): the TX side must check at the end
//   q_bad:   the datagram failed: the order must not reach the exchange
//   q_good:  dep clean or verdict good (the end-of-frame check)
// Each sq is reused after 256 speculative datagrams; the RX buffer holds at most 64 of them (two
// entries each), so a dependency an order can still carry is never overwritten.
`default_nettype none
module tr_spec #(
    parameter integer EARLY = 6     // start an order when its datagram has <= EARLY beats left
) (
    input  wire        clk,
    input  wire        sp_open, sp_close, sp_bad,
    input  wire [7:0]  sp_sq,
    input  wire        sp_cur_v,
    input  wire [7:0]  sp_cur_sq,
    input  wire [10:0] sp_left,
    input  wire [8:0]  q_dep,
    output wire        q_go, q_spec, q_bad, q_good
);
    localparam [1:0] PEND = 2'd0, GOOD = 2'd1, BAD = 2'd2;
    (* ram_style = "distributed" *) reg [1:0] st [0:255];
    integer i;
    initial for (i = 0; i < 256; i = i + 1) st[i] = GOOD;
    // two writes, one address: sp_open and sp_close share sp_sq, and tr_rx never raises both in one cycle
    // (open at beat 8, close at the frame end, >= 1 beat later), so this is one write port
    always @(posedge clk) begin
        if (sp_open)  st[sp_sq] <= PEND;
        if (sp_close) st[sp_sq] <= sp_bad ? BAD : GOOD;
    end
    wire [1:0] s     = st[q_dep[7:0]];
    wire       clean = ~q_dep[8];
    wire       early = sp_cur_v && sp_cur_sq == q_dep[7:0] && sp_left <= EARLY;
    assign q_good = clean | (s == GOOD);
    assign q_bad  = ~clean & (s == BAD);
    assign q_spec = ~clean & (s == PEND) & early;
    assign q_go   = q_good | q_spec;
endmodule
`default_nettype wire
