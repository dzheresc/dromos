// me_types.h - match_engine stream formats and message field helpers (HLS side).
// Messages are ap_uint<256> with the byte offsets of protocol.md (byte i = bits 8i+7..8i).
#pragma once
#include <ap_int.h>
#include <hls_stream.h>

typedef ap_uint<256> msg_t;

// Input word:  [255:0] msg, [257:256] src (0 OE, 1 CTRL), [261:258] session, [265:262] lane,
//              [281:266] dgram_id, [282] first message of its datagram (both for the logger tap).
typedef ap_uint<288> in_word;
// OE output:   [255:0] msg, [259:256] session, [260] last, [261] epoch (marker beat, msg = 0),
//              [277:262] dgram_id of the input message that caused it (latency bookkeeping),
//              [278] CLEAR output (NENG > 1 only: ex_earb merges the engines' CLEAR outputs by symbol).
typedef ap_uint<280> oe_word;
// MD output:   [255:0] msg, [256] last, [257] snapshot, [258] epoch (marker beat, msg = 0),
//              [259] CLEAR output (NENG > 1 only).
typedef ap_uint<264> md_word;
// Log output:  64-byte log record (protocol.md), log_seq and dgram_id left 0.
typedef ap_uint<512> log_word;

namespace me {
const int NSYM = 4;
const int NBOOK = 2 * NSYM;   // book index = sym * 2 + side, side 0 = bid (buy), 1 = ask (sell)
const int NLVL = 4096;
const int NSLOT = 16384;
const unsigned MAXQTY = (1u << 20) - 1;
const unsigned GENMAX = (1u << 18) - 1;
const unsigned DEFAULT_BASE = 10000;

// Per-symbol engines (doc/symeng.md): NENG engines, this one is ENG; symbol s belongs to engine s % NENG.
// Each engine keeps only its own books (NLBOOK) and NSLOT / NENG order slots; global slot = local slot * NENG + ENG
// (in the order ref), match id = NENG * (k - 1) + 1 + ENG for its k-th fill. NENG = 1: the single engine, unchanged.
#ifndef NENG
#define NENG 1
#endif
#ifndef ENG
#define ENG 0
#endif
static_assert(NENG == 1 || NENG == 2 || NENG == 4, "NENG must be 1, 2 or 4");
static_assert(ENG < NENG, "ENG must be < NENG");
const int NLSYM = NSYM / NENG;
const int NLBOOK = 2 * NLSYM;  // local book index = (sym / NENG) * 2 + side
const int NLSLOT = NSLOT / NENG;

enum { SRC_OE = 0, SRC_CTRL = 1 };

// CTRL messages (from the PCIe register block, same 32-byte container), byte 0:
//   'K' CLEAR
//   'B' band base: symbol @4 (u16), base @12 (u32); applied only while both books are empty and
//       base + 4095 fits in u32
//   'H' halt:      symbol @4 (u16), byte 1 nonzero = halt, 0 = resume
//   'S' snapshot:  one 'Q' per symbol on md_out with the snapshot bit (1 ms heartbeat)
enum { CTL_CLEAR = 'K', CTL_BAND = 'B', CTL_HALT = 'H', CTL_SNAP = 'S' };

// Engine log records (the RTL logger makes all message copies; these are decisions/state only).
// component 1, port = lane of the input, msg[32..63] = the input message.
enum {
  LOG_STATE = 0x20, LOG_ERROR = 0x30,
  // kind 0x20 codes
  EV_CLEAR_DONE = 1,   // aux = orders canceled, peer_ip = new epoch's first match id (1)
  EV_BAND_SET = 2,     // peer_ip = base, peer_port = symbol
  EV_HALT = 3,         // peer_ip = 1 halted / 0 resumed, peer_port = symbol
  EV_BOOK_FULL = 4,    // first 'F' since the last time a slot was free; aux = slots (16384)
  // kind 0x30 codes
  EV_BAND_IGNORED = 1, // band change ignored: the symbol has resting orders, symbol >= NSYM, or the band
                       // would pass 2^32-1 (base > 2^32-4096); peer_ip = base, peer_port = symbol
  EV_BAD_CTRL = 2,     // unknown CTRL type, or halt for symbol >= NSYM; peer_ip = type byte,
                       // peer_port = symbol (u16 @4 of the CTRL message)
};
}  // namespace me

template <int OFF, int N>
inline ap_uint<8 * N> fld(const msg_t& m) { return m.range(8 * OFF + 8 * N - 1, 8 * OFF); }
template <int OFF, int N>
inline void setf(msg_t& m, ap_uint<8 * N> v) { m.range(8 * OFF + 8 * N - 1, 8 * OFF) = v; }

void match_engine(hls::stream<in_word>& in, hls::stream<oe_word>& oe_out,
                  hls::stream<md_word>& md_out, hls::stream<log_word>& log_out,
                  ap_uint<64> now_ns);

// ---- (at the end of the file, so no line number above moves: HLS names signals by source line) ----
// The three outputs are AXI-Stream with register_mode=both (the HLS default, stated explicitly on the pragmas in
// match_engine.cpp; doc/symeng.md "CLEAR"). With per-symbol engines ex_earb holds an engine's CLEAR-done log record
// until both epoch beats have gone, and its OE epoch beat until every engine presents its own. That is deadlock-free
// only because these output register slices absorb the engine's next writes (the epoch beats after the log record,
// the MD epoch beat after the OE one): without them (register_mode off, or an RTL engine with no output skid) the
// barrier would wait on the engine and the engine on the barrier (tb_earb's 0-deep stub case shows it).
