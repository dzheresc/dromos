#!/usr/bin/env python3
# mutate.py: apply one targeted corruption to a trading_sim log set, for test_simcheck.sh.
#   mutate.py IN_DIR OUT_DIR MUTATION      (files: exsim.log trsim.log flow.log md.log)
import os, shutil, struct, sys
src, dst, mut = sys.argv[1], sys.argv[2], sys.argv[3]
TRADER = int(sys.argv[4]) if len(sys.argv) > 4 else 29200   # the trader's OE source port in these logs
os.makedirs(dst, exist_ok=True)
for f in os.listdir(src): shutil.copy(os.path.join(src, f), dst)
def load(n): b = open(os.path.join(dst, n), 'rb').read(); return [bytearray(b[i:i+64]) for i in range(0, len(b), 64)]
def save(n, recs, renumber=True):
    if renumber:
        for i, r in enumerate(recs): struct.pack_into('<I', r, 16, i + 1)
    open(os.path.join(dst, n), 'wb').write(b''.join(bytes(r) for r in recs))
kind = lambda r: r[9]
code = lambda r: struct.unpack_from('<H', r, 12)[0]
mtype = lambda r: chr(r[32])
def first(recs, pred):
    for i, r in enumerate(recs):
        if pred(r): return i
    raise SystemExit('mutation target not found')
if mut == 'dup_fill':          # the trader counts one fill twice
    t = load('trsim.log'); i = first(t, lambda r: kind(r) == 0x01 and mtype(r) == 'E'); t.insert(i + 1, bytearray(t[i])); save('trsim.log', t)
elif mut == 'missing_fill':    # a fill the exchange sent never reached the trader
    t = load('trsim.log'); i = first(t, lambda r: kind(r) == 0x01 and mtype(r) == 'E'); del t[i]; save('trsim.log', t)
elif mut == 'lost_md_add':     # the exchange's MD is missing an 'A'
    e = load('exsim.log'); i = first(e, lambda r: kind(r) == 0x03 and mtype(r) == 'A'); del e[i]; save('exsim.log', e)
elif mut == 'crossed':         # a crossed top of book (and so an L3 mismatch)
    e = load('exsim.log'); i = first(e, lambda r: kind(r) == 0x03 and mtype(r) == 'Q' and (r[33] & 3) == 3)
    bid, ask = struct.unpack_from('<I', e[i], 40)[0], struct.unpack_from('<I', e[i], 48)[0]
    struct.pack_into('<I', e[i], 40, ask + 1); save('exsim.log', e)
elif mut == 'md_seq':          # the exchange skips MD sequence numbers
    e = load('exsim.log'); i = first(e, lambda r: kind(r) == 0x05 and code(r) == 2 and struct.unpack_from('<H', r, 32)[0] == 0x444D and (r[41] & 1) == 0 and struct.unpack_from('<I', r, 36)[0] > 10)
    did = struct.unpack_from('<H', e[i], 14)[0]
    for r in e:
        if kind(r) == 0x05 and struct.unpack_from('<H', r, 14)[0] == did: struct.pack_into('<I', r, 36, struct.unpack_from('<I', r, 36)[0] + 5)
    save('exsim.log', e)
elif mut == 'pos_limit':       # a position past max_pos
    t = load('trsim.log'); i = first(t, lambda r: kind(r) == 0x20 and code(r) == 3); struct.pack_into('<i', t[i], 20, 1000); save('trsim.log', t)
