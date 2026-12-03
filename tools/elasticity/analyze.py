#!/usr/bin/env python3
"""Host-side analysis of a rig_probe.py run (see that file for the method).

  analyze.py RUN_DIR [--frames frames.log] [--scene 3d|fmv] [--window E0-E1]

PRIMARY estimator -- the step response. At every arm switch the cluster frequencies
step while the content is continuous, so  d ln(fps)  across the switch (4 s before vs
4 s after) is regressed on  d ln(freq)  of the three clusters. That gives one
elasticity per cluster (1 = that cluster is the wall, 0 = it is not), with a bootstrap
interval, split by GPU load because a GPU-saturated scene reads 0 for every cluster.
The same regression on per-class cpu time gives the work test: a class doing fixed
work per frame needs 1/c more cpu time on a cluster slowed to c (slope -residency);
a class whose cpu time does not move is waiting on-CPU or is not on that cluster.

SECONDARY -- the block table (blocks.tsv, and arm/base ratios inside a cycle). Only
trustworthy on stationary content: on a demo reel the cuts inside one cycle are larger
than any arm effect. It carries the absolute per-class budget, counters and flags.
"""
import argparse, bisect, json, math, random, re, statistics as st
from collections import Counter, defaultdict

import numpy as np

CL = {0: "silver", 1: "silver", 2: "silver", 3: "silver", 4: "gold", 5: "gold", 6: "gold", 7: "prime"}
KEYS = ("silver", "gold", "prime")
ARMS = {"base": (), "silver": ("silver",), "gold": ("gold",), "prime": ("prime",), "all": KEYS}


def cls(comm):
    comm = comm.strip()
    if comm.startswith("SPU[") and comm.rstrip("]").endswith("200"):
        return "SPU.200"
    for p, n in (("SPU[", "SPU.wrk"), ("PPU[", "PPU"), ("rsx::thread", "RSX"), ("RSX", "RSX.aux"),
                 ("cellAudio", "AUD")):
        if comm.startswith(p):
            return n
    return "other"


def kv(s):
    out = {}
    for tok in s.split():
        k, _, v = tok.partition("=")
        try:
            out[k] = float(v)
        except ValueError:
            pass
    return out


def pct(xs, q):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(q * len(xs)))] if xs else float("nan")


def load(run):
    meta = json.load(open(f"{run}/meta.json"))
    blocks = [json.loads(l) for l in open(f"{run}/blocks.jsonl")]
    samples = [json.loads(l) for l in open(f"{run}/samples.jsonl")]
    # MangoHud: per-frame rows, last column = ns since logging began. Anchor to the rig clock with
    # the least-lagged sampler observation (the logger buffers, so lag is one-sided).
    off = min(s["t"] - s["me"] / 1e9 for s in samples if s.get("me"))
    frames = []
    for line in open(f"{run}/mango.csv", errors="replace"):
        f = line.rstrip().split(",")
        try:
            frames.append((off + int(f[-1]) / 1e9, float(f[1]), float(f[4])))
        except (ValueError, IndexError):
            continue
    hangs = []
    lines = open(f"{run}/dmesg.txt").read().splitlines()
    m = re.match(r"# uptime=([\d.]+) epoch=([\d.]+)", lines[0])
    boot = float(m.group(2)) - float(m.group(1))
    for l in lines[1:]:
        m = re.match(r"\[\s*([\d.]+)\]", l)
        if m and re.search(r"a6xx|keepalive|hangcheck", l):
            hangs.append(boot + float(m.group(1)))
    return meta, blocks, samples, frames, hangs


def perf(path):
    out = defaultdict(lambda: defaultdict(float))
    for line in open(path, errors="replace"):
        f = line.rstrip("\n").split(",")
        if len(f) < 8 or line.startswith("#"):
            continue
        name, val, ev = ",".join(f[:-7]), f[-7], f[-5].strip("/").split("/")[-1].split(":")[0]
        comm = name.rsplit("-", 1)[0]
        try:
            out[cls(comm)][ev] += float(val)
        except ValueError:
            pass
    return out


