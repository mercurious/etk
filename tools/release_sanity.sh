#!/usr/bin/env bash
# ==========================================================================
# tools/release_sanity.sh — ETK release sanity gates (run at every cut)
# --------------------------------------------------------------------------
# CHECK: artifact filenames are VERSION-ONLY (TRACK_MANUAL §C.4, law #8).
#   Feature-name cruft (`-audiofix0`, `-kgsl-parity0`, `-p0hook`, `-fiforesync`)
#   is a compulsive tendency that keeps slipping through and gets SHIPPED to the
#   end user (live miss: `KERNEL.rocknix-gtk-20260706-audiofix0` in v0.7.0). This
#   gate greps the names that ACTUALLY SHIP so it can't recur — treat it like a
#   `bash -n` / `py_compile` step in the release ritual.
#
# Scope = the shipping config, NOT loose local build junk. Superseded build
# outputs still sitting in ~/rocknix-gtk/artifacts/ (stock0, kgsl-parity0, ...)
# are intentionally NOT flagged — they don't ship; only what the config points
# at does. The checks:
#   - etk.conf              KERNEL_IMAGE   -> strict kernel version-only pattern
#   - os-install build      KERNEL default -> strict kernel version-only pattern
#   - drivers/*.so                         -> feature-word denylist
#   - install.sh            CORE_CATALOG / DRIVER_CATALOG -> feature-word denylist
#
# Local (gitignored) config lives in the main checkout; resolved via
# $ETK_DEPLOY_ROOT -> repo root -> $HOME/etk. A missing input SKIPs (not fails),
# so a fresh clone / CI run checks what it can and still passes.
#
# Exit non-zero on any violation. Extend with more gates below as needed.
# ==========================================================================
set -u

SELF_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$SELF_DIR/.." && pwd)
DEPLOY_ROOT="${ETK_DEPLOY_ROOT:-$REPO_ROOT}"

# Feature-word roots that have slipped (or could). NOTE what is deliberately
# absent: version tokens (0.2, 26.1.3), arch triplets (linux_aarch64) and
# edition labels (gtk-edition, gtk_0.4) are legitimate and must NOT be flagged.
FEATURE_WORDS="audiofix kgsl parity p0hook fiforesync fifo resync keepalive contextkeepalive querysurvive survive"

FAIL=0
c_ok=$'\033[32m'; c_bad=$'\033[31m'; c_warn=$'\033[33m'; c_off=$'\033[0m'
ok()   { printf "  ${c_ok}PASS${c_off}  %s\n" "$*"; }
bad()  { printf "  ${c_bad}FAIL${c_off}  %s\n" "$*"; FAIL=1; }
skip() { printf "  ${c_warn}SKIP${c_off}  %s\n" "$*"; }

# Resolve a local (possibly-gitignored) path across candidate roots.
find_local() {
    for r in "$DEPLOY_ROOT" "$REPO_ROOT" "$HOME/etk"; do
        [ -e "$r/$1" ] && { printf '%s\n' "$r/$1"; return 0; }
    done
    return 1
}

# install.sh pins, read as DATA (install.sh is never sourced): a quoted VAR="..."
# literal, and a driver_sha()/core_sha() case arm ("    <name>) echo "<sha>" ;;").
# There is no separate certified pin (operator 2026-12-02): the default core is
# CORE_CATALOG's first entry, the default driver DRIVER_CATALOG's.
_iv()   { sed -n "s/^$1=\"\(.*\)\"$/\1/p" "$REPO_ROOT/install.sh" 2>/dev/null | head -1; }
_iarm() { sed -n "s/^    $1) echo \"\([0-9a-f]*\)\" ;;.*/\1/p" "$REPO_ROOT/install.sh" 2>/dev/null | head -1; }

# Strict: a shipping KERNEL artifact must be KERNEL.rocknix-gtk-<8digits>-<ver>
# with <ver> = digits and dots only (0.2, 1, 1.4.0) — never a feature word. The
# 8-digit date is required: install.sh derives the boot-identity date from it
# (grep -oE '[0-9]{8}'), so a dateless name silently degrades to "dev".
check_kernel_versiononly() {
    ctx="$1"; name=$(basename "$2")
    case "$name" in
        KERNEL.rocknix-gtk-*) ;;
        *) skip "$ctx: '$name' is not a KERNEL.rocknix-gtk artifact"; return;;
    esac
    suffix=$(printf '%s' "$name" | sed -E 's/^KERNEL\.rocknix-gtk-[0-9]{8}-//')
    if [ "$suffix" = "$name" ]; then
        bad "$ctx: '$name' has no -<8-digit date>- segment (install.sh boot-identity date needs it)"
    elif printf '%s' "$suffix" | grep -Eq '^[0-9]+(\.[0-9]+)*$'; then
        ok "$ctx: $name"
    else
        bad "$ctx: '$name' — suffix '$suffix' is not version-only (law #8; use e.g. -0.2)"
    fi
}

# Denylist scan for artifact classes whose names legitimately carry words.
check_no_feature_words() {
    ctx="$1"; name=$(basename "$2")
    for w in $FEATURE_WORDS; do
        case "$name" in
            *"$w"*) bad "$ctx: '$name' contains feature word '$w' (law #8)"; return;;
        esac
    done
    ok "$ctx: $name"
}

echo "== ETK release sanity =="
echo "-- law #8: artifact filenames are version-only --"

