`timescale 1ns / 1ps
// ku5p_exchange merge stage (core clock): lanes 1 and 2 (ex_rx) and CTRL messages from the
// register block into the engine's input FIFO, at datagram granularity, round robin; the
// session table; datagram ids.
//
// For each datagram (header entry + `count` messages from an ex_rx):
//   1. session lookup by (lane, source ip, source port); a new key takes the next free entry
//      (any valid datagram creates one, count 0 included). Table full: drop, E_SESS_FULL
//      (aux = sessions in use).
//   2. room check: the whole datagram must fit in the input FIFO, else drop, E_FIFO_FULL.
//   3. accepted: dgram_id + 1; the messages go into the FIFO with the engine tag
//        [255:0] msg  [257:256] src (0 OE, 1 CTRL)  [261:258] session  [265:262] lane
//        [281:266] dgram_id  [282] first message of its datagram
//      and the header goes to the header side FIFO (h_*), which the engine-boundary tap pops on
//      the datagram's first message (so the header record 0x05 precedes the message copies). A
//      count-0 datagram (client heartbeat) has no messages: its header entry is flagged (bit 255)
//      and the tap makes its 0x05 record when it reaches the head. The dgram_id in the engine tag
//      is internal (it keys the RX cycle); logged datagram ids are counted by the tap.
// A dropped datagram's messages are popped and discarded.
//
// CTRL messages (c_*) are single-message "datagrams" with src 1, session 0, lane 0, dgram_id 0.
// They never hit the whole-datagram drop: RES entries of the FIFO are kept for them (a lane
// datagram needs count + RES free entries), and the register side waits (c_ready) otherwise.
// Sessions: ONE 16-entry table keyed (lane, ip, port), giving the 4-bit index the engine carries;
// the back end reads (lane, ip, port, MAC) by index (b_idx / b_addr). CLEAR: after a 'K' has
// entered the FIFO, no OE datagram is admitted (they wait in the ex_rx buffers, which drop as
// E_FIFO_FULL if they overflow) until the back end has routed the CLEAR's 'C' 'K' responses and
// passed its epoch beat (clr_done); then the table is emptied and admission resumes. So every
// index the engine sees refers to the table of its own epoch.
// FIFO entry: the engine word [287:0] (m_data) + the input's RX cycle [351:288] (m_ts, for the
// logger's input tap and the latency aux).
// Rate: one entry per cycle (header, then each message, the next datagram's header right after the
// last message): l_pop is combinational, in the cycle the entry is taken, and the room checks count
// the FIFO / header writes still in flight (fwe / hwe) instead of waiting a cycle for them.
`default_nettype none
module ex_merge #(
    parameter integer FAW = 9,           // input FIFO 2^FAW messages (>= 512)
    parameter integer RES = 8,           // entries kept for CTRL messages
    parameter integer BYPASS = 1         // 0x0010000D: an entry into an empty FIFO goes straight to the output register
) (
    input  wire         clk, rst,
    // lane 1 / lane 2 entries (ex_rx)
    input  wire [1:0]   l_valid,
    input  wire [2*289-1:0] l_data,
    output wire [1:0]   l_pop,
    // CTRL messages
    input  wire         c_valid,
    input  wire [255:0] c_msg,
    output wire         c_ready,
    // engine input (AXI-Stream to the HLS core)
    output wire         m_valid,
    output wire [287:0] m_data,
    output wire [63:0]  m_ts,            // RX cycle of the datagram that carried m_data (0 for CTRL)
    input  wire         m_ready,
    // header side FIFO for the logger's input tap
    output wire         h_valid,
    output wire [255:0] h_data,          // [127:0] header [159:128] peer ip [175:160] peer port
                                         // [177:176] lane [193:178] internal id [255] heartbeat
    input  wire         h_pop,
    // records from here (drops, count-0 headers)
    output reg          lg_push = 1'b0,
    output reg  [511:0] lg_rec = 512'd0,
    input  wire         lg_room,
    // back end: address of a session index -> {lane, ip, port, mac}
    input  wire [3:0]   b_idx,
    output wire [97:0]  b_addr,          // [97:96] lane [95:64] ip [63:48] port [47:0] mac
    input  wire [3:0]   b2_idx,          // second read port (the tap's copies)
    output wire [97:0]  b2_addr,
    input  wire [3:0]   b3_idx,          // (EX_TX2 sim hack) third read port
    output wire [97:0]  b3_addr,
    input  wire         clr_done,        // back end passed a CLEAR's epoch beat
    output wire         clr_busy,        // a CLEAR is in the stream, sessions frozen
    // status / counters
    output wire [4:0]   sessions,
    output reg          ev_in_drop = 1'b0,   // E_FIFO_FULL drop (CNT_IN_DROPS)
    output reg          ev_sess_drop = 1'b0,
    output reg  [3:0]   ev_lane_drop = 4'd0, // per lane, either drop here
    output reg          ev_msg = 1'b0         // one message into the FIFO (OE, CNT_OE_IN counts in the tap)
);
    `include "ex_defs.vh"

    // ---------------- input FIFO (BRAM) ----------------
    localparam integer FD = 1 << FAW;
    reg [351:0] fmem [0:FD-1];
    reg [FAW:0] fwp = 0, frp = 0;
    wire [FAW:0] fused = fwp - frp;
    wire [FAW:0] ffree = FD - fused;
    reg         fwe = 1'b0;
    wire [FAW:0] ffree_now = ffree - fwe;       // fwe: a write issued last cycle, not yet in fwp
    reg [351:0] fwd = 352'd0;
    // FWFT read with an output register
    reg         o_v = 1'b0;
    reg [351:0] o_d = 352'd0;
    assign m_valid = o_v;
    assign m_data  = o_d[287:0];
    assign m_ts    = o_d[351:288];
    // bypass (0x0010000D): an entry written while the FIFO is empty, no write is in flight (fwe) and the output
    // register is free or being taken goes straight into o_d, skipping the fmem write and its registered read
    // (2 cycles). Nothing can be ahead of it, so the order is unchanged (tb_mergeq against ex_merge_base).
    wire        f_put;                          // an entry is written this cycle (CTRL message or lane message)
    wire [351:0] f_wd;
`ifdef MUT_BYP_NONEMPTY
    wire        byp = (BYPASS != 0) & f_put & ~fwe & (~o_v | m_ready);                   // mutant: past a queued entry
