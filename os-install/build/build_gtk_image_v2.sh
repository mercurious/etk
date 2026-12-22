#!/bin/bash
# ==========================================================================
# build_gtk_image_v2.sh — ETK Tier-I image, Candidate B (resize-capable)
# --------------------------------------------------------------------------
# v2 fixes the v1 first-boot forensics (ImageLaneFirstBootForensics_20260707.md):
#   * DO NOT bake /storage/.config  → ROCKNIX fs-resize runs → STORAGE grows to
#     fill ANY card (v1 baked .config → fs-resize refused "already initialised").
#   * UNIQUE LABELS (boot=ROCKNIX-GTK, storage=GTKSTOR) → split-brain-safe on the
#     operator's UFS rig AND survive fs-resize's tune2fs/fatlabel UUID-randomize
#     (v1's UUID-pin would have broken after a resize).
#   * ETK is STAGED (framework + GTK forks in $ETK_ROOT + /storage/{rpcs3,turnip},
#     none under .config so none block resize); it ACTIVATES when the user runs
#     install.sh from host (matches the spec's "config ETK with install.sh").
#   * chmod +x the seeded scripts (v1 shipped audio_watchdog.sh non-+x → 203/EXEC).
# SYSTEM squashfs still untouched (update-friendly). Unprivileged (mtools/mke2fs).
set -eu

# DEFAULTS MUST NAME THE ARTIFACTS THE RELEASE ACTUALLY SHIPS. Bitten at the
# 0.8.4 cut: TURNIP_SO still defaulted to gtk_0.6 — the bit-collision driver that
# had been unpublished and deleted — so the lane would have died at the input
# check below, and KERNEL still named -0.3 after the forge moved to etk-cloud.
# release_sanity.sh only validated the FILENAME FORMAT of these, never that the
# file exists or is the shipping one; that check is now in the gate too.
BASE_GZ="${BASE_GZ:-/work/ROCKNIX-SM8250.aarch64-20261202.img.gz}"
KERNEL="${KERNEL:-/rocknix-gtk/artifacts/KERNEL.rocknix-gtk-20261202-0.7.1}"
APPIMAGE="${APPIMAGE:-/etk/emulators/rpcs3-etk_gtk-edition-0.12.0_rpcs3-fecb84e14_linux_aarch64.AppImage}"
TURNIP_SO="${TURNIP_SO:-/etk/drivers/etk_turnip_rocknix_26.2.2_gtk_0.7.so}"
REPO="${REPO:-/etk}"
HOOK_SCRIPT="${HOOK_SCRIPT:-}"              # optional: bake /flash/mount-storage.sh (hostless hook)
# THE SEED IS RENDERED FROM THE KIT (0.11.0): gen_seed.sh extracts every unit and boot
# script install.sh writes (+ the config/ files it ships, + the wants-links it enables)
# into $ETK_ROOT/.seed_config, so a card boot carries the WHOLE kit the one-liner would
# install — the mic UCM bind, the USB-net heal, wake-off, mDNS heal, battery guard, UFS
# pin, Pitlink USB (off), SD rebind. Until 0.11.0 the seed was a static snapshot of one
# rig's .config (SEED_CONFIG=<dir>, gitignored, sole copies) and every unit added after
# the snapshot was missing on a card (v0.10.0 card walk, car12 2026-10-23). SEED_GEN=0
# builds a non-hostless test card; SEED_CONFIG=<dir> still stages a hand-made seed.
SEED_GEN="${SEED_GEN:-1}"
SEED_CONFIG="${SEED_CONFIG:-}"             # legacy: a pre-rendered seed dir instead of gen_seed.sh
KIT_COMMIT="${KIT_COMMIT:-}"               # stamped as $ETK_ROOT/.kit_commit (install.sh STEP 3 parity); derived from $REPO when unset
# NAMING (TRACK_MANUAL §C.4, law #8): pass OUT_IMG with a VERSION number (…-v3.img), never a
# feature name (…-p0hook.img) — feature names are cruft the end user must clean up at release.
OUT_IMG="${OUT_IMG:-/work/ROCKNIX-GTK-SM8250.aarch64-20260801.img}"
STORAGE_MIB="${STORAGE_MIB:-256}"          # small; fs-resize grows to full card
# ⚠ THESE DEFAULTS ARE NOT WHAT SHIPS. Verified 2026-08-06 by decompressing the
# published v0.8.3 image and reading the partition table directly (GPT; p1
# 'system' FAT label, p2 'storage' ext4 superblock label):
#     p1 = ROCKNIX-GTK        p2 = GTKSTOR
# i.e. the distributable uses the UNIQUE labels, not these. The comment that
# stood here claimed the opposite ("STANDARD labels = the distributable") and was
# wrong for at least two releases — the same stale line TRACK_MANUAL §A.2 flags
# with "do not trust this line; recover the labels by decompressing the image".
# The shipped invocation is in FLASH_AND_TEST.md and overrides all four:
#   HOOK_SCRIPT=/work/build/mount-storage.sh (SEED_GEN=1 is the default: gen_seed.sh) \
#   BOOT_LABEL=ROCKNIX-GTK STOR_LABEL=GTKSTOR KIT_COMMIT=<node HEAD> OUT_IMG=...
# Defaults stay STANDARD because they are the safe choice for a test card built
# to sit beside an internal ROCKNIX — but never cut a release from them.
BOOT_LABEL="${BOOT_LABEL:-ROCKNIX}"        # <=11 chars for FAT
STOR_LABEL="${STOR_LABEL:-STORAGE}"
FLIP2_DTB="/boot/grub/sm8250-retroidpocket-flip2.dtb"
WORK="/tmp/work2.img"; SEED="/tmp/seed2"; STOR="/tmp/storage2.ext4"

say(){ printf '\n\033[36m== %s\033[0m\n' "$*"; }
die(){ printf '\033[31mFAIL: %s\033[0m\n' "$*" >&2; exit 1; }
for f in "$BASE_GZ" "$KERNEL" "$APPIMAGE" "$TURNIP_SO"; do [ -f "$f" ] || die "missing input: $f"; done