# A. etk.conf KERNEL_IMAGE (the local kernel-deploy pointer)
if ETKCONF=$(find_local etk.conf); then
    KI=$(grep -E '^[[:space:]]*KERNEL_IMAGE=' "$ETKCONF" | tail -1 \
         | cut -d= -f2- | sed -e 's/"//g' -e "s/'//g" -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    if [ -z "$KI" ]; then
        skip "etk.conf KERNEL_IMAGE empty (stock kernel; nothing to ship)"
    else
        check_kernel_versiononly "etk.conf KERNEL_IMAGE" "$KI"
        [ -f "$KI" ] || skip "etk.conf KERNEL_IMAGE points at a missing file: $KI"
    fi
    # A dev-override here means this host is NOT installing the default AUTO
    # lane — legitimate mid-campaign, wrong posture at a cut. Surface it.
    RAI=$(grep -E '^[[:space:]]*RPCS3_APPIMAGE=' "$ETKCONF" | tail -1 \
         | cut -d= -f2- | sed -e 's/"//g' -e "s/'//g" -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    case "$RAI" in
        ""|stock) : ;;
        *) printf "  ${c_warn}NOTE${c_off}: etk.conf RPCS3_APPIMAGE dev-override active (%s) — this host installs THAT build, not the default AUTO lane; revert to \"\" before cutting\n" "$(basename "$RAI")" ;;
    esac
    # The forge core artifact names its base ("_<lineage>-<sha>_"); it must be
    # the PINNED base. 0.12.0 re-pinned b19cedaaf -> fecb84e14 (upstream rewrote
    # history; same tree), and a stale name would mint a core claiming a base
    # no node can fetch.
    FB=$(sed -n 's/^FORGE_RPCS3_BASE="\(.*\)"$/\1/p' "$ETKCONF" | tail -1)
    FA=$(sed -n 's/^FORGE_RPCS3_ARTIFACT="\([^"]*\)".*$/\1/p' "$ETKCONF" | tail -1)
    if [ -z "$FB" ] || [ -z "$FA" ]; then
        skip "etk.conf FORGE_RPCS3_BASE/FORGE_RPCS3_ARTIFACT not set"
    else
        case "$FA" in
            *"-${FB}_"*) ok "FORGE_RPCS3_ARTIFACT carries the pinned base $FB" ;;
            *) bad "FORGE_RPCS3_ARTIFACT ($FA) does not carry FORGE_RPCS3_BASE $FB" ;;
        esac
    fi
else
    skip "etk.conf not found (ok in CI / fresh clone)"
fi

# B. os-install image builder KERNEL default
if BUILD=$(find_local os-install/build/build_gtk_image_v2.sh); then
    KD=$(grep -E '^KERNEL=' "$BUILD" | tail -1 | sed -E 's/.*:-//; s/\}.*//')
    check_kernel_versiononly "build_gtk_image_v2.sh KERNEL default" "$KD"
else
    skip "os-install/build/build_gtk_image_v2.sh not found"
fi

