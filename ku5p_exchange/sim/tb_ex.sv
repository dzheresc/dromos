// ku5p_exchange system testbench: ex_core with the real HLS match_engine RTL, the real MMCM, and
// a real MAC (link_port, as in qsfp10g) per lane. Each lane's XGMII goes to a peer MAC
// (verilog-ethernet axis_xgmii_tx_64 / axis_xgmii_rx_64) driven by the TB, so the frames are
// real Ethernet frames with FCS. The PCIe register bus is driven in the user clock.
// Checks (directed, against protocol.md and the engine README):
//   1. a client order (lane 2): OE 'A' frame byte for byte (Eth/IP/UDP, IP checksum, header
//      magic/count/version/seq/epoch, message fields), MD 'A' + 'Q' on both destinations (lanes
//      1 and 2), seq 1, same dgram on both copies
//   2. a crossing IOC from the bot (lane 1): 'A' to the bot, 'E' to the client (liquidity A,
//      leaves 6), 'E' to the bot (R), per-session seqs, MD 'E' + 'Q'
//   3. counters over BAR0 (CNT_OE_IN, ACCEPTED, FILLS, RESTING, SESSIONS, MD_SEQ, MAGIC, EPOCH)
//   4. CLEAR: 'C' 'K' to the client, MD 'X' + 'Q', EPOCH 2, SESSIONS 0, then a new order gets
//      seq 1 in epoch 2 and MD seq restarts at 1
//   5. a bad-version datagram: dropped, LANE_DROP[2] = 1
//   6. snapshots: SNAPSHOT datagrams with count 4 and seq = next MD seq
//   7. the log over BAR0: contiguous log seq from 1, the input header (0x05 code 1) before its
//      first 0x01, every 0x02/0x03 after the 0x01 of the input that caused it, 0x0100 records
//      for the register writes, the 0x30 drop record
//   8. core clock stopped: counter reads return 0xDEADBEEF, LOG_COUNT still answers
`timescale 1ns/1ps
module tb_ex;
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

    // ---------------- frames out of our TX, per lane ----------------
    reg [7:0]  fr [0:3][0:63][0:1599];          // up to 64 frames per lane
    integer    flen [0:3][0:63];
    integer    nfr [0:3];  integer pos [0:3];
    integer q;
    initial for (q = 0; q < 4; q = q + 1) begin nfr[q] = 0; pos[q] = 0; end
    generate for (g = 0; g < 4; g = g + 1) begin : cap
        always @(posedge lclk[g]) if (pr_v[g]) begin : c
            integer j;
            for (j = 0; j < 8; j = j + 1) if (pr_k[g][j] && nfr[g] < 64) begin
                fr[g][nfr[g]][pos[g]] = pr_d[g][8*j +: 8];  pos[g] = pos[g] + 1;
            end
            if (pr_l[g]) begin
                if (pr_u[g]) $display("FAIL lane %0d: bad frame from our MAC", g);
                if (nfr[g] < 64) begin flen[g][nfr[g]] = pos[g]; nfr[g] = nfr[g] + 1; end
                pos[g] = 0;
            end
        end
    end endgenerate

    // ---------------- frame builder (peer TX) ----------------
    reg [7:0] fb [0:1599];  integer fl;
    function [255:0] msg_o(input [7:0] side, input [7:0] tif, input [15:0] sym, input [15:0] user,
                           input [31:0] tok, input [31:0] px, input [31:0] qty);
        msg_o = {96'd0, qty, px, tok, user, sym, 8'd0, tif, side, 8'h4F};
    endfunction
    task build(input [47:0] dmac, input [47:0] smac, input [31:0] dip, input [31:0] sip, input [15:0] sp,
               input [7:0] ver, input integer n, input [255:0] m0, input [255:0] m1);
        integer i;  reg [15:0] ul;  reg [255:0] m;
        begin
            for (i = 0; i < 1600; i = i + 1) fb[i] = 0;
            for (i = 0; i < 6; i = i + 1) begin fb[i] = dmac[47-8*i -: 8]; fb[6+i] = smac[47-8*i -: 8]; end
            fb[12] = 8'h08; fb[13] = 8'h00; ul = 16'd24 + 16'd32 * n;
            fb[14] = 8'h45; {fb[16], fb[17]} = 16'd20 + ul; fb[22] = 64; fb[23] = 17;
            {fb[26], fb[27], fb[28], fb[29]} = sip; {fb[30], fb[31], fb[32], fb[33]} = dip;
            {fb[34], fb[35]} = sp; {fb[36], fb[37]} = 16'd9000; {fb[38], fb[39]} = ul;
            fb[42] = 8'h4F; fb[43] = 8'h45; fb[44] = n; fb[45] = ver;
            for (i = 0; i < 32; i = i + 1) begin fb[58 + i] = m0[8*i +: 8]; if (n > 1) fb[90 + i] = m1[8*i +: 8]; end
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

    // ---------------- frame checks ----------------
    integer err = 0;
    task chk(input [8*48-1:0] what, input [63:0] got, input [63:0] want);
        if (got !== want) begin $display("FAIL %0s: got %0h want %0h", what, got, want); err = err + 1; end
    endtask
    function [31:0] le32(input integer l, input integer f, input integer o);
        le32 = {fr[l][f][o+3], fr[l][f][o+2], fr[l][f][o+1], fr[l][f][o]};
    endfunction
    function [15:0] be16(input integer l, input integer f, input integer o); be16 = {fr[l][f][o], fr[l][f][o+1]}; endfunction
    function [31:0] be32(input integer l, input integer f, input integer o); be32 = {be16(l,f,o), be16(l,f,o+2)}; endfunction
    function [47:0] mac(input integer l, input integer f, input integer o);
        integer i; begin mac = 0; for (i = 0; i < 6; i = i + 1) mac = {mac[39:0], fr[l][f][o+i]}; end
    endfunction
    function ipsum_ok(input integer l, input integer f);
        integer i; reg [19:0] a; begin
            a = 0; for (i = 14; i < 34; i = i + 2) a = a + be16(l, f, i);
            a = a[15:0] + a[19:16]; a = a[15:0] + a[19:16]; ipsum_ok = (a[15:0] == 16'hFFFF);
        end
    endfunction
    // the next non-snapshot UDP frame from `sport` on lane l, starting at frame index *idx
    function integer next_frame(input integer l, input integer from, input [15:0] sport);
        integer f; begin
            next_frame = -1;
            for (f = 63; f >= from; f = f - 1)
                if (f < nfr[l] && be16(l, f, 12) == 16'h0800 && be16(l, f, 34) == sport &&
                    !(sport == 16'd9100 && fr[l][f][51][0])) next_frame = f;
        end
    endfunction
    // check the common part of a datagram: addresses, checksum, header
    task chk_dgram(input integer l, input integer f, input [47:0] dmac, input [31:0] dip, input [15:0] dport,
                   input [15:0] sport, input [15:0] magic, input integer n, input [31:0] seq, input [7:0] ep);
        begin
            chk("dst mac", mac(l, f, 0), dmac);
            chk("src mac", mac(l, f, 6), addr_cfg[80*l + 32 +: 48]);
            chk("ip ver/ihl", fr[l][f][14], 8'h45);
            chk("ip total len", be16(l, f, 16), 16'd44 + 32 * n);
            chk("ip df", be16(l, f, 20), 16'h4000);
            chk("ip proto", fr[l][f][23], 17);
            chk("ip checksum ok", ipsum_ok(l, f), 1);
            chk("src ip", be32(l, f, 26), addr_cfg[80*l +: 32]);
            chk("dst ip", be32(l, f, 30), dip);
            chk("udp sport", be16(l, f, 34), sport);
            chk("udp dport", be16(l, f, 36), dport);
            chk("udp len", be16(l, f, 38), 16'd24 + 32 * n);
            chk("udp csum 0", be16(l, f, 40), 0);
            chk("magic", {fr[l][f][43], fr[l][f][42]}, magic);
            chk("count", fr[l][f][44], n);
            chk("version", fr[l][f][45], 2);
            chk("seq", le32(l, f, 46), seq);
            chk("epoch", fr[l][f][50], ep);
        end
    endtask
    function [7:0] mb(input integer l, input integer f, input integer m, input integer o); mb = fr[l][f][58 + 32*m + o]; endfunction
    function [31:0] m32(input integer l, input integer f, input integer m, input integer o); m32 = le32(l, f, 58 + 32*m + o); endfunction

    localparam [47:0] CMAC = 48'h248A076E19B0, BMAC = 48'h024B3700006E;
    localparam [31:0] CIP  = 32'h0A1E0002,     BIP  = 32'h0A140001;
    integer f, f1, f2, n1, n2, i;
    realtime t_tx0, t_rx0;  reg arm = 0;
    // XGMII start of the TB's first frame on lane 2 (peer TX) and of the first frame back (peer RX)
    always @(posedge lclk[2]) begin
        if (arm && t_tx0 == 0 && (ln[2].rxc[0] && ln[2].rxd[7:0] == 8'hFB || ln[2].rxc[4] && ln[2].rxd[39:32] == 8'hFB)) t_tx0 = $realtime;
        if (arm && t_tx0 != 0 && t_rx0 == 0 && (ln[2].txc[0] && ln[2].txd[7:0] == 8'hFB || ln[2].txc[4] && ln[2].txd[39:32] == 8'hFB)) t_rx0 = $realtime;
    end
    reg [31:0] v;
    // per-stage times of the first lane-2 order after arm (latency table, README)
    realtime p_mac = 0, p_rxin = 0, p_cm = 0, p_msg = 0, p_ein = 0, p_eout = 0, p_tx = 0;
    always @(posedge lclk[2]) if (arm && p_mac == 0 && ln[2].port.u_mac.rx_fifo_axis_tvalid) p_mac = $realtime;
    always @(posedge core_clk) if (arm) begin
        if (p_rxin == 0 && dut.rv[1]) p_rxin = $realtime;
        if (p_cm == 0 && dut.fe[1].u.ev_dgram) p_cm = $realtime;   // the commit (ev_dgram: both commit paths)
        if (p_msg == 0 && (dut.u_merge.fwe | dut.u_merge.byp)) p_msg = $realtime;   // FIFO write, or the bypass into the output register (0x0010000D)
        if (p_ein == 0 && dut.ei_v && dut.ei_r) p_ein = $realtime;
        if (p_eout == 0 && dut.eo_v && dut.eo_r) p_eout = $realtime;
        if (p_tx == 0 && |dut.txv) p_tx = $realtime;
    end

    // ---------------- log drain and checks ----------------
    reg [511:0] lg [0:1023];  integer nlg = 0;
    task drain_log;
        integer c, k;  reg [511:0] r;  reg [31:0] w;
        begin
            rdr(12'hE00, v);  c = v;
            for (k = 0; k < c && nlg < 1024; k = k + 1) begin
                for (i = 0; i < 16; i = i + 1) begin rdr(12'hE04, w); r[32*i +: 32] = w; end
                lg[nlg] = r;  nlg = nlg + 1;
            end
        end
    endtask

    initial begin
        for (q = 0; q < 4; q = q + 1) begin pt_d[q] = 0; pt_k[q] = 0; end
        #100; lrst = 0; #100; urst = 0;
        wait (dut.locked); repeat (200) @(posedge core_clk);
        repeat (50) @(posedge uclk);

        // ===== 1. client order on lane 2 =====
        t_tx0 = 0; t_rx0 = 0; arm = 1;
        build(ADDR2[79:32], CMAC, ADDR2[31:0], CIP, 16'd9001, 2, 1, msg_o("B", 0, 0, 16'd1, 32'd1, 32'd10100, 32'd10), 0);
        send(2);
        #3000;
        f = next_frame(2, 0, 16'd9000);
        $display("latency: XGMII /S/ of the order in -> XGMII /S/ of the first frame out on lane 2: %0.1f ns", t_rx0 - t_tx0);
        $display("stages (ns from XGMII /S/ in): MAC RX first beat %0.1f, ex_rx first beat %0.1f, ex_rx commit %0.1f, merge FIFO write or bypass %0.1f, engine in %0.1f, engine OE out %0.1f, TX FIFO first beat %0.1f, XGMII /S/ out %0.1f",
                 p_mac - t_tx0, p_rxin - t_tx0, p_cm - t_tx0, p_msg - t_tx0, p_ein - t_tx0, p_eout - t_tx0, p_tx - t_tx0, t_rx0 - t_tx0);
        if (f < 0) begin $display("FAIL 1: no OE frame"); err = err + 1; end
        else begin
            chk_dgram(2, f, CMAC, CIP, 16'd9001, 16'd9000, 16'h454F, 1, 1, 1);
            chk("1 A type", mb(2, f, 0, 0), "A");  chk("1 A side", mb(2, f, 0, 1), "B");
            chk("1 A sym/user", m32(2, f, 0, 4), {16'd1, 16'd0});
            chk("1 A token", m32(2, f, 0, 8), 1);  chk("1 A price", m32(2, f, 0, 12), 10100);
            chk("1 A qty", m32(2, f, 0, 16), 10);  chk("1 A ref", m32(2, f, 0, 20), 32'h4000);
        end
        f1 = next_frame(1, 0, 16'd9100);  f2 = next_frame(2, 0, 16'd9100);
        if (f1 < 0 || f2 < 0) begin $display("FAIL 1: MD missing (%0d %0d)", f1, f2); err = err + 1; end
        else begin
            chk_dgram(1, f1, BMAC, BIP, 16'd9100, 16'd9100, 16'h444D, 2, 1, 1);
            chk_dgram(2, f2, CMAC, CIP, 16'd9100, 16'd9100, 16'h444D, 2, 1, 1);
            chk("1 MD A", mb(1, f1, 0, 0), "A");  chk("1 MD A ref", m32(1, f1, 0, 8), 32'h4000);
            chk("1 MD Q", mb(1, f1, 1, 0), "Q");  chk("1 MD Q flags", mb(1, f1, 1, 1), 1);
            chk("1 MD Q bid", m32(1, f1, 1, 8), 10100);  chk("1 MD Q bid qty", m32(1, f1, 1, 12), 10);
            for (i = 58; i < 122; i = i + 1) if (fr[1][f1][i] !== fr[2][f2][i]) begin
                $display("FAIL 1: MD copies differ at byte %0d", i); err = err + 1; i = 999; end
        end

        // ===== 2. crossing IOC from the bot on lane 1 =====
        n1 = nfr[1];  n2 = nfr[2];
        build(ADDR1[79:32], BMAC, ADDR1[31:0], BIP, 16'd9200, 2, 1, msg_o("S", 1, 0, 16'd100, 32'd7, 32'd10100, 32'd4), 0);
        send(1);
        #3000;
        f = next_frame(1, n1, 16'd9000);
        if (f < 0) begin $display("FAIL 2: no bot A"); err = err + 1; end
        else begin
            chk_dgram(1, f, BMAC, BIP, 16'd9200, 16'd9000, 16'h454F, 1, 1, 1);
            chk("2 bot A", mb(1, f, 0, 0), "A");  chk("2 bot A ref", m32(1, f, 0, 20), REF2);  // 2nd slot of symbol 0's engine: local 1 -> global 1 x NENG
            f = next_frame(1, f + 1, 16'd9000);
            if (f < 0) begin $display("FAIL 2: no bot E"); err = err + 1; end
            else begin
                chk_dgram(1, f, BMAC, BIP, 16'd9200, 16'd9000, 16'h454F, 1, 2, 1);
                chk("2 bot E", mb(1, f, 0, 0), "E");  chk("2 bot E liq", mb(1, f, 0, 2), "R");
                chk("2 bot E qty", m32(1, f, 0, 16), 4);  chk("2 bot E leaves", m32(1, f, 0, 28), 0);
                chk("2 bot E match", m32(1, f, 0, 24), 1);
            end
        end
        f = next_frame(2, n2, 16'd9000);
        if (f < 0) begin $display("FAIL 2: no client E"); err = err + 1; end
        else begin
            chk_dgram(2, f, CMAC, CIP, 16'd9001, 16'd9000, 16'h454F, 1, 2, 1);
            chk("2 cl E", mb(2, f, 0, 0), "E");  chk("2 cl E liq", mb(2, f, 0, 2), "A");
            chk("2 cl E leaves", m32(2, f, 0, 28), 6);  chk("2 cl E token", m32(2, f, 0, 8), 1);
        end
        f1 = next_frame(1, n1, 16'd9100);
        if (f1 < 0) begin $display("FAIL 2: no MD"); err = err + 1; end
        else begin
            chk_dgram(1, f1, BMAC, BIP, 16'd9100, 16'd9100, 16'h444D, 2, 3, 1);
            chk("2 MD E", mb(1, f1, 0, 0), "E");  chk("2 MD E qty", m32(1, f1, 0, 16), 4);
            chk("2 MD Q bid qty", m32(1, f1, 1, 12), 6);
        end

        // ===== 3. counters =====
        repeat (10000) @(posedge uclk);      // shadows every 26 us
        rdr(12'hE28, v); chk("MAGIC", v, 32'h45584348);
        rdr(12'hF00, v); chk("CNT_OE_IN", v, 2);
        rdr(12'hF04, v); chk("CNT_ACCEPTED", v, 2);
        rdr(12'hF0C, v); chk("CNT_FILLS", v, 1);
        rdr(12'hF14, v); chk("RESTING", v, 1);
        rdr(12'hF24, v); chk("SESSIONS", v, 2);
        rdr(12'hF18, v); chk("MD_SEQ", v, 5);
        rdr(12'hE38, v); chk("EPOCH", v, 1);

        // ===== 4. CLEAR =====
        n2 = nfr[2];  n1 = nfr[1];
        wr(12'hE10, 32'h434C5221);
        #5000;
        f = next_frame(2, n2, 16'd9000);
        if (f < 0) begin $display("FAIL 4: no C K"); err = err + 1; end
        else begin
            chk_dgram(2, f, CMAC, CIP, 16'd9001, 16'd9000, 16'h454F, 1, 3, 1);
            chk("4 C", mb(2, f, 0, 0), "C");  chk("4 C reason", mb(2, f, 0, 1), "K");
            chk("4 C qty", m32(2, f, 0, 16), 6);  chk("4 C ref", m32(2, f, 0, 20), 32'h4000);
        end
        f1 = next_frame(1, n1, 16'd9100);
        if (f1 < 0) begin $display("FAIL 4: no MD"); err = err + 1; end
        else begin
            chk_dgram(1, f1, BMAC, BIP, 16'd9100, 16'd9100, 16'h444D, 2, 5, 1);
            chk("4 MD X", mb(1, f1, 0, 0), "X");  chk("4 MD Q", mb(1, f1, 1, 0), "Q");
            chk("4 MD Q flags", mb(1, f1, 1, 1), 0);
        end
        repeat (10000) @(posedge uclk);
        rdr(12'hE38, v); chk("EPOCH after CLEAR", v, 2);
        rdr(12'hF24, v); chk("SESSIONS after CLEAR", v, 0);
        rdr(12'hF14, v); chk("RESTING after CLEAR", v, 0);
        n2 = nfr[2];  n1 = nfr[1];
        build(ADDR2[79:32], CMAC, ADDR2[31:0], CIP, 16'd9001, 2, 1, msg_o("B", 0, 1, 16'd1, 32'd2, 32'd10050, 32'd3), 0);
        send(2);
        #3000;
        f = next_frame(2, n2, 16'd9000);
        if (f < 0) begin $display("FAIL 4: no A after CLEAR"); err = err + 1; end
        else chk_dgram(2, f, CMAC, CIP, 16'd9001, 16'd9000, 16'h454F, 1, 1, 2);
        f1 = next_frame(1, n1, 16'd9100);
        if (f1 < 0) begin $display("FAIL 4: no MD after CLEAR"); err = err + 1; end
        else chk_dgram(1, f1, BMAC, BIP, 16'd9100, 16'd9100, 16'h444D, 2, 1, 2);

        // ===== 5. bad version =====
        build(ADDR2[79:32], CMAC, ADDR2[31:0], CIP, 16'd9001, 1, 1, msg_o("B", 0, 0, 16'd1, 32'd3, 32'd10100, 32'd1), 0);
        send(2);
        #2000; repeat (10000) @(posedge uclk);
        rdr(12'hF68, v); chk("LANE_DROP[2]", v, 1);

        // ===== 6. snapshots (SNAP_MS = 1 by default) =====
        if ($time < 1_300_000) #(1_300_000 - $time);
        begin : snaps
            integer s, k;  s = 0;
            for (k = 0; k < nfr[1]; k = k + 1)
                if (be16(1, k, 34) == 16'd9100 && fr[1][k][51][0]) begin
                    s = s + 1;
                    chk("snap count", fr[1][k][44], 4);
                    chk("snap Q", mb(1, k, 0, 0), "Q");
                end
            if (s == 0) begin $display("FAIL 6: no snapshot datagram"); err = err + 1; end
            else $display("ok   %0d snapshot datagrams on lane 1", s);
        end

        // ===== 7. log =====
        drain_log;
        $display("log: %0d records", nlg);
        begin : logchk
            integer k, j, first01, first02, nw, n30, nh1;
            first01 = -1; first02 = -1; nw = 0; n30 = 0; nh1 = 0;
            for (k = 0; k < nlg; k = k + 1) begin
                if (lg[k][159:128] !== k + 1) begin $display("FAIL log seq at %0d: %0d", k, lg[k][159:128]); err = err + 1; k = nlg; end
            end
            for (k = 0; k < nlg; k = k + 1) begin
                if (lg[k][71:64] !== 8'd1) begin $display("FAIL log component %0d", k); err = err + 1; end
                if (lg[k][79:72] == 8'h01 && first01 < 0) first01 = k;
                if (lg[k][79:72] == 8'h02 && first02 < 0) first02 = k;
                if (lg[k][79:72] == 8'h20 && lg[k][111:96] == 16'h0100) nw = nw + 1;
                if (lg[k][79:72] == 8'h30 && lg[k][111:96] == 16'h0111) n30 = n30 + 1;
                if (lg[k][79:72] == 8'h05 && lg[k][111:96] == 16'd1) begin
                    nh1 = nh1 + 1;
                    // its first message copy follows, same dgram id, before any record of a later input
                    for (j = k + 1; j < nlg; j = j + 1) if (lg[j][79:72] == 8'h01) begin
                        if (lg[j][127:112] !== lg[k][127:112]) begin
                            $display("FAIL log: header %0d (dgram %0d) not followed by its 0x01", k, lg[k][127:112]); err = err + 1; end
                        j = nlg;
                    end
                end
            end
            if (first01 < 0 || first02 < 0 || first02 < first01) begin
                $display("FAIL log order: first 0x01 at %0d, first 0x02 at %0d", first01, first02); err = err + 1; end
            chk("log 0x0100 records (CLEAR write)", nw, 1);
            chk("log bad-version record", n30, 1);
            chk("log input headers", nh1, 3);
            // latency: aux of the OE output header records (MAC RX first beat -> TX FIFO first beat)
            for (k = 0; k < nlg; k = k + 1)
                if (lg[k][79:72] == 8'h05 && lg[k][111:96] == 16'd2 && lg[k][207:192] != 16'd9100)
                    $display("latency: OE datagram %0d to port %0d: %0d core cycles (%0d ns)", lg[k][127:112],
                             lg[k][207:192], lg[k][255:224], lg[k][255:224] * 32 / 5);
        end

        // ===== 8. core clock stopped =====
        // (the unisim MMCM keeps running without CLKIN, so stop the core clock itself)
        fr_en = 0;  force dut.clk = 1'b0;
        repeat (300000) @(posedge uclk);
        rdr(12'hF00, v); chk("dead core: CNT_OE_IN", v, 32'hDEADBEEF);
        rdr(12'hE00, v); $display("ok   LOG_COUNT with the core stopped: %0d", v);

        if (err == 0) $display("PASS ex: lanes 1/2 OE + MD, CLEAR, drop, snapshots, log (%0d records), dead-core read", nlg);
        else $display("FAIL ex: %0d errors", err);
        $finish;
    end
    initial begin #8_000_000; $display("FAIL timeout"); $finish; end
endmodule
