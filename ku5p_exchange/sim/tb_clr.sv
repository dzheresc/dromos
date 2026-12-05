// tb_clr: CLEAR and the 1 ms snapshot with live traffic on the REAL engines (doc/symeng.md, the lead's request).
// ex_core with real MACs as tb_ex. The client (lane 2) and the trader (lane 1) send day orders on all four symbols
// (both engines with NENG = 2), crossing and resting; a CLEAR is written in the middle of the traffic (datagrams
// keep arriving around it); snapshots every 1 ms (3 in the run). Scenarios (+SCEN=): 0 CLEAR mid-traffic, 1 engine 1's
// book empty at the CLEAR, 2 CLEAR just before a snapshot; HALT writes around the CLEAR give engine log records. Every frame our MACs send is dumped to
// $CLR_DUMP (lane, then the frame bytes in hex), and sim/clr_compare.py compares an NENG = 2 dump with an NENG = 1
// dump: the CLEAR's MD (X..X Q Q) and OE 'C' 'K' datagrams and every snapshot datagram byte-identical (refs mapped by
// token, ts masked), MD seq / epochs consistent. The TB itself checks one CLEAR-done record and one OE / MD epoch
// beat per CLEAR at the tap.
`timescale 1ns/1ps
module tb_clr;
`ifndef EX_NENG
`define EX_NENG 2
`endif
    // doc/symeng.md: the order ref carries the global slot local x NENG + engine (symbol 0 -> engine 0)
    localparam [31:0] REF2 = 32'h4000 | `EX_NENG;
    // ---------------- clocks ----------------
    reg uclk = 0;     always #2.0  uclk = ~uclk;         // PCIe user clock 250 MHz
    reg freerun = 0;  reg fr_en = 1;
    always #5.0 freerun = fr_en ? ~freerun : freerun;   // 100 MHz QSFP oscillator
    reg [3:0] lclk = 0;
    always #3.2 lclk[0] = ~lclk[0];
    initial begin #0.7; forever #3.2 lclk[1] = ~lclk[1]; end
    initial begin #1.9; forever #3.2 lclk[2] = ~lclk[2]; end
    initial begin #2.6; forever #3.2 lclk[3] = ~lclk[3]; end
    reg urst = 1, lrst = 1;

    // ---------------- lanes: our MAC (link_port) + the peer ----------------
    localparam [79:0] ADDR0 = {48'h02_4B_55_00_01_01, 32'hC0A8016E};
    localparam [79:0] ADDR1 = {48'h02_4B_55_00_02_01, 32'h0A140002};
    localparam [79:0] ADDR2 = {48'h02_4B_55_00_03_01, 32'h0A1E0001};
    localparam [79:0] ADDR3 = {48'h02_4B_55_00_04_01, 32'h0A280001};
    wire [4*80-1:0] addr_cfg = {ADDR3, ADDR2, ADDR1, ADDR0};
    wire [3:0]   av, ar, al, au, rb, rl, ru, rf, uf;  wire [255:0] ad, rd, rts;  wire [31:0] ak, rk;  wire [63:0] ts_cyc;
    wire [4*256-1:0] port_st;
    wire core_clk;
    // peer TX (TB -> our RX) and RX (our TX -> TB)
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
            .a_tdata(ad[64*g +: 64]), .a_tkeep(ak[8*g +: 8]), .a_tvalid(av[g]), .a_tready(ar[g]), .a_tlast(al[g]), .a_tuser(au[g]),
            .r_tdata(rd[64*g +: 64]), .r_tkeep(rk[8*g +: 8]), .r_beat(rb[g]), .r_tlast(rl[g]), .r_tuser(ru[g]), .r_tfirst(rf[g]), .tx_ufl(uf[g]),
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
    assign port_st = 0;

    // ---------------- DUT ----------------
    reg         req = 0, we = 0;  reg [11:2] addr = 0;  reg [31:0] wdata = 0;  wire [31:0] rdata;
    ex_core dut (.freerun(freerun), .por_async(urst), .core_clk(core_clk), .core_locked(),
        .lane_txclk(lclk), .lane_txrst({4{lrst}}), .lane_rxclk(lclk), .lane_rxrst({4{lrst}}), .r_tfirst(rf), .lane_txufl(uf),
        .a_tdata(ad), .a_tkeep(ak), .a_tvalid(av), .a_tready(ar), .a_tlast(al), .a_tuser(au),
        .r_tdata(rd), .r_tkeep(rk), .r_beat(rb), .r_tlast(rl), .r_tuser(ru), .r_ts(rts),
        .ts_cyc(ts_cyc), .addr_cfg(addr_cfg), .port_st(port_st),
        .uclk(uclk), .urst(urst), .req(req), .we(we), .addr(addr), .wdata(wdata), .rdata(rdata),
        .log_pio_off(1'b0), .log_dm_valid(), .log_dm_data(), .log_dm_rec(), .log_dm_pop(1'b0));

    // ---------------- register bus ----------------
    task wr(input [11:0] a, input [31:0] d);
        begin @(negedge uclk); req = 1; we = 1; addr = a[11:2]; wdata = d; @(negedge uclk); req = 0; we = 0; end
    endtask
    task rdr(input [11:0] a, output [31:0] d);
        // read data is valid for the one cycle after the request (as spi_regs / pcie_cq_pio use it)
        begin @(negedge uclk); req = 1; we = 0; addr = a[11:2]; @(posedge uclk); #0.1 d = rdata; @(negedge uclk); req = 0; end
    endtask


    // ---------------- frames out of our TX: dumped ----------------
    integer fd, q;
    reg [7:0] cur [0:3][0:1599];  integer pos [0:3];
    initial begin
        string fn;
        if (!$value$plusargs("CLR_DUMP=%s", fn)) fn = "clr_dump.txt";
        fd = $fopen(fn, "w");
        for (q = 0; q < 4; q = q + 1) pos[q] = 0;
    end
    generate for (g = 0; g < 4; g = g + 1) begin : cap
        always @(posedge lclk[g]) if (pr_v[g]) begin : c
            integer j;
            for (j = 0; j < 8; j = j + 1) if (pr_k[g][j]) begin cur[g][pos[g]] = pr_d[g][8*j +: 8]; pos[g] = pos[g] + 1; end
            if (pr_l[g]) begin
                if (pr_u[g]) $display("FAIL lane %0d: bad frame from our MAC", g);
                $fwrite(fd, "%0d ", g);
                for (j = 0; j < pos[g]; j = j + 1) $fwrite(fd, "%02x", cur[g][j]);
                $fwrite(fd, "\n");
                pos[g] = 0;
            end
        end
    end endgenerate

    // ---------------- CLEAR-done records and epoch beats at the tap ----------------
    integer n_clrdone = 0, n_ep_oe = 0, n_ep_md = 0, err = 0;
    // B2 (review-am): the CLEAR-done record's aux = the CLEAR's 'X' count, and it comes after every 'C' 'K' / 'X' copy
    // in the tap's record stream (log order). The scenario has no user cancels, so every MD 'X' is the CLEAR's.
    integer n_x = 0, n_ck = 0, clr_aux = -1, late = 0;
    always @(posedge core_clk) begin
        if (dut.u_tap.rec_valid && dut.u_tap.rec_data[79:72] == 8'h20 && dut.u_tap.rec_data[111:96] == 16'd1) begin
            n_clrdone = n_clrdone + 1;  clr_aux = dut.u_tap.rec_data[255:224];
            $display("CLEAR-done record: aux %0d; before it in the log: %0d MD 'X' and %0d OE 'C' 'K' copies", clr_aux, n_x, n_ck);
