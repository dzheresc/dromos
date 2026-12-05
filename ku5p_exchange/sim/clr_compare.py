#!/usr/bin/env python3
"""clr_compare.py N1_DUMP N2_DUMP: compare tb_clr frame dumps of the single engine (N1) and the per-symbol engines (N2).

doc/symeng.md: CLEAR and the snapshot stay exactly as protocol.md says, with live traffic on both engines.
Checks (refs mapped N2 -> N1 through the order tokens of the OE 'A's; ts fields masked):
  1. every SNAPSHOT MD datagram: header (count, seq, epoch, flags) and messages byte-identical, same number of them;
  2. the CLEAR's MD datagrams (from the first 'X' to the epoch change): byte-identical, packing included;
  3. the CLEAR's OE 'C' 'K' responses: identical per (session, symbol) in order (OE for different symbols may
     interleave, user rule);
  4. per symbol, the whole sequenced MD message stream equal up to a consistent bijection of refs and match ids;
  5. MD seq gap-free per lane and epoch; the new epoch starts at seq 1; one epoch change.
Prints PASS / FAIL lines.
"""
import struct
import sys
from collections import defaultdict

MDPORT = 9100


def inputs(path):
    """the engines' input order from the dump: list of (epoch index 0/1, symbol, token)"""
    out, ep = [], 0
    for line in open(path):
        w = line.split()
        if w[0] == "K":
            ep += 1
        elif w[0] == "I":
            out.append((ep, int(w[1]), int(w[2])))
    return out


def frames(path):
    out = []
    for line in open(path):
        w = line.split()
        if len(w) != 2:
            continue
        lane, h = w
        b = bytes.fromhex(h)
        if len(b) < 58 or b[12:14] != b"\x08\x00":
            continue
        sport, dport = struct.unpack(">HH", b[34:38])
        cnt, ver = b[44], b[45]
        seq, = struct.unpack("<I", b[46:50])
        hdr = {"lane": int(lane), "sport": sport, "dport": dport, "count": cnt, "seq": seq, "epoch": b[50],
               "flags": b[51], "msgs": [b[58 + 32 * i: 90 + 32 * i] for i in range(cnt)]}
        out.append(hdr)
    return out


def mask_ts(m):
    t = chr(m[0])
    # ts at bytes 24..31 in every message type that has one ('E' OE has none: match id / leaves there)
    if t in "AXQCJ" or (t == "E" and False):
        return m[:24] + b"\0" * 8
    return m


def run(path):
    fs = frames(path)
    tok_ref = {}
    for f in fs:
        if f["sport"] == 9000:
            for m in f["msgs"]:
                if m[0:1] == b"A":
                    tok, = struct.unpack("<I", m[8:12])
                    ref, = struct.unpack("<I", m[20:24])
                    tok_ref[tok] = ref
    md = [f for f in fs if f["dport"] == MDPORT and f["lane"] == 1]
    oe = [f for f in fs if f["sport"] == 9000]
    return fs, tok_ref, md, oe


