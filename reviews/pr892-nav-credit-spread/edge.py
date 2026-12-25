"""Edge cases for PR #892's nav_credit_spread.py, run offline against a tree's copy of the tool.

Usage: python3 -I edge.py <tool dir>   (tools/nav-credit-spread of a checkout)
One EDGE line per case: id, expected (as derived from README/methodology), actual, verdict.
  green = behaves as the README/methodology says; red = the reviewer's finding (behaviour the docs do not cover).
Ends with EDGE_SUMMARY. Exit 0 unless the harness itself breaks; verdicts are graded by review-run.sh.
"""
import contextlib
import copy
import io
import json
import sys
import tempfile
from pathlib import Path

TOOL = Path(sys.argv[1]).resolve()
sys.path.insert(0, str(TOOL))
import nav_credit_spread as tool  # noqa: E402

M = json.loads((TOOL / "methodology.json").read_text(encoding="utf-8"))
S = json.loads((TOOL / "fixtures" / "snapshot-20261225.json").read_text(encoding="utf-8"))
HYPE30 = "HYPE_USDC-26MAR27-30-P"
rows = []


def coin(*h):
    return {"coin": "E", "as_of": "e", "source": "e", "holdings": [dict(zip(("name", "venue", "kind", "value"), x)) for x in h]}


def outcome(fn):
    try:
        return fn()
    except Exception as e:  # noqa: BLE001 - the type is part of the result
        return f"{type(e).__name__}: {e}"


def line0(snap, *h):
    return tool.price_coin(coin(*h), snap, M)["holdings"][0]


def put_edit(snap, name, **kw):
    s = copy.deepcopy(snap)
    for p in s["puts"]:
        if p["name"] == name:
            p.update(kw)
    return s


def edge(i, color, what, expected, actual, ok):
    rows.append((i, color, ok))
    print(f"EDGE {i} [{color}] {what} | expected: {expected} | actual: {actual} | {'as-expected' if ok else 'UNEXPECTED'}")


# E01/E02 gate boundaries (methodology gates: open interest >= 100000, ask <= 2.0 x bid)
for oi, want in ((100000, "quoted"), (99999.99, "model")):
    got = line0(put_edit(S, HYPE30, open_interest_usd=oi), ("H", "hyperliquid", "exchange", 1))["method"]
    edge("E01", "green", f"HYPE 30-P open interest {oi}", want, got, got == want)
for ask, want in ((0.672, "quoted"), (0.6721, "model")):
    got = line0(put_edit(S, HYPE30, bid=0.336, ask=ask), ("H", "hyperliquid", "exchange", 1))["method"]
    edge("E02", "green", f"HYPE 30-P bid 0.336 ask {ask} (2x = 0.672)", want, got, got == want)

# E03 expiry window 60..130 days is applied in take_snapshot: fake Deribit/Coinbase, no network
def fake_snapshot(days_list):
    now = 1798185600  # 2026-12-25T08:00Z, the hour Deribit options expire
    rows_ = []
    for d in days_list:
        exp = tool.dt.datetime.fromtimestamp(now + d * 86400, tool.dt.timezone.utc).strftime("%d%b%y").upper()
        rows_.append({"instrument_name": f"HYPE_USDC-{exp}-30-P", "bid_price": 0.3, "ask_price": 0.4,
                      "underlying_price": 70.0, "open_interest": 5000})
    real = (tool.deribit, tool.recent_closes, tool.volatility_index, tool.time.time)
    tool.deribit = lambda path: rows_ if "currency=USDC" in path else []
    tool.recent_closes = lambda c, n: {}
    tool.volatility_index = lambda c, a, b: {}
    tool.time.time = lambda: now
    try:
        return sorted(p["days"] for p in tool.take_snapshot(M)["puts"])
    finally:
        tool.deribit, tool.recent_closes, tool.volatility_index, tool.time.time = real
got = outcome(lambda: fake_snapshot([59, 60, 130, 131]))
edge("E03", "green", "take_snapshot expiry window, puts expiring 59/60/130/131 days out", "[60.0, 130.0] kept", got, got == [60.0, 130.0])

# E04 volatility index age limit: 2 h before taken_at (04:20Z) accepted, older refused
for last, want in (("2026-12-25T02:20Z", "priced"), ("2026-12-25T02:19Z", "refused")):
    s = copy.deepcopy(S)
    s["volatility_index"]["BTC"] = {last: 0.5}
    r = outcome(lambda: line0(s, ("B", "binance", "exchange", 1))["method"])
    got = "refused" if "volatility index stops at" in str(r) else ("priced" if r == "model" else r)
    edge("E04", "green", f"BTC index last at {last}", want, got, got == want)

