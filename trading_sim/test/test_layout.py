#!/usr/bin/env python3
# test_layout.py SIMCHECK: simcheck on hand-made logs in the FPGA/spec record layouts (protocol.md, architecture.md):
# trader 0x10 fired (peer_ip = fv, peer_port = side << 8 | symbol, msg = the order), 0x20/1 param (peer_ip = id,
# peer_port = symbol, aux = value), 0x20/3 position (peer_ip = position s32, peer_port = symbol, aux = qty), OE copies,
# and the K7 t2t aux in cycles (--t2t-scale k7 = 6.4 ns). Checks the decoded values, then that a wrong position is
# caught. Exit 0 = PASS.
import os, struct, subprocess, sys, tempfile
sc = sys.argv[1]
def rec(comp, kind, code=0, peer_ip=0, peer_port=0, aux=0, msg=b'', ts=1000):
    return struct.pack('<QBBBBHHIIHHI', ts, comp, kind, 0, 0, code, 0, 0, peer_ip, peer_port, 0, aux) + msg.ljust(32, b'\0')
def order(side, sym, token, px, qty):   # 'O' IOC
    return struct.pack('<BBBBHHIII', ord('O'), ord(side), 1, 0, sym, 100, token, px, qty) + b'\0' * 12
def execd(side, liq, sym, user, token, px, qty, ref, match, leaves):
    return struct.pack('<BBBBHHIIIIII', ord('E'), ord(side), ord(liq), 0, sym, user, token, px, qty, ref, match, leaves)
def md_add(side, sym, ref, px, qty):
    return struct.pack('<BBHHHIIII', ord('A'), ord(side), 0, sym, 0, ref, px, qty, 0) + struct.pack('<Q', 900)
def md_exec(side, sym, ref, px, qty, match):
    return struct.pack('<BBHHHIIII', ord('E'), ord(side), 0, sym, 0, ref, px, qty, match) + struct.pack('<Q', 1000)
def write(path, recs):
    with open(path, 'wb') as f:
        for i, r in enumerate(recs):
            b = bytearray(r); struct.pack_into('<I', b, 16, i + 1); f.write(b)
def run(d, pos):
    write(f'{d}/ex.log', [
        rec(1, 0x03, msg=md_add('S', 0, 0x4000, 12050, 3)),
        rec(1, 0x02, peer_ip=0x0A1E0002, peer_port=9002, msg=execd('S', 'A', 0, 2, 55, 12050, 3, 0x4000, 1, 0)),
        rec(1, 0x02, peer_ip=0x0A140001, peer_port=9200, msg=execd('B', 'R', 0, 100, 1, 12050, 3, 0x8001, 1, 0)),
        rec(1, 0x03, msg=md_exec('S', 0, 0x4000, 12050, 3, 1))])
    o = order('B', 0, 1, 12050, 3)
    write(f'{d}/tr.log', [
        rec(2, 0x20, 1, peer_ip=4, peer_port=0, aux=10),                       # max_pos[0] = 10
        rec(2, 0x10, 1, peer_ip=12060, peer_port=(ord('B') << 8) | 0, aux=3, msg=o),  # fired, fv 12060
        rec(2, 0x02, aux=640, msg=o),                                          # order out, t2t 640 cycles
        rec(2, 0x01, msg=execd('B', 'R', 0, 100, 1, 12050, 3, 0x8001, 1, 0)),  # its fill
        rec(2, 0x20, 3, peer_ip=pos & 0xFFFFFFFF, peer_port=0, aux=3)])        # position
    return subprocess.run([sc, '--t2t-scale', 'k7', f'{d}/ex.log', f'{d}/tr.log'], capture_output=True, text=True)
ok = True
with tempfile.TemporaryDirectory() as d:
    r = run(d, 3)
    for want in ['sym 0: pos 3 (max |pos| 3, max_pos 10), realised edge buy 30 sell 0', 'tick-to-trade (ns): n 1  min 4096',
                 'PASS: 0']:
        if want not in r.stdout: print('FAIL layout: missing', repr(want)); ok = False
    if r.returncode != 0: print('FAIL layout: exit', r.returncode); ok = False
    r = run(d, 4)
    if r.returncode != 1 or 'position = exchange fills' not in r.stdout.split('invariants')[0]:
        print('FAIL layout: a wrong position was not caught'); ok = False
