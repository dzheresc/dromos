// ku5p_exchange shell constants and the log record builder (included inside modules).
// Log record (protocol.md "Logging"), bit 8i = byte i:
//   [63:0] ts  [71:64] component (1)  [79:72] kind  [87:80] port (lane)  [111:96] code
//   [127:112] dgram id  [159:128] log seq  [191:160] peer ip / event word
//   [207:192] peer port / event word  [255:224] aux  [511:256] msg / event words
// ts and log seq are filled in by the logger (ex_log) when the record is queued; sources pass 0.
localparam [7:0] K_OE_IN = 8'h01, K_OE_OUT = 8'h02, K_MD_OUT = 8'h03, K_MD_IN = 8'h04, K_HDR = 8'h05,
                 K_DECISION = 8'h10, K_STATE = 8'h20, K_ERROR = 8'h30, K_STATS = 8'h40;
// kind 0x30 transport codes (RTL front end, ku5p_exchange/README.md "Log event codes")
localparam [15:0] E_MAGIC = 16'h0110, E_VERSION = 16'h0111, E_LENGTH = 16'h0112, E_COUNT = 16'h0113,
                  E_PORT = 16'h0114, E_SESS_FULL = 16'h0115, E_FIFO_FULL = 16'h0116;
// kind 0x20 shell codes
localparam [15:0] S_PCIE_WRITE = 16'h0100;
localparam [15:0] OE_PORT = 16'd9000, MD_PORT = 16'd9100, ECHO_PORT = 16'd7;

function [511:0] lrec(input [7:0] kind, input [1:0] lane, input [15:0] code, input [15:0] dgram,
                      input [31:0] ip, input [15:0] pport, input [31:0] aux, input [255:0] msg);
    lrec = {msg, aux, 16'd0, pport, ip, 32'd0, dgram, code, 8'd0, 6'd0, lane, kind, 8'd1, 64'd0};
endfunction
