#!/usr/bin/env python3
"""freeze_gate.py RUN [RUN ...] — the periodic-submit ship gate over submit_ab.sh runs (pooled).

Per arm (switch off / on): replay seconds, fps per track, rescued GPU hangs per hour, the picture time each
hang costs, and the share of play spent frozen. The gate (operator, 2026-12-04): ship default-on when the on-arm
has no emulation stop and its extra frozen time is under 1% of play.

A replay's window is load+20 s to end-5 s. fps = flips over the window. A hang's cost = the frames missing,
against the replay's median rate, in the 2 s flip sample holding the hang and the one after, in seconds.
"""
import json, re, statistics as st, sys
from pathlib import Path

GATE = 0.01
TRACK = {0: "Daytona", 1: "HSR"}


def load(run):
    run = Path(run)
    arms = {a["k"]: a["every"] for a in map(json.loads, open(run / "arms.jsonl"))}
    reps = [json.loads(l) for l in open(run / "replays.jsonl")]
    flips = [tuple(map(float, l.split())) for l in open(run / "flips.txt") if l.strip()]
    txt = open(run / "dmesg.txt").read()
    up0, ep0 = map(float, re.search(r"(?:uptime|mono)=([\d.]+) epoch=([\d.]+)", txt).groups())
    hangs = [ep0 - (up0 - float(m.group(1))) for m in re.finditer(r"\[\s*([\d.]+)\].*hangcheck recover", txt)]
    log = run / "rsx_log.txt"
    stops = [l.strip() for l in open(log) if re.search(r"anti-lock.*stop", l, re.I)] if log.exists() else []
    loop = run / "loop.txt"
    abort = [l.strip() for l in open(loop) if "STOP:" in l and "max loops" not in l] if loop.exists() else []
    return arms, reps, flips, hangs, stops, abort


def rate_at(flips, a, b):
    pts = [(t, f) for t, f in flips if a <= t <= b]
    return (pts[-1][1] - pts[0][1]) / (pts[-1][0] - pts[0][0]) if len(pts) > 1 else None


def main(runs):
    acc = {}
    stops_all, aborts = [], []
    for run in runs:
        arms, reps, flips, hangs, stops, abort = load(run)
        stops_all += [f"{run}: {s}" for s in stops]
        aborts += [f"{run}: {s}" for s in abort]
        rates = [((flips[i + 1][1] - flips[i][1]) / (flips[i + 1][0] - flips[i][0]), flips[i][0], flips[i + 1][0])
                 for i in range(len(flips) - 1)]
        for k, r in enumerate(reps):
            arm = "on" if arms.get(k, 0) else "off"
            a, b = r["t_start"] + 20, r["t_end"] - 5
            fps = rate_at(flips, a, b)
            if fps is None:
                continue
            ref = st.median([x for x, s, e in rates if a <= s and e <= b] or [fps])
            cost = []
            for h in (h for h in hangs if r["t_start"] <= h <= r["t_end"]):
                i = next((i for i, (_, s, e) in enumerate(rates) if s <= h < e), None)
                if i is not None:
                    cost.append(sum(max(0.0, ref - x) * (e - s) for x, s, e in rates[i:i + 2]) / ref)
            d = acc.setdefault(arm, {"secs": 0.0, "hangs": 0, "cost": [], "fps": {}})
            d["secs"] += r["t_end"] - r["t_start"]
            d["hangs"] += sum(r["t_start"] <= h <= r["t_end"] for h in hangs)
            d["cost"] += cost
            d["fps"].setdefault(TRACK.get(r["slot"], r["slot"]), []).append(round(fps, 2))

    print("| arm | replay min | fps by track | hangs | hangs/h | s frozen per hang | frozen s/h | frozen share |")
    print("|---|---|---|---|---|---|---|---|")
    share = {}
    for arm in ("off", "on"):
        d = acc.get(arm)
        if not d:
            continue
        h = d["secs"] / 3600
        frozen = sum(d["cost"])
        share[arm] = frozen / d["secs"]
        fps = "; ".join(f"{t} {st.mean(v):.2f} (n={len(v)})" for t, v in sorted(d["fps"].items()))
        per = f"{st.median(d['cost']):.2f} med, {max(d['cost']):.2f} max" if d["cost"] else "-"
        print(f"| {arm} | {d['secs'] / 60:.1f} | {fps} | {d['hangs']} | {d['hangs'] / h:.1f} | {per} | "
              f"{frozen / h:.1f} | {100 * share[arm]:.2f}% |")
    for t in sorted({t for d in acc.values() for t in d["fps"]}):
        off, on = (acc.get(a, {}).get("fps", {}).get(t) for a in ("off", "on"))
        if off and on:
            print(f"{t}: fps {st.mean(off):.2f} -> {st.mean(on):.2f} ({100 * (st.mean(on) / st.mean(off) - 1):+.1f}%)")
    for s in stops_all + aborts:
        print("STOP?", s)
    if "on" in share and "off" in share:
        extra = share["on"] - share["off"]
        ok = extra < GATE and not stops_all
        print(f"GATE: extra frozen share {100 * extra:+.2f}% (limit {100 * GATE:.0f}%), emulation stops "
              f"{len(stops_all)} -> {'SHIP DEFAULT-ON' if ok else 'SHIP OFF BY DEFAULT'}"
              + ("  (a loop abort above needs a look before this verdict stands)" if aborts else ""))


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    main(sys.argv[1:])
