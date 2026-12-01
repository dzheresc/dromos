// Testbench for the K7 register bus (tr_regbus): the real pcie_pio fed with MRd/MWr TLPs and an
// AXI-Lite master standing in for jtag_axi_m, onto the registered bus, with the real spi_regs and
// tr_logdma, a stand-in for tr_shell at 0xE00 (answers the cycle after req, as tr_shell does) and
// top.v's read mux. Checks: values read back over PCIe and AXI (VERSION, spi scratch, trader and
// LDMA registers, LDMA_ID); every PCIe request gets exactly one ack, 2 cycles after pcie_pio's
// strobe (one more than before the bus was registered) and with the data of that request; AXI
// requests never ack PCIe; 400 mixed random accesses from both masters at once, against a model.
// Run: sim/run_regbus.sh
`timescale 1ns/1ps
module tb_regbus;
  reg clk = 0;
  always #2.0 clk = ~clk;              // 250 MHz user clock
  reg rst = 1;

  // ---------------- pcie_pio ----------------
  reg  [63:0] rx_tdata = 0;  reg [7:0] rx_tkeep = 0;  reg rx_tlast = 0, rx_tvalid = 0;  wire rx_tready;
  reg  [21:0] rx_tuser = 22'h4;        // BAR0 hit
  wire [63:0] tx_tdata;  wire [7:0] tx_tkeep;  wire tx_tlast, tx_tvalid;
  reg         tx_tready = 1;
  bit         tx_random = 0;               // completion backpressure during the mixed phase
  always @(posedge clk) tx_tready <= !tx_random || ($urandom % 4) != 0;
  wire        p_req, p_we;  wire [11:2] p_addr;  wire [31:0] p_wdata;
  wire        p_ack, bus_ack;  wire [31:0] bus_rdata;
  pcie_pio pio (
    .clk(clk), .rst(rst),
    .rx_tdata(rx_tdata), .rx_tkeep(rx_tkeep), .rx_tlast(rx_tlast), .rx_tvalid(rx_tvalid), .rx_tready(rx_tready),
    .rx_tuser(rx_tuser),
    .tx_tdata(tx_tdata), .tx_tkeep(tx_tkeep), .tx_tlast(tx_tlast), .tx_tvalid(tx_tvalid), .tx_tready(tx_tready),
    .completer_id(16'h0200),
    .bus_req(p_req), .bus_we(p_we), .bus_addr(p_addr), .bus_wdata(p_wdata), .bus_ack(p_ack), .bus_rdata(bus_rdata));

  // ---------------- AXI-Lite master (jtag_axi_m stand-in) ----------------
  reg  [31:0] awaddr = 0, wdata_a = 0, araddr = 0;
  reg         awvalid = 0, wvalid = 0, arvalid = 0, bready = 1, rready = 1;
  wire        awready, wready, bvalid, arready, rvalid;
  wire [31:0] rdata_a;
  wire        r_req, r_we;  wire [11:2] r_addr;  wire [31:0] r_wdata;
  tr_regbus dut (
    .clk(clk), .rst(rst),
    .p_req(p_req), .p_we(p_we), .p_addr(p_addr), .p_wdata(p_wdata), .p_ack(p_ack),
    .awaddr(awaddr), .awvalid(awvalid), .awready(awready), .wdata_a(wdata_a), .wvalid(wvalid), .wready(wready),
    .bvalid(bvalid), .bready(bready), .araddr(araddr), .arvalid(arvalid), .arready(arready),
    .rvalid(rvalid), .rdata_a(rdata_a), .rready(rready),
    .r_req(r_req), .r_we(r_we), .r_addr(r_addr), .r_wdata(r_wdata), .bus_ack(bus_ack), .bus_rdata(bus_rdata));

  // ---------------- the blocks ----------------
  wire [31:0] spi_rdata, rdata_ld;
  spi_regs spi (
    .clk(clk), .rst(rst), .req(r_req), .we(r_we), .addr(r_addr), .wdata(r_wdata), .ack(bus_ack), .rdata(spi_rdata),
    .link_status(32'h1234_0000), .eth_stat(32'd0), .eth_rates(256'd0),
    .spi_sck(), .spi_cs_n(), .spi_mosi(), .spi_miso(1'b0), .busy_o(), .reboot_go());
  wire ld_mode, ld_take;  wire [63:0] ld_td;  wire [7:0] ld_tk;  wire ld_tl, ld_tv;
  tr_logdma ldma (
    .clk(clk), .rst(rst), .req(r_req), .we(r_we), .addr(r_addr), .wdata(r_wdata), .rdata(rdata_ld),
    .requester_id(16'h0200), .bus_master_en(1'b1), .cfg_mps(3'd0),
    .rec_ready(1'b0), .rec_data(512'd0), .rec_take(ld_take), .dma_mode(ld_mode),
    .tx_tdata(ld_td), .tx_tkeep(ld_tk), .tx_tlast(ld_tl), .tx_tvalid(ld_tv), .tx_tready(1'b1));
  // tr_shell stand-in: 0xE00..0xFFC, rdata registered on req (valid the cycle after it)
  reg [31:0] trmem [0:127];
  reg [31:0] rdata_tr = 0;
  initial for (int i = 0; i < 128; i++) trmem[i] = 32'hE000_0000 | i;
  always @(posedge clk) if (r_req && r_addr[11:9] == 3'b111) begin
    rdata_tr <= trmem[r_addr[8:2]];
    if (r_we) trmem[r_addr[8:2]] <= r_wdata;
  end
  // top.v's read mux (the trader and LDMA legs; the link_regs legs answer the same way)
  reg sel_tr = 0, sel_ld = 0;
  always @(posedge clk) if (r_req) begin
    sel_tr <= (r_addr[11:9] == 3'b111);
    sel_ld <= (r_addr[11:7] == 5'b00010);
  end
  assign bus_rdata = sel_tr ? rdata_tr : sel_ld ? rdata_ld : spi_rdata;

  int errors = 0;
  task automatic fail(input string s);
    $display("ERROR: %s (t=%0t)", s, $time);
    errors++;
  endtask
  function automatic [31:0] bswap(input [31:0] x); return {x[7:0], x[15:8], x[23:16], x[31:24]}; endfunction

  // ---------------- ack timing: every pcie_pio strobe gets exactly one p_ack, 2 cycles later ----------------
  int p_strobes = 0, p_acks = 0;
  reg [2:0] p_hist = 0;
  always @(posedge clk) begin
    p_hist <= {p_hist[1:0], p_req};
    if (p_req) p_strobes++;
    if (p_ack) begin
      p_acks++;
      if (!p_hist[1]) fail("p_ack not 2 cycles after pcie_pio's bus_req");
    end
    if (p_hist[1] && !p_ack) fail("no p_ack 2 cycles after pcie_pio's bus_req");
  end

  // ---------------- PCIe master (TLPs into pcie_pio) ----------------
  semaphore pcie_lock = new(1);
  task automatic pcie_wr(input [11:0] a, input [31:0] v);
    pcie_lock.get();
    @(posedge clk);
    rx_tdata <= {16'h0100, 8'h01, 4'h0, 4'hF, 3'b010, 5'b00000, 14'd0, 10'd1};  rx_tkeep <= 8'hFF;
    rx_tvalid <= 1;  rx_tlast <= 0;
    do @(posedge clk); while (!rx_tready);
    rx_tdata <= {bswap(v), 20'd0, a[11:2], 2'b00};  rx_tlast <= 1;
    do @(posedge clk); while (!rx_tready);
    rx_tvalid <= 0;  rx_tlast <= 0;
    repeat (4) @(posedge clk);
    pcie_lock.put();
  endtask
  task automatic pcie_rd(input [11:0] a, output [31:0] v);
    pcie_lock.get();
    @(posedge clk);
    rx_tdata <= {16'h0100, 8'h02, 4'h0, 4'hF, 3'b000, 5'b00000, 14'd0, 10'd1};  rx_tkeep <= 8'hFF;
    rx_tvalid <= 1;  rx_tlast <= 0;
    do @(posedge clk); while (!rx_tready);
    rx_tdata <= {32'd0, 20'd0, a[11:2], 2'b00};  rx_tkeep <= 8'h0F;  rx_tlast <= 1;
    do @(posedge clk); while (!rx_tready);
    rx_tvalid <= 0;  rx_tlast <= 0;
    // completion: beat 0 {DW1, DW0}, beat 1 {data (byte-swapped), DW2}
    do @(posedge clk); while (!(tx_tvalid && tx_tready));
    if (tx_tdata[31:29] != 3'b010 || tx_tdata[9:0] != 10'd1) fail($sformatf("completion DW0 %h", tx_tdata[31:0]));
    do @(posedge clk); while (!(tx_tvalid && tx_tready));
    v = bswap(tx_tdata[63:32]);
    if (!tx_tlast) fail("completion not 2 beats");
    pcie_lock.put();
  endtask

  // ---------------- AXI-Lite master ----------------
  task automatic axi_wr(input [11:0] a, input [31:0] v);
    @(posedge clk); awaddr <= a; wdata_a <= v; awvalid <= 1; wvalid <= 1;
    do @(posedge clk); while (!awready);
    awvalid <= 0; wvalid <= 0;
    do @(posedge clk); while (!bvalid);
  endtask
  task automatic axi_rd(input [11:0] a, output [31:0] v);
    @(posedge clk); araddr <= a; arvalid <= 1;
    do @(posedge clk); while (!arready);
    arvalid <= 0;
    do @(posedge clk); while (!rvalid);
    v = rdata_a;
  endtask

  // ---------------- model of the RW registers used ----------------
  reg [31:0] m_scratch = 0, m_thr = 4096;
  reg [31:0] m_tr [0:127];
  function automatic [31:0] model(input [11:0] a);
    if (a == 12'h014) return m_scratch;
    if (a == 12'h128) return m_thr;
    if (a >= 12'hE00) return m_tr[(a - 12'hE00) >> 2];
    if (a == 12'h004) return 32'h00110001;
    if (a == 12'h17C) return 32'h4C444D41;
    return 32'hx;
  endfunction
  function automatic [11:0] pick();
    case ($urandom % 5)
      0: return 12'h014;
      1: return 12'h128;
      2: return 12'h004;
      3: return 12'h17C;
      default: return 12'hE00 + 4 * ($urandom % 128);
    endcase
  endfunction
  function automatic bit writable(input [11:0] a); return a == 12'h014 || a == 12'h128 || a >= 12'hE00; endfunction

  reg [31:0] v;
  initial begin
    for (int i = 0; i < 128; i++) m_tr[i] = 32'hE000_0000 | i;
    repeat (10) @(posedge clk);
    rst = 0;
    repeat (10) @(posedge clk);

    // single accesses from each side
    pcie_rd(12'h004, v); if (v != 32'h00110001) fail($sformatf("PCIe VERSION %h", v));
    pcie_rd(12'h17C, v); if (v != 32'h4C444D41) fail($sformatf("PCIe LDMA_ID %h", v));
    pcie_wr(12'hE10, 32'h12345678); m_tr[4] = 32'h12345678;
    pcie_rd(12'hE10, v); if (v != 32'h12345678) fail($sformatf("PCIe trader readback %h", v));
    pcie_wr(12'h128, 32'h0000_2000); m_thr = 32'h2000;
    pcie_rd(12'h128, v); if (v != 32'h2000) fail($sformatf("PCIe LDMA_STAT_THR readback %h", v));
    axi_wr(12'h014, 32'hCAFEF00D); m_scratch = 32'hCAFEF00D;
    axi_rd(12'h014, v); if (v != 32'hCAFEF00D) fail($sformatf("AXI scratch readback %h", v));
    pcie_rd(12'h014, v); if (v != 32'hCAFEF00D) fail($sformatf("PCIe sees AXI's write: %h", v));
    axi_rd(12'h004, v); if (v != 32'h00110001) fail($sformatf("AXI VERSION %h", v));

    // both masters at once: random reads and writes, the AXI side to its own trader words
    tx_random = 1;
    fork
      for (int i = 0; i < 200; i++) begin
        automatic reg [11:0] a = pick();
        automatic reg [31:0] x;
        if (a >= 12'hE00) a = 12'hE00 + 4 * ($urandom % 64);           // PCIe: words 0..63
        if (writable(a) && $urandom % 2) begin
          x = $urandom;
          pcie_wr(a, x);
          if (a == 12'h014) m_scratch = x; else if (a == 12'h128) m_thr = x; else m_tr[(a - 12'hE00) >> 2] = x;
        end else begin
          pcie_rd(a, x);
          if (a != 12'h014 && x !== model(a)) fail($sformatf("PCIe read %h = %h, model %h", a, x, model(a)));
        end
      end
      for (int i = 0; i < 200; i++) begin
        automatic reg [11:0] a = 12'hF00 + 4 * ($urandom % 64);         // AXI: words 64..127
        automatic reg [31:0] x;
        if ($urandom % 2) begin
          x = $urandom;
          axi_wr(a, x);
          m_tr[(a - 12'hE00) >> 2] = x;
        end else begin
          axi_rd(a, x);
          if (x !== model(a)) fail($sformatf("AXI read %h = %h, model %h", a, x, model(a)));
        end
        repeat ($urandom % 3) @(posedge clk);
      end
    join
    tx_random = 0;
    repeat (20) @(posedge clk);
    if (p_strobes != p_acks) fail($sformatf("%0d PCIe requests, %0d acks", p_strobes, p_acks));
    $display("PCIe requests %0d, acks %0d, errors %0d", p_strobes, p_acks, errors);
    if (errors == 0) $display("PASS"); else $display("FAIL");
    $finish;
  end
  initial begin #2ms; $display("FAIL: timeout"); $finish; end
endmodule