print('PASS layout: spec-layout records decoded (pos 3, edge +30, t2t 640 cycles = 4096 ns); wrong position caught' if ok else 'FAIL layout')

# trader rate on K7 logs: the core counts orders per 1 ms window of its decision time, which lies between the rx of
# the 'Q' (OE-out ts - t2t) and its fired 0x10 record. R3's killB run (K7, rate 2): three orders, OE-out at
# 38.330000019 s (t2t 61 cycles), .330119180 (45), .330999897 (43); by OE-out ts that is 3 in one window, but the
# first one's 'Q' arrived at .329999629, so it may have been decided in the previous window: PASS. A real burst of
# rate+1 orders decided inside one window must still fail, also right after the window boundary.
def rate_case(d, extra):
    recs = [rec(2, 0x20, 1, peer_ip=18, aux=2, ts=38000000000)]  # rate 2
    orders = [(38330000012, 38330000019, 61, 13592), (38330119174, 38330119180, 45, 13593),
              (38330999891, 38330999897, 43, 13594)] + extra
    for fired, out, lat, tok in sorted(orders):
        o = order('B', 0, tok, 12050, 1)
        recs += [rec(2, 0x10, 1, peer_ip=12060, peer_port=(ord('B') << 8) | 0, aux=1, msg=o, ts=fired),
                 rec(2, 0x02, aux=lat, msg=o, ts=out)]
    write(f'{d}/rate.log', recs)
    r = subprocess.run([sc, '--t2t-scale', 'k7', '--stall-ms', '0', f'{d}/rate.log'], capture_output=True, text=True)
    return r.returncode, r.stdout.count('VIOLATION trader rate')
cases = [('killB orders', [], 0, 0),
         ('+1 inside the window', [(38330500000, 38330500006, 45, 9001)], 1, 1),
         ('+1 right after the boundary', [(38330000300, 38330000307, 45, 9001)], 1, 1),
         ('+1 whose Q came before the boundary', [(38330000300, 38330000307, 100, 9001)], 0, 0),
         ('+2 inside the window', [(38330500000, 38330500006, 45, 9001), (38330600000, 38330600006, 45, 9002)], 1, 2)]
rok = True
with tempfile.TemporaryDirectory() as d:
    for name, extra, want_rc, want_v in cases:
        rc, nv = rate_case(d, extra)
        if (rc, nv) != (want_rc, want_v): print(f'FAIL rate: {name}: exit {rc}, {nv} violations (want {want_rc}, {want_v})'); rok = False
# The trigger record tightens the lower bound: a K7 0x10 record carries the dgram id of the input the core was
# processing, and the MD-in 'Q' record of the order's symbol in that datagram is stamped when the core was handed
# it. R3's sw500 case: one snapshot datagram (rx 71244999743) holds 'Q' sym 0 (record 71244999929) and 'Q' sym 1
# (71245000038, after the ms edge); each fires an order. Rate 2, and window 71245 also has two orders decided
# at 71245.5 and .6 ms. By frame rx both snapshot orders could sit in 71244: pass. By its trigger the sym-1 order
# was decided in 71245, with the other two: a real violation. Without those two it passes.
def trig_case(d, with_c):
    def tagged(r, did): b = bytearray(r); struct.pack_into('<H', b, 14, did); return bytes(b)
    def q(sym, ts): return tagged(rec(2, 0x04, msg=struct.pack('<BBHHH', ord('Q'), 0, 0, sym, 0) + b'\0' * 24, ts=ts), 7)
    def fire(sym, tok, fired, out, lat):
        o = order('B', sym, tok, 12050, 1)
        return [tagged(rec(2, 0x10, 1, peer_ip=12060, peer_port=(ord('B') << 8) | sym, aux=1, msg=o, ts=fired), 7),
                rec(2, 0x02, aux=lat, msg=o, ts=out)]
    recs = [rec(2, 0x20, 1, peer_ip=18, aux=2, ts=71000000000), q(0, 71244999929), q(1, 71245000038)]
    recs += fire(0, 1, 71245000010, 71245000017, 43) + fire(1, 2, 71245000120, 71245000127, 60)
    if with_c: recs += fire(0, 3, 71245500000, 71245500006, 40) + fire(1, 4, 71245600000, 71245600006, 40)
    write(f'{d}/trig.log', sorted(recs, key=lambda r: struct.unpack_from('<Q', r, 0)[0]))
    r = subprocess.run([sc, '--t2t-scale', 'k7', '--stall-ms', '0', f'{d}/trig.log'], capture_output=True, text=True)
    return r.returncode, r.stdout.count('VIOLATION trader rate')