say "1. decompress + map"
rm -f "$WORK"; gunzip -c "$BASE_GZ" > "$WORK"
MAP=$(parted -m "$WORK" unit B print 2>/dev/null)
BOOT_OFF=$(echo "$MAP" | awk -F: '/^1:/{gsub("B","",$2);print $2}')
STOR_START=$(echo "$MAP" | awk -F: '/^2:/{gsub("B","",$2);print $2}')
[ -n "$BOOT_OFF" ] && [ -n "$STOR_START" ] || die "partition map parse"
MI(){ mdir -i "$WORK@@$BOOT_OFF" "$@" 2>/dev/null; }
MC(){ mcopy -i "$WORK@@$BOOT_OFF" "$@" 2>/dev/null; }
echo "   boot FAT @ ${BOOT_OFF}B  STORAGE @ ${STOR_START}B"
# BOOT CHAIN of the base (2026-10-08): ROCKNIX 20261001+ ships SM8250 on ROCKNIX-ABL —
# no grub, and ::/KERNEL is an Android boot.img with the cmdline BAKED IN. Everything
# grub-era below (entries, numeric default, grubenv, the DTB path) has no object on
# such a base; the kernel goes into the ONE slot the ABL boots, with the card's unique
# labels rewritten INTO its cmdline (relabel_bootimg.py — only the two LABEL tokens
# move; the certified artifact is otherwise byte-identical), stock parked beside it as
# KERNEL.etk-stock (relabelled too, or a stock fallback would mount the internal
# ROCKNIX), and the osguard heal bundle seeded on STORAGE so an OS update's silent
# revert self-heals on a card-born install exactly as on a host install.
#
# OpenABL (ROCKNIX 20261101+): the kernel goes in BESIDE stock. The labels live in the
# entries' text, so nothing needs relabelling inside a kernel. A single card has to boot both
# Flip 2 panels and a wrong tree is a black panel, so etk-gtk.conf names NO devicetree here:
# OpenABL boots it on the Device model it already holds. osguard's first boot then runs
# bin/bls_deploy.sh, the same render a host install uses, which names the running model's
# tree, derives the kit DTB and writes etk-stock.conf. The card seeds only the bundle.
RELABEL="$REPO/os-install/build/relabel_bootimg.py"
STOCK_BOOT_LABEL="${STOCK_BOOT_LABEL:-ROCKNIX}"; STOCK_STOR_LABEL="${STOCK_STOR_LABEL:-STORAGE}"
KREL="${KREL:-}"                                   # kernel release the boot.img carries (manifest kernel_release) — ABL only
if MC ::/loader/entries/rocknix.conf /tmp/chain_bls.conf; then
  CHAIN=bls
  MC ::/KERNEL /tmp/stockK.img || die "base has no ::/KERNEL"
  [ "$(head -c 2 /tmp/stockK.img)" = "MZ" ] || die "base has BLS entries but ::/KERNEL is not a PE image — unknown boot chain"
  [ "$(head -c 2 "$KERNEL")" = "MZ" ] || die "base is OpenABL but KERNEL is not a raw PE Image (mint with FORGE_KERNEL_BASEDATE>=20261101)"
  [ -n "$KREL" ] || die "KREL (the kernel release, e.g. 7.2.0) is required on an OpenABL base — the osguard heal bundle keys on it"
  GTK_SHA=$(sha256sum "$KERNEL" | cut -d' ' -f1)
  KEXTRA=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["kernel"]["cmdline_extra"])' "$REPO/config/gtk_stack.json") \
    || die "config/gtk_stack.json has no kernel.cmdline_extra"
  [ -n "$KEXTRA" ] || die "kernel.cmdline_extra is empty"
elif MC ::/boot/grub/grub.cfg /tmp/chain_grub.cfg; then
  CHAIN=grub
  [ "$(head -c 8 "$KERNEL")" != "ANDROID!" ] || die "base is GRUB-era but KERNEL is a boot.img — a grub entry cannot boot it"
else
  MC ::/KERNEL /tmp/stockK.img || die "base has no ::/KERNEL"
  [ "$(head -c 8 /tmp/stockK.img)" = "ANDROID!" ] || die "base has neither grub.cfg nor a boot.img KERNEL — unknown boot chain"
  CHAIN=abl
  [ "$(head -c 8 "$KERNEL")" = "ANDROID!" ] || die "base is qcom-abl but KERNEL is not a boot.img (mint with FORGE_KERNEL_BASEDATE>=20261001)"
  [ -n "$KREL" ] || die "KREL (the boot.img's kernel release, e.g. 7.2.0) is required on an ABL base — the osguard heal bundle keys on it"
  [ -f "$RELABEL" ] || die "missing $RELABEL"
  python3 -I "$RELABEL" "$KERNEL" /tmp/gtkK.card.img "$STOCK_BOOT_LABEL" "$STOCK_STOR_LABEL" "$BOOT_LABEL" "$STOR_LABEL" \
    | sed 's/^/   GTK   /' || die "relabel of the GTK boot.img failed"
  python3 -I "$RELABEL" /tmp/stockK.img /tmp/stockK.card.img "$STOCK_BOOT_LABEL" "$STOCK_STOR_LABEL" "$BOOT_LABEL" "$STOR_LABEL" \
    | sed 's/^/   stock /' || die "relabel of the stock boot.img failed"
  GTK_CARD_SHA=$(sha256sum /tmp/gtkK.card.img | cut -d' ' -f1)
  STOCK_CARD_SHA=$(sha256sum /tmp/stockK.card.img | cut -d' ' -f1)
fi
echo "   boot chain: $CHAIN"

say "2. stage ETK seed — framework + GTK forks, NO .config (so fs-resize runs)"
rm -rf "$SEED"; mkdir -p "$SEED"
: > "$SEED/.please_resize_me"
ER="$SEED/games-internal/roms/etk"; mkdir -p "$ER/tools"
for d in bin scripts config; do
  rsync -a --exclude='__pycache__' --exclude='*.pyc' --exclude='.DS_Store' "$REPO/$d" "$ER/"