def block_row(b, meta, samples, frames, hangs, run):
    t0, t1 = b["t0"], b["t1"]
    dur = t1 - t0
    ss = [s for s in samples if t0 <= s["t"] <= t1]
    fr = [ft for t, ft, _ in frames if t0 <= t <= t1]
    capped = ARMS.get(b["arm"], ())
    want = [meta["caps"][k] if k in capped else meta["hw"][k] for k in KEYS]
    row = {"i": b["i"], "cyc": b["cyc"], "arm": b["arm"], "dur": dur, "frames": len(fr), "fps": len(fr) / dur,
           "ft_p50": pct(fr, .5), "ft_p99": pct(fr, .99), "ft_max": max(fr, default=float("nan")),
           "lock_pct": 100 * sum(31 <= x <= 36 for x in fr) / max(1, len(fr)),
           "fps_fork": st.mean(kv(s["perf"]).get("fps", 0) for s in ss) if ss else float("nan"),
           "rsxload": st.mean(kv(s["perf"]).get("rsxload", 0) for s in ss) if ss else float("nan"),
           "av": st.mean(kv(s["perf"]).get("av", 0) for s in ss) if ss else float("nan"),
           "tc": st.mean(s["tc"] for s in ss) if ss else float("nan"),
           "gpuf": st.mean(s["gpuf"] for s in ss) / 1e6 if ss else float("nan")}
    for n, k in enumerate(KEYS):
        row[f"fq_{k}"] = st.mean(s["f"][n] for s in ss) / 1e6 if ss else float("nan")
    row["scene"] = "fmv" if row["fps"] > 45 else "3d"
    bad = []
    # A capped cluster must sit exactly on its cap. An uncapped gold/prime may be trimmed by the
    # kernel's thermal cooling (one or two OPPs); that is recorded in fq_* and the ratios use the
    # measured frequencies, but a trim deeper than 10% makes the block a different experiment.
    for n, k in enumerate(KEYS):
        if k in capped:
            if any(s["f"][n] > want[n] for s in ss) or (n and any(s["f"][n] != want[n] for s in ss)):
                bad.append("cap-not-held")
        elif n and any(s["f"][n] < 0.9 * want[n] for s in ss):
            bad.append("thermal-trim")
    if any(g != "performance" for s in ss for g in s["gov"][1:]):
        bad.append("governor")
    if any(b["t_apply"] - 2 <= h <= t1 for h in hangs):
        bad.append("gpu-hang")
    if len(ss) >= 2:
        a, z = ss[0], ss[-1]
        span = z["t"] - a["t"]
        sh = [int(m.group(1)) for m in (re.search(r"\|(\d+)\+", s["live"]) for s in (a, z)) if m]
        row["shaders"] = sh[1] - sh[0] if len(sh) == 2 else 0
        if row["shaders"] > 0:
            bad.append("shaders")
        row["psi_some_pct"] = 100 * (z["psi"]["some"] - a["psi"]["some"]) / 1e6 / span
        for k, cpus in (("silver", range(0, 4)), ("gold", range(4, 7)), ("prime", (7,))):
            row[f"util_{k}"] = 100 * sum(z["cpu"][c][0] - a["cpu"][c][0] for c in cpus) / \
                max(1, sum(z["cpu"][c][1] - a["cpu"][c][1] for c in cpus))
        au0, au1 = kv(a["aud"]), kv(z["aud"])
        for k in ("sil", "skip", "ur", "drop", "conc"):
            row[f"aud_{k}_s"] = (au1.get(k, 0) - au0.get(k, 0)) / span
        cpu_s, res = defaultdict(float), defaultdict(lambda: defaultdict(float))
        prev = {t[0]: t for t in a["thr"]}
        for s in ss[1:]:
            for tid, comm, ut, stt, cpu in s["thr"]:
                p = prev.get(tid)
                if p:
                    d = (ut + stt - p[2] - p[3]) / 100.0
                    cpu_s[cls(comm)] += d
                    res[cls(comm)][CL[cpu]] += d
            prev = {t[0]: t for t in s["thr"]}
        for c, v in cpu_s.items():
            row[f"cpu_{c}"] = v / span  # cores busy
            for k in KEYS:
                row[f"res_{c}_{k}"] = res[c][k] / v if v else 0
    if row["ft_max"] > 250 or row["frames"] < 5:
        bad.append("load-screen")
    for c, ev in perf(f"{run}/blk_{b['i']:03d}.perf").items():
        row[f"ins_{c}"] = ev["instructions"] / dur
        row[f"cyc_{c}"] = ev["cycles"] / dur
        row[f"cs_{c}"] = ev["context-switches"] / dur
        for short, name in (("sbe", "stall_backend"), ("sfe", "stall_frontend"), ("l3", "l3d_cache_refill"),
                            ("tlb", "l2d_tlb_refill"), ("brm", "br_mis_pred")):
            if name in ev:
                row[f"{short}_{c}"] = ev[name] / dur
    for role, tid in (b.get("pins") or {}).items():  # a pinned thread must be seen where it was put
        seen = [t[4] for s in ss for t in s["thr"] if t[0] == tid]
        home = (7,) if role.startswith("ppu") else (4, 5, 6)
        if seen and sum(c in home for c in seen) < 0.9 * len(seen):
            bad.append("pin-not-held")
    row["bad"] = ",".join(bad)
    return row