# E05 a coin whose last 30 days only rose: zero downside variance -> Forecast None -> refused as "not enough prices"
s = copy.deepcopy(S)
ts = sorted(s["closes"]["BNB"], key=int)
s["closes"]["BNB"] = {t: 100.0 * (1.0001 ** i) for i, t in enumerate(ts)}
r = outcome(lambda: line0(s, ("B", "binance", "exchange", 1)))
edge("E05", "red", f"BNB closes complete ({len(ts)} hours) but never fell",
     "a figure, or a refusal that names zero downside moves", str(r)[:110], "not enough hourly prices for BNB" in str(r))

# E06 a holding without "kind": raw KeyError text through main()
with tempfile.TemporaryDirectory() as d:
    f = Path(d) / "h.json"
    f.write_text(json.dumps({"coin": "E", "as_of": "e", "source": "e", "holdings": [{"name": "X", "venue": "binance", "value": 1}]}))
    try:
        with contextlib.redirect_stdout(io.StringIO()):
            tool.main(["quote", str(f), "--snapshot", str(TOOL / "fixtures" / "snapshot-20261225.json")])
        got = "exit 0"
    except KeyError as e:
        got = f"KeyError {e} (main's __main__ wrapper prints 'nav_credit_spread: KeyError: {e}')"
edge("E06", "red", "holding without a kind", "a ValueError naming the holding, like the other input checks", got, got.startswith("KeyError 'kind'"))

# E07/E08 venue normalisation: strip, lower, spaces -> underscores
for v, want in (("HYPERLIQUID ", "quoted"), ("Hyper Liquid", "penalty"), ("Interactive Brokers", "not covered")):
    got = line0(S, ("X", v, "exchange", 1))["method"]
    edge("E07", "green", f"venue {v!r}", want, got, got == want)   # README L68: any other name gets the penalty

# E09 two finite values whose sum overflows: every weight becomes 0 -> whole coin reads 0.0%
p = outcome(lambda: tool.price_coin(coin(("A", "binance", "exchange", 1e308), ("B", "binance", "exchange", 1e308)), S, M))
got = p if isinstance(p, str) else f"weights {[h['weight'] for h in p['holdings']]} charge {p['charge_low']}..{p['charge_high']}"
edge("E09", "red", "values 1e308 + 1e308 on Binance (each finite, sum inf)", "refused (total is not finite) - README: never zero for a venue",
     got, not isinstance(p, str) and p["charge_high"] == 0.0)

# E10 a quote at or above the discounted strike: hazard floor 1e-9 -> finite, very large charge, not refused
s = put_edit(S, HYPE30, bid=29.8, ask=29.9)
q = line0(s, ("H", "hyperliquid", "exchange", 1))
edge("E10", "red", "HYPE 30-P bid 29.8 ask 29.9 (above 30 x DF = 29.70)", "refused as an impossible quote", f"{q['method']} {q['low']:.2f}..{q['high']:.2f} a year",
     q["method"] == "quoted" and q["high"] > 80)

# E11 BTC lists the same put in BTC and USDC: the busier is kept
kept = [p["name"] for p in tool.usable_puts(S["puts"], "BTC", M)]
edge("E11", "green", "BTC 26MAR27 duplicates in two settlement currencies", "BTC-settled kept (higher open interest)", ",".join(kept),
     "BTC-26MAR27-15000-P" in kept and "BTC_USDC-26MAR27-15000-P" not in kept)

# E12 the expiry nearest 90 days is chosen before the gates: if all its puts fail, the 63-day expiry is not tried
s = copy.deepcopy(S)
for p in s["puts"]:
    if p["coin"] == "BTC" and "26MAR27" in p["name"]:
        p["open_interest_usd"] = 0
feb = [p["name"] for p in s["puts"] if p["coin"] == "BTC" and "26FEB27" in p["name"] and 0.3 <= p["strike"] / p["forward"] <= 0.62
       and p["open_interest_usd"] >= 1e5 and p["ask"] <= 2 * p["bid"]]
got = tool.usable_puts(s["puts"], "BTC", M)
edge("E12", "red", f"all BTC 26MAR27 (91 d) puts fail the open-interest gate; {len(feb)} 26FEB27 (63 d, inside 60-130) pass",
     "fall back to the 63-day expiry, or say BTC dropped out", f"usable BTC puts {len(got)} (BTC leaves the premium and crash set silently)", got == [] and len(feb) > 0)

# E13 empty holdings / all zero
for h in ([], [("A", "binance", "exchange", 0)]):
    r = outcome(lambda: tool.price_coin(coin(*h), S, M))
    edge("E13", "green", f"holdings {h}", "ValueError holdings must be...", str(r)[:60], "holdings must be" in str(r))

# E14 unknown venue next to a not-covered one: no total, penalty share still reported
p = tool.price_coin(coin(("A", "schwab", "exchange", 1), ("B", "mystery", "exchange", 1)), S, M)
edge("E14", "green", "schwab + unknown venue", "charge None, share_not_covered 0.5, share_at_penalty 0.5",
     f"{p['charge_high']} {p['share_not_covered']} {p['share_at_penalty']}", p["charge_high"] is None and p["share_at_penalty"] == 0.5)