`elsif MUT_BYP_FWE
    wire        byp = (BYPASS != 0) & f_put & (fwp == frp) & (~o_v | m_ready);           // mutant: past a write in flight
`else
    wire        byp = (BYPASS != 0) & f_put & (fwp == frp) & ~fwe & (~o_v | m_ready);
`endif
    always @(posedge clk) begin
        if (fwe) begin fmem[fwp[FAW-1:0]] <= fwd; fwp <= fwp + 1'b1; end
        if (rst) o_v <= 1'b0;
        else if (byp) begin
`ifdef MUT_BYP_TS
            o_d <= {64'd0, f_wd[287:0]};  o_v <= 1'b1;                     // mutant: the RX cycle lost
`else
            o_d <= f_wd;  o_v <= 1'b1;
`endif
        end else if ((fwp != frp) && (~o_v || m_ready)) begin
            o_d <= fmem[frp[FAW-1:0]];  frp <= frp + 1'b1;  o_v <= 1'b1;
        end else if (m_ready) o_v <= 1'b0;
        if (rst) begin fwp <= 0; frp <= 0; end
    end

    // ---------------- header side FIFO (64 x 256, distributed) ----------------
    reg [255:0] hmem [0:63];
    reg [6:0]   hwp = 0, hrp = 0;
    reg         hwe = 1'b0;
    reg [255:0] hwd = 256'd0;
    assign h_valid = hwp != hrp;
    assign h_data  = hmem[hrp[5:0]];
    wire [6:0]  hused = hwp - hrp;
    wire        h_full = {1'b0, hused} + hwe >= 8'd64;   // hwe: a write not yet in hwp
    always @(posedge clk) begin
        if (hwe) begin hmem[hwp[5:0]] <= hwd; hwp <= hwp + 1'b1; end
        if (h_pop && h_valid) hrp <= hrp + 1'b1;
        if (rst) begin hwp <= 0; hrp <= 0; end
    end

    // ---------------- session table ----------------
    reg [15:0]  s_used = 16'd0;
    reg [97:0]  addr [0:15];
    reg [49:0]  key [0:15];               // {lane, ip, port}
    assign b_addr = addr[b_idx];
    assign b2_addr = addr[b2_idx];
    assign b3_addr = addr[b3_idx];
    function [4:0] pop16(input [15:0] x);
        integer j; begin pop16 = 0; for (j = 0; j < 16; j = j + 1) pop16 = pop16 + x[j]; end
    endfunction
    assign sessions = pop16(s_used);

    // ---------------- datagram FSM ----------------
    localparam ST_IDLE = 2'd0, ST_FWD = 2'd1, ST_SKIP = 2'd2;
    reg [1:0]   st = ST_IDLE;
    reg         sl = 1'b0;                // lane being served: 0 = lane 1, 1 = lane 2
    reg [5:0]   left = 6'd0;
    reg         firstm = 1'b0;
    reg [3:0]   cur_sess = 4'd0;
    reg [1:0]   cur_lane = 2'd0;
    reg [15:0]  dgram_id = 16'd0;
    reg [15:0]  cur_id = 16'd0;
    reg         rr = 1'b0;                // round robin: 0 lanes first, 1 CTRL first
    reg         rrl = 1'b0;               // between the lanes
    reg         clr_wait = 1'b0;
    reg [63:0]  cur_ts = 64'd0;

    wire [288:0] e0 = l_data[288:0], e1 = l_data[577:289];
    wire [288:0] es = sl ? e1 : e0;
    wire         lv = sl ? l_valid[1] : l_valid[0];

    // a header at the head of each lane?
    wire h0 = l_valid[0] & e0[288], h1 = l_valid[1] & e1[288];
    wire is_clr = c_msg[7:0] == 8'h4B;      // 'K'
    wire c_go   = c_valid & ~(is_clr & clr_wait) & (ffree_now > 1);
    assign clr_busy = clr_wait;
    assign c_ready = ~rst & (st == ST_IDLE) & c_go & (rr | ~(h0 | h1));

    // lookup of the header at the head of the chosen lane (combinational over 16 entries)
    wire [288:0] eh = (rrl ? (h1 ? e1 : e0) : (h0 ? e0 : e1));
    wire         pick1 = rrl ? h1 : ~h0;     // which lane the next header comes from
    wire [1:0]   hl_lane = pick1 ? 2'd2 : 2'd1;
    wire [49:0]  hkey = {hl_lane, eh[223:192], eh[239:224]};
    // match / first free entry, lowest index first (functions keep the loop variable local)
    function [4:0] find_hit(input [15:0] used, input [49:0] k0);   // {found, index}
        integer j; reg f; reg [3:0] idx; begin
            f = 1'b0; idx = 4'd0;
            for (j = 0; j < 16; j = j + 1)
                if (!f && used[j] && key[j] == k0) begin f = 1'b1; idx = j; end
            find_hit = {f, idx};
        end
    endfunction
    function [4:0] find_free(input [15:0] used);
        integer j; reg f; reg [3:0] idx; begin
            f = 1'b0; idx = 4'd0;
            for (j = 0; j < 16; j = j + 1)
                if (!f && !used[j]) begin f = 1'b1; idx = j; end
            find_free = {f, idx};
        end
    endfunction
    wire [4:0] fh = find_hit(s_used, hkey), ff = find_free(s_used);
    wire       hit = fh[4], anyfree = ff[4];
    wire [3:0] hit_i = fh[3:0], free_i = ff[3:0];
    wire [5:0] hcount = eh[21:16];          // header byte 2

    // entries taken this cycle (combinational pop): a header in IDLE, a message in FWD / SKIP
    wire hdr_go = ~rst & (st == ST_IDLE) & ~c_ready & (h0 | h1) & ~clr_wait & ~lg_push;
    wire msg_go = ~rst & ((st == ST_FWD) | (st == ST_SKIP)) & lv & ~es[288];
    assign l_pop = hdr_go ? (pick1 ? 2'b10 : 2'b01) : msg_go ? (sl ? 2'b10 : 2'b01) : 2'b00;
    // the FIFO entry written this cycle (registered into fwd / fwe below, or into o_d when byp)
    assign f_put = c_ready | ((st == ST_FWD) & msg_go);
    assign f_wd  = c_ready ? {64'd0, 5'd0, 1'b1, 16'd0, 4'd0, 4'd0, 2'd1, c_msg}
                           : {cur_ts, 5'd0, firstm, cur_id, {2'd0, cur_lane}, cur_sess, 2'd0, es[255:0]};

    always @(posedge clk) begin
        fwe <= 1'b0;  hwe <= 1'b0;  lg_push <= 1'b0;
        ev_in_drop <= 1'b0;  ev_sess_drop <= 1'b0;  ev_lane_drop <= 4'd0;  ev_msg <= 1'b0;
        if (clr_done) begin clr_wait <= 1'b0;  s_used <= 16'd0; end   // the CLEAR's epoch beat

        case (st)
            ST_IDLE: begin
                if (c_ready) begin
                    // CTRL message: one entry (into o_d directly when byp)
                    fwe <= ~byp;
                    fwd <= f_wd;
                    rr <= 1'b0;
                    if (is_clr) clr_wait <= 1'b1;
                end else if (hdr_go) begin : hdr
                    reg [3:0] si;  reg ok_s, ok_f;
                    rr <= 1'b1;  rrl <= ~pick1;
                    sl <= pick1;                          // (l_pop pops the header entry)
                    si = hit ? hit_i : free_i;
                    ok_s = hit | anyfree;
                    ok_f = (ffree_now > {{(FAW-5){1'b0}}, hcount} + RES) && !h_full;
                    left <= hcount;
                    if (!ok_s) begin
                        ev_sess_drop <= 1'b1;  ev_lane_drop[hl_lane] <= 1'b1;
                        begin   // always pushed; a full log FIFO refuses it and LOG_DROPS counts it
                            lg_push <= 1'b1;
                            lg_rec <= lrec(K_ERROR, hl_lane, E_SESS_FULL, 16'd0, eh[223:192], eh[239:224],
                                           {27'd0, sessions}, {128'd0, eh[127:0]});
                        end
                        st <= (hcount != 0) ? ST_SKIP : ST_IDLE;
                    end else if (!ok_f) begin
                        ev_in_drop <= 1'b1;  ev_lane_drop[hl_lane] <= 1'b1;
                        begin   // always pushed; a full log FIFO refuses it and LOG_DROPS counts it
                            lg_push <= 1'b1;
                            lg_rec <= lrec(K_ERROR, hl_lane, E_FIFO_FULL, 16'd0, eh[223:192], eh[239:224],
                                           32'd0, 256'd0);
                        end
                        st <= (hcount != 0) ? ST_SKIP : ST_IDLE;
                    end else begin
                        if (!hit) begin
                            s_used[si] <= 1'b1;
                            key[si] <= hkey;
                            addr[si] <= {hl_lane, eh[223:192], eh[239:224], eh[287:240]};
                        end
                        cur_sess <= si;  cur_lane <= hl_lane;
                        // id 0 is CTRL's: skip it on the wrap
                        dgram_id <= (dgram_id == 16'hFFFF) ? 16'd1 : dgram_id + 1'b1;
                        cur_id   <= (dgram_id == 16'hFFFF) ? 16'd1 : dgram_id + 1'b1;
                        cur_ts <= eh[191:128];
                        firstm <= 1'b1;
                        hwe <= 1'b1;
                        hwd <= {hcount == 0, 61'd0, (dgram_id == 16'hFFFF) ? 16'd1 : dgram_id + 16'd1, hl_lane,
                                eh[239:224], eh[223:192], eh[127:0]};
                        if (hcount != 0) st <= ST_FWD;
                    end
                end
            end
            ST_FWD: begin
                if (msg_go) begin
                    fwe <= ~byp;
                    fwd <= f_wd;
                    ev_msg <= 1'b1;
                    firstm <= 1'b0;
                    left <= left - 1'b1;
                    if (left == 6'd1) st <= ST_IDLE;
                end
            end
            ST_SKIP: begin
                if (msg_go) begin
                    left <= left - 1'b1;
                    if (left == 6'd1) st <= ST_IDLE;
                end
            end
            default: st <= ST_IDLE;
        endcase

        if (rst) begin
            st <= ST_IDLE;  s_used <= 16'd0;  clr_wait <= 1'b0;  dgram_id <= 16'd0;
            fwe <= 1'b0;  hwe <= 1'b0;
        end
    end
endmodule
`default_nettype wire