with tempfile.TemporaryDirectory() as d:
    for with_c, want in ((False, (0, 0)), (True, (1, 1))):
        got = trig_case(d, with_c)
        if got != want: print(f'FAIL rate: trigger case {"with" if with_c else "without"} the 71245.5/.6 ms orders: exit {got[0]}, {got[1]} violations (want {want})'); rok = False
# Upper bound = the fired 0x10 record, not the OE-out copy: a TX stalled past the ms edge (OE-out 15 us after its
# 0x10 record) must not let the order move into the next window. Rate 1, Z decided at 38329.5 ms, A at 38329.99 ms
# with its copy at 38330.005 ms (t2t 1000 cycles): both were decided in 38329.
def stall_case(d):
    recs = [rec(2, 0x20, 1, peer_ip=18, aux=1, ts=38000000000)]
    for fired, out, lat, tok in ((38329500000, 38329500006, 45, 1), (38329990000, 38330005000, 1000, 2)):
        o = order('B', 0, tok, 12050, 1)
        recs += [rec(2, 0x10, 1, peer_ip=12060, peer_port=(ord('B') << 8) | 0, aux=1, msg=o, ts=fired),
                 rec(2, 0x02, aux=lat, msg=o, ts=out)]
    write(f'{d}/stall.log', recs)
    r = subprocess.run([sc, '--t2t-scale', 'k7', '--stall-ms', '0', f'{d}/stall.log'], capture_output=True, text=True)
    return r.returncode, r.stdout.count('VIOLATION trader rate')
# An order fired by a parameter write has no t2t (aux 0). Its decision is no earlier than the register-write record
# (0x20/0x0100) of the parameter the core handled last (0x20/1): ENABLE sym 0 (0xE50) written at W, core record at
# W + 60 ns, 0x10 at W + 80, copy at W + 87. Rate 2, two more orders decided at 38330.3 and .4 ms. W 10 ns before the
# 38330 ms edge: it may belong to 38329: pass (pinning it to its 0x10 stamp was a false alarm). W 10 ns after the
# edge: three in 38330: fail.
# early: the same parameter was also written at 38329 ms (its own core record then): the bound is the LATEST write
# at or before the 0x10 record, so W 10 ns after the edge still fails. trig: no register-write record, but the
# 0x10 record names a datagram whose 'Q' for the symbol is at W: that trigger bounds it too (W after the edge: fail).
def param_case(d, w, early=False, trig=False):
    def tagged(r, did): b = bytearray(r); struct.pack_into('<H', b, 14, did); return bytes(b)
    recs = [rec(2, 0x20, 1, peer_ip=18, aux=2, ts=38000000000)]
    if early: recs += [rec(2, 0x20, 0x0100, peer_ip=0xE50, aux=1, ts=38329000000), rec(2, 0x20, 1, peer_ip=5, aux=1, ts=38329000060)]
    if trig: recs += [tagged(rec(2, 0x04, msg=struct.pack('<BBHHH', ord('Q'), 0, 0, 0, 0) + b'\0' * 24, ts=w), 9)]
    else: recs += [rec(2, 0x20, 0x0100, peer_ip=0xE50, aux=1, ts=w), rec(2, 0x20, 1, peer_ip=5, peer_port=0, aux=1, ts=w + 60)]
    o = order('B', 0, 1, 12050, 1)
    recs += [tagged(rec(2, 0x10, 1, peer_ip=12060, peer_port=(ord('B') << 8) | 0, aux=1, msg=o, ts=w + 80), 9 if trig else 0),
             rec(2, 0x02, aux=0, msg=o, ts=w + 87)]
    for fired, tok in ((38330300000, 2), (38330400000, 3)):
        o = order('B', 0, tok, 12050, 1)
        recs += [rec(2, 0x10, 1, peer_ip=12060, peer_port=(ord('B') << 8) | 0, aux=1, msg=o, ts=fired),
                 rec(2, 0x02, aux=45, msg=o, ts=fired + 6)]
    write(f'{d}/param.log', recs)
    r = subprocess.run([sc, '--t2t-scale', 'k7', '--stall-ms', '0', f'{d}/param.log'], capture_output=True, text=True)
    return r.returncode, r.stdout.count('VIOLATION trader rate')
