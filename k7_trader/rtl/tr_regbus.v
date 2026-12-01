// k7_trader register bus: the PCIe target (pcie_pio) and the JTAG-to-AXI master share one
// register bus to the BAR0 blocks (spi_regs, link_regs, tr_shell, tr_logdma), PCIe first.
// The AXI-Lite bridge is k7_link's (moved here from top.v unchanged). New: the muxed request is
// registered once before it fans out (r_req/r_we/r_addr/r_wdata), so no block's decode sits on
// the route from the PCIe block (the WNS path of the de4216b build: pio/bus_req -> bus mux ->
// the trader's read mux). Every block still answers the cycle after it sees req; seen from the
// requesters an access takes one cycle more, so the ack routing (who asked) is delayed by one
// stage too. pcie_pio waits for its ack; the AXI side for ack_to_axi.
`default_nettype none
module tr_regbus (
  input  wire         clk,
  input  wire         rst,
  // PCIe target
  input  wire         p_req,
  input  wire         p_we,
  input  wire [11:2]  p_addr,
  input  wire [31:0]  p_wdata,
  output wire         p_ack,
  // AXI4-Lite slave (from jtag_axi_m)
  input  wire [31:0]  awaddr,
  input  wire         awvalid,
  output reg          awready = 1'b0,
  input  wire [31:0]  wdata_a,
  input  wire         wvalid,
  output reg          wready = 1'b0,
  output reg          bvalid = 1'b0,
  input  wire         bready,
  input  wire [31:0]  araddr,
  input  wire         arvalid,
  output reg          arready = 1'b0,
  output reg          rvalid = 1'b0,
  output reg  [31:0]  rdata_a = 32'd0,
  input  wire         rready,
  // register bus to the blocks (registered); they answer the cycle after r_req
  output reg          r_req = 1'b0,
  output reg          r_we = 1'b0,
  output reg  [11:2]  r_addr = 10'd0,
  output reg  [31:0]  r_wdata = 32'd0,
  input  wire         bus_ack,             // spi_regs: one cycle after every r_req
  input  wire [31:0]  bus_rdata            // valid with bus_ack
);
  // AXI-Lite to register bus. A request accepted from AXI stays pending
  // (a_pend) until a cycle where PCIe does not issue; PCIe has priority.
  localparam A_IDLE = 2'd0, A_WAIT_W = 2'd1, A_WAIT_R = 2'd2;
  reg [1:0]  ast = A_IDLE;
  reg        a_pend = 1'b0, a_we = 1'b0;
  reg [31:0] a_addr_q = 32'd0, a_wdata_q = 32'd0;
  wire       a_go = a_pend & ~p_req;
  reg        b_pcie = 1'b0, b_axi = 1'b0;     // who asked, aligned with r_req
  reg        ack_to_pcie = 1'b0, ack_to_axi = 1'b0;
  always @(posedge clk) begin
    awready <= 1'b0;  wready <= 1'b0;  arready <= 1'b0;
    if (a_go) a_pend <= 1'b0;
    if (bvalid && bready) bvalid <= 1'b0;
    if (rvalid && rready) rvalid <= 1'b0;
    if (rst) begin
      ast <= A_IDLE;  bvalid <= 1'b0;  rvalid <= 1'b0;  a_pend <= 1'b0;
    end else case (ast)
      A_IDLE: if (!bvalid && !rvalid && !awready && !arready) begin
        if (awvalid && wvalid) begin
          awready <= 1'b1;  wready <= 1'b1;
          a_addr_q <= awaddr;  a_wdata_q <= wdata_a;
          a_pend <= 1'b1;  a_we <= 1'b1;  ast <= A_WAIT_W;
        end else if (arvalid) begin
          arready <= 1'b1;
          a_addr_q <= araddr;
          a_pend <= 1'b1;  a_we <= 1'b0;  ast <= A_WAIT_R;
        end
      end
      A_WAIT_W: if (ack_to_axi) begin bvalid <= 1'b1; ast <= A_IDLE; end
      A_WAIT_R: if (ack_to_axi) begin rvalid <= 1'b1; rdata_a <= bus_rdata; ast <= A_IDLE; end
      default: ast <= A_IDLE;
    endcase
  end

  // the registered bus, then the ack one cycle after it (the blocks' answer)
  always @(posedge clk) begin
    r_req   <= (p_req | a_go) & ~rst;
    r_we    <= p_req ? p_we : a_we;
    r_addr  <= p_req ? p_addr : a_addr_q[11:2];
    r_wdata <= p_req ? p_wdata : a_wdata_q;
    b_pcie  <= p_req & ~rst;
    b_axi   <= a_go & ~rst;
    ack_to_pcie <= b_pcie;
    ack_to_axi  <= b_axi;
  end
  assign p_ack = bus_ack & ack_to_pcie;
endmodule
`default_nettype wire
