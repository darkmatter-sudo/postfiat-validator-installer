"""Independent stdlib reader for PR #892's November 2022 replay (tools/nav-credit-spread).

Written from the README's formulas and methodology.json, not from nav_credit_spread.py: own CSV parsing (csv
module), own downside forecast (direct window sums, no prefix arrays), Black put via statistics.NormalDist, own
hazard, own episode grouping. Reads only replay/inputs.csv.gz, methodology.json and (to compare) replay/results.json.
Usage: python3 -I read_replay.py <tool dir> [results.json to compare, default <tool dir>/replay/results.json]
Prints COVER, SKIP, CMP (match/MISMATCH per field) and CLAIM lines, then READER_SUMMARY.
"""
import csv
import gzip
import json
import math
import sys
from datetime import datetime, timezone
from statistics import NormalDist

H = 3600
N = NormalDist().cdf


def ts(text):
    return int(datetime.strptime(text, "%Y-%m-%dT%H:%MZ").replace(tzinfo=timezone.utc).timestamp())


def iso(t):
    return datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%dT%H:%MZ")


def black_put(f, k, t, s, r):
    sd = s * math.sqrt(t)
    d1 = (math.log(f / k) + sd * sd / 2) / sd
    return math.exp(-r * t) * (k * N(-(d1 - sd)) - f * N(-d1))


def hazard(p, k, t, r):
    q = p / (k * math.exp(-r * t))
    return -math.log(max(1 - q, 1e-9)) / t   # README: -ln(1 - P/(K DF))/T; 1e-9 floor as in the tool's docs


def load(tool):
    with gzip.open(f"{tool}/replay/inputs.csv.gz", "rt", newline="") as fh:
        rows = list(csv.reader(fh))
    head, body = rows[0], rows[1:]
    cols = {name: {} for name in head[1:]}
    for row in body:
        t = ts(row[0])
        for name, cell in zip(head[1:], row[1:]):
            if cell != "":
                cols[name][t] = float(cell)
    return head, [ts(r[0]) for r in body], cols


class Downside:
    """Per-hour downside squares of one close series on a dense hourly grid; window sums are summed directly."""

    def __init__(self, closes):
        self.t0 = min(closes)
        n = (max(closes) - self.t0) // H + 1
        self.sq, self.seen = [0.0] * n, [0] * n
        for i in range(1, n):
            a, b = closes.get(self.t0 + i * H), closes.get(self.t0 + (i - 1) * H)
            if a is not None and b is not None:
                m = math.log(a / b)
                self.seen[i] = 1
                self.sq[i] = 2 * m * m if m < 0 else 0.0
        self.cache = {}

    def at(self, t, windows, fill):
        """sqrt(mean over windows of annualised downside variance), hour keys t-w*H .. t-H only; None if short/zero."""
        if t not in self.cache:
            end, acc = (t - self.t0) // H, []   # index of hour key t; slice [end-w, end) = keys t-w*H .. t-H
            for w in windows:
                if end - w < 0 or end > len(self.sq):
                    self.cache[t] = None
                    break
                n = sum(self.seen[end - w:end])
                if n < fill * w:
                    self.cache[t] = None
                    break
                acc.append(sum(self.sq[end - w:end]) / n * 24 * 365.25)
            else:
                v = math.sqrt(sum(acc) / len(acc))
                self.cache[t] = v if v > 0 else None
        return self.cache[t]


DOWN = {}


def forecast(closes, t, windows, fill):
    key = id(closes)
    if key not in DOWN:
        DOWN[key] = Downside(closes)
    return DOWN[key].at(t, windows, fill)


def series(claim, cols, m, premium):
    rp, years, barrier, rate = m["replay"], m["tenor_days"] / 365.25, m["barrier_share_of_price"], m["discount_rate"]
    mk = m["market_coins"]
    closes = {c: cols[f"{c}_usdt"] for c in [claim] + mk}
    index = {c: cols[f"{c}_volatility_index"] for c in mk}
    out, skipped = {}, {}
    for t in range(ts(rp["from"]), ts(rp["to"]), H):
        v = forecast(closes[claim], t, m["forecast_windows_hours"], m["min_share_of_hours_present"])
        base = {c: forecast(closes[c], t, m["forecast_windows_hours"], m["min_share_of_hours_present"]) for c in mk}
        why = [f"no {claim} forecast"] if not v else []
        why += [f"no {c} forecast" for c in mk if not base[c]]
        why += [f"no {c} index at {iso(t - H)}" for c in mk if (t - H) not in index[c]]
        if why:
            skipped[t] = "; ".join(why)
            continue
        lift = premium * max([1.0] + [index[c][t - H] / base[c] for c in mk])
        g = hazard(black_put(1.0, barrier, years, v * lift, rate), barrier, years, rate)
        crash = max(hazard(black_put(1.0, barrier, years, base[c] * lift, rate), barrier, years, rate) for c in mk)
        out[t] = (g, max(0.0, g - crash))
    return out, skipped