# C. in-repo drivers
found_drv=0
for so in "$REPO_ROOT"/drivers/*.so; do
    [ -e "$so" ] || continue
    found_drv=1
    check_no_feature_words "drivers/" "$so"
done
[ "$found_drv" = 1 ] || skip "no drivers/*.so found"

# D. install.sh catalog emulator/driver asset names
if [ -f "$REPO_ROOT/install.sh" ]; then
    for CR in $(_iv CORE_CATALOG); do
        check_no_feature_words "install.sh CORE_CATALOG" "$CR"
    done
    CB=$(grep -E '^DRIVER_CATALOG=' "$REPO_ROOT/install.sh" | tail -1 | sed -E 's/^[^=]*=//; s/^"//; s/".*$//')
    for cb in $CB; do
        [ -n "$cb" ] && check_no_feature_words "install.sh DRIVER_CATALOG" "$cb"
    done
else
    skip "install.sh not found"
fi

# E. gtk_stack.json manifest — the self-update lane's pins must be in
# LOCKSTEP with install.sh's catalog defaults (two sources, one truth: a drifted
# manifest ships couch users a different stack than the host lane installs).
# Also enforces the five-asset release contract: the kernel asset named in
# the manifest must ship on the release like the other four.
MANIFEST="$REPO_ROOT/config/gtk_stack.json"
if [ -f "$MANIFEST" ] && [ -f "$REPO_ROOT/install.sh" ]; then
    M_RPCS3=$(python3 -c "import json;print(json.load(open('$MANIFEST'))['rpcs3']['asset'])" 2>/dev/null)
    M_RPCS3_SHA=$(python3 -c "import json;print(json.load(open('$MANIFEST'))['rpcs3']['sha256'])" 2>/dev/null)
    M_TURNIP=$(python3 -c "import json;print(json.load(open('$MANIFEST'))['turnip']['asset'])" 2>/dev/null)
    M_KERNEL=$(python3 -c "import json;print(json.load(open('$MANIFEST'))['kernel']['asset'])" 2>/dev/null)
    I_RPCS3=$(_iv CORE_CATALOG | awk '{print $1}')
    I_RPCS3_SHA=$(_iarm "$I_RPCS3")
    if [ "$M_RPCS3" = "$I_RPCS3" ] && [ "$M_RPCS3_SHA" = "$I_RPCS3_SHA" ]; then
        ok "gtk_stack.json rpcs3 pin matches install.sh CORE_CATALOG[0] (the default)"
    else
        bad "gtk_stack.json rpcs3 pin DRIFTED from install.sh CORE_CATALOG[0] ($M_RPCS3 vs $I_RPCS3)"
    fi
    if grep -qE "^DRIVER_CATALOG=.*$M_TURNIP" "$REPO_ROOT/install.sh" \
       && grep -q "$(python3 -c "import json;print(json.load(open('$MANIFEST'))['turnip']['sha256'])" 2>/dev/null)" "$REPO_ROOT/install.sh"; then
        ok "gtk_stack.json turnip pin matches install.sh DRIVER_CATALOG"
    else
        bad "gtk_stack.json turnip pin DRIFTED from install.sh (asset or sha missing there)"
    fi
    check_kernel_versiononly "gtk_stack.json kernel asset" "$M_KERNEL"
    printf "  ${c_warn:-}NOTE${c_off:-}: five-asset contract — '%s' must ship on the release\n" "$M_KERNEL"
else
    skip "config/gtk_stack.json or install.sh not found"
fi

echo
# --------------------------------------------------------------------------
# DOES THE PINNED ARTIFACT ACTUALLY EXIST?
# --------------------------------------------------------------------------
# Every check above validates NAMES and cross-file CONSISTENCY. None of them
# asked whether the thing being pinned is real. That blind spot shipped three
# separate defects, all found the same night (2026-08-06):
#   1. install.sh DRIVER_CATALOG pinned etk_turnip_rocknix_26.1.6_gtk_0.6.so,
#      which 404s on releases/latest — every fresh install silently fail-softed
#      to stock Turnip. gtk_stack.json agreed with install.sh, so the existing
#      lockstep check passed them both.
#   2. build_gtk_image_v2.sh defaulted TURNIP_SO to that same deleted gtk_0.6,
#      so the image lane would have died at its own input check.
#   3. …and defaulted KERNEL to -0.3 after the forge moved to etk-cloud.
# Local existence is a HARD failure. The network probe is advisory: a release
# is often cut before its assets are uploaded, and the gate must work offline.
echo "-- pinned artifacts exist --"
_probe_local() {  # $1=label  $2=path (may be a container path we remap)
    _p="$2"
    case "$_p" in
        /etk/*)         _p="$REPO_ROOT/${_p#/etk/}" ;;
        /rocknix-gtk/*) _p="$HOME/rocknix-gtk/${_p#/rocknix-gtk/}" ;;
    esac
    if [ -f "$_p" ]; then ok "$1: $(basename "$_p")"
    else bad "$1: MISSING on disk — $_p"; fi
}
if [ -f "$REPO_ROOT/os-install/build/build_gtk_image_v2.sh" ]; then
    for v in KERNEL APPIMAGE TURNIP_SO; do
        _d=$(sed -n "s/^$v=\"\${$v:-\(.*\)}\"$/\1/p" "$REPO_ROOT/os-install/build/build_gtk_image_v2.sh" | head -1)
        [ -n "$_d" ] && _probe_local "image lane $v default" "$_d"
    done
fi
for cb in $(sed -n 's/^DRIVER_CATALOG="\(.*\)"$/\1/p' "$REPO_ROOT/install.sh" | head -1); do
    _probe_local "install.sh DRIVER_CATALOG" "/etk/drivers/$cb"
done
_CC=$(_iv CORE_CATALOG)
_DEF=$(printf '%s' "$_CC" | awk '{print $1}')
# ZERO-SOURCE GATE (2026-08-27 stock-nuke): install.sh has exactly two sources
# for every CORE_CATALOG core — the local emulators/ copy, then the
# releases/latest asset (AUTO for the default at STEP 6.55, the catalog fetch at
# STEP 6.552 for the rest). ef062b5 pinned an artifact that was never published,
# the 0.9.0.1 mint retired the local copy, and BOTH lanes went dark: the next
# install deleted rpcs3-sa.custom and the rig silently ran stock all evening.
# The old shape of this check soft-SKIPPED both conditions ("expected until
# this cut publishes" / "ok in fresh clone"). On a host whose catalog is
# populated (= a deploy host, not a fresh clone/CI), a catalog core with no local
# copy is survivable only if the release actually serves it — so, per entry:
# local miss + not an asset = FAIL; local miss + offline = FAIL (unprovable).
# A core staged locally but not yet published is fine until the cut uploads it
# (etk-dossiers/release_v<ver>/draft.sh uploads the whole CORE_CATALOG).
_NCORES=$(ls "$REPO_ROOT"/emulators/*.AppImage 2>/dev/null | wc -l | tr -d ' ')
# Asks the API for releases/latest's asset LIST — never the download URL.
# The old probe (curl -L of releases/latest/download/$_DEF) pulled the full
# ~78 MB AppImage and bumped its public download_count on every forge, which
# is the only usage signal the release has (2026-10-02). Asset absent from the
# list = the 404 install.sh would hit; API unreachable/rate-limited = 000.
if [ -n "$_CC" ] && command -v curl >/dev/null 2>&1; then
    _rel=$(curl -s -m 20 -w '\n%{http_code}' \
        -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/mercurious/etk/releases/latest" 2>/dev/null || echo 000)
    _relcode=$(printf '%s\n' "$_rel" | tail -n 1)
    case "$_relcode" in 403|429) _relcode=000 ;; esac
    for _c in $_CC; do
        _lbl="CORE_CATALOG core"; [ "$_c" = "$_DEF" ] && _lbl="default core (CORE_CATALOG[0])"
        _code=$_relcode
        [ "$_code" = 200 ] && { printf '%s\n' "$_rel" | grep -qF "\"name\": \"$_c\"" || _code=404; }
        _local=0; [ -f "$REPO_ROOT/emulators/$_c" ] && _local=1
        case "$_code" in
            200) ok "$_lbl is an asset of releases/latest (API asset list): $_c" ;;
            000) if [ "$_local" = 0 ] && [ "$_NCORES" -gt 0 ]; then
                     bad "$_lbl has NO local copy and the GitHub API is unreachable/rate-limited — zero provable sources ($_c)"
                 else
                     skip "$_lbl reachability: GitHub API unreachable/rate-limited (local copy covers installs): $_c"
                 fi ;;
            *)   if [ "$_local" = 0 ] && [ "$_NCORES" -gt 0 ]; then
                     bad "$_lbl: HTTP $_code on releases/latest AND no local copy — install.sh has ZERO sources for $_c (the 2026-08-27 stock-nuke condition)"
                 else
                     skip "$_lbl not on releases/latest (HTTP $_code) — expected until this cut publishes (local copy covers installs): $_c"
                 fi ;;
        esac
    done
fi

echo
# --------------------------------------------------------------------------
# TWO CATALOGS, ONE RULE: THE RELEASE SHIPS [DEFAULT, ONE MORE] (operator, 2026-12-02)
# --------------------------------------------------------------------------
# Supersedes the 2026-08-10 rules (Turnip CUMULATIVE, cores never published,
# capped at 3 since 2026-11-03). Reason: cut the number of binaries each
# release distributes. Older drivers and cores stay downloadable from the older
# releases that carried them.
#
# TURNIP = exactly two drivers: [default stable, latest dev]. The FIRST is the
# default and must equal the manifest's turnip pin — that is what
# self-update and the flashable card take, so a pre-release sitting there would
# make devel the default for every new user. The SECOND is the dev arm: a
# labelled pre-release (-rc/-devel/-beta/-alpha) or a newer Mesa minor series
# than the default (26.2.8 + 26.3.1 is a valid pair). Both ship as release
# ASSETS (install.sh fetches from releases/latest/download), so both must be
# staged here and pinned by driver_sha().
#
# RPCS3 CORES = install.sh CORE_CATALOG: 1-2 AppImages, [the default, the
# previous release's default kept for regression tests], + STOCK (ROCKNIX's own
# rpcs3-sa, shipped by the OS — nothing distributed). The first is the default
# and must equal the manifest's rpcs3 pin; every entry is pinned by core_sha()
# and has a source (the zero-source gate above). rpcs3-EXP-* probes are never
# in it. Other cores in host emulators/ are this host's own (staged to its
# rigs, never published): NOTEd, not counted.
#
# Gated because the driver pins drifted for two releases: FORGE_TURNIP_VERS had
# already moved to the new pair while DRIVER_CATALOG, the manifest, the image
# lane and the PowerShell port all still named the old one, and nothing
# compared them.
echo "-- catalogs: two Turnip drivers, the core catalog --"
_CB=$(_iv DRIVER_CATALOG)
_JT=$(sed -n '/"turnip": {/,/}/p' "$REPO_ROOT/config/gtk_stack.json" \
    | sed -n 's/.*"asset": "\([^"]*\)".*/\1/p' | head -1)