def fit(rs):
    return np.linalg.lstsq(np.array([r["x"] for r in rs]), np.array([r["y"] for r in rs]), rcond=None)[0]


def robust_fit(rs, boots=1500):
    """Least squares, residuals beyond 2.5 MAD dropped (scene cuts), bootstrap 95% interval."""
    e = fit(rs)
    for _ in range(3):
        res = np.array([r["y"] - float(np.dot(e, r["x"])) for r in rs])
        mad = float(np.median(np.abs(res - np.median(res)))) * 1.4826 + 1e-9
        keep = [r for r, z in zip(rs, res) if abs(z) < 2.5 * mad]
        if len(keep) == len(rs) or len(keep) < 8:
            break
        rs, e = keep, fit(keep)
    rng = random.Random(1)
    bs = np.array([fit([rng.choice(rs) for _ in rs]) for _ in range(boots)])
    res = np.array([r["y"] - float(np.dot(e, r["x"])) for r in rs])
    return e, np.percentile(bs, [2.5, 97.5], axis=0), len(rs), float(res.std())


def steps(blocks, samples, frames, win=4.0, vec=None):
    ft = [f[0] for f in frames]
    st_t = [s["t"] for s in samples]

    def window(a, b):
        i, j = bisect.bisect_left(ft, a), bisect.bisect_right(ft, b)
        ss = samples[bisect.bisect_left(st_t, a - 0.5):bisect.bisect_right(st_t, b + 0.5)]
        if j - i < 5 or len(ss) < 2:
            return None
        first = {t[0]: t for t in ss[0]["thr"]}
        cores = Counter()
        for tid, comm, ut, stt, _ in ss[-1]["thr"]:
            if tid in first:
                cores[cls(comm)] += (ut + stt - first[tid][2] - first[tid][3]) / 100.0 / (ss[-1]["t"] - ss[0]["t"])
        sh = [int(m.group(1)) for m in (re.search(r"\|(\d+)\+", s["live"]) for s in ss) if m]
        return {"fps": (j - i) / (b - a), "gpu": st.mean(f[2] for f in frames[i:j]),
                "f": [st.mean(s["f"][k] for s in ss) for k in range(3)], "cores": cores,
                "sh": sh[-1] - sh[0] if len(sh) > 1 else 0}

    out = []
    for a, b in zip(blocks, blocks[1:]):
        pre, post = window(b["t_apply"] - win - 0.2, b["t_apply"] - 0.2), window(b["t_apply"] + 0.6, b["t_apply"] + 0.6 + win)
        if pre and post:
            had = lambda blk: [int(r in (blk.get("pins") or {})) for r in ("rsx", "ppu1", "ppu2")]  # what was pinned, not what was asked
            x = [p - q for p, q in zip(had(b), had(a))] if vec else \
                [math.log(post["f"][k] / pre["f"][k]) for k in range(3)]
            out.append({"x": x, "pre": pre, "post": post, "y": math.log(post["fps"] / pre["fps"]), "t": b["t_apply"]})
    return out


