// k7_trader shell around the strategy core: RX front end (tr_rx), core boundary, kill gate,
// OE back end (tr_tx), tick-to-trade stats (tr_t2t), event log (tr_log), parameters and
// counters, and the BAR0 registers 0xE00..0xFFC (map in k7_trader/README.md).
// Clocks: clk = tx_clk (gated 161.13 MHz, 156.25 M edges/s), everything protocol-side;
// uclk = PCIe user_clk, the register bus. Writes cross to clk in an async FIFO (applied there,
// logged as kind 0x20 code 1); counters cross back as a snapshot every 2^12 clk cycles.
// The register bus never waits for the core: reads are answered one uclk cycle after req.
// FCS speculation (tr_rx, tr_spec, tr_tx; k7_trader/README.md "FCS speculation"): MD messages reach the
// core before their frame's FCS; a failed datagram is followed by a rollback marker, and orders that
// depended on it are dropped or killed on the wire. The core gets a synthetic 'C' for each such order
// (injected here between datagrams, logged with a header record of code 3).
`default_nettype none
module tr_shell #(
    parameter [47:0] LOCAL_MAC = 48'h02_4B_37_00_00_6E,
    parameter [31:0] LOCAL_IP  = {8'd10, 8'd20, 8'd0, 8'd1},
    parameter [31:0] EX_IP     = {8'd10, 8'd20, 8'd0, 8'd2}, // exchange IP reset value (EX_IP register)
    parameter integer STATS_PERIOD = 15_625_000,     // clk cycles (100 ms)
    parameter integer HLS_CORE = 1                   // 2: the RTL strategy core (tr_strat_rtl), 1: the HLS core, 0: tr_strat_stub
) (
    input  wire         clk, rst_i,
    // RX beats from trader_port
    input  wire         rb_valid,
    input  wire [63:0]  rb_data,
    input  wire [7:0]   rb_keep,
    input  wire         rb_last,
    input  wire         rb_user,
    // order frames to trader_port
    output wire         ot_valid,
    input  wire         ot_ready,
    output wire [63:0]  ot_data,
    output wire [7:0]   ot_keep,
    output wire         ot_last,
    output wire         ot_user,             // last beat: kill the frame (FCS speculation)
    input  wire         link,                // SFP A up, any domain
    // register bus (uclk), region 0xE00..0xFFF
    input  wire         uclk, urst,
    input  wire         req, we,
    input  wire [11:2]  addr,
    input  wire [31:0]  wdata,
    output wire [31:0]  rdata,               // valid the cycle after req
    // uclk: tr_log's records for the log DMA (tr_logdma)
    input  wire         log_dma_mode,
    output wire         log_dma_ready,
    output wire [511:0] log_dma_data,
    input  wire         log_dma_take
);
    `include "tr_defs.vh"

    // local copy of the reset (the PCS reset net has a large fanout already); replicated by Vivado
    (* max_fanout = 64, shreg_extract = "no" *) reg rst = 1'b1;
    always @(posedge clk) rst <= rst_i;

    // ---------------- protocol clock ----------------
    reg [63:0] now_cyc = 64'd0, now_ns = 64'd0;
    reg [2:0]  frac = 3'd0;                  // ns = floor(cycles * 32 / 5)
    always @(posedge clk) begin
        now_cyc <= now_cyc + 1'b1;
        if (frac >= 3'd3) begin frac <= frac - 3'd3;  now_ns <= now_ns + 64'd7; end
        else              begin frac <= frac + 3'd2;  now_ns <= now_ns + 64'd6; end
        if (rst) begin now_cyc <= 64'd0;  now_ns <= 64'd0;  frac <= 3'd0; end
    end

    // ---------------- parameters (clk domain copies) ----------------
    reg [127:0] p_fv = 0, p_edge = 0, p_clip = 0, p_maxpos = 0;
    reg [3:0]   p_en = 4'd0;
    reg         p_kill = 1'b0;
    reg [15:0]  p_user = 16'd100;
    reg [31:0]  p_rate = 32'd1;
    reg [47:0]  p_exmac = 48'h02_4B_55_00_02_01;
    reg [31:0]  p_exip = EX_IP;
    reg [8:0]   p_kind_en = 9'h1FF;
    reg         t2t_clear = 1'b0;
    reg         clr_v = 1'b0;
    reg [511:0] clr_rec;
    wire        clr_busy;
    reg [31:0]  p_ack_to = 32'd1000;

    // protocol ms: exact floor(now_ns / 1e6)
    reg [63:0] now_ms = 64'd0;
    reg [19:0] ms_rem = 20'd0;                // now_ns mod 1e6
    wire [20:0] ms_nx = ms_rem + ((frac >= 3'd3) ? 21'd7 : 21'd6);
    always @(posedge clk) begin
        if (ms_nx >= 21'd1_000_000) begin ms_rem <= ms_nx - 21'd1_000_000;  now_ms <= now_ms + 1'b1; end
        else ms_rem <= ms_nx[19:0];
        if (rst) begin ms_rem <= 20'd0;  now_ms <= 64'd0; end
    end

    // parameter writes for the core: {id, sym, value}
    reg         pf_push = 1'b0;
    reg  [47:0] pf_d = 48'd0;
    wire        pf_room, pf_valid, pf_ready;   // pf_room: >= 2 free, as pf_push is registered
    wire [47:0] pf_q;
    tr_lfifo #(.W(48), .AW(3)) u_pf (.clk(clk), .rst(rst), .push(pf_push), .d(pf_d), .room(), .room2(pf_room),
        .valid(pf_valid), .q(pf_q), .pop(pf_ready));

    // ---------------- dgram ids ----------------
    wire        rx_id_req, tx_id_req, inj_id_req, rx_id_may, tx_id_may;
    reg  [15:0] idc = 16'd1;
    wire [15:0] rx_id = idc;
    wire [15:0] tx_id = idc + rx_id_req;
    // an injected 'C' takes its id only in a cycle where neither tr_rx nor tr_tx can take one (their id_may,
    // from registers), so its id is idc itself: no adder on the OE seq compare -> rx_id_req path into the log
    wire [15:0] inj_id = idc;
    always @(posedge clk) begin
        idc <= idc + rx_id_req + tx_id_req + inj_id_req;
        if (rst) idc <= 16'd1;
    end

    // ---------------- log ports ----------------
    // 0 input headers + message copies, 1 first-message copies (paired), 2 core, 3 OE out,
    // 4 RX errors / state, 5 misc (PCIe writes, kill gate, stats)
    localparam integer NS = 6;
    reg  [NS-1:0]     lp_push;
    reg  [NS*513-1:0] lp_rec;
    wire [NS-1:0]     lp_room;

    // ---------------- RX front end ----------------
    wire         e_valid;  wire [281:0] e_data;  wire e_pop;
    wire         sp_open, sp_close, sp_bad, sp_cur_v;  wire [7:0] sp_sq, sp_cur_sq;  wire [10:0] sp_left;
    wire         rx_lg_push;  wire [511:0] rx_lg_rec;
    wire         ev_md, ev_oe, ev_drop, ev_gap, ev_epoch;  wire [5:0] ev_nmsg;
    tr_rx #(.LOCAL_MAC(LOCAL_MAC), .LOCAL_IP(LOCAL_IP)) u_rx (
        .clk(clk), .rst(rst), .now_cyc(now_cyc), .now_ns(now_ns),
        .s_valid(rb_valid), .s_data(rb_data), .s_keep(rb_keep), .s_last(rb_last), .s_user(rb_user),
        .e_valid(e_valid), .e_data(e_data), .e_pop(e_pop),
        .id_req(rx_id_req), .id_may(rx_id_may), .id_in(rx_id),
        .lg_push(rx_lg_push), .lg_rec(rx_lg_rec), .lg_room(lp_room[4]),
        .ev_md(ev_md), .ev_oe(ev_oe), .ev_drop(ev_drop), .ev_gap(ev_gap), .ev_epoch(ev_epoch),
        .ev_nmsg(ev_nmsg),
        .sp_open(sp_open), .sp_close(sp_close), .sp_bad(sp_bad), .sp_sq(sp_sq),
        .sp_cur_v(sp_cur_v), .sp_cur_sq(sp_cur_sq), .sp_left(sp_left)
    );
    wire [8:0]   q_dep;  wire q_go, q_bad, q_good;
    tr_spec u_spec (.clk(clk), .sp_open(sp_open), .sp_close(sp_close), .sp_bad(sp_bad), .sp_sq(sp_sq),
        .sp_cur_v(sp_cur_v), .sp_cur_sq(sp_cur_sq), .sp_left(sp_left),
        .q_dep(q_dep), .q_go(q_go), .q_spec(), .q_bad(q_bad), .q_good(q_good));

    // ---------------- core boundary ----------------
    reg  [127:0] b_hdr = 0;
    reg  [127:0] b_tag = 0;                 // {rx_ts, peer ip, peer port, dgram id}
    reg  [15:0]  b_flags = 0;
    reg  [5:0]   b_left = 0;                // messages of the current datagram still to come
    reg          b_first = 1'b0;
    reg  [8:0]   b_dep = 9'd0;              // speculation dependency of the current datagram (tr_rx)
    wire         e_hdr = e_data[272];
    wire         c_ready;
    // synthetic 'C's for aborted orders (tr_tx), injected between datagrams as 1-message OE datagrams
    wire         sc_v;  wire [255:0] sc_msg;
    wire         inj_v, inj_room;  wire [255:0] inj_q;
    tr_lfifo #(.W(256), .AW(2)) u_inj (.clk(clk), .rst(rst), .push(sc_v), .d(sc_msg), .room(), .room2(inj_room),
        .valid(inj_v), .q(inj_q), .pop(inj_id_req));
    wire         inj_sel = inj_v & (b_left == 6'd0) & ~rx_id_may & ~tx_id_may;
    wire [15:0]  c_flags = inj_sel ? 16'h0006 :          // OE, first and last
                           b_flags & ~(b_first ? 16'h0000 : 16'h0018) | {13'd0, b_left == 6'd1, b_first, 1'b0};
    wire         b_md = b_flags[0];
    // a message goes to the core only when its log record(s) fit
    wire         c_valid = inj_sel ? lp_room[0] & lp_room[1]
                                   : e_valid & ~e_hdr & lp_room[0] & (~b_first | lp_room[1]);
    wire         c_acc = c_valid & c_ready;
    assign       inj_id_req = c_acc & inj_sel;
    wire [255:0] c_msg = inj_sel ? inj_q : e_data[255:0];
    wire [127:0] c_tag = inj_sel ? {now_cyc, 32'd0, 16'd0, inj_id} : b_tag;
    wire [8:0]   c_dep = inj_sel ? 9'd0 : b_dep;
    wire         h_room = lp_room[0];       // header of an empty datagram
    // orphan: a speculative datagram that failed before any of its messages reached the core (its header
    // record goes with its first message, so none was written): logged when the next header (its rollback
    // marker) pops, so every dgram id taken has its header record
    wire         orph = b_first & (b_left != 6'd0);
    wire         hsel = e_hdr & ~orph;      // header record fields: the entry at the head, else the current datagram
    assign e_pop = (c_acc & ~inj_sel) | (e_valid & e_hdr & ~inj_sel & ((e_data[21:16] != 6'd0 & ~orph) || h_room));
    // header record: code 1 (in), 3 for a synthetic datagram (the rollback marker, an injected 'C')
    wire         hr_synth = inj_sel | (hsel ? e_data[262] : b_flags[6]);
    wire [127:0] inj_hdr = {now_ns[47:0], 8'd0, 8'd0, 32'd0, 8'd2, 8'd1, 16'h454F};
    wire [511:0] hdr_rec = lrec(64'd0, K_HDR, hr_synth ? H_SYNTH : H_IN,
                                inj_sel ? inj_id : hsel ? e_data[255:240] : b_tag[15:0],
                                inj_sel ? 32'd0 : hsel ? e_data[223:192] : b_tag[63:32],
                                inj_sel ? 16'd0 : hsel ? e_data[239:224] : b_tag[31:16], 32'd0,
                                {128'd0, inj_sel ? inj_hdr : hsel ? e_data[127:0] : b_hdr});
    wire [511:0] msg_rec = lrec(64'd0, (b_md & ~inj_sel) ? K_MD_IN : K_OE_IN, 16'd0, c_tag[15:0], c_tag[63:32],
                                c_tag[31:16], 32'd0, c_msg);
    reg  [31:0]  n_fills = 0, n_rejects = 0, n_fillqty = 0;
    always @(posedge clk) begin
        if (e_valid & e_hdr & e_pop) begin
            b_hdr   <= e_data[127:0];
            b_tag   <= {e_data[191:128], e_data[223:192], e_data[239:224], e_data[255:240]};
            b_flags <= e_data[271:256];
            b_left  <= e_data[21:16];      // header byte 2: count
            b_first <= 1'b1;
            b_dep   <= e_data[281:273];
        end
        if (c_acc & ~inj_sel) begin
            b_first <= 1'b0;
            b_left  <= b_left - 1'b1;
            if (~b_md && e_data[7:0] == "E") begin
                n_fills <= n_fills + 1'b1;  n_fillqty <= n_fillqty + e_data[159:128];
            end
            if (~b_md && e_data[7:0] == "J") n_rejects <= n_rejects + 1'b1;
        end
        if (rst) begin b_first <= 1'b0;  b_left <= 6'd0; end
    end

    // ---------------- strategy core (stub; the HLS core goes here) ----------------
    wire         o_valid, o_ready, o_auxv;  wire [255:0] o_msg;  wire [31:0] o_aux;  wire [8:0] o_dep;
    wire         l_valid;  wire [511:0] l_rec;
    wire         ev_v;  wire [3:0] ev_code;
    wire [127:0] c_pos;  wire [255:0] c_eb, c_es;
    wire [31:0]  c_tmo, c_late, c_unm;
    reg  [255:0] n_dec = 256'd0;          // evaluations per decision code 1..8 (word code-1)
    always @(posedge clk) if (ev_v && ev_code != 4'd0 && ev_code <= 4'd8)
        n_dec[32*(ev_code-1) +: 32] <= n_dec[32*(ev_code-1) +: 32] + 1'b1;
    generate if (HLS_CORE == 2) begin : g_core
        tr_strat_rtl u_core (
        .clk(clk), .rst(rst),
        .s_valid(c_valid), .s_ready(c_ready), .s_msg(c_msg), .s_tag(c_tag), .s_flags(c_flags), .s_dep(c_dep),
        .o_valid(o_valid), .o_ready(o_ready), .o_msg(o_msg), .o_aux(o_aux), .o_auxv(o_auxv), .o_dep(o_dep),
        .l_valid(l_valid), .l_ready(lp_room[2]), .l_rec(l_rec), .ev_v(ev_v), .ev_code(ev_code),
        .p_fv(p_fv), .p_edge(p_edge), .p_clip(p_clip), .p_maxpos(p_maxpos), .p_en(p_en),
        .p_kill(p_kill), .p_user(p_user), .p_rate(p_rate), .p_ack_to(p_ack_to),
        .pr_valid(pf_valid), .pr_ready(pf_ready), .pr_id(pf_q[47:40]), .pr_sym(pf_q[39:32]), .pr_value(pf_q[31:0]),
        .now_ns(now_ns), .now_ms(now_ms), .pos_o(c_pos), .eb_o(c_eb), .es_o(c_es),
        .n_timeouts(c_tmo), .n_late(c_late), .n_unmatched(c_unm)
            );
    end else if (HLS_CORE) begin : g_core
        tr_strat_hls u_core (
        .clk(clk), .rst(rst),
        .s_valid(c_valid), .s_ready(c_ready), .s_msg(c_msg), .s_tag(c_tag), .s_flags(c_flags), .s_dep(c_dep),
        .o_valid(o_valid), .o_ready(o_ready), .o_msg(o_msg), .o_aux(o_aux), .o_auxv(o_auxv), .o_dep(o_dep),
        .l_valid(l_valid), .l_ready(lp_room[2]), .l_rec(l_rec), .ev_v(ev_v), .ev_code(ev_code),
        .p_fv(p_fv), .p_edge(p_edge), .p_clip(p_clip), .p_maxpos(p_maxpos), .p_en(p_en),
        .p_kill(p_kill), .p_user(p_user), .p_rate(p_rate), .p_ack_to(p_ack_to),
        .pr_valid(pf_valid), .pr_ready(pf_ready), .pr_id(pf_q[47:40]), .pr_sym(pf_q[39:32]), .pr_value(pf_q[31:0]),
        .now_ns(now_ns), .now_ms(now_ms), .pos_o(c_pos), .eb_o(c_eb), .es_o(c_es),
        .n_timeouts(c_tmo), .n_late(c_late), .n_unmatched(c_unm)
            );
    end else begin : g_core
        tr_strat_stub u_core (
        .clk(clk), .rst(rst),
        .s_valid(c_valid), .s_ready(c_ready), .s_msg(c_msg), .s_tag(c_tag), .s_flags(c_flags), .s_dep(c_dep),
        .o_valid(o_valid), .o_ready(o_ready), .o_msg(o_msg), .o_aux(o_aux), .o_auxv(o_auxv), .o_dep(o_dep),
        .l_valid(l_valid), .l_ready(lp_room[2]), .l_rec(l_rec), .ev_v(ev_v), .ev_code(ev_code),
        .p_fv(p_fv), .p_edge(p_edge), .p_clip(p_clip), .p_maxpos(p_maxpos), .p_en(p_en),
        .p_kill(p_kill), .p_user(p_user), .p_rate(p_rate), .p_ack_to(p_ack_to),
        .pr_valid(pf_valid), .pr_ready(pf_ready), .pr_id(pf_q[47:40]), .pr_sym(pf_q[39:32]), .pr_value(pf_q[31:0]),
        .now_ns(now_ns), .now_ms(now_ms), .pos_o(c_pos), .eb_o(c_eb), .es_o(c_es),
        .n_timeouts(c_tmo), .n_late(c_late), .n_unmatched(c_unm)
            );
    end endgenerate

    // ---------------- kill gate + OE back end ----------------
    wire         t_ready;
    wire         kill_drop = o_valid & p_kill;
    assign o_ready = p_kill ? lp_room[5] : t_ready;
    wire         tx_lg_push;  wire [511:0] tx_lg_rec;
    wire         t2t_v, ev_tx, ev_abort;  wire [31:0] t2t;
    tr_tx #(.LOCAL_MAC(LOCAL_MAC), .LOCAL_IP(LOCAL_IP)) u_tx (
        .clk(clk), .rst(rst), .now_cyc(now_cyc), .now_ns(now_ns), .ex_mac(p_exmac), .ex_ip(p_exip),
        .o_valid(o_valid & ~p_kill), .o_ready(t_ready), .o_msg(o_msg), .o_aux(o_aux), .o_auxv(o_auxv), .o_dep(o_dep),
        .q_dep(q_dep), .q_go(q_go), .q_bad(q_bad), .q_good(q_good), .kill(p_kill),
        .m_valid(ot_valid), .m_data(ot_data), .m_keep(ot_keep), .m_last(ot_last), .m_user(ot_user), .m_ready(ot_ready),
        .id_req(tx_id_req), .id_may(tx_id_may), .id_in(tx_id),
        .lg_push(tx_lg_push), .lg_rec(tx_lg_rec), .lg_room(lp_room[3]),
        .t2t_v(t2t_v), .t2t(t2t), .ev_tx(ev_tx),
        .sc_v(sc_v), .sc_msg(sc_msg), .sc_room(inj_room), .ev_abort(ev_abort)
    );

    wire [31:0] t_mn, t_mx, t_cnt;  wire [63:0] t_sum;  wire [31:0] hist_q;
    tr_t2t u_t2t (.clk(clk), .rst(rst), .v(t2t_v), .lat(t2t), .clear(t2t_clear),
        .mn(t_mn), .mx(t_mx), .cnt(t_cnt), .sum(t_sum), .uclk(uclk), .raddr(addr[6:2]), .hist_q(hist_q));

    // ---------------- PCIe writes: uclk -> clk ----------------
    // writes to RW / WO registers in 0xE00..0xFFC; others are ignored and not logged
    wire [6:0]  wix = addr[8:2];
    wire [6:0]  wpo = wix - 7'h10;
    wire        w_ok = (wix >= 7'h03 && wix <= 7'h09) || wix == 7'h0E || wix == 7'h0F ||
                       (wix >= 7'h10 && wix < 7'h30 && wpo[2:0] <= 3'd4);
    wire        u_wr = req & we & (addr[11:9] == 3'b111) & w_ok;
    wire        w_v;  wire [46:0] w_d;  wire w_pop;  wire w_rdy;
    axis_async_fifo #(.DEPTH(64), .DATA_WIDTH(47), .KEEP_ENABLE(0), .LAST_ENABLE(0), .USER_ENABLE(0),
        .FRAME_FIFO(0)) u_wcdc (
        .s_clk(uclk), .s_rst(urst),
        .s_axis_tdata({u_eseq_nx, addr[8:2], wdata}), .s_axis_tkeep(6'h3F), .s_axis_tvalid(u_wr), .s_axis_tready(w_rdy),
        .s_axis_tlast(1'b1), .s_axis_tid(8'd0), .s_axis_tdest(8'd0), .s_axis_tuser(1'b0),
        .m_clk(clk), .m_rst(rst),
        .m_axis_tdata(w_d), .m_axis_tkeep(), .m_axis_tvalid(w_v), .m_axis_tready(w_pop),
        .m_axis_tlast(), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(),
        .s_pause_req(1'b0), .s_pause_ack(), .m_pause_req(1'b0), .m_pause_ack(),
        .s_status_depth(), .s_status_depth_commit(), .s_status_overflow(), .s_status_bad_frame(),
        .s_status_good_frame(), .m_status_depth(), .m_status_depth_commit(), .m_status_overflow(),
        .m_status_bad_frame(), .m_status_good_frame()
    );
    wire [6:0]  wa = w_d[38:32];
    wire [31:0] wv = w_d[31:0];
    wire [6:0]  wo = wa - 7'h10;           // parameter word: symbol wo[4:3], field wo[2:0]

    // KILL: engaging is immediate and never lost, releasing is in order. p_kill = kill_fifo | eng_pend.
    // kill_fifo is set / cleared by the KILL writes as they are applied in order, so a release
    // takes effect (and its id-16 beat reaches the core) only after every write queued before it.
    // eng_pend covers the time until the engaging write gets there: uclk counts every 0->1 of its
    // KILL register in u_eseq (also when the write itself is lost) and sends it Gray-coded through
    // a 2-flop sync (e_seq); every queued write carries u_eseq as it is after the write, and a
    // popped KILL write sets p_seq to it. eng_pend = e_seq != p_seq, or the synced level is 1
    // (sequence changes are >= 2 uclk cycles apart, slower than clk samples). Engaging takes ~3 cycles,
    // ahead of queued writes and even with the FIFO full; a release takes effect when the KILL=0
    // write pops (in order), whichever CDC path is faster, and also after a lost KILL=1.
    // A write that finds the FIFO full is counted (WR_LOST, STATUS[1] sticky) and logged here as
    // 0x30 code 0x0120 (peer_ip = offset, aux = value of the last one lost, msg word 0 = total).
    reg  [31:0] u_kill = 32'd0;
    reg         kill_pend = 1'b0, kill_fifo = 1'b0;
    reg         fast_sent = 1'b0;   // an engage beat went out on the fast path, its KILL=1 write not yet popped
    reg  [7:0]  u_eseq = 8'd0, u_eseq_g = 8'd0;
    wire        u_eng = u_wr && addr[8:2] == 7'h04 && wdata[0] && !u_kill[0];
    wire [7:0]  u_eseq_nx = u_eseq + u_eng;
    (* ASYNC_REG = "TRUE" *) reg [7:0] eg_s1 = 8'd0, eg_s2 = 8'd0;
    (* ASYNC_REG = "TRUE" *) reg [1:0] kl_s = 2'b00;      // the KILL level itself
    function [7:0] g2b(input [7:0] g);                     // Gray -> binary
        integer k; begin g2b[7] = g[7]; for (k = 6; k >= 0; k = k - 1) g2b[k] = g2b[k + 1] ^ g[k]; end
    endfunction
    wire [7:0]  e_seq = g2b(eg_s2);
    reg  [7:0]  p_seq = 8'd0;
    // engaged while: the applied KILL write says so, or an engage has not been applied yet, or
    // the level is 1 right now (so even a wrap of the 8-bit sequence can never release early)
    wire        eng_pend = (e_seq != p_seq) | kl_s[1];
    reg  [31:0] u_lost = 32'd0;
    reg  [6:0]  u_lost_a = 7'd0;
    reg  [31:0] u_lost_v = 32'd0;
    reg         u_lost_t = 1'b0;
    (* ASYNC_REG = "TRUE" *) reg [2:0] lost_s = 3'd0;
    reg         lost_pend = 1'b0;
    always @(posedge uclk) begin
        if (u_wr && addr[8:2] == 7'h04) u_kill <= {31'd0, wdata[0]};
        u_eseq <= u_eseq_nx;
        u_eseq_g <= u_eseq_nx ^ (u_eseq_nx >> 1);
        if (u_wr && !w_rdy) begin
            u_lost <= u_lost + 1'b1;  u_lost_a <= addr[8:2];  u_lost_v <= wdata;  u_lost_t <= ~u_lost_t;
        end
        if (urst) begin u_kill <= 32'd0; end
    end

    // ---------------- misc log port + stats ----------------
    reg [31:0] n_kill = 0, n_orders = 0, n_md = 0, n_mdmsg = 0, n_oe = 0, n_oemsg = 0, n_drop = 0,
               n_gap = 0, n_epoch = 0, n_rollback = 0, n_abort = 0;
    reg [31:0] st_cnt = 0;
    reg        rp_act = 1'b0;           // parameter replay after a reset (below)
    reg [4:0]  rp_idx = 5'd0;
    reg [18:0] p_set = 19'd0;           // replay item written by the host since configuration (never reset)
    reg        st_pend = 1'b0, st_pend2 = 1'b0;
    reg        m_push = 1'b0;
    reg [512:0] m_rec = 513'd0;
    // host writes wait while the parameter replay after a reset runs (rp_hold): the replay always completes
    // before any host beat, so an ENABLE written right after a reset can never fire with a default USER.
`ifdef MUT_NO_RP_HOLD
    wire       rp_hold = 1'b0;
`else
    wire       rp_hold = rp_act;
`endif
    wire       w_go = w_v & lp_room[5] & ~clr_busy & pf_room & ~rp_hold;
    assign     w_pop = w_go & ~kill_drop;
    wire       pf_push_w = w_pop & ((wa >= 7'h04 && wa <= 7'h06) || wa == 7'h0F || (wa >= 7'h10 && wa < 7'h30));
    wire [31:0] log_drops, log_seq;
    always @(posedge clk) begin
        pf_push <= 1'b0;  t2t_clear <= 1'b0;  clr_v <= 1'b0;
        m_push <= 1'b0;
        st_cnt <= (st_cnt == STATS_PERIOD - 1) ? 32'd0 : st_cnt + 1'b1;
        if (st_cnt == STATS_PERIOD - 1) st_pend <= 1'b1;
        if (kill_drop & lp_room[5]) begin
            n_kill <= n_kill + 1'b1;
            m_push <= 1'b1;
            m_rec <= {1'b0, lrec(64'd0, K_ERROR, E_KILL_GATE, 16'd0, p_exip, 16'd9000,
                                                o_aux, o_msg)};
        end else if (w_go) begin
            // logged after it takes effect; a LOG_CLEAR record goes to tr_log's clear path
            if (wa == 7'h03 && wv[31]) begin
                clr_v <= 1'b1;
                clr_rec <= lrec(64'd0, K_STATE, S_PCIE_WRITE, 16'd0, {20'd0, 3'b111, wa, 2'b00}, 16'd0, wv, 256'd0);
            end else begin
                m_push <= 1'b1;
                m_rec <= {1'b0, lrec(64'd0, K_STATE, S_PCIE_WRITE, 16'd0,
                                     {20'd0, 3'b111, wa, 2'b00}, 16'd0, wv, 256'd0)};
            end
            case (wa)
                7'h03: p_kind_en <= wv[8:0];
                7'h0F: begin p_ack_to <= wv;  pf_push <= 1'b1;  pf_d <= {8'd19, 8'd0, wv};  p_set[18] <= 1'b1; end
                7'h04: begin               // in order: release only here, and its beat here
                    kill_fifo <= wv[0];
                    p_seq <= w_d[46:39];
                    // one id-16 beat per KILL write: an engaging KILL=1 write whose engage already
                    // went out on the fast path sends none; a KILL=0 write always beats (and settles
                    // any fast beat left by a lost KILL=1 write)
                    if (wv[0] & fast_sent & (w_d[46:39] != p_seq)) fast_sent <= 1'b0;
                    else begin
                        pf_push <= 1'b1;  pf_d <= {8'd16, 8'd0, 31'd0, wv[0] | (e_seq != w_d[46:39]) | kl_s[1]};
                    end
                    if (!wv[0]) fast_sent <= 1'b0;
                end
                7'h05: begin p_user <= wv[15:0];  pf_push <= 1'b1;  pf_d <= {8'd17, 8'd0, wv};  p_set[16] <= 1'b1; end
                7'h06: begin p_rate <= wv;  pf_push <= 1'b1;  pf_d <= {8'd18, 8'd0, wv};  p_set[17] <= 1'b1; end
                7'h07: p_exmac[31:0] <= wv;
                7'h08: p_exmac[47:32] <= wv[15:0];
                7'h09: t2t_clear <= wv[0];
                7'h0E: p_exip <= wv;
                default: ;
            endcase
            if (wa >= 7'h10 && wa < 7'h30) begin
                pf_push <= 1'b1;  pf_d <= {5'd0, wo[2:0] + 3'd1, 6'd0, wo[4:3], wv};
                if (wo[2:0] <= 3'd3) p_set[{wo[4:3], wo[1:0]}] <= 1'b1;
                case (wo[2:0])
                    3'd0: p_fv[32*wo[4:3] +: 32] <= wv;
                    3'd1: p_edge[32*wo[4:3] +: 32] <= wv;
                    3'd2: p_clip[32*wo[4:3] +: 32] <= wv;
                    3'd3: p_maxpos[32*wo[4:3] +: 32] <= wv;
                    3'd4: p_en[wo[4:3]] <= wv[0];
                    default: ;
                endcase
            end
        end else if (lost_pend & lp_room[5]) begin
            lost_pend <= 1'b0;
            m_push <= 1'b1;
            m_rec <= {1'b0, lrec(64'd0, K_ERROR, E_WR_LOST, 16'd0, {20'd0, 3'b111, u_lost_a, 2'b00}, 16'd0,
                                 u_lost_v, {224'd0, u_lost})};
        end else if (st_pend2 & ~st_pend & lp_room[5]) begin
            st_pend2 <= 1'b0;
            m_push <= 1'b1;
            // as trsim: peer_ip = late responses, aux = unmatched (counted by the core)
            m_rec <= {1'b0, lrec(64'd0, K_STATS, 16'd2, 16'd0, c_late, 16'd0, c_unm, n_dec)};
        end else if (st_pend & lp_room[5]) begin
            st_pend <= 1'b0;  st_pend2 <= 1'b1;
            m_push <= 1'b1;
            // as trsim: peer_ip = OE datagrams in, peer_port = drops, aux = datagrams out; msg u32:
            // orders, fills, filled qty, rejects, gaps, epochs, timeouts (core), MD datagrams
            m_rec <= {1'b0, lrec(64'd0, K_STATS, 16'd1, 16'd0, n_oe, n_drop[15:0], n_orders,
                {n_md, c_tmo, n_epoch, n_gap, n_rejects, n_fillqty, n_fills, n_orders})};
        end
        if (ev_tx) n_orders <= n_orders + 1'b1;
        if (ev_md) begin n_md <= n_md + 1'b1;  n_mdmsg <= n_mdmsg + ev_nmsg; end
        if (ev_oe) begin n_oe <= n_oe + 1'b1;  n_oemsg <= n_oemsg + ev_nmsg; end
        if (ev_drop) n_drop <= n_drop + 1'b1;
        if (ev_gap) n_gap <= n_gap + 1'b1;
        if (ev_epoch) n_epoch <= n_epoch + 1'b1;
        if (sp_close & sp_bad) n_rollback <= n_rollback + 1'b1;
        if (ev_abort) n_abort <= n_abort + 1'b1;
        // KILL level and its param beat (lower priority than a write's beat)
        eg_s1 <= u_eseq_g;  eg_s2 <= eg_s1;  kl_s <= {kl_s[0], u_kill[0]};
        p_kill <= kill_fifo | eng_pend;
        if (eng_pend & ~p_kill) kill_pend <= 1'b1;                             // engage now: beat
        if (kill_pend && !pf_push_w && pf_room) begin
            kill_pend <= 1'b0;  pf_push <= 1'b1;  pf_d <= {8'd16, 8'd0, 31'd0, p_kill};  fast_sent <= 1'b1;
        end
        // a KILL=1 write that pops before its fast beat went out carries the beat itself
        if (w_pop && wa == 7'h04 && wv[0]) kill_pend <= 1'b0;
        // parameter replay after a reset (rst also resets the strategy core and with it its own parameter
        // copy, while p_fv..p_ack_to here survive and are what BAR0 reads back): one beat per free cycle, lowest
        // priority (after a write's beat and the KILL beat), from the shell's copies: fv / edge / clip / max_pos
        // of the 4 symbols (ids 1..4), then USER (17), RATE (18), ACK_TO (19). p_en stays cleared by the reset
        // (and the core's enables are 0 after it), so trading is off until the host re-enables a symbol, and
        // then the core has its parameters again. Only items the host has written since configuration are
        // replayed (p_set), so the reset at power-up sends nothing and the core logs nothing extra; after a later
        // reset the core logs each replayed item as a normal S_PARAM record. Host writes are held
        // (rp_hold) while the replay runs, so it completes before any host beat: USER / RATE / ACK_TO are in place
        // before a host ENABLE reaches the core, and a host write's beat (newer value) always follows the replay's.
`ifdef MUT_SKIP_LO
        if (rp_act && !rst && (!p_set[rp_idx] || (rp_idx >= `MUT_SKIP_LO && rp_idx <= `MUT_SKIP_HI))) begin
`else
        if (rp_act && !rst && !p_set[rp_idx]) begin              // never written: the core's default holds
`endif
            rp_idx <= rp_idx + 5'd1;
            if (rp_idx == 5'd18) rp_act <= 1'b0;
        end else if (rp_act && !rst && !pf_push_w && !(kill_pend && pf_room) && pf_room) begin
            pf_push <= 1'b1;
            case (rp_idx)
                5'd16:   pf_d <= {8'd17, 8'd0, 16'd0, p_user};
                5'd17:   pf_d <= {8'd18, 8'd0, p_rate};
                5'd18:   pf_d <= {8'd19, 8'd0, p_ack_to};
                default: case (rp_idx[1:0])
                    2'd0: pf_d <= {8'd1, 6'd0, rp_idx[3:2], p_fv[32*rp_idx[3:2] +: 32]};
                    2'd1: pf_d <= {8'd2, 6'd0, rp_idx[3:2], p_edge[32*rp_idx[3:2] +: 32]};
                    2'd2: pf_d <= {8'd3, 6'd0, rp_idx[3:2], p_clip[32*rp_idx[3:2] +: 32]};
                    default: pf_d <= {8'd4, 6'd0, rp_idx[3:2], p_maxpos[32*rp_idx[3:2] +: 32]};
                endcase
            endcase
            rp_idx <= rp_idx + 5'd1;
            if (rp_idx == 5'd18) rp_act <= 1'b0;
        end
        lost_s <= {lost_s[1:0], u_lost_t};
        if (lost_s[2] != lost_s[1]) lost_pend <= 1'b1;
        if (rst) begin
`ifndef MUT_NO_REPLAY
            rp_act <= 1'b1;
`endif
            rp_idx <= 5'd0;
            p_en <= 4'd0;  p_kill <= 1'b0;  kill_pend <= 1'b0;  kill_fifo <= 1'b0;  fast_sent <= 1'b0;  p_seq <= e_seq;  p_kind_en <= 9'h1FF;  st_pend <= 1'b0;  st_cnt <= 32'd0;
        end
    end

    // log ports 0..4
    always @* begin
        lp_push[0] = c_acc | (e_valid & e_hdr & e_pop & ~inj_sel & (e_data[21:16] == 6'd0 || orph));
        lp_rec[0 +: 513] = c_acc ? ((b_first | inj_sel) ? {1'b1, hdr_rec} : {1'b0, msg_rec}) : {1'b0, hdr_rec};
        lp_push[1] = c_acc & (b_first | inj_sel);
        lp_rec[513 +: 513] = {1'b0, msg_rec};
        lp_push[2] = l_valid;
        lp_rec[1026 +: 513] = {1'b0, l_rec};
        lp_push[3] = tx_lg_push;
        lp_rec[1539 +: 513] = {1'b0, tx_lg_rec};
        lp_push[4] = rx_lg_push;
        lp_rec[2052 +: 513] = {1'b0, rx_lg_rec};
        lp_push[5] = m_push;
        lp_rec[2565 +: 513] = m_rec;
    end

    // ---------------- user side: registers ----------------
    wire        u_rd = req & ~we & (addr[11:9] == 3'b111);
    wire        u_clear = u_wr & (addr[8:2] == 7'h03) & wdata[31];
    wire [31:0] log_rdata;
    tr_log #(.NS(NS), .STAMP(6'b111111)) u_log (
        .clk(clk), .rst(rst), .now_ns(now_ns), .push(lp_push), .rec(lp_rec), .room(lp_room),
        .kind_en(p_kind_en), .clr_v(clr_v), .clr_rec(clr_rec), .clr_busy(clr_busy), .drops(log_drops), .seq_last(log_seq),
        .uclk(uclk), .urst(urst),
        .rd_count(u_rd & (addr[8:2] == 7'h00)), .rd_data(u_rd & (addr[8:2] == 7'h01)),
        .clear(u_clear), .rdata(log_rdata), .u_seq(u_seq), .u_drops(u_drops),
        .dma_mode(log_dma_mode), .dma_ready(log_dma_ready), .dma_data(log_dma_data), .dma_take(log_dma_take)
    );

    // counters -> uclk (snapshot)
    localparam integer NW = 42;
    reg  [32*NW-1:0] snap = 0, snap_u = 0;
    reg  [11:0]      sc = 12'd0;
    reg              stg = 1'b0;
    always @(posedge clk) begin
        sc <= sc + 1'b1;
        if (&sc) begin
            snap <= {n_abort, n_rollback, c_es, c_eb, c_pos, t_sum, t_cnt, t_mx, t_mn, log_seq, log_drops, n_fillqty, n_rejects, n_fills,
                     n_epoch, n_gap, n_drop, n_kill, n_orders, n_oemsg, n_oe, n_mdmsg, n_md, 32'd0};
            stg <= ~stg;
        end
    end
    (* ASYNC_REG = "TRUE" *) reg [2:0] stg_s = 3'd0;
    (* ASYNC_REG = "TRUE" *) reg [1:0] link_s = 2'd0;
    always @(posedge uclk) begin
        stg_s <= {stg_s[1:0], stg};
        link_s <= {link_s[0], link};
        if (stg_s[2] != stg_s[1]) snap_u <= snap;
    end
    // snap_u words: 1 md, 2 mdmsg, 3 oe, 4 oemsg, 5 orders, 6 kill, 7 drop, 8 gap, 9 epoch,
    // 10 fills, 11 rejects, 12 fillqty, 13 log drops, 14 log seq, 15 t2t min, 16 max, 17 count,
    // 18 sum lo, 19 sum hi, ..., 40 spec rollbacks, 41 spec aborts
    function [31:0] sw(input integer n); sw = snap_u[32*n +: 32]; endfunction

    // read-back of the RW registers: the values the clk side has APPLIED (a write that was lost
    // never shows), copied to uclk at most 16 clk cycles after they change
    localparam integer PW = 28;
    reg  [32*PW-1:0] pv = 0, pv_u = 0;
    reg  [3:0]       pc = 4'd0;
    reg              pvt = 1'b0;
    integer q;
    always @(posedge clk) begin
        pc <= pc + 1'b1;
        if (&pc) begin
            pv[0 +: 32*8] <= {p_ack_to, p_exip, {16'd0, p_exmac[47:32]}, p_exmac[31:0], p_rate, {16'd0, p_user},
                              {31'd0, p_kill}, {23'd0, p_kind_en}};
            for (q = 0; q < 4; q = q + 1)
                pv[32*(8 + 5*q) +: 160] <= {{31'd0, p_en[q]}, p_maxpos[32*q +: 32], p_clip[32*q +: 32],
                                            p_edge[32*q +: 32], p_fv[32*q +: 32]};
            pvt <= ~pvt;
        end
    end
    (* ASYNC_REG = "TRUE" *) reg [2:0] pvt_s = 3'd0;
    always @(posedge uclk) begin
        pvt_s <= {pvt_s[1:0], pvt};
        if (pvt_s[2] != pvt_s[1]) pv_u <= pv;
    end
    function [31:0] pw(input integer n); pw = pv_u[32*n +: 32]; endfunction
    wire [31:0] u_seq, u_drops;

    // Register read mux. Every word of 0xE00..0xFFC is wired to its source in a 128-entry table at
    // elaboration time (no address arithmetic in the read path), so the read is a plain 128:1 mux on
    // addr[8:2]: this was the design's worst userclk path (7 LUT levels with the pidx / sw index
    // adders, +0.022 ns at 555d02b). The table is the same map as before:
    //   0x02 LOG_DROPS, 0x03..0x08 pw 0..5, 0x0A "TRDR", 0x0B STATUS, 0x0C T2T_SUM_HI, 0x0D LOG_SEQ,
    //   0x0E/0x0F pw 6/7, 0x10 + 8 s + f (f 0..4) per-symbol pw 8 + 5 s + f, 0x30..0x3B sw 1..12,
    //   0x3C..0x3F sw 15..18, 0x60..0x73 sw 20..39, 0x74 WR_LOST; 0x00/0x01 (log) and 0x40..0x5F
    //   (histogram) come from their own blocks below; everything else reads 0.
    reg [31:0] r_q = 32'd0;
    wire [6:0] ua = addr[8:2];
    reg        r_log = 1'b0, r_hist = 1'b0;
    wire [31:0] rtab [0:127];
    genvar gi;
    generate for (gi = 0; gi < 128; gi = gi + 1) begin : g_rtab
        if (gi == 2)                                      assign rtab[gi] = u_drops;
        else if (gi >= 3 && gi <= 8)                      assign rtab[gi] = pv_u[32*(gi - 3) +: 32];
        else if (gi == 10)                                assign rtab[gi] = 32'h54524452;   // "TRDR"
        else if (gi == 11)                                assign rtab[gi] = {30'd0, u_lost != 32'd0, link_s[1]};
        else if (gi == 12)                                assign rtab[gi] = snap_u[32*19 +: 32];
        else if (gi == 13)                                assign rtab[gi] = u_seq;
        else if (gi == 14 || gi == 15)                    assign rtab[gi] = pv_u[32*(gi - 8) +: 32];
        else if (gi >= 16 && gi < 48 && (gi % 8) <= 4)    assign rtab[gi] = pv_u[32*(8 + 5*((gi - 16) / 8) + (gi % 8)) +: 32];
        else if (gi >= 48 && gi <= 59)                    assign rtab[gi] = snap_u[32*(gi - 47) +: 32];
        else if (gi >= 60 && gi <= 63)                    assign rtab[gi] = snap_u[32*(gi - 45) +: 32];
        else if (gi >= 96 && gi < 116)                    assign rtab[gi] = snap_u[32*(gi - 76) +: 32];
        else if (gi == 116)                               assign rtab[gi] = u_lost;           // 0xFD0 WR_LOST
        else if (gi == 117 || gi == 118)                  assign rtab[gi] = snap_u[32*(gi - 77) +: 32];  // 0xFD4 SPEC_ROLLBACKS, 0xFD8 SPEC_ABORTS
        else                                              assign rtab[gi] = 32'd0;
    end endgenerate
    always @(posedge uclk) begin
        if (req) begin
            r_log  <= addr[8:2] == 7'h00 || addr[8:2] == 7'h01;
            r_hist <= addr[8] & ~addr[7];
            r_q    <= rtab[ua];
        end
    end
    assign rdata = r_log ? log_rdata : r_hist ? hist_q : r_q;
endmodule
`default_nettype wire
