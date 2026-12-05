// ex_tx datagram order (R3, e8c3925: an MD datagram overtaken by the next one on both lanes). Random OE
// and MD word streams with the tap's boundary rules (OE: new datagram on a session change or after
// `last` / 40; MD: after `last` / 40 or on a snapshot flag change), random lane TX backpressure, two MD
// destinations. From the output header records (one per frame, in TX order) it checks:
//   MD, per destination lane: sequenced datagrams in MD seq order without gaps (seq = previous seq +
//   count), snapshots carrying the next number;
//   OE, per session: datagram ids (assigned at assembly) increasing, i.e. never reordered; seq = previous
//   seq + count (that one alone could not fail: the OE seq is assigned at emission).
// The random phase also sends OE and MD epoch beats (each closes the open datagram; the new epoch must
// follow every datagram before it, seq restarting at 1) and alternates 192 us stretches with `last` at 1 %
// and longer lane stalls, so datagrams close at 40 messages with the other buffer full.
// A directed phase first pins R3's e8c3925 pattern (right after a snapshot, a count-1 X overtaking a
// count-2 E + Q while an OE frame keeps the emitter busy), sweeping the X arrival over 0..80 cycles.
`timescale 1ns/1ps
module tb_txorder;
    `include "ex_defs.vh"
    reg clk = 0;  always #3.2 clk = ~clk;
    reg rst = 1;
    reg [63:0] now = 0;  always @(posedge clk) now <= now + 1;
    reg         bo_valid = 0;  reg [277:0] bo_data = 0;  reg [16:0] bo_dg = 0;  wire bo_ready;
    reg         bm_valid = 0;  reg [258:0] bm_data = 0;  reg [16:0] bm_dg = 0;  wire bm_ready;
    wire [3:0]  s_idx;  wire [7:0] t_idx;
    wire [97:0] s_addr = {s_idx[1:0], 32'h0A000000 | s_idx, 16'd5000 + s_idx, 48'h020000000000 | s_idx};
    reg  [3:0]  tx_ready = 4'hF;
    wire [3:0]  tx_valid;  wire [127:0] tx_data;  wire [15:0] tx_keep;  wire tx_last;   // 2 beats per word (ku5p-symtx)
    wire        lg_push;  wire [511:0] lg_rec;
    localparam [96:0] D1 = {1'b1, 48'h024B3700006E, 32'h0A140001, 16'd9100};
    localparam [96:0] D2 = {1'b1, 48'h248A076E19B0, 32'h0A1E0002, 16'd9100};
    ex_tx dut (.clk(clk), .rst(rst), .now_cyc(now), .now_ns(now * 6),
        .bo_valid(bo_valid), .bo_data(bo_data), .bo_dg(bo_dg), .bo_close(1'b0), .bo_ready(bo_ready),
        .bm_valid(bm_valid), .bm_data(bm_data), .bm_dg(bm_dg), .bm_ready(bm_ready),
        .s_idx(s_idx), .s_addr(s_addr), .clr_done(), .t_idx(t_idx), .t_cyc(64'd0),
        .lane_addr({4{80'h024B55000001_0A000001}}), .md_dst({97'd0, D2, D1, 97'd0}),
        .tx_valid(tx_valid), .tx_data(tx_data), .tx_keep(tx_keep), .tx_last(tx_last), .tx_ready(tx_ready),
        .lg_push(lg_push), .lg_rec(lg_rec), .oe_epoch(), .md_epoch(), .md_seq(), .ev_lane_tx(), .ev_dgram_out());

    integer seed = 1, rs = 1, err = 0, nmd = 0, nsnap = 0, noe = 0, cycles = 0;
    function integer rnd(input integer n); begin rnd = $unsigned($random(rs)) % n; end endfunction
    reg        directed = 1;                     // directed phase first (see `dir`)
    reg        ll = 0;                           // random phase: low-`last` stretches (40-message datagrams)
    // ku5p-symtx (per-symbol engines, review-am): stretches where two engines' OE words interleave per word at the tap,
    // engine B always for session 1, engine A for session 1 or 2 (so session 1 gets words from both engines in turn)
    reg        ilv = 0, ilv_t = 0;  reg [3:0] ilv_a = 4'd1;  integer n_ilv = 0;
    integer    rdy;
    always @(posedge clk) begin
        rdy = ll ? 40 : 70;                      // longer lane stalls in the low-`last` stretches
        tx_ready <= directed ? 4'hF : {rnd(100) < rdy, rnd(100) < rdy, rnd(100) < rdy, rnd(100) < rdy};
    end

    // ---------------- stimulus with the tap's boundary rules ----------------
    reg        oe_open = 0;  reg [3:0] oe_sess = 0;  reg [5:0] oe_n = 0;
    reg        md_open = 0;  reg md_snap = 0;  reg [5:0] md_n = 0;
    reg [15:0] id = 0;
    integer    k;
    // directed phase (runs first): see `dir` below
    localparam integer DMAX = 80;
    integer    d_mi = 0, d_wait = 0, d_dly = 0, d_idle = 0, d_iter = 0, d_err0 = 0;  reg d_go = 0;
    always @(posedge clk) if (!rst) begin
        cycles = cycles + 1;
        if (bo_valid && bo_ready) begin
            if (bo_data[261]) begin oe_open = 0; oe_n = 0; end          // epoch beat: closes the open datagram
            else begin
                oe_open = !(bo_data[260] || (bo_dg[16] ? 1 : oe_n + 1) == 40);
                oe_n = bo_dg[16] ? 1 : oe_n + 1;  oe_sess = bo_data[259:256];
            end
            bo_valid <= 0;
        end
        if (bm_valid && bm_ready) begin
            if (bm_data[258]) begin md_open = 0; md_n = 0; end
            else begin
                md_open = !(bm_data[256] || (bm_dg[16] ? 1 : md_n + 1) == 40);
                md_n = bm_dg[16] ? 1 : md_n + 1;  md_snap = bm_data[257];
            end
            bm_valid <= 0;
        end
        if (directed) begin : dir
            // R3's e8c3925 shape, pinned: right after a snapshot datagram (buffer A, two copies) an
            // E + Q datagram (count 2, buffer B) waits. In the cycle the emitter releases A (the
            // decision after A's last copy, with no OE pending) one OE frame arrives and takes the
            // emitter; d_dly cycles later a count-1 X refills A. Swept over d_dly, one of them makes
            // A full exactly when the OE frame is done: the pre-fix m_old still named A then, so X
            // went out before E + Q (no lane backpressure here, so every d_dly is one exact timing).
            reg nw;  reg sn;  reg lst;
            if ((!bm_valid || bm_ready) && (d_mi < 10 || (d_mi == 10 && d_go && d_wait == d_dly))) begin
                sn = d_mi < 8;  lst = (d_mi == 7) || (d_mi == 9) || (d_mi == 10);
                nw = !md_open || sn != md_snap;
                bm_valid <= 1;  bm_data <= {1'b0, sn, lst, 248'd0, (d_mi == 10) ? 8'h58 : (d_mi == 9) ? 8'h51 : 8'h45};
                if (nw) id = id + 1;
                bm_dg <= {nw, id};
                d_mi = d_mi + 1;
            end else if (d_mi == 10 && d_go) d_wait = d_wait + 1;
            // the release decision of A: emitter idle, no OE, A locked with no destination left
            if (!d_go && d_mi == 10 && dut.st == 2'd0 && !dut.busy_out && !dut.jo_v && !dut.o_ep && dut.m_lock &&
                dut.f_dst == 3'd3 && (!bo_valid || bo_ready)) begin
                nw = !oe_open || oe_sess != 4'd0;
                bo_valid <= 1;  bo_data <= {16'd1, 1'b0, 1'b1, 4'd0, 224'd0, 32'h0000_0041};
                if (nw) id = id + 1;
                bo_dg <= {nw, id};
                d_go = 1;
            end
            // next iteration once everything is sent and the emitter is idle
            if (d_mi == 11 && !bm_valid && !bo_valid && dut.m_full == 2'b00 && dut.o_full == 2'b00 &&
                dut.st == 2'd0 && tx_valid == 4'd0) begin
                d_idle = d_idle + 1;
                if (d_idle == 20) begin
                    d_idle = 0;  d_mi = 0;  d_wait = 0;  d_go = 0;  d_iter = d_iter + 1;
                    if (d_dly == DMAX) directed = 0; else d_dly = d_dly + 1;
                end
            end else d_idle = 0;
        end else if ((!bo_valid || bo_ready) && rnd(100) < 35) begin : oe
            reg [3:0] s;  reg nw;
            if (rnd(1000) < 3) begin                 // OE epoch beat (CLEAR): no datagram word
                bo_valid <= 1;  bo_data <= {16'd0, 1'b1, 1'b0, 4'd0, 256'd0};  bo_dg <= {1'b0, id};
            end else begin
                if (ilv) begin
                    ilv_t = ~ilv_t;
                    if (rnd(100) < 10) ilv_a = (ilv_a == 4'd1) ? 4'd2 : 4'd1;
                    s = ilv_t ? 4'd1 : ilv_a;  n_ilv = n_ilv + 1;
                end else
                s = (rnd(100) < (ll ? 98 : 70) && oe_open) ? oe_sess : rnd(4);
                nw = !oe_open || s != oe_sess;
                bo_valid <= 1;  bo_data <= {16'd1, 1'b0, rnd(100) < (ll ? 1 : 40), s, 224'd0, 32'h0000_0041};
                if (nw) id = id + 1;
                bo_dg <= {nw, id};
            end
        end
        if (!directed && (!bm_valid || bm_ready) && rnd(100) < 45) begin : md
            reg sn;  reg nw;
            if (rnd(1000) < 3) begin                 // MD epoch beat
                bm_valid <= 1;  bm_data <= {1'b1, 1'b0, 1'b0, 256'd0};  bm_dg <= {1'b0, id};
            end else begin
                sn = rnd(100) < (ll ? 0 : 6);
                nw = !md_open || sn != md_snap;
                bm_valid <= 1;  bm_data <= {1'b0, sn, rnd(100) < (ll ? 1 : 45), 248'd0, 8'h51};
                if (nw) id = id + 1;
                bm_dg <= {nw, id};
            end
        end
        if (!directed && cycles % 30000 == 0) ll = ~ll;
        if (!directed && cycles % 30000 == 15000) ilv = ~ilv;
    end

    // ---------------- checks on the header records (TX order) ----------------
    reg [31:0] md_nx [0:3];  reg [31:0] oe_nx [0:15];
    reg [15:0] oe_lid [0:15];   // last datagram id sent per OE session (the tap's id, assigned at assembly)
    reg [7:0]  md_ep [0:3];  reg [7:0] oe_ep = 1;
    integer    n40_oe = 0, n40_md = 0, nep_oe = 0, nep_md = 0;
    // epochs run 1..255, 1, ...; a new epoch is ahead by 1 (more if several beats came with no frame
    // between them), never behind: forward distance 1..20
    function fwd(input [7:0] n, input [7:0] o); integer d; begin d = (n - o + 255) % 255; fwd = d >= 1 && d <= 20; end endfunction
    initial begin
        for (k = 0; k < 4; k = k + 1) md_ep[k] = 1;
        for (k = 0; k < 4; k = k + 1) md_nx[k] = 1;
        for (k = 0; k < 16; k = k + 1) begin oe_nx[k] = 1; oe_lid[k] = 0; end
    end
    always @(posedge clk) if (lg_push) begin : chk
        reg [127:0] h;  reg [1:0] ln;  reg [31:0] sq, ip;  reg [5:0] cnt;  reg sn;
        h = lg_rec[383:256];  ln = lg_rec[81:80];  sq = h[63:32];  cnt = h[21:16];  sn = h[72];  ip = lg_rec[191:160];
        if (h[15:0] == 16'h444D) begin
            // MD epoch beat: on every lane the new epoch follows all datagrams before it, seq from 1
            if (h[71:64] != md_ep[ln]) begin
                if (!fwd(h[71:64], md_ep[ln])) begin
                    if (err < 400) $display("FAIL MD lane %0d: epoch %0d after %0d (t=%0t)", ln, h[71:64], md_ep[ln], $time);
                    err = err + 1;
                end
                md_ep[ln] = h[71:64];  md_nx[ln] = 1;  if (ln == 1) nep_md = nep_md + 1;
            end
            if (cnt == 40) n40_md = n40_md + 1;
            if (sq != md_nx[ln]) begin
                if (err < 400) $display("FAIL MD lane %0d: seq %0d count %0d%s, expected %0d (t=%0t)", ln, sq, cnt, sn ? " snapshot" : "", md_nx[ln], $time);
                err = err + 1;
            end
            if (!sn) md_nx[ln] = sq + cnt;
            if (sn) nsnap = nsnap + 1; else nmd = nmd + 1;
        end else if (h[15:0] == 16'h454F) begin
            // OE epoch beat: every OE datagram before it is sent first; then every session's seq is 1 again
            if (h[71:64] != oe_ep) begin
                if (!fwd(h[71:64], oe_ep)) begin
                    if (err < 400) $display("FAIL OE: epoch %0d after %0d (t=%0t)", h[71:64], oe_ep, $time);
                    err = err + 1;
                end
                oe_ep = h[71:64];  nep_oe = nep_oe + 1;
                for (k = 0; k < 16; k = k + 1) oe_nx[k] = 1;
            end
            if (cnt == 40) n40_oe = n40_oe + 1;
            if (sq != oe_nx[ip[3:0]]) begin
                if (err < 400) $display("FAIL OE session %0d: seq %0d, expected %0d (t=%0t)", ip[3:0], sq, oe_nx[ip[3:0]], $time);
                err = err + 1;
            end
            oe_nx[ip[3:0]] = sq + cnt;  noe = noe + 1;
            // the OE header seq is taken when the frame is emitted (sseq[]), so the check above holds in
            // any emission order; the datagram id is assigned at assembly, so it shows a reorder (PR #70 review)
            if (lg_rec[127:112] <= oe_lid[ip[3:0]]) begin
                if (err < 400) $display("FAIL OE session %0d order: datagram id %0d after %0d (t=%0t)", ip[3:0], lg_rec[127:112], oe_lid[ip[3:0]], $time);
                err = err + 1;
            end
            oe_lid[ip[3:0]] = lg_rec[127:112];
        end
    end

    initial begin
        if ($value$plusargs("seed=%d", seed)) ;
        rs = seed;
        repeat (20) @(posedge clk); rst = 0;
        wait (!directed);
        $display("directed: %0d iterations (X 0..%0d cycles after the OE frame), %0d order errors", d_iter, DMAX, err);
        d_err0 = err;
        #2ms;
        $display("%0d MD frames (%0d snapshot), %0d OE frames, %0d order errors", nmd, nsnap, noe, err);
        $display("coverage: %0d OE / %0d MD epoch changes, %0d OE / %0d MD 40-message datagrams", nep_oe, nep_md, n40_oe, n40_md);
        if (nmd < 1000 || noe < 1000) begin $display("FAIL too little traffic"); err = err + 1; end
        if (nep_oe == 0 || nep_md == 0 || n40_oe == 0 || n40_md == 0) begin $display("FAIL coverage: no epoch beat or 40-message datagram"); err = err + 1; end
        $display("coverage: %0d OE words in per-word two-engine interleave stretches", n_ilv);
        if (n_ilv < 1000) begin $display("FAIL coverage: too few interleaved OE words"); err = err + 1; end
        if (!err) $display("PASS txorder");
        $finish;
    end
endmodule