def print_steps(tr, hangs, labels=KEYS, what="fps elasticity"):
    quiet = [t for t in tr if not any(t["t"] - 10 <= h <= t["t"] + 5 for h in hangs)]
    ok = [t for t in quiet if t["pre"]["sh"] + t["post"]["sh"] == 0 and max(t["pre"]["fps"], t["post"]["fps"]) <= 52]
    print(f"\nswitches near a GPU hang: {len(tr) - len(quiet)}; with shader compiles or FMV: {len(quiet) - len(ok)}")
    print(f"\n== PRIMARY: step response at arm switches ==\n{len(tr)} switches; {len(ok)} usable "
          f"(3D content, no shader compiles in the window)")
    for label, sel in (("GPU load >= 85% (GPU-saturated)", [t for t in ok if max(t["pre"]["gpu"], t["post"]["gpu"]) >= 85]),
                       ("GPU load <  85% (GPU has headroom)", [t for t in ok if max(t["pre"]["gpu"], t["post"]["gpu"]) < 85]),
                       ("all usable", ok)):
        if len(sel) < 8:
            print(f"-- {label}: N={len(sel)}, too few to fit")
            continue
        e, ci, n, sd = robust_fit(sel)
        print(f"-- {label}: N={len(sel)} kept={n} residual sd={sd:.3f}")
        print(f"   {what}  " + "   ".join(f"{k} {e[i]:+.2f} [{ci[0][i]:+.2f},{ci[1][i]:+.2f}]" for i, k in enumerate(labels)))
    print("-- cpu-time response per class, all usable (d ln cores-busy per unit of each factor):")
    for c in ("SPU.wrk", "SPU.200", "PPU", "RSX", "other"):
        sel = [{"x": t["x"], "y": math.log(t["post"]["cores"][c] / t["pre"]["cores"][c])} for t in ok
               if t["pre"]["cores"][c] > 0.05 and t["post"]["cores"][c] > 0.05]
        if len(sel) < 8:
            continue
        e, ci, n, _ = robust_fit(sel, 800)
        print(f"   {c:8s} {st.median(t['pre']['cores'][c] for t in ok):4.2f} cores  " +
              "   ".join(f"{k} {e[i]:+.2f} [{ci[0][i]:+.2f},{ci[1][i]:+.2f}]" for i, k in enumerate(labels)))


