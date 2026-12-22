#!/usr/bin/env python3
# ==========================================================
# ETK PITSTOP // TABBED TUNER + TELEMETRY ENGINE
# Version: 13.0.0 - TABS REFACTOR
# ==========================================================
# Refactor for the Simple Telemetry layer. The monolithic editor is split
# into a tab-dispatched architecture: TUNING (the existing schematic
# editor) and TELEMETRY (Task-2 ledger renderer; scaffolded here).
#
# Task-1 deliverables:
#   - Tab strip on row 1, active label inverse-video. Forward-compatible
#     via the TABS list: a future 3rd/4th tab is a one-line addition.
#   - Tab switching: L1/R1 (gamepad BTN_TL/BTN_TR) and [/] (keyboard).
#     State preserved across switches — cursor position, unsaved edits,
#     gamepad status, transient errors per dossier Test 4.
#   - TUNING behavior byte-identical to v12.3.0 (all FIX 1-5 invariants
#     preserved verbatim).
#   - TELEMETRY tab is a skeletal scaffold — Task 2 wires real ledger
#     reads into the `--` placeholders, geometry already locked.
#   - On every successful TUNING save, append one row per changed field
#     to $CONFIG_CHANGES_LEDGER for downstream TELEMETRY rendering.
#
# Robustness hardenings added in this version:
#   H1: Gamepad button codes hoisted to a single constants block. The
#       upcoming PS-pad Rocknix nightly (Xbox -> PlayStation virtual
#       gamepad via InputPlumber) is now a one-place update instead of
#       a treasure hunt.
#   H2: save_menu_matrix uses atomic tmp+mv (os.replace). Power loss or
#       kernel panic mid-write no longer leaves a half-written corrupt
#       YAML config — the original survives any partial write.
#   H3: _fatal() now waits on gamepad (A/B) OR keyboard (ENTER) with a
#       5-minute timeout, instead of stdin-blocking forever. Critical for
#       headless field recovery — a corrupted schema no longer soft-bricks
#       the rig until a power-press.
# ==========================================================
# PRESERVED FIXES (from v12.3.0):
#   FIX 1: CONFIG_PATH/FIELDS_JSON pinned to canonical ETK_ROOT.
#   FIX 2: Gamepad open failure degrades to keyboard, no hard exit.
#   FIX 3: EVENT_FORMAT 'llHHi' (signed) for d-pad val=-1 reception.
#   FIX 4: Per-field YAML parse errors fall through to bulletproof
#          defaults; JSON parse errors report line/col.
#   FIX 5: Section-aware schema matching gates Audio vs Video Renderer
#          disambiguation. Appender refuses to write a section-bound
#          key into an absent section.
# ==========================================================
import os
import select
import sys
import json
import struct
import fcntl
import curses
import time
import traceback
import subprocess
import threading
import shutil
import glob
import re
import shutil
import hashlib


# === GLOBALS ===

# Safely handle empty strings or whitespace leaking from the shell.
raw_id = os.environ.get('TARGET_ID', '').strip()
TARGET_ID = raw_id if raw_id else 'NPUA80075'

# Inherit ETK_ROOT from env.sh, falling back to the canonical single-card path.
ETK_ROOT = os.environ.get('ETK_ROOT', '/storage/games-internal/roms/etk')

CONFIG_PATH = f"/storage/games-internal/roms/bios/rpcs3/custom_configs/config_{TARGET_ID}.yml"
FIELDS_JSON = f"{ETK_ROOT}/config/pitstop_fields.json"
LOG_PATH = f"{ETK_ROOT}/log/etk_pitstop.log"

# Rocknix's PS3 launchers: each "<Game Name>.psn" file contains the title
# ID as text, so the directory is a static name<->ID map resolvable even
# when Pitstop runs idle from the tools menu (no rpcs3 process). Env-derived
# like the RPCS3_* constants below so a host-side harness can point it at a
# fixture tree (env.sh does not export it — the default IS the rig path).
PS3_ROMS_DIR = os.environ.get('PS3_ROMS_DIR', "/storage/games-internal/roms/ps3")
# RPCS3's own serial->path registry (rows committed on a title's first boot).
RPCS3_GAMES_YML = "/storage/.config/rpcs3/games.yml"
# IRISMAN-style serial tag in a filename: "(BCUS98158)" or "[BLUS-30019]".
_ISO_ID_TAG_RE = re.compile(r'[\[\(]\s*([A-Z]{4})\s*-?\s*([0-9]{5})\s*[\]\)]')


def _strip_serial_tag(stem):
    """Display name from a ROM filename stem: drop the '(BCUS98158)' /
    '[BLUS-30019]' serial tag and collapse the whitespace runs the removal
    (or the dump name itself) leaves behind."""
    return re.sub(r'\s+', ' ', _ISO_ID_TAG_RE.sub('', stem)).strip()

# Telemetry path resolution. env.sh exports these; we fall back to derived
# paths so a developer running pitstop in isolation (no shell-source) still
# gets sane defaults. Python does its own mkdir before write — the shell
# telemetry_init_dirs() helper is shell-only.
TELEMETRY_DIR = os.environ.get('TELEMETRY_DIR', f"{ETK_ROOT}/etk_telemetry")
CONFIG_CHANGES_LEDGER = os.environ.get(
    'CONFIG_CHANGES_LEDGER', f"{TELEMETRY_DIR}/config_changes.tsv"
)
SESSIONS_LEDGER = os.environ.get(
    'SESSIONS_LEDGER', f"{TELEMETRY_DIR}/sessions.tsv"
)
CAREER_DIR = os.environ.get('CAREER_DIR', f"{TELEMETRY_DIR}/career")
# The Sentry's session breadcrumb (env.sh SESSION_ANCHOR). Written at ignition
# (install.sh STEP: "printf ... > $SESSION_ANCHOR") and deleted by
# session_postmortem.sh ONLY after the ledger row is appended, so its existence
# brackets exactly the window in which a session's attribution is still
# undecided. The GAME SWITCHER reads it as its exit-edge gate — see
# _session_live().
SESSION_ANCHOR = os.environ.get(
    'SESSION_ANCHOR', f"{TELEMETRY_DIR}/session_anchor.txt")
PIT_NOTE_FILE = os.environ.get('PIT_NOTE_FILE', f"{TELEMETRY_DIR}/pit_note.txt")
CONFIG_CHANGES_HEADER = "epoch\tgame_id\tfield_label\told_value\tnew_value\n"

# The single user-facing version in the title bar ("// ETK PITSTOP vX //").
# ALIGNED TO THE RELEASE TAG at every cut (load-bearing since 0.8.0: the
# TOOLS self-update compares this against the latest GitHub release tag).
# The DRIVER tab names the actually-bound stack builds.
APP_VERSION = "0.12.0"
# The release's edition name (CHANGELOG heading, boot-identity line). Set at
# the cut beside APP_VERSION; empty between releases = the boot line drops the
# clause. Never hand-write it anywhere else (install.sh templates the unit).
APP_EDITION = "Mic Drop"

# DRIVER tab (Turnip env-var dials). These are NOT RPCS3 config keys — they
# inject through the proven profile.d path (same mechanism as 098-etk-stage3),
# so start_rpcs3.sh picks them up from /etc/profile at the NEXT game launch and
# they survive a cold boot (ROCKNIX leaves foreign profile.d entries). The
# active-tune signature is what session_postmortem.sh stamps onto each ledger
# row (tune_tag), making genuine-play sessions attributable to their dial set.
TURNIP_PROFILE_D = os.environ.get(
    'TURNIP_PROFILE_D', "/storage/.config/profile.d/097-etk-turnip-dials")
ACTIVE_TUNE_FILE = os.environ.get(
    'ACTIVE_TUNE_FILE', f"{TELEMETRY_DIR}/active_tune.txt")

# TOOLS > Pitlink (docs/PITLINK_SPEC.md): the Engineer's live link into RPCS3,
# an in-place on/off in the TOOLS menu (operator decision 2026-10-10). It rides
# the same proven profile.d vector as the DRIVER dials above: ROCKNIX's
# /etc/profile sources /storage/.config/profile.d/* at every game launch, so
# the switch reaches RPCS3 at the NEXT launch and survives a cold boot.
#   present + GTK_PITLINK=1  = on      absent / unreadable / anything else = off
# Off is the fork's own default, so "off" is simply no file. 095 sorts BEFORE
# 096-etk-rpcs3-flags (the glob is name-ordered), so a GTK_PITLINK* pair set in
# etk.conf RPCS3_ENV_FLAGS is exported later and wins over this toggle. A core
# built without the feature ignores unknown GTK_* vars, so "on" there is a
# harmless no-op -- nothing to gate on the core version here.
PITLINK_PROFILE_D = os.environ.get(
    'PITLINK_PROFILE_D', "/storage/.config/profile.d/095-etk-pitlink")
PITLINK_EXPORTS = ("export GTK_PITLINK=1",
                   "export GTK_PITLINK_TCP=gadget:47500",
                   "export GTK_PITLINK_PAD=merge")
PITLINK_PROFILE_BODY = (
    "# ETK Pitlink (Pitstop > TOOLS). Engineer link into RPCS3 -- see "
    "docs/PITLINK_SPEC.md.\n" + "".join(e + "\n" for e in PITLINK_EXPORTS))

# TOOLS > Autonomy: the operator's switch, AT THE CAR, and the only gate on an Engineer's
# crash hunt swapping test cores here. Off: the car daemon refuses put/pin and the launch
# wrapper ignores the hunt override (both read this file at each request / launch), so
# "off" stops every hunt here at once. Default off: absent = off, so no install ever lets
# a hunt act. on = the file holds "on".
AUTONOMY_FILE = os.environ.get('AUTONOMY_FILE', "/storage/.config/etk-autonomy")

# DRIVER BUILD selector (Stage IV — catalog of bindable Turnip .so builds).
# Distinct from the env-var dials above: the dials tune whatever driver is
# loaded (next-launch); the BUILD selector picks WHICH .so binds over the stock
# /usr/lib driver (reboot-gated, since a bind-mount can't swap a live driver).
#   drivers/   = the catalog (install.sh stages every host drivers/*.so here)
#   selected   = operator's pick (a catalog filename, or the synthetic "stock")
#   loaded     = ground truth stamped by etk-turnip-bind.sh at boot — what is
#                ACTUALLY bound right now (so the header never claims a build is
#                live when it's only pending a reboot). See install.sh Step 6.5.
TURNIP_DIR = os.environ.get('TURNIP_DIR', "/storage/turnip")
TURNIP_DRIVERS_DIR = os.path.join(TURNIP_DIR, "drivers")
TURNIP_SELECTED_FILE = os.path.join(TURNIP_DIR, "selected")
TURNIP_LOADED_FILE = os.path.join(TURNIP_DIR, "loaded")
STOCK_BUILD = "stock"  # synthetic catalog id: unbind, run ROCKNIX's own Turnip

# TUNING > CORE (per-title RPCS3 core swap — multigame lane 2026-08-04).
# The DRIVER-tab catalog model, but per-title and launch-cadence: install.sh
# stages the release's core catalog (CORE_CATALOG) and host emulators/*.AppImage
# to the card; the launch wrapper (bound over /usr/bin/rpcs3-sa by
# etk-rpcs3-bind.sh) resolves serial -> core via core_map.tsv at every launch and
# execs it. No map entry = the default (CORE_CATALOG[0], staged as
# rpcs3-sa.custom); `stock` = ROCKNIX's own rpcs3-sa (shipped with the OS,
# reached through the bind script's handle on the squashfs original). Pins are
# the operator's; nothing ships pinned. The
# CORE section only surfaces when the wrapper is deployed (ETK_CORE_SWAP=1
# rigs), so a kill-switched or host-dev run renders the classic flat list.
RPCS3_CORES_DIR = os.environ.get('RPCS3_CORES_DIR', f"{ETK_ROOT}/emulators")
RPCS3_CORE_MAP = os.environ.get('RPCS3_CORE_MAP',
                                f"{RPCS3_CORES_DIR}/core_map.tsv")
CORE_WRAPPER_PATH = "/storage/.config/etk-rpcs3-launch.sh"
DEFAULT_CORE = "default"  # synthetic catalog id: no pin, exec rpcs3-sa.custom
STOCK_CORE = "stock"      # synthetic catalog id: ROCKNIX's own rpcs3-sa
DEFAULT_CORE_SRC = "/storage/rpcs3/rpcs3-sa.custom.src"

# TUNING > PATCH (community patch toggles — multigame lane §3). NOT a new
# patch system: these are RPCS3's own files — the community patch.yml
# (install.sh STEP 6.554 keeps it fresh from the official endpoint) and the
# engine's patch_config.yml enablement file (the same one the desktop GUI
# writes). bin/etk_patchlib.py does the dependency-free parsing (no PyYAML on
# the rig); a broken/missing lib or patch file just means no PATCH section —
# never a dead Pitstop. Toggles apply at next game launch.
PATCHES_YML = "/storage/.config/rpcs3/patches/patch.yml"
PATCH_CONFIG_YML = "/storage/.config/rpcs3/patch_config.yml"
PATCH_PINS_FILE = os.environ.get('PATCH_PINS_FILE',
                                 f"{TELEMETRY_DIR}/patch_pins.tsv")
try:
    import etk_patchlib as _patchlib
except Exception as _e:  # pragma: no cover — import must never kill Pitstop
    _patchlib = None

# POWER tab (CPU/GPU governors + clock pinning). Schema-driven (power_profiles.json:
# OPP-bounded pulldowns + named presets). The tab resolves a preset/knob set into a
# flat path<TAB>value profile that etk-power.service re-applies at boot (govs/freqs
# reset on reboot); APPLY also writes the knobs live. NO OC — the OPP table caps the
# pulldowns at rated max. Stamps pwr= into the ledger (session_postmortem).
POWER_PROFILES_JSON = os.environ.get('POWER_PROFILES_JSON', f"{ETK_ROOT}/config/power_profiles.json")
POWER_DIR = os.environ.get('ETK_POWER_DIR', "/storage/etk-power")
POWER_PROFILE_FILE = os.path.join(POWER_DIR, "profile")  # path<TAB>value + '# pwr=' header
# ROCKNIX's own settings functions: runemu.sh applies `cpugovernor` for the platform at EVERY game
# launch, so the POWER governor reaches a game only through ROCKNIX's ps3.cpugovernor (GT5 hunt
# 2026-10-11). set_setting is bash-only.
ROCKNIX_FUNCS = os.environ.get('ETK_ROCKNIX_FUNCS', "/etc/profile.d/001-functions")

# Sessions shorter than this are aborts, not real attempts. Sourced from
# env.sh; the TELEMETRY tab dims sub-threshold rows so a force-quit or a
# misclassified 2s "crash" doesn't read as signal.
try:
    TELEMETRY_MIN_SESSION_S = int(os.environ.get('TELEMETRY_MIN_SESSION_S', 60))
except ValueError:
    TELEMETRY_MIN_SESSION_S = 60


# === ETK_NO_TARGET (dossier §3) ===
# The launcher sets ETK_NO_TARGET=1 when it could not resolve a PS3 title
# (a fresh rig with no installed game). In that mode TUNING and TELEMETRY
# render an inert panel — no config or ledger is ever touched — and TOOLS
# is the live, default tab so the user can install their first game.
ETK_NO_TARGET = os.environ.get('ETK_NO_TARGET', '0').strip() == '1'


# === TOOLS TAB: INSTALLER PATHS ===
# Routed through env.sh; the fallbacks mirror the existing ETK_ROOT pattern
# so an isolated dev run still has sane values.
RPCS3_BIN = os.environ.get('RPCS3_BIN', '/usr/bin/rpcs3-sa')
RPCS3_GAME_DIR = os.environ.get(
    'RPCS3_GAME_DIR',
    '/storage/games-internal/roms/bios/rpcs3/dev_hdd0/game')
RPCS3_EXDATA_DIR = os.environ.get(
    'RPCS3_EXDATA_DIR',
    '/storage/games-internal/roms/bios/rpcs3/dev_hdd0/home/00000001/exdata')
RPCS3_CUSTOM_CONFIGS = os.environ.get(
    'RPCS3_CUSTOM_CONFIGS',
    '/storage/games-internal/roms/bios/rpcs3/custom_configs')
RPCS3_HDD1_CACHE = os.environ.get(
    'RPCS3_HDD1_CACHE',
    '/storage/games-internal/roms/bios/rpcs3/dev_hdd1/caches')
RPCS3_RUNTIME_CACHE = os.environ.get(
    'RPCS3_RUNTIME_CACHE', '/storage/.cache/rpcs3/cache')
RPCS3_LOG = os.environ.get('RPCS3_LOG', '/storage/.cache/rpcs3/RPCS3.log')
# dev_flash holds the installed PS3 firmware. RPCS3's config dir is
# /storage/.config/rpcs3/ and its dev_flash is symlinked to the games tree, so
# use the CONFIG-DIR path — it's what RPCS3 actually resolves at runtime.
# version.txt is RPCS3's own firmware-version marker.
RPCS3_DEV_FLASH = os.environ.get(
    'RPCS3_DEV_FLASH', '/storage/.config/rpcs3/dev_flash')
RPCS3_FW_VERSION_FILE = os.environ.get(
    'RPCS3_FW_VERSION_FILE', f"{RPCS3_DEV_FLASH}/vsh/etc/version.txt")
# RPCS3's config-dir game path (dev_hdd0/game under /storage/.config/rpcs3/,
# symlinked to the games tree) — where RPCS3 ACTUALLY installs a PKG. On a
# coherent rig this resolves to the same place as RPCS3_GAME_DIR; a foreign SD
# card shadowing /storage/roms (split-brain) makes them diverge, so the PKG
# installer would extract where it isn't watching and read as a silent failure.
RPCS3_CFG_GAME_DIR = os.environ.get(
    'RPCS3_CFG_GAME_DIR', '/storage/.config/rpcs3/dev_hdd0/game')
# Same idea for the licence folder: RPCS3 writes .rap/.edat to
# get_hdd0_dir()/home/<usr>/exdata, resolved through the SAME config dir, so
# the ETK-side games-tree constant is only correct once the link exists.
RPCS3_CFG_EXDATA_DIR = os.environ.get(
    'RPCS3_CFG_EXDATA_DIR',
    '/storage/.config/rpcs3/dev_hdd0/home/00000001/exdata')
# RPCS3's pad config. NOT one of the four folders start_rpcs3.sh symlinks, so
# it stays in the config dir. Read+written by the TRIGGER CALIBRATION screen
# and by the pad-binding repair (see _ensure_pad_binding) — both edit single
# lines in place, never rewrite the file, so they cannot clobber each other.
RPCS3_PAD_CONFIG = os.environ.get(
    'RPCS3_PAD_CONFIG',
    '/storage/.config/rpcs3/input_configs/global/Default.yml')
PKG_STAGING_DIR = os.environ.get(
    'PKG_STAGING_DIR', f"{os.environ.get('ETK_ROOT', '/storage/games-internal/roms/etk')}/pkg_install_drop")
# Firmware drop folder — the user places the official Sony PS3UPDAT.PUP here.
# Unlike PKG staging, the .pup is KEPT after a successful install (firmware is a
# reusable, system-wide asset installed once, not a per-game staging file).
FIRMWARE_DROP_DIR = os.environ.get(
    'FIRMWARE_DROP_DIR', f"{os.environ.get('ETK_ROOT', '/storage/games-internal/roms/etk')}/firmware_drop")
ETK_TEMPLATE_CONFIG = os.environ.get(
    'ETK_TEMPLATE_CONFIG', f"{os.environ.get('ETK_ROOT', '/storage/games-internal/roms/etk')}/config/etk_template.yml")
# Golden-default config seeding (0.7.1, default-ON; env.sh exports the
# etk.conf kill-switch ETK_GOLDEN_SEED=0). When ON, any playable title
# with no custom_configs/config_<ID>.yml is seeded from the golden
# template at Pitstop startup. (The 0.7.1 disc-only Strict Rendering Mode
# overlay was removed for 0.7.x — refuted as a false fix; both packaging
# models now seed the plain template.)
GOLDEN_SEED_ENABLED = os.environ.get('ETK_GOLDEN_SEED', '1').strip() != '0'
# The notebook seed (0.9.0, default-ON; etk.conf kill-switch ETK_NOTEBOOK_SEED=0).
# config/config_<ID>.yml is the kit's COMMITTED per-title reference tune —
# bundled on the card, pushed by install.sh — and until 0.9.0 it rode along
# unused: every fresh rig seeded every title from the generic template. Now a
# title that has a shipped tune seeds from it; a title without one still gets
# the template (the golden-seed doctrine, §A.3, governs the TEMPLATE's content
# — a title's own settled tune applied to that title is the doctrine's "dial",
# delivered). Existing configs are never touched either way.
ETK_NOTEBOOK_DIR = os.environ.get(
    'ETK_NOTEBOOK_DIR', f"{os.environ.get('ETK_ROOT', '/storage/games-internal/roms/etk')}/config")
NOTEBOOK_SEED_ENABLED = os.environ.get('ETK_NOTEBOOK_SEED', '1').strip() != '0'


def _seed_source(tid):
    """(path, kind) to seed custom_configs/config_<tid>.yml from: the shipped
    per-title tune when the notebook has one and the seed is enabled, else
    the golden template. kind is 'notebook' or 'template' for ledger/log
    provenance. Pure lookup; never raises."""
    try:
        if NOTEBOOK_SEED_ENABLED and tid:
            nb = os.path.join(ETK_NOTEBOOK_DIR, f"config_{tid}.yml")
            if os.path.isfile(nb) and os.path.getsize(nb) > 0:
                return nb, "notebook"
    except Exception:
        pass
    return ETK_TEMPLATE_CONFIG, "template"
# ISO onboarding (0.7.2, default-ON; env.sh exports the etk.conf
# kill-switch ETK_ISO_ONBOARD=0). ES's ps3 system scans ONLY
# ".ps3 .psn .m3u" (es_systems.cfg, verified on-rig 2026-07-19), so a
# dropped .iso never appears until an .m3u launcher exists for it; and
# ROCKNIX's get_setting escapes ()& but NOT [] when it builds its awk
# regex from the ROM filename (001-functions, same rig read), so an
# IRISMAN-style "[BLUS-30019]" name silently disables every per-game
# setting including the MangoHud overlay. The startup sweep fixes both
# and seeds the golden config from the filename serial.
ISO_ONBOARD_ENABLED = os.environ.get('ETK_ISO_ONBOARD', '1').strip() != '0'
# Controller binding repair (0.8.1, default-ON; env.sh exports the etk.conf
# kill-switch ETK_PAD_BIND=0). ROCKNIX's stock RPCS3 pad config names a
# virtual device InputPlumber no longer presents, which leaves RPCS3 on
# NullPadHandler — a dead controller with no on-screen clue.
PAD_BIND_ENABLED = os.environ.get('ETK_PAD_BIND', '1').strip() != '0'
ROCKNIX_SYSTEM_CFG = os.environ.get(
    'ROCKNIX_SYSTEM_CFG', '/storage/.config/system/configs/system.cfg')
SHM_DIR = os.environ.get('SHM_DIR', '/dev/shm/etk_shm')
ETK_INSTALL_LOCK = os.environ.get('ETK_INSTALL_LOCK', f"{SHM_DIR}/etk_install_lock")
# Background installs (0.8.4, default-ON; env.sh exports the etk.conf
# kill-switch ETK_BG_INSTALL=0). An install used to hold the whole app
# hostage — one main-loop iteration, no input, no leaving. EmulationStation
# runs a scrape or a content install in the background behind a progress card
# while the frontend stays live, and the kit now does the same: Pitstop does
# the fast pre-flight, queues the job, and hands it to bin/etk_install_worker.py
# out of process, so the operator can keep using the Pitstop, browse ES, or
# close the terminal entirely. Set 0 to fall back to the old modal path.
BG_INSTALL_ENABLED = os.environ.get('ETK_BG_INSTALL', '1').strip() != '0'
INSTALL_QUEUE_DIR = os.path.join(SHM_DIR, 'install_queue')
INSTALL_WORKER_PID = os.path.join(SHM_DIR, 'install_worker.pid')
INSTALL_STAT_FILE = os.path.join(SHM_DIR, 'etk_install_stat')
# Screenshot-chord gating mode, shared with bin/input_d.py (which reads it
# live on each chord). Cycled from the TOOLS tab. See env.sh for semantics.
# The chord itself moved from bare L1 to L1+L2 in 0.8.5 — bare shoulders are
# controls real games bind, and new-title support kept tripping over it.
SCREENSHOT_MODE_FILE = os.environ.get(
    'SCREENSHOT_MODE_FILE', f"{TELEMETRY_DIR}/screenshot_mode.txt")
SCREENSHOT_MODES = ("always", "in-game", "disabled")
SCREENSHOT_MODE_DEFAULT = "in-game"
# Bog-sampler chord (R1+DPAD-Down) on/off, same live-read contract. Two
# states, not three: the sampler either owns the chord or hands it back.
BOG_CHORD_FILE = os.environ.get(
    'BOG_CHORD_FILE', f"{TELEMETRY_DIR}/bog_chord.txt")
BOG_CHORD_STATES = ("enabled", "disabled")
BOG_CHORD_DEFAULT = "enabled"
# TOOLS > HUD dash: the HUD instrument preset (2026-10-27), read live by
# scripts/env.sh (so by mango_bridge.sh every tick, and by bin/hud_apply.sh).
# Absent = etk.conf's ETK_HUD_MODE in the full view, so picking one here is
# the only way the file appears, and a reinstall never undoes the pick.
HUD_DASH_FILE = os.environ.get('HUD_DASH_FILE', f"{TELEMETRY_DIR}/hud_dash.txt")
HUD_DASHES = ("ginstr", "basic", "lean", "full", "compact")
HUD_DASH_LABELS = {"ginstr": "G-INSTR", "basic": "BASIC", "lean": "LEAN",
                   "full": "FULL", "compact": "COMPACT"}
RIG_MANGO_CONF = os.environ.get('RIG_MANGO_CONF',
                                '/storage/.config/MangoHud/MangoHud.conf')
HUD_APPLY = os.environ.get('ETK_HUD_APPLY', f"{ETK_ROOT}/bin/hud_apply.sh")
# Crash-signature catalog (id -> summary/explanation/suggested_changes), shared
# with the Sentry. Backs the TELEMETRY session-detail crash card.
CRASH_SIG_FILE = os.environ.get("SIGNATURES_FILE", f"{ETK_ROOT}/config/crash_signatures.json")


# === VAULT HYGIENE (Manage Shaders & Caches) ===
# The vault half of that screen is a front-end over tools/vault_sweep.sh (the
# ONE sweep engine) — same single-injector ethos as PADDOCK over
# paddock_sync.sh. The cache half acts on RPCS3's own roots (RPCS3_HDD1_CACHE /
# RPCS3_RUNTIME_CACHE, declared with the other installer paths below) and never
# touches VAULT_BASE.
VAULT_SWEEP = os.environ.get('VAULT_SWEEP', f"{ETK_ROOT}/tools/vault_sweep.sh")
# Chipset key for the vault path. env.sh exports CHIPSET; off-rig fall back to
# the hostname (which IS the SoC on these rigs), then the SM8250 reference.
_CHIPSET = os.environ.get('CHIPSET') or os.environ.get('ETK_CHIPSET') or ''
if not _CHIPSET:
    try:
        _CHIPSET = os.uname().nodename or 'SM8250'
    except Exception:
        _CHIPSET = 'SM8250'
VAULT_BASE = os.environ.get('VAULT_BASE', f"{ETK_ROOT}/vault/{_CHIPSET}")
# Persistent last-played anchor (env.sh RECENT_ID_FILE) — resolves the 'Current'
# scope when Pitstop runs idle from the Tools menu (no rpcs3 process).
RECENT_ID_FILE = os.environ.get(
    'RECENT_ID_FILE', f"{ETK_ROOT}/vault/last_played_id.txt")


# === PADDOCK TAB: PRIVATE PADDOCK (0.3.0) ===
# PADDOCK is the on-device sync client for the USER'S OWN private GitHub
# repo (dossiers/Release030PrivatePaddockDossier.md): push/pull your own
# vaults, tunes, and saves. ETK shares nothing — there is no public index
# (the 0.5.0 subscribe-client direction was retired with the distribution
# withdrawal). The tab only exists when install.sh's PADDOCK LINK step has
# written the credential file (PADDOCK_TOKEN in etk.conf → paddock.json).
PADDOCK_CRED = os.environ.get(
    'PADDOCK_CRED', "/storage/roms/etk/config/paddock.json")
PADDOCK_SYNC = os.environ.get(
    'PADDOCK_SYNC', f"{ETK_ROOT}/bin/paddock_sync.sh")
PROTUNE_INSTALLER = os.environ.get(
    'PROTUNE_INSTALLER', f"{ETK_ROOT}/pro-tuning/install-protune.sh")
# The homologation primitive: sha256 of the first 64 KB of the Turnip driver,
# the exact gate install.sh and install-protune.sh use. Match => the shared
# shader vault is guaranteed loadable on this rig.
FREEDRENO_SO = os.environ.get('FREEDRENO_SO', '/usr/lib/libvulkan_freedreno.so')
# Chipset key for index matching. On these rigs the hostname IS the SoC
# (e.g. "SM8250"); ETK_CHIPSET overrides for dev/testing.
PADDOCK_CHIPSET = os.environ.get('ETK_CHIPSET', '').strip()
# known_repo hatch: LOCAL, gitignored game-source pointers (pkg+rap URLs the
# operator supplies for a game they own). NEVER published — keeping these out
# of the curated index is the defensibility line (dossier §8).
PADDOCK_REPOS_JSON = os.environ.get(
    'PADDOCK_REPOS_JSON', f"{ETK_ROOT}/config/paddock_repos.json")


# === COLOR PAIRS ===
# Pitstop curses UI is exempt from the manifest's no-ANSI rule
# (that rule applies to commander.sh's pit-wall pane, where ANSI codes
# would corrupt copy-paste). Here we use them for at-a-glance status
# triage in the TELEMETRY tab.
PAIR_TITLE = 1     # cyan on black — existing
PAIR_CLEAN = 2     # green on black — successful sessions
PAIR_CRASH = 3     # red on black   — PANIC / hard failures
PAIR_RECOV = 4     # yellow on black — recoverable crashes
PAIR_CONFIG = 5    # cyan dim — config-change events in the ledger


# === GAMEPAD CODES (H1) ===
# All gamepad-related codes live in this single block so the next pad
# target swap is a one-place edit. Mirror any changes here into
# bin/input_d.py.
#
# Stable across Xbox and DS5 virtual pad models:
EV_KEY = 1                  # button event type
EV_ABS = 3                  # axis event type
ABS_HAT0X = 16              # d-pad left/right
ABS_HAT0Y = 17              # d-pad up/down
ABS_Z = 2                   # L2 analog trigger, 0-255 on the DS5 target
ABS_RZ = 5                  # R2 analog trigger, 0-255 on the DS5 target
BTN_TL = 310                # L1 / LB shoulder
BTN_TR = 311                # R1 / RB shoulder
# GAME SWITCHER chord (hold SELECT + right stick). Both codes are the
# linux/input-event-codes.h standard AND what the rig's own tooling already
# binds: bin/input_d.py uses 314 as the in-game DPAD clutch modifier
# ("314 = BTN_SELECT (clutch modifier for DPAD)") and bin/gamepad_probe.py's
# reference table lists "314 BTN_SELECT" — the two agree, so this is not a
# guess. TWO collateral effects, because we never EVIOCGRAB and SELECT is a
# control other software already owns:
#   1. SELECT is the in-game CAMERA TOGGLE (input_d.py's warning), so holding
#      it while a race is live also flips the driver's view.
#   2. It arms input_d's own DPAD clutch: SELECT+DPAD-Up is the forced
#      screenshot. Pitstop swallows the D-pad under the overlay; input_d does
#      NOT see that swallow, so a stray D-pad Up mid-chord still fires a shot.
# Both are one more reason the switcher refuses while a session is in flight.
BTN_SELECT = 314            # Select / Share / Create — switcher modifier
# Right stick vertical. The RANGE IS PROBED, not assumed: _read_absinfo()
# asks the kernel via EVIOCGABS at pad open, because assuming was not safe.
# The DS5 virtual target reports 8-bit unsigned axes (0-255, centre 128 — the
# same convention as the trigger axes above), but ROCKNIX has already flipped
# the InputPlumber virtual target once (Xbox -> DS5, nightly-20260520), and a
# signed 16-bit target rests at 0, which under a 0-255 reading is a FULL-UP
# deflection: resting jitter alone would then walk the selector to row 0 and
# commit a game the operator never chose. UP is the LOW end of the axis under
# either convention (evdev Y axes grow downward).
ABS_RY = 4                  # right analog stick, vertical
#
# Face buttons — flipped at the InputPlumber DS5 target switch (Rocknix
# nightly-20260520, "inputplumber: use target ds5"). Pre-20260520 the
# Xbox virtual target on this rig was non-standard (confirm=305, back=304);
# the DS5 target uses the standard PlayStation mapping below. PROBE FIRST
# on first boot with bin/gamepad_probe.py and confirm before trusting:
# InputPlumber virtual targets don't always follow physical convention.
BTN_CONFIRM = 304           # BTN_SOUTH = Cross (X)  = confirm  (DS5 standard)
BTN_BACK = 305              # BTN_EAST  = Circle (O) = back     (DS5 standard)

# --- Axis calibration (EVIOCGABS) ---
# The one place the kit asks the pad about itself instead of assuming. Codes
# above are stable across target swaps; RANGES are not, and the GAME SWITCHER
# reads an analog axis where a wrong range is not a dead control but a WRONG
# ACTION (see the ABS_RY note). struct input_absinfo: value, minimum, maximum,
# fuzz, flat, resolution.
_ABSINFO_FMT = 'iiiiii'
_ABSINFO_SIZE = struct.calcsize(_ABSINFO_FMT)


def _eviocgabs(axis):
    """EVIOCGABS(axis) request number, built the way linux/input.h does:
    _IOR('E', 0x40 + axis, struct input_absinfo). Computed, not hardcoded, so
    probing a different axis is a call-site change and not a magic number."""
    return (2 << 30) | (_ABSINFO_SIZE << 16) | (ord('E') << 8) | (0x40 + axis)


def _read_absinfo(fd, axis=ABS_RY):
    """(minimum, maximum) as the KERNEL reports them for this axis, or None.

    None means the pad would not tell us; the caller then falls back to the
    documented 0-255 and keeps its out-of-range guard armed. Never raises —
    an ioctl a virtual pad refuses must cost the switcher its calibration,
    never the app."""
    if fd is None:
        return None
    req = _eviocgabs(axis)
    # Unsigned first, then its signed twin: the request number has bit 31 set
    # (_IOC_READ), which older CPython rejects as an int overflow.
    for r in (req, req - (1 << 32)):
        try:
            buf = fcntl.ioctl(fd, r, b'\0' * _ABSINFO_SIZE)
        except Exception:
            continue
        try:
            _val, lo, hi, _fuzz, _flat, _res = struct.unpack(_ABSINFO_FMT, buf)
        except Exception:
            break
        if hi > lo:
            _log(f"switcher: ABS_RY absinfo min={lo} max={hi}")
            return (lo, hi)
        break                      # a degenerate range is not a calibration
    _log("switcher: ABS_RY absinfo unavailable - falling back to 0-255")
    return None


def _read_abs_value(fd, axis):
    """The axis's CURRENT value as the kernel holds it (input_absinfo.value),
    or None. evdev delivers changes only, so a trigger that has not moved
    since the fd was opened never produces an event — this is how the
    TRIGGER CAL screen learns the rest floor before the operator touches
    anything (car12, 2026-10-08: the model's live value stayed 0 while L2
    rested at 20/255, and three saves baked the drag back in)."""
    if fd is None:
        return None
    req = _eviocgabs(axis)
    for r in (req, req - (1 << 32)):
        try:
            buf = fcntl.ioctl(fd, r, b'\0' * _ABSINFO_SIZE)
        except Exception:
            continue
        try:
            val, lo, hi, _fuzz, _flat, _res = struct.unpack(_ABSINFO_FMT, buf)
        except Exception:
            break
        if hi > lo:
            return val
        break
    return None


# === TAB DISPATCH ===
# Tab IDs are stable identifiers; the TABS list sets the left-to-right
# DISPLAY + cycle order. L1/R1 and [/] step through TABS, clamped at ends.
CURRENT_TAB_TUNING = 0
CURRENT_TAB_TELEMETRY = 1
CURRENT_TAB_TOOLS = 2
CURRENT_TAB_PADDOCK = 3
CURRENT_TAB_DRIVER = 4
CURRENT_TAB_POWER = 5

# Tab registry — order here is the on-screen order AND the [/] · L1/R1 cycle
# order (clamped, no wrap). PADDOCK is LAST on purpose: it is the only tab that
# fires a network event (its sync-status fetch on first entry) and it is
# optional (gated below on the private-paddock credential). Parking it at the
# end keeps the three default OFFLINE tabs (TELEMETRY/TUNING/TOOLS) all
# reachable by cycling without ever landing on PADDOCK and triggering a fetch.
# Adding a future tab is one line here plus a new CURRENT_TAB_* constant and a
# matching draw_/handle_ pair. Geometry math handles itself.
TABS = [
    ("TELEMETRY", CURRENT_TAB_TELEMETRY),
    ("TUNING", CURRENT_TAB_TUNING),
    ("TOOLS", CURRENT_TAB_TOOLS),
    ("DRIVER", CURRENT_TAB_DRIVER),
    ("POWER", CURRENT_TAB_POWER),
    ("PADDOCK", CURRENT_TAB_PADDOCK),
]

# Private Paddock gating (0.3.0, operator requirement): the PADDOCK tab
# only appears when the rig is wired to the user's own private repo —
# install.sh's PADDOCK LINK step writes the credential. Unconfigured rigs
# see three tabs and never know; discovery lives in the README, not the UI.
if not os.path.exists(PADDOCK_CRED):
    TABS = [t for t in TABS if t[1] != CURRENT_TAB_PADDOCK]


# === EVDEV WIRE FORMAT ===
# FIX 3: SIGNED int ('i') so D-PAD axis val=-1 arrives as -1 (not
# 4294967295). Matches input_d.py.
EVENT_FORMAT = 'llHHi'
EVENT_SIZE = struct.calcsize(EVENT_FORMAT)


# === LOGGING ===

def _log(msg):
    """Append a timestamped line to LOG_PATH. Must never raise — a
    logging failure (read-only fs, missing parent, full disk) must not
    cascade into the tuner's own error handling."""
    try:
        os.makedirs(os.path.dirname(LOG_PATH), exist_ok=True)
        with open(LOG_PATH, 'a') as f:
            f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {msg}\n")
    except Exception:
        pass


def _fatal(msg, exc=None):
    """Final-error path. Print, log, and block on dismissal. The handheld
    is headless by default, so a fatal that requires ENTER on a missing
    keyboard would soft-brick the device until a power-press.
    _wait_for_dismiss accepts gamepad A/B too. Caller is responsible for
    ensuring curses has been torn down (curses.wrapper does this on
    exception)."""
    _log(msg)
    if exc is not None:
        _log(traceback.format_exc())
    sys.stderr.write("\n")
    sys.stderr.write("=" * 60 + "\n")
    sys.stderr.write(" ETK PITSTOP // FATAL\n")
    sys.stderr.write("=" * 60 + "\n")
    sys.stderr.write(f" {msg}\n")
    if exc is not None:
        sys.stderr.write("\n")
        traceback.print_exc()
    sys.stderr.write("\n")
    sys.stderr.write(f" Log: {LOG_PATH}\n")
    sys.stderr.write("\n Press B or A (gamepad) or ENTER to close.\n")
    sys.stderr.write(" Auto-close in 5 min.\n")
    sys.stderr.flush()
    _wait_for_dismiss(timeout=300)
    sys.exit(1)


def _wait_for_dismiss(timeout=300):
    """Block until gamepad A/B, keyboard ENTER, or timeout. Without this,
    a fatal screen on a headless rig forces a power-press to recover.
    Polls both sources nonblocking with a 100ms wake cadence."""
    try:
        fd = os.open(find_gamepad(), os.O_RDONLY | os.O_NONBLOCK)
    except Exception:
        fd = None

    deadline = time.time() + timeout
    while time.time() < deadline:
        if fd is not None:
            try:
                data = os.read(fd, EVENT_SIZE)
                if data and len(data) == EVENT_SIZE:
                    _, _, etype, code, val = struct.unpack(EVENT_FORMAT, data)
                    if etype == EV_KEY and val == 1 and code in (BTN_CONFIRM, BTN_BACK):
                        break
            except BlockingIOError:
                pass
            except OSError:
                fd = None
        try:
            r, _, _ = select.select([sys.stdin], [], [], 0.1)
            if r:
                sys.stdin.readline()
                break
        except Exception:
            time.sleep(0.1)

    if fd is not None:
        try:
            os.close(fd)
        except Exception:
            pass


# === YAML HELPERS (section-aware, FIX 5) ===

def _section_of(line):
    """Detect a top-level YAML section header ('Audio:', 'Video:', ...).
    Returns the section name, or None if not a section header.
    Sub-mappings (4+ space indent like 'Performance Overlay:' nested
    under Video) are NOT treated as sections — they stay inside their
    parent's scope, which is what section-pinned schema rows want."""
    s = line.rstrip()
    if not s or s[0] in (' ', '\t', '#'):
        return None
    if not s.endswith(":"):
        return None
    return s[:-1]


def _line_matches_item(line, current_section, item):
    """True iff the YAML line matches the schema item's key AND, if the
    item declares a parent section, the cursor is currently inside it.
    The section gate is the whole point of FIX 5."""
    if not line.rstrip("\n").startswith(item["yaml_key"] + ":"):
        return False
    sect = item.get("section")
    if sect and sect != current_section:
        return False
    return True


def _find_section_range(lines, section):
    """Return (body_start_idx, body_end_idx) for the named top-level
    section. None if absent. The appender uses this so a section-bound
    key lands INSIDE its named block instead of at EOF (which
    historically dumped it into whichever block ended the file)."""
    start = None
    for i, line in enumerate(lines):
        sec = _section_of(line)
        if sec == section and start is None:
            start = i + 1
            continue
        if start is not None and sec is not None:
            return (start, i)
    if start is not None:
        return (start, len(lines))
    return None


# === ID / NAME RESOLUTION ===

def resolve_game_name(target_id, roms_dir=None, games_yml=None):
    """Map a title ID to its human display name: .psn launcher stem first
    (installed PKGs), then ISO/m3u filename stems via their '(SERIAL)' tag
    (disc titles have no .psn), then RPCS3's games.yml path for untagged
    discs that have booted at least once. Falls back to the ID itself so
    the header is never blank.

    roms_dir/games_yml exist so the GAME SWITCHER's list builder can be
    driven against a fixture tree — same reason _rpcs3_pids takes `procfs`.
    Both resolve at CALL time (never as default-arg values), so the existing
    monkeypatch-the-module-global idiom in tools/test_installers.py keeps
    working."""
    roms_dir = PS3_ROMS_DIR if roms_dir is None else roms_dir
    games_yml = RPCS3_GAMES_YML if games_yml is None else games_yml
    iso_stem = None
    try:
        for entry in sorted(os.listdir(roms_dir)):
            # Skip dotfiles — a macOS '._name.psn' AppleDouble sibling sorts
            # ahead of its real launcher (leading '.'), so on a card that's
            # been mounted on a Mac the header could resolve to
            # '._Gran Turismo 5 Prologue'. _list_psn_games and
            # list_installed_games already skip them for the same reason.
            if entry.startswith('.'):
                continue
            if entry.endswith(".psn"):
                with open(os.path.join(roms_dir, entry), 'r') as f:
                    if f.read().strip() == target_id:
                        return entry[:-4]
            elif entry.lower().endswith((".iso", ".m3u")) and iso_stem is None:
                m = _ISO_ID_TAG_RE.search(entry)
                if m and (m.group(1) + m.group(2)) == target_id:
                    iso_stem = _strip_serial_tag(entry[:-4])
    except Exception:
        pass
    if iso_stem:
        return iso_stem
    try:
        with open(games_yml) as f:
            for ln in f:
                if ln.startswith(target_id + ':'):
                    base = os.path.basename(ln.split(':', 1)[1].strip().strip('"'))
                    nm = _strip_serial_tag(os.path.splitext(base)[0])
                    if nm:
                        return nm
    except Exception:
        pass
    return target_id


GAME_NAME = "(no game resolved)" if ETK_NO_TARGET else resolve_game_name(TARGET_ID)


# === GAMEPAD DISCOVERY ===

# Pad-model-agnostic substrings. Rocknix has flipped the InputPlumber
# virtual target between models across nightlies (Xbox -> DS5 in 20260520);
# matching any known virtual-pad signature means a future target swap won't
# strand us on the event9 fallback. Append new substrings here if a probe
# discovers a name we don't already cover. Keep lowercase.
PAD_HINTS = ("xbox", "dualsense", "dual sense", "playstation",
             "sony", "ds5", "wireless controller", "inputplumber")
#
# DS5 (and probably any future model) presents as a *cluster* of sibling
# nodes: the buttons/sticks/d-pad device PLUS Touchpad, Motion Sensors,
# Headset Jack, Battery. They all share the parent name "... Wireless
# Controller", so PAD_HINTS matches all of them. PAD_EXCLUDE filters out
# the sub-nodes so we land on the buttons device. "keyboard" excludes the
# separate "InputPlumber Keyboard" node (a real keyboard, not a gamepad).
PAD_EXCLUDE = ("touchpad", "motion sensor", "headset", "battery", "keyboard")


def _event_num(entry):
    """Sort key: extract the integer suffix of 'eventN' so event2 sorts
    before event10 (lexical sort puts 'event10' before 'event2', which
    landed us on the DS5 Touchpad node post-20260520)."""
    try:
        return int(entry[len('event'):])
    except (ValueError, TypeError):
        return 1 << 30


def find_gamepad():
    """Locate the InputPlumber virtual controller, pad-model-agnostic.
    Returns the matched /dev/input/eventN, or /dev/input/event9 as the
    last-resort fallback. Logs the matched name so a silent wrong-node
    fallback is one grep away from diagnosis."""
    input_dir = '/sys/class/input/'
    try:
        for entry in sorted(os.listdir(input_dir), key=_event_num):
            if entry.startswith('event'):
                name_path = os.path.join(input_dir, entry, 'device/name')
                if os.path.exists(name_path):
                    with open(name_path, 'r') as f:
                        name = f.read().strip()
                    nl = name.lower()
                    if any(h in nl for h in PAD_HINTS) and \
                       not any(x in nl for x in PAD_EXCLUDE):
                        try:
                            _log(f"find_gamepad matched /dev/input/{entry} name='{name}'")
                        except Exception:
                            pass
                        return f"/dev/input/{entry}"
    except Exception:
        pass
    try:
        _log("find_gamepad: no PAD_HINTS match, falling back to /dev/input/event9")
    except Exception:
        pass
    return '/dev/input/event9'


# === SCHEMA & CONFIG IO (TUNING TAB) ===

# --- TUNING > CORE helpers (per-title RPCS3 core pin) ---

def _core_surface_live():
    """The CORE section exists only where the launch wrapper does — i.e. an
    ETK_CORE_SWAP=1 rig install. Host-dev runs and kill-switched rigs get
    the classic flat TUNING list."""
    return os.path.isfile(CORE_WRAPPER_PATH)


def _core_catalog():
    """Sorted catalog of stageable core builds on the card."""
    try:
        return sorted(f for f in os.listdir(RPCS3_CORES_DIR)
                      if f.endswith(".AppImage"))
    except OSError:
        return []


def _core_label(token):
    """Compact build label for a core token. MUST mirror env.sh's
    etk_rpcs3_core_tag compaction: it is what the ledger tune_tag records."""
    t = re.sub(r'\.AppImage$', '', token)
    t = re.sub(r'^rpcs3[-_]*', '', t)
    t = re.sub(r'^etk[-_]*', '', t)
    t = re.sub(r'^gtk-edition[-_]*', '', t)
    t = re.sub(r'_linux_aarch64$', '', t)
    return t or token


def _core_version(token):
    """A core's version: its compact label up to the base it was built on
    ('0.12.0' for ..._gtk-edition-0.12.0_rpcs3-fecb84e14_...)."""
    return _core_label(token).split("_", 1)[0]


def _core_option_label(token, options=()):
    """What TUNING > CORE shows for one option: `default (<version>)` (the
    version read from rpcs3-sa.custom.src), `stock`, or a catalog core by its
    version — the full build label when two options share a version."""
    if token == DEFAULT_CORE:
        try:
            with open(DEFAULT_CORE_SRC) as f:
                src = f.read().strip()
        except OSError:
            src = ""
        return f"{DEFAULT_CORE} ({_core_version(src)})" if src else DEFAULT_CORE
    if token == STOCK_CORE:
        return STOCK_CORE
    v = _core_version(token)
    same = [o for o in options if o not in (DEFAULT_CORE, STOCK_CORE) and _core_version(o) == v]
    return v if len(same) <= 1 else _core_label(token)


def _core_map_read():
    """core_map.tsv -> {serial: core_file}. Missing file = no pins. A row
    naming the default — or `certified`, its spelling before 2026-12-02 — is
    no pin: it reads as the default, and the next save rewrites the map
    without it."""
    m = {}
    try:
        with open(RPCS3_CORE_MAP) as f:
            for ln in f:
                if ln.startswith("#"):
                    continue
                parts = ln.rstrip("\n").split("\t")
                if len(parts) >= 2 and parts[0] and parts[1] \
                        and parts[1] not in (DEFAULT_CORE, "certified"):
                    m[parts[0]] = parts[1]
    except OSError:
        pass
    return m


def _core_map_write(serial, pick):
    """Upsert this serial's core pin (pick == default removes the row —
    an absent row IS the default, so the map stays a list of
    exceptions). Atomic tmp+mv; read-back verified. Returns bool."""
    m = _core_map_read()
    if pick == DEFAULT_CORE:
        m.pop(serial, None)
    else:
        m[serial] = pick
    os.makedirs(RPCS3_CORES_DIR, exist_ok=True)
    tmp = RPCS3_CORE_MAP + ".tmp"
    with open(tmp, "w") as f:
        f.write("# serial<TAB>core-file — written by Pitstop TUNING > CORE;"
                " read by etk-rpcs3-launch.sh at every game launch\n")
        for s in sorted(m):
            f.write(f"{s}\t{m[s]}\n")
    os.replace(tmp, RPCS3_CORE_MAP)
    return _core_map_read().get(serial, DEFAULT_CORE) == pick


def load_menu_matrix():
    """Initialize schema definition and parse real values live from the
    target YAML file. Captures each item's original rendered value into
    item['original_render'] so the CONFIG ledger diff can baseline
    against load-time state."""
    if not os.path.exists(FIELDS_JSON):
        raise RuntimeError(f"Missing schema definitions: {FIELDS_JSON}")

    try:
        with open(FIELDS_JSON, 'r') as f:
            matrix = json.load(f)
    except json.JSONDecodeError as e:
        # Surface file/line/column so the operator sees exactly which row
        # of the schema is malformed (trailing comma, stray period, etc.).
        # Default JSONDecodeError str() leaves out the path.
        raise RuntimeError(
            f"Schema JSON parse error in {FIELDS_JSON} "
            f"at line {e.lineno}, col {e.colno}: {e.msg}"
        ) from e

    if not isinstance(matrix, list):
        raise RuntimeError(f"Schema JSON must be a list of field objects, got {type(matrix).__name__}")

    # Duplicate (section, yaml_key) pairs silently dedupe on save (first
    # wins), which makes "I edited it but it didn't stick" almost
    # impossible to debug by inspection. Log so the operator can correct.
    seen_keys = set()
    for item in matrix:
        sk = (item.get("section"), item.get("yaml_key"))
        if sk in seen_keys:
            label = f"section={sk[0]!r}, yaml_key={sk[1].strip() if sk[1] else sk[1]!r}"
            _log(f"Schema warning: duplicate ({label}) — second occurrence will be ignored on save")
        seen_keys.add(sk)

    yaml_lines = []
    if os.path.exists(CONFIG_PATH):
        try:
            with open(CONFIG_PATH, 'r') as f:
                yaml_lines = f.readlines()
        except OSError as e:
            # A missing file is normal (handled above); a read failure on an
            # existing file is not — surface it instead of silently editing
            # a phantom empty config.
            raise RuntimeError(f"Cannot read config {CONFIG_PATH}: {e}")

    for item in matrix:
        item["current_val"] = None
        item["enum_idx"] = 0

        # Required-key sanity: a malformed field should not kill the tuner —
        # log it, skip its YAML scan, let the bulletproof fallback populate
        # enough state for the row to render harmlessly.
        if "yaml_key" not in item or "type" not in item or "label" not in item:
            _log(f"Schema warning: field missing required keys, skipping: {item!r}")
            item.setdefault("label", "<malformed>")
            item.setdefault("type", "bool")
            item.setdefault("yaml_key", "")
            continue

        # Walk lines from the top each time so we can track which top-level
        # section the line lives in. An item with section="Audio" only
        # matches inside an Audio: block; without that gate the bare key
        # "  Renderer" attaches to whichever Renderer line came first.
        current_section = None
        for line in yaml_lines:
            sec = _section_of(line)
            if sec is not None:
                current_section = sec
                continue
            if _line_matches_item(line, current_section, item):
                raw_val = line.split(":", 1)[1].strip().replace('"', '')
                # Per-field parse failures (non-numeric int value, missing
                # options list on enum, etc.) must NOT abort the load — a
                # verbose RPCS3 config has ~280 lines of unmanaged keys
                # around the few we care about, and any one of them turning
                # weird would otherwise lock the whole tuner.
                try:
                    if item["type"] == "int":
                        item["current_val"] = int(raw_val)
                    elif item["type"] == "bool":
                        item["current_val"] = True if raw_val.lower() == "true" else False
                    elif item["type"] == "enum":
                        item["current_val"] = raw_val
                        # Adopt a live value that's not in the curated options
                        # so it round-trips and remains selectable via the
                        # D-pad, instead of silently coercing to options[0]
                        # on the next save.
                        if raw_val not in item["options"]:
                            item["options"] = [raw_val] + item["options"]
                        item["enum_idx"] = item["options"].index(raw_val)
                    else:
                        _log(f"Schema warning: unknown type '{item['type']}' for '{item['yaml_key'].strip()}'")
                except (ValueError, KeyError, TypeError) as e:
                    _log(f"Field '{item['yaml_key'].strip()}' raw={raw_val!r} parse failed ({e.__class__.__name__}: {e}); using fallback")
                    item["current_val"] = None
                break

        # Bulletproof fallback
        if item["current_val"] is None:
            if item["type"] == "int":
                item["current_val"] = item.get("min", 0)
            elif item["type"] == "bool":
                item["current_val"] = False
            elif item["type"] == "enum":
                opts = item.get("options") or ["<unset>"]
                item["options"] = opts
                item["current_val"] = opts[0]
                item["enum_idx"] = 0

        # CONFIG ledger baseline. Captured after the live YAML value has
        # been ingested AND any options-list adoption is settled, so it is
        # a stable string representing the on-disk state at load time.
        item["original_render"] = _render_value(item)

    # --- TUNING sections (multigame lane): CORE leads, then CONFIG. ---
    # Headers are non-selectable furniture (type "header": drawn as a rule,
    # skipped by the cursor, ignored by every save/diff path — they carry an
    # empty current_val so _render_value stays total). The CORE row is an
    # enum-shaped item flagged kind="core": draw/adjust/diff all reuse the
    # enum machinery for free; only _tuning_save diverts it (core_map.tsv,
    # not the YAML injector).
    if _core_surface_live():
        cur = _core_map_read().get(TARGET_ID, DEFAULT_CORE)
        # The catalog: the default, every staged AppImage (the release's
        # pair + the operator's own), and ROCKNIX's own stock core.
        options = [DEFAULT_CORE] + _core_catalog() + [STOCK_CORE]
        if cur not in options:
            # Pinned core no longer staged: adopt it so the pin round-trips
            # on save instead of silently unpinning (the enum-adoption idiom
            # above). The wrapper already fail-softs a missing file to the
            # default core at launch.
            options.insert(1, cur)
        core_item = {
            "label": "Emulator Core", "kind": "core", "type": "enum",
            "section": None, "yaml_key": "",
            "options": options, "enum_idx": options.index(cur),
            "current_val": cur,
            "help": "Which RPCS3 core THIS title launches -- the LLVM 19-vs-22 "
                    "split made core choice per-title (RR7/Ratchet regress on 22 "
                    "while Sega/Namco titles gain). default = the release's "
                    "default core; stock = ROCKNIX's own rpcs3-sa; the others are "
                    "the release's core catalog (the previous release's core "
                    "stays for regression tests) plus host emulators/ builds, "
                    "staged by install.sh. Applies at the NEXT launch, no reboot. Each "
                    "core keeps its own PPU cache, so the first boot after a "
                    "swap recompiles -- pin, don't flap.",
        }
        core_item["original_render"] = _render_value(core_item)
        matrix = ([{"label": "CORE", "type": "header", "current_val": ""},
                   core_item,
                   {"label": "CONFIG", "type": "header", "current_val": ""}]
                  + matrix)

    # --- PATCH section: auto-detected community patches for this title. ---
    # One bool-shaped row per patch declaring this serial in the community
    # file; enabled state read from RPCS3's own patch_config.yml. Fail-soft
    # to no-section on any parse trouble (logged) — the classic list must
    # never be hostage to a community file.
    if _patchlib is not None:
        found = []
        # 0.10.0: the core (ARMSX3 base) also loads <TITLE_ID>_patch.yml from
        # the patches dir — the kit ships GT6's there (etk_patch_seed.py).
        # Both files feed the same rows; a title file is optional.
        for _pf in (PATCHES_YML,
                    os.path.join(os.path.dirname(PATCHES_YML),
                                 f"{TARGET_ID}_patch.yml")):
            try:
                found += _patchlib.parse_patch_yml(_pf, TARGET_ID)
            except Exception as e:
                _log(f"PATCH: parse of {_pf} failed: "
                     f"{e.__class__.__name__}: {e}")
        if found:
            try:
                tree, dropped = _patchlib.read_patch_config(PATCH_CONFIG_YML)
                if dropped:
                    _log(f"PATCH: {dropped} Configurable Values subtree(s) in "
                         f"{PATCH_CONFIG_YML} are not preserved by ETK saves")
            except Exception as e:
                _log(f"PATCH: read of {PATCH_CONFIG_YML} failed: "
                     f"{e.__class__.__name__}: {e}")
                tree = {}
            matrix.append({"label": "PATCH", "type": "header",
                           "current_val": ""})
            for p in found:
                bits = []
                if p.get("notes"):
                    bits.append(p["notes"])
                if p.get("patch_version"):
                    bits.append(f"Patch v{p['patch_version']}")
                if p.get("author"):
                    bits.append(f"by {p['author']}")
                bits.append("Community patch (RPCS3 framework); applies at "
                            "next launch. Enabled under every app version "
                            "the patch declares, so a version mismatch can't "
                            "silently no-op.")
                if p.get("has_config_values"):
                    bits.append("Has advanced values -- ETK enables the "
                                "patch defaults.")
                item = {
                    "label": p["description"][:38], "kind": "patch",
                    "type": "bool", "section": None, "yaml_key": "",
                    "patch": p,
                    "current_val": _patchlib.patch_is_enabled(
                        tree, p, TARGET_ID),
                    "help": "  ".join(bits),
                }
                item["original_render"] = _render_value(item)
                matrix.append(item)

    return matrix


def _render_value(item):
    if item["type"] == "enum":
        return item['options'][item['enum_idx']]
    if item["type"] == "bool":
        return 'true' if item['current_val'] else 'false'
    return str(item['current_val'])


def save_menu_matrix(matrix):
    """Section-aware line-by-line injector. Atomic write via tmp+mv (H2)
    so a power loss mid-save never leaves the config half-written and
    unreadable on next launch."""
    if not os.path.exists(CONFIG_PATH):
        os.makedirs(os.path.dirname(CONFIG_PATH), exist_ok=True)
        lines = []
    else:
        with open(CONFIG_PATH, 'r') as f:
            lines = f.readlines()

    # readlines() preserves the missing-newline state of the final line if
    # the source file doesn't end in '\n' (several golden templates don't).
    # An insert at end-of-section/file then concatenates onto that orphan
    # line, producing malformed YAML. Normalize.
    if lines and not lines[-1].endswith("\n"):
        lines[-1] = lines[-1] + "\n"

    # Track resolution by item identity, not just yaml_key, so two rows
    # sharing a key but pinned to different sections (Audio.Renderer vs
    # Video.Renderer) are each written exactly once.
    updated = set()
    current_section = None
    for i in range(len(lines)):
        sec = _section_of(lines[i])
        if sec is not None:
            current_section = sec
            continue
        for item in matrix:
            if id(item) in updated:
                continue
            if _line_matches_item(lines[i], current_section, item):
                lines[i] = f"{item['yaml_key']}: {_render_value(item)}\n"
                updated.add(id(item))
                break

    # Appender layer for keys that weren't present in the file.
    # Section-bound items insert into their named block; if the block is
    # absent we REFUSE to append (logging instead). Spilling an Audio key
    # into a sibling section is the exact corruption FIX 5 prevents.
    for item in matrix:
        if id(item) in updated:
            continue
        val_str = _render_value(item)
        sect = item.get("section")
        if sect:
            rng = _find_section_range(lines, sect)
            if rng is None:
                _log(
                    f"Cannot append '{item['yaml_key'].strip()}': section "
                    f"'{sect}' not present in {CONFIG_PATH} — skipping to "
                    f"avoid cross-section corruption"
                )
                continue
            lines.insert(rng[1], f"{item['yaml_key']}: {val_str}\n")
        else:
            lines.append(f"{item['yaml_key']}: {val_str}\n")
        updated.add(id(item))

    # H2: atomic write. os.replace is atomic on POSIX — either the new
    # file is fully in place, or the original is untouched.
    tmp_path = CONFIG_PATH + ".tmp"
    with open(tmp_path, 'w') as f:
        f.writelines(lines)
    os.replace(tmp_path, CONFIG_PATH)


def commit_and_verify(matrix):
    """Save, then re-read CONFIG_PATH from disk and confirm every managed
    key actually holds the intended value. A silent save failure (read-
    only path, wrong target, lost write) must never look like a success."""
    try:
        save_menu_matrix(matrix)
    except OSError as e:
        return False, f"WRITE FAIL: {e.__class__.__name__} {e}"

    try:
        with open(CONFIG_PATH, 'r') as f:
            disk = f.readlines()
    except OSError as e:
        return False, f"READBACK FAIL: {e.__class__.__name__} {e}"

    # Section-aware readback keyed by item identity, mirroring save's match
    # semantics so a value verified for Audio.Renderer cannot accidentally
    # confirm against the Video.Renderer line further down the file.
    seen = {}
    current_section = None
    for line in disk:
        sec = _section_of(line)
        if sec is not None:
            current_section = sec
            continue
        for item in matrix:
            if id(item) in seen:
                continue
            if _line_matches_item(line, current_section, item):
                seen[id(item)] = line.split(":", 1)[1].strip().replace('"', '')
                break

    bad = []
    for item in matrix:
        k = item["yaml_key"]
        if id(item) not in seen:
            bad.append(k.strip() + "(absent)")
            continue
        got = seen[id(item)]
        if item["type"] == "enum":
            want = item["options"][item["enum_idx"]]
            ok = got == want
        elif item["type"] == "bool":
            want = "true" if item["current_val"] else "false"
            ok = got.lower() == want
        else:
            want = str(item["current_val"])
            ok = got == want
        if not ok:
            bad.append(f"{k.strip()}={got}!={want}")

    if bad:
        return False, "VERIFY MISMATCH: " + ", ".join(bad[:3])
    return True, "SAVED OK"


# === CONFIG CHANGE LEDGER (Task 2 hook in Task 1) ===

def _diff_matrix(matrix):
    """Return list of (label, old_render, new_render) for fields whose
    current rendered value differs from their load-time baseline."""
    changes = []
    for item in matrix:
        cur = _render_value(item)
        base = item.get("original_render")
        if base is not None and cur != base:
            changes.append((item.get("label", "<unlabeled>"), base, cur))
    return changes


def _append_config_change_rows(changes):
    """Append one TSV row per change to $CONFIG_CHANGES_LEDGER. Creates
    the ledger with a header row on first write (tmp+mv for atomic
    header). Logs and returns False on any failure — a side-effect
    ledger write must never fail the user's TUNING save."""
    if not changes:
        return True
    try:
        os.makedirs(TELEMETRY_DIR, exist_ok=True)
        if not os.path.exists(CONFIG_CHANGES_LEDGER):
            tmp = CONFIG_CHANGES_LEDGER + ".tmp"
            with open(tmp, 'w') as f:
                f.write(CONFIG_CHANGES_HEADER)
            os.replace(tmp, CONFIG_CHANGES_LEDGER)
        epoch = int(time.time())
        with open(CONFIG_CHANGES_LEDGER, 'a') as f:
            for label, old, new in changes:
                f.write(f"{epoch}\t{TARGET_ID}\t{label}\t{old}\t{new}\n")
        return True
    except Exception as e:
        _log(f"CONFIG ledger write failed: {e.__class__.__name__}: {e}")
        return False


def _refresh_baseline(matrix):
    """After a successful save, snap every item's baseline to its current
    rendered value so subsequent diffs only see new edits."""
    for item in matrix:
        item["original_render"] = _render_value(item)


# === CHROME (rendered around every tab) ===

def _draw_title_bar(stdscr, w):
    # Single visible version: the ETK release. The bound driver/emulator
    # builds live on the DRIVER tab (driver_string()); the stack version
    # was dropped from the header for 0.7.1 (consolidate, simplify).
    title = f" // ETK PITSTOP v{APP_VERSION}{(' ' + APP_EDITION) if APP_EDITION else ''} // "
    stdscr.attron(curses.color_pair(1))
    stdscr.addstr(0, 2, title[:max(0, w - 3)], curses.A_BOLD)
    stdscr.attroff(curses.color_pair(1))


def _draw_tab_strip(stdscr, current_tab, w):
    """Forward-compatible tab strip on row 1. Adding a 3rd/4th tab is a
    one-line addition to TABS — geometry handles itself."""
    stdscr.move(1, 0)
    stdscr.clrtoeol()
    col = 2
    for label, tab_id in TABS:
        is_active = (tab_id == current_tab)
        label_attr = (curses.A_REVERSE | curses.A_BOLD) if is_active else (curses.A_BOLD | curses.A_DIM)
        connector = "==="
        bracket_l = "[ "
        bracket_r = " ]"
        if col + len(connector) + len(bracket_l) + len(label) + len(bracket_r) >= w - 2:
            break
        stdscr.addstr(1, col, connector, curses.A_DIM)
        col += len(connector)
        stdscr.addstr(1, col, bracket_l, curses.color_pair(1) | curses.A_BOLD)
        col += len(bracket_l)
        stdscr.addstr(1, col, label, label_attr)
        col += len(label)
        stdscr.addstr(1, col, bracket_r, curses.color_pair(1) | curses.A_BOLD)
        col += len(bracket_r)
    # Fill the rest of the row so the strip reads as a continuous rule.
    if col < w - 2:
        stdscr.addstr(1, col, "=" * (w - col - 2), curses.A_DIM)


_DRIVER_LABEL_CACHE = None


def _build_label(build_id):
    """Short, human-friendly name for a catalog build id (a .so filename).
    'libvulkan_freedreno-rocknix-26.1.3-lsd.so' -> 'rocknix-26.1.3-lsd';
    'etk_turnip_rocknix_26.1.3_gtk_0.1.so'      -> 'rocknix_26.1.3_gtk_0.1';
    'stock'/'' -> 'stock'. Filename IS the catalog id (operator drops the .so
    into drivers/ and we name it by what they called it). The ETK livery
    convention is [house]_[driver]_[os]_[base-version]_[game-target]_[fork-version]."""
    if not build_id or build_id == STOCK_BUILD:
        return STOCK_BUILD
    name = re.sub(r"\.so$", "", build_id)
    name = re.sub(r"^(?:libvulkan_freedreno|etk_turnip)[-_]?", "", name)
    return name or build_id


def _read_build_pointer(path):
    """Read a one-line build pointer file (selected/loaded). Returns the
    stripped id, or None if absent/empty/unreadable."""
    try:
        with open(path) as f:
            v = f.read().strip()
        return v or None
    except OSError:
        return None


def _list_builds():
    """The selectable catalog: every drivers/*.so id plus the synthetic
    'stock'. Sorted, with stock last so the dial reads builds-then-stock."""
    builds = []
    try:
        for n in sorted(os.listdir(TURNIP_DRIVERS_DIR)):
            if n.endswith(".so"):
                builds.append(n)
    except OSError:
        pass
    builds.append(STOCK_BUILD)
    return builds


def driver_string():
    """Header label for the LOADED Turnip driver — what is actually bound right
    now, not what's pending a reboot. e.g. 'Turnip 26.1.3 (rocknix-26.1.3-lsd)'
    for a bound catalog build, or 'Turnip 26.1.3 (stock)' for the OS driver.
    Computed once, cached.

    Ground truth comes from /storage/turnip/loaded (stamped by etk-turnip-bind.sh
    at boot). We fall back to the live bind-mount probe for pre-catalog rigs that
    have no 'loaded' stamp yet. Version is read from the live /usr/lib .so (the
    Mesa string is baked in). Degrades to a bare 'Turnip' on any probe error
    (never blanks the header)."""
    global _DRIVER_LABEL_CACHE
    if _DRIVER_LABEL_CACHE is not None:
        return _DRIVER_LABEL_CACHE
    so = "/usr/lib/libvulkan_freedreno.so"
    ver = ""
    try:
        out = subprocess.run(
            ["sh", "-c", f"strings '{so}' 2>/dev/null | grep -oE 'Mesa [0-9]+\\.[0-9]+\\.[0-9]+' | head -1"],
            capture_output=True, text=True, timeout=5).stdout
        m = re.search(r"(\d+\.\d+\.\d+)", out)
        if m:
            ver = " " + m.group(1)
    except Exception:
        pass
    loaded = _read_build_pointer(TURNIP_LOADED_FILE)
    if loaded is None:
        # Pre-catalog fallback: a live freedreno bind == a custom build is up.
        try:
            out = subprocess.run(["sh", "-c", "mount | grep -c freedreno"],
                                 capture_output=True, text=True, timeout=4).stdout.strip()
            loaded = "custom" if (out.isdigit() and int(out) > 0) else STOCK_BUILD
        except Exception:
            loaded = None
    tail = f" ({_build_label(loaded)})" if loaded else ""
    _DRIVER_LABEL_CACHE = f"Turnip{ver}{tail}"
    return _DRIVER_LABEL_CACHE


_POWERED_BY_CACHE = None


def _powered_by():
    """Raw loaded driver .so filename for the title bar's 'powered by' field
    (e.g. 'etk_turnip_rocknix_26.1.3_gtk_0.3.so'), or 'stock Turnip' when no
    catalog build is bound. The full filename (not the pretty label) is the
    point — it names the exact byte-identical build the rig is running. Cached
    (the bound build only changes on reboot) so the title redraw is file-free."""
    global _POWERED_BY_CACHE
    if _POWERED_BY_CACHE is not None:
        return _POWERED_BY_CACHE
    loaded = _read_build_pointer(TURNIP_LOADED_FILE)
    _POWERED_BY_CACHE = "stock Turnip" if (not loaded or loaded == STOCK_BUILD) else loaded
    return _POWERED_BY_CACHE


_CHASSIS_CACHE = None


def _chassis_string():
    """One-line rig identity for the DRIVER/POWER/PADDOCK headers — the SoC,
    GPU, and ROCKNIX build the kit is running on. Composed from env (CHIPSET,
    GPU_ADAPTER_STRING via env.sh) + /etc/os-release. Cached; degrades to just
    the SoC if the optional pieces are missing (never blanks)."""
    global _CHASSIS_CACHE
    if _CHASSIS_CACHE is not None:
        return _CHASSIS_CACHE
    soc = _CHIPSET or "SM8250"
    gpu = (os.environ.get("GPU_ADAPTER_STRING", "") or "").strip()
    gpu = re.sub(r"\(TM\)\s*", "", gpu).replace("Turnip", "").strip()
    gpu = re.sub(r"\s+", " ", gpu)
    # ROCKNIX os-release keys the human-legible NIGHTLY DATE on OS_VERSION
    # (e.g. 20260622); BUILD_ID is the git SHA and VERSION can be a hash — do
    # NOT use those (etk_drift.py uses the same OS_VERSION -> VERSION_ID order).
    osr = {}
    try:
        with open("/etc/os-release") as f:
            for line in f:
                if "=" in line:
                    k, v = line.split("=", 1)
                    osr[k.strip()] = v.strip().strip('"')
    except OSError:
        pass
    osv = osr.get("OS_VERSION") or osr.get("VERSION_ID") or ""
    parts = [soc]
    if gpu:
        parts.append(gpu)
    parts.append(f"ROCKNIX {osv}" if osv else "ROCKNIX")
    _CHASSIS_CACHE = "  ·  ".join(parts)
    return _CHASSIS_CACHE


def _fmt_count(n):
    """Abbreviate a large count the way the in-game HUD does (29500 -> '29.5k',
    1.2M), to save header width. Below 1000 stays exact. Accepts int or str."""
    try:
        n = int(n)
    except (TypeError, ValueError):
        return str(n)
    if n >= 1000000:
        return f"{n / 1000000:.2f}M"
    if n >= 1000:
        return f"{n / 1000:.1f}k"
    return str(n)


def _draw_meta_line(stdscr, w, gamepad_status, lap_str):
    # DRIVER now lives in the title bar (row 0); the meta line is the game line.
    target = f"GAME: {GAME_NAME}"
    stdscr.addstr(2, 2, target[:w - 4], curses.A_DIM)
    if w > len(lap_str) + 4 and lap_str:
        stdscr.addstr(2, w - len(lap_str) - 2, lap_str, curses.color_pair(1) | curses.A_BOLD)
    stdscr.addstr(3, 2, "-" * (w - 4), curses.A_DIM)


def _draw_footer(stdscr, h, w, current_tab, status, tools_mode="menu"):
    """Footer hint, or the save status when one exists so a failed write
    is impossible to mistake for a clean save+exit."""
    stdscr.addstr(h - 3, 2, "-" * (w - 4), curses.A_DIM)
    if status:
        ok = status == "SAVED OK"
        stdscr.addstr(h - 2, 4, status[:w - 6],
                      curses.A_BOLD | (curses.A_NORMAL if ok else curses.A_REVERSE))
    else:
        if current_tab == CURRENT_TAB_TUNING:
            footer = "DPAD UP/DN: Move  LT/RT: Change  B: Save  A: Quit  L1/R1: Tabs"
        elif current_tab == CURRENT_TAB_TELEMETRY:
            footer = "DPAD: Select  A: Back/Quit  B: Detail  L1/R1: Tabs"
        elif current_tab == CURRENT_TAB_PADDOCK:
            footer = "DPAD: Game/Col  B: Toggle/APPLY  A: Quit  L1/R1: Tabs"
        elif current_tab == CURRENT_TAB_DRIVER:
            footer = "DPAD UP/DN: Move  LT/RT: Change  B: Toggle/APPLY  A: Quit  L1/R1: Tabs"
        elif current_tab == CURRENT_TAB_TOOLS and tools_mode != "menu":
            # One level in: A steps back, matching _tools_back's semantics.
            footer = "DPAD UP/DN: Move  B: Select  A: Back  L1/R1: Tabs"
        else:
            # Top-level TOOLS menu: A quits the app (what it actually does).
            footer = "DPAD UP/DN: Move  B: Select  A: Quit  L1/R1: Tabs"
        stdscr.addstr(h - 2, 4, footer[:w - 6], curses.A_BOLD)


# === INERT PANEL (ETK_NO_TARGET) ===

def _draw_inert_panel(stdscr, state, tabname):
    """Rendered for TUNING / TELEMETRY when the launcher could not resolve
    a PS3 title (ETK_NO_TARGET). Touches no config and no ledger — it just
    steers the user to the TOOLS tab to install their first game."""
    h, w = stdscr.getmaxyx()
    _draw_meta_line(stdscr, w, state.get("gamepad_status", ""), "")
    y = 6
    stdscr.addstr(y, 4, f"{tabname} unavailable - no PS3 game resolved yet.",
                  curses.A_BOLD)
    y += 2
    for line in (
        "ETK could not determine an active PS3 title, so it will",
        "not edit a default config or ledger (that would strand",
        "your tuning in the wrong file).",
        "",
        "Open the TOOLS tab (L1/R1) to install your first game,",
        "then relaunch Pitstop.",
    ):
        if y >= h - 4:
            break
        stdscr.addstr(y, 4, line[:w - 6],
                      curses.A_BOLD if line.startswith("Open") else curses.A_DIM)
        y += 1


# === TUNING TAB ===

def draw_tuning(stdscr, state):
    """Tuning matrix editor. List starts at row 4 (just under the GAME/rule meta
    line) to maximize scroll height; the pit-engineer hint band reserves 3 rows
    at the bottom only when the selected field carries help."""
    if ETK_NO_TARGET:
        _draw_inert_panel(stdscr, state, "TUNING")
        return
    matrix = state["matrix"]
    h, w = stdscr.getmaxyx()
    total = len(matrix)

    # Never rest the cursor on a section header (index 0 is one whenever the
    # CORE surface is live). Normalize here so every entry path — first draw,
    # tab return — lands on a real field without each caller knowing.
    active_idx = state["cursor_idx"] % max(1, total)
    for _ in range(total):
        if matrix[active_idx].get("type") != "header":
            break
        active_idx = (active_idx + 1) % total
    state["cursor_idx"] = active_idx

    # The position counter counts FIELDS, not rows — headers are furniture.
    fields = [i for i, it in enumerate(matrix) if it.get("type") != "header"]
    pos = (fields.index(active_idx) + 1) if active_idx in fields else 1
    setting = f"SETTING {pos:02d}/{len(fields):02d}"
    _draw_meta_line(stdscr, w, state["gamepad_status"], setting)

    start_y = 4
    # Reserve a pit-engineer hint band just above the footer separator (h-3):
    # a faint rule + up to 2 wrapped lines explaining the SELECTED field. Only
    # claimed when the active field actually carries help, so a schema without
    # help text renders the full-height list exactly as before.
    help_text = (matrix[active_idx].get("help") or "").strip() if matrix else ""
    # Only claim the 4-row band (rule + 3 wrapped text lines) when the panel is
    # tall enough to also render it (matches the h-7 > start_y guard below), so a
    # short terminal keeps its list. The 3rd text line costs 1 row of list scroll.
    help_band = 4 if (help_text and (h - 7) > start_y) else 0
    capacity = max(1, (h - 3) - start_y - help_band)

    if total <= capacity:
        offset = 0
    else:
        offset = min(max(0, active_idx - capacity // 2), total - capacity)

    for row, idx in enumerate(range(offset, min(offset + capacity, total))):
        item = matrix[idx]
        y = start_y + row

        # Section headers render as a dim rule, unselectable by construction.
        if item.get("type") == "header":
            rule = f"-- {item['label']} " + "-" * max(0, w - 14 - len(item["label"]))
            try:
                stdscr.addstr(y, 4, rule[:max(0, w - 6)], curses.A_DIM | curses.A_BOLD)
            except curses.error:
                pass
            continue

        is_selected = (idx == active_idx)
        prefix = "> " if is_selected else "  "
        attr = curses.A_REVERSE if is_selected else curses.A_NORMAL

        stdscr.addstr(y, 4, prefix, curses.color_pair(1) if is_selected else curses.A_NORMAL)
        stdscr.addstr(y, 8, f"{item['label']:<30}")

        if item.get("kind") == "core":
            # Catalog filenames are ~60 chars; show default/stock or the
            # core's version.
            val_str = f"[ {_core_option_label(item['options'][item['enum_idx']], item['options'])} ]"
        elif item["type"] == "enum":
            val_str = f"[ {item['options'][item['enum_idx']]} ]"
        elif item["type"] == "bool":
            val_str = f"[ {'ON' if item['current_val'] else 'OFF'} ]"
        else:
            val_str = f"[ {item['current_val']} ]"

        # Clip to the pane so a long value can never throw addstr off the
        # right edge (curses raises on out-of-window writes).
        try:
            stdscr.addstr(y, 40, val_str[:max(0, w - 42)], attr)
        except curses.error:
            pass

    # Pit-engineer hint band: explain the SELECTED field (what it does, the
    # effect, the tradeoff) so the tuner teaches instead of just listing knobs.
    if help_text and h - 7 > start_y:
        avail = max(10, w - 22)  # text renders from col 18; keep wrap within it
        words, lines, cur = help_text.split(), [], ""
        for word in words:
            if len(cur) + len(word) + (1 if cur else 0) <= avail:
                cur = f"{cur} {word}".strip()
            else:
                lines.append(cur); cur = word
                if len(lines) == 3:
                    break
        if cur and len(lines) < 3:
            lines.append(cur)
        if len(lines) == 3 and cur != lines[2]:
            lines[2] = (lines[2][:avail - 1] + "…")
        stdscr.addstr(h - 7, 2, "-" * (w - 4), curses.A_DIM)
        stdscr.addstr(h - 6, 4, "PIT ENGINEER", curses.color_pair(1) | curses.A_BOLD)
        stdscr.addstr(h - 6, 18, lines[0][:w - 20], curses.A_DIM)
        if len(lines) > 1:
            stdscr.addstr(h - 5, 18, lines[1][:w - 20], curses.A_DIM)
        if len(lines) > 2:
            stdscr.addstr(h - 4, 18, lines[2][:w - 20], curses.A_DIM)

    # Scroll telltales — race shift-light chevrons parked on the rules.
    # Drawn last so they sit on top of the header/footer separator lines.
    if w > 16:
        if offset > 0:
            stdscr.addstr(3, w - 12, " /\\ MORE ", curses.color_pair(1) | curses.A_BOLD)
        if offset + capacity < total:
            stdscr.addstr(h - 3 - help_band, w - 12, " \\/ MORE ", curses.color_pair(1) | curses.A_BOLD)


def _adjust_item(item, direction):
    """Shared value adjustment for keyboard and gamepad. Headers fall
    through every branch (no-op) by construction."""
    if item["type"] == "int":
        delta = item["step"] * direction
        item["current_val"] = max(item["min"], min(item["max"], item["current_val"] + delta))
    elif item["type"] == "bool":
        item["current_val"] = not item["current_val"]
    elif item["type"] == "enum":
        item["enum_idx"] = (item["enum_idx"] + direction) % len(item["options"])


def _tuning_step(state, matrix, delta):
    """Move the cursor, skipping section headers (wrap-around preserved).
    Bounded scan so an all-header matrix can never loop forever."""
    idx = state["cursor_idx"]
    for _ in range(len(matrix)):
        idx = (idx + delta) % len(matrix)
        if matrix[idx].get("type") != "header":
            break
    state["cursor_idx"] = idx


def _tuning_save(state):
    """Save, verify, emit CONFIG ledger row(s) on success. Returns the
    verb for the main loop: 'save_exit' on success (matches pre-tabs
    behavior of leaving the editor once the write is proven), 'continue'
    on failure (status string set, stay in tab so the operator can react).

    Multigame lane: the matrix may carry non-YAML rows. Section headers are
    skipped outright; the CORE row diverts to core_map.tsv (its own atomic
    write + read-back verify) BEFORE the YAML commit, so a core-pin failure
    surfaces without half-saving. Both stores succeeding = one save."""
    matrix = state["matrix"]
    pending = _diff_matrix(matrix)
    core_msg = ""
    for item in matrix:
        if item.get("kind") != "core":
            continue
        pick = item["options"][item["enum_idx"]]
        if pick == item.get("original_render"):
            continue
        try:
            ok = _core_map_write(TARGET_ID, pick)
        except OSError as e:
            _log(f"core map write failed: {e.__class__.__name__}: {e}")
            ok = False
        if not ok:
            state["status"] = "CORE PIN FAILED (core_map.tsv write)"
            return "continue"
        core_msg = f"  CORE={_core_option_label(pick, item['options'])} next launch"
    # PATCH toggles: apply every changed row to the enablement tree in one
    # read-modify-write of RPCS3's patch_config.yml, then refresh the
    # per-serial pin TSV (the wrapper's tune_tag feed) from the FINAL state
    # of all patch rows. Same next-launch cadence as the config YAML.
    patch_items = [i for i in matrix if i.get("kind") == "patch"]
    patch_dirty = [i for i in patch_items
                   if _render_value(i) != i.get("original_render")]
    if patch_dirty and _patchlib is not None:
        try:
            tree, _dropped = _patchlib.read_patch_config(PATCH_CONFIG_YML)
            for it in patch_dirty:
                _patchlib.set_patch_enabled(tree, it["patch"], TARGET_ID,
                                            bool(it["current_val"]))
            ok = _patchlib.write_patch_config(PATCH_CONFIG_YML, tree)
        except Exception as e:
            _log(f"patch config write failed: {e.__class__.__name__}: {e}")
            ok = False
        if not ok:
            state["status"] = "PATCH SAVE FAILED (patch_config.yml)"
            return "continue"
        try:
            slugs = [_patchlib.patch_slug(i["patch"]["description"])
                     for i in patch_items if i["current_val"]]
            _patchlib.write_patch_pins(PATCH_PINS_FILE, TARGET_ID, slugs)
        except Exception as e:
            # The engine-side enable stands; only the ledger tag feed failed.
            _log(f"patch pins write failed: {e.__class__.__name__}: {e}")
        n_on = sum(1 for i in patch_items if i["current_val"])
        core_msg += f"  PATCHES={n_on} on, next launch"
    yaml_items = [i for i in matrix
                  if i.get("type") != "header" and not i.get("kind")]
    ok, status = commit_and_verify(yaml_items)
    state["status"] = status + core_msg
    if ok:
        # Q3(a): emit CONFIG ledger rows immediately on success. Ledger
        # write failure is logged but does NOT fail the save — a
        # side-effect file shouldn't lose the user a real save. The CORE
        # pin rides the same ledger (label "Emulator Core", raw tokens).
        if pending:
            _append_config_change_rows(pending)
        _refresh_baseline(matrix)
        return "save_exit"
    return "continue"


def handle_tuning_kb(state, ch):
    """Keyboard input dispatch for TUNING. The tab-switch keys [/] are
    intercepted upstream, so they never reach here."""
    matrix = state["matrix"]
    if ch == ord('q') or ch == ord('Q'):
        return "quit"
    if ch == curses.KEY_UP:
        _tuning_step(state, matrix, -1)
        state["status"] = ""
    elif ch == curses.KEY_DOWN:
        _tuning_step(state, matrix, 1)
        state["status"] = ""
    elif ch == curses.KEY_LEFT:
        _adjust_item(matrix[state["cursor_idx"]], -1)
        state["status"] = ""
    elif ch == curses.KEY_RIGHT:
        _adjust_item(matrix[state["cursor_idx"]], 1)
        state["status"] = ""
    elif ch == ord('\n') or ch == ord('s'):
        return _tuning_save(state)
    return "continue"


def handle_tuning_pad(state, etype, code, val):
    """Gamepad input dispatch for TUNING. BTN_TL/BTN_TR (L1/R1) are
    intercepted upstream for tab switching, so they never reach here."""
    matrix = state["matrix"]
    if etype == EV_KEY and val == 1 and code == BTN_CONFIRM:
        return _tuning_save(state)
    if etype == EV_KEY and val == 1 and code == BTN_BACK:
        return "quit"
    if etype == EV_ABS and code == ABS_HAT0Y:
        if val == -1:
            _tuning_step(state, matrix, -1)
            state["status"] = ""
        elif val == 1:
            _tuning_step(state, matrix, 1)
            state["status"] = ""
    elif etype == EV_ABS and code == ABS_HAT0X and val != 0:
        _adjust_item(matrix[state["cursor_idx"]], val)
        state["status"] = ""
    return "continue"


# === TELEMETRY LOADERS ===

def load_sessions_ledger(filter_game_id=None):
    """Read $SESSIONS_LEDGER, return list of dicts (newest first).
    Tolerates missing file (returns []) and malformed rows (skipped)."""
    if not os.path.exists(SESSIONS_LEDGER):
        return []
    rows = []
    try:
        with open(SESSIONS_LEDGER) as f:
            header_seen = False
            for line in f:
                line = line.rstrip("\n")
                if not line:
                    continue
                if not header_seen:
                    header_seen = True
                    continue
                fields = line.split("\t")
                if len(fields) < 14:
                    continue
                try:
                    row = {
                        "epoch": int(fields[0]),
                        "duration_s": int(fields[1] or 0),
                        "build": fields[2],
                        "game_id": fields[3],
                        "status": fields[4],
                        "peak_load": float(fields[5] or 0),
                        "peak_ram_mb": int(fields[6] or 0),
                        "peak_temp": int(fields[7] or 0),
                        "avg_temp": int(fields[8] or 0),
                        "crash_sig": fields[9],
                        "fence_at_crash": int(fields[10] or 0),
                        "shaders_harvested": int(fields[11] or 0),
                        "drain_pct": int(fields[12] or 0),
                        "thermal_overrides": int(fields[13] or 0),
                        # Trailing cols (added 2026-06: DRIVER tab + crash frame).
                        # len-guarded so older 14/15-col rows parse fine.
                        "tune_tag": fields[14] if len(fields) > 14 else "",
                        "crash_shot": fields[15] if len(fields) > 15 else "",
                        # G-INSTR fps (col 17-19) + tune attribution (col 20-21).
                        # len-guarded so older narrower rows parse fine.
                        "fps_med": float(fields[16]) if len(fields) > 16 and fields[16] else 0.0,
                        "fps_1low": float(fields[17]) if len(fields) > 17 and fields[17] else 0.0,
                        "ft_p99_ms": float(fields[18]) if len(fields) > 18 and fields[18] else 0.0,
                        "res_scale": int(fields[19]) if len(fields) > 19 and fields[19].strip().isdigit() else 0,
                        "gpu_mhz": int(fields[20]) if len(fields) > 20 and fields[20].strip().isdigit() else 0,
                        # ft_jitter_ms (col 23) — the road-feel chase metric: mean
                        # |Δframetime| over adjacent race frames. len-guarded so
                        # older rows (no jitter col) read 0 and render "----".
                        "ft_jitter_ms": float(fields[22]) if len(fields) > 22 and fields[22] else 0.0,
                        # Fable's Challenge KPI (cols 28-29, 2026-07-05):
                        # lock_pct = share of gameplay frames in the 15.5-18.0ms
                        # locked-60 window; perfect_pct = share of 5s windows
                        # >=95% locked with no >40ms hitch — THE winning metric.
                        # len-guarded; older rows read 0 and render "----".
                        "lock_pct": float(fields[27]) if len(fields) > 27 and fields[27] else 0.0,
                        "perfect_pct": float(fields[28]) if len(fields) > 28 and fields[28] else 0.0,
                        # Full split kept verbatim for the detail card's RAW
                        # LEDGER ROW dump — surfaces every stamped column,
                        # incl. the ones the analytics doesn't (aud/snd/rescues/
                        # gpu_fault/pwr).
                        "raw_fields": fields,
                        "_kind": "session",
                    }
                except ValueError:
                    continue
                if filter_game_id is None or row["game_id"] == filter_game_id:
                    rows.append(row)
    except Exception as e:
        _log(f"sessions ledger read failed: {e}")
    rows.sort(key=lambda r: r["epoch"], reverse=True)
    return rows


def load_config_changes(filter_game_id=None):
    """Read $CONFIG_CHANGES_LEDGER, return list of dicts (newest first)."""
    if not os.path.exists(CONFIG_CHANGES_LEDGER):
        return []
    rows = []
    try:
        with open(CONFIG_CHANGES_LEDGER) as f:
            header_seen = False
            for line in f:
                line = line.rstrip("\n")
                if not line:
                    continue
                if not header_seen:
                    header_seen = True
                    continue
                fields = line.split("\t")
                if len(fields) < 5:
                    continue
                try:
                    row = {
                        "epoch": int(fields[0]),
                        "game_id": fields[1],
                        "field_label": fields[2],
                        "old_value": fields[3],
                        "new_value": fields[4],
                        "_kind": "config",
                    }
                except ValueError:
                    continue
                if filter_game_id is None or row["game_id"] == filter_game_id:
                    rows.append(row)
    except Exception as e:
        _log(f"config changes ledger read failed: {e}")
    rows.sort(key=lambda r: r["epoch"], reverse=True)
    return rows


def load_career_stats(game_id):
    """Read $CAREER_DIR/<game_id>.txt as key=value pairs. None if absent."""
    path = f"{CAREER_DIR}/{game_id}.txt"
    if not os.path.exists(path):
        return None
    stats = {}
    try:
        with open(path) as f:
            for line in f:
                line = line.rstrip("\n")
                if "=" not in line:
                    continue
                k, v = line.split("=", 1)
                stats[k.strip()] = v.strip()
    except Exception as e:
        _log(f"career stats read failed: {e}")
        return None
    return stats


def load_pit_note():
    """Read $PIT_NOTE_FILE. Returns string content, or None when absent
    or empty so the UI can suppress the entire PIT NOTE band cleanly."""
    if not os.path.exists(PIT_NOTE_FILE):
        return None
    try:
        with open(PIT_NOTE_FILE) as f:
            content = f.read().strip()
        return content if content else None
    except Exception:
        return None


# === TELEMETRY HELPERS ===

def _time_label(epoch):
    """Compact 12-hour time like '8:49a' or '12:34p' — dossier §11."""
    t = time.localtime(epoch)
    hour = t.tm_hour
    minute = t.tm_min
    if hour == 0:
        h12, ap = 12, 'a'
    elif hour < 12:
        h12, ap = hour, 'a'
    elif hour == 12:
        h12, ap = 12, 'p'
    else:
        h12, ap = hour - 12, 'p'
    return f"{h12}:{minute:02d}{ap}"


def _day_label(epoch, now=None):
    """Day-bucket label: Today / Yesterday / 'Wed 05/18' style.
    Uses zero-padded month/day (%m/%d) for portability — the %-m/%-d
    non-padded variants are GNU-only and silently fail on other libcs."""
    if now is None:
        now = time.time()
    today = time.strftime("%Y-%m-%d", time.localtime(now))
    yesterday = time.strftime("%Y-%m-%d", time.localtime(now - 86400))
    epoch_day = time.strftime("%Y-%m-%d", time.localtime(epoch))
    if epoch_day == today:
        return "Today"
    if epoch_day == yesterday:
        return "Yesterday"
    return time.strftime("%a %m/%d", time.localtime(epoch))


def _format_duration(secs):
    """Compact session duration like '2m20s' or '1h05m'."""
    if secs <= 0:
        return "----"
    if secs < 3600:
        return f"{secs // 60}m{secs % 60:02d}s"
    return f"{secs // 3600}h{(secs % 3600) // 60:02d}m"


def _wrap_text(text, width, max_lines=2):
    """Word-wrap with hard line cap. Used for the PIT NOTE block —
    dossier §13 caps visible text at ~4 lines but our 21-row TTY can't
    afford that. Two lines is the realistic max here; longer notes get
    truncated with an ellipsis on the last visible line."""
    words = text.split()
    lines = []
    cur = ""
    for w in words:
        candidate = (cur + " " + w).strip() if cur else w
        if len(candidate) <= width:
            cur = candidate
        else:
            if cur:
                lines.append(cur)
            cur = w
            if len(lines) >= max_lines:
                break
    if cur and len(lines) < max_lines:
        lines.append(cur)
    if len(lines) == max_lines and cur and len(words) > sum(len(l.split()) for l in lines):
        # Truncated — mark with ellipsis
        last = lines[-1]
        if len(last) > width - 3:
            last = last[:width - 3].rstrip()
        lines[-1] = last + " …"
    return lines


def _status_attr(status):
    """Map a session status to its display color pair."""
    if status == "CLEAN":
        return curses.color_pair(PAIR_CLEAN) | curses.A_BOLD
    if status == "PANIC":
        return curses.color_pair(PAIR_CRASH) | curses.A_BOLD
    if status.startswith("RECOVERY:"):
        return curses.color_pair(PAIR_RECOV)
    if status.startswith("SURVIVED:"):
        # Keepalive absorbed the hang and the session ran on to a graceful
        # exit — green like CLEAN, unbolded so the absorbed fault is visible.
        return curses.color_pair(PAIR_CLEAN)
    if status == "ABORTED":
        return curses.A_DIM
    return curses.A_NORMAL


def _refresh_telemetry_caches(state):
    """Reload ledger data from disk. Called on tab-switch into TELEMETRY
    so newly-saved CONFIG rows or post-mortem sessions appear immediately."""
    state["_sessions_cache"] = load_sessions_ledger(TARGET_ID)
    state["_config_changes_cache"] = load_config_changes(TARGET_ID)
    state["_career_cache"] = load_career_stats(TARGET_ID)
    state["_pit_note_cache"] = load_pit_note()


# === TELEMETRY TAB ===

def draw_telemetry(stdscr, state):
    """Live TELEMETRY tab. Renders CAREER row anchor, scrollable session
    ledger with chronologically-interleaved CONFIG events and day-bucket
    separators, and an optional PIT NOTE band at the bottom (suppressed
    when pit_note.txt is absent — dossier §13)."""
    h, w = stdscr.getmaxyx()

    if ETK_NO_TARGET:
        _draw_inert_panel(stdscr, state, "TELEMETRY")
        return

    if state.get("_sessions_cache") is None:
        _refresh_telemetry_caches(state)
    sessions = state["_sessions_cache"]
    config_changes = state["_config_changes_cache"]
    career = state["_career_cache"]
    pit_note = state["_pit_note_cache"]

    # === DETAIL SUB-MODE === full-screen card for the selected row.
    if state.get("telemetry_mode", "table") == "detail":
        _draw_session_detail(stdscr, state, sessions, config_changes)
        # ASCII scroll indicators (the card sets _detail_content_h/view_bot/scroll).
        h, w = stdscr.getmaxyx()
        sc = state.get("telemetry_detail_scroll", 0)
        bot = state.get("_detail_view_bot", h - 4)
        try:
            if sc > 0:
                stdscr.addstr(3, w - 11, "[^ DPAD]", curses.A_DIM)
            if state.get("_detail_content_h", 0) - sc > bot:
                stdscr.addstr(bot, w - 11, "[v DPAD]", curses.A_DIM)
        except curses.error:
            pass
        return

    # === CAREER ANCHOR ===
    y = 4   # right under the meta rule (row 3); the blank row-4 break is dropped
    stdscr.addstr(y, 2, f"CAREER - {GAME_NAME} ({TARGET_ID})", curses.A_BOLD)
    y += 1
    stdscr.addstr(y, 2, "-" * (w - 4), curses.A_DIM)
    y += 1

    if career is None:
        if sessions:
            stdscr.addstr(y, 2, "First session — no career stats yet."[:w - 4], curses.A_DIM)
            y += 1
            y += 1  # keep block height stable
        else:
            stdscr.addstr(y, 2, "No sessions recorded for this game yet."[:w - 4], curses.A_DIM)
            y += 1
            stdscr.addstr(y, 2, "Launch a game to start collecting telemetry."[:w - 4], curses.A_DIM)
            y += 1
    else:
        line1 = (
            f"{career.get('total_duration_human', '0h 0m')} total"
            f"  *  {career.get('total_sessions', '0')} sessions"
            f"  *  {career.get('clean_rate_pct', '0')}% clean"
            f"  *  {career.get('crash_count', '0')} crashes"
            f" ({career.get('recov_count', '0')}r/{career.get('panic_count', '0')}p)"
        )
        stdscr.addstr(y, 2, line1[:w - 4], curses.A_BOLD)
        y += 1
        line2 = (
            f"{_fmt_count(career.get('total_shaders', '0'))} shaders banked"
            f"  *  +{career.get('avg_shaders_per_session', '0')} avg/session"
            f"  *  streak {career.get('current_streak', '0')} (best {career.get('best_streak', '0')})"
        )
        stdscr.addstr(y, 2, line2[:w - 4], curses.A_DIM)
        y += 1
        # LINE 3 — the new performance benchmarks to strive for: average run
        # length, race fps, and frame-pacing jitter. fps/jitter show only once
        # the MangoHud instrument has logged real race frames (else they're 0).
        avg_fps = str(career.get('avg_fps', '0'))
        avg_jit = str(career.get('avg_jitter', '0'))
        line3 = f"avg {career.get('avg_duration_human', '0m')}/run"
        if avg_fps not in ('', '0', '0.0'):
            line3 += f"  *  {avg_fps} fps"
        if avg_jit not in ('', '0', '0.0'):
            line3 += f"  *  {avg_jit}ms jitter"
        stdscr.addstr(y, 2, line3[:w - 4], curses.A_DIM)
        y += 1

    # (career-block bottom rule + breather removed — the session table draws its
    # own column-header + rule below, reclaiming 2 ledger rows of scroll height.)

    # === PIT NOTE RESERVATION ===
    # Reserve bottom rows for the PIT NOTE block when present so the
    # session table doesn't render over it. dossier §13: suppress
    # entirely when pit_note.txt absent — gives the table more room.
    pit_lines = []
    pit_block_h = 0
    if pit_note:
        pit_lines = _wrap_text(pit_note, w - 14, max_lines=2)
        pit_block_h = 1 + len(pit_lines)  # 1 rule + N text lines

    # === SESSION TABLE ===
    table_top = y
    # Footer = h-2 (text), rule = h-3. Pit note (if any) sits above the rule.
    table_bottom = h - 3 - pit_block_h
    table_capacity = max(1, table_bottom - table_top - 2)  # -2 for col-header + rule

    # Column header — built from the same _TEL_W_* constants the data
    # rows use, so labels always sit directly above their columns.
    header_line = _telemetry_header()
    stdscr.addstr(y, 2, header_line[:w - 4], curses.A_BOLD)
    y += 1
    stdscr.addstr(y, 2, "-" * (w - 4), curses.A_DIM)
    y += 1

    # Merge sessions + config events by epoch, newest first.
    merged = []
    for s in sessions:
        merged.append(s)
    for c in config_changes:
        merged.append(c)
    merged.sort(key=lambda r: r["epoch"], reverse=True)

    # Cursor-follows-scroll. telemetry_cursor is an absolute index into
    # merged; derive the scroll window so the cursor stays on-screen (same
    # idiom as the TOOLS uninstall list).
    n = len(merged)
    cursor = max(0, min(state.get("telemetry_cursor", 0), n - 1)) if n else 0
    state["telemetry_cursor"] = cursor
    scroll = state.get("telemetry_scroll", 0)
    if cursor < scroll:
        scroll = cursor
    elif cursor >= scroll + table_capacity:
        scroll = cursor - table_capacity + 1
    max_scroll = max(0, n - table_capacity)
    scroll = max(0, min(scroll, max_scroll))
    state["telemetry_scroll"] = scroll
    visible = merged[scroll: scroll + table_capacity]

    if not visible:
        stdscr.addstr(y, 2, "No telemetry recorded for this game yet."[:w - 4], curses.A_DIM)
        y += 1
    else:
        prev_day = None
        for vis_i, row in enumerate(visible):
            if y >= table_bottom:
                break
            day = _day_label(row["epoch"])
            if prev_day is not None and day != prev_day:
                sep = f"- {day} "
                sep_line = sep + "-" * max(0, (w - 4) - len(sep))
                stdscr.addstr(y, 2, sep_line[:w - 4], curses.A_DIM)
                y += 1
                if y >= table_bottom:
                    break
            prev_day = day

            sel = (scroll + vis_i == cursor)
            if row["_kind"] == "session":
                _draw_session_row(stdscr, y, w, row, selected=sel)
            else:
                _draw_config_row(stdscr, y, w, row, selected=sel)
            y += 1

    # === PAGE INDICATOR ===
    # Top-right corner of the meta row — shows scroll context. Pre-tabs
    # had a LAP counter here; TELEMETRY uses the equivalent slot for
    # Pg X/Y so the operator knows how much history is hidden.
    if max_scroll > 0:
        total_pages = max(1, (len(merged) + table_capacity - 1) // table_capacity)
        cur_page = (scroll // table_capacity) + 1
        page_str = f"Pg {cur_page}/{total_pages}"
    else:
        page_str = f"{len(merged)} entries"
    _draw_meta_line(stdscr, w, state["gamepad_status"], page_str)

    # === PIT NOTE BAND ===
    if pit_block_h > 0:
        pit_y = h - 3 - pit_block_h
        stdscr.addstr(pit_y, 2, "-" * (w - 4), curses.A_DIM)
        for i, line in enumerate(pit_lines):
            prefix = "PIT NOTE  " if i == 0 else "          "
            stdscr.addstr(pit_y + 1 + i, 2, (prefix + line)[:w - 4], curses.A_DIM)


# TELEMETRY session-table column widths. The header and every data row
# are built from these same constants so labels always sit directly
# above their data. Column order (dossier Feature #10): RAM promoted next
# to DUR since it's the live discriminator on Eiger; SHD demoted to the
# rightmost slot since it is all-zero on a saturated vault.
_TEL_W_TIME = 6
_TEL_W_MARK = 3
# 15 chars: fits "RECOVERY:Adreno", "RECOVERY:VkLost", "RECOVERY:Silent".
# Per user feedback 2026-05-23 the R3 origin is NOT shown in STATUS
# (it's in crash_sig) — limited column width is reserved for the
# crash-signature label, which is what drives TUNING decisions.
_TEL_W_STATUS = 15
_TEL_W_DUR = 6
_TEL_W_RAM = 5
_TEL_W_LOAD = 5
# JITTER replaced TEMP as the visible chase metric (2026-06-24): thermals are a
# solved, uninteresting axis; frame-pacing jitter is the new road-feel target.
# peak_temp/avg_temp remain STORED (ledger cols 8-9, never sheared) and surface
# in the session-detail card for thermal forensics — just not as the table headline.
_TEL_W_JITTER = 7
_TEL_W_DRAIN = 5
_TEL_W_SHD = 4
# G-INSTR + tune-attribution columns. FPS sits next to DUR (headline, safe from
# right-edge clipping); RES/CLK ride the rightmost slots (context — clip-tolerant
# on a narrow panel, where base[:w-4] truncates them cleanly).
_TEL_W_FPS = 4
_TEL_W_RES = 4
_TEL_W_CLK = 4


# --- Session-detail data-viz (ASCII; no Unicode — Pitstop renders pure ASCII,
#     no locale.setlocale, so block glyphs are unsafe) -----------------------

def _envint(key, default):
    try:
        return int(float(os.environ.get(key, default)))
    except (TypeError, ValueError):
        return default

# Gauge ceilings. Temp from the device profile's RACE_THRESHOLD where env.sh
# exported it (SM8250.sh RACE_THRESHOLD=86); fixed sane fallbacks otherwise.
_GAUGE_TEMP_MAX = _envint("RACE_THRESHOLD", 90)
_GAUGE_LOAD_MAX = 16          # ~8 cores * 2.0 loadavg
_GAUGE_RAM_MAX_MB = 8192      # 8 GB reference
_GAUGE_DRAIN_MAX = 30         # |drain%| over a session
# FPS gauges (G-INSTR). FPS bars: fuller = better (toward PS3-native 60).
# Frametime bar: fuller = WORSE (toward a 200ms severe-stutter ceiling) —
# same "full = bad" sense as the temp/drain gauges.
_GAUGE_FPS_MAX = 60
_GAUGE_FT_MAX = 200
# Jitter (mean |Δframetime| ms) — fuller = WORSE (slushy). ~30ms of frame-to-
# frame wobble is severe judder; smooth race feel sits in the low single digits.
_GAUGE_JITTER_MAX = 30
_GAUGE_W = 18

_CRASH_SIG_CACHE = None

def _load_crash_sigs():
    """id -> signature dict from crash_signatures.json (cached once). Returns
    {} on any error so the detail view always degrades gracefully."""
    global _CRASH_SIG_CACHE
    if _CRASH_SIG_CACHE is None:
        try:
            data = json.load(open(CRASH_SIG_FILE, encoding="utf-8"))
            _CRASH_SIG_CACHE = {s["id"]: s for s in data if isinstance(s, dict) and "id" in s}
        except Exception:
            _CRASH_SIG_CACHE = {}
    return _CRASH_SIG_CACHE

def _gauge_bar(value, vmax, width=_GAUGE_W):
    """ASCII proportional bar '[####......]', clamped to [0, vmax]."""
    if vmax <= 0:
        vmax = 1
    frac = max(0.0, min(1.0, float(value) / vmax))
    filled = int(round(frac * width))
    return "[" + "#" * filled + "." * (width - filled) + "]"


def _telemetry_header():
    """Build the session-table column header from the shared _TEL_W_*
    width constants so it can never drift from the data rows."""
    return (
        f"{'TIME':<{_TEL_W_TIME}}"
        f"{'':<{_TEL_W_MARK}}"
        f"{'STATUS':<{_TEL_W_STATUS}}"
        f"  {'DUR':>{_TEL_W_DUR}}"
        f"  {'FPS':>{_TEL_W_FPS}}"
        f"  {'RAM':>{_TEL_W_RAM}}"
        f"  {'LOAD':>{_TEL_W_LOAD}}"
        f"  {'JITTER':>{_TEL_W_JITTER}}"
        f"  {'DRAIN':>{_TEL_W_DRAIN}}"
        f"  {'SHD':>{_TEL_W_SHD}}"
        f"  {'RES':>{_TEL_W_RES}}"
        f"  {'CLK':>{_TEL_W_CLK}}"
    )


def _draw_session_row(stdscr, y, w, row, selected=False):
    """Render one session row. Builds the full line as a single clipped
    string from the shared _TEL_W_* constants, writes it once, then
    overlays the colored STATUS column. Single-write + overlay is
    overflow-safe — a narrow TTY truncates the base line cleanly rather
    than tripping addwstr() returned ERR.

    A sub-threshold session (duration < TELEMETRY_MIN_SESSION_S) is a
    low-confidence row — a force-quit abort, or a short 'crash' whose
    fence/thermal data the post-mortem could not trust. It renders dimmed
    with no status color. A zero-duration row (no reliable session
    anchor at all) additionally gets a '?' mark.

    Mark alphabet (priority order):
      ?  no session anchor (duration == 0)
      +  any session that harvested shaders (CLEAN or crashed)
      *  crash-free run with zero harvest (CLEAN, vault saturated)
      !  PANIC with no harvest
         blank otherwise (RECOVERY/ABORTED, no harvest)
    Reuses the '+'='shader gain' meaning from the HUD vault string
    (e.g. '345 0+'). Together '+'/'*' stack down the ledger as the
    positive markers — a glanceable indicator of progress over time."""
    status = row["status"]
    duration = row["duration_s"]
    shaders = row["shaders_harvested"]
    low_conf = duration < TELEMETRY_MIN_SESSION_S

    if duration == 0:
        mark = " ? "
    elif shaders > 0:
        mark = " + "
    elif status == "CLEAN":
        mark = " * "
    elif status == "PANIC":
        mark = " ! "
    else:
        mark = "   "

    time_str = _time_label(row["epoch"])
    dur_str = _format_duration(duration)

    jitter = row.get("ft_jitter_ms", 0.0)
    jitter_str = f"{jitter:.1f}" if jitter > 0 else "----"

    load = row["peak_load"]
    load_str = f"{load:.1f}" if load > 0 else "----"

    ram = row["peak_ram_mb"]
    if ram >= 1000:
        ram_str = f"{ram // 1000}.{(ram % 1000) // 100}G"
    elif ram > 0:
        ram_str = f"{ram}MB"
    else:
        ram_str = "----"

    drain = row["drain_pct"]
    drain_str = f"{drain}%"
    shd_str = str(row["shaders_harvested"])

    fps = row.get("fps_med", 0.0)
    fps_str = f"{fps:.0f}" if fps > 0 else "--"
    res = row.get("res_scale", 0)
    res_str = f"{res}%" if res > 0 else "--"
    clk = row.get("gpu_mhz", 0)
    clk_str = str(clk) if clk > 0 else "--"

    base = (
        f"{time_str:<{_TEL_W_TIME}}"
        f"{mark:<{_TEL_W_MARK}}"
        f"{status[:_TEL_W_STATUS]:<{_TEL_W_STATUS}}"
        f"  {dur_str:>{_TEL_W_DUR}}"
        f"  {fps_str:>{_TEL_W_FPS}}"
        f"  {ram_str:>{_TEL_W_RAM}}"
        f"  {load_str:>{_TEL_W_LOAD}}"
        f"  {jitter_str:>{_TEL_W_JITTER}}"
        f"  {drain_str:>{_TEL_W_DRAIN}}"
        f"  {shd_str:>{_TEL_W_SHD}}"
        f"  {res_str:>{_TEL_W_RES}}"
        f"  {clk_str:>{_TEL_W_CLK}}"
    )
    base = base[:w - 4]
    base_attr = curses.A_DIM if low_conf else curses.A_NORMAL
    if selected:
        base_attr |= curses.A_REVERSE
    try:
        stdscr.addstr(y, 2, base, base_attr)
    except curses.error:
        return

    # Overlay the STATUS substring with its color. Column start is
    # computed from the fixed prefix widths (TIME + MARK). A low-
    # confidence row keeps the dim attr instead of a status color.
    status_col = 2 + _TEL_W_TIME + _TEL_W_MARK
    status_text = status[:_TEL_W_STATUS]
    status_attr = curses.A_DIM if low_conf else _status_attr(status)
    if selected:
        status_attr |= curses.A_REVERSE
    if status_col + len(status_text) <= w - 1:
        try:
            stdscr.addstr(y, status_col, status_text, status_attr)
        except curses.error:
            pass


_LEDGER_SCHEMA = (
    "epoch", "dur_s", "tier", "game", "status", "peak_load", "ram_mb",
    "temp_pk", "temp_avg", "crash_sig", "fence", "shaders", "drain%",
    "therm_ovr", "tune_tag", "crash_shot", "fps_med", "fps_1low", "ft_p99",
    "res%", "gpu_mhz", "pwr", "jitter_ms", "gpu_fault", "fault_fence",
    "aud", "snd", "lock%", "perfect%", "rescues",
)


def _draw_raw_ledger(put, y, w, raw):
    """Bottom-of-card dump of every column in the ledger row, two per line, so
    the top of the card is the story (gauges + advice) and the bottom is the raw
    data. Labels track $SESSIONS_LEDGER's column order (session_postmortem.sh);
    extra trailing columns beyond the schema still print under a numeric label."""
    put(y, 2, "RAW LEDGER ROW", curses.A_BOLD); y += 1
    cw = max(22, (w - 8) // 2)
    cells = []
    for i in range(max(len(_LEDGER_SCHEMA), len(raw))):
        lbl = _LEDGER_SCHEMA[i] if i < len(_LEDGER_SCHEMA) else f"col{i}"
        val = raw[i] if i < len(raw) else "-"
        cells.append(f"{lbl}={val}")
    for j in range(0, len(cells), 2):
        left = cells[j][:cw - 1].ljust(cw)
        right = cells[j + 1][:cw - 1] if j + 1 < len(cells) else ""
        put(y, 4, (left + right).rstrip(), curses.A_DIM); y += 1
    return y


def _draw_session_detail(stdscr, state, sessions, config_changes):
    """Full-screen card for the cursor-selected row (telemetry_mode='detail').
    CLEAN/ABORTED -> ASCII gauges; RECOVERY/PANIC -> crash_signatures.json
    summary/explanation + fence + suggested fix, degrading gracefully when no
    signature matches (R3_PANIC / PANIC_REBOOT / empty). B returns to table."""
    h, w = stdscr.getmaxyx()
    merged = sorted(list(sessions) + list(config_changes),
                    key=lambda r: r["epoch"], reverse=True)
    cur = state.get("telemetry_cursor", 0)
    y = 3   # start just under the tab row (detail mode draws no meta line)
    # Scroll window: the detail card can exceed the panel height (the G-INSTR
    # FRAMERATE gauges pushed a CLEAN card past the bottom), so render through a
    # scroll offset. put() tracks the content extent into _detail_content_h and
    # clips to the visible window; handle_telemetry_pad/_kb scroll via D-pad and
    # clamp against what put() measured. Same cursor-window spirit as the
    # DRIVER-tab scroll fix (587b652), minus the cursor (a card has none).
    _D_TOP, _D_BOT = 3, h - 4
    _dscroll = state.get("telemetry_detail_scroll", 0)
    state["_detail_view_bot"] = _D_BOT
    state["_detail_content_h"] = _D_TOP

    def put(row_y, col, text, attr=curses.A_NORMAL):
        if row_y > state["_detail_content_h"]:
            state["_detail_content_h"] = row_y
        ry = row_y - _dscroll
        if ry < _D_TOP or ry > _D_BOT:
            return
        try:
            stdscr.addstr(ry, col, text[:max(0, w - col - 1)], attr)
        except curses.error:
            pass

    def rule(row_y):
        put(row_y, 2, "-" * (w - 4), curses.A_DIM)

    if not merged or cur >= len(merged):
        put(y, 2, "No session selected.  (B: back)", curses.A_DIM)
        state["_detail_row"] = None
        return
    row = merged[cur]
    # Cache for the input handler (the [up] crash-frame preview reads it).
    state["_detail_row"] = row

    def ram_str(mb):
        if mb >= 1000:
            return f"{mb / 1000:.1f}GB"
        return f"{mb}MB" if mb > 0 else "----"

    # --- CONFIG-change row: minimal card ---
    if row.get("_kind") == "config":
        put(y, 2, "CONFIG CHANGE", curses.A_BOLD); y += 1
        rule(y); y += 2
        put(y, 4, f"{_day_label(row['epoch'])}  {_time_label(row['epoch'])}", curses.A_DIM); y += 2
        put(y, 4, row["field_label"], curses.A_BOLD); y += 1
        put(y, 4, f"{row['old_value']}  ->  {row['new_value']}", curses.color_pair(PAIR_CONFIG))
        return

    # --- SESSION row ---
    status = row["status"]
    is_crash = status.startswith("RECOVERY") or status == "PANIC"
    # crash_sig may stack multiple signatures, comma-joined (e.g.
    # "R3_PANIC,GPU_FENCE_TIMEOUT"). Resolve each against the catalog, then
    # float the real CAUSE to the front: R3_PANIC ("how recovery fired") and
    # THERMAL_INFERRED ("a guess") are meta-signals, not diagnoses, so they
    # never headline a card when a concrete cause is also present.
    _META_SIGS = ("R3_PANIC", "THERMAL_INFERRED")
    _cat = _load_crash_sigs()
    _components = [c.strip() for c in row.get("crash_sig", "").split(",") if c.strip()] if is_crash else []
    _matched = [_cat[c] for c in _components if c in _cat]
    _matched.sort(key=lambda s: s.get("id") in _META_SIGS)  # stable: causes first, meta last
    sig = _matched[0] if _matched else None
    sev = f"   [{sig['severity'].upper()}]" if sig and sig.get("severity") else ""

    put(y, 2, f"{GAME_NAME} - {TARGET_ID}    {_day_label(row['epoch'])} {_time_label(row['epoch'])}",
        curses.A_BOLD); y += 1
    put(y, 2, f"{status}{sev}", _status_attr(status) | curses.A_BOLD); y += 1
    rule(y); y += 1

    dur_h = _format_duration(row["duration_s"])
    peak_t, avg_t = row["peak_temp"], row["avg_temp"]
    load, ram = row["peak_load"], row["peak_ram_mb"]

    if is_crash:
        if _matched:
            put(y, 2, sig.get("summary", ""), curses.A_BOLD); y += 1
            for ln in _wrap_text(sig.get("explanation", ""), w - 6, max_lines=4):
                put(y, 2, ln, curses.A_DIM); y += 1
            # Friendly secondary line: labels of any OTHER concrete causes,
            # plus an explicit manual-recovery note when R3 fired but isn't
            # the headline. No raw signature IDs in the player-facing card.
            others = [m.get("label") or m.get("id") for m in _matched
                      if m is not sig and m.get("id") not in _META_SIGS]
            if others:
                put(y, 2, "Also flagged: " + ", ".join(others), curses.A_DIM); y += 1
            if sig.get("id") != "R3_PANIC" and any(m.get("id") == "R3_PANIC" for m in _matched):
                put(y, 2, "Recovered manually (R3).", curses.A_DIM); y += 1
        else:
            put(y, 2, f"No crash-signature record for '{row.get('crash_sig','') or 'unknown'}'.",
                curses.A_BOLD); y += 1
            put(y, 2, "Manual recovery (R3) or kernel panic - no diagnostic detail captured.",
                curses.A_DIM); y += 1
        y += 1; rule(y); y += 1
        fence = row.get("fence_at_crash", 0)
        put(y, 4, f"Died at fence: {fence if fence else 'n/a'}     Ran: {dur_h}"
                  f"     Temp peak: {peak_t}C     RAM peak: {ram_str(ram)}"); y += 2
        # Anti-lock context (col 30): keepalive rescues absorbed before the stop
        # — the crash-net era's headline, surfacing what the old advice couldn't:
        # many wedges are now caught, not fatal.
        try:
            _nres = (int(row["raw_fields"][29])
                     if len(row.get("raw_fields", [])) > 29 and row["raw_fields"][29]
                     else 0)
        except (ValueError, IndexError):
            _nres = 0
        if _nres > 0:
            put(y, 4, f"Anti-lock absorbed {_nres} rescue"
                      f"{'s' if _nres != 1 else ''} this session before the stop.",
                curses.color_pair(PAIR_CLEAN)); y += 2
        # The DRIVER-dial condition + the captured frame — the link from the
        # ledger row to the tune / the visual. ONE compact line so it never
        # pushes the SUGGESTED FIX off a short, non-scrolling card.
        # [up] fires a mako thumbnail of the frame (handle_telemetry_pad).
        tune = row.get("tune_tag", "")
        shot = row.get("crash_shot", "")
        meta = []
        if tune and tune != "default":
            meta.append("dial " + tune)
        if shot and shot != "-":
            meta.append("frame ↑ preview")
        if meta:
            put(y, 4, "  ·  ".join(meta), curses.color_pair(PAIR_CONFIG)); y += 1
        # Union of suggested changes across every matched signature, deduped
        # by yaml_key (first wins) — a multi-cause crash gets the combined dials.
        seen, changes = set(), []
        for m in _matched:
            for ch in (m.get("suggested_changes") or []):
                k = ch.get("yaml_key", "").strip()
                if k and k not in seen:
                    seen.add(k); changes.append(ch)
        # Adreno "traction control": the DRIVER-tab dial is the primary lever for
        # the GPU hang (the TUNING knobs only ease load), so it leads the advice.
        dials, dseen = [], set()
        for m in _matched:
            d = (m.get("driver_dial") or "").strip()
            if d and d not in dseen:
                dseen.add(d); dials.append(d)
        if dials:
            put(y, 2, "TRACTION CONTROL  (DRIVER tab):",
                curses.color_pair(PAIR_CLEAN) | curses.A_BOLD); y += 1
            for d in dials:
                wl = _wrap_text(d, w - 10, max_lines=2)
                for i, ln in enumerate(wl):
                    put(y, 4, ("* " + ln) if i == 0 else ("  " + ln)); y += 1
        if changes:
            put(y, 2, "SUGGESTED FIX  (TUNING tab):",
                curses.color_pair(PAIR_CLEAN) | curses.A_BOLD); y += 1
            for ch in changes:
                put(y, 4, f"* {ch.get('yaml_key','').strip()}  ->  {ch.get('new_value','')}"); y += 1
    else:
        put(y, 4, f"Duration   {dur_h}", curses.A_BOLD); y += 1
        put(y, 4, f"Shaders +  {_fmt_count(row['shaders_harvested'])}    (vault delta this run)"); y += 2
        put(y, 4, f"{'Temp':<8}{('peak '+str(peak_t)+'C avg '+str(avg_t)+'C'):<20}"
                  f"{_gauge_bar(peak_t, _GAUGE_TEMP_MAX)}"); y += 1
        put(y, 4, f"{'Load':<8}{('peak '+format(load,'.1f')):<20}"
                  f"{_gauge_bar(load, _GAUGE_LOAD_MAX)}"); y += 1
        put(y, 4, f"{'RAM':<8}{('peak '+ram_str(ram)):<20}"
                  f"{_gauge_bar(ram, _GAUGE_RAM_MAX_MB)}"); y += 1
        drain = row["drain_pct"]
        put(y, 4, f"{'Drain':<8}{(str(drain)+'%'):<20}"
                  f"{_gauge_bar(abs(drain), _GAUGE_DRAIN_MAX)}"); y += 1
        put(y, 4, f"Thermal overrides: {row['thermal_overrides']}"); y += 1

        # G-INSTR framerate — the newly-collected per-run fps/frametime, rendered
        # as gauges: median (headline), 1%-low (the stutter floor), and P99
        # frametime (the hitch tail; fuller bar = worse). Skipped on pre-G-INSTR
        # rows (fps_med == 0) so old sessions render unchanged.
        fps_med = row.get("fps_med", 0.0)
        if fps_med > 0:
            y += 1
            put(y, 4, "FRAMERATE  (G-INSTR)",
                curses.color_pair(PAIR_CLEAN) | curses.A_BOLD); y += 1
            fps_low = row.get("fps_1low", 0.0)
            ft_p99 = row.get("ft_p99_ms", 0.0)
            put(y, 4, f"{'FPS med':<8}{(format(fps_med, '.1f')+' fps'):<20}"
                      f"{_gauge_bar(fps_med, _GAUGE_FPS_MAX)}"); y += 1
            put(y, 4, f"{'1%-low':<8}{(format(fps_low, '.1f')+' fps'):<20}"
                      f"{_gauge_bar(fps_low, _GAUGE_FPS_MAX)}"); y += 1
            hitch = (1000.0 / ft_p99) if ft_p99 > 0 else 0.0
            put(y, 4, f"{'P99 ft':<8}{(format(ft_p99, '.0f')+'ms ~'+format(hitch, '.0f')+'fps'):<20}"
                      f"{_gauge_bar(ft_p99, _GAUGE_FT_MAX)}"); y += 1
            # jitter = mean |Δframetime| (road-feel; fuller bar = slushier).
            jitter = row.get("ft_jitter_ms", 0.0)
            if jitter > 0:
                put(y, 4, f"{'jitter':<8}{(format(jitter, '.1f')+'ms |dft|'):<20}"
                          f"{_gauge_bar(jitter, _GAUGE_JITTER_MAX)}"); y += 1
        # FABLE'S CHALLENGE (cols 28-29) — deliberately OUTSIDE the fps_med
        # gate: the race-gated fps cols are 0 on a locked-60 session (GT HD
        # Eiger lesson), which is exactly when these matter most. Fuller bar
        # = closer to the lock; the KPI is perfect_pct at res 100.
        lock_pct = row.get("lock_pct", 0.0)
        if lock_pct > 0:
            y += 1
            # Per-title target (2026-07-05): GT HD = locked 60 / 16.7ms;
            # GT5P family = locked 30 / 33.3ms. The row's game_id implies
            # which window its lock/PERFECT numbers were scored against.
            put(y, 4, "FABLE'S CHALLENGE  (frame-time lock)",
                curses.color_pair(PAIR_CLEAN) | curses.A_BOLD); y += 1
            put(y, 4, f"{'locked':<8}{(format(lock_pct, '.1f')+'% frames'):<20}"
                      f"{_gauge_bar(lock_pct, 100)}"); y += 1
            perfect = row.get("perfect_pct", 0.0)
            put(y, 4, f"{'PERFECT':<8}{(format(perfect, '.1f')+'% windows'):<20}"
                      f"{_gauge_bar(perfect, 100)}"); y += 1
        # Tune context rides with EITHER instrument block (a locked-60 session
        # has fps_med 0 but its res/clk attribution matters just as much).
        if fps_med > 0 or lock_pct > 0:
            res = row.get("res_scale", 0)
            clk = row.get("gpu_mhz", 0)
            ctx = []
            if res:
                ctx.append(f"{res}% res")
            if clk:
                ctx.append(f"{clk}MHz")
            if ctx:
                put(y, 4, "Tune:    " + "  ".join(ctx), curses.A_DIM); y += 1

    # RAW LEDGER ROW — every stamped column, below the analytics (top = the
    # story, bottom = the raw data). Both the crash and clean/survived cards
    # fall through here; config rows returned earlier, so raw_fields is present.
    raw = row.get("raw_fields")
    if raw:
        y += 1
        rule(y); y += 1
        y = _draw_raw_ledger(put, y, w, raw)


def _draw_config_row(stdscr, y, w, row, selected=False):
    """Render one CONFIG row: time, marker, field label, old->new
    transition. Other columns blank. Single-write + colored overlay
    pattern matches _draw_session_row for overflow safety."""
    time_str = _time_label(row["epoch"])
    field = row["field_label"]
    transition = f"{row['old_value']} -> {row['new_value']}"
    body = f"{field}  {transition}"

    base = f"{time_str:<6} > {body}"
    base = base[:w - 4]
    base_attr = curses.A_REVERSE if selected else curses.A_NORMAL
    try:
        stdscr.addstr(y, 2, base, base_attr)
    except curses.error:
        return
    # Overlay just the body text with the CONFIG color so the row is
    # visually distinct from session rows but the time prefix reads
    # uniformly across both kinds.
    overlay_col = 2 + 6 + 3
    overlay_text = body[: max(0, (w - 4) - 9)]
    if overlay_text:
        try:
            stdscr.addstr(y, overlay_col, overlay_text,
                          curses.color_pair(PAIR_CONFIG) | (curses.A_REVERSE if selected else 0))
        except curses.error:
            pass


def handle_telemetry_kb(state, ch):
    """Keyboard input for TELEMETRY. table mode: arrows/page move the row
    cursor, Enter opens the detail card, 'r' refreshes. detail mode:
    Backspace/Enter return to the table. Tab keys [/] intercepted upstream."""
    if ch == ord('q') or ch == ord('Q'):
        return "quit"
    if state.get("telemetry_mode", "table") == "detail":
        if ch in (curses.KEY_BACKSPACE, 8, 127, ord('\n'), ord('\r')):
            state["telemetry_mode"] = "table"
        elif ch == ord('p'):
            _preview_crash_frame(state, (state.get("_detail_row") or {}).get("crash_shot", ""))
        elif ch == curses.KEY_UP:
            state["telemetry_detail_scroll"] = max(0, state.get("telemetry_detail_scroll", 0) - 1)
        elif ch == curses.KEY_DOWN:
            _dmax = max(0, state.get("_detail_content_h", 5) - state.get("_detail_view_bot", 20))
            state["telemetry_detail_scroll"] = min(_dmax, state.get("telemetry_detail_scroll", 0) + 1)
        return "continue"
    if ch == curses.KEY_UP:
        state["telemetry_cursor"] = max(0, state.get("telemetry_cursor", 0) - 1)
    elif ch == curses.KEY_DOWN:
        # Upper bound is clamped in draw_telemetry once it knows the count.
        state["telemetry_cursor"] = state.get("telemetry_cursor", 0) + 1
    elif ch == curses.KEY_PPAGE:
        state["telemetry_cursor"] = max(0, state.get("telemetry_cursor", 0) - 5)
    elif ch == curses.KEY_NPAGE:
        state["telemetry_cursor"] = state.get("telemetry_cursor", 0) + 5
    elif ch in (ord('\n'), ord('\r'), ord('s')):
        state["telemetry_mode"] = "detail"
        state["telemetry_detail_scroll"] = 0
    elif ch == ord('r') or ch == ord('R'):
        # Manual refresh: useful when a post-mortem lands while Pitstop is open.
        _refresh_telemetry_caches(state)
    return "continue"


def handle_telemetry_pad(state, etype, code, val):
    """Gamepad input for TELEMETRY. table mode: D-pad vertical moves the row
    cursor, CONFIRM opens the detail card, BACK quits. detail mode: CONFIRM or
    BACK return to the table. (Manual refresh on tab re-entry is automatic, so
    CONFIRM is repurposed from refresh -> open-detail per the dossier.)"""
    mode = state.get("telemetry_mode", "table")
    if mode == "detail":
        if etype == EV_KEY and val == 1 and code == BTN_BACK:
            state["telemetry_mode"] = "table"
        elif etype == EV_KEY and val == 1 and code == BTN_CONFIRM:
            # D-pad is now the scroll axis, so CONFIRM carries the crash-frame
            # preview (full-screen swayimg of the frame, on crash cards).
            _preview_crash_frame(state, (state.get("_detail_row") or {}).get("crash_shot", ""))
        elif etype == EV_ABS and code == ABS_HAT0Y and val == -1:
            # D-pad UP previews the crash frame when at the top of the card (the
            # natural first press — restores the documented behavior the scroll
            # remap had stolen); once scrolled into a long card, UP scrolls back.
            if state.get("telemetry_detail_scroll", 0) <= 0:
                _preview_crash_frame(state, (state.get("_detail_row") or {}).get("crash_shot", ""))
            else:
                state["telemetry_detail_scroll"] -= 1
        elif etype == EV_ABS and code == ABS_HAT0Y and val == 1:
            _dmax = max(0, state.get("_detail_content_h", 5) - state.get("_detail_view_bot", 20))
            state["telemetry_detail_scroll"] = min(_dmax, state.get("telemetry_detail_scroll", 0) + 1)
        return "continue"
    if etype == EV_KEY and val == 1 and code == BTN_BACK:
        return "quit"
    if etype == EV_KEY and val == 1 and code == BTN_CONFIRM:
        state["telemetry_mode"] = "detail"
        state["telemetry_detail_scroll"] = 0
        return "continue"
    if etype == EV_ABS and code == ABS_HAT0Y:
        if val == -1:
            state["telemetry_cursor"] = max(0, state.get("telemetry_cursor", 0) - 1)
        elif val == 1:
            state["telemetry_cursor"] = state.get("telemetry_cursor", 0) + 1
    return "continue"


# ============================================================
# === TOOLS TAB — PS3 PACKAGE INSTALLER / UNINSTALLER ===
# ============================================================
# HEADLESS since 0.8.1 — brought to parity with the firmware installer.
# The old model ("RPCS3 has no headless install") was FALSE: reading the
# fork source, rpcs3.cpp:1211 routes BOTH --installfw and --installpkg
# through the non-GUI branch when the app is a headless_application, and
# `return 0`s straight after. Every prompt downstream is mw-gated
# (main_window.cpp:941 boot confirm, :1003 pkg_install_dialog, :1073
# progress dialog, :1322 error boxes), so with mw == nullptr RPCS3 builds
# the package list itself, extracts, logs a machine-readable verdict per
# package, and exits. So: no window poll, no /dev/uinput Enter tap, no
# sway focus juggling, no screen handoff — Pitstop keeps its own spinner
# up throughout, exactly like the .pup path.
#
# The verdict comes from RPCS3's OWN log, never from watching the
# filesystem. The old dir-diff + size-stable heuristic is what produced
# the 2026-07-24 field false-failure: GT HD Concept finished extracting
# at 0:00:42 and installed correctly, but RPCS3's GUI branch does not
# self-exit, and the extraction had landed in a tree Pitstop wasn't
# watching — so the installer polled an empty directory for its full
# 600 s cap and then reported "Install did not complete". No .psn was
# written and the game stayed invisible in ES.
#
# Uninstall is a pure filesystem rm. Progress is surfaced through mako
# notifications (dbus-send).
# ============================================================

# Shaders & Caches leads the list now that stability work has made storage
# hygiene the most-reached tool (ROADMAP). Every entry is constant-indexed so
# the order is a one-line edit here with no hardcoded literals in the dispatch
# below. The label names BOTH assets on purpose: the screen's two headline
# actions clear RPCS3's caches, which is not what "Manage Shaders" promised.
_TOOLS_MENU = ["Manage Shaders & Caches", "Install a staged PS3 Package",
               "Uninstall a Game", "Trigger Calibration", "Screenshot on L1+L2",
               "Bog Sampler", "Pitlink (Engineer link)", "Autonomy (Engineer hunts)",
               "HUD dash", "Install PS3 Firmware", "Check for ETK Updates"]
_TOOLS_CACHE_IDX = 0        # Manage Shaders & Caches sub-screen entry
_TOOLS_INSTALL_IDX = 1      # staged-PKG installer
_TOOLS_UNINSTALL_IDX = 2    # game uninstaller
_TOOLS_TRIGCAL_IDX = 3      # L2/R2 trigger deadzone calibration (H7)
# In-place toggle items (label gets ": <state>" appended at draw). The two
# chord switches sit together: both exist because an ETK chord can steal a
# control the game itself binds, and the operator is the one who finds out.
# Pitlink closes the toggle group; unlike the chords it is read at the NEXT
# game launch (profile.d), not live.
_TOOLS_SCREENSHOT_IDX = 4
_TOOLS_BOG_IDX = 5          # R1+DPAD-Down bog-profiler chord on/off
_TOOLS_PITLINK_IDX = 6      # Pitlink engineer link on/off (profile.d, next launch)
_TOOLS_AUTONOMY_IDX = 7     # hunt kill switch on/off (live: daemon + wrapper read it)
_TOOLS_HUDDASH_IDX = 8     # HUD instrument preset (cycles; next game launch)
_TOOLS_FIRMWARE_IDX = 9     # headless PS3 firmware (PS3UPDAT.PUP) installer
_TOOLS_UPDATE_IDX = 10      # hostless self-update (middleware layer)


def _read_screenshot_mode():
    """Current screenshot-chord mode. Absent / unreadable / unrecognized file
    falls back to the in-game default -- matches input_d.py's reader."""
    try:
        with open(SCREENSHOT_MODE_FILE) as f:
            mode = f.read().strip().lower()
        return mode if mode in SCREENSHOT_MODES else SCREENSHOT_MODE_DEFAULT
    except Exception:
        return SCREENSHOT_MODE_DEFAULT


def _cycle_screenshot_mode():
    """Advance always -> in-game -> disabled -> always and persist atomically
    (H2 tmp+mv idiom). Returns the new mode, or the unchanged current mode if
    the write failed (so the UI status can report honestly)."""
    cur = _read_screenshot_mode()
    nxt = SCREENSHOT_MODES[(SCREENSHOT_MODES.index(cur) + 1) % len(SCREENSHOT_MODES)]
    try:
        os.makedirs(os.path.dirname(SCREENSHOT_MODE_FILE), exist_ok=True)
        tmp = SCREENSHOT_MODE_FILE + ".tmp"
        with open(tmp, "w") as f:
            f.write(nxt + "\n")
        os.replace(tmp, SCREENSHOT_MODE_FILE)
        return nxt
    except Exception:
        return cur


def _read_bog_chord_state():
    """Current bog-sampler chord state. Absent / unreadable / unrecognized
    falls back to enabled -- matches input_d.py's reader byte for byte."""
    try:
        with open(BOG_CHORD_FILE) as f:
            state = f.read().strip().lower()
        return state if state in BOG_CHORD_STATES else BOG_CHORD_DEFAULT
    except Exception:
        return BOG_CHORD_DEFAULT


def _toggle_bog_chord():
    """Flip enabled <-> disabled and persist atomically (H2 tmp+mv). Returns
    the new state, or the unchanged one if the write failed, so the status
    line never claims a change that did not land."""
    cur = _read_bog_chord_state()
    nxt = BOG_CHORD_STATES[(BOG_CHORD_STATES.index(cur) + 1) % len(BOG_CHORD_STATES)]
    try:
        os.makedirs(os.path.dirname(BOG_CHORD_FILE), exist_ok=True)
        tmp = BOG_CHORD_FILE + ".tmp"
        with open(tmp, "w") as f:
            f.write(nxt + "\n")
        os.replace(tmp, BOG_CHORD_FILE)
        return nxt
    except Exception:
        return cur


def _read_hud_dash():
    """The HUD dash in effect: the picked one, else etk.conf's ETK_HUD_MODE
    (env.sh exports it, default GINSTR). A mode the bridge can't name draws
    the BASIC body there, so it reads as basic here."""
    try:
        with open(HUD_DASH_FILE) as f:
            d = f.read().strip().lower()
        if d in HUD_DASHES:
            return d
    except Exception:
        pass
    d = os.environ.get("ETK_HUD_MODE", "GINSTR").strip().lower()
    return d if d in HUD_DASHES else "basic"


def _hud_live_stop():
    """The punchbox stop the live MangoHud.conf is at, if hud_apply.sh built it
    from an ETK dash (it carries the live_stat exec): top | bottom | off. None
    for anything else (the stock 'default' stop, a missing conf): that is left
    alone."""
    try:
        with open(RIG_MANGO_CONF) as f:
            body = f.read()
    except Exception:
        return None
    if "live_stat.txt" not in body:
        return None
    if re.search(r"^no_display=1", body, re.M):
        return "off"
    return "top" if re.search(r"^position=top", body, re.M) else "bottom"


def _cycle_hud_dash():
    """Advance the HUD dash and persist it atomically, then rebuild the live
    conf at its current stop through bin/hud_apply.sh, so the next game opens
    on the new dash from its first frame (no game runs while Pitstop is up;
    the Sentry's per-game restore and R1+L3 build from it too). Returns the
    dash in effect: the unchanged one if the write failed."""
    cur = _read_hud_dash()
    nxt = HUD_DASHES[(HUD_DASHES.index(cur) + 1) % len(HUD_DASHES)]
    try:
        os.makedirs(os.path.dirname(HUD_DASH_FILE), exist_ok=True)
        tmp = HUD_DASH_FILE + ".tmp"
        with open(tmp, "w") as f:
            f.write(nxt + "\n")
            f.flush()
            os.fsync(f.fileno())      # a car reset must not leave a 0-byte file
        os.replace(tmp, HUD_DASH_FILE)
    except Exception as e:
        _log(f"hud dash: could not write {HUD_DASH_FILE}: {e}")
        return cur
    stop = _hud_live_stop()
    if stop and os.path.exists(HUD_APPLY):
        env = dict(os.environ, ETK_HUD_VIEW="compact" if nxt == "compact" else "full",
                   RIG_MANGO_CONF=RIG_MANGO_CONF)
        try:
            subprocess.run(["bash", HUD_APPLY, stop], env=env, timeout=10,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except Exception as e:
            _log(f"hud dash: {HUD_APPLY} {stop}: {e}")
    return nxt


def _read_pitlink_state():
    """'on' iff PITLINK_PROFILE_D exists and the LAST GTK_PITLINK assignment
    in it is 1 -- what the shell actually exports when start_rpcs3.sh sources
    it. Absent / unreadable / anything else = 'off' (the fork's default)."""
    val = None
    try:
        with open(PITLINK_PROFILE_D) as f:
            for ln in f:
                ln = ln.strip()
                if ln.startswith("export "):
                    ln = ln[len("export "):].lstrip()
                if ln.startswith("GTK_PITLINK="):
                    val = (ln.split("=", 1)[1].split("#", 1)[0]
                           .strip().strip('"').strip("'"))
    except Exception:
        return "off"
    return "on" if val == "1" else "off"


def _toggle_pitlink():
    """Flip off <-> on. ON writes the profile.d file atomically (H2 tmp +
    os.replace, fsync'd first -- the cold-boot rule); OFF removes it. Returns
    the state READ BACK after the attempt, never the intended one, so the
    status line cannot claim a change that did not land."""
    path = PITLINK_PROFILE_D
    d = os.path.dirname(path) or "."
    if _read_pitlink_state() == "off":
        # Dot-prefixed tmp, NOT path + ".tmp": ROCKNIX's /etc/profile sources
        # profile.d/* and that glob skips dotfiles. A tmp stranded by a failed
        # replace must never be sourced as a second Pitlink switch.
        tmp = os.path.join(d, "." + os.path.basename(path) + ".tmp")
        try:
            os.makedirs(d, exist_ok=True)
            with open(tmp, "w") as f:
                f.write(PITLINK_PROFILE_BODY)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, path)
        except Exception as e:
            _log(f"pitlink: could not write {path}: {e}")
            try:
                os.remove(tmp)
            except OSError:
                pass
    else:
        try:
            os.remove(path)
        except FileNotFoundError:
            pass
        except Exception as e:
            _log(f"pitlink: could not remove {path}: {e}")
    # Best-effort: persist the rename/unlink itself before a cold boot.
    try:
        fd = os.open(d, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    except Exception:
        pass
    now = _read_pitlink_state()
    _pitlink_usb(now)
    return now


PITLINK_USB_UNIT = "etk-pitlink-usb.service"   # install.sh STEP 6.73
PITLINK_USB_UNIT_FILE = os.environ.get(
    'PITLINK_USB_UNIT_FILE', "/storage/.config/system.d/etk-pitlink-usb.service")


def _pitlink_usb(state):
    """The raw-USB channel follows the switch live: the unit's condition is the
    profile.d file, so start/stop it now. Only where the unit is INSTALLED (the
    rig): anywhere else -- a host running the tests, a kill-switched install --
    this is a no-op. --no-ask-password: never a polkit prompt on anyone's screen
    (2026-10-10: the host test run popped one per toggle). --no-block: the
    daemon's own rebind runs after we return, so Pitstop never waits on the
    ~3 s USB re-enumeration."""
    if not os.path.exists(PITLINK_USB_UNIT_FILE):
        return
    try:
        subprocess.run(["systemctl", "--no-ask-password", "--no-block",
                        "start" if state == "on" else "stop", PITLINK_USB_UNIT],
                       timeout=5, capture_output=True)
    except Exception as e:
        _log(f"pitlink: {PITLINK_USB_UNIT}: {e}")


def _pitlink_status(was, now):
    """Footer line for a Pitlink toggle (fits w-6 = 54 cols on the 60-col
    panel). Says plainly WHEN it applies, and says so only if it changed."""
    if now == was:
        return f"Pitlink: still {now} - could not save the setting"
    return f"Pitlink: {now} - USB now, game at next game launch"


def _read_autonomy_state():
    """'on' iff AUTONOMY_FILE holds exactly "on" (trailing newlines aside) -- the test the
    car daemon and the launch wrapper's `$(cat ...)` apply. Anything else = 'off'."""
    try:
        with open(AUTONOMY_FILE) as f:
            return "on" if f.read().rstrip("\n") == "on" else "off"
    except Exception:
        return "off"


def _toggle_autonomy():
    """Flip off <-> on: ON writes the file atomically (dot-tmp, fsync, os.replace), OFF
    removes it. Returns the state READ BACK, never the intended one."""
    path = AUTONOMY_FILE
    d = os.path.dirname(path) or "."
    if _read_autonomy_state() == "off":
        tmp = os.path.join(d, "." + os.path.basename(path) + ".tmp")
        try:
            os.makedirs(d, exist_ok=True)
            with open(tmp, "w") as f:
                f.write("on\n")
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, path)
        except Exception as e:
            _log(f"autonomy: could not write {path}: {e}")
            try:
                os.remove(tmp)
            except OSError:
                pass
    else:
        try:
            os.remove(path)
        except FileNotFoundError:
            pass
        except Exception as e:
            _log(f"autonomy: could not remove {path}: {e}")
    try:
        fd = os.open(d, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    except Exception:
        pass
    return _read_autonomy_state()


def _autonomy_status(was, now):
    """Footer line for the Autonomy toggle (fits w-6 = 54 cols on the 60-col panel)."""
    if now == was:
        return f"Autonomy: still {now} - could not save the setting"
    if now == "on":
        return "Autonomy: on - the Engineer may swap test cores here"
    return "Autonomy: off - hunts stopped at this car, now"


def _tools_env():
    """Environment for the install subprocesses. Pitstop runs inside the
    ES sway session (launched from Tools), so WAYLAND_DISPLAY /
    XDG_RUNTIME_DIR are normally inherited; fill sane fallbacks and derive
    SWAYSOCK so the installer still works if a var didn't propagate."""
    env = dict(os.environ)
    env.setdefault('XDG_RUNTIME_DIR', '/var/run/0-runtime-dir')
    env.setdefault('WAYLAND_DISPLAY', 'wayland-1')
    env['QT_QPA_PLATFORM'] = 'wayland'
    if not env.get('SWAYSOCK'):
        socks = sorted(glob.glob(f"{env['XDG_RUNTIME_DIR']}/sway-ipc.*.sock"))
        if socks:
            env['SWAYSOCK'] = socks[0]
    return env


# ==========================================================
# NOTIFICATION SURFACES (aligned to EmulationStation, mako 1.10.0)
# ==========================================================
# ROCKNIX's EmulationStation has exactly two notification surfaces, and the
# kit now mirrors them one-for-one so ETK reads as part of the system
# instead of a bolted-on style of its own:
#
#   TOAST     -> ES's GuiInfoPopup. Top-center, ~10s, centered text. This is
#                the VERDICT of a job ("INSTALL COMPLETE"), never its
#                progress. Shares the anchor with ROCKNIX's own volume /
#                brightness toasts, deliberately: same place, same manners.
#   PROGRESS  -> ES's AsyncNotificationComponent — the card the Scraper puts
#                in the upper-right. Left-aligned title + name, carries a
#                progress bar, lives exactly as long as the job, and is
#                DISMISSED at completion rather than left to fade (ES closes
#                its card and posts a separate popup; copying that grammar
#                is most of what makes this feel native).
#
# These strings are mako CRITERIA KEYS: mako matches app-name with a
# byte-exact strcmp (criteria.c:75), so they must equal the [app-name=...]
# sections install.sh writes into /storage/.config/mako/config. A mismatch
# does not error — it silently falls through to the stock black system
# style, which is why the two live here as constants rather than literals.
NOTIFY_APP = "ETK"
NOTIFY_APP_PROGRESS = "ETK Progress"

# Progress cards send an explicit, finite timeout and are re-posted on a
# heartbeat well inside it. That is deliberate: a never-expiring card would
# outlive a crashed installer and pin itself on screen until the next
# reboot. Each replace restarts mako's timer, so a live job holds the card
# open and a dead one lets it fall off by itself.
NOTIFY_PROGRESS_TTL = 20000


class _Notifier:
    """Posts mako notifications, reusing one notification id (replaces_id)
    so an update rewrites ONE toast in place instead of stacking a column.
    Best-effort throughout — a notification failure must never abort an
    install.

    Two transports, because the rig's `dbus-send` cannot marshal a nested
    a{sv} (its own man page rules out nested containers) and mako's progress
    bar is driven by the standard `value` hint:

      plain text  -> dbus-send   (proven, always present)
      with a bar  -> busctl      (systemd's bus tool: builds containers from
                                  a signature string)

    The hint MUST be int32. mako reads it as `v` of `i` (dbus/xdg.c:230)
    with no type fallback, so sending uint32 fails the WHOLE Notify call —
    the cost of getting this wrong is the notification, not just the bar.
    Where busctl is missing the bar degrades to an ASCII meter in the body,
    never to a silent toast."""

    _busctl = None      # None = unprobed; True/False = cached capability

    def __init__(self, app=NOTIFY_APP):
        self._id = "0"
        self._app = app
        self._env = _tools_env()
        self._muted = False

    def mute(self):
        """Drop posts until unmuted.

        Used when a caller is about to tear an operation down deliberately and
        knows the failure it is causing is not the failure worth reporting.
        The background installer yielding to a game is exactly that: killing
        its own emulator makes _run_install report an honest INSTALL FAILED,
        which the operator then sees flash immediately before INSTALL PAUSED —
        two contradictory verdicts for one event (seen on the rig
        2026-08-06). Muting the loser leaves one true message."""
        self._muted = True

    def unmute(self):
        self._muted = False

    @classmethod
    def _have_busctl(cls):
        if cls._busctl is None:
            cls._busctl = bool(shutil.which("busctl"))
            if not cls._busctl:
                _log("notify: busctl absent — progress bars fall back to ASCII")
        return cls._busctl

    def post(self, summary, body="", timeout=8000, value=None):
        """Post (or replace) this notifier's toast. `value` is 0..100 and
        draws mako's native progress bar; None leaves the bar off. Note that
        mako CLEARS the bar on any replace that omits the hint, so a live
        progress card must pass `value` on every single update."""
        if self._muted:
            return
        try:
            if value is None:
                cmd = ["dbus-send", "--session", "--print-reply",
                       "--dest=org.freedesktop.Notifications",
                       "/org/freedesktop/Notifications",
                       "org.freedesktop.Notifications.Notify",
                       "string:" + self._app, "uint32:" + self._id, "string:",
                       "string:" + summary, "string:" + body,
                       "array:string:", "dict:string:variant:",
                       "int32:%d" % timeout]
            elif self._have_busctl():
                pct = max(0, min(100, int(value)))
                # susssasa{sv}i — actions = empty array (0), hints = one
                # entry (1) "value" as variant int32.
                cmd = ["busctl", "--user", "call",
                       "org.freedesktop.Notifications",
                       "/org/freedesktop/Notifications",
                       "org.freedesktop.Notifications", "Notify",
                       "susssasa{sv}i",
                       self._app, self._id, "", summary, body,
                       "0", "1", "value", "i", str(pct), str(timeout)]
            else:
                pct = max(0, min(100, int(value)))
                meter = _ascii_bar(pct / 100.0)
                return self.post(summary,
                                 f"{body}  {meter}" if body else meter,
                                 timeout=timeout)
            r = subprocess.run(cmd, env=self._env, capture_output=True,
                               text=True, timeout=10)
            for ln in r.stdout.splitlines():
                ln = ln.strip()
                # dbus-send prints "   uint32 7"; busctl prints "u 7".
                if ln.startswith("uint32") or ln.startswith("u "):
                    tok = ln.split()
                    if len(tok) > 1 and tok[1].isdigit():
                        self._id = tok[1]
                    break
        except Exception as e:
            _log(f"mako notify failed: {e}")

    def close(self):
        """Dismiss this notifier's toast NOW. The progress card has to go the
        instant its job ends — that is what ES does, and a card left to fade
        would report work that has already finished. CloseNotification takes
        a bare uint32, so plain dbus-send can call it."""
        if not self._id or self._id == "0":
            return
        try:
            subprocess.run(
                ["dbus-send", "--session",
                 "--dest=org.freedesktop.Notifications",
                 "/org/freedesktop/Notifications",
                 "org.freedesktop.Notifications.CloseNotification",
                 "uint32:" + self._id],
                env=self._env, capture_output=True, text=True, timeout=10)
            self._id = "0"
        except Exception as e:
            _log(f"mako dismiss failed: {e}")


def _progress_notifier():
    """A notifier bound to the upper-right progress surface."""
    return _Notifier(NOTIFY_APP_PROGRESS)


class _ProgressCard:
    """ES's upper-right scraper card, driven from a background thread.

    A long op that blocks (RPCS3 installing a package, a git sync) cannot
    pump its own notification, and mako expires a toast the moment its
    timeout lapses — so the card is held open by a heartbeat well inside
    NOTIFY_PROGRESS_TTL. Every re-post carries the hint again because mako
    clears the bar on any replace that omits it.

    `frac` is an optional callable returning 0.0..1.0. With one, the card
    shows a real bar and percentage; without one it shows elapsed time and
    no bar — which is exactly what ES does when a job reports no percentage
    (AsyncNotificationComponent hides the bar while mPercent < 0). Elapsed
    time is honest movement; a fabricated percentage would not be.

    Fail-soft by construction: the worker only ever touches the notifier, so
    a broken notification path costs a card, never the install."""

    def __init__(self, title, name="", frac=None, interval=1.5):
        self._title = title
        self._name = name
        self._frac = frac
        self._interval = interval
        self._notifier = _progress_notifier()
        self._stop = threading.Event()
        self._thread = None
        self._t0 = time.time()

    def _body(self):
        if self._frac is None:
            el = int(time.time() - self._t0)
            stamp = f"{el // 60}:{el % 60:02d}"
            return f"{self._name}  {stamp}" if self._name else stamp
        return self._name

    def _tick(self):
        value = None
        if self._frac is not None:
            try:
                f = self._frac()
                value = None if f is None else int(max(0.0, min(1.0, f)) * 100)
            except Exception:
                value = None
        title = self._title if value is None else f"{self._title}  {value}%"
        self._notifier.post(title, self._body(),
                            timeout=NOTIFY_PROGRESS_TTL, value=value)

    def _run(self):
        while not self._stop.wait(self._interval):
            self._tick()

    def start(self):
        # Every step here is best-effort: this runs on the critical path of an
        # install, and a card that cannot be drawn must cost a card, not the
        # install.
        try:
            self._tick()
            self._thread = threading.Thread(target=self._run, daemon=True)
            self._thread.start()
        except Exception as e:
            _log(f"progress card start failed: {e}")
        return self

    def stop(self):
        """Close the card. ES dismisses its card the instant the job ends and
        announces the outcome as a separate top-center popup — leaving the
        card up would keep reporting work that is already over.

        Safe to call twice: the installers stop the card explicitly before
        posting their verdict AND again in a finally, so the card cannot
        outlive a failure path."""
        try:
            self._stop.set()
            if self._thread is not None:
                self._thread.join(timeout=3)
                self._thread = None
            self._notifier.close()
        except Exception as e:
            _log(f"progress card stop failed: {e}")


def _es_reload_gamelists():
    """Ask EmulationStation to rescan its gamelists so a freshly installed
    game simply appears — the operator no longer has to know about
    START > Game Settings > Update Gamelists.

    ES serves an HTTP API on 127.0.0.1:1234 whenever it is running (compiled
    in unconditionally; localhost is always allowed regardless of the public
    web-access setting). The rescan is queued onto ES's UI thread, and posted
    work only runs inside Window::update() — so it executes on the first ES
    frame AFTER Pitstop exits, never while the terminal is up. Use the
    numeric address: the listener is IPv4-only and `localhost` can resolve to
    ::1 first. Fail-silent — no ES, no problem."""
    try:
        subprocess.run(["curl", "-fsS", "-m", "5",
                        "http://127.0.0.1:1234/reloadgames"],
                       capture_output=True, timeout=8)
        _log("ES gamelist reload requested")
    except Exception as e:
        _log(f"ES gamelist reload skipped: {e}")


def _preview_crash_frame(state, shot):
    """Show a crash frame FULL-SCREEN via swayimg — the on-device way to see
    where a crash happened. curses can't render a PNG, and mako can't either on
    this ROCKNIX build (the gdk-pixbuf loader modules are stripped, so it has no
    image decoder — diagnosed live 2026-06-18). swayimg decodes PNG itself.
    Fire-and-forget + a 30s `timeout` BACKSTOP so a window can never pin open;
    the Popen handle is stashed in state['_preview_proc'] so the main loop can
    dismiss it on any button press (Pitstop owns the pad here — input_d is
    in-game-only and never runs in this context). Falls back to a mako TEXT
    toast (the SMB path) if swayimg is absent."""
    state["_preview_proc"] = None
    if not shot or shot == "-":
        return
    path = f"{ETK_ROOT}/screenshots/{shot}"
    if not os.path.isfile(path):
        _log(f"crash-frame preview: missing {path}")
        return
    if not shutil.which("swayimg"):
        # No image viewer on this build — point at the file over SMB instead.
        _Notifier().post("CRASH FRAME SAVED", shot[:40])
        return
    env = _tools_env()   # carries XDG_RUNTIME_DIR / WAYLAND_DISPLAY / SWAYSOCK
    try:
        # Launch with a known app_id; do NOT pass --fullscreen (that tiles in
        # sway). Instead fullscreen it via swaymsg once mapped — matching the
        # PKG-installer pattern — and re-assert foot fullscreen on close so
        # Pitstop's terminal isn't left split (the install path's fix).
        state["_preview_proc"] = subprocess.Popen(
            ["timeout", "30", "swayimg", "--class=" + _PREVIEW_APPID, path],
            env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        state["_preview_env"] = env
        _fullscreen_preview(env)
    except Exception as e:
        _log(f"swayimg preview failed: {e}")
        state["_preview_proc"] = None


# --- sway window helpers ------------------------------------
# Retained for the crash-frame preview (swayimg). The installers no
# longer touch sway at all — see the section header.

def _swaymsg(args, env):
    try:
        return subprocess.run(["swaymsg", *args], env=env,
                              capture_output=True, text=True,
                              timeout=10).stdout
    except Exception as e:
        _log(f"swaymsg failed: {e}")
        return ""


def _restore_pitstop_window(env):
    """Re-assert the Pitstop (foot) window as fullscreen. The swayimg
    crash-frame preview knocks foot out of fullscreen in sway's tree, which
    would otherwise leave the curses UI tiled and clipped off-screen on
    return. The next main-loop _draw picks up the restored size via
    getmaxyx(). (The installers are headless now and map no window, so they
    no longer need this — it is the preview path's fix.)"""
    try:
        _swaymsg(['[app_id="foot"]', 'fullscreen', 'enable'], env)
        time.sleep(0.3)
    except Exception as e:
        _log(f"restore pitstop window failed: {e}")


_PREVIEW_APPID = "etk-crash-preview"


def _fullscreen_preview(env):
    """Once the swayimg preview window maps, fullscreen it so it covers the
    foot terminal cleanly (no tiling split DURING the preview). Brief blocking
    poll; breaks as soon as the window appears."""
    for _ in range(12):
        try:
            tree = json.loads(_swaymsg(["-t", "get_tree"], env))
        except Exception:
            tree = None
        if tree is not None:
            stack = [tree]
            while stack:
                n = stack.pop()
                if n.get("app_id") == _PREVIEW_APPID:
                    _swaymsg(['[app_id="%s"]' % _PREVIEW_APPID,
                              'fullscreen', 'enable'], env)
                    return True
                for k in ("nodes", "floating_nodes"):
                    stack.extend(n.get(k, []))
        time.sleep(0.08)
    return False


# An installer and a game are BOTH RPCS3 processes, and once installs run in
# the background the two can be live at the same moment. Telling them apart by
# cmdline is what makes that safe: it is how the Sentry keeps recording a real
# race while an install runs, and how an install timeout kills its OWN emulator
# instead of the operator's game. The headless installer always carries one of
# these flags; a game launch never does.
_RPCS3_PATTERNS = ("rpcs3-sa", "AppRun.wrapped")
_INSTALLER_FLAGS = ("--installpkg", "--installfw")


class _CardLabels(Exception):
    """kernel_stage.sh exit 3: the kernel asset names other partition labels
    than this unit boots from (a GTK card). Named, not a failure."""


def _live_disk_label(procfs="/proc"):
    """The disk=LABEL= token of the live kernel cmdline ('' when unreadable or
    absent). Under ABL the cmdline is the boot slot's own, so this is the
    unit's signature: STORAGE = an internal ROCKNIX install, GTKSTOR = the GTK
    card image (its kernel is relabelled to the card's partitions). The same
    read install.sh STEP 6.4 and bin/kernel_stage.sh make (card-labels guard)."""
    try:
        with open(os.path.join(procfs, "cmdline")) as f:
            for tok in f.read().split():
                if tok.startswith("disk=LABEL="):
                    return tok[len("disk=LABEL="):]
    except OSError:
        pass
    return ""


def _rpcs3_pids(installer=None, procfs="/proc"):
    """PIDs of live RPCS3 processes.

    installer=True  -> only headless install instances
    installer=False -> only real game sessions
    installer=None  -> every RPCS3

    `procfs` exists so the discrimination can be tested against a fixture
    tree; nothing in the kit passes it.

    Reads /proc directly rather than shelling to pgrep: we need each match's
    cmdline anyway, and this cannot self-match (Pitstop's and the worker's own
    argv carry neither pattern)."""
    out = []
    try:
        entries = os.listdir(procfs)
    except OSError:
        return out
    for entry in entries:
        if not entry.isdigit():
            continue
        try:
            with open(os.path.join(procfs, entry, "cmdline"), "rb") as f:
                raw = f.read()
        except OSError:
            continue          # process exited between listdir and open
        # argv is NUL-separated. Split it and match the flags as WHOLE TOKENS:
        # a substring test would misread a game whose ROM path happened to
        # contain "--installfw" as an installer, and the Sentry would then give
        # that whole session no telemetry.
        argv = [a for a in raw.decode("utf-8", "ignore").split("\0") if a]
        if not argv:
            continue          # kernel thread or zombie
        # Match argv[0] — the EXECUTABLE — not "any argument contains rpcs3".
        # The AppImage spawns a dwarfs FUSE helper whose argv carries the
        # image's own path (".../rpcs3-sa.custom") but none of the install
        # flags, so an any-argument test saw the installer's own mount helper
        # as a GAME: the worker killed its install 2s in, requeued, and looped
        # forever between INSTALL FAILED and INSTALL PAUSED (live on the rig
        # 2026-08-06). Only the emulator itself has an rpcs3 argv[0].
        if not any(p in argv[0] for p in _RPCS3_PATTERNS):
            continue
        is_installer = any(a in _INSTALLER_FLAGS for a in argv)
        if installer is None or is_installer == installer:
            out.append(int(entry))
    return out


def _game_running():
    """True when a REAL game session is live (a background install is not).
    This is the guard installs must use — an installer must never mistake
    itself for a reason to refuse."""
    return bool(_rpcs3_pids(installer=False))


def _kill_installer_rpcs3():
    """Terminate only the headless install instances, by PID.

    NEVER pattern-kill from an install path: `pkill -f rpcs3-sa` also matches
    a game the operator has just launched, so an install timing out would take
    their race down with it. SIGTERM first so RPCS3 can unwind, SIGKILL only
    for what refuses."""
    pids = _rpcs3_pids(installer=True)
    for sig in (15, 9):
        alive = []
        for pid in pids:
            try:
                os.kill(pid, sig)
                alive.append(pid)
            except OSError:
                pass          # already gone
        if not alive:
            return
        pids = alive
        time.sleep(2 if sig == 15 else 0.5)


def _kill_rpcs3():
    """Force-kill EVERY RPCS3 process, game included. Blunt by design and kept
    for the recovery paths that mean it; install paths want
    _kill_installer_rpcs3() instead."""
    for pat in _RPCS3_PATTERNS:
        try:
            subprocess.run(["pkill", "-9", "-f", pat],
                           capture_output=True, timeout=10)
        except Exception:
            pass
    time.sleep(1)


def _rpcs3_running():
    """True when ANY RPCS3 is live (install or game). Used by the paths that
    must not touch shared state while the emulator has it open."""
    return bool(_rpcs3_pids())


# --- background install queue -------------------------------

def _worker_alive():
    try:
        with open(INSTALL_WORKER_PID) as f:
            pid = int(f.read().strip() or 0)
    except Exception:
        return False
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False          # stale pidfile — the worker died or SHM survived


def _install_queue():
    """Queued jobs, oldest first, as (seq_filename, job dict)."""
    out = []
    try:
        names = sorted(f for f in os.listdir(INSTALL_QUEUE_DIR)
                       if f.endswith(('.job', '.running')))
    except OSError:
        return out
    for n in names:
        try:
            with open(os.path.join(INSTALL_QUEUE_DIR, n)) as f:
                parts = f.read().rstrip('\n').split('\t')
        except OSError:
            continue
        if len(parts) >= 2:
            out.append((n, {'kind': parts[0], 'path': parts[1],
                            'running': n.endswith('.running')}))
    return out


def _install_status():
    """The worker's current line for the TOOLS tab, or None when idle."""
    try:
        with open(INSTALL_STAT_FILE) as f:
            parts = f.read().rstrip('\n').split('\t')
    except OSError:
        return None
    if not parts or not parts[0]:
        return None
    while len(parts) < 4:
        parts.append('')
    return {'state': parts[0], 'name': parts[1],
            'pct': parts[2], 'msg': parts[3]}


def _install_preflight(kind, path):
    """The refusals that must be answered on-screen, BEFORE a job is queued.

    Split deliberately from the installers' own pre-flight: these are instant
    and the operator is still looking at the Pitstop, so a refusal can be
    read and acted on. The slow half (the possible multi-GB
    _ensure_rpcs3_storage_links migration, dev_flash provisioning) stays
    inside _run_install/_run_install_fw and therefore runs in the worker,
    where it belongs — it is part of the job, not a reason to reject it.

    A running GAME is NOT a refusal any more: that is the whole point of a
    queue. Returns None to proceed, or a list of result lines."""
    if not path or not os.path.isfile(path):
        return ["That file is no longer there.",
                "Re-copy it to the drop folder and try again."]
    incoherent = _storage_incoherent_msg()
    if incoherent:
        return incoherent
    return None


def _enqueue_install(kind, path, rap=None):
    """Queue an install and make sure the worker is running.

    Returns (ok, message). Deduplicates against what is already queued — ES's
    ContentInstaller does the same, and a double-press should not install a
    package twice."""
    dup = False
    try:
        os.makedirs(INSTALL_QUEUE_DIR, exist_ok=True)
        dup = any(job['path'] == path for _, job in _install_queue())
        if not dup:
            # Licences are a LIST (a title can need several, and they are keyed
            # by content id). They ride as TRAILING tab-separated fields —
            # writing the list directly would serialise its Python repr, and
            # the installer would then treat that text as one licence path,
            # failing every copy while still reporting the install complete.
            raps = [rap] if isinstance(rap, str) else list(rap or [])
            # The sequence number is the queue order; the worker takes the
            # lowest. os.link claims the name atomically, so two enqueues
            # inside the same millisecond cannot overwrite one another.
            seq = int(time.time() * 1000)
            tmp = os.path.join(INSTALL_QUEUE_DIR, f".{seq}.{os.getpid()}.tmp")
            with open(tmp, 'w') as f:
                f.write("\t".join([kind, path] + raps) + "\n")
            for bump in range(64):
                try:
                    os.link(tmp, os.path.join(INSTALL_QUEUE_DIR,
                                              f"{seq + bump}.job"))
                    break
                except FileExistsError:
                    continue
            os.remove(tmp)
    except Exception as e:
        _log(f"enqueue failed: {e}")
        return False, f"could not queue: {e.__class__.__name__}"

    # Re-arm OUTSIDE the duplicate check. A job can land in the window between
    # the worker's last look at an empty queue and its pidfile removal, which
    # would leave the queue with nothing draining it; returning early on a
    # duplicate would then make the obvious fix — pressing install again —
    # the one thing that cannot help.
    if not _worker_alive():
        try:
            # Detached on purpose: the install must outlive this Pitstop.
            subprocess.Popen(
                ["python3", f"{ETK_ROOT}/bin/etk_install_worker.py"],
                env=_tools_env(), stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL,
                start_new_session=True)
        except Exception as e:
            _log(f"worker spawn failed: {e}")
            return False, f"could not start installer: {e.__class__.__name__}"
    return (False, "already queued") if dup else (True, "queued")


# --- package / config inspection ----------------------------

def _pkg_title_id(pkg_path):
    """Extract the PS3 title ID (AAAA00000) from a .pkg header — the
    content ID is a 36+ byte ASCII field at header offset 0x30."""
    try:
        with open(pkg_path, 'rb') as f:
            head = f.read(0x80)
        if head[0:4] != b'\x7fPKG':
            return None
        cid = head[0x30:0x30 + 48].decode('latin-1', 'ignore')
        m = re.search(r'[A-Z]{4}[0-9]{5}', cid)
        return m.group(0) if m else None
    except Exception as e:
        _log(f"pkg title id read failed: {e}")
        return None


def _sfo_title(game_dir):
    """Parse PARAM.SFO for the human TITLE string. None on any failure —
    the caller falls back to the title ID (dossier §7.2 step 5)."""
    path = os.path.join(game_dir, "PARAM.SFO")
    try:
        with open(path, 'rb') as f:
            data = f.read()
        if data[0:4] != b'\x00PSF':
            return None
        key_tbl = struct.unpack('<I', data[0x08:0x0C])[0]
        data_tbl = struct.unpack('<I', data[0x0C:0x10])[0]
        n_entries = struct.unpack('<I', data[0x10:0x14])[0]
        for i in range(n_entries):
            e = 0x14 + i * 16
            key_off = struct.unpack('<H', data[e:e + 2])[0]
            data_len = struct.unpack('<I', data[e + 4:e + 8])[0]
            data_off = struct.unpack('<I', data[e + 12:e + 16])[0]
            key_end = data.index(b'\x00', key_tbl + key_off)
            key = data[key_tbl + key_off:key_end].decode('ascii', 'ignore')
            if key == "TITLE":
                raw = data[data_tbl + data_off:data_tbl + data_off + data_len]
                title = raw.split(b'\x00', 1)[0].decode('utf-8', 'ignore').strip()
                return title or None
    except Exception as e:
        _log(f"PARAM.SFO parse failed: {e}")
    return None


def _sanitize_psn_name(name):
    """Make a string safe as a .psn filename. The .psn CONTENT stays the
    raw title ID regardless — only the filename is sanitized."""
    out = []
    for ch in name:
        if ch in '/\\:"\'`' or ord(ch) < 32:
            out.append(' ')
        else:
            out.append(ch)
    cleaned = ' '.join(''.join(out).split()).strip()
    return cleaned or "PS3 Game"


def _scan_staging():
    """Return (pkgs, raps) — sorted lists of absolute paths in the staging
    drop folder. Case-insensitive extension match. Dotfiles are skipped:
    copying from macOS litters the folder with '._name.pkg' AppleDouble
    siblings and '.DS_Store', and '._name.pkg' would otherwise read as a
    second package ("2 packages staged - install one at a time")."""
    pkgs, raps = [], []
    try:
        for entry in sorted(os.listdir(PKG_STAGING_DIR)):
            if entry.startswith('.'):
                continue
            full = os.path.join(PKG_STAGING_DIR, entry)
            if not os.path.isfile(full):
                continue
            low = entry.lower()
            if low.endswith('.pkg'):
                pkgs.append(full)
            elif low.endswith('.rap'):
                raps.append(full)
    except FileNotFoundError:
        pass
    except Exception as e:
        _log(f"staging scan failed: {e}")
    return pkgs, raps


def _list_psn_games():
    """Enumerate installed PS3 games from the .psn launchers. Returns a
    list of {name, title_id, psn} dicts, sorted by name."""
    games = []
    try:
        for entry in sorted(os.listdir(PS3_ROMS_DIR)):
            # Skip dotfiles — macOS '._name.psn' AppleDouble siblings would
            # otherwise show up as junk entries in the uninstall list.
            if entry.startswith('.') or not entry.endswith(".psn"):
                continue
            full = os.path.join(PS3_ROMS_DIR, entry)
            try:
                with open(full) as f:
                    tid = f.read().strip()
            except Exception:
                tid = ""
            games.append({"name": entry[:-4], "title_id": tid, "psn": full})
    except Exception as e:
        _log(f"psn enumerate failed: {e}")
    return games


def _dir_size(path):
    total = 0
    for root, _, files in os.walk(path):
        for fn in files:
            try:
                total += os.path.getsize(os.path.join(root, fn))
            except Exception:
                pass
    return total


# --- post-install onboarding writers ------------------------

def _write_psn(title_id, human_name):
    """Write PS3_ROMS_DIR/<human_name>.psn containing the raw title ID
    (no trailing newline — matches the existing .psn convention). Atomic
    tmp+replace. Returns the .psn basename."""
    fname = _sanitize_psn_name(human_name) + ".psn"
    path = os.path.join(PS3_ROMS_DIR, fname)
    tmp = path + ".etk.tmp"
    with open(tmp, 'w') as f:
        f.write(title_id)
    os.replace(tmp, path)
    return fname


def _enable_mangohud(psn_filename):
    """Enable the per-game MangoHud overlay by upserting the key into
    Rocknix's system.cfg with a LITERAL-string match.

    We deliberately do NOT call Rocknix's set_setting: its del_setting does
    `sed "/^${key}=/d"`, and our key — ps3["Game.psn"].rocknix.mangohud.enabled
    — contains regex metacharacters (the [ ] " of the bracket index), so the
    sed never matches and the old line is never removed. set_setting then
    just appends a duplicate on every install; duplicate lines make
    get_setting emit a multi-line value ("1 1 1") which fails runemu.sh's
    `= "1"` test, so MangoHud silently never turns on. This upsert removes
    every prior line for the exact key (literal compare) and appends one,
    so it is idempotent and self-heals any existing duplicates."""
    key = f'ps3["{psn_filename}"].rocknix.mangohud.enabled'
    try:
        if os.path.exists(ROCKNIX_SYSTEM_CFG):
            with open(ROCKNIX_SYSTEM_CFG) as f:
                lines = f.readlines()
        else:
            lines = []
        kept = [ln for ln in lines if ln.split("=", 1)[0] != key]
        if kept and not kept[-1].endswith("\n"):
            kept[-1] += "\n"
        kept.append(key + "=1\n")
        tmp = ROCKNIX_SYSTEM_CFG + ".etk.tmp"
        with open(tmp, 'w') as f:
            f.writelines(kept)
        os.replace(tmp, ROCKNIX_SYSTEM_CFG)
        return True
    except Exception as e:
        _log(f"mangohud enable failed: {e}")
        return False


def _ledger_seed(tid, kind):
    """Surface a config seed in the CONFIG ledger so TELEMETRY shows it as a
    config event with honest provenance (NOTEBOOK SEED = the shipped
    per-title tune; GOLDEN SEED = the generic template). Best-effort: the
    seed stands even if the append fails. Shared by the startup sweep and
    the PKG installer — until 0.9.0 the installer path seeded silently, and
    the very first title on a fresh card left no row (found 2026-09-03)."""
    try:
        os.makedirs(TELEMETRY_DIR, exist_ok=True)
        if not os.path.exists(CONFIG_CHANGES_LEDGER):
            ltmp = CONFIG_CHANGES_LEDGER + ".tmp"
            with open(ltmp, 'w') as f:
                f.write(CONFIG_CHANGES_HEADER)
            os.replace(ltmp, CONFIG_CHANGES_LEDGER)
        with open(CONFIG_CHANGES_LEDGER, 'a') as f:
            _ev = "NOTEBOOK SEED" if kind == "notebook" else "GOLDEN SEED"
            f.write(f"{int(time.time())}\t{tid}\t{_ev}\trpcs3-defaults\t"
                    f"{'notebook' if kind == 'notebook' else 'golden'}\n")
    except Exception as e:
        _log(f"config seed: ledger append failed: {e}")


def _deploy_template_config(title_id):
    """Copy the ETK template to custom_configs/config_<ID>.yml so the
    game's first launch runs tuned. Never clobbers a config that already
    exists. Returns a short status word for the result panel."""
    dest = os.path.join(RPCS3_CUSTOM_CONFIGS, f"config_{title_id}.yml")
    if os.path.exists(dest):
        return "kept existing"
    src, kind = _seed_source(title_id)
    try:
        if not os.path.exists(src):
            _log(f"template config missing: {src}")
            return "template missing"
        os.makedirs(RPCS3_CUSTOM_CONFIGS, exist_ok=True)
        shutil.copyfile(src, dest)
        _log(f"config seed: {title_id} <- {kind}")
        _ledger_seed(title_id, kind)
        return "applied"
    except Exception as e:
        _log(f"template config deploy failed: {e}")
        return "failed"


# --- golden-default config seeding (0.7.1) ------------------
# A disc/ISO title never passes through the PKG installer, so nothing ever
# deployed a per-game config for it: the first ISO on the rig (GT5P disc
# BCUS98158) booted on RPCS3's hostile defaults, and TUNING could not build
# a config from scratch (the section-aware injector refuses to append into
# a file with no sections — by design). These seeders close that gap for
# every title, whichever packaging model it arrived by.

def _games_yml_serials(path=None):
    """serial -> ROM path from RPCS3's games.yml (disc/ISO boot
    registrations; installed-PKG titles live under dev_hdd0/game and are
    not listed here). Empty dict on absence or any parse trouble.

    `path` resolves at CALL time so the GAME SWITCHER list builder (and its
    host harness) can read a fixture yml — the _rpcs3_pids(procfs=) pattern."""
    out = {}
    try:
        with open(RPCS3_GAMES_YML if path is None else path) as f:
            for ln in f:
                if ':' not in ln or ln.lstrip().startswith('#'):
                    continue
                # Loop locals are NOT named `path`: that is this function's
                # own parameter, and shadowing it inside the reader is how a
                # later edit ends up re-opening a ROM path as the yml.
                tid, rom = ln.split(':', 1)
                tid, rom = tid.strip(), rom.strip().strip('"')
                if re.fullmatch(r'[A-Z]{4}[0-9]{5}', tid):
                    out[tid] = rom
    except FileNotFoundError:
        pass
    except Exception as e:
        _log(f"golden seed: games.yml parse failed: {e}")
    return out


def _golden_seed_config(tid, disc=False):
    """Seed custom_configs/config_<tid>.yml from the ETK golden template so
    the title never runs on RPCS3 defaults. The template IS the seed for
    BOTH packaging models now — the 0.7.1 disc-only Strict Rendering Mode
    overlay was removed for 0.7.x (a false fix: unvalidated, since refuted
    by the operator; the `disc` arg is kept for log provenance only).
    Never clobbers an existing config; fail-soft on every path (a seeding
    failure must never take Pitstop down — the title just plays untuned,
    exactly as before 0.7.1). Returns a short plain-language status."""
    if not GOLDEN_SEED_ENABLED:
        return "disabled"
    dest = os.path.join(RPCS3_CUSTOM_CONFIGS, f"config_{tid}.yml")
    if os.path.exists(dest):
        return "kept existing"
    src, kind = _seed_source(tid)
    try:
        with open(src) as f:
            lines = f.readlines()
    except Exception as e:
        _log(f"golden seed: template unreadable: {e}")
        return "template missing"
    try:
        os.makedirs(RPCS3_CUSTOM_CONFIGS, exist_ok=True)
        tmp = dest + ".etk.tmp"
        with open(tmp, 'w') as f:
            f.writelines(lines)
        os.replace(tmp, dest)
    except Exception as e:
        _log(f"golden seed: write failed for {tid}: {e}")
        return "failed"
    _ledger_seed(tid, kind)
    _log(f"golden seed: {tid} <- {kind} ({'disc' if disc else 'pkg'})")
    return "seeded"


def _golden_seed_sweep():
    """Seed a golden config for every playable title that has none:
    .psn launchers (installed PKGs) + games.yml serials (disc/ISO).
    Runs once at startup, and only while the emulator is idle — RPCS3
    rewrites configs on exit, so we never race a live session (skipped
    sweep = seeded on the next Pitstop open; fail-soft). Returns the
    list of seeded title IDs for the footer status line."""
    if not GOLDEN_SEED_ENABLED or _rpcs3_running():
        return []
    seeded = []
    discs = _games_yml_serials()
    tids = {g["title_id"] for g in _list_psn_games()} | set(discs)
    for tid in sorted(tids):
        if not re.fullmatch(r'[A-Z]{4}[0-9]{5}', tid or ""):
            continue
        if _golden_seed_config(tid, disc=tid in discs) == "seeded":
            seeded.append(tid)
    return seeded


# --- ISO onboarding (0.7.2) ---------------------------------
# A dropped .iso is invisible to ES (ps3 extensions: .ps3 .psn .m3u) and,
# if bracket-named, invisible to ROCKNIX per-game settings too. This sweep
# is the .iso twin of the PKG installer's onboarding writers above
# (_write_psn / _enable_mangohud / template config): rename, launcher,
# overlay, golden seed — so "copy the ISO over" is the whole install.

# (_ISO_ID_TAG_RE lives at the top of the file with PS3_ROMS_DIR — it is
# needed at import time by resolve_game_name.)


def _iso_serial_from_name(name):
    """Serial from a filename's ID tag, dash-normalized ("[BLUS-30019]" ->
    "BLUS30019"). None when the name carries no tag."""
    m = _ISO_ID_TAG_RE.search(name)
    return (m.group(1) + m.group(2)) if m else None


def _write_m3u(m3u_path, iso_name):
    """Write the ES launcher: one line, the bare .iso filename —
    start_rpcs3.sh reads the first line and prefixes /roms/ps3/ itself.
    Atomic tmp+replace; matches the proven hand-made BCUS98158 launcher."""
    tmp = m3u_path + ".etk.tmp"
    with open(tmp, 'w') as f:
        f.write(iso_name + "\n")
    os.replace(tmp, m3u_path)


def _iso_onboard_sweep():
    """Make every .iso in the ps3 roms dir a first-class ES game:
      1. normalize the filename for get_setting: bracket ID tags become
         parenthesised, dash-stripped form (get_setting regex-escapes ()&
         but not [] — bracketed names silently lose ALL per-game settings)
         and whitespace runs collapse to single spaces (get_setting's
         unquoted expansion eats consecutive spaces — the LBP case); the
         serial stays visible to disambiguate variants, operator-approved;
      2. generate/refresh the <stem>.m3u launcher ES scans for;
      3. enable the per-game MangoHud overlay key (keyed on the .m3u name,
         which is what start_rpcs3.sh passes to get_setting);
      4. golden-seed config_<serial>.yml from the filename serial — works
         before the title's first boot, no games.yml needed.
    Idle-gated and fail-soft per title: one bad filename must never stop
    the rest of the grid from onboarding. Returns plain-language notes."""
    if not ISO_ONBOARD_ENABLED or _rpcs3_running():
        return []
    try:
        entries = sorted(os.listdir(PS3_ROMS_DIR))
    except Exception as e:
        _log(f"iso onboard: roms dir unreadable: {e}")
        return []
    yml_by_base = {os.path.basename(p): s
                   for s, p in _games_yml_serials().items()}
    onboarded, renamed, seeded = [], 0, []
    for entry in entries:
        if entry.startswith('.') or not entry.lower().endswith('.iso'):
            continue
        iso_path = os.path.join(PS3_ROMS_DIR, entry)
        if not os.path.isfile(iso_path):
            continue
        try:
            iso = entry
            # 1. bracket/dash tag normalization rename
            m = _ISO_ID_TAG_RE.search(iso)
            new = iso
            if m:
                new = iso[:m.start()] + f"({m.group(1)}{m.group(2)})" + iso[m.end():]
            new = new.replace('[', '(').replace(']', ')')
            # Collapse whitespace runs: ROCKNIX get_setting expands the ROM
            # name UNQUOTED (`echo ${3}`, 001-functions), so consecutive
            # spaces collapse before the key match and every per-game
            # setting — including the MangoHud overlay — silently misses.
            # Live case: "LittleBigPlanet  (BCUS98148).iso" (root-caused
            # 2026-07-22; upstream report queued).
            new = re.sub(r'\s{2,}', ' ', new)
            if new != iso:
                new_path = os.path.join(PS3_ROMS_DIR, new)
                if os.path.exists(new_path):
                    _log(f"iso onboard: rename target exists, keeping {iso}")
                else:
                    os.rename(iso_path, new_path)
                    # Migrate a stale sidecar launcher so ES never lists a
                    # dead .m3u pointing at the pre-rename filename.
                    old_m3u = os.path.join(PS3_ROMS_DIR, iso[:-4] + ".m3u")
                    if os.path.exists(old_m3u):
                        os.replace(old_m3u,
                                   os.path.join(PS3_ROMS_DIR, new[:-4] + ".m3u"))
                    _log(f"iso onboard: renamed {iso!r} -> {new!r}")
                    iso, iso_path = new, new_path
                    renamed += 1
            stem = iso[:-4]
            # 2. .m3u launcher (create or repair a stale/mismatched one)
            m3u_name = stem + ".m3u"
            m3u_path = os.path.join(PS3_ROMS_DIR, m3u_name)
            content = None
            try:
                with open(m3u_path) as f:
                    content = f.read().strip()
            except Exception:
                pass
            if content != iso:
                _write_m3u(m3u_path, iso)
                _log(f"iso onboard: launcher {m3u_name!r} -> {iso!r}")
                onboarded.append(stem)
            # 3. per-game MangoHud overlay (idempotent upsert, self-heals
            # duplicates; keyed on the .m3u ES actually launches)
            _enable_mangohud(m3u_name)
            # 4. golden seed from the filename serial; games.yml basename
            # lookup covers untagged names that have booted at least once.
            serial = _iso_serial_from_name(iso) or yml_by_base.get(iso)
            if serial and _golden_seed_config(serial, disc=True) == "seeded":
                seeded.append(serial)
        except Exception as e:
            _log(f"iso onboard: {entry!r} failed: {e.__class__.__name__}: {e}")
    if onboarded or renamed:
        _log(f"iso onboard: {len(onboarded)} launcher(s), {renamed} rename(s), "
             f"seeded {seeded or 'none'}")
    return onboarded


# === TOOLS: HOSTLESS SELF-UPDATE (middleware layer) ===
# "Check for ETK Updates": compare APP_VERSION against the latest GitHub
# release tag, and on request update the MIDDLEWARE layer in place — the
# exact file set install.sh STEPs 3/5 deploy (bin/, scripts/, the tools/
# push-list, the config deploy-set, the pro-tuning injector, the live
# MangoHud.conf, the Tools-menu launcher master). The deep stack (Sentry
# heredoc, profile.d, systemd units, kernel/Turnip/RPCS3 binds) stays
# with install.sh / the card image — the result screen says so.
# On-rig GitHub TLS is field-proven (PADDOCK). Default-ON with the
# ETK_SELF_UPDATE=0 kill-switch (env.sh). All paths fail-soft.
ETK_SELF_UPDATE_ENABLED = os.environ.get('ETK_SELF_UPDATE', '1').strip() != '0'
_UPDATE_REPO = "mercurious/etk"


def _semver_tuple(s):
    """'v0.7.2' -> (0, 7, 2); None when unparseable (never raise)."""
    try:
        return tuple(int(p) for p in
                     s.strip().lstrip('vV').split('-')[0].split('.')[:3])
    except (ValueError, AttributeError):
        return None


def _self_update_check():
    """Worker (curses-free): -> ("newer", info) | ("result", (ok, lines))."""
    if not ETK_SELF_UPDATE_ENABLED:
        return ("result", (False, [
            "Self-update is disabled (ETK_SELF_UPDATE=0 in etk.conf)."]))
    if _rpcs3_running():
        return ("result", (False, [
            "A game session is running - update refused.",
            "Exit the game first, then check again."]))
    import urllib.request
    req = urllib.request.Request(
        f"https://api.github.com/repos/{_UPDATE_REPO}/releases/latest",
        headers={"User-Agent": "etk-pitstop",
                 "Accept": "application/vnd.github+json"})
    try:
        with urllib.request.urlopen(req, timeout=12) as r:
            rel = json.load(r)
    except Exception as e:
        _log(f"self-update: check failed: {e}")
        return ("result", (False, [
            "Could not reach GitHub (offline? rate-limited?).",
            f"  {e.__class__.__name__}",
            "Check WiFi and try again."]))
    tag = (rel.get("tag_name") or "").strip()
    remote, local = _semver_tuple(tag), _semver_tuple(APP_VERSION)
    if not tag or remote is None or local is None:
        return ("result", (False, [
            f"Could not compare versions "
            f"(installed v{APP_VERSION}, latest {tag or 'unknown'})."]))
    if remote <= local:
        return ("result", (True, [
            "ETK is up to date.", "",
            f"  installed : v{APP_VERSION}",
            f"  latest    : {tag}"]))
    return ("newer", {"tag": tag, "name": rel.get("name") or tag})


def _reconcile_unit_file(path, sets):
    """Ensure each sets[section][key] == value in the systemd unit at `path`,
    editing in place atomically. Single-valued per key within its section: the
    first matching key line is rewritten to the desired value and later
    duplicates of that key are dropped; if the section is present but the key
    absent, the key is appended under the section header; a section that does
    not appear is left alone (we never invent sections). Returns (changed, note).
    Pure and host-testable — no systemctl, no globals, no side effects beyond
    rewriting `path`."""
    try:
        with open(path) as f:
            src_lines = f.read().split("\n")
    except OSError:
        return (False, "absent")
    desired = {}
    for sect, kv in (sets or {}).items():
        for k, v in (kv or {}).items():
            desired[(sect, k)] = str(v)
    if not desired:
        return (False, "noop")
    applied = set()
    changed = False
    out = []
    cur = None
    for ln in src_lines:
        s = ln.strip()
        if s.startswith("[") and s.endswith("]"):
            cur = s[1:-1]
            out.append(ln)
            continue
        if cur is not None and "=" in s and not s.startswith("#"):
            key = s.split("=", 1)[0].strip()
            tgt = (cur, key)
            if tgt in desired:
                if tgt in applied:
                    # a later duplicate of a key we already set -> drop it
                    changed = True
                    continue
                applied.add(tgt)
                want = "%s=%s" % (key, desired[tgt])
                if s != want:
                    out.append(want)
                    changed = True
                else:
                    out.append(ln)
                continue
        out.append(ln)
    # keys whose section exists but the key was absent -> insert under header
    missing = [sk for sk in desired if sk not in applied]
    if missing:
        rebuilt = []
        cur = None
        for ln in out:
            rebuilt.append(ln)
            s = ln.strip()
            if s.startswith("[") and s.endswith("]"):
                cur = s[1:-1]
                for (sect, k) in missing:
                    if sect == cur and (sect, k) not in applied:
                        rebuilt.append("%s=%s" % (k, desired[(sect, k)]))
                        applied.add((sect, k))
                        changed = True
        out = rebuilt
        # sections that never appear are left uncreated (caller may log)
    if not changed:
        return (False, "current")
    new = "\n".join(out)
    tmp = path + ".rec.tmp"
    with open(tmp, "w") as f:
        f.write(new)
    os.replace(tmp, path)
    return (True, "patched")


def _reconcile_units(src, base):
    """Patch ETK /storage/.config/system.d units to THIS update's manifest
    (config/unit_reconcile.json, read from the extracted tarball so the rules
    are the update's own). install.sh writes those units via heredocs; a couch
    update never re-runs install.sh, so a shipped unit FIX (e.g. the osguard
    After= ordering fix) would never reach couch-only users without this. Only
    patches units that already exist (install.sh owns first creation). Fail-soft
    — any error leaves the middleware update good. Returns summary lines."""
    lines = []
    try:
        man_path = os.path.join(src, "config", "unit_reconcile.json")
        if not os.path.isfile(man_path):
            return lines
        with open(man_path) as f:
            man = json.load(f) or {}
        # ETK_UNIT_DIR is a test seam (host suite points it at a temp dir);
        # the rig always uses the real persistence vector.
        unit_dir = os.environ.get("ETK_UNIT_DIR", "/storage/.config/system.d")
        patched = []
        for u in (man.get("units") or []):
            name = u.get("name")
            sets = u.get("set") or {}
            if not name or not sets:
                continue
            upath = os.path.join(unit_dir, name)
            if not os.path.isfile(upath):
                continue  # install.sh owns first creation; never invent units
            try:
                changed, _note = _reconcile_unit_file(upath, sets)
            except Exception as e:
                _log(f"self-update: reconcile {name} failed: {e}")
                continue
            if changed:
                patched.append(name)
        if patched:
            if shutil.which("systemctl"):
                os.system("systemctl daemon-reload >/dev/null 2>&1")
            _log("self-update: reconciled units: " + ", ".join(patched))
            lines.append("Units: patched " + ", ".join(patched)
                         + " (reboot to apply).")
    except Exception as e:
        _log(f"self-update: unit reconcile failed: "
             f"{e.__class__.__name__}: {e}")
    return lines


def _self_update_apply(info):
    """Worker (curses-free): download the release tarball and sync the
    middleware file set into $ETK_ROOT. Returns (ok, lines)."""
    tag = info["tag"]
    base = os.environ.get('ETK_ROOT', '/storage/games-internal/roms/etk')
    tmp = os.path.join(base, ".update_tmp")
    import urllib.request
    import tarfile
    # The update used to run silently: several minutes of download + kernel
    # staging with nothing on screen but a spinner. It gets the same card
    # every other long job now.
    card = _ProgressCard("UPDATING ETK", tag[:30]).start()
    try:
        shutil.rmtree(tmp, ignore_errors=True)
        os.makedirs(tmp, exist_ok=True)
        url = (f"https://github.com/{_UPDATE_REPO}/archive/refs/tags/"
               f"{tag}.tar.gz")
        tarpath = os.path.join(tmp, "etk.tar.gz")
        req = urllib.request.Request(url, headers={"User-Agent": "etk-pitstop"})
        with urllib.request.urlopen(req, timeout=120) as r, \
                open(tarpath, 'wb') as f:
            shutil.copyfileobj(r, f)
        with tarfile.open(tarpath) as tf:
            for m in tf.getmembers():
                if m.name.startswith('/') or '..' in m.name.split('/'):
                    raise RuntimeError(f"suspicious archive member: {m.name}")
            tf.extractall(tmp)
        roots = [d for d in os.listdir(tmp)
                 if d.startswith("etk-") and os.path.isdir(os.path.join(tmp, d))]
        if not roots:
            raise RuntimeError("archive layout: no etk-* root dir")
        src = os.path.join(tmp, roots[0])
        if not os.path.isfile(os.path.join(src, "bin", "etk_pitstop.py")):
            raise RuntimeError("archive layout: bin/etk_pitstop.py missing")
        synced = []

        def _copy_tree(rel):
            s, d = os.path.join(src, rel), os.path.join(base, rel)
            if not os.path.isdir(s):
                return
            os.makedirs(d, exist_ok=True)
            n = 0
            for name in sorted(os.listdir(s)):
                sp = os.path.join(s, name)
                if not os.path.isfile(sp):
                    continue
                dp = os.path.join(d, name)
                shutil.copy2(sp, dp)
                if name.endswith(('.sh', '.py')) or os.access(sp, os.X_OK):
                    os.chmod(dp, 0o755)
                n += 1
            synced.append(f"{rel}/ ({n})")

        _copy_tree("bin")
        _copy_tree("scripts")
        # tools/ push-list parity with install.sh STEP 3 (never wholesale).
        os.makedirs(os.path.join(base, "tools", "pitlink"), exist_ok=True)
        for rel, dst in (
                ("tools/etk_drift.py", "tools/etk_drift.py"),
                ("tools/vault_sweep.sh", "tools/vault_sweep.sh"),
                ("tools/rocknix-bin/wl-mirror", "tools/wl-mirror"),
                ("tools/rocknix-bin/chiaki", "tools/chiaki"),
                ("tools/pitlink/plusb.py", "tools/pitlink/plusb.py")):
            sp = os.path.join(src, rel)
            if os.path.isfile(sp):
                dp = os.path.join(base, dst)
                shutil.copy2(sp, dp)
                os.chmod(dp, 0o755)
                synced.append(dst)
        # config deploy-set parity with install.sh STEP 5 (never the
        # config_<ID>.yml reference mirrors, never the operator's etk.conf).
        cfg_set = ("pitstop_fields.json", "power_profiles.json",
                   "crash_signatures.json", "etk_template.yml",
                   "MangoHud.conf", "MangoHud.default.conf",
                   "MangoHud.compact.conf", "etk_pitstop.sh", "etk_pitstop.svg",
                   "etk_chiaki.sh", "etk_chiaki.svg",
                   "paddock_repos.json.example", "unit_reconcile.json")
        os.makedirs(os.path.join(base, "config"), exist_ok=True)
        n = 0
        for name in cfg_set:
            sp = os.path.join(src, "config", name)
            if os.path.isfile(sp):
                dp = os.path.join(base, "config", name)
                shutil.copy2(sp, dp)
                if name.endswith('.sh'):
                    os.chmod(dp, 0o755)
                n += 1
        synced.append(f"config deploy-set ({n})")
        sp = os.path.join(src, "pro-tuning", "install-protune.sh")
        if os.path.isfile(sp):
            os.makedirs(os.path.join(base, "pro-tuning"), exist_ok=True)
            dp = os.path.join(base, "pro-tuning", "install-protune.sh")
            shutil.copy2(sp, dp)
            os.chmod(dp, 0o755)
        # Live overlay conf + Tools-menu launcher (Sentry tripwire would
        # re-inject the launcher anyway; doing it now avoids one boot lag).
        for s_rel, d_abs in (
                (os.path.join(src, "config", "MangoHud.conf"),
                 "/storage/.config/MangoHud/MangoHud.conf"),
                (os.path.join(base, "config", "etk_pitstop.sh"),
                 "/storage/.config/modules/etk_pitstop.sh")):
            try:
                if os.path.isfile(s_rel):
                    os.makedirs(os.path.dirname(d_abs), exist_ok=True)
                    shutil.copy2(s_rel, d_abs)
                    if d_abs.endswith('.sh'):
                        os.chmod(d_abs, 0o755)
            except Exception as e:
                _log(f"self-update: {d_abs} refresh failed: {e}")
        # --- Unit reconcile: carry shipped unit FIXES to couch-only users ---
        # install.sh writes system.d units via heredocs and a couch update never
        # re-runs it, so a unit fix (osguard After= ordering) would never land.
        # Patch existing units to THIS tag's manifest (config/unit_reconcile.json).
        recon_lines = _reconcile_units(src, base)
        # --- GTK stack: kernel (0.8.3 — self-update goes full-stack) ---
        # "We never ship a GTK without its feature set": a couch update must
        # carry the kernel, not just middleware. The gtk_stack.json manifest
        # rides the release tarball (so these pins are THIS tag's), the asset
        # is fetched from the same tag's release, sha-verified, then handed
        # to bin/kernel_stage.sh which banks the osguard heal bundle and
        # harvests the live grub block. Activation stays osguard's job: the
        # staged kernel goes live only on a boot whose OS module tree matches
        # (kernel.requires_os) — staging can never make the rig unbootable.
        # Fail-soft: a kernel-step failure leaves the middleware update good.
        stack_lines = []
        try:
            man_path = os.path.join(src, "config", "gtk_stack.json")
            kern = None
            if os.path.isfile(man_path):
                with open(man_path) as f:
                    kern = (json.load(f) or {}).get("kernel")
            if kern and kern.get("asset") and kern.get("sha256"):
                cur = ""
                try:
                    with open("/storage/rocknix-gtk/heal/"
                              "KERNEL.staged.sha256") as f:
                        cur = f.read().strip()
                except OSError:
                    pass
                # A GTK CARD boots a kernel relabelled to the card's partitions
                # (disk=LABEL=GTKSTOR); the release asset names STORAGE, so on a
                # card the couch update never fetches it: kernel_stage.sh would
                # refuse (exit 3, card-labels), and a card's kernel comes with the
                # next card image. Read the same signature kernel_stage.sh reads.
                live_disk = _live_disk_label()
                card_msg = ("Kernel: this handheld boots from the GTK card "
                            f"image (disk {live_disk or '?'}); its kernel "
                            "ships with the next card image - reflash that. "
                            "The kit update itself is in.")
                if cur == kern["sha256"]:
                    stack_lines.append("Kernel: already staged (up to date).")
                elif (live_disk and live_disk != "STORAGE"
                      and kern.get("format") != "image"):
                    # (OpenABL: the labels live in the entry, so a card takes
                    # the same kernel as an internal install.)
                    _log(f"self-update: kernel stage skipped (card-labels: "
                         f"live disk {live_disk})")
                    stack_lines.append(card_msg)
                else:
                    kpath = os.path.join(tmp, kern["asset"])
                    kurl = (f"https://github.com/{_UPDATE_REPO}/releases/"
                            f"download/{tag}/{kern['asset']}")
                    kreq = urllib.request.Request(
                        kurl, headers={"User-Agent": "etk-pitstop"})
                    with urllib.request.urlopen(kreq, timeout=600) as r, \
                            open(kpath, 'wb') as f:
                        shutil.copyfileobj(r, f)
                    import hashlib
                    h = hashlib.sha256()
                    with open(kpath, 'rb') as f:
                        for chunk in iter(lambda: f.read(1 << 20), b''):
                            h.update(chunk)
                    if h.hexdigest() != kern["sha256"]:
                        raise RuntimeError("kernel asset failed sha256 verify")
                    # KS_RELEASE: an ABL-era boot.img carries its Image gzip'd,
                    # so kernel_stage.sh takes the release from the manifest.
                    krel = str(kern.get("kernel_release", "")).replace("'", "")
                    rc = os.system(f"KS_RELEASE='{krel}' "
                                   f"sh '{base}/bin/kernel_stage.sh' "
                                   f"'{kpath}' '{kern['sha256']}' "
                                   f">/dev/null 2>&1")
                    if (rc >> 8) == 3:
                        # card-labels from the script itself (second lock)
                        _log("self-update: kernel_stage.sh refused: card-labels")
                        stack_lines.append(card_msg)
                        raise _CardLabels()
                    if rc != 0:
                        raise RuntimeError("kernel_stage.sh refused the stage")
                    synced.append("kernel")
                    # Judged on the OS release, not the kernel's: 20261001 and
                    # 20261101 both run 7.2.0, and a PE Image cannot boot on the
                    # older chain, so a rig there waits for the ROCKNIX update.
                    osv = ""
                    try:
                        with open("/etc/os-release") as f:
                            osv = next((ln.split("=", 1)[1].strip().strip('"')
                                        for ln in f
                                        if ln.startswith("OS_VERSION=")), "")
                    except OSError:
                        pass
                    if osv and osv >= str(kern.get("requires_os", "")):
                        stack_lines.append("Kernel: GTK kernel staged and "
                                           "activated - REBOOT to load it.")
                    else:
                        stack_lines.append(
                            f"Kernel: staged for ROCKNIX "
                            f"{kern.get('requires_os', '?')} - it activates "
                            f"itself after you update the OS.")
        except _CardLabels:
            pass        # named above; nothing staged, the middleware is in
        except Exception as e:
            _log(f"self-update: kernel stage failed: "
                 f"{e.__class__.__name__}: {e}")
            stack_lines.append("Kernel: staging FAILED (middleware is still "
                               "updated) - run install.sh from a computer.")
        # Cycle the watchdogged daemons: the Sentry respawns them from the
        # updated files within a tick or two.
        os.system("pkill -f mango_bridge.sh 2>/dev/null; "
                  "pkill -f input_d.py 2>/dev/null")
        # Provenance: CONFIG ledger row (golden-seed idiom) + marker file.
        try:
            os.makedirs(TELEMETRY_DIR, exist_ok=True)
            if not os.path.exists(CONFIG_CHANGES_LEDGER):
                ltmp = CONFIG_CHANGES_LEDGER + ".tmp"
                with open(ltmp, 'w') as f:
                    f.write(CONFIG_CHANGES_HEADER)
                os.replace(ltmp, CONFIG_CHANGES_LEDGER)
            with open(CONFIG_CHANGES_LEDGER, 'a') as f:
                f.write(f"{int(time.time())}\tSYSTEM\tSELF-UPDATE\t"
                        f"v{APP_VERSION}\t{tag}\n")
            with open(os.path.join(base, ".last_self_update"), 'w') as f:
                f.write(f"{int(time.time())} v{APP_VERSION} -> {tag}\n")
        except Exception as e:
            _log(f"self-update: provenance write failed: {e}")
        _log(f"self-update: v{APP_VERSION} -> {tag} OK ({', '.join(synced)})")
        out = [f"Updated to {tag}.", "",
               "Synced: " + ", ".join(synced), ""]
        if recon_lines:
            out += recon_lines + [""]
        if stack_lines:
            out += stack_lines + [""]
        out += ["Emulator / driver / Sentry still update via",
                "install.sh or a new card image.", "",
                "Restart Pitstop to load the new version."]
        card.stop()
        _Notifier().post("ETK UPDATED", f"{tag} - restart Pitstop",
                         timeout=10000)
        return (True, out)
    except Exception as e:
        _log(f"self-update: apply failed: {e.__class__.__name__}: {e}")
        card.stop()
        _Notifier().post("ETK UPDATE FAILED", e.__class__.__name__[:40],
                         timeout=12000)
        return (False, [
            f"Update failed: {e.__class__.__name__}: {e}", "",
            "Nothing outside the temp area is touched until the download",
            "verifies; if the failure was mid-copy, re-run the update",
            "(or install.sh from the host) to repair."])
    finally:
        card.stop()
        shutil.rmtree(tmp, ignore_errors=True)


# --- the blocking install / uninstall sequences -------------

def _storage_incoherent_msg():
    """Error line-list if RPCS3's games tree (/storage/roms/...) and ETK's
    (/storage/games-internal/...) are on DIFFERENT storage right now — else None.
    RPCS3 reaches its PS3 data through ROCKNIX's config-dir symlinks under
    /storage/roms/bios/rpcs3/, while ETK deploys under /storage/games-internal.
    On a coherent boot they are ONE storage (single-card: both on the boot card;
    UFS+SDGAMES: the rebind binds BOTH to the games card), so the two paths share
    a device. A FOREIGN SD card shadowing /storage/roms puts them on different
    devices (the split-brain) — RPCS3 would read/write a card that isn't your
    games tree. Compare st_dev; can't-tell -> don't block."""
    try:
        if os.stat("/storage/roms").st_dev == os.stat("/storage/games-internal").st_dev:
            return None
    except Exception:
        return None
    return ["Games storage is split across two cards:",
            "  RPCS3 uses /storage/roms, ETK uses /storage/games-internal,",
            "  and they are on different cards right now.",
            "",
            "Remove the extra SD card (or fix the SD rebind) so your games",
            "tree is the only one mounted, then retry."]


# --- RPCS3 config-dir link pre-flight (fresh-rig data-loss guard) ---
# ROCKNIX's /usr/bin/start_rpcs3.sh is what makes RPCS3's config dir point at
# the games tree, and it only runs at GAME LAUNCH:
#
#   FOLDER_LINKS=("dev_flash" "dev_hdd0" "dev_hdd1" "custom_configs")
#   rm -rf  /storage/.config/rpcs3/$F
#   ln -sf  /storage/roms/bios/rpcs3/$F  /storage/.config/rpcs3/$F
#
# Both installers invoke RPCS3_BIN DIRECTLY, so on a rig where no game has
# been launched yet those links do not exist. RPCS3 then creates its VFS tree
# as real directories under /storage/.config/rpcs3/ (VFS: Initialize
# Directories) and installs there — and the first game launch `rm -rf`s the
# lot. Observed live 2026-07-24 on a fresh rig: firmware 4.93 (193 MB) and
# GT HD Concept (706 MB) both stranded in the config tree, one launch away
# from deletion, while Pitstop watched the empty bios tree and called the
# install a failure.
#
# So: make the links exist BEFORE launching RPCS3, and rescue anything already
# stranded. Unlike start_rpcs3.sh we never `rm -rf` real content — we migrate
# it into the games tree first, and if anything cannot be migrated safely we
# leave the directory alone and report rather than risk a byte.
_RPCS3_LINK_FOLDERS = ("dev_flash", "dev_hdd0", "dev_hdd1", "custom_configs")
RPCS3_CFG_DIR = os.environ.get('RPCS3_CFG_DIR', '/storage/.config/rpcs3')
RPCS3_BIOS_DIR = os.environ.get('RPCS3_BIOS_DIR', '/storage/roms/bios/rpcs3')


def _move_entry(s, d):
    """Move `s` to `d` (which must not exist), all-or-nothing.

    os.rename is instant when it works, but it does NOT work here: ROCKNIX
    bind-mounts the games card at /storage/roms, and rename(2) returns EXDEV
    across a MOUNT boundary even when both sides are the same filesystem —
    which they are (st_dev 45826 both, so the storage-coherence check rightly
    passes). Live proof, 2026-07-24: every migration failed with "[Errno 18]
    Invalid cross-device link". So fall back to a real copy — staged under a
    temp name and renamed into place, since that final rename IS within one
    mount and therefore atomic. A copy that dies half-way leaves a .etk-part
    directory, never a partial-looking real one."""
    try:
        os.rename(s, d)
        return
    except OSError:
        pass
    part = d + ".etk-part"
    shutil.rmtree(part, ignore_errors=True)
    try:
        shutil.move(s, part)          # copy across the mount boundary
        os.rename(part, d)            # atomic: same mount
    except Exception:
        shutil.rmtree(part, ignore_errors=True)
        raise


def _merge_move(src, dst):
    """Move every entry of dir `src` into dir `dst`, recursing where both
    sides have a directory of the same name. NEVER overwrites: an entry that
    already exists on the destination side is left in `src` untouched.
    Returns the number of entries that could NOT be moved (0 = src drained)."""
    conflicts = 0
    try:
        entries = os.listdir(src)
    except Exception as e:
        _log(f"merge_move listdir {src}: {e}")
        return 1
    os.makedirs(dst, exist_ok=True)
    for name in entries:
        s = os.path.join(src, name)
        d = os.path.join(dst, name)
        try:
            if not os.path.exists(d):
                _move_entry(s, d)
            elif os.path.isdir(s) and os.path.isdir(d) and \
                    not os.path.islink(s) and not os.path.islink(d):
                conflicts += _merge_move(s, d)
                # Drained subdirectory -> drop the now-empty shell.
                try:
                    os.rmdir(s)
                except OSError:
                    pass
            else:
                # Same name on both sides and not two mergeable dirs. The
                # games tree is authoritative (it is what RPCS3 will read
                # once linked); keep both copies rather than pick a winner.
                conflicts += 1
        except Exception as e:
            _log(f"merge_move {s} -> {d}: {e}")
            conflicts += 1
    return conflicts


def _ensure_rpcs3_storage_links(notify=None):
    """Make RPCS3's config dir resolve to the games tree, the way
    start_rpcs3.sh will. Returns a list of warning lines (empty = all good).
    Fail-soft by contract: a problem here is reported, never fatal — the
    install still runs, it just may land somewhere we then warn about.

    Rescuing an already-stranded tree means copying it across the games-card
    mount boundary (see _move_entry), so a rig with a game already installed
    the wrong side of the link moves real gigabytes here. Pass `notify` so
    that reads as work rather than as a hang."""
    warn = []
    announced = False
    # Only act if ROCKNIX has already seeded the config dir. Creating it
    # ourselves would make start_rpcs3.sh's `if [ ! -d ... ]` skip its
    # `cp -r /usr/config/rpcs3`, leaving the rig with no stock config.yml.
    if not os.path.isdir(RPCS3_CFG_DIR):
        return warn
    for folder in _RPCS3_LINK_FOLDERS:
        src = os.path.join(RPCS3_CFG_DIR, folder)     # what RPCS3 opens
        dst = os.path.join(RPCS3_BIOS_DIR, folder)    # the games tree
        try:
            if os.path.islink(src):
                os.makedirs(dst, exist_ok=True)       # link target must exist
                continue
            if not os.path.exists(src):
                os.makedirs(dst, exist_ok=True)
                os.symlink(dst, src)
                continue
            if not os.path.isdir(src):
                warn.append(f"{src} is a file, not a folder - left alone")
                continue
            # A real directory: rescue its contents into the games tree, then
            # replace it with the link. This is the stranded-install repair.
            if notify is not None and not announced:
                announced = True
                notify.post("TIDYING STORAGE",
                            "Moving game data onto your games card",
                            timeout=15000)
            left = _merge_move(src, dst)
            if left:
                warn.append(f"{folder}: {left} item(s) exist in both trees -")
                warn.append(f"  left in {src}")
                continue
            os.rmdir(src)          # only ever removes a now-EMPTY directory
            os.symlink(dst, src)
        except Exception as e:
            _log(f"rpcs3 link preflight {folder}: {e}")
            warn.append(f"{folder}: could not link ({e.__class__.__name__})")
    return warn


# --- RPCS3 pad binding (device-name drift repair) -----------
# ROCKNIX ships RPCS3 a stock pad config naming `InputPlumber GameController 1`
# — the Xbox-style virtual pad InputPlumber used to expose. It now targets a
# DualSense instead (uhid 054C:0CE6), so on a Flip 2 that name matches NOTHING.
# RPCS3 does not shrug this off: pad_thread.cpp:206 fails the bind and falls
# back to NullPadHandler, i.e. the controller is completely dead in game, and
# the only clue is one line in RPCS3.log. Reported from the field 2026-07-24.
#
# The name RPCS3 wants is "<SDL_GetGamepadName()> <N>" (sdl_pad_handler.cpp:412,
# N = 1-based count of same-named devices). Rather than hard-code a string —
# hard-coding a device name is what broke this in the first place — ask the
# rig's own SDL at run time and write back whatever it reports.
_SDL_NAME_PROBE = r'''
import ctypes, os, sys
os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
sdl = None
for cand in ("libSDL3.so.0", "/usr/lib/libSDL3.so.0", "/usr/lib/libSDL3.so"):
    try:
        sdl = ctypes.CDLL(cand); break
    except OSError:
        pass
if sdl is None:
    sys.exit(2)
sdl.SDL_Init.restype = ctypes.c_bool
sdl.SDL_GetGamepads.restype = ctypes.POINTER(ctypes.c_uint32)
sdl.SDL_GetGamepads.argtypes = [ctypes.POINTER(ctypes.c_int)]
sdl.SDL_OpenGamepad.restype = ctypes.c_void_p
sdl.SDL_OpenGamepad.argtypes = [ctypes.c_uint32]
sdl.SDL_GetGamepadName.restype = ctypes.c_char_p
sdl.SDL_GetGamepadName.argtypes = [ctypes.c_void_p]
if not sdl.SDL_Init(0x2000):          # SDL_INIT_GAMEPAD
    sys.exit(3)
n = ctypes.c_int(0)
ids = sdl.SDL_GetGamepads(ctypes.byref(n))
for i in range(n.value):
    gp = sdl.SDL_OpenGamepad(ids[i])
    nm = sdl.SDL_GetGamepadName(gp) if gp else None
    if nm:
        sys.stdout.write(nm.decode("utf-8", "replace") + "\n")
'''


def _sdl_gamepad_names():
    """Device names RPCS3's SDL pad handler will enumerate, in order — i.e.
    ["DualSense Wireless Controller 1", ...]. [] if SDL can't tell us.

    Runs in a SUBPROCESS on purpose. SDL's DS5 driver opens /dev/hidraw and
    writes feature reports to put the controller into full report mode; doing
    that inside Pitstop would disturb the pad the operator is holding (Pitstop
    reads the same device over raw evdev). A child process hands every bit of
    that state back to the kernel when it exits."""
    try:
        r = subprocess.run([sys.executable, "-c", _SDL_NAME_PROBE],
                           capture_output=True, text=True, timeout=20)
    except Exception as e:
        _log(f"sdl gamepad probe failed: {e}")
        return []
    if r.returncode != 0:
        _log(f"sdl gamepad probe rc={r.returncode}: {(r.stderr or '')[:120]}")
        return []
    seen = {}
    out = []
    for raw in r.stdout.splitlines():
        nm = raw.strip()
        if not nm:
            continue
        seen[nm] = seen.get(nm, 0) + 1          # RPCS3's same-name counter
        out.append(f"{nm} {seen[nm]}")
    return out


def _pad_player1(keys):
    """Values of `keys` from Player 1's block in RPCS3_PAD_CONFIG.
    Player 1 is the FIRST top-level section; scanning stops at the next
    column-0 header so the Null pads 2-7 are never read (the trigger-cal
    screen's FIX 5 section gate, same idiom)."""
    got = {k: None for k in keys}
    try:
        with open(RPCS3_PAD_CONFIG) as f:
            lines = f.readlines()
    except OSError:
        return got
    in_p1 = False
    for ln in lines:
        if ln and ln[0] not in " \t" and ln.rstrip().endswith(":"):
            if in_p1:
                break
            in_p1 = True
            continue
        if not in_p1:
            continue
        s = ln.strip()
        for k in keys:
            if s.startswith(k + ":"):
                got[k] = s.split(":", 1)[1].strip().strip('"')
    return got


def _pad_write_device(name):
    """Rewrite ONLY Player 1's `Device:` line, preserving its indentation and
    every other line in the file — the operator's trigger calibration, dead
    zones and button map all live here. Atomic tmp+replace (H2), verified by
    read-back. Returns True on success."""
    try:
        with open(RPCS3_PAD_CONFIG) as f:
            lines = f.readlines()
    except OSError as e:
        _log(f"pad config read failed: {e}")
        return False
    out, in_p1, done = [], False, False
    for ln in lines:
        if ln and ln[0] not in " \t" and ln.rstrip().endswith(":"):
            if in_p1:
                in_p1 = False       # past Player 1; copy the rest verbatim
            elif not done:
                in_p1 = True
            out.append(ln)
            continue
        if in_p1 and not done and ln.strip().startswith("Device:"):
            indent = ln[:len(ln) - len(ln.lstrip())]
            out.append(f"{indent}Device: {name}\n")
            done = True
            continue
        out.append(ln)
    if not done:
        _log("pad config: no Device: line in the Player 1 block")
        return False
    try:
        tmp = RPCS3_PAD_CONFIG + ".etk.tmp"
        with open(tmp, "w") as f:
            f.writelines(out)
        os.replace(tmp, RPCS3_PAD_CONFIG)
    except Exception as e:
        _log(f"pad config write failed: {e}")
        return False
    return _pad_player1(["Device"]).get("Device") == name


def _ensure_pad_binding(notify=None):
    """Point RPCS3's Player 1 at a controller that actually exists.

    Returns a list of report lines (empty = nothing to say). Fail-soft
    throughout: this must never block an install, and it never touches a
    config whose device is already valid."""
    if not PAD_BIND_ENABLED:
        return []
    cur = _pad_player1(["Handler", "Device"])
    handler, device = cur.get("Handler"), cur.get("Device")
    if not handler:
        return []                                  # no pad config yet
    if str(handler).strip().upper() != "SDL":
        # Only the SDL handler uses the "<SDL name> <N>" scheme. An operator
        # who has deliberately moved to Evdev/DualSense owns their binding.
        return []
    if _rpcs3_running():
        return []                                  # RPCS3 rewrites this on exit
    names = _sdl_gamepad_names()
    if not names:
        # Can't see the pad (none attached, or no SDL). Say nothing unless the
        # config is also obviously stale — we have no better name to offer.
        return []
    if device in names:
        return []                                  # already correct
    target = names[0]
    ok = _pad_write_device(target)
    _log(f"pad binding: {device!r} -> {target!r} ok={ok}")
    if not ok:
        return ["controller: could NOT update the RPCS3 pad config",
                f"  it still points at {device or '(unset)'}"]
    if notify is not None:
        notify.post("CONTROLLER CONFIGURED",
                    target.rsplit(' ', 1)[0][:40], timeout=10000)
    return [f"controller : {target}",
            f"  was      : {device or '(unset)'}  (no such device)"]


def _rpcs3_resolved(path, fallback):
    """Resolve one of RPCS3's config-dir paths to where it ACTUALLY lands
    (following the ROCKNIX symlink). Falls back to the games-tree constant if
    RPCS3 has no config dir at all. Works on paths that don't exist yet —
    realpath resolves as far as it can."""
    try:
        if os.path.isdir(RPCS3_CFG_DIR):
            return os.path.realpath(path)
    except Exception:
        pass
    return fallback


# --- RPCS3 log capture (shared by both installers) ----------
# RPCS3 starts a FRESH RPCS3.log on every launch: it gzips the previous one to
# RPCS3.log.gz, then rewrites the original IN PLACE — same inode, no append
# (util/logs.cpp:476, `m_fout2.open(name + ".gz", fs::rewrite)`). So the live
# log is always exactly one run's worth, and the only question is whether that
# run is OURS. That is a question about TIME, so answer it with mtime.
#
# Do NOT try to locate a byte offset into the log. 0.8.1 shipped a version that
# marked (size, inode) before launch and read an unchanged size as "RPCS3 wrote
# nothing" — but re-running the SAME package writes a byte-IDENTICAL log, so
# the guard fired on a completely successful install and reported failure
# (live, 2026-07-24: two runs of the same 722 MB package both produced exactly
# 9608 bytes, and the second was declared "RPCS3 exited without confirming").

def _rpcs3_log_mark():
    """Wall-clock stamp, taken immediately BEFORE launching RPCS3."""
    return time.time()


def _rpcs3_log_since(mark, limit=262144):
    """This run's RPCS3 log, or "" if RPCS3 never wrote one."""
    try:
        # 2 s of slack for coarse filesystem timestamp granularity.
        if os.stat(RPCS3_LOG).st_mtime < mark - 2:
            return ""
        with open(RPCS3_LOG, 'r', errors='ignore') as f:
            return f.read()[-limit:]
    except Exception:
        return ""


# RPCS3's per-package verdict lines (main_window.cpp:1201/1208/1213/1219 and
# :1041/:1320/:1349). The tuple form carries the title id, human title and
# version straight out of the package's own PARAM.SFO.
#
# It is NOT always where the package actually landed. Disc-to-PKG conversions
# keep the DISC serial in PARAM.SFO (TITLE_ID) while RPCS3 extracts to the
# package's CONTENT id — e.g. Demon's Souls installed 2026-08-05 reported
# title_id=BLUS30443 while every "Created file" line wrote to .../game/NPUB30910
# (and its .rap licence is keyed NPUB30910 too). Trusting the tuple alone left
# a complete 8 GB install with no launcher, no licence and no config. So we
# also scrape the directory RPCS3 says it wrote, and prefer it when the two
# disagree — the extracted path is ground truth for everything downstream
# (.psn, exdata, per-game config, vault keying).
_PKG_VERDICT_RE = re.compile(
    r'(?P<verb>Successfully installed|Failed to install|Partially installed'
    r'|Aborted installation of)\s+(?P<path>.+?)\s+'
    r'\(title_id=(?P<tid>[^,]*),\s*title=(?P<title>.*?),\s*'
    r'version=(?P<ver>[^)]*)\)\.')
# "PKG: Created file <dev_hdd0 root>/game/<ID>/..." — the id RPCS3 actually
# extracted under. Used only as a fallback when the verdict tuple's id has no
# game folder (see the disc-to-PKG note above).
_PKG_CREATED_ID_RE = re.compile(r'PKG: Created file .*?/game/(?P<tid>[A-Z0-9_\-]{4,16})/')
# Bare (no-tuple) forms. "Cannot install <path>." is specifically the
# app_version error: an update PKG whose base-game version doesn't match what
# is installed. In GUI mode that becomes a QMessageBox spelling out expected
# vs found; headless only gets the path, so we supply the explanation.
_PKG_VERSION_ERR_RE = re.compile(r'Cannot install (?!invalid package)(?P<path>.+?)\.\s*$',
                                 re.MULTILINE)
_PKG_INVALID_RE = re.compile(r"Cannot install invalid package: '(?P<path>[^']*)'")
# The bare failure: when extraction itself fails, main_window.cpp:1349 logs
# only this (the per-package tuple forms are written on the SUCCESS branch).
# All three are matched on exact path equality, so the tuple lines — which this
# pattern could otherwise swallow whole — never come back with a matching path.
_PKG_FAILED_RE = re.compile(r'Failed to install (?P<path>.+?)\.\s*$', re.MULTILINE)


def _pkg_install_timeout(pkg_path):
    """Wall-clock budget for one extraction, scaled to package size. The old
    fixed 600 s cap was smaller than a big title needs (GT5 is 19.4 GB) while
    still being a 10-minute stall on a small one. Measured on the reference
    rig: ~20 MB/s; budget a pessimistic 3 MB/s plus 300 s of startup slack."""
    try:
        mb = os.path.getsize(pkg_path) / (1024.0 * 1024.0)
    except Exception:
        mb = 0
    return int(min(7200, max(900, 300 + mb / 3.0)))


def _run_install(pkg_path, rap_path, notify):
    """Blocking HEADLESS install of one staged .pkg — the .pup path's twin.

    `rpcs3 --headless --installpkg <pkg>` extracts with no window and no
    prompts, then self-exits (rpcs3.cpp:1218-1223). Process exit is therefore
    the completion signal and RPCS3's own log line is the verdict; Pitstop
    keeps its spinner up throughout. Returns (ok, [result lines]). Runs on the
    spinner worker thread, so it MUST NOT touch curses.

    `rap_path` accepts a single path, None, or a list (every staged licence is
    copied — they are keyed by content id, so an extra one is harmless and a
    missing one is not)."""
    raps = ([rap_path] if isinstance(rap_path, str)
            else list(rap_path or []))

    if _rpcs3_running():
        return False, ["RPCS3 is already running.",
                       "Close the game first, then retry."]

    # Pre-flight, in order: refuse a split-brain; make RPCS3's config dir
    # resolve to the games tree (or the install lands somewhere the first game
    # launch deletes); then provision the game dir at the path RPCS3 actually
    # opens, since a freshly-flashed card has no bios/rpcs3 tree at all.
    incoherent = _storage_incoherent_msg()
    if incoherent:
        return False, incoherent
    link_warn = _ensure_rpcs3_storage_links(notify)
    game_real = _rpcs3_resolved(RPCS3_CFG_GAME_DIR, RPCS3_GAME_DIR)
    try:
        os.makedirs(game_real, exist_ok=True)
    except Exception as e:
        return False, ["Could not prepare RPCS3 game storage:",
                       f"  {game_real}",
                       f"  {e.__class__.__name__}: {str(e)[:44]}",
                       "",
                       "Is your games card inserted, writable and not full?"]

    # Install lock — the Sentry stays parked in IDLE while we drive RPCS3
    # so no phantom telemetry session fires. Clear any stale lock first
    # (we own it exclusively; installs are idle-time only).
    try:
        os.makedirs(SHM_DIR, exist_ok=True)
        open(ETK_INSTALL_LOCK, 'w').close()
    except Exception as e:
        _log(f"install lock write failed: {e}")

    name = os.path.basename(pkg_path)
    header_id = _pkg_title_id(pkg_path)          # PKG-header ID, as a fallback
    mark = _rpcs3_log_mark()

    def out_lines(lines):
        """Attach any storage-layout warning to a result. Reported on FAILURE
        as well as success — a stranded tree is exactly what a reader needs to
        know when an install has just gone wrong."""
        if not link_warn:
            return lines
        return lines + ["", "NOTE - RPCS3 storage layout:"] + \
            [f"  {ln}" for ln in link_warn]

    proc = None
    card = _ProgressCard("INSTALLING", name[:30]).start()
    try:
        proc = subprocess.Popen(
            [RPCS3_BIN, "--headless", "--installpkg", pkg_path],
            env=_tools_env(),
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            start_new_session=True)
        budget = _pkg_install_timeout(pkg_path)
        try:
            out = proc.communicate(timeout=budget)[0]
            out = (out or b"").decode('utf-8', 'ignore')
        except subprocess.TimeoutExpired:
            _kill_installer_rpcs3()
            return False, out_lines(
                [f"Install timed out after {budget // 60} minutes.",
                 "RPCS3 may be wedged - reboot and retry.",
                 "Staged files were kept."])

        # VERDICT FROM THE LOG, never from the filesystem. Note we do NOT
        # trust the exit code: the headless path returns 0 from main() but
        # then trips an ensure() in ~manual_typemap during static teardown and
        # dies on a signal (rc 143 observed on-rig 2026-07-24) AFTER a fully
        # successful install. The .pup path can lean on rc==0; this one can't.
        blob = out + "\n" + _rpcs3_log_since(mark)
        ours = [m for m in _PKG_VERDICT_RE.finditer(blob)
                if m.group('path') == pkg_path]
        good = [m for m in ours if m.group('verb') == 'Successfully installed']

        if not good:
            def mine(rx):
                return any(m.group('path') == pkg_path for m in rx.finditer(blob))

            if mine(_PKG_VERSION_ERR_RE):
                notify.post("INSTALL FAILED",
                            "Update needs a different game version",
                            timeout=12000)
                return False, out_lines([
                    "This package could NOT be installed.",
                    "",
                    "It is an UPDATE, and it does not match the version of",
                    "the game you have installed (or the base game is not",
                    "installed at all).",
                    "",
                    "Install the base game first, or get the update that",
                    "matches it. Staged files were kept."])
            if mine(_PKG_INVALID_RE):
                notify.post("INSTALL FAILED", "Package unreadable",
                            timeout=12000)
                return False, out_lines([
                    "RPCS3 could not read this package.",
                    "",
                    "The .pkg is corrupt or incomplete - re-copy it",
                    "to the drop folder and try again.",
                    "Staged files were kept."])
            if mine(_PKG_FAILED_RE):
                notify.post("INSTALL FAILED", "Extraction failed",
                            timeout=12000)
                return False, out_lines([
                    "RPCS3 could not finish unpacking this package.",
                    "",
                    "Usually the .pkg copied over incompletely, or the card",
                    "is full or failing. Check free space, re-copy the file",
                    "and try again. Staged files were kept."])
            bad = ours[0].group('verb').lower() if ours else None
            reason = (f"RPCS3 reported: {bad}" if bad
                      else "RPCS3 exited without confirming the install.")
            _log(f"pkg install failed rc={proc.returncode}: {reason}")
            notify.post("INSTALL FAILED", reason[:40], timeout=12000)
            return False, out_lines(["Install did NOT complete.",
                                     f"  {reason}",
                                     "",
                                     "Staged files were kept so you can retry."])

        v = good[0]
        new_id = (v.group('tid').strip() or header_id or "").strip()
        human = v.group('title').strip()
        version = v.group('ver').strip()
        if not new_id:
            # Log said success but named no title id — nothing downstream
            # (.psn, config, vault) can be keyed. Report honestly.
            return False, out_lines([
                "The package installed, but RPCS3 did not report",
                "a title ID for it, so the game launcher could not",
                "be created. Staged files were kept."])
        game_dir = os.path.join(game_real, new_id)
        if not os.path.isdir(game_dir):
            # Verdict id has no folder — fall back to the id RPCS3 logged
            # writing to (disc-to-PKG conversions report the disc serial but
            # extract under the content id).
            for m in _PKG_CREATED_ID_RE.finditer(blob):
                cand = m.group('tid')
                if cand != new_id and os.path.isdir(os.path.join(game_real, cand)):
                    _log(f"pkg install: verdict id {new_id} has no folder; "
                         f"using extracted id {cand}")
                    new_id, game_dir = cand, os.path.join(game_real, cand)
                    break
        if not human:
            human = _sfo_title(game_dir) or ""
        human = human or new_id
        if not os.path.isdir(game_dir):
            return False, out_lines([
                f"RPCS3 reported {human} installed, but its game",
                f"folder is missing:  {new_id}",
                "",
                "Staged files were kept so you can retry."])

        rap_done = "none staged"
        if raps:
            exdata = _rpcs3_resolved(RPCS3_CFG_EXDATA_DIR, RPCS3_EXDATA_DIR)
            copied = 0
            for r in raps:
                try:
                    os.makedirs(exdata, exist_ok=True)
                    shutil.copyfile(r, os.path.join(exdata, os.path.basename(r)))
                    copied += 1
                except Exception as e:
                    _log(f"rap copy failed for {r}: {e}")
            rap_done = (f"{copied} copied to exdata" if copied
                        else "COPY FAILED")

        psn_name = _write_psn(new_id, human)
        mh_ok = _enable_mangohud(psn_name)
        cfg_status = _deploy_template_config(new_id)

        # Delete staged files — success path only. A failed install above
        # returns early and leaves them untouched for a retry. Also sweep
        # macOS AppleDouble / .DS_Store cruft so the drop folder is clean
        # for the next game: the common workflow is dropping the .pkg over
        # SMB from a Mac Finder, which litters the folder with '._' files
        # (Rocknix even ships a "Remove ._ Files" Tools utility for this).
        cleanup = [pkg_path] + raps
        try:
            for entry in os.listdir(PKG_STAGING_DIR):
                if entry.startswith('.'):
                    cleanup.append(os.path.join(PKG_STAGING_DIR, entry))
        except Exception:
            pass
        for staged in cleanup:
            try:
                os.remove(staged)
            except Exception as e:
                _log(f"staging cleanup failed for {staged}: {e}")

        # Card down, then the verdict — ES's own order. The gamelist rescan is
        # queued here rather than asked of the operator: it lands on the first
        # ES frame after Pitstop exits, so the game is simply there.
        card.stop()
        notify.post("INSTALL COMPLETE", human[:40], timeout=10000)
        _es_reload_gamelists()
        return True, out_lines([
            f"INSTALLED:  {human}",
            f"  title id   : {new_id}" + (f"  (v{version})" if version else ""),
            f"  licence    : {rap_done}",
            f"  launcher   : {psn_name}",
            f"  mangohud   : {'enabled' if mh_ok else 'FAILED - enable manually'}",
            f"  etk config : {cfg_status}",
        ]) + ["",
              "Your library refreshes by itself when you leave the Pitstop."]
    except Exception as e:
        _log(f"install flow error: {e}\n{traceback.format_exc()}")
        return False, out_lines(["Install error:",
                                 f"  {e.__class__.__name__}: {str(e)[:48]}"])
    finally:
        card.stop()
        if proc is not None and proc.poll() is None:
            _kill_installer_rpcs3()
        try:
            os.remove(ETK_INSTALL_LOCK)
        except Exception:
            pass


def _run_uninstall(game, notify):
    """Blocking uninstall of one game (a dict from _list_psn_games).
    Removes artifacts + RPCS3 caches; preserves savedata and the ETK
    shader vault. Returns (ok, [result lines])."""
    tid = game.get("title_id") or ""
    name = game.get("name", "?")

    if not re.match(r'^[A-Z]{4}[0-9]{5}$', tid):
        # Orphan .psn (no valid title ID) — just remove the launcher file.
        try:
            os.remove(game["psn"])
            return True, [f"Removed orphan launcher: {name}",
                          "(its .psn held no valid title ID)"]
        except Exception as e:
            return False, [f"Could not remove launcher: {e}"]

    if _rpcs3_running():
        return False, ["RPCS3 is running - close the game first."]

    # Cover BOTH the games tree and whatever RPCS3's config dir resolves to.
    # Once the ROCKNIX link exists these are the same path (dedup below), but a
    # rig that installed before the link was made has the game in the config
    # tree — uninstall must still find it there. See _ensure_rpcs3_storage_links.
    game_dirs = {RPCS3_GAME_DIR, _rpcs3_resolved(RPCS3_CFG_GAME_DIR, RPCS3_GAME_DIR)}
    exdata_dirs = {RPCS3_EXDATA_DIR,
                   _rpcs3_resolved(RPCS3_CFG_EXDATA_DIR, RPCS3_EXDATA_DIR)}
    # RPCS3's own caches for this title, resolved by LISTING the roots rather
    # than by guessing their names. The literal f"{tid}_{tid}" that used to sit
    # here is the same wrong-path assumption the Shaders & Caches screen was
    # rebuilt to remove: RPCS3 has keyed these by bare serial and by suffixed
    # forms across versions, so an uninstall could leave the whole hdd1 cache
    # of a game it claimed to have removed. One resolver, both callers.
    dir_targets = [os.path.join(g, tid) for g in sorted(game_dirs)] + \
        _cache_dirs_for_id(tid)
    file_targets = [game["psn"]]
    for ex in sorted(exdata_dirs):
        try:
            for entry in os.listdir(ex):
                if tid in entry and entry.lower().endswith('.rap'):
                    file_targets.append(os.path.join(ex, entry))
        except Exception:
            pass

    freed = sum(_dir_size(d) for d in dir_targets if os.path.isdir(d))
    removed = 0
    for d in dir_targets:
        if os.path.isdir(d):
            try:
                shutil.rmtree(d)
                removed += 1
            except Exception as e:
                _log(f"uninstall rmtree {d}: {e}")
    for f in file_targets:
        if os.path.isfile(f):
            try:
                os.remove(f)
                removed += 1
            except Exception as e:
                _log(f"uninstall rm {f}: {e}")

    mb = freed // (1024 * 1024)
    notify.post("GAME REMOVED", f"{name[:28]} - {mb} MB freed", timeout=10000)
    _es_reload_gamelists()
    return True, [
        f"UNINSTALLED:  {name}",
        f"  title id : {tid}",
        f"  removed  : {removed} items, {mb} MB freed",
        "  kept     : your save data + ETK shader vault",
        "",
        "Your library refreshes by itself when you leave the Pitstop.",
    ]


# === TOOLS TAB — PS3 FIRMWARE INSTALLER (headless) ===
# Firmware installs through RPCS3's NATIVE headless CLI:
# `rpcs3 --headless --installfw`. In headless mode RPCS3 builds a non-GUI
# application, so main_window::InstallPup is called with a null main window and
# EVERY prompt is skipped (the confirm, the "old firmware" and "already
# installed / overwrite" questions, the progress dialog and the error popups
# are all gated on `mw != nullptr`). It installs to dev_flash, logs
# "Successfully installed PS3 firmware version X" and self-exits (return 0) —
# so no window polling and no uinput are needed here. The .pup is KEPT
# (firmware is a one-time, reusable, system-wide asset). (--no-gui is a
# DIFFERENT flag that RPCS3 explicitly refuses for installs; it must be
# --headless.)
#
# This was the model; as of 0.8.1 the PKG installer above works the same way.
# The one behavioural difference is the exit code: --installfw exits 0 cleanly,
# while --installpkg trips a teardown ensure() and dies on a signal AFTER a
# successful install — so only this path may use rc==0 as corroboration.

def _scan_firmware():
    """Return sorted absolute paths of .pup files in the firmware drop folder.
    Dotfiles are skipped (a macOS copy litters '._PS3UPDAT.PUP' AppleDouble
    siblings that would otherwise read as a second firmware file)."""
    pups = []
    try:
        for entry in sorted(os.listdir(FIRMWARE_DROP_DIR)):
            if entry.startswith('.'):
                continue
            full = os.path.join(FIRMWARE_DROP_DIR, entry)
            if os.path.isfile(full) and entry.lower().endswith('.pup'):
                pups.append(full)
    except FileNotFoundError:
        pass
    except Exception as e:
        _log(f"firmware scan failed: {e}")
    return pups


def _installed_fw_version():
    """Best-effort current PS3 firmware version from dev_flash/vsh/etc/version.txt.
    Mirrors RPCS3's utils::get_firmware_version parse: the field between the
    first two ':' with leading/trailing zeros trimmed (e.g. '04.8900' -> '4.89').
    Returns the version string, or None if no firmware is installed / unreadable —
    it is only a confirm-screen hint, so any doubt yields None."""
    try:
        with open(RPCS3_FW_VERSION_FILE) as f:
            raw = f.read()
    except Exception:
        return None
    try:
        a = raw.find(':')
        if a < 0:
            return None
        b = raw.find(':', a + 1)
        if b < 0:
            return None
        ver = raw[a + 1:b].strip().lstrip('0')
        if ver.startswith('.'):
            ver = '0' + ver
        if '.' in ver:
            ver = ver.rstrip('0').rstrip('.')
        return ver or None
    except Exception:
        return None


def _run_install_fw(pup_path, notify, _progress=None):
    """Blocking headless install of one staged PS3 firmware .pup. Runs
    `rpcs3 --headless --installfw <pup>` — no GUI dialog, no uinput, no sway
    juggling (see the section header). RPCS3 self-exits when done; we confirm
    from its log tail (+ dev_flash version.txt for the reported version). On
    success the .pup is KEPT. Returns (ok, [result lines]). Runs on the spinner
    worker thread, so it MUST NOT touch curses."""
    if _rpcs3_running():
        return False, ["RPCS3 is already running.",
                       "Close the game first, then retry."]

    # Pre-flight. First refuse if storage is split across two cards (else we'd
    # provision + install onto a foreign card that isn't your games tree).
    incoherent = _storage_incoherent_msg()
    if incoherent:
        return False, incoherent
    # Then make RPCS3's config dir resolve to the games tree. That link is
    # start_rpcs3.sh's job and it only runs at GAME LAUNCH, so on a rig that
    # has never launched one, firmware installed here lands in the config tree
    # and the first launch `rm -rf`s it (see the pre-flight's header).
    link_warn = _ensure_rpcs3_storage_links(notify)
    # Firmware install is the "set this rig up for PS3" moment, so it is also
    # where the controller gets bound. ROCKNIX's stock RPCS3 pad config names a
    # virtual device that no longer exists, which leaves RPCS3 on NullPadHandler
    # and the pad dead in game with no on-screen clue (field report 2026-07-24).
    pad_note = _ensure_pad_binding(notify)
    # Then SELF-PROVISION RPCS3's dev_flash. RPCS3 resolves dev_flash through its
    # config dir (/storage/.config/rpcs3/dev_flash -> the games tree) and statfs's
    # it for free space BEFORE creating it — so on a freshly-flashed card, where
    # the whole bios/rpcs3 tree is still absent, RPCS3 fails with a cryptic
    # "Couldn't retrieve available disk space". Create the tree ourselves at
    # EXACTLY the path RPCS3 resolves (realpath follows the symlink) so firmware
    # lands where RPCS3 reads it. Fail only if the storage root is read-only/full.
    df_real = _rpcs3_resolved(RPCS3_DEV_FLASH, RPCS3_DEV_FLASH)
    try:
        os.makedirs(df_real, exist_ok=True)
    except Exception as e:
        return False, ["Could not prepare RPCS3 firmware storage:",
                       f"  {df_real}",
                       f"  {e.__class__.__name__}: {str(e)[:44]}",
                       "",
                       "Is your games card inserted, writable and not full?"]

    # Install lock — park the Sentry in IDLE so no phantom telemetry session
    # fires while we drive RPCS3 (same contract as the PKG installer).
    try:
        os.makedirs(SHM_DIR, exist_ok=True)
        open(ETK_INSTALL_LOCK, 'w').close()
    except Exception as e:
        _log(f"fw install lock write failed: {e}")

    name = os.path.basename(pup_path)
    prev_ver = _installed_fw_version()
    # Snapshot the log identity up front so we read only THIS run's output
    # (RPCS3 rotates RPCS3.log on launch — see _rpcs3_log_mark).
    mark = _rpcs3_log_mark()

    proc = None
    card = _ProgressCard("INSTALLING FIRMWARE", name[:30]).start()
    try:
        proc = subprocess.Popen(
            [RPCS3_BIN, "--headless", "--installfw", pup_path],
            env=_tools_env(),
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            start_new_session=True)
        try:
            out = proc.communicate(timeout=420)[0]
            out = (out or b"").decode('utf-8', 'ignore')
        except subprocess.TimeoutExpired:
            _kill_installer_rpcs3()
            return False, ["Firmware install timed out (7 min).",
                           "RPCS3 may be wedged - reboot and retry.",
                           f"The {name} file was kept."]

        blob = out + "\n" + _rpcs3_log_since(mark)

        new_ver = _installed_fw_version()
        ok_m = re.search(
            r'Successfully installed PS3 firmware version ([0-9.]+)', blob)
        err_m = re.search(r'Error while installing firmware:\s*(.+)', blob)

        # Success = RPCS3 logged it, OR a clean exit that left firmware present
        # with no error line (covers a log we couldn't read).
        if ok_m or (proc.returncode == 0 and new_ver and not err_m):
            ver = (ok_m.group(1) if ok_m else new_ver) or "?"
            card.stop()
            notify.post("FIRMWARE INSTALLED",
                        f"PS3 firmware {ver} - games can now boot",
                        timeout=10000)
            lines = [f"INSTALLED:  PS3 firmware {ver}",
                     f"  source : {name}  (kept in firmware_drop/)"]
            if prev_ver and prev_ver != ver:
                lines.append(f"  note   : replaced firmware {prev_ver}")
            if pad_note:
                lines += ["", "Also set up:"] + [f"  {ln}" for ln in pad_note]
            if link_warn:
                lines += ["", "NOTE - RPCS3 storage layout:"] + \
                         [f"  {ln}" for ln in link_warn]
            lines += ["",
                      "Firmware is system-wide - you only install it once.",
                      "Commercial PS3 games can now boot in RPCS3."]
            return True, lines

        # Failure — surface RPCS3's own reason if we captured one.
        reason = (err_m.group(1).strip()[:56] if err_m
                  else "RPCS3 exited without confirming the install.")
        _log(f"fw install failed rc={proc.returncode}: {reason}")
        notify.post("FIRMWARE INSTALL FAILED", reason[:40], timeout=12000)
        return False, ["Firmware install did NOT complete.",
                       f"  {reason}",
                       "",
                       f"The {name} file was kept so you can retry.",
                       "Re-download PS3UPDAT.PUP from Sony if this repeats."]
    except Exception as e:
        _log(f"fw install flow error: {e}\n{traceback.format_exc()}")
        return False, ["Firmware install error:",
                       f"  {e.__class__.__name__}: {str(e)[:48]}"]
    finally:
        card.stop()
        if proc is not None and proc.poll() is None:
            _kill_installer_rpcs3()
        try:
            os.remove(ETK_INSTALL_LOCK)
        except Exception:
            pass


# === TOOLS TAB — MANAGE SHADERS & CACHES (one screen) ===
# TWO different caches live on this rig and the screen must never blur them:
#
#   RPCS3's OWN runtime caches — the emulator's compiled PPU/SPU objects and
#       its shader/pipeline cache under RPCS3_RUNTIME_CACHE, plus the
#       game-managed HDD cache under RPCS3_HDD1_CACHE. DISPOSABLE: RPCS3
#       rebuilds them at the next launch (slow first load, stuttery first laps).
#   The ETK Turnip shader VAULT — our BANKED asset under VAULT_BASE. A cache
#       clear NEVER touches it. Its only action here is the stale sweep, which
#       deletes only what the last Mesa rebuild orphaned (vault_sweep.sh, the
#       ONE sweep engine — this screen is a front-end, never a second sweeper).
#
# WHY THE REBUILD (0.8.6 screen, operator verdict "doesn't render / drifted
# out"): the body flowed 4 action rows + hints downward while reserving only 8
# lines from `h`, but _draw() paints _draw_footer AFTER the tab body and the
# footer owns h-3 (rule) and h-2 (hint). The last usable body row is h-4, so the
# old layout over-committed by 3-4 rows: on a full vault the Clear-cache row was
# drawn and then ERASED by the footer every frame, and the "CONFIRM: select"
# hint fell off the screen entirely. Hence: no graph, explicit labels, and
# _cache_layout, which sheds decoration rather than overrunning the footer.
#
# Everything here is plain ASCII. Pitstop never calls locale.setlocale, so a
# non-ASCII glyph is encoded against the C locale's ASCII codeset and raises
# UnicodeEncodeError — which is NOT curses.error and so walks straight through
# every `except curses.error` in the draw path. The 0.8.6 screen was the only
# one in the app carrying U+2039/U+2014/U+2026.

# Cursor order. Two RPCS3-cache clears with EXPLICIT scope in the label (the
# 0.8.6 scope-toggle row is retired: a mode you have to remember is the wrong
# control for an irreversible delete), one vault action, then Back.
_CACHE_ROWS = ("clear_cur", "clear_all", "sweep", "back")

# The refusal, verbatim, for the toast. Kept as a constant because the gate is
# checked twice (at select, and again inside the op) and both must say it.
_CACHE_BUSY_MSG = "RPCS3 IS RUNNING - close the game or wait for the install"

# Why Sweep is unavailable. Each needs a DIFFERENT operator fix, so they never
# collapse into one "no boundary" (conflating them once hid a missing-deploy
# bug for a release). Kept under ~50 cols: the panel is 60 wide.
_CACHE_SWEEP_NOTE = {
    "no_boundary": "Sweep needs a driver-update boundary first.",
    "engine":      "Sweep engine missing - re-run install.sh.",
    "error":       "Sweep unavailable - see the ETK log.",
}
# The long form, shown when the operator SELECTS an unavailable Sweep. Each
# reason has a different fix, and "no boundary" is not a fault at all.
_CACHE_SWEEP_WHY = {
    "no_boundary": [
        "Nothing is stale yet.",
        "",
        "Shaders only go stale when the graphics driver",
        "is rebuilt. Sweep becomes available after your",
        "next ROCKNIX update."],
    "engine": [
        "The sweep engine is not on this device.",
        "",
        "tools/vault_sweep.sh was not deployed.",
        "Re-run install.sh from your computer to",
        "push it, then try again."],
    "error": [
        "The sweep engine returned an error.",
        "",
        "Check the ETK Pitstop log on the device,",
        "then re-run install.sh if it persists."],
}


def _vault_game_ids():
    """GAMEIDs with a vault under VAULT_BASE (valid PSN-id shape + shaders dir)."""
    out = []
    try:
        for name in sorted(os.listdir(VAULT_BASE)):
            if re.match(r'^[A-Z]{4}[0-9]{5}$', name) and \
               os.path.isdir(os.path.join(VAULT_BASE, name, "shaders")):
                out.append(name)
    except Exception:
        pass
    return out


def _resolve_current_vault_id(game_ids):
    """Which game the 'Current' scope targets: the resolved TARGET_ID if it has
    a vault, else the last-played id, else TARGET_ID (may have no vault -> 0)."""
    if TARGET_ID in game_ids:
        return TARGET_ID
    try:
        with open(RECENT_ID_FILE) as f:
            rid = f.read().strip()
        if rid in game_ids:
            return rid
    except Exception:
        pass
    return TARGET_ID


def _du_kb(path):
    """BusyBox-safe dir size in KB (du -ks). 0 on absence/failure."""
    try:
        r = subprocess.run(["du", "-k", "-s", path],
                           capture_output=True, text=True, timeout=180)
        parts = r.stdout.split()
        return int(parts[0]) if r.returncode == 0 and parts else 0
    except Exception:
        return 0


def _du_mb(*paths):
    """Combined size of `paths` in MB, or None when it is genuinely UNKNOWN.

    ONE `du -k -s a b c` for the whole set, not one per path: the caller may
    hold every cache directory of a title, and a du-per-directory turns an
    advisory number into an unbounded stall behind the spinner (each carries a
    180 s timeout of its own). BusyBox du takes multiple operands and prints one
    "<kb>\tpath" line each, so the batch costs exactly one process.

    An ABSENT path contributes 0 and is dropped before the call: there is
    nothing there to free, and a "?" would read as "the scan broke" when the
    truth is "already clean". No paths at all is therefore 0, not None. Only a
    du that ran and failed (or timed out) yields None -> the screen shows "?"
    and still offers the action, because sizes here are advisory."""
    live = [p for p in paths if os.path.isdir(p)]
    if not live:
        return 0
    try:
        r = subprocess.run(["du", "-k", "-s"] + live,
                           capture_output=True, text=True, timeout=180)
        if r.returncode != 0:
            return None
        total = 0
        seen = 0
        for ln in r.stdout.splitlines():
            parts = ln.split(None, 1)
            if not parts:
                continue
            try:
                total += int(parts[0])
                seen += 1
            except ValueError:
                continue
        # A short read means du skipped an operand; the number would understate
        # the delete, and understating a delete is the one thing it must not do.
        return total // 1024 if seen == len(live) else None
    except Exception:
        return None


def _cache_dirs_for_id(gid, roots=None):
    """Every direct child of the RPCS3 cache roots that belongs to title `gid`.

    RPCS3 has keyed these by the bare serial AND by "<serial>_<suffix>" across
    versions and packaging models (the 0.8.6 code hardcoded one literal,
    "<id>_<id>", so a per-game clear could silently free nothing under
    dev_hdd1). Matching is ANCHORED: the name is the id, or the id followed by a
    separator — never a bare prefix, so a folder called "NPEA00050x" can never
    be swept in with NPEA00050. Serials are fixed-width, so two distinct titles
    cannot alias here."""
    out = []
    for root in (roots if roots is not None
                 else (RPCS3_RUNTIME_CACHE, RPCS3_HDD1_CACHE)):
        try:
            names = sorted(os.listdir(root))
        except OSError:
            continue                     # root absent = nothing cached yet
        for name in names:
            if name != gid and not name.startswith((gid + "_", gid + "-")):
                continue
            p = os.path.join(root, name)
            if os.path.isdir(p):
                out.append(p)
    return out


def _sweep_porcelain():
    """vault_sweep.sh --all-games --porcelain (DRY-RUN, read-only). Returns
    ({gid: {stale_files, stale_kb, fresh_files, fresh_kb}}, boundary_ok, reason).
    reason distinguishes the failure modes that all collapse to boundary_ok=False:
      "ok"          -> engine ran, boundary present
      "no_boundary" -> vault/.last_mesa.hash absent (vault_sweep ABORT, exit 1)
      "engine"      -> vault_sweep.sh missing/unrunnable (exit 127 / FileNotFound)
                       — i.e. it was never deployed to the rig (install.sh push).
      "error"       -> any other non-zero / exception
    The split matters: "no boundary" and "engine missing" need different operator
    fixes (wait for next Mesa rebuild vs. re-run install.sh), and conflating them
    once hid a missing-deploy bug behind a "no boundary" label.
    fresh_* share the stale basis (shard-tree files), so fresh+stale is the
    honest shader byte total (excludes Mesa bookkeeping / du block overhead)."""
    per = {}
    try:
        r = subprocess.run(["bash", VAULT_SWEEP, "--all-games", "--porcelain"],
                           capture_output=True, text=True, timeout=600)
        if r.returncode != 0:
            # bash exits 127 when it cannot find/read the script path.
            if r.returncode == 127 or not os.path.isfile(VAULT_SWEEP):
                _log(f"sweep porcelain: engine missing at {VAULT_SWEEP} (rc={r.returncode})")
                return per, False, "engine"
            # vault_sweep's own no-boundary ABORT is exit 1 + a [ABORT] line.
            if "[ABORT]" in (r.stdout + r.stderr) and "absent" in (r.stdout + r.stderr):
                return per, False, "no_boundary"
            _log(f"sweep porcelain: engine error rc={r.returncode}: {r.stderr.strip()[:200]}")
            return per, False, "error"
        for ln in r.stdout.splitlines():
            p = ln.split()
            if len(p) >= 6 and p[0] == "GAME":
                try:
                    per[p[1]] = {"stale_files": int(p[2]), "stale_kb": int(p[3]),
                                 "fresh_files": int(p[4]), "fresh_kb": int(p[5])}
                except ValueError:
                    pass
        return per, True, "ok"
    except FileNotFoundError as e:
        _log(f"sweep porcelain: engine missing ({e})")
        return per, False, "engine"
    except Exception as e:
        _log(f"sweep porcelain failed: {e}")
        return per, False, "error"


def _cache_model_blank(reason="error"):
    """A model that RENDERS. Every size unknown ("?"), every action still
    offered: a failed scan must cost the operator information, never controls
    (fail-soft law). Also the shape contract for _cache_rows / _cache_status_
    lines / _cache_confirm — keep the two in step or the screen goes blank on a
    KeyError."""
    return {
        "current": None, "current_name": "(no game resolved)",
        "n_games": 0,
        "vault_cur_mb": None, "fresh_cur_mb": None, "stale_cur_mb": None,
        "vault_all_mb": None, "stale_all_mb": None,
        "cache_cur_mb": None, "cache_all_mb": None,
        "boundary_ok": False, "sweep_reason": reason,
        "rpcs3_running": False, "scan_ok": False,
    }


def _scan_cache_model(state, _progress=None):
    """Build the Shaders & Caches model and stash it in state['cache_model'].

    NEVER raises and never returns None: an exception here used to leave the
    model at None forever, and the screen then sat on "Scanning..." with no way
    back — a dead screen is worse than a "?" one.

    Cost: THREE subprocesses FIXED, whatever the vault holds — one batched `du`
    for the two cache roots, one batched `du` for the current title's cache
    directories, one vault_sweep porcelain pass. Worst case is therefore
    2*180 s + 600 s of timeout, not a per-game multiple of it. The 0.8.6 scan
    ran `du` once per vaulted game over a tree that has held ~175k files, which
    is what made the screen read as hung; the vault numbers now come from the
    porcelain pass we already run (fresh+stale IS the honest shader byte total —
    it counts shard-tree files and excludes Mesa bookkeeping and du block slack).

    `_progress` (injected by _run_with_spinner) drives the on-screen bar; the
    cheap RPCS3-cache legs run FIRST so it moves before the slow vault pass."""
    def _prog(f):
        if _progress is not None:
            _progress["frac"] = f

    model = _cache_model_blank()
    try:
        game_ids = _vault_game_ids()
        model["n_games"] = len(game_ids)
        # ETK_NO_TARGET means the launcher could not resolve a title. There is
        # no "current game" to clear, and TARGET_ID is only its dummy fallback,
        # so never let it name a cache directory.
        current = None if ETK_NO_TARGET else _resolve_current_vault_id(game_ids)
        model["current"] = current
        if current:
            model["current_name"] = resolve_game_name(current)
        _prog(0.05)

        model["cache_all_mb"] = _du_mb(RPCS3_RUNTIME_CACHE, RPCS3_HDD1_CACHE)
        _prog(0.20)
        model["cache_cur_mb"] = (
            None if not current else _du_mb(*_cache_dirs_for_id(current)))
        _prog(0.35)

        stale_map, boundary_ok, sweep_reason = _sweep_porcelain()
        model["boundary_ok"] = boundary_ok
        model["sweep_reason"] = sweep_reason
        if boundary_ok:
            stale_kb = sum(g.get("stale_kb", 0) for g in stale_map.values())
            fresh_kb = sum(g.get("fresh_kb", 0) for g in stale_map.values())
            model["stale_all_mb"] = stale_kb // 1024
            model["vault_all_mb"] = (stale_kb + fresh_kb) // 1024
            cur = stale_map.get(current or "", {})
            if current:
                model["stale_cur_mb"] = cur.get("stale_kb", 0) // 1024
                model["fresh_cur_mb"] = cur.get("fresh_kb", 0) // 1024
                model["vault_cur_mb"] = (cur.get("stale_kb", 0)
                                         + cur.get("fresh_kb", 0)) // 1024
        _prog(0.95)
        model["rpcs3_running"] = _rpcs3_running()
        model["scan_ok"] = True
    except Exception as e:                # noqa: BLE001 — a "?" screen, never a dead one
        _log(f"cache scan failed: {e.__class__.__name__}: {e}")
    _prog(1.0)
    state["cache_model"] = model
    return model


# --- pure builders (model dict in -> strings / decisions out) ---------------
# Everything below is curses-free and side-effect-free on purpose: it is what
# tools/test_cache_screen.py can exercise on a host with no terminal, no rig
# and no /proc. The draw functions only place these strings.

def _mb_txt(mb):
    """'~412 MB', or '~? MB' when the scan could not size it."""
    return "~? MB" if mb is None else f"~{mb} MB"


def _n_txt(v):
    return "?" if v is None else str(v)


def _cache_label(head, name, tail, width):
    """'<head><name> <tail>' fitted to `width` columns.

    Only NAME shrinks. `head` says WHICH destructive action this is and `tail`
    carries the size the operator is deciding on; losing either turns the row
    into a guess, so a long game title is what gives way — down to '...' before
    anything else is lost. If head+tail alone overflow (a panel far narrower
    than any rig), the whole line is hard-clipped rather than raising."""
    def _join(nm):
        base = head + nm
        return f"{base} {tail}" if tail else base
    full = _join(name)
    if len(full) <= width:
        return full
    fixed = len(head) + (len(tail) + 1 if tail else 0)
    room = width - fixed
    if room >= 4 and name:
        return _join(name[:room - 3] + "...")
    return full[:max(0, width)]


def _cache_rows(model, width):
    """Pure: the action rows, in _CACHE_ROWS order, fitted to `width`.

    Each row is {key, label, enabled, why}. A disabled row is still drawn and
    still selectable — selecting it explains itself (`why`) instead of the
    cursor mysteriously skipping a line."""
    rows = []
    cur = model.get("current")
    if cur:
        rows.append({
            "key": "clear_cur", "enabled": True, "why": [],
            "label": _cache_label(
                "Clear RPCS3 caches - ", model.get("current_name") or cur,
                f"({_mb_txt(model.get('cache_cur_mb'))})", width)})
    else:
        rows.append({
            "key": "clear_cur", "enabled": False,
            "label": _cache_label("Clear RPCS3 caches - ",
                                  "(no game resolved)", "", width),
            "why": ["No PS3 game is resolved right now,",
                    "so there is no per-game cache to clear.",
                    "",
                    "Install or play a game first, or use",
                    "the ALL games option below."]})
    rows.append({
        "key": "clear_all", "enabled": True, "why": [],
        "label": _cache_label("Clear RPCS3 caches - ", "ALL games",
                              f"({_mb_txt(model.get('cache_all_mb'))})", width)})
    if model.get("boundary_ok"):
        rows.append({
            "key": "sweep", "enabled": True, "why": [],
            "label": _cache_label("Sweep stale vault shaders", "",
                                  f"({_mb_txt(model.get('stale_all_mb'))})",
                                  width)})
    else:
        rows.append({
            "key": "sweep", "enabled": False,
            "label": _cache_label("Sweep stale vault shaders", "",
                                  "(unavailable)", width),
            "why": _CACHE_SWEEP_WHY.get(
                model.get("sweep_reason"), _CACHE_SWEEP_WHY["error"])})
    rows.append({"key": "back", "enabled": True, "why": [],
                 "label": _cache_label("Back", "", "", width)})
    return rows


def _cache_note(model):
    """The single advisory line under the vault status, or None.

    Order is load-bearing. A FAILED SCAN is checked first because a blank model
    also carries boundary_ok=False, so testing the boundary first reported every
    broken scan as "sweep unavailable" — a wrong cause, and one that sends the
    operator to re-run install.sh for a problem install.sh cannot fix. After
    that a live emulator outranks the rest: it blocks every action here, so the
    operator should read it before they pick one."""
    if not model.get("scan_ok"):
        return "Sizes unavailable - the actions still work."
    if model.get("rpcs3_running"):
        return "RPCS3 is running - actions are blocked."
    if not model.get("boundary_ok"):
        return _CACHE_SWEEP_NOTE.get(model.get("sweep_reason"),
                                     _CACHE_SWEEP_NOTE["error"])
    return None


def _cache_status_lines(model, width, compact=False):
    """Pure: the vault status, fitted to `width`.

    Takes a width rather than leaning on put()'s clip. A clip turns a six-digit
    figure into a plausible SMALLER one — "~1048576 MB" arriving as "~10485" is
    a wrong number the operator cannot tell from a right one, which is worse
    than dropping the detail. So each line has a ladder: full, then without the
    parenthetical, then hard-truncated. Every figure carries its MB.

    `compact` folds both totals onto ONE line. The screen needs that when an
    advisory note is also on the panel: at 60x15 there is room for exactly three
    lines above the actions, and dropping the all-games total to make space for
    a note (which is what shipping priorities did) loses a number the operator
    came here for."""
    cur = model.get("current")
    n = model.get("n_games", 0)
    cur_mb = _mb_txt(model.get("vault_cur_mb"))
    all_mb = _mb_txt(model.get("vault_all_mb"))

    def _fit(full, plain):
        return full if len(full) <= width else (
            plain if len(plain) <= width else plain[:max(0, width)])

    if compact:
        if not cur:
            return [_fit(f"Vault : no game yet, all games {all_mb}",
                         f"Vault all games : {all_mb}")]
        return [_fit(f"Vault : {cur_mb} this game, {all_mb} all games",
                     f"Vault : {cur_mb} / {all_mb}")]

    if cur:
        first = _fit(
            f"Vault {cur} : {cur_mb}"
            f"  ({_n_txt(model.get('fresh_cur_mb'))} MB fresh,"
            f" {_n_txt(model.get('stale_cur_mb'))} MB stale)",
            f"Vault {cur} : {cur_mb}")
    else:
        first = _fit("Vault : no game resolved yet", "Vault : no game")
    second = _fit(
        f"Vault all games : {all_mb}"
        f"  ({n} titles, {_n_txt(model.get('stale_all_mb'))} MB stale)",
        f"Vault all games : {all_mb}")
    return [first, second]


def _cache_confirm(model, op, width):
    """Pure: (title, [body lines]) for a destructive action's confirm.

    Plain language, and TRUE: both clears cost the operator a slow first load
    and stuttery early laps, and they have to be told that BEFORE the delete.
    The vault sentence is on every clear because "will this eat my banked
    shaders?" is the only question that actually matters here."""
    # Every line stands ALONE — no sentence runs across two of them, and each
    # is <= 55 columns (what the 60-wide panel gives a body line). That is what
    # lets _cache_fit_lines drop a middle line on a short panel and still leave
    # grammatical, true text behind. Narrower than the rig? _fit hard-clips, so
    # a 30-column terminal degrades instead of raising.
    def _fit(s):
        return _cache_label(s, "", "", width)

    if op == "sweep":
        return ("SWEEP STALE VAULT SHADERS - CONFIRM", [
            _cache_label("Scope : all games", "",
                         f"({_mb_txt(model.get('stale_all_mb'))} stale)",
                         width),
            _fit("Deletes ONLY shaders a driver update left stale."),
            _fit("Fresh banked shaders are kept."),
            _fit("Replay re-banks anything lost."),
            _fit("Your RPCS3 caches are not touched.")])

    if op == "clear_all":
        scope = _cache_label(
            "Scope : ALL games", "",
            f"({_mb_txt(model.get('cache_all_mb'))})", width)
        whose = "every game"
    else:
        scope = _cache_label(
            "Game  : ", model.get("current_name") or model.get("current") or "?",
            f"({_mb_txt(model.get('cache_cur_mb'))})", width)
        whose = "this game"
    return ("CLEAR RPCS3 CACHES - CONFIRM", [
        scope,
        _fit(f"Deletes RPCS3's PPU/SPU + shader cache for {whose}."),
        _fit("Next launch rebuilds it - the first load is slow."),
        _fit("Early laps may stutter while shaders recompile."),
        _fit("Your banked ETK shader vault is NOT touched.")])


def _cache_fit_lines(lines, room):
    """Pure: `lines` reduced to `room` rows by dropping from the END OF THE
    MIDDLE, outward-in.

    The first line (scope + the size being deleted) and the LAST line (the
    banked-vault promise / the "your RPCS3 caches are untouched" promise) are
    MANDATED TRUTHS and are the last two things to go. Shedding from the tail —
    the obvious implementation, and the one that shipped — drops the vault
    sentence first, i.e. the single question this whole screen exists to answer.
    Below two rows there is nothing honest left to say, so the head goes last."""
    if room >= len(lines):
        return list(lines)
    if room <= 0:
        return []
    if room == 1:
        return [lines[-1]]                    # the promise outlives the scope
    keep_middle = room - 2
    return [lines[0]] + list(lines[1:-1])[:max(0, keep_middle)] + [lines[-1]]


def _cache_gate(rpcs3_alive, worker_alive):
    """Pure: may a destructive op run RIGHT NOW? Returns the refusal, or None.

    ANY RPCS3 counts, game OR installer: a background install writes
    dev_hdd1/caches, so clearing under it is the same corruption as clearing
    under a race. The install WORKER counts too — it can sit between emulator
    launches with a job still queued, a window in which no rpcs3 process exists
    at all and a naive process check reads "idle"."""
    if rpcs3_alive or worker_alive:
        return _CACHE_BUSY_MSG
    return None


def _cache_selectable(state):
    """How many cache rows the cursor may reach: what the last frame actually
    DREW, falling back to the full set before the first frame. The draw stamps
    it because only the draw knows the terminal height; input never sees one."""
    n = state.get("cache_rows_drawn")
    if not isinstance(n, int) or n < 1:
        return len(_CACHE_ROWS)
    return min(n, len(_CACHE_ROWS))


def _cache_gate_live():
    """_cache_gate against the live rig. Never reimplements process matching:
    _rpcs3_pids() (the argv[0] + whole-token law) is the ONE matcher, and it is
    called UNFILTERED so an installer counts."""
    return _cache_gate(bool(_rpcs3_pids()), _worker_alive())


def _cache_clear_verdict(op, gid, mb, removed, failed, leftover):
    """Pure: (ok, [result lines]) for a finished clear.

    A delete that deleted NOTHING is a failure, whatever `du` said beforehand.
    The live shape of that is a cache root someone has replaced with a symlink:
    shutil.rmtree refuses it outright, and the shipped code still reported a
    clean "CACHE CLEARED". So: nothing removed while a target is still standing
    reads as failure; a partial removal says so on its own line rather than
    hiding behind an accurate-but-misleading byte count.

    Four lines, because the result screen's band is four rows at 60x15."""
    scope = "all games" if op == "clear_all" else (gid or "this game")
    if removed == 0 and leftover:
        return False, [
            "Could not clear - see the ETK log.",
            "",
            "Nothing was deleted. The cache folder may be a",
            "link, or read-only."]
    if failed:
        return True, [
            f"PARTLY CLEARED RPCS3 caches ({scope})",
            f"  freed : {mb} MB in {removed} folder(s)",
            f"  {failed} folder(s) would not delete - see the ETK log",
            "  your banked shader vault was not touched"]
    return True, [
        f"CLEARED RPCS3 caches ({scope})",
        f"  freed : {mb} MB in {removed} folder(s)",
        "  next launch rebuilds them - first load is slow",
        "  your banked shader vault was not touched"]


def _cache_busy_result():
    """The on-screen half of a refusal. Wrapped, because _CACHE_BUSY_MSG is
    56 chars and the panel clips a body line at ~55 — the toast gets it
    verbatim, the screen gets it readable."""
    return (False, ["RPCS3 IS RUNNING.",
                    "",
                    "Close the game - or wait for the install to",
                    "finish - then open this screen again."])


def _cache_toast(summary, body):
    """One-shot toast from an input-path refusal (the long-op path carries its
    own notifier). Best-effort: a dead bus must never cost the operator the
    on-screen verdict."""
    try:
        _Notifier().post(summary, body, timeout=10000)
    except Exception as e:                # noqa: BLE001 — advisory surface only
        _log(f"cache toast failed: {e}")


def _cache_layout(top, bottom, n_actions, extras):
    """Pure row assignment for the body band `top`..`bottom`, INCLUSIVE.

    `extras` is the optional furniture in DISPLAY order as (key, priority);
    lower priority survives a short band. Furniture is shed before any action
    row, so the actions survive down to a band of exactly N rows — h >= 12 for
    this screen's four, i.e. every geometry the rig can present (the spec floor
    is 15). Below that the action list IS clipped, and the caller must clamp its
    cursor to len(actions): a control that is selectable but not drawn is
    precisely the defect this screen was rebuilt to remove, and it would
    otherwise reappear one size down.

    Why a budget at all: _draw() paints _draw_footer AFTER the tab body, and the
    footer owns h-3 (its rule) and h-2 (its hint). Anything the body flows onto
    those rows is drawn and then erased — invisible, but still cursor-selectable,
    which is how 0.8.6's Clear-cache row became a control the operator could
    move onto and never see. `bottom` is therefore h-4 and this gives up
    decoration instead of controls.

    Returns ({key: row}, [action rows]); a key absent from the dict was shed,
    and the action list is clipped rather than allowed to overrun `bottom`."""
    avail = bottom - top + 1
    n_actions = max(0, n_actions)
    keep = max(0, min(len(extras), avail - n_actions))
    # Rank by priority, stable on display order, then re-emit in display order.
    ranked = sorted(range(len(extras)), key=lambda i: (extras[i][1], i))
    kept = set(ranked[:keep])
    slot = {}
    row = top
    for i, (key, _prio) in enumerate(extras):
        if i in kept:
            slot[key] = row
            row += 1
    actions = [r for r in range(row, row + n_actions) if r <= bottom]
    return slot, actions


def _draw_cache_screen(stdscr, state, model, y, h, w):
    """Manage Shaders & Caches: compact vault status + four explicit actions.

    Placement only — every string comes from the pure builders above. The band
    STOPS at h-4: h-3 and h-2 belong to _draw_footer, which paints after us."""
    def put(row, col, text, attr=curses.A_NORMAL):
        try:
            stdscr.addstr(row, col, text[:max(0, w - col - 1)], attr)
        except curses.error:
            pass

    # Labels start at col 6 and put() clips at w-col-1, so that is the budget.
    rows = _cache_rows(model, max(8, w - 7))
    note = _cache_note(model)
    # A note and BOTH status lines do not fit above the actions on the 60x15
    # panel. Rather than shed one of them (the all-games total is asked for, the
    # note explains why an action will refuse), fold the two totals onto one
    # line and keep all three facts on screen.
    spare = (h - 4) - y + 1 - len(rows)
    compact = note is not None and spare < 4
    status = _cache_status_lines(model, max(8, w - 5), compact=compact)
    # Display order, with the priority that decides what a short panel keeps.
    extras = [("title", 0), ("rule", 5), ("cur", 1), ("note", 2),
              ("all", 3), ("gap", 4)]
    if note is None:
        extras = [e for e in extras if e[0] != "note"]
    if len(status) < 2:
        extras = [e for e in extras if e[0] != "all"]
    slot, action_rows = _cache_layout(y, h - 4, len(rows), extras)

    if "title" in slot:
        put(slot["title"], 2, "MANAGE SHADERS & CACHES", curses.A_BOLD)
    if "rule" in slot:
        put(slot["rule"], 2, "-" * (w - 4), curses.A_DIM)
    if "cur" in slot:
        put(slot["cur"], 4, status[0], curses.A_DIM)
    if "all" in slot and len(status) > 1:
        put(slot["all"], 4, status[1], curses.A_DIM)
    if "note" in slot and note:
        put(slot["note"], 4, note, curses.color_pair(PAIR_RECOV))

    # How many controls the operator can actually SEE. _tools_move clamps the
    # cursor to this, so a row shed by a short panel can never be selected —
    # an invisible-but-selectable control is the defect this screen was rebuilt
    # to remove, and it would otherwise come straight back one size down.
    state["cache_rows_drawn"] = len(action_rows)
    cursor = state.get("tools_cursor", 0)
    for i, row in enumerate(action_rows):
        item = rows[i]
        sel = (i == cursor)
        put(row, 4, "> " if sel else "  ",
            curses.color_pair(1) if sel else curses.A_NORMAL)
        if sel:
            attr = curses.A_REVERSE
        elif item["enabled"]:
            attr = curses.A_NORMAL
        else:
            attr = curses.A_DIM
        put(row, 6, item["label"], attr)


def _draw_cache_confirm(stdscr, state, y, h, w):
    """Per-action confirm for a destructive cache/vault op. Same band rules as
    the screen above: the notes are the truthfulness contract, so they keep
    their rows and the decoration gives way."""
    def put(row, col, text, attr=curses.A_NORMAL):
        try:
            stdscr.addstr(row, col, text[:max(0, w - col - 1)], attr)
        except curses.error:
            pass

    model = state.get("cache_model") or _cache_model_blank()
    op = state.get("cache_pending")
    title, body = _cache_confirm(model, op, max(8, w - 5))

    # The button hint is PINNED to the last usable row: on a confirm the one
    # thing that must never be shed is how to say no.
    extras = [("title", 0), ("rule", 3), ("gap", 2)]
    slot, body_rows = _cache_layout(y, h - 5, len(body), extras)
    # Shed from the middle, not the tail: the last line is the vault promise.
    body = _cache_fit_lines(body, len(body_rows))
    if "title" in slot:
        put(slot["title"], 2, title, curses.A_BOLD)
    if "rule" in slot:
        put(slot["rule"], 2, "-" * (w - 4), curses.A_DIM)
    for i, row in enumerate(body_rows[:len(body)]):
        put(row, 4, body[i], curses.A_BOLD if i == 0 else curses.A_NORMAL)
    # Sits under the text it belongs to, but never past the last usable row —
    # on the 60x15 panel that IS h-4, on a taller one it stays with the prose.
    written = body_rows[:len(body)]
    put(min(h - 4, written[-1] + 2) if written else h - 4, 4,
        "B: Confirm     A: Cancel", curses.color_pair(1) | curses.A_BOLD)


def _run_cache_op(op, gid, notify):
    """Blocking cache/vault op. Returns (ok, [result lines]).

    Re-checks the gate HERE as well as at select time: the scan-to-confirm
    window is however long the operator takes to read the confirm, and ES stays
    live behind Pitstop, so a game can start inside it. Clearing under a live
    RPCS3 means deleting files it has open (and mid-flux Mesa mtimes)."""
    busy = _cache_gate_live()
    if busy:
        notify.post("NOT CLEARED", busy, timeout=10000)
        return _cache_busy_result()

    if op == "sweep":
        # All-games scope, always: stale is stale on every title, and the 0.8.6
        # per-scope toggle only ever meant "sweep less of the same corpse".
        cmd = ["bash", VAULT_SWEEP, "--apply", "--porcelain", "--all-games"]
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=1800)
        except Exception as e:
            return False, [f"sweep failed: {e}"]
        if r.returncode != 0:
            return False, ["Sweep engine error:",
                           (r.stderr.strip() or "see etk_pitstop.log")[:200]]
        files = kb = 0
        for ln in r.stdout.splitlines():
            p = ln.split()
            if len(p) >= 3 and p[0] == "TOTAL":   # TOTAL <stale_f> <stale_kb> ...
                try:
                    files, kb = int(p[1]), int(p[2])
                except ValueError:
                    pass
        mb = kb // 1024
        notify.post("SHADERS SWEPT",
                    f"{files} files, {mb} MB freed", timeout=10000)
        return True, [
            "SWEPT stale vault shaders (all games)",
            f"  freed : {mb} MB in {files} files",
            "  kept  : your fresh, banked shaders",
            "  re-run after each graphics-driver update"]

    if op in ("clear_cur", "clear_all"):
        if op == "clear_all":
            targets = [RPCS3_RUNTIME_CACHE, RPCS3_HDD1_CACHE]
        else:
            if not gid:
                return False, ["No game is resolved, so there is no",
                               "per-game cache to clear."]
            targets = _cache_dirs_for_id(gid)
        freed = removed = failed = 0
        for t in targets:
            if not os.path.isdir(t):
                continue
            size_kb = _du_kb(t)
            try:
                shutil.rmtree(t)
            except Exception as e:
                failed += 1
                _log(f"{op} rmtree {t}: {e}")
                continue
            # Counted only AFTER the delete actually happened. Measuring first
            # and reporting unconditionally is how a cache root that is a
            # SYMLINK (rmtree refuses outright) reported "CACHE CLEARED / 0 MB
            # freed" with every byte still on disk.
            freed += size_kb
            removed += 1
        # Sampled BEFORE the roots go back, or an all-clear would always look
        # like it left something behind.
        leftover = [t for t in targets if os.path.isdir(t)]
        if op == "clear_all":
            # Put the two cache ROOTS back, unconditionally — including when
            # they were already absent. RPCS3 would recreate them itself, but
            # an all-clear that ends with the roots present is the same shape
            # every time, whatever state it started from.
            for t in targets:
                try:
                    os.makedirs(t, exist_ok=True)
                except Exception as e:
                    _log(f"{op} mkdir {t}: {e}")
        ok, lines = _cache_clear_verdict(op, gid, freed // 1024, removed,
                                         failed, bool(leftover))
        if ok:
            # A partial clear may not toast an unqualified success: the toast is
            # the surface the operator sees after walking away from the panel,
            # and "CACHE CLEARED" over a still-populated root sends them chasing
            # a stutter the leftover cache is causing. The screen body already
            # says PARTLY CLEARED; the toast must agree with it.
            notify.post("PARTLY CLEARED" if failed else "CACHE CLEARED",
                        f"{freed // 1024} MB freed"
                        + (f", {failed} folder(s) would not - see the log"
                           if failed else " - rebuilds on next launch"),
                        timeout=10000)
        else:
            notify.post("NOT CLEARED",
                        "could not remove the cache - see the ETK log",
                        timeout=10000)
        return ok, lines

    return False, [f"unknown cache op: {op}"]


# === TOOLS TAB — DRAW ===

# ROCKNIX-style ASCII throbber. Plain ASCII (hyphen, not em-dash) so it stays
# single-width in any TTY font the rig's curses falls back to.
_SPINNER_FRAMES = "|/-\\"


def _tools_busy_msg(stdscr, msg, spin=None, bar=None):
    """Generic 'working' frame for a blocking TOOLS op that doesn't hand the
    screen to RPCS3 (shader scans/cleans). `spin` is a throbber glyph centered
    below the message; `bar` is an optional pre-rendered progress bar drawn under
    the throbber (the vault scan reports a real fraction — see _run_with_spinner)."""
    try:
        stdscr.erase()
        h, w = stdscr.getmaxyx()
        _draw_title_bar(stdscr, w)
        _draw_tab_strip(stdscr, CURRENT_TAB_TOOLS, w)
        stdscr.addstr(h // 2, max(2, (w - len(msg)) // 2), msg[:w - 4],
                      curses.A_BOLD)
        if spin:
            stdscr.addstr(h // 2 + 2, max(2, (w - 1) // 2), spin[:1],
                          curses.A_BOLD)
        if bar:
            stdscr.addstr(h // 2 + 3, max(2, (w - len(bar)) // 2), bar[:w - 4],
                          curses.A_BOLD)
        stdscr.refresh()
    except curses.error:
        pass


def _run_with_spinner(stdscr, msg, work, *args, draw=_tools_busy_msg,
                      progress=None, indeterminate=False, **kwargs):
    """Run a blocking, curses-free `work(*args, **kwargs)` on a background
    thread while animating the ROCKNIX throbber under `msg` on the main thread.
    `draw(stdscr, msg, spin, bar)` paints each frame — defaults to the TOOLS busy
    frame; pass `draw=_paddock_busy` for the PADDOCK tab so the right tab strip
    shows. Returns work()'s value (None if it raised — logged). The worker MUST
    NOT touch stdscr: curses is single-threaded, so only this (main) thread draws.

    Progress bar (complements the throbber): pass `progress={"frac": 0.0}` and the
    worker receives it as the `_progress` kwarg; each frame renders a determinate
    bar from `progress["frac"]` (0..1). For an opaque op with no measurable
    fraction (network / git), pass `indeterminate=True` for a marquee sweep
    instead. Neither = throbber only (legacy)."""
    box = {}
    if progress is not None:
        kwargs["_progress"] = progress

    def _runner():
        try:
            box["val"] = work(*args, **kwargs)
        except Exception as e:                       # noqa: BLE001 — surface, don't crash UI
            box["err"] = e

    t = threading.Thread(target=_runner, daemon=True)
    t.start()
    i = 0
    while t.is_alive():
        bar = None
        if progress is not None and progress.get("frac") is not None:
            f = max(0.0, min(1.0, progress["frac"]))
            bar = f"{_ascii_bar(f)} {int(f * 100):3d}%"
        elif indeterminate:
            bar = _marquee(i)
        draw(stdscr, msg, _SPINNER_FRAMES[i % len(_SPINNER_FRAMES)], bar)
        i += 1
        curses.napms(120)                            # ~8 fps; cheap, smooth enough
    t.join()
    if "err" in box:
        _log(f"spinner work failed: {box['err']}")
    return box.get("val")


def _draw_tools_busy(stdscr, kind):
    """Paint a 'working' frame before a blocking TOOLS op. (Both installers
    are headless now and run under _run_with_spinner instead — this is the
    uninstall path's frame.)"""
    try:
        stdscr.erase()
        h, w = stdscr.getmaxyx()
        _draw_title_bar(stdscr, w)
        _draw_tab_strip(stdscr, CURRENT_TAB_TOOLS, w)
        msg = "Uninstalling - please wait..."
        stdscr.addstr(h // 2, max(2, (w - len(msg)) // 2), msg[:w - 4],
                      curses.A_BOLD)
        hint = "Watch the on-screen notifications for progress."
        stdscr.addstr(h // 2 + 2, max(2, (w - len(hint)) // 2), hint[:w - 4],
                      curses.A_DIM)
        stdscr.refresh()
    except curses.error:
        pass


def draw_tools(stdscr, state):
    """TOOLS tab — a 2-item menu (Install / Uninstall) with confirm,
    game-list and result sub-screens. A simple sub-mode state machine
    keyed on state['tools_mode']."""
    h, w = stdscr.getmaxyx()
    _draw_meta_line(stdscr, w, state.get("gamepad_status", ""), "")
    mode = state.get("tools_mode", "menu")
    y = 5

    def put(row, col, text, attr=curses.A_NORMAL):
        try:
            stdscr.addstr(row, col, text[:max(0, w - col - 1)], attr)
        except curses.error:
            pass

    if mode == "menu":
        # Extra breathing line between the chrome rules and the title -- unless it is the
        # row that would cost the help band: ten entries (Autonomy, 2026-10-10) from row 8
        # leave no room for it on the rig's 22-row panel, and the help IS the instructions
        # for Install, Firmware and Autonomy. The whole list still draws whenever it fits.
        if 5 + 3 + len(_TOOLS_MENU) + 2 <= h - 3:
            y += 1
        put(y, 2, "TOOLS", curses.A_BOLD); y += 1
        # Same trade, one row further: at eleven entries (HUD dash, 2026-10-27) the
        # title's rule is that row on the 22-row panel, so it goes before the help.
        if y + 1 + len(_TOOLS_MENU) + 2 <= h - 3:
            put(y, 2, "-" * (w - 4), curses.A_DIM); y += 1
        # Live background-install line. The toasts are the primary surface,
        # but they expire — an operator who came back to the Pitstop after
        # queueing something needs to see it is still going without waiting
        # for the next toast.
        st = _install_status() if BG_INSTALL_ENABLED else None
        queued = len(_install_queue()) if BG_INSTALL_ENABLED else 0
        if st:
            pct = f"  {st['pct']}%" if st.get('pct') else ""
            extra = f"  (+{queued - 1} waiting)" if queued > 1 else ""
            note = st.get('msg') or ''
            put(y, 4, f"{st['state']}: {st['name'][:24]}{pct}{extra}"
                      + (f"  - {note}" if note else ""),
                curses.color_pair(1) | curses.A_BOLD)
            y += 1
        elif queued:
            put(y, 4, f"{queued} install(s) queued", curses.color_pair(1))
            y += 1
        # Single-spaced items (the uninstall-list idiom): the rig's foot
        # terminal is only ~22 rows, and double spacing pushed everything
        # below into the footer.
        #
        # And WINDOWED around the cursor (the uninstall-list idiom again):
        # eight uncapped rows from row 8 reach row 15, past the last row
        # _draw_footer leaves the body (h-4) on any panel under 19 rows — on
        # the 60x15 contract grid three entries were drawn and then erased
        # every frame, one never drew at all, and _tools_move still wrapped
        # onto all four: selectable-but-invisible, the defect class the cache
        # screen was rebuilt to remove. The band y..h-4 is INCLUSIVE
        # (_cache_layout's convention — the exact-fit height is 60x19), which
        # is the one place this differs from the uninstall list's arithmetic.
        cur = state.get("tools_cursor", 0)
        cap = max(1, (h - 3) - y)
        if len(_TOOLS_MENU) <= cap:
            off = 0
        else:
            off = min(max(0, cur - cap // 2), len(_TOOLS_MENU) - cap)
        for i in range(off, min(off + cap, len(_TOOLS_MENU))):
            label = _TOOLS_MENU[i]
            if i == _TOOLS_SCREENSHOT_IDX:
                label = f"{label}: {_read_screenshot_mode()}"
            elif i == _TOOLS_BOG_IDX:
                label = f"{label}: {_read_bog_chord_state()}"
            elif i == _TOOLS_PITLINK_IDX:
                label = f"{label}: {_read_pitlink_state()}"
            elif i == _TOOLS_AUTONOMY_IDX:
                label = f"{label}: {_read_autonomy_state()}"
            elif i == _TOOLS_HUDDASH_IDX:
                label = f"{label}: {HUD_DASH_LABELS[_read_hud_dash()]}"
            sel = (i == cur)
            put(y, 4, "> " if sel else "  ",
                curses.color_pair(1) if sel else curses.A_NORMAL)
            put(y, 6, f"{i + 1}. {label}",
                curses.A_REVERSE if sel else curses.A_NORMAL)
            y += 1
        # On-select help for the entries that need context, anchored to the
        # footer from below (h-6/h-5, one blank row above the h-3 rule).
        #
        # min(), NOT max(). max() flowed the band DOWNWARD past its anchor
        # whenever the menu itself reached that far — with eight entries it
        # landed on h-3/h-2 at 60x18..60x20 (drawn, then erased by the footer
        # _draw() paints after us) and entirely off-screen at 60x15. min()
        # clamps it to the anchor instead; `room` then suppresses the band
        # outright when the list leaves no space, because two help lines that
        # overwrite two menu entries are not an improvement on no help lines.
        ty = min(y + 1, h - 6)
        # Nine entries end exactly at h-5 on the rig's ~22-row terminal: give up the
        # blank separator row rather than the help band (it still clears the h-3 rule).
        if ty < y and y + 1 <= h - 4:
            ty = y
        room = (ty >= y) and (ty + 1 <= h - 4)
        if not room:
            pass
        elif cur == _TOOLS_CACHE_IDX:
            put(ty, 4, "Free up space: clear RPCS3's rebuildable caches,",
                curses.A_DIM)
            put(ty + 1, 4, "or sweep shaders a driver update left stale.",
                curses.A_DIM)
        elif cur == _TOOLS_INSTALL_IDX:
            put(ty, 4, "Staging drop folder (place ONE .pkg + its .rap):",
                curses.A_DIM)
            put(ty + 1, 6, PKG_STAGING_DIR, curses.A_DIM)
        elif cur == _TOOLS_SCREENSHOT_IDX:
            put(ty, 4, "Hold L1 + L2 to capture the screen with the overlay.",
                curses.A_DIM)
            put(ty + 1, 4, "always / in-game / disabled  (CONFIRM cycles)",
                curses.A_DIM)
        elif cur == _TOOLS_BOG_IDX:
            put(ty, 4, "R1 + DPAD-Down records a 30s performance sample.",
                curses.A_DIM)
            put(ty + 1, 4, "Turn it off if a game needs that button combo.",
                curses.A_DIM)
        elif cur == _TOOLS_PITLINK_IDX:
            put(ty, 4, "Lets the engineer's computer see and drive RPCS3.",
                curses.A_DIM)
            put(ty + 1, 4, "on / off  (CONFIRM toggles; applies next launch)",
                curses.A_DIM)
        elif cur == _TOOLS_AUTONOMY_IDX:
            put(ty, 4, "Lets the Engineer swap test cores here.",
                curses.A_DIM)
            put(ty + 1, 4, "on / off  (CONFIRM toggles; off stops it now)",
                curses.A_DIM)
        elif cur == _TOOLS_HUDDASH_IDX:
            put(ty, 4, "In-game HUD: G-INSTR/BASIC/LEAN/FULL/COMPACT.",
                curses.A_DIM)
            put(ty + 1, 4, "CONFIRM cycles; applies at the next game launch.",
                curses.A_DIM)
        elif cur == _TOOLS_FIRMWARE_IDX:
            put(ty, 4, "Firmware drop folder (place PS3UPDAT.PUP):",
                curses.A_DIM)
            put(ty + 1, 6, FIRMWARE_DROP_DIR, curses.A_DIM)
        elif cur == _TOOLS_UPDATE_IDX:
            put(ty, 4, "Checks GitHub releases; updates the ETK middleware",
                curses.A_DIM)
            put(ty + 1, 4, "in place - no computer needed (hostless update).",
                curses.A_DIM)

    elif mode == "install_confirm":
        pkg, raps, tid = state["tools_pkg"]
        try:
            mb = os.path.getsize(pkg) // (1024 * 1024)
        except Exception:
            mb = 0
        put(y, 2, "INSTALL - CONFIRM", curses.A_BOLD); y += 1
        put(y, 2, "-" * (w - 4), curses.A_DIM); y += 2
        put(y, 4, f"Package : {os.path.basename(pkg)[:w - 16]}"); y += 1
        put(y, 4, f"Size    : {mb} MB"); y += 1
        put(y, 4, f"Title ID: {tid}"); y += 1
        rap_txt = (", ".join(os.path.basename(r) for r in raps)[:w - 16]
                   if raps else "none staged")
        put(y, 4, f"Licence : {rap_txt}"); y += 2
        put(y, 4, "RPCS3 installs it headless, in the background.",
            curses.A_BOLD); y += 1
        put(y, 4, "Nothing opens on screen. Big games take a while.",
            curses.A_BOLD); y += 1
        put(y, 4, "The .pkg is removed from the drop folder when it",
            curses.A_DIM); y += 1
        put(y, 4, "succeeds, and kept if it fails so you can retry.",
            curses.A_DIM); y += 2
        put(y, 4, "B: Install     A: Cancel",
            curses.color_pair(1) | curses.A_BOLD)

    elif mode == "firmware_confirm":
        pup, cur_ver = state["tools_fw"]
        try:
            mb = os.path.getsize(pup) // (1024 * 1024)
        except Exception:
            mb = 0
        put(y, 2, "INSTALL PS3 FIRMWARE - CONFIRM", curses.A_BOLD); y += 1
        put(y, 2, "-" * (w - 4), curses.A_DIM); y += 2
        put(y, 4, f"File     : {os.path.basename(pup)}  ({mb} MB)"); y += 1
        if cur_ver:
            put(y, 4, f"Installed: firmware {cur_ver}  "
                      "(this will reinstall / overwrite)"); y += 1
        else:
            put(y, 4, "Installed: none yet - PS3 games need this to boot"); y += 1
        y += 1
        put(y, 4, "RPCS3 installs it headless, in the background (~1 min).",
            curses.A_BOLD); y += 1
        put(y, 4, "Do not launch a game until it finishes.",
            curses.A_BOLD); y += 1
        put(y, 4, "The .pup file is KEPT for reuse.", curses.A_DIM); y += 2
        put(y, 4, "B: Install     A: Cancel",
            curses.color_pair(1) | curses.A_BOLD)

    elif mode == "uninstall_list":
        games = state.get("tools_games", [])
        put(y, 2, f"UNINSTALL - SELECT A GAME  ({len(games)})",
            curses.A_BOLD); y += 1
        put(y, 2, "-" * (w - 4), curses.A_DIM); y += 1
        if not games:
            put(y, 4, "No installed PS3 games found.", curses.A_DIM); y += 2
            put(y, 4, "A: Back", curses.color_pair(1) | curses.A_BOLD)
        else:
            cur = state.get("tools_cursor", 0)
            cap = max(1, (h - 4) - y)
            if len(games) <= cap:
                off = 0
            else:
                off = min(max(0, cur - cap // 2), len(games) - cap)
            for row, idx in enumerate(range(off, min(off + cap, len(games)))):
                g = games[idx]
                sel = (idx == cur)
                put(y + row, 4, "> " if sel else "  ",
                    curses.color_pair(1) if sel else curses.A_NORMAL)
                put(y + row, 6, f"{g['name']}  ({g['title_id']})",
                    curses.A_REVERSE if sel else curses.A_NORMAL)

    elif mode == "uninstall_confirm":
        g = state["tools_games"][state["tools_cursor"]]
        put(y, 2, "UNINSTALL - CONFIRM", curses.A_BOLD); y += 1
        put(y, 2, "-" * (w - 4), curses.A_DIM); y += 2
        put(y, 4, f"Delete:   {g['name']}", curses.A_BOLD); y += 1
        put(y, 4, f"Title ID: {g['title_id']}"); y += 2
        put(y, 4, "Removes the game, licence, launcher and caches."); y += 1
        put(y, 4, "Keeps your save data and ETK shader vault."); y += 2
        put(y, 4, "B: Delete     A: Cancel",
            curses.color_pair(1) | curses.A_BOLD)

    elif mode == "update_confirm":
        info = state.get("tools_update") or {}
        put(y, 2, "ETK UPDATE AVAILABLE", curses.A_BOLD); y += 1
        put(y, 2, "-" * (w - 4), curses.A_DIM); y += 2
        put(y, 4, f"Installed : v{APP_VERSION}"); y += 1
        put(y, 4, f"Latest    : {info.get('tag', '?')}  "
                  f"({info.get('name', '')})"); y += 2
        put(y, 4, "Updates the ETK middleware in place (daemons, scripts,",
            curses.A_DIM); y += 1
        put(y, 4, "Pitstop, schemas). Emulator / driver / kernel update via",
            curses.A_DIM); y += 1
        put(y, 4, "install.sh or a new card image. Your etk.conf, vault,",
            curses.A_DIM); y += 1
        put(y, 4, "telemetry and game configs are not touched.",
            curses.A_DIM); y += 2
        put(y, 4, "B: Update now     A: Cancel",
            curses.color_pair(1) | curses.A_BOLD)

    elif mode == "update_done":
        ok, lines = state.get("tools_result") or (False, ["(no result)"])
        put(y, 2, "UPDATED", curses.A_BOLD | curses.color_pair(PAIR_CLEAN))
        y += 1
        put(y, 2, "-" * (w - 4), curses.A_DIM); y += 2
        for ln in lines:
            if y >= h - 4:
                break
            put(y, 4, ln)
            y += 1
        if y < h - 4:
            y += 1
            put(y, 4, "B: Restart Pitstop now     A: Later",
                curses.color_pair(1) | curses.A_BOLD)

    elif mode == "cache":
        # Never "no model, no screen": a scan that failed still renders, with
        # "?" for every size and all four actions live.
        _draw_cache_screen(stdscr, state,
                           state.get("cache_model") or _cache_model_blank(),
                           y, h, w)

    elif mode == "cache_confirm":
        _draw_cache_confirm(stdscr, state, y, h, w)

    elif mode == "trigcal":
        _draw_trigcal_screen(stdscr, state, y, h, w)

    elif mode == "result":
        ok, lines = state.get("tools_result") or (False, ["(no result)"])
        put(y, 2, "DONE" if ok else "FAILED", curses.A_BOLD | (
            curses.color_pair(PAIR_CLEAN) if ok else curses.color_pair(PAIR_CRASH)))
        y += 1
        put(y, 2, "-" * (w - 4), curses.A_DIM); y += 2
        for ln in lines:
            if y >= h - 4:
                break
            put(y, 4, ln)
            y += 1
        if y < h - 4:
            y += 1
            put(y, 4, "B / A: Back to menu",
                curses.color_pair(1) | curses.A_BOLD)


# === TOOLS TAB — TRIGGER CALIBRATION (H7) ===
# L2/R2 analog deadzone calibration for RPCS3's Player-1 pad config.
# Why on-device: the DS5 trigger axes rest NONZERO after first actuation
# (L2 ~12/255, kernel FLAT=0), so RPCS3's 'Trigger Threshold: 0' drags the
# brake continuously — and RPCS3's own pad dialog is unusable on the 5"
# panel (the PKG-installer rationale). History: threshold 25 hand-validated
# 2026-06-16, lost to the 2026-07-02 config regeneration; this screen makes
# recovery self-service. The live gauge reads the SAME evdev pad fd Pitstop
# already owns — ABS_Z/ABS_RZ arrive there and were previously dropped; the
# main loop folds them into the model every frame (bounded drain) so the
# gauge stays live through analog event storms. SAVE writes ONLY Player 1's
# threshold lines via the H2 tmp+os.replace idiom, verifies by re-read, and
# is guarded by _rpcs3_running() at WRITE time (RPCS3 rewrites its config on
# exit — a save made while it runs silently vanishes; TRACK_MANUAL §Q law).

_TRIGCAL_ROWS = ("l2", "l2top", "r2", "r2top", "auto", "save")  # cursor order
_TRIGCAL_MARGIN = 13   # AUTO = live rest + margin (12+13=25 = the 06-16 fix)
# Top-end calibration (H7b): a trigger that physically saturates below 255
# (R2 seen max ~<255 on this unit) can never report a full pull, so the game
# never sees 100% throttle/brake. 'Trigger Max' (GTK Edition >= trigger-cal
# build; stock RPCS3 ignores it) rescales the calibrated ceiling to full
# deflection. AUTO sets top = envelope max - margin so a real full pull
# always saturates; envelope max must clear the floor to count as a pull.
_TRIGCAL_TOP_MARGIN = 4
_TRIGCAL_TOP_FLOOR = 200
# REST BAND (2026-10-08, car12): a released DS5 trigger does not sit still — it
# wanders (L2 seen 11..20/255 across samples on the 12GB unit) and evdev only
# reports CHANGES, so a model that trusts the last event (or a never-updated 0)
# underestimates the floor and AUTO/SAVE bake in a dragging brake. Any value at
# or below this band counts as "resting"; the model keeps the HIGHEST resting
# value seen (seeded from the kernel's current value at screen open) and every
# threshold is judged against THAT. Above the band = the trigger is being held.
_TRIGCAL_REST_BAND = 48


def _trigcal_handler_scale(handler):
    """Config-unit scale for 'Trigger Threshold' per pad handler. The SDL
    handler stores thresholds in SDL axis units (0-32767: trigger_max =
    SDL_JOYSTICK_AXIS_MAX, confirmed in rpcs3/Input/sdl_pad_handler.cpp);
    the HID handlers (DualSense/DualShock/evdev) use the DS byte range
    0-255. The 2026-07-02 brake-drag regression was exactly this trap: a
    255-scale '25' written into an SDL-handler config = 0.08% of travel =
    no deadzone at all. The screen works in RAW pad units (0-255, what the
    live evdev gauge reads) and converts at the file boundary."""
    return 32767 if str(handler).strip().upper() == "SDL" else 255


def _trigcal_read_thresholds():
    """Parse Player 1's Handler + Left/Right Trigger Threshold + Left/Right
    Trigger Max (config units) from RPCS3_PAD_CONFIG. Returns
    (l, r, lmax, rmax, handler, err). The Max keys are the GTK-Edition
    top-end calibration and are absent on stock-written configs -> None
    (stock RPCS3 also drops them on its exit rewrite; the screen then just
    shows top-end 'off', which is honest). Player 1 is the FIRST top-level
    section in the file; scanning stops at the next col-0 header so the
    Null pads 2-7 are never read (FIX 5 section gate)."""
    try:
        with open(RPCS3_PAD_CONFIG) as f:
            lines = f.readlines()
    except OSError as e:
        return None, None, None, None, None, f"cannot read pad config: {e}"
    l = r = lmax = rmax = handler = None
    in_p1 = False
    for ln in lines:
        if ln and ln[0] not in " \t" and ln.rstrip().endswith(":"):
            if in_p1:
                break
            in_p1 = True
            continue
        if not in_p1:
            continue
        s = ln.strip()
        if s.startswith("Handler:"):
            handler = s.split(":", 1)[1].strip().strip('"')
        elif s.startswith("Left Trigger Threshold:"):
            try:
                l = int(s.split(":", 1)[1])
            except ValueError:
                pass
        elif s.startswith("Right Trigger Threshold:"):
            try:
                r = int(s.split(":", 1)[1])
            except ValueError:
                pass
        elif s.startswith("Left Trigger Max:"):
            try:
                lmax = int(s.split(":", 1)[1])
            except ValueError:
                pass
        elif s.startswith("Right Trigger Max:"):
            try:
                rmax = int(s.split(":", 1)[1])
            except ValueError:
                pass
    if l is None or r is None:
        return None, None, None, None, handler, \
            "Trigger Threshold keys not found in Player 1 block"
    return l, r, lmax, rmax, handler, None


def _trigcal_new_model(fd=None):
    l, r, lmax, rmax, handler, err = _trigcal_read_thresholds()
    scale = _trigcal_handler_scale(handler)
    # Seed the live values and the rest floor from the KERNEL's current axis
    # values: a trigger nobody has touched since Pitstop opened sends no
    # event, and a live value of 0 is a lie the DS5 rest bug punishes.
    live_l = _read_abs_value(fd, ABS_Z) if fd is not None else None
    live_r = _read_abs_value(fd, ABS_RZ) if fd is not None else None

    def to_raw(cfg):
        if cfg is None:
            return 25
        return max(0, min(255, int(round(cfg * 255.0 / scale))))

    def to_raw_top(cfg):
        # Absent key (stock-written config) or 0 = top-end cal off.
        if not cfg:
            return 0
        return max(0, min(255, int(round(cfg * 255.0 / scale))))

    return {
        "l2_thr": to_raw(l),              # RAW pad units (0-255) in the UI
        "r2_thr": to_raw(r),
        "l2_top": to_raw_top(lmax),       # top-end cal, raw units; 0 = off
        "r2_top": to_raw_top(rmax),
        "handler": handler or "?",
        "scale": scale,                   # config units per full travel
        "load_err": err,
        "l2": live_l or 0, "r2": live_r or 0,   # live axis values (kernel-seeded)
        "l2_min": live_l, "l2_max": live_l,     # observed envelope this session
        "r2_min": live_r, "r2_max": live_r,
        # Highest RESTING value seen (<= _TRIGCAL_REST_BAND): the floor every
        # threshold must clear. None until the kernel or an event says.
        "l2_rest": None, "r2_rest": None,
        "l2_rest_last": live_l if (live_l is not None and live_l <= _TRIGCAL_REST_BAND) else None,
        "r2_rest_last": live_r if (live_r is not None and live_r <= _TRIGCAL_REST_BAND) else None,
        "note": "",                             # one-line verdict under AUTO-SET
        "dirty": False,
    }


def _trigcal_axis(state, code, val):
    """Fold a live ABS_Z/ABS_RZ event into the model (called per event from
    the main loop's bounded drain)."""
    m = state.get("trigcal_model")
    if not m:
        return
    key = "l2" if code == ABS_Z else "r2"
    m[key] = val
    mn, mx = m[key + "_min"], m[key + "_max"]
    m[key + "_min"] = val if mn is None else min(mn, val)
    m[key + "_max"] = val if mx is None else max(mx, val)
    # SETTLED rest, not any in-band value: a release ramps 255 -> 30 -> 20 -> 12
    # and the transient 30 is not a floor. The last in-band value is where the
    # trigger is sitting; it is FOLDED into the floor (max) when the next pull
    # begins, so each release's settle counts and ramp samples never do.
    if val <= _TRIGCAL_REST_BAND:
        m[key + "_rest_last"] = val
    else:
        last = m.get(key + "_rest_last")
        if last is not None:
            rest = m.get(key + "_rest")
            m[key + "_rest"] = last if rest is None else max(rest, last)


def _trigcal_floor(m, key):
    """The floor a threshold must clear for `key`: the highest SETTLED
    resting value — every release's settle folded at the next pull, plus
    where the trigger sits right now if that is in the rest band — or the
    live value when nothing resting has been seen yet."""
    cands = [m.get(key + "_rest"), m.get(key + "_rest_last")]
    live = m.get(key) or 0
    if live <= _TRIGCAL_REST_BAND:
        cands.append(live)
    cands = [c for c in cands if c is not None]
    return max(cands) if cands else live


def _trigcal_auto(m, keys=("l2", "r2")):
    """AUTO for the given triggers: threshold = rest floor + margin. Refuses
    (returns False, sets m['note']) while any of them is held above the rest
    band — the live value would then be a pull, not a floor. Top-end: only
    when a genuine full pull was observed (envelope max past the floor); max
    at true 255 means no top deadzone -> cal off; never clobbers an existing
    cal with 'no pull seen'."""
    held = [k for k in keys if (m.get(k) or 0) > _TRIGCAL_REST_BAND]
    if held:
        m["note"] = "RELEASE " + "+".join(k.upper() for k in held) + " first - AUTO reads the resting value"
        return False
    for k in keys:
        floor = _trigcal_floor(m, k)
        m[k + "_thr"] = max(0, min(255, floor + _TRIGCAL_MARGIN))
        mx = m.get(k + "_max")
        if mx is not None and mx >= _TRIGCAL_TOP_FLOOR:
            m[k + "_top"] = 0 if mx >= 255 else max(64, mx - _TRIGCAL_TOP_MARGIN)
    m["note"] = "set: " + "  ".join(
        f"{k.upper()} rest {_trigcal_floor(m, k)} -> thr {m[k + '_thr']}" for k in keys)
    m["dirty"] = True
    return True


def _trigcal_adjust(state, delta):
    """DPAD left/right on a threshold row: nudge by +/-1, clamp 0-255.
    Top-end rows: same nudge, except RIGHT from 'off' (0) jumps straight to
    a useful start (envelope max - margin if a pull was seen, else 251) so
    the dial isn't 200+ presses away, and LEFT below 64 snaps back to off
    (a top-end cal that low would multiply the whole axis absurdly)."""
    m = state.get("trigcal_model")
    if not m:
        return
    row = _TRIGCAL_ROWS[state.get("tools_cursor", 0) % len(_TRIGCAL_ROWS)]
    if row in ("l2", "r2"):
        k = row + "_thr"
        m[k] = max(0, min(255, (m.get(k) or 0) + delta))
        m["dirty"] = True
    elif row in ("l2top", "r2top"):
        k = row[:2] + "_top"
        cur = m.get(k) or 0
        if cur == 0 and delta > 0:
            seen = m.get(row[:2] + "_max")
            new = (seen - _TRIGCAL_TOP_MARGIN) if (seen or 0) >= _TRIGCAL_TOP_FLOOR else 251
        else:
            new = cur + delta
        if new < 64:
            new = 0
        m[k] = min(255, new)
        m["dirty"] = True


def _trigcal_save(state):
    """Write the model's thresholds into Player 1's block only. Fresh
    game-running guard at write time, byte-copy backup, H2 tmp+os.replace,
    then verify by re-read (a silent save failure must never look like a
    success). Returns a (ok, lines) tools_result."""
    if _rpcs3_running():
        return (False, ["RPCS3 is running.",
                        "Quit the game first, then retry.",
                        "(RPCS3 rewrites its pad config on exit -",
                        "a save made now would be silently lost.)"])
    m = state.get("trigcal_model") or {}
    raw_l, raw_r = m.get("l2_thr"), m.get("r2_thr")
    if raw_l is None or raw_r is None:
        return (False, ["No thresholds to save."])
    # THE DRAG GUARD: a threshold at or below the trigger's resting value is a
    # brake (or throttle) that is always slightly pressed. Never write one.
    drag = []
    for k, raw, name in (("l2", raw_l, "L2 (brake)"), ("r2", raw_r, "R2 (accel)")):
        floor = _trigcal_floor(m, k)
        if raw <= floor:
            drag.append(f"  {name}: threshold {raw} <= rest {floor} -> would DRAG")
    if drag:
        return (False, ["NOT SAVED - this calibration would drag:"] + drag +
                       ["Release both triggers and press A on AUTO-SET",
                        "(or A on the trigger's row), then SAVE."])
    top_l, top_r = m.get("l2_top") or 0, m.get("r2_top") or 0
    # RAW pad units (0-255, the UI/gauge domain) -> the handler's config
    # units at the file boundary (SDL = 0-32767; HID handlers = 0-255).
    scale = m.get("scale") or 255
    want_l = int(round(raw_l * scale / 255.0))
    want_r = int(round(raw_r * scale / 255.0))
    want_lt = int(round(top_l * scale / 255.0))   # 0 stays 0 = cal off
    want_rt = int(round(top_r * scale / 255.0))
    try:
        with open(RPCS3_PAD_CONFIG) as f:
            lines = f.readlines()
    except OSError as e:
        return (False, [f"cannot read pad config: {e}"])
    if lines and not lines[-1].endswith("\n"):
        lines[-1] += "\n"
    # The 'Trigger Max' keys (GTK-Edition top-end cal) are ABSENT from a
    # config last written by stock RPCS3 (it drops unknown keys on exit).
    # Replace them in place when present; otherwise INSERT each right after
    # its Trigger Threshold line, same indent — a deterministic anchor that
    # already gates the save (hit==2 below).
    in_p1, seen_hdr = False, False
    have_lt = have_rt = False
    for ln in lines:
        if ln and ln[0] not in " \t" and ln.rstrip().endswith(":"):
            in_p1 = not seen_hdr
            seen_hdr = True
        if in_p1:
            s = ln.lstrip()
            if s.startswith("Left Trigger Max:"):
                have_lt = True
            elif s.startswith("Right Trigger Max:"):
                have_rt = True
    out, in_p1, seen_hdr, hit, hit_top = [], False, False, 0, 0
    for ln in lines:
        if ln and ln[0] not in " \t" and ln.rstrip().endswith(":"):
            in_p1 = not seen_hdr
            seen_hdr = True
        inserted = None
        if in_p1:
            s = ln.lstrip()
            indent = ln[:len(ln) - len(s)]
            if s.startswith("Left Trigger Threshold:"):
                ln = f"{indent}Left Trigger Threshold: {want_l}\n"
                hit += 1
                if not have_lt:
                    inserted = f"{indent}Left Trigger Max: {want_lt}\n"
                    hit_top += 1
            elif s.startswith("Right Trigger Threshold:"):
                ln = f"{indent}Right Trigger Threshold: {want_r}\n"
                hit += 1
                if not have_rt:
                    inserted = f"{indent}Right Trigger Max: {want_rt}\n"
                    hit_top += 1
            elif s.startswith("Left Trigger Max:"):
                ln = f"{indent}Left Trigger Max: {want_lt}\n"
                hit_top += 1
            elif s.startswith("Right Trigger Max:"):
                ln = f"{indent}Right Trigger Max: {want_rt}\n"
                hit_top += 1
        out.append(ln)
        if inserted:
            out.append(inserted)
    if hit != 2 or hit_top != 2:
        return (False, [f"Expected 2 threshold + 2 max lines in Player 1,",
                        f"found {hit} + {hit_top}.",
                        "Pad config layout unrecognized - not writing.",
                        "(Is a pad configured in RPCS3 at all?)"])
    bak = RPCS3_PAD_CONFIG + ".etkbak-trigcal"
    try:
        with open(RPCS3_PAD_CONFIG, "rb") as src, open(bak, "wb") as dst:
            dst.write(src.read())
    except OSError:
        bak = None
    tmp = RPCS3_PAD_CONFIG + ".tmp"
    try:
        with open(tmp, "w") as f:
            f.writelines(out)
        os.replace(tmp, RPCS3_PAD_CONFIG)   # atomic on POSIX
    except OSError as e:
        return (False, [f"write failed: {e}"])
    vl, vr, vlt, vrt, _vh, err = _trigcal_read_thresholds()
    if err or vl != want_l or vr != want_r \
            or (vlt or 0) != want_lt or (vrt or 0) != want_rt:
        return (False, ["VERIFY FAILED after write:",
                        err or f"read back L={vl} R={vr} Lmax={vlt} Rmax={vrt},"
                               f" wanted {want_l}/{want_r}/{want_lt}/{want_rt}"])
    m["dirty"] = False

    def _top_str(raw, cfg):
        return f"raw {raw}/255 -> {cfg}" if raw else "off"
    result = [f"Player 1 trigger calibration saved:",
              f"  L2 thr raw {raw_l}/255 -> {want_l} ({m.get('handler', '?')} scale {scale})",
              f"  R2 thr raw {raw_r}/255 -> {want_r}",
              f"  L2 top-end {_top_str(top_l, want_lt)}",
              f"  R2 top-end {_top_str(top_r, want_rt)}",
              "Verified by re-read."]
    if bak:
        result.append(f"Backup: {os.path.basename(bak)}")
    result += ["", "Takes effect on the next game launch.",
               "Top-end cal needs the GTK Edition trigger-cal",
               "build (stock RPCS3 ignores + drops the Max keys)."]
    return (True, result)


def _draw_trigcal_screen(stdscr, state, y, h, w):
    def put(row, col, text, attr=curses.A_NORMAL):
        try:
            stdscr.addstr(row, col, text[:max(0, w - col - 1)], attr)
        except curses.error:
            pass
    m = state.get("trigcal_model") or {}
    cur = state.get("tools_cursor", 0) % len(_TRIGCAL_ROWS)
    put(y, 2, "TRIGGER CALIBRATION  (RPCS3 Player 1)", curses.A_BOLD); y += 1
    put(y, 2, "-" * (w - 4), curses.A_DIM); y += 1
    put(y, 4, f"pad handler: {m.get('handler', '?')}   "
              f"(config scale 0-{m.get('scale', 255)})", curses.A_DIM); y += 1
    if m.get("load_err"):
        put(y, 4, m["load_err"], curses.color_pair(PAIR_CRASH)); y += 1
    y += 1
    for key, label in (("l2", "L2 (brake)"), ("r2", "R2 (accel)")):
        live = m.get(key) or 0
        thr = m.get(key + "_thr") or 0
        top = m.get(key + "_top") or 0
        mn, mx = m.get(key + "_min"), m.get(key + "_max")
        sel = (_TRIGCAL_ROWS[cur] == key)
        bw = max(20, min(64, w - 26))
        fill = int(round(live / 255.0 * bw))
        tpos = min(bw - 1, int(round(thr / 255.0 * (bw - 1))))
        bar = "".join("#" if i < fill else "-" for i in range(bw))
        bar = bar[:tpos] + "|" + bar[tpos + 1:]
        if top:
            # ']' marks the calibrated top-end ceiling; values there = full.
            xpos = min(bw - 1, int(round(top / 255.0 * (bw - 1))))
            bar = bar[:xpos] + "]" + bar[xpos + 1:]
        put(y, 4, "> " if sel else "  ",
            curses.color_pair(1) if sel else curses.A_NORMAL)
        put(y, 6, f"{label:11s}", curses.A_REVERSE if sel else curses.A_BOLD)
        active = live > thr
        put(y, 19, f"[{bar}]",
            curses.color_pair(PAIR_CLEAN) if active else curses.A_NORMAL)
        y += 1
        rest = m.get(key + "_rest")
        env = (f"live {live:3d}   threshold {thr:3d}   rest {rest if rest is not None else '-':>3}"
               f"   min/max {mn if mn is not None else '-'}/{mx if mx is not None else '-'}")
        drags = rest is not None and thr <= rest
        put(y, 19, env, curses.color_pair(PAIR_CRASH) if drags else curses.A_DIM)
        if drags:
            put(y, 19 + len(env) + 2, "DRAG", curses.color_pair(PAIR_CRASH) | curses.A_BOLD)
        y += 1
        # Top-end calibration row (H7b) — its own cursor row so DPAD/A can
        # drive it; shows the saturation ceiling the fork rescales to full.
        sel = (_TRIGCAL_ROWS[cur] == key + "top")
        put(y, 4, "> " if sel else "  ",
            curses.color_pair(1) if sel else curses.A_NORMAL)
        put(y, 6, f"{key.upper()} top-end", curses.A_REVERSE if sel else curses.A_NORMAL)
        topdesc = f"{top:3d}  (full pull rescales to 255)" if top else \
            "off  (A: set from seen max after a full pull)"
        put(y, 19, topdesc, curses.A_BOLD if top else curses.A_DIM)
        y += 1
    y += 1
    sel = (_TRIGCAL_ROWS[cur] == "auto")
    put(y, 4, "> " if sel else "  ",
        curses.color_pair(1) if sel else curses.A_NORMAL)
    put(y, 6, "AUTO-SET  (pull both fully, release, then press A)",
        curses.A_REVERSE if sel else curses.A_NORMAL)
    y += 1
    if m.get("note"):
        put(y, 8, m["note"], curses.A_DIM)
    y += 1
    sel = (_TRIGCAL_ROWS[cur] == "save")
    put(y, 4, "> " if sel else "  ",
        curses.color_pair(1) if sel else curses.A_NORMAL)
    lab = "SAVE to RPCS3 pad config" + ("  [UNSAVED]" if m.get("dirty") else "")
    put(y, 6, lab, curses.A_REVERSE if sel else
        (curses.A_BOLD if m.get("dirty") else curses.A_NORMAL))
    y += 2
    if y < h - 5:
        put(y, 4, "DPAD up/down: row    left/right: value -/+1",
            curses.A_DIM); y += 1
        put(y, 4, f"AUTO: bottom = rest+{_TRIGCAL_MARGIN} (drag fix); top-end = seen max",
            curses.A_DIM); y += 1
        put(y, 4, f"-{_TRIGCAL_TOP_MARGIN} (saturation fix; needs GTK trigger-cal build).",
            curses.A_DIM); y += 1
        put(y, 4, "B: back (discards unsaved changes)", curses.A_DIM)


# === TOOLS TAB — INPUT ===

def _tools_move(state, delta):
    mode = state.get("tools_mode", "menu")
    if mode == "menu":
        state["tools_cursor"] = (state.get("tools_cursor", 0) + delta) % len(_TOOLS_MENU)
    elif mode == "uninstall_list":
        n = len(state.get("tools_games", []))
        if n:
            state["tools_cursor"] = (state.get("tools_cursor", 0) + delta) % n
    elif mode == "cache":
        state["tools_cursor"] = ((state.get("tools_cursor", 0) + delta)
                                 % _cache_selectable(state))
    elif mode == "trigcal":
        state["tools_cursor"] = (state.get("tools_cursor", 0) + delta) % len(_TRIGCAL_ROWS)


def _tools_select(state):
    """A / CONFIRM action. May queue a blocking op via state['tools_action']
    for the main loop to run. Always returns 'continue' (TOOLS never
    save_exits — B from the menu is the only quit path)."""
    mode = state.get("tools_mode", "menu")

    if mode == "menu":
        if state.get("tools_cursor", 0) == _TOOLS_INSTALL_IDX:        # Install
            pkgs, raps = _scan_staging()
            if len(pkgs) == 0:
                state["tools_result"] = (False, [
                    "No package staged.",
                    "",
                    "Drop ONE .pkg file (plus its .rap, if the game",
                    "needs one) into the staging folder:",
                    "  " + PKG_STAGING_DIR,
                    "then choose Install again."])
                state["tools_mode"] = "result"
            elif len(pkgs) > 1:
                state["tools_result"] = (False, [
                    f"{len(pkgs)} packages staged - install one at a time.",
                    "",
                    "Leave only ONE .pkg in the staging folder:",
                    "  " + PKG_STAGING_DIR])
                state["tools_mode"] = "result"
            else:
                pkg = pkgs[0]
                # Every staged licence goes with it: RAPs are keyed by content
                # id, so an extra one is inert and a missing one is not.
                state["tools_pkg"] = (pkg, raps,
                                      _pkg_title_id(pkg) or "unknown")
                state["tools_mode"] = "install_confirm"
        elif state.get("tools_cursor", 0) == _TOOLS_UNINSTALL_IDX:      # Uninstall
            state["tools_games"] = _list_psn_games()
            state["tools_cursor"] = 0
            state["tools_mode"] = "uninstall_list"
        elif state.get("tools_cursor", 0) == _TOOLS_CACHE_IDX:   # Shaders & Caches
            state["tools_mode"] = "cache"
            state["tools_cursor"] = 0
            state["cache_model"] = None
            state["cache_scan_request"] = True       # main loop scans w/ busy frame
        elif state.get("tools_cursor", 0) == _TOOLS_TRIGCAL_IDX:   # Trigger Cal
            state["tools_mode"] = "trigcal"
            state["tools_cursor"] = 0
            state["trigcal_model"] = _trigcal_new_model(state.get("pad_fd"))
        elif state.get("tools_cursor", 0) == _TOOLS_FIRMWARE_IDX:   # Firmware
            pups = _scan_firmware()
            if len(pups) == 0:
                state["tools_result"] = (False, [
                    "No firmware file staged.",
                    "",
                    "Download the official PS3 firmware (PS3UPDAT.PUP)",
                    "from Sony's PS3 system-software page, then drop it",
                    "into the firmware folder:",
                    "  " + FIRMWARE_DROP_DIR,
                    "and choose Install PS3 Firmware again."])
                state["tools_mode"] = "result"
            elif len(pups) > 1:
                state["tools_result"] = (False, [
                    f"{len(pups)} .pup files staged - keep only one.",
                    "",
                    "Leave a single PS3UPDAT.PUP in the folder:",
                    "  " + FIRMWARE_DROP_DIR])
                state["tools_mode"] = "result"
            else:
                state["tools_fw"] = (pups[0], _installed_fw_version())
                state["tools_mode"] = "firmware_confirm"
        elif state.get("tools_cursor", 0) == _TOOLS_UPDATE_IDX:    # Self-update
            state["tools_action"] = ("update_check",)
        elif state.get("tools_cursor", 0) == _TOOLS_BOG_IDX:       # Bog chord
            state["status"] = f"Bog Sampler: {_toggle_bog_chord()}"
        elif state.get("tools_cursor", 0) == _TOOLS_PITLINK_IDX:   # Pitlink
            was = _read_pitlink_state()
            state["status"] = _pitlink_status(was, _toggle_pitlink())
        elif state.get("tools_cursor", 0) == _TOOLS_AUTONOMY_IDX:  # Autonomy
            was = _read_autonomy_state()
            state["status"] = _autonomy_status(was, _toggle_autonomy())
        elif state.get("tools_cursor", 0) == _TOOLS_HUDDASH_IDX:  # HUD dash
            was = _read_hud_dash()
            now = _cycle_hud_dash()
            state["status"] = (f"HUD dash: {HUD_DASH_LABELS[now]} - next game launch"
                               if now != was else
                               f"HUD dash: still {HUD_DASH_LABELS[now]} - could not save")
        # Explicit, not a bare else: an unmatched index must do nothing rather
        # than silently cycle the screenshot chord.
        elif state.get("tools_cursor", 0) == _TOOLS_SCREENSHOT_IDX:  # Screenshot
            state["status"] = f"Screenshot on L1+L2: {_cycle_screenshot_mode()}"

    elif mode == "install_confirm":
        pkg, raps, _tid = state["tools_pkg"]
        state["tools_action"] = ("install", pkg, raps)

    elif mode == "firmware_confirm":
        pup, _ver = state["tools_fw"]
        state["tools_action"] = ("firmware", pup)

    elif mode == "update_confirm":
        state["tools_action"] = ("update_apply", state.get("tools_update") or {})

    elif mode == "update_done":
        # B on the post-update screen = restart Pitstop into the new code.
        # execv never returns; the foot terminal wrapper is preserved.
        try:
            curses.endwin()
        except Exception:
            pass
        os.execv(sys.executable,
                 [sys.executable, os.path.abspath(__file__)] + sys.argv[1:])

    elif mode == "uninstall_list":
        if state.get("tools_games"):
            state["tools_mode"] = "uninstall_confirm"

    elif mode == "uninstall_confirm":
        g = state["tools_games"][state["tools_cursor"]]
        state["tools_action"] = ("uninstall", g)

    elif mode == "cache":
        model = state.get("cache_model") or _cache_model_blank()
        idx = state.get("tools_cursor", 0) % _cache_selectable(state)
        # Width only fits the LABEL, and select reads key/enabled/why — so pass
        # a width wide enough to never truncate rather than plumbing the
        # terminal size into an input handler that has no use for it.
        row = _cache_rows(model, 200)[idx]
        if row["key"] == "back":
            return _tools_back(state)
        if not row["enabled"]:
            # A disabled row explains itself rather than the cursor silently
            # refusing — "nothing happened" is the worst answer a control gives.
            state["tools_result"] = (False, row["why"])
            state["tools_mode"] = "result"
        else:
            # Gate BEFORE the confirm: a refusal must not wear a destructive
            # dialog first. The op re-checks it too (the read window is long).
            busy = _cache_gate_live()
            if busy:
                _cache_toast("NOT CLEARED", busy)
                state["tools_result"] = _cache_busy_result()
                state["tools_mode"] = "result"
            else:
                state["cache_pending"] = row["key"]
                state["tools_mode"] = "cache_confirm"

    elif mode == "cache_confirm":
        state["tools_action"] = ("cache", state.get("cache_pending"),
                                 (state.get("cache_model") or {}).get("current"))

    elif mode == "trigcal":
        m = state.get("trigcal_model") or {}
        row = _TRIGCAL_ROWS[state.get("tools_cursor", 0) % len(_TRIGCAL_ROWS)]
        if row == "auto":
            # Rest floor + margin, per trigger (refused while held). The rest
            # floor is kernel-seeded at screen open and tracks the HIGHEST
            # resting value, so the DS5's wandering nonzero rest cannot sneak
            # under the threshold (car12, 2026-10-08: three saves of 0).
            _trigcal_auto(m)
        elif row in ("l2", "r2"):
            # A on a threshold row = AUTO for that trigger alone.
            _trigcal_auto(m, (row,))
        elif row in ("l2top", "r2top"):
            # A on a top-end row = set from this session's observed max
            # (per-trigger AUTO). No pull seen yet -> leave unchanged.
            k = row[:2]
            mx = m.get(k + "_max")
            if mx is not None and mx >= _TRIGCAL_TOP_FLOOR:
                m[k + "_top"] = 0 if mx >= 255 else max(64, mx - _TRIGCAL_TOP_MARGIN)
                m["dirty"] = True
        elif row == "save":
            state["tools_result"] = _trigcal_save(state)
            state["tools_mode"] = "result"
        # l2/r2 threshold rows also adjust via DPAD left/right

    elif mode == "result":
        state["tools_mode"] = "menu"
        state["tools_cursor"] = 0

    return "continue"


def _tools_back(state):
    """B action. Returns 'quit' only from the top menu (matching the other
    tabs' B-quits-the-app behavior); sub-screens just step back."""
    mode = state.get("tools_mode", "menu")
    if mode == "menu":
        return "quit"
    if mode == "uninstall_confirm":
        state["tools_mode"] = "uninstall_list"
    elif mode == "cache_confirm":
        state["tools_mode"] = "cache"
    elif mode == "cache":
        state["tools_mode"] = "menu"
        state["tools_cursor"] = _TOOLS_CACHE_IDX
    elif mode == "trigcal":
        state["tools_mode"] = "menu"
        state["tools_cursor"] = _TOOLS_TRIGCAL_IDX
    else:
        state["tools_mode"] = "menu"
        state["tools_cursor"] = 0
    return "continue"


def handle_tools_kb(state, ch):
    """Keyboard input for TOOLS. Tab-switch keys [/] intercepted upstream."""
    if ch == ord('q') or ch == ord('Q'):
        return "quit"
    if ch == curses.KEY_UP:
        _tools_move(state, -1)
    elif ch == curses.KEY_DOWN:
        _tools_move(state, 1)
    elif ch == curses.KEY_LEFT and state.get("tools_mode") == "trigcal":
        _trigcal_adjust(state, -1)
    elif ch == curses.KEY_RIGHT and state.get("tools_mode") == "trigcal":
        _trigcal_adjust(state, 1)
    elif ch == ord('\n') or ch == ord('s'):
        return _tools_select(state)
    elif ch in (curses.KEY_BACKSPACE, 8, 127):
        return _tools_back(state)
    return "continue"


def handle_tools_pad(state, etype, code, val):
    """Gamepad input for TOOLS. L1/R1 intercepted upstream for tabs.
    Trigger-axis events (ABS_Z/ABS_RZ) never reach here — the main loop's
    bounded drain folds them into the trigcal model directly. DPAD
    left/right is only consumed on the trigcal screen (threshold nudge)."""
    if etype == EV_KEY and val == 1 and code == BTN_CONFIRM:
        return _tools_select(state)
    if etype == EV_KEY and val == 1 and code == BTN_BACK:
        return _tools_back(state)
    if etype == EV_ABS and code == ABS_HAT0Y:
        if val == -1:
            _tools_move(state, -1)
        elif val == 1:
            _tools_move(state, 1)
    if (etype == EV_ABS and code == ABS_HAT0X
            and state.get("tools_mode") == "trigcal"):
        if val == -1:
            _trigcal_adjust(state, -1)
        elif val == 1:
            _trigcal_adjust(state, 1)
    return "continue"


# === DRIVER TAB (Turnip env-var dials) ===
#
# Surfaces the Mesa/Turnip knobs that the Stage IV audit named — the untested
# big lever TU_AUTOTUNE_ALGO plus the TU_DEBUG isolation ladder — as gamepad
# dials. They inject via profile.d (TURNIP_PROFILE_D), effective next launch,
# and stamp active_tune.txt so the ledger can attribute genuine-play sessions
# to their dial set. Discipline lives in the UI copy: one knob per soak.

_AUTOTUNE_VALUES = ("default", "bandwidth", "profiled", "profiled_imm",
                    "prefer_sysmem", "prefer_gmem")
_TU_DEBUG_PRIMARY = ("nolrz", "noubwc", "sysmem", "gmem")        # isolation ladder
_TU_DEBUG_ADVANCED = ("nobin", "forcebin", "nocb",
                      "noconcurrentresolves", "syncdraw", "flushall",
                      # ETK LSD gears — lighter-than-syncdraw barriers; REQUIRE
                      # the fork driver (.so). Inert on stock Turnip.
                      # Patch #2: sdgate = depth-clean gated to depth-writing
                      # draws (the scalpel); sdclean = depth-clean alone.
                      "sddepth", "sdmem", "sdme", "sdclean", "sdgate",
                      # Patch #7 (gtk 0.5+): widen upstream's A630/A650
                      # EARLY_Z_LATE_Z hang workaround past its D32S8 format gate.
                      # zlatez adds D24_UNORM_S8_UINT (our Z24S8 target); zlatezany
                      # drops the format gate entirely. First fork gear that is NOT
                      # a resolve mechanism — it targets the fragment stage, which
                      # is where the decode says the fault lives. UNVALIDATED:
                      # run the dimlog probe below FIRST (see DIAGNOSTIC row).
                      "zlatez", "zlatezany",
                      # Patch #3 "B" cure-candidate: cap the a6xx depth CCU cache
                      # size (FULL->HALF/QUARTER) to attack the DEPTH_CACHE=FULL
                      # boss-resolve saturation. (FALSIFIED — cache-size isn't the
                      # lever; quarter is worse. Kept for the record.)
                      "ccuhalf", "ccuquarter",
                      # Patch #3 "A" cure-candidate: dsbypass routes depth-STORING
                      # renderpasses to sysmem to bypass the GMEM depth resolve
                      # (missed the boss's alignment-driven resolve). dsany is the
                      # refinement: ANY depth-attachment pass -> sysmem (catches the
                      # boss pass). REQUIRES the gtk fork .so.
                      "dsbypass", "dsany")

# --- DIAGNOSTIC flags (always visible, NOT behind Advanced) ----------------
# These don't change how the driver renders — they only make it report. They
# sit outside the ROAD FEEL stability<->performance axis on purpose: a
# diagnostic is orthogonal to a tuning trade, and burying it in Advanced is
# what made the cheap falsification step easy to skip.
#
# dimlog (REQUIRES a gtk fork .so; inert on stock Turnip):
#   - GMEM render dims + ragged remainder at tiling setup ("[ETK dimlog]")
#   - on gtk 0.5+, the zlatez reachability probe ("[ETK zlatez] hazard state
#     reached: ... depth_format=..."), which fires with NO z-gear set. If that
#     line never appears on a session, zlatez/zlatezany are inert and the
#     hypothesis is falsified for one session instead of an N>=3 A/B.
_TU_DEBUG_DIAG = ("dimlog",)

_TU_DEBUG_KNOWN = (set(_TU_DEBUG_PRIMARY) | set(_TU_DEBUG_ADVANCED)
                   | set(_TU_DEBUG_DIAG))


# --- ROAD FEEL dial (the simple DRIVER view) -------------------------------
# Translates the cryptic TU_DEBUG gears into three plain stops on a
# stability<->performance axis. Each stop sets tu_debug to a PROVEN combo
# (etk-turnip-gtk/GEARS.md). Since 0.9.0 the top stop is zlatez — the dial
# the kit SHIPS (config/097-etk-turnip-dials.default, seeded by install.sh
# and baked into the card): it works the fragment-stage Z24S8 hazard the
# fault decode points at rather than paying a resolve barrier, and it drew
# the fewest anti-lock rescues in the field. syncdraw's "proven crash floor"
# rested on a measurement from before the anti-lock net and the 7.2 chassis
# (operator ruling 2026-09-03); it stays one Advanced toggle away. sddepth is
# the validated FPS-recovery gear (lighter, more wedge-prone — the anti-lock
# net absorbs those as SURVIVED rescues); no barrier is stock/leanest. The
# falsified lighter gears (sdmem/sdme) are deliberately NOT offered here.
_DIAL_STOPS = (
    ("Max Stability",   "zlatez - the shipped default; fewest anti-lock rescues", {"zlatez"}),
    ("Balanced",        "sddepth - more FPS in heavy scenes; anti-lock covers the wedges", {"sddepth"}),
    ("Max Performance", "no barrier - leanest, most FPS; leans hardest on anti-lock", set()),
)


def _dial_index(model):
    """Which ROAD FEEL stop the live tu_debug matches EXACTLY, or None
    ('Custom' — a hand-mixed / experimental flag set from Advanced).

    Diagnostic flags are excluded from the match: they don't change how the
    driver renders, so a probe like dimlog must not knock the dial off its
    stop (which would also auto-open Advanced in _driver_load). 'Max Stability
    + dimlog' is still Max Stability."""
    td = model["tu_debug"] - set(_TU_DEBUG_DIAG)
    for i, (_lbl, _desc, s) in enumerate(_DIAL_STOPS):
        if td == s:
            return i
    return None


def _driver_default_model():
    return {"autotune_idx": 0, "tu_debug": set(),
            "show_advanced": False, "applied_sig": "default",
            # BUILD selector: which .so binds over stock (reboot-gated).
            "builds": [STOCK_BUILD], "build_idx": 0,
            "selected_build": STOCK_BUILD,   # persisted pending pick
            "loaded_build": STOCK_BUILD,     # live (what's bound now)
            "reboot_arm": False}             # two-press guard on REBOOT


def _driver_sig(model):
    """Compact, stable signature for active_tune.txt + the ledger tune_tag.
    'default' when nothing is set; flags sorted so the tag is order-stable."""
    parts = []
    av = _AUTOTUNE_VALUES[model["autotune_idx"]]
    if av != "default":
        parts.append("autotune=" + av)
    flags = sorted(model["tu_debug"])
    if flags:
        parts.append("tu_debug=" + ",".join(flags))
    return ";".join(parts) if parts else "default"


def _driver_load(state):
    """Read the live dial state from the rig's profile.d injection into
    state['driver_model']. Tolerant of a missing file (= all default)."""
    model = _driver_default_model()
    try:
        with open(TURNIP_PROFILE_D) as f:
            for ln in f:
                ln = ln.strip()
                if ln.startswith("export TU_AUTOTUNE_ALGO="):
                    v = ln.split("=", 1)[1].strip().strip('"')
                    if v in _AUTOTUNE_VALUES:
                        model["autotune_idx"] = _AUTOTUNE_VALUES.index(v)
                elif ln.startswith("export TU_DEBUG="):
                    v = ln.split("=", 1)[1].strip().strip('"')
                    model["tu_debug"] = {f for f in v.split(",")
                                         if f in _TU_DEBUG_KNOWN}
    except OSError:
        pass
    # Open Advanced automatically only when the live tune ISN'T a simple ROAD
    # FEEL stop (a hand-mixed / experimental flag set the dial can't show) —
    # a plain syncdraw / sddepth / none tune stays on the simple dial view.
    if _dial_index(model) is None and model["tu_debug"]:
        model["show_advanced"] = True
    model["applied_sig"] = _driver_sig(model)
    # BUILD selector state: catalog + the persisted pick + the live bind.
    builds = _list_builds()
    selected = _read_build_pointer(TURNIP_SELECTED_FILE) or STOCK_BUILD
    loaded = _read_build_pointer(TURNIP_LOADED_FILE) or STOCK_BUILD
    # A pick naming a build no longer staged (retired from the two-driver
    # catalog) reads as stock: etk-turnip-bind.sh binds stock for it and
    # rewrites `selected` to stock at its next run, so this agrees with the bind.
    if selected not in builds:
        selected = STOCK_BUILD
    model["builds"] = builds
    model["selected_build"] = selected
    model["loaded_build"] = loaded
    model["build_idx"] = builds.index(selected)
    model["reboot_arm"] = False
    state["driver_model"] = model
    state.setdefault("driver_cursor", 0)
    state.setdefault("driver_scroll", 0)
    state["driver_notice"] = None


def _driver_apply(model):
    """Write the profile.d injection + the active_tune tag. All-default removes
    the injection so Turnip reverts to its built-in autotune. Effective on the
    NEXT game launch. Returns (ok, lines)."""
    av = _AUTOTUNE_VALUES[model["autotune_idx"]]
    flags = sorted(model["tu_debug"])
    sig = _driver_sig(model)
    try:
        if sig == "default":
            try:
                os.remove(TURNIP_PROFILE_D)
            except OSError:
                pass
        else:
            out = ["# ETK Turnip dials — written by Pitstop DRIVER tab.",
                   "# Sourced by /etc/profile at game launch; survives reboot.",
                   "# tune_tag: " + sig]
            if av != "default":
                out.append("export TU_AUTOTUNE_ALGO=" + av)
            if flags:
                out.append("export TU_DEBUG=" + ",".join(flags))
            os.makedirs(os.path.dirname(TURNIP_PROFILE_D), exist_ok=True)
            with open(TURNIP_PROFILE_D, "w") as f:
                f.write("\n".join(out) + "\n")
        os.makedirs(os.path.dirname(ACTIVE_TUNE_FILE), exist_ok=True)
        with open(ACTIVE_TUNE_FILE, "w") as f:
            f.write(sig + "\n")
        model["applied_sig"] = sig
        return True, [sig]
    except OSError as e:
        _log(f"driver apply failed: {e}")
        return False, [str(e)[:60]]


def _build_pending(model):
    """The build the cursor currently points at (pending pick)."""
    return model["builds"][model["build_idx"] % len(model["builds"])]


def _build_dirty(model):
    """Pending pick differs from what's persisted in `selected`."""
    return _build_pending(model) != model["selected_build"]


def _build_reboot_pending(model):
    """Persisted pick differs from what's actually bound — a reboot will
    change the live driver. (Distinct from _build_dirty, which is unsaved.)"""
    return model["selected_build"] != model["loaded_build"]


def _build_apply(model):
    """Persist the BUILD pick to /storage/turnip/selected. Takes effect on the
    NEXT cold boot (etk-turnip-bind.sh rebinds at boot — a live bind-mount can't
    hot-swap an in-use driver). 'stock' is written verbatim (= unbind). Returns
    (ok, msg)."""
    pick = _build_pending(model)
    try:
        os.makedirs(TURNIP_DIR, exist_ok=True)
        with open(TURNIP_SELECTED_FILE, "w") as f:
            f.write(pick + "\n")
        model["selected_build"] = pick
        return True, pick
    except OSError as e:
        _log(f"build apply failed: {e}")
        return False, str(e)[:60]


def _reboot_rig():
    """Cold-boot the rig so etk-turnip-bind.sh binds the freshly-selected build.
    The only honest validation of a driver swap (always-reboot gate)."""
    try:
        subprocess.Popen(["sh", "-c", "sleep 1; systemctl reboot"])
        return True
    except Exception as e:
        _log(f"reboot failed: {e}")
        return False


def _driver_rows(model):
    """Flat selectable-row list, rebuilt each frame so draw + input agree.
    Each entry = (kind, payload). The BUILD selector leads (it's the bigger
    lever — which driver), then the env-var dials that tune it."""
    rows = [("build", None), ("build_apply", None), ("reboot", None),
            ("dial", None)]
    # Diagnostics sit above Advanced, always reachable: the dimlog probe is the
    # cheap falsification step that comes BEFORE an N>=3 A/B, so it must not be
    # hidden behind a disclosure toggle.
    rows += [("diag", f) for f in _TU_DEBUG_DIAG]
    rows += [("advanced", None)]
    if model["show_advanced"]:
        rows += [("autotune", None)]
        rows += [("flag", f) for f in _TU_DEBUG_PRIMARY]
        rows += [("flag", f) for f in _TU_DEBUG_ADVANCED]
    rows += [("apply", None), ("reset", None)]
    return rows


def draw_driver(stdscr, state):
    """DRIVER tab — Turnip env-var dials. Global (not per-game): injected via
    profile.d, effective next launch. No ETK_NO_TARGET gate (driver knobs are
    title-independent)."""
    if state.get("driver_model") is None:
        _driver_load(state)
    model = state["driver_model"]
    h, w = stdscr.getmaxyx()
    rows = _driver_rows(model)
    cursor = state.get("driver_cursor", 0) % len(rows)
    state["driver_cursor"] = cursor
    sig = _driver_sig(model)
    applied = model.get("applied_sig", "default")
    dirty = sig != applied

    def put(r, c, t, a=curses.A_NORMAL):
        try:
            stdscr.addstr(r, c, t[:max(0, w - c - 1)], a)
        except curses.error:
            pass

    y = 2
    put(y, 2, _chassis_string(), curses.A_DIM); y += 1
    put(y, 2, "TURNIP DRIVER", curses.A_BOLD); y += 1
    put(y, 2, "-" * (w - 4), curses.A_DIM); y += 1
    put(y, 4, f"Loaded now: {driver_string()}", curses.A_BOLD); y += 1
    put(y, 4, "BUILD picks the .so (reboot to load); dials tune it next launch.",
        curses.A_DIM); y += 1

    cap = max(1, (h - y) - 7)
    # Cursor-follows-scroll window (same pattern as draw_telemetry). Without it
    # a row list taller than the pane clips the advanced flags + APPLY out of
    # reach — the 2026-06-18 DRIVER-tab scroll regression. cursor is an absolute
    # index into rows; keep it inside [scroll, scroll+cap).
    scroll = state.get("driver_scroll", 0)
    if cursor < scroll:
        scroll = cursor
    elif cursor >= scroll + cap:
        scroll = cursor - cap + 1
    scroll = max(0, min(scroll, max(0, len(rows) - cap)))
    state["driver_scroll"] = scroll
    if scroll > 0:
        put(y - 1, w - 10, "(more ^)", curses.A_DIM)
    for vis_i, (kind, payload) in enumerate(rows[scroll:scroll + cap]):
        i = scroll + vis_i
        sel = (i == cursor)
        base = curses.A_REVERSE if sel else curses.A_NORMAL
        put(y, 4, "> " if sel else "  ",
            curses.color_pair(1) if sel else curses.A_NORMAL)
        if kind == "build":
            pend = _build_pending(model)
            mark = " *" if _build_dirty(model) else ""
            put(y, 6, f"DRIVER BUILD   < {_build_label(pend)} >{mark}", base)
        elif kind == "build_apply":
            bd = _build_dirty(model)
            put(y, 6, "Apply build" + ("   *unsaved pick*" if bd else
                      ("   (reboot to load)" if _build_reboot_pending(model)
                       else "   (no change)")),
                base | curses.A_BOLD)
        elif kind == "reboot":
            armed = model.get("reboot_arm")
            put(y, 6, "REBOOT to load build" + ("   CONFIRM?" if armed else ""),
                base | (curses.A_BOLD if armed else curses.A_DIM))
        elif kind == "dial":
            di = _dial_index(model)
            lbl = _DIAL_STOPS[di][0] if di is not None else "Custom (Advanced)"
            put(y, 6, f"ROAD FEEL   < {lbl} >", base | curses.A_BOLD)
        elif kind == "autotune":
            put(y, 6, f"TU_AUTOTUNE_ALGO   < {_AUTOTUNE_VALUES[model['autotune_idx']]} >", base)
        elif kind == "flag":
            on = payload in model["tu_debug"]
            tail = curses.color_pair(PAIR_CLEAN) if (on and not sel) else base
            put(y, 6, f"TU_DEBUG  {'[x]' if on else '[ ]'} {payload}", tail)
        elif kind == "diag":
            on = payload in model["tu_debug"]
            tail = curses.color_pair(PAIR_CLEAN) if (on and not sel) else base
            put(y, 6, f"DIAGNOSTIC  {'[x]' if on else '[ ]'} {payload}"
                      "   (logs only; needs fork .so)", tail)
        elif kind == "advanced":
            put(y, 6, f"Advanced flags  {'v' if model['show_advanced'] else '>'}",
                base | curses.A_DIM)
        elif kind == "apply":
            put(y, 6, "APPLY" + ("   *unsaved changes*" if dirty else "   (no change)"),
                base | curses.A_BOLD)
        elif kind == "reset":
            put(y, 6, "Reset to default", base)
        y += 1
    if scroll + cap < len(rows):
        put(y, w - 10, "(more v)", curses.A_DIM)
    y += 1
    di = _dial_index(model)
    feel = (_DIAL_STOPS[di][1] if di is not None
            else "Custom - raw flags set via Advanced")
    put(y, 4, "Road feel: " + feel, curses.A_DIM); y += 1
    loaded_lbl = _build_label(model["loaded_build"])
    sel_lbl = _build_label(model["selected_build"])
    if _build_reboot_pending(model):
        put(y, 4, f"Build   : {loaded_lbl} loaded -> {sel_lbl} on reboot",
            curses.color_pair(PAIR_RECOV) | curses.A_BOLD); y += 1
    else:
        put(y, 4, f"Build   : {loaded_lbl} loaded", curses.A_DIM); y += 1
    put(y, 4, "Pending : " + sig, curses.A_BOLD); y += 1
    put(y, 4, "Applied : " + applied, curses.A_DIM); y += 1
    notice = state.get("driver_notice")
    if notice:
        ok, msg = notice
        put(y, 4, msg[:w - 6],
            curses.color_pair(PAIR_CLEAN if ok else PAIR_CRASH) | curses.A_BOLD)
    elif _build_dirty(model):
        put(y, 4, "Apply build to save the pick, then REBOOT to load it.",
            curses.color_pair(PAIR_RECOV))
    elif dirty:
        put(y, 4, "APPLY to write — takes effect next game launch.",
            curses.color_pair(PAIR_RECOV))


def _driver_move(state, delta):
    rows = _driver_rows(state["driver_model"])
    state["driver_cursor"] = (state.get("driver_cursor", 0) + delta) % len(rows)
    state["driver_model"]["reboot_arm"] = False  # leaving the row disarms it
    state["driver_notice"] = None


def _driver_adjust(state, delta):
    """Left/Right on the BUILD row cycles the catalog; on the autotune row
    cycles its value; on a flag row toggles it (direction-agnostic)."""
    model = state["driver_model"]
    rows = _driver_rows(model)
    kind, payload = rows[state.get("driver_cursor", 0) % len(rows)]
    if kind == "build":
        model["build_idx"] = (model["build_idx"] + delta) % len(model["builds"])
        model["reboot_arm"] = False
        state["driver_notice"] = None
    elif kind == "dial":
        _driver_set_dial(state, delta)
    elif kind == "autotune":
        model["autotune_idx"] = (model["autotune_idx"] + delta) % len(_AUTOTUNE_VALUES)
        state["driver_notice"] = None
    elif kind in ("flag", "diag"):
        _driver_toggle_flag(state, payload)


def _driver_set_dial(state, delta):
    """Cycle the ROAD FEEL dial and set tu_debug to that stop's proven combo.
    From 'Custom', a step enters the ladder at the nearest end."""
    model = state["driver_model"]
    idx = _dial_index(model)
    if idx is None:
        idx = 0 if delta >= 0 else len(_DIAL_STOPS) - 1
    else:
        idx = (idx + delta) % len(_DIAL_STOPS)
    model["tu_debug"] = set(_DIAL_STOPS[idx][2])
    state["driver_notice"] = None


def _driver_toggle_flag(state, flag):
    s = state["driver_model"]["tu_debug"]
    s.discard(flag) if flag in s else s.add(flag)
    state["driver_notice"] = None


def _driver_select(state):
    """CONFIRM on the focused row."""
    model = state["driver_model"]
    rows = _driver_rows(model)
    kind, payload = rows[state.get("driver_cursor", 0) % len(rows)]
    if kind != "reboot":
        model["reboot_arm"] = False
    if kind == "build":
        # CONFIRM also cycles the catalog (parity with the dpad), so a one-build
        # catalog still reads as "stock <-> build" without needing left/right.
        model["build_idx"] = (model["build_idx"] + 1) % len(model["builds"])
        state["driver_notice"] = None
    elif kind == "build_apply":
        ok, msg = _build_apply(model)
        if ok:
            note = (f"BUILD SET: {_build_label(msg)} — REBOOT to load"
                    if _build_reboot_pending(model)
                    else f"BUILD SET: {_build_label(msg)} (already loaded)")
            state["driver_notice"] = (True, note)
        else:
            state["driver_notice"] = (False, "BUILD SET FAILED: " + msg)
    elif kind == "reboot":
        if not model.get("reboot_arm"):
            model["reboot_arm"] = True
            state["driver_notice"] = (True, "Press CONFIRM again to REBOOT now.")
        else:
            model["reboot_arm"] = False
            ok = _reboot_rig()
            state["driver_notice"] = (ok, "REBOOTING…" if ok else "REBOOT FAILED")
    elif kind in ("flag", "diag"):
        _driver_toggle_flag(state, payload)
    elif kind == "dial":
        _driver_set_dial(state, 1)
    elif kind == "advanced":
        model["show_advanced"] = not model["show_advanced"]
        state["driver_notice"] = None
    elif kind == "reset":
        model["autotune_idx"] = 0
        model["tu_debug"] = set()
        state["driver_notice"] = None
    elif kind == "apply":
        ok, info = _driver_apply(model)
        state["driver_notice"] = (ok, ("APPLIED: " + info[0] + " — effective next launch"
                                       if ok else "APPLY FAILED: " + info[0]))
    return "continue"


def handle_driver_pad(state, etype, code, val):
    """Gamepad input for DRIVER. L1/R1 intercepted upstream for tabs."""
    if state.get("driver_model") is None:
        _driver_load(state)
    if etype == EV_KEY and val == 1 and code == BTN_CONFIRM:
        return _driver_select(state)
    if etype == EV_KEY and val == 1 and code == BTN_BACK:
        return "quit"
    if etype == EV_ABS and code == ABS_HAT0Y and val != 0:
        _driver_move(state, 1 if val == 1 else -1)
    elif etype == EV_ABS and code == ABS_HAT0X and val != 0:
        _driver_adjust(state, 1 if val == 1 else -1)
    return "continue"


def handle_driver_kb(state, ch):
    """Keyboard input for DRIVER (dev/desktop parity with the pad)."""
    if state.get("driver_model") is None:
        _driver_load(state)
    if ch in (ord('q'), ord('Q')):
        return "quit"
    if ch == curses.KEY_UP:
        _driver_move(state, -1)
    elif ch == curses.KEY_DOWN:
        _driver_move(state, 1)
    elif ch == curses.KEY_LEFT:
        _driver_adjust(state, -1)
    elif ch == curses.KEY_RIGHT:
        _driver_adjust(state, 1)
    elif ch in (ord('\n'), ord(' ')):
        return _driver_select(state)
    return "continue"


# === POWER TAB (CPU/GPU governors + clock pinning) ===
#
# Runtime sysfs power knobs — NO OC (the OPP table caps every pulldown at rated
# max). Schema in power_profiles.json: knobs (OPP-bounded options) + named presets
# (RACE/BALANCED/COOL). Picking a preset sets every knob; overriding a knob flips
# the preset to CUSTOM (ECU-map behaviour). APPLY writes the resolved path<TAB>value
# set to POWER_PROFILE_FILE (etk-power.service re-applies at boot — govs/freqs reset
# on reboot) AND writes them live now. Stamps pwr= into the ledger. thermal_d's PIT
# cooldown still overrides on overheat, then returns to this profile.

_POWER_SCHEMA_CACHE = None


def _power_schema():
    global _POWER_SCHEMA_CACHE
    if _POWER_SCHEMA_CACHE is None:
        try:
            with open(POWER_PROFILES_JSON) as f:
                _POWER_SCHEMA_CACHE = json.load(f)
        except Exception as e:
            _log(f"power schema load failed: {e}")
            _POWER_SCHEMA_CACHE = {"knobs": [], "presets": []}
    return _POWER_SCHEMA_CACHE


def _power_knob(schema, kid):
    for k in schema.get("knobs", []):
        if k["id"] == kid:
            return k
    return None


def _power_opt_label(knob, value):
    for o in (knob or {}).get("options", []):
        if o["v"] == value:
            return o["l"]
    return value


def _power_match_preset(schema, values):
    """The preset id whose values all match the current knobs, else 'CUSTOM'."""
    for p in schema.get("presets", []):
        if all(values.get(k) == v for k, v in p["values"].items()):
            return p["id"]
    return "CUSTOM"


def _power_read_saved():
    """(pwr_tag, {knob_id: value}) from POWER_PROFILE_FILE — the persisted state.
    Knob values live in '# knob <id> <value>' records so the boot applier (which
    only reads the path<TAB>value lines) and the UI share one source of truth."""
    tag = None
    vals = {}
    try:
        with open(POWER_PROFILE_FILE) as f:
            for ln in f:
                ln = ln.rstrip("\n")
                if ln.startswith("# pwr="):
                    tag = ln.split("=", 1)[1].strip()
                elif ln.startswith("# knob "):
                    parts = ln.split()
                    if len(parts) >= 4:
                        vals[parts[2]] = parts[3]
    except OSError:
        pass
    return tag, vals


def _power_preset_values(schema, preset_id):
    for p in schema.get("presets", []):
        if p["id"] == preset_id:
            return dict(p["values"])
    return None


def _power_load(state):
    schema = _power_schema()
    saved_tag, saved_vals = _power_read_saved()
    vals = _power_preset_values(schema, "BALANCED") or {
        k["id"]: (k["options"][0]["v"] if k.get("options") else "")
        for k in schema.get("knobs", [])}
    vals.update({k: v for k, v in saved_vals.items() if _power_knob(schema, k)})
    # Knobs the presets deliberately omit (e.g. `grid`: presets don't define it so
    # the preset identity / pwr= tag is unaffected by the rung) still need a value
    # for the UI row and the profile record — default to their first option.
    for k in schema.get("knobs", []):
        vals.setdefault(k["id"], k["options"][0]["v"] if k.get("options") else "")
    state["power_model"] = {
        "schema": schema,
        "values": vals,
        "saved_values": dict(vals) if saved_tag else {},
        "applied_tag": saved_tag or "none",
    }
    state.setdefault("power_cursor", 0)
    state.setdefault("power_scroll", 0)
    state["power_notice"] = None


def _power_rows(model):
    rows = [("preset", None)]
    rows += [("knob", k["id"]) for k in model["schema"].get("knobs", [])]
    rows += [("apply", None), ("reset", None)]
    return rows


def _power_cur_preset(model):
    return _power_match_preset(model["schema"], model["values"])


def _power_tag(model):
    p = _power_cur_preset(model)
    tag = p.lower() if p != "CUSTOM" else "custom"
    # GRID rides the tag as a suffix (race+gA) instead of a preset flip: presets
    # omit the grid knob, so the rung never mushes preset identity to CUSTOM and
    # the ledger's pwr= column attributes both dimensions in one token.
    g = model["values"].get("grid")
    if g and g != "off":
        tag += "+g" + g
    # The GPU ceiling rides the tag the same way (race+c587): presets omit it, and its
    # first option is the OPP top (no cap), so an uncapped profile's tag is unchanged.
    k = _power_knob(model["schema"], "gpu_ceiling")
    c = model["values"].get("gpu_ceiling")
    if k and k.get("options") and c and c != k["options"][0]["v"]:
        tag += "+c" + str(int(c) // 1000000)
    # Any other preset-omitted knob carrying a "tag" rides the same way when it leaves its first
    # (stock) option: race+idleoff, race+ufspin (GT5 hunt arms, 2026-10-11).
    for kn in model["schema"].get("knobs", []):
        v = model["values"].get(kn["id"])
        if kn.get("tag") and kn.get("options") and v and v != kn["options"][0]["v"]:
            tag += "+" + kn["tag"]
    return tag


def _power_dirty(model):
    return model["values"] != model.get("saved_values")


def _power_cycle_preset(model, delta):
    presets = [p["id"] for p in model["schema"].get("presets", [])]
    if not presets:
        return
    cur = _power_cur_preset(model)
    i = presets.index(cur) if cur in presets else 0
    pv = _power_preset_values(model["schema"], presets[(i + delta) % len(presets)])
    if pv:
        model["values"].update(pv)


def _power_cycle_knob(model, kid, delta):
    k = _power_knob(model["schema"], kid)
    if not k or not k.get("options"):
        return
    opts = [o["v"] for o in k["options"]]
    cur = model["values"].get(kid, opts[0])
    i = opts.index(cur) if cur in opts else 0
    model["values"][kid] = opts[(i + delta) % len(opts)]


def _power_apply(model):
    """Persist the resolved profile + apply live to sysfs. Returns (ok, msg)."""
    schema = model["schema"]
    vals = model["values"]
    tag = _power_tag(model)
    out = ["# ETK POWER profile — written by Pitstop POWER tab.",
           "# Re-applied at boot by etk-power.service (govs/freqs reset on reboot).",
           "# pwr=" + tag]
    writes = []
    for k in schema.get("knobs", []):
        v = vals.get(k["id"])
        if v is None:
            continue
        out.append(f"# knob {k['id']} {v}")
        for p in k.get("paths", []):
            writes.append((p, v))
    out += [f"{p}\t{v}" for p, v in writes]
    try:
        os.makedirs(POWER_DIR, exist_ok=True)
        with open(POWER_PROFILE_FILE, "w") as f:
            f.write("\n".join(out) + "\n")
    except OSError as e:
        _log(f"power apply write failed: {e}")
        return False, str(e)[:60]
    live = 0
    for p, v in writes:
        try:
            with open(p, "w") as f:
                f.write(v)
            live += 1
        except OSError:
            pass  # a knob may reject live (min/max ordering); the boot applier retries
    # GRID knob has no sysfs path — its engine is bin/grid_apply.sh (thread
    # affinity on the live emulator). Apply the rung now (fail-silent, non-
    # blocking; a no-game state is a clean no-op) — thermal_d re-asserts it at
    # every ignition, which is what makes the knob reboot-safe.
    g = vals.get("grid")
    if g is not None:
        try:
            subprocess.Popen([os.path.join(ETK_ROOT, "bin", "grid_apply.sh"), g],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except Exception:
            pass
    gov_note = _power_rocknix_gov(vals.get("cpu_gov"))
    model["saved_values"] = dict(vals)
    model["applied_tag"] = tag
    return True, f"{tag} — {live}/{len(writes)} knobs live + reboot-safe{gov_note}"


def _power_rocknix_gov(gov):
    """Hand the POWER CPU governor to ROCKNIX's ps3.cpugovernor so runemu applies it at the
    next launch (a sysfs write alone is undone by runemu's per-launch governor). Fail-silent:
    returns a footer suffix, '' when there is nothing to do or ROCKNIX's functions are absent."""
    if not gov or not os.path.exists(ROCKNIX_FUNCS):
        return ""
    try:
        r = subprocess.run(["bash", "-c", '. "$1" && set_setting ps3.cpugovernor "$2"', "_", ROCKNIX_FUNCS, gov],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)
        return f" + games: {gov}" if r.returncode == 0 else " (games: governor NOT set)"
    except Exception:
        return " (games: governor NOT set)"


def draw_power(stdscr, state):
    """POWER tab — schema-driven gov/clock dials with named presets. Global
    (not per-game); applied live + boot-persistent."""
    if state.get("power_model") is None:
        _power_load(state)
    model = state["power_model"]
    h, w = stdscr.getmaxyx()
    rows = _power_rows(model)
    cursor = state.get("power_cursor", 0) % max(1, len(rows))
    state["power_cursor"] = cursor
    dirty = _power_dirty(model)
    cur_preset = _power_cur_preset(model)
    raw_build = os.environ.get('ETK_BUILD_TYPE', 'FULL') == 'RAW'

    def put(r, c, t, a=curses.A_NORMAL):
        try:
            stdscr.addstr(r, c, t[:max(0, w - c - 1)], a)
        except curses.error:
            pass

    y = 2
    put(y, 2, _chassis_string(), curses.A_DIM); y += 1
    put(y, 2, "POWER PROFILE", curses.A_BOLD); y += 1
    put(y, 2, "-" * (w - 4), curses.A_DIM); y += 1
    put(y, 4, "CPU/GPU governors + clock pinning — no OC (OPP-capped). Live + reboot-safe.",
        curses.A_DIM); y += 1
    put(y, 4, "Coordinates with thermal_d: PIT cooldown overrides, then returns here.",
        curses.A_DIM); y += 1

    cap = max(1, (h - y) - 7)
    scroll = state.get("power_scroll", 0)
    if cursor < scroll:
        scroll = cursor
    elif cursor >= scroll + cap:
        scroll = cursor - cap + 1
    scroll = max(0, min(scroll, max(0, len(rows) - cap)))
    state["power_scroll"] = scroll
    if scroll > 0:
        put(y - 1, w - 10, "(more ^)", curses.A_DIM)
    for vis_i, (kind, payload) in enumerate(rows[scroll:scroll + cap]):
        i = scroll + vis_i
        sel = (i == cursor)
        base = curses.A_REVERSE if sel else curses.A_NORMAL
        put(y, 4, "> " if sel else "  ",
            curses.color_pair(1) if sel else curses.A_NORMAL)
        if kind == "preset":
            put(y, 6, f"PRESET   < {cur_preset} >", base | curses.A_BOLD)
            if not sel:
                for p in model["schema"].get("presets", []):
                    if p["id"] == cur_preset:
                        put(y, 32, p.get("desc", "")[:w - 34], curses.A_DIM)
                        break
        elif kind == "knob":
            k = _power_knob(model["schema"], payload)
            lbl = _power_opt_label(k, model["values"].get(payload, ""))
            put(y, 6, f"{k['label']:<16} < {lbl} >", base)
            if k.get("note") and not sel:
                put(y, 46, k["note"][:w - 48], curses.A_DIM)
        elif kind == "apply":
            put(y, 6, "APPLY" + ("   *unsaved*" if dirty else "   (no change)"),
                base | curses.A_BOLD)
        elif kind == "reset":
            put(y, 6, "Reset to BALANCED", base)
        y += 1
    if scroll + cap < len(rows):
        put(y, w - 10, "(more v)", curses.A_DIM)
    y += 1
    put(y, 4, f"Active : {model['applied_tag']}    Ledger : pwr={_power_tag(model)}",
        curses.A_BOLD); y += 1
    put(y, 4, "Thermal guard: " + ("ARMED" if not raw_build else "OFF — RAW build, no protection!"),
        curses.color_pair(PAIR_CLEAN if not raw_build else PAIR_CRASH) | curses.A_BOLD); y += 1
    notice = state.get("power_notice")
    if notice:
        ok, msg = notice
        put(y, 4, msg[:w - 6],
            curses.color_pair(PAIR_CLEAN if ok else PAIR_CRASH) | curses.A_BOLD)
    elif dirty:
        put(y, 4, "APPLY to set live + persist across reboot.",
            curses.color_pair(PAIR_RECOV))


def _power_move(state, delta):
    rows = _power_rows(state["power_model"])
    state["power_cursor"] = (state.get("power_cursor", 0) + delta) % len(rows)
    state["power_notice"] = None


def _power_adjust(state, delta):
    model = state["power_model"]
    rows = _power_rows(model)
    kind, payload = rows[state.get("power_cursor", 0) % len(rows)]
    if kind == "preset":
        _power_cycle_preset(model, delta)
        state["power_notice"] = None
    elif kind == "knob":
        _power_cycle_knob(model, payload, delta)
        state["power_notice"] = None


def _power_select(state):
    model = state["power_model"]
    rows = _power_rows(model)
    kind, payload = rows[state.get("power_cursor", 0) % len(rows)]
    if kind == "preset":
        _power_cycle_preset(model, 1)
        state["power_notice"] = None
    elif kind == "knob":
        _power_cycle_knob(model, payload, 1)
        state["power_notice"] = None
    elif kind == "reset":
        pv = _power_preset_values(model["schema"], "BALANCED")
        if pv:
            model["values"].update(pv)
        state["power_notice"] = None
    elif kind == "apply":
        ok, msg = _power_apply(model)
        state["power_notice"] = (ok, ("APPLIED: " + msg) if ok
                                 else ("APPLY FAILED: " + msg))
    return "continue"


def handle_power_pad(state, etype, code, val):
    """Gamepad input for POWER. L1/R1 intercepted upstream for tabs."""
    if state.get("power_model") is None:
        _power_load(state)
    if etype == EV_KEY and val == 1 and code == BTN_CONFIRM:
        return _power_select(state)
    if etype == EV_KEY and val == 1 and code == BTN_BACK:
        return "quit"
    if etype == EV_ABS and code == ABS_HAT0Y and val != 0:
        _power_move(state, 1 if val == 1 else -1)
    elif etype == EV_ABS and code == ABS_HAT0X and val != 0:
        _power_adjust(state, 1 if val == 1 else -1)
    return "continue"


def handle_power_kb(state, ch):
    """Keyboard input for POWER (dev/desktop parity)."""
    if state.get("power_model") is None:
        _power_load(state)
    if ch in (ord('q'), ord('Q')):
        return "quit"
    if ch == curses.KEY_UP:
        _power_move(state, -1)
    elif ch == curses.KEY_DOWN:
        _power_move(state, 1)
    elif ch == curses.KEY_LEFT:
        _power_adjust(state, -1)
    elif ch == curses.KEY_RIGHT:
        _power_adjust(state, 1)
    elif ch in (ord('\n'), ord(' ')):
        return _power_select(state)
    return "continue"


# === PADDOCK TAB (0.3.0 — Private Paddock sync client) ===
#
# Lists local vaults vs the user's OWN private repo (via paddock_sync.sh
# status), and pushes/pulls per game. The known_repo GET hatch survives
# (operator-supplied game sources, local + gitignored — private by nature).
# All API work lives in bin/paddock_sync.sh; this tab is a thin gamepad
# front-end over it (one engine — the single-injector invariant holds).

_ANSI_RE = re.compile(r'\x1b\[[0-9;]*m')

# Per-row field cursor: PUSH and PULL action cells. dpad left/right moves
# between them, CONFIRM executes the focused one — the whole tab drives
# with CONFIRM + BACK + dpad only.
_PF_PUSH, _PF_PULL = 0, 1
_PF_COUNT = 2
_PENDING_SENTINELS = ("", "PENDING_CLEAN_ROOM", None, "null")


def _strip_ansi(s):
    return _ANSI_RE.sub('', s)


RPCS3_GAME_DIR = "/storage/roms/bios/rpcs3/dev_hdd0/game"


def _sfo_title(tid):
    """TITLE from an installed game's PARAM.SFO (covers stub/update dirs the
    launcher files don't). None on any failure — this is the deep fallback."""
    import struct
    path = os.path.join(RPCS3_GAME_DIR, tid, "PARAM.SFO")
    try:
        with open(path, 'rb') as f:
            d = f.read()
        _, _, kto, dto, n = struct.unpack_from("<4sIIII", d, 0)
        for i in range(n):
            ko, _, ln, _, do = struct.unpack_from("<HHIII", d, 20 + i * 16)
            key = d[kto + ko:d.index(b"\x00", kto + ko)].decode()
            if key == "TITLE":
                return d[dto + do:dto + do + ln].rstrip(b"\x00").decode(
                    "utf-8", "replace").strip() or None
    except Exception:
        return None
    return None


def _resolve_game_names():
    """Title-ID -> display-name map + installed-ID set, from (in preference
    order): ES gamelist.xml pretty names > .psn launcher stems > games.yml
    ISO filenames (bracket-ID stripped). PARAM.SFO is applied lazily by the
    caller for IDs none of these cover (vault-only/stub titles)."""
    names, installed, pretty = {}, set(), {}
    try:
        import xml.etree.ElementTree as ET
        root = ET.parse(os.path.join(PS3_ROMS_DIR, "gamelist.xml")).getroot()
        for g in root.iter("game"):
            p = (g.findtext("path") or "").strip()
            n = (g.findtext("name") or "").strip()
            if p and n:
                pretty[os.path.basename(p)] = n
    except Exception as e:
        _log(f"paddock: gamelist parse failed: {e}")
    for g in _list_psn_games():
        tid = g["title_id"]
        if not tid:
            continue
        installed.add(tid)
        names[tid] = pretty.get(os.path.basename(g["psn"]), g["name"])
    # games.yml: serial -> path (ISO/disc titles have no .psn launcher)
    try:
        with open(RPCS3_GAMES_YML) as f:
            for ln in f:
                if ':' not in ln or ln.lstrip().startswith('#'):
                    continue
                tid, path = ln.split(':', 1)
                tid, path = tid.strip(), path.strip().strip('"')
                if not tid:
                    continue
                installed.add(tid)
                if tid in names:
                    continue
                base = os.path.basename(path)
                nm = pretty.get(base)
                if not nm:
                    # "Gran Turismo 5 (BCUS98114).iso" -> "Gran Turismo 5"
                    nm = _strip_serial_tag(os.path.splitext(base)[0])
                names[tid] = nm or tid
    except FileNotFoundError:
        pass
    except Exception as e:
        _log(f"paddock: games.yml parse failed: {e}")
    return names, installed


def _paddock_chipset():
    if PADDOCK_CHIPSET:
        return PADDOCK_CHIPSET
    try:
        return os.uname().nodename
    except Exception:
        return "SM8250"


def _local_mesa_hash():
    """sha256 of the first 64 KB of the Turnip driver — the homologation
    gate primitive. None off-rig / on read failure (shaders then grey out)."""
    try:
        with open(FREEDRENO_SO, 'rb') as f:
            return hashlib.sha256(f.read(65536)).hexdigest()
    except Exception as e:
        _log(f"paddock: mesa hash read failed: {e}")
        return None


def _paddock_load_cred():
    """Read the private-paddock credential written by install.sh's PADDOCK
    LINK step. Returns {"repo":…} or None (tab is gated on file presence,
    so None here means it was deleted mid-session)."""
    try:
        with open(PADDOCK_CRED) as f:
            return json.load(f)
    except Exception as e:
        _log(f"paddock: cred read failed: {e}")
        return None


def _paddock_sync_status():
    """Shell out to paddock_sync.sh status. Returns (rows, None) or
    (None, error_str). Each row: (game_id, local_n, local_kb, remote_kb,
    epoch_tag, state)."""
    try:
        r = subprocess.run(["bash", PADDOCK_SYNC, "status"],
                           capture_output=True, text=True, timeout=40)
    except Exception as e:
        return None, f"sync error: {e}"
    if r.returncode != 0:
        err = (r.stderr or "").strip().splitlines()
        return None, (err[-1] if err else f"status failed ({r.returncode})")
    rows = []
    for ln in r.stdout.splitlines():
        parts = ln.split("\t")
        if len(parts) == 6:          # engine without the names column
            parts.append("")
        if len(parts) == 7:
            rows.append(parts)
    return rows, None


def _sha256_file(path):
    """Streaming sha256 of a (possibly multi-GB) file. None on failure."""
    h = hashlib.sha256()
    try:
        with open(path, 'rb') as f:
            for chunk in iter(lambda: f.read(1 << 20), b''):
                h.update(chunk)
        return h.hexdigest()
    except Exception as e:
        _log(f"paddock: sha256 failed {path}: {e}")
        return None


def _paddock_load_repos():
    """Load the LOCAL, gitignored known_repo pointers. Returns
    {game_id: {pkg:{url,sha256}, rap:{url,sha256}, name}}. Only entries with a
    non-empty pkg.url are usable; keys starting with '_' (README/schema) are
    skipped. This file is never published — it carries the operator's own
    game-source URLs (dossier §8)."""
    repos = {}
    try:
        with open(PADDOCK_REPOS_JSON) as f:
            data = json.load(f)
        for gid, ent in data.items():
            if gid.startswith('_') or not isinstance(ent, dict):
                continue
            if (ent.get("pkg") or {}).get("url"):
                repos[gid] = ent
    except FileNotFoundError:
        pass
    except Exception as e:
        _log(f"paddock: repos load failed: {e}")
    return repos


def _paddock_refresh(state):
    """Sync state with the user's own paddock via paddock_sync.sh status.
    Network/API failure is non-fatal: keep the last good rows and surface
    an offline status."""
    cred = _paddock_load_cred()
    repo_name = (cred or {}).get("repo", "?")
    raw, err = _paddock_sync_status()
    if err:
        state["paddock_status"] = f"offline — {err}"
        if state.get("paddock_rows") is None:
            state["paddock_rows"] = []
        state["paddock_repo"] = repo_name
        return

    names, installed = _resolve_game_names()

    def _name(gid, rname=""):
        # local sources > name banked in the paddock itself > PARAM.SFO > ID
        return names.get(gid) or rname or _sfo_title(gid) or gid

    repos = _paddock_load_repos()
    rows = []
    for gid, ln, lkb, rkb, epoch, pstate, rname in raw:
        rows.append({
            "game_id": gid,
            "name": _name(gid, rname),
            "installed": gid in installed,
            "local_n": int(ln or 0),
            "local_kb": int(lkb or 0),
            "remote_kb": int(rkb or 0),
            "epoch": epoch,
            "pstate": pstate,
            # known_repo: a local pkg+rap pointer exists for this (missing) game
            "has_repo": gid in repos,
        })
    # Games with a known_repo pointer but neither vault nor remote bundle
    # still get a row, so GET remains reachable.
    seen = {r["game_id"] for r in rows}
    for gid in repos:
        if gid not in seen:
            rows.append({"game_id": gid, "name": _name(gid),
                         "installed": gid in installed, "local_n": 0,
                         "local_kb": 0, "remote_kb": 0, "epoch": "-",
                         "pstate": "NO-VAULT", "has_repo": True})
    rows.sort(key=lambda r: r["name"].lower())

    n_local = sum(1 for r in rows if r["local_n"] > 0)
    n_remote = sum(1 for r in rows if r["remote_kb"] > 0)
    note = f"{n_local} local vaults · {n_remote} banked in your paddock"

    state["paddock_rows"] = rows
    state["paddock_repos"] = repos
    state["paddock_repo"] = repo_name
    state["paddock_chipset"] = _paddock_chipset()
    state["paddock_driver_note"] = note
    state["paddock_status"] = ""
    state["paddock_sel"] = min(state.get("paddock_sel", 0), max(0, len(rows) - 1))
    state["paddock_field"] = 0


def _paddock_busy(stdscr, msg, spin=None, bar=None):
    """PADDOCK 'working' frame. `spin` animates the ROCKNIX throbber; `bar` is an
    optional pre-rendered progress bar (indeterminate marquee for the opaque
    network / git sync) drawn between the throbber and the notifications hint."""
    try:
        stdscr.erase()
        h, w = stdscr.getmaxyx()
        _draw_title_bar(stdscr, w)
        _draw_tab_strip(stdscr, CURRENT_TAB_PADDOCK, w)
        stdscr.addstr(h // 2, max(2, (w - len(msg)) // 2), msg[:w - 4],
                      curses.A_BOLD)
        if spin:
            stdscr.addstr(h // 2 + 2, max(2, (w - 1) // 2), spin[:1],
                          curses.A_BOLD)
        if bar:
            stdscr.addstr(h // 2 + 3, max(2, (w - len(bar)) // 2), bar[:w - 4],
                          curses.A_BOLD)
        hint = "Watch the on-screen notifications for progress."
        stdscr.addstr(h // 2 + 4, max(2, (w - len(hint)) // 2), hint[:w - 4],
                      curses.A_DIM)
        stdscr.refresh()
    except curses.error:
        pass


def draw_paddock(stdscr, state):
    """PADDOCK render: matched-game list with TUNE/SHADERS/SAVE toggles +
    an APPLY action, the per-rig driver verdict, and a detail line."""
    h, w = stdscr.getmaxyx()

    def put(row, col, text, attr=curses.A_NORMAL):
        try:
            stdscr.addstr(row, col, text[:max(0, w - col - 1)], attr)
        except curses.error:
            pass

    # Header (rows 2-3): PAD + index date, then content header.
    put(2, 2, f"PADDOCK  ·  {_chassis_string()}", curses.A_DIM)
    idx_date = state.get("paddock_index_date", "")
    if idx_date:
        istr = f"index {idx_date}"
        put(2, max(2, w - len(istr) - 2), istr, curses.A_DIM)
    put(3, 2, "-" * (w - 4), curses.A_DIM)

    # Result sub-screen after an APPLY.
    if state.get("paddock_mode") == "result":
        ok, lines = state.get("paddock_result") or (False, ["(no result)"])
        put(5, 2, "DONE" if ok else "FAILED", curses.A_BOLD | (
            curses.color_pair(PAIR_CLEAN) if ok else curses.color_pair(PAIR_CRASH)))
        put(6, 2, "-" * (w - 4), curses.A_DIM)
        y = 8
        for ln in lines:
            if y >= h - 4:
                break
            put(y, 4, ln)
            y += 1
        if y < h - 4:
            put(y + 1, 4, "B / A: Back to list",
                curses.color_pair(1) | curses.A_BOLD)
        return

    # known_repo confirm sub-screen (install a missing game from YOUR source).
    if state.get("paddock_mode") == "pkg_confirm":
        rows = state.get("paddock_rows") or []
        sel = state.get("paddock_sel", 0)
        row = rows[sel] if 0 <= sel < len(rows) else {"game_id": "?", "name": "?"}
        ent = (state.get("paddock_repos") or {}).get(row.get("game_id"), {})
        pkg = ent.get("pkg") or {}
        url = pkg.get("url", "")
        host = url.split("/")[2] if "://" in url else url[:40]
        sha = (pkg.get("sha256") or "")
        put(5, 2, "KNOWN_REPO — INSTALL MISSING GAME", curses.A_BOLD)
        put(6, 2, "-" * (w - 4), curses.A_DIM)
        put(8, 4, f"Game   : {row.get('name', '')}  ({row.get('game_id', '')})")
        put(9, 4, f"Source : {host}")
        put(10, 4, f"pkg sha: {sha[:32] or '(none — UNVERIFIED)'}")
        put(12, 4, "This downloads a game from a source YOU supplied and installs", curses.A_DIM)
        put(13, 4, "it with the headless PKG installer. ETK hosts nothing.", curses.A_DIM)
        if not sha:
            put(15, 4, "WARNING: no sha256 in paddock_repos.json — integrity NOT checked.",
                curses.color_pair(PAIR_CRASH) | curses.A_BOLD)
        put(h - 4, 4, "B: Download & install     A: Cancel",
            curses.color_pair(1) | curses.A_BOLD)
        return

    put(4, 2, f"PRIVATE PADDOCK · {state.get('paddock_repo', '?')}", curses.A_BOLD)
    put(5, 2, f"chipset: {state.get('paddock_chipset', '')}   "
              f"{state.get('paddock_driver_note', '')}", curses.A_DIM)
    put(6, 2, "-" * (w - 4), curses.A_DIM)

    rows = state.get("paddock_rows")
    if rows is None:
        put(9, 4, "Syncing with your paddock…", curses.A_BOLD)
        return
    if not rows:
        st = state.get("paddock_status") or "No vaults yet — race a game to harvest, then PUSH it here."
        put(9, 4, st, curses.A_DIM)
        put(11, 4, "Your paddock is YOUR private GitHub repo. ETK shares nothing.",
            curses.A_DIM)
        return

    # Column header + rows.
    C_LOCAL, C_REMOTE, C_PUSH, C_PULL = 26, 38, 50, 58
    put(7, 4, "GAME", curses.A_DIM)
    put(7, C_LOCAL, "LOCAL", curses.A_DIM)
    put(7, C_REMOTE, "PADDOCK", curses.A_DIM)
    put(7, C_PUSH, "ACTION", curses.A_DIM)

    sel = state.get("paddock_sel", 0)
    field = state.get("paddock_field", 0)
    top = 8
    cap = max(1, (h - 6) - top)
    if len(rows) <= cap:
        off = 0
    else:
        off = min(max(0, sel - cap // 2), len(rows) - cap)

    def cell(ry, col, text, focused, enabled=True):
        attr = curses.A_NORMAL if enabled else curses.A_DIM
        if focused:
            attr |= curses.A_REVERSE
        put(ry, col, text, attr)

    def _fmt_kb(kb):
        if kb <= 0:
            return "—"
        if kb >= 1048576:
            return f"{kb / 1048576:.1f}G"
        if kb >= 1024:
            return f"{kb / 1024:.0f}M"
        return f"{kb}K"

    for r_i, idx in enumerate(range(off, min(off + cap, len(rows)))):
        row = rows[idx]
        y = top + r_i
        is_sel = (idx == sel)
        name_attr = curses.A_NORMAL if row["installed"] else curses.A_DIM
        if is_sel:
            name_attr = curses.A_REVERSE
        put(y, 2, "> " if is_sel else "  ",
            curses.color_pair(1) if is_sel else curses.A_NORMAL)
        put(y, 4, f"{row['name'][:20]:<20}", name_attr)

        loc = f"{row['local_n']}·{_fmt_kb(row['local_kb'])}" if row["local_n"] else "—"
        rem = _fmt_kb(row["remote_kb"])
        if row["pstate"] == "EPOCH-OLD":
            rem += "*"          # banked under an older driver epoch
        put(y, C_LOCAL, f"{loc:<11}", curses.A_DIM if not row["local_n"] else curses.A_NORMAL)
        put(y, C_REMOTE, f"{rem:<11}", curses.A_DIM if row["remote_kb"] <= 0 else curses.A_NORMAL)

        can_push = row["local_n"] > 0
        # GET replaces PULL for a missing game with a known_repo pointer.
        if not row["installed"] and row.get("has_repo"):
            cell(y, C_PUSH, "[PUSH]", is_sel and field == _PF_PUSH, enabled=can_push)
            cell(y, C_PULL, "[GET ]", is_sel and field == _PF_PULL, enabled=True)
        else:
            can_pull = row["remote_kb"] > 0 and row["pstate"] != "EPOCH-OLD"
            cell(y, C_PUSH, "[PUSH]", is_sel and field == _PF_PUSH, enabled=can_push)
            cell(y, C_PULL, "[PULL]", is_sel and field == _PF_PULL, enabled=can_pull)

    # Detail line for the selected row.
    if 0 <= sel < len(rows):
        row = rows[sel]
        ps = row["pstate"]
        if ps == "LOCAL-ONLY":
            det = "not banked — PUSH saves this vault to your paddock"
        elif ps == "REMOTE-ONLY":
            det = "banked, no local vault — PULL restores it"
        elif ps == "BOTH":
            det = f"banked @ {row['epoch']} — PUSH updates · PULL restores"
        elif ps == "EPOCH-OLD":
            det = f"banked under OLD driver ({row['epoch']}) — PUSH re-banks on current"
        elif ps == "NO-VAULT" and row.get("has_repo"):
            det = "missing game — known_repo ready; GET downloads + installs it"
        else:
            det = ps
        put(h - 5, 2, f"› {row['name']}: {det}"[:w - 4],
            curses.color_pair(1) | curses.A_BOLD)


def _paddock_apply(state):
    """CONFIRM on a row: queue the focused action (PUSH or PULL/GET) for the
    main loop, which owns the busy frame. All gates re-checked here so a
    stale screen can't queue an impossible action."""
    rows = state.get("paddock_rows") or []
    if not rows:
        return "continue"
    row = rows[state.get("paddock_sel", 0)]
    field = state.get("paddock_field", 0)
    if field == _PF_PUSH:
        if row["local_n"] <= 0:
            state["status"] = "Nothing local to push — race it first"
            return "continue"
        state["paddock_action"] = {"verb": "push", "row": row}
        return "continue"
    # _PF_PULL: GET for missing known_repo games, PULL otherwise.
    if not row["installed"] and row.get("has_repo"):
        state["paddock_mode"] = "pkg_confirm"
        return "continue"
    if row["remote_kb"] <= 0:
        state["status"] = "Nothing banked for this game — PUSH first"
        return "continue"
    if row["pstate"] == "EPOCH-OLD":
        state["status"] = "Banked under an older driver — gated (re-push on current)"
        return "continue"
    state["paddock_action"] = {"verb": "pull", "row": row}
    return "continue"


def _paddock_queue_pkg(state):
    """Confirm pressed in pkg_confirm: queue the known_repo install for the
    selected row and return to the list (the main loop executes it)."""
    rows = state.get("paddock_rows") or []
    sel = state.get("paddock_sel", 0)
    if 0 <= sel < len(rows):
        ent = (state.get("paddock_repos") or {}).get(rows[sel]["game_id"])
        if ent:
            state["paddock_pkg_action"] = (rows[sel], ent)
    state["paddock_mode"] = "list"


def _run_paddock_sync(verb, row, notifier):
    """Shell out to paddock_sync.sh push/pull for one game, streaming its
    output to the mako overlay. Returns (ok, lines) for the result
    sub-screen. The mesa_hash homologation gate lives in the engine; this
    front-end NEVER passes --force (an epoch-gated PULL is greyed out in
    the UI — forcing config-only restores stays a manual SSH decision)."""
    gid = row["game_id"]
    name = row["name"]
    if not os.path.exists(PADDOCK_SYNC):
        return False, ["sync engine not found on rig:", PADDOCK_SYNC,
                       "(install.sh deploys bin/paddock_sync.sh)"]
    cmd = ["bash", PADDOCK_SYNC, verb, gid]
    if verb == "push" and name and name != gid:
        cmd.append(name)     # bank the display name in paddock_names.json
    notifier.post(verb.upper(), name[:30], timeout=NOTIFY_PROGRESS_TTL)
    lines = []
    try:
        proc = subprocess.Popen(cmd, env=_tools_env(),
                                stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT,
                                text=True, bufsize=1)
        for raw in proc.stdout:
            ln = _strip_ansi(raw.rstrip())
            if not ln:
                continue
            lines.append(ln)
            notifier.post(verb.upper(), f"{name[:20]}  {ln[:28]}",
                          timeout=NOTIFY_PROGRESS_TTL)
        proc.wait(timeout=1800)
        ok = proc.returncode == 0
    except Exception as e:
        return False, [f"{verb} failed: {e}"] + lines[-10:]
    notifier.close()
    _Notifier().post(f"{verb.upper()} {'COMPLETE' if ok else 'FAILED'}",
                     name[:40], timeout=10000)
    tail = lines[-12:]
    head = [f"{verb.upper()} {'OK' if ok else 'FAILED'}: {name}", ""]
    return ok, head + tail


def _ascii_bar(frac, width=18):
    frac = 0.0 if frac < 0 else (1.0 if frac > 1 else frac)
    fill = int(frac * width)
    return "[" + "#" * fill + "-" * (width - fill) + "]"


def _marquee(i, width=18, block=4):
    """Indeterminate progress sweep: a `block`-wide run of # that walks (and
    wraps) across a `width` track by frame index `i`. For opaque ops (network /
    git) that can't report a real fraction — a moving bar reads as 'still
    working' where a static 0% bar would read as stalled."""
    start = i % width
    cells = ["-"] * width
    for k in range(block):
        cells[(start + k) % width] = "#"
    return "[" + "".join(cells) + "]"


def _curl_total_bytes(url):
    """Best-effort total size via HEAD (follows redirects). 0 if the server
    doesn't report Content-Length (then progress shows MB downloaded only)."""
    try:
        r = subprocess.run(["curl", "-sIL", url], capture_output=True,
                           text=True, timeout=30)
        total = 0
        for ln in r.stdout.splitlines():
            if ln.lower().startswith("content-length:"):
                try:
                    total = int(ln.split(":", 1)[1].strip())
                except ValueError:
                    pass
        return total
    except Exception:
        return 0


def _curl_with_progress(url, dest, notifier, label, timeout=7200):
    """Download `url` to `dest` behind ES's upper-right progress card.

    The card is re-posted every ~1.5s: that both advances the bar and holds
    the toast open, since mako expires a notification on its own timeout and
    clears the bar on any replace that omits the `value` hint. Where the
    server reports no Content-Length there is no honest fraction, so the card
    shows megabytes only and the bar stays hidden — which is what ES does for
    a job that reports no percentage. Returns curl's return code (0 = ok,
    124 = timeout).

    (Historical note: this used to draw an ASCII bar because ETK believed
    mako had no progress widget. The shipped mako is 1.10.0, which renders
    the standard `value` hint natively — see _Notifier.)"""
    total = _curl_total_bytes(url)
    notifier.post("DOWNLOADING", label, timeout=NOTIFY_PROGRESS_TTL, value=0)
    try:
        proc = subprocess.Popen(["curl", "-fsSL", "-o", dest, url],
                                stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL)
    except Exception as e:
        _log(f"curl spawn failed: {e}")
        return 1
    start = time.time()
    while proc.poll() is None:
        if time.time() - start > timeout:
            proc.kill()
            return 124
        try:
            got = os.path.getsize(dest)
        except OSError:
            got = 0
        mb = got >> 20
        if total > 0:
            pct = int(100 * got / total)
            notifier.post(f"DOWNLOADING  {pct}%",
                          f"{label}  {mb}/{total >> 20} MB",
                          timeout=NOTIFY_PROGRESS_TTL, value=pct)
        else:
            notifier.post("DOWNLOADING", f"{label}  {mb} MB",
                          timeout=NOTIFY_PROGRESS_TTL)
        time.sleep(1.5)
    return proc.returncode


def _run_paddock_pkg_install(row, ent, notifier):
    """known_repo hatch: download the operator-supplied pkg (+rap), sha256-
    verify, then hand to the existing headless PKG installer. The URLs are the
    operator's own (pure-data invariant: ETK runs the installer, never hosts
    the bytes). Refuses on a sha mismatch; warns loudly when no sha is given."""
    gid = row["game_id"]
    name = row["name"]
    pkg = ent.get("pkg") or {}
    rap = ent.get("rap") or {}
    pkg_url = pkg.get("url")
    pkg_sha = (pkg.get("sha256") or "").lower()
    if not pkg_url:
        return False, ["no pkg url in paddock_repos.json for this game"]
    try:
        os.makedirs(PKG_STAGING_DIR, exist_ok=True)
    except Exception:
        pass
    tmp_pkg = os.path.join(PKG_STAGING_DIR, f"_paddock_{gid}.pkg")
    tmp_rap = os.path.join(PKG_STAGING_DIR, f"_paddock_{gid}.rap")
    lines = []
    try:
        rc = _curl_with_progress(pkg_url, tmp_pkg, notifier, f"{name} PKG")
        if rc != 0:
            return False, [f"pkg download failed (curl {rc})"]
        # Only hash when there's something to compare against — a 2+ GB hash on
        # an UNVERIFIED install is wasted work (and looks like another hang).
        if pkg_sha:
            notifier.post("VERIFYING", name[:30],
                          timeout=NOTIFY_PROGRESS_TTL)
            got = (_sha256_file(tmp_pkg) or "").lower()
            if got != pkg_sha:
                return False, ["pkg sha256 MISMATCH — refusing to install",
                               f"want {pkg_sha[:24]}…", f"got  {got[:24]}…"]
            lines.append("pkg downloaded + sha256 verified")
        else:
            lines.append("pkg downloaded (NO sha256 in repos — UNVERIFIED)")
        rap_path = None
        if rap.get("url"):
            rrc = _curl_with_progress(rap["url"], tmp_rap, notifier, f"{name} RAP")
            if rrc == 0:
                rsha = (rap.get("sha256") or "").lower()
                if rsha:
                    rgot = (_sha256_file(tmp_rap) or "").lower()
                    if rgot != rsha:
                        return False, ["rap sha256 MISMATCH — refusing", lines]
                    lines.append("rap downloaded + verified")
                else:
                    lines.append("rap downloaded (UNVERIFIED)")
                rap_path = tmp_rap
            else:
                lines.append(f"rap download failed (curl {rrc}) — pkg only")
        # Hand off to the headless installer, which raises its own progress
        # card. Close ours first: both live on the upper-right surface and
        # mako shows one notification per surface, so a stale card left open
        # here would mask the installer's own.
        notifier.close()
        ok, ilines = _run_install(tmp_pkg, rap_path, _Notifier())
        head = [f"{'INSTALLED' if ok else 'FAILED'}: {name}", ""]
        return ok, head + lines + [""] + (ilines or [])[-10:]
    except Exception as e:
        return False, [f"pkg install error: {e}"] + lines
    finally:
        for p in (tmp_pkg, tmp_rap):
            try:
                if os.path.exists(p):
                    os.remove(p)
            except Exception:
                pass


def handle_paddock_kb(state, ch):
    """Keyboard input for PADDOCK. Tab-switch keys [/] intercepted upstream."""
    if ch in (ord('q'), ord('Q')):
        return "quit"
    if state.get("paddock_mode") == "result":
        if ch in (ord('\n'), ord('s'), curses.KEY_BACKSPACE, 8, 127):
            state["paddock_mode"] = "list"
        return "continue"
    if state.get("paddock_mode") == "pkg_confirm":
        if ch in (ord('\n'), ord('s')):
            _paddock_queue_pkg(state)
        elif ch in (curses.KEY_BACKSPACE, 8, 127):
            state["paddock_mode"] = "list"
        return "continue"
    rows = state.get("paddock_rows") or []
    if ch == ord('r'):
        state["paddock_refresh_request"] = True
    elif ch == curses.KEY_UP and rows:
        state["paddock_sel"] = (state["paddock_sel"] - 1) % len(rows)
        state["status"] = ""
    elif ch == curses.KEY_DOWN and rows:
        state["paddock_sel"] = (state["paddock_sel"] + 1) % len(rows)
        state["status"] = ""
    elif ch == curses.KEY_LEFT:
        state["paddock_field"] = (state.get("paddock_field", 0) - 1) % _PF_COUNT
        state["status"] = ""
    elif ch == curses.KEY_RIGHT:
        state["paddock_field"] = (state.get("paddock_field", 0) + 1) % _PF_COUNT
        state["status"] = ""
    elif ch in (ord('\n'), ord('s')):
        return _paddock_apply(state)
    return "continue"


def handle_paddock_pad(state, etype, code, val):
    """Gamepad input for PADDOCK. L1/R1 intercepted upstream for tabs."""
    if state.get("paddock_mode") == "result":
        if etype == EV_KEY and val == 1 and code in (BTN_CONFIRM, BTN_BACK):
            state["paddock_mode"] = "list"
        return "continue"
    if state.get("paddock_mode") == "pkg_confirm":
        if etype == EV_KEY and val == 1 and code == BTN_CONFIRM:
            _paddock_queue_pkg(state)
        elif etype == EV_KEY and val == 1 and code == BTN_BACK:
            state["paddock_mode"] = "list"
        return "continue"
    rows = state.get("paddock_rows") or []
    if etype == EV_KEY and val == 1 and code == BTN_CONFIRM:
        return _paddock_apply(state)
    if etype == EV_KEY and val == 1 and code == BTN_BACK:
        return "quit"
    if etype == EV_ABS and code == ABS_HAT0Y and rows:
        if val == -1:
            state["paddock_sel"] = (state["paddock_sel"] - 1) % len(rows)
            state["status"] = ""
        elif val == 1:
            state["paddock_sel"] = (state["paddock_sel"] + 1) % len(rows)
            state["status"] = ""
    elif etype == EV_ABS and code == ABS_HAT0X and val != 0:
        state["paddock_field"] = (state.get("paddock_field", 0) + val) % _PF_COUNT
        state["status"] = ""
    return "continue"


# ============================================================
# === GAME SWITCHER (hold SELECT) ===
# ============================================================
# Pitstop binds its target ONCE, at process start: config/etk_pitstop.sh
# resolves live SHM -> RECENT_ID_FILE and exports TARGET_ID, and every
# per-game global in this module (CONFIG_PATH, GAME_NAME, the ledger
# filters, the vault scope) derives from it at import. Until now the only
# way to re-point Pitstop at another title was to LAUNCH that title and
# R3-abort it — paying for a UI action with a junk abort row in the session
# ledger.
#
# The chord (operator-decided, 2026-08-29): hold SELECT -> the overlay
# opens with the current game highlighted -> right stick up/down moves the
# selector -> RELEASING SELECT commits. Releasing without having touched
# the stick, or on the game you started on, dismisses. No cancel row, no
# second button: the held modifier IS the dialog.
#
# The commit is a RE-EXEC, not an in-place re-bind. Re-deriving several
# dozen module-level globals by hand is exactly the kind of half-swap that
# leaves TUNING writing one game's config under another game's header;
# execv makes the switch total for the price of one screen flash, and it is
# the same restart the self-update already performs. Unapplied TUNING edits
# die in that exec — the switch wins, by operator decision.

# The launcher's own rule (config/etk_pitstop.sh: 4 uppercase letters + 5
# digits). An ID that fails it would come straight back as ETK_NO_TARGET on
# the far side of the exec, so it never enters the list.
_TITLE_ID_RE = re.compile(r'^[A-Z]{4}[0-9]{5}$')

# Tabs the chord is live on. DRIVER/POWER/PADDOCK are excluded: their models
# are not per-game, so a switch there would be a surprise restart with no
# visible payoff.
_SWITCHER_TABS = (CURRENT_TAB_TELEMETRY, CURRENT_TAB_TUNING, CURRENT_TAB_TOOLS)

_SWITCHER_TITLE = "GAME SWITCHER"
_SWITCHER_HINT = "R-STICK: pick   RELEASE SELECT: go"
_SWITCHER_DISARMED = "STICK UNREADABLE - release SELECT"
_SWITCHER_EMPTY = "(no games found)"

# Stick handling. Deadzone is 30% of half-travel — well past the resting
# jitter of a worn stick, and the step is EDGE-triggered on the crossing, so
# a parked deflection cannot machine-gun the selector. Auto-repeat mirrors a
# keyboard: a pause, then a steady rate.
_SWITCHER_DEADZONE = 0.30
_SWITCHER_REPEAT_FIRST_S = 0.350
_SWITCHER_REPEAT_S = 0.150
# Used ONLY when EVIOCGABS refuses to answer. Documented, not trusted: every
# out-of-range sample under this fallback disarms the stick outright.
_STICK_FALLBACK_RANGE = (0, 255)

# Decision verbs (pure decision, so the glue below has nothing to argue with).
SWITCH_NOOP = "NOOP"
SWITCH_REFUSE_RUNNING = "REFUSE_RUNNING"
SWITCH_GO = "SWITCH"
SWITCH_WRITE_FAILED = "WRITE_FAILED"


def list_installed_games(roms_dir=None, games_yml=None):
    """Every installed PS3 title, as sorted [(id, title)].

    Union of the three sources resolve_game_name() consults, in the SAME
    precedence order so a game's row here reads exactly like the header it
    will get after the switch:

      1. .psn launchers   (installed PKGs; file content = ID, stem = title)
      2. *.iso / *.m3u    (disc titles; '(SERIAL)' tag = ID, stripped stem
                           = title)
      3. games.yml        (untagged discs RPCS3 has booted at least once)

    First source to claim an ID wins. IDs are validated against the
    launcher's own pattern and anything else is dropped — a malformed .psn
    would otherwise offer the operator a switch that comes back as
    ETK_NO_TARGET. Title falls back to the bare ID. Each source is
    individually fail-soft: an unreadable roms dir costs its source, never
    the menu."""
    roms_dir = PS3_ROMS_DIR if roms_dir is None else roms_dir
    games_yml = RPCS3_GAMES_YML if games_yml is None else games_yml
    found = {}

    def _claim(gid, title):
        if not gid or not _TITLE_ID_RE.match(gid):
            return
        if gid not in found:
            found[gid] = (title or "").strip() or gid

    # --- 1/2: the roms dir, one listing for both sources. Dotfiles are
    # skipped for the reason _list_psn_games skips them: a macOS AppleDouble
    # sibling ('._Game.psn') is not a game.
    try:
        entries = sorted(os.listdir(roms_dir))
    except Exception as e:
        _log(f"switcher: roms dir unreadable ({e})")
        entries = []
    for entry in entries:
        if entry.startswith('.') or not entry.endswith(".psn"):
            continue
        try:
            with open(os.path.join(roms_dir, entry)) as f:
                _claim(f.read().strip(), entry[:-4])
        except Exception:
            continue
    for entry in entries:
        if entry.startswith('.') or not entry.lower().endswith((".iso", ".m3u")):
            continue
        m = _ISO_ID_TAG_RE.search(entry)
        if m:
            _claim(m.group(1) + m.group(2),
                   _strip_serial_tag(os.path.splitext(entry)[0]))

    # --- 3: RPCS3's own registry. Titles go back through resolve_game_name
    # (pointed at the same two fixtures) so the yml path basename is stripped
    # of its serial tag exactly as the header would strip it.
    try:
        for gid in _games_yml_serials(games_yml):
            _claim(gid, resolve_game_name(gid, roms_dir=roms_dir,
                                          games_yml=games_yml))
    except Exception as e:
        _log(f"switcher: games.yml source failed ({e})")

    # Alphabetical by TITLE (what the operator reads), case-insensitively,
    # with the ID as a deterministic tie-break.
    return sorted(found.items(), key=lambda kv: (kv[1].lower(), kv[0]))


def switch_decision(moved, highlighted_id, current_id, session_live,
                    index_changed=False, current_listed=True, n_games=1):
    """What a SELECT release means. Pure — no I/O, no state.

    NOOP when the stick never moved, when there is nothing to highlight, or
    when the highlight is still the current game: that IS the cancel, and it
    is why the menu needs no cancel row.

    NOOP also for the GHOST CURRENT hole: TARGET_ID is set but is not in the
    list (an uninstalled title still anchored, or the NPUA80075 fallback).
    The overlay then opens on row 0 with NOTHING marked, so a stick nudge that
    clamps changes nothing on screen — and releasing would commit row 0, a
    game the operator never saw themselves select. In that state the SELECTION
    INDEX has to have actually moved. The exception is a one-row list, where
    the index CANNOT move and the nudge is the only signal there is — the same
    reasoning that lets a fresh rig (ETK_NO_TARGET) bind its single game.

    REFUSE_RUNNING while a session is still in flight, and this gate is
    load-bearing rather than tidy. session_postmortem.sh stamps the finished
    session's ledger row with game_id read from RECENT_ID_FILE (GAME_ID=$(cat
    "$RECENT_ID_FILE")), so re-pointing that anchor mis-files the race. TWO
    hazards, not one:
      MID-SESSION  — the game is running; the row it will eventually get would
                     name the title the operator just picked.
      EXIT EDGE    — RPCS3 has exited (so _game_running is already False) but
                     the Sentry ticks every 2s and the post-mortem runs
                     probe.sh BEFORE it reads the anchor. For several seconds
                     the just-finished race is still unattributed, and no
                     RUNNING tick will follow to heal a rewrite.
    _session_live() covers both: process check OR the Sentry's session anchor,
    which exists from ignition until the row is appended. A background install
    is NOT a session (the argv[0]/installer discrimination) and must not block
    a switch."""
    if not moved or not highlighted_id or highlighted_id == current_id:
        return SWITCH_NOOP
    if current_id is not None and not current_listed \
            and not index_changed and n_games > 1:
        return SWITCH_NOOP
    if session_live:
        return SWITCH_REFUSE_RUNNING
    return SWITCH_GO


def _session_live():
    """True while a race is running OR its attribution is still undecided.

    The anchor half is the exit-edge guard: session_postmortem.sh deletes
    $SESSION_ANCHOR only AFTER appending the ledger row, so the file's
    lifetime is exactly the window in which RECENT_ID_FILE still speaks for a
    session that has not been filed yet. Absent/unreadable anchor = not live,
    which is the fail-soft direction for a switcher (worst case we allow a
    switch on a genuinely idle rig)."""
    if _game_running():
        return True
    try:
        return os.path.exists(SESSION_ANCHOR)
    except Exception:
        return False


def _write_recent_id(new_id, path=None):
    """Re-point the persistent last-played anchor, atomically. True on success.

    Format is the Sentry's, byte for byte — install.sh writes it as
    `echo "$ID_STR" > "$RECENT_ID_FILE"`, i.e. the bare ID plus one newline.
    Everything downstream (the launcher, the post-mortem, the Sentry's boot
    pre-seed) strips whitespace, but matching the shipped format means a
    switched anchor is indistinguishable from an ignition-written one.

    tmp-then-os.replace in the SAME directory (H2's rule): a power cut or
    panic mid-write must never leave a truncated ID behind, because the
    launcher would then read it as unresolvable and boot into ETK_NO_TARGET.
    fsync BEFORE the rename, or the rename can reach the disk ahead of the
    bytes and the crash window stays open — same reasoning as the Sentry's
    `sync` after its ignition breadcrumb. Switches are rare; the cost is
    nil."""
    path = RECENT_ID_FILE if path is None else path
    tmp = path + ".tmp"
    try:
        d = os.path.dirname(path)
        if d:
            os.makedirs(d, exist_ok=True)
        with open(tmp, "w") as f:
            f.write(new_id + "\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
        return True
    except Exception as e:
        _log(f"switcher: could not write {path}: {e}")
        try:
            os.remove(tmp)
        except OSError:
            pass
        return False


def _start_tab(default):
    """Initial tab for this process, honouring ETK_START_TAB.

    Set only by the switcher's own re-exec, so the operator lands back on
    the tab they left. POPPED, never merely read: a value left in the
    environment would be inherited by the NEXT exec (a self-update restart,
    say) and quietly override the default forever. Anything that is not a
    live tab id — junk, an out-of-range number, a tab this rig doesn't show
    (PADDOCK without a credential) — is discarded in favour of `default`."""
    raw = os.environ.pop('ETK_START_TAB', None)
    if raw is None:
        return default
    try:
        tab = int(str(raw).strip())
    except (TypeError, ValueError):
        return default
    return tab if tab in [tid for _, tid in TABS] else default


def _switcher_state(games, current, armed=False):
    """Pure: the overlay model. Opens on the CURRENT game (falling back to
    the first row when it isn't installed, or in ETK_NO_TARGET where there
    is no current game at all).

    `armed` is the stick's starting state: True when the pad told us its real
    axis range (nothing left to be defensive about, and the operator's first
    flick counts), False when we are on the 0-255 fallback, where dir=None
    means UNARMED and the first CENTRED sample is what arms it — see
    _switcher_stick. `open_cursor`/`listed` back the ghost-current rule in
    switch_decision."""
    cursor = 0
    listed = False
    for i, (gid, _t) in enumerate(games):
        if gid == current:
            cursor, listed = i, True
            break
    return {"games": games, "cursor": cursor, "current": current,
            "open_cursor": cursor, "listed": listed,
            "moved": False, "dir": 0 if armed else None, "repeat_at": None}


def _switcher_eligible(state):
    """True when a SELECT press should open the overlay: an eligible tab,
    nothing already open, and NO sub-screen in front of it. A modal is a
    conversation the operator is already having — the chord waits its turn."""
    if state.get("switcher") is not None:
        return False
    ct = state.get("current_tab")
    if ct not in _SWITCHER_TABS:
        return False
    if state.get("_preview_proc") is not None:
        return False
    if ct == CURRENT_TAB_TOOLS and state.get("tools_mode", "menu") != "menu":
        return False
    if ct == CURRENT_TAB_TELEMETRY and \
            state.get("telemetry_mode", "table") != "table":
        return False
    return True


def _switcher_open(state):
    """Scan ONCE, here — the list is a menu-lifetime snapshot, dropped on
    close, so nothing is added to import or to the frame budget."""
    state["switcher"] = _switcher_state(
        list_installed_games(), None if ETK_NO_TARGET else TARGET_ID,
        armed=bool(state.get("stick_probed")) and
        not state.get("stick_disarmed"))


def _switcher_step(state, direction):
    """Move the selector one row, clamped at both ends (no wrap: a wrapping
    list under a held stick is how you overshoot past the game you wanted)."""
    sw = state.get("switcher")
    if not sw or not sw["games"]:
        return
    sw["cursor"] = max(0, min(len(sw["games"]) - 1,
                              sw["cursor"] + direction))


def _stick_dir(val, rng=None, deadzone=_SWITCHER_DEADZONE):
    """Classify one ABS_RY sample against the axis's ACTUAL range: -1 up,
    +1 down, 0 centred, or None for a sample OUTSIDE the range.

    None is the interesting one. A sample the axis says it cannot produce
    means the range we are normalising against is wrong, and a wrong range on
    an analog axis does not give a dead control — it gives a confident wrong
    action. The caller treats it as poison and stops reading the stick."""
    lo, hi = rng if rng else _STICK_FALLBACK_RANGE
    if val < lo or val > hi:
        return None
    half = (hi - lo) / 2.0
    if half <= 0:
        return 0
    norm = (val - (lo + half)) / half     # -1.0 (full up) .. +1.0 (full down)
    if norm <= -deadzone:
        return -1
    if norm >= deadzone:
        return 1
    return 0


def _switcher_stick(state, val, now):
    """Fold one right-stick sample into the model.

    OUT-OF-RANGE POISON: one sample outside the resolved range disarms the
    stick for the rest of the process AND ROLLS THE MODEL BACK to the state
    it opened in. It is the belt to the absinfo probe's braces, for the case
    where the kernel would not tell us the range (0-255 fallback) and the pad
    is really a signed target.

    The ROLLBACK is the load-bearing half, and it is here because the earlier
    version of this comment was false. Disarming alone assumed the poison
    always arrives first; a signed stick eased slowly out of centre puts
    IN-BAND samples under a 0-255 reading before an out-of-range one ever
    lands. The falsifying sequence, from review: [0, 150, 200, 900, 16000] —
    150 looks centred and ARMS, 200 looks like a real downward deflection and
    STEPS, and only 900 poisons, by which time the selector has already moved
    and the release would commit a game nobody chose. Rolling `moved` and
    `cursor` back makes the invariant true instead of hopeful: after poison
    the highlight is exactly where it opened, nothing counts as moved, and
    the release can only be a dismissal. The operator SEES that cancel. The
    overlay stays open and dismissible; it just stops accepting stick input.

    ARMING (fallback only): with no kernel range, the axis does nothing until
    it has been seen CENTRED once, so a pad resting outside our assumed
    centre never steps. When absinfo DID answer there is nothing left to be
    defensive about, so the model opens armed and the operator's first flick
    counts.

    `moved` is set by the STICK, not by the cursor — an operator who nudges
    the stick at a one-row list has expressed intent even though nothing
    could move, and on a fresh rig (ETK_NO_TARGET, one installed game) that
    is the only way the first bind could ever be committed. Where the nudge
    is invisible instead of merely ineffective, switch_decision's
    ghost-current rule requires the INDEX to have moved as well."""
    sw = state.get("switcher")
    if not sw or state.get("stick_disarmed"):
        return
    d = _stick_dir(val, state.get("stick_range"))
    if d is None:
        state["stick_disarmed"] = True
        sw["dir"] = None
        sw["repeat_at"] = None
        sw["moved"] = False
        sw["cursor"] = sw["open_cursor"]
        _log(f"switcher: ABS_RY sample {val} outside range "
             f"{state.get('stick_range') or _STICK_FALLBACK_RANGE} - "
             "stick disarmed for this session")
        return
    prev = sw.get("dir")
    if prev is None:
        if d == 0:
            sw["dir"] = 0          # armed
        return
    if d == prev:
        return
    sw["dir"] = d
    if d == 0:
        sw["repeat_at"] = None
        return
    sw["moved"] = True
    _switcher_step(state, d)
    sw["repeat_at"] = now + _SWITCHER_REPEAT_FIRST_S


def _switcher_tick(state, now):
    """Auto-repeat, driven by the 50ms frame clock. evdev only emits on
    CHANGE, so a stick held at full deflection is silent — repeat cannot be
    driven from the event stream."""
    sw = state.get("switcher")
    if not sw:
        return
    d, at = sw.get("dir"), sw.get("repeat_at")
    if not d or at is None or now < at:
        return
    _switcher_step(state, d)
    sw["repeat_at"] = now + _SWITCHER_REPEAT_S


def _switcher_verdict(state, summary, body=""):
    """Put a refusal on BOTH surfaces: the mako toast (ES grammar) and the
    footer, which is the one guaranteed visible under a fullscreen foot."""
    state["status"] = summary
    try:
        _Notifier().post(summary, body, timeout=8000)
    except Exception:
        pass


def _switcher_apply(new_id, tab_id):
    """Re-exec Pitstop bound to new_id. NEVER RETURNS on success.

    Mirrors the self-update restart exactly (curses.endwin() then execv of
    the same interpreter and script) — execv keeps the foot terminal wrapper
    the launcher put us inside. ETK_NO_TARGET is cleared because we have
    just resolved a target, and ETK_START_TAB carries the operator back to
    the tab they were on."""
    os.environ['TARGET_ID'] = new_id
    os.environ['ETK_NO_TARGET'] = '0'
    os.environ['ETK_START_TAB'] = str(tab_id)
    _log(f"switcher: re-exec bound to {new_id} (tab {tab_id})")
    try:
        curses.endwin()
    except Exception:
        pass
    os.execv(sys.executable,
             [sys.executable, os.path.abspath(__file__)] + sys.argv[1:])


def _switcher_release(state):
    """SELECT came up: decide, then close. The overlay closes on EVERY path,
    including the failure ones — a menu that stays up after a refusal reads
    as a frozen app."""
    sw = state.get("switcher")
    state["switcher"] = None
    if not sw:
        return SWITCH_NOOP
    games = sw.get("games") or []
    pick = games[sw["cursor"]][0] if games else None
    verdict = switch_decision(
        sw.get("moved"), pick, sw.get("current"), _session_live(),
        index_changed=sw.get("cursor") != sw.get("open_cursor"),
        current_listed=sw.get("listed", True), n_games=len(games))
    if verdict == SWITCH_REFUSE_RUNNING:
        _switcher_verdict(state, "GAME RUNNING - exit the race first",
                          "The switch would mis-file the running session.")
    elif verdict == SWITCH_GO:
        if not _write_recent_id(pick):
            _switcher_verdict(state, "SWITCH FAILED - storage error",
                              "Could not write the last-played anchor.")
            return SWITCH_WRITE_FAILED
        _switcher_apply(pick, state.get("current_tab", CURRENT_TAB_TELEMETRY))
    return verdict


def _switcher_absorb(state, etype, code, val, now=None):
    """Modal capture, as one testable rule: True = this event belongs to the
    overlay and must NOT reach tab dispatch.

    Called from the main loop's bounded drain (the same place trigger axes
    are folded) so a stick sweep cannot backlog behind the one-event-per-frame
    budget. EVERYTHING is absorbed except the SELECT RELEASE, which is the one
    event the loop still has to act on. That includes SELECT's own key-repeat
    (val==2 on targets that emit it): only the release, val==0, gets out."""
    if state.get("switcher") is None:
        return False
    if etype == EV_ABS and code == ABS_RY:
        _switcher_stick(state, val, time.time() if now is None else now)
        return True
    if etype == EV_KEY and code == BTN_SELECT and val == 0:
        return False
    return True


def _switcher_layout(h, w, n, content_w=0, cursor=0):
    """Pure geometry for the overlay: a centred box, and the scroll offset
    that keeps `cursor` inside it. Chrome is 5 rows (two borders, title,
    rule, hint), so the list viewport is whatever is left. Sized to fit the
    documented worst case, a 60x15 grid at foot's size-28 font."""
    rows = max(1, n)
    box_h = min(rows + 5, max(5, h - 2))
    view_h = max(1, box_h - 5)
    inner = max(len(_SWITCHER_HINT), content_w, len(_SWITCHER_TITLE) + 8)
    box_w = min(inner + 4, max(12, w - 2))
    top = 0
    if rows > view_h:
        top = min(max(0, cursor - view_h // 2), rows - view_h)
    return {"y": max(0, (h - box_h) // 2), "x": max(0, (w - box_w) // 2),
            "h": box_h, "w": box_w, "view_h": view_h, "top": top}


def _draw_switcher(stdscr, state):
    """Paint the overlay. Drawn LAST so it sits over whichever tab is
    behind it, and every write goes through a put() clipped to BOTH the box
    and the screen: a curses write that raised here would take the whole app
    down while the operator is mid-chord."""
    sw = state.get("switcher")
    if not sw:
        return
    h, w = stdscr.getmaxyx()
    games = sw.get("games") or []
    cursor = sw.get("cursor", 0)
    cur = sw.get("current")
    rows = [("* " if gid == cur else "  ") + f"{gid}  {title}"
            for gid, title in games] or ["  " + _SWITCHER_EMPTY]
    lay = _switcher_layout(h, w, len(rows),
                           max(len(r) for r in rows), cursor)
    y0, x0, bh, bw = lay["y"], lay["x"], lay["h"], lay["w"]

    def put(row, col, text, attr=curses.A_NORMAL):
        if row < 0 or row >= h or col < x0:
            return
        room = max(0, min(bw - (col - x0), w - col - 1))
        if room <= 0:
            return
        try:
            stdscr.addstr(row, col, text[:room], attr)
        except curses.error:
            pass

    # Frame + a cleared interior (the tab underneath is already painted).
    for r in range(y0, y0 + bh):
        if r in (y0, y0 + bh - 1):
            put(r, x0, "+" + "-" * max(0, bw - 2) + "+",
                curses.color_pair(PAIR_TITLE) | curses.A_BOLD)
        else:
            put(r, x0, "|" + " " * max(0, bw - 2) + "|")
    put(y0 + 1, x0 + 2, _SWITCHER_TITLE, curses.A_BOLD)
    if games:
        count = f"{cursor + 1}/{len(games)}"
        put(y0 + 1, max(x0 + 2, x0 + bw - 2 - len(count)), count, curses.A_DIM)
    put(y0 + 2, x0 + 1, "-" * max(0, bw - 2), curses.A_DIM)
    for i in range(lay["view_h"]):
        idx = lay["top"] + i
        if idx >= len(rows):
            break
        sel = bool(games) and idx == cursor
        # TRUNCATE, then pad: ljust alone leaves a long title longer than the
        # box, and put()'s clip would then paint straight over the right
        # border (and the tab body beyond it).
        cell = rows[idx][:max(0, bw - 2)].ljust(max(0, bw - 2))
        put(y0 + 3 + i, x0 + 1, cell,
            curses.A_REVERSE if sel else
            (curses.A_NORMAL if games else curses.A_DIM))
    # On a grid too short for both, the LIST wins: it is the thing the
    # operator is choosing from, and the chord is already in their hands.
    if bh >= 6:
        # A disarmed stick has to SAY so, or a dead selector reads as a hung
        # app and the operator keeps holding the button.
        hint = (_SWITCHER_DISARMED if state.get("stick_disarmed")
                else _SWITCHER_HINT)
        put(y0 + bh - 2, x0 + 2, hint,
            curses.color_pair(PAIR_TITLE) | curses.A_BOLD)


# === TAB SWITCH ===

def _switch_tab(state, target_tab):
    """Switch tabs. Clears the transient status string so a TUNING save
    failure doesn't follow the user into TELEMETRY. Persistent state
    (matrix edits, cursor position, gamepad status) is preserved per
    dossier Test 4. Invalidates TELEMETRY data caches on entry so a
    newly-saved CONFIG row or post-mortem session appears immediately."""
    if state["current_tab"] != target_tab:
        state["current_tab"] = target_tab
        state["status"] = ""
        # Always return to the TELEMETRY table on a tab switch — never strand
        # the user in a stale detail card after they navigate away and back.
        state["telemetry_mode"] = "table"
        if target_tab == CURRENT_TAB_TELEMETRY:
            state["_sessions_cache"] = None
            state["_config_changes_cache"] = None
            state["_career_cache"] = None
            state["_pit_note_cache"] = None
        if target_tab == CURRENT_TAB_PADDOCK:
            # Always return to the list (never strand in a stale result card),
            # and lazily fetch the index on first entry (the actual network
            # call runs in the main loop, where there's a stdscr busy frame).
            state["paddock_mode"] = "list"
            if state.get("paddock_rows") is None:
                state["paddock_refresh_request"] = True
        if target_tab == CURRENT_TAB_DRIVER:
            # Re-read the live profile.d injection on every entry so the dials
            # reflect what's actually armed on the rig (cheap local file read).
            state["driver_model"] = None
        if target_tab == CURRENT_TAB_POWER:
            state["power_model"] = None  # re-read the persisted profile on entry


def _cycle_tab(state, direction):
    """Step to the previous/next tab in TABS display order, clamped at the
    ends. Extends the original two-tab [/] idiom cleanly to N tabs."""
    order = [tab_id for _, tab_id in TABS]
    try:
        i = order.index(state["current_tab"])
    except ValueError:
        i = 0
    j = max(0, min(len(order) - 1, i + direction))
    if order[j] != state["current_tab"]:
        _switch_tab(state, order[j])


# === MAIN LOOP ===

def _draw(stdscr, state):
    """Single point of render: composes chrome + active tab body."""
    stdscr.erase()
    h, w = stdscr.getmaxyx()
    _draw_title_bar(stdscr, w)
    _draw_tab_strip(stdscr, state["current_tab"], w)
    if state["current_tab"] == CURRENT_TAB_TUNING:
        draw_tuning(stdscr, state)
    elif state["current_tab"] == CURRENT_TAB_TELEMETRY:
        draw_telemetry(stdscr, state)
    elif state["current_tab"] == CURRENT_TAB_PADDOCK:
        draw_paddock(stdscr, state)
    elif state["current_tab"] == CURRENT_TAB_DRIVER:
        draw_driver(stdscr, state)
    elif state["current_tab"] == CURRENT_TAB_POWER:
        draw_power(stdscr, state)
    else:
        draw_tools(stdscr, state)
    _draw_footer(stdscr, h, w, state["current_tab"], state["status"],
                 state.get("tools_mode", "menu"))
    # GAME SWITCHER overlay LAST — it is modal, so it draws over the tab.
    _draw_switcher(stdscr, state)
    stdscr.refresh()


def _dispatch_kb(state, ch):
    """Route a keyboard event to the active tab's handler. In ETK_NO_TARGET
    mode TUNING/TELEMETRY are inert — only TOOLS receives input (plus a
    plain 'q' quit) so no config or ledger is ever touched. (The GAME
    SWITCHER chord is not routed here at all: it is a pad-only layer handled
    above dispatch, and it IS live in no-target mode — binding the first game
    touches neither config nor ledger.)"""
    ct = state["current_tab"]
    if ct == CURRENT_TAB_TOOLS:
        return handle_tools_kb(state, ch)
    # PADDOCK is live regardless of ETK_NO_TARGET: it never touches the TUNING
    # target's config/ledger, and is useful for subscribing a first tune.
    if ct == CURRENT_TAB_PADDOCK:
        return handle_paddock_kb(state, ch)
    if ct == CURRENT_TAB_DRIVER:
        return handle_driver_kb(state, ch)
    if ct == CURRENT_TAB_POWER:
        return handle_power_kb(state, ch)
    if ETK_NO_TARGET:
        return "quit" if ch in (ord('q'), ord('Q')) else "continue"
    if ct == CURRENT_TAB_TUNING:
        return handle_tuning_kb(state, ch)
    return handle_telemetry_kb(state, ch)


def _dispatch_pad(state, etype, code, val):
    """Gamepad counterpart of _dispatch_kb."""
    ct = state["current_tab"]
    if ct == CURRENT_TAB_TOOLS:
        return handle_tools_pad(state, etype, code, val)
    if ct == CURRENT_TAB_PADDOCK:
        return handle_paddock_pad(state, etype, code, val)
    if ct == CURRENT_TAB_DRIVER:
        return handle_driver_pad(state, etype, code, val)
    if ct == CURRENT_TAB_POWER:
        return handle_power_pad(state, etype, code, val)
    if ETK_NO_TARGET:
        if etype == EV_KEY and val == 1 and code == BTN_BACK:
            return "quit"
        return "continue"
    if ct == CURRENT_TAB_TUNING:
        return handle_tuning_pad(state, etype, code, val)
    return handle_telemetry_pad(state, etype, code, val)


def main(stdscr):
    curses.curs_set(0)
    curses.start_color()
    curses.init_pair(PAIR_TITLE, curses.COLOR_CYAN, curses.COLOR_BLACK)
    curses.init_pair(PAIR_CLEAN, curses.COLOR_GREEN, curses.COLOR_BLACK)
    curses.init_pair(PAIR_CRASH, curses.COLOR_RED, curses.COLOR_BLACK)
    curses.init_pair(PAIR_RECOV, curses.COLOR_YELLOW, curses.COLOR_BLACK)
    curses.init_pair(PAIR_CONFIG, curses.COLOR_CYAN, curses.COLOR_BLACK)
    stdscr.timeout(50)

    # ISO ONBOARD sweep (0.7.2) — FIRST, so a freshly dropped .iso gets its
    # rename + .m3u + MangoHud key + filename-serial golden seed before the
    # golden sweep and schema load run. Then the GOLDEN SEED sweep (0.7.1) —
    # BEFORE the schema load, so a title seeded right now (e.g. the freshly
    # booted disc ISO that is our TARGET_ID) opens in TUNING with the golden
    # values already on disk instead of an empty file the injector can't
    # append into. Fail-soft: empty sweeps are silent; a disabled/racing
    # sweep just defers to the next open.
    iso_ready = _iso_onboard_sweep()
    seeded_ids = _golden_seed_sweep()
    # PAD BINDING sweep. Firmware install is where this is *reported* (it is the
    # rig-setup moment), but firmware installs exactly once, and the device name
    # can drift again underneath it — a ROCKNIX update that re-targets
    # InputPlumber is precisely how the shipped config went stale. Re-checking
    # every open makes it self-healing instead of a one-shot. Same discipline as
    # the sweeps above: idle-gated, silent when correct, never fatal.
    _ensure_pad_binding()

    # ETK_NO_TARGET: no PS3 title resolved — skip the schema/config load
    # entirely. TUNING/TELEMETRY render inert panels and TOOLS is the live
    # tab, so the matrix is never drawn, edited or saved; loading a fallback
    # game's config here would be misleading and pointless.
    matrix = [] if ETK_NO_TARGET else load_menu_matrix()
    device_path = find_gamepad()

    # FIX 2: gamepad open failure degrades to keyboard-only, not hard exit.
    fd = None
    gamepad_status = "NO PAD - KB ONLY"
    try:
        fd = os.open(device_path, os.O_RDONLY | os.O_NONBLOCK)
        gamepad_status = f"OK ({device_path})"
    except Exception as e:
        gamepad_status = f"NO PAD ({e})"

    # GAME SWITCHER: ask the pad what its right stick actually reports, ONCE,
    # here — the axis range is the one pad fact this app cannot afford to
    # assume (see the ABS_RY note in the H1 block). A refusal is not fatal:
    # the switcher falls back to 0-255 and keeps its out-of-range guard armed.
    _stick_range = _read_absinfo(fd, ABS_RY)

    state = {
        "pad_fd": fd,                 # TRIGGER CAL seeds its rest floor from it
        "matrix": matrix,
        "cursor_idx": 0,
        # Default tab: TOOLS when no game resolved (the install front door,
        # dossier §3), otherwise TELEMETRY. _start_tab lets the GAME SWITCHER's
        # re-exec land the operator back where they were; absent or invalid, the
        # ETK_NO_TARGET rule stands exactly as before.
        "current_tab": _start_tab(
            CURRENT_TAB_TOOLS if ETK_NO_TARGET else CURRENT_TAB_TELEMETRY),
        # Plain-language footer notice when the sweeps just did work — the
        # operator sees which discs became ES-ready (restart ES / reboot to
        # list them) and which titles picked up the golden tune (detail
        # lives in the TELEMETRY config-change rows and the app log).
        "status": " | ".join(
            ([f"ISO GAMES READY: {len(iso_ready)} (reboot to list in ES)"]
             if iso_ready else []) +
            ([f"GOLDEN TUNE seeded: {', '.join(seeded_ids)}"]
             if seeded_ids else [])),
        "gamepad_status": gamepad_status,
        "telemetry_scroll": 0,
        # TELEMETRY row selection + sub-mode. telemetry_cursor is an absolute
        # index into the merged (sessions+config) list; telemetry_scroll is
        # derived to keep it on-screen. CONFIRM on a row opens the detail view.
        "telemetry_cursor": 0,
        "telemetry_mode": "table",   # "table" | "detail"
        # Telemetry data caches — populated lazily on first TELEMETRY
        # render, invalidated on every tab-switch into TELEMETRY so a
        # CONFIG save or new post-mortem appears without a relaunch.
        "_sessions_cache": None,
        "_config_changes_cache": None,
        "_career_cache": None,
        "_pit_note_cache": None,
        # TOOLS tab sub-mode state machine (menu / install_confirm /
        # uninstall_list / uninstall_confirm / result).
        "tools_mode": "menu",
        "tools_cursor": 0,
        "tools_pkg": None,
        "tools_games": [],
        "tools_result": None,
        # PADDOCK tab (0.5.0 subscribe/install client). rows=None means the
        # index hasn't been fetched yet — it loads lazily on first tab entry.
        "paddock_rows": None,
        "paddock_repos": {},
        "paddock_sel": 0,
        "paddock_field": 0,            # _PF_PUSH | _PF_PULL
        "paddock_mode": "list",        # "list" | "result" | "pkg_confirm"
        "paddock_result": None,
        "paddock_index_date": "",
        "paddock_chipset": "",
        "paddock_driver_note": "",
        # GAME SWITCHER overlay model, or None when closed. Built by
        # _switcher_open on the SELECT press and dropped on the release, so
        # the installed-games scan lives exactly as long as the menu does.
        "switcher": None,
        # Right-stick calibration, resolved once at pad open. stick_probed
        # False means we are on the documented fallback and the stick has to
        # arm on a centred sample first; stick_disarmed latches for the rest
        # of the process the moment a sample proves the range wrong.
        "stick_range": _stick_range or _STICK_FALLBACK_RANGE,
        "stick_probed": _stick_range is not None,
        "stick_disarmed": False,
    }

    running = True
    while running:
        _draw(stdscr, state)

        # Keyboard input. getch can raise on resize/interrupt — that is
        # the only thing we ignore. Save errors must not be swallowed.
        try:
            ch = stdscr.getch()
        except curses.error:
            ch = -1

        if ch != -1:
            # GAME SWITCHER is a PAD chord and can only be opened by the pad,
            # so no key needs to reach it. Any key dismisses instead: that
            # swallows the keystroke (no tab-cycling behind the overlay) AND
            # leaves a keyboard escape hatch if the pad drops out mid-chord.
            if state.get("switcher") is not None:
                state["switcher"] = None
            # Tab switching (keyboard) — intercepted before per-tab dispatch.
            # [/] now CYCLE through the TABS display order (3 tabs).
            elif ch == ord('['):
                _cycle_tab(state, -1)
            elif ch == ord(']'):
                _cycle_tab(state, 1)
            else:
                verb = _dispatch_kb(state, ch)
                if verb in ("quit", "save_exit"):
                    running = False

        # Gamepad input — only if fd was successfully opened. Bounded drain:
        # analog trigger sweeps (ABS_Z/ABS_RZ) emit events far faster than
        # the 50ms frame clock, so trigger-axis events are folded into the
        # TRIGGER CAL model here (dropped elsewhere, as before) and at most
        # ONE other event per frame proceeds to normal dispatch — identical
        # semantics to the old single-read for everything but triggers,
        # without the queue backlog that would lag the live gauge.
        if fd is not None:
            data = None
            try:
                for _ in range(128):
                    chunk = os.read(fd, EVENT_SIZE)
                    if len(chunk) != EVENT_SIZE:
                        break
                    _, _, _t, _c, _v = struct.unpack(EVENT_FORMAT, chunk)
                    if _t == EV_ABS and _c in (ABS_Z, ABS_RZ):
                        if state.get("tools_mode") == "trigcal":
                            _trigcal_axis(state, _c, _v)
                        continue
                    # GAME SWITCHER modal capture. Folded HERE, exactly like
                    # the trigger axes above and for the same reason: a stick
                    # sweep out-runs the 50ms frame clock, and one event per
                    # frame would leave the selector chasing a queue. The rule
                    # itself lives in _switcher_absorb so it can be tested:
                    # only the SELECT RELEASE escapes to the dispatch below,
                    # so nothing the operator pressed under the overlay can
                    # act after it closes.
                    if _switcher_absorb(state, _t, _c, _v):
                        continue
                    data = chunk
                    break
            except BlockingIOError:
                pass
            except OSError as e:
                state["gamepad_status"] = f"PAD READ ERR ({e.errno})"
            if data and len(data) == EVENT_SIZE:
                _, _, etype, code, val = struct.unpack(EVENT_FORMAT, data)

                # Crash-frame preview (swayimg) intercept: while it's up, ANY
                # button press dismisses it early and is SWALLOWED, so the press
                # never also navigates / switches tabs underneath the image. The
                # 30s timeout is just the backstop. On EVERY close path we
                # re-assert foot fullscreen (the install-path fix) so Pitstop
                # isn't left split. Pitstop owns the pad here.
                pp = state.get("_preview_proc")
                preview_up = pp is not None and pp.poll() is None
                if pp is not None and not preview_up:
                    # auto-closed by the timeout backstop — restore Pitstop.
                    state["_preview_proc"] = None
                    _restore_pitstop_window(state.pop("_preview_env", None) or _tools_env())
                if preview_up:
                    # Any button OR D-pad PRESS dismisses (not a release: val==0
                    # is the up-release of the press that opened it).
                    is_press = (etype == EV_KEY and val == 1) or (
                        etype == EV_ABS and code in (ABS_HAT0X, ABS_HAT0Y) and val != 0)
                    if is_press:
                        subprocess.run(["pkill", "-x", "swayimg"],
                                       stdout=subprocess.DEVNULL,
                                       stderr=subprocess.DEVNULL)
                        state["_preview_proc"] = None
                        _restore_pitstop_window(state.pop("_preview_env", None) or _tools_env())
                    # swallow everything while the preview is on screen
                # GAME SWITCHER: the release commits (or dismisses) and closes.
                # Nothing else reaches here — the drain above swallowed it.
                elif state.get("switcher") is not None:
                    if etype == EV_KEY and code == BTN_SELECT and val == 0:
                        _switcher_release(state)
                # ...and the press opens it, on an eligible tab with no
                # sub-screen in front. Above the tab cycle so a held SELECT
                # owns the pad; when it is NOT eligible, SELECT falls through
                # to per-tab dispatch, which ignores it exactly as before.
                elif (etype == EV_KEY and val == 1 and code == BTN_SELECT
                      and _switcher_eligible(state)):
                    _switcher_open(state)
                # Tab switching (gamepad) — L1/R1 cycle through the tabs.
                elif etype == EV_KEY and val == 1 and code == BTN_TL:
                    _cycle_tab(state, -1)
                elif etype == EV_KEY and val == 1 and code == BTN_TR:
                    _cycle_tab(state, 1)
                else:
                    verb = _dispatch_pad(state, etype, code, val)
                    if verb in ("quit", "save_exit"):
                        running = False

        # GAME SWITCHER auto-repeat. Driven from the frame clock because
        # evdev only emits on CHANGE: a stick held at full deflection is
        # silent, so there is no event stream to repeat from.
        if state.get("switcher") is not None:
            _switcher_tick(state, time.time())

        # Execute a queued TOOLS long-operation (install / uninstall).
        # Runs here in the main loop so it has stdscr for the 'busy' frame;
        # the op itself blocks (RPCS3 owns the screen during an install)
        # and surfaces live progress through mako notifications.
        # Shaders & Caches: lazy scan (two du roots + the sweep dry-run pass).
        # Runs here so a busy frame covers the multi-second read. If the worker
        # died the model is still filled in, so the screen renders with "?"
        # sizes instead of sitting on a permanent "Scanning..." with no exit.
        if state.pop("cache_scan_request", None):
            _run_with_spinner(stdscr, "Reading vault and caches...",
                              _scan_cache_model, state,
                              progress={"frac": 0.0})
            if not state.get("cache_model"):
                state["cache_model"] = _cache_model_blank()

        action = state.pop("tools_action", None)
        if action:
            notifier = _Notifier()
            kind = action[0]
            skip_result = False
            if kind in ("install", "firmware") and BG_INSTALL_ENABLED:
                # BACKGROUND (0.8.4 default). Queue it and get out of the way:
                # the worker runs out of process, so the operator can keep
                # using the Pitstop, go back to ES, or close the terminal
                # while RPCS3 unpacks. Progress and the verdict arrive on the
                # ES-style notification surfaces, exactly as a scrape does.
                # Pre-flight stays HERE and stays synchronous — a refusal has
                # to be answerable on the screen the operator is looking at.
                pre = _install_preflight("fw" if kind == "firmware" else "pkg",
                                         action[1])
                if pre:
                    ok, lines = False, pre
                else:
                    qkind = "fw" if kind == "firmware" else "pkg"
                    rap = action[2] if kind == "install" else None
                    qok, why = _enqueue_install(qkind, action[1], rap)
                    name = os.path.basename(action[1])
                    if qok:
                        busy = _game_running()
                        notifier.post(
                            "QUEUED" if busy else "INSTALLING",
                            f"{name[:28]}" + ("  after your game" if busy
                                              else "  in the background"),
                            timeout=10000)
                        ok, lines = True, [
                            f"QUEUED:  {name}",
                            "",
                            "It installs in the background - you can keep",
                            "using the Pitstop, go back to your games, or",
                            "close this app. Watch the top-right corner.",
                        ] + (["", "It starts once you finish playing."]
                             if busy else [])
                    else:
                        ok, lines = False, [f"Could not queue: {why}"]
            elif kind == "install":
                # Modal fallback (ETK_BG_INSTALL=0).
                res = _run_with_spinner(
                    stdscr, "Installing PS3 package — please wait…",
                    _run_install, action[1], action[2], notifier,
                    indeterminate=True)
                ok, lines = res if res else (
                    False, ["package install failed — see log"])
            elif kind == "firmware":
                # Modal fallback (ETK_BG_INSTALL=0).
                res = _run_with_spinner(
                    stdscr, "Installing PS3 firmware — about a minute…",
                    _run_install_fw, action[1], notifier, indeterminate=True)
                ok, lines = res if res else (
                    False, ["firmware install failed — see log"])
            elif kind == "uninstall":
                _draw_tools_busy(stdscr, "uninstall")
                ok, lines = _run_uninstall(action[1], notifier)
            elif kind == "cache":
                res = _run_with_spinner(
                    stdscr, "Clearing - please wait...",
                    _run_cache_op, action[1], action[2], notifier)
                ok, lines = res if res else (False, ["cache op failed - see log"])
                state["cache_model"] = None       # force rescan on re-entry
            elif kind == "update_check":
                res = _run_with_spinner(
                    stdscr, "Checking GitHub for ETK updates…",
                    _self_update_check, indeterminate=True)
                if res and res[0] == "newer":
                    state["tools_update"] = res[1]
                    state["tools_mode"] = "update_confirm"
                    skip_result = True
                    ok, lines = True, []
                else:
                    ok, lines = (res[1] if res else
                                 (False, ["update check failed — see log"]))
            elif kind == "update_apply":
                res = _run_with_spinner(
                    stdscr, "Downloading + applying ETK update…",
                    _self_update_apply, action[1], indeterminate=True)
                ok, lines = res if res else (False, ["update failed — see log"])
                if ok:
                    state["tools_result"] = (ok, lines)
                    state["tools_mode"] = "update_done"
                    skip_result = True
            else:
                ok, lines = (False, [f"unknown action: {kind}"])
            if not skip_result:
                state["tools_result"] = (ok, lines)
                state["tools_mode"] = "result"
            # Drain input buffered during the (multi-second) blocking op so
            # a button pressed mid-install doesn't skip past the result.
            if fd is not None:
                try:
                    while os.read(fd, EVENT_SIZE):
                        pass
                except (BlockingIOError, OSError):
                    pass
            try:
                curses.flushinp()
            except Exception:
                pass

        # PADDOCK: lazy sync-status fetch (network) — run here so a busy
        # frame can be drawn while the API round-trip blocks.
        if state.pop("paddock_refresh_request", None):
            _run_with_spinner(stdscr, "Syncing with your paddock…",
                              _paddock_refresh, state, draw=_paddock_busy,
                              indeterminate=True)

        # PADDOCK: queued PUSH/PULL — shell out to paddock_sync.sh for the
        # selected game, streaming progress to mako. Same long-op pattern as
        # the TOOLS install above (no RPCS3 launch, so no screen handoff).
        pact = state.pop("paddock_action", None)
        if pact:
            prow = pact["row"]
            res = _run_with_spinner(
                stdscr, f"{pact['verb'].upper()}: {prow['name']} ↔ your paddock",
                _run_paddock_sync, pact["verb"], prow, _progress_notifier(),
                draw=_paddock_busy, indeterminate=True)
            ok, lines = res if res else (False, ["sync failed — see log"])
            state["paddock_result"] = (ok, lines)
            state["paddock_mode"] = "result"
            # Sync changed local or remote state — refresh the list next entry.
            if ok:
                state["paddock_refresh_request"] = True
            if fd is not None:
                try:
                    while os.read(fd, EVENT_SIZE):
                        pass
                except (BlockingIOError, OSError):
                    pass
            try:
                curses.flushinp()
            except Exception:
                pass

        # PADDOCK: queued known_repo install — download the operator-supplied
        # pkg/rap, verify, hand to the same headless installer the TOOLS tab
        # uses (nothing opens on screen). Pure-data invariant: ETK runs the
        # installer, the bytes are the operator's own.
        pkg_act = state.pop("paddock_pkg_action", None)
        if pkg_act:
            prow2, pent = pkg_act
            _paddock_busy(stdscr, f"Getting {prow2['name']}: downloading, then installing — watch notifications")
            ok, lines = _run_paddock_pkg_install(prow2, pent,
                                                _progress_notifier())
            state["paddock_result"] = (ok, lines)
            state["paddock_mode"] = "result"
            # A successful install changes the library — refresh on next entry.
            if ok:
                state["paddock_refresh_request"] = True
            if fd is not None:
                try:
                    while os.read(fd, EVENT_SIZE):
                        pass
                except (BlockingIOError, OSError):
                    pass
            try:
                curses.flushinp()
            except Exception:
                pass

    if fd is not None:
        os.close(fd)


if __name__ == "__main__":
    # curses.wrapper restores the terminal on exception before re-raising,
    # so by the time _fatal runs, stderr is plain again and the operator
    # can actually read what we print. _wait_for_dismiss now waits on the
    # gamepad as well, so a corrupted schema or YAML no longer soft-bricks
    # the rig until a power-press.
    try:
        curses.wrapper(main)
    except SystemExit:
        raise
    except KeyboardInterrupt:
        sys.exit(130)
    except Exception as e:
        _fatal(f"{e.__class__.__name__}: {e}", exc=e)