_first=$(printf '%s' "$_CB" | awk '{print $1}')
_second=$(printf '%s' "$_CB" | awk '{print $2}')
_n=$(printf '%s\n' $_CB | grep -c .)
_is_pre() { case "$1" in *-rc[0-9]*|*-devel*|*-beta*|*-alpha*) return 0 ;; esac; return 1; }
_series() {  # etk_turnip_rocknix_26.3.1_gtk_0.9.so -> 26003 (major*1000 + minor)
    printf '%s' "$1" | sed -n 's/^etk_turnip_[a-z]*_\([0-9][0-9]*\)\.\([0-9][0-9]*\)\..*/\1 \2/p' \
        | awk '{print $1 * 1000 + $2}'
}
[ "$_n" -eq 2 ] && ok "turnip catalog is exactly two drivers: [stable default, dev arm]" \
                || bad "turnip catalog has $_n entries — exactly two ship, [latest stable, latest dev]; older drivers stay on older releases"
if _is_pre "$_first"; then bad "first entry is a PRE-RELEASE ($_first) — the default must be stable"
else ok "default driver is a stable build ($_first)"; fi
[ "$_JT" = "$_first" ] && ok "manifest turnip pin == the default driver" \
                       || bad "manifest pin ($_JT) != DRIVER_CATALOG[0] ($_first)"
if [ -n "$_second" ]; then
    _s1=$(_series "$_first"); _s2=$(_series "$_second")
    if _is_pre "$_second"; then ok "dev arm is a pre-release ($_second)"
    elif [ -n "$_s1" ] && [ -n "$_s2" ] && [ "$_s2" -gt "$_s1" ]; then ok "dev arm is a newer Mesa series than the default ($_second)"
    else bad "second entry ($_second) is not a dev arm — it must be a -rc/-devel/-beta/-alpha build or a newer Mesa minor series than $_first"; fi
fi
# Every catalog entry must be staged AND known to driver_sha, or its fetch
# either 404s or cannot be verified (the sha match is checked further down).
for _d in $_CB; do
    _miss=""
    [ -f "$REPO_ROOT/drivers/$_d" ] || _miss="not staged"
    [ -n "$(_iarm "$_d")" ] || _miss="${_miss:+$_miss, }no driver_sha arm"
    [ -z "$_miss" ] && ok "catalog: $_d" || bad "catalog: $_d — $_miss"
done
_cn=$(printf '%s\n' $_CC | grep -c .)
if [ "$_cn" -ge 1 ] && [ "$_cn" -le 2 ]; then ok "core catalog: $_cn AppImage(s) + stock (ROCKNIX's own, ships with the OS)"
else bad "core catalog has $_cn AppImages — 1-2 ship: [the default, the previous release's]"; fi
_JR=$(sed -n '/"rpcs3": {/,/}/p' "$REPO_ROOT/config/gtk_stack.json" | sed -n 's/.*"asset": "\([^"]*\)".*/\1/p' | head -1)
[ "$_JR" = "$_DEF" ] && ok "manifest rpcs3 pin == CORE_CATALOG[0] (the default)" \
                      || bad "manifest rpcs3 pin ($_JR) != CORE_CATALOG[0] (${_DEF:-none})"
for _c in $_CC; do
    case "$_c" in
        rpcs3-EXP-*) bad "core catalog: $_c is a probe — rpcs3-EXP-* builds are never published" ;;
        *) [ -n "$(_iarm "$_c")" ] && ok "core catalog: $_c" || bad "core catalog: $_c — no core_sha arm" ;;
    esac
done
# rpcs3-EXP-* probes are declared experiments (the Aug-06 perturb fleet
# convention): campaign-transient, never in a catalog, never published — they ride
# the host catalog only to reach TUNING > CORE. NOTEd loudly so a forgotten
# probe can't squat silently (2026-08-27: the EXP-maskoff mint ended
# "failed: sanity" purely because the gate had no probe concept).
_CORES_EXP=$(ls "$REPO_ROOT"/emulators/rpcs3-EXP-*.AppImage 2>/dev/null | wc -l | tr -d ' ')
if [ "$_CORES_EXP" -gt 0 ]; then
    printf "  ${c_warn}NOTE${c_off}: %s probe build(s) in the catalog (campaign-transient — retire after the A/B):\n" "$_CORES_EXP"
    ls "$REPO_ROOT"/emulators/rpcs3-EXP-*.AppImage 2>/dev/null | while read -r _p; do printf '        %s\n' "$(basename "$_p")"; done
