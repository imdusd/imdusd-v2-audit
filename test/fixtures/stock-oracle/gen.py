#!/usr/bin/env python3
"""Fixture and reference model for test/unit/StockOracleReplay.t.sol.

Reads the recorded Chainlink rounds of the nine 4663 stock feeds (2026-06-22..11-20), the nine multiplier changes and
Yahoo's daily bars, and writes, per ticker, `<T>.bin` (rounds, events, nights, closed days, expected-price checksums) and
`summary.json`. Run from anywhere:

    python3 -I gen.py /path/to/recorded-rounds [--dump TICKER UTCDAY]

THE MODEL here is an independent implementation of StockOracle.price() and of the keeper's duties
(checkpoint at each close, sync after a multiplier change), with the calendar from the tz database (zoneinfo) and Yahoo's
trading days, NOT from the contract's arithmetic. The Solidity test replays the same instants against the real contracts
and must reproduce every value: the checksum of (instant, price or 0) per UTC day, and the summary figures.

Instants: every round's timestamp and every multiple of 300 s, from the first round to the last.
Harm (as specs/stock-research/replay.py and VERIFY-stock-oracle 3e): a priced OFF-SESSION value below both the prior
official close and the next official open (a liquidation there was wrong), or above both (a loan there was too large).
"""
import json, bisect, datetime as dt, os, sys, glob, struct
from zoneinfo import ZoneInfo

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = sys.argv[1]
DUMP = (sys.argv[3], int(sys.argv[4])) if len(sys.argv) > 2 and sys.argv[2] == '--dump' else None
NY = ZoneInfo('America/New_York')
R = json.load(open(os.path.join(SRC, 'rounds_new.json')))
EV = json.load(open(os.path.join(SRC, 'mult_events.json')))['events']

MAX_ANSWER = 10**13
MAX_AGE = 49 * 3600
MAX_ROUNDS = 128
OPEN_GRACE = 300
EXT_GRACE = 900
M = (1 << 256) - 1
MULT = 1000003
# (hours24, hold s, bound bps, up bps, down bps)
CFG = {
    'SPY': (True, 3600, 800, 1000, 2000),
    'AAPL': (True, 3600, 1000, 2000, 3500),
    'NVDA': (True, 3600, 1000, 2000, 3500),
    'TSLA': (True, 3600, 1000, 2000, 3500),
    'USO': (True, 7200, 1000, 2000, 3500),
    'SPCX': (True, 7200, 1000, 2000, 3500),
    'CRCL': (False, 0, 1000, 2000, 3500),
    'MSTR': (False, 0, 1000, 2000, 3500),
    'SGOV': (False, 0, 300, 100, 300),
    # CRCL and MSTR "if run as 24-hour" (the 2026-10-20 night)
    'CRCL24': (True, 7200, 1000, 2000, 3500),
    'MSTR24': (True, 7200, 1000, 2000, 3500),
}


def nyts(d, h, m=0):
    return int(dt.datetime(d.year, d.month, d.day, h, m, tzinfo=NY).timestamp())


def daily(t):
    f = glob.glob(os.path.join(SRC, 'data', f'{t}_1d_*.json'))[0]
    r = json.load(open(f))['chart']['result'][0]
    q = r['indicators']['quote'][0]
    return [(dt.datetime.fromtimestamp(ts, NY).date(), q['open'][i], q['close'][i])
            for i, ts in enumerate(r['timestamp']) if q['close'][i] is not None]


TRADE = sorted(d[0] for d in daily('SPY'))  # the calendar: Yahoo's trading days
TRADESET = set(TRADE)
WSTART = [nyts(d - dt.timedelta(days=1), 20) for d in TRADE]
WOPEN = [nyts(d, 9, 30) for d in TRADE]
WCLOSE = [nyts(d, 16) for d in TRADE]
WEND = [nyts(d, 20) for d in TRADE]


def session(t):
    """(kind 0 closed / 1 regular / 2 extended, lastClose, open, start)"""
    i = bisect.bisect_right(WSTART, t) - 1
    j = bisect.bisect_right(WCLOSE, t) - 1
    lc = WCLOSE[j] if j >= 0 else 0
    if i < 0 or t >= WEND[i]:
        return 0, lc, 0, 0
    return (1 if WOPEN[i] <= t < WCLOSE[i] else 2), lc, WOPEN[i], WSTART[i]


def open_time(a, b):
    tot = 0
    i = max(0, bisect.bisect_right(WEND, a) - 1)
    while i < len(WSTART) and WSTART[i] < b:
        tot += max(0, min(b, WEND[i]) - max(a, WSTART[i]))
        i += 1
    return tot


