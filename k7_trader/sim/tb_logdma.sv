// Testbench for the k7_trader log DMA (ku5p_exchange/doc/logdma.md): tr_log (core side fed with
// numbered records) + tr_logdma, the TLP stream into a host memory model, and a host-style
// consumer that follows the polling contract (head writeback, TAIL, stop / drain).
// Checks: every record arrives once, in log_seq order and intact; head writebacks are multiples
// of 64 and only cover written data; TLPs are MWr, <= MPS, never across an MPS boundary or a
// block; 3DW and 4DW addresses; MPS 128 and 256; ring wrap over non-contiguous blocks; a slow
// host fills the ring -> engine stalls -> FIFO drops counted in LOG_DROPS, equal to the log_seq
// gaps, never an overwritten record; TIMEOUT 1 with a trickle (partial batches, whole records);
// EN = 0 drains and the PIO reader continues without a gap;
// LOG_DATA reads 0 and pops nothing in DMA mode; LOG_CLEAR during DMA; RESET ignored while BUSY;
// bus master off holds the engine; LDMA_ID; ABORT in the middle of a TLP (finished, nothing after,
// held records counted = gaps, EN blocked until RESET); keep-alive (no false expiry, expiry ~1 ms
// after the last TAIL write); restart after an abort; a head across 2^32 (sim-only preload): HEAD_LO
// latches HEAD_HI, the writeback and the consumer carry.
// Run: sim/run_logdma.sh
`timescale 1ns/1ps
module tb_logdma;
  reg tx_clk = 0, uclk = 0;
  always #3.2 tx_clk = ~tx_clk;      // 156.25 MHz core clock
  always #2.0 uclk = ~uclk;          // 250 MHz PCIe user clock
  reg tx_rst = 1, urst = 1;

  // ---------------- DUT: tr_log + tr_logdma ----------------
  reg  [1:0]    push = 0;
  reg  [1025:0] rec = 0;
  wire [1:0]    room;
  reg           clr_v = 0;
  reg  [511:0]  clr_rec = 0;
  wire          clr_busy;
  wire [31:0]   drops, seq_last, u_seq, u_drops, log_rdata, ld_rdata;
  reg           req = 0, we = 0;
  reg  [11:2]   addr = 0;
  reg  [31:0]   wdata = 0;
  wire          ld_mode, ld_ready, ld_take;
  wire [511:0]  ld_data;
  wire [63:0]   tx_tdata;  wire [7:0] tx_tkeep;  wire tx_tlast, tx_tvalid;
  reg           tx_tready = 0;
  reg           bme = 1;
  reg  [2:0]    mps = 3'd0;

  wire rd_count = req & ~we & (addr == 10'h380);      // 0xE00
  wire rd_data  = req & ~we & (addr == 10'h381);      // 0xE04
  wire u_clear  = req & we & (addr == 10'h383) & wdata[31];

  tr_log #(.NS(2), .STAMP(2'b00)) lg (
    .clk(tx_clk), .rst(tx_rst), .now_ns(64'd0), .push(push), .rec(rec), .room(room),
    .kind_en(9'h1FF), .clr_v(clr_v), .clr_rec(clr_rec), .clr_busy(clr_busy), .drops(drops), .seq_last(seq_last),
    .uclk(uclk), .urst(urst), .rd_count(rd_count), .rd_data(rd_data), .clear(u_clear), .rdata(log_rdata),
    .u_seq(u_seq), .u_drops(u_drops),
    .dma_mode(ld_mode), .dma_ready(ld_ready), .dma_data(ld_data), .dma_take(ld_take));

  tr_logdma dut (
    .clk(uclk), .rst(urst), .req(req), .we(we), .addr(addr), .wdata(wdata), .rdata(ld_rdata),
    .requester_id(16'h0200), .bus_master_en(bme), .cfg_mps(mps),
    .rec_ready(ld_ready), .rec_data(ld_data), .rec_take(ld_take), .dma_mode(ld_mode),
    .tx_tdata(tx_tdata), .tx_tkeep(tx_tkeep), .tx_tlast(tx_tlast), .tx_tvalid(tx_tvalid), .tx_tready(tx_tready));

  // read mux as in top.v (registered select, data valid the cycle after req)
  reg sel_ld = 0;
  always @(posedge uclk) if (req) sel_ld <= (addr[11:7] == 5'b00010);
  wire [31:0] rdata = sel_ld ? ld_rdata : log_rdata;

  int errors = 0;
  task automatic fail(input string s);
    $display("ERROR: %s (t=%0t)", s, $time);
    errors++;
  endtask

  // ---------------- register access (uclk) ----------------
  task automatic wr(input [11:0] a, input [31:0] v);
    @(posedge uclk); req <= 1; we <= 1; addr <= a[11:2]; wdata <= v;
    @(posedge uclk); req <= 0; we <= 0;
    repeat (2) @(posedge uclk);
  endtask
  task automatic rd(input [11:0] a, output [31:0] v);
    @(posedge uclk); req <= 1; we <= 0; addr <= a[11:2];
    @(posedge uclk); req <= 0;
    #0.1 v = rdata;
    repeat (2) @(posedge uclk);
  endtask
  localparam [11:0] L_CTRL = 12'h100, L_STATUS = 12'h104, L_BLKCFG = 12'h10C, L_IDX = 12'h110,
                    L_TLO = 12'h114, L_THI = 12'h118, L_TIMEOUT = 12'h11C, L_SLO = 12'h120,
                    L_SHI = 12'h124, L_THR = 12'h128, L_TAIL = 12'h12C, L_HLO = 12'h130,
                    L_HHI = 12'h134, L_RECS = 12'h138, L_TLPS = 12'h13C, L_STALLS = 12'h140,
                    L_ID = 12'h17C, L_KA = 12'h108, L_ABREC = 12'h144;

  // ---------------- memory model fed by the TLP stream ----------------
  byte unsigned mem [longint unsigned];
  longint unsigned tlps = 0;
  int ready_pct = 90;
  always @(posedge uclk) tx_tready <= ($urandom % 100) < ready_pct;
  longint unsigned stat_addr;
  longint unsigned last_wb = 0;       // last head written back
  longint unsigned written_hi = 0;    // ring bytes written so far (counted in TLP payload order)

  reg [31:0] h0, h1;
  int beat = 0, dws_left, len_dw;
  longint unsigned taddr, waddr;
  bit four;
  task automatic put_dw(input [31:0] d);
    if (dws_left <= 0) fail("TLP payload longer than its length");
    mem[waddr] = d[31:24]; mem[waddr+1] = d[23:16]; mem[waddr+2] = d[15:8]; mem[waddr+3] = d[7:0];
    waddr += 4; dws_left--;
  endtask
  always @(posedge uclk) if (tx_tvalid && tx_tready) begin
    if (beat == 0) begin
      h0 = tx_tdata[31:0]; h1 = tx_tdata[63:32];
      four = h0[29];
      len_dw = h0[9:0];
      dws_left = len_dw;
      if (h0[31:30] != 2'b01 || h0[28:24] != 0) fail($sformatf("not an MWr: %h", h0));
      if (h1[7:0] != 8'hFF || h1[31:16] != 16'h0200) fail($sformatf("DW1 %h", h1));
      if (len_dw == 0 || len_dw > (mps == 0 ? 32 : 64)) fail($sformatf("length %0d DW > MPS", len_dw));
    end else if (beat == 1) begin
      if (four) begin
        taddr = {tx_tdata[31:0], tx_tdata[63:32]};
        if (taddr[63:32] == 0) fail("4DW header below 4 GB");
      end else begin
        taddr = tx_tdata[31:0];
      end
      waddr = taddr;
      if (taddr != stat_addr) begin
        automatic int m = (mps == 0) ? 128 : 256;
        if ((taddr % m) + len_dw * 4 > m) fail($sformatf("TLP at %h, %0d DW crosses an MPS boundary", taddr, len_dw));
        if (len_dw % 16 != 0) fail($sformatf("data TLP of %0d DW: not whole records", len_dw));
      end else if (len_dw != 2) fail("head writeback is not 8 bytes");
      if (!four) put_dw(tx_tdata[63:32]);
    end else begin
      put_dw(tx_tdata[31:0]);
      if (tx_tkeep[4]) put_dw(tx_tdata[63:32]);
    end
    beat++;
    if (tx_tlast) begin
      if (dws_left != 0) fail($sformatf("TLP payload short by %0d DW", dws_left));
      beat = 0; tlps++;
      if (taddr == stat_addr) begin
        automatic longint unsigned h = 0;
        for (int i = 0; i < 8; i++) h |= longint'(mem[stat_addr + i]) << (8 * i);
        if (h % 64 != 0) fail($sformatf("head writeback %0d is not a multiple of 64", h));
        if (h < last_wb) fail("head writeback went backwards");
        if (h > written_hi) fail($sformatf("head writeback %0d ahead of the data written (%0d)", h, written_hi));
        last_wb = h;
      end else written_hi += len_dw * 4;
    end
  end

  // ---------------- record source (core clock) ----------------
  // Record k: ts = k, kind 0x01, aux = k, msg word i = ~k ^ (i * 0x11111111) (distinct words, so a swap
  // of tr_log's FIFO quarters or of words within one shows). tr_log fills component and seq.
  int gen_target = 0, gen_n = 0, gen_gap = 0, gap_cnt = 0;
  always @(posedge tx_clk) begin
    push <= 0;
    if (gap_cnt > 0) gap_cnt <= gap_cnt - 1;
    else if (gen_n < gen_target && room[0] && !push[0]) begin
      reg [511:0] r;
      r = 0;
      r[63:0] = gen_n;  r[79:72] = 8'h01;  r[255:224] = gen_n;
      for (int i = 0; i < 8; i++) r[256 + 32 * i +: 32] = ~gen_n ^ (i * 32'h11111111);
      rec[512:0] <= {1'b0, r};
      push <= 2'b01;
      gen_n <= gen_n + 1;
      gap_cnt <= gen_gap;
    end
  end

  // ---------------- host model ----------------
  int nblk, shift;
  longint unsigned blk[64];
  longint unsigned ring, tail = 0, tail_wr = 0;
  // expected stream state
  longint unsigned got = 0, gaps_lost = 0, clear_seen = 0, cleared = 0;
  int last_seq = -1, last_k = -1;
  int host_delay = 0;                  // uclk cycles per record (slow host)

  function automatic [511:0] ring_rec(input longint unsigned off);
    reg [511:0] r;
    longint unsigned o = off % ring;
    longint unsigned a = blk[o >> shift] + (o & ((64'd1 << shift) - 1));
    for (int i = 0; i < 64; i++) begin
      if (!mem.exists(a + i)) return 'x;
      r[8 * i +: 8] = mem[a + i];
    end
    return r;
  endfunction

  // checks one record (from the ring or PIO) against the stream so far
  task automatic check_rec(input [511:0] r, input string src);
    int seq = r[159:128], k = r[63:0];
    got++;
    if (r[71:64] != 8'd2) fail($sformatf("%s: component %0d", src, r[71:64]));
    if (r[79:72] == 8'h20 && r[111:96] == 16'h0100) begin            // the LOG_CLEAR record
      if (r[191:160] != 32'hE0C || !r[255]) fail($sformatf("%s: unexpected register-write record", src));
      clear_seen++;
      if (last_seq >= 0) cleared += seq - last_seq - 1;    // the gap the LOG_CLEAR explains
      last_seq = seq;
      return;
    end
    if (r[79:72] != 8'h01) begin fail($sformatf("%s: kind %h", src, r[79:72])); return; end
    if (r[255:224] != k) fail($sformatf("%s: record %0d aux %0d", src, k, r[255:224]));
    for (int i = 0; i < 8; i++)
      if (r[256 + 32 * i +: 32] != (~k ^ (i * 32'h11111111))) begin fail($sformatf("%s: record %0d payload word %0d", src, k, i)); break; end
    if (last_k >= 0 && k <= last_k) fail($sformatf("%s: record %0d after %0d (duplicate / out of order)", src, k, last_k));
    if (last_seq >= 0 && seq != last_seq + 1) begin
      if (seq <= last_seq) fail($sformatf("%s: seq %0d after %0d", src, seq, last_seq));
      else gaps_lost += seq - last_seq - 1;
    end
    last_seq = seq;  last_k = k;
  endtask

  task automatic setup(input int nb, input int sh, input longint unsigned base, input longint unsigned stride,
                       input int thr, input int tmo);
    reg [31:0] v;
    nblk = nb; shift = sh; ring = longint'(nb) << sh;
    stat_addr = base - 4096;
    last_wb = 0; written_hi = 0; tail = 0; tail_wr = 0;
    wr(L_CTRL, 32'h2);                                  // RESET (EN = 0, idle)
    rd(L_HLO, v); if (v != 0) fail("HEAD not 0 after RESET");
    rd(L_TAIL, v); if (v != 0) fail("TAIL not 0 after RESET");
    wr(L_BLKCFG, (nb << 16) | sh);
    for (int i = 0; i < nb; i++) begin
      blk[i] = base + i * stride;
      wr(L_IDX, i); wr(L_TLO, blk[i][31:0]); wr(L_THI, blk[i][63:32]);
    end
    wr(L_SLO, stat_addr[31:0]); wr(L_SHI, stat_addr[63:32]);
    wr(L_THR, thr); wr(L_TIMEOUT, tmo); wr(L_KA, 200); tail_wr_reg(0);
  endtask

  function automatic longint unsigned wb_head();
    longint unsigned h = 0;
    for (int i = 0; i < 8; i++) h |= longint'(mem.exists(stat_addr + i) ? mem[stat_addr + i] : 0) << (8 * i);
    return h;
  endfunction

  // consumes what the last head writeback covers; returns the number of records
  // every TAIL write is also the keep-alive
  realtime t_ka = 0;
  bit host_ka = 1;                       // the host keeps the card alive while it polls
  task automatic tail_wr_reg(input longint unsigned t);
    wr(L_TAIL, t[31:0]);  tail_wr = t;  t_ka = $realtime;
  endtask

  task automatic consume(output int n);
    longint unsigned h = wb_head();
    n = 0;
    while (tail < h) begin
      reg [511:0] r = ring_rec(tail);
      if ($isunknown(r)) begin fail($sformatf("ring byte %0d below head %0d never written", tail, h)); tail = h; break; end
      check_rec(r, "dma");
      tail += 64; n++;
      if (host_delay) repeat (host_delay) @(posedge uclk);
      if (tail - tail_wr >= ring / 8) tail_wr_reg(tail);
    end
    if (tail != tail_wr || (host_ka && $realtime - t_ka > 200us)) tail_wr_reg(tail);
  endtask

  task automatic consume_to(input longint unsigned h);
    while (tail < h) begin
      reg [511:0] r = ring_rec(tail);
      if ($isunknown(r)) begin fail($sformatf("ring byte %0d below LDMA_HEAD %0d never written", tail, h)); return; end
      check_rec(r, "dma");
      tail += 64;
    end
  endtask
  task automatic rd_head(output longint unsigned h);
    reg [31:0] lo, hi;
    rd(L_HLO, lo); rd(L_HHI, hi); h = {hi, lo};
  endtask

  // consume until `cond` (polled) holds and nothing new arrives
  task automatic run_until_records(input longint unsigned want, input int max_us);
    int n;
    for (int t = 0; t < max_us * 10 && got < want; t++) begin
      consume(n);
      if (n == 0) repeat (25) @(posedge uclk);            // 100 ns poll interval
    end
  endtask

  // EN = 0, keep returning tail until BUSY = 0, consume to the final head
  task automatic stop_dma();
    wr(L_CTRL, 0);
    finish_stop();
  endtask
  // after EN = 0: keep consuming until BUSY = 0, then consume the final head
  task automatic finish_stop();
    reg [31:0] v; int n;
    for (int i = 0; i < 20000; i++) begin
      consume(n);
      rd(L_STATUS, v);
      if (!v[1]) break;
    end
    if (v[1]) fail("BUSY did not clear after EN = 0");
    consume(n);
    begin
      reg [31:0] lo, hi;
      rd(L_HLO, lo); rd(L_HHI, hi);
      if ({hi, lo} != wb_head()) fail($sformatf("HEAD %0d != last writeback %0d after stop", {hi, lo}, wb_head()));
      if ({hi, lo} != tail) fail("final head not consumed");
    end
  endtask

  // PIO drain (v1) of whatever is in the FIFO
  task automatic pio_drain();
    reg [31:0] n, w;
    forever begin
      rd(12'hE00, n);
      if (n == 0) break;
      for (int r = 0; r < n; r++) begin
        reg [511:0] x;
        for (int i = 0; i < 16; i++) begin rd(12'hE04, w); x[32 * i +: 32] = w; end
        check_rec(x, "pio");
      end
    end
  endtask

  task automatic wait_gen();
    while (gen_n < gen_target) @(posedge tx_clk);
    repeat (200) @(posedge tx_clk);
  endtask

  // two LOG_CLEAR writes back to back: the drain ends at the first marker; the second marker must
  // not reach the reader (tr_log drops a marker at the head outside a drain)
  task automatic log_clear2();
    wr(12'hE0C, 32'h800001FF);
    wr(12'hE0C, 32'h800001FF);
    repeat (20) @(posedge tx_clk);
    for (int c = 0; c < 2; c++) begin
      @(posedge tx_clk);
      clr_v <= 1;
      clr_rec <= {256'd0, 32'h800001FF, 16'd0, 16'd0, 32'hE0C, 32'd0, 16'd0, 16'h0100, 8'd0, 8'd0, 8'h20, 8'd2, 64'd0};
      @(posedge tx_clk); clr_v <= 0;
      while (clr_busy) @(posedge tx_clk);
    end
  endtask
  task automatic log_clear();
    // the user side starts draining at once; the core side gets the write a little later
    wr(12'hE0C, 32'h800001FF);
    repeat (20) @(posedge tx_clk);
    @(posedge tx_clk);
    clr_v <= 1;
    clr_rec <= {256'd0, 32'h800001FF, 16'd0, 16'd0, 32'hE0C, 32'd0, 16'd0, 16'h0100, 8'd0, 8'd0, 8'h20, 8'd2, 64'd0};
    @(posedge tx_clk); clr_v <= 0;
    while (clr_busy) @(posedge tx_clk);
  endtask

  // ---------------- test ----------------
  reg [31:0] v, v2;
  int n;
  longint unsigned d0;
  initial begin
    repeat (20) @(posedge tx_clk);
    tx_rst = 0; urst = 0;
    repeat (50) @(posedge uclk);

    rd(L_ID, v); if (v != 32'h4C444D41) fail($sformatf("LDMA_ID %h", v));
    rd(L_STATUS, v); if (v[1:0] != 0 || !v[2]) fail($sformatf("STATUS after reset %h", v));
    rd(L_KA, v); if (v != 200) fail($sformatf("LDMA_KA_MS reset value %0d", v));

    // ---- 1: three 4 KB blocks (non-contiguous, 3DW), MPS 128, steady source ----
    $display("== 1: 3 x 4 KB ring, MPS 128, 3DW");
    mps = 3'd0;
    setup(3, 12, 64'h0010_0000, 64'h0003_0000, 1024, 250);
    wr(L_CTRL, 1);
    rd(L_STATUS, v); if (v[1:0] != 2'b11) fail($sformatf("STATUS with EN %h", v));
    gen_gap = 2; gen_target = 3000;
    // a PIO LOG_DATA read in DMA mode returns 0 and pops nothing
    repeat (500) @(posedge uclk);
    rd(12'hE04, v); if (v != 0) fail($sformatf("LOG_DATA in DMA mode read %h", v));
    run_until_records(3000, 400);
    if (got != 3000) fail($sformatf("test 1: %0d of 3000 records", got));
    rd(L_RECS, v); if (v != 3000) fail($sformatf("LDMA_RECORDS %0d", v));
    if (wb_head() != 3000 * 64) fail($sformatf("head %0d", wb_head()));

    // ---- 2: EN = 0 while records flow: drain, then PIO continues without a gap ----
    $display("== 2: stop while records flow, PIO takes over");
    gen_gap = 4; gen_target = 4000;
    run_until_records(3300, 200);
    stop_dma();
    rd(12'hE04, v);                                     // DMA off: PIO works again
    wait_gen();
    pio_drain();
    // (the LOG_DATA read above popped nothing useful: it was word 0 of a record that LOG_COUNT restarts)
    if (got != 4000) fail($sformatf("test 2: %0d of 4000 records", got));
    if (gaps_lost != 0) fail($sformatf("test 2: %0d records lost", gaps_lost));
    if (u_drops != 0) fail("test 2: LOG_DROPS");

    // ---- 3: MPS 256, 4DW addresses, 2 x 4 KB, RESET ignored while BUSY ----
    $display("== 3: MPS 256, 4DW, RESET while busy");
    mps = 3'd1;
    setup(2, 12, 64'h0000_0002_4000_0000, 64'h0000_0000_0010_0000, 4096, 2500);
    wr(L_CTRL, 1);
    gen_gap = 1; gen_target = 7000;
    run_until_records(4500, 400);
    wr(L_CTRL, 3);                                      // EN stays 1, RESET ignored
    rd(L_HLO, v); if (v == 0) fail("RESET while busy was applied");
    run_until_records(7000, 400);
    if (got != 7000) fail($sformatf("test 3: %0d of 7000 records", got));
    stop_dma();

    // ---- 4: slow host on a 64-record ring: stalls, FIFO full, drops = gaps, no overwrite ----
    $display("== 4: slow host, ring full, drops");
    mps = 3'd0;
    setup(1, 12, 64'h0030_0000, 0, 256, 50);
    d0 = u_drops;
    wr(L_CTRL, 1);
    host_delay = 40;
    gen_gap = 0; gen_target = 7000 + 9000;              // much faster than the host
    repeat (3000) @(posedge uclk);                      // host not polling yet: the ring fills
    rd(L_STATUS, v); if (!v[3]) fail("STATUS: not waiting for ring space with a full ring");
    begin
      automatic bit done = 0;
      fork
        begin wait_gen(); done = 1; end
        while (!done) begin consume(n); if (n == 0) repeat (25) @(posedge uclk); end
      join
    end
    host_delay = 0;
    stop_dma();
    rd(L_STALLS, v); if (v == 0) fail("LDMA_STALLS 0 with a full ring");
    pio_drain();
    // records dropped after the last one delivered show in LOG_SEQ only (as fpgalog's tail check)
    repeat (50) @(posedge uclk);
    $display("   lost after the last record: %0d", u_seq - last_seq);
    gaps_lost += u_seq - last_seq;  last_seq = u_seq;
    if (u_drops == 0) fail("test 4: no drops although the host was slow");
    if (gaps_lost != u_drops) fail($sformatf("test 4: log_seq gaps %0d != LOG_DROPS %0d", gaps_lost, u_drops));
    if (got + gaps_lost != 16000) fail($sformatf("test 4: records %0d + lost %0d != 16000", got, gaps_lost));
    $display("   drops %0d, records %0d", u_drops, got);

    // ---- 5: LOG_CLEAR during DMA ----
    $display("== 5: LOG_CLEAR during DMA");
    setup(4, 12, 64'h0040_0000, 64'h0001_0000, 1024, 250);
    wr(L_CTRL, 1);
    begin
      automatic longint unsigned lost0 = gaps_lost, got0 = got;
      gen_gap = 3; gen_target = 16000 + 4000;
      run_until_records(got0 + 1000, 200);
      log_clear();
      wait_gen();
      repeat (2000) @(posedge uclk);
      stop_dma();
      pio_drain();
      if (clear_seen != 1) fail($sformatf("test 5: LOG_CLEAR record seen %0d times", clear_seen));
      if (u_drops != 0) fail("test 5: LOG_DROPS not zeroed by LOG_CLEAR");
      if (gaps_lost != lost0) fail($sformatf("test 5: %0d records lost outside the LOG_CLEAR gap", gaps_lost - lost0));
      if (cleared == 0) fail("test 5: LOG_CLEAR cleared nothing (no gap): the test did not test it");
      $display("   LOG_CLEAR gap %0d records", cleared);
    end

    // ---- 6: bus master off holds the engine ----
    $display("== 6: bus master off");
    setup(2, 12, 64'h0050_0000, 64'h0001_0000, 1024, 250);
    bme = 0;
    wr(L_CTRL, 1);
    gen_gap = 2; gen_target = 20000 + 500;
    repeat (3000) @(posedge uclk);
    if (wb_head() != 0) fail("TLPs with bus master off");
    rd(L_STATUS, v); if (v[2] || !v[1]) fail($sformatf("STATUS with bus master off %h", v));
    bme = 1;
    begin
      automatic longint unsigned g0 = got;
      wait_gen();
      run_until_records(g0 + 500, 200);
      if (got != g0 + 500) fail($sformatf("test 6: %0d of 500 records", got - g0));
    end
    stop_dma();

    // ---- 7: TIMEOUT 1 with a trickle: the writer sends at every chance, still whole records ----
    $display("== 7: TIMEOUT 1, trickle");
    setup(2, 12, 64'h0060_0000, 64'h0001_0000, 64, 1);
    wr(L_CTRL, 1);
    begin
      automatic longint unsigned g0 = got;
      automatic longint unsigned t0 = tlps;
      gen_gap = 7; gen_target = 20500 + 300;
      run_until_records(g0 + 300, 200);
      if (got != g0 + 300) fail($sformatf("test 7: %0d of 300 records", got - g0));
      if (tlps - t0 < 300) fail($sformatf("test 7: %0d TLPs for 300 records: the trickle case was not reached", tlps - t0));
    end
    stop_dma();

    // ---- 8: ABORT in the middle of a data TLP ----
    $display("== 8: ABORT mid-TLP");
    mps = 3'd1;
    setup(4, 12, 64'h0070_0000, 64'h0001_0000, 4096, 2500);
    wr(L_CTRL, 1);
    begin
      automatic longint unsigned lost0 = gaps_lost, g0 = got, tl, hr;
      automatic reg [31:0] ab;
      automatic realtime t0;
      gen_gap = 1; gen_target = gen_n + 3000;
      run_until_records(g0 + 300, 200);
      ready_pct = 30;                                   // long TLPs on the stream
      while (!(tx_tvalid && beat >= 3 && taddr != stat_addr)) @(posedge uclk);
      wr(L_CTRL, 32'h5);                                // ABORT (with EN = 1 in the same write: ABORT wins)
      if (!(dut.ws == 4 || dut.ws == 5 || dut.ws == 6)) fail("test 8: the abort did not land in a TLP");
      t0 = $realtime;
      do rd(L_STATUS, v); while (v[1] && $realtime - t0 < 5us);
      ready_pct = 90;
      if (v[1]) fail("test 8: BUSY still 1 5 us after ABORT");
      if (v[0] || !v[4] || v[5]) fail($sformatf("test 8: STATUS after ABORT %h", v));
      $display("   BUSY cleared %0.0f ns after the ABORT write", ($realtime - t0) / 1ns);
      if (beat != 0) fail("test 8: BUSY cleared in the middle of a TLP");
      tl = tlps;
      repeat (3000) @(posedge uclk);
      if (tlps != tl) fail("test 8: TLPs after the abort");
      wr(L_CTRL, 1); rd(L_CTRL, v); if (v[0]) fail("test 8: EN accepted after an abort without RESET");
      rd(L_ABREC, ab);
      rd_head(hr);
      if (hr % 64 != 0) fail("test 8: LDMA_HEAD not a multiple of 64");
      consume_to(hr);
      wait_gen();
      pio_drain();
      $display("   aborted records %0d", ab);
      if (ab == 0) fail("test 8: nothing held at the abort: the case did not test it");
      if (gaps_lost - lost0 != ab) fail($sformatf("test 8: log_seq gaps %0d != LDMA_ABORT_RECS %0d", gaps_lost - lost0, ab));
      if (u_drops != 0) fail("test 8: LOG_DROPS");
      rd(L_RECS, v); if (v * 64 != hr) fail($sformatf("test 8: RECORDS %0d after abort, head %0d", v, hr));
    end

    // ---- 9: keep-alive: no false expiry while the host polls, expiry once it stops ----
    $display("== 9: keep-alive");
    mps = 3'd0;
    setup(2, 12, 64'h0080_0000, 64'h0001_0000, 1024, 250);
    rd(L_STATUS, v); if (v[5:4] != 0) fail("test 9: sticky bits not cleared by RESET");
    rd(L_ABREC, v); if (v != 0) fail("test 9: ABORT_RECS not cleared by RESET");
    wr(L_KA, 1);                                        // 1 ms
    wr(L_CTRL, 1);
    begin
      automatic longint unsigned lost0 = gaps_lost, g0 = got, tl, hr;
      automatic reg [31:0] ab;
      automatic realtime t_stop;
      // 3 ms without records: the host's keep-alive TAIL writes keep it running
      for (int i = 0; i < 30; i++) begin consume(n); repeat (25000) @(posedge uclk); end
      rd(L_STATUS, v); if (!v[0] || v[4]) fail($sformatf("test 9: expired while the host was alive (STATUS %h)", v));
      gen_gap = 7; gen_target = gen_n + 1500;
      run_until_records(g0 + 300, 200);
      host_ka = 0;                                      // the host "dies": no more TAIL writes
      t_stop = t_ka;
      do begin repeat (250) @(posedge uclk); rd(L_STATUS, v); end while (!v[5] && $realtime - t_stop < 3ms);
      if (!v[5] || !v[4] || v[0]) fail($sformatf("test 9: keep-alive did not abort (STATUS %h)", v));
      $display("   aborted %0.3f ms after the last TAIL write", ($realtime - t_stop) / 1ms);
      if ($realtime - t_stop < 1ms || $realtime - t_stop > 1.1ms) fail("test 9: keep-alive not ~1 ms");
      host_ka = 1;
      do rd(L_STATUS, v); while (v[1]);
      tl = tlps;
      repeat (3000) @(posedge uclk);
      if (tlps != tl) fail("test 9: TLPs after the keep-alive abort");
      rd(L_ABREC, ab);
      rd_head(hr);
      consume_to(hr);
      wait_gen();
      pio_drain();
      $display("   aborted records %0d", ab);
      if (gaps_lost - lost0 != ab) fail($sformatf("test 9: log_seq gaps %0d != LDMA_ABORT_RECS %0d", gaps_lost - lost0, ab));
      if (u_drops != 0) fail("test 9: LOG_DROPS");
    end

    // ---- 10: restart after an abort ----
    $display("== 10: restart after abort");
    setup(2, 12, 64'h0090_0000, 64'h0001_0000, 1024, 250);
    rd(L_STATUS, v); if (v[5:4] != 0) fail("test 10: sticky bits not cleared by RESET");
    wr(L_CTRL, 1);
    rd(L_CTRL, v); if (!v[0]) fail("test 10: EN not accepted after RESET");
    begin
      automatic longint unsigned lost0 = gaps_lost, g0 = got;
      gen_gap = 2; gen_target = gen_n + 600;
      run_until_records(g0 + 600, 200);
      if (got != g0 + 600) fail($sformatf("test 10: %0d of 600 records", got - g0));
      if (gaps_lost != lost0) fail("test 10: records lost after the restart");
    end
    stop_dma();

    // ---- 11: two LOG_CLEARs back to back, in DMA mode and in PIO mode: no marker reaches the reader ----
    $display("== 11: double LOG_CLEAR");
    setup(2, 12, 64'h00A0_0000, 64'h0001_0000, 1024, 250);
    wr(L_CTRL, 1);
    begin
      automatic longint unsigned g0 = got, c0 = clear_seen, lost0 = gaps_lost;
      gen_gap = 3; gen_target = gen_n + 3000;
      run_until_records(g0 + 200, 200);
      log_clear2();                                     // DMA on
      run_until_records(got + 200, 200);
      stop_dma();
      log_clear2();                                     // DMA off: PIO
      wait_gen();
      pio_drain();
      if (clear_seen - c0 != 4) fail($sformatf("test 11: %0d LOG_CLEAR records, want 4", clear_seen - c0));
      if (gaps_lost != lost0) fail("test 11: records lost outside the LOG_CLEAR gaps");
      rd(12'hE00, v); if (v != 0) fail($sformatf("test 11: LOG_COUNT %0d after the drain (a marker left?)", v));
    end

    // ---- 12: 80 EN on/off cycles under traffic, PIO reads in between ----
    $display("== 12: 80 stop / restart cycles");
    setup(3, 12, 64'h00B0_0000, 64'h0001_0000, 512, 100);
    begin
      automatic longint unsigned g0 = got, lost0 = gaps_lost, n0 = gen_n;
      automatic int busy_reads = 0;
      automatic reg [31:0] d0 = u_drops, cnt, w;
      gen_gap = 5; gen_target = gen_n + 8000;
      for (int c = 0; c < 80; c++) begin
        wr(L_CTRL, 1);
        run_until_records(got + 30 + c % 7, 200);
        wr(L_CTRL, 0);
        // while BUSY with EN = 0, LOG_DATA must read 0 and pop nothing
        rd(12'hE04, w); rd(L_STATUS, v);
        if (v[1]) begin
          busy_reads++;
          if (w != 0) fail($sformatf("test 12: LOG_DATA read %h while BUSY", w));
        end
        finish_stop();
        rd(12'hE00, cnt);                               // one record by PIO between DMA sessions
        if (cnt != 0) begin
          reg [511:0] x;
          for (int i = 0; i < 16; i++) begin rd(12'hE04, w); x[32 * i +: 32] = w; end
          check_rec(x, "pio");
        end
      end
      wait_gen();
      pio_drain();
      $display("   %0d records, %0d of 80 LOG_DATA probes while BUSY", got - g0, busy_reads);
      if (busy_reads < 20) fail("test 12: too few LOG_DATA probes landed while BUSY");
      if ((got - g0) + (gaps_lost - lost0) != gen_n - n0) fail($sformatf("test 12: records %0d + lost %0d != %0d", got - g0, gaps_lost - lost0, gen_n - n0));
      if (gaps_lost - lost0 != u_drops - d0) fail("test 12: lost != LOG_DROPS");
    end

    // ---- 13: head across 4 GB (sim-only preload of the engine's head): HEAD_LO latches HEAD_HI ----
    $display("== 13: head across 2^32");
    setup(2, 12, 64'h00C0_0000, 64'h0001_0000, 1024, 250);
    begin
      automatic longint unsigned h0 = 64'h0000_0000_FFFF_8000;   // a multiple of the ring size: ring offset 0
      automatic longint unsigned g0 = got, lost0 = gaps_lost, hr;
      automatic reg [31:0] lo, hi;
      dut.head_r = h0;  dut.reported = h0;                      // as if 4 GB - 32 KB had been written
      tail = h0;  last_wb = h0;  written_hi = h0;
      tail_wr_reg(h0);
      rd(L_HLO, lo); rd(L_HHI, hi);
      if ({hi, lo} != h0) fail($sformatf("test 13: HEAD %h after the preload", {hi, lo}));
      wr(L_CTRL, 1);
      gen_gap = 2; gen_target = gen_n + 1000;                    // 64000 bytes: crosses 2^32 after 512
      run_until_records(g0 + 1000, 400);
      stop_dma();                                               // checks HEAD_LO/HI = last writeback = consumed
      rd_head(hr);
      if (hr != h0 + 1000 * 64) fail($sformatf("test 13: HEAD %h, want %h", hr, h0 + 1000 * 64));
      if (hr[63:32] != 1) fail("test 13: HEAD_HI did not carry");
      if (got - g0 != 1000 || gaps_lost != lost0) fail($sformatf("test 13: %0d of 1000 records", got - g0));
    end

    // ---- 14: a slow host while the head crosses 2^32: flow control across the 32-bit wrap ----
    $display("== 14: slow host across 2^32");
    setup(1, 12, 64'h00D0_0000, 0, 256, 50);
    begin
      automatic longint unsigned h0 = 64'h0000_0000_FFFF_8000;   // 32 KB below the carry, ring offset 0
      automatic longint unsigned g0 = got, lost0 = gaps_lost, n0 = gen_n, hr;
      automatic reg [31:0] d0 = u_drops, st;
      automatic bit done = 0;
      dut.head_r = h0;  dut.reported = h0;
      tail = h0;  last_wb = h0;  written_hi = h0;
      tail_wr_reg(h0);
      wr(L_CTRL, 1);
      host_delay = 40;
      gen_gap = 0; gen_target = gen_n + 6000;                   // much faster than the host: the ring stays full
      fork
        begin wait_gen(); done = 1; end
        while (!done) begin consume(n); if (n == 0) repeat (25) @(posedge uclk); end
      join
      host_delay = 0;
      stop_dma();
      rd(L_STALLS, st); if (st == 0) fail("test 14: no stalls: the ring never filled");
      rd_head(hr);
      if (hr[63:32] != 1) fail($sformatf("test 14: head %h did not cross 2^32", hr));
      pio_drain();
      repeat (50) @(posedge uclk);
      gaps_lost += u_seq - last_seq;  last_seq = u_seq;      // drops after the last record (LOG_SEQ)
      if ((got - g0) + (gaps_lost - lost0) != gen_n - n0)
        fail($sformatf("test 14: records %0d + lost %0d != %0d", got - g0, gaps_lost - lost0, gen_n - n0));
      if (gaps_lost - lost0 != u_drops - d0) fail($sformatf("test 14: lost %0d != LOG_DROPS +%0d", gaps_lost - lost0, u_drops - d0));
      $display("   head %h, records %0d, lost %0d, stalls %0d", hr, got - g0, gaps_lost - lost0, st);
    end

    rd(L_TLPS, v);
    $display("TLPs %0d, records %0d, errors %0d", tlps, got, errors);
    if (errors == 0) $display("PASS"); else $display("FAIL");
    $finish;
  end
  initial begin #20ms; $display("FAIL: timeout"); $finish; end
endmodule
