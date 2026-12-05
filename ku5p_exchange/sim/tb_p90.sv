`timescale 1ns/1ps
module tb_p90;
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
            .a_tdata(ad[64*g +: 64]), .a_tkeep(ak[8*g +: 8]), .a_tvalid(av[g]), .a_tready(ar[g]), .a_tlast(al[g]),
`ifdef CT
            .a_tuser(au[g]),
`endif
            .r_tdata(rd[64*g +: 64]), .r_tkeep(rk[8*g +: 8]), .r_beat(rb[g]), .r_tlast(rl[g]), .r_tuser(ru[g]),
`ifdef CT
            .r_tfirst(rf[g]), .tx_ufl(uf[g]),
`endif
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
        .lane_txclk(lclk), .lane_txrst({4{lrst}}),
`ifdef CT
        .lane_rxclk(lclk), .lane_rxrst({4{lrst}}), .r_tfirst(rf), .lane_txufl(uf), .a_tuser(au),
`endif
        .a_tdata(ad), .a_tkeep(ak), .a_tvalid(av), .a_tready(ar), .a_tlast(al),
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


    // ---------------- the trader-order latency sweep ----------------
    // Event e: the client (lane 2) rests a buy (count 1) -> OE 'A' to the client, MD 'A' + 'Q' (count 2)
    // to every MD destination. The trader (lane 1, the bot) answers the MD frame on lane 1: R ns after
    // that frame's XGMII /S/ (our TX), it sends a crossing IOC sell -> 'A' / 'E' to the trader, 'E' to
    // the client, MD 'E' + 'Q'. R sweeps 0..RMAX in steps; one event at a time (quiet in between).
    // Measured per event: aux of the trader's 'A' (the 0x05 code 2 output-header record to port 9200:
    // MAC RX first beat of the IOC -> TX FIFO first beat, core cycles) and XGMII order /S/ in -> first
    // response /S/ out on lane 1.
    localparam [47:0] CMAC = 48'h248A076E19B0, BMAC = 48'h024B3700006E;
    localparam [31:0] CIP  = 32'h0A1E0002,     BIP  = 32'h0A140001;
    reg [31:0] v;
    reg  armed = 0;  realtime t_md1 = 0, t_ord = 0, t_resp = 0;  integer aux_a = -1, aux_e = -1;
    integer ta [0:15];  integer nta = 0;    // every trader (port 9200) output header's aux, in order
    // and the identity of each: the type and token of its datagram's first message (from the tap's 0x02 copies),
    // so the checks index by message, not by position (the per-symbol engines reorder A2 / E1)
    reg [7:0] tt [0:15];  reg [31:0] tk [0:15];  reg [15:0] tdg [0:15];   // per trader output datagram: first copy, id
    reg [7:0] cp_type [0:65535];  reg [31:0] cp_tok [0:65535];
    // every message copy of an output datagram (type, token): a datagram can carry several trader outputs (the tap packs
    // back-to-back words of one session; with the 2-beat ex_tx, ku5p-symtx, fewer stalls separate them), so an output is
    // found in any message of a datagram, not only in its first one
    bit [39:0] cp_all [int][$];
    function integer find(input [7:0] t, input [31:0] k);
        integer i;
        begin
            find = -1;
            for (i = nta - 1; i >= 0; i = i - 1)
                if (cp_all.exists(tdg[i])) begin
                    foreach (cp_all[tdg[i]][j]) if (cp_all[tdg[i]][j] == {t, k}) find = i;
                end else if (tt[i] == t && tk[i] == k) find = i;
        end
    endfunction
    reg  ord_sent = 0;
    // lane 1, our TX: first /S/ after armed = the MD copy; after the order, the first /S/ = the response
    wire s1_tx = (ln[1].txc[0] && ln[1].txd[7:0] == 8'hFB) || (ln[1].txc[4] && ln[1].txd[39:32] == 8'hFB);
    wire s1_rx = (ln[1].rxc[0] && ln[1].rxd[7:0] == 8'hFB) || (ln[1].rxc[4] && ln[1].rxd[39:32] == 8'hFB);
    always @(posedge lclk[1]) if (armed) begin
        if (!ord_sent && t_md1 == 0 && s1_tx) t_md1 = $realtime;
        if (ord_sent && t_ord == 0 && s1_rx) t_ord = $realtime;
        if (ord_sent && t_ord != 0 && t_resp == 0 && s1_tx) t_resp = $realtime;
    end
    // output-header records from ex_tx: kind 0x05 code 2, peer port 9200 (the trader); first 'A' then 'E'
    always @(posedge core_clk) if (armed && dut.u_tx.lg_push && dut.u_tx.lg_rec[79:72] == 8'h05 &&
                                    dut.u_tx.lg_rec[111:96] == 16'd2 && dut.u_tx.lg_rec[207:192] == 16'd9200) begin
        if (aux_a < 0) aux_a = dut.u_tx.lg_rec[255:224]; else if (aux_e < 0) aux_e = dut.u_tx.lg_rec[255:224];
        if (nta < 16) begin
            ta[nta] = dut.u_tx.lg_rec[255:224];
            tt[nta] = cp_type[dut.u_tx.lg_rec[127:112]];  tk[nta] = cp_tok[dut.u_tx.lg_rec[127:112]];  tdg[nta] = dut.u_tx.lg_rec[127:112];
            nta = nta + 1;
        end
    end
    // timeline (+TRACE): engine OE / MD words, ex_tx frame starts, relative to the first trader order's
    // MAC RX first beat, in core cycles
    reg trace = 0;  realtime t0 = 0;
    always @(posedge lclk[1]) if (trace && ord_sent && t0 == 0 && ln[1].port.u_mac.rx_fifo_axis_tvalid) t0 = $realtime;
    always @(posedge core_clk) if (trace && t0 != 0) begin
        if (dut.eo_v && dut.eo_r) $display("  %4.0f  engine OE '%s' sess %0d", ($realtime - t0) / 6.4, dut.eo_d[7:0], dut.eo_d[259:256]);
        if (dut.em_v && dut.em_r) $display("  %4.0f  engine MD '%s'", ($realtime - t0) / 6.4, dut.em_d[7:0]);
        if (dut.u_tx.st == 2'd1 && dut.u_tx.f_b == 8'd0 && !dut.u_tx.busy_out) $display("  %4.0f  ex_tx frame %s lane %0d", ($realtime - t0) / 6.4, dut.u_tx.f_md ? "MD" : "OE", dut.u_tx.f_lane);
    end
    // ---------------- per-symbol engines (doc/symeng.md, review-am B1) ----------------
    // In the double sweep the trader session's OE words at the tap, in order (the session of the first 'A' after the
    // trader's order is sent; the client's resting orders come before). With
    // EX_NENG = 2 its second word must be A2 (engine 1), ahead of order 1's 'E' (engine 0): the overtake.
`ifndef EX_NENG
`define EX_NENG 2
`endif
    reg dbl = 0;  integer tsess = -1, ntw = 0;  reg [7:0] tw [0:7];
    // A2 overtake, measured: first cycle A2 (type 'A', token tok1 + 1) is offered by an engine at the arbiter input,
    // and the cycle order 1's 'E' to the trader (token tok1) passes the tap. E1 may go out before A2 only if it passed
    // the tap before A2 existed (ku5p-symtx: with the 2-beat ex_tx, order 1's E1 can leave before A2 is computed)
    longint cyc = 0, t_a2v = -1, t_e1t = -1;  reg [31:0] tok1_w = 0;
    always @(posedge core_clk) begin
        cyc = cyc + 1;