elif mut == 'lost_record':     # a log record dropped (log_seq gap)
    t = load('trsim.log'); del t[len(t) // 2]; save('trsim.log', t, renumber=False)
elif mut == 'socket_drop':     # the client's kernel socket dropped datagrams
    m = load('md.log'); r = bytearray(m[-1]); r[9] = 0x30; struct.pack_into('<H', r, 12, 12); struct.pack_into('<I', r, 20, 3); m.append(r); save('md.log', m)
elif mut == 'pos_final':       # the trader's last position disagrees with the exchange's fills
    t = load('trsim.log'); i = [k for k, r in enumerate(t) if kind(r) == 0x20 and code(r) == 3][-1]
    p = struct.unpack_from('<i', t[i], 20)[0]; struct.pack_into('<i', t[i], 20, p - 1 if p > 0 else p + 1); save('trsim.log', t)
elif mut == 'drop_resting_e':  # one resting OE 'E' (not to the trader) missing from the exchange log
    e = load('exsim.log'); i = first(e, lambda r: kind(r) == 0x02 and mtype(r) == 'E' and chr(r[34]) == 'A' and struct.unpack_from('<H', r, 24)[0] != TRADER)
    del e[i]; save('exsim.log', e)
elif mut == 'clear_resting':   # a CLEAR-done record while orders still rest
    e = load('exsim.log'); i = first(e, lambda r: kind(r) == 0x03 and mtype(r) == 'A')
    r = bytearray(64); r[8] = 1; r[9] = 0x20; struct.pack_into('<H', r, 12, 1); e.insert(i + 1, r); save('exsim.log', e)
elif mut in ('oe_gap', 'md_gap', 'tr_drop'):  # trader shell records: OE response gap, MD gap, transport drop
    t = load('trsim.log'); r = bytearray(t[-1]); r[9] = 0x30
    struct.pack_into('<H', r, 12, {'oe_gap': 0x011A, 'md_gap': 0x0118, 'tr_drop': 0x011B}[mut]); t.append(r); save('trsim.log', t)
elif mut in ('client_l3', 'client_timeout', 'client_cleanup'):
    f = 'md.log' if mut == 'client_l3' else 'flow.log'
    m = load(f); r = bytearray(m[-1]); r[9] = 0x30
    struct.pack_into('<H', r, 12, {'client_l3': 6, 'client_timeout': 1, 'client_cleanup': 10}[mut]); m.append(r); save(f, m)
elif mut == 'ex_drop':         # an exchange transport drop
    e = load('exsim.log'); r = bytearray(e[-1]); r[9] = 0x30; struct.pack_into('<H', r, 12, 0x0110); e.append(r); save('exsim.log', e)
elif mut == 'tif_day':         # a trader order that is not IOC
    t = load('trsim.log'); i = first(t, lambda r: kind(r) == 0x02 and mtype(r) == 'O'); t[i][34] = 0; save('trsim.log', t)
elif mut == 'mixed':           # an exchange record spliced into the trader log
    e = load('exsim.log'); t = load('trsim.log'); t.insert(len(t) // 2, bytearray(e[len(e) // 2])); save('trsim.log', t)
elif mut == 'rate_burst':      # three extra orders in the same 1 ms window as one the trader sent
    # (an order whose decision span [ts - t2t, ts] lies inside one window, so the copies can't be in another one)
    ts = lambda r: struct.unpack_from('<Q', r, 0)[0]; aux = lambda r: struct.unpack_from('<I', r, 28)[0]
    t = load('trsim.log'); i = first(t, lambda r: kind(r) == 0x02 and mtype(r) == 'O' and (ts(r) - aux(r) - 2) // 1000000 == ts(r) // 1000000)
    for _ in range(3): t.insert(i + 1, bytearray(t[i]))
    save('trsim.log', t)
elif mut == 'fault_record':    # an exsim test-fault record in a run that doesn't expect faults
    e = load('exsim.log'); r = bytearray(e[-1]); r[9] = 0x30; struct.pack_into('<H', r, 12, 0x0130); struct.pack_into('<I', r, 28, 3); e.append(r); save('exsim.log', e)
elif mut in ('stall', 'stall_lost', 'stall_slow', 'timeout_real'):
    # a 50 ms freeze of every log (not for timeout_real), then a trader timeout 0.1 ms after it (token unseen, so its
    # window starts at t - ack); stall: its late response 0.5 ms later (excused); stall_lost: no response (a lost
    # order: real); stall_slow: the response 30 ms later, slower than ack even without the freeze (real)
    e = load('exsim.log'); split = struct.unpack_from('<Q', e[len(e) // 2], 0)[0]
    gap = 0 if mut == 'timeout_real' else 50000000
    logs = {}
    for f in ('exsim.log', 'trsim.log', 'flow.log', 'md.log'):
        recs = load(f)
        for r in recs:
            t = struct.unpack_from('<Q', r, 0)[0]
            if t > split: struct.pack_into('<Q', r, 0, t + gap)
        logs[f] = recs
    t = logs['trsim.log']; at = split + gap + 100000
    TOKEN = 0x7FFFFF01
    def err(ts, c):
        r = bytearray(t[0]); r[32:] = bytes(32)
        struct.pack_into('<Q', r, 0, ts); r[9] = 0x30; struct.pack_into('<HH', r, 12, c, 0)
        struct.pack_into('<IHHI', r, 20, TOKEN, 0, 0, 0)
        i = next((k for k, x in enumerate(t) if struct.unpack_from('<Q', x, 0)[0] > ts), len(t)); t.insert(i, r)
    err(at, 3)
    if mut == 'stall': err(at + 500000, 4)
    if mut == 'stall_slow': err(at + 30000000, 4)
    for f, recs in logs.items(): save(f, recs)
elif mut in ('oe_e_before_a', 'oe_after_final', 'oe_leaves', 'oe_sym_swap', 'oe_match_swap', 'oe_match_dup', 'oe_selfcross_swap', 'oe_cross_sym_swap'):
    # OE response order (simcheck "OE token order" / "OE symbol order"). tok/sym/leaves/match: message offsets 8/4/28/24.
    u32 = lambda r, o: struct.unpack_from('<I', r, 32 + o)[0]
    u16 = lambda r, o: struct.unpack_from('<H', r, 32 + o)[0]
    peer = lambda r: struct.unpack_from('<H', r, 24)[0]
    if mut == 'oe_e_before_a':      # trader side: a fill received before its own 'A' (swap the two records' payloads)
        t = load('trsim.log')
        j = first(t, lambda r: kind(r) == 0x01 and mtype(r) == 'E')
        i = max(k for k in range(j) if kind(t[k]) == 0x01 and mtype(t[k]) == 'A' and u32(t[k], 8) == u32(t[j], 8))
        t[i][32:], t[j][32:] = bytes(t[j][32:]), bytes(t[i][32:]); save('trsim.log', t)
    elif mut == 'oe_after_final':   # trader side: the final 'E' (leaves 0) received twice: a response after the final
        t = load('trsim.log'); i = first(t, lambda r: kind(r) == 0x01 and mtype(r) == 'E' and u32(r, 28) == 0)
        t.insert(i + 1, bytearray(t[i])); save('trsim.log', t)
    elif mut == 'oe_leaves':        # exchange side: a partial fill's next 'E' with leaves not below the previous
        e = load('exsim.log'); last = {}
        for k, r in enumerate(e):
            if kind(r) == 0x02 and mtype(r) == 'E':
                key = (peer(r), u32(r, 8))
                if key in last and u32(e[last[key]], 28) > 0:
                    struct.pack_into('<I', e[k], 32 + 28, u32(e[last[key]], 28)); break
                last[key] = k
        else: raise SystemExit('mutation target not found')
        save('exsim.log', e)
    else:                           # exchange side, to the trader: two consecutive first responses ('A') swapped
        e = load('exsim.log')
        tr = [k for k, r in enumerate(e) if kind(r) == 0x02 and peer(r) == TRADER]
        if mut == 'oe_match_dup':   # review-am nit: one token's partial fill repeated with the same match id and lower
            # leaves (token order stays valid): equal match ids are a self-cross only with two different tokens
            k = next(k for k, r in enumerate(e) if kind(r) == 0x02 and mtype(r) == 'E' and u32(r, 28) > 0)
            d = bytearray(e[k]); struct.pack_into('<I', d, 32 + 28, u32(e[k], 28) - 1)
            e.insert(k + 1, d); save('exsim.log', e); raise SystemExit(0)
        if mut == 'oe_selfcross_swap':  # review-am nit: an aggressor-before-resting pair on one session: an EXTRA aggressor
            # 'E' (another token, liquidity 'R', same match id) inserted just BEFORE a resting 'E' (liquidity 'A'); not a swap
            # of an existing pair (the logs have no self-cross), so fill consistency also flags it ("2 aggressor E")
            k = next(k for k, r in enumerate(e) if kind(r) == 0x02 and mtype(r) == 'E' and r[34] == ord('A'))
            d = bytearray(e[k]); d[34] = ord('R'); struct.pack_into('<I', d, 32 + 8, 0x7FFFFFF0)
            e.insert(k, d); save('exsim.log', e); raise SystemExit(0)
        if mut == 'oe_match_swap':  # two 'E' to the trader on one symbol: match ids swapped (only the match ids)
            es = [k for k in tr if mtype(e[k]) == 'E']
            a, b = next((x, y) for x, y in zip(es, es[1:]) if u16(e[x], 4) == u16(e[y], 4))
            ma, mb = u32(e[a], 24), u32(e[b], 24)
            struct.pack_into('<I', e[a], 32 + 24, mb); struct.pack_into('<I', e[b], 32 + 24, ma)
        else:
            same = mut == 'oe_sym_swap'   # the later trader 'A' moved in front of the earlier one (its own E/C stay after it)
            As = [k for k in tr if mtype(e[k]) == 'A']
            a, b = next((x, y) for x, y in zip(As, As[1:]) if (u16(e[x], 4) == u16(e[y], 4)) == same)
            e.insert(a, e.pop(b))
        save('exsim.log', e)
elif mut in ('jr_swap', 'late_1024'):
    # review-am (PR #25), on the exchange's OE-out to the flow client (peer port TRADER - 198 = 29002 in run.sh logs):
    # jr_swap: a same-symbol 'C' 'U' moved ahead of an earlier first response and turned into a 'J' 'R' (a 'J' 'R'
    # stays in its symbol's order: must be flagged); late_1024: a client 'A' moved after > 1024 later tokens (a long
    # delay, not a token restart: must be flagged)
    P = TRADER - 198
    e = load('exsim.log')
    u32 = lambda r, o: struct.unpack_from('<I', r, 32 + o)[0]; u16 = lambda r, o: struct.unpack_from('<H', r, 32 + o)[0]
    peer = lambda r: struct.unpack_from('<H', r, 24)[0]
    def firstresp(r): t = mtype(r); return t == 'A' or t == 'J' or (t == 'C' and chr(r[33]) == 'U')
    oe = [k for k, r in enumerate(e) if kind(r) == 0x02 and peer(r) == P]
    done = False
    if mut == 'jr_swap':
        for idx in range(len(oe) - 1, 0, -1):
            k = oe[idx]
            if mtype(e[k]) == 'C' and chr(e[k][33]) == 'U':
                s_, t_ = u16(e[k], 4), u32(e[k], 8)
                prev = [j for j in oe[:idx] if u16(e[j], 4) == s_ and firstresp(e[j]) and u32(e[j], 8) < t_]
                if prev:
                    e[k][32] = ord('J'); e[k][33] = ord('R'); e.insert(prev[-1], e.pop(k)); done = True; break
    else:
        fr = [k for k in oe if firstresp(e[k])]
        for idx, k in enumerate(fr):
            if mtype(e[k]) != 'A': continue
            t_ = u32(e[k], 8)
            if [q for q in oe if q != k and u32(e[q], 8) == t_]: continue   # an 'A' with no other response of its token
            later = [j for j in fr[idx + 1:] if u32(e[j], 8) > t_ + 1100]
            if later: rec = e.pop(k); e.insert(later[0], rec); done = True; break
    if not done: raise SystemExit('mutation target not found')
    save('exsim.log', e)
else:
    raise SystemExit('unknown mutation ' + mut)
