#!/bin/bash
# ==========================================================
# ETK PHASE 13.6: FLASHER (v14.1.0 - SENTRY STATE FIX + VAULT PUSH)
# ==========================================================
# ⚠️ THE OPERATOR RUNS THIS SCRIPT. CLAUDE NEVER DOES.
# WHY (TRACK_MANUAL §1.1, Law #9, the "deploy" threshold): THE RIG CAN BE BRICKED.
# This writes a physical device with a read-only root that boots a kernel we
# replace — it has already been frankenbooted once by an unattended kernel
# write, and a mid-race install (2026-07-05) cost the operator a race's credits
# and its telemetry (guard 49a0aa1). A human decides to take that risk and owns
# the outcome. Claude's job is to prepare the inputs — stage artifacts, set
# etk.conf knobs, run the host-side gates, write the handoff — then hand off
# and verify afterward from read-only telemetry.
# ==========================================================
# FIX: Sentry PREV_STATE typo ($-sign missing) caused state machine to never fire
# FIX: Added missing Step 4 vault push (host PC shaders -> rig)
# FIX: Added --delete to bin/scripts rsync to prevent stale file accumulation
# FIX: Added input_d.py kill in Step 0 to fully quiesce running ETK
# FIX: Provisioned correct RPCS3 custom config path on rig
# FIX: mkdir -p MangoHud dir before rsync on fresh/wiped rig
# FIX: Sentry hardcoded /dev/shm paths replaced with $SHM_DIR
# FIX: Final systemctl status check so DEPLOYMENT COMPLETE is honest
# ==========================================================

C='\033[0;36m'; G='\033[0;32m'; Y='\033[1;33m'; R='\033[0;31m'; N='\033[0m'

# ==========================================================
# FIRST-RUN: OPERATOR CONFIG WIZARD
# ==========================================================
# etk.conf is the operator's gitignored preferences file (rig SSH target,
# build tier, HUD options). On first run we generate it from
# etk.conf.example, auto-discovering the rig via mDNS — Rocknix publishes
# itself as <SOC>.local out of the box (avahi-daemon + ssh.service). On
# every subsequent run we just use the existing etk.conf.
# ==========================================================
if [ ! -f "./etk.conf" ]; then
    echo -e "${C}>>> First run — generating etk.conf...${N}"

    if [ ! -f "./etk.conf.example" ]; then
        echo -e "    ${R}[FAIL] etk.conf.example missing — repo is incomplete.${N}"
        exit 1
    fi

    # The wizard prompts the operator interactively. Bail loudly if there's
    # no controlling terminal so the install doesn't silently corrupt
    # etk.conf with an empty/garbage answer.
    if [ ! -r /dev/tty ]; then
        echo -e "    ${R}[FAIL] No interactive terminal — cannot run first-run wizard.${N}"
        echo -e "    ${R}       Run from a terminal, or copy etk.conf.example -> etk.conf${N}"
        echo -e "    ${R}       manually and re-run.${N}"
        exit 1
    fi

    # Self-name for filtering our own host out of the mDNS browse list.
    # macOS publishes the "Computer Name" from System Preferences (which
    # may contain spaces and punctuation — `hostname -s` returns the
    # different LocalHostName form, so the BSD hostname won't match).
    HOST_NAME=""
    if [ "$(uname)" = "Darwin" ] && command -v scutil >/dev/null 2>&1; then
        HOST_NAME=$(scutil --get ComputerName 2>/dev/null)
    fi
    [ -z "$HOST_NAME" ] && HOST_NAME=$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "")

    CANDIDATES=""
    if command -v dns-sd >/dev/null 2>&1; then
        # macOS native Bonjour. Background browse for 2s, kill, parse Add
        # rows. Split on "_ssh._tcp." so instance names containing spaces
        # survive (a ComputerName like "Operator's MacBook Air" would lose
        # words on whitespace awk).
        BROWSE=$( ( dns-sd -B _ssh._tcp local. 2>/dev/null & DPID=$!; sleep 2; kill $DPID 2>/dev/null; wait 2>/dev/null ) )
        CANDIDATES=$(printf '%s\n' "$BROWSE" \
            | awk -F'_ssh\\._tcp\\.[ \t]+' '/Add/ && NF > 1 { print $2 }' \
            | awk '{ sub(/[ \t]+$/, ""); print }' \
            | sort -u \
            | grep -vFx "$HOST_NAME" 2>/dev/null)
    elif command -v avahi-browse >/dev/null 2>&1; then
        CANDIDATES=$(avahi-browse -rtp _ssh._tcp 2>/dev/null \
            | awk -F';' '/^=/ { print $4 }' \
            | sort -u \
            | grep -vFx "$HOST_NAME" 2>/dev/null)
    else
        echo -e "    ${Y}[INFO] No mDNS browser (dns-sd / avahi-browse) found.${N}"
        echo -e "    ${Y}       Auto-discovery skipped; please enter the rig manually.${N}"
    fi

    N_CAND=$(printf '%s\n' "$CANDIDATES" | grep -c . 2>/dev/null || echo 0)
    CHOSEN=""
    case "$N_CAND" in
        0)
            echo -e "    ${Y}[INFO] No SSH hosts discovered on the LAN.${N}"
            printf "    Enter rig hostname or IP (e.g. SM8250.local, 192.168.1.53): "
            IFS= read -r ANSWER </dev/tty
            CHOSEN="$ANSWER"
            ;;
        1)
            CHOSEN=$(printf '%s\n' "$CANDIDATES" | head -n 1)
            echo -e "    ${G}[OK] Discovered rig: ${CHOSEN}.local${N}"
            CHOSEN="${CHOSEN}.local"
            ;;
        *)
            echo -e "    Multiple SSH hosts found on the LAN:"
            printf '%s\n' "$CANDIDATES" | awk '{ printf "      %d) %s.local\n", NR, $0 }'
            printf "    Pick rig number (1-%s) or 'q' to enter manually: " "$N_CAND"
            IFS= read -r PICK </dev/tty
            if [ "$PICK" = "q" ] || [ "$PICK" = "Q" ]; then
                printf "    Enter rig hostname or IP: "
                IFS= read -r ANSWER </dev/tty
                CHOSEN="$ANSWER"
            else
                MATCH=$(printf '%s\n' "$CANDIDATES" | sed -n "${PICK}p")
                [ -n "$MATCH" ] && CHOSEN="${MATCH}.local"
            fi
            ;;
    esac

    # Validate: non-empty, single line, no newlines or sed-breaking chars.
    if [ -z "$CHOSEN" ] || printf '%s' "$CHOSEN" | grep -q '[[:cntrl:]]'; then
        echo -e "    ${R}[FAIL] Invalid rig target (empty or contains control chars).${N}"
        exit 1
    fi

    # Generate etk.conf from example, substituting RIG_SSH.
    # macOS sed and GNU sed differ on `-i`; the .bak-then-delete pattern is
    # portable across both.
    cp ./etk.conf.example ./etk.conf
    sed -i.bak "s|^RIG_SSH=.*|RIG_SSH=\"root@${CHOSEN}\"|" ./etk.conf
    rm -f ./etk.conf.bak
    echo -e "    ${G}[OK] Wrote etk.conf with RIG_SSH=\"root@${CHOSEN}\"${N}"
    echo -e "    Edit ./etk.conf later to change tier, mode, or HUD options."
    echo ""
fi

source ./scripts/env.sh

# --- FLAG PARSE ---
# --restore-state: GATED Tier-B restore (host -> rig). Default off; this is
# the only path that writes to rig telemetry/configs/saves and is intended
# ONLY for standing a fresh/reflashed rig back up. Mirrors uninstall.sh's
# --zap-vault gating idiom. Tolerated in any arg position.
# --verbose / -v: bypass the Pit Wall TUI; use raw rsync progress output.
# Useful for diagnosing failed installs (per-file rsync detail surfaces).
# --pair: run ONLY the host->rig SSH pairing wizard, then exit. Use to
# (re)establish passwordless auth without a full install (e.g. after a card
# reflash invalidates the rig's host key / authorized_keys).
RESTORE_STATE=0
DO_PAIR_ONLY=0
for arg in "$@"; do
    case "$arg" in
        --restore-state) RESTORE_STATE=1 ;;
        --verbose|-v) ETK_VERBOSE=1 ;;
        --pair) DO_PAIR_ONLY=1 ;;
        # --sync-mode=MODE overrides etk.conf's VAULT_SYNC for this run only
        # (full|backup|off). See the Tier-A gates in Steps 2 & 4.
        --sync-mode=*) VAULT_SYNC="${arg#*=}" ;;
        --no-vault-sync) VAULT_SYNC="off" ;;
    esac
done
# Normalize + validate the Tier-A shader-sync mode (env.sh already defaulted it
# to 'full' from etk.conf; a --sync-mode flag above may have overridden it).
case "$VAULT_SYNC" in
    full|backup|off) ;;
    *) echo -e "${Y}>>> Unknown VAULT_SYNC='$VAULT_SYNC' — using 'full'.${N}"; VAULT_SYNC="full" ;;
esac

# ==========================================================
# SSH PAIRING (host -> rig)
# Must run BEFORE the TUI activates and BEFORE STEP 0's first ssh, so the
# (at most one) rig password prompt happens cleanly. scripts/etk_pair.sh is
# test-first + idempotent: an already-reachable host pays ZERO passwords; a
# fresh/reflashed rig pairs with exactly one. Without it, every ssh/scp below
# would prompt for the rig password (the bug this wizard exists to kill).
# Single source of truth: the rig-side key-install logic lives once in
# etk_pair.sh and is shared with the PowerShell port via Get-Heredoc.
# ==========================================================
if [ -f "./scripts/etk_pair.sh" ]; then
    bash ./scripts/etk_pair.sh "$RIG_SSH"
    PAIR_RC=$?
    if [ "$DO_PAIR_ONLY" = "1" ]; then
        exit $PAIR_RC
    fi
    if [ "$PAIR_RC" -ne 0 ]; then
        echo -e "${R}>>> SSH pairing failed — cannot reach the rig passwordlessly.${N}"
        echo -e "${R}    Fix the handshake (README / WINDOWS_HOST_README.md), then re-run,${N}"
        echo -e "${R}    or run './install.sh --pair' to retry pairing on its own.${N}"
        exit 1
    fi
elif [ "$DO_PAIR_ONLY" = "1" ]; then
    echo -e "${R}>>> scripts/etk_pair.sh not found — cannot --pair.${N}"
    exit 1
fi

# ==========================================================
# CAR CHECK (two-rig garage, 2026-10-07)
# The garage hosts more than one rig, named by RAM (car8, car12). Before the
# first rig contact that ACTS, confirm the unit at $RIG_SSH is the car this
# run means: its MemTotal must match the car's GB and its /storage/.etk/car
# name (if assigned) must match CAR. Day one, car12 squatted car8's USB address
# and accepted car8's key; only ssh host-key checking stood between this
# installer and the wrong unit (dossiers/TwoRigGarage_20261007.md).
# Opt-in: no CAR in etk.conf = report only, never blocks (single-rig installs).
# ==========================================================
# >>> CAR CHECK
if [ -f "./scripts/etk_car.sh" ]; then
    . ./scripts/etk_car.sh
    CAR_MSG=$(etk_car_verify "$RIG_SSH" "${CAR:-}"); CAR_RC=$?
    echo -e "${C}>>> ${CAR_MSG}${N}"
    if [ "$CAR_RC" -ne 0 ]; then
        echo -e "${R}>>> Install refused: the unit at $RIG_SSH is not ${CAR}.${N}"
        echo -e "${R}    Check CAR / RIG_SSH in etk.conf, or which car is plugged in.${N}"
        exit 1
    fi
fi
# <<< CAR CHECK

# ==========================================================
# LIVE-SESSION GUARD (operator-directed 2026-07-05)
# NEVER deploy over an active race. STEP 0 kills the telemetry
# daemons and STEP 6 restarts the Sentry, which re-seeds SHM and
# re-fires ignition mid-game — the running session's ledger
# baseline (and the driver's race) are the casualties. Refuse to
# proceed while the emulator is running; finish or exit the game,
# then re-run. The bracketed pgrep pattern defeats the
# ssh-cmdline self-match (the `pgrep -f` trap, TRACK_MANUAL §Q).
# ==========================================================
if ssh $RIG_SSH 'pgrep -f "AppRun.wrappe[d]|rpcs3-s[a]" >/dev/null 2>&1'; then
    echo -e "${R}>>> A game session is RUNNING on the rig — install refused.${N}"
    echo -e "${R}    Deploying now would kill live telemetry and could cost the${N}"
    echo -e "${R}    current race. Finish or exit the game, then re-run ./install.sh.${N}"
    exit 1
fi

# Source the install-time TUI library (host-only; never pushed to rig).
# Provides tui_step_start, tui_step_progress, tui_step_done, tui_rsync, etc.
# Falls back to no-op stubs / passthrough behaviour in verbose / non-tty mode.
source ./tools/tui.sh 2>/dev/null || true

# ==========================================================
# RIG INSTALL BEACON (operator-decided 2026-08-29)
# An ETK install must be impossible to run without the person holding the
# handheld noticing. From here to the last step the rig's own screen carries
# an "ETK Progress" card: overall percent and the name of the running stage,
# and NOTHING else — no paths, no game ids, no host names.
#
# ALWAYS ON. There is no env gate, no etk.conf knob and no kill-switch, by
# design: a switch is exactly what a silent installer would flip, so the only
# way to install without announcing it is to edit this file. Every other
# optional surface in this script ships with a kill-switch; this one is the
# deliberate exception.
#
# HONEST ABOUT WHAT IT IS: this is COOPERATIVE ANNOUNCEMENT, not foreign-
# installer detection. It proves THIS installer announced itself. It cannot
# see, and makes no claim about, an installer that chose not to.
#
# Fail-soft (§1): a beacon may NEVER break or block an install. The body
# swallows its own failures and every call site is `|| true`-guarded, so a rig
# with no bus, no mako, or a half-provisioned $ETK_ROOT installs exactly as it
# did before — just without the card.
#
# QUOTING: the label reaches the rig inside a single-quoted word in a remote
# shell command. Labels are therefore FIXED ASCII literals written at the call
# sites (<= 40 chars). NEVER interpolate a game id, a path, an etk.conf value
# or anything else operator-supplied into this call — tools/test_notify.py
# enforces that statically.
# ==========================================================
ETK_TOAST_ID=""      # live notification id; replaces the card in place
ETK_TOAST_SH=""      # resolved rig-side sender path ("-" once we have given up)
ETK_TOAST_STAGE=""   # last stage announced — the STOPPED verdict's body
ETK_TOAST_FIRED=0    # 1 once a terminal verdict went out (double-fire guard)

# Backstop for a beacon that precedes a SINGLE bulk transfer with no seam to put
# another beacon in — a whole-vault rsync, the ~78 MB AppImage fetch, a kernel
# Image scp. The 45 s default would expire mid-transfer and blank the handheld
# for minutes, which is the failure this whole surface exists to prevent; an
# infinite expire would leave an IMMORTAL stale card after a SIGKILL. Ten
# minutes covers these on a slow link and still self-clears. Everywhere the code
# has a seam, the answer is another beacon, not a longer window.
ETK_TOAST_BULK_MS=600000

rig_toast() {
    local pct="$1"
    local stage="$2"
    local ttl="${3:-45000}"
    ETK_TOAST_STAGE="$stage"
    if [ -z "$ETK_TOAST_SH" ]; then
        # VIRGIN RIG: the first beacon fires before STEP 3 has pushed bin/, so
        # on a fresh/reflashed rig the sender does not exist yet. Seed one copy
        # in /tmp and keep using it for the whole run — /tmp survives as long as
        # the boot, which is longer than any install. Such a rig has no
        # [app-name="ETK Progress"] mako block either (STEP 1 writes it), so the
        # card falls back to stock styling.
        #
        # ...IF there is a stock styling. A virgin rig has NO mako config at
        # all: ROCKNIX's mako-notify generates /storage/.config/mako/config on
        # its first use (a brightness/volume key), and until then mako runs on
        # its defaults — whose layer sits UNDER fullscreen EmulationStation.
        # Every beacon was accepted by the bus (id returned, rc 0) and drawn
        # where nobody could see it; STEP 1 then hit "[SKIP] mako config
        # absent" and left it that way (0.9.0 card walk, 2026-09-03,
        # screenshot-proven). Seed mako-notify's own template first — byte-
        # identical, so a rig we seed and a rig ROCKNIX seeds look the same —
        # and reload mako on the session bus it actually listens on. Never
        # touches an existing config. Fail-soft: a miss here costs the card,
        # not the install.
        ssh $RIG_SSH "test -f /storage/.config/mako/config" >/dev/null 2>&1 || \
        ssh $RIG_SSH "mkdir -p /storage/.config/mako && cat > /storage/.config/mako/config && XDG_RUNTIME_DIR=/var/run/0-runtime-dir DBUS_SESSION_BUS_ADDRESS=unix:path=/var/run/0-runtime-dir/bus makoctl reload" >/dev/null 2>&1 <<'MKSTOCK'
max-visible=1
layer=overlay
font=monospace 30
text-color=#ffffff
text-alignment=center
background-color=#000000
border-size=0
border-radius=10
default-timeout=1500
anchor=top-center
width=500
MKSTOCK
        # The probe greps for the `--progress` case label rather than testing
        # for the file, because a rig carrying a sender that PREDATES the
        # progress form is the same problem as a rig carrying none: the flag
        # would fall through to the plain-toast path and post a card summarised
        # "--progress". Pinned by tools/test_notify.py.
        if ssh $RIG_SSH "grep -q '^--progress)' $ETK_ROOT/bin/etk_notify.sh" >/dev/null 2>&1; then
            ETK_TOAST_SH="$ETK_ROOT/bin/etk_notify.sh"
        elif scp -q ./bin/etk_notify.sh "$RIG_SSH:/tmp/etk_notify.sh" >/dev/null 2>&1; then
            ETK_TOAST_SH="/tmp/etk_notify.sh"
        else
            ETK_TOAST_SH="-"
        fi
    fi
    [ "$ETK_TOAST_SH" = "-" ] && return 0
    # The timeout is a BACKSTOP so an abandoned card self-dismisses — it is NOT
    # the card's lifetime. mako honours expire_timeout (the "ETK Progress"
    # criteria sets no ignore-timeout), so the card survives only as long as the
    # NEXT beacon lands inside this window. That is why the fat stages below are
    # subdivided down to their seams and why a seamless bulk transfer arms
    # $ETK_TOAST_BULK_MS instead. A stage that outruns its window blanks the
    # handheld, which is the bug this surface exists to prevent.
    local id
    id=$(ssh $RIG_SSH "ETK_NOTIFY_ID=${ETK_TOAST_ID:-0} sh $ETK_TOAST_SH --progress 'ETK INSTALL' '$stage' $pct $ttl" 2>/dev/null)
    if [ $? -eq 255 ]; then
        # 255 is ssh's own "could not reach the host" — not the sender's status.
        # A rig that fell off USB-net mid-install is the likeliest install
        # failure there is, and every later beacon AND the exit verdict would
        # each pay a full TCP connect timeout (~75 s on macOS): minutes of dead
        # terminal where `exit 1` used to return instantly. Latch the gave-up
        # sentinel so the whole run stops trying after the first hang.
        #
        # Deliberately NOT latched on a nonzero from the sender itself (a bus or
        # mako hiccup): that costs one fast local round trip, and killing the
        # card for the rest of the install would trade a UX cost for exactly the
        # security property this surface is here to hold.
        ETK_TOAST_SH="-"
        return 0
    fi
    case "$id" in
        # An unusable reply leaves the previous id in place. If one was never
        # latched at all, ${ETK_TOAST_ID:-0} stays 0, which Notify reads as
        # CREATE NEW — so those cards STACK rather than replace. Acceptable (a
        # visible pile beats a missing card), but it is exactly what an ssh
        # motd/banner polluting stdout would look like on the handheld.
        ''|*[!0-9]*) ;;
        *) ETK_TOAST_ID="$id" ;;
    esac
    return 0
}

# The beacon's other half: a card left behind by an install that died mid-flight
# would go on reporting work that is already over. Close it and say so. Split in
# two because the verdict has to be reachable from paths that never reach the
# EXIT trap (see etk_toast_stopped).
etk_toast_verdict_stopped() {
    [ "$ETK_TOAST_FIRED" = "1" ] && return 0
    ETK_TOAST_FIRED=1
    # Empty  = no beacon ever ran, so there is no card to close.
    # "-"    = no sender, or the rig stopped answering. Either way an ssh here
    #          buys nothing and costs a full connect timeout on the way out.
    case "$ETK_TOAST_SH" in ''|'-') return 0 ;; esac
    # ONE ssh, not two: on a rig that went away this is the difference between
    # ~75 s and ~150 s of dead terminal. `--close 0` is a documented no-op in
    # the sender, so an id that never latched needs no branch here — the verdict
    # still goes out, which is the point (an operator with no end-state toast
    # cannot tell a finished install from an abandoned one).
    ssh $RIG_SSH "sh $ETK_TOAST_SH --close ${ETK_TOAST_ID:-0}; sh $ETK_TOAST_SH 'ETK INSTALL STOPPED' '$ETK_TOAST_STAGE'" >/dev/null 2>&1 || true
    return 0
}

# install.sh carries no host-side `set -e` and no EXIT trap of its own —
# tools/tui.sh owns `trap tui_cleanup INT TERM EXIT` purely to restore the
# terminal. So take over EXIT ONLY and do that cleanup here; INT and TERM keep
# pointing at tui_cleanup, leaving the interrupt path exactly as it was.
# KNOWN, pre-existing: in TUI mode a Ctrl-C runs tui_cleanup, whose
# `trap - INT TERM EXIT` disarms this handler, so that one path ends with no
# verdict and the card clears on its backstop instead. Fixing it means changing
# tui.sh's cleanup contract, which is out of scope here.
# NEVER masks the original exit code.
etk_toast_stopped() {
    local rc=$?
    tui_cleanup 2>/dev/null || true
    # rc==0 with no COMPLETE verdict behind it is an ANOMALOUS exit, not a
    # success: in verbose mode nothing traps SIGINT, so a Ctrl-C runs this
    # handler with $?=0 and the process then exits 130 — the install stops, and
    # without this the handheld would be told nothing at all. Verified there is
    # no legitimate exit-0 path between the trap arm and the COMPLETE block:
    # install.sh's only host-level exits after the arm are two `exit 1`.
    if [ "$rc" != "0" ] || [ "$ETK_TOAST_FIRED" = "0" ]; then
        etk_toast_verdict_stopped
    fi
    ETK_TOAST_FIRED=1
    exit $rc
}
trap etk_toast_stopped EXIT

# THE SECURITY MOMENT: the rig SSH probe above has answered, nothing has been
# mutated yet, and the handheld says so before the first pkill.
rig_toast 2 "ETK install starting" || true

# Tier-B host snapshot tree (local to install.sh, mirroring how ./vault
# is already a literal here). Never auto-deleted (cf. ./vault philosophy).
HOST_STATE_DIR="./state"

# --- PIPELINE CONTROLS ---
# RSYNC_CMD is the verbose-mode rsync invocation. In TUI mode, tui_rsync
# wraps rsync directly with --info=progress2 and bypasses RSYNC_CMD.
if [ "$ETK_VERBOSE" = "1" ]; then
    RSYNC_CMD="rsync -avzI --progress"
else
    # FIX: Added --modify-window=2 to account for exFAT/FAT32 2-second timestamp drift
    RSYNC_CMD="rsync -az --modify-window=2 --progress"
fi

# tui.sh defaults TUI_TOTAL_STEPS to 6 at source time; override before
# tui_init (which sizes the per-step state arrays) for steps 7 (STAGE3)
# and 8 (PADDOCK LINK).
TUI_TOTAL_STEPS=8
TOTAL_STEPS=8

# --- TUI ACTIVATION ---
# Console mode (Pit Wall TUI) is the default for terminal installs.
# Verbose flag, non-tty stdout, or terminal narrower than 76 cols all
# fall through to the historical raw output path.
if tui_should_activate; then
    tui_init
fi
# tui_init arms `trap tui_cleanup INT TERM EXIT`, which CLOBBERS the EXIT trap
# armed above. Re-point EXIT at the beacon's verdict handler (which calls
# tui_cleanup itself, so the terminal is still restored); INT/TERM are left on
# tui.sh's handler so the interrupt path is unchanged.
trap etk_toast_stopped EXIT

if [ "$RESTORE_STATE" = "1" ]; then
    if [ "$TUI_ACTIVE" = "1" ]; then
        tui_log "[--restore-state] will OVERWRITE rig Tier-B state on this run"
    else
        echo -e "${R}>>> WARNING: --restore-state passed.${N}"
        echo -e "${R}    Host-side Tier-B state ($HOST_STATE_DIR) will OVERWRITE rig"
        echo -e "    telemetry ledgers, tuned RPCS3 configs, and the RPCS3 user-profile"
        echo -e "    tree (saves, trophies, .rap licenses). Intended ONLY for a"
        echo -e "    fresh/reflashed rig. NEVER run this as part of a routine update.${N}"
        echo ""
    fi
fi

# ==========================================================
# SD REBIND PREFLIGHT (2026-10-09) — bind the game tree BEFORE the first push.
# On a crash-card rig ETK_ROOT lives on the SDGAMES card: STEP 6.85's rebind
# stacks the card's games-internal/ over /storage/games-internal at boot. When
# that bind is NOT up now (uninstall.sh removed the unit; an OS update's boots
# ran without it), every push below lands on the INTERNAL directory, and the
# next cold boot hides it under the card's copy: no env.sh -> no Sentry, no
# SHM, no HUD, no input_d (L1+R3 dead), no ledger. Paid for on car8 right
# after its 20261001 migration. No game holds these paths (the live-session
# guard), and the beacon has already announced the install on the handheld, so
# this reaches the boot-time state early -- the first rig mutation of the run. It runs STEP 6.85's own script,
# extracted from this file (one source), which is idempotent by device:inode —
# then the REBINDPRE body judges the result (the PowerShell port runs the same
# two bodies by marker) —
# on a rig already bound, or with no SDGAMES card, it changes nothing.
# A card that is present but cannot be bound REFUSES the install.
# Harness: tools/test_sd_rebind.sh.
# ==========================================================
# >>> SD REBIND PREFLIGHT
REBIND_BODY=$(awk '/^cat << .RBND. > \/storage\/\.config\/custom_scripts\/etk-sd-rebind\.sh$/ {inb=1; next} inb && /^RBND$/ {exit} inb {print}' "${BASH_SOURCE[0]}")
[ -n "$REBIND_BODY" ] || { echo -e "${R}>>> Install refused: the SD rebind script could not be read out of install.sh (incomplete checkout?).${N}"; exit 1; }
printf '%s\n' "$REBIND_BODY" | ssh $RIG_SSH 'cat > /tmp/etk-sd-rebind.preflight.sh' 2>/dev/null
REBIND_PRE=$(ssh $RIG_SSH "sh -s" 2>&1 << 'REBINDPRE'
same() { [ "$(stat -L -c %d:%i "$1" 2>/dev/null)" = "$(stat -L -c %d:%i "$2" 2>/dev/null)" ]; }
T=/tmp/etk-sd-rebind.preflight.sh
[ -s "$T" ] || { echo "REBIND_PRE FAIL script-not-delivered"; exit 0; }
B0=n; same /storage/sdgames/games-internal /storage/games-internal && B0=y
bash "$T"; R=$?; rm -f "$T"
if [ ! -e /dev/disk/by-label/SDGAMES ]; then echo "REBIND_PRE none"
elif [ ! -d /storage/sdgames/games-internal ]; then echo "REBIND_PRE nocardtree"
elif same /storage/sdgames/games-internal /storage/games-internal && same /storage/sdgames/games-internal/roms /storage/roms; then echo "REBIND_PRE bound was=$B0"
else echo "REBIND_PRE FAIL rc=$R"; fi
REBINDPRE
)
case "$REBIND_PRE" in
    *"REBIND_PRE none"*|*"REBIND_PRE nocardtree"*) ;;   # no crash-card model on this rig: nothing to bind
    *"REBIND_PRE bound was=y"*) say "${C}[ETK] SD game tree: SDGAMES card bound — ETK_ROOT is on the card.${N}" ;;
    *"REBIND_PRE bound was=n"*) say "${G}[ETK] SD game tree was NOT bound — bound it BEFORE the push (ETK_ROOT on the card).${N}" ;;
    *)  REBIND_WHY="SDGAMES card present but its game tree is not bound over /storage/games-internal ($(printf '%s' "$REBIND_PRE" | tail -n1)) — pushing now would put the kit UNDER the card's copy at the next boot. Cold-boot the rig, then re-run."
        if [ "$TUI_ACTIVE" = "1" ]; then
            etk_toast_verdict_stopped || true   # tui_fail disarms the EXIT trap (see the launcher check)
            tui_fail "Install refused: $REBIND_WHY"
        else
            echo -e "    ${R}[FAIL] Install refused: $REBIND_WHY${N}"
            exit 1
        fi ;;
esac
# <<< SD REBIND PREFLIGHT

# ==========================================================
# STEP 0: PROBE & QUIESCE
# Kill all ETK worker processes on the rig before any file
# operations to prevent partial-write races during repair/update.
# input_d.py is included because it holds the evdev fd open.
# mango_bridge.sh is included because it writes to SHM continuously.
# The Sentry service itself is left running — it will respawn cleanly.
# ==========================================================
rig_toast 4 "Quiescing daemons" || true
tui_step_start 0
tui_log "Probing rig SSH and quiescing daemons"
ssh $RIG_SSH "pkill -f vault_d.sh; pkill -f thermal_d.sh; pkill -f mango_bridge.sh; pkill -f input_d.py" 2>/dev/null
sleep 1
tui_step_progress 0 15

# --- MESA REBUILD FINGERPRINT (addendum §G.5) ---
# Shader-sweep boundary = the Mesa VERSION the driver reports (e.g. "26.1.3"),
# NOT a byte-fingerprint of the .so. RATIONALE (2026-06-24, evidence-backed):
# Mesa keys its shader disk cache on the per-build GNU build-id, so every
# DRIVER-tab build swap changes the .so bytes yet its cache COEXISTS with the
# other builds' (Mesa reads only its own build-id's entries and ignores the
# rest — dead weight on disk, never a re-compile storm). The old first-64KB
# sha256 bumped the boundary on EVERY swap, falsely staling the very cache you
# swap BACK to (operator confirmed the "stale" shaders were live — no track
# storm). Keying on the Mesa version moves the boundary ONLY on a genuine
# version change (the nightly that bumps 26.1.x -> 26.2.x) — the one event that
# truly invalidates the whole vault. Within a version, swapping builds keeps the
# vault fresh; same-version dead weight is left to Delete Vault, by design. The
# hash file's OWN mtime is the sweep cutoff that tools/vault_sweep.sh reads.
MESA_VER_NEW=$(ssh $RIG_SSH "strings /usr/lib/libvulkan_freedreno.so 2>/dev/null | grep -oE 'Mesa [0-9]+\.[0-9]+\.[0-9]+' | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+'")
if [ -n "$MESA_VER_NEW" ]; then
    MESA_HASH_FILE="$ETK_ROOT/vault/.last_mesa.hash"
    MESA_VER_OLD=$(ssh $RIG_SSH "cat $MESA_HASH_FILE 2>/dev/null")
    case "$MESA_VER_OLD" in
        "")
            # First run: seed the version silently. Nothing prior to compare.
            ssh $RIG_SSH "mkdir -p $ETK_ROOT/vault && printf '%s\n' '$MESA_VER_NEW' > $MESA_HASH_FILE"
            ;;
        *.*)
            # Already version-keyed (steady state). Bump ONLY on a real version
            # change — that genuinely orphans the prior-version cache.
            if [ "$MESA_VER_OLD" != "$MESA_VER_NEW" ]; then
                say "${Y}[INFO] MESA $MESA_VER_OLD -> $MESA_VER_NEW — run tools/vault_sweep.sh to prune the prior-version cache${N}"
                ssh $RIG_SSH "echo \"[\$(date '+%H:%M:%S.%N')] MESA VERSION CHANGE (was $MESA_VER_OLD, now $MESA_VER_NEW)\" >> $TRIPWIRE_LOG && printf '%s\n' '$MESA_VER_NEW' > $MESA_HASH_FILE"
            fi
            ;;
        *)
            # Legacy byte-hash boundary (no dot) -> migrate to version-keyed. The
            # whole current vault is the SAME Mesa version and therefore valid, so
            # BACKDATE the boundary mtime so it is retained as fresh, not falsely
            # swept. (touch -t verified on the rig's BusyBox.)
            ssh $RIG_SSH "printf '%s\n' '$MESA_VER_NEW' > $MESA_HASH_FILE && touch -t 200001010000 $MESA_HASH_FILE && echo \"[\$(date '+%H:%M:%S.%N')] BOUNDARY MIGRATED to version-keyed ($MESA_VER_NEW); vault retained as fresh\" >> $TRIPWIRE_LOG"
            say "${Y}[INFO] Shader sweep boundary upgraded to version-keyed ($MESA_VER_NEW) — DRIVER build swaps no longer stale the vault${N}"
            ;;
    esac
fi
tui_step_progress 0 30

# --- SCREENSHOT FEATURE DEPENDENCY CHECK ---
# `grim` is the Wayland screenshot tool that bin/screenshot.sh shells out
# to. It ships with Rocknix today, but a future nightly could strip it
# and the L1 chord would then silently produce zero output. Probe at
# install time so any breakage surfaces here, not at first L1 press.
if ! ssh $RIG_SSH "command -v grim >/dev/null 2>&1"; then
    say "${Y}[WARN] grim not available on rig — L1 screenshot disabled until reinstalled${N}"
fi
tui_step_progress 0 40

# Resolve current game ID from rig (for vault path construction)
RIG_ID=$(ssh $RIG_SSH "cat $ID_FILE 2>/dev/null || pgrep -f rpcs3 | xargs -I{} cat /proc/{}/cmdline /proc/{}/environ 2>/dev/null | tr '\0' '\n' | grep -oE '[A-Z]{4}[0-9]{5}' | head -n 1")
# Reject the IDLE/UNKNOWN_ID sentinels: env.sh writes "IDLE" to $ID_FILE
# whenever no game is running, and `${RIG_ID:-...}` only catches empty.
# Without this guard, an install while the rig is idle (the normal case)
# resolves VAULT_DIR to vault/$CHIPSET/IDLE/shaders and `mkdir -p` below
# creates an empty IDLE/shaders dir on the rig (then mirrored to host).
case "$RIG_ID" in
    ""|IDLE|UNKNOWN_ID) TARGET_ID="NPUA80075" ;;
    *) TARGET_ID="$RIG_ID" ;;
esac
export TARGET_ID
export VAULT_DIR="$ETK_ROOT/vault/$CHIPSET/$TARGET_ID/shaders"
if [ "$TUI_ACTIVE" = "1" ]; then
    tui_log "Rig ID: ${TARGET_ID}  •  Vault: $VAULT_DIR"
else
    echo -e "    RIG ID   : ${Y}${TARGET_ID}${N}"
    echo -e "    VAULT DIR: ${Y}${VAULT_DIR}${N}"
fi
tui_step_progress 0 55

# ==========================================================
# STEP 1: PROVISION RIG DIRECTORIES
# Idempotent mkdir -p — safe to run on repair/update.
# Provisions the correct RPCS3 custom config path (bios tree),
# not the legacy /storage/.config/rpcs3 path.
# ==========================================================
tui_log "Provisioning rig directories ($ETK_ROOT, modules, RPCS3 dirs)"
ssh $RIG_SSH "mkdir -p \
    $VAULT_DIR \
    $ETK_ROOT/bin \
    $ETK_ROOT/scripts \
    $ETK_ROOT/tools \
    $ETK_ROOT/vault \
    $ETK_ROOT/logs \
    $ETK_ROOT/config \
    $ETK_ROOT/screenshots \
    $ETK_ROOT/pro-tuning \
    $PKG_STAGING_DIR \
    $FIRMWARE_DROP_DIR \
    /storage/.config/custom_scripts \
    /storage/.config/system.d \
    /storage/.config/modules \
    /storage/.config/MangoHud \
    $RPCS3_CUSTOM_CONFIGS \
    $RPCS3_GAME_DIR \
    $RPCS3_EXDATA_DIR \
    $RPCS3_HOME_DIR \
    $PS3_LAUNCHER_DIR \
    $TELEMETRY_DIR"
tui_step_progress 0 70

# --- STEP 1b: RPCS3 config-dir links (fresh-rig data-loss guard) ---
# ROCKNIX's start_rpcs3.sh points RPCS3's config dir at the games tree:
#   rm -rf /storage/.config/rpcs3/$F ; ln -sf /storage/roms/bios/rpcs3/$F ...
# for dev_flash/dev_hdd0/dev_hdd1/custom_configs — but it ONLY runs at GAME
# LAUNCH. Pitstop's firmware + PKG installers invoke RPCS3 directly, so on a
# rig that has never launched a game the links don't exist yet: RPCS3 creates
# its VFS tree as REAL directories under /storage/.config/rpcs3/ and installs
# there, and the first game launch rm -rf's the lot. Observed live 2026-07-24
# on a fresh rig (firmware 4.93 + a 706 MB game, both one launch from deletion).
# Making the links here means a fresh rig is correct before Pitstop is ever
# opened. Conservative by design: we never move or delete user data — a
# non-empty real directory is reported and left for Pitstop's installer
# pre-flight (_ensure_rpcs3_storage_links), which migrates it safely.
tui_log "Linking RPCS3 config dirs to the games tree"
RPCS3_LINK_REPORT=$(ssh $RIG_SSH "sh -s" <<'RPCS3LINKS'
CFG=/storage/.config/rpcs3
BIOS=/storage/roms/bios/rpcs3
# Absent config dir = ROCKNIX has not seeded it. Creating it here would make
# start_rpcs3.sh's `if [ ! -d "$CFG" ]` skip its cp of the stock config.yml.
[ -d "$CFG" ] || { echo "SKIP no rpcs3 config dir yet"; exit 0; }
for F in dev_flash dev_hdd0 dev_hdd1 custom_configs; do
    S="$CFG/$F"; T="$BIOS/$F"
    mkdir -p "$T"
    if [ -L "$S" ]; then continue; fi
    if [ ! -e "$S" ]; then ln -sf "$T" "$S"; echo "LINKED $F"; continue; fi
    if [ ! -d "$S" ]; then echo "WARN $F is a file, not a folder"; continue; fi
    # Real directory: safe to replace only when it holds nothing.
    if rmdir "$S" 2>/dev/null; then ln -sf "$T" "$S"; echo "LINKED $F"
    else echo "HOLD $F has data in $S"; fi
done
RPCS3LINKS
)
for LINE in $(echo "$RPCS3_LINK_REPORT" | grep '^HOLD' | awk '{print $2}'); do
    tui_log "  NOTE: /storage/.config/rpcs3/$LINE holds data - Pitstop's"
    tui_log "        installer will migrate it into the games tree on next use"
done
tui_step_progress 0 80

# Document the PKG install drop folder so a user browsing the SD card
# understands what it is and that staged files are consumed on success.
ssh $RIG_SSH "cat > '$PKG_STAGING_DIR/README.txt'" <<'PKGREADME'
ETK PITSTOP - PS3 PACKAGE INSTALL DROP FOLDER
=============================================

Drop ONE .pkg file here (plus its .rap licence file, if the
game needs one) to install a PS3 game.

Then on the handheld:
  Tools > ETK Pitstop > TOOLS tab > Install a staged PS3 Package

On a SUCCESSFUL install the .pkg and .rap are deleted from this
folder automatically. A failed install leaves them here so you
can retry. One game at a time.
PKGREADME

# Document the PS3 firmware drop folder. Firmware is a one-time, system-wide
# prerequisite (commercial PS3 games refuse to boot without it). Unlike the
# .pkg staging folder, the .pup is KEPT after install so it can be reused.
ssh $RIG_SSH "cat > '$FIRMWARE_DROP_DIR/README.txt'" <<'FWREADME'
ETK PITSTOP - PS3 FIRMWARE INSTALL DROP FOLDER
==============================================

Commercial PS3 games need Sony's PS3 firmware installed once before
they will boot. This is a legal, free download from Sony.

1. On any computer, download the PS3 system-software update file
   (it is named  PS3UPDAT.PUP ) from Sony's official page:
     https://www.playstation.com/en-us/support/hardware/ps3/system-software/

2. Copy that PS3UPDAT.PUP into THIS folder (over the SMB share, or
   straight onto the SD card).

3. On the handheld:
     Tools > ETK Pitstop > TOOLS tab > Install PS3 Firmware

RPCS3 installs the firmware headless, in the background (about a
minute) - no on-screen dialog to confirm. You only do this once;
the firmware is shared by every PS3 game.

The PS3UPDAT.PUP file is KEPT here after installing (it is reusable
and survives an ETK reinstall). You can delete it yourself once the
firmware is in, if you want the space back.
FWREADME

# Document the ETK screenshots folder so a user browsing the SD card
# (or the mapped \\<rig-ip>\games-internal SMB share) understands what
# it is, how to trigger captures, and the per-game L1 onboarding step.
ssh $RIG_SSH "cat > '$ETK_ROOT/screenshots/README.txt'" <<'SHOTREADME'
ETK SCREENSHOTS - DRIVER DATA UNIT CAPTURES
===========================================

Silent `grim` captures of the full Wayland surface, MangoHUD overlay
included. RPCS3's own Save Screenshot strips the HUD; this folder is
how you get the ETK DDU into the camera shot.

Triggers (handheld):
  L1                  = recommended in-race screenshot (single button)
  SELECT + D-pad Up   = UI / menu / Pitstop / pause-menu fallback

Per-game onboarding (one time, before in-race L1 works):
  Open each PS3 game's controller settings and UNBIND L1. In GT5P/GT6
  L1 defaults to Rear View camera toggle, which doesn't render on
  Turnip anyway — a free trade. Without this step, L1 in-race fires
  BOTH the screenshot and the game's default L1 action.

Filename: etk_<gameID>_<YYYYMMDD>_<HHMMSS>.png
  gameID = ROCKNIX when captured outside a game session.

Host access via SMB:
  Windows:  \\<rig-ip>\games-internal\roms\etk\screenshots\
  macOS:    smb://<rig-ip>/games-internal/roms/etk/screenshots/

Backup: every `./install.sh` Tier-B mirror copies this folder to the
host at ./state/screenshots/. To restore on a fresh/reflashed rig run
`./install.sh --restore-state`.

Diagnostics: if a press produces no file, check `.last_error` in this
folder — `bin/screenshot.sh` writes grim's stderr there on failure.
SHOTREADME

# ETK mako notification style — ALIGNED TO EMULATIONSTATION (0.8.4).
#
# EmulationStation has exactly two notification surfaces, and the kit now
# mirrors them one-for-one instead of inventing a third look of its own:
#
#   [app-name="ETK"]           ES's GuiInfoPopup — top-center, ~10s, centered.
#                              VERDICTS ("INSTALL COMPLETE"). Deliberately the
#                              same anchor, and near enough the same black pill,
#                              as ROCKNIX's own volume/brightness toasts: same
#                              place, same manners.
#   [app-name="ETK Progress"]  ES's scraper card (AsyncNotificationComponent) —
#                              upper-right, left-aligned title + name, a real
#                              progress bar, alive for exactly as long as the
#                              job and dismissed at the end.
#
# Two anchors genuinely work: mako 1.10.0 keys its layer-surfaces on the
# (output, layer, anchor) triple and creates one surface per distinct triple
# (criteria.c:440-453), so the two blocks render simultaneously at different
# corners. Older mako had a single global anchor — do not backport this.
#
# The progress bar is mako's native `value` hint, NOT an ASCII bar: it paints
# a full-body fill clipped to the notification, so `over` with a translucent
# accent reads as a meter while leaving the text legible — a `source` fill at
# full alpha would white out the words on top of it.
#
# `height` IS NOT OPTIONAL. mako's default format is "<b>%s</b>\n%b" — summary
# and body are two pango PARAGRAPHS — and mako feeds
# (height - border - padding) to pango_layout_set_height(). A positive cap
# there defeats pango's usual "at least one line per paragraph" behaviour, so
# a box too short for two lines silently renders the summary ALONE. mako's
# built-in default is height=100, which at monospace 26 (40px lines, 36px
# padding) leaves 64px where two lines need 80: every BODY would vanish, and
# the body is the payload at nearly every call site (worst case osguard, whose
# summary is the constant "ETK OS GUARD" and whose body is the entire recovery
# instruction). These are MAXIMA — mako shrinks the surface to its content —
# so they are set generously enough to wrap a long osguard sentence.
# Regression guard: tools/test_notify.py asserts room for >= 3 lines.
#
# The WIDTHS are on-rig measurements, not guesses (validated 2026-08-06 on the
# 1920x1080 panel). The two surfaces are separate layer-surfaces at different
# anchors, so sway composites them independently and nothing stops them
# colliding: at 900/620 the centred toast ran under the top-right card and
# muddied its text. 720 + 560 leaves a clean gap at both surfaces' MAXIMUM
# width, and 720 lands the toast at ~32 characters a line — ES's own card
# budget. tools/test_notify.py now fails if the two can overlap.
#
# DO NOT ADD `max-visible` HERE. It is rejected inside an app-name criteria
# (mako criteria.c:522-533, "allowed only for output and/or anchor"), and a
# single bad option makes mako reject the WHOLE config: `makoctl reload`
# keeps the old one, but the NEXT BOOT mako exits EXIT_FAILURE and the rig
# loses every notification, ROCKNIX's included. That is why the write below
# backs up, reloads, and rolls back on failure. ROCKNIX's global
# `max-visible=1` already gives each surface its own single slot, which is
# the behaviour we want anyway.
#
# REWRITTEN IN PLACE on every install so a restyle reaches installed rigs;
# strips the legacy 0.8.3 "ETK Pitstop" block as well as its own two.
# Output captured + summarized so the echo doesn't break the TUI.
tui_log "Installing ETK mako notification style"
MAKO_OUT=$(ssh $RIG_SSH 'bash -s' 2>&1 <<'ETKMAKO'
MCFG=/storage/.config/mako/config
# A VIRGIN RIG HAS NO CONFIG — and no config means mako's default layer, which
# is under fullscreen ES: invisible toasts (0.9.0 card walk, 2026-09-03). Seed
# mako-notify's own template (byte-identical to what ROCKNIX writes on first
# use) so the ETK blocks below have a stock style to sit on. Existing configs
# are never touched by this branch.
if [ ! -f "$MCFG" ]; then
mkdir -p "$(dirname "$MCFG")"
cat > "$MCFG" <<'MKSTOCK'
max-visible=1
layer=overlay
font=monospace 30
text-color=#ffffff
text-alignment=center
background-color=#000000
border-size=0
border-radius=10
default-timeout=1500
anchor=top-center
width=500
MKSTOCK
echo "    [SEED] stock mako style seeded (virgin rig: mako-notify had never run)."
fi
if [ -f "$MCFG" ]; then
cp -f "$MCFG" "$MCFG.etk.bak"
# Second stage trims trailing blank lines (same idiom as the grub strip at
# STEP 6.4). Without it every re-install leaves the previous block's leading
# blank line behind and the operator's config grows a blank line per install
# forever - a real defect in the 0.8.3 version of this step.
awk '
  /^\[app-name="ETK Pitstop"\]/  { skip=1; next }
  /^\[app-name="ETK"\]/          { skip=1; next }
  /^\[app-name="ETK Progress"\]/ { skip=1; next }
  skip && /^\[/ { skip=0 }
  !skip { print }
' "$MCFG" | awk 'NF{last=NR} {ln[NR]=$0} END{for(i=1;i<=last;i++)print ln[i]}' \
  > "$MCFG.etk.tmp"
cat >> "$MCFG.etk.tmp" <<'MK'

[app-name="ETK"]
anchor=top-center
width=720
height=260
font=monospace 26
text-alignment=center
text-color=#ffffff
background-color=#000000e6
border-size=0
border-radius=10
padding=18
margin=22,24,24,24
default-timeout=10000

[app-name="ETK Progress"]
anchor=top-right
width=560
height=220
font=monospace 22
text-alignment=left
text-color=#ffffff
background-color=#1c1c1cdc
progress-color=over #00b4d866
border-size=0
border-radius=10
padding=16
margin=22,20,0,0
default-timeout=20000
MK
mv "$MCFG.etk.tmp" "$MCFG"
if ! pgrep -x mako >/dev/null 2>&1; then
    rm -f "$MCFG.etk.bak"
    echo "    [OK] ETK mako style written (mako not running - unvalidated)."
elif XDG_RUNTIME_DIR=/var/run/0-runtime-dir makoctl reload 2>/dev/null; then
    rm -f "$MCFG.etk.bak"
    echo "    [OK] ETK mako notification style installed/updated."
else
    # mako refused the config. It is still running on the OLD one, but a
    # reboot would leave it dead and the rig silent - put the file back.
    mv -f "$MCFG.etk.bak" "$MCFG"
    XDG_RUNTIME_DIR=/var/run/0-runtime-dir makoctl reload 2>/dev/null
    echo "    [FAIL] mako rejected the ETK style - rolled back, notifications unchanged."
fi
else
echo "    [SKIP] mako config absent."
fi
ETKMAKO
)
if [ "$TUI_ACTIVE" = "1" ]; then
    if echo "$MAKO_OUT" | grep -q '\[FAIL\]'; then
        tui_log "ETK mako style REJECTED by mako - rolled back"
    elif echo "$MAKO_OUT" | grep -q '\[SEED\]'; then
        tui_log "ETK mako notification style installed (stock style seeded: virgin rig)"
    elif echo "$MAKO_OUT" | grep -q '\[OK\]'; then
        tui_log "ETK mako notification style installed"
    else
        tui_log "mako config absent - style skipped"
    fi
else
    echo "$MAKO_OUT"
fi
tui_step_done 0

# ==========================================================
# STEP 2: VAULT PULL — RIG -> HOST PC (SAFEGUARD HARVEST)
# Always pull before pushing so no session's banked shaders
# are lost if the rig is about to be reflashed or repaired.
# --ignore-existing: shader files are content-fixed (cache key
# == filename), so a banked .bin is immutable; never overwrite a
# host copy with a rig copy of the same name.
# ==========================================================
rig_toast 8 "Pulling shader vault" || true
tui_step_start 1
say "${C}[INFO] Shader sync mode: ${VAULT_SYNC} (full=pull+push, backup=pull-only, off=none)${N}"
# --- INTERNAL-STORAGE DETECTION (Tier A/B) ---
# On an internal-boot rig, per-game vault dirs (Tier A) are symlinks into
# /storage/etk-internal. The vault rsyncs below use --copy-links on PULL and
# --keep-dirlinks on PUSH so the sync is symlink-safe; both are no-ops on an
# SD-only rig and so are applied unconditionally. This probe is informational.
ETK_INTERNAL_VAULT=$(ssh $RIG_SSH "find $ETK_ROOT/vault/$CHIPSET -maxdepth 1 -type l 2>/dev/null | head -1")
if [ -n "$ETK_INTERNAL_VAULT" ]; then
    say "${C}[INFO] Internal-storage vault detected — symlink-safe sync engaged${N}"
fi
# Scoped to $CHIPSET/ so anything outside the structured
# vault/$CHIPSET/<gameID>/shaders/ tree (e.g. RPCS3 ppu-* per-binary
# caches that landed at vault root from a legacy tool or a manual op)
# cannot propagate between rig and host on subsequent installs.
# --copy-links: if a per-game vault dir is a Tier A symlink into internal UFS,
# dereference it so the HOST archives the REAL shaders, not a dangling link
# pointing at a rig-only path. No-op when the dir is a plain dir (SD rig).
# --copy-links is also why a vault self-loop (<ID>/shaders/shaders -> itself,
# see the Sentry's etk_link_cache) came out on the host as a real tree nested
# 40 levels deep. Heal the loops on the rig FIRST and say so — this line is
# where the operator sees the class — and exclude the name on both syncs so a
# heal that misses can never nest again (a Mesa cache never has an entry
# called `shaders`; only a stray link does).
mkdir -p "./vault/$CHIPSET"
VAULT_LOOPS=$(ssh $RIG_SSH "for L in $ETK_ROOT/vault/$CHIPSET/*/shaders/shaders; do [ -L \"\$L\" ] || continue; echo \"\$L -> \$(readlink \"\$L\")\"; rm -f \"\$L\"; done; echo VAULT_LOOPS_DONE" 2>/dev/null)
# No end marker = the probe never ran: say so, never a silent OK.
case "$VAULT_LOOPS" in
    *VAULT_LOOPS_DONE) VAULT_LOOPS="${VAULT_LOOPS%VAULT_LOOPS_DONE}"; VAULT_LOOPS="${VAULT_LOOPS%
}" ;;
    *) VAULT_LOOPS=""; say "${Y}[WARN] Shader vault self-loop check did not run (ssh) — the PULL's exclude still blocks nesting${N}"; VAULT_LOOPS_SKIP=1 ;;
esac
if [ "${VAULT_LOOPS_SKIP:-0}" = 1 ]; then
    :
elif [ -n "$VAULT_LOOPS" ]; then
    # Parent-shell loop, not a pipe: say() keeps TUI datalog state.
    _VL_IFS=$IFS; IFS='
'
    for VL in $VAULT_LOOPS; do
        say "${Y}[HEAL] Shader vault self-loop removed on the rig: ${VL#$ETK_ROOT/vault/$CHIPSET/}${N}"
    done
    IFS=$_VL_IFS
else
    say "${G}[OK] Shader vault: no self-loops (<ID>/shaders/shaders)${N}"
fi
# One rsync, no seam to subdivide — arm the bulk backstop, not another beacon.
rig_toast 9 "Pulling shader vault" $ETK_TOAST_BULK_MS || true
# Tier-A shader PULL (rig -> host harvest). Runs in full + backup modes; the
# only mode that skips it is 'off' (Private Paddock owns the shader archive).
if [ "$VAULT_SYNC" = "off" ]; then
    say "${Y}[SKIP] Tier-A shader pull — VAULT_SYNC=off (Paddock owns shader backup)${N}"
    tui_step_progress 1 70
else
    tui_rsync 1 0 70 "Pulling vault shaders (rig → host)" --copy-links --ignore-existing --exclude='.DS_Store' --exclude='/*/shaders/shaders' "$RIG_SSH:$ETK_ROOT/vault/$CHIPSET/" "./vault/$CHIPSET/"
fi

# --- TIER-B BACKUP: rig -> host (addendum §C) ---
# Mutable-precious state: telemetry ledgers, tuned RPCS3 configs, RPCS3
# user-profile tree (saves/trophies/.rap licenses). Plain mirror (no
# --ignore-existing — host must track edits; no --delete — host snapshot is
# an archive, never pruned). Read-only on the rig: zero SD writes. Skipped
# per-rule when the rig source is absent (fresh rig, first run).
rig_toast 10 "Pulling shader vault" || true
tui_log "Tier-B backup: telemetry, configs, RPCS3 home, screenshots (rig → host)"
mkdir -p "$HOST_STATE_DIR/etk_telemetry" "$HOST_STATE_DIR/custom_configs" "$HOST_STATE_DIR/rpcs3_home" "$HOST_STATE_DIR/screenshots"
TIER_B_IDX=0
for pair in \
    "$TELEMETRY_DIR|$HOST_STATE_DIR/etk_telemetry|telemetry" \
    "$RPCS3_CUSTOM_CONFIGS|$HOST_STATE_DIR/custom_configs|custom_configs" \
    "$RPCS3_HOME_DIR|$HOST_STATE_DIR/rpcs3_home|rpcs3_home" \
    "$ETK_ROOT/screenshots|$HOST_STATE_DIR/screenshots|screenshots"; do
    SRC="${pair%%|*}"
    REST="${pair#*|}"
    DST="${REST%%|*}"
    NAME="${REST##*|}"
    TIER_B_IDX=$((TIER_B_IDX + 1))
    # Per-source heartbeat. Four mirrors run here and rpcs3_home alone (saves,
    # trophies, .rap licenses) can outlast the default backstop on a first run.
    rig_toast 11 "Pulling shader vault" $ETK_TOAST_BULK_MS || true
    PCT_LO=$(( 70 + (TIER_B_IDX - 1) * 7 ))
    PCT_HI=$(( 70 + TIER_B_IDX * 7 ))
    if ssh $RIG_SSH "[ -d $SRC ]" 2>/dev/null; then
        # Exclude the big GPU-hang redumps (.rd, hundreds of MB each) + kernel
        # devcoredumps from the Tier-B mirror: they bloat every sync (re-pulling
        # ~900 MB redumps on each deploy) and are decoded in-container, not
        # re-read from the host backup. The tiny .faultinfo sidecars stay synced.
        tui_rsync 1 $PCT_LO $PCT_HI "Mirroring $NAME" --exclude='.DS_Store' --exclude='*.rd' --exclude='*.devcd' --exclude='crash_forensics' --exclude='forensics' "$RIG_SSH:$SRC/" "$DST/"
    else
        say "${Y}[SKIP] rig source absent: $SRC${N}"
        tui_step_progress 1 $PCT_HI
    fi
done
# RECENT_ID_FILE lives at vault root (outside the $CHIPSET/ scope Step 2
# pulls). Tiny, mutable, and folding it in saves one wrong-config flash on
# the first launch after --restore-state (seed_id falls back to NPUA80075
# otherwise — wrong game's HUD position, wrong cache pre-seed link).
if ssh $RIG_SSH "[ -f $RECENT_ID_FILE ]" 2>/dev/null; then
    tui_rsync 1 98 100 "Pulling last_played_id" --exclude='.DS_Store' "$RIG_SSH:$RECENT_ID_FILE" "./vault/last_played_id.txt"
fi

# --- FORENSICS OFFLOAD: rig -> host MOVE (operator-directed 2026-07-04) ---
# Heavy crash artifacts (hangrd redumps 600MB+, devcoredumps, teardown bts)
# have no reason to live on the rig: every deploy runs this installer, all
# analysis happens on the host, and rig storage must stay lean for card
# swaps. rsync --remove-source-files deletes ONLY files that transferred
# verified; the dirs stay (spotter/postmortem recreate content freely).
# First run moves the accumulated backlog (~13GB, one-time; subsequent runs
# are a trickle). Excluded from the Tier-B mirror above so nothing is
# double-archived. Cores are NOT archived (2-7GB each; superseded by the
# live-gdb doctrine) — pruned to newest 1 here, keep-2 per-crash in the
# postmortem, boot sweep in 02-etk-coredump.sh.
mkdir -p "$HOST_STATE_DIR/forensics/crash_forensics" "$HOST_STATE_DIR/forensics/forensics"
rig_toast 12 "Pulling shader vault" || true
for FDIR in "$TELEMETRY_DIR/crash_forensics" "$TELEMETRY_DIR/forensics"; do
    # Per-directory heartbeat: the first run of this offload moves the whole
    # accumulated backlog (~13 GB), far and away the longest single transfer in
    # the install. Even the bulk backstop can be outrun here on a slow link —
    # named in the validation plan rather than papered over with a bigger number.
    rig_toast 13 "Pulling shader vault" $ETK_TOAST_BULK_MS || true
    FBASE=$(basename "$FDIR")
    if ssh $RIG_SSH "[ -d $FDIR ] && ls $FDIR 2>/dev/null | grep -q ." 2>/dev/null; then
        FSIZE_KB=$(ssh $RIG_SSH "du -k $FDIR 2>/dev/null | tail -1 | awk '{print \$1}'")
        case "$FSIZE_KB" in ''|*[!0-9]*) FSIZE_KB=0 ;; esac
        tui_log "Offloading $FBASE (rig → host, $((FSIZE_KB / 1024))MB, move+prune)"
        if [ "$TUI_ACTIVE" = "1" ]; then
            rsync -az --remove-source-files --exclude='.DS_Store' "$RIG_SSH:$FDIR/" "$HOST_STATE_DIR/forensics/$FBASE/" >/dev/null 2>&1
        else
            $RSYNC_CMD --remove-source-files --exclude='.DS_Store' "$RIG_SSH:$FDIR/" "$HOST_STATE_DIR/forensics/$FBASE/"
        fi
    fi
done
ssh $RIG_SSH "ls -t $ETK_ROOT/cores/*.core 2>/dev/null | tail -n +2 | xargs -r rm -f; ls -t /storage/cores/*.core 2>/dev/null | tail -n +2 | xargs -r rm -f" 2>/dev/null

# --- NOTEBOOK REFRESH: Tier-B mirror -> repo config/ (0.8.5) ---
# The tuned configs just landed in state/custom_configs/, which is gitignored.
# config/config_<ID>.yml is the COMMITTED reference tune — the only copy a
# fresh clone or a Paddock subscriber can read — and it was drifting behind
# the rig by a whole release cycle (24 of 41 titles stale at the 0.8.5 cut,
# because the only writer of a tune is the operator in the TUNING tab and
# nothing ever carried the result the last directory home). A deploy is now
# also a notebook refresh. Host-side and read-only w.r.t. the rig; it stages
# files in the working tree, it never commits — that stays the operator's.
if [ -x "./tools/sync_game_configs.sh" ]; then
    tui_log "Refreshing repo game tunes from the rig mirror"
    ./tools/sync_game_configs.sh 2>&1 | while IFS= read -r _l; do tui_log "$_l"; done
fi
tui_step_done 1

# ==========================================================
# STEP 3: DEPLOY SCRIPTS, DAEMONS & OVERLAYS
# --delete removes stale files from previous versions so
# renamed/removed scripts don't linger and cause ghost invocations.
# ==========================================================
rig_toast 14 "Deploying daemons" || true
tui_step_start 2
tui_rsync 2 0 25 "Pushing /bin daemons" --delete --exclude='*.pyc' --exclude='__pycache__' --exclude='.DS_Store' ./bin/ $RIG_SSH:$ETK_ROOT/bin/
# 0.10.0: stamp the kit's own commit on the rig ($ETK_ROOT/.kit_commit). Until the
# 2026-10-22 RC audit the deployed kit could only be inferred by md5-matching bin/
# files against local history. "unknown" on a zip checkout; "-dirty" when the
# working tree carries uncommitted changes (a parked experiment on the rig is a fact
# worth reading back, not hiding).
KIT_COMMIT=$(git rev-parse --short HEAD 2>/dev/null || echo unknown)
[ "$KIT_COMMIT" != "unknown" ] && [ -n "$(git status --porcelain 2>/dev/null)" ] && KIT_COMMIT="${KIT_COMMIT}-dirty"
ssh $RIG_SSH "printf '%s\n' '$KIT_COMMIT' > '$ETK_ROOT/.kit_commit'" 2>/dev/null
tui_log "Kit commit stamped on the rig: $KIT_COMMIT"
tui_rsync 2 25 45 "Pushing /scripts (env, profiles, probes)" --delete --exclude='.DS_Store' ./scripts/ $RIG_SSH:$ETK_ROOT/scripts/
# Two tools/ entries run ON the rig, so they are explicit single-file pushes
# (the rest of tools/ is host-side — tui.sh is sourced by install.sh, the probes
# run from the host — so we do NOT push ./tools/ wholesale):
#   - etk_drift.py    : OS-drift detector (reads /sys, banks OS profiles under
#                       $ETK_ROOT/vault/os_profiles).
#   - vault_sweep.sh  : the Manage Shaders engine. etk_pitstop.py (on the rig)
#                       shells out to it for --porcelain (fresh/stale graph) and
#                       --apply (Sweep). MUST be deployed or the screen shows
#                       "no boundary" (exit 127 on a missing script). uninstall.sh
#                       does `rm -rf $ETK_ROOT/tools`, so a one-off scp does not
#                       survive a reinstall — it has to live here.
#   HOST-SIDE ONLY, deliberately NOT pushed (they ssh in from the Air, like abl_slot.sh):
#   - bls_prestage.sh : OpenABL pre-stage (ROCKNIX 20261101 prep) — writes /flash/loader/
#                       + KERNEL.gtk + dtbs/etk/ and nothing else; --plan/--remove.
#   - boot_slot.sh    : the OpenABL boot state (status/verify), read-only.
#   - bls_trial.sh    : OpenABL fallback trials; writes /flash, operator-run.
#   - abl_bank.sh     : read-only dd of abl_a/abl_b into state/abl/<car>/.
#                       Both must work on a rig the kit is NOT installed on (a pre-stage
#                       precedes the update, the bank precedes everything), so neither may
#                       depend on $ETK_ROOT/tools. Harness: tools/test_bls_prestage.sh.
tui_rsync 2 45 52 "Pushing tools/etk_drift.py (OS-drift detector)" --exclude='.DS_Store' ./tools/etk_drift.py $RIG_SSH:$ETK_ROOT/tools/etk_drift.py
tui_rsync 2 52 56 "Pushing tools/vault_sweep.sh (Manage Shaders engine)" --exclude='.DS_Store' ./tools/vault_sweep.sh $RIG_SSH:$ETK_ROOT/tools/vault_sweep.sh
# wl-mirror: aarch64/glibc screen-mirror binary used by bin/dpmirror_d.sh to
# duplicate the internal panel onto the external DisplayPort for capture/OBS.
# Same "tools/ is rm -rf'd on uninstall" reasoning as the two tools above —
# it must be pushed here, not one-off scp'd. Rebuild via tools/rocknix-bin/build_wl_mirror.sh.
tui_rsync 2 56 58 "Pushing tools/wl-mirror (DP capture-mirror binary)" --exclude='.DS_Store' ./tools/rocknix-bin/wl-mirror $RIG_SSH:$ETK_ROOT/tools/wl-mirror

# chiaki: aarch64/glibc PS4/PS5 Remote Play client (SDL2 frontend built from
# the ETK chiaki fork; rebuild via tools/rocknix-bin/build_chiaki.sh, which
# also verifies the NEEDED sonames against the rig). Same "tools/ is rm -rf'd
# on uninstall" push-list reasoning as wl-mirror. Gated on ETK_CHIAKI (etk.conf).
if [ "${ETK_CHIAKI:-1}" = "1" ]; then
    tui_rsync 2 58 59 "Pushing tools/chiaki (Remote Play client)" --exclude='.DS_Store' ./tools/rocknix-bin/chiaki $RIG_SSH:$ETK_ROOT/tools/chiaki
fi
tui_rsync 2 58 70 "Pushing MangoHud.conf" --exclude='.DS_Store' ./config/MangoHud.conf $RIG_SSH:/storage/.config/MangoHud/MangoHud.conf
# Operator config: the Sentry's env.sh source on the rig reads this file
# for ETK_BUILD_TYPE, DEFAULT_MODE, HUD_HEADER_HOLD_S. Without this push
# the rig would silently use the baked-in defaults regardless of operator
# edits on the host. --checksum forces content-based comparison because
# operator edits often swap byte-identical values (HUD_HEADER_HOLD_S=15
# vs =42 are the same size) and rsync's default mtime+size check would
# silently skip such "same-size" edits when mtimes happen to match.
tui_rsync_checksum 2 70 90 "Pushing etk.conf (operator config)" --exclude='.DS_Store' ./etk.conf $RIG_SSH:$ETK_ROOT/etk.conf
tui_log "chmod +x daemons and scripts"
ssh $RIG_SSH "chmod +x $ETK_ROOT/bin/* $ETK_ROOT/scripts/* $ETK_ROOT/tools/etk_drift.py $ETK_ROOT/tools/vault_sweep.sh $ETK_ROOT/tools/wl-mirror; [ -f $ETK_ROOT/tools/chiaki ] && chmod +x $ETK_ROOT/tools/chiaki || true"
tui_step_done 2

# ==========================================================
# STEP 4: VAULT PUSH — HOST PC -> RIG (RESTORE BANKED SHADERS)
# Pushes any shaders from the host vault that the rig doesn't
# have yet. This is the repair/post-flash recovery path that
# saves re-harvesting after an OS reflash or SD card swap.
# --ignore-existing: same reasoning as Step 2 — shader files are
# content-fixed; we only add what the rig is missing, never overwrite.
# Bidirectional --ignore-existing is the property that makes the
# Tier-A vault sync safe to run on every install (addendum §B).
# --keep-dirlinks: when a per-game vault dir on the rig is a Tier A symlink
# into internal UFS, treat it as the directory it points at and sync INTO the
# internal target — never replace the symlink with a real dir (which would
# de-internalize the vault). No-op when the dir is a plain dir (SD rig).
# ==========================================================
# Bulk backstop on the STAGE beacon: the push is a single whole-vault rsync
# that starts three lines below, with no seam to put another beacon in.
rig_toast 20 "Pushing shader vault" $ETK_TOAST_BULK_MS || true
tui_step_start 3
# Tier-A shader PUSH (host -> rig restore). ONLY in full mode. In backup/off the
# host never pushes shaders back, so a stale host vault can't re-seed the rig
# after a Mesa bump (the host-vault-staleness gap) — Private Paddock owns restore.
# Scoped to $CHIPSET/ — see step 2 rationale.
if [ "$VAULT_SYNC" != "full" ]; then
    say "${Y}[SKIP] Tier-A shader push (host → rig) — VAULT_SYNC=$VAULT_SYNC${N}"
    tui_step_progress 3 100
elif [ -d "./vault/$CHIPSET" ] && [ "$(ls -A "./vault/$CHIPSET" 2>/dev/null)" ]; then
    tui_rsync 3 0 100 "Pushing vault shaders (host → rig)" --keep-dirlinks --ignore-existing --exclude='.DS_Store' --exclude='/*/shaders/shaders' "./vault/$CHIPSET/" "$RIG_SSH:$ETK_ROOT/vault/$CHIPSET/"
else
    say "${Y}[SKIP] No local vault found — nothing to push${N}"
    tui_step_progress 3 100
fi
# Push done: re-arm the default backstop so the card is no longer covered by a
# ten-minute window it no longer needs.
rig_toast 26 "Pushing shader vault" || true

# --- TIER-B RESTORE: host -> rig (addendum §C, gated) ---
# OVERWRITE semantics — NOT --update. A just-reinstalled game drops a
# *template* config_<ID>.yml whose mtime is newer than the tuned backup, so
# --update would silently skip the restore and leave the game on template
# tuning (the spec's "newer-mtime trap"). Plain $RSYNC_CMD overwrites the
# template with the tuned backup, which is the entire point of --restore-state.
# No --delete: a fresh rig has nothing extra; --delete is pure downside.
# Inert on default runs (no flag = no host->rig state write).
rig_toast 28 "Pushing shader vault" || true
if [ "$RESTORE_STATE" = "1" ]; then
    tui_log "[Tier-B RESTORE] Overwriting rig state with host snapshot"
    for pair in \
        "$HOST_STATE_DIR/etk_telemetry|$TELEMETRY_DIR|telemetry" \
        "$HOST_STATE_DIR/custom_configs|$RPCS3_CUSTOM_CONFIGS|custom_configs" \
        "$HOST_STATE_DIR/rpcs3_home|$RPCS3_HOME_DIR|rpcs3_home" \
        "$HOST_STATE_DIR/screenshots|$ETK_ROOT/screenshots|screenshots"; do
        SRC="${pair%%|*}"
        REST="${pair#*|}"
        DST="${REST%%|*}"
        NAME="${REST##*|}"
        # Per-source heartbeat: --restore-state is the one path that pushes the
        # whole host snapshot back, four bulk rsyncs deep.
        rig_toast 30 "Pushing shader vault" $ETK_TOAST_BULK_MS || true
        if [ -d "$SRC" ] && [ "$(ls -A "$SRC" 2>/dev/null)" ]; then
            tui_log "Restoring $NAME (host → rig OVERWRITE)"
            if [ "$TUI_ACTIVE" = "1" ]; then
                rsync -az --info=progress2 --info=stats0 --exclude='.DS_Store' "$SRC/" "$RIG_SSH:$DST/" >/dev/null 2>&1
            else
                $RSYNC_CMD --exclude='.DS_Store' "$SRC/" "$RIG_SSH:$DST/"
            fi
        else
            say "${Y}[SKIP] host source empty: $SRC${N}"
        fi
    done
    if [ -f "./vault/last_played_id.txt" ]; then
        if [ "$TUI_ACTIVE" = "1" ]; then
            rsync -az --exclude='.DS_Store' "./vault/last_played_id.txt" "$RIG_SSH:$RECENT_ID_FILE" >/dev/null 2>&1
        else
            $RSYNC_CMD --exclude='.DS_Store' "./vault/last_played_id.txt" "$RIG_SSH:$RECENT_ID_FILE"
        fi
    fi
fi
tui_step_done 3

# ==========================================================
# STEP 5: DEPLOY ETK PITSTOP ROCKNIX INTERFACE
# Deploys the Tools-menu launcher, Python engine, and field schema.
#
# The launcher goes to /storage/.config/modules/ — outside ETK_ROOT.
# rsync and scp both have variable-expansion and path-handling edge
# cases when targeting this directory. Use cat-over-ssh instead:
# the file content is piped directly into a remote tee, with no
# intermediate path construction that can silently misfire.
# Verify immediately and abort loudly if the file didn't land.
# ==========================================================
rig_toast 34 "Pitstop interface" || true
tui_step_start 4

# Python engine and field schema
tui_rsync 4 0 12 "Deploying Pitstop engine (etk_pitstop.py)" --exclude='.DS_Store' ./bin/etk_pitstop.py            $RIG_SSH:$ETK_ROOT/bin/
tui_rsync 4 12 24 "Deploying field schema (pitstop_fields.json)" --exclude='.DS_Store' ./config/pitstop_fields.json    $RIG_SSH:$ETK_ROOT/config/
tui_rsync 4 24 30 "Deploying POWER schema (power_profiles.json)" --exclude='.DS_Store' ./config/power_profiles.json   $RIG_SSH:$ETK_ROOT/config/
tui_rsync 4 30 36 "Deploying crash signatures" --exclude='.DS_Store' ./config/crash_signatures.json  $RIG_SSH:$ETK_ROOT/config/
tui_rsync 4 36 37 "Deploying per-title patch files (config/patches)" --exclude='.DS_Store' ./config/patches/ $RIG_SSH:$ETK_ROOT/config/patches/
# Save-folder aliases (paddock_sync.sh). Never clobber the operator's edits —
# this file is theirs to extend when a game stores saves under a foreign name.
ssh $RIG_SSH "[ -f '$ETK_ROOT/config/save_aliases.tsv' ]" 2>/dev/null \
    || tui_rsync 4 30 36 "Deploying save-folder aliases" --exclude='.DS_Store' ./config/save_aliases.tsv $RIG_SSH:$ETK_ROOT/config/
# HUD punchbox masters (bin/hud_apply.sh reads these): the pristine ETK DDU
# conf, the minimal "default" preset and the compact dash (Pitstop TOOLS >
# HUD dash), all to $ETK_ROOT/config/.
tui_rsync 4 36 37 "Deploying HUD punchbox master" --exclude='.DS_Store' ./config/MangoHud.conf $RIG_SSH:$ETK_ROOT/config/
tui_rsync 4 37 38 "Deploying HUD default preset" --exclude='.DS_Store' ./config/MangoHud.default.conf $RIG_SSH:$ETK_ROOT/config/
tui_rsync 4 38 38 "Deploying HUD compact dash" --exclude='.DS_Store' ./config/MangoHud.compact.conf $RIG_SSH:$ETK_ROOT/config/
# ETK default per-game RPCS3 config template (TOOLS-tab installer copies this
# to custom_configs/config_<ID>.yml for each newly installed game).
tui_rsync 4 36 48 "Deploying RPCS3 template (etk_template.yml)" --exclude='.DS_Store' ./config/etk_template.yml       $RIG_SSH:$ETK_ROOT/config/
# SVG icon master for the polished Tools-menu app entry (dossier addendum R1).
tui_rsync 4 48 54 "Deploying Tools-menu SVG icon" --exclude='.DS_Store' ./config/etk_pitstop.svg        $RIG_SSH:$ETK_ROOT/config/

# Chiaki Tools-menu masters (launcher + icon; the modules injector mirrors
# them into boot-volatile /storage/.config/modules every boot). CRLF-strip
# and chmod for the same Windows-checkout reason as the pitstop launcher.
if [ "${ETK_CHIAKI:-1}" = "1" ]; then
    tui_rsync 4 54 55 "Deploying Chiaki Tools-menu icon" --exclude='.DS_Store' ./config/etk_chiaki.svg $RIG_SSH:$ETK_ROOT/config/
    tui_rsync 4 55 56 "Deploying Chiaki launcher master" --exclude='.DS_Store' ./config/etk_chiaki.sh $RIG_SSH:$ETK_ROOT/config/
    ssh $RIG_SSH "sed -i 's/\r$//' $ETK_ROOT/config/etk_chiaki.sh && chmod +x $ETK_ROOT/config/etk_chiaki.sh"
fi

# PADDOCK rig-side code. The PADDOCK tab (Private Paddock, 0.3.0) shells out to
# bin/paddock_sync.sh — the push/pull sync engine — which ships in the bulk
# ./bin/ rsync above. install-protune.sh (deployed below) is the known_repo
# GET-hatch injector: it installs a MISSING game from a pkg/rap source the
# operator supplied. One trust invariant spans both — PADDOCK only ever RUNS
# these two scripts; everything else it handles is data. The host-only producer
# (export.sh) is intentionally NOT deployed to
# the rig. CRLF-strip so a Windows checkout can't ship a script the rig's
# /bin/sh chokes on.
tui_rsync 4 54 58 "Deploying PADDOCK injector (install-protune.sh)" --exclude='.DS_Store' ./pro-tuning/install-protune.sh $RIG_SSH:$ETK_ROOT/pro-tuning/
ssh $RIG_SSH "sed -i 's/\r$//' $ETK_ROOT/pro-tuning/install-protune.sh && chmod +x $ETK_ROOT/pro-tuning/install-protune.sh"

# PADDOCK known_repo TEMPLATE only. The real config/paddock_repos.json is
# operator-created (pkg/rap URLs they own), gitignored, and NEVER deployed or
# published — we ship just the .example so the schema is on the rig to copy.
tui_rsync 4 58 60 "Deploying known_repo template (paddock_repos.json.example)" --exclude='.DS_Store' ./config/paddock_repos.json.example $RIG_SSH:$ETK_ROOT/config/

# THE MASTER COPY: Push to the persistent safe zone
tui_rsync 4 60 72 "Deploying launcher master copy" --exclude='.DS_Store' ./config/etk_pitstop.sh      $RIG_SSH:$ETK_ROOT/config/
ssh $RIG_SSH "sed -i 's/\r$//' $ETK_ROOT/config/etk_pitstop.sh && chmod +x $ETK_ROOT/config/etk_pitstop.sh"

# Deploy the initial launcher directly to modules for immediate use without reboot
tui_rsync 4 72 80 "Installing launcher into /storage/.config/modules/" --exclude='.DS_Store' ./config/etk_pitstop.sh $RIG_SSH:/storage/.config/modules/etk_pitstop.sh

# THE KILL SHOT: Sanitize, Arm, and Weld to Disk
ssh $RIG_SSH "sed -i 's/\r$//' /storage/.config/modules/etk_pitstop.sh && \
              chmod +x /storage/.config/modules/etk_pitstop.sh && \
              sync"
tui_step_progress 4 85

# Verify the launcher actually landed
LAUNCHER_CHECK=$(ssh $RIG_SSH "[ -x /storage/.config/modules/etk_pitstop.sh ] && echo OK || echo MISSING")
if [ "$LAUNCHER_CHECK" = "OK" ]; then
    say "${G}[OK] Launcher verified and locked to disk${N}"
else
    if [ "$TUI_ACTIVE" = "1" ]; then
        # tui_fail exits via tui_cleanup, whose `trap - INT TERM EXIT` disarms
        # the EXIT trap before the shell ever reaches it (measured, not assumed
        # — bash clears the handler, so the beacon would go silent on exactly
        # the stops that matter most). These three tui_fail sites are the only
        # ones in this file (plus the SD REBIND PREFLIGHT's); send the verdict here rather than reach into
        # tui.sh's cleanup contract.
        etk_toast_verdict_stopped || true
        tui_fail "Launcher missing or lacks +x permissions"
    else
        echo -e "    ${R}[FAIL] Launcher missing or lacks +x permissions — aborting.${N}"
        exit 1
    fi
fi

# Register ETK Pitstop as a polished Tools-menu app: run the modules
# injector so the launcher + SVG icon + enriched gamelist <game> entry
# land immediately. /storage/.config/modules is boot-volatile, so the
# Sentry re-asserts all three every boot — this is just the first pass.
tui_log "Registering ETK Pitstop in the Tools menu"
ssh $RIG_SSH "ETK_CHIAKI=${ETK_CHIAKI:-1} python3 $ETK_ROOT/bin/etk_modules_inject.py" >/dev/null 2>&1
GAMELIST_CHECK=$(ssh $RIG_SSH "grep -c '>ETK Pitstop<' /storage/.config/modules/gamelist.xml 2>/dev/null || echo 0")
if [ "${GAMELIST_CHECK:-0}" -ge 1 ] 2>/dev/null; then
    say "${G}[OK] ETK Pitstop registered as a Tools-menu app${N}"
else
    say "${Y}[WARN] Tools-menu entry not confirmed — Sentry will re-inject it${N}"
fi
if [ "${ETK_CHIAKI:-1}" = "1" ]; then
    CHIAKI_CHECK=$(ssh $RIG_SSH "grep -c '>Chiaki Remote Play<' /storage/.config/modules/gamelist.xml 2>/dev/null || echo 0")
    if [ "${CHIAKI_CHECK:-0}" -ge 1 ] 2>/dev/null; then
        say "${G}[OK] Chiaki Remote Play registered as a Tools-menu app${N}"
    else
        say "${Y}[WARN] Chiaki Tools-menu entry not confirmed — Sentry will re-inject it${N}"
    fi
fi
tui_step_done 4
# ==========================================================
# STEP 6: WRITE & RESTART THE SENTRY (ROCKNIX SYSTEMD)
# The Sentry is written fresh on every install/repair so any
# bug fixes in this block take effect immediately.
#
# CRITICAL BUG FIX: PREV_STATE="$CUR_STATE" — the original had
# PREV_STATE="...CUR_STATE..." (literal string, $ missing).
# This caused the state machine transition blocks to NEVER fire:
# daemon spawning on ignition and daemon killing on exit were
# both permanently dead. Every install since the sentry was
# introduced has had this bug.
# ==========================================================
rig_toast 38 "Arming sentry" || true
tui_step_start 5
tui_log "Writing Sentry script + systemd unit, restarting etk.service"

# Capture the entire heredoc output so the TUI isn't clobbered by remote
# bash echoes (daemon-reload messages, the SENTRY_OK marker, etc.).
# Use a temp file (not $(...) command substitution) because the Sentry
# heredoc body contains literal `)` characters in ${VAR:-x} expansions
# and case-statement bodies that confuse bash's parser when nested inside
# command substitution. In verbose mode we replay the capture after for
# fidelity with the historical install.sh behaviour.
SENTRY_OUTPUT_FILE=$(mktemp /tmp/etk_sentry_XXXXXX)
ssh $RIG_SSH > "$SENTRY_OUTPUT_FILE" 2>&1 << 'REMOTE'
    BOOT_SENTRY="/storage/.config/custom_scripts/01-etk-sentry.sh"
    mkdir -p /storage/.config/custom_scripts/ /storage/.config/system.d/

cat << 'SENTRY' > "$BOOT_SENTRY"
#!/bin/bash
# ==========================================================
# ETK PHASE 13.6: EVENT-DRIVEN SENTRY STATE MACHINE
# ==========================================================
# GEMINI IMMUTABLE RULE:
# This is an event-driven state machine. PREV_STATE tracking
# is the only mechanism that gates daemon spawning and killing.
# Do NOT "simplify" or "optimize" the PREV_STATE assignment.
# The $ in "$CUR_STATE" is load-bearing. Do not remove it.
# WATCHDOGS: mango_bridge.sh AND input_d.py are kept alive
# every tick regardless of game state. input_d.py is the ONLY
# persistence vector for the R3 recovery panic button — the
# rig is headless, so this watchdog is load-bearing too.
# ==========================================================

source /storage/games-internal/roms/etk/scripts/env.sh

# --- BOOT TRIPWIRE LOG ---
# Anomaly-only sink: truncated on boot; empty file == clean boot.
# Writers below append on module re-injection and cache symlink events.
: > "$TRIPWIRE_LOG"

# Initial Deployment
mkdir -p /storage/.config/modules/
cp -f "$ETK_ROOT/config/etk_pitstop.sh" /storage/.config/modules/etk_pitstop.sh
chmod +x /storage/.config/modules/etk_pitstop.sh

# --- DROP FOLDERS (every boot, any install path) ---
# These were created ONLY by install.sh STEP 1, so a rig built from the
# flashable card image — which never runs install.sh — came up without them.
# The documented flow is "copy your .pup/.pkg in over SMB, THEN open Pitstop",
# so the folders have to exist before the user goes looking. Found on a 0.8.1
# card; 0.8.0 shipped the same gap. Idempotent, and it self-heals a card
# flashed before this landed.
mkdir -p "$PKG_STAGING_DIR" "$FIRMWARE_DROP_DIR" 2>/dev/null

# --- REBOOT SURVIVAL: Seed SHM on boot before first loop tick ---
mkdir -p "$SHM_DIR"
echo "0"    > "$SHM_DIR/vault_count"
echo "0"    > "$SHM_DIR/vault_new.txt"
echo "0"    > "$SHM_DIR/vault_size.txt"
echo "IDLE" > "$SHM_DIR/active_id.txt"
echo "$DEFAULT_MODE" > "$SHM_DIR/etk_mode.txt"
echo "READY" > "$SHM_DIR/vault_stat.txt"
echo "ETK:[$ETK_BUILD_TYPE] | SYSTEM ONLINE" > "$LIVE_STAT"

# --- ROCKNIX NATIVE APP REBOOT SURVIVAL: Seed SHM on boot before first loop tick ---
mkdir -p "$SHM_DIR" /storage/.config/modules
# DEFEAT THE REBOOT BOSS: Re-inject the launcher into the volatile modules directory every boot
# GEMINI is saying these are not needed anymore
# cp /storage/games-internal/roms/etk/config/etk_pitstop.sh /storage/.config/modules/etk_pitstop.sh
# chmod +x /storage/.config/modules/etk_pitstop.sh

# ==========================================================
# 2. THE TROJAN HORSE INJECTION
# Rebuild the Pitstop module after Rocknix's boot-wipe
# ==========================================================
mkdir -p /storage/.config/modules/
# FIX: Look in the config folder for the master copy
cp -f "$ETK_ROOT/config/etk_pitstop.sh" /storage/.config/modules/etk_pitstop.sh
chmod +x /storage/.config/modules/etk_pitstop.sh
# ==========================================================

echo "0"    > "$SHM_DIR/vault_count"

# ==========================================================
# SHADER PIPELINE: cache -> vault symlink establishment
# ----------------------------------------------------------
# Regression context: the /storage/.cache/mesa_shader_cache ->
# $VAULT_DIR symlink (TRACK_MANUAL §2.4, symlink sanctity) was
# dropped in commit 8ad9ecf when install.sh became the
# event-driven boot-persistent Sentry. Without it, MESA Turnip
# writes shaders to a real cache dir that vault_d.sh never
# inspects, so the HUD "NEW" counter is pinned at 0 forever.
#
# etk_link_cache <target_vault>: idempotently makes the fixed
# Turnip cache path resolve into the per-game vault.
#  - The link is re-pointed by ATOMIC RENAME (temp link + mv -T),
#    never rm-then-ln: the cache path is never missing, so Mesa
#    never gets a gap to mkdir a real dir into, and a real dir
#    that is there anyway makes mv FAIL instead of receiving the
#    link inside it (see THE SELF-LOOP below).
#  - A REAL directory squatting on the cache path is renamed to
#    .pre-etk.<epoch> (never deleted), the link goes live at once,
#    and only THEN is the squatter folded into the vault — with
#    every symlink stripped out of it first.
#  - The symlink is only (re)pointed when it differs from the
#    desired target, and vault_d.sh is killed on a re-point so
#    the Accountant re-baselines against the correct tree.
#  - CACHE LINKED is logged only after the link reads back as the
#    target; anything else logs CACHE LINK FAILED and returns 1.
#
# THE SELF-LOOP ($VAULT/<ID>/shaders/shaders -> itself; 2026-06-21,
# then again 2026-08-31 + 2026-09-27 under ln -sfn). Root-caused
# 2026-09-30 from the 32 .pre-etk backups on the rig, every one of
# which held a stray `shaders -> <vault>` link:
#   1. the old code left the cache path MISSING (rm -f ... ln, and
#      for seconds during the fold), at ignition, while RPCS3 was
#      bringing up Vulkan — Mesa mkdir'd a REAL cache dir into it;
#   2. `rm -f` can't remove a dir, so `ln -sfn` wrote shaders ->
#      <vault> INSIDE it (-n guards a symlink, not a real dir) and
#      CACHE LINKED was logged anyway;
#   3. the next call folded that squatter into the vault with
#      rsync -a, which copied the stray link along: same game =
#      <vault>/shaders -> <vault>. install.sh's --copy-links PULL
#      then wrote it out on the host 40 levels deep (21.9 GB).
# Regression harness: tools/test_vault_link.sh (host + --rig).
# BusyBox-safe: readlink, rsync, ln -s, mv -fT, [ -L ], [ -d ].
# ==========================================================
# ==========================================================
# etk_game_running -- is a REAL game session live?
# ==========================================================
# Background installs (0.8.4) mean an installer RPCS3 and a game RPCS3 can be
# live at the same moment, and only the second is a telemetry session. The old
# `pgrep -f "rpcs3-sa|AppRun.wrapped"` could not tell them apart, which is why
# an install used to park the Sentry entirely (blind to everything for the
# whole install).
#
# Discriminate on argv: the headless installer always carries --installpkg or
# --installfw; a game launch never does. argv in /proc is NUL-separated, so
# converting NULs to newlines lets `grep -x` match the flag as a WHOLE TOKEN --
# a substring test would misread a ROM whose path contains "--installfw" and
# silently cost that session its telemetry. Proven on a disposable harness
# across 11 cases (empty proc, each installer kind, game-only, game-during-
# install, AppRun games, the postmortem's own `strings RPCS3.log`, the worker's
# and Pitstop's own argv, two installers, and the pathological ROM name).
# BusyBox-safe: tr, grep -q/-x/-E only.
etk_game_running() {
    # pgrep only names CANDIDATES -- it matches the same cmdline content, with
    # spaces where the NULs are. The authoritative whole-token test below is
    # unchanged, so a ROM path containing the literal text "--installfw" still
    # cannot cost a real race its telemetry. Walking all of /proc here instead
    # would cost two forks per process every 2 seconds, forever.
    for _PID in $(pgrep -f "rpcs3-sa|AppRun.wrapped" 2>/dev/null); do
        [ -r "/proc/$_PID/cmdline" ] || continue
        _C=$(tr '\0' '\n' < "/proc/$_PID/cmdline" 2>/dev/null)
        # Test argv[0] -- the EXECUTABLE -- not the whole cmdline. The AppImage
        # spawns a dwarfs FUSE helper whose arguments carry the image's own
        # path (".../rpcs3-sa.custom") while carrying none of the install
        # flags, so a whole-cmdline test reads the installer's own mount helper
        # as a GAME. That cost a live install loop on 2026-08-06. Only the
        # emulator itself has an rpcs3 argv[0]. pgrep stays a candidate filter.
        echo "$_C" | head -n1 | grep -qE 'rpcs3-sa|AppRun\.wrapped' || continue
        # No backslash-escaped dashes: BusyBox grep warns "stray \ before -" on
        # every call, and this runs every 2 seconds -- it flooded the journal.
        echo "$_C" | grep -qxE '^(--installpkg|--installfw)$' && continue
        return 0
    done
    return 1
}

etk_link_cache() {
    DESIRED="$1"
    [ -z "$DESIRED" ] && return 0
    mkdir -p "$DESIRED" "$(dirname "$RPCS3_CACHE_DIR")"

    # Already pointed here: open no window at all. One-level readlink, not
    # -f: on a Tier A rig $DESIRED runs through a symlinked game dir, and a
    # fully-resolved compare never matched — it re-linked every ignition.
    if [ -L "$RPCS3_CACHE_DIR" ] && [ "$(readlink "$RPCS3_CACHE_DIR")" = "$DESIRED" ]; then
        return 0
    fi

    SQUATTERS=""
    TMP_LINK="${RPCS3_CACHE_DIR}.etk-link.$$"
    TRY=0
    while :; do
        TRY=$((TRY + 1))
        # A REAL directory on the cache path (first run, or Mesa recreated
        # it): rename it aside — atomic on the same fs, nothing deleted, so a
        # failed fold below loses no shaders (they stay in the .pre-etk dir).
        if [ -d "$RPCS3_CACHE_DIR" ] && [ ! -L "$RPCS3_CACHE_DIR" ]; then
            BK="${RPCS3_CACHE_DIR}.pre-etk.$(date +%s).$TRY"
            if mv "$RPCS3_CACHE_DIR" "$BK" 2>/dev/null; then
                SQUATTERS="$SQUATTERS $BK"
            else
                echo "[$(date '+%H:%M:%S.%N')] FATAL: cannot move real cache dir $RPCS3_CACHE_DIR" >> "$TRIPWIRE_LOG"
                return 1
            fi
        fi
        # Build the link aside, then rename it over the path. rename(2)
        # swaps an old symlink in one step; -T makes mv REFUSE a directory
        # (a bare mv would follow a symlink-to-dir and drop the link INSIDE
        # the vault — the very loop this replaces). A squatter that won the
        # race between the two renames above fails it: go round again.
        rm -f "$TMP_LINK"
        if ln -s "$DESIRED" "$TMP_LINK" 2>/dev/null \
           && mv -fT "$TMP_LINK" "$RPCS3_CACHE_DIR" 2>/dev/null; then
            break
        fi
        rm -f "$TMP_LINK"
        if [ "$TRY" -ge 3 ]; then
            echo "[$(date '+%H:%M:%S.%N')] CACHE LINK FAILED -> $DESIRED (cache path keeps coming back as a real dir; $TRY tries)" >> "$TRIPWIRE_LOG"
            return 1
        fi
    done

    # Read-back: the log names what the path IS, not what we asked for.
    if [ -L "$RPCS3_CACHE_DIR" ] && [ "$(readlink "$RPCS3_CACHE_DIR")" = "$DESIRED" ]; then
        pkill -f vault_d.sh 2>/dev/null
        echo "[$(date '+%H:%M:%S.%N')] CACHE LINKED -> $DESIRED" >> "$TRIPWIRE_LOG"
    else
        echo "[$(date '+%H:%M:%S.%N')] CACHE LINK FAILED -> $DESIRED (path reads back as '$(readlink "$RPCS3_CACHE_DIR" 2>/dev/null)')" >> "$TRIPWIRE_LOG"
        return 1
    fi

    # Fold the squatters only now — the link is live, so the copy can take
    # as long as it likes. Strip every symlink first: Mesa never writes one
    # into its cache, so any link in a squatter is a stray `ln`, and folding
    # it is exactly how $DESIRED/shaders -> $DESIRED was born.
    for BK in $SQUATTERS; do
        find "$BK" -type l 2>/dev/null | while IFS= read -r L; do rm -f "$L"; done
        if command -v rsync >/dev/null 2>&1; then
            rsync -a "$BK"/ "$DESIRED"/ 2>/dev/null
        else
            cp -a "$BK"/. "$DESIRED"/ 2>/dev/null
        fi
        echo "[$(date '+%H:%M:%S.%N')] CACHE DIR MOVED -> $BK, folded into $DESIRED" >> "$TRIPWIRE_LOG"
    done
    return 0
}

# etk_heal_vault_loops: drop the self-loop class wherever it already stands.
# The only name a stray link can carry inside a game's vault is `shaders`
# (basename of the vault dir, see THE SELF-LOOP above), and Mesa never writes
# a symlink into its cache — so a symlink at <ID>/shaders/shaders is never
# data. Only the link is removed, never what it points at. A Tier A game dir
# (vault/$CHIPSET/<ID> itself a symlink into internal storage) is traversed,
# not touched.
etk_heal_vault_loops() {
    for L in "$ETK_ROOT/vault/$CHIPSET"/*/shaders/shaders; do
        [ -L "$L" ] || continue
        T="$(readlink "$L" 2>/dev/null)"
        rm -f "$L" \
          && echo "[$(date '+%H:%M:%S.%N')] VAULT LOOP HEALED: $L -> $T" >> "$TRIPWIRE_LOG"
    done
    return 0
}

# --- BOOT PRE-SEED ---
# RPCS3 can be launched before the first IDLE->RUNNING tick is
# handled. Point the cache at the last-played game's vault now
# so the link already exists (as a symlink, never a real dir)
# before Turnip writes its first shader. Ignition will re-point
# it if the actual game differs.
SEED_ID="$(cat "$RECENT_ID_FILE" 2>/dev/null)"
# Match the install-time TARGET_ID guard: reject IDLE/UNKNOWN_ID sentinels,
# not just empty. RECENT_ID_FILE should only ever hold a resolved game ID,
# but treat any non-pattern value as missing so a stale sentinel cannot
# create vault/$CHIPSET/IDLE/shaders via etk_link_cache's mkdir.
case "$SEED_ID" in
    ""|IDLE|UNKNOWN_ID) SEED_ID="NPUA80075" ;;
esac
etk_heal_vault_loops
etk_link_cache "$ETK_ROOT/vault/$CHIPSET/$SEED_ID/shaders"

# ==========================================================
# ORPHAN PANIC RECOVERY
# ----------------------------------------------------------
# session_postmortem.sh only runs on a RUNNING->IDLE edge. A kernel panic
# / hard hang takes the rig down BEFORE that edge fires, so the
# panic-ending session never gets a ledger row -- the existing
# in-postmortem PANIC detector (BOOT_EPOCH > START_EPOCH) is unreachable
# in that path because nothing schedules a postmortem after a reboot.
#
# The persistent $SESSION_ANCHOR breadcrumb closes the gap: ignition
# writes it, postmortem deletes it. If we find it at Sentry boot AND the
# rig has rebooted since it was written AND no rpcs3 is running now,
# that's an orphan -- the previous session paniced. Synthesize one PANIC
# row from what survived (breadcrumb epoch, RPCS3.log mtime as
# last-alive proxy, RAM peak still parseable until RPCS3 next launches),
# then consume the breadcrumb so the next clean session starts fresh.
# ==========================================================
if [ -f "$SESSION_ANCHOR" ]; then
    BC_LINE=$(cat "$SESSION_ANCHOR" 2>/dev/null)
    BC_EPOCH=$(printf '%s\n' "$BC_LINE" | cut -f1)
    BC_GAME=$(printf '%s\n' "$BC_LINE" | cut -f2)
    BC_BUILD=$(printf '%s\n' "$BC_LINE" | cut -f3)
    case "$BC_EPOCH" in ''|*[!0-9]*) BC_EPOCH=0 ;; esac
    [ -z "$BC_GAME" ]  && BC_GAME="UNKNOWN"
    [ -z "$BC_BUILD" ] && BC_BUILD="$ETK_BUILD_TYPE"

    NOW=$(date +%s)
    UPTIME_SEC=$(awk '{print int($1)}' /proc/uptime 2>/dev/null)
    case "$UPTIME_SEC" in ''|*[!0-9]*) UPTIME_SEC=0 ;; esac
    BOOT_EPOCH=$((NOW - UPTIME_SEC))

    # Synthesize ONLY when: breadcrumb has a real epoch, rig has rebooted
    # since it was written, and no rpcs3 is currently running (a Sentry
    # restart with rpcs3 still alive is not a panic -- let the normal
    # state machine resume).
    if [ "$BC_EPOCH" -gt 0 ] \
       && [ "$BOOT_EPOCH" -gt "$BC_EPOCH" ] \
       && ! pgrep -f "rpcs3-sa|AppRun.wrapped" >/dev/null; then

        # Last-alive proxy: RPCS3 writes its log continuously, so its
        # mtime tracks the last moment the process was responsive. RPCS3
        # truncates this log on next launch, so until then the file is
        # still the panicked session's. If mtime is unavailable or
        # absurd, fall back to 0 duration -- an honest unknown.
        LAST_ALIVE=0
        if [ -f "$RPCS3_LOG" ]; then
            LAST_ALIVE=$(stat -c %Y "$RPCS3_LOG" 2>/dev/null)
            case "$LAST_ALIVE" in ''|*[!0-9]*) LAST_ALIVE=0 ;; esac
        fi
        if [ "$LAST_ALIVE" -gt "$BC_EPOCH" ] && [ "$LAST_ALIVE" -lt "$BOOT_EPOCH" ]; then
            ORPHAN_DURATION=$((LAST_ALIVE - BC_EPOCH))
            ROW_EPOCH=$LAST_ALIVE
        else
            ORPHAN_DURATION=0
            ROW_EPOCH=$NOW
        fi

        # Peak RAM is the only metric still parseable post-reboot --
        # RPCS3.log persists until next launch, telemetry/SHM seeds are
        # gone. Mirror the postmortem's PERF parser exactly.
        ORPHAN_PEAK_RAM=0
        if [ -f "$RPCS3_LOG" ]; then
            ORPHAN_PEAK_RAM=$(strings "$RPCS3_LOG" 2>/dev/null \
                | grep -oE '\(Peak: [0-9]+MB\)' \
                | grep -oE '[0-9]+' \
                | awk 'BEGIN{m=0} {if ($1+0 > m) m=$1+0} END{print int(m+0)}')
            case "$ORPHAN_PEAK_RAM" in ''|*[!0-9]*) ORPHAN_PEAK_RAM=0 ;; esac
        fi

        # Header write is idempotent -- mirrors postmortem's tmp+mv idiom
        # so a first-ever orphan synthesis still gets the schema right.
        mkdir -p "$TELEMETRY_DIR"
        if [ ! -f "$SESSIONS_LEDGER" ]; then
            TMP="$SESSIONS_LEDGER.tmp"
            printf 'epoch\tduration_s\tbuild\tgame_id\tstatus\tpeak_load\tpeak_ram_mb\tpeak_temp\tavg_temp\tcrash_sig\tfence_at_crash\tshaders_harvested\tdrain_pct\tthermal_overrides\ttune_tag\n' > "$TMP"
            mv "$TMP" "$SESSIONS_LEDGER"
        fi

        # Col 15 (tune_tag) carries the stack attribution. Orphan rows stopped at
        # col 14 historically, so every kernel-panic session in the ledger is
        # unattributable — and a panic is precisely the session you most want
        # pinned to a stack. Trailing columns stay absent, which the readers
        # already tolerate ("cols 15+ are append-only-trailing").
        ORPHAN_TUNE=$(head -n1 "$ACTIVE_TUNE_FILE" 2>/dev/null | tr -d '\t\r')
        [ -z "$ORPHAN_TUNE" ] && ORPHAN_TUNE="default"
        ORPHAN_TUNE="$(etk_attribution_tag);${ORPHAN_TUNE}"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$ROW_EPOCH" "$ORPHAN_DURATION" "$BC_BUILD" "$BC_GAME" "PANIC" \
            "0.0" "$ORPHAN_PEAK_RAM" "0" "0" \
            "PANIC_REBOOT" "0" "0" "0" "0" "$ORPHAN_TUNE" \
            >> "$SESSIONS_LEDGER"

        [ -x "$ETK_ROOT/scripts/career_aggregate.sh" ] && \
            "$ETK_ROOT/scripts/career_aggregate.sh" "$BC_GAME" >/dev/null 2>&1
    fi

    # Always consume -- a stale breadcrumb from a Sentry restart without
    # reboot, or a breadcrumb whose synthesis was skipped, must not
    # poison the next legitimate session.
    rm -f "$SESSION_ANCHOR"
fi

PREV_STATE="IDLE"

while true; do
    source /storage/games-internal/roms/etk/scripts/env.sh
    
    # --- PROBE TRIPWIRE ---
    # /storage/.config/modules is boot-volatile: Rocknix wipes it and
    # regenerates gamelist.xml every boot. Re-assert the full ETK Pitstop
    # Tools-menu presence -- launcher .sh, .svg icon, and the enriched
    # <game> entry -- whenever any of the three is missing. The injector is
    # idempotent and touches only the ETK entry; other tools are untouched.
    CHIAKI_STALE=0
    if [ "${ETK_CHIAKI:-1}" = "1" ]; then
        if [ ! -f "/storage/.config/modules/etk_chiaki.sh" ] \
           || [ ! -f "/storage/.config/modules/etk_chiaki.svg" ] \
           || ! grep -q '>Chiaki Remote Play<' "$MODULES_GAMELIST" 2>/dev/null; then
            CHIAKI_STALE=1
        fi
    fi
    if [ ! -f "/storage/.config/modules/etk_pitstop.sh" ] \
       || [ ! -f "/storage/.config/modules/etk_pitstop.svg" ] \
       || [ ! -f "$MODULES_GAMELIST" ] \
       || ! grep -q '>ETK Pitstop<' "$MODULES_GAMELIST" 2>/dev/null \
       || [ "$CHIAKI_STALE" = "1" ]; then
        echo "[$(date '+%H:%M:%S.%N')] modules wiped/stale -- re-injecting ETK Tools entries" >> "$TRIPWIRE_LOG"
        python3 "$ETK_ROOT/bin/etk_modules_inject.py" >> "$TRIPWIRE_LOG" 2>&1
    fi

    # --- INSTALL LOCK (legacy, 0.8.3 and older) ---
    # An installer's RPCS3 is not a game, and igniting on one produced a
    # phantom telemetry session. The old cure was this lock: park the Sentry
    # in IDLE for the whole install. That worked while installs were modal —
    # nobody could launch a game anyway — but it made the Sentry blind to
    # EVERYTHING for the duration, and 0.8.4 runs installs in the BACKGROUND,
    # where a real race can start at any moment and must still be recorded.
    #
    # The lock is therefore no longer a reason to stop looking; the cmdline
    # test below tells an installer from a game directly. It is still honoured
    # for the brief window a job spends MIGRATING RPCS3's storage tree (no
    # emulator is running then, so there is nothing to misread) and so that a
    # 0.8.3 Pitstop against a 0.8.4 Sentry keeps its old contract.
    # PREV_STATE guard: if a game was running on the previous tick, this tick
    # owes it a RUNNING->IDLE rollup (postmortem, ledger row, workers reaped).
    # Parking here would swallow that edge and lose the session.
    if [ -f "$ETK_INSTALL_LOCK" ] && ! etk_game_running \
       && [ "$PREV_STATE" != "RUNNING" ]; then
        PREV_STATE="IDLE"
        sleep 2
        continue
    fi

    CUR_STATE="IDLE"

    # --- STATE DETECTION ---
    # Match the emulator by cmdline (-f) on a token specific enough to NOT
    # match an rpcs3 PATH. The bare "rpcs3" pattern also matched any process
    # whose argv referenced /storage/.cache/rpcs3/RPCS3.log -- notably
    # session_postmortem.sh's old `strings "$RPCS3_LOG"` -- which on a verbose
    # game (Ridge Racer 7's log hits ~288MB) outlived a 2s tick and self-
    # ignited phantom ABORTED sessions. "rpcs3-sa" is the actual
    # /usr/bin/rpcs3-sa binary: it appears in the emulator's launch argv but
    # never in the log path. (AppRun.wrapped covers older AppImage builds.)
    # DO NOT use `pgrep -x rpcs3` -- /usr/bin/rpcs3-sa is a static ELF whose
    # comm is "rpcs3-sa", so exact-comm match misses it and ignition never
    # fires (VAULT:ERROR / thermal-WAIT regression, caught 2026-05-30).
    #
    # 0.8.4: pgrep alone is no longer enough. Background installs mean an
    # installer RPCS3 and a game RPCS3 can be live at the same time, and only
    # the second one is a session. etk_game_running (defined above) walks
    # /proc and ignores any RPCS3 whose argv carries --installpkg/--installfw,
    # matched as a WHOLE TOKEN so a ROM path containing that text cannot cost
    # a real race its telemetry. Proven against 11 cases on a disposable
    # harness before it was allowed near this file.
    if etk_game_running; then
        CUR_STATE="RUNNING"
    else
        CUR_STATE="IDLE"
    fi

    # --- BRIDGE WATCHDOG: Keep mango_bridge alive regardless of game state ---
    pgrep -f mango_bridge.sh >/dev/null || nohup bash "$ETK_ROOT/bin/mango_bridge.sh" >/dev/null 2>&1 &

    # --- SHIFTER WATCHDOG: Keep input_d.py alive (headless R3 panic button) ---
    pgrep -f input_d.py >/dev/null || nohup python3 "$ETK_ROOT/bin/input_d.py" >/dev/null 2>&1 &

    # --- IGNITION: IDLE -> RUNNING transition ---
    if [ "$CUR_STATE" = "RUNNING" ] && [ "$PREV_STATE" = "IDLE" ]; then
        # Wait for RPCS3 to populate its process environment with the game ID
        sleep 4

        # RACE-PROOF IDENTITY SYNC: Resolve and commit ID before spawning workers
        ID_STR=$(resolve_game_id)
        echo "${ID_STR:-NPUA80075}" > "$ID_FILE"
        # Anchor the persistent last-played ID at ignition, not only on the
        # running tick — otherwise a game that exits before the first
        # non-empty tick leaves RECENT_ID_FILE pointing at the prior game,
        # so Pitstop tunes the wrong config. Never anchor the NPUA80075
        # fallback: only commit a genuinely resolved ID.
        [ -n "$ID_STR" ] && echo "$ID_STR" > "$RECENT_ID_FILE"

        # Re-source so $VAULT_DIR reflects the just-resolved ID
        # (env.sh derives TARGET_ID -> VAULT_DIR from $ID_FILE).
        source /storage/games-internal/roms/etk/scripts/env.sh

        # SHADER PIPELINE: point the Turnip cache at THIS game's
        # vault before vault_d.sh starts. etk_link_cache kills any
        # stale vault_d so the spawn below baselines cleanly.
        etk_link_cache "$VAULT_DIR"

        # ATOMIC SESSION RESET: Zero new-shader counter at ignition
        echo "0" > "$SHM_DIR/vault_new.txt"

        # --- PER-GAME HUD PUNCHBOX STATE ---
        # Restore this game's remembered HUD state (top/bottom/default/off) via
        # the shared applier (bin/hud_apply.sh), which writes the live conf AND
        # signals MangoHud reload — the same path R1+L3 uses, so the two never
        # drift. The 4s sleep above gives MangoHud time to open its control
        # socket as RPCS3 initialises Vulkan; if it isn't up yet the conf is
        # still correct on disk for the next launch. R1+L3 (bin/input_d.py)
        # cycles + persists the state per-game to $HUD_STATE_FILE. Detached +
        # fail-silent so it can NEVER stall ignition. Default = bottom.
        if [ -f "$HUD_STATE_FILE" ] && [ -n "$ID_STR" ]; then
            PREF_STATE=$(awk -F'\t' -v gid="$ID_STR" '$1==gid {print $2; exit}' "$HUD_STATE_FILE")
            [ -n "$PREF_STATE" ] && bash "$ETK_ROOT/bin/hud_apply.sh" "$PREF_STATE" >/dev/null 2>&1 &
        fi

        # Spawn workers according to build tier
        if [ "$ETK_BUILD_TYPE" = "FULL" ]; then
            nohup bash "$ETK_ROOT/bin/vault_d.sh"   >/dev/null 2>&1 &
            nohup bash "$ETK_ROOT/bin/thermal_d.sh" >/dev/null 2>&1 &
        elif [ "$ETK_BUILD_TYPE" = "LITE" ]; then
            nohup bash "$ETK_ROOT/bin/thermal_d.sh" >/dev/null 2>&1 &
        fi

        # --- SIMPLE TELEMETRY: capture session start state for post-mortem ---
        # session_postmortem.sh consumes these on the RUNNING->IDLE edge.
        # All three are ephemeral SHM keys, scoped to this single session.
        date +%s > "$SHM_DIR/session_start.txt"
        cat /sys/class/power_supply/*/capacity 2>/dev/null | head -1 > "$SHM_DIR/battery_start.txt"
        wc -l < "$ETK_ROOT/telemetry.log" 2>/dev/null > "$SHM_DIR/thermal_log_start.txt" || echo 0 > "$SHM_DIR/thermal_log_start.txt"

        # --- PERSISTENT BREADCRUMB ---
        # Twin of session_start.txt that lives in $TELEMETRY_DIR (persistent),
        # not SHM (boot-volatile). If a kernel panic / hard hang takes the rig
        # down before postmortem fires, this file survives the reboot and the
        # Sentry's boot-time orphan-detect (above the main loop) reconstructs
        # the lost session as a PANIC row. Cleaned up by session_postmortem.sh
        # at the end of a normal RUNNING->IDLE rollup. `sync` is one fsync per
        # ignition — cheap insurance that the breadcrumb is on disk before the
        # session starts burning silicon.
        mkdir -p "$TELEMETRY_DIR"
        printf '%s\t%s\t%s\n' "$(date +%s)" "${ID_STR:-UNKNOWN}" "$ETK_BUILD_TYPE" > "$SESSION_ANCHOR"
        sync
    fi

    # --- RUNNING: Continuous ID refresh and persistent anchor write ---
    if [ "$CUR_STATE" = "RUNNING" ]; then
        ID_STR=$(resolve_game_id)
        if [ -n "$ID_STR" ]; then
            echo "$ID_STR" > "$ID_FILE"
            echo "$ID_STR" > "$RECENT_ID_FILE"
        fi
    fi

    # --- SHUTDOWN: RUNNING -> IDLE transition ---
    if [ "$CUR_STATE" = "IDLE" ] && [ "$PREV_STATE" = "RUNNING" ]; then
        echo "IDLE" > "$ID_FILE"
        pkill -f vault_d.sh   2>/dev/null
        pkill -f thermal_d.sh 2>/dev/null

        echo "ETK:[$ETK_BUILD_TYPE] | WAITING FOR IGNITION" > "$LIVE_STAT.tmp"
        mv "$LIVE_STAT.tmp" "$LIVE_STAT"

        # --- SIMPLE TELEMETRY: post-mortem rollup ---
        # Runs in background so this transition stays sub-second. The
        # post-mortem reads SHM seeds captured at IDLE->RUNNING above
        # (still present — SHM survives until next reboot), aggregates
        # the session, appends one row to $SESSIONS_LEDGER, and
        # triggers career_aggregate.sh.
        nohup bash "$ETK_ROOT/bin/session_postmortem.sh" >/dev/null 2>&1 &
    fi

    # THE LOAD-BEARING LINE. Do not change to a literal string.
    PREV_STATE="$CUR_STATE"
    sleep 2
done
SENTRY

    chmod +x "$BOOT_SENTRY"

cat << 'SVC' > /storage/.config/system.d/etk.service
[Unit]
Description=ETK Guardian Sentry
After=multi-user.target

[Service]
Type=simple
ExecStart=/bin/bash /storage/.config/custom_scripts/01-etk-sentry.sh
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
SVC

    systemctl daemon-reload
    systemctl enable /storage/.config/system.d/etk.service
    systemctl restart etk.service
    sleep 2
    systemctl is-active --quiet etk.service && echo "SENTRY_OK" || echo "SENTRY_FAIL"
REMOTE
SENTRY_OUTPUT=$(cat "$SENTRY_OUTPUT_FILE")
rm -f "$SENTRY_OUTPUT_FILE"

# Verbose mode: replay the captured remote output for fidelity with the
# historical install.sh experience. TUI mode keeps it suppressed.
if [ "$TUI_ACTIVE" != "1" ]; then
    echo "$SENTRY_OUTPUT"
fi

# Parse for SENTRY_OK / SENTRY_FAIL marker
if echo "$SENTRY_OUTPUT" | grep -q SENTRY_OK; then
    tui_step_progress 5 100
    tui_step_done 5
elif echo "$SENTRY_OUTPUT" | grep -q SENTRY_FAIL; then
    if [ "$TUI_ACTIVE" = "1" ]; then
        etk_toast_verdict_stopped || true
        tui_fail "Sentry failed to start — last lines: $(echo "$SENTRY_OUTPUT" | tail -3 | tr '\n' ' ')"
    else
        echo -e "${R}>>> SENTRY FAILED TO START${N}"
        exit 1
    fi
else
    # Neither marker appeared — heredoc may have errored before the check
    if [ "$TUI_ACTIVE" = "1" ]; then
        etk_toast_verdict_stopped || true
        tui_fail "Sentry deploy produced no status marker: $(echo "$SENTRY_OUTPUT" | tail -3 | tr '\n' ' ')"
    else
        echo -e "${Y}>>> WARNING: Sentry status marker missing from remote output${N}"
    fi
fi

# ==========================================================
# STEP 6.4: CUSTOM KERNEL (Tier K) — boot-persistent TEST entry, config-driven
# ==========================================================
# The ROCKNIX-GTK kernel toolchain builds our own 7.0.11 Image (mainline tarball
# + ROCKNIX patch stack + rig config; see RocknixGtkKernelPipeline_20260705).
# A custom kernel is deployed HERE, through install.sh, like every other rig
# change — never a one-off scp/hand-grub-edit (that reverts on the next reinstall
# / an OS grub-twin regen). Config-driven via etk.conf:
#   KERNEL_IMAGE             path to an Image artifact (empty => don't touch the
#                            kernel at all; stock installs are unaffected)
#   KERNEL_CONTEXT_KEEPALIVE 1 => bake `msm.context_keepalive=1` into the entry's
#                            cmdline (KGSL parity; the param auto-arms at boot, no
#                            manual sysfs poke — the runtime toggle still works on
#                            top for A/B). Unknown to the stock kernel = ignored.
#   KERNEL_DEPLOY_MODE       "default" (the fallback since 0.9.0) => AUTO-BOOT the
#                            GTK entry: a numeric `set default=` pins it (below),
#                            so every unattended reboot loads the GTK kernel with
#                            a 2-s menu window. Pointing KERNEL_IMAGE at a built
#                            kernel IS the intent to run it (client-orientation
#                            law). SAFE BY CONSTRUCTION: auto-boot is withheld
#                            (downgraded to "test") unless the rig is the verified
#                            Flip 2 AND its /usr/lib/modules tree matches the
#                            Image's release — a kernel/OS mismatch never auto-
#                            boots to a module-less system.
#                            "test" => explicit opt-in while validating an
#                            UNPROVEN kernel: the entry is pick-per-boot and the
#                            saved default stays the stock device entry (a virgin
#                            rig's cold-boot recovery gate).
#                            FALLBACK in default mode: the stock device entries
#                            stay in the menu (picking one re-sticks it via
#                            ROCKNIX's own savedefault), and a managed
#                            'ROCKNIX-GTK fallback -- stock kernel' entry boots the
#                            pristine /flash/KERNEL.etk-stock snapshot (taken here
#                            on first run, before anything touches /flash/KERNEL)
#                            with the verbose forensic console. Reverting to
#                            "test" un-seeds the auto-boot — no hand-grub-edit
#                            in either direction.
# SAFE TEST MODEL (matches the proven standalone --test): the custom kernel is
# staged as /flash/KERNEL.gtktest under its OWN grub entry; the DEFAULT boot entry
# still loads the stock /flash/KERNEL, so a bad kernel is one reboot-to-default
# away from recovery (no separate fallback needed while default==stock). The entry
# is REFRESHED every install (strip prior block + trailing blanks, re-append) so a
# cmdline change takes effect AND an OS-update grub-twin revert is re-applied —
# same drift-proofing panic=10 gets, but self-healing instead of warn-only.
# NEVER reboots the rig (operator does that on-device). In default mode the
# numeric default (below) points the menu at the GTK entry; the device entries
# are never edited, so recovery is always one grub-pick (or one "test" flip) away.
# ==========================================================

# Every 6.x beacon sits OUTSIDE its stage's kill-switch `if` on purpose: the
# card must keep moving whether or not the stage has any work to do. A stage
# skipped by etk.conf is still a stage the operator watched go past.
rig_toast 44 "Kernel + boot config" $ETK_TOAST_BULK_MS || true
# BOOT CHAIN (2026-10-08): ROCKNIX 20261001 moved SM8250 from GRUB to ROCKNIX-ABL.
# The ABL loads exactly ONE file, /flash/KERNEL — an Android boot.img (gzip Image
# + the 9 device DTBs + the cmdline BAKED IN; the ABL appends nothing) — and
# /flash/EFI + /flash/boot are gone. Every grub mechanism below (entries, numeric
# default, kit DTB slot, grubenv) has no object on such a unit. Probe once; the
# two deploy branches and STEP 6.65 key on it. 'grub' = the 20260901- chain.
# 'bls' (2026-11-01): ROCKNIX 20261101 moved it again, to OpenABL + Boot Loader Spec. Asked
# first, because nothing there removes an old /flash/EFI or /flash/boot.
K_CHAIN=$(ssh $RIG_SSH 'if [ -d /flash/loader/entries ] && [ "$(head -c 2 /flash/KERNEL 2>/dev/null)" = "MZ" ]; then echo bls; elif [ -d /flash/EFI ] || [ -f /flash/boot/grub/grub.cfg ]; then echo grub; elif [ "$(head -c 8 /flash/KERNEL 2>/dev/null)" = "ANDROID!" ]; then echo abl; else echo unknown; fi' 2>/dev/null)
K_CHAIN="${K_CHAIN:-unknown}"
# --- GTK boot-identity line (every branch; the unit gates on the live cmdline's keepalive) ---
gtk_identity_line() {
    GTK_KDATE=$(basename "$KERNEL_IMAGE" | grep -oE '[0-9]{8}' | head -1)
    GTK_VER=$(grep -m1 '^APP_VERSION' ./bin/etk_pitstop.py | cut -d'"' -f2)
    # Edition name + kernel generation (0.10.0): the boot line names the whole certified
    # stack, not just the kit version. APP_EDITION is the single source (beside APP_VERSION);
    # the kernel generation is read off the Image name after its date
    # (KERNEL.rocknix-gtk-20261001-0.6.3 -> 0.6.3).
    GTK_EDITION=$(grep -m1 '^APP_EDITION' ./bin/etk_pitstop.py | cut -d'"' -f2)
    GTK_KVER=$(basename "$KERNEL_IMAGE" | sed -n 's/.*-[0-9]\{8\}-\([0-9.]*\)$/\1/p')
    tui_log "Deploying GTK boot-identity line (${GTK_VER:-dev}-${GTK_KDATE:-dev}${GTK_EDITION:+ $GTK_EDITION Edition} kernel ${GTK_KVER:-dev})"
    scp -q ./config/etk-gtk-version.service "$RIG_SSH:/storage/.config/system.d/etk-gtk-version.service" 2>/dev/null
    ssh $RIG_SSH "sed -i 's/@KDATE@/${GTK_KDATE:-dev}/; s/@GTKVER@/${GTK_VER:-dev}/; s/@EDITION@/${GTK_EDITION:+ -- $GTK_EDITION Edition}/; s/@KVER@/${GTK_KVER:-dev}/' /storage/.config/system.d/etk-gtk-version.service 2>/dev/null; mkdir -p /storage/.config/system.d/basic.target.wants; ln -sf /storage/.config/system.d/etk-gtk-version.service /storage/.config/system.d/basic.target.wants/etk-gtk-version.service" 2>/dev/null
}
# >>> release kernel
# THE ONE-LINER'S KERNEL (0.11.0). get-etk.sh brings a checkout, not a kernel, and a default
# etk.conf leaves KERNEL_IMAGE empty, so on every release until now a host install ended on
# the stock kernel and only Pitstop's couch update reached the GTK one. On OpenABL the story
# is "update ROCKNIX, run the one-liner": with no local kernel named, fetch the manifest's
# from the release and hold it to the manifest's sha. Any failure names itself and the rig
# stays on what it has. An explicit KERNEL_IMAGE always wins; ETK_KERNEL_FETCH=0 turns it off.
K_DL_DIR=""
if [ -z "${KERNEL_IMAGE:-}" ] && [ "${ETK_KERNEL_FETCH:-1}" != "0" ]; then
    K_M_ASSET=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["kernel"]["asset"])' ./config/gtk_stack.json 2>/dev/null)
    K_M_SHA=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["kernel"]["sha256"])' ./config/gtk_stack.json 2>/dev/null)
    case "$K_CHAIN" in
    bls)
        K_DL_DIR=$(mktemp -d "${TMPDIR:-/tmp}/etk_kernel_XXXXXX")
        tui_log "Fetching the GTK kernel $K_M_ASSET"
        if [ -n "$K_M_ASSET" ] && curl -fsSL --retry 2 -o "$K_DL_DIR/$K_M_ASSET" "${ETK_KERNEL_BASE:-https://github.com/mercurious/etk/releases/latest/download}/$K_M_ASSET"; then
            if command -v sha256sum >/dev/null 2>&1; then K_GOT=$(sha256sum "$K_DL_DIR/$K_M_ASSET" | awk '{print $1}')
            else K_GOT=$(shasum -a 256 "$K_DL_DIR/$K_M_ASSET" | awk '{print $1}'); fi
            if [ "$K_GOT" = "$K_M_SHA" ]; then
                KERNEL_IMAGE="$K_DL_DIR/$K_M_ASSET"
                # The release kernel is the certified stack, so it carries the manifest's
                # cmdline_extra whole. etk.conf.example ships this knob at 0, which never
                # mattered while the keepalive was baked into a boot.img; honoured here, it
                # would drop anti-lock silently on every default install.
                KERNEL_CONTEXT_KEEPALIVE=1
            else
                say "${Y}[ETK]${N} GTK kernel download failed its sha256 check -- not deployed; the rig keeps the kernel it has. Re-run to retry."
            fi
        else
            say "${Y}[ETK]${N} Could not fetch the GTK kernel ${K_M_ASSET:-?} -- the rig keeps the kernel it has. Check the network and re-run."
        fi ;;
    abl)
        say "${Y}[ETK]${N} This rig is on ROCKNIX 20261001. ETK's kernel for this release needs ROCKNIX 20261101: take the update, then re-run this installer." ;;
    esac
fi
# <<< release kernel
if [ -n "${KERNEL_IMAGE:-}" ] && [ -f "${KERNEL_IMAGE:-}" ] && [ "$K_CHAIN" = "bls" ]; then
    # ==========================================================
    # OPENABL KERNEL DEPLOY (ROCKNIX 20261101+) — an entry beside stock
    # ==========================================================
    # The OS keeps /flash/KERNEL, rocknix.conf and dtbs/*.dtb. The kit adds KERNEL.gtk, a kit
    # DTB derived from the OS's own, etk-gtk.conf, etk-stock.conf and one loader.conf line.
    # A raw PE Image is the artifact: the cmdline and the DTB are deploy-time files again,
    # so the keepalive is rendered here, not baked. KERNELBLSREMOTE fills the heal bundle;
    # bin/bls_deploy.sh is the one render, shared with osguard, which re-runs it after an OS
    # update. KERNEL_DEPLOY_MODE=test staged everything and boots stock.
    # Plan: etk-dossiers/BuildPlan_0110_OpenABL_20261030.md §2 row 5, §4. All of it was
    # proven by hand on car12 first (P3 steps 0-2). Harness: tools/test_kernel_bls.sh.
    if command -v sha256sum >/dev/null 2>&1; then
        K_HOST_SHA=$(sha256sum "$KERNEL_IMAGE" | awk '{print $1}')
    else
        K_HOST_SHA=$(shasum -a 256 "$KERNEL_IMAGE" | awk '{print $1}')
    fi
    K_MAGIC=$(head -c 2 "$KERNEL_IMAGE" 2>/dev/null)
    K_RELEASE=$(strings "$KERNEL_IMAGE" 2>/dev/null | grep -m1 "Linux version " | sed 's/.*Linux version \([^ ]*\).*/\1/')
    K_MODE="${KERNEL_DEPLOY_MODE:-default}"
    K_EXTRA=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("kernel", {}).get("cmdline_extra", ""))' ./config/gtk_stack.json 2>/dev/null)
    K_EXTRA="${K_EXTRA:-msm.context_keepalive=1 panic=30}"
    # KERNEL_CONTEXT_KEEPALIVE=0 means what it meant on GRUB again: the token leaves the entry.
    [ "${KERNEL_CONTEXT_KEEPALIVE:-0}" = "1" ] || K_EXTRA=$(printf '%s' "$K_EXTRA" | sed 's/msm\.context_keepalive=1 *//')
    K_BLS_STOP=""
    if [ "$K_MAGIC" != "MZ" ]; then
        K_BLS_STOP="is not a raw PE Image: OpenABL does not boot a boot.img (mint with FORGE_KERNEL_BASEDATE=20261101)"
    elif [ -z "$K_RELEASE" ]; then
        K_BLS_STOP="has no 'Linux version' string"
    fi
    if [ -n "$K_BLS_STOP" ]; then
        say "${Y}[ETK]${N} Custom kernel deploy REFUSED (OpenABL): $(basename "$KERNEL_IMAGE") $K_BLS_STOP. /flash untouched."
    else
        # The same two guards as the other chains. Here a withheld deploy still stages
        # everything; only the default stays on stock.
        if [ "$K_MODE" = "default" ]; then
            if ! ssh $RIG_SSH "tr '\0' '\n' < /sys/firmware/devicetree/base/compatible 2>/dev/null | grep -q rpflip2" 2>/dev/null; then
                echo "    [GUARD] default mode is Flip-2-only (the only verified device); this rig is not a Flip 2 -> staged, default stays stock."
                K_MODE="test"
            elif ! ssh $RIG_SSH "[ -d /usr/lib/modules/$K_RELEASE ]" 2>/dev/null; then
                K_RIG_MODS=$(ssh $RIG_SSH "ls /usr/lib/modules 2>/dev/null | tr '\n' ' '" 2>/dev/null)
                echo "    [GUARD] kernel release '$K_RELEASE' has NO matching module tree on the rig (installed: ${K_RIG_MODS:-none}) -> staged, default stays stock: it would boot to a module-less system."
                K_MODE="test"
            fi
        fi
        scp -q "$KERNEL_IMAGE" "$RIG_SSH:/storage/rocknix-gtk.KERNEL.staging" 2>/dev/null
        K_OUT=$(ssh $RIG_SSH "HOST_SHA='$K_HOST_SHA' K_RELEASE='$K_RELEASE' K_MODE='$K_MODE' K_NAME='$(basename "$KERNEL_IMAGE")' K_EXTRA='$K_EXTRA' ETK_ROOT='$ETK_ROOT' sh -s" 2>&1 << 'KERNELBLSREMOTE'
HEAL="${HEAL:-/storage/rocknix-gtk/heal}"
STAGING="${STAGING:-/storage/rocknix-gtk.KERNEL.staging}"
S=$(sha256sum "$STAGING" 2>/dev/null | cut -d' ' -f1)
[ "$S" = "$HOST_SHA" ] || { rm -f "$STAGING"; echo "BLS_DEPLOY_FAIL staging sha mismatch ($S)"; exit 1; }
[ "$(head -c 2 "$STAGING")" = MZ ] || { rm -f "$STAGING"; echo "BLS_DEPLOY_FAIL staged file is not a PE image"; exit 1; }
# The bundle is what osguard replays, so it is written whole before /flash is touched.
mkdir -p "$HEAL" || { echo "BLS_DEPLOY_FAIL cannot create $HEAL"; exit 1; }
mv "$STAGING" "$HEAL/KERNEL.staged"
printf '%s\n' "$HOST_SHA"  > "$HEAL/KERNEL.staged.sha256"
printf '%s\n' "$K_RELEASE" > "$HEAL/KERNEL.staged.release"
printf '%s\n' "$K_NAME"    > "$HEAL/KERNEL.staged.name"
printf '%s\n' "$K_EXTRA"   > "$HEAL/cmdline_extra"
printf '%s\n' "$K_MODE"    > "$HEAL/mode"
printf 'bls\n'             > "$HEAL/chain"
rm -f "$HEAL/grub.block" "$HEAL/grub.block.stockdtb" "$HEAL/DTB.staged" "$HEAL/DTB.staged.sha256" "$HEAL/DTB.base.sha256"
sh "$ETK_ROOT/bin/bls_deploy.sh"
KERNELBLSREMOTE
)
        K_LAST=$(printf '%s\n' "$K_OUT" | tail -n1)
        case "$K_LAST" in
        BLS_DEPLOY_OK*)
            K_WROTE=$(printf '%s' "$K_LAST" | sed -n 's/.* wrote=\([^ ]*\).*/\1/p')
            K_DFLT=$(printf '%s' "$K_LAST" | sed -n 's/.* default=\([^ ]*\).*/\1/p')
            K_DTBV=$(printf '%s' "$K_LAST" | sed -n 's/.* dtb=\([^ ]*\).*/\1/p')
            if [ "$K_WROTE" = "none" ]; then
                say "${G}[ETK]${N} Custom kernel $(basename "$KERNEL_IMAGE") already in place on /flash; default entry ${K_DFLT}."
            else
                say "${G}[ETK]${N} Custom kernel $(basename "$KERNEL_IMAGE") -> /flash/KERNEL.gtk + etk-gtk.conf (sha-verified read-back, wrote ${K_WROTE}); default entry ${K_DFLT}. COLD boot on-device."
            fi
            case "$K_DFLT" in etk-stock.conf) say "${Y}[ETK]${N} Default stays on stock (mode=test or a [GUARD] above). The GTK entry can be picked from the Vol-Down menu. Set KERNEL_DEPLOY_MODE=default (and clear the guard) to boot it by default." ;; esac
            say "${C}[INFO] OpenABL boot chain: stock stays in /flash/KERNEL and its own entry. A load failure falls through to it; Vol-Down at power-on picks any entry. A ROCKNIX update leaves the kit's files alone; osguard re-renders them.${N}"
            case "$K_DTBV" in
                mic)     say "${G}[ETK]${N} Flip 2 kit DTB derived from this OS's own tree (internal mic widget). Mic binds at STEP 6.76 after the cold boot." ;;
                # bin/etk_dtb_mic.py NATIVE: the OS's own tree already carries the mic (20261202+)
                "stock(already-patched)"|"stock(stock-dt-already-has-widgets)"|"stock(stock-dt-already-routes-internal-mic)")
                         say "${C}[INFO] Flip 2 kit DTB: this OS's own tree already carries the internal mic (${K_DTBV}); the GTK entry boots it as shipped. STEP 6.76 checks the UCM half.${N}" ;;
                stock*)  say "${Y}[WARN] Flip 2 kit DTB: the GTK entry uses the stock tree, ${K_DTBV}: the internal mic stays off.${N}" ;;
                *)       say "${C}[INFO] Flip 2 kit DTB: ${K_DTBV}.${N}" ;;
            esac
            gtk_identity_line ;;
        *)
            say "${Y}[ETK]${N} Custom kernel deploy FAILED (OpenABL): $(printf '%s\n' "$K_OUT" | grep -m1 BLS_DEPLOY_FAIL || printf '%s\n' "$K_OUT" | tail -1)" ;;
        esac
    fi
elif [ -n "${KERNEL_IMAGE:-}" ] && [ -f "${KERNEL_IMAGE:-}" ] && [ "$K_CHAIN" = "abl" ]; then
    # ==========================================================
    # ABL-ERA KERNEL DEPLOY (ROCKNIX 20261001+) — the slot replaces the menu
    # ==========================================================
    # KERNEL_IMAGE must be a parity-gated GTK boot.img (rocknix-gtk build_72.sh
    # with BASEDATE>=20261001: pack_bootimg.sh + bootimg_parity.py — same
    # header/DTB set/order as the stock KERNEL, cmdline = stock + the ETK
    # params). The keepalive and panic=30 are MINT-time here, not install-time:
    # KERNEL_CONTEXT_KEEPALIVE=1 therefore REQUIRES the baked cmdline to carry
    # it (a boot.img without it would lose anti-lock net #2 silently).
    # FALLBACK CONTRACT: the first deploy parks the OS's own boot.img as
    # /flash/KERNEL.etk-stock and proves it stock — against the OS's KERNEL.md5
    # OR the official stock sha pinned per release in gtk_stack.json
    # (kernel.stock_os_sha256). The pin is load-bearing: the ROCKNIX in-place
    # updater checks its payload with the .md5 files but never writes them to
    # /flash, so after an OTA KERNEL.md5 still names the PREVIOUS kernel (car8,
    # 20260901 -> 20261001, 2026-10-09). A slot that is neither, with no parked
    # copy, is REFUSED. A parked copy that is not a boot.img is a GRUB-era
    # leftover (the 20260901 raw Image) — never a fallback the ABL can boot —
    # so it is replaced by the slot's proven stock, under the same proof. There is no
    # grub pick: recovery is uninstall.sh (restores the parked stock), or the
    # card in a PC (`cp KERNEL.etk-stock KERNEL`). KERNEL_DEPLOY_MODE=test
    # keeps the cold-boot gate's meaning — stage the heal bundle, leave the
    # slot alone (nothing in the ABL boots a second file). The OS updater
    # writes its new boot.img over /flash/KERNEL (init's IMAGE_KERNEL defaults
    # to KERNEL under ABL) — a silent revert to stock, never a brick; osguard's
    # ABL check names it and the fix is a re-run of this installer.
    # Kit DTB deltas (mic, USB-C VBUS) are NOT applied here: the DTBs ride
    # inside the boot.img and get spliced at mint (follow-up), so the Visionox
    # 12GB unit boots its own stock DTB from the set — no black-screen path.
    # Harness: tools/test_kernel_abl.sh (extracts KERNELABLREMOTE).
    if command -v sha256sum >/dev/null 2>&1; then
        K_HOST_SHA=$(sha256sum "$KERNEL_IMAGE" | awk '{print $1}')
    else
        K_HOST_SHA=$(shasum -a 256 "$KERNEL_IMAGE" | awk '{print $1}')
    fi
    # Header + payload facts, read on the host (the Image is gzip'd inside the
    # boot.img, so `strings` sees no "Linux version" — decompress to find it).
    K_INFO=$(python3 -I - "$KERNEL_IMAGE" <<'PY'
import struct, sys, zlib
d = open(sys.argv[1], 'rb').read()
ok = d[:8] == b'ANDROID!'
print('magic=' + ('ok' if ok else 'bad'))
if not ok: sys.exit(0)
f = struct.unpack_from('<8s10I16s512s32s1024s', d, 0)
ksz, ps = f[1], f[8]
print('cmdline=' + f[12].rstrip(b'\0').decode(errors='replace'))
try:
    z = zlib.decompressobj(31); img = z.decompress(d[ps:ps + ksz]); tail = z.unused_data
except zlib.error:
    print('linux='); print('dtbs=0'); sys.exit(0)
lv = img.find(b'Linux version ')
print('linux=' + (img[lv:img.index(b'\n', lv)].decode(errors='replace') if lv >= 0 else ''))
n, p, kit = 0, 0, []
sys.path.insert(0, './bin')
try:
    import etk_dtb_mic as splicer
except Exception:
    splicer = None
while p + 8 <= len(tail):
    m, t = struct.unpack_from('>II', tail, p)
    if m != 0xd00dfeed or t < 40 or p + t > len(tail): break
    blob = tail[p:p + t]
    if b'Retroid Pocket Flip2' in blob and splicer is not None:
        # which Flip 2 DTBs in this boot.img carry the kit splice (mic) -- baked at mint
        model = 'Flip2 Visionox' if b'Retroid Pocket Flip2 Visionox\0' in blob else 'Flip2'
        try:
            _h, _sb, _st, toks = splicer.parse(blob)
            props = splicer.sound_props(toks)
            kit.append(f"{model}={'mic' if (props is not None and splicer.is_patched(props)) else 'stock'}")
        except Exception as e:
            kit.append(f'{model}=unreadable')
    n += 1; p += t
print(f'dtbs={n}')
print('kitdtb=' + ' '.join(kit))
PY
)
    K_MAGIC=$(printf '%s\n' "$K_INFO" | sed -n 's/^magic=//p')
    K_BAKED=$(printf '%s\n' "$K_INFO" | sed -n 's/^cmdline=//p')
    K_DTBS=$(printf '%s\n' "$K_INFO" | sed -n 's/^dtbs=//p')
    K_RELEASE=$(printf '%s\n' "$K_INFO" | sed -n 's/^linux=//p' | sed 's/^Linux version \([^ ]*\).*/\1/')
    K_KITDTB=$(printf '%s\n' "$K_INFO" | sed -n 's/^kitdtb=//p')
    K_MODE="${KERNEL_DEPLOY_MODE:-default}"
    K_ABL_STOP=""
    if [ "$(head -c 2 "$KERNEL_IMAGE" 2>/dev/null)" = "MZ" ]; then
        K_ABL_STOP="is a raw PE Image for ROCKNIX 20261101+ and this rig is still on the ROCKNIX-ABL chain: update ROCKNIX first, then re-run"
    elif [ "$K_MAGIC" != "ok" ]; then
        K_ABL_STOP="is not an Android boot.img — the ABL boots nothing else (mint with FORGE_KERNEL_BASEDATE=20261001)"
    elif [ "${K_DTBS:-0}" != "9" ]; then
        K_ABL_STOP="carries ${K_DTBS:-0} DTBs; the SM8250 stock set is 9 (the ABL picks this unit's board DTB out of that set)"
    elif [ "${KERNEL_CONTEXT_KEEPALIVE:-0}" = "1" ] && ! printf '%s' "$K_BAKED" | grep -q 'msm.context_keepalive=1'; then
        K_ABL_STOP="has no msm.context_keepalive=1 in its baked cmdline and the ABL appends nothing — anti-lock net #2 would be lost silently; mint with the keepalive baked (cmdline: $K_BAKED)"
    elif [ -z "$K_RELEASE" ]; then
        K_ABL_STOP="has no 'Linux version' string in its gzip'd Image"
    fi
    if [ -n "$K_ABL_STOP" ]; then
        say "${Y}[ETK]${N} Custom kernel deploy REFUSED (ABL): $(basename "$KERNEL_IMAGE") $K_ABL_STOP. Slot untouched."
    else
        if [ "${KERNEL_CONTEXT_KEEPALIVE:-0}" != "1" ] && printf '%s' "$K_BAKED" | grep -q 'msm.context_keepalive=1'; then
            say "${C}[INFO] KERNEL_CONTEXT_KEEPALIVE=0, but the keepalive is BAKED into this boot.img (mint-time under ABL) — it stays on.${N}"
        fi
        # AUTO-BOOT SAFETY GUARDS — the same two as the GRUB branch. Under ABL a
        # withheld deploy means: heal bundle staged, slot untouched.
        if [ "$K_MODE" = "default" ]; then
            if ! ssh $RIG_SSH "tr '\0' '\n' < /sys/firmware/devicetree/base/compatible 2>/dev/null | grep -q rpflip2" 2>/dev/null; then
                echo "    [GUARD] default mode is Flip-2-only (the only verified device); this rig is not a Flip 2 -> slot untouched, bundle staged."
                K_MODE="test"
            elif ! ssh $RIG_SSH "[ -d /usr/lib/modules/$K_RELEASE ]" 2>/dev/null; then
                K_RIG_MODS=$(ssh $RIG_SSH "ls /usr/lib/modules 2>/dev/null | tr '\n' ' '" 2>/dev/null)
                echo "    [GUARD] kernel release '$K_RELEASE' has NO matching module tree on the rig (installed: ${K_RIG_MODS:-none}) -> slot untouched, bundle staged: the ABL would boot it to a module-less system."
                K_MODE="test"
            fi
        fi
        K_RIG_SHA=$(ssh $RIG_SSH "sha256sum /flash/KERNEL 2>/dev/null | cut -d' ' -f1" 2>/dev/null)
        K_STOCK_SHAS=$(python3 -I -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1])).get("kernel", {}).get("stock_os_sha256", {}).values()))' ./config/gtk_stack.json 2>/dev/null)
        scp -q "$KERNEL_IMAGE" "$RIG_SSH:/storage/rocknix-gtk.KERNEL.staging" 2>/dev/null
        K_OUT=$(ssh $RIG_SSH "HOST_SHA='$K_HOST_SHA' K_RELEASE='$K_RELEASE' K_MODE='$K_MODE' STOCK_SHAS='$K_STOCK_SHAS' FLASH='/flash' HEAL='/storage/rocknix-gtk/heal' sh -s" 2>&1 << 'KERNELABLREMOTE'
set -e
STAGING="${STAGING:-/storage/rocknix-gtk.KERNEL.staging}"
ro() { mount -o remount,ro "$FLASH" 2>/dev/null || true; }
fail() { echo "KERNEL_FAIL $*"; rm -f "$FLASH/KERNEL.new"; ro; exit 1; }
# CARD GUARD (v0.10.0 card walk, car12, 2026-10-23). A unit booted from the GTK card
# image already runs THIS kernel, RELABELLED by the image lane to the card's own
# partitions (boot=LABEL=ROCKNIX-GTK disk=LABEL=GTKSTOR); the host's artifact is the
# un-relabelled one and names ROCKNIX/STORAGE. Its sha never matches the slot, so
# without this the body below would park, rewrite the lane-seeded heal bundle and put
# the ROCKNIX/STORAGE kernel into the card's slot -- and the next card boot would mount
# an internal ROCKNIX's partitions (split-brain) or find no root at all. The live
# cmdline is the card's signature (the ABL appends nothing: it IS the slot's cmdline).
# Leave slot and heal bundle as the lane seeded them; the rest of the kit installs on
# top (mic UCM, heals, battery guard, Pitlink). Harness: tools/test_kernel_abl.sh.
PROC="${PROC:-/proc}"
LIVE_DISK=$(tr ' ' '\n' < "$PROC/cmdline" 2>/dev/null | sed -n 's/^disk=LABEL=//p' | head -n1)
if [ -n "$LIVE_DISK" ] && [ "$LIVE_DISK" != "STORAGE" ]; then
    rm -f "$STAGING"
    echo "KERNEL_OK chain=abl slot=untouched reason=card-labels live_disk=$LIVE_DISK slot_sha=$(sha256sum "$FLASH/KERNEL" 2>/dev/null | cut -d' ' -f1) stock=$([ -f "$FLASH/KERNEL.etk-stock" ] && echo kept || echo none) heal=$([ -f "$HEAL/KERNEL.staged.sha256" ] && echo seeded || echo absent)"
    exit 0
fi
S=$(sha256sum "$STAGING" 2>/dev/null | cut -d' ' -f1)
[ "$S" = "$HOST_SHA" ] || { rm -f "$STAGING"; echo "KERNEL_FAIL staging sha mismatch ($S)"; exit 1; }
[ "$(head -c 8 "$STAGING")" = "ANDROID!" ] || { rm -f "$STAGING"; echo "KERNEL_FAIL staged file is not a boot.img"; exit 1; }
[ -d "$FLASH/EFI" ] && { rm -f "$STAGING"; echo "KERNEL_FAIL GRUB is present on $FLASH -- not an ABL unit"; exit 1; }
[ "$(head -c 8 "$FLASH/KERNEL")" = "ANDROID!" ] || { rm -f "$STAGING"; echo "KERNEL_FAIL $FLASH/KERNEL is not a boot.img -- not an ABL unit"; exit 1; }
# OSGUARD HEAL BUNDLE first: osguard's ABL check judges the slot against it;
# chain=abl tells osguard the GRUB phases have no object on this unit.
mkdir -p "$HEAL"
mv "$STAGING" "$HEAL/KERNEL.staged"
printf '%s\n' "$HOST_SHA"  > "$HEAL/KERNEL.staged.sha256"
printf '%s\n' "$K_RELEASE" > "$HEAL/KERNEL.staged.release"
printf '%s\n' "$K_MODE"    > "$HEAL/mode"
printf 'abl\n'             > "$HEAL/chain"
rm -f "$HEAL/grub.block" "$HEAL/grub.block.stockdtb" "$HEAL/DTB.staged" "$HEAL/DTB.staged.sha256" "$HEAL/DTB.base.sha256"
OSMD5=$(cut -d' ' -f1 "$FLASH/KERNEL.md5" 2>/dev/null)
stock_proof() {   # $1 file -> md5 | pinned | "" (the OS's KERNEL.md5, or an official sha pinned in gtk_stack.json)
    [ -n "$OSMD5" ] && [ "$(md5sum "$1" | cut -d' ' -f1)" = "$OSMD5" ] && { echo md5; return; }
    _h=$(sha256sum "$1" | cut -d' ' -f1)
    for _p in $STOCK_SHAS; do [ "$_h" = "$_p" ] && { echo pinned; return; }; done
    return 0   # no proof = empty output; never a nonzero status (set -e: PROOF=$(...) would abort)
}
PARK=0   # 1 = no usable parked copy: none, or a GRUB-era raw Image that the ABL cannot boot
[ -f "$FLASH/KERNEL.etk-stock" ] || PARK=1
[ "$PARK" = 0 ] && [ "$(head -c 8 "$FLASH/KERNEL.etk-stock" | tr -d '\000')" != "ANDROID!" ] && PARK=1
if [ "$K_MODE" != "default" ]; then
    echo "KERNEL_OK chain=abl slot=untouched slot_sha=$(sha256sum "$FLASH/KERNEL" | cut -d' ' -f1) stock=$([ -f "$FLASH/KERNEL.etk-stock" ] && { [ "$PARK" = 1 ] && echo grub-era || echo kept; } || echo none) pristine=n/a keepalive=n/a"
    exit 0
fi
NEED=$(( $(wc -c < "$HEAL/KERNEL.staged") / 1024 ))
[ "$PARK" = 1 ] && NEED=$(( NEED + $(wc -c < "$FLASH/KERNEL") / 1024 ))
FREE=$(df -k "$FLASH" | tail -n1 | awk '{print $4}')
[ "$FREE" -gt $(( NEED + 2048 )) ] || { echo "KERNEL_FAIL $FLASH has ${FREE} kB free, need ${NEED} kB + margin"; exit 1; }
mount -o remount,rw "$FLASH" || { echo "KERNEL_FAIL cannot remount $FLASH rw"; exit 1; }
if [ "$PARK" = 1 ]; then
    # Pristine-stock snapshot: taken once, proven stock (KERNEL.md5, or the
    # pinned official sha when an in-place OTA left KERNEL.md5 stale).
    CUR=$(md5sum "$FLASH/KERNEL" | cut -d' ' -f1)
    PROOF=$(stock_proof "$FLASH/KERNEL")
    if [ -z "$PROOF" ] && { [ -n "$OSMD5" ] || [ -n "$STOCK_SHAS" ]; }; then
        fail "no fallback copy exists and $FLASH/KERNEL ($CUR) is not the OS kernel per KERNEL.md5 (${OSMD5:-none}) nor a pinned official stock boot.img -- put stock back by hand before deploying"
    fi
    PARKED=new
    if [ -f "$FLASH/KERNEL.etk-stock" ]; then PARKED=replaced-grub-era; rm -f "$FLASH/KERNEL.etk-stock"; fi
    cp "$FLASH/KERNEL" "$FLASH/KERNEL.etk-stock" || fail "cannot park the stock kernel"
    sync
    [ "$(md5sum "$FLASH/KERNEL.etk-stock" | cut -d' ' -f1)" = "$CUR" ] || { rm -f "$FLASH/KERNEL.etk-stock"; fail "fallback copy read-back mismatch"; }
else
    PARKED=kept
fi
STOCKMD5=$(md5sum "$FLASH/KERNEL.etk-stock" | cut -d' ' -f1)
if [ "$(sha256sum "$FLASH/KERNEL" | cut -d' ' -f1)" = "$HOST_SHA" ]; then
    F="$HOST_SHA"; WROTE=already
else
    cp "$HEAL/KERNEL.staged" "$FLASH/KERNEL.new" || fail "cannot write $FLASH/KERNEL.new"
    sync
    [ "$(sha256sum "$FLASH/KERNEL.new" | cut -d' ' -f1)" = "$HOST_SHA" ] || fail "flash write read-back mismatch"
    mv -f "$FLASH/KERNEL.new" "$FLASH/KERNEL" || fail "cannot move the boot.img into the slot"
    sync
    F=$(sha256sum "$FLASH/KERNEL" | cut -d' ' -f1)
    [ "$F" = "$HOST_SHA" ] || fail "slot read-back mismatch ($F) -- recover with uninstall.sh, or card in a PC: cp KERNEL.etk-stock KERNEL"
    WROTE=written
fi
ro
echo "KERNEL_OK chain=abl slot=$WROTE slot_sha=$F stock=$PARKED stock_md5=$STOCKMD5 os_md5=${OSMD5:-none} pristine=$([ -n "$(stock_proof "$FLASH/KERNEL.etk-stock")" ] && echo yes || echo UNPROVEN) keepalive=$(dd if="$FLASH/KERNEL" bs=1 skip=64 count=512 2>/dev/null | tr -d '\000' | grep -q 'msm.context_keepalive=1' && echo on || echo off) proof=$(stock_proof "$FLASH/KERNEL.etk-stock" | sed 's/^$/none/')"
KERNELABLREMOTE
)
        if echo "$K_OUT" | grep -q KERNEL_OK; then
            K_SLOT=$(echo "$K_OUT" | sed -n 's/.* slot=\([^ ]*\).*/\1/p')
            K_STK=$(echo "$K_OUT" | sed -n 's/.* stock=\([^ ]*\).*/\1/p')
            K_PRI=$(echo "$K_OUT" | sed -n 's/.* pristine=\([^ ]*\).*/\1/p')
            K_PROOF=$(echo "$K_OUT" | sed -n 's/.* proof=\([^ ]*\).*/\1/p')
            K_KA=$(echo "$K_OUT" | sed -n 's/.* keepalive=\([^ ]*\).*/\1/p')
            K_WHY=$(echo "$K_OUT" | sed -n 's/.* reason=\([^ ]*\).*/\1/p')
            K_LDISK=$(echo "$K_OUT" | sed -n 's/.* live_disk=\([^ ]*\).*/\1/p')
            case "$K_SLOT:$K_WHY" in
                untouched:card-labels) say "${G}[ETK]${N} Custom kernel: this unit booted from the GTK CARD IMAGE (live disk label ${K_LDISK}) -- the ABL slot already carries $(basename "$KERNEL_IMAGE") relabelled for the card, stock parked beside it. Slot and heal bundle left as the card lane seeded them; the kit installs on top." ;;
                untouched:*) say "${Y}[ETK]${N} Custom kernel $(basename "$KERNEL_IMAGE") STAGED only (mode=test or a [GUARD] above): the ABL slot /flash/KERNEL still holds its current boot.img. Set KERNEL_DEPLOY_MODE=default (and clear the guard) to deploy." ;;
                already:*) say "${G}[ETK]${N} Custom kernel $(basename "$KERNEL_IMAGE") already in the ABL slot /flash/KERNEL (keepalive=${K_KA:-?}); stock parked as KERNEL.etk-stock (${K_STK}, pristine=${K_PRI}, proof=${K_PROOF:-?})." ;;
                *)         say "${G}[ETK]${N} Custom kernel $(basename "$KERNEL_IMAGE") -> ABL slot /flash/KERNEL (sha-verified read-back, keepalive=${K_KA:-?}); stock parked as KERNEL.etk-stock (${K_STK}, pristine=${K_PRI}, proof=${K_PROOF:-?}). COLD boot on-device." ;;
            esac
            case "$K_SLOT" in untouched) ;; *)
                say "${C}[INFO] ABL boot chain: no menu, no grub pick. Fallback = ./uninstall.sh (restores the parked stock), or the card in a PC: cp KERNEL.etk-stock KERNEL. An OS update silently puts stock back in the slot; osguard names it, this installer restores it.${N}"
                [ "$K_PRI" = "yes" ] || say "${Y}[WARN] The parked KERNEL.etk-stock is not proven stock (neither this OS's KERNEL.md5 nor a pinned official sha in gtk_stack.json) — the fallback is whatever was in the slot.${N}"
                [ "$K_STK" = "replaced-grub-era" ] && say "${C}[INFO] A GRUB-era KERNEL.etk-stock (raw Image, unbootable under ABL) was replaced by this OS's proven stock boot.img.${N}" ;;
            esac
            # Kit DTB verdict under ABL: baked at MINT (rocknix-gtk pack_bootimg.sh +
            # etk_dtb_mic.py), read back here from the image's own Flip 2 DTBs. The
            # UCM half (STEP 6.76) binds after the cold boot on the booted DT's widget.
            case "$K_KITDTB" in
                *"=mic"*) say "${G}[ETK]${N} Flip 2 kit DTB baked at mint: ${K_KITDTB} (internal mic widget; USB-C VBUS is upstream on this OS). Mic binds at STEP 6.76 after the cold boot." ;;
                *"=stock"*) say "${Y}[WARN] Flip 2 kit DTB NOT in this boot.img (${K_KITDTB}): the internal mic stays off on the ABL stack. Mint with ETK_KIT_DTB=1 (lane_kernel.sh stages the splicer).${N}" ;;
                *) say "${C}[INFO] Flip 2 kit DTB: no verdict (${K_KITDTB:-no Flip 2 DTB found / splicer unreadable}).${N}" ;;
            esac
            gtk_identity_line
        else
            say "${Y}[ETK]${N} Custom kernel deploy FAILED (ABL): $(echo "$K_OUT" | grep -m1 KERNEL_FAIL || echo "$K_OUT" | tail -1)"
        fi
    fi
elif [ -n "${KERNEL_IMAGE:-}" ] && [ -f "${KERNEL_IMAGE:-}" ] && [ "$K_CHAIN" != "grub" ]; then
    # 0.10.0 (RC audit 2026-10-22): the GRUB deploy below writes /flash/KERNEL.gtktest
    # and grub entries. On a unit whose chain could not be read ('unknown': the probe
    # failed, or /flash holds neither a GRUB menu nor an ABL boot.img) that is a kernel
    # nothing boots and a grub.cfg loop over files that do not exist -- reported as
    # "deployed". Refuse with the reason instead; ABL and OpenABL are the branches above.
    say "${Y}[ETK]${N} Custom kernel deploy SKIPPED: boot chain read as '${K_CHAIN}' (no GRUB menu and no ABL boot.img at /flash/KERNEL) -- nothing written. Check the ssh link and /flash, then re-run."
elif [ -n "${KERNEL_IMAGE:-}" ] && [ -f "${KERNEL_IMAGE:-}" ]; then
    # portable host sha256 (Linux sha256sum | macOS shasum)
    if command -v sha256sum >/dev/null 2>&1; then
        K_HOST_SHA=$(sha256sum "$KERNEL_IMAGE" | awk '{print $1}')
    else
        K_HOST_SHA=$(shasum -a 256 "$KERNEL_IMAGE" | awk '{print $1}')
    fi
    # Build the TEST entry cmdline (verbose console for forensics; + parity token).
    # Two GTK cmdlines: the QUIET primary ("ROCKNIX-GTK for Flip 2", the default
    # boot) and the VERBOSE diagnostic twin (loglevel=7 console — the proven
    # cmdline, one grub-pick away). 'quiet loglevel=3' only quiets the console —
    # NO video= change (the DSI black-screen risk is stale-grub, not quiet).
    # Validate the quiet boot on a COLD boot; verbose + stock are the fallbacks.
    # 'gpt' mirrors the 20260901 stock cmdline (ROCKNIX 08780192): the KERNEL's
    # own force-GPT param — scan the backup GPT when the primary is corrupt
    # (RP Mini V2 recovery-image fallout). Inert on a healthy disk and on 7.1.2;
    # mirrored unconditionally so the entries match stock on both OS versions.
    K_CMDLINE="boot=LABEL=ROCKNIX disk=LABEL=STORAGE grub_portable rootwait console=tty0 loglevel=7 panic=30 gpt"
    K_CMDLINE_QUIET="boot=LABEL=ROCKNIX disk=LABEL=STORAGE grub_portable rootwait console=tty0 quiet loglevel=3 panic=30 gpt"
    if [ "${KERNEL_CONTEXT_KEEPALIVE:-0}" = "1" ]; then
        K_CMDLINE="$K_CMDLINE msm.context_keepalive=1"
        K_CMDLINE_QUIET="$K_CMDLINE_QUIET msm.context_keepalive=1"
    fi
    K_FLIP2_DTB="/boot/grub/sm8250-retroidpocket-flip2.dtb"
    # Default-mode-by-default (0.9.0): pointing KERNEL_IMAGE at a built kernel IS
    # the intent to boot it (§2.1 client orientation — expertise ships as the
    # default). Legacy configs that omit the knob get the intent-honoring default;
    # "test" stays the explicit opt-in for an unvalidated kernel. The guards below
    # keep default-by-default SAFE.
    K_MODE="${KERNEL_DEPLOY_MODE:-default}"
    # Kernel release string baked in the Image ("Linux version 7.2.0 ...") — the
    # osguard heal bundle keys Phase B replay on it matching the SYSTEM, AND the
    # module-tree guard below matches it against the target OS.
    K_RELEASE=$(strings "$KERNEL_IMAGE" 2>/dev/null | grep -m1 "Linux version " | sed 's/.*Linux version \([^ ]*\).*/\1/')
    # AUTO-BOOT SAFETY GUARDS (default mode only). Auto-booting the GTK kernel is
    # withheld — downgraded to TEST so stock stays the default and the GTK entry
    # is one grub-pick away — unless BOTH hold:
    #   (a) DEVICE: this is the verified Flip 2. The GTK Image carries the Flip 2
    #       DTB and is verified only here; other SD865 devices (RP5 / Mini / Thor)
    #       share 'sm8250' but not 'rpflip2'. Guard on the DT compatible.
    #   (b) MODULE TREE: the target OS carries /usr/lib/modules/<K_RELEASE>. A
    #       kernel whose module tree is absent boots to a module-less system — no
    #       GPU / wifi / input (the 2026-08-01 frankenboot class). This is the
    #       guard that makes default-by-default safe: a stale KERNEL_IMAGE left
    #       pointing at last month's build after an OS bump can never AUTO-boot;
    #       the operator picks it deliberately, or repoints/updates and reinstalls.
    # Mirrors the self-update path, where osguard gates activation on the same
    # release==module-tree match (bin/kernel_stage.sh / bin/osguard.sh Phase B).
    if [ "$K_MODE" = "default" ]; then
        if ! ssh $RIG_SSH "tr '\0' '\n' < /sys/firmware/devicetree/base/compatible 2>/dev/null | grep -q rpflip2" 2>/dev/null; then
            echo "    [GUARD] default mode is Flip-2-only (the only verified device); this rig is not a Flip 2 -> TEST mode (stock stays default; GTK kernel one grub-pick away)."
            K_MODE="test"
        elif [ -z "$K_RELEASE" ] || ! ssh $RIG_SSH "[ -d /usr/lib/modules/$K_RELEASE ]" 2>/dev/null; then
            K_RIG_MODS=$(ssh $RIG_SSH "ls /usr/lib/modules 2>/dev/null | tr '\n' ' '" 2>/dev/null)
            echo "    [GUARD] kernel release '${K_RELEASE:-?}' has NO matching module tree on the rig (installed: ${K_RIG_MODS:-none}) -> TEST mode: auto-booting it would load ZERO modules. Update the OS to the build this kernel targets, or point KERNEL_IMAGE at an Image built for the rig's module tree, then reinstall."
            K_MODE="test"
        fi
    fi
    # Skip re-staging if the rig already carries this exact Image (idempotent).
    K_RIG_SHA=$(ssh $RIG_SSH "sha256sum /flash/KERNEL.gtktest 2>/dev/null | cut -d' ' -f1" 2>/dev/null)
    scp -q "$KERNEL_IMAGE" "$RIG_SSH:/storage/rocknix-gtk.KERNEL.staging" 2>/dev/null
    K_OUT=$(ssh $RIG_SSH "HOST_SHA='$K_HOST_SHA' K_CMDLINE='$K_CMDLINE' K_CMDLINE_QUIET='$K_CMDLINE_QUIET' FLIP2_DTB='$K_FLIP2_DTB' K_MODE='$K_MODE' K_RELEASE='$K_RELEASE' ETK_INTERNAL_MIC='${ETK_INTERNAL_MIC:-1}' ETK_ROOT='$ETK_ROOT' sh -s" 2>&1 << 'KERNELREMOTE'
set -e
S=$(sha256sum /storage/rocknix-gtk.KERNEL.staging 2>/dev/null | cut -d' ' -f1)
[ "$S" = "$HOST_SHA" ] || { echo "KERNEL_FAIL staging sha mismatch ($S)"; rm -f /storage/rocknix-gtk.KERNEL.staging; exit 1; }
mount -o remount,rw /flash
cp /storage/rocknix-gtk.KERNEL.staging /flash/KERNEL.gtktest
sync
F=$(sha256sum /flash/KERNEL.gtktest | cut -d' ' -f1)
[ "$F" = "$HOST_SHA" ] || { echo "KERNEL_FAIL flash sha mismatch ($F)"; mount -o remount,ro /flash || true; exit 1; }
# OSGUARD HEAL BUNDLE (STEP 6.45's replay inputs): keep the verified staged
# Image + its sha/release/mode so bin/osguard.sh can re-activate the GTK
# kernel after a ROCKNIX in-place update clobbers the /flash slots and grub
# (the 2026-08-01 frankenboot). install.sh RENDERS here; osguard only REPLAYS.
mkdir -p /storage/rocknix-gtk/heal
mv /storage/rocknix-gtk.KERNEL.staging /storage/rocknix-gtk/heal/KERNEL.staged
printf '%s\n' "$HOST_SHA"  > /storage/rocknix-gtk/heal/KERNEL.staged.sha256
printf '%s\n' "$K_RELEASE" > /storage/rocknix-gtk/heal/KERNEL.staged.release
printf '%s\n' "$K_MODE"    > /storage/rocknix-gtk/heal/mode
# Pristine-stock snapshot: taken once, while install.sh has never written
# /flash/KERNEL, so on a virgin rig this IS the OS-shipped kernel. The managed
# fallback entry boots it with the verbose forensic console.
[ -f /flash/KERNEL.etk-stock ] || cp /flash/KERNEL /flash/KERNEL.etk-stock
# FLIP 2 KIT DTB. bin/etk_dtb_mic.py derives a kit DTB from THIS OS's stock
# Flip 2 DTB with two independent deltas (byte-verified; each refuses anything
# it is unsure of and stands down on its own):
#   mic  (ETK_INTERNAL_MIC, default 1 -> else --no-mic): the built-in WCD938x
#        DMIC the stock DT never powers — two /sound properties.
#   vbus (always): the USB-C connector's vbus-supply. Mainline 7.2 moved the
#        PM8150B VBUS supply onto the connector node and the 20260901 Flip 2 DT
#        wires it NOWHERE, so the Type-C driver toggles a dummy regulator: no
#        5 V out, no DP/HDMI adapter, no bus-powered USB (2026-09-30). Stands
#        down once the stock DT wires it (ROCKNIX 1dc63e1531).
# The GTK UFS entries boot the kit slot ONLY when a delta applied and the /flash
# copy verifies; every other outcome keeps them on the stock DTB and removes the
# slot. A `devicetree` that fails does NOT abort a grub entry (DT-less boot), so
# an entry must never name a missing slot. Not used by: the stock-kernel
# fallback (pristine by design) and the SD-card branch (the card carries only
# its own stock DTB). osguard Phase B keeps the slot coherent across ROCKNIX
# updates (heal bundle DTB.* below).
GTK_DTB="$FLIP2_DTB"
DTB_VERDICT="stock(derive-failed)"
rm -f /storage/rocknix-gtk/heal/DTB.staged /storage/rocknix-gtk/heal/DTB.staged.sha256 /storage/rocknix-gtk/heal/DTB.base.sha256
DTB_FLAGS=""; [ "${ETK_INTERNAL_MIC:-1}" = "1" ] || DTB_FLAGS="--no-mic"
DTB_OUT=$(python3 "$ETK_ROOT/bin/etk_dtb_mic.py" derive $DTB_FLAGS "/flash$FLIP2_DTB" /storage/rocknix-gtk/heal/DTB.staged 2>&1) || true
DTB_MIC=$(printf '%s' "$DTB_OUT" | sed -n 's/.* mic=\([^ ]*\).*/\1/p')
DTB_VBUS=$(printf '%s' "$DTB_OUT" | sed -n 's/.* vbus=\([^ ]*\).*/\1/p')
case "$DTB_OUT" in
    DTB_MIC_OK*)
        DTB_SHA=$(printf '%s' "$DTB_OUT" | sed -n 's/.*sha=\([0-9a-f]*\).*/\1/p')
        cp /storage/rocknix-gtk/heal/DTB.staged /flash/boot/grub/etk-flip2.dtb
        sync
        if [ "$(sha256sum /flash/boot/grub/etk-flip2.dtb | cut -d' ' -f1)" = "$DTB_SHA" ]; then
            printf '%s\n' "$DTB_SHA" > /storage/rocknix-gtk/heal/DTB.staged.sha256
            printf '%s\n' "$DTB_OUT" | sed -n 's/.*base=\([0-9a-f]*\).*/\1/p' > /storage/rocknix-gtk/heal/DTB.base.sha256
            GTK_DTB=/boot/grub/etk-flip2.dtb
            DTB_VERDICT=""
            [ "$DTB_MIC" = "applied" ] && DTB_VERDICT="mic"
            [ "$DTB_VBUS" = "applied" ] && DTB_VERDICT="${DTB_VERDICT:+$DTB_VERDICT+}vbus"
        else
            DTB_VERDICT="stock(flash-copy-sha-mismatch)"
        fi ;;
    DTB_MIC_SKIP*) DTB_VERDICT="stock($(printf '%s' "$DTB_OUT" | awk '{print $2}'))" ;;
esac
if [ "$GTK_DTB" = "$FLIP2_DTB" ]; then
    rm -f /flash/boot/grub/etk-flip2.dtb /storage/rocknix-gtk/heal/DTB.staged \
          /storage/rocknix-gtk/heal/DTB.staged.sha256 /storage/rocknix-gtk/heal/DTB.base.sha256
fi
K_STOCK_CMDLINE="boot=LABEL=ROCKNIX disk=LABEL=STORAGE grub_portable rootwait console=tty0 loglevel=7 panic=30 gpt"
# SD-card boot cmdlines — LOCKSTEP with os-install/build/build_gtk_image_v2.sh
# (the card's own grub entries): unique labels ROCKNIX-GTK/GTKSTOR locate the
# GTK card unambiguously next to the UFS install (the split-brain cure).
# keepalive is baked unconditionally: these lines only ever boot the GTK card
# kernel, which always wants it.
K_SD_CMDLINE="boot=LABEL=ROCKNIX-GTK disk=LABEL=GTKSTOR grub_portable rootwait console=tty0 quiet loglevel=3 panic=30 msm.context_keepalive=1 gpt"
K_SD_CMDLINE_VERBOSE="boot=LABEL=ROCKNIX-GTK disk=LABEL=GTKSTOR grub_portable rootwait console=tty0 loglevel=7 panic=30 msm.context_keepalive=1 gpt"
TS=$(date +%Y%m%d_%H%M%S)
for CFG in /flash/EFI/BOOT/grub.cfg /flash/boot/grub/grub.cfg; do
    [ -f "$CFG" ] || continue
    cp "$CFG" "$CFG.etkbak-$TS"
    # CANONICAL BASE (2026-08-28 recovery lesson): converge from the SYSTEM's
    # own baked grub.cfg — the exact artifact update.sh deploys at OS updates —
    # so every install heals hand edits, diagnostic cmdlines and partial
    # states back to stock-plus-ETK-deltas. Fallback when the baked copy is
    # absent: strip the ETK blocks out of the live cfg (the pre-redesign
    # behavior — prior etk entries, their comment line, `set fallback=`,
    # trailing blanks).
    if [ -f /usr/share/bootloader/boot/grub/grub.cfg ]; then
        cp /usr/share/bootloader/boot/grub/grub.cfg "$CFG.stripped"
    else
        awk '
            (index($0,"etk-gtk") || index($0,"etk-fallback") || index($0,"etk-sdcard")) && /menuentry/ {inblk=1; next}
            inblk && /^}/ {inblk=0; next}
            inblk {next}
            /^# etk-sdcard/ {next}
            /^set fallback=/ {next}
            {print}
        ' "$CFG" | awk 'NF{last=NR} {ln[NR]=$0} END{for(i=1;i<=last;i++)print ln[i]}' > "$CFG.stripped"
    fi
    # Build the managed entries: primary (QUIET, the default boot), verbose
    # twin, the stock-kernel fallback, then the SD-card dual-mode pair
    # (spike-validated 2026-07-22, v5 protocol; slim grub has NO echo and NO
    # configfile — only search/linux/devicetree/if/savedefault/save_env).
    {
        printf "menuentry 'ROCKNIX-GTK for Flip 2' \$menuentry_id_option 'etk-gtk-test' {\n"
        [ "$K_MODE" = "default" ] && printf '        savedefault\n'
        printf '        search --set -f /KERNEL.gtktest\n'
        printf '        linux /KERNEL.gtktest %s\n' "$K_CMDLINE_QUIET"
        printf '        devicetree %s\n' "$GTK_DTB"
        printf '}\n'
        printf "menuentry 'ROCKNIX-GTK for Flip 2 (verbose)' \$menuentry_id_option 'etk-gtk-verbose' {\n"
        printf '        search --set -f /KERNEL.gtktest\n'
        printf '        linux /KERNEL.gtktest %s\n' "$K_CMDLINE"
        printf '        devicetree %s\n' "$GTK_DTB"
        printf '}\n'
        printf "menuentry 'ROCKNIX-GTK fallback -- stock kernel' \$menuentry_id_option 'etk-fallback-stock' {\n"
        printf '        savedefault\n'
        printf '        search --set -f /KERNEL.etk-stock\n'
        printf '        linux /KERNEL.etk-stock %s\n' "$K_STOCK_CMDLINE"
        printf '        devicetree %s\n' "$FLIP2_DTB"
        printf '}\n'
        # SD-card dual-mode pair. The if-gate is LOAD-BEARING: a failed grub
        # command does not abort a menuentry, and /KERNEL.gtktest exists on
        # the UFS ESP too — ungated, a card-out boot loads the UFS kernel
        # with the card cmdline and hangs at kernel level (spike v3 lesson).
        # savedefault only in the card branch + the else-branch save_env heal
        # give: pick sticks while the card is in; card-out costs ONE detour
        # boot that restores the internal default (spike v5, operator-passed).
        printf '# etk-sdcard entries (managed): SD boot, pick-persistent, self-healing\n'
        printf "set fallback='etk-gtk-test'\n"
        printf "menuentry 'ROCKNIX-GTK from SD card' \$menuentry_id_option 'etk-sdcard' {\n"
        printf '        if search --set=root --label ROCKNIX-GTK --no-floppy; then\n'
        printf '                savedefault\n'
        printf '                linux /KERNEL.gtktest %s\n' "$K_SD_CMDLINE"
        printf '                devicetree %s\n' "$FLIP2_DTB"
        printf '        else\n'
        printf "                set saved_entry='etk-gtk-test'\n"
        printf '                save_env saved_entry\n'
        printf '                search --set=root --label ROCKNIX --no-floppy\n'
        printf '                linux /KERNEL.gtktest %s\n' "$K_CMDLINE_QUIET"
        printf '                devicetree %s\n' "$GTK_DTB"
        printf '        fi\n'
        printf '}\n'
        printf "menuentry 'ROCKNIX-GTK from SD card (verbose)' \$menuentry_id_option 'etk-sdcard-verbose' {\n"
        printf '        if search --set=root --label ROCKNIX-GTK --no-floppy; then\n'
        printf '                linux /KERNEL.gtktest %s\n' "$K_SD_CMDLINE_VERBOSE"
        printf '                devicetree %s\n' "$FLIP2_DTB"
        printf '        else\n'
        printf '                search --set=root --label ROCKNIX --no-floppy\n'
        printf '                linux /KERNEL.gtktest %s\n' "$K_CMDLINE"
        printf '                devicetree %s\n' "$GTK_DTB"
        printf '        fi\n'
        printf '}\n'
    } > "$CFG.etkblock"
    # Bank the rendered block for osguard's Phase B replay (identical for both
    # twins; last write wins). Rendered-at-install, replayed-at-heal — the
    # guard never re-derives grub logic.
    cp "$CFG.etkblock" /storage/rocknix-gtk/heal/grub.block 2>/dev/null
    # Insert the ETK block BEFORE the first existing menuentry so ROCKNIX-GTK
    # leads the menu (was appended at the end). Degrades safely to append if no
    # menuentry is found. grubenv still drives the DEFAULT boot (saved_entry).
    awk -v bf="$CFG.etkblock" '
        !ins && /^menuentry / { while ((getline line < bf) > 0) print line; close(bf); ins=1 }
        { print }
        END { if (!ins) { while ((getline line < bf) > 0) print line } }
    ' "$CFG.stripped" > "$CFG"
    # NUMERIC DEFAULT — the decisive default-boot mechanism (root-caused live
    # 2026-08-28 on the migrated 4Kn internal ESP; supersedes the abl-counter +
    # else-branch approaches, which manipulated a path that does not work here).
    # What we PROVED on the rig:
    #   * grubenv load_env is unreliable on the internal 4Kn FAT (saved_entry
    #     did not drive the boot), AND
    #   * the 20260901 generator's abl block DOES fire (fdtdump reads the model)
    #     and runs `set default="${abl_dev}"` — a STRING id — AFTER every other
    #     default-setter, AND
    #   * a string-id default does NOT resolve on this grub, so grub falls to
    #     menu entry 0 (rp5). Every string-based fix (saved_entry, abl-counter,
    #     else-branch) was clobbered by the abl block and/or failed to resolve.
    # A NUMERIC default resolves. Inject `set default=<index>` AFTER the abl
    # block (right before the feature_menuentry_id line) so nothing overrides
    # it; the index is the 0-based position of our target entry among the
    # menuentries in THIS cfg (etk entries are prepended in default mode, so
    # the target's index is computed from the built file, never hardcoded).
    # grubenv seeding below is kept for SD-card FATs where env I/O works.
    K_TGT_ID="rpflip2"; [ "$K_MODE" = "default" ] && K_TGT_ID="etk-gtk-test"
    K_IDX=$(awk -v q="'$K_TGT_ID' {" '/^menuentry /{ if (index($0,q)) { print n+0; exit } n++ }' "$CFG")
    if printf '%s' "$K_IDX" | grep -Eq '^[0-9]+$'; then
        awk -v idx="$K_IDX" -v tgt="$K_TGT_ID" '
            /feature_menuentry_id/ && !ins {
                print "# ETK: pin default NUMERICALLY (string-id defaults do not resolve on";
                print "# this grub; the abl block above sets one and would fall to entry 0).";
                print "# index " idx " = the \x27" tgt "\x27 menuentry, computed at install.";
                print "set default=" idx;
                print "set timeout=2";
                print "";
                ins=1
            }
            { print }
            END { if (!ins) { print "set default=" idx; print "set timeout=2" } }
        ' "$CFG" > "$CFG.numfix" && mv "$CFG.numfix" "$CFG"
    else
        echo "KERNEL_WARN grub-target-not-found id=$K_TGT_ID cfg=$CFG"
    fi
    rm -f "$CFG.stripped" "$CFG.etkblock"
done
# grubenv seeding — ROCKNIX grub auto-boots `saved_entry` with a 2-s menu.
# The env block is a fixed 1024-byte file ('#'-padded); no grub-editenv on the
# rig, so write it whole. mode=default => seed the GTK entry; mode=test =>
# un-seed it (back to the device entry) ONLY if we were the ones who set it.
seed_grubenv() {
    for GE in /flash/EFI/BOOT/grubenv /flash/boot/grub/grubenv; do
        [ -f "$GE" ] || continue
        printf '# GRUB Environment Block\nsaved_entry=%s\n' "$1" > "$GE.tmp"
        N=$(wc -c < "$GE.tmp")
        dd if=/dev/zero bs=1 count=$((1024 - N)) 2>/dev/null | tr '\0' '#' >> "$GE.tmp"
        mv "$GE.tmp" "$GE"
    done
}
if [ "$K_MODE" = "default" ]; then
    seed_grubenv etk-gtk-test
elif grep -q 'saved_entry=etk-gtk-test' /flash/EFI/BOOT/grubenv 2>/dev/null; then
    seed_grubenv rpflip2
fi
sync
mount -o remount,ro /flash || true
# abl verdict: 'absent' = old grub generator (20260801-), 'etk' = counter
# applied (auto-select boots our entry), 'stock' = block present but pointing
# rpflip2 — correct in test mode, RED in default mode (contract dissolved).
# DEFAULT verdict: the numeric index we pinned + which entry it lands on. The
# menu is only as good as this resolving — read it back from the live cfg
# (the tail default= wins) and name the entry at that index.
DEF_IDX=$(grep '^set default=' /flash/boot/grub/grub.cfg 2>/dev/null | tail -1 | sed 's/^set default=//')
DEF_ENTRY=$(awk -v want="$DEF_IDX" '/^menuentry /{ if (n==want){ match($0,/'"'"'[^'"'"']*'"'"' \{/); print substr($0,RSTART+1,RLENGTH-4); exit } n++ }' /flash/boot/grub/grub.cfg 2>/dev/null)
echo "KERNEL_OK gtktest_sha=$F keepalive=$(grep -qc 'msm.context_keepalive=1' /flash/EFI/BOOT/grub.cfg && echo on || echo off) bootdefault=$([ "$K_MODE" = "default" ] && echo gtk || echo stock) dtb=$DTB_VERDICT dtbmic=${DTB_MIC:-none} dtbvbus=${DTB_VBUS:-none} default_idx=${DEF_IDX:-none} default_entry=${DEF_ENTRY:-?}"
KERNELREMOTE
)
    if echo "$K_OUT" | grep -q KERNEL_OK; then
        K_KA=$(echo "$K_OUT" | sed -n 's/.*keepalive=\([a-z]*\).*/\1/p')
        K_BD=$(echo "$K_OUT" | sed -n 's/.*bootdefault=\([a-z]*\).*/\1/p')
        if [ "$K_BD" = "gtk" ]; then
            K_BOOTMSG="AUTO-BOOTS the GTK kernel (2-s menu; stock = one pick away)"
        else
            K_BOOTMSG="default boot stays stock; pick 'ROCKNIX-GTK TEST kernel' at the menu"
        fi
        # DEFAULT-resolution verdict (root-caused 2026-08-28): the numeric
        # default must land on the entry the mode intends — the GTK entry in
        # default mode, a device entry in test mode. A mismatch is a RED
        # headline (menu will boot the wrong thing / entry 0).
        K_DIDX=$(echo "$K_OUT" | sed -n 's/.*default_idx=\([^ ]*\).*/\1/p')
        K_DENT=$(echo "$K_OUT" | sed -n 's/.*default_entry=\(.*\)$/\1/p')
        if [ "$K_BD" = "gtk" ] && ! printf '%s' "$K_DENT" | grep -q 'ROCKNIX-GTK'; then
            say "${Y}[WARN] RED: default boot index ($K_DIDX) resolves to '$K_DENT', not a ROCKNIX-GTK entry — the GTK kernel will NOT auto-boot. Inspect /flash/boot/grub/grub.cfg (the tail 'set default=' must be the GTK entry's index).${N}"
        else
            K_BOOTMSG="$K_BOOTMSG; default idx=$K_DIDX -> '$K_DENT'"
        fi
        if [ "$K_RIG_SHA" = "$K_HOST_SHA" ]; then
            say "${G}[ETK]${N} Custom kernel: $(basename "$KERNEL_IMAGE") already staged; grub entries refreshed (parity=${K_KA:-off}); $K_BOOTMSG."
        else
            say "${G}[ETK]${N} Custom kernel staged -> /flash/KERNEL.gtktest (parity=${K_KA:-off}); $K_BOOTMSG. Reboot on-device."
        fi
        # Flip 2 kit DTB verdict: one line per delta (mic = the DT half of STEP
        # 6.76's mic; vbus = USB-C 5 V out for DP/HDMI adapters + bus-powered USB).
        K_DTB=$(echo "$K_OUT" | sed -n 's/.* dtb=\([^ ]*\).*/\1/p')
        K_DTBMIC=$(echo "$K_OUT" | sed -n 's/.* dtbmic=\([^ ]*\).*/\1/p')
        K_DTBVBUS=$(echo "$K_OUT" | sed -n 's/.* dtbvbus=\([^ ]*\).*/\1/p')
        case "$K_DTB" in
            stock*) K_DTBWHERE="GTK entries boot the stock DTB" ;;
            *)      K_DTBWHERE="GTK entries boot the kit DTB /flash/boot/grub/etk-flip2.dtb, derived from this OS's own" ;;
        esac
        case "$K_DTBMIC" in
            applied) say "${G}[ETK]${N} Flip 2 internal mic: on ($K_DTBWHERE)." ;;
            off)     say "${C}[INFO] Flip 2 internal mic off (ETK_INTERNAL_MIC=0).${N}" ;;
            *)       say "${Y}[WARN] Flip 2 internal mic NOT enabled (${K_DTBMIC:-${K_DTB:-no verdict}}); everything else is unaffected.${N}" ;;
        esac
        case "$K_DTBVBUS" in
            applied) say "${G}[ETK]${N} USB-C video/power out: VBUS wired to the connector — DP/HDMI adapters and bus-powered USB get 5 V ($K_DTBWHERE)." ;;
            connector-has-vbus-supply|typec-has-vdd-vbus-supply)
                     say "${C}[INFO] USB-C VBUS: this OS's DT already wires it (upstream fix) — no kit change needed.${N}" ;;
            *)       say "${Y}[WARN] USB-C VBUS NOT wired (${K_DTBVBUS:-${K_DTB:-no verdict}}): DP/HDMI adapters and bus-powered USB devices get no power on the GTK kernel ($K_DTBWHERE).${N}" ;;
        esac
        # --- GTK boot-identity line (no image rebuild) ---
        # /etc/os-release (the stock boot version/date) is read-only squashfs, so
        # rebranding it needs the image lane. Instead we deploy a oneshot that
        # prints "ROCKNIX-GTK <ver>-<date>" to the boot console right after the
        # stock show-version.service — via ETK's /storage/.config/system.d/
        # vector, enabled into basic.target. It self-gates on the live cmdline
        # (silent on a stock-kernel boot). Date is derived from the Image name;
        # version comes from bin/etk_pitstop.py's APP_VERSION — the tag-aligned
        # single source. It used to be a hardcoded "0.7.0" in the unit while only
        # the date templated, so every boot from 0.7.0 on announced the wrong
        # edition. Both fields are placeholders now; never hand-write either.
        GTK_KDATE=$(basename "$KERNEL_IMAGE" | grep -oE '[0-9]{8}' | head -1)
        GTK_VER=$(grep -m1 '^APP_VERSION' ./bin/etk_pitstop.py | cut -d'"' -f2)
        # Edition name + kernel generation (0.10.0): the boot line names the whole
        # certified stack, not just the kit version -- APP_EDITION is the single
        # source (beside APP_VERSION); the kernel generation is read off the Image
        # name after its date (KERNEL.rocknix-gtk-20261001-0.6.3 -> 0.6.3).
        GTK_EDITION=$(grep -m1 '^APP_EDITION' ./bin/etk_pitstop.py | cut -d'"' -f2)
        GTK_KVER=$(basename "$KERNEL_IMAGE" | sed -n 's/.*-[0-9]\{8\}-\([0-9.]*\)$/\1/p')
        tui_log "Deploying GTK boot-identity line (${GTK_VER:-dev}-${GTK_KDATE:-dev}${GTK_EDITION:+ $GTK_EDITION Edition} kernel ${GTK_KVER:-dev})"
        scp -q ./config/etk-gtk-version.service "$RIG_SSH:/storage/.config/system.d/etk-gtk-version.service" 2>/dev/null
        ssh $RIG_SSH "sed -i 's/@KDATE@/${GTK_KDATE:-dev}/; s/@GTKVER@/${GTK_VER:-dev}/; s/@EDITION@/${GTK_EDITION:+ -- $GTK_EDITION Edition}/; s/@KVER@/${GTK_KVER:-dev}/' /storage/.config/system.d/etk-gtk-version.service 2>/dev/null; mkdir -p /storage/.config/system.d/basic.target.wants; ln -sf /storage/.config/system.d/etk-gtk-version.service /storage/.config/system.d/basic.target.wants/etk-gtk-version.service" 2>/dev/null
    else
        say "${Y}[ETK]${N} Custom kernel deploy FAILED: $(echo "$K_OUT" | grep -m1 KERNEL_FAIL || echo "$K_OUT" | tail -1)"
    fi
else
    [ -n "${KERNEL_IMAGE:-}" ] && say "${Y}[ETK]${N} KERNEL_IMAGE set but file missing ($KERNEL_IMAGE) — skipping kernel deploy."
    # STOCK BOOT-CONFIG CONVERGENCE (2026-08-28 recovery lesson): with no
    # custom kernel staged AND no ETK entries on the rig, install.sh still
    # owns the boot config — converge both twins to the SYSTEM's canonical
    # grub.cfg (the exact artifact update.sh deploys) plus the one kit delta
    # a stock 20260901 rig needs to boot hands-off: a NUMERIC default pinned
    # after the abl block, on the device entry (rpflip2). Proven-live root
    # cause: grubenv load_env is unreliable on the internal 4Kn ESP, the abl
    # block DOES fire and sets `set default="${abl_dev}"` (a string id), and
    # string-id defaults do NOT resolve on this grub -> boots menu entry 0.
    # Numeric resolves; injected last so nothing overrides it; index computed
    # from the canonical cfg. A rig that HAS ETK entries is left untouched —
    # the documented "empty = don't touch the kernel" contract stands.
    if [ "$K_CHAIN" = "abl" ]; then
        KCFG_OUT="KERNELCFG_SKIP abl-chain"
    elif [ "$K_CHAIN" = "bls" ]; then
        KCFG_OUT="KERNELCFG_SKIP bls-chain"
    else
    KCFG_OUT=$(ssh $RIG_SSH "sh -s" 2>&1 << 'KERNELCFGREMOTE'
set -e
grep -q "etk-gtk" /flash/boot/grub/grub.cfg 2>/dev/null && { echo "KERNELCFG_SKIP etk-entries-present"; exit 0; }
[ -f /usr/share/bootloader/boot/grub/grub.cfg ] || { echo "KERNELCFG_SKIP no-canonical-source"; exit 0; }
IDX=$(awk -v q="'rpflip2' {" '/^menuentry /{ if (index($0,q)) { print n+0; exit } n++ }' /usr/share/bootloader/boot/grub/grub.cfg)
printf '%s' "$IDX" | grep -Eq '^[0-9]+$' || { echo "KERNELCFG_SKIP no-rpflip2-entry"; exit 0; }
mount -o remount,rw /flash
TS=$(date +%Y%m%d_%H%M%S)
for CFG in /flash/EFI/BOOT/grub.cfg /flash/boot/grub/grub.cfg; do
    [ -f "$CFG" ] || continue
    cp "$CFG" "$CFG.etkbak-$TS"
    awk -v idx="$IDX" '
        /feature_menuentry_id/ && !ins {
            print "# ETK: pin default NUMERICALLY (string-id defaults do not resolve on";
            print "# this grub; the abl block above sets one and would fall to entry 0).";
            print "set default=" idx;
            print "set timeout=2";
            print "";
            ins=1
        }
        { print }
        END { if (!ins) { print "set default=" idx; print "set timeout=2" } }
    ' /usr/share/bootloader/boot/grub/grub.cfg > "$CFG.new" && mv "$CFG.new" "$CFG"
done
sync
mount -o remount,ro /flash || true
DEF=$(grep '^set default=' /flash/boot/grub/grub.cfg | tail -1 | sed 's/^set default=//')
echo "KERNELCFG_OK base=system default_idx=$DEF"
KERNELCFGREMOTE
)
    fi
    if echo "$KCFG_OUT" | grep -q bls-chain; then
        say "${C}[INFO] Boot config: OpenABL chain (no grub) -- the OS's entries and KERNEL are its own; nothing to converge.${N}"
    elif echo "$KCFG_OUT" | grep -q abl-chain; then
        say "${C}[INFO] Boot config: ROCKNIX-ABL chain (no grub) — the slot /flash/KERNEL is the OS's own; nothing to converge.${N}"
    elif echo "$KCFG_OUT" | grep -q KERNELCFG_OK; then
        say "${G}[ETK]${N} Boot config converged to canonical stock ($(echo "$KCFG_OUT" | grep -o 'default_idx=[0-9]*') = Flip2 — hands-off boot, kit-owned)."
    elif echo "$KCFG_OUT" | grep -q etk-entries-present; then
        say "${C}[INFO] Boot config untouched (ETK kernel entries present; empty KERNEL_IMAGE leaves a staged deploy alone).${N}"
    elif echo "$KCFG_OUT" | grep -q no-canonical-source; then
        say "${Y}[WARN] Boot config not converged: SYSTEM ships no baked grub.cfg — left as-is.${N}"
    elif echo "$KCFG_OUT" | grep -q no-rpflip2-entry; then
        say "${Y}[WARN] Boot config not converged: no rpflip2 entry in the canonical grub.cfg — left as-is.${N}"
    else
        say "${Y}[WARN] Boot-config convergence failed: $(echo "$KCFG_OUT" | tail -1)${N}"
    fi
fi

[ -z "${K_DL_DIR:-}" ] || rm -rf "$K_DL_DIR"

# ==========================================================
# STEP 6.45: OS-UPDATE COHERENCE GUARD (osguard) — GTK 0.8.0
# ==========================================================
# The ROCKNIX in-place updater writes the new kernel over the slot the
# RUNNING boot used, regenerates both grub twins (ETK entries stripped) and
# grubenv (observed seeded to the WRONG device) — on a GTK-kernel rig the
# next boot is an old-kernel/new-SYSTEM frankenboot with zero loadable
# modules (live incident 2026-08-01, 20260701->20260801). bin/osguard.sh
# (pushed with bin/ in STEP 3) runs once per boot and self-heals: Phase A
# promotes the module-tree-matching kernel into /flash/KERNEL and fixes
# grubenv; Phase B replays STEP 6.4's heal bundle to re-activate the GTK
# kernel once the OS is coherent. NEVER reboots — it toasts + logs and the
# user reboots. Deployed unconditionally (Phase A also protects stock-kernel
# rigs); kill-switch ETK_OS_GUARD=0 in etk.conf. Runs BEFORE the bind
# services only by accident of ordering — it needs neither; binds are
# path-based and survive either way.
rig_toast 50 "Kernel + boot config" || true
OSG_OUT_FILE=$(mktemp /tmp/etk_osguard_XXXXXX)
ssh $RIG_SSH "sh -s" > "$OSG_OUT_FILE" 2>&1 << 'OSGUARDREMOTE'
    mkdir -p /storage/.config/system.d/
cat << 'SVC' > /storage/.config/system.d/etk-osguard.service
[Unit]
Description=ETK OS-update coherence guard (kernel/module-tree self-heal)
# After= must include the units that MOUNT the ETK tree: ConditionPathExists
# is evaluated when the unit starts, and at bare local-fs.target the
# games-internal path does not exist yet — the guard is silently SKIPPED.
# This is the same ordering lesson the blackbox unit paid for on 2026-08-11,
# and it is exactly why osguard never fired during the 2026-08-28 nightly
# migration frankenboot (recovered by hand via fastboot). Unknown units in
# After= are ignored harmlessly on rigs that lack them.
After=local-fs.target rocknix-automount.service etk-sd-rebind.service
ConditionPathExists=/storage/games-internal/roms/etk/bin/osguard.sh

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh /storage/games-internal/roms/etk/bin/osguard.sh

[Install]
WantedBy=multi-user.target
SVC
    systemctl daemon-reload
    systemctl enable /storage/.config/system.d/etk-osguard.service >/dev/null 2>&1
    # Run a read-only check now so a rig that is ALREADY incoherent surfaces
    # at install time, not at next boot.
    sh /storage/games-internal/roms/etk/bin/osguard.sh --check >/dev/null 2>&1 \
        && echo "OSGUARD_OK coherent" || echo "OSGUARD_OK (check reported findings — see tripwire log)"
OSGUARDREMOTE
if grep -q OSGUARD_OK "$OSG_OUT_FILE"; then
    say "${G}[ETK]${N} OS-update coherence guard deployed (etk-osguard.service — $(grep -m1 OSGUARD_OK "$OSG_OUT_FILE" | sed 's/OSGUARD_OK //'))"
else
    say "${Y}[ETK]${N} osguard deploy: no status marker — check ssh output"
fi
rm -f "$OSG_OUT_FILE"

# ==========================================================
# STEP 6.5: CUSTOM TURNIP DRIVER CATALOG (Stage IV) — boot-persistent selector
# ==========================================================
# The stock Turnip lives on read-only squashfs (/usr/lib), so a forked/bumped
# .so can't replace it in place. ETK stages a CATALOG of builds under
# /storage/turnip/drivers/ (persistent). The operator picks one in Pitstop's
# DRIVER tab (writes /storage/turnip/selected = a catalog filename or 'stock');
# a oneshot systemd unit runs etk-turnip-bind.sh every boot to bind the selected
# build over the stock driver — or unbind for 'stock' — then stamps
# /storage/turnip/loaded with what it ACTUALLY bound (the honest live state the
# Pitstop header reads). Reboot-gated by design: a bind-mount can't hot-swap a
# driver a running RPCS3 has already mapped (the always-reboot gate is the real
# validation). Empty catalog / 'stock' / no selection => stock nightly Turnip,
# zero effect on stock installs. The host `drivers/*.so` set IS the catalog; the
# optional etk.conf TURNIP_SO names the DEFAULT pick on a rig that hasn't chosen.
# §G.5 note: once a fork is bound, the Mesa fingerprint tracks OUR driver, so a
# nightly's stock-Mesa change is intentionally masked (we want our driver).
rig_toast 54 "Turnip driver catalog" || true
ssh $RIG_SSH "mkdir -p /storage/turnip/drivers /storage/.config/system.d/" 2>/dev/null
# The host drivers/ dir IS the rig's catalog: every .so in it is staged to the
# rig and offered in the DRIVER tab. Dropping a build into drivers/ is all it
# takes; moving one to drivers/retired/ (outside the top-level glob) retires it.
#
# DRIVER_CATALOG is the SHIPPED catalog and the BOOTSTRAP manifest, not an
# allowlist. drivers/ is gitignored, so a fresh clone starts empty; these get
# fetched from the latest release and sha256-verified (a download can truncate
# or be swapped), which is why a normal user install ends up as exactly
# "stock + these two". An operator with local builds has more in drivers/, and
# gets all of them.
#
# History: this was an allowlist + prune, added by the 0.5.0 productization
# commit to curate the END-USER catalog. That is a release-packaging concern, and
# enforcing it at install time also blocked the operator's own experiments —
# backwards, since a build must run on the rig before it can ever ship.
# Curate the shipped catalog by what goes in the release, not by
# refusing to install what the operator built.
#
# TWO DRIVERS, NOT A CUMULATIVE CATALOG (operator, 2026-12-02; supersedes the
# 2026-08-10 cumulative rule and the certification framing): exactly
# [default stable, latest dev]. Reason: cut the number of binaries each release
# distributes. Older drivers stay downloadable from the older releases that
# carried them (drop one into drivers/ to stage it). The FIRST ENTRY IS THE
# DEFAULT and must match config/gtk_stack.json's turnip pin (what self-update
# and the flashable card both take); the SECOND is the dev arm — a labelled
# pre-release (-rc/-devel/-beta/-alpha; ETK users are expert enthusiasts, the
# label is all the gating a Turnip build needs) or a newer Mesa minor series
# than the default. Both ship as release ASSETS: the fetch base is
# releases/latest/download, so a driver missing from the asset set is
# unfetchable for every fresh install. tools/release_sanity.sh gates the shape.
# The RPCS3 cores follow the same two-build rule (CORE_CATALOG, STEP 6.55).
# A mint moves this one list + its driver_sha() arms.
DRIVER_CATALOG="etk_turnip_rocknix_26.2.2_gtk_0.7.so etk_turnip_rocknix_26.3.0-devel-20260902-c0682c5_gtk_0.7.so"
DRIVER_RELEASE_BASE="https://github.com/mercurious/etk/releases/latest/download"
# sha256 of each catalog build — a fetched binary is verified against this.
driver_sha() { case "$1" in
    etk_turnip_rocknix_26.2.2_gtk_0.7.so) echo "36860c4e0b021b5178c952b48e781dac8da43f14b89bd6e6460fefebef1fc2cd" ;;
    etk_turnip_rocknix_26.3.0-devel-20260902-c0682c5_gtk_0.7.so) echo "75e30c8b10eaf7d50ca63dcf1681e32a13c61c0407320a303a1ad5670999f0fa" ;;
    *) echo "" ;; esac; }
sha256_of() {  # portable host sha256 (Linux sha256sum | macOS shasum)
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}';
    elif command -v shasum   >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}';
    else echo ""; fi; }
TURNIP_KEEP="stock"   # basenames present in the on-rig catalog (stock is synthetic)
# --- bootstrap: fetch any catalog build we don't already have locally -----
for cb in $DRIVER_CATALOG; do
    # Already present? Leave it completely alone. It is either a previous fetch
    # or the operator's OWN build of that name — and a local rebuild legitimately
    # has a different sha (MESA_GIT_SHA1 changes every build), so verifying it
    # here would delete their work from the host tree. Only ever sha-check bytes
    # we just pulled off the network.
    [ -f "./drivers/$cb" ] && continue
    rig_toast 55 "Turnip driver catalog" $ETK_TOAST_BULK_MS || true
    say "${G}[ETK]${N} Fetching catalog driver $cb from the latest ETK release..."
    mkdir -p ./drivers
    _part="./drivers/.$cb.part"
    if curl -fL --retry 2 -o "$_part" "$DRIVER_RELEASE_BASE/$cb" 2>/dev/null; then
        want=$(driver_sha "$cb"); got=$(sha256_of "$_part")
        if [ -n "$want" ] && [ -n "$got" ] && [ "$got" != "$want" ]; then
            rm -f "$_part"
            say "${Y}[ETK]${N} $cb FAILED sha256 verification — discarded (expected $want)."
        else
            mv "$_part" "./drivers/$cb"
        fi
    else
        rm -f "$_part"
        say "${Y}[ETK]${N} Could not fetch $cb (offline or asset missing) — skipping."
    fi
done
# --- stage the whole catalog: every .so in drivers/ ------------------------
staged=0
for f in ./drivers/*.so; do
    [ -e "$f" ] || continue          # literal glob when drivers/ is empty
    rig_toast 56 "Turnip driver catalog" $ETK_TOAST_BULK_MS || true
    b=$(basename "$f")
    rsync -az "$f" "$RIG_SSH:/storage/turnip/drivers/$b" >/dev/null 2>&1 \
        && { staged=$((staged + 1)); TURNIP_KEEP="$TURNIP_KEEP $b"; }
done
if [ "$staged" -gt 0 ]; then
    say "${G}[ETK]${N} Staged $staged Turnip build(s) -> DRIVER-tab catalog"
else
    say "${Y}[ETK]${N} No Turnip build in drivers/ — catalog will be stock-only"
fi
# An out-of-tree TURNIP_SO is staged into the catalog too, and names the DEFAULT
# pick for a rig with no on-rig selection yet (preserves prior single-driver UX).
TURNIP_DEFAULT_SEL="stock"
if [ -n "${TURNIP_SO:-}" ] && [ -f "$TURNIP_SO" ]; then
    scp -q "$TURNIP_SO" "$RIG_SSH:/storage/turnip/drivers/$(basename "$TURNIP_SO")"
    TURNIP_DEFAULT_SEL="$(basename "$TURNIP_SO")"
    say "${G}[ETK]${N} Default driver build: $(basename "$TURNIP_SO")"
fi
# Keep the operator's out-of-tree default too, then garbage-collect: the on-rig
# catalog MIRRORS host drivers/, so a build retired from drivers/ (moved to
# drivers/retired/) also leaves the rig.
[ "$TURNIP_DEFAULT_SEL" != "stock" ] && TURNIP_KEEP="$TURNIP_KEEP $TURNIP_DEFAULT_SEL"
# The rig's CURRENT DRIVER-tab selection is kept only while the host still has
# it: a transient rsync miss must never prune the .so the selection points at
# (bitten twice 2026-07-04 — prune -> silent stock at the next boot). A pick the
# host RETIRED is pruned like any other build (two-driver catalog, 2026-12-02 —
# exempting it would keep every retired pick on its rig forever). The bind
# resolver then binds stock AND rewrites `selected` to stock, so the DRIVER tab,
# `loaded` and the ledger agree; the warning below makes it a headline.
RIG_SELECTED=$(ssh $RIG_SSH "cat /storage/turnip/selected 2>/dev/null" | tr -d '[:space:]')
case "$RIG_SELECTED" in
    ""|stock) : ;;
    *) if [ -f "./drivers/$RIG_SELECTED" ]; then
           TURNIP_KEEP="$TURNIP_KEEP $RIG_SELECTED"
       else
           case " $TURNIP_KEEP " in
               *" $RIG_SELECTED "*) : ;;
               *) say "${Y}[WARN] DRIVER-tab selection $RIG_SELECTED is no longer in the catalog — removed from the rig; it binds STOCK Turnip from now on. Pick a build in Pitstop DRIVER and reboot (or drop the .so back into drivers/ and re-run install).${N}" ;;
           esac
       fi ;;
esac
ssh $RIG_SSH "KEEP='$TURNIP_KEEP'; for f in /storage/turnip/drivers/*.so; do [ -e \"\$f\" ] || continue; b=\$(basename \"\$f\"); case \" \$KEEP \" in *\" \$b \"*) : ;; *) rm -f \"\$f\";; esac; done" 2>/dev/null
TURNIP_OUT_FILE=$(mktemp /tmp/etk_turnip_XXXXXX)
ssh $RIG_SSH "TURNIP_DEFAULT_SEL='$TURNIP_DEFAULT_SEL' sh -s" > "$TURNIP_OUT_FILE" 2>&1 << 'TURNIPREMOTE'
    # Boot-time resolver: read the selection, (re)bind or unbind, stamp loaded.
cat << 'BIND' > /storage/.config/etk-turnip-bind.sh
#!/bin/sh
# ETK Turnip driver selector (Stage IV). Binds the operator-selected catalog
# build over the stock /usr/lib driver, then records what was actually bound.
# Selection: /storage/turnip/selected (a drivers/*.so filename, or 'stock').
# Output:    /storage/turnip/loaded   (the live build id, or 'stock').
TDIR=/storage/turnip
DRV="$TDIR/drivers"
ACTIVE=/usr/lib/libvulkan_freedreno.so
pick=""
[ -f "$TDIR/selected" ] && pick=$(tr -d '[:space:]' < "$TDIR/selected")
# Pre-catalog fallback: legacy single-file install with no selection written.
if [ -z "$pick" ] && [ -f "$TDIR/libvulkan_freedreno.so" ]; then
    grep -q " $ACTIVE " /proc/mounts || mount --bind "$TDIR/libvulkan_freedreno.so" "$ACTIVE"
    echo custom > "$TDIR/loaded"
    exit 0
fi
# Resolve the pick to a real catalog file; anything else means stock (unbind).
# A pick naming a build that is no longer in the catalog (retired by an install's
# GC, or deleted by hand) falls back to stock EXPLICITLY: `selected` is rewritten
# to stock, so the DRIVER tab, `loaded` and the ledger all say what runs.
target=""
if [ -n "$pick" ] && [ "$pick" != "stock" ]; then
    if [ -f "$DRV/$pick" ]; then
        target="$DRV/$pick"
    else
        echo stock > "$TDIR/selected"
    fi
fi
# Make the live bind match the target (idempotent; rebind on a changed pick).
if grep -q " $ACTIVE " /proc/mounts; then
    umount "$ACTIVE" 2>/dev/null || true
fi
if [ -n "$target" ] && mount --bind "$target" "$ACTIVE"; then
    echo "$pick" > "$TDIR/loaded"
else
    echo stock > "$TDIR/loaded"
fi
BIND
    chmod +x /storage/.config/etk-turnip-bind.sh
cat << 'SVC' > /storage/.config/system.d/etk-turnip.service
[Unit]
Description=ETK Custom Turnip Driver selector (Stage IV bind-mount over stock)
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh /storage/.config/etk-turnip-bind.sh
ExecStop=/bin/sh -c 'umount /usr/lib/libvulkan_freedreno.so 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
SVC
    # Seed the default pick ONLY if the operator hasn't chosen on-rig (their
    # Pitstop selection persists across reinstall — that's the whole point).
    if [ ! -f /storage/turnip/selected ]; then
        printf '%s\n' "${TURNIP_DEFAULT_SEL:-stock}" > /storage/turnip/selected
    fi
    systemctl daemon-reload
    systemctl enable /storage/.config/system.d/etk-turnip.service >/dev/null 2>&1
    systemctl restart etk-turnip.service >/dev/null 2>&1
    sel=$(cat /storage/turnip/selected 2>/dev/null)
    loaded=$(cat /storage/turnip/loaded 2>/dev/null)
    active=$(strings /usr/lib/libvulkan_freedreno.so 2>/dev/null | grep -m1 -oE 'Mesa [0-9.]+')
    n=$(ls /storage/turnip/drivers/*.so 2>/dev/null | wc -l | tr -d ' ')
    echo "TURNIP_OK catalog=${n} build(s); selected=${sel:-stock}; loaded=${loaded:-stock}; /usr/lib=${active:-?}"
TURNIPREMOTE
if grep -q TURNIP_OK "$TURNIP_OUT_FILE"; then
    say "${G}[ETK]${N} $(grep -m1 TURNIP_OK "$TURNIP_OUT_FILE" | sed 's/TURNIP_OK //')"
else
    say "${Y}[ETK]${N} $(grep -m1 -E 'TURNIP|error|denied' "$TURNIP_OUT_FILE" || echo 'Turnip selector deploy: no status marker')"
fi
rm -f "$TURNIP_OUT_FILE"

# ==========================================================
# STEP 6.55: RPCS3 GTK EDITION (default) — boot-persistent bind
# ==========================================================
# rpcs3-sa also lives on read-only squashfs (/usr/bin), same story as Turnip's
# /usr/lib driver above. As of 0.6.0 GA the GTK Edition default core is the
# DEFAULT emulator — fetched from the ETK release (sha256-verified, exactly the
# catalog-driver pattern in STEP 6.5) with no configuration required. The
# manual-download + etk.conf-path flow was dev-era plumbing (one experimental
# build in flight) that had leaked into GA. etk.conf RPCS3_APPIMAGE semantics:
#   (empty/unset)  -> AUTO: fetch + stage the default GTK Edition core (CORE_CATALOG[0])
#   "stock"        -> explicitly run ROCKNIX's stock rpcs3-sa (opt-out)
#   /path/to/file  -> stage a local build (dev override, unchanged behavior)
# Fail-soft: if the AUTO fetch/verify fails (offline, asset missing), warn and
# fall back to stock — the kit must install cleanly without internet. Because
# the deploy is a bind-mount (never overwrites the underlying squashfs file),
# stock needs no backup: unmounting always recovers it. Reboot-gated by the
# same doctrine as Turnip: a bind-mount can't hot-swap a binary a running
# RPCS3 already has open.
# 2026-08-27: back to 0.8.5 — ef062b5 pinned 0.9.0 ahead of any release
# asset, then the 0.9.0.1 mint retired the local catalog copy and AUTO was
# left with ZERO sources (the stock-nuke). The pin moves only when the
# artifact it names is fetchable or staged — release_sanity now enforces
# exactly that. 0.9.0.1 stays catalog-only (A/B) until the September gates.
#
# THE CORE CATALOG (operator, 2026-12-02): exactly [the DEFAULT, the previous
# release's default kept for regression testing] + STOCK — ROCKNIX's own
# rpcs3-sa, which ships with the OS (nothing is distributed for it; the
# per-title `stock` pin at STEP 6.552 reaches it). Both AppImages are release
# ASSETS fetched from releases/latest/download and sha-verified against
# core_sha(). This list is the only truth — there is no separate certified pin:
# the FIRST entry IS the default (DEFAULT_RPCS3 and its sha below are derived
# from it) and must equal config/gtk_stack.json's rpcs3 pin.
# A mint moves this one list + its core_sha() arms. Data: [0.12.0 fecb84e14 (the
# default, forged 2026-12-02), 0.11.0 b19cedaaf (minted 2026-11-03, last month's,
# kept for regression testing)]; both ship as v0.12.0 release assets.
CORE_CATALOG="rpcs3-etk_gtk-edition-0.12.0_rpcs3-fecb84e14_linux_aarch64.AppImage rpcs3-etk_gtk-edition-0.11.0_rpcs3-b19cedaaf_linux_aarch64.AppImage"
core_sha() { case "$1" in
    rpcs3-etk_gtk-edition-0.12.0_rpcs3-fecb84e14_linux_aarch64.AppImage) echo "69fda53d300627c2db00a075fef5f81024aea1f26995d416fa9a03f014131ca7" ;;
    rpcs3-etk_gtk-edition-0.11.0_rpcs3-b19cedaaf_linux_aarch64.AppImage) echo "c416435d7cc0b07e3bed5b112f39c1b3ba27b02e4416c4cc09dc47e8fc5ddbd5" ;;
    *) echo "" ;; esac; }
rig_toast 60 "RPCS3 core staging" || true
DEFAULT_RPCS3="${CORE_CATALOG%% *}"
DEFAULT_RPCS3_SHA=$(core_sha "$DEFAULT_RPCS3")
RPCS3_RELEASE_BASE="https://github.com/mercurious/etk/releases/latest/download"
ssh $RIG_SSH "mkdir -p /storage/rpcs3 /storage/.config/system.d/" 2>/dev/null
# Pre-flight: the staging target lives on /storage — the small UFS SYSTEM
# partition on internal-boot rigs, which also backs the emulator/driver
# bind-mount sources and all config writes. When it fills, the staging rsync
# below fails FAIL-SOFT ("stock stays active") and the rig silently keeps the
# OLD emulator (bitten 2026-07-04: 8.5GB of segfault cores → ENOSPC → the
# teardown-guard build never landed; caught only by sha verify). Warn loudly
# so a full partition is a headline, not a footnote.
STORAGE_FREE_KB=$(ssh $RIG_SSH "df -k /storage 2>/dev/null | tail -1 | awk '{print \$4}'")
case "$STORAGE_FREE_KB" in ''|*[!0-9]*) STORAGE_FREE_KB=999999999 ;; esac
if [ "$STORAGE_FREE_KB" -lt 204800 ]; then
    say "${R}[ETK] /storage has only $((STORAGE_FREE_KB / 1024))MB free — emulator staging WILL fail (needs ~80MB + temp).${N}"
    say "${R}[ETK] Check $ETK_ROOT/cores and /storage/cores for crash cores, then re-run install.${N}"
fi
# AUTO mode fetches a ~78 MB AppImage from GitHub below — one curl, no seam.
rig_toast 62 "RPCS3 core staging" $ETK_TOAST_BULK_MS || true
RPCS3_STAGE_SRC=""
RPCS3_STAGE_MODE="want-custom"   # 'stock' ONLY on the explicit etk.conf opt-out
case "${RPCS3_APPIMAGE:-}" in
    stock)
        RPCS3_STAGE_MODE="stock"
        say "${G}[ETK]${N} RPCS3: stock ROCKNIX build selected (etk.conf opt-out)."
        ;;
    "")
        # AUTO: the default core. emulators/ is gitignored (like drivers/),
        # so a fresh clone fetches once and reuses the cached copy thereafter.
        mkdir -p ./emulators
        if [ ! -f "./emulators/$DEFAULT_RPCS3" ]; then
            say "${G}[ETK]${N} Fetching RPCS3 GTK Edition from the latest ETK release (~78MB, one-time)..."
            curl -fL --retry 2 -o "./emulators/$DEFAULT_RPCS3" "$RPCS3_RELEASE_BASE/$DEFAULT_RPCS3" 2>/dev/null \
                || { rm -f "./emulators/$DEFAULT_RPCS3"; say "${Y}[ETK]${N} Could not fetch the GTK Edition (offline or asset missing) — stock RPCS3 stays active."; }
        fi
        if [ -f "./emulators/$DEFAULT_RPCS3" ]; then
            got=$(sha256_of "./emulators/$DEFAULT_RPCS3")
            if [ -n "$got" ] && [ "$got" != "$DEFAULT_RPCS3_SHA" ]; then
                rm -f "./emulators/$DEFAULT_RPCS3"
                say "${Y}[ETK]${N} GTK Edition FAILED sha256 verification — refusing to stage (stock stays active)."
            else
                RPCS3_STAGE_SRC="./emulators/$DEFAULT_RPCS3"
            fi
        fi
        ;;
    *)
        if [ -f "$RPCS3_APPIMAGE" ]; then
            RPCS3_STAGE_SRC="$RPCS3_APPIMAGE"
        else
            say "${Y}[ETK]${N} RPCS3_APPIMAGE set but file not found: $RPCS3_APPIMAGE — stock stays active."
        fi
        ;;
esac
# Fetch settled; the ~78 MB push to the rig is the next seamless transfer.
rig_toast 65 "RPCS3 core staging" $ETK_TOAST_BULK_MS || true
if [ -n "$RPCS3_STAGE_SRC" ]; then
    # chmod +x BOTH sides regardless of the source file's own mode — an
    # AppImage staged without the exec bit fails as a silent "quits on
    # launch" (exit 126, no RPCS3.log/dmesg trace at all), not a crash.
    # The .src stamp records WHICH build rpcs3-sa.custom is a copy of — the
    # launch wrapper reads it to attribute default-core sessions by version
    # (the copy's own filename carries none).
    chmod +x "$RPCS3_STAGE_SRC" 2>/dev/null
    rsync -az "$RPCS3_STAGE_SRC" "$RIG_SSH:/storage/rpcs3/rpcs3-sa.custom" >/dev/null 2>&1 \
        && ssh $RIG_SSH "chmod 755 /storage/rpcs3/rpcs3-sa.custom; printf '%s\n' '$(basename "$RPCS3_STAGE_SRC")' > /storage/rpcs3/rpcs3-sa.custom.src" 2>/dev/null \
        && say "${G}[ETK]${N} Staged RPCS3 build: $(basename "$RPCS3_STAGE_SRC")" \
        || say "${Y}[ETK]${N} Failed to stage RPCS3 build (rsync error) — the previously staged build stays active."
elif [ "$RPCS3_STAGE_MODE" = "stock" ]; then
    # Explicit etk.conf opt-out: reverting to stock IS the request.
    ssh $RIG_SSH "rm -f /storage/rpcs3/rpcs3-sa.custom /storage/rpcs3/rpcs3-sa.custom.src" 2>/dev/null
else
    # Staging FAILED (fetch 404 / sha refusal / dev path missing). NEVER
    # downgrade a staged rig on a failure — the rm here used to fire on this
    # path too, and on 2026-08-27 an AUTO fetch-fail (the pin named a retired
    # core) silently degraded the whole rig to stock RPCS3 for an entire
    # evening of unattributable sessions. Keep whatever is staged; be loud.
    PREV_SRC=$(ssh $RIG_SSH "head -n1 /storage/rpcs3/rpcs3-sa.custom.src 2>/dev/null" 2>/dev/null | tr -d '\r')
    if [ -n "$PREV_SRC" ]; then
        say "${Y}[ETK]${N} RPCS3 staging FAILED — keeping the previously staged build: $PREV_SRC"
    else
        say "${R}[ETK] RPCS3 staging FAILED and NO custom build is staged — the next boot runs STOCK${N}"
        say "${R}[ETK] ROCKNIX RPCS3: no fork nets, no per-title cores, unattributable ledger rows.${N}"
        say "${R}[ETK] Fix CORE_CATALOG / etk.conf RPCS3_APPIMAGE and re-run install.${N}"
    fi
fi

# --- STEP 6.552: PER-TITLE CORE CATALOG (TUNING > CORE) ---
# Host ./emulators/*.AppImage IS the rig's catalog (the drivers/ model): every
# build there is staged to the CARD ($ETK_ROOT/emulators — NOT UFS /storage, the
# 2026-07-04 ENOSPC lesson; note $ETK_ROOT/cores is the COREDUMP dir) and
# offered per-title in Pitstop TUNING > CORE beside `default` and `stock`.
# Mirror-with-GC; a core still pinned in core_map.tsv is never pruned (the
# Turnip prune-the-selection lesson, bitten twice 2026-07-04).
# THIS IS A DISTRIBUTION CHANNEL since 2026-12-02: CORE_CATALOG (STEP 6.55) is
# published, so a fresh clone fetches every listed core it lacks from the
# latest release, sha-verified like the drivers at STEP 6.5 — a user gets the
# default AND the previous release's core for regression testing. A local copy
# is left alone (an operator re-mint legitimately differs); only bytes pulled
# off the network are checked. Builds the operator adds (rpcs3-EXP-* probes,
# A/B candidates) ride along host-side; retire one with `mv` into
# emulators/retired/. The rig-wide etk.conf opt-out (RPCS3_APPIMAGE="stock")
# fetches nothing: the wrapper is unbound there, so a catalog would be inert.
# Kill-switch ETK_CORE_SWAP=0 skips catalog + wrapper.
rig_toast 68 "RPCS3 core staging" || true
if [ "${ETK_CORE_SWAP:-1}" = "1" ]; then
    if [ "$RPCS3_STAGE_MODE" != "stock" ]; then
        for cc in $CORE_CATALOG; do
            [ -f "./emulators/$cc" ] && continue
            rig_toast 69 "RPCS3 core staging" $ETK_TOAST_BULK_MS || true
            say "${G}[ETK]${N} Fetching catalog core $cc from the latest ETK release (~78MB, one-time)..."
            mkdir -p ./emulators
            _part="./emulators/.$cc.part"
            if curl -fL --retry 2 -o "$_part" "$RPCS3_RELEASE_BASE/$cc" 2>/dev/null; then
                want=$(core_sha "$cc"); got=$(sha256_of "$_part")
                if [ -n "$want" ] && [ "$got" = "$want" ]; then
                    mv "$_part" "./emulators/$cc"
                else
                    rm -f "$_part"
                    say "${Y}[ETK]${N} $cc FAILED sha256 verification — discarded (expected $want)."
                fi
            else
                rm -f "$_part"
                say "${Y}[ETK]${N} Could not fetch catalog core $cc (offline or asset missing) — skipping."
            fi
        done
    fi
    ssh $RIG_SSH "mkdir -p $ETK_ROOT/emulators" 2>/dev/null
    CORE_KEEP=""
    core_staged=0
    for f in ./emulators/*.AppImage; do
        [ -e "$f" ] || continue
        b=$(basename "$f")
        chmod +x "$f" 2>/dev/null
        rig_toast 69 "RPCS3 core staging" $ETK_TOAST_BULK_MS || true
        rsync -az "$f" "$RIG_SSH:$ETK_ROOT/emulators/$b" >/dev/null 2>&1 \
            && { core_staged=$((core_staged + 1)); CORE_KEEP="$CORE_KEEP $b"; }
    done
    # Never prune a core the map still pins — an operator's pinned title must
    # not silently fall back to the default because the host cache was cleaned.
    MAP_PINS=$(ssh $RIG_SSH "awk -F'\t' '!/^#/ && NF>=2 {print \$2}' $ETK_ROOT/emulators/core_map.tsv 2>/dev/null" 2>/dev/null)
    for p in $MAP_PINS; do CORE_KEEP="$CORE_KEEP $p"; done
    ssh $RIG_SSH "KEEP='$CORE_KEEP'; for f in $ETK_ROOT/emulators/*.AppImage; do [ -e \"\$f\" ] || continue; b=\$(basename \"\$f\"); case \" \$KEEP \" in *\" \$b \"*) : ;; *) rm -f \"\$f\";; esac; done; chmod +x $ETK_ROOT/emulators/*.AppImage 2>/dev/null" 2>/dev/null
    if [ "$core_staged" -gt 0 ]; then
        say "${G}[ETK]${N} Staged $core_staged RPCS3 core build(s) -> TUNING-tab CORE catalog"
    fi
fi
RPCS3_OUT_FILE=$(mktemp /tmp/etk_rpcs3_XXXXXX)
ssh $RIG_SSH "ETK_CORE_SWAP='${ETK_CORE_SWAP:-1}' sh -s" > "$RPCS3_OUT_FILE" 2>&1 << 'RPCS3REMOTE'
    # --- PER-TITLE CORE LAUNCH WRAPPER (multigame lane) ---
    # Bound over /usr/bin/rpcs3-sa INSTEAD of the AppImage when present: it
    # resolves the title serial from the launch argv, maps it through
    # core_map.tsv (card), and execs the pinned core — a catalog AppImage, or
    # `stock` (ROCKNIX's own rpcs3-sa via the bind script's handle) — or the
    # default (CORE_CATALOG[0], staged as rpcs3-sa.custom). Launch-cadence (no reboot per swap), fail-soft everywhere: any
    # resolution miss execs the default core. Lives on UFS (tiny) so it is
    # bindable at local-fs.target, before the game card stacks; the map and
    # catalog it reads are only needed at LAUNCH time, when the card is up.
if [ "$ETK_CORE_SWAP" = "1" ]; then
cat << 'WRAP' > /storage/.config/etk-rpcs3-launch.sh
#!/bin/bash
# ETK RPCS3 launch wrapper — per-title CORE swap (TUNING > CORE).
# Generated by install.sh STEP 6.55 — do not hand-edit (reinstall regenerates).
source /storage/games-internal/roms/etk/scripts/env.sh 2>/dev/null

DEFAULT=/storage/rpcs3/rpcs3-sa.custom
TARGET="$DEFAULT"
TOKEN=$(head -n1 "$DEFAULT.src" 2>/dev/null | tr -d '\t\r')
[ -z "$TOKEN" ] && TOKEN="default"
# ROCKNIX's own rpcs3-sa: the bind below hides it at /usr/bin/rpcs3-sa (that path
# IS this wrapper), so etk-rpcs3-bind.sh keeps a handle on the squashfs original.
STOCK_SA=/run/etk-rpcs3-stock/bin/rpcs3-sa

# Serial from argv. PKG launches carry /game/<ID>/ in the boot path and ISO
# names may carry an ID tag — the bare regex covers both; launcher files
# (.psn content, .m3u first line) and games.yml are the fallback lanes
# (mirrors resolve_game_id's ISO logic, but argv-driven: at launch time the
# Sentry has not resolved this session yet, so SHM is not ground truth).
SERIAL=""
for a in "$@"; do
    s=$(printf '%s\n' "$a" | grep -oE '[A-Z]{4}-?[0-9]{5}' | head -n 1 | tr -d '-')
    [ -n "$s" ] && { SERIAL="$s"; break; }
done
if [ -z "$SERIAL" ]; then
    GY=/storage/.config/rpcs3/games.yml
    for a in "$@"; do
        s=""
        case "$a" in
            *.psn) s=$(grep -oE '[A-Z]{4}[0-9]{5}' "$a" 2>/dev/null | head -n 1) ;;
            *.m3u) b=$(head -n 1 "$a" 2>/dev/null | tr -d '\r')
                   s=$(printf '%s\n' "$b" | grep -oE '[A-Z]{4}-?[0-9]{5}' | head -n 1 | tr -d '-')
                   [ -z "$s" ] && [ -n "$b" ] && s=$(grep -F "$(basename "$b")" "$GY" 2>/dev/null | grep -oE '^[A-Z]{4}[0-9]{5}' | head -n 1)
                   ;;
            *.iso|*.ISO) s=$(grep -F "$(basename "$a")" "$GY" 2>/dev/null | grep -oE '^[A-Z]{4}[0-9]{5}' | head -n 1) ;;
        esac
        [ -n "$s" ] && { SERIAL="$s"; break; }
    done
fi

if [ -n "$SERIAL" ] && [ -f "${RPCS3_CORE_MAP:-}" ]; then
    PICK=$(awk -F'\t' -v s="$SERIAL" '$1==s {print $2; exit}' "$RPCS3_CORE_MAP" 2>/dev/null)
    if [ "$PICK" = "stock" ]; then
        # STOCK pin (TUNING > CORE `stock`): exec the handle — never this wrapper
        # itself (a handle that resolves here would loop). No handle = the default, logged.
        if [ -x "$STOCK_SA" ] && ! [ "$STOCK_SA" -ef "$0" ]; then
            TARGET="$STOCK_SA"
            TOKEN="stock"
        else
            echo "[$(date '+%H:%M:%S.%N')] CORE WRAPPER: $SERIAL pins stock but the stock handle $STOCK_SA is missing — the default runs" >> "${TRIPWIRE_LOG:-/storage/etk_tripwire.log}" 2>/dev/null
        fi
    # Any pick that is not a staged core — `default`, a legacy `certified` row, a
    # core since removed — runs the default.
    elif [ -n "$PICK" ] && [ -f "${RPCS3_CORES_DIR:-/dev/null}/$PICK" ]; then
        chmod +x "$RPCS3_CORES_DIR/$PICK" 2>/dev/null
        TARGET="$RPCS3_CORES_DIR/$PICK"
        TOKEN="$PICK"
    fi
fi

# HUNT OVERRIDE (docs/AUTONOMY_SPEC.md §4): an Engineer's crash hunt may run THIS title on
# a core / Turnip build it put in emulators/hunt/ / drivers/hunt/ (garage pin). Honoured
# only while the rig grant (tools/hunt/grant.sh) names this title, is unexpired by this
# car's clock (and that clock is not behind its issue time), names this car's USB serial,
# and the operator's Pitstop TOOLS -> Autonomy switch is on. Any miss leaves the choice
# above untouched; the ledger token reads hunt:<name>.
HG=/storage/.config/etk-hunt.grant
if [ -n "$SERIAL" ] && [ -f "$HG" ] && [ "$(cat /storage/.config/etk-autonomy 2>/dev/null)" = "on" ]; then
    hv() { sed -n "s/^$1=//p" "$HG" | head -n 1; }
    NOW=$(date +%s); HEXP=$(hv expires_epoch); HISS=$(hv issued_epoch)
    case "$HEXP$HISS" in *[!0-9]*|"") HEXP=0 ;; esac
    if [ "$(hv game)" = "$SERIAL" ] && [ "$NOW" -lt "${HEXP:-0}" ] && [ "$NOW" -ge $(( ${HISS:-0} - 300 )) ] \
       && [ "$(hv usb_serial)" = "$(cat /sys/kernel/config/usb_gadget/cdc/strings/0x409/serialnumber 2>/dev/null)" ]; then
        HROW=$(awk -F'\t' -v s="$SERIAL" '$1==s {print $2 "\t" $3; exit}' "${RPCS3_CORES_DIR:-/nonexistent}/hunt/override.tsv" 2>/dev/null)
        HCORE=$(printf '%s' "$HROW" | cut -f1); HDRV=$(printf '%s' "$HROW" | cut -f2)
        case "$HCORE" in */*) HCORE="" ;; rpcs3-etk_hunt-*.AppImage) ;; *) HCORE="" ;; esac
        case "$HDRV" in */*) HDRV="" ;; etk_turnip_hunt-*.so) ;; *) HDRV="" ;; esac
        if [ -n "$HCORE" ] && [ -f "$RPCS3_CORES_DIR/hunt/$HCORE" ]; then
            chmod +x "$RPCS3_CORES_DIR/hunt/$HCORE" 2>/dev/null
            TARGET="$RPCS3_CORES_DIR/hunt/$HCORE"
            TOKEN="hunt:$HCORE"
        fi
        if [ -n "$HDRV" ] && [ -f "$ETK_ROOT/drivers/hunt/$HDRV" ]; then
            # the loader reads only this ICD: the system's own manifest, library_path swapped
            SYS_ICD=$(ls /usr/share/vulkan/icd.d/freedreno_icd*.json 2>/dev/null | head -n 1)
            HICD=/tmp/etk-hunt-icd.json
            if [ -n "$SYS_ICD" ] && sed "s#\"library_path\"[^,}]*#\"library_path\": \"$ETK_ROOT/drivers/hunt/$HDRV\"#" "$SYS_ICD" > "$HICD"; then
                export VK_ICD_FILENAMES="$HICD" VK_DRIVER_FILES="$HICD"
                TOKEN="$TOKEN+hunt:$HDRV"
            else
                echo "[$(date '+%H:%M:%S.%N')] CORE WRAPPER: hunt driver $HDRV not applied (no system freedreno ICD)" >> "${TRIPWIRE_LOG:-/storage/etk_tripwire.log}" 2>/dev/null
            fi
        fi
    fi
fi

# Ledger markers (active_tune.txt pattern; PERSISTENT so a PANIC row still
# knows its core + patch set). Fail-silent: attribution must never block a
# launch. The patches marker is ALWAYS rewritten — an empty line overwrites
# a stale prior session's set (this launch runs with what THIS serial pins).
if [ -n "${ACTIVE_CORE_FILE:-}" ]; then
    mkdir -p "$(dirname "$ACTIVE_CORE_FILE")" 2>/dev/null
    printf '%s\n' "$TOKEN" > "$ACTIVE_CORE_FILE.tmp" 2>/dev/null \
        && mv -f "$ACTIVE_CORE_FILE.tmp" "$ACTIVE_CORE_FILE" 2>/dev/null
fi
if [ -n "${ACTIVE_PATCHES_FILE:-}" ]; then
    PATCHSET=""
    if [ -n "$SERIAL" ] && [ -f "${PATCH_PINS_FILE:-}" ]; then
        PATCHSET=$(awk -F'\t' -v s="$SERIAL" '$1==s {print $2; exit}' "$PATCH_PINS_FILE" 2>/dev/null)
    fi
    printf '%s\n' "$PATCHSET" > "$ACTIVE_PATCHES_FILE.tmp" 2>/dev/null \
        && mv -f "$ACTIVE_PATCHES_FILE.tmp" "$ACTIVE_PATCHES_FILE" 2>/dev/null
fi

if [ ! -f "$TARGET" ]; then
    echo "[$(date '+%H:%M:%S.%N')] CORE WRAPPER: target $TARGET missing — launch aborted" >> "${TRIPWIRE_LOG:-/storage/etk_tripwire.log}" 2>/dev/null
    exit 127
fi
exec "$TARGET" "$@"
WRAP
chmod +x /storage/.config/etk-rpcs3-launch.sh
else
rm -f /storage/.config/etk-rpcs3-launch.sh
fi
    # Boot-time resolver: bind the launch wrapper (per-title CORE swap) over
    # stock when a custom build is staged — or the AppImage directly when the
    # wrapper is disabled (ETK_CORE_SWAP=0) — else unbind (idempotent; re-run
    # every boot since bind-mounts don't persist). The wrapper is only ever
    # bound WITH a staged custom build: no default core, no wrapper.
cat << 'BIND' > /storage/.config/etk-rpcs3-bind.sh
#!/bin/sh
CUSTOM=/storage/rpcs3/rpcs3-sa.custom
WRAP=/storage/.config/etk-rpcs3-launch.sh
ACTIVE=/usr/bin/rpcs3-sa
if grep -q " $ACTIVE " /proc/mounts; then
    umount "$ACTIVE" 2>/dev/null || true
fi
# STOCK HANDLE (TUNING > CORE `stock`, 2026-12-02): ROCKNIX's own rpcs3-sa, kept
# reachable for the launch wrapper's per-title stock pin although the bind below
# hides it. A NON-recursive bind of /usr never carries the submounts under its
# source, so $STOCK/bin/rpcs3-sa is the squashfs original even if taken while
# something is bound over $ACTIVE; --make-private stops a later bind over $ACTIVE
# from propagating into it (systemd mounts / shared). Taken before the bind
# below, once per boot (/run is tmpfs), left alone by every re-bind, and taken in
# every mode: the rig-wide RPCS3_APPIMAGE=stock opt-out binds nothing, so stock
# runs as /usr/bin/rpcs3-sa itself and the handle is simply unused. All of /usr,
# not the one file: the binary keeps its ../share and ../lib beside it.
STOCK=/run/etk-rpcs3-stock
if ! grep -q " $STOCK " /proc/mounts; then
    mkdir -p "$STOCK"
    if mount --bind /usr "$STOCK" 2>/dev/null; then
        mount --make-private "$STOCK" 2>/dev/null || umount "$STOCK" 2>/dev/null
    fi
fi
SRC=""
[ -f "$CUSTOM" ] && SRC="$CUSTOM"
[ -f "$CUSTOM" ] && [ -x "$WRAP" ] && SRC="$WRAP"
if [ -n "$SRC" ] && mount --bind "$SRC" "$ACTIVE"; then
    if [ "$SRC" = "$WRAP" ]; then
        echo wrapper > /storage/rpcs3/loaded
    else
        echo custom > /storage/rpcs3/loaded
    fi
else
    echo stock > /storage/rpcs3/loaded
fi
BIND
    chmod +x /storage/.config/etk-rpcs3-bind.sh
cat << 'SVC' > /storage/.config/system.d/etk-rpcs3.service
[Unit]
Description=ETK Custom RPCS3 build selector (bind-mount over stock rpcs3-sa)
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh /storage/.config/etk-rpcs3-bind.sh
ExecStop=/bin/sh -c 'umount /usr/bin/rpcs3-sa 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
SVC
    systemctl daemon-reload
    systemctl enable /storage/.config/system.d/etk-rpcs3.service >/dev/null 2>&1
    systemctl restart etk-rpcs3.service >/dev/null 2>&1
    loaded=$(cat /storage/rpcs3/loaded 2>/dev/null)
    echo "RPCS3_OK loaded=${loaded:-stock}"
RPCS3REMOTE
if grep -q RPCS3_OK "$RPCS3_OUT_FILE"; then
    say "${G}[ETK]${N} $(grep -m1 RPCS3_OK "$RPCS3_OUT_FILE" | sed 's/RPCS3_OK //') (reboot to fully validate)"
else
    say "${Y}[ETK]${N} $(grep -m1 -E 'RPCS3|error|denied' "$RPCS3_OUT_FILE" || echo 'RPCS3 custom-build deploy: no status marker')"
fi
rm -f "$RPCS3_OUT_FILE"

# --- STEP 6.553: NEXT-BOOT BIND MANIFEST (the deploy surface — §0) ---
# 2026-08-27 stock-nuke: an AUTO fetch-fail rm'd rpcs3-sa.custom and this step
# still printed a green "RPCS3_OK loaded=stock" — the surface existed and read
# as success; the whole evening ran unattributable stock. This block is the
# VERDICT, not a status: the bind service restarted above, so 'loaded' is what
# the next boot binds (read truth, not a prediction). It sha-verifies the rig
# copy against the staged source (two builds once collided at identical size —
# only the hash discriminates) and headlines RED any stock resolution the
# operator didn't ask for.
rig_toast 74 "RPCS3 core staging" || true
BIND_RAW=$(ssh $RIG_SSH "loaded=\$(cat /storage/rpcs3/loaded 2>/dev/null); \
    src=\$(head -n1 /storage/rpcs3/rpcs3-sa.custom.src 2>/dev/null | tr -d '\r'); \
    csha=\$(sha256sum /storage/rpcs3/rpcs3-sa.custom 2>/dev/null | cut -d' ' -f1); \
    wrap=no; [ -x /storage/.config/etk-rpcs3-launch.sh ] && wrap=yes; \
    pins=\$(awk -F'\t' '!/^#/ && NF>=2 {n++} END {print n+0}' $ETK_ROOT/emulators/core_map.tsv 2>/dev/null); \
    printf '%s|%s|%s|%s|%s' \"\$loaded\" \"\$src\" \"\$csha\" \"\$wrap\" \"\$pins\"" 2>/dev/null)
BIND_LOADED=$(printf '%s' "$BIND_RAW" | cut -d'|' -f1)
BIND_SRC=$(printf '%s' "$BIND_RAW" | cut -d'|' -f2)
BIND_SHA=$(printf '%s' "$BIND_RAW" | cut -d'|' -f3)
BIND_WRAP=$(printf '%s' "$BIND_RAW" | cut -d'|' -f4)
BIND_PINS=$(printf '%s' "$BIND_RAW" | cut -d'|' -f5)
say "${G}[ETK]${N} NEXT-BOOT BIND: rpcs3-sa -> ${BIND_LOADED:-unknown} | default: ${BIND_SRC:-none} | wrapper: ${BIND_WRAP:-?} | per-title pins: ${BIND_PINS:-0}"
if [ "$RPCS3_STAGE_MODE" = "stock" ]; then
    [ "$BIND_LOADED" = "stock" ] \
        && say "${G}[ETK]${N} NEXT-BOOT BIND: stock resolution honors the etk.conf opt-out." \
        || say "${Y}[ETK]${N} NEXT-BOOT BIND: opt-out is 'stock' but the rig still binds '${BIND_LOADED:-unknown}'."
else
    case "$BIND_LOADED" in
        wrapper|custom)
            if [ -n "$RPCS3_STAGE_SRC" ]; then
                WANT_SHA=$(sha256_of "$RPCS3_STAGE_SRC")
                if [ -n "$WANT_SHA" ] && [ "$BIND_SHA" = "$WANT_SHA" ]; then
                    say "${G}[ETK]${N} NEXT-BOOT BIND: rig copy sha-verified against the staged source."
                else
                    say "${R}[ETK] NEXT-BOOT BIND: rig rpcs3-sa.custom sha != the staged source (partial stage / ENOSPC class) — re-run install.${N}"
                fi
            fi
            ;;
        *)
            say "${R}[ETK] NEXT-BOOT BIND: the next boot runs STOCK ROCKNIX RPCS3 — no fork nets, no per-title cores, unattributable ledger.${N}"
            say "${R}[ETK] A custom build was expected (etk.conf RPCS3_APPIMAGE is not 'stock'). Fix the staging failure above and re-run install.${N}"
            ;;
    esac
fi

# --- STEP 6.554: COMMUNITY PATCH FETCH (multigame lane §3) ---
# NOT a new patch system: RPCS3 ships the framework (the upstream community
# patch.yml + per-title enablement in patch_config.yml — the same files the
# desktop GUI manages). This step fetches the official patch file from the
# SAME endpoint the GUI's "Download latest patches" uses (verified against
# fork source: rpcs3.net/compatibility?patch&api=v1&v=<engine-ver>, JSON
# {return_code, version, sha256, patch}) and stages it to the rig's patches
# dir. Cached on /storage = offline-capable; refresh on install cadence.
# Fail-soft: any fetch/verify failure keeps the existing file. GATED on the
# RPCS3 config dir existing — creating it early would make start_rpcs3.sh
# skip its stock-config seed (the STEP 1b lesson). Kill-switch ETK_PATCH_FETCH=0.
rig_toast 78 "RPCS3 core staging" || true
if [ "${ETK_PATCH_FETCH:-1}" = "1" ]; then
    if ssh $RIG_SSH "[ -d /storage/.config/rpcs3 ]" 2>/dev/null; then
        RIG_PATCH_SHA=$(ssh $RIG_SSH "sha256sum /storage/.config/rpcs3/patches/patch.yml 2>/dev/null | cut -d' ' -f1")
        PATCH_URL="https://rpcs3.net/compatibility?patch&api=v1&v=1.2"
        [ -n "$RIG_PATCH_SHA" ] && PATCH_URL="${PATCH_URL}&sha256=${RIG_PATCH_SHA}"
        PATCH_TMP=$(mktemp /tmp/etk_patchjson_XXXXXX)
        PATCH_YML_TMP=$(mktemp /tmp/etk_patchyml_XXXXXX)
        if curl -fsS --retry 2 -o "$PATCH_TMP" "$PATCH_URL" 2>/dev/null; then
            PATCH_RC=$(python3 - "$PATCH_TMP" "$PATCH_YML_TMP" <<'PYEOF'
import hashlib, json, sys
try:
    data = json.load(open(sys.argv[1]))
    rc = int(data.get("return_code", -255))
    if rc == 1:
        print("UPTODATE"); sys.exit(0)
    if rc != 0:
        print(f"SERVER {rc}"); sys.exit(0)
    if data.get("version") != "1.2":
        print("BADVER"); sys.exit(0)
    patch = data.get("patch") or ""
    want = (data.get("sha256") or "").lower()
    got = hashlib.sha256(patch.encode()).hexdigest()
    if not patch or (want and got != want):
        print("BADSHA"); sys.exit(0)
    open(sys.argv[2], "w").write(patch)
    print("FRESH")
except Exception as e:
    print(f"PARSEFAIL {e.__class__.__name__}")
PYEOF
)
            case "$PATCH_RC" in
                FRESH)
                    ssh $RIG_SSH "mkdir -p /storage/.config/rpcs3/patches" 2>/dev/null
                    if rsync -az "$PATCH_YML_TMP" "$RIG_SSH:/storage/.config/rpcs3/patches/patch.yml" >/dev/null 2>&1; then
                        say "${G}[ETK]${N} Community patch file updated (rpcs3.net, sha-verified) — TUNING > PATCH surfaces per-title toggles"
                    else
                        say "${Y}[ETK]${N} Community patch file fetched but staging failed — existing file kept."
                    fi
                    ;;
                UPTODATE)
                    say "${G}[ETK]${N} Community patch file already up to date."
                    ;;
                *)
                    say "${Y}[ETK]${N} Community patch fetch skipped ($PATCH_RC) — existing file kept."
                    ;;
            esac
        else
            say "${Y}[ETK]${N} Community patch fetch failed (offline?) — existing file kept."
        fi
        rm -f "$PATCH_TMP" "$PATCH_YML_TMP"
    else
        say "${Y}[ETK]${N} RPCS3 config dir not seeded yet (no game launched) — patch fetch deferred to next install."
    fi
fi

# --- STEP 6.5545: GT6 BUNDLED PATCHES (0.10.0, 120Hz Edition) ---
# ARMSX3 1.0.8 ships illusion's "Disable MLAA" + "Disable Motion Blur" for every
# Gran Turismo 6 v01.22 executable: with MLAA on, GT6 falls to 1 fps minutes in
# and wedges the RSX on a label nothing clears; without the blur patch replays and
# track intros render black. Our core (1.0.4 base) loads <TITLE_ID>_patch.yml from
# the patches dir, so the kit ships the file (config/patches/BCUS98296_patch.yml,
# pushed at STEP 4) and enables both ONCE -- bin/etk_patch_seed.py keeps a marker,
# so a later TUNING > PATCH choice stands. Same gate as the fetch above: only once
# /storage/.config/rpcs3 exists (the STEP 1b stock-config seed trap). Kill-switch
# ETK_GT6_PATCHES=0 removes the file and the rows the seed wrote. The kit's GT6
# tune already runs Write/Read Color Buffers off, which Disable MLAA requires.
# Harness: tools/test_patch_seed.py. PS port: not yet carried (TODO by marker).
if [ "${ETK_GT6_PATCHES:-1}" = "1" ]; then
    if ssh $RIG_SSH "[ -d /storage/.config/rpcs3 ]" 2>/dev/null; then
        SEED_OUT=$(ssh $RIG_SSH ". '$ETK_ROOT/scripts/env.sh' >/dev/null 2>&1; python3 '$ETK_ROOT/bin/etk_patch_seed.py' --serial BCUS98296 --file '$ETK_ROOT/config/patches/BCUS98296_patch.yml'" 2>&1 | tail -1)
        case "$SEED_OUT" in
            *"deployed + enabled"*) say "${G}[ETK]${N} GT6 bundled patches: ${SEED_OUT#PATCH_SEED BCUS98296: }" ;;
            *"already seeded"*)     say "${G}[ETK]${N} GT6 bundled patches: file refreshed; your TUNING > PATCH choices stand." ;;
            *)                      say "${Y}[ETK]${N} GT6 bundled patches: ${SEED_OUT:-no verdict from the rig} (TUNING > PATCH still works)." ;;
        esac
    else
        say "${Y}[ETK]${N} GT6 bundled patches deferred: RPCS3 config dir not seeded yet (no game launched)."
    fi
else
    ssh $RIG_SSH ". '$ETK_ROOT/scripts/env.sh' >/dev/null 2>&1; python3 '$ETK_ROOT/bin/etk_patch_seed.py' --serial BCUS98296 --file /dev/null --remove" >/dev/null 2>&1
    say "${G}[ETK]${N} GT6 bundled patches removed (kill-switch ETK_GT6_PATCHES=0)."
fi

# --- STEP 6.56: RPCS3 runtime env flags (profile.d vector) ---
# Runtime-gated switches for custom RPCS3 builds (e.g. the #11912 probe/fix
# vars). Same injection vector as the Turnip dials (start_rpcs3.sh sources
# /etc/profile -> profile.d at every game launch); NOT a Turnip dial, so it
# does not touch active_tune.txt / tune_tag. Empty flag => entry removed.
rig_toast 82 "Support services" || true
if [ -n "${RPCS3_ENV_FLAGS:-}" ]; then
    RPCS3_FLAGS_EXPORTS=""
    for kv in $RPCS3_ENV_FLAGS; do
        RPCS3_FLAGS_EXPORTS="${RPCS3_FLAGS_EXPORTS}export ${kv}\n"
    done
    printf "$RPCS3_FLAGS_EXPORTS" | ssh $RIG_SSH "cat > /storage/.config/profile.d/096-etk-rpcs3-flags" 2>/dev/null \
        && say "${G}[ETK]${N} RPCS3 env flags injected: ${RPCS3_ENV_FLAGS}" \
        || say "${Y}[ETK]${N} Failed to write RPCS3 env flags (096-etk-rpcs3-flags)."
else
    ssh $RIG_SSH "rm -f /storage/.config/profile.d/096-etk-rpcs3-flags" 2>/dev/null
fi

# --- STEP 6.565: SHIPPED TURNIP DIAL (0.9.0) ---
# A rig with no Turnip dial runs at "no barrier" — stock behaviour, and not
# what the release certifies. Seed the kit's default (config/097-etk-turnip-
# dials.default: TU_DEBUG=zlatez) ONLY where no dial exists; a dial the DRIVER
# tab wrote is the operator's and is never touched. Both halves of the
# attribution chain are written — the profile.d file the driver reads AND
# active_tune.txt the postmortem stamps — so the first session is ledgered
# under the dial it actually ran, not "default". Kill-switch:
# ETK_TURNIP_DIAL_SEED=0. Fail-soft: a miss here leaves the rig playable.
if [ "${ETK_TURNIP_DIAL_SEED:-1}" != "0" ] && [ -f ./config/097-etk-turnip-dials.default ]; then
    if ssh $RIG_SSH "test -f /storage/.config/profile.d/097-etk-turnip-dials" 2>/dev/null; then
        tui_log "Turnip dial present on rig — shipped default not applied"
    else
        _DIAL_TAG=$(sed -n 's/^# tune_tag: //p' ./config/097-etk-turnip-dials.default | head -1)
        if scp -q ./config/097-etk-turnip-dials.default "$RIG_SSH:/storage/.config/profile.d/097-etk-turnip-dials" 2>/dev/null \
           && ssh $RIG_SSH "mkdir -p $ETK_ROOT/etk_telemetry && printf '%s\n' '${_DIAL_TAG:-default}' > $ETK_ROOT/etk_telemetry/active_tune.txt" 2>/dev/null; then
            say "${G}[ETK]${N} Shipped Turnip dial seeded (${_DIAL_TAG:-?}) — no dial existed on the rig."
        else
            say "${Y}[ETK]${N} Could not seed the shipped Turnip dial (rig stays at no-barrier; set it in Pitstop DRIVER)."
        fi
    fi
fi

# --- STEP 6.57: RETIRE the audio watchdog (SM8250 silent-boot fixed in kernel) ---
# The SM8250 silent-boot probe race (~1 in 4 boots: q6afe/ADSP clock-vote race
# kills the va_macro probe → whole LPASS chain parks in deferred-probe → dummy
# sink → silent boot) is now fixed at the ROOT in the ROCKNIX-GTK kernel (patch
# 0002-q6afe-vote-probe-race, KERNEL.rocknix-gtk-20260706-audiofix0, shipped by
# STEP 6.4 + etk.conf KERNEL_IMAGE): the vote retries in place until the ADSP is
# ready, so no userspace revive is needed. The old etk-audio-watchdog.service +
# scripts/audio_watchdog.sh are RETIRED (2026-07-07). This step actively tears
# the unit down on rigs that still carry it from an earlier install (idempotent
# — a no-op once gone). SCOPE: this is ONLY the card-STARTUP workaround; the
# stutter/underrun telemetry (ledger aud= from the RPCS3 fork's
# /dev/shm/rpcs3_audio_stat) is a SEPARATE mechanism and is untouched.
ssh $RIG_SSH "sh -s" > /dev/null 2>&1 <<'AUDIOWDREMOTE'
    systemctl disable --now etk-audio-watchdog.service >/dev/null 2>&1
    rm -f /storage/.config/system.d/etk-audio-watchdog.service
    rm -f /storage/.config/system.d/multi-user.target.wants/etk-audio-watchdog.service
    rm -f /storage/games-internal/roms/etk/scripts/audio_watchdog.sh
    systemctl reset-failed etk-audio-watchdog.service >/dev/null 2>&1
    systemctl daemon-reload
AUDIOWDREMOTE
say "${G}[ETK]${N} Audio watchdog retired (SM8250 silent-boot fixed in the GTK kernel)"

# ==========================================================
# STEP 6.6: POWER PROFILE APPLIER (CPU/GPU gov + clock pinning)
# ==========================================================
# Pitstop's POWER tab writes /storage/etk-power/profile (path<TAB>value lines).
# sysfs power knobs reset on reboot, so a boot oneshot re-applies them — same
# self-skipping pattern as etk-turnip.service. GATED: no profile => unit skips,
# stock thermal_d governor management is unchanged (zero effect until opted in).
# The POWER schema (power_profiles.json) is pushed with the other config in STEP 4.
rig_toast 84 "Support services" || true
ssh $RIG_SSH "sh -s" > /dev/null 2>&1 <<'POWERREMOTE'
    mkdir -p /storage/.config/system.d/ /storage/etk-power
cat << 'APPLY' > /storage/.config/etk-power-apply.sh
#!/bin/sh
# ETK POWER applier — re-applies the saved gov/clock profile at boot (sysfs power
# knobs reset on reboot). Reads path<TAB>value lines; '#' lines are records/ignored.
PROFILE="${ETK_POWER_PROFILE:-/storage/etk-power/profile}"
[ -f "$PROFILE" ] || exit 0
TAB=$(printf '\t')
while IFS="$TAB" read -r path val; do
    case "$path" in '#'*|'') continue ;; esac
    [ -w "$path" ] && printf '%s' "$val" > "$path" 2>/dev/null
done < "$PROFILE"
EOFLINE=$(grep -c . "$PROFILE" 2>/dev/null)
echo "etk-power applied $(grep -c "$TAB" "$PROFILE" 2>/dev/null) knob writes from $PROFILE"
# THE GOVERNOR HAS TO REACH THE GAME (2026-10-11, GT5 hunt): ROCKNIX's runemu.sh applies
# `cpugovernor` for the platform at EVERY launch (falling back to system.cpugovernor=ondemand),
# after this boot write -- so POWER race's `performance` never reached a running game. Hand the
# profile's CPU governor to ROCKNIX's own per-platform setting, through ROCKNIX's own set_setting
# (bash-only: it uses [[ =~ ]] and silently no-ops under BusyBox sh).
GOV=$(awk '$1=="#" && $2=="knob" && $3=="cpu_gov" {print $4; exit}' "$PROFILE")
FUNCS="${ETK_ROCKNIX_FUNCS:-/etc/profile.d/001-functions}"
if [ -n "$GOV" ] && [ -r "$FUNCS" ] && command -v bash >/dev/null 2>&1; then
    bash -c '. "$1" && set_setting ps3.cpugovernor "$2"' _ "$FUNCS" "$GOV" >/dev/null 2>&1 \
        && echo "etk-power: ROCKNIX ps3.cpugovernor=$GOV (applied by runemu at each PS3 launch)"
fi
APPLY
    chmod +x /storage/.config/etk-power-apply.sh
cat << 'SVC' > /storage/.config/system.d/etk-power.service
[Unit]
Description=ETK POWER profile (CPU/GPU gov + clock re-apply at boot)
After=multi-user.target
ConditionPathExists=/storage/etk-power/profile

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh /storage/.config/etk-power-apply.sh

[Install]
WantedBy=multi-user.target
SVC
    systemctl daemon-reload
    systemctl enable /storage/.config/system.d/etk-power.service >/dev/null 2>&1
POWERREMOTE
say "${G}[ETK]${N} POWER applier deployed (etk-power.service — self-skips until a profile is set)"

# ==========================================================
# STEP 6.65: PANIC BLACK BOX (pstore harvester + kmsg flight recorder)
# ==========================================================
# READ side only: bin/blackbox_d.py harvests /sys/fs/pstore at every boot
# (previous panic's ramoops dumps -> etk_telemetry/blackbox/) and then tails
# /dev/kmsg to persistent storage as the lead-up flight recorder. Harmless
# when ramoops is unarmed. The WRITE side (reserve_mem= grub-cmdline token +
# module confs) is operator-armed ONCE via scripts/arm_blackbox.sh and cold-
# boot validated — install.sh NEVER edits grub. This step only detects DRIFT:
# module confs present but the live cmdline missing the token means a ROCKNIX
# update reverted grub.cfg — warn loudly, operator re-runs the armer.
rig_toast 86 "Support services" || true
BB_OUT_FILE=$(mktemp /tmp/etk_blackbox_XXXXXX)
ssh $RIG_SSH "sh -s" > "$BB_OUT_FILE" 2>&1 << 'BLACKBOXREMOTE'
    mkdir -p /storage/.config/system.d/
cat << 'SVC' > /storage/.config/system.d/etk-blackbox.service
[Unit]
Description=ETK Panic Black Box (pstore harvest + kmsg flight recorder)
# After= must include etk-sd-rebind: the recorder writes under /storage/games-internal, which
# the rebind mounts AFTER local-fs on this rig. Racing it means the log is created in the
# UNDERLYING sda25 directory and silently shadowed by the mount — the fd keeps writing into a
# file nothing can see, and the panic lead-up is lost (cost 5 boots of forensics, 2026-08-11;
# recovered from the underlay via a bind-mount peek). Ordering against a unit that does not
# exist on a given rig is harmless — systemd ignores unknown units in After=.
After=local-fs.target systemd-modules-load.service rocknix-automount.service etk-sd-rebind.service

[Service]
Type=simple
ExecStart=/usr/bin/python3 /storage/games-internal/roms/etk/bin/blackbox_d.py
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
SVC
    systemctl daemon-reload
    systemctl enable /storage/.config/system.d/etk-blackbox.service >/dev/null 2>&1
    systemctl restart etk-blackbox.service >/dev/null 2>&1
    sleep 1
    systemctl is-active etk-blackbox.service >/dev/null 2>&1 && echo "BLACKBOX_OK" || echo "BLACKBOX_FAIL"
    # Drift tripwire: the working blackbox value on THIS SoC is panic auto-reboot
    # (RAM-dump capture is FALSIFIED — DDR scrambling; see arm_blackbox.sh). ANY
    # panic=N arms auto-reboot, so gate on the PRESENCE of a panic reboot token,
    # not a specific value: the GTK kernel grub entries bake panic=30 by
    # construction (STEP 6.4 + the Tier-I image), while arm_blackbox.sh writes
    # panic=10 onto stock entries — both are "armed". Hardcoding panic=10 here
    # false-warned on every GTK-default boot. Only a boot with NO panic= (stock
    # kernel, unarmed) needs the armer. ROCKNIX updates revert grub, so re-check
    # the live cmdline each install.
    if grep -qE 'panic=[1-9][0-9]*' /proc/cmdline; then
        echo "BLACKBOX_ARMED"
    else
        echo "BLACKBOX_UNARMED"
    fi
BLACKBOXREMOTE
if grep -q BLACKBOX_OK "$BB_OUT_FILE"; then
    say "${G}[ETK]${N} Panic Black Box recorder deployed (etk-blackbox.service)"
else
    say "${Y}[ETK]${N} Panic Black Box service failed to start — check journalctl -u etk-blackbox on the rig."
fi
if grep -q BLACKBOX_UNARMED "$BB_OUT_FILE" && [ "${K_CHAIN:-}" = "abl" ]; then
    say "${Y}[ETK]${N} No panic auto-reboot token in the live cmdline: this boot ran a stock boot.img."
    say "${Y}[ETK]${N} Under ROCKNIX-ABL the token is baked at mint (the GTK boot.img carries panic=30);"
    say "${Y}[ETK]${N} arm_blackbox.sh (a grub editor) does not apply — deploy the GTK boot.img and cold boot."
elif grep -q BLACKBOX_UNARMED "$BB_OUT_FILE" && [ "${K_CHAIN:-}" = "bls" ]; then
    say "${Y}[ETK]${N} No panic auto-reboot token in the live cmdline: this boot ran a stock entry."
    say "${Y}[ETK]${N} Under OpenABL the token is in etk-gtk.conf's options; cold boot that entry."
elif grep -q BLACKBOX_UNARMED "$BB_OUT_FILE"; then
    say "${Y}[ETK]${N} No panic auto-reboot token in the live cmdline (stock-kernel boot, or a"
    say "${Y}[ETK]${N} ROCKNIX update reverted grub). The GTK kernel bakes panic=30; on a stock"
    say "${Y}[ETK]${N} boot run scripts/arm_blackbox.sh, then reboot on-device."
fi
rm -f "$BB_OUT_FILE"

# ==========================================================
# STEP 6.7: DP-MIRROR DAEMON (USB video-out / capture-card mirror)
# ==========================================================
# When the external DisplayPort (DP-over-USB-C) links, bin/dpmirror_d.sh runs
# wl-mirror to duplicate the internal panel onto it so a capture card / OBS sees
# the game while the operator keeps playing on the handheld. Cooperates with
# ROCKNIX's stock /usr/bin/output_monitor "TV mode": re-enables the internal
# panel and pins the game workspace to it, then mirrors. Idle (zero effect) until
# a DP sink links — and DP only links in the Type-C "normal" orientation (kernel
# AUX/SBU bug; reverse = no link = no mirror, see project_rocknix_usb_dp_videoout).
# TWO knobs, never one (2026-10-09). ETK_DP_MIRROR is the daemon's LIVE MODE,
# read from etk.conf every few seconds: 1 = mirror (both screens), 0 =
# record-only (game native on DP-1) -- record-only NEEDS the daemon.
# ETK_DP_MIRROR_DAEMON is the install-time kill-switch: 0 = disable + remove the
# unit (persists across boots; shape mirrors STEP 6.75). Long-running;
# Restart=always. History: 2026-08-08 (edd93d8) made a kill-switch real for the
# -0.4.x plug tests (the daemon's pad-heal reacts to every plug edge) but put it
# on ETK_DP_MIRROR=0, so choosing record-only per etk.conf.example silently
# removed the daemon record-only depends on. The PowerShell port always
# deploys and treats the knob as the mode -- it was right all along.
rig_toast 88 "Support services" || true
if [ "${ETK_DP_MIRROR_DAEMON:-1}" = "1" ]; then
ssh $RIG_SSH "sh -s" > /dev/null 2>&1 <<'DPMIRRORREMOTE'
    mkdir -p /storage/.config/system.d/
cat << 'SVC' > /storage/.config/system.d/etk-dpmirror.service
[Unit]
Description=ETK DP-mirror (mirror internal panel to external DisplayPort for capture/OBS)
After=multi-user.target

[Service]
Type=simple
ExecStart=/bin/bash /storage/games-internal/roms/etk/bin/dpmirror_d.sh
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
SVC
    systemctl daemon-reload
    systemctl enable /storage/.config/system.d/etk-dpmirror.service >/dev/null 2>&1
    systemctl restart etk-dpmirror.service >/dev/null 2>&1
    systemctl is-active --quiet etk-dpmirror.service && echo "DPMIRROR_OK" || echo "DPMIRROR_FAIL"
DPMIRRORREMOTE
say "${G}[ETK]${N} DP-mirror daemon deployed (etk-dpmirror.service — idle until a capture display links on DP-1; mode $([ "${ETK_DP_MIRROR:-1}" = "1" ] && echo mirror || echo record-only), ETK_DP_MIRROR read live)"
else
    ssh $RIG_SSH "systemctl disable --now etk-dpmirror.service >/dev/null 2>&1; rm -f /storage/.config/system.d/etk-dpmirror.service; systemctl daemon-reload" 2>/dev/null
    say "${G}[ETK]${N} DP-mirror daemon removed (kill-switch ETK_DP_MIRROR_DAEMON=0 — persists across boots)"
fi

# ==========================================================
# STEP 6.72: USB-NET HEAL (ROCKNIX 20261001 half-configured NCM gadget)
# ==========================================================
# The rig's USB link is the kit's primary control path. On 20261001 ROCKNIX's
# `usbgadget --start` binds the NCM gadget to the UDC, then dies on its own
# `udevadm wait --settle` 5 s timeout (set -e leaked from prepare_usb_network):
# the host enumerates the rig but never gets a carrier (car12: 7/7 boots). The
# queue is held by ROCKNIX's 99-hdmi.rules -> hdmi_sense -> pactl, which reaches
# the pulse socket before pipewire-pulse is up and waits out libpulse's 30 s
# timeout (manual §0 USB-net row). This oneshot runs after the ES autostart:
# healthy gadget (bound + an inet address) = log + exit 0; half-configured =
# re-run the OS's own `usbgadget stop; usbgadget start cdc`. A no-op on a rig
# not in network mode and on a tree without usbgadget (ConditionPathExists).
# Cold-boot VALIDATED car12 2026-10-08 19:53 (HALF-CONFIGURED 15.0 s -> HEALED
# 21.3 s) as tools/usbnet_heal.sh's disposable stage; that tool keeps the
# instruments (status/verify) and now stages THESE bodies (one source).
# Kill-switch ETK_USBNET_HEAL=0 removes it. Harness: tools/test_usbnet_heal.sh.
# ==========================================================
if [ "${ETK_USBNET_HEAL:-1}" = "1" ]; then
    HEAL_OUT=$(ssh $RIG_SSH "sh -s" 2>&1 <<'USBNETHEALREMOTE'
mkdir -p /storage/.config/custom_scripts /storage/.config/system.d
cat << 'USBNETHEAL' > /storage/.config/custom_scripts/etk-usbnet-heal.sh
#!/bin/sh
# etk-usbnet-heal (ETK install.sh STEP 6.72): ROCKNIX usbgadget --start can die on its
# `udevadm wait --settle` timeout (set -e leaked from prepare_usb_network) AFTER binding the
# NCM gadget, leaving the host a carrier-less link. Re-run the OS's own start path.
LOG=/storage/etk_usbnet_heal.log
G=/sys/kernel/config/usb_gadget/cdc
log() { echo "$(date "+%F %T") [$(cut -d" " -f1 /proc/uptime)s] $*" >> "$LOG"; echo "[etk-usbnet-heal] $*"; }
USB_MODE=""
[ -r /storage/.cache/usbgadget/usbgadget.conf ] && . /storage/.cache/usbgadget/usbgadget.conf
if [ "$USB_MODE" != "cdc" ]; then log "USB_MODE=${USB_MODE:-unset}: not network mode, nothing to heal"; exit 0; fi
UDC=$(cat $G/UDC 2>/dev/null); IF=$(cat $G/functions/ncm.usb0/ifname 2>/dev/null)
QUEUE=$([ -e /run/udev/queue ] && echo busy || echo empty)
if [ -n "$UDC" ] && [ -n "$IF" ] && ip addr show "$IF" 2>/dev/null | grep -q "inet "; then
    log "healthy: $IF has an address, UDC=$UDC (udev queue $QUEUE)"; exit 0
fi
log "HALF-CONFIGURED: UDC=\"${UDC}\" iface=\"${IF}\" no inet, udhcpd=$(pgrep udhcpd >/dev/null && echo up || echo down), udev queue $QUEUE -> usbgadget stop; usbgadget start cdc"
/usr/bin/usbgadget stop
/usr/bin/usbgadget start cdc; RC=$?
UDC=$(cat $G/UDC 2>/dev/null); IF=$(cat $G/functions/ncm.usb0/ifname 2>/dev/null)
ADDR=$(ip addr show "$IF" 2>/dev/null | awk "/inet /{print \$2}" | head -1)
if [ -n "$UDC" ] && [ -n "$ADDR" ] && pgrep udhcpd >/dev/null; then
    log "HEALED: start rc=$RC UDC=$UDC $IF $ADDR udhcpd up"; exit 0
fi
log "HEAL FAILED: start rc=$RC UDC=\"$UDC\" iface=\"$IF\" addr=\"$ADDR\" udhcpd=$(pgrep udhcpd >/dev/null && echo up || echo down)"; exit 1
USBNETHEAL
chmod +x /storage/.config/custom_scripts/etk-usbnet-heal.sh
cat << 'USBNETUNIT' > /storage/.config/system.d/etk-usbnet-heal.service
[Unit]
Description=ETK USB-net heal (ROCKNIX usbgadget --start half-configured gadget)
# After the ES autostart that runs usbgadget --start (081). Unknown units in After=
# are ignored harmlessly on a tree that lacks them.
After=rocknix-autostart.service
ConditionPathExists=/usr/bin/usbgadget

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh /storage/.config/custom_scripts/etk-usbnet-heal.sh

[Install]
WantedBy=rocknix.target
USBNETUNIT
systemctl daemon-reload
systemctl enable /storage/.config/system.d/etk-usbnet-heal.service >/dev/null 2>&1
sh -n /storage/.config/custom_scripts/etk-usbnet-heal.sh && [ "$(systemctl is-enabled etk-usbnet-heal.service 2>/dev/null)" = enabled ] \
    && echo "USBNETHEAL_OK last=$(tail -n1 /storage/etk_usbnet_heal.log 2>/dev/null | cut -c1-90)" || echo "USBNETHEAL_FAIL"
USBNETHEALREMOTE
)
    if printf '%s' "$HEAL_OUT" | grep -q USBNETHEAL_OK; then
        say "${G}[ETK]${N} USB-net heal armed (etk-usbnet-heal.service — repairs a half-configured NCM gadget at boot; log /storage/etk_usbnet_heal.log)"
    else
        say "${Y}[WARN] USB-net heal did not verify ($(printf '%s' "$HEAL_OUT" | tail -n1)) — the USB link may come up carrier-less on 20261001; WiFi still works.${N}"
    fi
else
    ssh $RIG_SSH "systemctl disable etk-usbnet-heal.service >/dev/null 2>&1; rm -f /storage/.config/system.d/etk-usbnet-heal.service /storage/.config/custom_scripts/etk-usbnet-heal.sh; systemctl daemon-reload" 2>/dev/null
    say "${G}[ETK]${N} USB-net heal removed (kill-switch ETK_USBNET_HEAL=0)"
fi

# ==========================================================
# STEP 6.74: UFS CLOCK PIN (the GT5 SoC-freeze fix, 2026-10-11)
# ==========================================================
# GT5 (BCUS98114) froze the whole SoC at track loads -- every core stopped at once, the
# kernel printed nothing (full kmsg in ramoops that survives the reset), and a firmware
# watchdog warm-reset it ~7 s later (N=8, Hunt_GT5_20261011.md). ufshcd's clock SCALING
# (devfreq 37.5 <-> 300 MHz, a frequency + gear switch on a bus master) was the trigger:
# with deep idle off it still died at the load; with the UFS clock pinned it got through and
# raced (hunt-20261011-gt5arms B1). This oneshot writes ufshcd's own switch,
# clkscale_enable=0 (clocks held at max, no scaling; clock GATING stays on), on every
# *.ufshc at boot. A no-op without a UFS host (card-only boards). Costs some idle power.
# Pitstop POWER "UFS clock scaling" writes the same attribute (its default = pinned).
# Kill-switch ETK_UFS_PIN=0 removes it (scaling back at the next boot). Harness:
# tools/test_ufs_pin.py.
# ==========================================================
if [ "${ETK_UFS_PIN:-1}" = "1" ]; then
    UFS_OUT=$(ssh $RIG_SSH "sh -s" 2>&1 <<'UFSPINREMOTE'
mkdir -p /storage/.config/custom_scripts /storage/.config/system.d
cat << 'UFSPIN' > /storage/.config/custom_scripts/etk-ufs-pin.sh
#!/bin/sh
# etk-ufs-pin (ETK install.sh STEP 6.74): hold the UFS host's clocks at max (no clock
# scaling) -- GT5's SoC freeze at track loads (Hunt_GT5_20261011.md). Gating stays on.
ROOT="${ETK_SYSFS_ROOT:-}"
LOG="${ETK_UFS_PIN_LOG:-/storage/etk_ufs_pin.log}"
log() { echo "$(date "+%F %T") [$(cut -d" " -f1 /proc/uptime 2>/dev/null)s] $*" >> "$LOG"; echo "[etk-ufs-pin] $*"; }
n=0
for d in "$ROOT"/sys/bus/platform/devices/*.ufshc; do
    [ -e "$d/clkscale_enable" ] || continue
    n=$((n + 1))
    before=$(cat "$d/clkscale_enable" 2>/dev/null)
    echo 0 > "$d/clkscale_enable" 2>/dev/null
    after=$(cat "$d/clkscale_enable" 2>/dev/null)
    f=$(cat "$ROOT/sys/class/devfreq/${d##*/}/cur_freq" 2>/dev/null)
    if [ "$after" = 0 ]; then log "${d##*/}: clkscale_enable $before -> 0 (PINNED, cur_freq ${f:-?})"
    else log "${d##*/}: clkscale_enable $before -> ${after:-?} (PIN FAILED)"; fi
done
[ "$n" -gt 0 ] || log "no ufshc with clkscale_enable: nothing to pin"
exit 0
UFSPIN
chmod +x /storage/.config/custom_scripts/etk-ufs-pin.sh
cat << 'UFSPINUNIT' > /storage/.config/system.d/etk-ufs-pin.service
[Unit]
Description=ETK UFS clock pin (no ufshcd clock scaling: the GT5 SoC-freeze fix)

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh /storage/.config/custom_scripts/etk-ufs-pin.sh

[Install]
WantedBy=rocknix.target
UFSPINUNIT
systemctl daemon-reload
systemctl enable /storage/.config/system.d/etk-ufs-pin.service >/dev/null 2>&1
/bin/sh /storage/.config/custom_scripts/etk-ufs-pin.sh >/dev/null 2>&1
sh -n /storage/.config/custom_scripts/etk-ufs-pin.sh && [ "$(systemctl is-enabled etk-ufs-pin.service 2>/dev/null)" = enabled ] \
    && echo "UFSPIN_OK last=$(tail -n1 /storage/etk_ufs_pin.log 2>/dev/null | cut -c1-110)" || echo "UFSPIN_FAIL"
UFSPINREMOTE
)
    if printf '%s' "$UFS_OUT" | grep -q UFSPIN_OK; then
        say "${G}[ETK]${N} UFS clock pinned (etk-ufs-pin.service — no ufshcd clock scaling, the GT5 freeze fix; $(printf '%s' "$UFS_OUT" | grep UFSPIN_OK | sed 's/.*last=//'))"
    else
        say "${Y}[WARN] UFS clock pin did not verify ($(printf '%s' "$UFS_OUT" | tail -n1)) — GT5 may freeze the SoC at track loads.${N}"
    fi
else
    ssh $RIG_SSH "systemctl disable etk-ufs-pin.service >/dev/null 2>&1; rm -f /storage/.config/system.d/etk-ufs-pin.service /storage/.config/custom_scripts/etk-ufs-pin.sh; systemctl daemon-reload" 2>/dev/null
    say "${G}[ETK]${N} UFS clock pin removed (kill-switch ETK_UFS_PIN=0; stock clock scaling from the next boot)"
fi

# ==========================================================
# STEP 6.77: USB WAKE OFF (lid-close / power-key sleep that holds, 2026-10-11)
# ==========================================================
# With a USB-C cable in, every s2idle suspend bounced back within 0-3 s (car12, lid shut:
# 5 of 6 plus 2 of 2 with only the glue's flag off). Nothing in userspace held it (the only
# inhibitor was NetworkManager's delay lock): the dwc3 controller woke the SoC, its PHY never
# reaching L2 ("port-1 HS-PHY not in L2" at every suspend). Unplugged it held; plugged back
# in with wakeup off on BOTH the qcom glue (a6f8800.usb) and the dwc3 core (a600000.usb) it
# held too, charging. This oneshot writes power/wakeup=disabled on every *.usb platform
# device that has it enabled, at boot AND right before every suspend (sleep.target): every
# UDC bind -- ROCKNIX's usbgadget start, the USB-net heal, Pitlink's attach or a Pitstop
# toggle -- re-arms the dwc3 core's wake (convicted live 2026-10-11: disabled -> pitlink
# restart -> enabled; usbgadget start cdc -> enabled), and Pitlink binds right after this
# unit at boot, so a boot-only run left the cold-booted rig wake-armed. Costs: a USB device
# can no longer wake the rig -- the power key and the lid still do. Kill-switch
# ETK_USB_NOWAKE=0 removes it (stock wake from the next boot). Harness:
# tools/test_usb_nowake.py.
# 2026-10-13 (car12, uncabled): the bounce came back with USB wake off -- the tsens thermal
# sensors woke it. The fan's first step (cluster1 active trip 45 C, hysteresis 5 C) leaves the
# tsens low threshold at 40 C, right at the idle temperature; the SoC cools through it inside
# s2idle, and with the thermal core suspended nothing re-programs the threshold, so the level
# IRQ storms (c263000.thermal-sensor +4k..+47k per suspend, tools/sleep_probe.py) and the
# rig is back in 0.0 s: 4 of 4 power-key/RTC suspends at fan step 1. Same rig, same fan step,
# c263000 + c265000 power/wakeup=disabled: held 57.8 s to the RTC alarm. So *.thermal-sensor
# joins *.usb here. Costs: a temperature crossing no longer wakes a sleeping rig (an idle SoC
# only cools; the tsens hardware critical reset does not need the IRQ).
# ==========================================================
if [ "${ETK_USB_NOWAKE:-1}" = "1" ]; then
    NOWAKE_OUT=$(ssh $RIG_SSH "sh -s" 2>&1 <<'USBNOWAKEREMOTE'
mkdir -p /storage/.config/custom_scripts /storage/.config/system.d
cat << 'USBNOWAKE' > /storage/.config/custom_scripts/etk-usb-nowake.sh
#!/bin/sh
# etk-usb-nowake (ETK install.sh STEP 6.77): the USB controllers and the tsens thermal
# sensors may not wake the SoC -- with a cable in, dwc3 bounced every s2idle suspend back
# within seconds; with the fan on, a SoC cooling through its 40 C threshold storms tsens and
# does the same. Power key + lid still wake it.
ROOT="${ETK_SYSFS_ROOT:-}"
LOG="${ETK_USB_NOWAKE_LOG:-/storage/etk_usb_nowake.log}"
log() { echo "$(date "+%F %T") [$(cut -d" " -f1 /proc/uptime 2>/dev/null)s] $*" >> "$LOG"; echo "[etk-usb-nowake] $*"; }
n=0
for d in "$ROOT"/sys/bus/platform/devices/*.usb "$ROOT"/sys/bus/platform/devices/*.thermal-sensor; do
    [ -e "$d/power/wakeup" ] || continue
    before=$(cat "$d/power/wakeup" 2>/dev/null)
    [ "$before" = enabled ] || continue
    n=$((n + 1))
    echo disabled > "$d/power/wakeup" 2>/dev/null
    after=$(cat "$d/power/wakeup" 2>/dev/null)
    if [ "$after" = disabled ]; then log "${d##*/}: wakeup enabled -> disabled (OFF)"
    else log "${d##*/}: wakeup enabled -> ${after:-?} (OFF FAILED)"; fi
done
[ "$n" -gt 0 ] || log "no wake-enabled USB controller or thermal sensor: nothing to do"
exit 0
USBNOWAKE
chmod +x /storage/.config/custom_scripts/etk-usb-nowake.sh
cat << 'USBNOWAKEUNIT' > /storage/.config/system.d/etk-usb-nowake.service
[Unit]
Description=ETK USB + thermal wake off (dwc3 and tsens no longer bounce s2idle suspends)
# Every gadget bind re-arms dwc3's wake, so this runs again right before EVERY suspend (no
# RemainAfterExit: it goes inactive, and the next sleep.target pulls it in again).
After=etk-usbnet-heal.service etk-pitlink-usb.service
Before=sleep.target

[Service]
Type=oneshot
ExecStart=/bin/sh /storage/.config/custom_scripts/etk-usb-nowake.sh

[Install]
WantedBy=rocknix.target sleep.target
USBNOWAKEUNIT
systemctl daemon-reload
systemctl enable /storage/.config/system.d/etk-usb-nowake.service >/dev/null 2>&1
/bin/sh /storage/.config/custom_scripts/etk-usb-nowake.sh >/dev/null 2>&1
on=$(for d in /sys/bus/platform/devices/*.usb /sys/bus/platform/devices/*.thermal-sensor; do [ "$(cat "$d/power/wakeup" 2>/dev/null)" = enabled ] && echo "${d##*/}"; done)
sh -n /storage/.config/custom_scripts/etk-usb-nowake.sh && [ "$(systemctl is-enabled etk-usb-nowake.service 2>/dev/null)" = enabled ] && [ -z "$on" ] \
    && systemctl list-dependencies sleep.target 2>/dev/null | grep -q etk-usb-nowake \
    && echo "USBNOWAKE_OK last=$(tail -n1 /storage/etk_usb_nowake.log 2>/dev/null | cut -c1-110)" || echo "USBNOWAKE_FAIL still-enabled=${on:-none}"
USBNOWAKEREMOTE
)
    if printf '%s' "$NOWAKE_OUT" | grep -q USBNOWAKE_OK; then
        say "${G}[ETK]${N} USB + thermal wake off (etk-usb-nowake.service, at boot + before every suspend — a cabled or fan-warm rig now stays asleep; power key + lid wake it; $(printf '%s' "$NOWAKE_OUT" | grep USBNOWAKE_OK | sed 's/.*last=//'))"
    else
        say "${Y}[WARN] USB + thermal wake off did not verify ($(printf '%s' "$NOWAKE_OUT" | tail -n1)) — with a USB-C cable in or the fan on, lid-close sleep may bounce straight back.${N}"
    fi
else
    ssh $RIG_SSH "systemctl disable etk-usb-nowake.service >/dev/null 2>&1; rm -f /storage/.config/system.d/etk-usb-nowake.service /storage/.config/custom_scripts/etk-usb-nowake.sh; systemctl daemon-reload" 2>/dev/null
    say "${G}[ETK]${N} USB wake off removed (kill-switch ETK_USB_NOWAKE=0; stock USB wake from the next boot)"
fi

# ==========================================================
# STEP 6.78: mDNS NAME HEAL (the rig answers to <host>.local again, 2026-10-13)
# ==========================================================
# avahi renames itself <host>-2 on a name conflict and never takes the name back, so
# `ssh etk-rig` (SM8250.local) stops resolving until a reboot -- and install.sh's own RIG_SSH
# with it. car8 2026-10-13 11:59:04: the conflict landed in the second wlan0 took its DHCP
# lease and swapped its IPv6 addresses, after an iwd reason-15 re-join (WiFiHandshakeFix spec);
# nothing else on either link answered SM8250.local before or after, and avahi-set-host-name
# took it back at once with no new conflict: avahi had heard its own just-withdrawn record. A
# timer runs this oneshot every 30 s: avahi on <host>-N -> resolve <host>.local; an answer from
# an address that is NOT this rig's is a real second device (two cars, one name) and the rig
# stays renamed with a REAL CONFLICT line; no answer, or only our own address, -> reclaim.
# Kill-switch ETK_MDNS_HEAL=0 removes it. Harness: tools/test_mdns_heal.py.
# ==========================================================
if [ "${ETK_MDNS_HEAL:-1}" = "1" ]; then
    MDNS_OUT=$(ssh $RIG_SSH "sh -s" 2>&1 <<'MDNSHEALREMOTE'
mkdir -p /storage/.config/custom_scripts /storage/.config/system.d
cat << 'MDNSHEAL' > /storage/.config/custom_scripts/etk-mdns-heal.sh
#!/bin/sh
# etk-mdns-heal (ETK install.sh STEP 6.78): take <host>.local back after avahi renamed itself
# <host>-N on a conflict with its own echo (a WiFi re-join mid-probe). Never fights a real
# second device for the name.
BUSCTL="${ETK_BUSCTL:-busctl}"
SETNAME="${ETK_AVAHI_SET_HOST_NAME:-avahi-set-host-name}"
want="${ETK_HOSTNAME:-$(hostname)}"
LOG="${ETK_MDNS_HEAL_LOG:-/storage/etk_mdns_heal.log}"
log() { echo "$(date "+%F %T") [$(cut -d" " -f1 /proc/uptime 2>/dev/null)s] $*" >> "$LOG"; echo "[etk-mdns-heal] $*"; }
AV="org.freedesktop.Avahi / org.freedesktop.Avahi.Server"
cur=$($BUSCTL call --timeout=3 $AV GetHostName 2>/dev/null | sed -n 's/^s "\(.*\)"$/\1/p')
[ -n "$cur" ] || exit 0
[ "$cur" = "$want" ] && exit 0
case "$cur" in
    "$want"-[0-9]*) ;;
    *) log "avahi host name '$cur' is not '$want' or its -N rename: left alone"; exit 0 ;;
esac
addr=$($BUSCTL call --timeout=5 $AV ResolveHostName iisiu -- -1 0 "$want.local" 0 0 2>/dev/null | awk -F'"' 'NF >= 4 { print $4; exit }')
if [ -n "$addr" ]; then
    mine=$(ip addr 2>/dev/null | awk '$1 == "inet" || $1 == "inet6" { sub(/\/.*/, "", $2); print $2 }')
    if ! printf '%s\n' $mine | grep -qixF "$addr"; then
        msg="REAL CONFLICT: $want.local is answered by $addr (not this rig): staying $cur.local"
        tail -n1 "$LOG" 2>/dev/null | grep -qF "$msg" || log "$msg"
        exit 0
    fi
fi
if $SETNAME "$want" >/dev/null 2>&1; then
    log "RECLAIMED $want.local (avahi had renamed itself $cur.local; the name was ${addr:+answered only by this rig, $addr}${addr:-unanswered})"
else
    log "RECLAIM FAILED: $SETNAME $want (still $cur.local)"
fi
exit 0
MDNSHEAL
chmod +x /storage/.config/custom_scripts/etk-mdns-heal.sh
cat << 'MDNSHEALUNIT' > /storage/.config/system.d/etk-mdns-heal.service
[Unit]
Description=ETK mDNS name heal (take <host>.local back after avahi's self-conflict rename)
After=avahi-daemon.service

[Service]
Type=oneshot
ExecStart=/bin/sh /storage/.config/custom_scripts/etk-mdns-heal.sh
MDNSHEALUNIT
cat << 'MDNSHEALTIMER' > /storage/.config/system.d/etk-mdns-heal.timer
[Unit]
Description=ETK mDNS name heal, every 30 s

[Timer]
OnBootSec=45s
OnUnitActiveSec=30s
AccuracySec=5s

[Install]
WantedBy=timers.target
MDNSHEALTIMER
systemctl daemon-reload
systemctl enable /storage/.config/system.d/etk-mdns-heal.timer >/dev/null 2>&1
systemctl restart etk-mdns-heal.timer >/dev/null 2>&1
/bin/sh /storage/.config/custom_scripts/etk-mdns-heal.sh >/dev/null 2>&1
name=$(busctl call --timeout=3 org.freedesktop.Avahi / org.freedesktop.Avahi.Server GetHostName 2>/dev/null | sed -n 's/^s "\(.*\)"$/\1/p')
sh -n /storage/.config/custom_scripts/etk-mdns-heal.sh && [ "$(systemctl is-enabled etk-mdns-heal.timer 2>/dev/null)" = enabled ] \
    && [ "$(systemctl is-active etk-mdns-heal.timer 2>/dev/null)" = active ] \
    && { [ "$name" = "$(hostname)" ] || tail -n1 /storage/etk_mdns_heal.log 2>/dev/null | grep -q "REAL CONFLICT"; } \
    && echo "MDNSHEAL_OK name=${name:-?}.local" || echo "MDNSHEAL_FAIL avahi=${name:-down}.local host=$(hostname)"
MDNSHEALREMOTE
)
    if printf '%s' "$MDNS_OUT" | grep -q MDNSHEAL_OK; then
        say "${G}[ETK]${N} mDNS name heal (etk-mdns-heal.timer, every 30 s — the rig takes its .local name back after avahi's self-conflict rename; $(printf '%s' "$MDNS_OUT" | grep MDNSHEAL_OK | sed 's/MDNSHEAL_OK //'))"
    else
        say "${Y}[WARN] mDNS name heal did not verify ($(printf '%s' "$MDNS_OUT" | tail -n1)) — after a WiFi re-join the rig may answer only to <host>-2.local.${N}"
    fi
else
    ssh $RIG_SSH "systemctl disable --now etk-mdns-heal.timer >/dev/null 2>&1; rm -f /storage/.config/system.d/etk-mdns-heal.timer /storage/.config/system.d/etk-mdns-heal.service /storage/.config/custom_scripts/etk-mdns-heal.sh; systemctl daemon-reload" 2>/dev/null
    say "${G}[ETK]${N} mDNS name heal removed (kill-switch ETK_MDNS_HEAL=0; avahi keeps any -N rename until a reboot)"
fi

# ==========================================================
# STEP 6.79: BATTERY GUARD (power off at the floor, awake or asleep, 2026-10-21)
# ==========================================================
# car12 drained flat twice into the PMIC's battery-recovery mode, where nothing on USB can
# reach it and only a good wall charger brings it back (2026-10-21: the second time). The
# trigger was a lid closed without a shutdown: ROCKNIX on this SoC has only s2idle (no deep
# sleep like Android's), and since STEP 6.77 made lid sleep HOLD, nothing woke it until the
# cell was empty. ROCKNIX itself only flashes an LED / speaks at 25 % (powerstate).
# Awake, etk-battery-guard.service polls every minute and, two polls in a row at the floor,
# warns on the glass and runs `systemctl poweroff`. Asleep, no userspace runs, so before
# every suspend (sleep.target) the guard arms the RTC (rtc-pm8xxx wakealarm) to wake the rig
# every ETK_BATTERY_CHECK_MIN minutes (10 near the floor); after an RTC wake
# (suspend.target) it powers off at the floor, else suspends again 5 s later. A wake before
# the alarm (lid, power key) clears the alarm and changes nothing. Judged on capacity and
# voltage_now, never status/current_now: on a 500 mA port the rig reads "Charging" while the
# cell drains, and current_now under-reads ~5x. At the floor on a charger, only a FALLING
# cell trips (plugging in stands the warning down). The next boot's first toast says why the
# rig was off. Knobs: ETK_BATTERY_FLOOR (%, default 10), ETK_BATTERY_CHECK_MIN (default 30);
# kill-switch ETK_BATTERY_GUARD=0. Harness: tools/test_battery_guard.py; disposable trial:
# tools/battery_guard.py.
# ==========================================================
if [ "${ETK_BATTERY_GUARD:-1}" = "1" ]; then
    case "${ETK_BATTERY_FLOOR:-10}" in ''|*[!0-9]*) BG_FLOOR=10 ;; *) BG_FLOOR="${ETK_BATTERY_FLOOR:-10}" ;; esac
    case "${ETK_BATTERY_CHECK_MIN:-30}" in ''|*[!0-9]*) BG_CHECK=30 ;; *) BG_CHECK="${ETK_BATTERY_CHECK_MIN:-30}" ;; esac
    { [ "$BG_FLOOR" -ge 3 ] && [ "$BG_FLOOR" -le 50 ]; } || BG_FLOOR=10
    { [ "$BG_CHECK" -ge 5 ] && [ "$BG_CHECK" -le 240 ]; } || BG_CHECK=30
    BATTGUARD_OUT=$(ssh $RIG_SSH "BG_FLOOR=$BG_FLOOR BG_CHECK=$BG_CHECK sh -s" 2>&1 <<'BATTGUARDREMOTE'
mkdir -p /storage/.config/custom_scripts /storage/.config/system.d
printf 'ETK_BATTERY_FLOOR=%s\nETK_BATTERY_CHECK_MIN=%s\n' "$BG_FLOOR" "$BG_CHECK" > /storage/.config/etk_battery_guard.conf
cat << 'BATTGUARD' > /storage/.config/custom_scripts/etk-battery-guard.sh
#!/bin/sh
# etk-battery-guard (ETK install.sh STEP 6.79): power the rig off, cleanly, before the cell
# drains into the PMIC's battery-recovery mode. s2idle runs no userspace, so asleep the RTC
# wakes the rig to look.
#   watch    the awake poll loop (etk-battery-guard.service)
#   check    one awake poll: two in a row at the floor = power off
#   arm      before every suspend: program the RTC alarm (etk-battery-guard-arm.service)
#   resume   after every resume: an RTC wake -> off at the floor, else sleep again in 5 s
#   resleep  (5 s after an RTC wake) suspend again, unless the lid was opened meanwhile
#   status   the guard's view: battery, alarm, the last log lines
CONF="${ETK_BATTERY_GUARD_CONF:-/storage/.config/etk_battery_guard.conf}"
[ -f "$CONF" ] && . "$CONF"
ROOT="${ETK_SYSFS_ROOT:-}"
LOG="${ETK_BATTERY_GUARD_LOG:-/storage/etk_battery_guard.log}"
RUN="${ETK_BATTERY_GUARD_RUN:-/run/etk_battery_guard}"
MARK="${ETK_BATTERY_GUARD_MARK:-/storage/etk_battery_guard.last}"
ETK_ROOT="${ETK_ROOT:-/storage/games-internal/roms/etk}"
FLOOR="${ETK_BATTERY_FLOOR:-10}"
FLOOR_MV="${ETK_BATTERY_FLOOR_MV:-3400}"
CHECK_MIN="${ETK_BATTERY_CHECK_MIN:-30}"
POLL="${ETK_BATTERY_POLL_S:-60}"
BAT="$ROOT/sys/class/power_supply/battery"
CHG="$ROOT/sys/class/power_supply/pm8150b-charger"
RTC="$ROOT/sys/class/rtc/rtc0"
mkdir -p "$RUN"
log() { echo "$(date "+%F %T") [$(cut -d" " -f1 /proc/uptime 2>/dev/null)s] $*" >> "$LOG"; echo "[etk-battery-guard] $*"; }
num() { case "$1" in ''|*[!0-9]*) echo "" ;; *) echo "$1" ;; esac; }
lid() { busctl --timeout=2 get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager LidClosed 2>/dev/null | sed -n 's/^b //p'; }
notify() {
    [ -x "$ETK_ROOT/bin/etk_notify.sh" ] || return 1
    XDG_RUNTIME_DIR=/var/run/0-runtime-dir "$ETK_ROOT/bin/etk_notify.sh" "ETK BATTERY GUARD" "$1" 15000 >/dev/null 2>&1
}
read_batt() {
    cap=$(num "$(cat "$BAT/capacity" 2>/dev/null)")
    uv=$(num "$(cat "$BAT/voltage_now" 2>/dev/null)")
    mv=""; [ -n "$uv" ] && mv=$((uv / 1000))
    online=$(cat "$CHG/online" 2>/dev/null)
    case "$online" in ''|0) online=0 ;; *) online=1 ;; esac
}
# low [PREV]: true (with $why) when the rig must power off. PREV = the capacity at the last
# look; at the floor ON a charger only a falling cell trips -- a real charger refills it.
low() {
    if [ -n "$cap" ] && [ "$cap" -le "$FLOOR" ]; then
        if [ "$online" = 0 ]; then why="battery ${cap}% at the ${FLOOR}% floor, no charger"; return 0; fi
        if [ -n "$1" ] && [ "$cap" -lt "$1" ]; then
            why="battery ${cap}% at the ${FLOOR}% floor, falling on the charger (was $1%)"; return 0
        fi
    fi
    if [ -n "$mv" ] && [ "$online" = 0 ] && [ "$mv" -le "$FLOOR_MV" ]; then
        why="battery ${mv} mV at the ${FLOOR_MV} mV floor (gauge reads ${cap:-?}%)"; return 0
    fi
    return 1
}
power_off() {
    log "POWER OFF ($1): $why"
    printf '%s\t%s\t%s\n' "$(date "+%F %T")" "$why" "$1" > "$MARK"
    sync
    # never from inside a unit's own start job: systemd refuses a poweroff whose transaction
    # would stop it ("Transaction for poweroff.target/start is destructive", car12 2026-10-21,
    # 3 of 3 from the resume hook) -- a transient timer runs it a second later, outside it
    systemd-run --no-block --collect --on-active=1 --timer-property=AccuracySec=100ms \
        /usr/bin/systemctl poweroff >/dev/null 2>&1 || systemctl poweroff --no-block
}
check() {
    read_batt
    # a charger plugged in since the last look starts the trend afresh (plug in = stand down)
    [ "$online" = 1 ] && [ "$(cat "$RUN/online" 2>/dev/null)" = 0 ] && rm -f "$RUN/low_cap"
    echo "$online" > "$RUN/online"
    prev=$(cat "$RUN/low_cap" 2>/dev/null)
    if low "$prev"; then
        if [ -f "$RUN/pending" ]; then power_off awake; return 0; fi
        : > "$RUN/pending"
        log "WARNING: $why -- powering off in ${POLL} s unless a charger refills it"
        notify "Battery ${cap:-?}% - powering off in ${POLL} s. Plug in a charger to stop it."
    elif [ -f "$RUN/pending" ]; then
        rm -f "$RUN/pending"
        log "stood down: battery ${cap:-?}% ${mv:-?} mV charger=$online"
    fi
    if [ -n "$cap" ] && [ "$cap" -le "$FLOOR" ]; then
        [ -n "$prev" ] || echo "$cap" > "$RUN/low_cap"
    else
        rm -f "$RUN/low_cap"
    fi
}
watch() {
    # the previous power-off's verdict, on the glass: why the rig was off
    if [ -f "$MARK" ]; then
        last=$(cut -f1,2 "$MARK" | tr '\t' ' ')
        i=0
        while [ $i -lt 12 ]; do notify "Powered off by the battery guard: $last" && break; i=$((i + 1)); sleep 5; done
        mv -f "$MARK" "$MARK.shown"
    fi
    while :; do check; sleep "$POLL"; done
}
arm() {
    read_batt
    secs=$((CHECK_MIN * 60))
    [ -n "$cap" ] && [ "$cap" -le $((FLOOR + 5)) ] && [ "$secs" -gt 600 ] && secs=600
    # on the RTC's own clock (since_epoch), the one resume judges by; an alarm left set
    # refuses a new one, so clear first, then read the alarm back
    now=$(num "$(cat "$RTC/since_epoch" 2>/dev/null)")
    at=""
    if [ -n "$now" ]; then
        echo 0 > "$RTC/wakealarm" 2>/dev/null
        echo $((now + secs)) > "$RTC/wakealarm" 2>/dev/null
        [ "$(cat "$RTC/wakealarm" 2>/dev/null)" = $((now + secs)) ] && at=$((now + secs))
    fi
    l=$(lid)
    if [ -n "$at" ]; then
        echo "$at ${cap:--} ${l:--}" > "$RUN/armed"
        log "armed: RTC wake in ${secs} s; battery ${cap:-?}% ${mv:-?} mV charger=$online lid=${l:-?}"
    else
        rm -f "$RUN/armed"
        log "ARM FAILED: the RTC took no alarm -- this sleep is unguarded; battery ${cap:-?}%"
    fi
}
resume() {
    [ -f "$RUN/armed" ] || { log "resume: no alarm was armed"; return 0; }
    read at cap0 lid0 < "$RUN/armed"
    rm -f "$RUN/armed"
    [ "$cap0" = - ] && cap0=""
    now=$(num "$(cat "$RTC/since_epoch" 2>/dev/null)")
    left=$(cat "$RTC/wakealarm" 2>/dev/null)
    echo 0 > "$RTC/wakealarm" 2>/dev/null
    read_batt
    # a fired alarm reads back empty; one still set means something else woke the rig
    if [ -n "$left" ] || [ -z "$now" ] || [ "$now" -lt $((at - 3)) ]; then
        log "resume: woken $(( at - ${now:-0} )) s before the alarm (lid, power key or charger) -- alarm cleared; battery ${cap:-?}%"
        return 0
    fi
    if low "$cap0"; then power_off asleep; return 0; fi
    log "resume: RTC check -- battery ${cap:-?}% (was ${cap0:-?}%) ${mv:-?} mV charger=$online; asleep again in 5 s"
    systemd-run --no-block --collect --on-active=5 --timer-property=AccuracySec=100ms /bin/sh "$0" resleep "$lid0" >/dev/null 2>&1 \
        || log "RESLEEP FAILED: systemd-run refused -- the rig stays awake"
}
resleep() {
    if [ "$1" = true ] && [ "$(lid)" = false ]; then log "resleep: the lid was opened -- staying awake"; return 0; fi
    log "resleep: suspending again"
    systemctl suspend
}
status() {
    read_batt
    echo "battery ${cap:-?}% ${mv:-?} mV charger=$online floor=${FLOOR}% (${FLOOR_MV} mV) check=${CHECK_MIN} min"
    echo "rtc alarm: $(cat "$RTC/wakealarm" 2>/dev/null) (now $(cat "$RTC/since_epoch" 2>/dev/null))  armed: $(cat "$RUN/armed" 2>/dev/null)"
    [ -f "$RUN/pending" ] && echo "WARNING PENDING: powers off at the next poll"
    tail -n 8 "$LOG" 2>/dev/null
}
case "$1" in
    watch|check|arm|resume|status) "$1" ;;
    resleep) resleep "$2" ;;
    *) echo "usage: $0 watch|check|arm|resume|resleep|status" >&2; exit 2 ;;
esac
exit 0
BATTGUARD
chmod +x /storage/.config/custom_scripts/etk-battery-guard.sh
cat << 'BATTGUARDUNIT' > /storage/.config/system.d/etk-battery-guard.service
[Unit]
Description=ETK battery guard (powers the rig off at the battery floor; the boot toast says why)

[Service]
Type=simple
ExecStart=/bin/sh /storage/.config/custom_scripts/etk-battery-guard.sh watch
Restart=always
RestartSec=30

[Install]
WantedBy=rocknix.target
BATTGUARDUNIT
cat << 'BATTGUARDARM' > /storage/.config/system.d/etk-battery-guard-arm.service
[Unit]
Description=ETK battery guard: arm the RTC to check the battery while asleep
# runs before EVERY suspend (no RemainAfterExit: the next sleep.target pulls it in again)
Before=sleep.target

[Service]
Type=oneshot
ExecStart=/bin/sh /storage/.config/custom_scripts/etk-battery-guard.sh arm

[Install]
WantedBy=sleep.target
BATTGUARDARM
cat << 'BATTGUARDRESUME' > /storage/.config/system.d/etk-battery-guard-resume.service
[Unit]
Description=ETK battery guard: after an RTC wake, power off at the floor or sleep again
After=suspend.target

[Service]
Type=oneshot
ExecStart=/bin/sh /storage/.config/custom_scripts/etk-battery-guard.sh resume

[Install]
WantedBy=suspend.target
BATTGUARDRESUME
systemctl daemon-reload
for u in etk-battery-guard etk-battery-guard-arm etk-battery-guard-resume; do
    systemctl enable /storage/.config/system.d/$u.service >/dev/null 2>&1
done
systemctl restart etk-battery-guard.service >/dev/null 2>&1
sleep 1
cap=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)
sh -n /storage/.config/custom_scripts/etk-battery-guard.sh && [ -n "$cap" ] && [ -w /sys/class/rtc/rtc0/wakealarm ] \
    && [ "$(systemctl is-active etk-battery-guard.service 2>/dev/null)" = active ] \
    && systemctl list-dependencies sleep.target 2>/dev/null | grep -q etk-battery-guard-arm \
    && systemctl list-dependencies suspend.target 2>/dev/null | grep -q etk-battery-guard-resume \
    && echo "BATTGUARD_OK battery ${cap}%, floor ${BG_FLOOR}%, asleep checks every ${BG_CHECK} min" \
    || echo "BATTGUARD_FAIL battery=${cap:-unreadable} rtc=$([ -w /sys/class/rtc/rtc0/wakealarm ] && echo ok || echo missing) watch=$(systemctl is-active etk-battery-guard.service 2>/dev/null)"
BATTGUARDREMOTE
)
    if printf '%s' "$BATTGUARD_OUT" | grep -q BATTGUARD_OK; then
        say "${G}[ETK]${N} Battery guard (etk-battery-guard.service + RTC checks while asleep — powers off cleanly at the floor instead of draining into battery recovery; $(printf '%s' "$BATTGUARD_OUT" | grep BATTGUARD_OK | sed 's/BATTGUARD_OK //'))"
    else
        say "${Y}[WARN] Battery guard did not verify ($(printf '%s' "$BATTGUARD_OUT" | tail -n1)) — a rig left asleep or idle can still drain flat.${N}"
    fi
else
    ssh $RIG_SSH "systemctl disable --now etk-battery-guard.service >/dev/null 2>&1; systemctl disable etk-battery-guard-arm.service etk-battery-guard-resume.service >/dev/null 2>&1; echo 0 > /sys/class/rtc/rtc0/wakealarm 2>/dev/null; rm -f /storage/.config/system.d/etk-battery-guard.service /storage/.config/system.d/etk-battery-guard-arm.service /storage/.config/system.d/etk-battery-guard-resume.service /storage/.config/custom_scripts/etk-battery-guard.sh /storage/.config/etk_battery_guard.conf; systemctl daemon-reload" 2>/dev/null
    say "${G}[ETK]${N} Battery guard removed (kill-switch ETK_BATTERY_GUARD=0; a rig left asleep drains until it dies)"
fi

# ==========================================================
# STEP 6.73: PITLINK USB (the Engineer's raw-USB channel into RPCS3)
# ==========================================================
# bin/etk_pitlink_usbd.py adds a vendor FunctionFS function ("ETK Pitlink", 2 bulk eps) to
# ROCKNIX's live cdc gadget NEXT TO NCM and relays each USB channel into RPCS3's own Pitlink
# socket @etk-pitlink (PLUSB v1, tools/pitlink/plusb.py; docs/PITLINK_SPEC.md §2.9). The M1
# side is tools/pitlink/usb_broker.py (libusb). Gated on the Pitstop TOOLS > Pitlink switch
# (095-etk-pitlink); Pitstop starts/stops the unit live. Enabled here, NEVER started: starting
# rebinds the UDC, which would cut this install's own USB-net ssh mid-flight -- it comes up at
# the next boot (or the next Pitlink toggle). Kill-switch ETK_PITLINK_USB=0 removes it.
if [ "${ETK_PITLINK_USB:-1}" = "1" ]; then
    ssh $RIG_SSH "mkdir -p $ETK_ROOT/tools/pitlink" 2>/dev/null
    rsync -az ./tools/pitlink/plusb.py "$RIG_SSH:$ETK_ROOT/tools/pitlink/plusb.py" >/dev/null 2>&1
    PLUSB_OUT=$(ssh $RIG_SSH "sh -s" 2>&1 <<'PITLINKUSBREMOTE'
mkdir -p /storage/.config/system.d
cat << 'PLUSBUNIT' > /storage/.config/system.d/etk-pitlink-usb.service
[Unit]
Description=ETK Pitlink USB (raw USB channel: the Engineer's link into RPCS3)
# After the gadget exists (ES autostart runs usbgadget --start; the heal repairs it) and the
# game card is mounted (the daemon lives on it: the etk-blackbox lesson).
After=rocknix-autostart.service etk-usbnet-heal.service etk-sd-rebind.service
ConditionPathExists=/storage/.config/profile.d/095-etk-pitlink
ConditionPathExists=/usr/bin/usbgadget

[Service]
Type=simple
ExecStart=/usr/bin/python3 /storage/games-internal/roms/etk/bin/etk_pitlink_usbd.py serve
ExecStopPost=/usr/bin/python3 /storage/games-internal/roms/etk/bin/etk_pitlink_usbd.py detach
Restart=on-failure
RestartSec=5

[Install]
WantedBy=rocknix.target
PLUSBUNIT
systemctl daemon-reload
systemctl enable /storage/.config/system.d/etk-pitlink-usb.service >/dev/null 2>&1
python3 -c "import ast,sys; [ast.parse(open(f).read()) for f in sys.argv[1:]]" \
    /storage/games-internal/roms/etk/bin/etk_pitlink_usbd.py /storage/games-internal/roms/etk/tools/pitlink/plusb.py \
    && [ "$(systemctl is-enabled etk-pitlink-usb.service 2>/dev/null)" = enabled ] \
    && echo "PITLINKUSB_OK active=$(systemctl is-active etk-pitlink-usb.service 2>/dev/null)" || echo "PITLINKUSB_FAIL"
PITLINKUSBREMOTE
)
    if printf '%s' "$PLUSB_OUT" | grep -q PITLINKUSB_OK; then
        say "${G}[ETK]${N} Pitlink USB armed (etk-pitlink-usb.service; up at next boot when TOOLS > Pitlink is on — $(printf '%s' "$PLUSB_OUT" | grep -o 'active=[a-z]*'))"
    else
        say "${Y}[WARN] Pitlink USB did not verify ($(printf '%s' "$PLUSB_OUT" | tail -n1)) — the Engineer falls back to TCP (GTK_PITLINK_TCP).${N}"
    fi
    # The host end (usb_broker.py) claims the car's gadget with libusb. On a Linux host the
    # device node is root-only until tools/pitlink/71-etk-pitlink.rules is in /etc/udev/rules.d,
    # and the MCP tools then only say "connection reset" / "HELLO: no reply" (car12, 2026-12-02:
    # the rule was lost with a host reinstall). Check it here; print the one-liner, never sudo.
    if [ "$(uname -s)" = "Linux" ] && ! cmp -s ./tools/pitlink/71-etk-pitlink.rules /etc/udev/rules.d/71-etk-pitlink.rules 2>/dev/null; then
        say "${Y}[WARN] Pitlink: this computer lacks the current udev rule, so only root can open the car's USB link. Install it once:${N}"
        say "       sudo install -m 0644 tools/pitlink/71-etk-pitlink.rules /etc/udev/rules.d/ && sudo udevadm control --reload && sudo udevadm trigger --subsystem-match=usb"
    fi
else
    ssh $RIG_SSH "systemctl disable etk-pitlink-usb.service >/dev/null 2>&1; rm -f /storage/.config/system.d/etk-pitlink-usb.service; systemctl daemon-reload" 2>/dev/null
    say "${G}[ETK]${N} Pitlink USB unit removed (kill-switch ETK_PITLINK_USB=0; a running function leaves at the next boot)"
fi

# ==========================================================
# STEP 6.75: DP CAPTURE-AUDIO FORMAT PIN (WirePlumber S16 rule)
# ==========================================================
# The DP port's S24_LE path drops ~25 dB (q6 DSP bit-alignment; convicted by
# controlled A/B tones 2026-08-07, validated to clipping-roof with this pin —
# dossiers/WlMirrorTeardown_20260807.md). PipeWire otherwise picks S24 and
# capture audio arrives at "+1000% OBS gain" levels. The rule is inert during
# normal speaker use (it matches only the HDMI/DP profile sink). WirePlumber
# is bounced ONLY when the deployed file actually changes, so routine installs
# never blip the rig's audio. Kill-switch ETK_DP_AUDIO_S16=0 removes it.
ETK_DP_AUDIO_S16="${ETK_DP_AUDIO_S16:-1}"
WP_CONF_RIG="/storage/.config/wireplumber/wireplumber.conf.d/50-etk-dp-audio-s16.conf"
if [ "$ETK_DP_AUDIO_S16" = "1" ] && [ -f "./config/wireplumber-dp-s16.conf" ]; then
    NEW_SUM=$(shasum "./config/wireplumber-dp-s16.conf" 2>/dev/null | cut -d' ' -f1)
    OLD_SUM=$(ssh $RIG_SSH "sha1sum '$WP_CONF_RIG' 2>/dev/null | cut -d' ' -f1")
    if [ "$NEW_SUM" != "$OLD_SUM" ]; then
        ssh $RIG_SSH "mkdir -p /storage/.config/wireplumber/wireplumber.conf.d && cat > '$WP_CONF_RIG' && systemctl restart wireplumber 2>/dev/null" \
            < "./config/wireplumber-dp-s16.conf"
        say "${G}[ETK]${N} DP capture-audio S16 pin deployed (WirePlumber bounced)"
    else
        say "${G}[ETK]${N} DP capture-audio S16 pin already current"
    fi
else
    ssh $RIG_SSH "[ -f '$WP_CONF_RIG' ] && { rm -f '$WP_CONF_RIG'; systemctl restart wireplumber 2>/dev/null; }" 2>/dev/null
    [ "$ETK_DP_AUDIO_S16" != "1" ] && say "${G}[ETK]${N} DP capture-audio S16 pin removed (kill-switch)"
fi
# CAPTURE S16 PIN (same class, different direction): every capture PCM on this
# card is the q6 passthrough with a backend FIXED at S16_LE/48k/2ch. PipeWire
# negotiates S24 and the capture is garbage — the Flip 2's 3.5 mm headset mic
# read -17.7 dBFS white noise at S24 and a clean -67 dBFS floor at S16 on the
# same route (2026-09-29): the "broken jack mic" was this, not hardware. Also
# required by the internal mic (STEP 6.76). Matches card0 capture nodes only;
# playback untouched. Bounce-on-change like the DP pin. Kill-switch
# ETK_CAPTURE_S16=0 removes it.
ETK_CAPTURE_S16="${ETK_CAPTURE_S16:-1}"
WP_CAP_RIG="/storage/.config/wireplumber/wireplumber.conf.d/51-etk-capture-s16.conf"
if [ "$ETK_CAPTURE_S16" = "1" ] && [ -f "./config/wireplumber-capture-s16.conf" ]; then
    NEW_SUM=$(shasum "./config/wireplumber-capture-s16.conf" 2>/dev/null | cut -d' ' -f1)
    OLD_SUM=$(ssh $RIG_SSH "sha1sum '$WP_CAP_RIG' 2>/dev/null | cut -d' ' -f1")
    if [ "$NEW_SUM" != "$OLD_SUM" ]; then
        ssh $RIG_SSH "mkdir -p /storage/.config/wireplumber/wireplumber.conf.d && cat > '$WP_CAP_RIG' && systemctl restart wireplumber 2>/dev/null" \
            < "./config/wireplumber-capture-s16.conf"
        say "${G}[ETK]${N} Capture S16 pin deployed — headset jack mic fixed (WirePlumber bounced)"
    else
        say "${G}[ETK]${N} Capture S16 pin already current"
    fi
else
    ssh $RIG_SSH "[ -f '$WP_CAP_RIG' ] && { rm -f '$WP_CAP_RIG'; systemctl restart wireplumber 2>/dev/null; }" 2>/dev/null
    [ "$ETK_CAPTURE_S16" != "1" ] && say "${G}[ETK]${N} Capture S16 pin removed (kill-switch)"
fi

# ==========================================================
# STEP 6.76: FLIP 2 INTERNAL MIC — UCM OVERLAY (boot-time bind)
# ==========================================================
# The UCM half of the built-in mic (the DT half is STEP 6.4's mic DTB). ROCKNIX's
# Flip 2 UCM offers only the headset jack; the kit's HiFi-RP.conf is stock plus an
# "Internal Microphone" device (WCD938x DMIC slot 3 -> TX DEC0 -> hw:,2, gain +12 dB)
# that conflicts with Headset, so the jack wins when a headset is in and the built-in
# mic otherwise. The stock file lives on read-only squashfs, so etk-ucm.service binds
# the overlay over it at boot, before WirePlumber parses UCM (same vector as the
# Turnip/RPCS3 binds). The bind script self-gates at every boot — Flip 2, the booted
# DT carries the "Internal Mic" widget, the stock file is the overlay's base sha — and
# otherwise leaves stock UCM (`journalctl -u etk-ucm` names the gate). Never binds live: takes
# effect on the next boot, with the mic DTB. Validated 2026-09-29: overlay parsed by
# alsaucm, Mic sequence captured live audio on hw:0,2, Headset/Mic conflict enforced.
# Kill-switch ETK_INTERNAL_MIC=0 (also drops the mic DTB in STEP 6.4).
# Verify: while the overlay is bound, hashing the stock path reads the OVERLAY, never the base
# (a false "STALE" on every reinstall, car8 + car12 2026-10-13, mic working on both). The
# bind script binds only after the base sha matched at this boot, so bound = base matched.
# NATIVE (ROCKNIX 20261202+, our #3596): the booted DT routes "Internal Mic" and the stock
# HiFi-RP.conf defines SectionDevice."Mic" — the OS does the trio's job, and its new stock
# file would read as a false STALE. The question is the bind script's own (`--native`,
# piped here: one test, at install and at every boot, no OS-date gate). Native -> the
# trio is retired from the rig (unit disabled, unit + script + overlay removed); else
# (20261101) the trio installs as before. Harness: tools/test_ucm_install.sh.
ETK_INTERNAL_MIC="${ETK_INTERNAL_MIC:-1}"
UCM_RETIRE="systemctl disable etk-ucm.service >/dev/null 2>&1; rm -f /storage/.config/system.d/etk-ucm.service /storage/.config/etk-ucm-bind.sh; rm -rf /storage/.config/etk-ucm"
if [ "$ETK_INTERNAL_MIC" = "1" ] && [ -f ./config/ucm/sm8250-HiFi-RP.flip2.conf ] \
        && [ -f ./config/etk-ucm-bind.sh ] && [ -f ./config/etk-ucm.service ]; then
    if ! ssh $RIG_SSH "tr '\0' '\n' < /sys/firmware/devicetree/base/compatible 2>/dev/null | grep -q '^retroidpocket,rpflip2$'" 2>/dev/null; then
        say "${C}[INFO] Internal-mic UCM overlay skipped: not a Retroid Pocket Flip 2${N}"
    elif [ "$(ssh $RIG_SSH "tr -d '\r' | sh -s -- --native" < ./config/etk-ucm-bind.sh 2>/dev/null)" = "UCM_NATIVE" ]; then
        ssh $RIG_SSH "$UCM_RETIRE" 2>/dev/null
        say "${G}[ETK]${N} Flip 2 internal mic: native (ROCKNIX) — this OS's DT and UCM carry it; the kit's UCM overlay is retired (etk-ucm.service disabled and removed)"
    else
        ssh $RIG_SSH "mkdir -p /storage/.config/etk-ucm && cat > /storage/.config/etk-ucm/HiFi-RP.conf" < ./config/ucm/sm8250-HiFi-RP.flip2.conf
        ssh $RIG_SSH "tr -d '\r' > /storage/.config/etk-ucm-bind.sh" < ./config/etk-ucm-bind.sh
        ssh $RIG_SSH "mkdir -p /storage/.config/system.d && tr -d '\r' > /storage/.config/system.d/etk-ucm.service" < ./config/etk-ucm.service
        UCM_OUT=$(ssh $RIG_SSH "systemctl daemon-reload; systemctl enable /storage/.config/system.d/etk-ucm.service >/dev/null 2>&1; \
            B=\$(sed -n 's/^ETK_UCM_BASE_SHA=\"\(.*\)\"/\1/p' /storage/.config/etk-ucm-bind.sh); \
            S=\$(sha256sum /usr/share/alsa/ucm2/Qualcomm/sm8250/HiFi-RP.conf 2>/dev/null | cut -d' ' -f1); \
            grep -q ' /usr/share/alsa/ucm2/Qualcomm/sm8250/HiFi-RP.conf ' /proc/mounts && M=bound || M=unbound; \
            [ \"\$M\" = bound ] && S=\$B; \
            [ \"\$B\" = \"\$S\" ] && echo UCM_OK base=match now=\$M || echo UCM_OK base=STALE now=\$M" 2>/dev/null)
        case "$UCM_OUT" in
            *base=match*now=bound*) say "${G}[ETK]${N} Flip 2 internal mic: UCM overlay active (Internal Microphone; the headset jack wins when plugged)" ;;
            *base=match*)           say "${G}[ETK]${N} Flip 2 internal mic: UCM overlay staged — active from the next boot (needs the STEP 6.4 mic DTB)" ;;
            *base=STALE*)           say "${Y}[WARN] Flip 2 internal mic: this OS's stock HiFi-RP.conf differs from the overlay's base — the overlay will NOT bind (mic off, stock UCM). Refresh config/ucm/ from the new stock file and reinstall.${N}" ;;
            *)                      say "${Y}[WARN] Flip 2 internal mic: UCM overlay deploy gave no status — check ssh output${N}" ;;
        esac
    fi
else
    ssh $RIG_SSH "$UCM_RETIRE" 2>/dev/null
    [ "$ETK_INTERNAL_MIC" != "1" ] && say "${G}[ETK]${N} Internal-mic UCM overlay removed (kill-switch; stock UCM from the next boot)"
fi

# ==========================================================
# STEP 6.8: STAGE III STABILITY HARNESS
# Two rig-side primitives validated on-rig 2026-06-11 (see
# dossiers/Stage3CustomRigDossier.md §T0):
#   1. profile.d/098-etk-stage3 — lifts Mesa's silent 1 GB disk-cache
#      LRU cap (the vault crosses 1 GB and would evict its own oldest
#      shaders) and raises the core-size ulimit for emulator processes.
#      Inherited by RPCS3 because start_rpcs3.sh sources /etc/profile.
#   2. 02-etk-coredump.sh + etk-stage3.service — Rocknix's default
#      kernel.core_pattern is `|/bin/false` (cores are DISCARDED) and
#      the sysctl resets every boot, so a oneshot systemd unit re-arms
#      it. Silent-class crashes (no log signature, no dmesg trace)
#      are undiagnosable without a core; this is the capture path.
# ==========================================================
rig_toast 90 "Stability harness" || true
tui_step_start 6
tui_log "Arming Stage III harness (Mesa cache cap + coredump capture)"
# Temp-file capture (not $(...) command substitution) for the same reason as
# the Sentry step above: heredoc bodies with literal `)` characters can
# confuse bash 3.2's parser when nested inside command substitution.
STAGE3_OUTPUT_FILE=$(mktemp /tmp/etk_stage3_XXXXXX)
ssh $RIG_SSH > "$STAGE3_OUTPUT_FILE" 2>&1 << 'REMOTE'
cat << 'PROF' > /storage/.config/profile.d/098-etk-stage3
# ETK Stage III stability harness (deployed by install.sh)
# 1) Lift Mesa disk-cache 1GB default cap so the shader vault never self-evicts
export MESA_SHADER_CACHE_MAX_SIZE=10G
# 2) Let emulator processes drop core for silent-crash forensics
ulimit -c unlimited
PROF

cat << 'CORE' > /storage/.config/custom_scripts/02-etk-coredump.sh
#!/bin/bash
# ETK Stage III: core capture for silent-class crashes.
# Cores are HUGE (2-7GB sparse each). On an internal-boot rig /storage is the
# ~6.6GB UFS SYSTEM partition — it also backs the emulator/driver bind-mount
# sources and every config write. Two teardown-segfault cores filled it to
# 100% on 2026-07-04 and silently broke emulator staging (rsync ENOSPC,
# fail-soft "stock stays active"). Route cores to the big game card
# ($ETK_ROOT/cores, mount-guarded) and fall back to the legacy /storage path
# (keep 1 only) when the card is absent. Boot prune here; the PER-CRASH prune
# lives in session_postmortem.sh — boot-only pruning cannot stop a
# within-boot core storm.
CORES_SD=/storage/games-internal/roms/etk/cores
if grep -q " /storage/games-internal " /proc/mounts; then
    mkdir -p "$CORES_SD"
    echo "$CORES_SD/%e.%p.%s.core" > /proc/sys/kernel/core_pattern
    ls -t "$CORES_SD"/*.core 2>/dev/null | tail -n +3 | xargs -r rm -f
    # clear strays from the legacy UFS path — they squat on the system partition
    rm -f /storage/cores/*.core 2>/dev/null
else
    mkdir -p /storage/cores
    echo "/storage/cores/%e.%p.%s.core" > /proc/sys/kernel/core_pattern
    ls -t /storage/cores/*.core 2>/dev/null | tail -n +2 | xargs -r rm -f
fi
CORE
chmod +x /storage/.config/custom_scripts/02-etk-coredump.sh

cat << 'S3SVC' > /storage/.config/system.d/etk-stage3.service
[Unit]
Description=ETK Stage III stability harness (coredump capture)
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/bin/bash /storage/.config/custom_scripts/02-etk-coredump.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
S3SVC

systemctl daemon-reload
systemctl enable etk-stage3.service > /dev/null 2>&1
systemctl restart etk-stage3.service
grep -qE "^/storage/(games-internal/roms/etk/)?cores/" /proc/sys/kernel/core_pattern && echo "STAGE3_OK" || echo "STAGE3_FAIL"
REMOTE
STAGE3_OUTPUT=$(cat "$STAGE3_OUTPUT_FILE")
rm -f "$STAGE3_OUTPUT_FILE"
if [ "$TUI_ACTIVE" != "1" ]; then
    echo "$STAGE3_OUTPUT"
fi
if echo "$STAGE3_OUTPUT" | grep -q STAGE3_OK; then
    tui_step_progress 6 100
    tui_step_done 6
else
    # Non-fatal: the kit races without it; only crash forensics are degraded.
    if [ "$TUI_ACTIVE" = "1" ]; then
        tui_log "WARNING: Stage III harness did not verify — core capture inactive"
    else
        echo -e "${Y}>>> WARNING: Stage III harness did not verify (core capture inactive)${N}"
    fi
fi

# ==========================================================
# STEP 6.85: SD GAME-TREE REBIND (crash-card storage model)
# For an internal-boot rig whose games live on an SD card: mount the SD
# games partition and stack its tree over the internal mountpoints so ES /
# RPCS3 / ETK read the SD's roms. WHY install.sh owns this now: it was a
# hand-pushed orphan (the Manage-Shaders trap) whose v2 HARD-CODED one card's
# UUID, so it 30s-hung + exit-1'd on any OTHER card (e.g. a GTK image card),
# and being Before=sway that stalled UI bring-up ~30s every boot. v3 discovers
# the card by LABEL=SDGAMES (labels survive fs-resize/re-creation; UUIDs do
# not) and EXITS 0 when no SDGAMES card is present, so it is a near-instant
# no-op on single-card rigs. The unit is NOT restarted here (it bind-mounts over
# live game paths); the install-time bind already happened in the SD REBIND
# PREFLIGHT at the top of this file, before the first push (2026-10-09).
# ==========================================================
rig_toast 94 "Storage rebind" || true
tui_log "Writing SD game-tree rebind (label-based, non-stalling)"
REBIND_OUTPUT_FILE=$(mktemp /tmp/etk_rebind_XXXXXX)
ssh $RIG_SSH > "$REBIND_OUTPUT_FILE" 2>&1 << 'REMOTE'
mkdir -p /storage/.config/custom_scripts/ /storage/.config/system.d/
cat << 'RBND' > /storage/.config/custom_scripts/etk-sd-rebind.sh
#!/bin/bash
# ETK SD rebind v3 (2026-07-07): label-based, non-fatal, non-stalling.
# Crash-card storage model = boot from internal UFS, games live on the SD.
# When a games card LABELLED "SDGAMES" is present, mount it and stack its game
# tree over the internal mountpoints. v2 hard-coded ONE card's UUID, so it
# 30s-hung + exit-1'd on any OTHER card and (being Before=sway) stalled the UI
# ~30s every boot. v3 discovers by LABEL (labels survive fs-resize/re-creation;
# UUIDs do not) and EXITS 0 when no SDGAMES card is present ("nothing to
# rebind" is normal, not a failure). Generated by install.sh STEP 6.85 — do not
# hand-edit on the rig (a reinstall regenerates it).
SD_LABEL="SDGAMES"
LINK="/dev/disk/by-label/$SD_LABEL"
LOG=/storage/etk_rebind.log
echo "$(date) rebind v3 start (label=$SD_LABEL)" >> "$LOG"
# We run After=rocknix-automount, so udev has already populated by-label; one
# short retry only guards a pathological enumeration lag. No SDGAMES card ->
# exit 0 fast (imperceptible boot cost; no failed unit, no UI stall).
[ -e "$LINK" ] || sleep 0.5
if [ ! -e "$LINK" ]; then
  echo "$(date) no SDGAMES card present - nothing to rebind (ok)" >> "$LOG"
  exit 0
fi
DEV=$(readlink -f "$LINK")
mkdir -p /storage/sdgames /storage/games-internal /storage/roms
mountpoint -q /storage/sdgames || mount "$DEV" /storage/sdgames
if [ ! -d /storage/sdgames/games-internal ]; then
  echo "$(date) SDGAMES card ($DEV) has no games-internal/ - skipping (ok)" >> "$LOG"
  exit 0
fi
# Idempotent (2026-10-09): install.sh runs this same script BEFORE its first push
# (SD REBIND PREFLIGHT), so a second run must not stack binds. "Already bound" is
# judged by WHICH tree sits there (device:inode), never by mountpoint -q -- on
# 20261001 /storage/roms already carries an OS mount, and that is not ours.
same() { [ "$(stat -L -c %d:%i "$1" 2>/dev/null)" = "$(stat -L -c %d:%i "$2" 2>/dev/null)" ]; }
if same /storage/sdgames/games-internal /storage/games-internal; then echo "$(date) games-internal already bound (ok)" >> "$LOG"
else mount --bind /storage/sdgames/games-internal /storage/games-internal || echo "$(date) WARN: games-internal bind failed" >> "$LOG"; fi
if same /storage/sdgames/games-internal/roms /storage/roms; then echo "$(date) roms already bound (ok)" >> "$LOG"
else mount --bind /storage/sdgames/games-internal/roms /storage/roms || echo "$(date) WARN: roms bind failed" >> "$LOG"; fi
echo "$(date) rebind v3 OK ($DEV): $(ls /storage/roms 2>/dev/null | wc -l) entries in /storage/roms" >> "$LOG"
exit 0
RBND
chmod +x /storage/.config/custom_scripts/etk-sd-rebind.sh

cat << 'RBSVC' > /storage/.config/system.d/etk-sd-rebind.service
[Unit]
Description=ETK SD game-tree rebind (internal boot + SD games)
Requires=rocknix-automount.service
After=rocknix-automount.service
Before=sway.service

[Service]
Type=oneshot
ExecStart=/bin/bash /storage/.config/custom_scripts/etk-sd-rebind.sh
RemainAfterExit=yes
TimeoutStartSec=15

[Install]
WantedBy=multi-user.target
RBSVC

systemctl daemon-reload
systemctl enable etk-sd-rebind.service > /dev/null 2>&1
# Clear the stale 'failed' state left by the old UUID-hardcoded version so
# `systemctl --failed` is clean now; the fixed script runs on the next cold boot.
systemctl reset-failed etk-sd-rebind.service > /dev/null 2>&1
[ -x /storage/.config/custom_scripts/etk-sd-rebind.sh ] && systemctl is-enabled etk-sd-rebind.service > /dev/null 2>&1 && echo "REBIND_OK" || echo "REBIND_FAIL"
REMOTE
REBIND_OUTPUT=$(cat "$REBIND_OUTPUT_FILE")
rm -f "$REBIND_OUTPUT_FILE"
if [ "$TUI_ACTIVE" != "1" ]; then
    echo "$REBIND_OUTPUT"
fi
if echo "$REBIND_OUTPUT" | grep -q REBIND_OK; then
    tui_log "SD rebind updated (label=SDGAMES; effective next cold boot)"
else
    if [ "$TUI_ACTIVE" = "1" ]; then
        tui_log "WARNING: SD rebind service did not verify"
    else
        echo -e "${Y}>>> WARNING: SD rebind service did not verify${N}"
    fi
fi

# ==========================================================
# STEP 6.86: ONBOARD + VPU FIRMWARE (iris H.264 encoder, 2026-10-25)
# ==========================================================
# ONBOARD (the live mirror car -> pit wall; dossier Onboard_LiveMirror_20261025.md) has
# no unit of its own: its car side is the `onboard` target inside STEP 6.73's daemon
# (bin/etk_pitlink_usbd.py) plus bin/onboard_cap.sh, both shipped by STEP 2's bin/ push
# (rsync --delete + chmod +x $ETK_ROOT/bin/*; uninstall.sh removes $ETK_ROOT/bin), so
# they need no push-list line here. Its knobs (ETK_ONBOARD, ETK_ONBOARD_RUNNING_FPS,
# ETK_ONBOARD_QUALITY) are read live from $ETK_ROOT/etk.conf by the daemon; this step
# only names them.
# VPU firmware: kernel 7.2.0's qcom-iris asks for qcom/vpu/vpu20_p4.mbn; ROCKNIX ships
# the same SM8250 blob only as qcom/vpu-1.0/venus.mbn, so the encoder node is dead at
# every boot (ENOMEM on open). etk-vpu-fw.service runs bin/etk_vpu_fw.sh apply at boot,
# and only when the encoder does not already open: seed /storage/etk-fw/qcom/vpu/
# vpu20_p4.mbn from the OS's own venus.mbn (only when its sha256 is the pinned one),
# point firmware_class.path (volatile) at /storage/etk-fw, rebind qcom-iris once.
# Proven by hand on car8 2026-10-25 (dossier §3 S0: H.264, 60/60 frames decoded). It
# also runs now, so a dead encoder wakes without a reboot and a live one is left alone.
# When a kernel mint ships the blob under the iris name, apply logs "already up" and
# does nothing. Kill-switch ETK_VPU_FW=0 removes the unit, clears the path (if ours)
# and deletes /storage/etk-fw. No toast of its own: the stage-beacon roster is pinned
# (tools/test_notify.py). Harness: tools/test_onboard_deploy.sh (this block),
# tools/test_vpu_fw.sh (the script).
# ==========================================================
if [ "${ETK_ONBOARD:-1}" = "1" ]; then
    say "${G}[ETK]${N} ONBOARD live mirror: on (the Pitlink USB daemon's onboard target; PANEL during a game ${ETK_ONBOARD_RUNNING_FPS:-0} fps, JPEG quality ${ETK_ONBOARD_QUALITY:-70}; read live from etk.conf)"
    [ "${ETK_PITLINK_USB:-1}" = "1" ] || say "${Y}[WARN] ONBOARD rides the Pitlink USB daemon, which ETK_PITLINK_USB=0 removed: no mirror until it is back.${N}"
else
    say "${G}[ETK]${N} ONBOARD live mirror: off (kill-switch ETK_ONBOARD=0; the daemon refuses the onboard channel)"
fi
if [ "${ETK_VPU_FW:-1}" = "1" ]; then
    VPU_OUT=$(ssh $RIG_SSH "ETK_ROOT='$ETK_ROOT' sh -s" 2>&1 <<'VPUFWREMOTE'
mkdir -p /storage/.config/system.d
cat << VPUFWUNIT > /storage/.config/system.d/etk-vpu-fw.service
[Unit]
Description=ETK VPU firmware (wake the iris H.264/HEVC encoder: the OS venus.mbn as vpu20_p4.mbn)
# After the game card is mounted (the script lives on it: the etk-blackbox lesson) and the
# ES autostart (udev coldplug has loaded qcom-iris by then). Unknown units are ignored.
After=local-fs.target rocknix-automount.service etk-sd-rebind.service rocknix-autostart.service
ConditionPathExists=$ETK_ROOT/bin/etk_vpu_fw.sh

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=30
ExecStart=/bin/bash $ETK_ROOT/bin/etk_vpu_fw.sh apply

[Install]
WantedBy=rocknix.target
VPUFWUNIT
systemctl daemon-reload
systemctl enable /storage/.config/system.d/etk-vpu-fw.service >/dev/null 2>&1
systemctl restart etk-vpu-fw.service >/dev/null 2>&1
V=$(/bin/bash "$ETK_ROOT/bin/etk_vpu_fw.sh" verify 2>&1 | tail -n1)
[ "$(systemctl is-enabled etk-vpu-fw.service 2>/dev/null)" = enabled ] \
    && echo "VPUFW_OK verify=$V" || echo "VPUFW_FAIL verify=$V"
VPUFWREMOTE
)
    VPU_V=$(printf '%s\n' "$VPU_OUT" | grep -E '^VPUFW_(OK|FAIL)' | tail -n1 | sed 's/^[^=]*=//')
    case "$VPU_OUT" in
        *"VPUFW_OK verify=VPU verify OK"*)
            say "${G}[ETK]${N} VPU firmware armed (etk-vpu-fw.service; iris H.264 encoder: ${VPU_V}; log /storage/etk_vpu_fw.log)" ;;
        *VPUFW_OK*)
            say "${Y}[WARN] VPU firmware unit armed, but the encoder is not up (${VPU_V:-no verify line}) -- ONBOARD falls back to x264/JPEG; read /storage/etk_vpu_fw.log${N}" ;;
        *)
            say "${Y}[WARN] VPU firmware unit did not verify ($(printf '%s' "$VPU_OUT" | tail -n1)) -- ONBOARD falls back to x264/JPEG.${N}" ;;
    esac
else
    ssh $RIG_SSH "ETK_ROOT='$ETK_ROOT' sh -s" > /dev/null 2>&1 <<'VPUFWREMOVE'
systemctl disable etk-vpu-fw.service >/dev/null 2>&1
rm -f /storage/.config/system.d/etk-vpu-fw.service
systemctl daemon-reload
if [ -f "$ETK_ROOT/bin/etk_vpu_fw.sh" ]; then /bin/bash "$ETK_ROOT/bin/etk_vpu_fw.sh" undo
else P=/sys/module/firmware_class/parameters/path; [ "$(cat $P 2>/dev/null)" = /storage/etk-fw ] && echo > $P; fi
rm -rf /storage/etk-fw
VPUFWREMOVE
    say "${G}[ETK]${N} VPU firmware removed (kill-switch ETK_VPU_FW=0; firmware path cleared, /storage/etk-fw deleted; the encoder is dark from the next boot)"
fi

# ==========================================================
# STEP 7: PADDOCK LINK (Private Paddock, 0.3.0)
# Optional and conditional: runs ONLY if PADDOCK_TOKEN is set in etk.conf
# ("to get private shader storage, add your GitHub token to etk.conf
# before installing"). ETK never shares these bytes — the repo is the
# USER'S OWN private repo; this step just wires the rig to it.
# Validated end-to-end by tools/paddock_probe.sh (10/10, 2026-06-12).
# Empty-repo lesson: a release tag needs a commit, so a freshly created
# repo MUST be seeded with a README before any push can work.
# ==========================================================
rig_toast 96 "Paddock link" || true
tui_step_start 7
GH_API="https://api.github.com"
if [ -z "${PADDOCK_TOKEN:-}" ]; then
    tui_log "PADDOCK: no token in etk.conf — private paddock skipped"
    tui_step_progress 7 100
    tui_step_done 7
else
    tui_log "PADDOCK: verifying GitHub token + repo"
    PADDOCK_HDR=$(mktemp /tmp/etk_paddock_hdr_XXXXXX)
    printf 'Authorization: Bearer %s\n' "$PADDOCK_TOKEN" > "$PADDOCK_HDR"
    PADDOCK_OK=0
    GH_LOGIN=$(curl -fsS -H "@$PADDOCK_HDR" "$GH_API/user" 2>/dev/null | \
        python3 -c 'import json,sys; print(json.load(sys.stdin).get("login",""))' 2>/dev/null)
    if [ -z "$GH_LOGIN" ]; then
        tui_log "PADDOCK: token rejected by GitHub — check etk.conf, re-run install"
    else
        PR_REPO="${PADDOCK_REPO:-$GH_LOGIN/etk-paddock}"
        REPO_JSON=$(curl -fsS -H "@$PADDOCK_HDR" "$GH_API/repos/$PR_REPO" 2>/dev/null)
        if [ -z "$REPO_JSON" ]; then
            # Repo missing: try to create (classic PATs can; fine-grained cannot)
            REPO_JSON=$(curl -fsS -X POST -H "@$PADDOCK_HDR" \
                -d "{\"name\":\"${PR_REPO#*/}\",\"private\":true,\"description\":\"ETK Private Paddock - personal vault/save/config storage (not shared)\"}" \
                "$GH_API/user/repos" 2>/dev/null)
            if [ -n "$REPO_JSON" ]; then
                tui_log "PADDOCK: created private repo $PR_REPO"
            else
                tui_log "PADDOCK: repo $PR_REPO missing & token can't create it."
                tui_log "PADDOCK: create it private on github.com, then re-run install"
            fi
        fi
        if [ -n "$REPO_JSON" ]; then
            IS_PRIVATE=$(printf '%s' "$REPO_JSON" | \
                python3 -c 'import json,sys; print(str(json.load(sys.stdin).get("private",False)).lower())' 2>/dev/null)
            if [ "$IS_PRIVATE" != "true" ]; then
                # A PUBLIC paddock would publicly distribute the vault — refuse.
                tui_log "PADDOCK: $PR_REPO is PUBLIC — refusing. Make it private, re-run"
            else
                # Seed an initial commit if empty (release tags need a commit)
                if ! curl -fsS -H "@$PADDOCK_HDR" "$GH_API/repos/$PR_REPO/contents/README.md" >/dev/null 2>&1; then
                    SEED_B64=$(printf '# ETK Private Paddock\n\nPersonal vault/save/config storage for ETK. Private, not shared, managed by the ETK PADDOCK tab.\n' | base64 | tr -d '\n')
                    curl -fsS -X PUT -H "@$PADDOCK_HDR" \
                        -d "{\"message\":\"paddock: seed\",\"content\":\"$SEED_B64\"}" \
                        "$GH_API/repos/$PR_REPO/contents/README.md" >/dev/null 2>&1 && \
                        tui_log "PADDOCK: seeded $PR_REPO (initial commit)"
                fi
                tui_step_progress 7 60
                # Wire the rig: credential file, root-only
                ssh $RIG_SSH "mkdir -p /storage/roms/etk/config && umask 077 && printf '{\"repo\":\"%s\",\"token\":\"%s\"}\n' '$PR_REPO' '$PADDOCK_TOKEN' > /storage/roms/etk/config/paddock.json && chmod 600 /storage/roms/etk/config/paddock.json && echo PADDOCK_WIRED" 2>/dev/null | grep -q PADDOCK_WIRED && PADDOCK_OK=1
                if [ "$PADDOCK_OK" = "1" ]; then
                    tui_log "PADDOCK connected: $PR_REPO — tab live on next Pitstop launch"
                else
                    tui_log "PADDOCK: rig credential write failed — re-run install"
                fi
            fi
        fi
    fi
    rm -f "$PADDOCK_HDR"
    tui_step_progress 7 100
    tui_step_done 7
fi

# ==========================================================
# BEACON: the COMPLETE verdict. Full bar, then the card goes — a progress card
# left to fade keeps reporting work that is already over — then one line on the
# ETK verdict surface so the handheld shows an unambiguous end state. Setting
# ETK_TOAST_FIRED here also disarms the STOPPED path for good, so no exit
# status produced downstream (tui_finish, the shell's own teardown) can
# contradict a successful install.
# ==========================================================
rig_toast 100 "Complete" || true
ETK_TOAST_FIRED=1
# Gated on a resolved SENDER, never on a latched id: an id that failed to latch
# (an ssh banner on stdout, say) would otherwise cost the operator the one toast
# that says the install is over. `--close 0` is a no-op in the sender, so the
# close simply does nothing when there is no card to close. One ssh, same
# reasoning as the STOPPED path.
case "$ETK_TOAST_SH" in
    ''|'-') ;;
    *) ssh $RIG_SSH "sh $ETK_TOAST_SH --close ${ETK_TOAST_ID:-0}; sh $ETK_TOAST_SH 'ETK INSTALL COMPLETE'" >/dev/null 2>&1 || true ;;
esac

# Final banner. tui_finish renders the caller-supplied content in both
# console and verbose modes.
TUI_FINISH_BANNER='━━━ KIT ARMED ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
TUI_FINISH_LINE1='\033[32mSENTRY ONLINE\033[0m  •  \033[32mPITSTOP REGISTERED\033[0m  •  \033[32mVAULT MIRRORED\033[0m'
TUI_FINISH_LINE2='Reboot the rig once to surface ETK Pitstop in the Tools menu.'
TUI_FINISH_LINE3="Health:  ssh $RIG_SSH 'systemctl status etk.service'"
TUI_FINISH_VERBOSE_HEAD='DEPLOYMENT COMPLETE. REBOOT THE DEVICE TO ACTIVATE THE ETK PITSTOP APP IN ROCKNIX TOOLS.'
TUI_FINISH_VERBOSE_BODY="    (EmulationStation reads the Tools gamelist at startup, so the polished
     ETK Pitstop entry appears after a reboot — Update Gamelists does not refresh it.)
    Run \033[1;33mssh $RIG_SSH 'systemctl status etk.service'\033[0m to confirm sentry health."
tui_finish