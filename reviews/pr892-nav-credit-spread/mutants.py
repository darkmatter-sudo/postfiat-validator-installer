"""Named gate and formula mutants of PR #892's tools/nav-credit-spread/nav_credit_spread.py.

Each mutant is (id, old, new, intent). `old` must occur exactly once in the file at the PR head.
G = a gate or refusal, F = a formula, R = the replay's summary rules.
Usage: python3 -I mutants.py list
       python3 -I mutants.py check <tool dir>          (every old text occurs exactly once)
       python3 -I mutants.py apply <tool dir> <id>     (rewrites nav_credit_spread.py in place, prints the change)
"""
import sys
from pathlib import Path

FILE = "nav_credit_spread.py"
MUTANTS = [
    ("G01", 'p["open_interest_usd"] >= gates["min_open_interest_usd"]', 'p["open_interest_usd"] > gates["min_open_interest_usd"]',
     "open-interest gate excludes its own boundary"),
    ("G02", 'and p["open_interest_usd"] >= gates["min_open_interest_usd"]\n', "\n", "drop the open-interest gate"),
    ("G03", 'p["ask"] <= gates["max_ask_over_bid"] * p["bid"]', 'p["ask"] < gates["max_ask_over_bid"] * p["bid"]',
     "ask/bid gate excludes its own boundary"),
    ("G04", 'p["ask"] <= gates["max_ask_over_bid"] * p["bid"]', 'True', "drop the ask/bid gate"),
    ("G05", '<= p["strike"] / p["forward"] <= gates["max_strike_share_of_price"]', '<= p["strike"] / p["forward"]',
     "drop the 62% strike cap"),
    ("G06", "if low <= days <= high and strike <= forward:", "if low < days <= high and strike <= forward:",
     "expiry window excludes 60 days"),
    ("G07", "> 2 * HOUR:", "> 3 * HOUR:", "volatility index may be 3 h old"),
    ("G08", 'key=lambda p: (p["open_interest_usd"], p["name"])', 'key=lambda p: (-p["open_interest_usd"], p["name"])',
     "keep the quieter of two duplicate puts"),
    ("G09", 'if total <= 0 or any(h["value"] < 0 for h in coin["holdings"]):', "if total <= 0:", "accept negative holdings"),
    ("G10", 'type(h["value"]) in (int, float) and math.isfinite(h["value"])', 'type(h["value"]) in (int, float)',
     "accept NaN/inf values"),
    ("G11", 'if len(priced) == len(lines) else None,\n            "charge_high"', 'if True else None,\n            "charge_high"',
     "print a low total even when a holding is not covered"),
    ("G12", "self.forecast = {c: f.at(now) or f.at(now - HOUR)", "self.forecast = {c: f.at(now)",
     "no grace for a late last hour"),
    ("G13", 'puts = [p for p in self.puts.get(claim, []) if p["strike"] <= self.barrier * p["forward"]]',
     'puts = [p for p in self.puts.get(claim, []) if p["strike"] < self.barrier * p["forward"]]',
     "quoted put strictly under the barrier"),
    ("G14", "if seen < self.fill * hours:", "if seen < 0.5 * hours:", "forecast needs only half the hours"),
    ("F01", "chance = price / (strike * math.exp(-rate * years))", "chance = price / strike", "hazard without discounting"),
    ("F02", "move < 0 else 0.0", "True else 0.0", "count rises as well as falls"),
    ("F03", "(2 * move * move if", "(move * move if", "downside variance not doubled"),
    ("F04", "lift = max(1.0, *(index[c][t - HOUR] / base[c] for c in coins)) * premium",
     "lift = max(index[c][t - HOUR] / base[c] for c in coins) * premium", "replay index lift may go under 1"),
    ("F05", "crash = max(model_hazard(base[c] * lift, share, years, rate) for c in coins)",
     "crash = min(model_hazard(base[c] * lift, share, years, rate) for c in coins)", "net of the smaller of BTC and ETH"),
    ("F06", "return max(seen)", "return min(seen)", "penalty = best figure, not worst"),
    ("F07", "put = puts[-1]", "put = puts[0]", "quote the deepest put, not the highest strike under the barrier"),
    ("F08", "end, total = (t - self.start) // HOUR, 0.0", "end, total = (t - self.start) // HOUR + 1, 0.0",
     "look ahead: the forecast at t uses the hour that closes at t+1h"),
    ("F09", "any(t - HOUR not in index[c] for c in coins)", "any(t not in index[c] for c in coins)",
     "replay requires the index of the current hour (look-ahead check only)"),
    ("F10", "self.multiplier = max(self.multiplier, snapshot", "self.multiplier = min(self.multiplier, snapshot",
     "quote index lift: min instead of max"),
    ("F11", "vol = self.forecast[coin] * self.multiplier * max(others)", "vol = self.forecast[coin] * self.multiplier * min(others)",
     "model check with the lowest premium"),
    ("R01", 'before = [v[column] for t, v in series.items() if t < event]', 'before = [v[column] for t, v in series.items() if t <= event]',
     "event hour counted as before"),
    ("R02", "if value > level:", "if value >= level:", "alarm at exactly the level"),
    ("R03", "if out and t - out[-1][\"last\"] <= gap * HOUR:", "if out and t - out[-1][\"last\"] < gap * HOUR:",
     "episode gap excludes its boundary"),
    ("R04", "series[t][column] > high), None)", "series[t][column] >= high), None)", "a tie counts as a new high"),
]


def main():
    cmd = sys.argv[1]
    if cmd == "list":
        for i, old, new, why in MUTANTS:
            print(f"MUTANT_SPEC {i} {why} :: {old.strip()!r} -> {new.strip()!r}")
        return 0
    path = Path(sys.argv[2]) / FILE
    text = path.read_text(encoding="utf-8")
    if cmd == "check":
        bad = [(i, text.count(old)) for i, old, _, _ in MUTANTS if text.count(old) != 1]
        for i, n in bad:
            print(f"MUTANT_STALE {i} occurs {n} times")
        print(f"MUTANT_CHECK total={len(MUTANTS)} stale={len(bad)}")
        return 1 if bad else 0
    i = sys.argv[3]
    _, old, new, why = next(m for m in MUTANTS if m[0] == i)
    if text.count(old) != 1:
        print(f"MUTANT_APPLY {i} FAILED: old text occurs {text.count(old)} times")
        return 1
    path.write_text(text.replace(old, new), encoding="utf-8")
    line = text[:text.index(old)].count("\n") + 1
    print(f"MUTANT_APPLY {i} L{line}: {why}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