def med_iqr(xs):
    xs = sorted(xs)
    if not xs:
        return "n/a"
    return f"{st.median(xs):.3f} [{pct(xs, .25):.3f}-{pct(xs, .75):.3f}]"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("run")
    ap.add_argument("--frames", help="host frames.log: 'epoch flip=N ...' lines (Pitlink flip cross-check)")
    ap.add_argument("--scene", help="only blocks of this scene class (3d | fmv)")
    ap.add_argument("--window", help="only blocks/switches inside EPOCH0-EPOCH1[,EPOCH0-EPOCH1...]")
    a = ap.parse_args()
    meta, blocks, samples, frames, hangs = load(a.run)
    rows = [block_row(b, meta, samples, frames, hangs, a.run) for b in blocks]
    cols = sorted({k for r in rows for k in r}, key=lambda k: (k not in ("i", "cyc", "arm", "bad"), k))
    with open(f"{a.run}/blocks.tsv", "w") as f:
        f.write("\t".join(cols) + "\n")
        for r in rows:
            f.write("\t".join(f"{r.get(c, ''):.4g}" if isinstance(r.get(c), float) else str(r.get(c, ""))
                              for c in cols) + "\n")
    if a.scene:
        rows = [r for r in rows if r["scene"] == a.scene]
    wins = [tuple(float(x) for x in w.split("-")) for w in a.window.split(",")] if a.window else []
    if wins:
        keep = {b["i"] for b in blocks if any(w0 <= b["t0"] and b["t1"] <= w1 for w0, w1 in wins)}
        rows = [r for r in rows if r["i"] in keep]
    c_of = {k: meta["caps"][k] / meta["hw"][k] for k in KEYS}
    print(f"run: {a.run}  title={meta['title']} core={meta['active_core']} tune={meta['active_tune']} "
          f"kernel={meta['kernel']}")
    print(f"caps: " + ", ".join(f"{k} {meta['caps'][k] / 1e6:.2f}/{meta['hw'][k] / 1e6:.2f} GHz (c={c_of[k]:.3f})"
                                for k in KEYS))
    print(f"blocks: {len(rows)}  clean: {sum(not r['bad'] for r in rows)}  "
          f"rejected: {dict((k, sum(k in r['bad'] for r in rows)) for k in ('cap-not-held', 'thermal-trim', 'governor', 'gpu-hang', 'shaders', 'load-screen'))}")
    print(f"gpu-hang/keepalive dmesg lines in run window: {sum(blocks[0]['t_apply'] <= h <= blocks[-1]['t1'] for h in hangs)}")
    if a.frames:
        fl = []
        for l in open(a.frames):
            m = re.match(r"(\d+) flip=(\d+)", l)
            if m:
                fl.append((int(m.group(1)), int(m.group(2))))
        if len(fl) >= 2:
            (ta, fa), (tb, fb) = fl[0], fl[-1]
            mg = sum(ta <= f[0] <= tb for f in frames)
            print(f"flip cross-check: Pitlink {fb - fa} flips vs MangoHud {mg} rows over {tb - ta} s "
                  f"({100 * (mg - (fb - fa)) / max(1, fb - fa):+.2f}%)")
    aff = meta.get("mode") == "affinity"
    base_arm = "D" if aff else "base"
    base = {r["cyc"]: r for r in rows if r["arm"] == base_arm and not r["bad"]}
    classes = ("SPU.wrk", "SPU.200", "PPU", "RSX", "AUD", "other")
    print("\n== base arm, clean blocks (absolute) ==")
    bl = list(base.values())
    if bl:
        print(f"N={len(bl)}  fps {med_iqr([r['fps'] for r in bl])}  ft_p99 {med_iqr([r['ft_p99'] for r in bl])} ms  "
              f"lock% {med_iqr([r['lock_pct'] for r in bl])}  cpu_temp {st.median(r['tc'] for r in bl):.0f}C")
        print(f"    psi_some% {med_iqr([r.get('psi_some_pct', 0) for r in bl])}  util silver/gold/prime % "
              + " / ".join(f"{st.median(r.get(f'util_{k}', 0) for r in bl):.0f}" for k in KEYS)
              + f"  rsxload {st.median(r['rsxload'] for r in bl):.0f}  av/s {st.median(r['av'] for r in bl):.0f}")
        print(f"    audio per s: sil {med_iqr([r.get('aud_sil_s', 0) for r in bl])}  "
              f"skip {st.median(r.get('aud_skip_s', 0) for r in bl):.2f}  conc {st.median(r.get('aud_conc_s', 0) for r in bl):.1f}")
        print("    class     cores  Ginstr/s  IPC   cs/s   residency s/g/p")
        for c in classes:
            g = lambda k: st.median(r.get(k, 0) for r in bl)
            ins, cyc = g(f"ins_{c}"), g(f"cyc_{c}")
            print(f"    {c:8s} {g(f'cpu_{c}'):5.2f}  {ins / 1e9:7.2f}  {ins / cyc if cyc else 0:4.2f} {g(f'cs_{c}'):6.0f}   "
                  + "/".join(f"{g(f'res_{c}_{k}'):.2f}" for k in KEYS))
    if bl and any(f"sbe_{c}" in r for r in bl for c in classes):
        print("    class     backend-stall  frontend-stall  L3 miss/kinstr  TLB walk/kinstr  br-miss/kinstr")
        for c in classes:
            g = lambda k: st.median(r.get(k, 0) for r in bl)
            cyc, ins = g(f"cyc_{c}") or 1, (g(f"ins_{c}") or 1) / 1000
            print(f"    {c:8s} {100 * g(f'sbe_{c}') / cyc:10.0f}%  {100 * g(f'sfe_{c}') / cyc:12.0f}%  "
                  f"{g(f'l3_{c}') / ins:13.2f}  {g(f'tlb_{c}') / ins:14.2f}  {g(f'brm_{c}') / ins:13.2f}")
    print("\n== arm / base, paired inside each cycle: median [IQR] ==")
    for arm in [x for x in meta["arms"] if x != base_arm]:
        pairs = [(r, base[r["cyc"]]) for r in rows if r["arm"] == arm and not r["bad"] and r["cyc"] in base
                 and r["scene"] == base[r["cyc"]]["scene"]]
        if not pairs:
            print(f"-- {arm}: no clean pairs")
            continue
        fr = [x["fps"] / b["fps"] for x, b in pairs]
        print(f"-- {arm}  N={len(pairs)} cycles")
        print(f"   fps ratio {med_iqr(fr)}   ft_p99 ratio {med_iqr([x['ft_p99'] / b['ft_p99'] for x, b in pairs])}"
              f"   lock% {st.median(x['lock_pct'] for x, _ in pairs):.0f} vs base {st.median(b['lock_pct'] for _, b in pairs):.0f}")
        if len(ARMS.get(arm, ())) == 1:
            k = ARMS[arm][0]
            el = [math.log(x["fps"] / b["fps"]) / math.log(x[f"fq_{k}"] / b[f"fq_{k}"]) for x, b in pairs
                  if x["fps"] > 0 and x[f"fq_{k}"] < 0.97 * b[f"fq_{k}"]]
            print(f"   elasticity {med_iqr(el)}  (measured freq ratio "
                  f"{st.median(x[f'fq_{k}'] / b[f'fq_{k}'] for x, b in pairs):.3f})")
        else:
            print("   measured freq ratio s/g/p " + "/".join(
                f"{st.median(x[f'fq_{k}'] / b[f'fq_{k}'] for x, b in pairs):.3f}" for k in KEYS))
        print(f"   psi_some% {st.median(x.get('psi_some_pct', 0) for x, _ in pairs):.1f} vs "
              f"{st.median(b.get('psi_some_pct', 0) for _, b in pairs):.1f}   sil/s "
              f"{st.median(x.get('aud_sil_s', 0) for x, _ in pairs):.1f} vs {st.median(b.get('aud_sil_s', 0) for _, b in pairs):.1f}")
        print("   class     instr r            cpu-time u         (per frame: r/fps-ratio)")
        for c in classes:
            rr = [x[f"ins_{c}"] / b[f"ins_{c}"] for x, b in pairs if b.get(f"ins_{c}") and x.get(f"ins_{c}")]
            uu = [x[f"cpu_{c}"] / b[f"cpu_{c}"] for x, b in pairs if b.get(f"cpu_{c}") and x.get(f"cpu_{c}")]
            pf = [(x[f"ins_{c}"] / x["fps"]) / (b[f"ins_{c}"] / b["fps"]) for x, b in pairs
                  if b.get(f"ins_{c}") and x.get(f"ins_{c}") and x["fps"] > 0]
            print(f"   {c:8s} {med_iqr(rr):22s} {med_iqr(uu):22s} {st.median(pf) if pf else float('nan'):.3f}")
    tr = steps(blocks, samples, frames, vec=meta["arm_vec"] if aff else None)
    if wins:
        tr = [t for t in tr if any(w0 + 5 <= t["t"] <= w1 - 5 for w0, w1 in wins)]
    if aff:
        print_steps(tr, hangs, ("rsx-off-prime", "ppu1-on-prime", "ppu2-on-prime"), "ln fps change when the pin is applied")
    else:
        print_steps(tr, hangs)
    print(f"\nper-block table: {a.run}/blocks.tsv")


if __name__ == "__main__":
    main()
