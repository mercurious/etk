#!/usr/bin/env python3
"""CPU-cluster elasticity probe -- runs ON the rig, next to a running RPCS3.

Two questions, one method (interleaved blocks; each cycle visits every arm once, shuffled):
  --mode freq      how much does the frame rate move when ONE cpu cluster gets slower?
                   An arm caps scaling_max_freq of its cluster(s) to ~CAP_FRAC of hardware max.
  --mode affinity  does it matter WHERE the busy threads run? Arms: D = the scheduler's own
                   placement; R = rsx::thread held off the prime core (cpus 4-6); P1 = R plus the
                   busiest PPU thread pinned to prime; P2 = R plus the two busiest PPU threads.
Each arm waits SETTLE seconds, then measures BLOCK seconds. The analysis reads the step in fps
across each arm switch, where the content is continuous.

Everything is volatile: caps are sysfs writes, restored on every exit path
(normal end, SIGTERM/SIGHUP/SIGINT, emulator death, thermal abort). Nothing persists.

Outputs in --out:
  blocks.jsonl   one row per block: arm, caps, measure window (epoch), verified freqs
  samples.jsonl  1 Hz: freqs, temps, PSI, per-cpu jiffies, per-thread utime/stime/cpu,
                 mango CSV line count, the fork's perf/audio stat lines
  blk_NNN.perf   `perf stat --per-thread` (cycles, instructions, cs, migrations)
  mango.csv, perf_log, audio_log, dmesg.txt, meta.json; DONE (last, with the exit reason)
"""
import argparse, glob, json, os, random, shutil, signal, subprocess, sys, threading, time

POL = {"silver": "/sys/devices/system/cpu/cpufreq/policy0",
       "gold": "/sys/devices/system/cpu/cpufreq/policy4",
       "prime": "/sys/devices/system/cpu/cpufreq/policy7"}
ARMS = {"base": (), "silver": ("silver",), "gold": ("gold",), "prime": ("prime",),
        "all": ("silver", "gold", "prime")}
GPU = "/sys/class/devfreq/3d00000.gpu/cur_freq"
MANGO_DIR = "/dev/shm/etk_shm/mangolog"
TEMP_ABORT_C = 95
AFF = {"D": (), "R": ("rsx",), "P1": ("rsx", "ppu1"), "P2": ("rsx", "ppu1", "ppu2")}
GOLD_CPUS, PRIME_CPUS = {4, 5, 6}, {7}
# cycles is the fixed counter; the six programmable ones are all used, so nothing multiplexes
EVENTS = ("cycles,instructions,stall_backend,stall_frontend,l3d_cache_refill,l2d_tlb_refill,br_mis_pred,"
          "context-switches,cpu-migrations")


def rd(path, default=""):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def wr(path, val):
    with open(path, "w") as f:
        f.write(str(val))


def find_emu():
    for comm in glob.glob("/proc/[0-9]*/task/*/comm"):
        if rd(comm) == "rsx::thread":
            return int(comm.split("/")[2])
    return None


def threads(pid):
    out = []
    for stat in glob.glob(f"/proc/{pid}/task/*/stat"):
        raw = rd(stat)
        if not raw:
            continue
        head, _, tail = raw.rpartition(")")
        f = tail.split()
        out.append([int(head.split(" ", 1)[0]), head.split("(", 1)[1], int(f[11]), int(f[12]), int(f[36])])
    return out


def temps():
    cpu, gpu = [], []
    for z in glob.glob("/sys/class/thermal/thermal_zone*"):
        typ, t = rd(z + "/type"), rd(z + "/temp", "0")
        try:
            c = int(t) / 1000.0
        except ValueError:
            continue
        if typ.startswith("cpu"):
            cpu.append(c)
        elif typ.startswith("gpu"):
            gpu.append(c)
    return max(cpu, default=0), max(gpu, default=0)