# trsim stamps an input's 'Q' copy, the 0x10 record and the order copy with the same `now` (the datagram's rx), and
# its core records carry the input's dgram id, so the trigger bound makes the span 0. Its t2t (aux, ns) is tens of
# us, so the frame-rx bound alone would leave a 50 us blind zone. Rate 1: A decided 10 us after the 38330 ms edge
# (t2t 50 us), B at 38330.5 ms: a real violation. Without dgram ids (trsim before this change) it passes.
def trsim_case(d, with_id):
    recs = [rec(2, 0x20, 1, peer_ip=18, aux=1, ts=38000000000)]
    for now, tok, did in ((38330010000, 1, 40), (38330500000, 2, 41)):
        o = order('B', 0, tok, 12050, 1)
        q = bytearray(rec(2, 0x04, msg=struct.pack('<BBHHH', ord('Q'), 0, 0, 0, 0) + b'\0' * 24, ts=now))
        f = bytearray(rec(2, 0x10, 1, peer_ip=12060, peer_port=(ord('B') << 8) | 0, aux=1, msg=o, ts=now))
        for x in (q, f): struct.pack_into('<H', x, 14, did if with_id or x is q else 0)
        recs += [bytes(q), bytes(f), rec(2, 0x02, aux=50000, msg=o, ts=now)]
    write(f'{d}/trsim.log', recs)
    r = subprocess.run([sc, '--stall-ms', '0', f'{d}/trsim.log'], capture_output=True, text=True)
    return r.returncode, r.stdout.count('VIOLATION trader rate')
# The K7 core samples now_ms one cycle before the pop that stamps the trigger record, so a trigger stamped at exactly
# ms + 0 may belong to the previous ms (R3's soak650, token 156234). Rate 2: one order at 38329.5 ms, the order T
# whose trigger 'Q' is at 38330 ms + OFF (0x10 at +80, copy at +87, t2t 45), two more at 38330.3 / .4 ms.
# OFF 0: T may be in 38329: pass. OFF 7 (one cycle later): T is in 38330 with the other two: fail.
def edge_case(d, off):
    def tagged(r, did): b = bytearray(r); struct.pack_into('<H', b, 14, did); return bytes(b)
    recs = [rec(2, 0x20, 1, peer_ip=18, aux=2, ts=38000000000)]
    for t0, tok, did in ((38329500000, 1, 0), (38330000000 + off, 2, 9), (38330300000, 3, 0), (38330400000, 4, 0)):
        o = order('B', 0, tok, 12050, 1)
        if did: recs.append(tagged(rec(2, 0x04, msg=struct.pack('<BBHHH', ord('Q'), 0, 0, 0, 0) + b'\0' * 24, ts=t0), did))
        recs += [tagged(rec(2, 0x10, 1, peer_ip=12060, peer_port=(ord('B') << 8) | 0, aux=1, msg=o, ts=t0 + 80), did),
                 rec(2, 0x02, aux=45, msg=o, ts=t0 + 87)]
    write(f'{d}/edge.log', recs)
    r = subprocess.run([sc, '--t2t-scale', 'k7', '--stall-ms', '0', f'{d}/edge.log'], capture_output=True, text=True)
    return r.returncode, r.stdout.count('VIOLATION trader rate')
