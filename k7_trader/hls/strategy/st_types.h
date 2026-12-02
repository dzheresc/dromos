// st_types.h - strategy core stream formats and field helpers (HLS side). Messages are ap_uint<256> with
// protocol.md byte offsets (byte i = bits 8i+7..8i); log records are the 64-byte LogRecord as ap_uint<512>.
// Interface: k7_trader/README.md "Strategy core interface" (R3's shell, tx-k7-shell 58ed5f2).
#pragma once
#include <ap_int.h>
#include <hls_stream.h>

typedef ap_uint<256> msg_t;
// in:     [255:0] msg, [383:256] tag = {rx_ts_cycles[63:0], peer_ip[31:0], peer_port[15:0], dgram_id[15:0]} MSB
//         first, i.e. [383:320] rx_ts_cycles, [319:288] peer_ip, [287:272] peer_port, [271:256] dgram_id; [399:384] flags ([0] MD, [1] first, [2] last, [3] gap, [4] epoch change,
//         [5] snapshot, [15:8] epoch); [408:400] dep, the input's FCS-speculation dependency ({1, sq} for a market
//         input released before its FCS, else 0; k7_trader/rtl/tr_spec.v), copied into the orders (see orders)
typedef ap_uint<409> in_word;
// prm:    [7:0] id, [15:8] sym, [47:16] value (raw register value; the core clamps), one beat per register write
typedef ap_uint<48> prm_word;
// orders: [255:0] IOC 'O' message, [287:256] aux = rx_ts_cycles[31:0] of the triggering 'Q', [288] auxv
//         (0 for an order fired by a parameter write, aux 0), [297:289] dep: the dep of the last MD input the core took
//         before this order (a parameter write fires on tops from that input); the shell holds or kills the order
//         until that input's frame is known good. Not part of the model: the model's orders have dep 0.
typedef ap_uint<298> ord_word;
// log:    LogRecord without ts / component / log_seq (0; the shell fills them)
typedef ap_uint<512> log_word;
// ev:     one beat per evaluation = its decision code 1..8 (axis, registered: ev_TVALID is the shell's ev_v,
//         ev_TDATA[3:0] its ev_code; the shell ties ev_TREADY high)
typedef ap_uint<4> ev_word;

namespace st {
const int NSYM = 4;
const unsigned MAXQTY = (1u << 20) - 1;
const unsigned MAXPOS = 0x7FFFFFFFu;
enum { IN_MD = 1, IN_FIRST = 2, IN_LAST = 4, IN_GAP = 8, IN_EPOCH = 16, IN_SNAP = 32 };
// parameter ids (tr::kP*)
enum { P_FV = 1, P_EDGE = 2, P_CLIP = 3, P_MAXPOS = 4, P_ENABLE = 5, P_KILL = 16, P_USER = 17, P_RATE = 18,
       P_ACK = 19 };
// log kinds / codes (k7_trader/model/strategy.h)
enum { K_DEC = 0x10, K_STATE = 0x20, K_ERR = 0x30 };
enum { D_FIRED = 1, D_EDGE = 2, D_POS = 3, D_RATE = 4, D_OUTST = 5, D_KILL = 6, D_DISABLED = 7, D_UNKNOWN = 8 };
enum { S_PARAM = 1, S_TOPS_UNKNOWN = 2, S_POSITION = 3, S_DONE = 4 };
enum { E_UNMATCHED = 1, E_BAD_PARAM = 2, E_TIMEOUT = 3, E_LATE = 4, E_UNMATCHED_FILL = 5 };
}  // namespace st

template <int OFF, int N>
inline ap_uint<8 * N> fld(const msg_t& m) { return m.range(8 * OFF + 8 * N - 1, 8 * OFF); }
template <int OFF, int N>
inline void setf(msg_t& m, ap_uint<8 * N> v) { m.range(8 * OFF + 8 * N - 1, 8 * OFF) = v; }

// pos_o: symbol s at [32s +: 32] (s32); eb_o / es_o: [64s +: 64] (s64) realised edge of buys / sells.
void strategy(hls::stream<in_word>& in, hls::stream<prm_word>& prm, hls::stream<ord_word>& orders,
              hls::stream<log_word>& log, hls::stream<ev_word>& ev, ap_uint<64> now_ns, ap_uint<64> now_ms,
              ap_uint<128>* pos_o, ap_uint<256>* eb_o, ap_uint<256>* es_o, ap_uint<32>* n_timeouts,
              ap_uint<32>* n_late, ap_uint<32>* n_unmatched
#ifdef ST_CTRL_HS
              , bool cosim_prm  // co-sim build only: which stream holds this call's event (see strategy.cpp)
#endif
);