fi
for _p in "$REPO_ROOT"/emulators/*.AppImage; do
    [ -e "$_p" ] || continue
    _b=$(basename "$_p")
    case "$_b" in rpcs3-EXP-*) continue ;; esac
    case " $_CC " in *" $_b "*) continue ;; esac
    printf "  ${c_warn}NOTE${c_off}: %s is not in CORE_CATALOG — this host stages it to its rigs; it is never published (retire it into emulators/retired/ when done)\n" "$_b"
done

echo
# --------------------------------------------------------------------------
# DOES THE PINNED SHA MATCH THE ARTIFACT ON DISK? (added 2026-08-10)
# --------------------------------------------------------------------------
# The 0.8.4 gate learned to ask whether a pinned artifact EXISTS. It never
# asked whether the pinned sha is the sha of the thing we actually staged —
# and a filename is not a build. Live miss this exists to stop (found at the
# 0.8.5 cut): the forge re-minted the RPCS3 core on 2026-08-07 09:09, staged
# it (80,153,723 B / 9a8a4fd7…) and wrote its .sha256 sidecar, while
# install.sh, the PowerShell port and gtk_stack.json all kept pinning the
# build it replaced (80,369,730 B / 395177a6…). Every name check passed;
# every file existed; the three pins agreed with each other. They were just
# all one build behind the forge. The kernel is the same hazard with the
# teeth in: -0.3.1 and -0.4.1 are BOTH exactly 60,246,528 bytes, so size
# cannot discriminate them — only the hash can.
echo "-- pinned sha == staged artifact --"
_sha_of() { shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1; }
_check_pin() {   # $1=label  $2=file on disk  $3=pinned sha
    if [ ! -f "$2" ]; then skip "$1: not staged locally ($(basename "$2"))"; return; fi
    _got=$(_sha_of "$2")
    if [ -z "$3" ]; then skip "$1: no sha pinned"
    elif [ "$_got" = "$3" ]; then ok "$1: pin matches the staged build"
    else
        bad "$1: pin is NOT the staged build"
        printf '        staged %s  (%s B)\n' "$(printf '%s' "$_got" | cut -c1-16)…" "$(wc -c < "$2" | tr -d ' ')"
        printf '        pinned %s\n' "$(printf '%s' "$3" | cut -c1-16)…"
    fi
}
_J_RP=$(sed -n 's/.*"sha256": "\([0-9a-f]\{64\}\)".*/\1/p' "$REPO_ROOT/config/gtk_stack.json" | sed -n 3p)
_J_KN=$(sed -n 's/.*"sha256": "\([0-9a-f]\{64\}\)".*/\1/p' "$REPO_ROOT/config/gtk_stack.json" | sed -n 1p)
_I_RPSHA=$(_iarm "$_DEF")
_check_pin "install.sh default core (CORE_CATALOG[0])" "$REPO_ROOT/emulators/$_DEF" "$_I_RPSHA"
if [ "$_J_RP" = "$_I_RPSHA" ]; then ok "gtk_stack.json rpcs3 sha matches install.sh"
else bad "gtk_stack.json rpcs3 sha DRIFTED from install.sh core_sha(CORE_CATALOG[0])"; fi
# Every published catalog entry, not just the defaults: a local copy is what
# draft.sh uploads, so it must be the pinned bytes.
for _c in $(printf '%s' "$_CC" | awk '{$1=""; print}'); do
    _check_pin "install.sh core_sha $_c" "$REPO_ROOT/emulators/$_c" "$(_iarm "$_c")"
done
for _d in $(printf '%s' "$_CB" | awk '{$1=""; print}'); do
    _check_pin "install.sh driver_sha $_d" "$REPO_ROOT/drivers/$_d" "$(_iarm "$_d")"
done
_KASSET=$(sed -n 's/.*"asset": "\(KERNEL\.[^"]*\)".*/\1/p' "$REPO_ROOT/config/gtk_stack.json" | head -1)
_check_pin "gtk_stack.json kernel sha" "$HOME/rocknix-gtk/artifacts/$_KASSET" "$_J_KN"
# THE DRIVER GETS THE SAME CHECK. Added 2026-08-10 after this gate — written
# the same day to catch exactly this — shipped covering only rpcs3 and kernel
# and missed a THIRD stale pin on its first real use: gtk_stack.json pinned
# 8a16efa6 (17,136,072 B, the .prev and the published asset) while the forge
# had re-minted a83c2306 (17,136,464 B) into drivers/. A gate that checks two
# of three artifacts is a gate with a hole in exactly the shape of the bug.
_J_TN=$(sed -n 's/.*"sha256": "\([0-9a-f]\{64\}\)".*/\1/p' "$REPO_ROOT/config/gtk_stack.json" | sed -n 2p)
_TASSET=$(sed -n '/"turnip": {/,/}/p' "$REPO_ROOT/config/gtk_stack.json" \
    | sed -n 's/.*"asset": "\([^"]*\)".*/\1/p' | head -1)
_check_pin "gtk_stack.json turnip sha" "$REPO_ROOT/drivers/$_TASSET" "$_J_TN"
# The image lane bakes the shipped card — it must name the SAME kernel.
_IMG_KN=$(sed -n 's|^KERNEL="\${KERNEL:-.*/\(KERNEL\.[^}]*\)}"|\1|p' "$REPO_ROOT/os-install/build/build_gtk_image_v2.sh" | head -1)
if [ -n "$_IMG_KN" ] && [ "$_IMG_KN" = "$_KASSET" ]; then
    ok "image lane bakes the pinned kernel ($_KASSET)"
else
    bad "image lane kernel DRIFTED (image: ${_IMG_KN:-none} vs pinned: $_KASSET)"
fi
# forge mints what the manifest ships, or the next cut re-opens this hole.
_F_KN="KERNEL.rocknix-gtk-$(sed -n 's/^FORGE_KERNEL_DATE="\${FORGE_KERNEL_DATE:-\(.*\)}"$/\1/p' "$REPO_ROOT/forge.sh" | head -1)-$(sed -n 's/^FORGE_KERNEL_VER="\${FORGE_KERNEL_VER:-\(.*\)}"$/\1/p' "$REPO_ROOT/forge.sh" | head -1)"
if [ "$_F_KN" = "$_KASSET" ]; then ok "forge.sh kernel lane targets the pinned kernel"
else bad "forge.sh would mint $_F_KN but the manifest ships $_KASSET"; fi

