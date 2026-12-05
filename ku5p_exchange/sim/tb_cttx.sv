// Cut-through TX bench (tx-ex-cttx): an ex_tx-like writer in the core clock (156.25 MHz) -> the lane TX
// FIFO (axis_async_fifo as in ex_core) -> ex_txgate -> link_port's aux port (real MAC, TX FIFO not a frame
// FIFO) -> XGMII -> a peer verilog-ethernet RX MAC that checks every frame.
// +MODE=0 lane clock = core frequency (other phase)   1 = lane +200 ppm   2 = lane -200 ppm
//       3 = rtl-2's gated clock: 161.13 MHz with one edge in 33 held (156.25 M edges/s)
//       4 / 5 = the gated clock at +200 / -200 ppm (review-ll: core on the system oscillator, lanes on the QSFP one)
// Phase 1 (+N= frames, default 1500): frames of 1..40 messages (90..1338 bytes), written as ex_tx writes
//   them (one beat per core cycle, no gaps inside a frame), random gaps between frames. Every frame must
//   arrive byte for byte with a good FCS; CNT_TX_ABORT (the gate's abort pulses) must stay 0.
// Phase 2: the writer stalls 40 core cycles inside one frame (a fault): that frame must arrive as a bad
//   frame (/E/), never as a short good one; exactly one abort; the frames after it are exact.
// Phase 3: the FIFO's write side is reset inside a frame (a core reset): that frame must arrive bad (the
//   FIFO's tlast + tuser goes out as /E/); the frames after it are exact.
// Phase 4 (review-dromos): responder traffic (ARP, UDP echo up to 1400 B) from a peer mixed with 1500 aux
//   frames: every aux frame and every reply exact, no aborts.
// Phase 5 (review-dromos): 3000 frames with random writer stalls (1..60 cycles at any beat): every frame
//   arrives exact or bad, bad = aborts, only stalled frames go bad.
// Phase 6 (+P6=n lane resets, default 60; review-ll / lead, tx-ex-gtllm): the lane TX reset (lane_txrst: the gate,
//   the lane FIFO's read side, the MAC) asserted inside a frame, with the lane TX clock stopping while it is high
//   and restarting before the release, as on a low-latency lane at reset_all (BUFG_GT CLR = ~txpmaresetdone). Half
//   of them in the pre-fix pattern (34107f5: released 2 lane cycles at reset done, then high again for up to 400
//   cycles, the buffer-bypass alignment). The writer (core clock) is not reset and keeps writing the frame. The
//   frame hit (and the one before it, possibly still in the MAC) may be lost or arrive bad, never good; no other
//   frame may be lost; no good frame may carry a headless tail (any good frame not of the k pattern fails); the
//   frame after each reset must arrive good; nothing stuck. The peer RX MAC is not reset with the lane.
//   Seen: the frame in the MAC at the reset goes out cut (the peer gets a bad frame), the hit frame's tail is dropped
//   by the lane FIFO (its write side drops a frame cut by the read side's reset), and the gate does not abort
//   (it is in reset itself), so CNT_TX_ABORT does not count lane resets. +TR6 traces phase 6.
`timescale 1ns/1ps
module tb_cttx;
    integer mode = 0, nfr = 1500;
    reg cclk = 0;  always #3.2 cclk = ~cclk;
    reg raw = 0;   real lh = 3.2;
    initial begin
        if (!$value$plusargs("MODE=%d", mode)) mode = 0;
        if (!$value$plusargs("N=%d", nfr)) nfr = 1500;
        lh = (mode == 1) ? 3.2 / 1.0002 : (mode == 2) ? 3.2 / 0.9998 : (mode == 3) ? 3.2 * 156.25 / 161.1328125 : (mode == 4) ? 3.2 * 156.25 / 161.1328125 / 1.0002 : (mode == 5) ? 3.2 * 156.25 / 161.1328125 / 0.9998 : 3.2;
        #1.37;
        forever #(lh) raw = ~raw;
    end
    // gated clock (mode 3): every 33rd edge held, enable changes while raw is low (glitch-free)
    integer gc = 0;  reg gen = 1'b1;
    always @(negedge raw) begin gc = (gc == 32) ? 0 : gc + 1; gen <= (mode < 3) || (gc != 32); end
    reg ren = 1'b1;                       // phase 6: the lane clock stops (ren changes while raw is low)
    wire lclk = raw & gen & ren;
    reg prst = 1'b1;                      // the peer RX MAC's own reset (not the lane's)

    reg crst = 1, lrst = 1;
    // ---------------- writer (core clock) ----------------
    reg  [127:0] wd = 0;  reg [15:0] wk = 0;  reg wv = 0, wl = 0;  wire wr_rdy;   // 2 beats per word (ku5p-symtx)
    // the lane TX crossing as in ex_core since ku5p-symtx: ex_txw (128-bit words, half-select into the gate)
    wire [63:0] fd;  wire [7:0] fk;  wire fv, fr, fl, fu;
    ex_txw #(.DEPTH(2048)) f (.s_clk(cclk), .s_rst(crst), .s_tdata(wd), .s_tkeep(wk), .s_tvalid(wv), .s_tready(wr_rdy), .s_tlast(wl),
        .m_clk(lclk), .m_rst(lrst), .m_tdata(fd), .m_tkeep(fk), .m_tvalid(fv), .m_tready(fr), .m_tlast(fl), .m_tuser(fu));
    wire [63:0] ad;  wire [7:0] ak;  wire av, ar, al, au, abort;
    ex_txgate gate (.clk(lclk), .rst(lrst), .s_tdata(fd), .s_tkeep(fk), .s_tvalid(fv), .s_tready(fr), .s_tlast(fl), .s_tuser(fu),
        .m_tdata(ad), .m_tkeep(ak), .m_tvalid(av), .m_tready(ar), .m_tlast(al), .m_tuser(au), .abort(abort));
    integer naborts = 0, mincnt = 99;     // the gate's lowest buffer level while a frame runs (phase 1)
    reg ph1 = 1'b1;
    always @(posedge lclk) if (ph1 && gate.act && gate.nlast == 0 && gate.cnt < mincnt) mincnt = gate.cnt;   // before its last beat is in
    always @(posedge lclk) if (abort) naborts = naborts + 1;
    // phase 7: complete frames written into the lane path (core side) and frames whose last beat left the gate
    integer fw7 = 0, fo7 = 0;
    always @(posedge cclk) if (wv && wr_rdy && wl) fw7 = fw7 + 1;
    always @(posedge lclk) if (av && ar && al) fo7 = fo7 + 1;
    // phase 1: the gate's start wait per frame (lane cycles with a new frame at the head, not started yet), by
    // size: frames under 256 B and frames of 256 B or more (multi-message OE, MD bursts)
    integer gw = 0, gw_n[0:1], gw_sum[0:1], gw_max[0:1];
    initial begin gw_n[0] = 0; gw_n[1] = 0; gw_sum[0] = 0; gw_sum[1] = 0; gw_max[0] = 0; gw_max[1] = 0; end
    // and from the frame's first beat entering the gate to its start (independent of when it reaches the head)
    integer lc = 0, fq[$], ge_n[0:1], ge_sum[0:1], ge_max[0:1];
    reg     w_mid = 1'b0;                 // the last beat written into the gate was not a frame's last
    initial begin ge_n[0] = 0; ge_n[1] = 0; ge_sum[0] = 0; ge_sum[1] = 0; ge_max[0] = 0; ge_max[1] = 0; end
    always @(posedge lclk) begin
        lc = lc + 1;
        if (lrst) begin w_mid <= 1'b0; fq.delete(); end
        else begin
            if (gate.wr) begin if (!w_mid) fq.push_back(lc); w_mid <= ~fl; end
            if (gate.go && fq.size() != 0) begin : ger
                integer c, d;  c = (gate.len_hi != 0);  d = lc - fq.pop_front();
                if (ph1) begin ge_n[c] = ge_n[c] + 1;  ge_sum[c] = ge_sum[c] + d;  if (d > ge_max[c]) ge_max[c] = d; end
            end
        end
    end
    always @(posedge lclk) if (ph1) begin
        if (gate.go) begin : gwr
            integer c;  c = (gate.len_hi != 0);
            gw_n[c] = gw_n[c] + 1;  gw_sum[c] = gw_sum[c] + gw;  if (gw > gw_max[c]) gw_max[c] = gw;  gw = 0;
        end else if (~gate.act & ~gate.fin & (gate.cnt != 0)) gw = gw + 1;
    end
    wire [63:0] txd;  wire [7:0] txc;
    wire [63:0] qxd;  wire [7:0] qxc;  reg [63:0] qd = 0;  reg [7:0] qk = 0;  reg qv = 0, ql = 0;  wire qr;
    axis_xgmii_tx_64 ptx (.clk(lclk), .rst(lrst), .s_axis_tdata(qd), .s_axis_tkeep(qk), .s_axis_tvalid(qv), .s_axis_tready(qr),
        .s_axis_tlast(ql), .s_axis_tuser(1'b0), .xgmii_txd(qxd), .xgmii_txc(qxc), .ptp_ts(96'd0), .m_axis_ptp_ts(),
        .m_axis_ptp_ts_tag(), .m_axis_ptp_ts_valid(), .cfg_ifg(8'd12), .cfg_tx_enable(1'b1), .start_packet(), .error_underflow());
    integer nreq = 0, nrep = 0, nrepbad = 0, resp_on = 0, novf = 0;
    always @(posedge lclk) if (port.e_ovf) novf = novf + 1;
    reg [7:0] rq [0:2047];
    task send_req;   // an ARP request or a UDP echo datagram (port 7) of random size
        integer i, j, len, pl;  reg [47:0] lm;  reg [31:0] li;
        begin
            lm = 48'h024B55000201;  li = 32'h0A140002;
            for (i = 0; i < 2048; i = i + 1) rq[i] = (i * 5 + nreq) & 8'hFF;
            if ($urandom_range(0, 2) == 0) begin
                len = 60;
                for (i = 0; i < 6; i = i + 1) begin rq[i] = 8'hFF; rq[6+i] = 8'h30 + i; rq[22+i] = 8'h30 + i; rq[32+i] = 0; end
                rq[12] = 8'h08; rq[13] = 8'h06; rq[14] = 0; rq[15] = 1; rq[16] = 8; rq[17] = 0; rq[18] = 6; rq[19] = 4; rq[20] = 0; rq[21] = 1;
                rq[28] = 10; rq[29] = 20; rq[30] = 0; rq[31] = 9;
                for (i = 0; i < 4; i = i + 1) rq[38+i] = li[31-8*i -: 8];
                for (i = 42; i < 60; i = i + 1) rq[i] = 0;
            end else begin
                pl = $urandom_range(0, 3) == 0 ? $urandom_range(1200, 1400) : $urandom_range(18, 300);  len = 42 + pl;
                for (i = 0; i < 6; i = i + 1) begin rq[i] = lm[47-8*i -: 8]; rq[6+i] = 8'h30 + i; end
                rq[12] = 8'h08; rq[13] = 8'h00; rq[14] = 8'h45; rq[15] = 0; rq[16] = (len - 14) >> 8; rq[17] = (len - 14) & 255;
                rq[20] = 0; rq[21] = 0; rq[22] = 64; rq[23] = 17; rq[26] = 10; rq[27] = 20; rq[28] = 0; rq[29] = 9;
                for (i = 0; i < 4; i = i + 1) rq[30+i] = li[31-8*i -: 8];
                rq[34] = 8'h13; rq[35] = 8'h88; rq[36] = 0; rq[37] = 7; rq[38] = (pl + 8) >> 8; rq[39] = (pl + 8) & 255; rq[40] = 0; rq[41] = 0;
            end
            for (i = 0; i < len; i = i + 8) begin
                qd = 0; qk = 0;
                for (j = 0; j < 8; j = j + 1) if (i + j < len) begin qd[8*j +: 8] = rq[i+j]; qk[j] = 1'b1; end
                qv <= 1'b1;  ql <= (i + 8 >= len);
                @(posedge lclk);  while (!qr) @(posedge lclk);
            end
            qv <= 1'b0;  ql <= 1'b0;  nreq = nreq + 1;
        end
    endtask
    initial forever begin @(posedge lclk); if (resp_on) begin send_req; repeat ($urandom_range(2, 300)) @(posedge lclk); end end
    link_port #(.SNAP_BITS(8)) port (.tx_clk(lclk), .tx_rst(lrst), .rx_clk(lclk), .rx_rst(lrst),
        .local_mac(48'h024B55000201), .local_ip(32'h0A140002),
        .xgmii_txd(txd), .xgmii_txc(txc), .xgmii_rxd(qxd), .xgmii_rxc(qxc),
        .st(), .st_tgl(), .act(),
        .a_tdata(ad), .a_tkeep(ak), .a_tvalid(av), .a_tready(ar), .a_tlast(al), .a_tuser(au),
        .r_tdata(), .r_tkeep(), .r_beat(), .r_tlast(), .r_tuser(), .r_tfirst(),
        .ts_clk(cclk), .ts_cyc(64'd0), .r_ts());
    wire [63:0] pd;  wire [7:0] pk;  wire pv, pl, pu;
    axis_xgmii_rx_64 prx (.clk(lclk), .rst(prst), .xgmii_rxd(txd), .xgmii_rxc(txc),
        .m_axis_tdata(pd), .m_axis_tkeep(pk), .m_axis_tvalid(pv), .m_axis_tlast(pl), .m_axis_tuser(pu),
        .ptp_ts(96'd0), .cfg_rx_enable(1'b1), .start_packet(), .error_bad_frame(), .error_bad_fcs());

    // ---------------- frames ----------------
    // frame k: n = 1 + (k * 7) % 40 messages, bytes 58 + 32 n; IPv4 total length = bytes - 14;
    // bytes 18, 19 (IP id) = k; payload a pattern of (k, i)
    function integer nmsg(input integer k); nmsg = 1 + (k * 7) % 40; endfunction
    function [7:0] fbyte(input integer k, input integer i);
        integer len;
        begin
            len = 58 + 32 * nmsg(k);
            if (i < 6) fbyte = 8'h24;  else if (i < 12) fbyte = 8'h02;
            else if (i == 12) fbyte = 8'h08;  else if (i == 13) fbyte = 8'h00;
            else if (i == 14) fbyte = 8'h45;  else if (i == 15) fbyte = 8'h00;
            else if (i == 16) fbyte = (len - 14) >> 8;  else if (i == 17) fbyte = (len - 14) & 8'hFF;
            else if (i == 18) fbyte = k >> 8;  else if (i == 19) fbyte = k & 8'hFF;
            else fbyte = (k * 13 + i * 7 + 3) & 8'hFF;
        end
    endfunction
    integer stall_k = -1, rst_k = -1, rstall = 0, nstalled = 0, st_at = 0, st_len = 0;     // the frame the writer stalls in / is reset in
    // phase 6: lane TX resets with the lane clock stopping
    reg     hit [int];                    // frames a lane reset hit
    reg     rxgood [int];                 // frames that arrived good
    integer p6 = 0, n6 = 0, n6dbl = 0, l6busy = 0, k0 = 0;
    task lane_reset(input integer dbl);
        begin
            l6busy = 1;
            if ($test$plusargs("TR6")) $display("TR6 %0t lane reset (dbl %0d) in frame being written", $time, dbl);
            @(negedge raw) lrst <= 1'b1;  repeat ($urandom_range(0, 3)) @(posedge raw);
            @(negedge raw) ren <= 1'b0;  repeat ($urandom_range(1, 300)) @(posedge raw);
            @(negedge raw) ren <= 1'b1;
            repeat ($urandom_range(3, 40)) @(posedge lclk);
            lrst <= 1'b0;
            if (dbl) begin                // the pre-fix pattern: out of reset 2 cycles, then the alignment
                n6dbl = n6dbl + 1;
                repeat (2) @(posedge lclk);  lrst <= 1'b1;
                repeat ($urandom_range(20, 400)) @(posedge lclk);  lrst <= 1'b0;
            end
            if ($test$plusargs("TR6")) $display("TR6 %0t lane reset done", $time);
            l6busy = 0;
        end
    endtask
    // ku5p-symtx: the writer (2 beats per core cycle) outruns a lane (1 beat per lane cycle), so frames queue in the lane
    // FIFO. A phase ends only when the lane side has drained, and a frame that must hit a stall / reset / lane reset is
    // written into an empty path (else the backlog absorbs the stall and the frame cannot run dry).
    task drain;
        integer q;
        begin
            q = 0;
            while (q < 20) begin @(posedge lclk); if (!fv && gate.cnt == 0 && !gate.act && !wv) q = q + 1; else q = 0; end
        end
    endtask
    // written as ex_tx writes it since ku5p-symtx: 2 beats per word, word 0, one cycle without a word, then a word
    // per cycle; stalls and resets land on word boundaries
    task write_frame(input integer k);
        integer i, j, len, b;  reg [127:0] w;  reg [15:0] kk;
        begin
            len = 58 + 32 * nmsg(k);
            st_len = (rstall && $urandom_range(0, 3) == 0) ? ($urandom_range(0, 1) ? $urandom_range(1, 4) : $urandom_range(5, 60)) : 0;  st_at = $urandom_range(1, len / 8);
            if (p6 && hit.exists(k)) st_at = $urandom_range(0, (len - 1) / 8);   // any beat but after the last
            if (st_len > 0) nstalled = nstalled + 1;
            if (st_len > 0 || k == stall_k || k == rst_k || (p6 && hit.exists(k))) drain;
            for (i = 0; i < len; i = i + 16) begin
                w = 0;  kk = 0;
                for (j = 0; j < 16; j = j + 1) if (i + j < len) begin w[8*j +: 8] = fbyte(k, i + j); kk[j] = 1'b1; end
                if (k == stall_k && i == 64) begin wv <= 1'b0; repeat (40) @(posedge cclk); end
                if (rstall && st_len > 0 && i == 16 * (st_at / 2)) begin wv <= 1'b0; repeat (st_len) @(posedge cclk); end
                if (p6 && hit.exists(k) && i == 16 * (st_at / 2)) fork lane_reset(((k - k0) / 10) >= n6 / 2); join_none
                if (k == rst_k && i == 64) begin
                    wv <= 1'b0;  crst <= 1'b1;  repeat (8) @(posedge cclk);  crst <= 1'b0;  repeat (8) @(posedge cclk);
                    i = len;                                     // the rest of this frame is gone
                end else begin
                    wv <= 1'b1;  wd <= w;  wk <= kk;  wl <= (i + 16 >= len);
                    @(posedge cclk);  while (!wr_rdy) @(posedge cclk);
                    if (i == 0) begin wv <= 1'b0;  @(posedge cclk); end    // ex_tx's word-0 hole (checksum)
                end
            end
            wv <= 1'b0;  wl <= 1'b0;
        end
    endtask

    // ---------------- peer: check every frame ----------------
    reg [7:0] pb [0:2047];  integer plen = 0, ngood = 0, nbad = 0, err = 0, last_k = -1;
    integer bad_k [0:7];  integer nbadk = 0;
    always @(posedge lclk) if (pv) begin : chk
        integer j, i, k, len, bad;
        for (j = 0; j < 8; j = j + 1) if (pk[j]) begin pb[plen] = pd[8*j +: 8]; plen = plen + 1; end
        if (pl) begin
            if (p6 && $test$plusargs("TR6")) $display("TR6 %0t peer frame len %0d tuser %b k %0d", $time, plen, pu, {pb[18], pb[19]});
            if (pb[0] !== 8'h24) begin if (pu) nrepbad = nrepbad + 1; else nrep = nrep + 1; end
            else if (pu) begin nbad = nbad + 1; end
            else begin
                k = {pb[18], pb[19]};  len = 58 + 32 * nmsg(k);  bad = (plen != len);
                for (i = 0; i < plen && !bad; i = i + 1) if (pb[i] !== fbyte(k, i)) bad = 1;
                if (bad) begin err = err + 1; if (err < 5) $display("FAIL good-FCS frame %0d wrong (len %0d, want %0d)", k, plen, len); end
                if (k == stall_k || k == rst_k || hit.exists(k)) begin err = err + 1; $display("FAIL frame %0d arrived good after a stall/reset", k); end
                rxgood[k] = 1'b1;
                if (k <= last_k) begin err = err + 1; if (err < 5) $display("FAIL frame %0d after %0d", k, last_k); end
                last_k = k;  ngood = ngood + 1;
            end
            plen = 0;
        end
    end

    integer k, g, n1, a1, i6, g6;
    initial begin
        repeat (20) @(posedge cclk);  crst = 0;  lrst = 0;  prst = 0;
        repeat (200) @(posedge cclk);
        // phase 1
        for (k = 0; k < nfr; k = k + 1) begin
            write_frame(k);
            g = $urandom_range(0, 24);  if (g > 0) repeat (g) @(posedge cclk);
        end
        drain;  repeat (3000) @(posedge cclk);
        ph1 = 1'b0;
        $display("mode %0d phase 1: %0d frames sent, %0d good, %0d bad, %0d aborts, gate level while running >= %0d beats", mode, nfr, ngood, nbad, naborts, mincnt);
        $display("mode %0d phase 1 gate start wait (lane cycles, head frame present, not started): < 256 B %0d frames mean %0.2f max %0d; >= 256 B %0d frames mean %0.2f max %0d",
                 mode, gw_n[0], gw_n[0] ? 1.0 * gw_sum[0] / gw_n[0] : 0.0, gw_max[0], gw_n[1], gw_n[1] ? 1.0 * gw_sum[1] / gw_n[1] : 0.0, gw_max[1]);
        // (since ku5p-symtx the writer outruns the lane: this includes the frame's queueing behind earlier frames, ~15
        // lane cycles in phase 1; it is not the gate's own latency, which the head-of-buffer wait above measures)
        $display("mode %0d phase 1 gate start from the frame's first beat in, incl. backlog queueing (lane cycles): < 256 B %0d frames mean %0.2f max %0d; >= 256 B %0d frames mean %0.2f max %0d",
                 mode, ge_n[0], ge_n[0] ? 1.0 * ge_sum[0] / ge_n[0] : 0.0, ge_max[0], ge_n[1], ge_n[1] ? 1.0 * ge_sum[1] / ge_n[1] : 0.0, ge_max[1]);
        if (ngood != nfr || nbad != 0 || naborts != 0) begin err = err + 1; $display("FAIL phase 1"); end
        // phase 2: a writer stall inside frame nfr + 3
        n1 = ngood;  a1 = naborts;  stall_k = nfr + 3;
        for (k = nfr; k < nfr + 8; k = k + 1) begin write_frame(k); repeat (10) @(posedge cclk); end
        drain;  repeat (3000) @(posedge cclk);
        $display("mode %0d phase 2 (stall in frame %0d): %0d good of 8, %0d bad, %0d aborts", mode, stall_k, ngood - n1, nbad, naborts - a1);
        if (ngood - n1 != 7 || nbad != 1 || naborts - a1 != 1) begin err = err + 1; $display("FAIL phase 2"); end
        // phase 3: a write-side (core) reset inside frame nfr + 11
        n1 = ngood;  rst_k = nfr + 11;
        for (k = nfr + 8; k < nfr + 16; k = k + 1) begin write_frame(k); repeat (10) @(posedge cclk); end
        drain;  repeat (3000) @(posedge cclk);
        $display("mode %0d phase 3 (core reset in frame %0d): %0d good of 7 expected, %0d bad in total", mode, rst_k, ngood - n1, nbad);
        if (ngood - n1 != 7 || nbad != 2) begin err = err + 1; $display("FAIL phase 3"); end
        // phase 4 (review): responder traffic (ARP, UDP echo up to 1400 B) mixed with aux frames
        n1 = ngood;  a1 = naborts;  g = nbad;  resp_on = 1;
        for (k = nfr + 16; k < nfr + 16 + 1500; k = k + 1) begin write_frame(k); if ($urandom_range(0, 9)) repeat ($urandom_range(20, 400)) @(posedge cclk); end
        resp_on = 0;  drain;  repeat (4000) @(posedge cclk);
        $display("mode %0d phase 4 (responder mix): aux %0d good of 1500, %0d bad, %0d aborts; requests %0d, replies good %0d bad %0d, RX FIFO overflows %0d", mode, ngood - n1, nbad - g, naborts - a1, nreq, nrep, nrepbad, novf);
        if (ngood - n1 != 1500 || nbad != g || naborts != a1 || nrep != nreq || nrepbad != 0) begin err = err + 1; $display("FAIL phase 4"); end
        // phase 5 (review): random writer stalls (1..60 cycles, any beat): good + bad = all, bad = aborts, good ones exact
        n1 = ngood;  a1 = naborts;  g = nbad;  rstall = 1;
        for (k = nfr + 1516; k < nfr + 1516 + 3000; k = k + 1) begin write_frame(k); if ($urandom_range(0, 2)) repeat ($urandom_range(1, 30)) @(posedge cclk); end
        rstall = 0;  drain;  repeat (4000) @(posedge cclk);
        $display("mode %0d phase 5 (random stalls): %0d frames, %0d stalled; %0d good, %0d bad, %0d aborts", mode, 3000, nstalled, ngood - n1, nbad - g, naborts - a1);
        if ((ngood - n1) + (nbad - g) != 3000 || (nbad - g) != (naborts - a1) || (nbad - g) > nstalled) begin err = err + 1; $display("FAIL phase 5"); end
        // phase 6: lane TX resets inside frames, the lane clock stopping while the reset is high
        if (!$value$plusargs("P6=%d", n6)) n6 = 60;
        n1 = ngood;  a1 = naborts;  g = nbad;  p6 = 1;  i6 = nrep;
        k0 = nfr + 4516;
        for (k = k0; k < k0 + 10 * n6; k = k + 1) begin
            if (k % 10 == 5) hit[k] = 1'b1;
            write_frame(k);
            if (hit.exists(k)) wait (l6busy == 0);
            if ($urandom_range(0, 2)) repeat ($urandom_range(1, 30)) @(posedge cclk);
        end
        p6 = 0;  drain;  repeat (4000) @(posedge cclk);
        // every frame but the hit ones and the one before each must have arrived good
        g6 = 0;
        for (k = k0; k < k0 + 10 * n6; k = k + 1)
            if (!rxgood.exists(k) && !hit.exists(k) && !hit.exists(k + 1)) begin
                g6 = g6 + 1;  if (g6 < 5) $display("FAIL phase 6: frame %0d lost", k);
            end
        for (k = k0; k < k0 + 10 * n6 - 1; k = k + 1) if (hit.exists(k) && !rxgood.exists(k + 1)) begin
            g6 = g6 + 1;  if (g6 < 5) $display("FAIL phase 6: frame %0d after the reset not good", k + 1);
        end
        $display("mode %0d phase 6 (lane TX resets, lane clock stopped while in reset): %0d resets (%0d in the pre-fix double pattern), %0d frames: %0d good, %0d bad, %0d aborts, %0d lost/late errors, %0d good non-pattern frames",
                 mode, n6, n6dbl, 10 * n6, ngood - n1, nbad - g, naborts - a1, g6, nrep - i6);
        if (g6 != 0 || nrep != i6) begin err = err + 1; $display("FAIL phase 6"); end
        // phase 7 (review-am, ku5p-symtx): core and lane TX resets that hit a backlog. The 2-beat writer outruns the
        // lane, so completed frames now queue in ex_txw; a reset drops them (the FIFO's reset empties both sides).
        // No drain before the reset: six large frames (>= 30 messages) are written back to back and the reset comes
        // with at least 2 complete frames still queued. Integrity only: every frame on the wire is good and exact (the
        // checker above), or bad; never good-but-wrong, never headless (no good non-pattern frame), never out of
        // order; the first frame written after each reset arrives good.
        begin : p7
            integer it, j, k7, q, qmin, e7, r7, first7 [0:79];
            n1 = ngood;  g = nbad;  i6 = nrep;  e7 = err;  qmin = 99;  k7 = k0 + 10 * n6 + 16;
            for (it = 0; it < 80; it = it + 1) begin
                for (j = 0; j < 6; j = j + 1) begin
                    while (nmsg(k7) < 30) k7 = k7 + 1;
                    write_frame(k7);  k7 = k7 + 1;
                end
                q = fw7 - fo7;  if (q < qmin) qmin = q;
                if (it % 2 == 0) begin
                    @(posedge cclk);  crst <= 1'b1;  repeat (8) @(posedge cclk);  crst <= 1'b0;  repeat (8) @(posedge cclk);
                end else begin
                    fork lane_reset(0); join_none
                    #1;  wait (l6busy == 0);
                end
                drain;  fw7 = 0;  fo7 = 0;
                while (nmsg(k7) < 30) k7 = k7 + 1;
                first7[it] = k7;
            end
            write_frame(k7);  drain;  repeat (3000) @(posedge cclk);
            r7 = 0;
            for (it = 0; it < 80; it = it + 1) if (!rxgood.exists(first7[it])) r7 = r7 + 1;
            $display("mode %0d phase 7 (resets with a backlog, %0d core + %0d lane): >= %0d complete frames queued at each reset; %0d good, %0d bad, %0d good non-pattern, %0d checker errors, %0d first-after-reset frames not good",
                     mode, 40, 40, qmin, ngood - n1, nbad - g, nrep - i6, err - e7, r7);
            if (qmin < 2 || nrep != i6 || err != e7 || r7 != 0) begin err = err + 1; $display("FAIL phase 7"); end
        end
        if (err == 0) $display("PASS cttx mode %0d: %0d frames exact, stall and reset frames sent as bad frames", mode, ngood);
        else $display("FAIL cttx mode %0d: %0d errors", mode, err);
        $finish;
    end
    // a stuck path (e.g. a frame that never drains, so the writer waits for FIFO room) is a failure
    initial begin #400_000_000; $display("FAIL cttx mode %0d: timeout (path stuck?)", mode); $finish; end
endmodule