def summary(s, m, col):
    rp = m["replay"]
    ev, level, gap = ts(rp["event_window_starts"]), rp["alarm_level"], rp["episode_gap_hours"] * H
    hours = sorted(s)
    before = [s[t][col] for t in hours if t < ev]
    top = max(before)
    rec = next((t for t in hours if t >= ev and s[t][col] > top), None)
    eps = []
    for t in hours:
        if s[t][col] > level:
            if eps and t - eps[-1][1] <= gap:
                eps[-1] = [eps[-1][0], t, max(eps[-1][2], s[t][col])]
            else:
                eps.append([t, t, s[t][col]])
    return {"hours_before": len(before), "highest_before": round(top, 4),
            "share_of_hours_over_alarm_before": round(sum(x > level for x in before) / len(before), 4),
            "alarms_before": [{"first": iso(a), "last": iso(b), "peak": round(p, 4)} for a, b, p in eps if b < ev],
            "alarms_running_into_event": [{"first": iso(a), "peak": round(p, 4)} for a, b, p in eps if a < ev <= b],
            "alarms_from_event": [{"first": iso(a), "peak": round(p, 4)} for a, b, p in eps if a >= ev],
            "first_new_high": iso(rec) if rec is not None else None,
            "hours_from_new_high_to_stop": round((ts(rp["withdrawals_stopped"]) - rec) / H, 1) if rec is not None else None}


def main():
    tool = sys.argv[1]
    ref_path = sys.argv[2] if len(sys.argv) > 2 else f"{tool}/replay/results.json"
    m = json.load(open(f"{tool}/methodology.json", encoding="utf-8"))
    ref = json.load(open(ref_path, encoding="utf-8"))
    head, hours, cols = load(tool)
    rp = m["replay"]
    lo, hi = ts(rp["from"]), ts(rp["to"])
    step_ok = all(b - a == H for a, b in zip(hours, hours[1:]))
    print(f"COVER rows={len(hours)} first={iso(hours[0])} last={iso(hours[-1])} hourly_steps_ok={step_ok} header={','.join(head)}")
    for name, c in cols.items():
        inwin = [t for t in range(lo, hi, H) if t in c]
        miss = [t for t in range(lo, hi, H) if t not in c]
        print(f"COVER {name} cells={len(c)} first={iso(min(c))} last={iso(max(c))} replay_window_present={len(inwin)}/{(hi - lo) // H}"
              f" missing={len(miss)}" + (f" missing_first={iso(miss[0])} missing_last={iso(miss[-1])}" if miss else ""))
    mism = checked = 0
    mine = {}
    for premium in (1.0, rp["assumed_premium"]):
        for claim in rp["claims"]:
            key = f"{claim} premium {premium}"
            s, skipped = series(claim, cols, m, premium)
            mine[key] = s
            if premium == 1.0:
                for t, why in sorted(skipped.items()):
                    print(f"SKIP {claim} {iso(t)} {why}")
                print(f"SKIP_TOTAL {claim} hours_skipped={len(skipped)} hours_kept={len(s)}")
            for col, name in enumerate(("gross", "net")):
                got, want = summary(s, m, col), ref["runs"][key][name]
                for field in want:
                    a, b = got[field], want[field]
                    same = a == b
                    if isinstance(a, list):
                        shown = f"count {len(a)} vs {len(b)}"
                    else:
                        shown = f"{a} vs {b}"
                    checked += 1
                    mism += not same
                    print(f"CMP {key} {name} {field}: {'match' if same else 'MISMATCH'} (reader {shown})")
            tw = {iso(t): [round(x, 4) for x in s[t]] for t in range(ts("2022-11-05T00:00Z"), ts("2022-11-09T13:00Z"), 12 * H)}
            same = tw == ref["runs"][key]["twelve_hourly"]
            checked += 1
            mism += not same
            print(f"CMP {key} twelve_hourly: {'match' if same else 'MISMATCH'} ({len(tw)} readings)")
    # README claims (tools/nav-credit-spread/README.md, section "November 2022")
    f1 = mine["FTT premium 1.0"]
    sept = [f1[t][1] for t in range(ts("2021-09-01T00:00Z"), ts("2021-10-01T00:00Z"), H) if t in f1]
    print(f"CLAIM net_over_25pct_september_2021 share={sum(v > 0.25 for v in sept) / len(sept):.4f} of {len(sept)} hours (README: 99%)")
    print(f"CLAIM net_7nov_00h={f1[ts('2022-11-07T00:00Z')][1]:.4f} net_8nov_00h={f1[ts('2022-11-08T00:00Z')][1]:.4f} (README: 191% -> 36%)")
    ftt = cols["FTT_usdt"]
    for a in ("2022-11-06T14:00Z", "2022-11-06T15:00Z"):
        t = ts(a)
        print(f"CLAIM ftt_price {iso(t + H)} -> {iso(t + 2 * H)} (closes of hour keys {iso(t)[11:16]}, {iso(t + H)[11:16]}): {ftt[t + H] / ftt[t] - 1:+.4f} (README: fell 9.8% between 15:00 and 16:00)")
    may = max(v[0] for t, v in f1.items() if ts("2021-05-01T00:00Z") <= t < ts("2021-06-01T00:00Z"))
    print(f"CLAIM ftt_gross_peak_may_2021={may:.4f} (README: gross as high in May 2021; highest earlier 306%)")
    print(f"READER_SUMMARY fields_checked={checked} mismatches={mism}")
    return 1 if mism else 0


if __name__ == "__main__":
    sys.exit(main())