with tempfile.TemporaryDirectory() as d:
    for name, got, want in (('trigger at ms + 0', edge_case(d, 0), (0, 0)),
                            ('trigger at ms + 7 ns', edge_case(d, 7), (1, 1)),
                            ('stalled TX', stall_case(d), (1, 1)),
                            ('param write 10 ns before the edge', param_case(d, 38329999990), (0, 0)),
                            ('param write 10 ns after the edge', param_case(d, 38330000010), (1, 1)),
                            ('param written twice, latest 10 ns after the edge', param_case(d, 38330000010, early=True), (1, 1)),
                            ('aux 0, no register write, trigger after the edge', param_case(d, 38330000010, trig=True), (1, 1)),
                            ('trsim, trigger by dgram id', trsim_case(d, True), (1, 1)),
                            ('trsim, no dgram ids (frame bound)', trsim_case(d, False), (0, 0))):
        if got != want: print(f'FAIL rate: {name}: exit {got[0]}, {got[1]} violations (want {want})'); rok = False
print('PASS rate: decision-time windows (killB / sw500 false positives gone; bursts inside a window, at its start, '
      'by trigger record (1-cycle latch slack), after a stalled TX, by a parameter write and on trsim records caught)' if rok else 'FAIL rate')

# exchange OE in -> first response: the first output datagram to that peer created AFTER the input (later dgram id,
# mod 2^16). R3's sw500 case: an 'E' to the flow client's resting order (dgram 51203) left 12 ns after the client's
# new order came in (dgram 51206); the response to that order is dgram 51208, 211 ns after. Also across the wrap.
def ex_case(d, base):
    def hdr(code, did, ts, peer_port):
        b = bytearray(rec(1, 0x05, code, peer_ip=0x0A1E0002, peer_port=peer_port, msg=struct.pack('<H', 0x454F), ts=ts))
        struct.pack_into('<H', b, 14, did & 0xFFFF); return bytes(b)
    write(f'{d}/ex.log', [hdr(1, base + 3, 1000, 9002), hdr(2, base, 1012, 9002), hdr(2, base + 5, 1211, 9002)])
    r = subprocess.run([sc, '--stall-ms', '0', f'{d}/ex.log'], capture_output=True, text=True)
    return [l.strip() for l in r.stdout.splitlines() if 'OE in -> first response' in l]
eok = True
with tempfile.TemporaryDirectory() as d:
    for base in (51203, 65534):
        got = ex_case(d, base)
        if got != ['OE in -> first response (ns): n 1  min 211  p50 211  p90 211  p99 211  max 211 ns']:
            print(f'FAIL exchange pairing (dgram {base}): {got}'); eok = False
print('PASS exchange: OE in -> first response skips an output created before the input (also across the id wrap)'
      if eok else 'FAIL exchange')

# order -> first response across a dgram id wrap: the K7 logs an order's OE-out copy BEFORE its header (0x05/2),
# trsim after. 70000 input datagrams wrap the 16-bit id; the second order reuses the first one's id. Each response
# comes 1184 ns after the header, so both latencies must be 1184 ns (pairing with the stale header: ~0.7 s).
def wrap_case(d, k7_order):
    recs, ts = [], 1000000
    def send(did, tok):
        nonlocal ts
        o = order('B', 0, tok, 12050, 1)
        oe = rec(2, 0x02, aux=40, msg=o, ts=ts)
        hd = rec(2, 0x05, 2, msg=struct.pack('<H', 0x454F), ts=ts + 6)
        pair = [oe, hd] if k7_order else [hd, oe]
        for x in pair: recs.append(bytearray(x)); struct.pack_into('<H', recs[-1], 14, did)
        recs.append(rec(2, 0x01, msg=execd('B', 'R', 0, 100, tok, 12050, 1, 0x8001, tok, 0), ts=ts + 6 + 1184))
    for k in range(70000):
        did = k & 0xFFFF
        if k in (100, 65636): send(did, k + 1); continue
        recs.append(bytearray(rec(2, 0x05, 1, ts=ts))); struct.pack_into('<H', recs[-1], 14, did)
        ts += 10000
    write(f'{d}/wrap.log', recs)
    r = subprocess.run([sc, '--t2t-scale', 'k7', '--stall-ms', '0', f'{d}/wrap.log'], capture_output=True, text=True)
    return [l.strip() for l in r.stdout.splitlines() if 'order -> first response' in l]
wok = True
with tempfile.TemporaryDirectory() as d:
    for k7 in (True, False):
        got = wrap_case(d, k7)
        if got != ['order -> first response (ns): n 2  min 1184  p50 1184  p90 1184  p99 1184  max 1184 ns']:
            print(f'FAIL wrap ({"K7" if k7 else "trsim"} record order): {got}'); wok = False