def cpustat():
    rows = []
    for line in rd("/proc/stat").splitlines():
        if line.startswith("cpu") and line[3].isdigit():
            v = [int(x) for x in line.split()[1:9]]
            rows.append([sum(v) - v[3] - v[4], sum(v)])  # busy, total jiffies
    return rows


def psi():
    out = {}
    for line in rd("/proc/pressure/cpu").splitlines():
        kind, *kv = line.split()
        out[kind] = int(dict(x.split("=") for x in kv)["total"])
    return out


class Mango:
    """Line count + last `elapsed` of the live MangoHud per-frame CSV, mirrored into the run dir
    as it grows: the session postmortem moves the live file away the moment the game exits."""

    def __init__(self, out):
        self.path, self.off, self.lines, self.last, self.tail = None, 0, 0, None, b""
        self.copy = open(os.path.join(out, "mango.csv"), "wb")

    def poll(self):
        if self.path is None:
            cands = sorted(glob.glob(MANGO_DIR + "/*.csv"), key=os.path.getmtime)
            if not cands:
                return
            self.path = cands[-1]
        try:
            with open(self.path, "rb") as f:
                f.seek(self.off)
                chunk = f.read()
        except OSError:
            return
        if not chunk:
            return
        self.off += len(chunk)
        self.copy.write(chunk)
        self.copy.flush()
        data = self.tail + chunk
        rows = data.split(b"\n")
        self.tail = rows.pop()
        self.lines += len(rows)
        for row in reversed(rows):
            try:
                self.last = int(row.rsplit(b",", 1)[1])
                break
            except (IndexError, ValueError):
                continue


