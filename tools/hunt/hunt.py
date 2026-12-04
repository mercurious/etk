#!/usr/bin/env python3
"""hunt.py -- the Engineer's crash-hunt tool: mint a patched RPCS3 core on etk-cloud, put it on
the car over the USB garage, pin a game to it, and undo all of that.

  hunt.py status                the car's hunt state (Autonomy switch, override, hunt files) and
                                this host's mints
  hunt.py mint --base SHA --patch patches/X.patch [--id ID] [--marker SYM] [--label TEXT] [--dry-run]
                                one rpcs3 mint on etk-cloud: the base commit + the patch committed
                                on fork branch hunt/<ID>, through forge.sh --hunt, staged to
                                emulators/hunt/. Long: run it in the background.
  hunt.py put mNN|ARTIFACT [--id ID]
                                copy a minted core to the car's emulators/hunt/, chunked, sha
                                checked at the car
  hunt.py pin mNN|ARTIFACT --game SERIAL [--id ID]
                                that game launches on the core from its next launch
  hunt.py unpin --game SERIAL   drop the game's override
  hunt.py rollback              drop every override
  hunt.py end                   the car back to its defaults: no overrides, no hunt files, no
                                debug env

ID defaults to hunt-<YYYYMMDD> (today, UTC). The gate is the car's Pitstop TOOLS -> Autonomy
switch: with it off the car refuses put and pin. A hunt needs the car on the USB cable.
Exit: 0 ok, 1 refused/failed, 2 usage.
"""
import argparse
import base64
import datetime as dt
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ETK = os.path.abspath(os.path.join(HERE, "..", ".."))
FORGE = [os.path.join(ETK, "forge.sh")]
HUNT_STAGE = os.path.join(ETK, "emulators", "hunt")
HUNT_STATE = os.path.join(ETK, "state", "hunt")
PUT_CHUNK = 768 << 10                    # raw bytes per garage put (the car takes <= 1 MiB)
FORK_FILES = ("scripts/package-appimage.sh", "scripts/verify-markers.sh")
ID_RE = re.compile(r"^hunt-[A-Za-z0-9._-]+$")
SERIAL_RE = re.compile(r"^[A-Z]{4}\d{5}$")
PATCH_RE = re.compile(r"^patches/[A-Za-z0-9._-]+\.patch$")   # it reaches node-side shell strings
ARTIFACT_RE = re.compile(r"^rpcs3-etk_hunt-[A-Za-z0-9._-]+_linux_aarch64\.AppImage$")


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def today_id():
    return "hunt-" + dt.datetime.now(dt.timezone.utc).strftime("%Y%m%d")


def garage_session(timeout):
    """The USB garage (tools/pitlink/client.py); tests replace this."""
    sys.path.insert(0, os.path.join(HERE, "..", "pitlink"))
    from client import GarageSession
    return GarageSession(timeout)


def git(fork, *args):
    r = subprocess.run(["git", "-C", fork, *args], capture_output=True)
    if r.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)}: {r.stderr.decode(errors='replace').strip()[:200]}")
    return r.stdout


def fork_dir():
    sys.path.insert(0, os.path.join(HERE, "..", "autopilot"))
    import etkconf
    conf = etkconf.read_conf(os.path.join(ETK, "etk.conf"))
    return conf.get("FORGE_RPCS3_FORK") or os.path.expanduser("~/etk-rpcs3-gtk")


def mints_dir(hid):
    return os.path.join(HUNT_STATE, hid, "mints")


def list_mints():
    """[(id, mint.json dict)] for every mint on this host, oldest id first."""
    out = []
    if not os.path.isdir(HUNT_STATE):
        return out
    for hid in sorted(os.listdir(HUNT_STATE)):
        md = mints_dir(hid)
        if not os.path.isdir(md):
            continue
        for m in sorted(os.listdir(md)):
            try:
                with open(os.path.join(md, m, "mint.json")) as f:
                    out.append((hid, json.load(f)))
            except (OSError, ValueError):
                out.append((hid, {"n": m, "state": "no mint.json (running or interrupted)"}))
    return out


# ---- status ------------------------------------------------------------------------------