# E15 snapshot digest printed in the README equals the fixture's
d = tool.digest(S)[:16]
edge("E15", "green", "fixture snapshot digest vs README 'snapshot ff470ed2a49cb5cc'", "ff470ed2a49cb5cc", d, d == "ff470ed2a49cb5cc")

# E16 the last hour's close arrives late: at(now) has a gap, at(now - 1 h) is used instead (README: "can arrive late")
s = copy.deepcopy(S)
last = max(s["closes"]["BNB"], key=int)
del s["closes"]["BNB"][last]
got = outcome(lambda: line0(s, ("B", "binance", "exchange", 1))["method"])
edge("E16", "green", f"BNB close of the last hour ({tool.stamp(int(last))}) missing", "model (one-hour grace)", got, got == "model")

# E17 a put exactly at the 50% barrier is usable for 'quoted' (strike <= barrier x forward)
s = put_edit(S, HYPE30, forward=60.0)
got = line0(s, ("H", "hyperliquid", "exchange", 1))
edge("E17", "green", "HYPE 30-P with forward 60 (strike exactly 50%)", f"quoted from {HYPE30}", f"{got['method']} {got['basis'][:22]}",
     got["method"] == "quoted" and HYPE30 in got["basis"])

# E18-E20 replay summary rules on a synthetic hourly series (episode gap 72 h, alarm level 25%, record strictly above)
H = 3600
ev = tool.seconds(M["replay"]["event_window_starts"])
ser = {ev - 200 * H: (0.30, 0.30), ev - 128 * H: (0.30, 0.30), ev - 100 * H: (0.25, 0.25), ev - 10 * H: (0.50, 0.50),
       ev + 1 * H: (0.50, 0.50), ev + 2 * H: (0.60, 0.60)}
eps = tool.episodes(ser, 0, M["replay"]["alarm_level"], M["replay"]["episode_gap_hours"])
got = [(tool.stamp(e["first"]), tool.stamp(e["last"])) for e in eps]
edge("E18", "green", "two readings over 25% exactly 72 h apart (ev-200 h, ev-128 h)", "same episode (gap <= 72 h merges): 2 episodes overall",
     f"{len(eps)} episodes: {got}", len(eps) == 2 and eps[0]["first"] == ev - 200 * H)
edge("E19", "green", "a reading of exactly 25% (ev-100 h)", "not an alarm (> level): first episode ends at ev-128 h",
     f"first episode ends {tool.stamp(eps[0]['last'])}", eps[0]["last"] == ev - 128 * H)
summ = tool.summarise(ser, M)["gross"]
edge("E20", "green", "event-window reading equal to the earlier high (50%), then 60%", "first new high = the 60% hour",
     summ["first_new_high"], summ["first_new_high"] == tool.stamp(ev + 2 * H))

# E21 replay hour whose own index is missing but the previous hour's is present: kept (only closed data is needed)
raw = (TOOL / "replay" / "inputs.csv.gz").read_bytes()
closes, index = tool.read_inputs(tool.gzip.decompress(raw), M)
t = tool.seconds("2022-11-06T16:00Z")
before = tool.replay_series("FTT", closes, index, M, 1.0)
for c in index:
    del index[c][t]
after = outcome(lambda: tool.replay_series("FTT", closes, index, M, 1.0))
got = after if isinstance(after, str) else ("kept, same" if after.get(t) == before[t] else "kept, changed" if t in after else "dropped")
edge("E21", "green", "BTC/ETH index of 2022-11-06T16:00Z removed", "the 16:00 reading is kept and unchanged (uses 15:00's index)",
     got, got == "kept, same")

# E22 quote mode: the volatility index enters the model volatility (README L76, code L252) and the premium (L230) as the same
# multiplier, so it cancels. Scale every BTC/ETH index value by 3 and 10: compare the Binance model and penalty figures.
base_p = tool.price_coin(coin(("B", "binance", "exchange", 1), ("U", "zzz", "exchange", 1)), S, M)
for f in (3, 10):
    s = copy.deepcopy(S)
    for k in s["volatility_index"]:
        s["volatility_index"][k] = {h: v * f for h, v in s["volatility_index"][k].items()}
    p = tool.price_coin(coin(("B", "binance", "exchange", 1), ("U", "zzz", "exchange", 1)), s, M)
    same = [(h["low"], h["high"]) for h in p["holdings"]] == [(h["low"], h["high"]) for h in base_p["holdings"]]
    edge("E22", "red", f"BTC/ETH volatility index x{f}", "README L76 'forecast x index lift x premium': a higher index changes the model figure",
         f"figures {'identical' if same else 'changed'}; basis now '{p['holdings'][0]['basis']}'", same and p["holdings"][0]["basis"] != base_p["holdings"][0]["basis"])

red = sum(c == "red" for _, c, _ in rows)
bad = sum(not ok for _, _, ok in rows)
print(f"EDGE_SUMMARY cases={len(rows)} red={red} unexpected={bad}")