done
# The rest of what install.sh pushes under $ETK_ROOT, "<repo path> <path on the card>". A card never
# runs install.sh, so a file missing here is a dead feature on it (0.12.0 card walk: no plusb.py, and
# Pitlink USB crash-looped). tools/test_seed_gen.sh holds this list to install.sh's.
# --- card tools (begin) ---
CARD_TOOLS="tools/etk_drift.py tools/etk_drift.py
tools/vault_sweep.sh tools/vault_sweep.sh
tools/rocknix-bin/wl-mirror tools/wl-mirror
tools/rocknix-bin/chiaki tools/chiaki
tools/pitlink/plusb.py tools/pitlink/plusb.py
pro-tuning/install-protune.sh pro-tuning/install-protune.sh"
# --- card tools (end) ---
while read -r _src _dst; do
  install -D -m 0755 "$REPO/$_src" "$ER/$_dst" || die "could not stage $_src on the card"
done <<< "$CARD_TOOLS"
# chmod +x every daemon/script (v1's 203/EXEC fix — git ships some non-+x)
find "$ER/bin" "$ER/scripts" -type f \( -name '*.sh' -o -name '*.py' \) -exec chmod 0755 {} +
# .kit_commit: the card says which kit it carries, as install.sh STEP 3 stamps a rig
# ("unknown" on a zip checkout, "-dirty" with uncommitted changes). The v0.10.0 card
# walk read it UNSTAMPED. lane_image.sh hands the node checkout's HEAD in as KIT_COMMIT
# (the container may have no git); here it is only derived when nothing was passed.
if [ -z "$KIT_COMMIT" ]; then
  KIT_COMMIT=$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || echo unknown)
  [ "$KIT_COMMIT" != "unknown" ] && [ -n "$(git -C "$REPO" status --porcelain 2>/dev/null)" ] && KIT_COMMIT="${KIT_COMMIT}-dirty"
fi
printf '%s\n' "$KIT_COMMIT" > "$ER/.kit_commit"
echo "   kit commit stamped: $KIT_COMMIT"
# hostless activation payload: the .config the /flash hook installs on boot 2 (lives
# under $ETK_ROOT so it never trips fs-resize's /storage/.config guard)
SEED_ON=0
if [ -n "$SEED_CONFIG" ]; then
  [ -d "$SEED_CONFIG" ] || die "SEED_CONFIG set but missing: $SEED_CONFIG"
  cp -a "$SEED_CONFIG" "$ER/.seed_config"; SEED_ON=1
  echo "   staged a PRE-RENDERED seed from $SEED_CONFIG (legacy path; the kit's units are whatever that snapshot holds)"