def cmd_status(a, out):
    rc = 0
    try:
        with garage_session(30.0) as gs:
            rep = gs.call({"op": "hunt_status"})
        rep.pop("ok", None)
        out(f"car       Autonomy {rep.get('autonomy')}  serial {rep.get('serial')}  now {rep.get('now')}")
        out(f"override  {json.dumps(rep.get('override') or {})}")
        out(f"files     {', '.join(rep.get('files') or []) or '-'}")
        if rep.get("refusals"):
            out(f"refusals  {json.dumps(rep['refusals'])[:400]}")
    except Exception as e:
        out(f"car       unreachable: {e}")
        rc = 1
    mints = list_mints()
    out(f"mints     {len(mints) or 'none'}")
    for hid, m in mints:
        n = m.get("n")
        tag = f"m{n:02d}" if isinstance(n, int) else n
        state = m.get("state") or ("dry run" if m.get("dry_run") else "minted" if m.get("sha256") else
                                   f"failed rc {m.get('rc')}")
        out(f"  {hid} {tag}  {state}  {m.get('artifact', '')}  {m.get('label', '')}".rstrip())
    return rc


# ---- mint --------------------------------------------------------------------------------

def prepare_mint(a, fork):
    """Extract the branch's committed inputs into a fresh mNN/src. -> dict."""
    branch = f"hunt/{a.id}"
    branch_sha = git(fork, "rev-parse", "--verify", f"refs/heads/{branch}").decode().strip()
    md = mints_dir(a.id)
    n = 1 + (len(os.listdir(md)) if os.path.isdir(md) else 0)
    mdir = os.path.join(md, f"m{n:02d}")
    src = os.path.join(mdir, "src")
    for rel in (a.patch,) + FORK_FILES:
        data = git(fork, "show", f"{branch_sha}:{rel}")
        os.makedirs(os.path.dirname(os.path.join(src, rel)), exist_ok=True)
        with open(os.path.join(src, rel), "wb") as f:
            f.write(data)
    with open(os.path.join(src, a.patch), "rb") as f:
        patch_sha = sha256(f.read())
    artifact = f"rpcs3-etk_{a.id}-m{n:02d}_armsx3-{a.base[:9]}_linux_aarch64.AppImage"
    env = {"HUNT_BASE": a.base, "HUNT_FORK": src, "HUNT_PATCH": os.path.join(src, a.patch), "HUNT_ARTIFACT": artifact}
    if a.marker:
        env["HUNT_MARKER"] = a.marker
    return {"env": env, "mdir": mdir, "artifact": artifact, "branch": branch, "branch_sha": branch_sha,
            "patch_sha": patch_sha, "n": n}


