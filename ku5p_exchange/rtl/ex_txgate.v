`timescale 1ns / 1ps
// ku5p_exchange cut-through TX start gate, one per lane, in the lane TX clock: between ex_core's lane TX
// FIFO (core clock -> lane clock) and link_port's aux port. The MAC's own TX FIFO is no longer a frame
// FIFO (link_port TX_FRAME_FIFO = 0), so a frame leaves for the wire while it is still arriving, and this
// gate is what keeps it from running dry.
//
// Why a short prefill is enough: ex_tx only starts a frame when its whole datagram is in its buffer, and
// then writes one beat per core cycle, without gaps (it waits only for TX FIFO room, which a 4096-beat
// FIFO in front of a 10G lane never runs out of in practice). The core clock (MMCM on the 100 MHz system
// oscillator since 0x00100009) and the lane TX clock (GT on the QSFP oscillator: 156.25 MHz on buffered lanes,
// the gated 161.13 MHz with one edge in 33 held on the low-latency lanes 1 and 2: 156.25 M edges/s) have the
// same mean rate. The lane side's lead over the writer is bounded, not cumulative: inside one 33-edge burst of
// the gated clock it gains at most one beat, which the held edge gives back (review-am, PR #18), and the
// oscillators' offset (1.5 ppm on the card, +-200 ppm in tb_cttx) drifts 0.03 beat over the longest frame
// (1338 B) even at +-200 ppm. So the prefill does not grow with the frame length (the IPv4-length term,
// PRE + 2 + (length >> 8) until 0x0010000D, is gone since 0x0010000E). A frame starts once
//     beats buffered here >= 3        (PRE + 2 with PRE = 0, and at least 3: see the floor below)
// or once its last beat is here (a shorter frame), or once the 16-beat buffer is full. tb_cttx checks it at
// +-200 ppm and with the gated clock: the lowest level before a running frame's last beat is 2 beats or more
// in every mode.
//
// If the head frame still runs dry (a writer stall mid-frame, which should not happen), the gate ends it
// at once with a beat that has tlast and tuser = 1: the MAC sends it with an /E/ (bad FCS) and never a
// short good frame. The rest of that frame is discarded and `abort` pulses (CNT_TX_ABORT). A frame cut
// by a core reset arrives from the lane TX FIFO with tlast + tuser = 1 already and goes out the same way.
`default_nettype none
module ex_txgate #(
    parameter integer PRE = 0             // 2 until 0x0010000C (0x0010000D, ku5p-txtrim: tb_cttx's lowest level with 0 is 2 beats)
) (
    input  wire         clk, rst,
    input  wire [63:0]  s_tdata,
    input  wire [7:0]   s_tkeep,
    input  wire         s_tvalid,
    output wire         s_tready,
    input  wire         s_tlast,
    input  wire         s_tuser,
    output wire [63:0]  m_tdata,
    output wire [7:0]   m_tkeep,
    output wire         m_tvalid,
    input  wire         m_tready,
    output wire         m_tlast,
    output wire         m_tuser,
    output reg          abort = 1'b0      // one cycle: a frame was ended early (underrun)
);
    // ---- skid buffer, 16 beats ----
    reg [73:0] mem [0:15];
    reg [4:0]  wp = 0, rp = 0;
    reg [4:0]  nlast = 0;                 // tlast beats in the buffer
    wire [4:0] cnt = wp - rp;
    reg        drop = 1'b0;               // discarding the rest of an aborted frame
    wire       dry;
    assign s_tready = (cnt != 5'd16) | drop | dry;
    wire       wr = s_tvalid & s_tready & ~drop & ~dry;   // a beat arriving as the frame aborts is its own

    // ---- head frame ----
    reg        act = 1'b0;                // the head frame has started
    reg        fin = 1'b0;                // sending the abort beat
    wire [73:0] h = mem[rp[3:0]];
    wire [73:0] h2 = mem[rp[3:0] + 4'd2];
    // The floor cnt >= 3: the start still reads the frame's IPv4 total length (byte 16, in beat 2) so that a frame
    // over 2 KB (byte 16 >= 8, never sent by ex_tx) waits for its last beat or a full buffer; with PRE = 0 this
    // floor, not `need`, sets the start of every frame that is not complete yet (3 beats: lowest tb_cttx level 2).
    wire [7:0]  len_hi = h2[7:0];                                 // frame byte 16
    wire [4:0]  need = PRE + 5'd2;
`ifdef MUT_LEN_TERM
    wire [4:0]  need_m = need + {2'b00, len_hi[2:0]};             // mutant: the old length term (0x0010000D)
`else
    wire [4:0]  need_m = need;
`endif
    wire        go = ~act & ~fin & (cnt != 0) &
                     ((nlast != 0) | (cnt == 5'd16) | ((cnt >= 5'd3) & (len_hi[7:3] == 5'd0) & (cnt >= need_m)));
    wire        run = act | go;
    assign      dry = act & (cnt == 0);   // started and nothing to send: end it with an error beat

    assign m_tvalid = fin | (run & (cnt != 0));
    assign m_tdata  = fin ? 64'd0 : h[63:0];
    assign m_tkeep  = fin ? 8'h01 : h[71:64];
    assign m_tlast  = fin | h[72];
    assign m_tuser  = fin | h[73];
    wire       rd = ~fin & run & (cnt != 0) & m_tready;

    always @(posedge clk) begin
        abort <= 1'b0;
        if (wr) begin
            mem[wp[3:0]] <= {s_tuser, s_tlast, s_tkeep, s_tdata};
            wp <= wp + 1'b1;
        end
        nlast <= nlast + (wr & s_tlast) - (rd & h[72]);
        if (rd) begin
            rp <= rp + 1'b1;
            act <= ~h[72];
        end else if (go) act <= 1'b1;
        if (fin && m_tready) fin <= 1'b0;
        if (dry) begin
            act <= 1'b0;  fin <= 1'b1;  abort <= 1'b1;
            drop <= ~(s_tvalid & s_tlast);           // unless the frame's last beat is arriving now
        end else if (drop && s_tvalid && s_tlast) drop <= 1'b0;   // the rest of the aborted frame is gone
        if (rst) begin
            wp <= 0;  rp <= 0;  nlast <= 0;  act <= 1'b0;  fin <= 1'b0;  drop <= 1'b0;  abort <= 1'b0;
        end
    end
endmodule
`default_nettype wire