echo
# --------------------------------------------------------------------------
# THE GAME-TUNE NOTEBOOK IS CURRENT (added 2026-08-10)
# --------------------------------------------------------------------------
# config/config_<ID>.yml is a SHIPPED reference: it is what a fresh clone
# reads to learn the settled tune for a title. Every tune is authored on the
# rig in the Pitstop TUNING tab, and install.sh pulled the results only as far
# as gitignored Tier-B state — so the published notebook drifted a full
# release cycle behind the rig (24 of 41 titles at the 0.8.5 cut). install.sh
# now closes that gap on every deploy; this gate makes sure a cut cannot ship
# without it. Skips itself cleanly on a clone with no rig mirror.
echo "-- game-tune notebook current --"
if [ -x "$REPO_ROOT/tools/sync_game_configs.sh" ]; then
    _sync_out=$("$REPO_ROOT/tools/sync_game_configs.sh" --check 2>&1)
    _sync_rc=$?
    if [ "$_sync_rc" = 0 ]; then
        ok "config/ matches the rig's live tunes ($(printf '%s' "$_sync_out" | sed -n 's/^-- game tunes: \(.*\)$/\1/p'))"
    else
        bad "config/ game tunes are STALE vs the rig — run ./tools/sync_game_configs.sh and commit"
        printf '%s\n' "$_sync_out" | sed -n 's/^/      /p' | grep -E 'drift|new |stale' | head -6
    fi
else
    skip "tools/sync_game_configs.sh not found"
fi

