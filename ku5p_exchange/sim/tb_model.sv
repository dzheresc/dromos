// ku5p_exchange against the C++ golden model: sim/model_gen.cpp writes a random scenario (three
// sessions on lanes 1 and 2, orders, cancels, rejects, band / halt writes) and what the model answers;
// this TB sends it through ex_core (HLS engine RTL, real MACs, peer MACs as in tb_ex) one input at a
// time and compares, message by message with the ts fields masked:
//   - the OE responses per destination port and symbol, in order (and their datagram seqs: contiguous from 1)
//   - the sequenced MD messages on lane 1, in order (datagram seqs contiguous from 1; snapshots skipped)
//   - the IPv4 header checksum of EVERY frame on every lane (OE, both MD copies, snapshots; frames go
//     out back to back), so a checksum computed for a stale IP id would fail
// Files: model_run/in.txt, exp_oe.txt, exp_md.txt (run_sim.sh tb_model generates them).
`timescale 1ns/1ps
module tb_model;
    reg uclk = 0;     always #2.0  uclk = ~uclk;
    reg freerun = 0;  always #5.0 freerun = ~freerun;
    reg [3:0] lclk = 0;
    always #3.2 lclk[0] = ~lclk[0];
    initial begin #0.7; forever #3.2 lclk[1] = ~lclk[1]; end
    initial begin #1.9; forever #3.2 lclk[2] = ~lclk[2]; end
    initial begin #2.6; forever #3.2 lclk[3] = ~lclk[3]; end
    reg urst = 1, lrst = 1;
    localparam [79:0] ADDR0 = {48'h02_4B_55_00_01_01, 32'hC0A8016E};
    localparam [79:0] ADDR1 = {48'h02_4B_55_00_02_01, 32'h0A140002};
    localparam [79:0] ADDR2 = {48'h02_4B_55_00_03_01, 32'h0A1E0001};
    localparam [79:0] ADDR3 = {48'h02_4B_55_00_04_01, 32'h0A280001};
    wire [4*80-1:0] addr_cfg = {ADDR3, ADDR2, ADDR1, ADDR0};
    wire [3:0]   av, ar, al, au, rb, rl, ru, rf, uf;  wire [255:0] ad, rd, rts;  wire [31:0] ak, rk;  wire [63:0] ts_cyc;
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
    reg         req = 0, we = 0;  reg [11:2] addr = 0;  reg [31:0] wdata = 0;  wire [31:0] rdata;
    ex_core dut (.freerun(freerun), .por_async(urst), .core_clk(core_clk), .core_locked(),
        .lane_txclk(lclk), .lane_txrst({4{lrst}}), .lane_rxclk(lclk), .lane_rxrst({4{lrst}}), .r_tfirst(rf), .lane_txufl(uf),
        .a_tdata(ad), .a_tkeep(ak), .a_tvalid(av), .a_tready(ar), .a_tlast(al), .a_tuser(au),
        .r_tdata(rd), .r_tkeep(rk), .r_beat(rb), .r_tlast(rl), .r_tuser(ru), .r_ts(rts),
        .ts_cyc(ts_cyc), .addr_cfg(addr_cfg), .port_st(1024'd0),
        .uclk(uclk), .urst(urst), .req(req), .we(we), .addr(addr), .wdata(wdata), .rdata(rdata),
        .log_pio_off(1'b0), .log_dm_valid(), .log_dm_data(), .log_dm_rec(), .log_dm_pop(1'b0));
    task wr(input [11:0] a, input [31:0] d);
        begin @(negedge uclk); req = 1; we = 1; addr = a[11:2]; wdata = d; @(negedge uclk); req = 0; we = 0; end
    endtask

    // ---------------- received frames -> OE per port / MD ----------------
    integer err = 0;
    reg [255:0] got_oe [0:4095];  reg [15:0] got_oe_port [0:4095];  integer ngo = 0;
    reg [255:0] got_md [0:4095];  integer ngm = 0;
    reg [31:0]  oe_next [0:65535];  reg [31:0] md_next = 1;
    integer q;
    initial for (q = 0; q < 65536; q = q + 1) oe_next[q] = 1;
    reg [7:0] fb_rx [0:3][0:1599];  integer pos [0:3];
    initial for (q = 0; q < 4; q = q + 1) pos[q] = 0;
    integer nck = 0;
    task frame_done(input integer l);
        integer m, j, cnt;  reg [15:0] sp, dp;  reg [31:0] seq;  reg [255:0] w;  reg [19:0] a;
        begin
            if ({fb_rx[l][12], fb_rx[l][13]} == 16'h0800) begin
                a = 0;
                for (j = 14; j < 34; j = j + 2) a = a + {fb_rx[l][j], fb_rx[l][j+1]};
                a = a[15:0] + a[19:16];  a = a[15:0] + a[19:16];
                if (a[15:0] !== 16'hFFFF) begin
                    $display("FAIL IP checksum on lane %0d (id %02x%02x)", l, fb_rx[l][18], fb_rx[l][19]); err = err + 1; end
                nck = nck + 1;
            end
            if ({fb_rx[l][12], fb_rx[l][13]} == 16'h0800 && fb_rx[l][23] == 17) begin
                sp = {fb_rx[l][34], fb_rx[l][35]};  dp = {fb_rx[l][36], fb_rx[l][37]};
                cnt = fb_rx[l][44];  seq = {fb_rx[l][49], fb_rx[l][48], fb_rx[l][47], fb_rx[l][46]};
                if (sp == 16'd9000) begin
                    if (seq !== oe_next[dp]) begin $display("FAIL OE seq to %0d: %0d want %0d", dp, seq, oe_next[dp]); err = err + 1; end
                    oe_next[dp] = seq + cnt;
                    for (m = 0; m < cnt; m = m + 1) begin
                        for (j = 0; j < 32; j = j + 1) w[8*j +: 8] = fb_rx[l][58 + 32*m + j];
                        got_oe[ngo] = w;  got_oe_port[ngo] = dp;  ngo = ngo + 1;
                    end
                end else if (sp == 16'd9100 && l == 1 && !fb_rx[l][51][0]) begin
                    if (seq !== md_next) begin $display("FAIL MD seq: %0d want %0d", seq, md_next); err = err + 1; end
                    md_next = seq + cnt;
                    for (m = 0; m < cnt; m = m + 1) begin
                        for (j = 0; j < 32; j = j + 1) w[8*j +: 8] = fb_rx[l][58 + 32*m + j];
                        got_md[ngm] = w;  ngm = ngm + 1;
                    end
                end
            end
        end
    endtask
    generate for (g = 0; g < 4; g = g + 1) begin : cap
        always @(posedge lclk[g]) if (pr_v[g]) begin : c
            integer j;
            for (j = 0; j < 8; j = j + 1) if (pr_k[g][j] && pos[g] < 1600) begin fb_rx[g][pos[g]] = pr_d[g][8*j +: 8]; pos[g] = pos[g] + 1; end
            if (pr_l[g]) begin frame_done(g); pos[g] = 0; end
        end
    end endgenerate

    // ---------------- sending ----------------
    reg [7:0] fb [0:1599];  integer fl;
    task send_dgram(input integer l, input [15:0] sp, input integer n, input [255:0] m0, input [255:0] m1);
        integer i, j;  reg [15:0] ul;  reg [47:0] dm, sm;  reg [31:0] dip, sip;  reg [63:0] w;  reg [7:0] k;
        begin
            dm = addr_cfg[80*l + 32 +: 48];  dip = addr_cfg[80*l +: 32];
            sm = (l == 1) ? 48'h024B3700006E : 48'h248A076E19B0;  sip = (l == 1) ? 32'h0A140001 : 32'h0A1E0002;
            for (i = 0; i < 1600; i = i + 1) fb[i] = 0;
            for (i = 0; i < 6; i = i + 1) begin fb[i] = dm[47-8*i -: 8]; fb[6+i] = sm[47-8*i -: 8]; end
            fb[12] = 8'h08; ul = 16'd24 + 16'd32 * n;
            fb[14] = 8'h45; {fb[16], fb[17]} = 16'd20 + ul; fb[22] = 64; fb[23] = 17;
            {fb[26], fb[27], fb[28], fb[29]} = sip; {fb[30], fb[31], fb[32], fb[33]} = dip;
            {fb[34], fb[35]} = sp; {fb[36], fb[37]} = 16'd9000; {fb[38], fb[39]} = ul;
            fb[42] = 8'h4F; fb[43] = 8'h45; fb[44] = n; fb[45] = 2;
            for (i = 0; i < 32; i = i + 1) begin fb[58 + i] = m0[8*i +: 8]; if (n > 1) fb[90 + i] = m1[8*i +: 8]; end
            fl = 58 + 32 * n;
            for (i = 0; i < fl; i = i + 8) begin
                w = 0; k = 0;
                for (j = 0; j < 8; j = j + 1) if (i + j < fl) begin w[8*j +: 8] = fb[i+j]; k[j] = 1; end
                @(negedge lclk[l]); pt_v[l] = 1; pt_d[l] = w; pt_k[l] = k; pt_l[l] = (i + 8 >= fl);
                @(posedge lclk[l]); while (!pt_r[l]) @(posedge lclk[l]);
            end
            @(negedge lclk[l]); pt_v[l] = 0; pt_l[l] = 0;
        end
    endtask

    // ts fields to ignore: OE 'A' 'C' 'J' and every MD message have ts at bytes 24..31; OE 'E' has none
    function [255:0] mask(input [255:0] m, input oe);
        mask = (oe && m[7:0] == "E") ? m : {64'd0, m[191:0]};
    endfunction

    integer fd, rc, lane, sp, cnt, sym, val, ni = 0;
    reg [8*4-1:0] kind;  reg [255:0] m0, m1;
    reg [255:0] exp_oe [0:4095];  reg [15:0] exp_oe_port [0:4095];  integer neo = 0;
    reg [255:0] exp_md [0:4095];  integer nem = 0;
    integer i, j, p;
    initial begin
        for (q = 0; q < 4; q = q + 1) begin pt_d[q] = 0; pt_k[q] = 0; end
        #100; lrst = 0; #100; urst = 0;
        wait (dut.locked); repeat (200) @(posedge core_clk); repeat (50) @(posedge uclk);
        fd = $fopen("model_run/in.txt", "r");
        if (fd == 0) begin $display("FAIL no model_run/in.txt"); $finish; end
        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%s", kind);
            if (rc != 1) begin end
            else if (kind == "I") begin
                rc = $fscanf(fd, "%d %d %d %h", lane, sp, cnt, m0);
                if (cnt > 1) rc = $fscanf(fd, "%h", m1); else m1 = 0;
                send_dgram(lane, sp, cnt, m0, m1);
                ni = ni + 1;
                #6000;
            end else if (kind == "B") begin
                rc = $fscanf(fd, "%d %d", sym, val);  wr(12'hE40 + 16 * sym, val);  #3000;
            end else if (kind == "H") begin
                rc = $fscanf(fd, "%d %d", sym, val);  wr(12'hE44 + 16 * sym, val);  #3000;
            end
        end
        $fclose(fd);
        #20000;
        fd = $fopen("model_run/exp_oe.txt", "r");
        while (!$feof(fd)) begin rc = $fscanf(fd, "%d %h", p, m0); if (rc == 2) begin exp_oe_port[neo] = p; exp_oe[neo] = m0; neo = neo + 1; end end
        $fclose(fd);
        fd = $fopen("model_run/exp_md.txt", "r");
        while (!$feof(fd)) begin rc = $fscanf(fd, "%h", m0); if (rc == 1) begin exp_md[nem] = m0; nem = nem + 1; end end
        $fclose(fd);
        // OE: per destination port and symbol, in order (protocol.md: responses for different symbols may interleave on
        // one session; per symbol and per token the order holds). CMP_PORT_ONLY: the old per-port order (negative control).
`ifdef MUT_SWAP_SAME
        begin : mut_same   // negative test: two consecutive responses to one port, same symbol, swapped -> must FAIL
            integer a; reg [255:0] t;
            for (a = 0; a + 1 < ngo; a = a + 1)
                if (got_oe_port[a] == got_oe_port[a + 1] && got_oe[a][47:32] == got_oe[a + 1][47:32] && got_oe[a] !== got_oe[a + 1]) begin
                    t = got_oe[a]; got_oe[a] = got_oe[a + 1]; got_oe[a + 1] = t;
                    $display("MUT_SWAP_SAME: swapped received OE #%0d/#%0d (port %0d sym %0d)", a, a + 1, got_oe_port[a], got_oe[a][47:32]); a = ngo; end
        end
