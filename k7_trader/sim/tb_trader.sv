// Testbench for the k7_trader shell: trader_port (SFP A MAC, responder, TX mux) + tr_shell
// (front end, core boundary, strategy stub, OE back end, log, registers), with a peer
// eth_mac_10g standing in for the KU5P exchange on the other end of the XGMII.
// Checks: ARP reply via the responder path; MD 'Q' -> IOC order frame (every byte, IP checksum);
// tick-to-trade stats and histogram; position from an OE 'E'; seq gap / epoch change; bad FCS,
// bad version, bad length drops; kill switch; parameter-write evaluation on an unknown top;
// snapshot datagrams; log records (seq without gaps, header before its first message, kinds,
// PCIe writes logged); stats snapshot record. Prints TEST PASSED / TEST FAILED.
`timescale 1ns/1ps
module tb_trader #(parameter integer HLS = 0);   // 1: the HLS strategy core, 0: the stub
    // ---------------- clocks ----------------
    reg tx_clk = 0, rx_clk = 0, uclk = 0;
    always #3.2   tx_clk = ~tx_clk;      // 156.25 MHz (sim: ungated)
    always #3.201 rx_clk = ~rx_clk;      // the peer runs a little slower
    always #2.0   uclk = ~uclk;          // PCIe user_clk 250 MHz
    reg tx_rst = 1, rx_rst = 1, urst = 1;

    localparam [47:0] K7_MAC = 48'h02_4B_37_00_00_6E, EX_MAC = 48'h02_4B_55_00_02_01;
    localparam [31:0] K7_IP = 32'h0A140001, EX_IP = 32'h0A140002;

    // ---------------- DUT ----------------
    wire [63:0] dut_txd, dut_rxd;  wire [7:0] dut_txc, dut_rxc;
    wire rb_valid, rb_last, rb_user;  wire [63:0] rb_data;  wire [7:0] rb_keep;
    wire ot_valid, ot_ready, ot_last, ot_user;  wire [63:0] ot_data;  wire [7:0] ot_keep;
    wire [255:0] st;  wire st_tgl, act;
    trader_port #(.LOCAL_MAC(K7_MAC), .LOCAL_IP(K7_IP), .SNAP_BITS(10)) port_a (
        .tx_clk(tx_clk), .tx_rst(tx_rst), .rx_clk(rx_clk), .rx_rst(rx_rst),
        .xgmii_txd(dut_txd), .xgmii_txc(dut_txc), .xgmii_rxd(dut_rxd), .xgmii_rxc(dut_rxc),
        .rb_valid(rb_valid), .rb_data(rb_data), .rb_keep(rb_keep), .rb_last(rb_last), .rb_user(rb_user),
        .ot_valid(ot_valid), .ot_ready(ot_ready), .ot_data(ot_data), .ot_keep(ot_keep), .ot_last(ot_last), .ot_user(ot_user),
        .st(st), .st_tgl(st_tgl), .act(act));

    reg         req = 0, we = 0;
    reg  [11:2] addr = 0;
    reg  [31:0] wdata = 0;
    wire [31:0] rdata;
    tr_shell #(.LOCAL_MAC(K7_MAC), .LOCAL_IP(K7_IP), .STATS_PERIOD(20000), .HLS_CORE(HLS)) shell (
        .clk(tx_clk), .rst_i(tx_rst),
        .rb_valid(rb_valid), .rb_data(rb_data), .rb_keep(rb_keep), .rb_last(rb_last), .rb_user(rb_user),
        .ot_valid(ot_valid), .ot_ready(ot_ready), .ot_data(ot_data), .ot_keep(ot_keep), .ot_last(ot_last), .ot_user(ot_user),
        .link(1'b1), .uclk(uclk), .urst(urst), .req(req), .we(we), .addr(addr), .wdata(wdata),
        .rdata(rdata), .log_dma_mode(1'b0), .log_dma_ready(), .log_dma_data(), .log_dma_take(1'b0));

    // ---------------- peer MAC (the exchange) ----------------
    reg  [63:0] p_td = 0;  reg [7:0] p_tk = 0;  reg p_tv = 0, p_tl = 0;  wire p_tr;
    wire [63:0] p_rd;  wire [7:0] p_rk;  wire p_rv, p_rl, p_ru;
    wire [63:0] peer_txd;  wire [7:0] peer_txc;
    reg  [63:0] corrupt = 0;             // XOR into the peer's TX data (bad FCS test)
    assign dut_rxd = peer_txd ^ corrupt;
    assign dut_rxc = peer_txc;
    eth_mac_10g #(.ENABLE_PADDING(1), .ENABLE_DIC(1), .MIN_FRAME_LENGTH(64)) peer (
        .rx_clk(tx_clk), .rx_rst(tx_rst), .tx_clk(rx_clk), .tx_rst(rx_rst),
        .tx_axis_tdata(p_td), .tx_axis_tkeep(p_tk), .tx_axis_tvalid(p_tv), .tx_axis_tready(p_tr),
        .tx_axis_tlast(p_tl), .tx_axis_tuser(1'b0),
        .rx_axis_tdata(p_rd), .rx_axis_tkeep(p_rk), .rx_axis_tvalid(p_rv), .rx_axis_tlast(p_rl),
        .rx_axis_tuser(p_ru),
        .xgmii_rxd(dut_txd), .xgmii_rxc(dut_txc), .xgmii_txd(peer_txd), .xgmii_txc(peer_txc),
        .tx_ptp_ts(96'd0), .rx_ptp_ts(96'd0), .tx_axis_ptp_ts(), .tx_axis_ptp_ts_tag(),
        .tx_axis_ptp_ts_valid(), .tx_error_underflow(), .rx_error_bad_frame(), .rx_error_bad_fcs(),
        .cfg_ifg(8'd12), .cfg_tx_enable(1'b1), .cfg_rx_enable(1'b1));

    int errors = 0;
    task automatic fail(input string s);
        $display("FAIL: %s  (t=%0t)", s, $time);
        errors++;
    endtask

    // frames received by the peer
    typedef byte unsigned bq_t[$];
    bq_t rxq[$];
    bq_t cur;
    always @(posedge tx_clk) if (p_rv) begin
        for (int i = 0; i < 8; i++) if (p_rk[i]) cur.push_back(p_rd[8*i +: 8]);
        if (p_rl) begin
            if (p_ru) fail("peer received a bad frame");
            rxq.push_back(cur);  cur = {};
        end
    end

    // send one frame from the peer (bytes without FCS)
    task automatic send(input bq_t f);
        int n = f.size();
        @(posedge rx_clk);
        for (int w = 0; w * 8 < n; w++) begin
            p_tv <= 1;  p_tl <= (w * 8 + 8 >= n);
            for (int i = 0; i < 8; i++) begin
                p_td[8*i +: 8] <= (w * 8 + i < n) ? f[w * 8 + i] : 8'h00;
                p_tk[i] <= (w * 8 + i < n);
            end
            @(posedge rx_clk);
            while (!p_tr) @(posedge rx_clk);
        end
        p_tv <= 0;  p_tl <= 0;
        repeat (4) @(posedge rx_clk);
    endtask

    // corrupt the XGMII data at one peer TX word, n cycles after `go`
    task automatic corrupt_at(input int n);
        repeat (n) @(posedge rx_clk);
        corrupt <= 64'h0000_0100_0000_0000;
        @(posedge rx_clk);
        corrupt <= 0;
    endtask

    // ---------------- frame builders ----------------
    function automatic void put16be(ref bq_t f, input [15:0] v); f.push_back(v[15:8]); f.push_back(v[7:0]); endfunction
    function automatic void put32be(ref bq_t f, input [31:0] v); put16be(f, v[31:16]); put16be(f, v[15:0]); endfunction
    function automatic void putle(ref bq_t f, input [63:0] v, input int n); for (int i = 0; i < n; i++) f.push_back(v[8*i +: 8]); endfunction

    function automatic bq_t udp_frame(input [15:0] sport, input [15:0] dport, input bq_t pl,
                                      input [15:0] ulen_override = 0, input bit frag = 0);
        bq_t f;  int ul = 8 + pl.size();
        for (int i = 5; i >= 0; i--) f.push_back(K7_MAC[8*i +: 8]);
        for (int i = 5; i >= 0; i--) f.push_back(EX_MAC[8*i +: 8]);
        put16be(f, 16'h0800);
        f.push_back(8'h45); f.push_back(8'h00); put16be(f, 20 + ul); put16be(f, 16'h1234);
        put16be(f, frag ? 16'h2000 : 16'h4000); f.push_back(8'd64); f.push_back(8'd17); put16be(f, 16'h0000);
        put32be(f, EX_IP); put32be(f, K7_IP);
        put16be(f, sport); put16be(f, dport); put16be(f, ulen_override ? ulen_override : ul); put16be(f, 16'h0000);
        foreach (pl[i]) f.push_back(pl[i]);
        return f;
    endfunction

    function automatic bq_t hdr(input [15:0] magic, input int count, input [31:0] seq, input [7:0] epoch,
                                input [7:0] flags, input [7:0] ver = 2, input [47:0] ts = 48'h1122_3344_5566);
        bq_t h;
        putle(h, magic, 2); h.push_back(count); h.push_back(ver); putle(h, seq, 4);
        h.push_back(epoch); h.push_back(flags); putle(h, ts, 6);
        return h;
    endfunction

    function automatic bq_t msg_q(input [15:0] sym, input [31:0] bpx, input [31:0] bq,
                                  input [31:0] apx, input [31:0] aq, input bit bv = 1, input bit av = 1);
        bq_t m;
        m.push_back("Q"); m.push_back({6'd0, av, bv}); putle(m, 0, 2); putle(m, sym, 2); putle(m, 0, 2);
        putle(m, bpx, 4); putle(m, bq, 4); putle(m, apx, 4); putle(m, aq, 4); putle(m, 64'd777, 8);
        return m;
    endfunction

    function automatic bq_t msg_e(input [7:0] side, input [15:0] sym, input [31:0] qty, input [31:0] tok);
        bq_t m;
        m.push_back("E"); m.push_back(side); m.push_back("R"); m.push_back(0); putle(m, sym, 2);
        putle(m, 100, 2); putle(m, tok, 4); putle(m, 10094, 4); putle(m, qty, 4); putle(m, 5, 4);
        putle(m, 9, 4); putle(m, 0, 4);
        return m;
    endfunction

    function automatic bq_t md(input [31:0] seq, input [7:0] epoch, input bq_t msgs[$], input [7:0] flags = 0,
                               input [7:0] ver = 2);
        bq_t pl = hdr(16'h444D, msgs.size(), seq, epoch, flags, ver);
        foreach (msgs[i]) begin bq_t m = msgs[i]; foreach (m[j]) pl.push_back(m[j]); end
        return udp_frame(16'd9100, 16'd9100, pl);
    endfunction

    // ---------------- register bus ----------------
    task automatic wr(input [11:0] a, input [31:0] d);
        @(posedge uclk); req <= 1; we <= 1; addr <= a[11:2]; wdata <= d;
        @(posedge uclk); req <= 0; we <= 0;
        repeat (3) @(posedge uclk);
    endtask
    task automatic rd(input [11:0] a, output [31:0] d);
        @(posedge uclk); req <= 1; we <= 0; addr <= a[11:2];
        @(posedge uclk); req <= 0;
        #0.1 d = rdata;
        repeat (2) @(posedge uclk);
    endtask
    function automatic [11:0] par(input int s, input int f); return 12'hE40 + 32 * s + 4 * f; endfunction

    task automatic wait_snap(); repeat (2 * 4096 + 200) @(posedge tx_clk); endtask

    function automatic int unsigned be16(input bq_t f, input int i); return (int'(f[i]) << 8) | f[i + 1]; endfunction
    function automatic int unsigned be32(input bq_t f, input int i); return (be16(f, i) << 16) | be16(f, i + 2); endfunction
    function automatic int unsigned le16(input bq_t f, input int i); return (int'(f[i + 1]) << 8) | f[i]; endfunction
    function automatic int unsigned le32(input bq_t f, input int i); return (le16(f, i + 2) << 16) | le16(f, i); endfunction

    // final OE response ('C' IOC remainder) for an order, OE seq continuing after the step-4 tests
    // KILL parameter beats into the core (id 16) and, with the HLS core, its S_PARAM records for id 16
    int n_kbeat = 0, n_kparam = 0;
    always @(posedge shell.clk) if (shell.pf_valid & shell.pf_ready & (shell.pf_q[47:40] == 8'd16)) n_kbeat++;
    generate if (HLS) begin : g_kp
        always @(posedge shell.clk)
            if (shell.g_core.u_core.l_valid & shell.g_core.u_core.l_ready & (shell.g_core.u_core.l_rec[79:72] == 8'h20)
                & (shell.g_core.u_core.l_rec[111:96] == 16'd1) & (shell.g_core.u_core.l_rec[191:160] == 32'd16)) n_kparam++;
    end endgenerate
    // one beat (and with the core one S_PARAM record) per KILL write since the counts b0 / p0
    task automatic kill_beats(input int b0, input int p0, input int writes, input string what);
        #3000;
        if (n_kbeat - b0 != writes) fail($sformatf("%s: %0d KILL beats for %0d writes", what, n_kbeat - b0, writes));
        if (HLS && n_kparam - p0 != writes) fail($sformatf("%s: %0d KILL S_PARAM records for %0d writes", what, n_kparam - p0, writes));
    endtask

    // a parameter beat pushed into a full FIFO is lost (the core's copy would differ from the shell's)
    always @(posedge shell.clk) if (shell.pf_push & ~shell.u_pf.room) fail("parameter beat pushed into a full FIFO");

    // tr_lfifo room / room2 against a fill count at the pointers' own width, every cycle, for the
    // parameter FIFO (8 deep) and the six log source FIFOs (16 deep); coverage: each filled after a
    // pointer wrap, and the log sources' pushes into a full FIFO (they count in LOG_DROPS)
    bit pf_wrapped = 0, pf_hi = 0;  int lf_full_push = 0;  bit [5:0] lf_wrapped = 0, lf_full = 0, lf_full_lt = 0;
    always @(posedge shell.clk) begin
        automatic bit [3:0] c = shell.u_pf.wp - shell.u_pf.rp;
        if (shell.u_pf.room !== (c != 4'd8) || shell.u_pf.room2 !== (c < 4'd7))
            fail($sformatf("param FIFO count %0d: room %b room2 %b", c, shell.u_pf.room, shell.u_pf.room2));
        if (shell.u_pf.wp[3]) pf_wrapped = 1;
        if (pf_wrapped && c >= 4'd7) pf_hi = 1;
    end
    genvar lg;
    generate for (lg = 0; lg < 6; lg++) begin : g_lf
        always @(posedge shell.clk) begin
            automatic bit [4:0] c = shell.u_log.src[lg].f.wp - shell.u_log.src[lg].f.rp;
            if (shell.u_log.src[lg].f.room !== (c != 5'd16))
                fail($sformatf("log source %0d count %0d: room %b", lg, c, shell.u_log.src[lg].f.room));
            if (shell.u_log.src[lg].f.wp[4]) lf_wrapped[lg] = 1;
            if (lf_wrapped[lg] && c == 5'd16) lf_full[lg] = 1;
            // full with wp numerically below rp (wp has wrapped, rp not): where a 32-bit wp - rp went wrong
            if (c == 5'd16 && shell.u_log.src[lg].f.wp < shell.u_log.src[lg].f.rp) lf_full_lt[lg] = 1;
            if (shell.u_log.push[lg] && c == 5'd16) lf_full_push++;
        end
    end endgenerate
    int n_pbeat = 0;
    always @(posedge shell.clk) if (shell.pf_valid & shell.pf_ready) n_pbeat++;

    int oe_next = 2;
    task automatic ack(input int tok, input [15:0] sym);
        automatic bq_t pl = hdr(16'h454F, 1, oe_next, 1, 0, 2, 48'h5000 + tok);
        automatic bq_t c;
        c.push_back("C"); c.push_back("I"); putle(c, 0, 2); putle(c, sym, 2); putle(c, 100, 2);
        putle(c, tok, 4); putle(c, 0, 4); putle(c, 0, 4); putle(c, 1000 + tok, 4); putle(c, 0, 8);
        foreach (c[i]) pl.push_back(c[i]);
        oe_next++;
        send(udp_frame(16'd9000, 16'd9200, pl));
    endtask

    // ---------------- order frame check ----------------
    int n_orders = 0;
    int kb0, kp0;
    task automatic expect_order(input [7:0] side, input [15:0] sym, input [31:0] px, input [31:0] qty,
                                input string what);
        bq_t f;
        int t0 = $time;
        while (rxq.size() == 0 && $time - t0 < 20000) @(posedge tx_clk);
        if (rxq.size() == 0) begin fail({what, ": no order frame"}); return; end
        f = rxq.pop_front();
        if (f.size() != 90) begin fail($sformatf("%s: frame %0d bytes", what, f.size())); return; end
        begin
            bit [47:0] dm, sm;  int sum = 0;
            for (int i = 0; i < 6; i++) begin dm = (dm << 8) | f[i]; sm = (sm << 8) | f[6 + i]; end
            if (dm != EX_MAC || sm != K7_MAC) fail({what, ": MACs"});
            if (be16(f, 12) != 16'h0800 || f[14] != 8'h45 || be16(f, 16) != 16'd76 || f[23] != 17)
                fail({what, ": IP header"});
            for (int i = 14; i < 34; i += 2) sum += be16(f, i);
            while (sum >> 16) sum = (sum & 16'hFFFF) + (sum >> 16);
            if (sum != 16'hFFFF) fail({what, ": IP checksum"});
            if (be32(f, 26) != K7_IP || be32(f, 30) != EX_IP) fail({what, ": IPs"});
            if (be16(f, 34) != 16'd9200 || be16(f, 36) != 16'd9000 || be16(f, 38) != 16'd56)
                fail({what, ": UDP header"});
            if (f[42] != 8'h4F || f[43] != 8'h45 || f[44] != 1 || f[45] != 2) fail({what, ": OE header"});
            if (le32(f, 46) != n_orders + 1) fail($sformatf("%s: header seq %0d", what, le32(f, 46)));
            if (f[50] != 0 || f[51] != 0) fail({what, ": epoch/flags"});
            if (f[58] != "O" || f[59] != side || f[60] != 1 || le16(f, 62) != sym || le16(f, 64) != 16'd100)
                fail($sformatf("%s: order type %s side %s tif %0d symbol %0d user %0d", what, f[58], f[59], f[60],
                               le16(f, 62), le16(f, 64)));
            if (le32(f, 70) != px || le32(f, 74) != qty)
                fail($sformatf("%s: price %0d qty %0d", what, le32(f, 70), le32(f, 74)));
            if (le32(f, 66) != n_orders + 1) fail({what, ": token"});
            if (be16(f, 18) != n_orders[15:0]) fail($sformatf("%s: ip_id %0d", what, be16(f, 18)));
        end
        n_orders++;
        $display("order %0d ok: %s", n_orders, what);
        if (n_orders > 1) ack(n_orders, sym);   // final response: the core allows one outstanding order
    endtask
    task automatic expect_none(input string what, input int ns = 3000);
        #(ns);
        if (rxq.size() != 0) begin
            bq_t f = rxq[0];
            fail($sformatf("%s: unexpected frame (%0d bytes, msg type %c side %c sym %0d px %0d qty %0d token %0d)", what,
                 f.size(), f[58], f[59], le16(f, 62), le32(f, 70), le32(f, 74), le32(f, 66)));
            rxq = {};
        end
    endtask

    // ---------------- log drain ----------------
    typedef bit [511:0] rec_t;
    rec_t logq[$];
    task automatic drain_log();
        bit [31:0] n, w;
        rd(12'hE00, n);
        for (int r = 0; r < n; r++) begin
            rec_t x;
            for (int i = 0; i < 16; i++) begin rd(12'hE04, w); x[32*i +: 32] = w; end
            logq.push_back(x);
        end
    endtask

    // ---------------- test ----------------
    bit [31:0] v;
    initial begin
        repeat (20) @(posedge tx_clk);
        tx_rst = 0; rx_rst = 0; urst = 0;
        repeat (300) @(posedge tx_clk);

        rd(12'hE28, v);  if (v != 32'h54524452) fail("magic");
        rd(12'hE14, v);  if (v != 100) fail("user default");
        rd(12'hE18, v);  if (v != 1) fail("rate default");
        wr(12'hE18, 1000);                  // orders per ms: the test sends them microseconds apart
        rd(12'hE3C, v);  if (v != 1000) fail("ack timeout default");

        // 1. ARP request -> reply through the responder
        begin
            bq_t f;
            for (int i = 0; i < 6; i++) f.push_back(8'hFF);
            for (int i = 5; i >= 0; i--) f.push_back(EX_MAC[8*i +: 8]);
            put16be(f, 16'h0806); put16be(f, 1); put16be(f, 16'h0800); f.push_back(6); f.push_back(4); put16be(f, 1);
            for (int i = 5; i >= 0; i--) f.push_back(EX_MAC[8*i +: 8]);
            put32be(f, EX_IP); for (int i = 0; i < 6; i++) f.push_back(0); put32be(f, K7_IP);
            send(f);
            #3000;
            if (rxq.size() != 1) fail("no ARP reply");
            else begin f = rxq.pop_front(); if (be16(f, 12) != 16'h0806 || be16(f, 20) != 2) fail("ARP reply content"); end
        end

        // 2. parameters for symbol 0; the write evaluates on an unknown top: no order
        wr(par(0, 0), 10100);  wr(par(0, 1), 5);  wr(par(0, 2), 10);  wr(par(0, 3), 50);  wr(par(0, 4), 1);
        #2000;                              // read-back shows the applied value (README: poll)
        rd(par(0, 0), v);  if (v != 10100) fail("fv readback");
        expect_none("param write on unknown top");

        // 3. 'Q' with ask 10094 <= 10100 - 5: buy 10 @ 10094
        begin bq_t m[$]; m.push_back(msg_q(0, 10090, 20, 10094, 30)); send(md(1, 1, m)); end
        expect_order("B", 0, 10094, 10, "Q seq 1");

        // 4. fill of 10 -> position 10
        begin
            automatic bq_t pl = hdr(16'h454F, 1, 1, 1, 0);
            automatic bq_t e = msg_e("B", 0, 10, 1);
            foreach (e[i]) pl.push_back(e[i]);
            send(udp_frame(16'd9000, 16'd9200, pl));
            #2000;
            begin   // a 'J' at seq 2, then the fill again at seq 2: duplicate, dropped
                automatic bq_t p2 = hdr(16'h454F, 1, 2, 1, 0);
                automatic bq_t j;
                j.push_back("J"); j.push_back("H"); j.push_back("O"); j.push_back(0); putle(j, 0, 2); putle(j, 100, 2);
                putle(j, 77, 4); putle(j, 0, 12); putle(j, 0, 8);
                foreach (j[i]) p2.push_back(j[i]);
                send(udp_frame(16'd9000, 16'd9200, p2));
                #2000;
                p2 = hdr(16'h454F, 1, 2, 1, 0);
                foreach (e[i]) p2.push_back(e[i]);
                send(udp_frame(16'd9000, 16'd9200, p2));
            end
        end
        begin   // exchange restart on the same epoch: seq far behind -> resync, delivered (a 'J')
            automatic bq_t pl = hdr(16'h454F, 1, 32'd5000, 1, 0);
            automatic bq_t j;
            j.push_back("J"); j.push_back("H"); j.push_back("O"); j.push_back(0); putle(j, 0, 2); putle(j, 100, 2);
            putle(j, 77, 4); putle(j, 0, 12); putle(j, 0, 8);
            foreach (j[i]) pl.push_back(j[i]);
            send(udp_frame(16'd9000, 16'd9200, pl));
            #2000;
            pl = hdr(16'h454F, 1, 32'd1, 1, 0, 2, 48'h99);
            foreach (j[i]) pl.push_back(j[i]);
            send(udp_frame(16'd9000, 16'd9200, pl));     // seq 1, 4999 behind, new ts48: restart, delivered
            #2000;
            send(udp_frame(16'd9000, 16'd9200, pl));     // the same seq-1 datagram again: duplicate, dropped
        end
        #2000;
        // 5. position 10, max 50: buy min(30, 10, 40) = 10
        begin bq_t m[$]; m.push_back(msg_q(0, 10090, 20, 10094, 30)); send(md(2, 1, m)); end
        expect_order("B", 0, 10094, 10, "Q seq 2");
        // 6. bid 10106 >= 10105: sell min(15, 10, 50 + 10) = 10; ask not cheap
        begin bq_t m[$]; m.push_back(msg_q(0, 10106, 15, 10110, 30)); send(md(3, 1, m)); end
        expect_order("S", 0, 10106, 10, "Q seq 3 sell");
        // 7. no edge
        begin bq_t m[$]; m.push_back(msg_q(0, 10096, 15, 10104, 30)); send(md(4, 1, m)); end
        expect_none("no edge");

        // 8. gap: seq 7 instead of 5, with a 'Q' for symbol 1 only -> symbol 0 unknown;
        //    a parameter write for symbol 0 must not fire although its last top had edge
        begin bq_t m[$]; m.push_back(msg_q(0, 10090, 20, 10094, 30)); send(md(5, 1, m)); end
        expect_order("B", 0, 10094, 10, "Q seq 5");
        begin bq_t m[$]; m.push_back(msg_q(1, 1, 1, 50000, 1)); send(md(7, 1, m)); end
        #2000;
        wr(par(0, 1), 4);                 // edge 4: re-evaluate symbol 0
        expect_none("after gap, top unknown");

        // 9. snapshot (seq 8 = next): refreshes symbol 0 -> fires; does not advance seq
        begin
            bq_t m[$];
            m.push_back(msg_q(0, 10090, 20, 10094, 30)); m.push_back(msg_q(1, 1, 1, 50000, 1));
            m.push_back(msg_q(2, 0, 0, 0, 0, 0, 0)); m.push_back(msg_q(3, 0, 0, 0, 0, 0, 0));
            send(md(8, 1, m, 8'h01));
        end
        expect_order("B", 0, 10094, 10, "snapshot");
        // 10. bad FCS: dropped
        fork
            begin bq_t m[$]; m.push_back(msg_q(0, 10090, 20, 10094, 30)); send(md(8, 1, m)); end
            corrupt_at(8);
        join
        expect_none("bad FCS");
        // 11. bad version, bad UDP length, IP fragment: dropped
        begin bq_t m[$]; m.push_back(msg_q(0, 10090, 20, 10094, 30)); send(md(8, 1, m, 0, 1)); end
        expect_none("bad version");
        begin
            bq_t m[$];  bq_t pl;
            m.push_back(msg_q(0, 10090, 20, 10094, 30));
            pl = hdr(16'h444D, 1, 8, 1, 0);
            begin automatic bq_t m0 = m[0]; foreach (m0[j]) pl.push_back(m0[j]); end
            send(udp_frame(16'd9100, 16'd9100, pl, 16'd60));
            send(udp_frame(16'd9100, 16'd9100, pl, 16'd0, 1));
        end
        expect_none("bad length / fragment");
        // 12. epoch change: seq 1 of epoch 2 is fine and fires
        begin bq_t m[$]; m.push_back(msg_q(0, 10090, 20, 10094, 30)); send(md(1, 2, m)); end
        expect_order("B", 0, 10094, 10, "epoch 2 seq 1");
        // 13. kill switch: no order
        kb0 = n_kbeat;  kp0 = n_kparam;
        wr(12'hE10, 1);
        begin bq_t m[$]; m.push_back(msg_q(0, 10090, 20, 10094, 30)); send(md(2, 2, m)); end
        expect_none("kill");
        // a KILL write is a global write: the core re-evaluates every symbol on the release (the stub
        // does not), so the top is moved to no edge first and both see nothing to do
        begin bq_t m[$]; m.push_back(msg_q(0, 10096, 15, 10104, 30)); send(md(3, 2, m)); end
        expect_none("kill, no edge");
        wr(12'hE10, 0);
        #1000;
        if (shell.p_kill !== 1'b0) fail("KILL not released (empty write queue)");
        kill_beats(kb0, kp0, 2, "KILL 1, 0");
        kb0 = n_kbeat;  kp0 = n_kparam;
        // fast engage / release pairs: must always end released
        for (int i = 0; i < 8; i++) begin
            wr(12'hE10, 1);  repeat (i) @(posedge uclk);  wr(12'hE10, 0);
        end
        #1000;
        if (shell.p_kill !== 1'b0) fail("KILL stuck after fast engage/release pairs");
        kill_beats(kb0, kp0, 16, "fast engage / release pairs");
        // KILL=1, KILL=1 back to back (the second one while killed), then the release
        kb0 = n_kbeat;  kp0 = n_kparam;
        wr(12'hE10, 1);  wr(12'hE10, 1);
        kill_beats(kb0, kp0, 2, "KILL 1, 1");
        if (shell.p_kill !== 1'b1) fail("KILL 1, 1: not engaged");
        kb0 = n_kbeat;  kp0 = n_kparam;
        wr(12'hE10, 0);
        kill_beats(kb0, kp0, 1, "KILL 0 after 1, 1");
        if (shell.p_kill !== 1'b0) fail("KILL 1, 1, 0: not released");
        // KILL=1 then KILL=0 queued before the first pops: one engage beat (fast), one release beat
        kb0 = n_kbeat;  kp0 = n_kparam;
        // (stalls the clk side like a busy LOG_CLEAR: forcing w_pop alone would re-apply the head write)
        force shell.clr_busy = 1'b1;
        wr(12'hE10, 1);  wr(12'hE10, 0);
        #2000;
        if (shell.p_kill !== 1'b1) fail("KILL 1, 0 queued: not engaged at once");
        if (n_kbeat - kb0 != 1) fail($sformatf("KILL 1, 0 queued: %0d beats before the pops", n_kbeat - kb0));
        release shell.clr_busy;
        kill_beats(kb0, kp0, 2, "KILL 1, 0 queued");
        if (shell.p_kill !== 1'b0) fail("KILL 1, 0 queued: not released");
        // 14. position limit: pos = 10 (one fill); max_pos 10 -> no buy
        wr(par(0, 3), 10);
        expect_none("pos limit (param write)");
        begin bq_t m[$]; m.push_back(msg_q(0, 10090, 20, 10094, 30)); send(md(4, 2, m)); end
        expect_none("pos limit");

        // ---------------- counters ----------------
        wait_snap();
        rd(12'hEC0, v);  if (v != 11) fail($sformatf("MD_DGRAMS %0d", v));
        rd(12'hEC8, v);  if (v != 4 + n_orders - 1) fail($sformatf("OE_DGRAMS %0d", v));
        rd(12'hEE8, v);  if (v != 3 + 0) fail($sformatf("REJECTS %0d", v));
        rd(12'hED0, v);  if (v != n_orders) fail($sformatf("ORDERS %0d", v));
        rd(12'hED8, v);  if (v != 6) fail($sformatf("RX_DROPS %0d", v));
        rd(12'hEDC, v);  if (v != 1) fail($sformatf("SEQ_GAPS %0d", v));   // seq 7
        rd(12'hEE0, v);  if (v != 2) fail($sformatf("EPOCH_CHANGES %0d", v));
        rd(12'hEE4, v);  if (v != 1) fail($sformatf("FILLS %0d", v));
        rd(12'hEEC, v);  if (v != 10) fail($sformatf("FILLED_QTY %0d", v));
        rd(12'hEF8, v);  if (v != n_orders) fail($sformatf("T2T_COUNT %0d", v));
        rd(12'hF80, v);  if (v != 10) fail($sformatf("POS[0] %0d", v));
        rd(12'hF90, v);  if (v != 60) fail($sformatf("EDGE_BUY[0] lo %0d", v));   // (10100 - 10094) * 10
        rd(12'hF94, v);  if (v != 0) fail("EDGE_BUY[0] hi");
        begin
            automatic bit [31:0] mn, mx, s, h, tot = 0;
            rd(12'hEF0, mn);  rd(12'hEF4, mx);  rd(12'hEFC, s);
            $display("tick-to-trade (cycles, MD first beat after CDC -> order first beat to MAC): min %0d max %0d mean %0.1f",
                     mn, mx, real'(s) / n_orders);
            if (mn == 0 || mx > 60) fail("t2t range");
            for (int i = 0; i < 32; i++) begin rd(12'hF00 + 4 * i, h); tot += h; end
            if (tot != n_orders) fail($sformatf("histogram total %0d", tot));
        end

        // ---------------- log ----------------
        #200000;                           // let a stats snapshot happen (STATS_PERIOD 20000)
        drain_log();
        begin
            automatic int kinds[int];  automatic bit [31:0] last = 0;  automatic int hdr_ok = 0, pcie = 0;
            foreach (logq[i]) begin
                automatic rec_t x = logq[i];
                if (x[71:64] != 2) fail("component");
                if (x[159:128] != last + 1) fail($sformatf("log seq %0d after %0d", x[159:128], last));
                last = x[159:128];
                kinds[x[79:72]]++;
                if (x[79:72] == 8'h05 && x[111:96] == 1) begin
                    automatic rec_t nx = (i + 1 < logq.size()) ? logq[i + 1] : '0;
                    if (nx[127:112] == x[127:112] && (nx[79:72] == 8'h04 || nx[79:72] == 8'h01)) hdr_ok++;
                    else fail($sformatf("header record %0d not followed by its first message", i));
                end
                if (x[79:72] == 8'h20 && x[111:96] == 16'h0100) pcie++;
            end
            if (errors) foreach (logq[i]) $display("  rec %0d seq %0d kind %02x code %0d dgram %0d ip %08x aux %0d",
                i, logq[i][159:128], logq[i][79:72], logq[i][111:96], logq[i][127:112], logq[i][191:160], logq[i][255:224]);
            $display("log: %0d records, kinds:", logq.size());
            foreach (kinds[k]) $display("  0x%02x: %0d", k, kinds[k]);
            if (!kinds.exists(8'h01) || !kinds.exists(8'h02) || !kinds.exists(8'h04) || !kinds.exists(8'h05) ||
                !kinds.exists(8'h10) || !kinds.exists(8'h20) || !kinds.exists(8'h30) || !kinds.exists(8'h40))
                fail("a log kind is missing");
            if (kinds[8'h02] != n_orders) fail("OE out records");
            if (pcie < 9) fail($sformatf("PCIe writes logged: %0d", pcie));
            rd(12'hE00, v);  if (v != 0) fail("log not empty after drain");
            rd(12'hE34, v);  if (v != last) fail($sformatf("LOG_SEQ %0d, last record %0d", v, last));
            rd(12'hE2C, v);  if (v[1]) fail("STATUS write-lost bit");
            rd(12'hFD0, v);  if (v != 0) fail("WR_LOST");
            // ACK_TIMEOUT register
            rd(12'hE3C, v);  if (v != 1000) fail("ACK_TIMEOUT default");
            // register writes are logged even with every kind disabled
            wr(12'hE0C, 32'h0000_0000);
            wr(12'hE3C, 500);
            wr(12'hE28, 1);  wr(12'hEC0, 1);       // RO: ignored, not logged
            #2000;
            rd(12'hE3C, v);  if (v != 500) fail("ACK_TIMEOUT readback");
            logq = {};  drain_log();
            if (logq.size() != 2 || logq[0][79:72] != 8'h20 || logq[0][111:96] != 16'h0100 || logq[0][191:160] != 32'hE0C ||
                logq[1][191:160] != 32'hE3C || logq[1][255:224] != 500)
                fail($sformatf("register writes with LOG_CTRL 0: %0d records", logq.size()));
            begin
                automatic bit [31:0] s0 = logq[1][159:128];
                // LOG_CLEAR: queue records, clear; the LOG_CLEAR record must be the first one after the gap
                // (the gap: E0C + two USER writes, plus the HLS core's parameter record for each USER write)
                wr(12'hE0C, 32'h0000_01FF);
                wr(12'hE14, 100);  wr(12'hE14, 100);
                #2000;
                rd(12'hE00, v);  if (v < 3) fail("no records before LOG_CLEAR");
                wr(12'hE0C, 32'h8000_01FF);
                #2000;
                logq = {};  drain_log();
                if (logq.size() != 1) fail($sformatf("LOG_CLEAR left %0d records", logq.size()));
                else if (logq[0][191:160] != 32'hE0C || logq[0][255:224] != 32'h8000_01FF || logq[0][159:128] != s0 + 4 + 2 * (HLS != 0))
                    fail($sformatf("LOG_CLEAR record: addr %h value %h seq %0d (want %0d)", logq[0][191:160],
                                   logq[0][255:224], logq[0][159:128], s0 + 4 + 2 * (HLS != 0)));
            end
            rd(12'hE08, v);  if (v != 0) fail("LOG_DROPS after LOG_CLEAR");
            // (the clk side is jammed by forcing clr_busy, which stops both the pop and the apply branch;
            // forcing w_pop alone would re-apply the head write every cycle)
            // write FIFO overflow: jam the clk side, write 80 times, KILL last; KILL must still apply
            force shell.clr_busy = 1'b1;
            for (int i = 0; i < 80; i++) wr(12'hE14, 200 + i);
            wr(12'hE10, 1);
            #1000;
            if (shell.p_kill !== 1'b1) fail("KILL not applied while the write FIFO is full");
            rd(12'hE2C, v);  if (!v[1]) fail("STATUS write-lost bit not set");
            rd(12'hFD0, v);  if (v == 0) fail("WR_LOST is 0");
            $display("write FIFO overflow: %0d writes lost, KILL applied", v);
            release shell.clr_busy;
            #20000;
            rd(12'hE14, v);  if (v < 200) fail($sformatf("USER read-back %0d", v));
            rd(12'hE10, v);  if (v != 1) fail("KILL read-back");
            logq = {};  drain_log();
            begin
                automatic int lost_rec = 0;
                foreach (logq[i]) if (logq[i][79:72] == 8'h30 && logq[i][111:96] == 16'h0120) lost_rec++;
                if (lost_rec == 0) fail("no 0x30/0x0120 write-lost record");
            end
            wr(12'hE10, 0);
            #20000;
            // KILL release is ordered: KILL=1, a backlog of an fv change, KILL=0. While the fv
            // write is still queued, a 'Q' that fires on the old fv must not send an order.
            wr(par(0, 3), 50);  #5000;          // room to buy again (pos 10)
            rxq = {};
            wr(12'hE10, 1);  #2000;
            force shell.clr_busy = 1'b1;
            wr(par(0, 0), 10092);               // new fv: no edge on ask 10094 / bid 10090
            wr(12'hE10, 0);
            #2000;
            if (shell.p_kill !== 1'b1) fail("KILL released ahead of a queued write");
            begin bq_t m[$]; m.push_back(msg_q(0, 10090, 20, 10094, 30)); send(md(5, 2, m)); end
            expect_none("KILL release overtaking a queued fv write");
            release shell.clr_busy;
            #5000;
            if (shell.p_kill !== 1'b0) fail("KILL not released after the queue drained");
            begin bq_t m[$]; m.push_back(msg_q(0, 10090, 20, 10094, 30)); send(md(6, 2, m)); end
            expect_none("new fv applied before the release");
            // 20 engage / release pairs inside one backlog (more than a 4-bit sequence holds):
            // engaged throughout, released only when the last KILL=0 is applied
            force shell.clr_busy = 1'b1;
            for (int i = 0; i < 20; i++) begin wr(12'hE10, 1); wr(12'hE10, 0); end
            #1000;
            if (shell.p_kill !== 1'b1) fail("KILL released inside a backlog of 20 engage/release pairs");
            release shell.clr_busy;
            #20000;                             // 40 KILL beats, each re-evaluating every symbol in the core
            if (shell.p_kill !== 1'b0) fail("KILL not released after 20 pairs");
        end

        // back-to-back orders: a KILL release re-evaluates every symbol, so tops that crossed while
        // killed fire one after another; each frame needs its own ip_id and header checksum
        // (orders above were dropped from rxq without expect_order: count from ORDERS again)
        wait_snap();  rd(12'hED0, v);  n_orders = v;
        ack(n_orders, 0);       // the last of them (sym 0, after the max_pos write) is still outstanding
        wr(12'hE14, 100);                                      // USER back to 100
        wr(12'hE10, 1);  #2000;
        wr(par(0, 0), 10092);  wr(par(0, 1), 4);               // sym 0: no edge on 10090 / 10094
        wr(par(1, 4), 0);                                      // sym 1 off
        for (int s = 2; s < 4; s++) begin
            wr(par(s, 0), 10100);  wr(par(s, 1), 4);  wr(par(s, 2), 10);  wr(par(s, 3), 1000);  wr(par(s, 4), 1);
        end
        begin bq_t m[$]; m.push_back(msg_q(0, 10090, 20, 10094, 30)); m.push_back(msg_q(2, 10090, 20, 10094, 5));
              m.push_back(msg_q(3, 10090, 20, 10094, 5)); send(md(7, 2, m)); end
        expect_none("back-to-back: killed");
        rxq = {};
        wr(12'hE10, 0);
        expect_order("B", 2, 10094, 5, "back-to-back 1 of 2");
        expect_order("B", 3, 10094, 5, "back-to-back 2 of 2");
        expect_none("back-to-back: only two");
        // a burst of four: every symbol crosses at the release
        wr(12'hE10, 1);  #2000;
        for (int s = 0; s < 4; s++) begin
            wr(par(s, 0), 10100);  wr(par(s, 1), 4);  wr(par(s, 2), 10);  wr(par(s, 3), 1000);  wr(par(s, 4), 1);
        end
        begin bq_t m[$]; for (int s = 0; s < 4; s++) m.push_back(msg_q(s, 10090, 20, 10094, 5));
              send(md(8, 2, m)); end
        expect_none("burst: killed");
        rxq = {};
        wr(12'hE10, 0);
        for (int s = 0; s < 4; s++) expect_order("B", s, 10094, 5, $sformatf("burst %0d of 4", s + 1));
        expect_none("burst: only four");

        // fill the parameter FIFO: the core sees it empty while 12 parameter writes arrive; the FIFO
        // stops at 7 (room2), the rest wait in the write queue; then all 12 beats arrive, in order
        begin
            automatic int b0 = n_pbeat;
            force shell.pf_valid = 1'b0;
            for (int i = 0; i < 12; i++) wr(par(2, 1), 4 + (i % 2));     // edge 4, 5, 4, ...: no fills
            #3000;
            if (n_pbeat != b0) fail("parameter beats taken while the core saw an empty FIFO");
            release shell.pf_valid;
            #10000;
            if (n_pbeat - b0 != 12) fail($sformatf("parameter FIFO fill: %0d beats for 12 writes", n_pbeat - b0));
            if (!pf_hi) fail("parameter FIFO never filled after a pointer wrap");
        end
        // fill the log source FIFOs: tr_log stops popping while MD comes in (the RX path waits for room in
        // sources 0/1) and bad datagrams are dropped (tr_rx's records, source 4, are pushed regardless);
        // records that find their source FIFO full are dropped and counted in LOG_DROPS, nothing is overwritten
        begin
            automatic int d0, fp0 = lf_full_push;
            rd(12'hE08, v);  d0 = v;
            // source 4: one record per bad datagram, popped at once while tr_log runs; step its pointers
            // until rp is in the upper half (rp[4] = 1)
            for (int i = 0; i < 40 && !shell.u_log.src[4].f.rp[4]; i++) begin
                bq_t m[$];  m.push_back(msg_q(0, 10090, 20, 10110, 30));
                send(md(17, 2, m, 0, 3));
                #500;
            end
            if (!shell.u_log.src[4].f.rp[4]) fail("log source 4: rp not in the upper half before the stall");
            rd(12'hE08, v);  d0 = v;
            force shell.u_log.pop = '0;
            for (int i = 0; i < 8; i++) begin
                bq_t m[$];
                for (int s = 0; s < 4; s++) m.push_back(msg_q(s, 10090, 20, 10110, 30));   // no edge
                send(md(9 + i, 2, m));
            end
            // tr_rx logs a record per dropped datagram without backpressure (source 4): overflow it. Its
            // read pointer was moved to the upper half first (below, before the stall), so the full FIFO
            // has wp = rp - 16 < rp.
            for (int i = 0; i < 24; i++) begin
                bq_t m[$];  m.push_back(msg_q(0, 10090, 20, 10110, 30));
                send(md(17, 2, m, 0, 3));                                        // bad version
            end
            #2000;
            release shell.u_log.pop;
            #5000;
            rd(12'hE08, v);
            if (lf_full == 0) fail("no log source FIFO filled after a pointer wrap");
            if (!lf_full_lt[4]) fail("log source 4 never full with wp < rp");
            if (lf_full_push - fp0 == 0) fail("log stall: no record found its source FIFO full");
            if (v - d0 != lf_full_push - fp0)
                fail($sformatf("log stall: LOG_DROPS +%0d, pushes into a full source FIFO %0d", v - d0, lf_full_push - fp0));
            $display("log source FIFOs full after a wrap: %b, full with wp < rp: %b, %0d records dropped and counted",
                     lf_full, lf_full_lt, lf_full_push - fp0);
        end

        if (errors == 0) $display("TEST PASSED");
        else $display("TEST FAILED (%0d errors)", errors);
        $finish;
    end
    initial begin #20ms; $display("TEST FAILED (timeout)"); $finish; end
endmodule