def cmd_mint(a, out):
    if not re.match(r"^[0-9a-f]{7,40}$", a.base):
        out("hunt mint: --base must be a commit sha (7-40 hex)")
        return 1
    if not PATCH_RE.match(a.patch):
        out(f"hunt mint: --patch {a.patch!r} must be patches/<[A-Za-z0-9._-]>.patch")
        return 1
    if a.marker and not re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", a.marker):
        out("hunt mint: --marker must be a symbol name")
        return 1
    os.makedirs(HUNT_STATE, exist_ok=True)
    with open(os.path.join(HUNT_STATE, "mint.lock"), "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            out("hunt mint: REFUSED -- a mint is already running (one at a time)")
            return 1
        try:
            m = prepare_mint(a, fork_dir())
        except (RuntimeError, OSError) as e:
            out(f"hunt mint: REFUSED -- {e}")
            return 1
        log = os.path.join(m["mdir"], "forge.log")
        cmd = FORGE + ["--hunt", a.id, "rpcs3", "--verbose"] + (["--dry-run"] if a.dry_run else [])
        out(f"hunt mint m{m['n']:02d}: {a.base[:9]} + {a.patch} ({m['branch']} @ {m['branch_sha'][:9]})"
            f"{' DRY RUN' if a.dry_run else ''}; log {log}")
        t0 = time.time()
        with open(log, "wb") as f:
            rc = subprocess.run(cmd, stdout=f, stderr=subprocess.STDOUT, env={**os.environ, **m["env"]},
                                cwd=ETK).returncode
        rec = {"n": m["n"], "id": a.id, "base": a.base, "branch": m["branch"], "branch_sha": m["branch_sha"],
               "patch": a.patch, "patch_sha": m["patch_sha"], "artifact": m["artifact"], "rc": rc,
               "minutes": round((time.time() - t0) / 60, 1), "label": a.label, "dry_run": a.dry_run}
        art = os.path.join(HUNT_STAGE, m["artifact"])
        ok = rc == 0 and (a.dry_run or os.path.isfile(art))
        if ok and not a.dry_run:
            with open(art, "rb") as f:
                rec["sha256"] = sha256(f.read())
        with open(os.path.join(m["mdir"], "mint.json"), "w") as f:
            json.dump(rec, f, indent=1)
        if not ok:
            with open(log, "rb") as f:
                tail = f.read()[-600:].decode(errors="replace")
            out(f"hunt mint m{m['n']:02d}: FAILED in {rec['minutes']} min (rc {rc}; {log})\n{tail}")
            return 1
        out(f"hunt mint m{m['n']:02d}: " + ("DRY RUN ok" if a.dry_run else
            f"MINTED in {rec['minutes']} min -- {os.path.relpath(art, ETK)} {rec['sha256'][:12]}"))
        return 0


# ---- the car -----------------------------------------------------------------------------

def resolve(which, hid):
    """mNN (under hunt id `hid`) or an artifact name -> artifact name. Raises RuntimeError."""
    if re.match(r"^m\d+$", which):
        path = os.path.join(mints_dir(hid), f"m{int(which[1:]):02d}", "mint.json")
        try:
            with open(path) as f:
                m = json.load(f)
        except (OSError, ValueError):
            raise RuntimeError(f"no mint {which} under {hid} ({path})")
        if not m.get("sha256"):
            raise RuntimeError(f"{hid} {which} did not mint a core (rc {m.get('rc')}, dry run {m.get('dry_run')})")
        return m["artifact"]
    if not ARTIFACT_RE.match(which):
        raise RuntimeError(f"{which!r} is neither mNN nor a hunt artifact name")
    return which


def car_call(cmd, req, out, timeout=60.0):
    with garage_session(timeout) as gs:
        rep = gs.call(req)
    rep.pop("ok", None)
    out(f"hunt {cmd}: done -- {json.dumps(rep)[:300]}")
    return 0


def cmd_put(a, out):
    art = resolve(a.what, a.id)
    path = os.path.join(HUNT_STAGE, art)
    with open(path, "rb") as f:
        data = f.read()
    digest = sha256(data)
    t0 = time.time()
    with garage_session(120.0) as gs:
        for off in range(0, len(data), PUT_CHUNK):
            gs.call({"op": "put", "kind": "core", "name": art, "total": len(data), "sha256": digest,
                     "offset": off, "data": base64.b64encode(data[off:off + PUT_CHUNK]).decode()})
    out(f"hunt put: {art} on the car ({len(data) >> 20} MiB in {round(time.time() - t0, 1)} s, "
        f"sha {digest[:12]} verified there)")
    return 0


def cmd_pin(a, out):
    art = resolve(a.what, a.id)
    with garage_session(60.0) as gs:
        gs.call({"op": "pin", "game": a.game, "core": art})
    out(f"hunt pin: {a.game} -> {art} from its next launch")
    return 0


def main(argv=None, out=print):
    ap = argparse.ArgumentParser(prog="hunt.py", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("status")
    s = sub.add_parser("mint")
    s.add_argument("--base", required=True)
    s.add_argument("--patch", required=True)
    s.add_argument("--id")
    s.add_argument("--marker")
    s.add_argument("--label", default="")
    s.add_argument("--dry-run", action="store_true")
    for name in ("put", "pin"):
        s = sub.add_parser(name)
        s.add_argument("what", help="mNN or the artifact name")
        s.add_argument("--id")
        if name == "pin":
            s.add_argument("--game", required=True)
    sub.add_parser("unpin").add_argument("--game", required=True)
    sub.add_parser("rollback")
    sub.add_parser("end")
    a = ap.parse_args(argv)
    if getattr(a, "id", None) is None and a.cmd in ("mint", "put", "pin"):
        a.id = today_id()
    if a.cmd in ("mint", "put", "pin") and not ID_RE.match(a.id):
        ap.error(f"--id {a.id!r} is not a hunt id (hunt-[A-Za-z0-9._-]+)")
    if getattr(a, "game", None) is not None and not SERIAL_RE.match(a.game):
        ap.error(f"--game {a.game!r} is not a game serial (e.g. BCUS98296)")
    if a.cmd == "status":
        return cmd_status(a, out)
    if a.cmd == "mint":
        return cmd_mint(a, out)
    try:
        if a.cmd == "put":
            return cmd_put(a, out)
        if a.cmd == "pin":
            return cmd_pin(a, out)
        req = {"unpin": {"op": "unpin", "game": getattr(a, "game", None)},
               "rollback": {"op": "unpin", "all": True}, "end": {"op": "hunt_end"}}[a.cmd]
        return car_call(a.cmd, req, out)
    except Exception as e:
        out(f"hunt {a.cmd}: FAILED -- {e}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