`ifdef EX_MULTI
        for (int e = 0; e < 2; e++)
            if (t_a2v < 0 && dut.sym.u_earb.o_v[e] && dut.sym.u_earb.o_d[280*e +: 8] == "A" && dut.sym.u_earb.o_d[280*e + 64 +: 32] == tok1_w + 1)
                t_a2v = cyc;
`endif
        if (t_e1t < 0 && dut.eo_v && dut.eo_r && dut.eo_d[7:0] == "E" && dut.eo_d[95:64] == tok1_w && dut.eo_d[259:256] == tsess) t_e1t = cyc;
    end
    always @(posedge core_clk) if (armed && dbl && dut.eo_v && dut.eo_r && !dut.eo_d[261]) begin
        if (tsess < 0 && ord_sent && dut.eo_d[7:0] == "A") tsess = dut.eo_d[259:256];   // the trader's first 'A'
        if (dut.eo_d[259:256] == tsess && ntw < 8) begin tw[ntw] = dut.eo_d[7:0]; ntw = ntw + 1; end
    end

`ifdef EX_MULTI
    // sticky hold (review-am): cycles an engine's valid, untagged OE head waits while the other engine's words go
    // through the arbiter (hold_max: transfer cycles; hold_cyc_max: all cycles incl. tap back-pressure)
    integer hold [0:1] = '{0, 0}, holdc [0:1] = '{0, 0}, hold_max = 0, hold_cyc_max = 0;
    always @(posedge core_clk) for (int e = 0; e < 2; e++) begin
        if (dut.sym.u_earb.o_v[e] && !dut.sym.u_earb.otag[e] && !(dut.sym.u_earb.o_r[e])) begin
            holdc[e] = holdc[e] + 1;
            if (dut.eo_v && dut.eo_r) hold[e] = hold[e] + 1;
            if (hold[e] > hold_max) hold_max = hold[e];
            if (holdc[e] > hold_cyc_max) hold_cyc_max = holdc[e];
        end else begin hold[e] = 0; holdc[e] = 0; end
    end
`endif
    // ---------------- output datagram ids (review of 2636a16) ----------------
    // Every OE output header record (ex_tx 0x05 code 2, port != 9100) has a dgram id that no earlier
    // header used, and that the tap's 0x02 message copies carried first.
    reg [65535:0] hdr_seen = 0, copy_seen = 0;
    integer id_err = 0, nhdr = 0;
    always @(posedge core_clk) begin : ids
        reg [15:0] id;
        if (dut.u_tap.rec_valid && dut.u_tap.rec_data[79:72] == 8'h02) begin
            if (!copy_seen[dut.u_tap.rec_data[127:112]]) begin
                cp_type[dut.u_tap.rec_data[127:112]] = dut.u_tap.rec_data[263:256];
                cp_tok[dut.u_tap.rec_data[127:112]] = dut.u_tap.rec_data[351:320];
            end
            copy_seen[dut.u_tap.rec_data[127:112]] = 1'b1;
            cp_all[dut.u_tap.rec_data[127:112]].push_back({dut.u_tap.rec_data[263:256], dut.u_tap.rec_data[351:320]});
        end
        if (dut.u_tx.lg_push && dut.u_tx.lg_rec[79:72] == 8'h05 && dut.u_tx.lg_rec[111:96] == 16'd2 &&
            dut.u_tx.lg_rec[207:192] != 16'd9100) begin
            id = dut.u_tx.lg_rec[127:112];  nhdr = nhdr + 1;
            if (hdr_seen[id]) begin id_err = id_err + 1; if (id_err < 5) $display("FAIL OE output dgram id %0d reused", id); end
            if (!copy_seen[id]) begin id_err = id_err + 1; if (id_err < 5) $display("FAIL OE output dgram id %0d has no message copy", id); end
            hdr_seen[id] = 1'b1;
        end
    end

    // ---------------- sweeps and checks ----------------
    // Default: the single sweep, the double sweep, then a 2-fill sweep (ids only), R = 256..1024 ns in 256 ns steps (the trader
    // reacting at least 256 ns after the MD /S/; on HW it is >= ~500 ns with t2t, GT and cable), and the
    // limits: single 'A' <= 55 cycles, the double's second 'A' <= 90 (c29443f 73 / 142, 7d1747f 55 / 124).
    // +ONE / +TWO run one sweep only, +RMIN= / +RSTEP= / +RMAX= change the sweep, +TRACE prints a timeline.
    integer e, r, rmin, rstep, rmax, tok, two, ph, err = 0, worst1 = 0, worst2 = 0;
    // two = 0: single IOC; 1: two IOCs back to back; 2: one IOC that fills two resting client orders;
    // 3: the trader crosses its own resting order (all OE words of the IOC go to one session, with
    // gaps between them: the datagram-id check; no MD wait, the trader rests first);
    // 4 (sweep6): as 1, but order 1 (sym 0) sweeps 6 resting client orders, so engine 0 streams a 13-word OE run
    //   (A1, then 'E' client + 'E' trader per fill) under ex_tx back-pressure while A2 (sym 1) is ready: the
    //   sticky-hold bound of review-am (doc/symeng.md)
    integer tok1, worst4 = 0;
    task sweep(input integer two);
        if (two == 3) for (r = 0; r < 4; r = r + 1) begin
            nta = 0;  armed = 1;
            build(ADDR1[79:32], BMAC, ADDR1[31:0], BIP, 16'd9200, 2, 1, msg_o("B", 0, 2, 16'd100, tok, 32'd10100, 32'd4), 0);
            send(1);  tok = tok + 1;  #2000;
            build(ADDR1[79:32], BMAC, ADDR1[31:0], BIP, 16'd9200, 2, 1, msg_o("S", 1, 2, 16'd100, tok, 32'd10100, 32'd4), 0);
            send(1);  tok = tok + 1;  #3000;
            $display("self-cross %0d: %0d trader output datagrams", r, nta);
            armed = 0;  #500;
        end
        else for (r = rmin; r <= rmax; r = r + rstep) begin
            aux_a = -1;  aux_e = -1;  t_md1 = 0;  t_ord = 0;  t_resp = 0;  ord_sent = 0;  nta = 0;  armed = 1;
            dbl = two == 1 || two == 4;  tsess = -1;  ntw = 0;
            if (two == 4) begin
                build(ADDR2[79:32], CMAC, ADDR2[31:0], CIP, 16'd9001, 2, 2, msg_o("B", 0, 0, 16'd1, tok, 32'd10100, 32'd4),
                      msg_o("B", 0, 0, 16'd1, tok + 1, 32'd10099, 32'd4));
                send(2);  #300;
                build(ADDR2[79:32], CMAC, ADDR2[31:0], CIP, 16'd9001, 2, 2, msg_o("B", 0, 0, 16'd1, tok + 2, 32'd10098, 32'd4),
                      msg_o("B", 0, 0, 16'd1, tok + 3, 32'd10097, 32'd4));
                send(2);  #300;
                build(ADDR2[79:32], CMAC, ADDR2[31:0], CIP, 16'd9001, 2, 2, msg_o("B", 0, 0, 16'd1, tok + 4, 32'd10096, 32'd4),
                      msg_o("B", 0, 0, 16'd1, tok + 5, 32'd10095, 32'd4));
                send(2);  #300;
                build(ADDR2[79:32], CMAC, ADDR2[31:0], CIP, 16'd9001, 2, 1, msg_o("B", 0, 1, 16'd1, tok + 6, 32'd10100, 32'd4), 0);
                tok = tok + 5;   // (+2 below)
            end
            else if (two == 2) build(ADDR2[79:32], CMAC, ADDR2[31:0], CIP, 16'd9001, 2, 2, msg_o("B", 0, 0, 16'd1, tok, 32'd10100, 32'd4),
                           msg_o("B", 0, 0, 16'd1, tok + 1, 32'd10099, 32'd4));
            else if (two) build(ADDR2[79:32], CMAC, ADDR2[31:0], CIP, 16'd9001, 2, 2, msg_o("B", 0, 0, 16'd1, tok, 32'd10100, 32'd4),
                           msg_o("B", 0, 1, 16'd1, tok + 1, 32'd10100, 32'd4));
            else build(ADDR2[79:32], CMAC, ADDR2[31:0], CIP, 16'd9001, 2, 1, msg_o("B", 0, 0, 16'd1, tok, 32'd10100, 32'd4), 0);
            send(2);  tok = tok + 2;
            wait (t_md1 != 0);
            #(r);
            if (two == 4) #1000;                // (all four client datagrams rest first)
            ord_sent = 1;  tok1 = tok;  tok1_w = tok;  t_a2v = -1;  t_e1t = -1;
            build(ADDR1[79:32], BMAC, ADDR1[31:0], BIP, 16'd9200, 2, 1,
                  msg_o("S", 1, 0, 16'd100, tok, (two == 2) ? 32'd10099 : (two == 4) ? 32'd10095 : 32'd10100,
                        (two == 2) ? 32'd8 : (two == 4) ? 32'd24 : 32'd4), 0);
            send(1);  tok = tok + 1;
            if (two == 1 || two == 4) begin
                build(ADDR1[79:32], BMAC, ADDR1[31:0], BIP, 16'd9200, 2, 1, msg_o("S", 1, 1, 16'd100, tok, 32'd10100, 32'd4), 0);
                send(1);  tok = tok + 1;
            end
            #3000;
            if (two == 2) begin
                $display("2-fill R %4d: %0d trader outputs, first 'A' aux %0d", r, nta, ta[0]);
            end else if (two == 1 || two == 4) begin : dbl_rep
                // by message identity (type, token of each output datagram's first message), not by position
                integer a1, e1, a2, e2;
                a1 = find("A", tok1);  e1 = find("E", tok1);  a2 = find("A", tok1 + 1);  e2 = find("E", tok1 + 1);
                $display("%s R %4d: trader outputs aux (cyc) A1 %0d E1 %0d A2 %0d E2 %0d; send order A1 %0d E1 %0d A2 %0d E2 %0d (%0d outputs)",
                         two == 4 ? "sweep6" : "double", r, a1 >= 0 ? ta[a1] : -1, e1 >= 0 ? ta[e1] : -1, a2 >= 0 ? ta[a2] : -1,
                         e2 >= 0 ? ta[e2] : -1, a1, e1, a2, e2, nta);
                if (a1 < 0 || e1 < 0 || a2 < 0 || e2 < 0) begin
                    $display("FAIL %s R %0d: a trader output is missing", two == 4 ? "sweep6" : "double", r); err = err + 1;
                end else begin
                    if (two == 1 && nta != 4) begin $display("FAIL double R %0d: %0d trader outputs, want 4", r, nta); err = err + 1; end
                    // per-symbol engines: A2 goes out before order 1's 'E' (the overtake), and passes the tap first (B1)
                    if (`EX_NENG > 1 && a2 > e1 && !(t_e1t >= 0 && t_a2v >= 0 && t_e1t < t_a2v)) begin
                        $display("FAIL %s R %0d: A2 sent after E1 although A2 was offered at cycle %0d and E1 passed the tap at %0d (A2 must overtake)",
                                 two == 4 ? "sweep6" : "double", r, t_a2v, t_e1t); err = err + 1;
                    end
                    if (a2 > e1) $display("  %s R %0d: E1 passed the tap at cycle %0d, before A2 was offered (%0d): no overtake needed",
                                          two == 4 ? "sweep6" : "double", r, t_e1t, t_a2v);
                    if (`EX_NENG > 1 && two == 1 && (ntw < 2 || tw[1] != "A")) begin
                        $display("FAIL double R %0d: the trader's 2nd OE word at the tap is '%s', want A2 ahead of E1 (B1)", r, ntw > 1 ? tw[1] : 8'h3F);
                        err = err + 1;
                    end
                    if (two == 1 && ta[a2] > worst2) worst2 = ta[a2];
                    if (two == 4 && ta[a2] > worst4) worst4 = ta[a2];
                end
            end else begin
                $display("single R %4d: trader 'A' aux %0d, 'E' aux %0d cycles; order -> first response %0.1f ns", r, aux_a, aux_e, t_resp - t_ord);
                if (aux_a < 0) begin $display("FAIL single R %0d: no 'A'", r); err = err + 1; end
                else if (aux_a > worst1) worst1 = aux_a;
            end
            armed = 0;
            #500;
        end
    endtask
    initial begin
        for (q = 0; q < 4; q = q + 1) begin pt_d[q] = 0; pt_k[q] = 0; end
        if (!$value$plusargs("RMIN=%d", rmin)) rmin = 256;
        if (!$value$plusargs("RSTEP=%d", rstep)) rstep = 256;
        if (!$value$plusargs("RMAX=%d", rmax)) rmax = 1024;
        trace = $test$plusargs("TRACE");
        #100; lrst = 0; #100; urst = 0;
        wait (dut.locked); repeat (200) @(posedge core_clk);
        repeat (50) @(posedge uclk);
        wr(12'hE14, 32'd0);                   // snapshots off: only the events' own traffic
        repeat (200) @(posedge uclk);
        tok = 1;
        if (!$test$plusargs("TWO")) sweep(0);
        if (!$test$plusargs("ONE")) sweep(1);
        if (!$test$plusargs("ONE") && !$test$plusargs("TWO")) begin sweep(2); sweep(3); end
        if (!$test$plusargs("ONE")) sweep(4);
        if (!$test$plusargs("TWO") && worst1 > 55) begin $display("FAIL single 'A' aux %0d > 55", worst1); err = err + 1; end
        if (!$test$plusargs("ONE") && worst2 > (`EX_NENG > 1 ? 55 : 90)) begin
            $display("FAIL double second 'A' aux %0d > %0d", worst2, `EX_NENG > 1 ? 55 : 90); err = err + 1; end
        // per-symbol engines (doc/symeng.md S3): the single 'A' must not get slower than main (243.2 ns, aux 32)
        if (`EX_NENG > 1 && !$test$plusargs("TWO") && worst1 > 32) begin
            $display("FAIL single 'A' aux %0d > 32 (main)", worst1); err = err + 1; end
        if (`EX_NENG > 1 && !$test$plusargs("ONE") && worst4 > 55) begin
            $display("FAIL sweep6 A2 aux %0d > 55 (A2 held behind engine 0's sweep)", worst4); err = err + 1; end
`ifdef EX_MULTI
        $display("sticky hold: an engine's valid OE head waited at most %0d cycles while the other engine's words went (%0d cycles incl. back-pressure); bound 4",
                 hold_max, hold_cyc_max);
        if (hold_max > 4) begin $display("FAIL sticky hold %0d > 4 (review-am)", hold_max); err = err + 1; end
`endif
        if (nhdr == 0) begin $display("FAIL no OE output headers seen"); err = err + 1; end
        err = err + id_err;
        if (err == 0) $display("PASS p90: single 'A' <= %0d, double second 'A' <= %0d cycles, %0d OE output dgram ids unique and matching their copies", worst1, worst2, nhdr);
        else $display("FAIL p90: %0d errors", err);
        $finish;
    end
endmodule