def main():
    err = 0

    def fail(s):
        nonlocal err
        err += 1
        if err <= 20:
            print("FAIL", s)

    live = "--live" in sys.argv
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    _, t1, md1, oe1 = run(args[0])
    _, t2, md2, oe2 = run(args[1])
    in1, in2 = inputs(args[0]), inputs(args[1])
    print(f"mode {'live' if live else 'quiesced'}: inputs N1 {len(in1)}, N2 {len(in2)}")
    # epoch membership per token: identical in both modes (live: the CLEAR's boundary must not move a token)
    m1 = {t: e for e, s, t in in1}
    m2 = {t: e for e, s, t in in2}
    moved = [t for t in m1 if m2.get(t) != m1[t]] + [t for t in m2 if t not in m1]
    if moved:
        fail(f"epoch membership: {len(moved)} tokens differ (first {moved[:5]})")
    # per (epoch, symbol) input order
    def per_sym_in(inp):
        d = defaultdict(list)
        for e, s, t in inp:
            d[(e, s)].append(t)
        return d
    o1, o2 = per_sym_in(in1), per_sym_in(in2)
    same_order = {k for k in set(o1) | set(o2) if o1.get(k) == o2.get(k)}
    if not live and in1 != in2:
        fail("quiesced: the engines' input order differs between the runs (the quiescing did not hold)")
    ref21 = {}
    for tok, r2 in t2.items():
        if tok in t1:
            ref21[r2] = t1[tok]
    print(f"N1: {len(md1)} MD / {len(oe1)} OE datagrams; N2: {len(md2)} MD / {len(oe2)} OE; {len(ref21)} refs mapped")

    def mapref(m):
        t = chr(m[0])
        if t == "X":
            r, = struct.unpack("<I", m[8:12])
            return m[:8] + struct.pack("<I", ref21.get(r, 0xDEADBEEF)) + m[12:]
        if t == "C":
            r, = struct.unpack("<I", m[20:24])
            return m[:20] + struct.pack("<I", ref21.get(r, 0xDEADBEEF)) + m[24:]
        return m

    # 1. snapshots
    s1 = [f for f in md1 if f["flags"] & 1]
    s2 = [f for f in md2 if f["flags"] & 1]
    if len(s1) != len(s2) or not s1:
        fail(f"snapshot datagrams: N1 {len(s1)}, N2 {len(s2)}")
    for f in s2:          # both modes: one datagram of the 4 symbols' 'Q's in order
        if f["count"] != 4 or [m[0:1] for m in f["msgs"]] != [b"Q"] * 4 or \
           [struct.unpack("<H", m[4:6])[0] for m in f["msgs"]] != [0, 1, 2, 3]:
            fail(f"N2 snapshot seq {f['seq']}: not 4 'Q's for symbols 0..3")
    for i, (a, b) in enumerate(zip(s1, s2) if not live else []):   # live: contents depend on timing
        ka = (a["count"], a["seq"], a["epoch"], a["flags"], [mask_ts(m) for m in a["msgs"]])
        kb = (b["count"], b["seq"], b["epoch"], b["flags"], [mask_ts(m) for m in b["msgs"]])
        if ka != kb:
            fail(f"snapshot {i}: N1 count {a['count']} seq {a['seq']} ep {a['epoch']} / N2 count {b['count']} seq {b['seq']} ep {b['epoch']}"
                 f" ({'messages differ' if ka[4] != kb[4] else 'header differs'})")
    print(f"snapshots: {len(s1)} / {len(s2)} datagrams, each {s1[0]['count'] if s1 else 0} 'Q's")

    # 2. the CLEAR's MD datagrams: from the first datagram with an 'X' to the epoch change (sequenced only)
    def clear_md(md):
        seqd = [f for f in md if not f["flags"] & 1]
        start = next((i for i, f in enumerate(seqd) if any(m[0:1] == b"X" for m in f["msgs"])), None)
        if start is None:
            return []
        ep = seqd[start]["epoch"]
        return [f for f in seqd[start:] if f["epoch"] == ep]
    c1, c2 = clear_md(md1), clear_md(md2)
    if not c1 or len(c1) != len(c2):
        fail(f"CLEAR MD datagrams: N1 {len(c1)}, N2 {len(c2)}")
    nx = 0
    for i, (a, b) in enumerate(zip(c1, c2)):
        ka = (a["count"], a["seq"], a["epoch"], [mask_ts(m) for m in a["msgs"]])
        kb = (b["count"], b["seq"], b["epoch"], [mask_ts(mapref(m)) for m in b["msgs"]])
        nx += sum(m[0:1] == b"X" for m in a["msgs"])
        if ka != kb:
            fail(f"CLEAR MD datagram {i}: N1 count {a['count']} seq {a['seq']} / N2 count {b['count']} seq {b['seq']}"
                 f" ({'messages differ' if ka[3] != kb[3] else 'header differs'})")
    print(f"CLEAR MD: {len(c1)} / {len(c2)} datagrams, {nx} 'X's, types {''.join(chr(m[0]) for f in c1 for m in f['msgs'])[-8:]} (last 8)")

    # 3. OE 'C' 'K' per (session port, symbol)
    def ck(oe, mp):
        d = defaultdict(list)
        for f in oe:
            for m in f["msgs"]:
                if m[0:2] == b"CK":
                    sym, = struct.unpack("<H", m[4:6])
                    d[(f["dport"], sym)].append(mask_ts(mp(m)))
        return d
    k1, k2 = ck(oe1, lambda m: m), ck(oe2, mapref)
    if k1 != k2 or not k1:
        for key in sorted(set(k1) | set(k2)):
            if k1.get(key) != k2.get(key):
                fail(f"OE 'C' 'K' to port {key[0]} sym {key[1]}: N1 {len(k1.get(key, []))}, N2 {len(k2.get(key, []))} (or contents differ)")
    print(f"OE 'C' 'K': {sum(len(v) for v in k1.values())} / {sum(len(v) for v in k2.values())} over {len(k1)} (session, symbol)")

    # 4. per symbol MD streams up to a ref / match-id bijection (sequenced MD, old and new epoch)
    def per_sym(md):
        d = defaultdict(list)
        for f in md:
            if f["flags"] & 1:
                continue
            for m in f["msgs"]:
                sym, = struct.unpack("<H", m[4:6])
                d[(f["epoch"], sym)].append(m)
        return d
    p1, p2 = per_sym(md1), per_sym(md2)
    bij_r, bij_m, inv_r, inv_m = {}, {}, {}, {}

    def bij(fwd, inv, a, b):
        # two-way (review-am B3): b -> a and a -> b must both stay one-to-one
        return fwd.setdefault(b, a) == a and inv.setdefault(a, b) == b

    cur_ep = [0]

    def same(a, b):
        if a[0] != b[0] or len(a) != len(b):
            return False
        t = chr(a[0])
        if t in "AX":
            ra, = struct.unpack("<I", a[8:12]); rb, = struct.unpack("<I", b[8:12])
            if not bij(bij_r, inv_r, ra, rb):
                return False
            return mask_ts(a)[12:] == mask_ts(b)[12:] and a[:8] == b[:8]
        if t == "E":
            ra, = struct.unpack("<I", a[8:12]); rb, = struct.unpack("<I", b[8:12])
            ma, = struct.unpack("<I", a[20:24]); mb, = struct.unpack("<I", b[20:24])
            # match ids restart at every epoch: the bijection is per epoch
            if not bij(bij_r, inv_r, ra, rb) or not bij(bij_m, inv_m, (cur_ep[0], ma), (cur_ep[0], mb)):
                return False
            return a[:8] == b[:8] and a[12:20] == b[12:20]
        return mask_ts(a) == mask_ts(b)
    nm = 0
    ndiff = 0
    for key in sorted(set(p1) | set(p2)):
        a, b = p1.get(key, []), p2.get(key, [])
        cur_ep[0] = key[0]
        ik = (key[0] - min(e for e, _ in p1), key[1])         # MD epoch number -> input epoch index
        if ik not in same_order:
            print(f"MD epoch {key[0]} sym {key[1]}: input order differs (timing), not compared ({len(a)} / {len(b)} messages)")
            ndiff += 1
            if not live:
                fail(f"quiesced: input order differs for epoch {key[0]} sym {key[1]}")
            continue
        nm += len(a)
        if len(a) != len(b):
            fail(f"MD epoch {key[0]} sym {key[1]}: N1 {len(a)} messages, N2 {len(b)}")
            continue
        for i, (x, y) in enumerate(zip(a, b)):
            if not same(x, y):
                fail(f"MD epoch {key[0]} sym {key[1]} message {i}: N1 '{chr(x[0])}' N2 '{chr(y[0])}' differ (bijection)")
                break
    # (review-am) the skip path must not hide everything: FAIL if every stream, or every stream of one epoch, is skipped
    eps_all = defaultdict(int); eps_skip = defaultdict(int)
    for key in set(p1) | set(p2):
        eps_all[key[0]] += 1
        if (key[0] - min(e for e, _ in p1), key[1]) not in same_order:
            eps_skip[key[0]] += 1
    for e in eps_all:
        if eps_skip[e] == eps_all[e]:
            fail(f"live: every symbol stream of MD epoch {e} skipped (input order differs): nothing compared")
    print(f"per-symbol MD: {ndiff} of {len(set(p1) | set(p2))} streams skipped (input order differs); {nm} messages over {len(p1)} (epoch, symbol) streams, {len(bij_r)} refs / {len(bij_m)} match ids in the bijection")

    # 6. OE per session (review-am B3): seq gap-free per epoch, the new epoch from 1, every 'C' 'K' in the old epoch
    for name, oe in (("N1", oe1), ("N2", oe2)):
        exp, eps, ck_ep = {}, set(), set()
        for f in oe:
            key = f["dport"]
            eps.add(f["epoch"])
            if any(m[0:2] == b"CK" for m in f["msgs"]):
                ck_ep.add(f["epoch"])
            e = exp.get(key)
            if e is None or e[0] != f["epoch"]:
                if e is not None and f["seq"] != 1:
                    fail(f"{name}: OE port {key} epoch {f['epoch']} starts at seq {f['seq']}")
            elif f["seq"] != e[1]:
                fail(f"{name}: OE port {key} seq {f['seq']}, expected {e[1]}")
            exp[key] = (f["epoch"], f["seq"] + f["count"])
        if len(ck_ep) != 1 or min(eps) not in ck_ep:
            fail(f"{name}: 'C' 'K' in epochs {sorted(ck_ep)}, want only the old one {min(eps)}")
    print(f"OE per session: seq gap-free per epoch, new epoch from 1, 'C' 'K' in the old epoch")

    # 5. MD seq per run: gap-free per epoch, new epoch at 1, one epoch change
    for name, md in (("N1", md1), ("N2", md2)):
        exp, ep, changes = None, None, 0
        for f in md:
            if ep is not None and f["epoch"] != ep:
                changes += 1
                exp = None
                if f["seq"] != 1:
                    fail(f"{name}: epoch {f['epoch']} starts at MD seq {f['seq']}")
            ep = f["epoch"]
            if f["flags"] & 1:
                if exp is not None and f["seq"] != exp:
                    fail(f"{name}: snapshot seq {f['seq']}, next sequenced {exp}")
                continue
            if exp is not None and f["seq"] != exp:
                fail(f"{name}: MD seq {f['seq']}, expected {exp}")
            exp = f["seq"] + f["count"]
        if changes != 1:
            fail(f"{name}: {changes} epoch changes on MD, want 1")
    print("PASS clr_compare" if err == 0 else f"FAIL clr_compare: {err} errors")
    sys.exit(1 if err else 0)


if __name__ == "__main__":
    main()
