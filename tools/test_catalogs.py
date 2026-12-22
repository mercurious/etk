#!/usr/bin/env python3
"""ETK -- the two shipped catalogs on the rig side (operator, 2026-12-02).

  python3 tools/test_catalogs.py [--against REV]

The release ships two Turnip drivers and two RPCS3 cores, plus STOCK for each (ROCKNIX's own,
shipped with the OS). Rig-side that means two things a harness can hold:
  [CORE]    Pitstop TUNING > CORE offers [default, every staged core, stock], labelled
            `default (<version>)`, the cores by version, `stock`; a `stock` pin round-trips
            through core_map.tsv; a legacy `certified` row reads as the default and the next
            save drops it (the wrapper's half is tools/hunt/test_wrapper_hunt.py [STOCK]/[BASE])
  [DRIVER]  install.sh's etk-turnip-bind.sh, run for real against a sandbox: a `selected`
            naming a build no longer in the catalog (an install retired it) binds stock,
            stamps loaded=stock and rewrites `selected` to stock, so the DRIVER tab, `loaded`
            and the ledger agree; a present pick still binds, `stock` still unbinds
DISCRIMINATION: --against <rev> takes install.sh and bin/etk_pitstop.py from <rev>; against a
pre-2026-12-02 rev the CORE options/labels/legacy-pin checks and the DRIVER `selected` rewrite fail.
"""
import importlib.util
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), os.pardir))
AGAINST = None
if "--against" in sys.argv:
    k = sys.argv.index("--against")
    AGAINST = sys.argv[k + 1]
    del sys.argv[k:k + 2]

FIX = tempfile.mkdtemp(prefix="etk_catalogs_test_")
FAILS = []


def source(rel):
    if AGAINST:
        return subprocess.run(["git", "-C", ROOT, "show", f"{AGAINST}:{rel}"], capture_output=True, text=True,
                              check=True).stdout
    with open(os.path.join(ROOT, rel)) as f:
        return f.read()


def write(path, text, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    os.chmod(path, mode)


def check(name, got, want):
    if got == want:
        print(f"    ok   {name}")
    else:
        print(f"    FAIL {name}: got {got!r}, want {want!r}")
        FAILS.append(name)


def suite(name):
    def deco(fn):
        print(f"\n[{name}]  {fn.__doc__}")
        try:
            fn()
        except Exception as e:                       # noqa: BLE001
            print(f"    FAIL {name} raised: {e.__class__.__name__}: {e}")
            FAILS.append(f"{name}:raised")
        return fn
    return deco


# --- Pitstop, loaded against a sandbox card -------------------------------------------------
CORES = os.path.join(FIX, "emulators")
os.environ.update(ETK_ROOT=FIX, TELEMETRY_DIR=os.path.join(FIX, "tel"), SHM_DIR=os.path.join(FIX, "shm"),
                  RPCS3_CORES_DIR=CORES, RPCS3_CORE_MAP=os.path.join(CORES, "core_map.tsv"),
                  TARGET_ID="NPEA00050", ETK_NO_TARGET="0")
PIT_PY = os.path.join(FIX, "etk_pitstop.py")
write(PIT_PY, source("bin/etk_pitstop.py"))
spec = importlib.util.spec_from_file_location("pit", PIT_PY)
pit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pit)
write(pit.FIELDS_JSON, "[]\n")
pit.CORE_WRAPPER_PATH = os.path.join(FIX, "etk-rpcs3-launch.sh")
write(pit.CORE_WRAPPER_PATH, "#!/bin/bash\n", 0o755)
NEWEST = "rpcs3-etk_gtk-edition-0.12.0_rpcs3-fecb84e14_linux_aarch64.AppImage"
PREVIOUS = "rpcs3-etk_gtk-edition-0.10.1_armsx3-8290349e5_linux_aarch64.AppImage"
for core in (NEWEST, PREVIOUS):
    write(os.path.join(CORES, core), "appimage\n", 0o755)
pit.DEFAULT_CORE_SRC = os.path.join(FIX, "rpcs3-sa.custom.src")   # which core rpcs3-sa.custom is
write(pit.DEFAULT_CORE_SRC, NEWEST + "\n")


def core_row():
    rows = [r for r in pit.load_menu_matrix() if r.get("kind") == "core"]
    return rows[0] if rows else None


@suite("CORE")
def _core():
    """TUNING > CORE: default, the staged catalog by version, stock; pins round-trip."""
    if os.path.exists(pit.RPCS3_CORE_MAP):
        os.remove(pit.RPCS3_CORE_MAP)
    row = core_row()
    check("the CORE row is drawn (wrapper deployed)", row is not None, True)
    opts = row["options"] if row else []
    check("options: default first, the staged AppImages, stock", opts, ["default", PREVIOUS, NEWEST, "stock"])
    check("no pin reads as default", row and row["current_val"], "default")
    label = getattr(pit, "_core_option_label", None)
    check("labels: default (<its version>), the cores by version, stock",
          [label(o, opts) for o in opts] if label else None, ["default (0.12.0)", "0.10.1", "0.12.0", "stock"])
    check("a stock pin is written to core_map.tsv", pit._core_map_write("NPEA00050", "stock"), True)
    with open(pit.RPCS3_CORE_MAP) as f:
        check("core_map.tsv row the wrapper reads", [ln for ln in f.read().splitlines() if not ln.startswith("#")],
              ["NPEA00050\tstock"])
    row = core_row()
    check("a stock pin reloads as stock (no adopted duplicate)",
          (row["current_val"], row["options"].count("stock")) if row else None, ("stock", 1))
    check("default unpins", pit._core_map_write("NPEA00050", "default"), True)
    check("default removes the row", pit._core_map_read(), {})
    # Legacy rows (before 2026-12-02 the default was spelled `certified`).
    write(pit.RPCS3_CORE_MAP, "# legacy\nNPEA00050\tcertified\nBLUS30001\tcertified\nBCUS98174\t" + PREVIOUS + "\n")
    row = core_row()
    check("a legacy `certified` pin reads as default (no adopted `certified` option)",
          (row["current_val"], "certified" in row["options"]) if row else None, ("default", False))
    check("a save rewrites the map without legacy rows", pit._core_map_write("NPEA00050", PREVIOUS), True)
    with open(pit.RPCS3_CORE_MAP) as f:
        check("...only real pins remain", [ln for ln in f.read().splitlines() if not ln.startswith("#")],
              [f"BCUS98174\t{PREVIOUS}", f"NPEA00050\t{PREVIOUS}"])
    os.remove(pit.RPCS3_CORE_MAP)


