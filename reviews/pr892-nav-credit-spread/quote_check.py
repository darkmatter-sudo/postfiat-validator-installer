"""Recompute PR #892's headline quote figures from its --json packets and the fixture, independently of the tool.

Usage: python3 -I quote_check.py <tool dir> <a666 packet.json> <binance-basis packet.json>
Checks: the quoted HYPE line from the put's own bid/ask (own hazard), the whole-coin totals as weighted sums, venue
concentration as the sum of squared venue weights, the penalty as the largest priced 'high', and the README's
rounded figures. Prints QUOTE lines and QUOTE_SUMMARY.
"""
import json
import math
import sys

tool, a_path, b_path = sys.argv[1:4]
S = json.load(open(f"{tool}/fixtures/snapshot-20261225.json", encoding="utf-8"))
M = json.load(open(f"{tool}/methodology.json", encoding="utf-8"))
A = json.load(open(a_path, encoding="utf-8"))
B = json.load(open(b_path, encoding="utf-8"))
bad = n = 0


def check(name, got, want, tol=1e-12):
    global bad, n
    ok = abs(got - want) <= tol if isinstance(want, float) else got == want
    n += 1
    bad += not ok
    print(f"QUOTE {name}: packet {got!r} vs recomputed {want!r} {'match' if ok else 'MISMATCH'}")


put = next(p for p in S["puts"] if p["name"] == "HYPE_USDC-26MAR27-30-P")
T = put["days"] / 365.25
df = math.exp(-M["discount_rate"] * T)
hyp = next(h for h in A["holdings"] if h["venue"] == "hyperliquid")
check("A666 hyperliquid low (bid)", hyp["low"], -math.log(1 - put["bid"] / (put["strike"] * df)) / T)
check("A666 hyperliquid high (ask)", hyp["high"], -math.log(1 - put["ask"] / (put["strike"] * df)) / T)
values = {}
for coin, packet in (("A666", A), ("binance-basis", B)):
    for side in ("low", "high"):
        check(f"{coin} charge_{side} = sum(weight x {side})", packet[f"charge_{side}"],
              math.fsum(h["weight"] * h[side] for h in packet["holdings"]), 1e-12)
    venues = {}
    for h in packet["holdings"]:
        if h["method"] != "none":
            venues[h["venue"] or h["name"]] = venues.get(h["venue"] or h["name"], 0) + h["weight"]
    check(f"{coin} venue_concentration", packet["venue_concentration"], math.fsum(w * w for w in venues.values()), 1e-12)
    check(f"{coin} weights sum to 1", math.fsum(h["weight"] for h in packet["holdings"]), 1.0, 1e-12)
pen = next(h for h in B["holdings"] if h["method"] == "penalty")
# README: "the worst figure priced in the same run" = every quoted coin's barrier put (ask) and every model venue (high)
g, worst = M["gates"], {}
for coin in M["quoted_coins"]:
    mine = [p for p in S["puts"] if p["coin"] == coin]
    near = min({p["days"] for p in mine}, key=lambda d: abs(d - M["tenor_days"]))
    ok = {}
    for p in sorted(mine, key=lambda p: p["open_interest_usd"]):   # duplicates: the busier one wins
        if (p["days"] == near and g["min_strike_share_of_price"] <= p["strike"] / p["forward"] <= g["max_strike_share_of_price"]
                and p["open_interest_usd"] >= g["min_open_interest_usd"] and p["ask"] <= g["max_ask_over_bid"] * p["bid"]):
            ok[p["strike"]] = p
    under = [ok[k] for k in sorted(ok) if k <= M["barrier_share_of_price"] * ok[k]["forward"]]
    if under:
        p = under[-1]
        t = p["days"] / 365.25
        worst[p["name"]] = -math.log(1 - p["ask"] / (p["strike"] * math.exp(-M["discount_rate"] * t))) / t
worst["BNB model (packet high)"] = B["holdings"][0]["high"]
for k, v in sorted(worst.items(), key=lambda kv: -kv[1]):
    print(f"QUOTE_PENALTY_CANDIDATE {k} {v:.6f}")
check("binance-basis penalty = worst priced figure of the run", pen["low"], max(worst.values()), 1e-12)
readme = {"A666 hyperliquid": (hyp["low"], hyp["high"], "4.6% to 6.2%"), "A666 whole coin": (A["charge_low"], A["charge_high"], "2.9% to 3.9%"),
          "binance model": (B["holdings"][0]["low"], B["holdings"][0]["high"], "3.1% to 5.0%"),
          "binance-basis penalty": (pen["low"], pen["high"], "10.2%"), "binance-basis whole coin": (B["charge_low"], B["charge_high"], "2.4% to 3.3%")}
for name, (lo, hi, text) in readme.items():
    a, b = f"{lo:.1%}", f"{hi:.1%}"
    check(f"README {name}", a if a == b else f"{a} to {b}", text)
print(f"QUOTE_SUMMARY checks={n} mismatches={bad}")
sys.exit(1 if bad else 0)
