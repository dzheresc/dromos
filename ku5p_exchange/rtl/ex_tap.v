`timescale 1ns / 1ps
// ku5p_exchange engine-boundary tap (core clock). Sits on all four engine streams and makes the
// log records that protocol.md takes "at the engine boundary", in processing order:
//   input  (merge -> engine): 0x05 code 1 header record (from the merge's header side FIFO) then
//          0x01 per OE message, when the engine accepts it; CTRL messages are not copied (the
//          register block logs the write, the engine logs what it did)
//   oe_out (engine -> back end): 0x02 per message;  md_out: 0x03 per sequenced message;
//   log_out: the engine's own records, passed through.
// One record per cycle into `rec`, so the order of `rec` is log_seq order. Outputs win over a new
// input in the same cycle: an output word that is visible was caused by an input that was already
// accepted (and logged), while an input accepted now cannot have produced output yet. So an OE-out
// copy never overtakes its OE-in. A stream only stalls for this one-record-per-cycle contention or
// when the logger's tap FIFO is full (rec_ready), never for the log drain.
//
// Datagram ids (per component, +1 per datagram in or out) are counted here: an input datagram's
// id at its first message, an output datagram's id at its first word. The tap also decides the
// output datagram boundaries, so copies carry the id of the datagram they will go out in, and
// the back end follows the flags it gets with each word:
//   OE: a datagram is a run of words for one session, ended by `last`, 40 messages, the next
//       word's session differing (the engine sends `last` at the end of every input's outputs), or
//       a cycle with no OE word (bo_close): an OE word is not held waiting for one that may follow
//       later (a second order's 'A' waited for the next OE word, ~15 cycles, tb_p90). Words the
//       engine streams back to back still share a datagram.
//   MD: a run ended by `last` or 40 messages; snapshot words form their own datagram.
// The engine's own dgram_id tag (from the merge) is an internal key: the RX cycle of each input is
// kept by it (256 entries) for the back end's latency (t_idx / t_cyc).
// Counter events for the README counters come out as one-cycle pulses.
`default_nettype none
module ex_tap (
    input  wire         clk, rst,
    // merge -> tap
    input  wire         i_valid,
    input  wire [287:0] i_data,
    input  wire [63:0]  i_ts,
    output wire         i_ready,
    input  wire         h_valid,
    input  wire [255:0] h_data,
    output wire         h_pop,
    // tap -> engine in
    output wire         e_valid,
    output wire [287:0] e_data,
    input  wire         e_ready,
    // engine oe_out -> tap -> back end
    input  wire         eo_valid,
    input  wire         eo_held,      // eo_valid is a registered word (ME_FIFO skid); AXIS engine: tie to eo_valid
    input  wire [277:0] eo_data,      // [255:0] msg [259:256] session [260] last [261] epoch [277:262] dgram_id
    output wire         eo_ready,
    output wire         bo_valid,
    output wire [277:0] bo_data,
    output wire [16:0]  bo_dg,        // [15:0] output dgram id [16] first word of an output datagram
    output wire         bo_close,     // the open OE datagram ends in this cycle (no OE word in it)
    input  wire         bo_ready,
    // engine md_out -> tap -> back end
    input  wire         em_valid,
    input  wire         em_held,      // as eo_held, for md_out
    input  wire [258:0] em_data,      // [255:0] msg [256] last [257] snapshot [258] epoch
    output wire         em_ready,
    output wire         bm_valid,
    output wire [258:0] bm_data,
    output wire [16:0]  bm_dg,
    input  wire         bm_ready,
    // engine log_out
    input  wire         el_valid,
    input  wire [511:0] el_data,
    output wire         el_ready,
    // session address (for the peer of 0x01/0x02 copies)
    output wire [3:0]   s_idx,
    input  wire [97:0]  s_addr,       // [97:96] lane [95:64] ip [63:48] port [47:0] mac
    // ordered records to the logger
    output reg          rec_valid = 1'b0,
    output reg  [511:0] rec_data = 512'd0,
    input  wire         rec_ready,    // room in the logger's tap FIFO (registered there)
    // RX cycle of an input, by the engine's dgram_id
    input  wire [7:0]   t_idx,
    output wire [63:0]  t_cyc,
    // counter events
    output reg          c_oe_in = 1'b0, c_acc = 1'b0, c_rej = 1'b0, c_fill = 1'b0, c_canc = 1'b0,
    output reg          c_md = 1'b0, c_rest_inc = 1'b0, c_rest_dec = 1'b0, c_epoch = 1'b0,
    output reg  [3:0]   c_rej_i = 4'd0,     // 0..8 = S P Q D F R W H T, valid with c_rej
    output reg  [15:0]  dgram_id = 16'd0
);
    `include "ex_defs.vh"

    // ---------------- grants: one record per cycle, outputs first ----------------
    wire room = rec_ready;
    wire i_oe    = i_data[257:256] == 2'd0;
    wire i_first = i_data[282];
    reg  hdr_done = 1'b0;                 // the current input datagram's header record is out
    wire g_eo = room & eo_valid & bo_ready;
    wire g_em = room & ~g_eo & em_valid & bm_ready;
    wire g_el = room & ~g_eo & ~g_em & el_valid;
    wire out_busy = g_eo | g_em | g_el;
    // input: a CTRL message needs no record; an OE first message needs its header record first
    wire need_hdr = i_valid & i_oe & i_first & ~hdr_done;
    wire h_hb  = h_valid & h_data[255];                               // a heartbeat at the head
    wire g_ih  = room & ~out_busy & h_valid & (h_hb | need_hdr);      // header record (no transfer)
    // The engine input (e_valid -> the engine's in_r_empty_n -> in_r_read) is decided from the registered output words
    // only (eo_held / em_held, el_valid from the log regslice), not from a word the engine writes in this cycle: the
    // engine never reads its input in a state that writes oe_out / md_out (ME_FIFO, checked below in sim), so in a
    // cycle where it can read, the two agree. This keeps the engine's write -> tap -> read path out of one cycle.
    wire g_eo_r = room & eo_held & bo_ready;
    wire g_em_r = room & ~g_eo_r & em_held & bm_ready;
    wire g_el_r = room & ~g_eo_r & ~g_em_r & el_valid;
    wire out_busy_r = g_eo_r | g_em_r | g_el_r;
    wire g_ih_r = room & ~out_busy_r & h_valid & (h_hb | need_hdr);
    assign e_valid  = i_valid & ~out_busy_r & ~g_ih_r & ~need_hdr & (room | ~i_oe);
    wire g_in  = e_valid & e_ready;
    // synthesis translate_off
    always @(posedge clk) if (!rst && g_in && (out_busy || g_ih))
        $display("ERROR: ex_tap: the engine took an input in a cycle with an output or header record grant (%0t)", $time);
    // synthesis translate_on
    assign e_data   = i_data;
    assign i_ready  = g_in;
    assign h_pop    = g_ih;
    assign eo_ready = g_eo;  assign bo_valid = eo_valid & room;  assign bo_data = eo_data;
    assign em_ready = g_em;  assign bm_valid = em_valid & room & ~g_eo;  assign bm_data = em_data;
    assign el_ready = g_el;
    // bo_valid / bm_valid are offered only with room, and a transfer happens only with a grant:
    // the back end must take a word only when valid & ready, which is exactly g_eo / g_em.

    // ---------------- RX cycle by the engine's dgram_id ----------------
    reg [63:0] tmem [0:255];
    assign t_cyc = tmem[t_idx];

    // ---------------- output datagram boundaries ----------------
    reg         oe_open = 1'b0;   reg [3:0] oe_sess = 4'd0;  reg [5:0] oe_n = 6'd0;  reg [15:0] oe_id = 16'd0;
    reg         md_open = 1'b0;   reg md_snap = 1'b0;        reg [5:0] md_n = 6'd0;  reg [15:0] md_id = 16'd0;
    wire        eo_epoch = eo_data[261];
    wire        eo_new = ~oe_open | (eo_data[259:256] != oe_sess);
    assign bo_close = oe_open & ~g_eo;
    wire        em_epoch = em_data[258];
    wire        em_new = ~md_open | (em_data[257] != md_snap);
    // ids: a new datagram (input or output) takes dgram_id + 1; at most one per cycle by the grants
    wire [15:0] nid = dgram_id + 1'b1;
    assign bo_dg = {eo_new & ~eo_epoch, eo_new ? nid : oe_id};
    assign bm_dg = {em_new & ~em_epoch, em_new ? nid : md_id};

    // session lookup for the copies: output session, else the input's
    assign s_idx = eo_valid ? eo_data[259:256] : i_data[261:258];

    reg [15:0]  in_id = 16'd0;        // log id of the input datagram being accepted
    reg [31:0]  in_ip = 32'd0;  reg [15:0] in_port = 16'd0;

    function [3:0] rej_index(input [7:0] r);
        case (r)
            "S": rej_index = 4'd0;  "P": rej_index = 4'd1;  "Q": rej_index = 4'd2;  "D": rej_index = 4'd3;
            "F": rej_index = 4'd4;  "R": rej_index = 4'd5;  "W": rej_index = 4'd6;  "H": rej_index = 4'd7;
            default: rej_index = 4'd8;
        endcase
    endfunction

    always @(posedge clk) begin
        rec_valid <= 1'b0;
        {c_oe_in, c_acc, c_rej, c_fill, c_canc, c_md, c_rest_inc, c_rest_dec, c_epoch} <= 9'd0;

        if (g_ih) begin
            hdr_done <= ~h_hb;
            dgram_id <= nid;  in_id <= nid;
            in_ip <= h_data[159:128];  in_port <= h_data[175:160];
            rec_valid <= 1'b1;
            rec_data <= lrec(K_HDR, h_data[177:176], 16'd1, nid, h_data[159:128], h_data[175:160], 32'd0,
                             {128'd0, h_data[127:0]});
        end else if (g_in) begin
            tmem[i_data[273:266]] <= i_ts;
            if (i_oe) begin
                if (i_first) hdr_done <= 1'b0;   // (cleared for the next datagram below)
                rec_valid <= 1'b1;
                rec_data <= lrec(K_OE_IN, i_data[263:262], 16'd0, in_id, in_ip, in_port, 32'd0, i_data[255:0]);
                c_oe_in <= 1'b1;
            end
        end else if (g_eo) begin
            if (eo_epoch) begin
                oe_open <= 1'b0;  c_epoch <= 1'b1;
            end else begin
                if (eo_new) begin dgram_id <= nid; oe_id <= nid; end
                oe_sess <= eo_data[259:256];
                oe_n    <= eo_new ? 6'd1 : oe_n + 1'b1;
                oe_open <= ~(eo_data[260] | ((eo_new ? 6'd1 : oe_n + 1'b1) == 6'd40));
                rec_valid <= 1'b1;
                rec_data <= lrec(K_OE_OUT, s_addr[97:96], 16'd0, eo_new ? nid : oe_id, s_addr[95:64], s_addr[63:48],
                                 32'd0, eo_data[255:0]);
                case (eo_data[7:0])
                    "A": c_acc <= 1'b1;
                    "J": begin c_rej <= 1'b1; c_rej_i <= rej_index(eo_data[15:8]); end
                    "C": c_canc <= 1'b1;
                    "E": if (eo_data[23:16] == "A" && eo_data[255:224] == 32'd0) c_rest_dec <= 1'b1;
                    default: ;
                endcase
            end
        end else if (g_em) begin
            if (em_epoch) begin
                md_open <= 1'b0;
            end else begin
                if (em_new) begin dgram_id <= nid; md_id <= nid; end
                md_snap <= em_data[257];
                md_n    <= em_new ? 6'd1 : md_n + 1'b1;
                md_open <= ~(em_data[256] | ((em_new ? 6'd1 : md_n + 1'b1) == 6'd40));
                if (!em_data[257]) begin
                    rec_valid <= 1'b1;
                    rec_data <= lrec(K_MD_OUT, 2'd0, 16'd0, em_new ? nid : md_id, 32'd0, 16'd0, 32'd0, em_data[255:0]);
                    c_md <= 1'b1;
                    case (em_data[7:0])
                        "E": c_fill <= 1'b1;
                        "A": c_rest_inc <= 1'b1;
                        "X": c_rest_dec <= 1'b1;
                        default: ;
                    endcase
                end else begin
                    // snapshot Q's are not sequenced: copied as MD out all the same (every MD out)
                    rec_valid <= 1'b1;
                    rec_data <= lrec(K_MD_OUT, 2'd0, 16'd0, em_new ? nid : md_id, 32'd0, 16'd0, 32'd0, em_data[255:0]);
                end
            end
        end else if (g_el) begin
            rec_valid <= 1'b1;
            rec_data <= el_data;
        end

        if (bo_close) oe_open <= 1'b0;
        if (rst) begin
            hdr_done <= 1'b0;  oe_open <= 1'b0;  md_open <= 1'b0;  dgram_id <= 16'd0;  rec_valid <= 1'b0;
        end
    end
endmodule
`default_nettype wire