elif [ "$SEED_GEN" = 1 ]; then
  [ -f "$REPO/os-install/build/gen_seed.sh" ] || die "missing $REPO/os-install/build/gen_seed.sh (the seed generator)"
  # The base's own Flip 2 DTBs decide the mic trio (gen_seed.sh --base-dtb): a base that
  # already carries the mic (ROCKNIX 20261202+) seeds no trio, as STEP 6.76 retires it.
  # OpenABL keeps them in ::/dtbs, grub-era at $FLIP2_DTB; an ABL base (in the boot.img) passes none.
  BASE_DTB_ARGS=()
  for _d in ::/dtbs/sm8250-retroidpocket-flip2.dtb ::/dtbs/sm8250-retroidpocket-flip2-visionox.dtb "::$FLIP2_DTB"; do
    # Named by the whole path: two candidates share a basename, and the rm must not take the other's copy.
    _f="/tmp/base_$(printf '%s' "${_d#::/}" | tr / _)"; rm -f "$_f"
    if MC "$_d" "$_f"; then BASE_DTB_ARGS+=(--base-dtb "$_f"); fi
  done
  bash "$REPO/os-install/build/gen_seed.sh" --repo "$REPO" --out "$ER/.seed_config" ${BASE_DTB_ARGS[@]+"${BASE_DTB_ARGS[@]}"} \
    || die "gen_seed.sh failed -- no seed, no card"
  SEED_ON=1
fi
if [ "$SEED_ON" = 1 ]; then
  # The seed's etk-gtk-version.service is the repo TEMPLATE (gen_seed.sh copies it
  # as install.sh scp's it, placeholders intact; the old snapshot had it frozen at
  # "0.7.0-20260706"). The /flash hook installs the seed directly and never runs
  # install.sh's sed, so render it here from this image's OWN inputs, so the
  # flashed card and the host install agree.
  # 0.10.0 added two more placeholders (@EDITION@ = the whole " -- X Edition" clause,
  # @KVER@ = the kernel generation off the Image name) and this lane kept rendering
  # only the first two: the v0.10.0 card walk (2026-10-23, car12) booted a console line
  # reading "ROCKNIX-GTK 0.10.0-20261001@EDITION@ -- kernel @KVER@". The derivations
  # below are install.sh's own (L2223-2230); tools/test_boot_identity.sh extracts this
  # block by its markers and renders it against the same fakes as install.sh's sed,
  # so the two can no longer drift apart silently. A surviving '@TOKEN@' is FATAL.
  # --- seed boot-identity render (begin) ---
  _GV=$(grep -m1 '^APP_VERSION' "$REPO/bin/etk_pitstop.py" | cut -d'"' -f2)
  _GE=$(grep -m1 '^APP_EDITION' "$REPO/bin/etk_pitstop.py" | cut -d'"' -f2)
  # @OSDATE@ = the ROCKNIX release this card boots: the base image's own date (0.12.0).
  _GD=$(basename "$BASE_GZ" | grep -oE '[0-9]{8}' | head -1)
  _GK=$(basename "$KERNEL" | sed -n 's/.*-[0-9]\{8\}-\([0-9.]*\)$/\1/p')
  for _t in "$ER/.seed_config/system.d/etk-gtk-version.service"; do
    [ -f "$_t" ] || continue
    sed -e "s/@GTKVER@/${_GV:-dev}/" -e "s/@OSDATE@/${_GD:-dev}/" \
        -e "s/@EDITION@/${_GE:+ -- $_GE Edition}/" -e "s/@KVER@/${_GK:-dev}/" \
        "$REPO/config/etk-gtk-version.service" > "$_t"
    _left=$(grep -o '@[A-Z]*@' "$_t" | sort -u | tr '\n' ' ')
    [ -z "$_left" ] || die "seed boot-identity still carries placeholder(s): $_left"
    echo "   re-rendered seed boot-identity: ROCKNIX-GTK ${_GV:-dev}-${_GD:-dev}${_GE:+ -- $_GE Edition} -- kernel ${_GK:-dev}"
  done
  # A unit dropped from the seed can leave its *.wants link behind (the snapshot era's
  # etk-sd-rebind.service -> "not-found" on every card boot, 2026-10-23; gen_seed.sh
  # links only units it carries, so on a generated seed this prunes nothing and the
  # kept-count below is the surface). Prune links whose target is gone, loudly.
  # Targets are resolved as the RIG sees them: the seed lands at /storage/.config, so an
  # absolute /storage/.config/... target maps INTO the copied seed, a relative one
  # resolves against the link's directory, and /usr/lib/systemd/system/... is the OS's
  # own unit, kept unseen (the container has no ROCKNIX squashfs). The first cut of
  # this prune resolved absolute targets in the CONTAINER and pruned all 13 links
  # (run 20261023-210514, image quarantined): the invariant below is what catches that.
  for _w in "$ER"/.seed_config/system.d/*.wants/*; do
    [ -L "$_w" ] || continue
    _tgt=$(readlink "$_w")
    case "$_tgt" in
      /storage/.config/*)  _res="$ER/.seed_config/${_tgt#/storage/.config/}" ;;
      /usr/lib/systemd/*)  continue ;;
      /*)                  _res="$_tgt" ;;
      *)                   _res="$(dirname "$_w")/$_tgt" ;;
    esac
    if [ ! -e "$_res" ]; then
      echo "   pruned dangling seed wants-link: $(basename "$(dirname "$_w")")/$(basename "$_w") -> $_tgt"
      rm -f "$_w"
    fi
  done
  [ -L "$ER/.seed_config/system.d/multi-user.target.wants/etk.service" ] \
    || die "seed prune removed multi-user.target.wants/etk.service -- this card would activate nothing"
  echo "   seed wants-links kept: $(find "$ER"/.seed_config/system.d/*.wants -type l | wc -l | tr -d ' ')"
  # --- seed boot-identity render (end) ---
  # THE STOCK MAKO STYLE + ETK BLOCKS (0.9.0). A hostless card never runs
  # install.sh STEP 1, and a virgin ROCKNIX has no mako config until its own
  # mako-notify first runs — mako's default layer is UNDER fullscreen ES, so
  # every toast (install beacon, verdicts, osguard's boot-time recovery
  # instruction) was invisible on a fresh card. Render the file install.sh
  # would write, from install.sh's own MKSTOCK + MK heredocs (one source).
  mkdir -p "$ER/.seed_config/mako"
  # awk stops at the FIRST block of each kind (install.sh carries the stock
  # template twice: the first-beacon seed and STEP 1's).
  {
    awk "/<<'MKSTOCK'\$/{f=1;next} /^MKSTOCK\$/{if(f)exit} f" "$REPO/install.sh"
    awk "/<<'MK'\$/{f=1;next} /^MK\$/{if(f)exit} f" "$REPO/install.sh"
  } > "$ER/.seed_config/mako/config"
  grep -q '^layer=overlay$' "$ER/.seed_config/mako/config" || die "seed mako config lost layer=overlay"
  grep -q '^\[app-name="ETK Progress"\]$' "$ER/.seed_config/mako/config" || die "seed mako config lost the ETK Progress block"
  echo "   seeded mako style: $(grep -c '^\[app-name=' "$ER/.seed_config/mako/config") ETK surfaces on the stock overlay style"
  # The SHIPPED Turnip dial (0.9.0): the seed is a snapshot of a past install
  # and carries whatever dial that rig had — usually none, which boots a fresh
  # card at "no barrier". Bake the kit's default (zlatez) so the card's first
  # session runs, and is ledger-attributed to, the dial the release certifies.
  # Same file Pitstop's DRIVER tab writes; the operator's next APPLY replaces it.
  if [ -f "$REPO/config/097-etk-turnip-dials.default" ]; then
    mkdir -p "$ER/.seed_config/profile.d"
    cp "$REPO/config/097-etk-turnip-dials.default" "$ER/.seed_config/profile.d/097-etk-turnip-dials"
    # ...and the attribution half: the postmortem stamps tune_tag from
    # active_tune.txt, so without it the card's first rows would read "default"
    # while the driver ran zlatez. Same pair Pitstop writes atomically.
    mkdir -p "$ER/etk_telemetry"
    sed -n 's/^# tune_tag: //p' "$REPO/config/097-etk-turnip-dials.default" | head -1 > "$ER/etk_telemetry/active_tune.txt"
    echo "   seeded Turnip dial: $(cat "$ER/etk_telemetry/active_tune.txt")"
  fi
  echo "   staged .seed_config: $(find "$ER/.seed_config" -type f | wc -l | tr -d ' ') files + $(find "$ER/.seed_config" -type l | wc -l | tr -d ' ') symlinks (hook installs on boot 2)"
  echo "   seed units: $(ls "$ER"/.seed_config/system.d/*.service "$ER"/.seed_config/system.d/*.timer 2>/dev/null | xargs -n1 basename | sed 's/\.service$//' | tr '\n' ' ')"
fi
# GTK forks staged where install.sh binds them (outside .config → don't block resize)
mkdir -p "$SEED/rpcs3" "$SEED/turnip/drivers"
cp "$APPIMAGE" "$SEED/rpcs3/rpcs3-sa.custom"; chmod 755 "$SEED/rpcs3/rpcs3-sa.custom"
# THE CARD MUST CARRY THE WHOLE DRIVER CATALOG, NOT JUST THE DEFAULT.
# $SEED/turnip/drivers IS what Pitstop's DRIVER tab enumerates (TURNIP_DRIVERS_DIR
# = /storage/turnip/drivers). This used to copy exactly ONE .so — TURNIP_SO — so a
# flashed card offered a chooser with a single entry: no downgrade, and the
# pre-release arm absent entirely. A host install never showed it, because
# install.sh STEP 6.5 fetches every DRIVER_CATALOG driver to the rig; only the
# hostless card was crippled, and only the operator flashing one would ever see it
# (found exactly that way, 2026-08-10).
# TURNIP_CATALOG = space-separated PATHS; TURNIP_SO stays the SELECTED default and
# must be one of them. Defaults to the single driver so old invocations still work.
TURNIP_CATALOG="${TURNIP_CATALOG:-$TURNIP_SO}"
TSO=$(basename "$TURNIP_SO")
_seen_default=0
for _drv in $TURNIP_CATALOG; do
  [ -f "$_drv" ] || die "TURNIP_CATALOG entry missing: $_drv"
  _b=$(basename "$_drv")
  cp "$_drv" "$SEED/turnip/drivers/$_b"; chmod 755 "$SEED/turnip/drivers/$_b"
  [ "$_b" = "$TSO" ] && _seen_default=1
done
[ "$_seen_default" = 1 ] || die "TURNIP_SO ($TSO) is not in TURNIP_CATALOG — the card would boot on a driver it does not ship"
printf '%s\n' "$TSO" > "$SEED/turnip/selected"
echo "   turnip catalog: $(ls "$SEED/turnip/drivers" | wc -l | tr -d ' ') driver(s), selected=$TSO"
if [ "$CHAIN" = abl ]; then
  # osguard heal bundle (install.sh STEP 6.4 KERNELABLREMOTE parity): the card's
  # own relabelled GTK boot.img + its sha/release, mode=default, chain=abl.
  mkdir -p "$SEED/rocknix-gtk/heal"
  cp /tmp/gtkK.card.img "$SEED/rocknix-gtk/heal/KERNEL.staged"
  printf '%s\n' "$GTK_CARD_SHA" > "$SEED/rocknix-gtk/heal/KERNEL.staged.sha256"
  printf '%s\n' "$KREL"         > "$SEED/rocknix-gtk/heal/KERNEL.staged.release"
  printf 'default\n'            > "$SEED/rocknix-gtk/heal/mode"
  printf 'abl\n'                > "$SEED/rocknix-gtk/heal/chain"
  echo "   seeded osguard heal bundle (ABL): KERNEL.staged $(stat -c %s /tmp/gtkK.card.img) B, release $KREL"
fi
if [ "$CHAIN" = bls ]; then
  # The bundle bin/bls_deploy.sh renders from. The kernel is the artifact, byte for byte.
  mkdir -p "$SEED/rocknix-gtk/heal"
  cp "$KERNEL" "$SEED/rocknix-gtk/heal/KERNEL.staged"
  printf '%s\n' "$GTK_SHA"              > "$SEED/rocknix-gtk/heal/KERNEL.staged.sha256"
  printf '%s\n' "$KREL"                 > "$SEED/rocknix-gtk/heal/KERNEL.staged.release"
  printf '%s\n' "$(basename "$KERNEL")" > "$SEED/rocknix-gtk/heal/KERNEL.staged.name"
  printf '%s\n' "$KEXTRA"               > "$SEED/rocknix-gtk/heal/cmdline_extra"
  printf 'default\n'                    > "$SEED/rocknix-gtk/heal/mode"
  printf 'bls\n'                        > "$SEED/rocknix-gtk/heal/chain"
  echo "   seeded osguard heal bundle (OpenABL): KERNEL.staged $(stat -c %s "$KERNEL") B, release $KREL"
fi
echo "   seed: $(du -sh "$SEED" | cut -f1)  (NO /storage/.config)"

# SIZE THE FILESYSTEM FROM THE SEED, NOT FROM A CONSTANT (2026-09-03). The
# Turnip catalog was CUMULATIVE until 2026-12-02 (two drivers since, §C.4) and the
# whole catalog rides the card, so the seed grew every cut: 7 drivers fit the 256 MiB fixed size at 0.8.7,
# the 9-driver 0.9.0 seed (229M) did not — mke2fs -d died populating the last
# driver and the lane failed after every input had verified. STORAGE_MIB is now
# a floor/override; the real size is seed + 25% + 64 MiB (journal, inode
# tables, reserved blocks), rounded up to 64 MiB. fs-resize grows the
# partition to the card on first boot regardless, and empty ext4 blocks gzip
# to nothing, so a larger initial filesystem costs the image nothing.
_SEED_MIB=$(( $(du -sk "$SEED" | cut -f1) / 1024 + 1 ))
_NEED_MIB=$(( _SEED_MIB + _SEED_MIB / 4 + 64 ))
_NEED_MIB=$(( (_NEED_MIB + 63) / 64 * 64 ))
if [ "$_NEED_MIB" -gt "$STORAGE_MIB" ]; then
  echo "   STORAGE ${STORAGE_MIB} MiB is too small for a ${_SEED_MIB} MiB seed -> using ${_NEED_MIB} MiB"
  STORAGE_MIB=$_NEED_MIB
fi
say "3. build ext4 STORAGE (${STORAGE_MIB} MiB, LABEL=$STOR_LABEL) — fs-resize grows it on 1st boot"
rm -f "$STOR"; BLOCKS=$(( STORAGE_MIB * 1024 / 4 ))
mke2fs -q -F -t ext4 -b 4096 -O ^orphan_file -L "$STOR_LABEL" -d "$SEED" "$STOR" "$BLOCKS"
dumpe2fs -h "$STOR" 2>/dev/null | grep -iE 'Filesystem features' | grep -q resize_inode \
  && echo "   resize_inode present (fs-resize-compatible)" || echo "   WARN: no resize_inode"
e2fsck -fn "$STOR" >/dev/null 2>&1 && echo "   e2fsck clean"

if [ "$CHAIN" = bls ]; then
say "4. boot FAT (OpenABL): relabel $BOOT_LABEL + KERNEL.gtk + the entries carry the card's labels"
mlabel -i "$WORK@@$BOOT_OFF" "::$BOOT_LABEL" 2>/dev/null || die "mlabel failed"
echo "   FAT volume: $(MI ::/ | awk '/Volume in drive/{print $NF}')"
FREE=$(MI ::/ | awk '/bytes free/{gsub(/[^0-9]/,"");print}'); KSZ=$(stat -c %s "$KERNEL")
[ "${FREE:-0}" -gt "$KSZ" ] || die "boot FAT too full for KERNEL.gtk (free=$FREE need=$KSZ)"
sed -E "s/boot=LABEL=[^ ]+/boot=LABEL=$BOOT_LABEL/; s/disk=LABEL=[^ ]+/disk=LABEL=$STOR_LABEL/" /tmp/chain_bls.conf > /tmp/rocknix.card.conf
CARD_OPT=$(sed -n 's/^options[[:space:]]*//p' /tmp/rocknix.card.conf | head -n1)
printf '%s' "$CARD_OPT" | grep -q "boot=LABEL=$BOOT_LABEL disk=LABEL=$STOR_LABEL" || die "the stock entry's options did not take the card's labels: $CARD_OPT"
printf 'title      ROCKNIX-GTK\nversion    %s\nlinux      /KERNEL.gtk\noptions    %s %s\n' \
    "$(basename "$KERNEL")" "$CARD_OPT" "$KEXTRA" > /tmp/etk-gtk.conf
printf 'default etk-gtk.conf\n' > /tmp/loader.conf
MC -o "$KERNEL" ::/KERNEL.gtk || die "could not write KERNEL.gtk"
MC -o /tmp/rocknix.card.conf ::/loader/entries/rocknix.conf || die "could not write rocknix.conf"
MC -o /tmp/etk-gtk.conf ::/loader/entries/etk-gtk.conf || die "could not write etk-gtk.conf"
MC -o /tmp/loader.conf ::/loader/loader.conf || die "could not write loader.conf"
echo "   ::/KERNEL.gtk = $GTK_SHA"
echo "   options: $CARD_OPT $KEXTRA"
elif [ "$CHAIN" = abl ]; then
say "4. boot FAT (qcom-abl): relabel $BOOT_LABEL + GTK boot.img in the slot (card labels baked) + stock parked"
mlabel -i "$WORK@@$BOOT_OFF" "::$BOOT_LABEL" 2>/dev/null || die "mlabel failed"
echo "   FAT volume: $(MI ::/ | awk '/Volume in drive/{print $NF}')"
FREE=$(MI ::/ | awk '/bytes free/{gsub(/[^0-9]/,"");print}'); KSZ=$(stat -c %s /tmp/gtkK.card.img); SSZ=$(stat -c %s /tmp/stockK.card.img)
[ "${FREE:-0}" -gt "$SSZ" ] || die "boot FAT too full to park the stock boot.img (free=$FREE need=$SSZ)"
MC -o /tmp/stockK.card.img ::/KERNEL.etk-stock || die "could not park KERNEL.etk-stock"
MC -o /tmp/gtkK.card.img ::/KERNEL || die "could not write the GTK boot.img into ::/KERNEL"
# KERNEL.md5 names the OS kernel's md5 (the updater's payload check; install.sh and
# osguard read it as 'the pristine stock'): point it at the parked, relabelled stock.
printf '%s  target/KERNEL\n' "$(md5sum /tmp/stockK.card.img | cut -d' ' -f1)" > /tmp/K2.md5
MC -o /tmp/K2.md5 ::/KERNEL.md5
echo "   ::/KERNEL = GTK boot.img $GTK_CARD_SHA"
echo "   ::/KERNEL.etk-stock = stock boot.img (relabelled) $STOCK_CARD_SHA"
echo "   cmdline: $(python3 -I "$RELABEL" show /tmp/gtkK.card.img)"
else
say "4. boot FAT: relabel $BOOT_LABEL + graft GTK kernel + branded LABEL-pinned grub"
mlabel -i "$WORK@@$BOOT_OFF" "::$BOOT_LABEL" 2>/dev/null || die "mlabel failed"
echo "   FAT volume: $(MI ::/ | awk '/Volume in drive/{print $NF}')"
FREE=$(MI ::/ | awk '/bytes free/{gsub(/[^0-9]/,"");print}'); KSZ=$(stat -c %s "$KERNEL")
[ "${FREE:-0}" -gt "$KSZ" ] || die "boot FAT too full for KERNEL.gtktest (free=$FREE need=$KSZ)"
MC -o "$KERNEL" ::/KERNEL.gtktest
MC ::/boot/grub/grub.cfg /tmp/base_grub2.cfg
cat > /tmp/etk_entries2.cfg <<EOF
menuentry 'ROCKNIX-GTK for Flip 2' \$menuentry_id_option 'etk-gtk-test' {
        savedefault
        search --set=root --label $BOOT_LABEL
        linux /KERNEL.gtktest boot=LABEL=$BOOT_LABEL disk=LABEL=$STOR_LABEL grub_portable rootwait console=tty0 quiet loglevel=3 panic=30 msm.context_keepalive=1
        devicetree $FLIP2_DTB
}
menuentry 'ROCKNIX-GTK for Flip 2 (verbose)' \$menuentry_id_option 'etk-gtk-verbose' {
        search --set=root --label $BOOT_LABEL
        linux /KERNEL.gtktest boot=LABEL=$BOOT_LABEL disk=LABEL=$STOR_LABEL grub_portable rootwait console=tty0 loglevel=7 panic=30 msm.context_keepalive=1
        devicetree $FLIP2_DTB
}
menuentry 'ROCKNIX-GTK fallback -- stock kernel' \$menuentry_id_option 'etk-fallback-stock' {
        savedefault
        search --set=root --label $BOOT_LABEL
        linux /KERNEL boot=LABEL=$BOOT_LABEL disk=LABEL=$STOR_LABEL grub_portable quiet rootwait console=tty0 video=efifb:off
        devicetree $FLIP2_DTB
}
EOF
awk 'BEGIN{ins=0} /^menuentry / && !ins{while((getline l < "/tmp/etk_entries2.cfg")>0)print l; close("/tmp/etk_entries2.cfg"); ins=1} {print}' \
    /tmp/base_grub2.cfg > /tmp/grub2.pre.cfg
# NUMERIC default pin (2026-08-28, root-caused on the internal 4Kn recovery
# and shared by any new-generator base): the 20260901-era grub build does NOT
# resolve string-id defaults (saved_entry / the abl block's `set
# default="${abl_dev}"`) and falls to menu entry 0. Our ETK primary IS entry 0
# (prepended above), so pin `set default=0` AFTER every stock default-setter
# (feature_menuentry_id line is the anchor, same as install.sh STEP 6.4) —
# deterministic on both grub generations; grubenv seeding below stays for the
# old-generation bases where env I/O still drives savedefault stickiness.
awk '/feature_menuentry_id/ && !ins { print "# ETK: pin default NUMERICALLY (entry 0 = ROCKNIX-GTK primary; string-id"; print "# defaults do not resolve on the 20260901-era grub build)."; print "set default=0"; print "set timeout=2"; print ""; ins=1 } { print } END { if (!ins) { print "set default=0"; print "set timeout=2" } }' \
    /tmp/grub2.pre.cfg > /tmp/grub2.cfg
grep -q '^set default=0$' /tmp/grub2.cfg || die "numeric default pin failed to land in card grub.cfg"
MC -o /tmp/grub2.cfg ::/boot/grub/grub.cfg
mmd -i "$WORK@@$BOOT_OFF" ::/EFI 2>/dev/null || true; mmd -i "$WORK@@$BOOT_OFF" ::/EFI/BOOT 2>/dev/null || true
MC -o /tmp/grub2.cfg ::/EFI/BOOT/grub.cfg
{ printf '# GRUB Environment Block\nsaved_entry=etk-gtk-test\n'; } > /tmp/grubenv2
PAD=$(( 1024 - $(stat -c %s /tmp/grubenv2) )); head -c "$PAD" /dev/zero | tr '\0' '#' >> /tmp/grubenv2
MC -o /tmp/grubenv2 ::/boot/grub/grubenv; MC -o /tmp/grubenv2 ::/EFI/BOOT/grubenv
fi
# --- optional: bake the hostless P0 hook into /flash (init sources /flash/mount-storage.sh) ---
if [ -n "$HOOK_SCRIPT" ]; then
  [ -f "$HOOK_SCRIPT" ] || die "HOOK_SCRIPT set but missing: $HOOK_SCRIPT"
  sh -n "$HOOK_SCRIPT" || die "hook has a syntax error (would abort init!): $HOOK_SCRIPT"
  MC -o "$HOOK_SCRIPT" ::/mount-storage.sh
  echo "   baked /flash/mount-storage.sh ($(stat -c %s "$HOOK_SCRIPT")B)"
fi

say "5. splice STORAGE + rewrite partition-table p2"
# +1 MiB tail: GPT keeps a 33-sector backup table AFTER the last partition
# (MBR needed nothing) — without the pad, p2's end sits past last-usable-lba
# and sfdisk refuses. fs-resize consumes the slack on first boot anyway.
NEW_BYTES=$(( STOR_START + STORAGE_MIB * 1024 * 1024 + 1048576 ))
truncate -s "$NEW_BYTES" "$WORK"
dd if="$STOR" of="$WORK" bs=1M seek=$(( STOR_START / 1048576 )) conv=notrunc status=none
SEC_SIZE=$(( STORAGE_MIB * 1024 * 1024 / 512 ))
sfdisk -d "$WORK" > /tmp/pt2.in 2>/dev/null
# GPT-aware (base went MBR->GPT at ROCKNIX 20260801): drop the dumped
# first-lba/last-lba bounds so sfdisk recomputes them for the RESIZED file —
# the dumped last-lba is the old end-of-disk, and keeping it rejects the new
# p2 ("last usable GPT sector is N, but M requested") while the backup header
# stays stranded mid-file. Harmless no-op on the old MBR (label: dos) bases.
awk -v n="$SEC_SIZE" '
    /^first-lba:/ || /^last-lba:/ { next }
    /img2 *:/ { sub(/size=[ ]*[0-9]+/, "size= " n) } { print }' /tmp/pt2.in > /tmp/pt2.out
grep -q "size= *$SEC_SIZE" /tmp/pt2.out || die "MBR p2 size rewrite failed"
sfdisk --no-reread -q "$WORK" < /tmp/pt2.out >/dev/null 2>&1 || die "sfdisk failed"

say "6. verify"
parted -m "$WORK" unit B print 2>/dev/null | sed 's/^/   /'
echo "   -- labels --"; blkid_fake=$(MI ::/ | awk '/Volume in drive/{print}'); echo "   FAT: $blkid_fake"
dd if="$WORK" of=/tmp/vs2.ext4 bs=1M skip=$(( STOR_START / 1048576 )) count="$STORAGE_MIB" status=none
echo "   ext4 label: $(dumpe2fs -h /tmp/vs2.ext4 2>/dev/null | awk -F: '/volume name/{gsub(/ /,"",$2);print $2}')"
echo "   -- boot FAT (KERNEL + $(case "$CHAIN" in abl) echo KERNEL.etk-stock ;; bls) echo KERNEL.gtk ;; *) echo KERNEL.gtktest ;; esac) + SYSTEM) --"; MI ::/ | grep -iE 'KERNEL|SYSTEM' | sed 's/^/   /'
if [ -n "$HOOK_SCRIPT" ]; then
  echo "   -- /flash/mount-storage.sh (hostless P0 hook) --"; MI ::/ | grep -i 'mount' | sed 's/^/   /'
  MC ::/mount-storage.sh /tmp/vh.sh 2>/dev/null && { grep -q 'mount_part "\$disk"' /tmp/vh.sh && echo "   hook mounts \$disk FIRST ✅" || die "hook missing the mount line"; sh -n /tmp/vh.sh && echo "   hook syntax OK ✅"; }
fi
if [ "$CHAIN" = bls ]; then
  echo "   -- OpenABL set (read back from the FAT) --"
  MC ::/KERNEL.gtk /tmp/vk2.img || die "cannot read ::/KERNEL.gtk back"
  [ "$(sha256sum /tmp/vk2.img | cut -d' ' -f1)" = "$GTK_SHA" ] && echo "   ::/KERNEL.gtk sha == the artifact ✅" || die "::/KERNEL.gtk is not the artifact"
  MC ::/loader/entries/etk-gtk.conf /tmp/ve2.conf || die "cannot read etk-gtk.conf back"
  grep -q "^options.*boot=LABEL=$BOOT_LABEL disk=LABEL=$STOR_LABEL" /tmp/ve2.conf && echo "   etk-gtk.conf carries the card labels ✅" || die "etk-gtk.conf lacks the card labels"
  grep -q '^options.*msm.context_keepalive=1' /tmp/ve2.conf && echo "   etk-gtk.conf carries the keepalive ✅" || die "etk-gtk.conf lacks the keepalive"
  grep -q '^devicetree' /tmp/ve2.conf && die "etk-gtk.conf names a devicetree: one card boots both Flip 2 panels" || echo "   no devicetree: the unit's Device model picks the tree ✅"
  MC ::/loader/loader.conf /tmp/vl2.conf || die "cannot read loader.conf back"
  [ "$(cat /tmp/vl2.conf)" = "default etk-gtk.conf" ] && echo "   default = etk-gtk.conf ✅" || die "loader.conf reads '$(cat /tmp/vl2.conf)'"
  MI ::/EFI >/dev/null 2>&1 && die "::/EFI present on an OpenABL card" || echo "   no grub on the card ✅"
  echo "   -- heal bundle on STORAGE --"; debugfs -R "ls /rocknix-gtk/heal" /tmp/vs2.ext4 2>/dev/null | tr -s ' ' | sed 's/^/   /'
  rm -f /tmp/vk2.img /tmp/ve2.conf /tmp/vl2.conf
elif [ "$CHAIN" = abl ]; then
  echo "   -- ABL slot (read back from the FAT) --"
  MC ::/KERNEL /tmp/vk2.img || die "cannot read ::/KERNEL back"
  [ "$(sha256sum /tmp/vk2.img | cut -d' ' -f1)" = "$GTK_CARD_SHA" ] && echo "   ::/KERNEL sha == relabelled GTK boot.img ✅" || die "::/KERNEL sha mismatch"
  VCMD=$(python3 -I "$RELABEL" show /tmp/vk2.img)
  printf '%s' "$VCMD" | grep -q "boot=LABEL=$BOOT_LABEL disk=LABEL=$STOR_LABEL" && echo "   slot cmdline carries the card labels ✅" || die "slot cmdline lacks the card labels: $VCMD"
  printf '%s' "$VCMD" | grep -q 'msm.context_keepalive=1' && echo "   slot cmdline carries the keepalive ✅" || die "slot cmdline lacks msm.context_keepalive=1"
  MC ::/KERNEL.etk-stock /tmp/vs2.img || die "cannot read ::/KERNEL.etk-stock back"
  [ "$(sha256sum /tmp/vs2.img | cut -d' ' -f1)" = "$STOCK_CARD_SHA" ] && echo "   ::/KERNEL.etk-stock sha == relabelled stock ✅" || die "parked stock sha mismatch"
  MC ::/KERNEL.md5 /tmp/vm2.md5; [ "$(cut -d' ' -f1 /tmp/vm2.md5)" = "$(md5sum /tmp/vs2.img | cut -d' ' -f1)" ] && echo "   KERNEL.md5 names the parked stock ✅" || die "KERNEL.md5 does not name the parked stock"
  MI ::/EFI >/dev/null 2>&1 && die "::/EFI present on an ABL card" || echo "   no grub on the card ✅"
  MI ::/rocknix_abl >/dev/null 2>&1 && echo "   rocknix_abl/ (the ABL installer) preserved ✅" || echo "   WARN: no rocknix_abl/ dir on the FAT"
  echo "   -- heal bundle on STORAGE --"; debugfs -R "ls /rocknix-gtk/heal" /tmp/vs2.ext4 2>/dev/null | tr -s ' ' | sed 's/^/   /'
  rm -f /tmp/vk2.img /tmp/vs2.img /tmp/vm2.md5
else
echo "   -- grub (label-pinned, ETK first) --"; MC ::/boot/grub/grub.cfg /tmp/vg2.cfg; grep -nE "ROCKNIX-GTK for Flip 2'|disk=LABEL|search --set=root --label" /tmp/vg2.cfg | head -4 | sed 's/^/   /'
fi
echo "   -- STORAGE (framework + forks + marker, NO .config) --"
debugfs -R "ls /" /tmp/vs2.ext4 2>/dev/null | tr -s ' ' | fold -sw100 | sed 's/^/   /'
echo "   etk/bin daemons: $(debugfs -R 'ls /games-internal/roms/etk/bin' /tmp/vs2.ext4 2>/dev/null | grep -c '\.')"
echo "   resize marker:"; debugfs -R "stat /.please_resize_me" /tmp/vs2.ext4 2>/dev/null | grep -i Type | sed 's/^/   /'
echo "   audio_watchdog.sh mode (must be 755, the 203/EXEC fix):"; debugfs -R "stat /games-internal/roms/etk/scripts/audio_watchdog.sh" /tmp/vs2.ext4 2>/dev/null | grep -i Mode | sed 's/^/   /'
if debugfs -R "ls /" /tmp/vs2.ext4 2>/dev/null | grep -q '\.config'; then die ".config present — would block fs-resize!"; else echo "   .config absent ✅ (fs-resize will run)"; fi
# SYSTEM untouched
MC ::/SYSTEM /tmp/nS2; gunzip -c "$BASE_GZ" > /tmp/bref2.img
BR=$(parted -m /tmp/bref2.img unit B print 2>/dev/null | awk -F: '/^1:/{gsub("B","",$2);print $2}')
mcopy -i "/tmp/bref2.img@@$BR" ::/SYSTEM /tmp/bS2 2>/dev/null
[ "$(sha256sum /tmp/nS2|cut -d' ' -f1)" = "$(sha256sum /tmp/bS2|cut -d' ' -f1)" ] && echo "   SYSTEM identical ✅" || die "SYSTEM changed"
rm -f /tmp/bref2.img /tmp/bS2 /tmp/nS2 /tmp/vs2.ext4

say "7. compress + sha"
rm -f "$OUT_IMG.gz"; gzip -c "$WORK" > "$OUT_IMG.gz"
sha256sum "$OUT_IMG.gz" | tee "$OUT_IMG.gz.sha256"
# the baked kernel's sha, for the lane's independent read-back (ABL: the RELABELLED one)
printf '%s\n' "${GTK_CARD_SHA:-$(sha256sum "$KERNEL" | cut -d' ' -f1)}" > "$OUT_IMG.kernel.sha256"
echo "   raw=${NEW_BYTES}B gz=$(stat -c %s "$OUT_IMG.gz")B -> $OUT_IMG.gz"
say "DONE (labels: boot=$BOOT_LABEL storage=$STOR_LABEL; ETK staged; fs-resize will grow STORAGE)"
