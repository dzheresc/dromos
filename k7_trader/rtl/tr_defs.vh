// k7_trader shared constants and the log record builder (included inside modules).
// Log record (protocol.md "Logging"), bit 8i = byte i:
//   [63:0] ts  [71:64] component  [79:72] kind  [87:80] port  [111:96] code  [127:112] dgram id
//   [159:128] log seq  [191:160] peer ip / event word  [207:192] peer port / event word
//   [255:224] aux  [511:256] msg / event words
// ts, component and log seq are filled in by the logger (tr_log), ts at the moment the record
// is queued (sources pass it in `ts`).
localparam [7:0] K_OE_IN = 8'h01, K_OE_OUT = 8'h02, K_MD_OUT = 8'h03, K_MD_IN = 8'h04, K_HDR = 8'h05,
                 K_DECISION = 8'h10, K_STATE = 8'h20, K_ERROR = 8'h30, K_STATS = 8'h40;
// kind 0x30 codes (shell, 0x0110.. as the exchange's transport codes; protocol.md code ranges)
localparam [15:0] E_MAGIC = 16'h0110, E_VERSION = 16'h0111, E_LENGTH = 16'h0112, E_COUNT = 16'h0113,
                  E_SEQ_GAP = 16'h0118, E_OE_DUP = 16'h0119, E_OE_GAP = 16'h011A,
                  E_BAD_FCS = 16'h011B, E_IP_HDR = 16'h011C, E_RX_OVF = 16'h011D, E_KILL_GATE = 16'h011E,
                  E_OE_RESTART = 16'h011F, E_WR_LOST = 16'h0120,
                  // FCS speculation (tr_rx, tr_spec, tr_tx): a speculative MD datagram failed after messages
                  // had reached the core (rolled back); an order that depended on one was not sent / killed
                  E_SPEC_ROLLBACK = 16'h0121, E_SPEC_ORDER = 16'h0122;
// kind 0x05 codes: 1 datagram in, 2 out, 3 synthetic in (made by the shell, never on the wire: the
// speculation rollback marker, a cancel for an aborted order)
localparam [15:0] H_IN = 16'd1, H_OUT = 16'd2, H_SYNTH = 16'd3;
// kind 0x20 codes: shell 0x0100.., core 1..0xFF
localparam [15:0] S_PCIE_WRITE = 16'h0100, S_EPOCH = 16'h0101, S_POSITION = 16'd3;
// kind 0x10 codes (strategy core)
localparam [15:0] D_FIRED = 16'd1, D_EDGE = 16'd2, D_POS_LIMIT = 16'd3, D_RATE = 16'd4,
                  D_OUTSTANDING = 16'd5, D_KILL = 16'd6, D_DISABLED = 16'd7, D_UNKNOWN = 16'd8;

function [511:0] lrec(input [63:0] ts, input [7:0] kind, input [15:0] code, input [15:0] dgram,
                      input [31:0] ip, input [15:0] pport, input [31:0] aux, input [255:0] msg);
    lrec = {msg, aux, 16'd0, pport, ip, 32'd0, dgram, code, 8'd0, 8'd0 /*port: SFP A*/, kind, 8'd2, ts};
endfunction
