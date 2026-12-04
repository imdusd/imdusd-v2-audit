#!/usr/bin/env python3
"""Fixture and reference model for test/unit/StockOracleReplay.t.sol (design S).

Reads the recorded Chainlink rounds of the nine 4663 stock feeds (2026-06-22..11-20), the nine multiplier changes, Yahoo's
daily bars (the trading days) and Yahoo's 1-minute bars (accuracy), and writes, per ticker, `<T>.bin` (rounds, events,
regular sessions, closed days, expected-price checksums and counts) and `summary.json`. Run from anywhere:

    python3 -I gen.py /path/to/recorded-rounds [--dump TICKER UTCDAY]

THE MODEL is an independent implementation of StockOracle.price() and of the keeper's one duty (sync after a
multiplier change), with the calendar from the tz database (zoneinfo) and Yahoo's trading days, NOT the contract's
arithmetic. The Solidity test replays the same instants against the real contracts and must reproduce every value: the
checksum of (instant, price or 0) per UTC day and the counts.
Instants: every round's timestamp, every 60 s inside each regular session, every 1800 s otherwise, first round to last.
ACCURACY (printed and kept in summary.json): every session minute of the sessions the analysis used (from a
day after the first valid round to the last round), the priced value vs Yahoo's 1-minute close (x the multiplier), as
analyze.py measures it; and the refusals JUMP 3/5/10% would make.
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
STEP_SETTLE = 24 * 3600
SMALL_STEP = 10**16
SESSION_WAIT = 30 * 60  # goal audit SOS-1
M = (1 << 256) - 1
MULT = 1000003
# the design report: (SESSION_ROUNDS, JUMP bps)
CFG = {'SPY': (False, 500), 'AAPL': (False, 500), 'NVDA': (False, 500), 'TSLA': (False, 500), 'USO': (False, 500),
       'SPCX': (False, 500), 'CRCL': (True, 500), 'MSTR': (True, 500), 'SGOV': (False, 200)}


def nyts(d, h, m=0):
    return int(dt.datetime(d.year, d.month, d.day, h, m, tzinfo=NY).timestamp())


def bars(t, kind):
    out = {}
    for f in sorted(glob.glob(os.path.join(SRC, 'data', f'{t}_{kind}_*.json'))):
        r = json.load(open(f))['chart']['result'][0]
        q = r['indicators']['quote'][0]
        for i, ts in enumerate(r.get('timestamp') or []):
            if q['close'][i] is not None:
                out[ts] = (q['open'][i], q['close'][i])
    if kind == '1m':  # Yahoo's own bad bars (a close > 3% off both neighbours), dropped as analyze.py does
        k = sorted(out)
        bad = [k[i] for i in range(1, len(k) - 1)
               if abs(out[k[i]][1] / out[k[i - 1]][1] - 1) > 0.03 and abs(out[k[i]][1] / out[k[i + 1]][1] - 1) > 0.03]
        for b in bad:
            del out[b]
    return out


TRADE = sorted(dt.datetime.fromtimestamp(ts, NY).date() for ts in bars('SPY', '1d'))  # the calendar: Yahoo's trading days
TRADESET = set(TRADE)
WSTART = [nyts(d - dt.timedelta(days=1), 20) for d in TRADE]
WOPEN = [nyts(d, 9, 30) for d in TRADE]
WCLOSE = [nyts(d, 16) for d in TRADE]
WEND = [nyts(d, 20) for d in TRADE]


def session(t):
    """(regular?, today's open)"""
    i = bisect.bisect_right(WSTART, t) - 1
    if i < 0 or t >= WEND[i]:
        return False, 0
    return WOPEN[i] <= t < WCLOSE[i], WOPEN[i]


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


def price(vs, ts, n, x, frozen, sr, jump, synced_at=0):
    """StockOracle.price() at x with rounds 1..n shown, the last multiplier change recorded at synced_at: (value, why)."""
    valid = lambda a: 0 < a <= MAX_ANSWER
    if frozen:
        return 0, 'frozen'
    a0, t0 = vs[n - 1], ts[n - 1]
    if not valid(a0):
        return 0, 'answer'
    if x - t0 > MAX_AGE and open_time(t0, x) > MAX_AGE:
        return 0, 'stale'
    reg, opn = session(x)
    if not reg:
        return 0, 'closed'
    if n == 1:
        return 0, 'noprev'
    a1, t1 = vs[n - 2], ts[n - 2]
    if not valid(a1):
        return 0, 'answer'
    # goal audit SMF-1: the latest round must postdate the last recorded multiplier change; SOS-1: SESSION_ROUNDS binds
    # only in the first SESSION_WAIT of the session
    if t0 <= synced_at or (sr and t1 < opn and x < opn + SESSION_WAIT):
        return 0, 'notyet'
    if abs(a0 - a1) * 10000 > a1 * jump:
        return 0, 'jump'
    return min(a0, a1), None


def run(t):
    sr, JUMP = CFG[t]
    rows = sorted(R[t])  # by round id (one proxy phase in the data)
    assert [r[0] & 0xFFFFFFFFFFFFFFFF for r in rows] == list(range(1, len(rows) + 1)), 'round ids'
    ts, vs = [r[2] for r in rows], [r[1] for r in rows]
    assert all(ts[i] <= ts[i + 1] for i in range(len(ts) - 1)), 'monotonic'
    events = sorted((e for e in EV if e['t'] == t), key=lambda e: e['ts'])
    first, last = ts[0], ts[-1]
    sess = [(o, c) for o, c in zip(WOPEN, WCLOSE) if c > first and o <= last]
    lo = bisect.bisect_left(TRADE, dt.datetime.fromtimestamp(first, NY).date() - dt.timedelta(days=12))
    closed, d = [], TRADE[lo]
    while d <= TRADE[-1]:
        if d.weekday() < 5 and d not in TRADESET:
            closed.append((d - dt.date(1970, 1, 1)).days)
        d += dt.timedelta(days=1)
    m1 = bars(t, '1m')
    k1 = sorted(m1)
    first_valid = next(ts[i] for i in range(len(ts)) if 0 < vs[i] <= MAX_ANSWER)
    judged = [(o, c) for o, c in sess if o >= first_valid + 86400 and c <= last]
    points = set(ts) | set(range((first + 1799) // 1800 * 1800, last + 1, 1800))
    for o, c in sess:
        points |= {p for p in range(o, c, 60) if first <= p <= last}
    seen = base = 10**18
    synced_at, sched, ei, n = 0, None, 0, 0
    digests, day, h = {}, None, 0
    out = dict(evals=0, priced=0, sess_evals=0, sess_priced=0, jump=0, notyet=0, frozen=0, syncs=0,
               judged_min=0, judged_priced=0, over_ppm=0, over_at=None, under_ppm=0, under_at=None, yahoo_checked=0,
               refusals={'300': 0, '500': 0, '1000': 0})
    jset = {o for o, c in judged}
    for x in sorted(points):
        while n < len(ts) and ts[n] <= x:
            n += 1
        if sched is None and ei < len(events) and events[ei]['ts'] <= x:
            sched, ei = events[ei], ei + 1
        frozen = False
        if sched is not None:
            if x >= sched['eff']:  # the keeper's sync
                if synced_at == 0 or open_time(synced_at, x) >= STEP_SETTLE:
                    base = seen
                seen, synced_at = sched['new'], x
                assert (abs(seen - base) * 10**18 + base - 1) // base <= SMALL_STEP, 'every recorded step is small'
                sched = None
                out['syncs'] += 1
            else:
                frozen = True
        p, why = price(vs, ts, n, x, frozen, sr, JUMP, synced_at)
        reg, opn = session(x)
        out['evals'] += 1
        out['priced'] += p != 0
        out['frozen'] += why == 'frozen'
        out['jump'] += why == 'jump'
        out['notyet'] += why == 'notyet'
        if reg and x % 60 == 0:
            out['sess_evals'] += 1
            out['sess_priced'] += p != 0
            if opn in jset:
                out['judged_min'] += 1
                out['judged_priced'] += p != 0
                for j in (300, 500, 1000):
                    out['refusals'][str(j)] += price(vs, ts, n, x, frozen, sr, j, synced_at)[1] == 'jump'
                k = bisect.bisect_right(k1, x) - 1
                if p and k >= 0 and x - k1[k] <= 120:
                    r = p * 10**6 * 10**18 // round(m1[k1[k]][1] * 1e8 * mult_at(t, x)) - 10**6
                    out['yahoo_checked'] += 1
                    if r > out['over_ppm']:
                        out['over_ppm'], out['over_at'] = r, x
                    if r < -out['under_ppm']:
                        out['under_ppm'], out['under_at'] = -r, x
        d = x // 86400
        if d != day:
            if day is not None:
                digests[day] = h
            day, h = d, 0
        h = (h * MULT + (x << 64 | p)) & M
        if DUMP and DUMP == (t, d):
            print(x, dt.datetime.fromtimestamp(x, NY).strftime('%a %m-%d %H:%M:%S'), p, why, 'a', vs[n - 1])
    digests[day] = h
    d0 = min(digests)
    assert sorted(digests) == list(range(d0, d0 + len(digests)))
    f = lambda x: dt.datetime.fromtimestamp(x, NY).strftime('%Y-%m-%d %a %H:%M') if x else None
    out['over_at'], out['under_at'] = f(out['over_at']), f(out['under_at'])
    out['rounds'], out['wrong_scale_rounds'] = len(ts), sum(1 for v in vs if v > MAX_ANSWER)
    # ---- binary (big-endian): head, rounds (u32 at, u64 answer), events (u32 sched, u32 eff, u128 next), sessions
    # (u32 open, u32 close), day digests (u128), closed days (u32)
    b = struct.pack('>7I', 0x534F5232, len(ts), len(events), len(sess), len(digests), len(closed), d0)
    b += struct.pack('>7I', out['evals'], out['priced'], out['sess_evals'], out['sess_priced'], out['jump'], out['notyet'],
                     out['frozen'])
    for i in range(len(ts)):
        b += struct.pack('>IQ', ts[i], vs[i])
    for e in events:
        b += struct.pack('>II', e['ts'], e['eff']) + e['new'].to_bytes(16, 'big')
    for o, c in sess:
        b += struct.pack('>II', o, c)
    for d in range(d0, d0 + len(digests)):
        b += (digests[d] & ((1 << 128) - 1)).to_bytes(16, 'big')
    for d in closed:
        b += struct.pack('>I', d)
    if DUMP is None:
        open(os.path.join(HERE, t + '.bin'), 'wb').write(b)
    return out


names = list(CFG) if DUMP is None else [DUMP[0]]
SUMMARY = {n: run(n) for n in names}
if DUMP is None:
    json.dump(SUMMARY, open(os.path.join(HERE, 'summary.json'), 'w'), indent=1)
    print('name   evals priced | session priced (judged) | JUMP refusals 3/5/10% | vs Yahoo 1m: over / under | syncs')
    for n, r in SUMMARY.items():
        print(f"{n:6}{r['evals']:6} {r['priced']:6} | {100 * r['judged_priced'] / r['judged_min']:5.1f}% of {r['judged_min']} | "
              f"{r['refusals']['300']}/{r['refusals']['500']}/{r['refusals']['1000']} | "
              f"+{r['over_ppm'] / 1e4:.2f}% ({r['over_at']}) / -{r['under_ppm'] / 1e4:.2f}% ({r['under_at']}) | {r['syncs']}")