print('PASS wrap: order -> first response pairs each order with its own header across a dgram id wrap (K7 and trsim order)'
      if wok else 'FAIL wrap')

# K7 FCS speculation: an order killed on the wire (0x30/0x0122) ends with the shell's synthetic 'C' (reason 'V',
# under a header record of code 3). simcheck counts it (trader.spec_aborts, trader.spec_rollbacks), adds no RTT for
# the 'C', and flags nothing.
def canceled(sym, token, reason):
    return struct.pack('<BBBBHHIIII', ord('C'), ord(reason), 0, 0, sym, 100, token, 0, 3, 0) + struct.pack('<Q', 0)
with tempfile.TemporaryDirectory() as d:
    o = order('B', 0, 1, 12050, 3)
    write(f'{d}/sp.log', [
        rec(2, 0x10, 1, peer_ip=12060, peer_port=(ord('B') << 8) | 0, aux=3, msg=o, ts=1000),
        rec(2, 0x02, aux=20, msg=o, ts=1100),
        rec(2, 0x30, 0x011B, ts=1150), rec(2, 0x30, 0x0121, aux=(0x011B << 16) | 1, ts=1160),
        rec(2, 0x30, 0x0122, aux=2, msg=o, ts=1200),
        rec(2, 0x05, 3, ts=1210), rec(2, 0x01, msg=canceled(0, 1, 'V'), ts=1210)])
    r = subprocess.run([sc, '--t2t-scale', 'k7', '--stall-ms', '0', '--json', f'{d}/sp.json', f'{d}/sp.log'],
                       capture_output=True, text=True)
    j = open(f'{d}/sp.json').read()
    sok = ('1 datagrams rolled back, 1 orders aborted' in r.stdout and 'trader.spec_aborts' in j
           and 'order -> first response (ns): n 0' in r.stdout and 'tick-to-trade (ns): n 0' in r.stdout)
    print('PASS spec: rollback / abort counted, the synthetic C adds no RTT' if sok else 'FAIL spec:\n' + r.stdout + j)
    ok = ok and sok
# self-cross (review-am, PR #25/#26): both 'E's of one match to ONE session, resting ('A') then aggressor ('R'), two
# different tokens: legal (positive control, the run logs have none); the pair the other way round: "OE symbol order".
def accepted(side, sym, user, token, px, qty, ref):
    return struct.pack('<BBBBHHIIIIQ', ord('A'), ord(side), 0, 0, sym, user, token, px, qty, ref, 900)
def selfcross(d, swap):
    sess = dict(peer_ip=0x0A1E0002, peer_port=9002)
    ea = rec(1, 0x02, **sess, msg=execd('S', 'A', 0, 2, 5, 12050, 3, 0x4000, 1, 0))
    er = rec(1, 0x02, **sess, msg=execd('B', 'R', 0, 2, 6, 12050, 3, 0x8001, 1, 0))
    write(f'{d}/sx.log', [
        rec(1, 0x03, msg=md_add('S', 0, 0x4000, 12050, 3)),
        rec(1, 0x02, **sess, msg=accepted('S', 0, 2, 5, 12050, 3, 0x4000)),   # the session's resting sell, token 5
        rec(1, 0x02, **sess, msg=accepted('B', 0, 2, 6, 12050, 3, 0x8001)),   # its own IOC buy crossing it, token 6
        er if swap else ea, ea if swap else er,
        rec(1, 0x03, msg=md_exec('S', 0, 0x4000, 12050, 3, 1))])
    r = subprocess.run([sc, '--stall-ms', '0', f'{d}/sx.log'], capture_output=True, text=True)
    return r.returncode, r.stdout.count('VIOLATION OE symbol order'), r.stdout
with tempfile.TemporaryDirectory() as d:
    a, b = selfcross(d, False), selfcross(d, True)
    xok = a[:2] == (0, 0) and b[0] == 1 and b[1] >= 1
    print('PASS selfcross: resting then aggressor E of one match on one session passes; the other order is flagged' if xok
          else f'FAIL selfcross: in order {a[:2]}, swapped {b[:2]}\n' + a[2] + b[2])
sys.exit(0 if ok and rok and wok and eok and xok else 1)
