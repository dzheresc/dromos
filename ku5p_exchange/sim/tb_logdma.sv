// v2 log DMA (doc/logdma.md): ex_log + ex_logdma against an RQ sink and a host-memory / host-consumer
// model. The TB pushes numbered records into ex_log (only with room, so every lost record is a URAM-FIFO
// drop that uses up a log_seq) and checks, for MPS 256 and then MPS 128:
//   - every TLP: MWr, payload <= MPS, no MPS-boundary crossing, address = the ring position of the bytes
//     sent so far through the block table (3 scrambled blocks of 4 KB, one above 4 GB), never past
//     TAIL + R (no overwrite), tkeep / tlast framing;
//   - head writebacks: 8 bytes to STAT, a multiple of 64, equal to the data bytes sent before it;
//   - ring contents: each record byte-identical to what was pushed (ts / component / seq filled in by
//     ex_log), log_seq - push index constant (a gap only where a record was dropped), so
//     received + LOG_DROPS == pushed, and the seq gaps add up to LOG_DROPS;
//   - wrap: many passes over the 12 KB ring with random RQ backpressure;
//   - backpressure: host stops consuming -> ring full (STATUS[3], STALLS) -> FIFO full -> drops;
//   - LOG_DATA reads return 0 while EN; EN = 0 drains, writes the final head back, clears BUSY;
//     HEAD reads the last written-back head; then PIO reads continue at the next log_seq;
//   - LOG_CLEAR while DMA runs: the marker never reaches the ring, the LOG_CLEAR record does.
// Review additions (PR #68 review, its tb_ldma2.sv, merged here as tb_logdma): every register's read-back,
// clamps and read-only behaviour (R1); a dead host's stop on a full ring, RESET refused while BUSY, ABORT
// with EN = 0 (R2); a session without a TAIL write after RESET (R3, TAIL is 0 after RESET); bus master
// off, dropped and restored mid-run, keep-alive with bus master off (R4); keep-alive off, restarted by
// setting EN, not running with EN = 0 (R5); head across 2^32 and the HEAD_LO / HEAD_HI latch (R6); 64
// blocks of 4 KB (R7); 64 x 1 GB, flow control on 1 GB and a 1 GB block end (R8); a link reset during a
// data TLP, 8 times, the next session byte-identical (R9); LOG_CLEAR with a FIFO backlog (R10). Per data
// TLP: unreported bytes <= STAT_THR - 64 + MPS; per session: RECORDS and TLPS = the sink's counts. The
// status bits are tr_logdma's (K7): STATUS[0] = EN, STATUS[3] also while a stop drains.
`timescale 1ns/1ps
module tb_logdma;
    `include "ex_defs.vh"
    reg clk = 0;  always #3.2 clk = ~clk;      // core 156.25 MHz
    reg uclk = 0; always #2 uclk = ~uclk;      // PCIe user clock 250 MHz
    reg rst = 1;
    reg [63:0] tsc = 64'h1111_0000_0000_0001;      // protocol clock stand-in (low word never 0)
    always @(posedge clk) tsc <= tsc + 64'd7;

    // ---------------- DUT ----------------
    reg  [1:0]   lpush = 0;
    reg  [511:0] lrec0 = 0;
    wire [1:0]   lroom, lroom2;
    wire [31:0]  drops, seq_last;
    reg          rd_count = 0, rd_data = 0, clear = 0;
    wire [31:0]  log_rdata;
    reg          clr_v = 0;  reg [511:0] clr_rec = 0;
    wire         pio_off, dm_valid, dm_rec, dm_pop;  wire [511:0] dm_data;
    ex_log #(.NS(2)) lg (.clk(clk), .rst(rst), .now_ns(tsc), .push(lpush),
        .rec({512'd0, lrec0}), .room(lroom), .room2(lroom2), .kind_en(9'h1FF), .clr_v(clr_v), .clr_rec(clr_rec),
        .clr_busy(), .drops(drops), .seq_last(seq_last), .uclk(uclk), .urst(rst), .rd_count(rd_count),
        .rd_data(rd_data), .clear(clear), .rdata(log_rdata), .pio_off(pio_off), .dm_valid(dm_valid),
        .dm_data(dm_data), .dm_rec(dm_rec), .dm_pop(dm_pop));

    reg          req = 0, we = 0;  reg [11:2] addr = 0;  reg [31:0] wdata = 0;
    wire [31:0]  rdata;
    reg  [1:0]   mps = 2'd1;
    reg          lrst = 0;
    reg          bme = 1;
    wire [255:0] rq_tdata;  wire [7:0] rq_tkeep;  wire rq_tlast, rq_tvalid;  wire [61:0] rq_tuser;
    reg          rq_tready = 0;
    ex_logdma dma (.clk(uclk), .rst(rst | lrst), .req(req), .we(we), .addr(addr), .wdata(wdata), .rdata(rdata),
        .max_payload(mps), .bme(bme), .s_valid(dm_valid), .s_data(dm_data), .s_rec(dm_rec), .s_pop(dm_pop),
        .pio_off(pio_off), .rq_tdata(rq_tdata), .rq_tkeep(rq_tkeep), .rq_tlast(rq_tlast), .rq_tvalid(rq_tvalid),
        .rq_tuser(rq_tuser), .rq_tready(rq_tready));

    integer err = 0;
    task fail(input string m); begin $display("FAIL %s (t=%0t)", m, $time); err = err + 1; end endtask

    // ---------------- register bus ----------------
    task wr(input [11:0] a, input [31:0] d);
        begin @(negedge uclk); req = 1; we = 1; addr = a[11:2]; wdata = d; @(negedge uclk); req = 0; we = 0; end
    endtask
    task rd(input [11:0] a, output [31:0] d);
        begin @(negedge uclk); req = 1; we = 0; addr = a[11:2]; @(negedge uclk); req = 0; d = rdata; end
    endtask

    // ---------------- ring geometry (TB copy) ----------------
    integer SHIFT = 12, NBLK = 3;  integer n_tlp0 = 0, r10_np = 0, r10_pre = 0, r10_post = 0, r10_tx = 0;  bit cnt_chk = 1, thr_chk = 1;
    longint R = 12288;
    longint tbl [0:63];
    initial begin tbl[0] = 64'h0000_0001_0000_3000; tbl[1] = 64'h0000_0000_0008_0000; tbl[2] = 64'h0000_0002_0000_7000; end
    localparam longint STAT = 64'h0000_0000_9000_0040;
    function longint ring_addr(input longint pos);
        longint p; begin p = pos % R; ring_addr = tbl[p >> SHIFT] + (p & ((64'd1 << SHIFT) - 1)); end
    endfunction

    // ---------------- RQ sink and host memory ----------------
    bit [7:0] mem [longint];
    longint data_tx = 0;          // data bytes received in TLPs
    longint stat_h = 0;           // last head written back
    longint tail_w = 0;           // last TAIL the host wrote (full count)
    integer n_tlp = 0, n_stat = 0, rq_bp = 30;   // rq_bp: % of cycles with tready low
    reg [31:0] dws [0:127];  integer ndw = 0, nbeat = 0;  reg [127:0] dsc;
    always @(posedge uclk) rq_tready <= ($urandom % 100) >= rq_bp;
    always @(posedge uclk) if (lrst) begin ndw = 0; nbeat = 0; end
    always @(posedge uclk) if (rq_tvalid && rq_tready) begin : sink
        integer k, kmax;  longint a;  integer dwc, bytes, mpsb;
        kmax = 0;  for (k = 0; k < 8; k = k + 1) if (rq_tkeep[k]) kmax = k + 1;
        if (rq_tkeep != (8'hFF >> (8 - kmax))) fail("tkeep not contiguous");
        if (rq_tuser[7:0] != 8'hFF) fail("first/last BE not F");
        for (k = (nbeat == 0) ? 4 : 0; k < kmax; k = k + 1) begin dws[ndw] = rq_tdata[32*k +: 32]; ndw = ndw + 1; end
        if (nbeat == 0) dsc = rq_tdata[127:0];
        nbeat = nbeat + 1;
        if (rq_tlast) begin
            a = {dsc[63:2], 2'b00};  dwc = dsc[74:64];  bytes = 4 * dwc;  mpsb = (mps == 0) ? 128 : 256;
            n_tlp = n_tlp + 1;
            if (dsc[78:75] != 4'b0001) fail("not a MWr");
            if (ndw != dwc) fail($sformatf("payload %0d DWs, descriptor %0d", ndw, dwc));
            if (a == STAT) begin
                longint h;
                if (dwc != 2) fail("head writeback not 8 bytes");
                h = {dws[1], dws[0]};
                if (h % 64 != 0) fail("head not a multiple of 64");
                if (h != data_tx) fail($sformatf("head %0d != data bytes sent %0d", h, data_tx));
                if (h < stat_h) fail("head went back");
                stat_h = h;  n_stat = n_stat + 1;
            end else begin
                if (bytes > mpsb || bytes % 64 != 0 || bytes == 0) fail($sformatf("payload %0d bytes", bytes));
                if ((a % mpsb) + bytes > mpsb) fail($sformatf("TLP at %h, %0d bytes crosses an MPS boundary", a, bytes));
                if (a != ring_addr(data_tx)) fail($sformatf("TLP at %h, want %h (pos %0d)", a, ring_addr(data_tx), data_tx));
                if (data_tx + bytes - tail_w > R) fail($sformatf("overwrite: head %0d + %0d, tail %0d", data_tx, bytes, tail_w));
                for (k = 0; k < bytes; k = k + 1) mem[a + k] = dws[k / 4][8 * (k % 4) +: 8];
                data_tx = data_tx + bytes;
                if (thr_chk && !dma.aborted && data_tx - stat_h > 1024 - 64 + mpsb) fail($sformatf("review: %0d bytes unreported after a data TLP (STAT_THR 1024, MPS %0d)", data_tx - stat_h, mpsb));
            end
            ndw = 0;  nbeat = 0;
        end
    end

    // ---------------- record pusher (core clock) ----------------
    integer npush = 0, ptarget = 0, pgap = 0;   // push up to ptarget, pgap idle cycles between pushes
    integer pw = 0;
    function [511:0] mkrec(input integer i);
        mkrec = 0;
        mkrec[511:256] = {8{i ^ 32'h5A5A0000}};
        mkrec[255:192] = {i, ~i};
        mkrec[191:160] = 32'hC0DE0000 | (i & 16'hFFFF);
        mkrec[111:96]  = 16'h0042;   // event code
        mkrec[79:72]   = K_DECISION;
        mkrec[87:80]   = 8'd2;       // port
    endfunction
    always @(posedge clk) begin
        lpush[0] <= 1'b0;
        if (!rst) begin
            if (pw > 0) pw <= pw - 1;
            else if (npush < ptarget && lroom2[0] && !lpush[0]) begin
                lpush[0] <= 1'b1;  lrec0 <= mkrec(npush);  npush <= npush + 1;  pw <= pgap;
            end
        end
    end

    // ---------------- host consumer ----------------
    longint T = 0, T_w = 0;           // consumed bytes, last TAIL written
    integer nrec = 0, seq_off = 0, have_off = 0, last_tag = -1, last_seq = 0, gaps = 0, n_clr = 0;
    bit     clr_mode = 0;
    task check_rec(input longint pos);
        reg [511:0] r, e;  integer b, tag, sq;
        begin
            for (b = 0; b < 64; b = b + 1) r[8*b +: 8] = mem[ring_addr(pos) + b];
            sq = r[159:128];
            if (r[79:72] == 8'hFF) fail("LOG_CLEAR marker in the ring");
            if (r[71:64] != 8'd1) fail("component not 1");
            if (nrec > 0 && sq <= last_seq) fail($sformatf("seq %0d after %0d", sq, last_seq));
            if (r[79:72] == K_STATE && r[111:96] == S_PCIE_WRITE) begin n_clr = n_clr + 1; last_seq = sq; nrec = nrec + 1; end
            else begin
                tag = r[255:224];
                if (tag < r10_np) r10_pre = r10_pre + 1; else r10_post = r10_post + 1;
                e = mkrec(tag);
                if (r[511:160] != e[511:160] || r[127:80] != e[127:80]) fail($sformatf("record at %0d: content differs (tag %0d)", pos, tag));
                if (!clr_mode) begin
                    if (!have_off) begin seq_off = sq - tag; have_off = 1; end
                    else if (sq - tag != seq_off) fail($sformatf("seq %0d tag %0d: offset %0d, want %0d", sq, tag, sq - tag, seq_off));
                    if (nrec > 0) gaps = gaps + (sq - last_seq - 1);
                end
                if (tag <= last_tag) fail($sformatf("tag %0d after %0d", tag, last_tag));
                last_tag = tag;  last_seq = sq;  nrec = nrec + 1;
            end
        end
    endtask
    task consume(input integer max_rec);
        integer c;
        begin
            c = 0;
            while (T < stat_h && c < max_rec) begin check_rec(T); T = T + 64; c = c + 1; end
            if (T != T_w && (T - T_w >= R / 8 || T == stat_h)) begin wr(12'h12C, T[31:0]); T_w = T; tail_w = T; end
        end
    endtask

    // ---------------- sequence ----------------
    reg [31:0] v;  integer i, t0, phase;
    task setup;
        begin
            wr(12'h100, 32'd0);
            wr(12'h100, 32'd2);                              // RESET
            wr(12'h10C, (NBLK << 16) | SHIFT);
            for (i = 0; i < NBLK; i = i + 1) begin wr(12'h110, i); wr(12'h114, tbl[i][31:0]); wr(12'h118, tbl[i][63:32]); end
            wr(12'h120, STAT[31:0]);  wr(12'h124, STAT[63:32]);
            wr(12'h128, 32'd1024);  wr(12'h11C, 32'd50);  wr(12'h12C, 32'd0);
            T = 0; T_w = 0; tail_w = 0; data_tx = 0; stat_h = 0;  n_tlp0 = n_tlp;
            wr(12'h100, 32'd1);
        end
    endtask
    task run_until(input integer target, input integer timeout_us);
        begin
            t0 = $time;
            while ((nrec + drops < target || T < stat_h) && $time - t0 < timeout_us * 1000) begin consume(16); repeat (8) @(negedge uclk); end
        end
    endtask
    task stop_and_check;
        integer w;
        begin
            wr(12'h100, 32'd0);
            w = 0;
            do begin consume(64); rd(12'h104, v); w = w + 1; end while (v[1] && w < 20000);
            if (v[1]) fail("BUSY stuck after EN = 0");
            consume(100000);
            rd(12'h130, v);  if (v != stat_h[31:0]) fail($sformatf("HEAD_LO %0d != last writeback %0d", v, stat_h));
            rd(12'h134, v);  if (v != stat_h[63:32]) fail("HEAD_HI");
            if (T != stat_h) fail("host did not reach the final head");
            if (cnt_chk) begin
                rd(12'h138, v);  if (v != data_tx / 64) fail($sformatf("review: RECORDS %0d, data sent %0d records", v, data_tx / 64));
                rd(12'h13C, v);  if (v != n_tlp - n_tlp0) fail($sformatf("review: TLPS %0d, counted %0d", v, n_tlp - n_tlp0));
            end
        end
    endtask

    // two LOG_CLEARs back to back (user side, then the core side's two marker + record pairs): the drain
    // ends at the first marker, the second marker must be dropped, never read or sent to the ring
    task double_clear;
        begin
            @(negedge uclk); clear = 1; @(negedge uclk); clear = 0; @(negedge uclk); clear = 1; @(negedge uclk); clear = 0;
            repeat (20) @(negedge clk);
            repeat (2) begin
                @(negedge clk); clr_v = 1; clr_rec = lrec(K_STATE, 2'd0, S_PCIE_WRITE, 16'd0, 32'hE0C, 16'd0, 32'h80000000 | 32'h1FF, 256'd0);
                @(negedge clk); clr_v = 0;  repeat (10) @(negedge clk);
            end
        end
    endtask
    // ---------------- ABORT / keep-alive (logdma.md "Abort and keep-alive") ----------------
    integer a1, a2, p0, nt0, ka_t, nbusy_rd;  reg [511:0] pr;  reg mid, rd_busy;
    task wait_idle(input string what);
        integer w;
        begin
            w = 0;  do begin rd(12'h104, v); w = w + 1; end while (v[1] && w < 100);
            if (v[1]) fail($sformatf("%s: BUSY not cleared within ~1 us", what));
        end
    endtask
    task abort_tests;
        begin
            // 8: ABORT (with EN in the same write: ABORT wins) while a data TLP is on the stream
            clr_mode = 0;  nrec = 0;  have_off = 0;  gaps = 0;  last_tag = npush - 1;
            setup;
            rq_bp = 85;  pgap = 1;  p0 = npush;  ptarget = npush + 3000;
            repeat (1500) begin consume(4); @(negedge uclk); end
            @(posedge uclk); while (!(dma.st == 3'd3 && dma.t_n >= 2)) @(posedge uclk);
            nt0 = n_tlp;
            @(negedge uclk); req = 1; we = 1; addr = 12'h100 >> 2; wdata = 32'h5; mid = dma.sending;
            @(negedge uclk); req = 0; we = 0;
            if (!mid) fail("TB: the abort did not hit a TLP on the stream");
            wait_idle("abort");
            if (v[5:0] != 6'b010_100) fail($sformatf("STATUS %h after ABORT (want ABORTED, BME only)", v));
            if (n_tlp != nt0 + 1) fail($sformatf("%0d TLPs completed after the abort, want 1 (the one in flight)", n_tlp - nt0));
            nt0 = n_tlp;  repeat (2000) @(negedge uclk);
            if (n_tlp != nt0) fail("TLPs after the abort");
            rd(12'h130, v);  if (v != data_tx[31:0]) fail($sformatf("HEAD %0d after abort, data sent %0d", v, data_tx));
            rd(12'h144, v);  a1 = v;
            if (a1 == 0) fail("ABORT_RECS 0: nothing was discarded");
            rd(12'h100, v);  if (v[0]) fail("EN reads 1 after ABORT");
            wr(12'h100, 32'd1);  rd(12'h100, v);  if (v[0]) fail("EN set after ABORT without RESET");
            rd(12'h104, v);  if (v[1]) fail("EN write after ABORT made it BUSY");
            stat_h = data_tx;  consume(100000);                       // host takes the ring up to HEAD
            @(negedge uclk); rd_count = 1; @(negedge uclk); rd_count = 0; repeat (4) @(negedge uclk);
            pio_rec(pr);                                              // the FIFO is for the next reader (PIO)
            if (pr[159:128] != last_seq + a1 + 1) fail($sformatf("PIO seq %0d after abort, want %0d (+%0d discarded)", pr[159:128], last_seq + a1 + 1, a1));
            gaps = gaps + (pr[159:128] - last_seq - 1);  last_seq = pr[159:128];  last_tag = pr[255:224];  nrec = nrec + 1;
            // 10: restart after RESET (sticky bits and ABORT_RECS clear), keep-alive kept up by TAIL writes
            wr(12'h100, 32'd2);
            rd(12'h104, v);  if (v[5:4] != 0) fail("ABORTED / KA_EXPIRED not cleared by RESET");
            rd(12'h144, v);  if (v != 0) fail("ABORT_RECS not cleared by RESET");
            rq_bp = 30;
            setup;  wr(12'h108, 32'd1);                               // KA 1 ms
            for (i = 0; i < 60; i = i + 1) begin                      // 3 ms: a TAIL write every 50 us
                t0 = $time;
                while ($time - t0 < 50000) begin consume(16); repeat (8) @(negedge uclk); end
                wr(12'h12C, T[31:0]);  T_w = T;  tail_w = T;
            end
            rd(12'h104, v);  if (v[4]) fail("keep-alive expired although TAIL was written every 50 us");
            // 9: keep-alive expiry: the host goes silent (no TAIL writes, records still arriving)
            ptarget = npush + 300;  ka_t = $time;
            do begin repeat (250) @(negedge uclk); rd(12'h104, v); end while (!v[4] && $time - ka_t < 2000000);
            if (!v[4] || !v[5]) fail($sformatf("STATUS %h: no keep-alive abort", v));
            else if ($time - ka_t < 1000000 || $time - ka_t > 1100000) fail($sformatf("keep-alive fired after %0d ns, want 1..1.1 ms", $time - ka_t));
            wait_idle("keep-alive abort");
            if (v[0]) fail("EN still set after keep-alive expiry");
            rd(12'h144, v);  a2 = v;
            rd(12'h130, v);  stat_h = v;  consume(100000);
            // restart once more and drain everything; the seq gaps must be exactly the discarded records
            wr(12'h100, 32'd2);  setup;  wr(12'h108, 32'd200);
            t0 = $time;
            while (npush < ptarget || lg.n_wr_u != lg.n_rd || T < stat_h) begin
                consume(16); repeat (8) @(negedge uclk); if ($time - t0 > 2000000) break;
            end
            stop_and_check;
            $display("abort tests: ABORT mid-TLP discarded %0d, keep-alive abort discarded %0d, %0d records + 1 by PIO, seq gaps %0d, LOG_DROPS %0d",
                     a1, a2, nrec - 1, gaps, drops);
            if (gaps != a1 + a2 + drops) fail($sformatf("seq gaps %0d != discarded %0d + %0d + LOG_DROPS %0d", gaps, a1, a2, drops));
            if (nrec + a1 + a2 + drops != npush - p0) fail($sformatf("records %0d + discarded %0d + drops %0d != pushed %0d", nrec, a1 + a2, drops, npush - p0));
        end
    endtask
    task pio_rec(output reg [511:0] r);
        integer k;
        for (k = 0; k < 16; k = k + 1) begin
            @(negedge uclk); rd_data = 1; @(negedge uclk); rd_data = 0; @(negedge uclk); r[32*k +: 32] = log_rdata;
            repeat (3) @(negedge uclk);       // >= 5 cycles between register accesses, as on the bus
        end
    endtask

    // ======================= review additions =======================
    task fresh; begin clr_mode = 0; nrec = 0; have_off = 0; gaps = 0; last_tag = npush - 1; end endtask
    task setup2(input bit tailw, input bit en1);
        begin
            wr(12'h100, 32'd0);  wr(12'h100, 32'd2);
            wr(12'h10C, (NBLK << 16) | SHIFT);
            for (i = 0; i < NBLK; i = i + 1) begin wr(12'h110, i); wr(12'h114, tbl[i][31:0]); wr(12'h118, tbl[i][63:32]); end
            wr(12'h120, STAT[31:0]);  wr(12'h124, STAT[63:32]);
            wr(12'h128, 32'd1024);  wr(12'h11C, 32'd50);
            if (tailw) wr(12'h12C, 32'd0);
            T = 0; T_w = 0; tail_w = 0; data_tx = 0; stat_h = 0;  n_tlp0 = n_tlp;
            if (en1) wr(12'h100, 32'd1);
        end
    endtask
    task finish_session(input integer tmo_us);
        begin
            t0 = $time;
            while (npush < ptarget || lg.n_wr_u != lg.n_rd || T < stat_h) begin
                consume(16); repeat (8) @(negedge uclk); if ($time - t0 > tmo_us * 1000) begin fail("review: session did not drain"); break; end
            end
            stop_and_check;
        end
    endtask
    task expect_rd(input [11:0] a, input [31:0] want, input string what);
        begin rd(a, v);  if (v !== want) fail($sformatf("review: %s: %h reads %h, want %h", what, a, v, want)); end
    endtask
    integer rw, rn0, rd0, ra;  reg [31:0] rx, ry;  longint h0;  integer ri;
    task review_tests;
        begin
            // ---- R1: registers ----
            wr(12'h100, 32'd2);
            expect_rd(12'h104, 32'h4, "STATUS after RESET (bus master only)");
            wr(12'h10C, (0 << 16) | 5);        expect_rd(12'h10C, (1 << 16) | 12, "BLKCFG clamp low");
            wr(12'h10C, (100 << 16) | 31);     expect_rd(12'h10C, (64 << 16) | 30, "BLKCFG clamp high");
            wr(12'h10C, (65 << 16) | 11);      expect_rd(12'h10C, (64 << 16) | 12, "BLKCFG clamp 65 / 11");
            wr(12'h10C, 32'hFFFF_FFFF);        expect_rd(12'h10C, (64 << 16) | 30, "BLKCFG all ones");
            wr(12'h10C, (64 << 16) | 30);      expect_rd(12'h10C, (64 << 16) | 30, "BLKCFG 64 x 1 GB");
            wr(12'h11C, 32'd0);                expect_rd(12'h11C, 32'd1, "TIMEOUT 0 reads 1");
            wr(12'h11C, 32'hABCD_1234);        expect_rd(12'h11C, 32'h1234, "TIMEOUT 16 bits");
            wr(12'h108, 32'hFFFF_4321);        expect_rd(12'h108, 32'h4321, "KA_MS 16 bits");
            wr(12'h110, 32'hFFFF_FFFF);        expect_rd(12'h110, 32'd63, "TBL_IDX 6 bits");
            wr(12'h114, 32'h1357_9000);        expect_rd(12'h114, 32'h1357_9000, "TBL_LO");
            wr(12'h118, 32'h0000_00A5);        expect_rd(12'h118, 32'h0000_00A5, "TBL_HI");
            wr(12'h128, 32'hDEAD_BEEF);        expect_rd(12'h128, 32'hDEAD_BEEF, "STAT_THR");
            wr(12'h12C, 32'h0BAD_F00D);        expect_rd(12'h12C, 32'h0BAD_F00D, "TAIL");
            wr(12'h120, 32'h9000_0047);        expect_rd(12'h120, 32'h9000_0040, "STAT_LO (bits [2:0] read 0)");
            wr(12'h124, 32'h0000_0003);        expect_rd(12'h124, 32'h0000_0003, "STAT_HI");
            for (ri = 12'h148; ri < 12'h17C; ri = ri + 4) begin wr(ri, 32'hFFFF_FFFF); expect_rd(ri, 32'd0, "unused offset"); end
            wr(12'h130, 32'hFFFF_FFFF);  wr(12'h134, 32'hFFFF_FFFF);  wr(12'h138, 32'hFFFF_FFFF);  wr(12'h13C, 32'hFFFF_FFFF);
            wr(12'h140, 32'hFFFF_FFFF);  wr(12'h144, 32'hFFFF_FFFF);  wr(12'h17C, 32'd0);  wr(12'h104, 32'hFFFF_FFFF);
            expect_rd(12'h130, 32'd0, "HEAD_LO read only");   expect_rd(12'h134, 32'd0, "HEAD_HI read only");
            expect_rd(12'h138, 32'd0, "RECORDS read only");   expect_rd(12'h13C, 32'd0, "TLPS read only");
            expect_rd(12'h140, 32'd0, "STALLS read only");    expect_rd(12'h144, 32'd0, "ABORT_RECS read only");
            expect_rd(12'h17C, 32'h4C444D41, "LDMA_ID read only");
            expect_rd(12'h104, 32'h4, "STATUS read only");
            expect_rd(12'h180, 32'd0, "0x180 (outside the block)");  expect_rd(12'h0FC, 32'd0, "0x0FC (outside the block)");
            wr(12'h108, 32'd200);
            $display("review R1 registers done, %0d errors so far", err);

            // ---- R2: dead host: stop on a full ring, RESET refused while BUSY, ABORT frees it ----
            fresh;  rd0 = drops;  setup;  rq_bp = 30;  pgap = 1;  ptarget = npush + 400;
            repeat (8000) @(negedge uclk);                        // nobody consumes: 192 records fill the ring
            rd(12'h104, v);  if (v[3:0] != 4'b1111) fail($sformatf("review R2: STATUS %h with a full ring (want waiting, BME, BUSY, EN)", v));
            wr(12'h100, 32'd0);  repeat (400) @(negedge uclk);
            rd(12'h104, v);  if (v[1:0] != 2'b10) fail($sformatf("review R2: STATUS %h after EN = 0 on a full ring (want BUSY, EN 0)", v));
            if (!v[3]) fail($sformatf("review R2: STATUS %h: a stop waiting on a full ring must show STATUS[3]", v));
            rd(12'h130, rx);
            wr(12'h100, 32'd2);                                   // RESET while BUSY: ignored
            rd(12'h130, ry);  if (ry != rx || ry == 0) fail($sformatf("review R2: RESET while BUSY changed HEAD %0d -> %0d", rx, ry));
            rd(12'h104, v);  if (!v[1]) fail("review R2: RESET while BUSY cleared BUSY");
            nt0 = n_tlp;
            wr(12'h100, 32'd4);                                   // ABORT with EN = 0, BUSY = 1
            wait_idle("review R2: ABORT after a stuck stop");
            if (v[5:0] != 6'b010_100) fail($sformatf("review R2: STATUS %h after ABORT (want ABORTED, BME)", v));
            repeat (1000) @(negedge uclk);
            if (n_tlp > nt0 + 1) fail($sformatf("review R2: %0d TLPs after ABORT", n_tlp - nt0));
            rd(12'h144, v);  ra = v;  if (ra == 0 || ra > 8) fail($sformatf("review R2: ABORT_RECS %0d (the engine holds 1..8)", ra));
            rd(12'h130, v);  if (v != data_tx[31:0]) fail($sformatf("review R2: HEAD %0d, data sent %0d", v, data_tx));
            stat_h = data_tx;  consume(100000);
            wr(12'h100, 32'd2);
            expect_rd(12'h130, 32'd0, "R2 HEAD after RESET");  expect_rd(12'h104, 32'h4, "R2 STATUS after RESET");
            @(negedge uclk); rd_count = 1; @(negedge uclk); rd_count = 0; repeat (4) @(negedge uclk);
            pio_rec(pr);
            if (pr[159:128] != last_seq + ra + 1) fail($sformatf("review R2: PIO seq %0d after abort, want %0d", pr[159:128], last_seq + ra + 1));
            gaps = gaps + (pr[159:128] - last_seq - 1);  last_seq = pr[159:128];  last_tag = pr[255:224];  nrec = nrec + 1;
            // ---- R3: RESET, then a session that does not write TAIL (it still holds the old value) ----
            wr(12'h12C, 32'h0001_0000);                           // a previous session's tail
            wr(12'h100, 32'd2);
            expect_rd(12'h12C, 32'd0, "R3 TAIL after RESET");
            setup2(0, 1);  nt0 = n_tlp;
            repeat (4000) @(negedge uclk);
            rd(12'h104, v);
            if (n_tlp == nt0) fail($sformatf("review R3: no TLP in 16 us without a TAIL write after RESET (STATUS %h)", v));
            wr(12'h12C, 32'd0);
            finish_session(4000);
            if (gaps != ra + (drops - rd0)) fail($sformatf("review R2/R3: seq gaps %0d != ABORT_RECS %0d + drops %0d", gaps, ra, drops - rd0));
            $display("review R2/R3 done: ABORT_RECS %0d, seq gaps %0d, %0d errors so far", ra, gaps, err);

            // ---- R4: bus master off ----
            fresh;  rd0 = drops;  bme = 0;  setup;  nt0 = n_tlp;
            rd(12'h104, v);
            if (v[2:0] != 3'b011) fail($sformatf("review R4: STATUS %h with EN = 1 and bus master off (want EN, BUSY, BME 0)", v));
            pgap = 3;  ptarget = npush + 50;  repeat (4000) @(negedge uclk);
            if (n_tlp != nt0) fail("review R4: TLPs with bus master off");
            if (((lg.n_wr_u - lg.n_rd) & 16'hFFFF) != 50) fail($sformatf("review R4: %0d records in the FIFO with bus master off, want 50", (lg.n_wr_u - lg.n_rd) & 16'hFFFF));
            bme = 1;  pgap = 1;  ptarget = npush + 2000;
            repeat (1500) begin consume(4); @(negedge uclk); end
            bme = 0;  repeat (60) @(negedge uclk);  nt0 = n_tlp;
            repeat (1500) @(negedge uclk);
            if (n_tlp != nt0) fail($sformatf("review R4: %0d TLPs started after bus master went off", n_tlp - nt0));
            bme = 1;
            finish_session(4000);
            if (gaps != drops - rd0) fail($sformatf("review R4: seq gaps %0d, drops %0d", gaps, drops - rd0));
            // keep-alive still stops the card with bus master off
            fresh;  bme = 0;  setup;  wr(12'h108, 32'd1);  ka_t = $time;
            do begin repeat (250) @(negedge uclk); rd(12'h104, v); end while (!v[4] && $time - ka_t < 2000000);
            if (v[5:4] != 2'b11) fail($sformatf("review R4: STATUS %h, no keep-alive abort with bus master off", v));
            wait_idle("review R4: keep-alive abort with bus master off");
            bme = 1;  wr(12'h100, 32'd2);  wr(12'h108, 32'd200);
            $display("review R4 done, %0d errors so far", err);

            // ---- R5: keep-alive off; restart by setting EN ----
            fresh;  setup;  wr(12'h108, 32'd0);  ptarget = npush + 20;
            repeat (700000) @(negedge uclk);                      // 2.8 ms of silence
            rd(12'h104, v);  if (v[5:4] != 0) fail($sformatf("review R5: STATUS %h, abort with KA_MS = 0", v));
            finish_session(2000);
            setup;  wr(12'h108, 32'd1);  ka_t = $time;            // EN at ka_t (about); KA 1 ms written right after
            repeat (150000) @(negedge uclk);                      // 0.6 ms
            wr(12'h100, 32'd0);  wait_idle("review R5: stop");  wr(12'h100, 32'd1);  ka_t = $time;
            repeat (225000) @(negedge uclk);                      // 0.9 ms after the restart, 1.5 ms after the first EN
            rd(12'h104, v);  if (v[4]) fail("review R5: keep-alive not restarted by setting EN");
            do begin repeat (250) @(negedge uclk); rd(12'h104, v); end while (!v[4] && $time - ka_t < 2000000);
            if ($time - ka_t < 1000000 || $time - ka_t > 1100000) fail($sformatf("review R5: keep-alive %0d ns after EN was set again, want 1..1.1 ms", $time - ka_t));
            wait_idle("review R5");  wr(12'h100, 32'd2);  wr(12'h108, 32'd1);
            repeat (400000) @(negedge uclk);                      // 1.6 ms with EN = 0
            rd(12'h104, v);  if (v[5:4] != 0) fail($sformatf("review R5: STATUS %h: keep-alive abort with EN = 0", v));
            wr(12'h100, 32'd2);  wr(12'h108, 32'd200);
            $display("review R5 done, %0d errors so far", err);

            // ---- R6: head across 2^32 (preloaded), HEAD_LO latches HEAD_HI ----
            fresh;  rd0 = drops;  cnt_chk = 0;  setup;
            h0 = (64'h1_0000_0000 / R - 1) * R;                   // a multiple of R: block 0, offset 0
            @(negedge uclk);  dma.head = h0;  dma.rep = h0;  T = h0;  T_w = h0;  tail_w = h0;  data_tx = h0;  stat_h = h0;
            wr(12'h12C, h0[31:0]);
            rd(12'h130, rx);  if (rx != h0[31:0]) fail("review R6: preload");
            pgap = 1;  ptarget = npush + 700;                     // 44.8 KB: across 2^32 after 16 KB
            t0 = $time;
            while (npush < ptarget || lg.n_wr_u != lg.n_rd || T < stat_h) begin
                consume(16); repeat (8) @(negedge uclk); if ($time - t0 > 4000000) begin fail("review R6: did not drain"); break; end
            end
            rd(12'h134, ry);  if (ry != 0) fail($sformatf("review R6: HEAD_HI %0d without a new HEAD_LO read (latched 0 before the wrap)", ry));
            stop_and_check;                                       // HEAD_LO / HI = the final head (HI = 1)
            if (stat_h <= 64'h1_0000_0000) fail("review R6: head did not cross 2^32");
            if (gaps != drops - rd0) fail("review R6: gaps");
            cnt_chk = 1;
            $display("review R6 done: head %0d, %0d errors so far", stat_h, err);

            // ---- R7: 64 blocks of 4 KB (block index wraps 63 -> 0) ----
            fresh;  rd0 = drops;  NBLK = 64;  SHIFT = 12;  R = 64 * 4096;
            for (ri = 0; ri < 64; ri = ri + 1) tbl[ri] = (64'h1_0000_0000 * (ri % 3)) + 64'h4000_0000 + ((ri * 37) % 64) * 8192;
            setup;  pgap = 1;  ptarget = npush + 9000;            // 576 KB: 2.2 passes
            finish_session(20000);
            if (gaps != drops - rd0) fail("review R7: gaps");
            if (data_tx != 64 * (nrec)) fail($sformatf("review R7: %0d records, %0d bytes", nrec, data_tx));
            $display("review R7 done: %0d records over 64 blocks, drops %0d, %0d errors so far", nrec, drops - rd0, err);

            // ---- R8: a geometry above 1 GB is flow-controlled on 1 GB; block change at a 1 GB block end ----
            fresh;  rd0 = drops;  cnt_chk = 0;  NBLK = 64;  SHIFT = 30;  R = 64'd64 << 30;
            for (ri = 0; ri < 64; ri = ri + 1) tbl[ri] = 64'h10_0000_0000 + (64'd63 - ri) * 64'h4000_0000;
            setup;
            h0 = 64'h4000_0000 - 128;
            @(negedge uclk);  dma.head = h0;  dma.rep = h0;  dma.boff = h0[30:0];  T = h0;  T_w = h0;  data_tx = h0;  stat_h = h0;  tail_w = 0;
            pgap = 1;  ptarget = npush + 10;
            repeat (3000) @(negedge uclk);
            if (data_tx != 64'h4000_0000) fail($sformatf("review R8: %0d bytes written with H - T at 1 GB - 128 (want exactly 128 more)", data_tx - h0));
            rd(12'h104, v);  if (!v[3]) fail("review R8: not waiting for ring space at H - T = 1 GB");
            wr(12'h12C, 32'd64);  repeat (2000) @(negedge uclk);
            $display("NOTE R8: with 64 bytes of ring space and 4+ records waiting, %0d bytes were written (the engine waits for room for its whole batch)", data_tx - 64'h4000_0000);
            if (data_tx > 64'h4000_0040) fail($sformatf("review R8: overwrite: %0d bytes written with 64 bytes of space", data_tx - 64'h4000_0000));
            wr(12'h12C, 32'd256);  repeat (2000) @(negedge uclk);
            if (data_tx != 64'h4000_0100) fail($sformatf("review R8: %0d bytes written with TAIL = 256 (want 256)", data_tx - 64'h4000_0000));
            finish_session(4000);                                 // consume() returns the tail: the rest flows
            if (nrec != 10) fail($sformatf("review R8: %0d records, want 10", nrec));
            cnt_chk = 1;  NBLK = 3;  SHIFT = 12;  R = 12288;
            tbl[0] = 64'h0000_0001_0000_3000; tbl[1] = 64'h0000_0000_0008_0000; tbl[2] = 64'h0000_0002_0000_7000;
            $display("review R8 done, %0d errors so far", err);

            // ---- R9: link reset (user_reset) in the middle of a data TLP, several times ----
            for (rw = 0; rw < 8; rw = rw + 1) begin
                fresh;  rd0 = drops;  setup;  rq_bp = 85;  pgap = 1;  ptarget = npush + 700;
                repeat (1500) begin consume(4); @(negedge uclk); end
                @(posedge uclk); while (!(dma.st == 3'd3 && dma.t_n >= 2 && dma.wi[0] == rw[0])) @(posedge uclk);
                @(negedge uclk); lrst = 1;  repeat (3) @(negedge uclk);  lrst = 0;  @(negedge uclk);
                rn0 = dma.wi;
                if (rq_tvalid) fail("review R9: rq_tvalid after the link reset");
                expect_rd(12'h104, 32'h4, "R9 STATUS after a link reset");
                expect_rd(12'h130, 32'd0, "R9 HEAD after a link reset");
                expect_rd(12'h100, 32'd0, "R9 CTRL after a link reset");
                expect_rd(12'h10C, (1 << 16) | 21, "R9 BLKCFG after a link reset (reset value)");
                repeat (500) @(negedge uclk);  if (rq_tvalid) fail("review R9: a TLP after the link reset");
                consume(100000);                                  // the host has what was written back before the reset
                rq_bp = 30;  ri = err;
                setup;
                finish_session(8000);
                if (last_tag != npush - 1) fail("review R9: records after the link reset missing");
                $display("review R9 pass %0d: payload word index left at %0d by the reset; next session: %0d records, %0d new errors", rw, rn0, nrec, err - ri);
            end
            // ---- R10: LOG_CLEAR with a backlog in the FIFO while the host resumes ----
            fresh;  clr_mode = 1;  n_clr = 0;  setup;  rq_bp = 30;  pgap = 1;  ptarget = npush + 600;
            r10_np = ptarget;  r10_pre = 0;  r10_post = 0;
            ri = 0;  while (npush < ptarget && ri < 40000) begin @(negedge uclk); ri = ri + 1; end
            repeat (3000) @(negedge uclk);                        // host stalled: ring full, engine full, the rest in the FIFO
            if (npush != ptarget) fail("review R10: TB could not push the backlog");
            r10_tx = data_tx / 64;
            @(negedge uclk); clear = 1; @(negedge uclk); clear = 0;
            repeat (20) @(negedge clk);
            @(negedge clk); clr_v = 1; clr_rec = lrec(K_STATE, 2'd0, S_PCIE_WRITE, 16'd0, 32'hE0C, 16'd0, 32'h80000000 | 32'h1FF, 256'd0);
            @(negedge clk); clr_v = 0;  repeat (10) @(negedge clk);
            ptarget = npush + 100;                                // records after the clear
            finish_session(8000);
            $display("review R10: %0d records were in the ring at the clear; %0d pre-clear records delivered in all, %0d LOG_CLEAR record(s), %0d post-clear records, LOG_DROPS %0d",
                     r10_tx, r10_pre, n_clr, r10_post, drops);
            if (n_clr != 1) fail($sformatf("review R10: %0d LOG_CLEAR records", n_clr));
            if (r10_post != 100) fail($sformatf("review R10: %0d of the 100 records after the clear delivered", r10_post));
            if (r10_pre < r10_tx || r10_pre > r10_tx + 8) fail($sformatf("review R10: %0d pre-clear records delivered; %0d were in the ring and the engine holds at most 8", r10_pre, r10_tx));
            clr_mode = 0;  r10_np = 0;
        end
    endtask
    initial begin
        repeat (20) @(negedge clk); rst = 0; repeat (40) @(negedge clk);
        rd(12'h17C, v);  if (v != 32'h4C444D41) fail("LDMA_ID");
        rd(12'h108, v);  if (v != 200) fail("KA_MS reset not 200");
        for (phase = 0; phase < 2; phase = phase + 1) begin
            mps = (phase == 0) ? 2'd1 : 2'd0;
            nrec = 0; have_off = 0; last_tag = -1; gaps = 0;
            setup;
            rd(12'h104, v);  if (v[2:0] != 3'b111) fail($sformatf("STATUS %h after enable", v));
            // 1: steady flow, many ring passes, random RQ backpressure
            rq_bp = 30;  pgap = 3;  ptarget = npush + 3000;
            run_until(3000, 2000);
            if (nrec != 3000 || drops != 0) fail($sformatf("steady: %0d records, %0d drops", nrec, drops));
            // EN stop / restart every 80 cycles while records flow (EN = 0 drains, EN = 1 resumes): no loss,
            // no duplicate, seq contiguous (check_rec), every record still delivered
            pgap = 2;  ptarget = npush + 1500;  nbusy_rd = 0;
            for (i = 0; i < 200; i = i + 1) begin
                t0 = $time;  wr(12'h100, i % 2);
                if (i % 2 == 0) begin                 // a LOG_DATA read right after EN = 0: 0 and no pop while BUSY
                    @(negedge uclk); rd_data = 1; rd_busy = dma.busy; @(negedge uclk); rd_data = 0; @(negedge uclk);
                    if (rd_busy) begin nbusy_rd = nbusy_rd + 1; if (log_rdata != 0) fail("LOG_DATA not 0 right after EN = 0 (BUSY)"); end
                end
                consume(8);
                while ($time - t0 < 80 * 4) @(negedge uclk);
            end
            if (nbusy_rd < 50) fail($sformatf("only %0d of the 100 reads after EN = 0 hit BUSY", nbusy_rd));
            wr(12'h100, 32'd1);
            run_until(4500, 2000);
            if (nrec != 4500 || drops != 0) fail($sformatf("EN stop/restart: %0d records, %0d drops", nrec, drops));
            // LOG_DATA returns 0 while EN, with records waiting in the FIFO (host paused)
            pgap = 0;  ptarget = npush + 300;  repeat (3000) @(negedge uclk);
            @(negedge uclk); rd_count = 1; @(negedge uclk); rd_count = 0;
            @(negedge uclk); rd_data = 1; @(negedge uclk); rd_data = 0; @(negedge uclk);
            if (log_rdata != 0) fail("LOG_DATA not 0 while EN");
            // 2: host stalled, FIFO overflows
            ptarget = npush + 6000;
            repeat (20000) @(negedge uclk);
            rd(12'h104, v);  if (!v[3]) fail("STATUS[3] (waiting for ring space) not set while stalled");
            rd(12'h140, v);  if (v == 0) fail("STALLS 0 after a stall");
            if (drops == 0) fail("no drops with the host stalled");
            // EN = 0 with the ring full: BUSY stays (records in the engine), PIO must still not read
            wr(12'h100, 32'd0);
            rd(12'h104, v);  if (v[0] || !v[1]) fail($sformatf("STATUS %h after EN = 0 with a full ring (want EN 0, BUSY 1)", v));
            @(negedge uclk); rd_count = 1; @(negedge uclk); rd_count = 0;
            @(negedge uclk); rd_data = 1; @(negedge uclk); rd_data = 0; @(negedge uclk);
            if (log_rdata != 0) fail("LOG_DATA not 0 while BUSY (EN = 0)");
            wr(12'h100, 32'd1);
            run_until(10800, 4000);
            // the drops are the last pushes of the burst: their seq gap shows at the next record
            pgap = 3;  ptarget = npush + 10;
            run_until(10810, 1000);
            $display("phase %0d (MPS %0d): %0d records, LOG_DROPS %0d, seq gaps %0d, %0d TLPs, %0d head writebacks",
                     phase, mps ? 256 : 128, nrec, drops, gaps, n_tlp, n_stat);
            if (gaps != drops) fail($sformatf("seq gaps %0d != LOG_DROPS %0d", gaps, drops));
            if (nrec + drops != 10810) fail($sformatf("received %0d + dropped %0d != pushed 10810", nrec, drops));
            // 3: stop (drain), HEAD, then PIO continues at the next seq
            stop_and_check;
            ptarget = npush + 3;  repeat (2000) @(negedge uclk);
            begin : pio
                reg [511:0] r;  integer k;
                @(negedge uclk); rd_count = 1; @(negedge uclk); rd_count = 0; @(negedge uclk);
                if (log_rdata != 3) fail($sformatf("LOG_COUNT %0d after stop, want 3", log_rdata));
                pio_rec(r);
                if (r[159:128] != last_seq + 1) fail($sformatf("PIO seq %0d, want %0d", r[159:128], last_seq + 1));
                if (r[255:224] != last_tag + 1) fail("PIO record is not the next one");
                for (k = 0; k < 2; k = k + 1) pio_rec(r);   // drain the other two by PIO
            end
            // reset the ex_log drop counter between phases with two back-to-back LOG_CLEARs, in PIO mode:
            // the two LOG_CLEAR records come out, the second marker never does
            double_clear;  repeat (200) @(negedge uclk);
            begin : drain_pio
                reg [511:0] r;  integer k;
                @(negedge uclk); rd_count = 1; @(negedge uclk); rd_count = 0; @(negedge uclk);
                if (log_rdata != 2) fail($sformatf("LOG_COUNT %0d after two LOG_CLEARs, want 2", log_rdata));
                for (k = 0; k < 2; k = k + 1) begin
                    pio_rec(r);
                    if (r[79:72] == 8'hFF) fail("PIO read a LOG_CLEAR marker");
                    else if (r[79:72] != K_STATE || r[111:96] != S_PCIE_WRITE) fail("PIO: not the LOG_CLEAR record");
                end
                pio_rec(r);  if (r != 0) fail("PIO: a third record after two LOG_CLEARs");
            end
            last_seq = last_seq + 2; last_tag = npush - 1;
        end
        // 4: LOG_CLEAR while the DMA runs
        mps = 2'd1;  nrec = 0;  clr_mode = 1;  n_clr = 0;  last_tag = npush - 1;
        setup;
        pgap = 1;  ptarget = npush + 2000;
        repeat (3000) begin consume(4); @(negedge uclk); end
        double_clear;
        t0 = $time;
        while (npush < ptarget || lg.n_wr_u != lg.n_rd || T < stat_h) begin
            consume(16); repeat (8) @(negedge uclk); if ($time - t0 > 2000000) break;
        end
        stop_and_check;
        if (n_clr != 2) fail($sformatf("%0d LOG_CLEAR records in the ring, want 2", n_clr));
        $display("phase 2 (two LOG_CLEARs during DMA): %0d records incl. the LOG_CLEAR records, last tag %0d of %0d", nrec, last_tag, npush - 1);
        if (last_tag != npush - 1) fail("records after the clear missing");
        abort_tests;
        review_tests;
        if (!err) $display("PASS logdma: MPS 256 and 128, wrap, EN stop/restart every 80 cycles, backpressure drops, PIO off while BUSY, drain/stop, PIO fallback, back-to-back LOG_CLEARs, ABORT mid-TLP, keep-alive, restart after abort, review R1-R10");
        $finish;
    end
    initial begin #120ms; $display("FAIL timeout"); $finish; end
endmodule
