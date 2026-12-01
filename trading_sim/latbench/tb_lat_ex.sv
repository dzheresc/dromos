// tb_lat_ex.sv - ku5p_exchange latency bench (trading_sim/latbench): ex_core with the HLS match_engine RTL
// and a real MAC per lane (link_port), as ku5p_exchange/sim/tb_ex.sv, driven with NREP rounds of
//   rest:   client (lane 2) 'O' DAY buy 4 @ 10100          -> 'A' to the client, MD 'A'+'Q' on lanes 1 and 2
//   cross:  bot (lane 1) 'O' IOC sell 4 @ 10100 (fills it) -> 'A' + 'E'(R) to the bot, 'E'(A) to the client, MD
//   cancel: client 'O' DAY buy 4 @ 10090, then 'X' on it   -> 'C' to the client, MD 'X'+'Q'
// so per-message-type latencies can be compared between branches (run_latbench.sh). Lane clocks run
// 31/62/94/125 ppm slow against the core clock (1 fs precision), so the lane -> core CDC phase sweeps across rounds.
// Per output frame: wire = XGMII /S/ of the input frame into our RX -> XGMII /S/ of the output frame out
// of our TX (ns). Per OE output datagram: aux of its log header record (0x05 code 2) = core cycles from
// the input's MAC RX first beat to the output's TX FIFO first beat (protocol.md "Logging").
// Output: "LATROW <name> n <n> wire_ns <min> <p50> <p99> <max> aux_cyc <min> <p50> <p99> <max>" (aux "-"
// for MD, which has no aux), then "LATBENCH PASS" / "LATBENCH FAIL".
`timescale 1ns/1fs
module tb_lat_ex #(parameter integer NREP = 30);
    reg uclk = 0;     always #2.0  uclk = ~uclk;
    reg freerun = 0;  always #5.0 freerun = ~freerun;     // 100 MHz -> core 156.25 MHz
    reg [3:0] lclk = 0;
    always #3.2001 lclk[0] = ~lclk[0];
    initial begin #0.7; forever #3.2002 lclk[1] = ~lclk[1]; end
    initial begin #1.9; forever #3.2003 lclk[2] = ~lclk[2]; end
    initial begin #2.6; forever #3.2004 lclk[3] = ~lclk[3]; end
    reg urst = 1, lrst = 1;

    localparam [79:0] ADDR0 = {48'h02_4B_55_00_01_01, 32'hC0A8016E};
    localparam [79:0] ADDR1 = {48'h02_4B_55_00_02_01, 32'h0A140002};
    localparam [79:0] ADDR2 = {48'h02_4B_55_00_03_01, 32'h0A1E0001};
    localparam [79:0] ADDR3 = {48'h02_4B_55_00_04_01, 32'h0A280001};
    wire [4*80-1:0] addr_cfg = {ADDR3, ADDR2, ADDR1, ADDR0};
    wire [3:0]   av, ar, al, rb, rl, ru;  wire [255:0] ad, rd, rts;  wire [31:0] ak, rk;  wire [63:0] ts_cyc;
    wire core_clk;
    reg  [63:0] pt_d [0:3];  reg [7:0] pt_k [0:3];  reg [3:0] pt_v = 0, pt_l = 0;  wire [3:0] pt_r;
    wire [63:0] pr_d [0:3];  wire [7:0] pr_k [0:3];  wire [3:0] pr_v, pr_l, pr_u;
    genvar g;
    generate for (g = 0; g < 4; g = g + 1) begin : ln
        wire [63:0] txd, rxd;  wire [7:0] txc, rxc;
        link_port #(.SNAP_BITS(8)) port (
            .tx_clk(lclk[g]), .tx_rst(lrst), .rx_clk(lclk[g]), .rx_rst(lrst),
            .local_mac(addr_cfg[80*g + 32 +: 48]), .local_ip(addr_cfg[80*g +: 32]),
            .xgmii_txd(txd), .xgmii_txc(txc), .xgmii_rxd(rxd), .xgmii_rxc(rxc),
            .st(), .st_tgl(), .act(),
            .a_tdata(ad[64*g +: 64]), .a_tkeep(ak[8*g +: 8]), .a_tvalid(av[g]), .a_tready(ar[g]), .a_tlast(al[g]),
            .r_tdata(rd[64*g +: 64]), .r_tkeep(rk[8*g +: 8]), .r_beat(rb[g]), .r_tlast(rl[g]), .r_tuser(ru[g]),
            .ts_clk(core_clk), .ts_cyc(ts_cyc), .r_ts(rts[64*g +: 64]));
        axis_xgmii_tx_64 ptx (.clk(lclk[g]), .rst(lrst),
            .s_axis_tdata(pt_d[g]), .s_axis_tkeep(pt_k[g]), .s_axis_tvalid(pt_v[g]), .s_axis_tready(pt_r[g]),
            .s_axis_tlast(pt_l[g]), .s_axis_tuser(1'b0), .xgmii_txd(rxd), .xgmii_txc(rxc),
            .ptp_ts(96'd0), .m_axis_ptp_ts(), .m_axis_ptp_ts_tag(), .m_axis_ptp_ts_valid(),
            .cfg_ifg(8'd12), .cfg_tx_enable(1'b1), .start_packet(), .error_underflow());
        axis_xgmii_rx_64 prx (.clk(lclk[g]), .rst(lrst), .xgmii_rxd(txd), .xgmii_rxc(txc),
            .m_axis_tdata(pr_d[g]), .m_axis_tkeep(pr_k[g]), .m_axis_tvalid(pr_v[g]), .m_axis_tlast(pr_l[g]),
            .m_axis_tuser(pr_u[g]), .ptp_ts(96'd0), .cfg_rx_enable(1'b1), .start_packet(),
            .error_bad_frame(), .error_bad_fcs());
    end endgenerate

    reg         req = 0, we = 0;  reg [11:2] addr = 0;  reg [31:0] wdata = 0;  wire [31:0] rdata;
    ex_core dut (.freerun(freerun), .por_async(urst), .core_clk(core_clk), .core_locked(),
        .lane_txclk(lclk), .lane_txrst({4{lrst}}),
        .a_tdata(ad), .a_tkeep(ak), .a_tvalid(av), .a_tready(ar), .a_tlast(al),
        .r_tdata(rd), .r_tkeep(rk), .r_beat(rb), .r_tlast(rl), .r_tuser(ru), .r_ts(rts),
        .ts_cyc(ts_cyc), .addr_cfg(addr_cfg), .port_st(1024'd0),
        .uclk(uclk), .urst(urst), .req(req), .we(we), .addr(addr), .wdata(wdata), .rdata(rdata),
        .log_pio_off(1'b0), .log_dm_valid(), .log_dm_data(), .log_dm_rec(), .log_dm_pop(1'b0));

    task wr(input [11:0] a, input [31:0] d);
        begin @(negedge uclk); req = 1; we = 1; addr = a[11:2]; wdata = d; @(negedge uclk); req = 0; we = 0; end
    endtask
    task rdr(input [11:0] a, output [31:0] d);
        begin @(negedge uclk); req = 1; we = 0; addr = a[11:2]; @(posedge uclk); #0.1 d = rdata; @(negedge uclk); req = 0; end
    endtask

    int errors = 0;
    task automatic fail(input string s); $display("FAIL: %s  (t=%0t)", s, $time); errors++; endtask

    // ---------------- XGMII /S/ times and frames, per lane (fixed arrays: xelab stalls on queues of queues) ----
    typedef byte unsigned bq_t[$];
    localparam int MAXF = 512, MAXB = 192;
    reg [7:0]  fr [0:3][0:MAXF-1][0:MAXB-1];
    integer    flen [0:3][0:MAXF-1];
    integer    nfr [0:3], pos [0:3], nsi [0:3], nso [0:3];
    realtime   s_in [0:3][0:MAXF-1], s_out [0:3][0:MAXF-1];
    initial for (int q = 0; q < 4; q++) begin nfr[q] = 0; pos[q] = 0; nsi[q] = 0; nso[q] = 0; end
    function automatic bit sof(input [63:0] d, input [7:0] c);
        return (c[0] && d[7:0] == 8'hFB) || (c[4] && d[39:32] == 8'hFB);
    endfunction
    generate for (g = 0; g < 4; g = g + 1) begin : mon
        always @(posedge lclk[g]) begin
            if (sof(ln[g].rxd, ln[g].rxc) && nsi[g] < MAXF) begin s_in[g][nsi[g]] = $realtime; nsi[g] = nsi[g] + 1; end
            if (sof(ln[g].txd, ln[g].txc) && nso[g] < MAXF) begin s_out[g][nso[g]] = $realtime; nso[g] = nso[g] + 1; end
            if (pr_v[g]) begin
                for (int j = 0; j < 8; j++) if (pr_k[g][j] && nfr[g] < MAXF && pos[g] < MAXB) begin
                    fr[g][nfr[g]][pos[g]] = pr_d[g][8*j +: 8];  pos[g] = pos[g] + 1;
                end
                if (pr_l[g]) begin
                    if (pr_u[g]) fail("bad frame from our MAC");
                    if (nfr[g] < MAXF) begin flen[g][nfr[g]] = pos[g]; nfr[g] = nfr[g] + 1; end
                    pos[g] = 0;
                end
            end
        end
    end endgenerate

    // ---------------- frame builder (peer TX) ----------------
    function automatic void put16be(ref bq_t f, input [15:0] v); f.push_back(v[15:8]); f.push_back(v[7:0]); endfunction
    function automatic void putle(ref bq_t f, input [63:0] v, input int n); for (int i = 0; i < n; i++) f.push_back(v[8*i +: 8]); endfunction
    function automatic bq_t oe_frame(input int lane, input [47:0] smac, input [31:0] sip, input [15:0] sp, input bq_t m);
        bq_t f;  int ul = 24 + 32;
        reg [47:0] dmac = addr_cfg[80*lane + 32 +: 48];  reg [31:0] dip = addr_cfg[80*lane +: 32];
        for (int i = 5; i >= 0; i--) f.push_back(dmac[8*i +: 8]);
        for (int i = 5; i >= 0; i--) f.push_back(smac[8*i +: 8]);
        put16be(f, 16'h0800); f.push_back(8'h45); f.push_back(0); put16be(f, 20 + ul); put16be(f, 0);
        put16be(f, 16'h4000); f.push_back(64); f.push_back(17); put16be(f, 0);
        for (int i = 3; i >= 0; i--) f.push_back(sip[8*i +: 8]);
        for (int i = 3; i >= 0; i--) f.push_back(dip[8*i +: 8]);
        put16be(f, sp); put16be(f, 16'd9000); put16be(f, ul); put16be(f, 0);
        f.push_back(8'h4F); f.push_back(8'h45); f.push_back(1); f.push_back(2); putle(f, 0, 12);  // OE header, count 1
        foreach (m[i]) f.push_back(m[i]);
        return f;
    endfunction
    function automatic bq_t msg_o(input [7:0] side, input [7:0] tif, input [15:0] user, input [31:0] tok, input [31:0] px, input [31:0] qty);
        bq_t m;
        m.push_back("O"); m.push_back(side); m.push_back(tif); m.push_back(0); putle(m, 0, 2); putle(m, user, 2);
        putle(m, tok, 4); putle(m, px, 4); putle(m, qty, 4); putle(m, 0, 12);
        return m;
    endfunction
    function automatic bq_t msg_x(input [15:0] user, input [31:0] tok, input [31:0] ref_);
        bq_t m;
        m.push_back("X"); putle(m, 0, 3); putle(m, 0, 2); putle(m, user, 2); putle(m, tok, 4); putle(m, 0, 4); putle(m, ref_, 4);
        putle(m, 0, 12);
        return m;
    endfunction
    bq_t txf;                            // the frame to send (a static task, as tb_ex's: xelab hung on the automatic version)
    task send(input integer l);
        integer n, i, j;  reg [63:0] w;  reg [7:0] k;
        begin
            n = txf.size();
            if (n == 0) fail("empty frame");
            for (i = 0; i < n; i = i + 8) begin
                w = 0; k = 0;
                for (j = 0; j < 8; j = j + 1) if (i + j < n) begin w[8*j +: 8] = txf[i+j]; k[j] = 1; end
                @(negedge lclk[l]); pt_v[l] = 1; pt_d[l] = w; pt_k[l] = k; pt_l[l] = (i + 8 >= n);
                @(posedge lclk[l]); while (!pt_r[l]) @(posedge lclk[l]);
            end
            @(negedge lclk[l]); pt_v[l] = 0; pt_l[l] = 0;
        end
    endtask

    // ---------------- samples ----------------
    // wire classes: input class x output (lane, OE type / MD types)
    localparam int NW = 12, NA = 6, MAXS = 256;
    string wname [NW] = '{"rest:A@2", "rest:MD(AQ)@1", "rest:MD(AQ)@2", "cross:A@1", "cross:E_R@1", "cross:E_A@2",
                          "cross:MD(EQ)@1", "cross:MD(EQ)@2", "cancel:C@2", "cancel:MD(XQ)@1", "cancel:MD(XQ)@2", "other"};
    string aname [NA] = '{"ack_A->client", "ack_A->bot_IOC", "fill_E_R->bot", "fill_E_A->client", "cancel_C->client", "other"};
    real   wsamp [0:NW-1][0:MAXS-1];  int wn [NW];
    int    asamp [0:NA-1][0:4*MAXS-1];  int an [NA];
    initial begin for (int i = 0; i < NW; i++) wn[i] = 0; for (int i = 0; i < NA; i++) an[i] = 0; end
    int  nseen [0:3];
    initial for (int q = 0; q < 4; q++) nseen[q] = 0;
    function automatic int unsigned be16(input int l, input int f, input int i); return {fr[l][f][i], fr[l][f][i+1]}; endfunction
    function automatic int unsigned le32(input int l, input int f, input int i); return {fr[l][f][i+3], fr[l][f][i+2], fr[l][f][i+1], fr[l][f][i]}; endfunction
    // classify the frames that came out since the last call; cls 0 rest, 1 cross, 2 cancel
    task automatic collect(input int cls, input realtime t_in, output int unsigned a_ref);
        a_ref = 0;
        for (int l = 1; l <= 2; l++) begin
            while (nseen[l] < nfr[l]) begin
                int f = nseen[l], c = NW - 1;  reg [7:0] t0, t1;
                nseen[l]++;
                if (flen[l][f] < 90 || be16(l, f, 12) != 16'h0800) continue;
                t0 = fr[l][f][58];  t1 = fr[l][f][90];
                if (be16(l, f, 34) == 16'd9100) begin
                    if (fr[l][f][51][0]) continue;                       // snapshot
                    if (fr[l][f][44] == 2 && t1 == "Q") begin
                        if (cls == 0 && t0 == "A") c = 1 + (l - 1);
                        if (cls == 1 && t0 == "E") c = 6 + (l - 1);
                        if (cls == 2 && t0 == "X") c = 9 + (l - 1);
                    end
                end else if (be16(l, f, 34) == 16'd9000) begin
                    if (cls == 0 && t0 == "A" && l == 2) begin c = 0; a_ref = le32(l, f, 58 + 20); end
                    if (cls == 1 && t0 == "A" && l == 1) c = 3;
                    if (cls == 1 && t0 == "E" && l == 1 && fr[l][f][60] == "R") c = 4;
                    if (cls == 1 && t0 == "E" && l == 2 && fr[l][f][60] == "A") c = 5;
                    if (cls == 2 && t0 == "C" && l == 2) c = 8;
                end else continue;
                if (c == NW - 1) fail($sformatf("unexpected frame: class %0d lane %0d type %c", cls, l, t0));
                if (wn[c] < MAXS) begin wsamp[c][wn[c]] = s_out[l][f] - t_in; wn[c]++; end
            end
        end
    endtask

    // aux per OE output: header 0x05/2 records (aux, by dgram id) and the 0x02 copies (type, destination)
    int aux_by_dg[int];  int cls_by_dg[int];
    task automatic drain_log();
        reg [31:0] n, w;  reg [511:0] x;  reg [7:0] t;
        rdr(12'hE00, n);
        for (int r = 0; r < n; r++) begin
            for (int i = 0; i < 16; i++) begin rdr(12'hE04, w); x[32*i +: 32] = w; end
            if (x[79:72] == 8'h05 && x[111:96] == 16'd2 && x[207:192] != 16'd9100) aux_by_dg[x[127:112]] = x[255:224];
            if (x[79:72] == 8'h02) begin
                int c = NA - 1;
                t = x[263:256];
                if (t == "A" && x[207:192] == 16'd9001) c = 0;
                if (t == "A" && x[207:192] == 16'd9200) c = 1;
                if (t == "E" && x[207:192] == 16'd9200 && x[279:272] == "R") c = 2;
                if (t == "E" && x[207:192] == 16'd9001 && x[279:272] == "A") c = 3;
                if (t == "C" && x[207:192] == 16'd9001) c = 4;
                cls_by_dg[x[127:112]] = c;
            end
        end
    endtask

    function automatic string st_r(input real a[$]);
        real s[$] = a;  s.sort();
        if (s.size() == 0) return "- - - -";
        return $sformatf("%0.1f %0.1f %0.1f %0.1f", s[0], s[s.size() / 2], s[(s.size() * 99) / 100], s[s.size() - 1]);
    endfunction
    function automatic string st_i(input int a[$]);
        int s[$] = a;  s.sort();
        if (s.size() == 0) return "- - - -";
        return $sformatf("%0d %0d %0d %0d", s[0], s[s.size() / 2], s[(s.size() * 99) / 100], s[s.size() - 1]);
    endfunction

    localparam [47:0] CMAC = 48'h248A076E19B0, BMAC = 48'h024B3700006E;
    localparam [31:0] CIP  = 32'h0A1E0002,     BIP  = 32'h0A140001;
    task automatic step(input int cls, input int lane, output int unsigned a_ref);
        int i0 = nsi[lane];
        send(lane);
        #3000;
        if (nsi[lane] <= i0) begin fail($sformatf("class %0d: no /S/ in", cls)); a_ref = 0; return; end
        collect(cls, s_in[lane][i0], a_ref);
    endtask

    reg [31:0] v;
    int unsigned rf, dummy;
    bq_t m;
    initial begin
        for (int q = 0; q < 4; q++) begin pt_d[q] = 0; pt_k[q] = 0; end
        #100; lrst = 0; #100; urst = 0;
        wait (dut.locked); repeat (200) @(posedge core_clk);
        repeat (50) @(posedge uclk);
        wr(12'hE14, 0);                                    // SNAP_MS 0: no snapshots (filtered anyway)
        for (int r = 0; r < NREP; r++) begin
            m = msg_o("B", 0, 1, 1000 + 3*r, 10100, 4);  txf = oe_frame(2, CMAC, CIP, 16'd9001, m);  step(0, 2, dummy);
            m = msg_o("S", 1, 100, 2000 + r, 10100, 4);  txf = oe_frame(1, BMAC, BIP, 16'd9200, m);  step(1, 1, dummy);
            m = msg_o("B", 0, 1, 1001 + 3*r, 10090, 4);  txf = oe_frame(2, CMAC, CIP, 16'd9001, m);  step(0, 2, rf);
            if (rf == 0) fail("no order ref for the cancel");
            m = msg_x(1, 1002 + 3*r, rf);  txf = oe_frame(2, CMAC, CIP, 16'd9001, m);  step(2, 2, dummy);
            repeat ((r * 13) % 29) @(posedge lclk[2]);    // vary the start phase
            if (r % 10 == 9) drain_log();
        end
        drain_log();
        rdr(12'hE08, v);  if (v != 0) fail($sformatf("LOG_DROPS %0d", v));
        foreach (cls_by_dg[d]) if (aux_by_dg.exists(d) && an[cls_by_dg[d]] < 4*MAXS) begin
            asamp[cls_by_dg[d]][an[cls_by_dg[d]]] = aux_by_dg[d];  an[cls_by_dg[d]]++;
        end
        $display("LATCFG exchange nrep=%0d lane_ppm=-31..-125 core=156.25MHz", NREP);
        for (int c = 0; c < NW; c++) if (wn[c]) begin
            real q[$];  q = {};  for (int i = 0; i < wn[c]; i++) q.push_back(wsamp[c][i]);
            $display("LATROW ex_%s n %0d wire_ns %s aux_cyc - - - -", wname[c], wn[c], st_r(q));
        end
        for (int c = 0; c < NA; c++) if (an[c]) begin
            int q[$];  q = {};  for (int i = 0; i < an[c]; i++) q.push_back(asamp[c][i]);
            $display("LATROW ex_aux:%s n %0d wire_ns - - - - aux_cyc %s", aname[c], an[c], st_i(q));
        end
        if (wn[NW-1] || an[NA-1]) fail("unclassified outputs");
        if (errors == 0) $display("LATBENCH PASS"); else $display("LATBENCH FAIL (%0d errors)", errors);
        $finish;
    end
    initial begin #20ms; $display("LATBENCH FAIL (timeout)"); $finish; end
endmodule