`endif
`ifdef MUT_SWAP_CROSS
        begin : mut_cross  // positive test: two consecutive responses to one port, different symbols, swapped -> must PASS
            integer a; reg [255:0] t;
            for (a = 0; a + 1 < ngo; a = a + 1)
                if (got_oe_port[a] == got_oe_port[a + 1] && got_oe[a][47:32] != got_oe[a + 1][47:32]) begin
                    t = got_oe[a]; got_oe[a] = got_oe[a + 1]; got_oe[a + 1] = t;
                    $display("MUT_SWAP_CROSS: swapped received OE #%0d/#%0d (port %0d, syms %0d / %0d)", a, a + 1, got_oe_port[a], got_oe[a + 1][47:32], got_oe[a][47:32]); a = ngo; end
        end
`endif
        if (ngo != neo) begin $display("FAIL OE count: got %0d want %0d", ngo, neo); err = err + 1; end
        begin : oecmp
            integer gi [int];  integer pp, e, k, key, sm;
            for (e = 0; e < neo && err < 10; e = e + 1) begin
                pp = exp_oe_port[e];
`ifdef CMP_PORT_ONLY
                sm = -1;
`else
                sm = exp_oe[e][47:32];
`endif
                key = pp * 65536 + (sm < 0 ? 65535 : sm);
                // the next received message for this port (and symbol) after the last one matched for it
                k = gi.exists(key) ? gi[key] : 0;
                while (k < ngo && !(got_oe_port[k] == pp && (sm < 0 || got_oe[k][47:32] == sm))) k = k + 1;
                if (k >= ngo) begin $display("FAIL OE #%0d to %0d missing", e, pp); err = err + 1; end
                else if (got_oe[k][191:0] !== exp_oe[e][191:0] ||
                         (exp_oe[e][7:0] == 8'h45 && got_oe[k][255:192] !== exp_oe[e][255:192])) begin   // 'E' has no ts
                    $display("FAIL OE #%0d to %0d:\n  got  %h\n  want %h", e, pp, got_oe[k], exp_oe[e]); err = err + 1; end
                gi[key] = k + 1;
            end
        end
        // MD in order (MD_PER_SYM: per symbol in order, for N > 1 match engines whose events interleave across
        // symbols; MD seq contiguity is still checked on every datagram above)
        if (ngm != nem) begin $display("FAIL MD count: got %0d want %0d", ngm, nem); err = err + 1; end
`ifdef MUT_MD_SWAP_SAME
        begin : mut_md     // negative control for MD_PER_SYM: two consecutive same-symbol MD messages swapped -> must FAIL
            integer a; reg [255:0] t;
            for (a = 0; a + 1 < ngm; a = a + 1)
                if (got_md[a][47:32] == got_md[a + 1][47:32] && got_md[a][191:0] !== got_md[a + 1][191:0]) begin
                    t = got_md[a]; got_md[a] = got_md[a + 1]; got_md[a + 1] = t;
                    $display("MUT_MD_SWAP_SAME: swapped received MD #%0d/#%0d (sym %0d)", a, a + 1, got_md[a][47:32]); a = ngm; end
        end
`endif
`ifdef MD_PER_SYM
        begin : mdcmp
            integer gm [int];  integer e, k, sm;
            for (e = 0; e < nem && err < 20; e = e + 1) begin
                sm = exp_md[e][47:32];
                k = gm.exists(sm) ? gm[sm] : 0;
                while (k < ngm && got_md[k][47:32] != sm) k = k + 1;
                if (k >= ngm) begin $display("FAIL MD #%0d sym %0d missing", e, sm); err = err + 1; end
                else if (got_md[k][191:0] !== exp_md[e][191:0]) begin
                    $display("FAIL MD #%0d (sym %0d):\n  got  %h\n  want %h", e, sm, got_md[k], exp_md[e]); err = err + 1; end
                gm[sm] = k + 1;
            end
        end
`else
        for (i = 0; i < nem && i < ngm && err < 20; i = i + 1)
            if (got_md[i][191:0] !== exp_md[i][191:0]) begin        // bytes 24..31 = ts
                $display("FAIL MD #%0d:\n  got  %h\n  want %h", i, got_md[i], exp_md[i]); err = err + 1; end
`endif
        if (err == 0) $display("PASS model: %0d inputs, %0d OE responses and %0d MD messages equal to the model, %0d IP checksums OK", ni, neo, nem, nck);
        else $display("FAIL model: %0d errors", err);
        $finish;
    end
    initial begin #40_000_000; $display("FAIL timeout"); $finish; end
endmodule
