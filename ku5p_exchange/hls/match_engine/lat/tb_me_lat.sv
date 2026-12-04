// Engine-only latency bench (hls-profile): the deployed ap_ctrl_none match_engine RTL (work/hls/syn/verilog),
// outputs always ready. Each input is offered alone (engine drained, 40 idle cycles before it), then the whole
// list once more back to back (+BURST) to get the issue interval. Per input it prints, in core cycles from the
// in_r handshake: first oe_out TVALID, last oe_out (last bit), first md_out TVALID, last md_out, OE / MD words.
`timescale 1ns/1ps
module tb_me_lat;
    reg clk = 0; always #3.2 clk = ~clk;
    reg rst_n = 0;
    reg  [287:0] in_d = 0; reg in_v = 0; wire in_r;
    wire [279:0] oe_d; wire oe_v; wire [263:0] md_d; wire md_v; wire [511:0] lg_d; wire lg_v;
    reg [63:0] now = 64'd1000;
    always @(posedge clk) now <= now + 6;
`ifdef FIFO
    match_engine dut (.ap_clk(clk), .ap_rst_n(rst_n),
        .in_r_dout(in_d), .in_r_empty_n(in_v), .in_r_read(in_r),
        .oe_out_din(oe_d), .oe_out_write(oe_v), .oe_out_full_n(1'b1),
        .md_out_din(md_d), .md_out_write(md_v), .md_out_full_n(1'b1),
`else
    match_engine dut (.ap_clk(clk), .ap_rst_n(rst_n),
        .in_r_TDATA(in_d), .in_r_TVALID(in_v), .in_r_TREADY(in_r),
        .oe_out_TDATA(oe_d), .oe_out_TVALID(oe_v), .oe_out_TREADY(1'b1),
        .md_out_TDATA(md_d), .md_out_TVALID(md_v), .md_out_TREADY(1'b1),
`endif
        .log_out_TDATA(lg_d), .log_out_TVALID(lg_v), .log_out_TREADY(1'b1), .now_ns(now));
    integer cyc = 0; always @(posedge clk) cyc <= cyc + 1;

    function automatic [255:0] m_o(input [7:0] side, input [7:0] tif, input [15:0] user, input [31:0] tok,
                                    input [31:0] px, input [31:0] qty);
        reg [255:0] m; begin m = 0; m[7:0] = "O"; m[15:8] = side; m[23:16] = tif; m[47:32] = 0; m[63:48] = user;
        m[95:64] = tok; m[127:96] = px; m[159:128] = qty; m_o = m; end endfunction
    function automatic [255:0] m_x(input [15:0] user, input [31:0] tok, input [31:0] ref_);
        reg [255:0] m; begin m = 0; m[7:0] = "X"; m[63:48] = user; m[95:64] = tok; m[159:128] = ref_; m_x = m; end endfunction

    // current-input bookkeeping
    integer t_in, f_oe, l_oe, f_md, l_md, n_oe, n_md, n_lg;
    reg [31:0] last_ref;  // ref of the last 'A' seen
    always @(posedge clk) begin
        if (oe_v) begin
            if (f_oe < 0) f_oe = cyc - t_in;
            n_oe = n_oe + 1;
            if (oe_d[260]) l_oe = cyc - t_in;
            if (oe_d[7:0] == "A") last_ref = oe_d[191:160];
        end
        if (md_v) begin if (f_md < 0) f_md = cyc - t_in; n_md = n_md + 1; if (md_d[256]) l_md = cyc - t_in; end
        if (lg_v) n_lg = n_lg + 1;
    end
    // FSM trace: state number (one-hot index + 1) per cycle from the handshake, for inputs named in +TRACE
    reg tracing = 0; string tr = ""; integer tr_n = 0;
    function automatic integer st_of(input [127:0] v); integer k; begin st_of = 0; for (k = 0; k < 128; k++) if (v[k]) st_of = k + 1; end endfunction
    always @(posedge clk) if (tracing && tr_n < 45) begin
        tr = {tr, $sformatf(" %0d%s%s", st_of(dut.ap_CS_fsm), oe_v ? "o" : "", md_v ? "m" : "")}; tr_n++; end
    task automatic send(input string name, input [255:0] m, input [3:0] sess, input integer gap);
        begin
            repeat (gap) @(posedge clk);
            in_d <= {5'd0, 16'd0, 4'd2, sess, 2'd0, m}; in_v <= 1;
            @(posedge clk); while (!in_r) @(posedge clk);
            tracing = gap > 0 && $test$plusargs("TRACE"); tr = ""; tr_n = 0;
            t_in = cyc - 1; f_oe = -1; l_oe = -1; f_md = -1; l_md = -1; n_oe = 0; n_md = 0; n_lg = 0;
            in_v <= 0;
            if (gap > 0) begin
                repeat (120) @(posedge clk);
                $display("LAT %-34s oe_first %3d oe_last %3d md_first %3d md_last %3d  oe %0d md %0d log %0d",
                         name, f_oe, l_oe, f_md, l_md, n_oe, n_md, n_lg);
                if (tracing) $display("FSM %-34s%s", name, tr);
                tracing = 0;
            end
        end
    endtask
    reg [31:0] r2, rp;
    integer pass, g, t0;
    integer hs[$];
    always @(posedge clk) if (in_v & in_r) hs.push_back(cyc);
    task automatic scenario(input integer gap, input integer base);
        begin
            // sym 0 band base 10000 (reset value)
            send("O passive buy, new level", m_o("B", 0, 1, base + 1, 10050, 10), 1, gap);
            send("O passive buy, same level", m_o("B", 0, 1, base + 2, 10050, 5), 1, gap); r2 = last_ref;
            send("O passive sell, new level", m_o("S", 0, 1, base + 3, 10100, 10), 1, gap);
            send("O IOC sell, fills 1 order fully", m_o("S", 1, 2, base + 4, 10050, 10), 2, gap);
            send("O IOC buy, partial of resting", m_o("B", 1, 2, base + 5, 10100, 3), 2, gap);
            send("O IOC buy, no cross (C I)", m_o("B", 1, 2, base + 6, 10090, 20), 2, gap);
            send("X cancel (empties best bid)", m_x(1, base + 7, r2), 1, gap);
            send("O reject (qty 0)", m_o("B", 0, 1, base + 8, 10050, 0), 1, gap);
            send("O passive buy 10040", m_o("B", 0, 1, base + 9, 10040, 4), 1, gap);
            send("O passive buy 10030", m_o("B", 0, 1, base + 10, 10030, 4), 1, gap);
            send("O IOC sell, sweeps 2 levels", m_o("S", 1, 2, base + 11, 10000, 8), 2, gap);
            send("O buy crossing ask 7, rests 2", m_o("B", 0, 2, base + 12, 10100, 9), 2, gap);
            send("O IOC sell vs resting bid", m_o("S", 1, 1, base + 13, 10100, 2), 1, gap);
        end
    endtask
    initial begin
        repeat (10) @(posedge clk); rst_n = 1; repeat (20) @(posedge clk);
        scenario(40, 0);
        repeat (200) @(posedge clk);
        hs.delete();
        scenario(0, 100);   // back to back: handshake spacing
        repeat (400) @(posedge clk);
        begin string s = ""; for (int i = 1; i < hs.size(); i++) s = {s, $sformatf(" %0d", hs[i] - hs[i-1])};
              $display("BURST handshake spacing (cycles):%s", s); end
        $display("DONE");
        $finish;
    end
endmodule