`ifdef EX_MULTI
            // per-symbol engines: ex_earb releases the record after both epoch beats, so every 'C' 'K' / 'X' copy is
            // logged before it. (NENG 1 does not guarantee this: the engine writes the record just after its last
            // 'C' / 'Q' and before the epoch beats, and the tap logs a copy only when ex_tx takes the word, so under
            // back-pressure the record can overtake the last copies; seen in scenario 1.)
            if (clr_aux != n_x) begin $display("FAIL clr: CLEAR-done aux %0d, %0d 'X' copies before it", clr_aux, n_x); err = err + 1; end
            if (n_ck != n_x) begin $display("FAIL clr: %0d 'C' 'K', %0d 'X' before the CLEAR-done record", n_ck, n_x); err = err + 1; end
`endif
        end
        if (dut.u_tap.rec_valid && dut.u_tap.rec_data[79:72] == 8'h03 && dut.u_tap.rec_data[263:256] == "X") begin
            n_x = n_x + 1;  if (n_clrdone) late = late + 1;
        end
        if (dut.u_tap.rec_valid && dut.u_tap.rec_data[79:72] == 8'h02 && dut.u_tap.rec_data[271:256] == 16'h4B43) begin  // 'C' 'K'
            n_ck = n_ck + 1;  if (n_clrdone) late = late + 1;
        end
`ifndef EX_MULTI
        late = 0;
`endif
        if (dut.eo_v && dut.eo_r && dut.eo_d[261]) n_ep_oe = n_ep_oe + 1;
        if (dut.em_v && dut.em_r && dut.em_d[258]) n_ep_md = n_ep_md + 1;
    end
    // the engines' input order, dumped for clr_compare --live: "I <symbol> <token>" per OE message as ex_tap passes it to
    // the engine side, "K" at the CLEAR CTRL
    always @(posedge core_clk) if (dut.ei_v && dut.ei_r) begin
        if (dut.ei_d[257:256] == 2'd0) $fwrite(fd, "I %0d %0d\n", dut.ei_d[47:32], dut.ei_d[95:64]);
        else if (dut.ei_d[7:0] == "K") $fwrite(fd, "K\n");
    end
    // the 1 ms snapshot CTRLs as they enter the engines (to place a CLEAR just before one: SCEN 2)
    realtime t_snap [$];
    always @(posedge core_clk) if (dut.ei_v && dut.ei_r && dut.ei_d[257:256] == 2'd1 && dut.ei_d[7:0] == "S") t_snap.push_back($realtime);

    // ---------------- frame builder (peer TX), up to 4 messages ----------------
    reg [7:0] fb [0:1599];  integer fl;
    reg [255:0] mm [0:3];
    function [255:0] msg_o(input [7:0] side, input [7:0] tif, input [15:0] sym, input [15:0] user,
                           input [31:0] tok, input [31:0] px, input [31:0] qty);
        msg_o = {96'd0, qty, px, tok, user, sym, 8'd0, tif, side, 8'h4F};
    endfunction
    task build(input [47:0] dmac, input [47:0] smac, input [31:0] dip, input [31:0] sip, input [15:0] sp, input integer n);
        integer i, k;  reg [15:0] ul;
        begin
            for (i = 0; i < 1600; i = i + 1) fb[i] = 0;
            for (i = 0; i < 6; i = i + 1) begin fb[i] = dmac[47-8*i -: 8]; fb[6+i] = smac[47-8*i -: 8]; end
            fb[12] = 8'h08; fb[13] = 8'h00; ul = 16'd24 + 16'd32 * n;
            fb[14] = 8'h45; {fb[16], fb[17]} = 16'd20 + ul; fb[22] = 64; fb[23] = 17;
            {fb[26], fb[27], fb[28], fb[29]} = sip; {fb[30], fb[31], fb[32], fb[33]} = dip;
            {fb[34], fb[35]} = sp; {fb[36], fb[37]} = 16'd9000; {fb[38], fb[39]} = ul;
            fb[42] = 8'h4F; fb[43] = 8'h45; fb[44] = n; fb[45] = 2;
            for (k = 0; k < n; k = k + 1) for (i = 0; i < 32; i = i + 1) fb[58 + 32*k + i] = mm[k][8*i +: 8];
            fl = 58 + 32 * n;
        end
    endtask
    task send(input integer l);
        integer i, j;  reg [63:0] w;  reg [7:0] k;
        begin
            for (i = 0; i < fl; i = i + 8) begin
                w = 0; k = 0;
                for (j = 0; j < 8; j = j + 1) if (i + j < fl) begin w[8*j +: 8] = fb[i+j]; k[j] = 1; end
                @(negedge lclk[l]); pt_v[l] = 1; pt_d[l] = w; pt_k[l] = k; pt_l[l] = (i + 8 >= fl);
                @(posedge lclk[l]); while (!pt_r[l]) @(posedge lclk[l]);
            end
            @(negedge lclk[l]); pt_v[l] = 0; pt_l[l] = 0;
        end
    endtask

    localparam [47:0] CMAC = 48'h248A076E19B0, BMAC = 48'h024B3700006E;
    localparam [31:0] CIP  = 32'h0A1E0002,     BIP  = 32'h0A140001;
    int unsigned seed = 7;
    function automatic int unsigned rnd(int unsigned n); rnd = $urandom(seed) % n; seed = seed * 1103515245 + 12345; endfunction
    integer tok = 1, ndg = 0;
    // one datagram of 1..4 day orders, random symbols / sides around 10100 (both engines), from the client or the trader
    // SCEN (plusarg): 0 = CLEAR in the middle of the traffic; 1 = engine 1's book empty at the CLEAR (symbols 0 / 2
    // only before it); 2 = the CLEAR just before a snapshot (both inside live traffic). Engine log records around the
    // CLEAR in every scenario: HALT writes (resume, state records 0x20 code 3) to all four symbols just before and after.
    integer scen = 0;  bit only_e0 = 0;
    // +QUIET (quiesced mode, the lead / review-am): no new input from before the CLEAR until its backlog has drained
    // (CLEAR done, both epoch beats out, the core idle), and none within ~25 us before / ~13 us after each 1 ms snapshot
    // tick (ex_regs' tick). So N = 1 and N = 2 (or two ex_tx variants) take exactly the same inputs before and after
    // each CLEAR / snapshot, and their datagrams compare byte for byte. Without it (live mode) traffic flows through
    // the CLEAR, as when the OE-merge deadlock was found; the comparison is then consistency-only (clr_compare --live).
    bit quiet = 0;
    task snap_guard;
        while (quiet && (dut.u_regs.tick > 18'd152250 || dut.u_regs.tick < 18'd2000)) @(posedge core_clk);
    endtask
    task wait_idle;                               // 300 core cycles without engine input / OE / MD / log activity
        integer n;
        begin
            n = 0;
            while (n < 300) begin
                @(posedge core_clk);
                if (dut.ei_v || dut.eo_v || dut.em_v || dut.el_v || dut.mv || |dut.txv) n = 0; else n = n + 1;
            end
        end
    endtask
    task burst(input integer count, input integer gap_ns);
        integer d, k, n, lane;
        for (d = 0; d < count; d = d + 1) begin
            snap_guard;
            lane = rnd(2) ? 1 : 2;  n = 1 + rnd(4);
            for (k = 0; k < n; k = k + 1) begin
                mm[k] = msg_o(rnd(2) ? "B" : "S", rnd(5) == 0, only_e0 ? 2 * rnd(2) : rnd(4), lane == 1 ? 16'd100 : 16'd1, tok,
                              32'd10095 + rnd(11), 32'd1 + rnd(6));
                tok = tok + 1;
            end
            if (lane == 1) build(ADDR1[79:32], BMAC, ADDR1[31:0], BIP, 16'd9200, n);
            else build(ADDR2[79:32], CMAC, ADDR2[31:0], CIP, 16'd9001, n);
            send(lane);  ndg = ndg + 1;
            #(gap_ns);
        end
    endtask

    initial begin
        for (q = 0; q < 4; q = q + 1) begin pt_d[q] = 0; pt_k[q] = 0; end
        #100; lrst = 0; #100; urst = 0;
        wait (dut.locked); repeat (200) @(posedge core_clk);
        repeat (50) @(posedge uclk);
        if (!$value$plusargs("SCEN=%d", scen)) scen = 0;
        quiet = $test$plusargs("QUIET");
        only_e0 = scen == 1;
        // SNAP_MS = 1 (reset): snapshots at ~1, 2, 3 ms
        burst(120, 2000);                        // ~0.3 .. 0.6 ms: books build up (scenario 1: symbols 0 / 2 only)
        if (scen == 2) begin                     // to ~40 us before the snapshot after the first one
            wait (t_snap.size() >= 1);
            if ($realtime < t_snap[0] + 1000000 - 40000) #(t_snap[0] + 1000000 - 40000 - $realtime);
        end else #300000;
        only_e0 = scen == 1;                     // scenario 1: engine 1's book stays empty up to the CLEAR
        if (quiet) begin
            // quiesced: traffic, stop, drain, CLEAR (scenario 2: ~2 us before the snapshot tick), drain, traffic
            burst(scen == 2 ? 60 : 20, 300);
            wait_idle;
            for (q = 0; q < 4; q = q + 1) wr(12'hE44 + 12'h10 * q, 32'd0);
            if (scen == 2) while (dut.u_regs.tick != 18'd156249 - 18'd312) @(posedge core_clk);   // 2 us before the tick
            wr(12'hE10, 32'h434C5221);
            only_e0 = 0;
            for (q = 0; q < 4; q = q + 1) wr(12'hE44 + 12'h10 * q, 32'd0);
            wait (n_ep_oe == 1 && n_ep_md == 1 && n_clrdone == 1);
            wait_idle;
            // resume on the snapshot tick, not on the drain time (which depends on the ex_tx variant): the traffic
            // after the CLEAR then lines up with the snapshots the same way in every build
            while (dut.u_regs.tick != 18'd2000) @(posedge core_clk);
            burst(scen == 2 ? 60 : 20, 300);
        end else
        fork
            burst(scen == 2 ? 120 : 40, 300);    // live traffic (IOCs too) around the CLEAR (and the snapshot)
            begin
                #4000;
                for (q = 0; q < 4; q = q + 1) wr(12'hE44 + 12'h10 * q, 32'd0);      // log records just before the CLEAR
                if (scen == 2) #(t_snap[0] + 1000000 - 2000 - $realtime);          // ~2 us before the snapshot tick
                wr(12'hE10, 32'h434C5221);
                only_e0 = 0;
                for (q = 0; q < 4; q = q + 1) wr(12'hE44 + 12'h10 * q, 32'd0);      // and just after
            end
        join
        #200000;
        burst(120, 2000);
        if ($realtime < 3400000) #(3400000 - $realtime);   // past the 3rd snapshot (~3 ms)
        $display("%s scenario %0d: CLEAR-done records %0d, OE epoch beats %0d, MD epoch beats %0d (want 1 / 1 / 1); %0d datagrams in, last token %0d; snapshots at %0s",
                 quiet ? "quiesced" : "live", scen, n_clrdone, n_ep_oe, n_ep_md, ndg, tok - 1, $sformatf("%p", t_snap));
        if (late) begin $display("FAIL clr: %0d 'C' 'K' / 'X' copies after the CLEAR-done record", late); err = err + 1; end
        // both NENG: the record's aux = the CLEAR's 'X' count = its 'C' 'K' count (the scenario has no user cancels)
        if (n_clrdone == 1 && (clr_aux != n_x || n_ck != n_x)) begin
            $display("FAIL clr: CLEAR-done aux %0d, %0d 'X', %0d 'C' 'K' in total", clr_aux, n_x, n_ck); err = err + 1; end
        if (n_clrdone != 1 || n_ep_oe != 1 || n_ep_md != 1) begin $display("FAIL clr: CLEAR-done / epoch beat count"); err = err + 1; end
        $fclose(fd);
        if (err == 0) $display("PASS clr (dump written; compare with clr_compare.py)"); else $display("FAIL clr (TEST FAILED)");
        $finish;
    end
endmodule