class Probe:
    def __init__(self, a):
        self.a = a
        self.pid = find_emu()
        if self.pid is None:
            sys.exit("no emulator (no thread named rsx::thread)")
        self.orig = {k: (rd(p + "/scaling_min_freq"), rd(p + "/scaling_max_freq"), rd(p + "/scaling_governor"))
                     for k, p in POL.items()}
        # What "uncapped" means. scaling_max_freq reads back the EFFECTIVE limit, so a cluster the
        # kernel's thermal cooling has trimmed by an OPP or two reads below hardware max; writing
        # that value back would turn a passing thermal trim into a standing user cap. A max within
        # 10% of hardware max is therefore restored to hardware max, and a min that was pinned to
        # the max stays pinned to it.
        self.rest = {}
        for k, p in POL.items():
            mn, mx, hw = int(self.orig[k][0]), int(self.orig[k][1]), int(rd(p + "/cpuinfo_max_freq"))
            top = hw if mx >= 0.9 * hw else mx
            self.rest[k] = (top if mn == mx else mn, top)
        self.caps = {}
        for k, p in POL.items():
            hw = int(rd(p + "/cpuinfo_max_freq"))
            opps = [int(x) for x in rd(p + "/scaling_available_frequencies").split()]
            self.caps[k] = min(opps, key=lambda o: abs(o - a.cap_frac * hw))
        self.arm, self.phase, self.stop, self.reason = "idle", "idle", threading.Event(), "ok"
        self.recent, self.touched, self.pins = [], {}, {}
        os.makedirs(a.out, exist_ok=True)
        self.mango = Mango(a.out)

    def apply(self, arm):
        if self.a.mode == "affinity":
            return self.apply_aff(arm)
        for k, p in POL.items():
            mn, mx = self.rest[k]
            if k in ARMS[arm]:
                wr(p + "/scaling_min_freq", rd(p + "/cpuinfo_min_freq"))
                wr(p + "/scaling_max_freq", self.caps[k])
            else:
                wr(p + "/scaling_max_freq", mx)
                wr(p + "/scaling_min_freq", mn)

    def pin(self, role, tid, cpus):
        try:
            self.touched.setdefault(tid, os.sched_getaffinity(tid))
            os.sched_setaffinity(tid, cpus)
            self.pins[role] = tid
        except OSError:
            pass  # the thread ended between the sample and the pin

    def unpin(self):
        for tid, mask in self.touched.items():
            try:
                os.sched_setaffinity(tid, mask)
            except OSError:
                pass
        self.touched, self.pins = {}, {}

    def apply_aff(self, arm):
        self.unpin()
        if not AFF[arm] or len(self.recent) < 2:
            return
        (_, old), (_, new) = self.recent[0], self.recent[-1]
        was = {t[0]: t[2] + t[3] for t in old}
        busy = sorted(((t[2] + t[3] - was.get(t[0], t[2] + t[3]), t[0], t[1].strip()) for t in new), reverse=True)
        ppu = [tid for _, tid, comm in busy if comm.startswith("PPU[")]
        rsx = [tid for _, tid, comm in busy if comm == "rsx::thread"]
        if "rsx" in AFF[arm] and rsx:
            self.pin("rsx", rsx[0], GOLD_CPUS)
        for n, role in enumerate(("ppu1", "ppu2")):
            if role in AFF[arm] and len(ppu) > n:
                self.pin(role, ppu[n], PRIME_CPUS)

    def restore(self):
        self.unpin()
        for k, p in POL.items():
            mn, mx = self.rest[k]
            try:
                wr(p + "/scaling_max_freq", mx)
                wr(p + "/scaling_min_freq", mn)
            except OSError as e:
                print("RESTORE FAILED", k, e, flush=True)

    def freqs(self):
        return [int(rd(POL[k] + "/scaling_cur_freq", "0")) for k in ("silver", "gold", "prime")]

    def sampler(self):
        with open(os.path.join(self.a.out, "samples.jsonl"), "w") as f:
            nxt = time.time()
            while not self.stop.is_set():
                self.mango.poll()
                tc, tg = temps()
                row = {"t": round(time.time(), 3), "arm": self.arm, "ph": self.phase, "f": self.freqs(),
                       "gov": [rd(POL[k] + "/scaling_governor") for k in ("silver", "gold", "prime")],
                       "gpuf": int(rd(GPU, "0")), "tc": tc, "tg": tg, "psi": psi(), "cpu": cpustat(),
                       "ml": self.mango.lines, "me": self.mango.last,
                       "perf": rd("/dev/shm/rpcs3_perf_stat"), "aud": rd("/dev/shm/rpcs3_audio_stat"),
                       "live": rd("/dev/shm/etk_shm/live_stat.txt"), "thr": threads(self.pid)}
                self.recent = (self.recent + [(row["t"], row["thr"])])[-8:]
                f.write(json.dumps(row, separators=(",", ":")) + "\n")
                f.flush()
                if not os.path.isdir(f"/proc/{self.pid}"):
                    self.reason = "emulator gone"
                    self.stop.set()
                if tc >= TEMP_ABORT_C:
                    self.reason = f"thermal abort {tc:.0f}C"
                    self.stop.set()
                nxt += 1.0
                self.stop.wait(max(0.0, nxt - time.time()))

    def run(self):
        a = self.a
        arms = a.arms.split(",")
        rng = random.Random(a.seed)
        json.dump({"pid": self.pid, "orig": self.orig, "caps": self.caps, "arms": arms, "block": a.block,
                   "mode": a.mode, "arm_vec": {k: [int(r in v) for r in ("rsx", "ppu1", "ppu2")] for k, v in AFF.items()},
                   "settle": a.settle, "cycles": a.cycles, "seed": a.seed, "t0": time.time(),
                   "uptime0": float(rd("/proc/uptime").split()[0]), "kernel": os.uname().release,
                   "hw": {k: int(rd(p + "/cpuinfo_max_freq")) for k, p in POL.items()},
                   "active_core": rd(a.etk + "/etk_telemetry/active_core.txt"),
                   "active_tune": rd(a.etk + "/etk_telemetry/active_tune.txt"),
                   "title": rd("/dev/shm/etk_shm/active_id.txt")},
                  open(os.path.join(a.out, "meta.json"), "w"), indent=1)
        th = threading.Thread(target=self.sampler, daemon=True)
        th.start()
        time.sleep(2.5)  # two samples in hand before the first arm (the affinity arms rank threads by them)
        i = 0
        with open(os.path.join(a.out, "blocks.jsonl"), "w") as bf:
            for cyc in range(a.cycles):
                order = arms[:]
                rng.shuffle(order)
                for arm in order:
                    if self.stop.is_set():
                        break
                    self.arm, self.phase = arm, "settle"
                    t_apply = time.time()
                    self.apply(arm)
                    if self.stop.wait(a.settle):
                        break
                    self.phase = "meas"
                    f0, t0 = self.freqs(), time.time()
                    subprocess.run(["perf", "stat", "-x,", "-o", os.path.join(a.out, f"blk_{i:03d}.perf"),
                                    "-e", EVENTS,
                                    "--per-thread", "-p", str(self.pid), "--", "sleep", str(a.block)],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    t1, f1 = time.time(), self.freqs()
                    bf.write(json.dumps({"i": i, "cyc": cyc, "arm": arm, "t_apply": t_apply, "t0": t0, "t1": t1,
                                         "f0": f0, "f1": f1, "pins": dict(self.pins)}) + "\n")
                    bf.flush()
                    print(f"blk {i:03d} cyc {cyc} {arm:6s} {t1 - t0:5.1f}s f={f1}", flush=True)
                    i += 1
        self.arm, self.phase = "idle", "idle"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="/tmp/elast/out")
    ap.add_argument("--mode", choices=("freq", "affinity"), default="freq")
    ap.add_argument("--arms", help="default: base,silver,gold,prime,all (freq) or D,R,P1,P2 (affinity)")
    ap.add_argument("--block", type=float, default=15)
    ap.add_argument("--settle", type=float, default=3)
    ap.add_argument("--cycles", type=int, default=10)
    ap.add_argument("--cap-frac", type=float, default=0.73)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--etk", default="/storage/roms/etk")
    ap.add_argument("--wait", type=float, default=0, help="arm at idle: wait up to this many seconds for the emulator")
    a = ap.parse_args()
    os.sched_setaffinity(0, {0, 1, 2, 3})
    os.nice(5)
    t_end = time.time() + a.wait
    while find_emu() is None and time.time() < t_end:
        time.sleep(2)
    a.arms = a.arms or ("D,R,P1,P2" if a.mode == "affinity" else "base,silver,gold,prime,all")
    p = Probe(a)

    def bail(sig, _):
        p.reason = f"signal {sig}"
        p.stop.set()
        raise SystemExit(1)

    for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(s, bail)
    try:
        p.run()
    finally:
        p.stop.set()
        p.restore()
        time.sleep(1.2)
        for src, dst in (("/dev/shm/rpcs3_perf_log", "perf_log"), ("/dev/shm/rpcs3_audio_log", "audio_log")):
            if src and os.path.exists(src):
                shutil.copyfile(src, os.path.join(a.out, dst))
        with open(os.path.join(a.out, "dmesg.txt"), "w") as f:
            f.write(f"# uptime={rd('/proc/uptime').split()[0]} epoch={time.time():.3f}\n")
            f.write(subprocess.run("dmesg | grep -E 'a6xx|keepalive|hangcheck|thermal'", shell=True,
                                   capture_output=True, text=True).stdout)
        after = {k: (rd(q + "/scaling_min_freq"), rd(q + "/scaling_max_freq")) for k, q in POL.items()}
        ok = all(int(after[k][1]) >= 0.9 * p.rest[k][1] for k in POL)  # thermal trim may still hold it below
        with open(os.path.join(a.out, "DONE"), "w") as f:
            f.write(f"{p.reason}\nrestored={'yes' if ok else 'NO'} {after}\n")
        print("DONE", p.reason, "restored", ok, flush=True)


if __name__ == "__main__":
    main()