# --- etk-turnip-bind.sh, run for real ------------------------------------------------------
FAKE_MOUNT = r'''#!/bin/sh
# fake mount/umount: the mount table is $MOUNTS (" <target> " per line), calls go to $MOUNT_LOG
case "$(basename "$0")" in
    mount)  [ "$1" = "--bind" ] || exit 1
            [ -e "$2" ] || exit 32
            echo "mount $2 $3" >> "$MOUNT_LOG"; echo "x $3 none bind 0 0" >> "$MOUNTS" ;;
    umount) echo "umount $1" >> "$MOUNT_LOG"
            grep -v " $1 " "$MOUNTS" > "$MOUNTS.n"; mv "$MOUNTS.n" "$MOUNTS" ;;
esac
'''


def bind_script():
    m = re.search(r"cat << 'BIND' > /storage/\.config/etk-turnip-bind\.sh\n(.*?)\nBIND\n", source("install.sh"), re.S)
    return m.group(1)


class Rig:
    def __init__(self):
        self.td = tempfile.mkdtemp(dir=FIX)
        self.tdir = os.path.join(self.td, "turnip")
        self.active = os.path.join(self.td, "usr", "lib", "libvulkan_freedreno.so")
        self.mounts = os.path.join(self.td, "mounts")
        self.log = os.path.join(self.td, "mount.log")
        body = (bind_script().replace("/storage/turnip", self.tdir)
                .replace("/usr/lib/libvulkan_freedreno.so", self.active)
                .replace("/proc/mounts", self.mounts))
        self.script = os.path.join(self.td, "etk-turnip-bind.sh")
        write(self.script, body, 0o755)
        bindir = os.path.join(self.td, "bin")
        for name in ("mount", "umount"):
            write(os.path.join(bindir, name), FAKE_MOUNT, 0o755)
        self.env = {"PATH": f"{bindir}:/usr/bin:/bin", "MOUNTS": self.mounts, "MOUNT_LOG": self.log}
        write(self.active, "stock icd\n")
        write(self.mounts, "")
        os.makedirs(os.path.join(self.tdir, "drivers"))

    def stage(self, *builds):
        for b in builds:
            write(os.path.join(self.tdir, "drivers", b), "so\n")

    def select(self, pick):
        write(os.path.join(self.tdir, "selected"), pick + "\n")

    def boot(self):
        subprocess.run(["sh", self.script], env=self.env, capture_output=True, text=True, timeout=20)
        return self.read("loaded"), self.read("selected"), self.bound()

    def read(self, name):
        try:
            with open(os.path.join(self.tdir, name)) as f:
                return f.read().strip()
        except OSError:
            return None

    def bound(self):
        with open(self.mounts) as f:
            return f" {self.active} " in f.read()


STABLE = "etk_turnip_rocknix_26.2.2_gtk_0.7.so"
DEV = "etk_turnip_rocknix_26.3.0-devel-20260902-c0682c5_gtk_0.7.so"
RETIRED = "etk_turnip_rocknix_26.2.1_gtk_0.7.so"


@suite("DRIVER")
def _driver():
    """etk-turnip-bind.sh: a vanished `selected` falls back to stock, explicitly."""
    r = Rig()
    r.stage(STABLE, DEV)
    r.select(STABLE)
    check("a present pick binds and stamps loaded", r.boot(), (STABLE, STABLE, True))
    r.select(RETIRED)
    check("a retired pick: stock bound, loaded=stock, selected rewritten to stock", r.boot(),
          ("stock", "stock", False))
    check("...and the next boot stays stock", r.boot(), ("stock", "stock", False))
    r.select("stock")
    check("stock unbinds", r.boot(), ("stock", "stock", False))
    r2 = Rig()
    r2.stage(STABLE)
    r2.select(DEV)
    check("a pick never staged on this rig: stock, selected rewritten", r2.boot(), ("stock", "stock", False))
    # Pitstop's DRIVER tab reads the same state: the catalog it lists, and stock for the pick.
    pit.TURNIP_DRIVERS_DIR = os.path.join(r.tdir, "drivers")
    check("Pitstop DRIVER lists the catalog + stock", pit._list_builds(), [STABLE, DEV, "stock"])


if __name__ == "__main__":
    try:
        print("\n" + ("PASS" if not FAILS else f"FAIL ({len(FAILS)}): " + ", ".join(FAILS)))
    finally:
        shutil.rmtree(FIX, ignore_errors=True)
    sys.exit(1 if FAILS else 0)