def mult_at(t, ts):
    m = 10**18
    for e in sorted(EV, key=lambda e: e['eff']):
        if e['t'] == t and e['eff'] <= ts:
            m = e['new']
    return m


def run(name):
    t = name[:4] if name.endswith('24') else name
    h24, HOLD, BOUND, UP, DOWN = CFG[name]
    rows = sorted(R[t])  # by round id
    assert [r[0] & 0xFFFFFFFFFFFFFFFF for r in rows] == list(range(1, len(rows) + 1)), 'round ids'
    ts = [r[2] for r in rows]
    vs = [r[1] for r in rows]
    assert all(ts[i] <= ts[i + 1] for i in range(len(ts) - 1)), 'monotonic'
    valid = lambda a: 0 < a <= MAX_ANSWER
    events = sorted((e for e in EV if e['t'] == t), key=lambda e: e['ts'])
    # nights: every regular close in range, the next regular open, Yahoo's close and next open as token prices (1e8)
    ds = [d for d in daily(t)]
    yahoo = {d[0]: d for d in ds}
    nights = []
    for k, d in enumerate(TRADE[:-1]):
        c, o = WCLOSE[k], WOPEN[k + 1]
        if c < ts[0] - 4 * 86400 or c > ts[-1]:
            continue
        cr = bisect.bisect_right(ts, c)  # the round held at the close (1-based; 0 = none)
        d1 = TRADE[k + 1]
        if d in yahoo and d1 in yahoo:
            C = round(yahoo[d][2] * mult_at(t, c) / 1e18 * 1e8)
            O = round(yahoo[d1][1] * mult_at(t, o) / 1e18 * 1e8)
        else:
            C = O = 0  # no official bar (before the listing): not judged
        nights.append((c, o, cr, C, O))
    first, last = ts[0], ts[-1]
    lo = bisect.bisect_left(TRADE, dt.datetime.fromtimestamp(first, NY).date() - dt.timedelta(days=12))
    closed = []
    d = TRADE[lo]
    while d <= TRADE[-1]:
        if d.weekday() < 5 and d not in TRADESET:
            closed.append((d - dt.date(1970, 1, 1)).days)
        d += dt.timedelta(days=1)

    # ---- replay
    seen = base = 10**18
    sched = None  # the event scheduled and not yet recorded
    ei = 0
    storedT = storedA = 0
    n = 0  # rounds shown
    ni = -1  # index of the last night with close <= x
    digests = {}
    day = None
    h = 0
    out = dict(evals=0, priced=0, closed=0, frozen=0, off_priced=0, worst_below_ppm=0, worst_above_ppm=0, max_reads=0,
               checkpoints=0, syncs=0, first_priced=0, worst_below_at=None, worst_above_at=None, max_over_close_ppm=0)
    points = sorted(set(ts) | set(range((first + 299) // 300 * 300, last + 1, 300)))
    for x in points:
        while n < len(ts) and ts[n] <= x:
            n += 1
        # keeper: schedule / sync
        if sched is None and ei < len(events) and events[ei]['ts'] <= x:
            sched = events[ei]
            ei += 1
        frozen = False
        if sched is not None:
            if x >= sched['eff']:
                seen = sched['new']
                step = (abs(seen - base) * 10**18 + base - 1) // base
                assert step <= 10**16, 'every recorded step is small'
                sched = None
                out['syncs'] += 1
            else:
                frozen = True
        a, at = vs[n - 1], ts[n - 1]
        # keeper: checkpoint the last close
        while ni + 1 < len(nights) and nights[ni + 1][0] <= x:
            ni += 1
        if ni >= 0 and storedT != nights[ni][0] and not frozen and valid(a):
            cr = nights[ni][2]
            if cr > 0 and valid(vs[cr - 1]):
                storedT, storedA = nights[ni][0], vs[cr - 1]
                base = seen
                out['checkpoints'] += 1
        # price()
        p = 0
        reads = 0
        kind, lc, opn, start = session(x)
        why = None
        if frozen:
            why = 'frozen'
        elif not valid(a):
            why = 'answer'
        elif x - at > MAX_AGE and open_time(at, x) > MAX_AGE:
            why = 'stale'
        elif kind == 0 or (kind == 2 and not h24):
            why = 'closed'
        elif lc == 0:
            why = 'noclose'
        else:
            c = storedA if storedT == lc else 0
            if kind == 1 and at < opn and x < opn + OPEN_GRACE:
                why = 'opengrace'
            elif kind == 2 and x < start + EXT_GRACE:
                why = 'evegrace'
            else:
                wstart = x if kind == 1 else x - HOLD
                hi = a
                inw = at > wstart
                if c == 0 and at <= lc:
                    c = a
                i = n - 1
                cur = at
                while (inw or c == 0) and why is None:
                    if i == 0:
                        why = 'phase'
                        break
                    reads += 1
                    if reads > MAX_ROUNDS:
                        why = 'rounds'
                        break
                    i -= 1
                    assert ts[i] <= cur
                    cur = ts[i]
                    isclose = c == 0 and cur <= lc
                    if inw or isclose:
                        if not valid(vs[i]):
                            why = 'answer'
                            break
                        if inw:
                            hi = max(hi, vs[i])
                            if cur <= wstart:
                                inw = False
                        if isclose:
                            c = vs[i]
                if why is None:
                    if kind == 1:
                        if a * 10000 < c * (10000 - DOWN):
                            why = 'below'
                        else:
                            p = min(a, c * (10000 + UP) // 10000)
                    elif abs(a - c) * 10000 > c * BOUND:
                        why = 'bound'
                    else:
                        p = min(hi, c)
        out['evals'] += 1
        out['max_reads'] = max(out['max_reads'], reads)
        if why == 'closed':
            out['closed'] += 1
        if why == 'frozen':
            out['frozen'] += 1
        if p:
            out['priced'] += 1
            if not out['first_priced']:
                out['first_priced'] = x
            if ni >= 0 and nights[ni][0] <= x < nights[ni][1]:  # off-session
                out['off_priced'] += 1
                cr = nights[ni][2]
                assert p <= vs[cr - 1]
                C, O = nights[ni][3], nights[ni][4]
                if C:
                    dn = max(0, min(C, O) * 10**6 // p - 10**6)
                    up = max(0, p * 10**6 // max(C, O) - 10**6)
                    if dn > out['worst_below_ppm']:
                        out['worst_below_ppm'], out['worst_below_at'] = dn, x
                    if up > out['worst_above_ppm']:
                        out['worst_above_ppm'], out['worst_above_at'] = up, x
                out['max_over_close_ppm'] = max(out['max_over_close_ppm'], p * 10**6 // a - 10**6)
        d = x // 86400
        if d != day:
            if day is not None:
                digests[day] = h
            day, h = d, 0
        h = (h * MULT + (x << 64 | p)) & M
        if DUMP and DUMP == (name, d):
            print(x, dt.datetime.fromtimestamp(x, NY).strftime('%a %m-%d %H:%M:%S'), p, why, 'a', a, 'reads', reads)
    digests[day] = h
    d0 = min(digests)
    assert sorted(digests) == list(range(d0, d0 + len(digests)))
    f = lambda x: dt.datetime.fromtimestamp(x, NY).strftime('%Y-%m-%d %a %H:%M') if x else None
    out['worst_below_at'] = f(out['worst_below_at'])
    out['worst_above_at'] = f(out['worst_above_at'])
    out['first_priced'] = f(out['first_priced'])
    out['rounds'] = len(ts)
    out['wrong_scale_rounds'] = sum(1 for v in vs if v > MAX_ANSWER)
    # ---- binary
    b = struct.pack('>10I', 0x534F5231, len(ts), len(events), len(nights), len(digests), len(closed), d0, out['evals'],
                    out['priced'], out['off_priced'])
    b += struct.pack('>3I', out['worst_below_ppm'], out['worst_above_ppm'], out['max_reads'])
    for i in range(len(ts)):
        b += struct.pack('>IQ', ts[i], vs[i])
    for e in events:
        b += struct.pack('>II', e['ts'], e['eff']) + e['new'].to_bytes(16, 'big')
    for c, o, cr, C, O in nights:
        b += struct.pack('>IIIQQ', c, o, cr, C, O)
    for d in range(d0, d0 + len(digests)):
        b += (digests[d] & ((1 << 128) - 1)).to_bytes(16, 'big')
    for d in closed:
        b += struct.pack('>I', d)
    if DUMP is None:
        open(os.path.join(HERE, name + '.bin'), 'wb').write(b)
    return out


names = list(CFG) if DUMP is None else [DUMP[0]]
SUMMARY = {n: run(n) for n in names}
if DUMP is None:
    json.dump(SUMMARY, open(os.path.join(HERE, 'summary.json'), 'w'), indent=1)
    print('name   evals priced off-priced closed frozen | worst below ppm (when) / above ppm (when) | max reads | first priced')
    for n, r in SUMMARY.items():
        print(f"{n:7}{r['evals']:6} {r['priced']:6} {r['off_priced']:6} {r['closed']:6} {r['frozen']:4} | "
              f"{r['worst_below_ppm']:6} ({r['worst_below_at']}) / {r['worst_above_ppm']:5} ({r['worst_above_at']}) | "
              f"{r['max_reads']:3} | {r['first_priced']} | ckpt {r['checkpoints']} sync {r['syncs']}")
