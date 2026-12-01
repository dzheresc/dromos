// tb_lat_tr.sv - k7_trader latency bench (trading_sim/latbench): trader_port + tr_shell (stub or HLS
// strategy core) against a peer 10G MAC, as k7_trader/sim/tb_trader.sv, driven with many MD datagrams so the
// tick-to-trade distribution can be compared between branches (run_latbench.sh).
// Stimulus: for count C in {1, 4} and trigger position p in 0..C-1, NREP datagrams of C 'Q's (symbols
// 0..3), where only the 'Q' at position p has edge (ask 10094 <= fv 10100 - edge 5: buy 10). Every order
// is answered with a final 'C' (IOC remainder) so the symbol is free again. The peer TX clock runs 156 ppm
// slow, so the RX CDC phase sweeps across the samples.
// Per order: wire = XGMII /S/ of the MD frame into the DUT -> XGMII /S/ of the order frame out of it (ns);
// t2t = the OE-out log record's aux (counted cycles, MD frame first beat after the CDC -> order first beat
// to the MAC, the hardware's tick-to-trade).
// Output lines "LATROW <name> n <n> wire_ns <min> <p50> <p99> <max> t2t_cyc <min> <p50> <p99> <max>";
// "LATBENCH PASS" / "LATBENCH FAIL" at the end.
`timescale 1ns/1fs
module tb_lat_tr #(parameter integer HLS = 1, parameter integer NREP = 40);
    reg tx_clk = 0, rx_clk = 0, uclk = 0;
    always #3.2     tx_clk = ~tx_clk;      // 156.25 MHz (sim: ungated)
    always #3.2005  rx_clk = ~rx_clk;      // the peer, 156 ppm slow: sweeps the RX CDC phase
    always #2.0     uclk = ~uclk;
    reg tx_rst = 1, rx_rst = 1, urst = 1;
    localparam [47:0] K7_MAC = 48'h02_4B_37_00_00_6E, EX_MAC = 48'h02_4B_55_00_02_01;
    localparam [31:0] K7_IP = 32'h0A140001, EX_IP = 32'h0A140002;

    wire [63:0] dut_txd, dut_rxd;  wire [7:0] dut_txc, dut_rxc;
    wire rb_valid, rb_last, rb_user;  wire [63:0] rb_data;  wire [7:0] rb_keep;
    wire ot_valid, ot_ready, ot_last;  wire [63:0] ot_data;  wire [7:0] ot_keep;
    trader_port #(.LOCAL_MAC(K7_MAC), .LOCAL_IP(K7_IP), .SNAP_BITS(10)) port_a (
        .tx_clk(tx_clk), .tx_rst(tx_rst), .rx_clk(rx_clk), .rx_rst(rx_rst),
        .xgmii_txd(dut_txd), .xgmii_txc(dut_txc), .xgmii_rxd(dut_rxd), .xgmii_rxc(dut_rxc),
        .rb_valid(rb_valid), .rb_data(rb_data), .rb_keep(rb_keep), .rb_last(rb_last), .rb_user(rb_user),
        .ot_valid(ot_valid), .ot_ready(ot_ready), .ot_data(ot_data), .ot_keep(ot_keep), .ot_last(ot_last),
        .st(), .st_tgl(), .act());
    reg         req = 0, we = 0;  reg [11:2] addr = 0;  reg [31:0] wdata = 0;  wire [31:0] rdata;
    tr_shell #(.LOCAL_MAC(K7_MAC), .LOCAL_IP(K7_IP), .STATS_PERIOD(1000000), .HLS_CORE(HLS)) shell (
        .clk(tx_clk), .rst_i(tx_rst),
        .rb_valid(rb_valid), .rb_data(rb_data), .rb_keep(rb_keep), .rb_last(rb_last), .rb_user(rb_user),
        .ot_valid(ot_valid), .ot_ready(ot_ready), .ot_data(ot_data), .ot_keep(ot_keep), .ot_last(ot_last),
        .link(1'b1), .uclk(uclk), .urst(urst), .req(req), .we(we), .addr(addr), .wdata(wdata),
        .rdata(rdata), .log_dma_mode(1'b0), .log_dma_ready(), .log_dma_data(), .log_dma_take(1'b0));

    reg  [63:0] p_td = 0;  reg [7:0] p_tk = 0;  reg p_tv = 0, p_tl = 0;  wire p_tr;
    wire [63:0] p_rd;  wire [7:0] p_rk;  wire p_rv, p_rl, p_ru;
    eth_mac_10g #(.ENABLE_PADDING(1), .ENABLE_DIC(1), .MIN_FRAME_LENGTH(64)) peer (
        .rx_clk(tx_clk), .rx_rst(tx_rst), .tx_clk(rx_clk), .tx_rst(rx_rst),
        .tx_axis_tdata(p_td), .tx_axis_tkeep(p_tk), .tx_axis_tvalid(p_tv), .tx_axis_tready(p_tr),
        .tx_axis_tlast(p_tl), .tx_axis_tuser(1'b0),
        .rx_axis_tdata(p_rd), .rx_axis_tkeep(p_rk), .rx_axis_tvalid(p_rv), .rx_axis_tlast(p_rl),
        .rx_axis_tuser(p_ru),
        .xgmii_rxd(dut_txd), .xgmii_rxc(dut_txc), .xgmii_txd(dut_rxd), .xgmii_txc(dut_rxc),
        .tx_ptp_ts(96'd0), .rx_ptp_ts(96'd0), .tx_axis_ptp_ts(), .tx_axis_ptp_ts_tag(),
        .tx_axis_ptp_ts_valid(), .tx_error_underflow(), .rx_error_bad_frame(), .rx_error_bad_fcs(),
        .cfg_ifg(8'd12), .cfg_tx_enable(1'b1), .cfg_rx_enable(1'b1));

    int errors = 0;
    task automatic fail(input string s); $display("FAIL: %s  (t=%0t)", s, $time); errors++; endtask

    // ---------------- XGMII start-of-frame times ----------------
    function automatic bit sof(input [63:0] d, input [7:0] c);
        return (c[0] && d[7:0] == 8'hFB) || (c[4] && d[39:32] == 8'hFB);
    endfunction
    realtime s_in[$], s_out[$];          // /S/ times, DUT RX (from the peer) and DUT TX (to the peer)
    always @(posedge rx_clk) if (sof(dut_rxd, dut_rxc)) s_in.push_back($realtime);
    always @(posedge tx_clk) if (sof(dut_txd, dut_txc)) s_out.push_back($realtime);

    typedef byte unsigned bq_t[$];
    bq_t rxq[$];  bq_t cur;
    always @(posedge tx_clk) if (p_rv) begin
        for (int i = 0; i < 8; i++) if (p_rk[i]) cur.push_back(p_rd[8*i +: 8]);
        if (p_rl) begin if (p_ru) fail("peer received a bad frame"); rxq.push_back(cur); cur = {}; end
    end
    task automatic send(input bq_t f);
        int n = f.size();
        @(posedge rx_clk);
        for (int w = 0; w * 8 < n; w++) begin
            p_tv <= 1;  p_tl <= (w * 8 + 8 >= n);
            for (int i = 0; i < 8; i++) begin p_td[8*i +: 8] <= (w * 8 + i < n) ? f[w * 8 + i] : 8'h00; p_tk[i] <= (w * 8 + i < n); end
            @(posedge rx_clk);
            while (!p_tr) @(posedge rx_clk);
        end
        p_tv <= 0;  p_tl <= 0;
    endtask
    function automatic void put16be(ref bq_t f, input [15:0] v); f.push_back(v[15:8]); f.push_back(v[7:0]); endfunction
    function automatic void put32be(ref bq_t f, input [31:0] v); put16be(f, v[31:16]); put16be(f, v[15:0]); endfunction
    function automatic void putle(ref bq_t f, input [63:0] v, input int n); for (int i = 0; i < n; i++) f.push_back(v[8*i +: 8]); endfunction
    function automatic bq_t udp_frame(input [15:0] sport, input [15:0] dport, input bq_t pl);
        bq_t f;  int ul = 8 + pl.size();
        for (int i = 5; i >= 0; i--) f.push_back(K7_MAC[8*i +: 8]);
        for (int i = 5; i >= 0; i--) f.push_back(EX_MAC[8*i +: 8]);
        put16be(f, 16'h0800);
        f.push_back(8'h45); f.push_back(8'h00); put16be(f, 20 + ul); put16be(f, 16'h1234);
        put16be(f, 16'h4000); f.push_back(8'd64); f.push_back(8'd17); put16be(f, 16'h0000);
        put32be(f, EX_IP); put32be(f, K7_IP);
        put16be(f, sport); put16be(f, dport); put16be(f, ul); put16be(f, 16'h0000);
        foreach (pl[i]) f.push_back(pl[i]);
        return f;
    endfunction
    function automatic bq_t hdr(input [15:0] magic, input int count, input [31:0] seq, input [47:0] ts);
        bq_t h;
        putle(h, magic, 2); h.push_back(count); h.push_back(2); putle(h, seq, 4); h.push_back(1); h.push_back(0); putle(h, ts, 6);
        return h;
    endfunction
    function automatic void msg_q(ref bq_t m, input [15:0] sym, input [31:0] bpx, input [31:0] apx);
        m.push_back("Q"); m.push_back(8'd3); putle(m, 0, 2); putle(m, sym, 2); putle(m, 0, 2);
        putle(m, bpx, 4); putle(m, 20, 4); putle(m, apx, 4); putle(m, 30, 4); putle(m, 64'd777, 8);
    endfunction
    task automatic wr(input [11:0] a, input [31:0] d);
        @(posedge uclk); req <= 1; we <= 1; addr <= a[11:2]; wdata <= d; @(posedge uclk); req <= 0; we <= 0; repeat (3) @(posedge uclk);
    endtask
    task automatic rd(input [11:0] a, output [31:0] d);
        @(posedge uclk); req <= 1; we <= 0; addr <= a[11:2]; @(posedge uclk); req <= 0; #0.1 d = rdata; repeat (2) @(posedge uclk);
    endtask
    function automatic [11:0] par(input int s, input int f); return 12'hE40 + 32 * s + 4 * f; endfunction
    function automatic int unsigned le16(input bq_t f, input int i); return (int'(f[i + 1]) << 8) | f[i]; endfunction
    function automatic int unsigned le32(input bq_t f, input int i); return (le16(f, i + 2) << 16) | le16(f, i); endfunction

    // ---------------- samples ----------------
    localparam int NG = 5;                // groups: 1 msg; 4 msgs trigger at 0, 1, 2, 3
    string gname[NG] = '{"md1_q0", "md4_q0", "md4_q1", "md4_q2", "md4_q3"};
    real   wire_ns[NG][$];
    int    tok_grp[int];                  // order token -> group
    int    t2t_cyc[NG][$];
    typedef bit [511:0] rec_t;
    task automatic drain_log();
        bit [31:0] n, w;
        rd(12'hE00, n);
        for (int r = 0; r < n; r++) begin
            rec_t x;
            for (int i = 0; i < 16; i++) begin rd(12'hE04, w); x[32*i +: 32] = w; end
            // OE-out copy (kind 0x02) of an 'O': aux = t2t cycles, token at msg byte 8
            if (x[79:72] == 8'h02 && x[263:256] == "O" && tok_grp.exists(x[256 + 64 +: 32]))
                t2t_cyc[tok_grp[x[256 + 64 +: 32]]].push_back(x[255:224]);
        end
    endtask

    int md_seq = 1, oe_seq = 1, n_orders = 0;
    task automatic one(input int g, input int cnt, input int pos, input int rep);
        bq_t pl;  bq_t f;  realtime t_in, t_out;  int i0, o0, t0;
        int trig_sym = (rep + pos) % 4;   // rotate the symbol that fires
        pl = hdr(16'h444D, cnt, md_seq, 48'h1000 + md_seq);  md_seq++;
        for (int k = 0; k < cnt; k++) begin
            bq_t m;  int sym = (k == pos) ? trig_sym : (trig_sym + 1 + (k < pos ? k : k - 1)) % 4;
            msg_q(m, sym, 10096, (k == pos) ? 10094 : 10104);
            foreach (m[j]) pl.push_back(m[j]);
        end
        i0 = s_in.size();  o0 = s_out.size();
        send(udp_frame(16'd9100, 16'd9100, pl));
        t0 = $time;
        while (rxq.size() == 0 && $time - t0 < 20000) @(posedge tx_clk);
        if (rxq.size() == 0) begin fail($sformatf("%s rep %0d: no order", gname[g], rep)); return; end
        f = rxq.pop_front();
        if (f.size() != 90 || f[58] != "O" || le16(f, 62) != trig_sym) begin fail($sformatf("%s rep %0d: not the order", gname[g], rep)); return; end
        n_orders++;
        tok_grp[le32(f, 66)] = g;
        if (s_in.size() <= i0 || s_out.size() <= o0) fail("no /S/ seen");
        else wire_ns[g].push_back(s_out[o0] - s_in[i0]);
        // final response: 'C' IOC remainder, OE response seq continuing
        begin
            bq_t p = hdr(16'h454F, 1, oe_seq, 48'h5000 + oe_seq);  bq_t c;
            c.push_back("C"); c.push_back("I"); putle(c, 0, 2); putle(c, trig_sym, 2); putle(c, 100, 2);
            putle(c, le32(f, 66), 4); putle(c, 0, 4); putle(c, 0, 4); putle(c, 1000, 4); putle(c, 0, 8);
            foreach (c[i]) p.push_back(c[i]);
            oe_seq++;
            send(udp_frame(16'd9000, 16'd9200, p));
        end
        repeat (40 + (rep * 7) % 23) @(posedge rx_clk);   // let the core settle; vary the start phase
        if (rxq.size() != 0) begin fail($sformatf("%s rep %0d: unexpected frame", gname[g], rep)); rxq = {}; end
    endtask

    function automatic string stats_r(input real a[$]);
        real s[$] = a;  s.sort();
        if (s.size() == 0) return "0 0 0 0";
        return $sformatf("%0.1f %0.1f %0.1f %0.1f", s[0], s[s.size() / 2], s[(s.size() * 99) / 100], s[s.size() - 1]);
    endfunction
    function automatic string stats_i(input int a[$]);
        int s[$] = a;  s.sort();
        if (s.size() == 0) return "0 0 0 0";
        return $sformatf("%0d %0d %0d %0d", s[0], s[s.size() / 2], s[(s.size() * 99) / 100], s[s.size() - 1]);
    endfunction

    bit [31:0] v;
    initial begin
        repeat (20) @(posedge tx_clk);
        tx_rst = 0; rx_rst = 0; urst = 0;
        repeat (300) @(posedge tx_clk);
        rd(12'hE28, v);  if (v != 32'h54524452) fail("magic");
        wr(12'hE18, 1000000);                                  // rate: never the limit here
        for (int s = 0; s < 4; s++) begin
            wr(par(s, 0), 10100);  wr(par(s, 1), 5);  wr(par(s, 2), 10);  wr(par(s, 3), 1000000);  wr(par(s, 4), 1);
        end
        #2000;
        // fair tops for every symbol first, so a 4-message datagram's other 'Q's never fire
        begin
            bq_t pl;
            pl = hdr(16'h444D, 4, md_seq, 48'h10);  md_seq++;
            for (int s = 0; s < 4; s++) begin bq_t m; m = {}; msg_q(m, s, 10096, 10104); foreach (m[j]) pl.push_back(m[j]); end
            send(udp_frame(16'd9100, 16'd9100, pl));
        end
        #2000;
        for (int rep = 0; rep < NREP; rep++) begin
            one(0, 1, 0, rep);
            for (int p = 0; p < 4; p++) one(1 + p, 4, p, rep);
            if (rep % 8 == 7) drain_log();
        end
        drain_log();
        rd(12'hE08, v);  if (v != 0) fail($sformatf("LOG_DROPS %0d", v));
        $display("LATCFG trader core=%s nrep=%0d orders=%0d peer_ppm=-156", HLS ? string'("hls") : string'("stub"), NREP, n_orders);
        for (int g = 0; g < NG; g++) begin
            if (t2t_cyc[g].size() != wire_ns[g].size()) fail($sformatf("%s: %0d t2t records for %0d orders", gname[g], t2t_cyc[g].size(), wire_ns[g].size()));
            $display("LATROW tr_%s n %0d wire_ns %s t2t_cyc %s", gname[g], wire_ns[g].size(), stats_r(wire_ns[g]), stats_i(t2t_cyc[g]));
        end
        if (errors == 0) $display("LATBENCH PASS"); else $display("LATBENCH FAIL (%0d errors)", errors);
        $finish;
    end
    initial begin #50ms; $display("LATBENCH FAIL (timeout)"); $finish; end
endmodule