echo
# --------------------------------------------------------------------------
# POWERSHELL PORT LOCKSTEP (added 2026-08-07)
# --------------------------------------------------------------------------
# The Windows port pulls rig-side heredocs from install.sh at runtime, so its
# LOGIC cannot drift — but its host-side pins are PS-native literals and
# drifted TWO releases (0.7.5) before anyone noticed: a fresh Windows install
# 404'd on releases/latest and silently fail-softed to stock. The port is NOT
# retiring (operator-affirmed 2026-08-07); it must ship the same stack.
echo "-- PowerShell port pin lockstep --"
PS1_FILE="$REPO_ROOT/windows_installer/etk-install.ps1"
if [ -f "$PS1_FILE" ] && [ -f "$REPO_ROOT/install.sh" ]; then
    I_RP=$(_iv CORE_CATALOG | awk '{print $1}')   # the default core: the port fetches only it
    I_RPSHA=$(_iarm "$I_RP")
    P_RP=$(sed -n 's/^\$defaultRpcs3[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$PS1_FILE" | head -1)
    P_RPSHA=$(sed -n 's/^\$defaultRpcs3Sha[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$PS1_FILE" | head -1)
    if [ -n "$P_RP" ] && [ "$P_RP" = "$I_RP" ] && [ "$P_RPSHA" = "$I_RPSHA" ]; then
        ok "PS port default core pin matches install.sh CORE_CATALOG[0]"
    else
        bad "PS port default core pin DRIFTED (ps1: ${P_RP:-none} vs install.sh: $I_RP)"
    fi
    I_TN=$(sed -n 's/^DRIVER_CATALOG="\(.*\)"$/\1/p' "$REPO_ROOT/install.sh" | head -1 | tr ' ' '\n' | sort)
    P_TN=$(sed -n 's/.*Name[[:space:]]*=[[:space:]]*"\(etk_turnip[^"]*\)".*/\1/p' "$PS1_FILE" | sort)
    if [ -n "$P_TN" ] && [ "$I_TN" = "$P_TN" ]; then
        ok "PS port Turnip catalog matches install.sh DRIVER_CATALOG"
    else
        bad "PS port Turnip catalog DRIFTED (ps1: $(echo $P_TN) vs install.sh: $(echo $I_TN))"
    fi

    # ---- INSTALL BEACON lockstep (added 2026-08-29, v0.8.7) --------------
    # The beacon is a SECURITY surface, not a nicety: an ETK install must be
    # impossible to run without the person holding the handheld noticing.
    # install.sh's half is pinned by tools/test_notify.py's [BEACON] suite; the
    # port is the OTHER way bytes reach a rig, and it shipped silent for four
    # releases. These are its gates.
    #
    # WHAT THEY DO NOT PROVE, stated as plainly as test_notify.py states it:
    # they are static reads of the .ps1. There is no pwsh on a release host, so
    # nothing here parses PowerShell — "unconditional" is inferred from column 0
    # (the port indents every nested block; the single script-wide try/finally
    # that carries the verdict does not branch, so it does not change that
    # reading), and no check can prove the rig actually rendered a card. That is
    # the operator's screen to verify — see WINDOWS_HOST_README.md.
    #
    # RESIDUAL, named rather than papered over: a beacon gated on a NON-config
    # local would still read as column-0 to these greps. What they close is a
    # CONFIG-driven kill-switch, which is what ALWAYS ON is actually about, plus
    # a deleted or malformed call site. Verified by mutation before shipping:
    # knob-gated block, inline gate, dropped stage, interpolated label,
    # non-terminating percent map, missing STOPPED verdict — 6/6 caught.
    P_ENV="$REPO_ROOT/windows_installer/etk-env.ps1"
    P_DEF=$(grep -cE '^function Invoke-RigToast[[:space:]]' "$PS1_FILE")
    # STRICT call form: `Invoke-RigToast <int> "<literal>" [ms]` and nothing
    # else on the line. The label is a FIXED ASCII literal because it reaches
    # the rig inside a single-quoted word of a remote shell command.
    P_CALL_RE='^[[:space:]]*Invoke-RigToast [0-9]+ "[^"$`'"'"'\\]*"([[:space:]]+(\$script:ToastBulkMs|[0-9]+))?[[:space:]]*$'
    P_CALLS=$(grep -cE "$P_CALL_RE" "$PS1_FILE")
    # EXACT ARITHMETIC, and it is load-bearing — same trick and same reason as
    # test_notify.py's: a call rewritten `if ($Knob) { Invoke-RigToast ... }`
    # stops matching the strict form, silently drops OUT of the roster, and
    # every other check below would then pass on a beacon a config can switch
    # off. Counting the raw token closes that hole (so no COMMENT in the .ps1
    # may spell the token either).
    P_TOK=$(grep -o 'Invoke-RigToast' "$PS1_FILE" | wc -l | tr -d ' ')
    if [ "$P_DEF" = 1 ] && [ "$P_TOK" = "$((P_CALLS + P_DEF))" ]; then
        ok "PS port defines the beacon; all $P_CALLS call sites are strict-form"
    else
        bad "PS port beacon roster is not exact ($P_DEF definition(s), $P_CALLS strict calls, $P_TOK raw tokens — a gated or malformed call escaped the form)"
    fi

    # ALWAYS ON. No parameter, no etk-env.ps1 value, no kill-switch may gate a
    # beacon: a switch is exactly what a silent installer would flip. Scan each
    # call line AND the two lines above it (comments excluded — several banners
    # legitimately NAME a kill-switch in prose right above a beacon that must
    # ignore it) for any etk-env.ps1 knob. $RigSsh/$EtkRoot are ADDRESSES, not
    # switches, so they are allowed.
    P_KNOBS=$(sed -n 's/^\$\([A-Za-z][A-Za-z0-9_]*\)[[:space:]]*=.*/\1/p' "$P_ENV" 2>/dev/null \
              | grep -vxE 'RigSsh|EtkRoot' | sort -u)
    P_GATED=""
    for _n in $(grep -nE '^[[:space:]]*Invoke-RigToast [0-9]' "$PS1_FILE" | cut -d: -f1); do
        _lo=$((_n - 2)); [ "$_lo" -lt 1 ] && _lo=1
        _ctx=$(sed -n "${_lo},${_n}p" "$PS1_FILE" | grep -v '^[[:space:]]*#')
        for _k in $P_KNOBS; do
            case "$_ctx" in *"\$$_k"*) P_GATED="$P_GATED $_n:\$$_k" ;; esac
        done
    done
    P_SWITCH=$(grep -cE '(NoBeacon|SkipBeacon|BeaconOff|QuietInstall|ETK_(TOAST|BEACON|ANNOUNCE)_(ENABLE|OFF|DISABLE|SKIP))' "$PS1_FILE")
    # `-f $P_ENV` is part of the verdict, not a precondition: a missing env file
    # would empty $P_KNOBS and silently disarm the scan into a free PASS.
    if [ -f "$P_ENV" ] && [ -z "$P_GATED" ] && [ "$P_SWITCH" = 0 ] && [ "$P_CALLS" -gt 0 ]; then
        ok "PS port: no beacon call site is gated by a knob, and no kill-switch exists"
    else
        bad "PS port beacon is GATED — ALWAYS ON is the whole security property (knob hits:${P_GATED:- none}; kill-switch tokens: $P_SWITCH; env file: ${P_ENV})"
    fi

    # The roster and the percentages are install.sh's own, so the two
    # installers draw a comparable card on the same rig. MINIMUM pinned, not
    # bounded: dropping a stage announcement must fail here, whatever its
    # label. The port legitimately has GAPS (no vault pull/push, no STEP
    # 6.4/6.45, no 6.552-6.554), so the contract is monotonic non-decreasing
    # ending at 100 — never a dense sequence.
    P_MIN=19
    P_PCTS=$(grep -oE '^[[:space:]]*Invoke-RigToast [0-9]+' "$PS1_FILE" | grep -oE '[0-9]+$' | tr '\n' ' ')
    P_MONO=$(printf '%s\n' "$P_PCTS" | awk '{ p=-1; o=1; for (i=1;i<=NF;i++) { if ($i+0 < p) o=0; if ($i+0 < 0 || $i+0 > 100) o=0; p=$i+0 } if (NF == 0 || p != 100) o=0; print o }')
    if [ "$P_CALLS" -ge "$P_MIN" ] && [ "$P_MONO" = 1 ]; then
        ok "PS port beacon map: $P_CALLS sites, monotonic, ends at 100"
    else
        bad "PS port beacon map BROKEN ($P_CALLS sites, need >= $P_MIN; monotonic-to-100: $P_MONO) [$P_PCTS]"
    fi

    # Both verdicts, and the announcement before the first MUTATION — the whole
    # point is that the handheld has already said so by the time the installer
    # pkills a daemon.
    P_FIRST=$(grep -nE '^[[:space:]]*Invoke-RigToast [0-9]' "$PS1_FILE" | head -1 | cut -d: -f1)
    P_MUT=$(grep -n 'pkill -f vault_d.sh' "$PS1_FILE" | head -1 | cut -d: -f1)
    if grep -q "'ETK INSTALL COMPLETE'" "$PS1_FILE" && grep -q "'ETK INSTALL STOPPED'" "$PS1_FILE"; then
        ok "PS port sends both terminal verdicts (COMPLETE / STOPPED)"
    else
        bad "PS port is missing a terminal verdict — an operator cannot tell a finished install from an abandoned one"
    fi
    if [ -n "$P_FIRST" ] && [ -n "$P_MUT" ] && [ "$P_FIRST" -lt "$P_MUT" ]; then
        ok "PS port announces itself before the first rig mutation (line $P_FIRST vs $P_MUT)"
    else
        bad "PS port announces AFTER its first mutation (beacon line ${P_FIRST:-none} vs pkill ${P_MUT:-none}) — that defeats the purpose"
    fi

    # Byte-exact coupling, same as install.sh's: the sender probe greps for the
    # `--progress` case label, because a rig carrying a sender that PREDATES the
    # progress form is the same problem as a rig carrying none. If this pattern
    # drifts from bin/etk_notify.sh, every Windows install silently demotes to
    # the /tmp fallback and nobody finds out.
    if grep -q "grep -q '\^--progress)'" "$PS1_FILE" \
       && grep -qE '^--progress\)' "$REPO_ROOT/bin/etk_notify.sh" 2>/dev/null; then
        ok "PS port beacon probes the rig sender for the progress form"
    else
        bad "PS port sender probe DRIFTED from bin/etk_notify.sh's '--progress)' label"
    fi
else
    skip "windows_installer/etk-install.ps1 not found"
fi

echo
# --------------------------------------------------------------------------
# PUBLISH IDENTITY (added 2026-09-03)
# --------------------------------------------------------------------------
# Every push/release goes out under the gh CLI's ACTIVE login, and a switch
# made anywhere else is invisible here. tools/identity_guard.sh is the pre-push hook; this gate
# runs it so a cut cannot be prepared under the wrong login either.
echo "-- publish identity --"
if [ -x "$REPO_ROOT/tools/identity_guard.sh" ]; then
    if _idg=$("$REPO_ROOT/tools/identity_guard.sh" 2>&1); then ok "$_idg"
    else bad "$(printf '%s' "$_idg" | head -1)"; fi
    [ -x "$REPO_ROOT/.git/hooks/pre-push" ] && ok "pre-push hook installed" \
        || bad "pre-push hook missing — run tools/identity_guard.sh --install"
else
    skip "tools/identity_guard.sh not found"
fi

echo
if [ "$FAIL" = 0 ]; then
    printf "${c_ok}== release sanity: PASS ==${c_off}\n"
else
    printf "${c_bad}== release sanity: FAIL — fix artifact names before cutting ==${c_off}\n"
fi
# --------------------------------------------------------------------------
# VERSION COHERENCE (added 2026-10-22, the 0.10.0 RC audit)
# --------------------------------------------------------------------------
# Every pin read 0.9.0 in 20 places while a 0.10.0 core sat in emulators/, and
# nothing here said so: this gate compared assets to assets, never the kit's
# own version to itself. APP_VERSION (what self-update compares to the tag and
# what the card bakes), gtk_stack (the manifest's edition) and the newest
# CHANGELOG heading (what the release body embeds) must be ONE string; the
# edition name must be set beside APP_VERSION at a cut (the boot line prints
# it). A kernel pin with four components is a hunt/forensics mint, never a
# release (0.6.4.4 passed the law-#8 regex on 2026-10-22). The PS port's
# driver catalog is compared by sha PAIR, not by name: a hand-edited name with
# a stale sha fails every Windows fetch.
echo
echo "-- version coherence --"
_AV=$(sed -n 's/^APP_VERSION = "\([^"]*\)".*/\1/p' "$REPO_ROOT/bin/etk_pitstop.py" | head -1)
_AE=$(sed -n 's/^APP_EDITION = "\([^"]*\)".*/\1/p' "$REPO_ROOT/bin/etk_pitstop.py" | head -1)
_GS=$(sed -n 's/.*"gtk_stack": *"\([^"]*\)".*/\1/p' "$REPO_ROOT/config/gtk_stack.json" | head -1)
_CL=$(grep -m1 -oE '^## \[[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?\]' "$REPO_ROOT/CHANGELOG.md" | tr -d '#[] ')
if [ -n "$_AV" ] && [ "$_AV" = "$_GS" ] && [ "$_AV" = "$_CL" ]; then
    ok "APP_VERSION == gtk_stack == newest CHANGELOG section ($_AV)"
else
    bad "version pins DISAGREE: APP_VERSION=${_AV:-none} gtk_stack=${_GS:-none} CHANGELOG=${_CL:-none} — bump all three in the cut commit"
fi
if [ -n "$_AE" ]; then ok "APP_EDITION set ($_AE Edition — the boot line and the CHANGELOG heading)"
else bad "APP_EDITION is empty — set the edition name beside APP_VERSION at the cut"; fi
if [ -n "$_AE" ] && [ -n "$_CL" ] && ! grep -m1 -E "^## \[$_CL\]" "$REPO_ROOT/CHANGELOG.md" | grep -q -- "$_AE Edition"; then
    bad "CHANGELOG [$_CL] heading does not name the '$_AE Edition'"
fi
_TAG=$(git -C "$REPO_ROOT" describe --tags --exact-match 2>/dev/null | sed 's/^v//')
if [ -n "$_TAG" ]; then
    [ "$_TAG" = "$_AV" ] && ok "HEAD tag v$_TAG == APP_VERSION" || bad "HEAD is tagged v$_TAG but APP_VERSION is $_AV (self-update compares them)"
else
    skip "HEAD carries no release tag (fine before the cut)"
fi
_KA=$(sed -n 's/.*"asset": "\(KERNEL\.[^"]*\)".*/\1/p' "$REPO_ROOT/config/gtk_stack.json" | head -1)
_KV=$(printf '%s' "$_KA" | sed -E 's/^KERNEL\.rocknix-gtk-[0-9]{8}-//')
_KN=$(printf '%s' "$_KV" | awk -F. '{print NF}')
if [ -n "$_KV" ] && [ "$_KN" -le 3 ]; then ok "manifest kernel generation has $_KN components ($_KV)"
else bad "manifest kernel '$_KA' has $_KN version components — four-component names are hunt/forensics mints, never a release pin"; fi
if [ -f "$PS1_FILE" ]; then
    _PS_PAIRS=$(awk '/^\$driverCatalog = @\(/ {inb=1; next} inb && /^\)/ {inb=0} inb && /Name[[:space:]]*=[[:space:]]*"etk_turnip/ {n=$0; gsub(/.*Name[[:space:]]*=[[:space:]]*"/,"",n); gsub(/".*/,"",n)} inb && n != "" && /Sha[[:space:]]*=[[:space:]]*"/ {s=$0; gsub(/.*Sha[[:space:]]*=[[:space:]]*"/,"",s); gsub(/".*/,"",s); print n, s; n=""}' "$PS1_FILE" | sort)
    _I_PAIRS=""
    for _n in $(sed -n 's/^DRIVER_CATALOG="\(.*\)"$/\1/p' "$REPO_ROOT/install.sh" | head -1); do
        _sha=$(sed -n "s/^    $_n) echo \"\([0-9a-f]*\)\" ;;.*/\1/p" "$REPO_ROOT/install.sh" | head -1)
        _I_PAIRS="$_I_PAIRS$_n $_sha
"
    done
    _I_PAIRS=$(printf '%s' "$_I_PAIRS" | sort)
    if [ -n "$_PS_PAIRS" ] && [ "$_PS_PAIRS" = "$_I_PAIRS" ]; then
        ok "PS port driver catalog matches install.sh by name AND sha"
    else
        bad "PS port driver catalog sha pairs DRIFTED from install.sh driver_sha() — regenerate the \$driverCatalog block"
        diff <(printf '%s\n' "$_I_PAIRS") <(printf '%s\n' "$_PS_PAIRS") | sed 's/^/      /' | head -6
    fi
fi

exit "$FAIL"
