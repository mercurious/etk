#!/bin/bash
# ==========================================================
# ETK PHASE 13.6: THE RETIREMENT PLAN (v13.3.0 - PIT WALL TUI)
# ==========================================================
# FIX: Was deleting 01-etk-startup.sh — sentry is named 01-etk-sentry.sh
# FIX: mango_bridge.sh now killed before SHM is removed (race condition)
# FIX: input_d.py now killed explicitly
# FIX: pkill "etk" scope narrowed to specific process names (was too broad)
# FIX: Vault destruction now requires explicit confirmation — shaders are
#      irreplaceable without re-harvesting. Default is to preserve the vault.
# FIX: CRASH_LOG removed as part of full cleanup
# FIX: rm -rf ETK_ROOT moved inside the heredoc for consistency
# FIX: SHM removal removed (Rocknix wipes /dev/shm on reboot anyway)
# FIX: GPU restore now also tries /sys/class/devfreq/3d00000.gpu (post
#      kgsl relocation; matches the install-time GPU_GOVERNOR_PATH fix)
# UX:  Adopts the Pit Wall console TUI shared with install.sh.
#      4-step dashboard: STAND DOWN, RESTORE STOCK, REMOVE ETK, FINAL STATUS.
#      Pass --verbose for raw output.
# ==========================================================

source ./scripts/env.sh

C='\033[0;36m'; G='\033[0;32m'; Y='\033[1;33m'; R='\033[0;31m'; N='\033[0m'

# --- FLAG PARSE ---
# --zap-vault: also destroy the rig-side vault. Default preserves shaders
# (hours of harvest work — irreplaceable without re-harvest).
# --verbose / -v: bypass the Pit Wall TUI; show raw remote output.
ZAP_VAULT=0
# --stock-entry-too: on an OpenABL rig also remove etk-stock.conf + loader.conf (see BLSRESTORE).
STOCK_ENTRY_TOO=0
for arg in "$@"; do
    case "$arg" in
        --zap-vault)  ZAP_VAULT=1 ;;
        --stock-entry-too) STOCK_ENTRY_TOO=1 ;;
        --verbose|-v) ETK_VERBOSE=1 ;;
    esac
done

# ==========================================================
# SSH PAIRING (host -> rig)
# Ensure passwordless auth before the remote teardown — and BEFORE the TUI
# activates, so the (at most one) password prompt is clean. etk_pair.sh is
# test-first + idempotent: a paired host pays zero passwords. Mirrors the
# install.sh gate so uninstall works even from a host that never installed.
# ==========================================================
if [ -f "./scripts/etk_pair.sh" ]; then
    bash ./scripts/etk_pair.sh "$RIG_SSH"
    if [ $? -ne 0 ]; then
        echo -e "${R}>>> SSH pairing failed — cannot reach the rig passwordlessly.${N}"
        echo -e "${R}    Fix the handshake (README / WINDOWS_HOST_README.md), then re-run.${N}"
        exit 1
    fi
fi

# Source the install-time TUI library (host-only). Falls back to plain
# output when stdout isn't a tty or ETK_VERBOSE=1.
source ./tools/tui.sh 2>/dev/null || true

# Configure the dashboard for the 4-step uninstall flow.
TUI_HEADER_TITLE="ETK UNINSTALL"
TUI_TOTAL_STEPS=4
TUI_STEP_LABELS=(
    "STAND DOWN SVCS"
    "RESTORE STOCK  "
    "REMOVE ETK     "
    "FINAL STATUS   "
)

if tui_should_activate; then
    tui_init
fi

# Announce the vault disposition early so the operator can abort if they
# meant to pass --zap-vault and forgot (or vice versa).
if [ "$ZAP_VAULT" = "1" ]; then
    if [ "$TUI_ACTIVE" = "1" ]; then
        tui_log "[--zap-vault] banked shaders will be DESTROYED on this run"
    else
        echo -e "${R}>>> WARNING: --zap-vault passed. Banked shaders will be DESTROYED.${N}"
        echo ""
    fi
else
    if [ "$TUI_ACTIVE" = "1" ]; then
        tui_log "Vault preserved (default). Pass --zap-vault to also destroy."
    else
        echo -e "${Y}>>> Your banked shader vault will be PRESERVED on this uninstall."
        echo -e "    To destroy the vault too, re-run with:  ./uninstall.sh --zap-vault${N}"
        echo ""
    fi
fi

# Helper: run a remote heredoc command, capture output. In verbose mode,
# replay the captured output; in TUI mode, suppress (datalog surfaces
# the user-meaningful events).
run_remote_block() {
    local outfile=$(mktemp /tmp/etk_uninstall_XXXXXX)
    ssh $RIG_SSH > "$outfile" 2>&1
    local rc=$?
    if [ "$TUI_ACTIVE" != "1" ]; then
        cat "$outfile"
    fi
    rm -f "$outfile"
    return $rc
}

# ==========================================================
# STEP 0: STAND DOWN SERVICES
# Stop the Sentry cleanly via systemctl (not pkill — let it shutdown), then
# kill any worker processes by exact script name. Narrow pkill scope so we
# never collide with EmulationStation or user files containing "etk".
# ==========================================================
tui_step_start 0
tui_log "Stopping etk.service and quiescing daemons"
ssh $RIG_SSH > /tmp/etk_uninstall_stop.log 2>&1 << 'STOP'
    systemctl stop etk.service    2>/dev/null
    systemctl disable etk.service 2>/dev/null

    pkill -9 -f "mango_bridge.sh" 2>/dev/null
    pkill -9 -f "vault_d.sh"      2>/dev/null
    pkill -9 -f "thermal_d.sh"    2>/dev/null
    pkill -9 -f "input_d.py"      2>/dev/null
    pkill -9 -f "etk_pitstop.py"  2>/dev/null

    sleep 1
    echo "    Processes quiesced."
STOP
[ "$TUI_ACTIVE" != "1" ] && cat /tmp/etk_uninstall_stop.log
rm -f /tmp/etk_uninstall_stop.log
tui_log "Sentry stopped, worker daemons killed"
tui_step_done 0

# ==========================================================
# STEP 1: RESTORE STOCK HARDWARE STATES
# CPU governors back to schedutil; freq caps released; GPU governor back
# to simple_ondemand. Must run while the rig is still up (before files
# are removed in Step 2).
# ==========================================================
tui_step_start 1
tui_log "Restoring CPU governors to schedutil"
ssh $RIG_SSH > /tmp/etk_uninstall_hw.log 2>&1 << 'HW'
    # CPU: restore schedutil on big & little clusters, release freq caps
    echo "schedutil" | tee /sys/devices/system/cpu/cpufreq/policy4/scaling_governor >/dev/null 2>&1
    echo "schedutil" | tee /sys/devices/system/cpu/cpufreq/policy7/scaling_governor >/dev/null 2>&1
    cat /sys/devices/system/cpu/cpufreq/policy4/cpuinfo_max_freq \
        > /sys/devices/system/cpu/cpufreq/policy4/scaling_max_freq 2>/dev/null
    cat /sys/devices/system/cpu/cpufreq/policy7/cpuinfo_max_freq \
        > /sys/devices/system/cpu/cpufreq/policy7/scaling_max_freq 2>/dev/null
    echo "    CPU governors restored to schedutil."

    # GPU: try kgsl class path first, then devfreq/kgsl-3d0, then the post-
    # relocation devfreq/3d00000.gpu (matches the install-time profile fix).
    GPU_PATH=$(find /sys/class/kgsl/ -name "kgsl-3d0" 2>/dev/null | head -n 1)
    if [ -d "$GPU_PATH" ]; then
        echo "simple_ondemand" | tee "$GPU_PATH/devfreq/governor" >/dev/null 2>&1
        echo 1 | tee "$GPU_PATH/adreno/throttling"                >/dev/null 2>&1
        echo "    GPU restored via $GPU_PATH"
    elif [ -d "/sys/class/devfreq/kgsl-3d0" ]; then
        echo "simple_ondemand" | tee /sys/class/devfreq/kgsl-3d0/governor >/dev/null 2>&1
        echo "    GPU restored via /sys/class/devfreq/kgsl-3d0"
    elif [ -d "/sys/class/devfreq/3d00000.gpu" ]; then
        echo "simple_ondemand" | tee /sys/class/devfreq/3d00000.gpu/governor >/dev/null 2>&1
        echo "    GPU restored via /sys/class/devfreq/3d00000.gpu"
    else
        echo "    GPU path not found — manual check may be needed."
    fi
HW
[ "$TUI_ACTIVE" != "1" ] && cat /tmp/etk_uninstall_hw.log
rm -f /tmp/etk_uninstall_hw.log
tui_log "Stock CPU + GPU governors restored"
tui_step_done 1

# ==========================================================
# STEP 2: REMOVE ETK FILES FROM RIG
# Specific removal order: systemd unit, sentry script, pitstop launcher,
# MangoHud config, crash log, then ETK_ROOT (with or without vault).
# Heredoc is UNQUOTED (CLEAN, not 'CLEAN') so $ZAP_VAULT and $ETK_ROOT
# expand on the host side before reaching the remote shell.
# ==========================================================
tui_step_start 2
tui_log "Removing ETK files from rig"
ssh $RIG_SSH > /tmp/etk_uninstall_clean.log 2>&1 << CLEAN
    # Systemd unit
    rm -f /storage/.config/system.d/etk.service
    echo "    Removed: etk.service"

    # GTK boot-identity line (oneshot + its basic.target.wants enable symlink)
    rm -f /storage/.config/system.d/etk-gtk-version.service /storage/.config/system.d/basic.target.wants/etk-gtk-version.service
    echo "    Removed: etk-gtk-version.service (boot line)"

    # Sentry script — correct filename (legacy uninstall referenced 01-etk-startup.sh)
    rm -f /storage/.config/custom_scripts/01-etk-sentry.sh
    echo "    Removed: 01-etk-sentry.sh"

    # DP capture-audio S16 pin (install.sh STEP 6.75): lives OUTSIDE $ETK_ROOT
    # like the profile.d entries, so remove explicitly; bounce WirePlumber so
    # the stock S24 negotiation returns immediately.
    if [ -f /storage/.config/wireplumber/wireplumber.conf.d/50-etk-dp-audio-s16.conf ]; then
        rm -f /storage/.config/wireplumber/wireplumber.conf.d/50-etk-dp-audio-s16.conf
        systemctl restart wireplumber 2>/dev/null
        echo "    Removed: WirePlumber DP-audio S16 pin"
    fi
    # Capture S16 pin (STEP 6.75) + Flip 2 internal-mic UCM overlay (STEP 6.76).
    # The overlay bind (if live) clears on the next boot once the unit is gone;
    # no in-session unmount while WirePlumber holds the card's UCM.
    if [ -f /storage/.config/wireplumber/wireplumber.conf.d/51-etk-capture-s16.conf ]; then
        rm -f /storage/.config/wireplumber/wireplumber.conf.d/51-etk-capture-s16.conf
        systemctl restart wireplumber 2>/dev/null
        echo "    Removed: WirePlumber capture S16 pin"
    fi
    systemctl disable etk-ucm.service 2>/dev/null
    rm -f /storage/.config/system.d/etk-ucm.service /storage/.config/etk-ucm-bind.sh
    rm -rf /storage/.config/etk-ucm
    echo "    Removed: etk-ucm.service + internal-mic UCM overlay (stock UCM from the next boot)"

    # Stage III stability harness (v0.2.0): oneshot unit, coredump script,
    # profile.d env snippet. Restore the Rocknix stock core_pattern
    # (|/bin/false — cores discarded) so the rig leaves no ETK behavior behind.
    systemctl disable --now etk-stage3.service 2>/dev/null
    rm -f /storage/.config/system.d/etk-stage3.service
    rm -f /storage/.config/custom_scripts/02-etk-coredump.sh
    rm -f /storage/.config/profile.d/098-etk-stage3
    echo "|/bin/false" > /proc/sys/kernel/core_pattern 2>/dev/null
    echo "    Removed: etk-stage3.service / 02-etk-coredump.sh / 098-etk-stage3 (core_pattern restored)"

    # SD game-tree rebind (crash-card storage model): drop the oneshot unit +
    # its script. The live bind-mounts (if a SDGAMES card is in) clear on the
    # next boot once the service is gone — no risky in-session unmount here.
    systemctl disable --now etk-sd-rebind.service 2>/dev/null
    rm -f /storage/.config/system.d/etk-sd-rebind.service
    rm -f /storage/.config/custom_scripts/etk-sd-rebind.sh
    echo "    Removed: etk-sd-rebind.service / etk-sd-rebind.sh (SD game-tree binds clear on next boot)"

    # Custom Turnip (Stage IV): drop the boot bind-mount unit + its resolver +
    # unbind so the rig falls back to the stock squashfs driver. Leaves
    # /storage/turnip/ (the driver catalog + the operator's selection) in place —
    # build artifacts, not ETK runtime.
    systemctl disable --now etk-turnip.service 2>/dev/null
    umount /usr/lib/libvulkan_freedreno.so 2>/dev/null || true
    rm -f /storage/.config/system.d/etk-turnip.service /storage/.config/etk-turnip-bind.sh
    echo "    Removed: etk-turnip.service + bind resolver (stock Turnip restored; /storage/turnip/ catalog kept)"

    # Turnip driver dials (Pitstop DRIVER tab): the profile.d injection lives
    # OUTSIDE ETK_ROOT, so it would otherwise keep altering Turnip after the kit
    # is gone. Remove it so the rig reverts to Turnip's built-in autotune.
    rm -f /storage/.config/profile.d/097-etk-turnip-dials
    echo "    Removed: 097-etk-turnip-dials (Turnip dials reverted to default)"

    # Pitlink switch (Pitstop TOOLS > Pitlink): same OUTSIDE-ETK_ROOT profile.d
    # story — remove or GTK_PITLINK keeps reaching RPCS3 post-uninstall. The
    # dot-tmp is the toggle's atomic-write scratch (never sourced; swept too).
    rm -f /storage/.config/profile.d/095-etk-pitlink /storage/.config/profile.d/.095-etk-pitlink.tmp
    echo "    Removed: 095-etk-pitlink (Pitlink engineer link off)"
    # GT6 bundled patches (install STEP 6.5545): the kit's per-title patch file and
    # its one-time seed marker. Enablement rows for a file that no longer exists
    # are inert to RPCS3; a reinstall re-seeds (marker gone).
    rm -f /storage/.config/rpcs3/patches/BCUS98296_patch.yml /storage/.config/etk_patch_seed.BCUS98296
    echo "    Removed: GT6 bundled patch file + seed marker"

    # Pitlink USB (install.sh STEP 6.73): disable + remove the unit, never stop it here --
    # stopping rebinds the UDC and would cut this uninstall's own USB-net ssh. Its function
    # (configfs, volatile) leaves at the next boot, and the unit can't start without 095.
    systemctl disable etk-pitlink-usb.service >/dev/null 2>&1
    rm -f /storage/.config/system.d/etk-pitlink-usb.service
    systemctl daemon-reload
    echo "    Removed: etk-pitlink-usb.service (Pitlink USB function leaves at the next boot)"

    # Pitlink garage debug_env (ARMSX3_* diagnostics for the next launch): same
    # OUTSIDE-ETK_ROOT profile.d story; the dot-tmp is its atomic-write scratch.
    rm -f /storage/.config/profile.d/099-etk-debug-env /storage/.config/profile.d/.099-etk-debug-env.tmp
    echo "    Removed: 099-etk-debug-env (Pitlink debug env cleared)"

    # Hunt grants (docs/AUTONOMY_SPEC.md): the rig grant and the Pitstop TOOLS > Autonomy
    # switch live OUTSIDE ETK_ROOT; the hunt cores/drivers + override are removed here too,
    # because the keep-vault branch below preserves emulators/.
    rm -f /storage/.config/etk-autonomy /storage/.config/.etk-autonomy.tmp /storage/.config/etk-hunt.grant /storage/.config/etk-hunt.grant.tmp
    rm -rf $ETK_ROOT/emulators/hunt $ETK_ROOT/drivers/hunt
    echo "    Removed: hunt grant, Autonomy switch, hunt cores/drivers (no hunt can act)"

    # RPCS3 runtime env flags (install.sh STEP 6.56): same OUTSIDE-ETK_ROOT
    # profile.d story — remove or the flags keep reaching RPCS3 post-uninstall.
    rm -f /storage/.config/profile.d/096-etk-rpcs3-flags
    echo "    Removed: 096-etk-rpcs3-flags (RPCS3 env flags cleared)"

    # Custom RPCS3 build (dev/experimental, single on/off flag — no Pitstop
    # tab): drop the boot bind-mount unit + its resolver + unbind so the rig
    # falls back to the stock squashfs rpcs3-sa. Leaves /storage/rpcs3/ (the
    # staged build) in place — build artifact, not ETK runtime.
    systemctl disable --now etk-rpcs3.service 2>/dev/null
    umount /usr/bin/rpcs3-sa 2>/dev/null || true
    umount /run/etk-rpcs3-stock 2>/dev/null; rmdir /run/etk-rpcs3-stock 2>/dev/null   # the bind script's stock handle
    rm -f /storage/.config/system.d/etk-rpcs3.service /storage/.config/etk-rpcs3-bind.sh
    # Per-title CORE launch wrapper (multigame lane): generated by install.sh
    # STEP 6.55, bound over rpcs3-sa by the resolver just removed. The card
    # catalog ($ETK_ROOT/emulators) + core_map.tsv go with $ETK_ROOT below.
    rm -f /storage/.config/etk-rpcs3-launch.sh
    echo "    Removed: etk-rpcs3.service + bind resolver + core launch wrapper (stock rpcs3-sa restored; /storage/rpcs3/ build kept)"

    # Audio watchdog (install.sh STEP 6.57): boot oneshot pointing into
    # $ETK_ROOT — must go, or every boot logs a unit failure once ETK_ROOT
    # is gone. (The probe-race revive is lost post-uninstall: stock ROCKNIX
    # behavior restored, silent-boot lottery and all.)
    systemctl disable --now etk-audio-watchdog.service 2>/dev/null
    rm -f /storage/.config/system.d/etk-audio-watchdog.service
    echo "    Removed: etk-audio-watchdog.service (stock audio bring-up behavior restored)"

    # POWER profile (Pitstop POWER tab): the boot applier re-pins CPU/GPU
    # governors + clocks every boot, so it would keep overriding stock power
    # management after uninstall. Drop the unit + applier; thermal_d's own
    # governor handling returns to stock. Leaves /storage/etk-power/ profile.
    systemctl disable --now etk-power.service 2>/dev/null
    rm -f /storage/.config/system.d/etk-power.service /storage/.config/etk-power-apply.sh
    # POWER handed its CPU governor to ROCKNIX's ps3.cpugovernor (runemu applies it per launch);
    # give the PS3 platform back to ROCKNIX's default (system.cpugovernor). set_setting/del_setting
    # are bash-only.
    [ -r /etc/profile.d/001-functions ] && command -v bash >/dev/null 2>&1 \
        && bash -c '. /etc/profile.d/001-functions && del_setting ps3.cpugovernor' >/dev/null 2>&1
    echo "    Removed: etk-power.service + applier (stock power management restored; PS3 governor back to ROCKNIX's default)"

    # Panic Black Box: stop the recorder + drop the ramoops module confs.
    # Harvested dumps live under etk_telemetry/blackbox (survives default
    # uninstall like the rest of telemetry). NOTE: the reserve_mem= grub
    # cmdline token is NOT auto-reverted here (boot-path edits stay operator-
    # run: scripts/arm_blackbox.sh --revert); a stale 1MiB reservation is
    # harmless if left.
    # DP-mirror daemon (install.sh STEP 6.7): never removed before 2026-10-09 -- it stayed
    # enabled after an uninstall, restarting a script the bin/ removal below deletes.
    systemctl disable --now etk-dpmirror.service 2>/dev/null
    rm -f /storage/.config/system.d/etk-dpmirror.service
    echo "    Removed: etk-dpmirror.service"

    # USB-net heal (install.sh STEP 6.72) + the diagnostic udev trace that a
    # tools/usbnet_heal.sh --trace stage may have left. The heal log is kept.
    systemctl disable etk-usbnet-heal.service etk-udevtrace.service 2>/dev/null
    rm -f /storage/.config/system.d/etk-usbnet-heal.service /storage/.config/system.d/etk-udevtrace.service /storage/.config/custom_scripts/etk-usbnet-heal.sh
    echo "    Removed: etk-usbnet-heal.service (USB-net heal)"

    # UFS clock pin (install.sh STEP 6.74): drop it and hand the clocks back to ufshcd's
    # scaling now (stock behaviour). The pin log is kept.
    systemctl disable etk-ufs-pin.service 2>/dev/null
    rm -f /storage/.config/system.d/etk-ufs-pin.service /storage/.config/custom_scripts/etk-ufs-pin.sh
    for d in /sys/bus/platform/devices/*.ufshc; do [ -e "$d/clkscale_enable" ] && echo 1 > "$d/clkscale_enable" 2>/dev/null; done
    echo "    Removed: etk-ufs-pin.service (UFS clock scaling restored)"

    # USB wake off (install.sh STEP 6.77): drop it; the kernel's own wake flags return at the
    # next boot (sysfs resets). The log is kept.
    systemctl disable etk-usb-nowake.service 2>/dev/null
    rm -f /storage/.config/system.d/etk-usb-nowake.service /storage/.config/custom_scripts/etk-usb-nowake.sh
    echo "    Removed: etk-usb-nowake.service (stock USB wake from the next boot)"

    # Battery guard (install.sh STEP 6.79): stop the poll, drop the sleep hooks and any armed
    # RTC alarm. The log is kept.
    systemctl disable --now etk-battery-guard.service 2>/dev/null
    systemctl disable etk-battery-guard-arm.service etk-battery-guard-resume.service 2>/dev/null
    echo 0 > /sys/class/rtc/rtc0/wakealarm 2>/dev/null
    rm -f /storage/.config/system.d/etk-battery-guard.service /storage/.config/system.d/etk-battery-guard-arm.service /storage/.config/system.d/etk-battery-guard-resume.service /storage/.config/custom_scripts/etk-battery-guard.sh /storage/.config/etk_battery_guard.conf
    echo "    Removed: etk-battery-guard (no power-off at the battery floor)"

    # mDNS name heal (install.sh STEP 6.78): stop the timer and drop it; avahi's own name
    # handling (a -N rename sticks until a reboot) returns at once. The log is kept.
    systemctl disable --now etk-mdns-heal.timer 2>/dev/null
    rm -f /storage/.config/system.d/etk-mdns-heal.timer /storage/.config/system.d/etk-mdns-heal.service /storage/.config/custom_scripts/etk-mdns-heal.sh
    echo "    Removed: etk-mdns-heal.timer (mDNS name heal)"

    # VPU firmware (install.sh STEP 6.86): drop the unit, hand firmware_class.path back
    # (cleared, or the value the unit displaced; only when it is still ours: a newline
    # write, since an empty write never reaches the kernel), delete the staged blob and
    # the log. No rebind: the encoder stays up until the next boot, dark after it.
    systemctl disable etk-vpu-fw.service 2>/dev/null
    rm -f /storage/.config/system.d/etk-vpu-fw.service
    VPUP=/sys/module/firmware_class/parameters/path
    if [ "\$(cat \$VPUP 2>/dev/null)" = /storage/etk-fw ]; then
        VPUD=\$(cat /storage/etk-fw/.displaced_path 2>/dev/null)
        if [ -n "\$VPUD" ]; then printf '%s' "\$VPUD" > \$VPUP 2>/dev/null; else echo > \$VPUP 2>/dev/null; fi
    fi
    rm -rf /storage/etk-fw
    rm -f /storage/etk_vpu_fw.log
    echo "    Removed: etk-vpu-fw.service + /storage/etk-fw (iris encoder firmware path cleared)"

    systemctl disable --now etk-blackbox.service 2>/dev/null
    rm -f /storage/.config/system.d/etk-blackbox.service
    rm -f /storage/.config/modules-load.d/etk-ramoops.conf /storage/.config/modprobe.d/etk-ramoops.conf
    echo "    Removed: etk-blackbox.service + ramoops module confs (grub token left; use arm_blackbox.sh --revert)"

    # OS-update coherence guard (STEP 6.45): unit + heal bundle + marker.
    # The displaced-kernel backup (KERNEL.osguard-displaced) is left in place —
    # it may be the only copy of a kernel the operator still wants.
    systemctl disable --now etk-osguard.service 2>/dev/null
    rm -f /storage/.config/system.d/etk-osguard.service
    rm -rf /storage/rocknix-gtk/heal
    rm -f /storage/.etk-osguard-last
    echo "    Removed: etk-osguard.service + heal bundle (KERNEL.osguard-displaced backup kept if present)"

    # Custom kernel (Tier K / STEP 6.4): the grub restore runs in its own
    # QUOTED heredoc below (GRUBRESTORE) -- it lived here until 2026-10-09 and
    # this heredoc expanded its $CFG/$GE/awk $0 on the HOST, so it never edited
    # a grub.cfg and then deleted the kernel the default entry still booted.

    # Private Paddock credential (0.3.0): contains the user's GitHub token —
    # must not survive an uninstall. The paddock repo itself is untouched
    # (it's the user's own backup; uninstall never deletes remote data).
    rm -f /storage/roms/etk/config/paddock.json
    echo "    Removed: paddock.json (GitHub credential; remote paddock repo untouched)"

    # Legacy carcasses from earlier ETK phases (Phase 12 + pre-rename Phase 13).
    # The pre-rename install left a separate etk-guardian.service unit pointing
    # at the old 01-etk-startup.sh — when the script was renamed to
    # 01-etk-sentry.sh and the unit to etk.service, neither old half was cleaned
    # up. The dead unit sits in a status=127 restart loop forever, spamming the
    # systemd journal.
    systemctl disable --now etk-guardian.service 2>/dev/null
    rm -f /storage/.config/system.d/etk-guardian.service
    rm -f /storage/.config/custom_scripts/etk_sentry.sh
    rm -f /storage/.config/01-etk-startup.sh
    systemctl daemon-reload 2>/dev/null
    echo "    Removed: legacy etk-guardian.service / etk_sentry.sh / 01-etk-startup.sh"

    # Tools menu launcher (current and any legacy uppercase-space name)
    rm -f "/storage/.config/modules/etk_pitstop.sh"
    rm -f "/storage/.config/modules/ETK PITSTOP.sh"
    echo "    Removed: pitstop launcher from modules"

    # Chiaki Tools-menu entry + stream log. The pairing secrets in
    # /storage/.config/chiaki/ are PRESERVED (re-pairing needs the console
    # PIN flow again) unless --zap-vault, which removes everything precious.
    rm -f "/storage/.config/modules/etk_chiaki.sh"
    rm -f "/storage/.config/modules/etk_chiaki.svg"
    rm -f /storage/etk_chiaki.log
    echo "    Removed: chiaki launcher from modules"
    if [ "$ZAP_VAULT" = "1" ]; then
        rm -rf /storage/.config/chiaki
        echo "    Removed: chiaki pairing config (ZAP)"
    else
        echo "    Preserved: /storage/.config/chiaki (console pairing)"
    fi

    # ETK mako notification style (install.sh STEP 1). Same
    # outside-ETK_ROOT story as the profile.d entries above: the criteria
    # sections live in ROCKNIX's own /storage/.config/mako/config, so an
    # ETK_ROOT cleanup leaves them behind and the rig keeps styling toasts
    # for a kit that is gone. Strip only OUR sections (header -> next
    # [section] or EOF) and leave the rest of the operator's file intact.
    # NOTE: this runs inside the UNQUOTED 'CLEAN' heredoc, so every awk \$
    # must be escaped or the host shell eats it before the rig sees it.
    MCFG=/storage/.config/mako/config
    if [ -f "\$MCFG" ]; then
        awk '
          /^\[app-name="ETK Pitstop"\]/  { skip=1; next }
          /^\[app-name="ETK"\]/          { skip=1; next }
          /^\[app-name="ETK Progress"\]/ { skip=1; next }
          skip && /^\[/ { skip=0 }
          !skip { print }
        ' "\$MCFG" \
          | awk 'NF{last=NR} {ln[NR]=\$0} END{for(i=1;i<=last;i++)print ln[i]}' \
          > "\$MCFG.etk.tmp" && mv "\$MCFG.etk.tmp" "\$MCFG"
        XDG_RUNTIME_DIR=/var/run/0-runtime-dir makoctl reload 2>/dev/null
        echo "    Removed: ETK mako style (toasts revert to ROCKNIX default)"
    fi

    # ETK MangoHud overlay
    rm -f /storage/.config/MangoHud/MangoHud.conf
    echo "    Removed: MangoHud overlay config"

    # Crash log
    rm -f /storage/etk_crash_report.log
    echo "    Removed: crash log"

    # ETK_ROOT — vault handling
    if [ "$ZAP_VAULT" = "1" ]; then
        rm -rf $ETK_ROOT
        echo "    Removed: ETK_ROOT + vault (ZAP)"
    else
        # Preserve vault, remove everything else under ETK_ROOT.
        rm -rf $ETK_ROOT/bin
        rm -rf $ETK_ROOT/scripts
        rm -rf $ETK_ROOT/tools
        rm -rf $ETK_ROOT/config
        rm -rf $ETK_ROOT/logs
        rm -rf $ETK_ROOT/pro-tuning
        rm -f  $ETK_ROOT/telemetry.log
        rm -f  $ETK_ROOT/etk.conf
        echo "    Preserved: $ETK_ROOT/vault (shader bank intact, incl. os_profiles baselines)"
        echo "    Removed:   ETK_ROOT scripts, bin, tools, config, logs, pro-tuning, etk.conf"
    fi
CLEAN

# ==========================================================
# GRUB-ERA BOOT MENU (ROCKNIX <= 20260901): take the custom kernel out of the
# boot path, then drop its files. Both grub twins are rebuilt from the SYSTEM's
# canonical grub.cfg (exactly what update.sh deploys) plus ONE kit delta: the
# NUMERIC default pinned on this device's own entry, the same transform as
# install.sh's stock-convergence (KERNELCFGREMOTE). Without the pin a stock
# 20260901 boots menu entry 0 (rp5) on the internal 4Kn ESP — the abl block's
# string-id default does not resolve (manual §A.2, test_grub_default.sh). The
# device entry comes from the canonical cfg's own abl model map; no canonical
# cfg (an older OS) = strip the ETK entries + pin in place instead.
# INVARIANT: a kernel file the menu still boots is never deleted — if either
# twin still names KERNEL.gtktest/KERNEL.etk-stock, everything is kept and the
# run says so (2026-10-09: the version of this block that lived in CLEAN above
# expanded on the host, edited nothing, and deleted the default entry's kernel).
# Quoted heredoc: everything below runs on the rig. Harness:
# tools/test_uninstall_grub.sh (--against 43741cd fails).
# ==========================================================
G_OUT=$(ssh $RIG_SSH "FLASH='/flash' CANON='/usr/share/bootloader/boot/grub/grub.cfg' sh -s" 2>&1 << 'GRUBRESTORE'
HAVE=""
for CFG in "$FLASH/EFI/BOOT/grub.cfg" "$FLASH/boot/grub/grub.cfg"; do [ -f "$CFG" ] && HAVE="$HAVE $CFG"; done
[ -n "$HAVE" ] || exit 0    # ABL chain: no grub (ABLRESTORE below owns the slot)
ETK=0
for CFG in $HAVE; do grep -q -e etk-gtk -e etk-fallback -e etk-sdcard -e '^# ETK: pin default' "$CFG" && ETK=1; done
[ -f "$FLASH/KERNEL.gtktest" ] && ETK=1
[ "$ETK" = 1 ] || exit 0
MODEL=${MODEL:-$(tr -d '\000' < /proc/device-tree/model 2>/dev/null)}
DEV=""; IDX=""
if [ -f "$CANON" ] && [ -n "$MODEL" ]; then
    DEV=$(awk -v m="\"$MODEL\"" 'index($0, "abl_model}\" = " m) { s=$0; sub(/.*set abl_dev="/, "", s); sub(/".*/, "", s); print s; exit }' "$CANON")
    [ -n "$DEV" ] && IDX=$(awk -v q="'$DEV' {" '/^menuentry /{ if (index($0,q)) { print n+0; exit } n++ }' "$CANON")
    printf '%s' "$IDX" | grep -Eq '^[0-9]+$' || IDX=""
fi
mount -o remount,rw "$FLASH" 2>/dev/null
TS=$(date +%Y%m%d_%H%M%S)
for CFG in $HAVE; do
    cp "$CFG" "$CFG.etkbak-$TS"
    if [ -n "$IDX" ]; then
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
        ' "$CANON" > "$CFG.new" && mv "$CFG.new" "$CFG"
    else
        awk '
            (index($0,"etk-gtk") || index($0,"etk-fallback") || index($0,"etk-sdcard")) && /menuentry/ {inblk=1; next}
            inblk && /^}/ {inblk=0; next}
            inblk {next}
            /^# etk-sdcard/ {next}
            /^set fallback=/ {next}
            {print}
        ' "$CFG" | awk '
            /^# ETK: pin default NUMERICALLY/ { skip=2; next }
            skip>0 && /^# / { next }
            skip>0 && /^set default=/ { skip=1; next }
            skip>0 && /^set timeout=/ { next }
            skip>0 && /^$/ { skip=0; next }
            { print }
        ' > "$CFG.new" && mv "$CFG.new" "$CFG"
    fi
done
LEFT=$(grep -l -e '/KERNEL.gtktest' -e '/KERNEL.etk-stock' $HAVE 2>/dev/null | tr '\n' ' ')
if [ -n "$LEFT" ]; then
    rm -f "$FLASH/EFI/BOOT/grub.cfg.new" "$FLASH/boot/grub/grub.cfg.new"
    sync; mount -o remount,ro "$FLASH" 2>/dev/null
    echo "    FAILED: grub still boots the GTK kernel ($LEFT) -- KERNEL.gtktest/KERNEL.etk-stock KEPT so the menu can boot; backups *.etkbak-$TS"
    echo "GRUBRESTORE_FAIL left=$LEFT"
    exit 1
fi
for GE in "$FLASH/EFI/BOOT/grubenv" "$FLASH/boot/grub/grubenv"; do
    if grep -q 'saved_entry=etk-' "$GE" 2>/dev/null; then
        printf '# GRUB Environment Block\nsaved_entry=%s\n' "${DEV:-rpflip2}" > "$GE.tmp"
        N=$(wc -c < "$GE.tmp")
        dd if=/dev/zero bs=1 count=$((1024 - N)) 2>/dev/null | tr '\0' '#' >> "$GE.tmp"
        mv "$GE.tmp" "$GE"
    fi
done
rm -f "$FLASH/KERNEL.gtktest" "$FLASH/KERNEL.etk-stock" "$FLASH"/boot/grub/etk-*.dtb
sync
mount -o remount,ro "$FLASH" 2>/dev/null
FIRST=$(echo $HAVE | cut -d' ' -f1)
DEF=$(grep '^set default=' "$FIRST" | tail -1 | sed 's/^set default=//')
NAME=""; [ -n "$DEF" ] && NAME=$(awk -F"'" -v d="$DEF" '/^menuentry /{ if (n == d+0) { print $2; exit } n++ }' "$FIRST")
echo "    Restored: boot menu -> $([ -n "$IDX" ] && echo "canonical stock + default pinned on '$NAME' (index $DEF)" || echo "ETK entries stripped in place (no canonical cfg${DEV:+ }${DEV:-, device unknown})"); removed KERNEL.gtktest + KERNEL.etk-stock"
echo "GRUBRESTORE_OK base=$([ -n "$IDX" ] && echo canonical || echo stripped) default_idx=${DEF:-none} default_entry='${NAME:-?}'"
GRUBRESTORE
)
printf '%s\n' "$G_OUT" | grep -v '^GRUBRESTORE_' >> /tmp/etk_uninstall_clean.log
case "$G_OUT" in
    *GRUBRESTORE_OK*base=canonical*) tui_log "Boot menu: stock, default $(printf '%s' "$G_OUT" | sed -n "s/.*default_entry=//p")" ;;
    *GRUBRESTORE_OK*)                tui_log "Boot menu: ETK entries stripped (no canonical cfg)" ;;
    *GRUBRESTORE_FAIL*)              tui_log "[WARN] Boot menu NOT restored; GTK kernel kept (see log)" ;;
esac

# ==========================================================
# ABL-ERA KERNEL SLOT (ROCKNIX 20261001+, ROCKNIX-ABL): put the parked stock
# boot.img back into /flash/KERNEL. install.sh STEP 6.4 (KERNELABLREMOTE)
# parked the OS's own KERNEL as KERNEL.etk-stock on the first deploy; there
# is no grub entry to strip here. Proven by read-back sha and the OS's own
# KERNEL.md5 (pristine=yes) before the parked copy is dropped. Quoted heredoc:
# everything below runs on the rig. Harness: tools/test_kernel_abl.sh.
# ==========================================================
ssh $RIG_SSH "FLASH='/flash' HEAL='/storage/rocknix-gtk/heal' sh -s" >> /tmp/etk_uninstall_clean.log 2>&1 << 'ABLRESTORE'
if [ -d "$FLASH/loader/entries" ] || [ "$(head -c 2 "$FLASH/KERNEL" 2>/dev/null)" = "MZ" ]; then
    # BLS boot chain (ROCKNIX 20261101+, OpenABL; P0 guard 2026-10-30): the slot already holds the
    # OS's own PE kernel. A KERNEL.etk-stock left from the ABL era is a boot.img -- OpenABL refuses it
    # ("not an EFI image"), so copying it into the slot, as the branch below would, boots the unit
    # DARK (card in a PC to recover). Nothing to restore here; drop the dead parked copy.
    if [ -f "$FLASH/KERNEL.etk-stock" ]; then
        if mount -o remount,rw "$FLASH" 2>/dev/null; then
            rm -f "$FLASH/KERNEL.etk-stock"; sync; mount -o remount,ro "$FLASH" 2>/dev/null
            echo "    BLS boot chain (ROCKNIX 20261101+): slot is the OS kernel, nothing to restore; removed the ABL-era KERNEL.etk-stock (a boot.img cannot boot here)"
        else
            echo "    BLS boot chain (ROCKNIX 20261101+): slot is the OS kernel, nothing to restore; KERNEL.etk-stock kept (/flash not remountable)"
        fi
    else
        echo "    BLS boot chain (ROCKNIX 20261101+): slot is the OS kernel, nothing to restore"
    fi
    rm -f "$HEAL/chain"
elif [ ! -d "$FLASH/EFI" ] && [ -f "$FLASH/KERNEL.etk-stock" ] && [ "$(head -c 8 "$FLASH/KERNEL.etk-stock" 2>/dev/null)" = "ANDROID!" ]; then
    W=$(sha256sum "$FLASH/KERNEL.etk-stock" | cut -d' ' -f1)
    OSMD5=$(cut -d' ' -f1 "$FLASH/KERNEL.md5" 2>/dev/null)
    if [ "$(sha256sum "$FLASH/KERNEL" | cut -d' ' -f1)" = "$W" ]; then
        echo "    ABL slot already holds the parked stock boot.img"
    elif mount -o remount,rw "$FLASH" 2>/dev/null \
         && cp "$FLASH/KERNEL.etk-stock" "$FLASH/KERNEL.new" && sync \
         && [ "$(sha256sum "$FLASH/KERNEL.new" | cut -d' ' -f1)" = "$W" ] \
         && mv -f "$FLASH/KERNEL.new" "$FLASH/KERNEL" && sync \
         && [ "$(sha256sum "$FLASH/KERNEL" | cut -d' ' -f1)" = "$W" ]; then
        echo "    Restored: stock boot.img -> $FLASH/KERNEL (ABL slot, sha-verified)"
    else
        rm -f "$FLASH/KERNEL.new"
        echo "    FAILED: could not restore $FLASH/KERNEL from KERNEL.etk-stock -- left as is; card in a PC: cp KERNEL.etk-stock KERNEL"
        mount -o remount,ro "$FLASH" 2>/dev/null
        exit 1
    fi
    M=$(md5sum "$FLASH/KERNEL" | cut -d' ' -f1)
    if [ -n "$OSMD5" ] && [ "$M" = "$OSMD5" ]; then
        rm -f "$FLASH/KERNEL.etk-stock"; sync
        echo "    Removed: KERNEL.etk-stock (slot is the OS kernel: md5 matches KERNEL.md5)"
    else
        echo "    Kept: KERNEL.etk-stock (slot md5 $M vs KERNEL.md5 ${OSMD5:-absent} -- not proven pristine)"
    fi
    mount -o remount,ro "$FLASH" 2>/dev/null
    rm -f "$HEAL/chain"
fi
ABLRESTORE
# ==========================================================
# OPENABL SET (ROCKNIX 20261101+): install.sh STEP 6.4 (bin/bls_deploy.sh) wrote the GTK
# kernel and its entry BESIDE the OS's own files, so removing them leaves the OS whole;
# KERNEL, rocknix.conf and dtbs/*.dtb are never touched. It also clears either
# tools/bls_trial.sh trial. etk-stock.conf and the loader.conf line STAY unless
# --stock-entry-too: rocknix.conf names no devicetree, so a unit whose Device model was
# never set boots dark on it. A foreign loader.conf is left alone.
# Harness: tools/test_kernel_bls.sh.
# ==========================================================
ssh $RIG_SSH "FLASH='/flash' STOCK_ENTRY_TOO='$STOCK_ENTRY_TOO' sh -s" >> /tmp/etk_uninstall_clean.log 2>&1 << 'BLSRESTORE'
E="$FLASH/loader/entries"; LC="$FLASH/loader/loader.conf"
[ -d "$E" ] && [ "$(head -c 2 "$FLASH/KERNEL" 2>/dev/null)" = "MZ" ] || exit 0
HAVE=""
for f in "$FLASH/KERNEL.gtk" "$FLASH/KERNEL.gtk.aside" "$FLASH/dtbs/etk" "$E/etk-gtk.conf" "$E"/etk-gtk+*.conf "$E/etk-stock.conf" "$LC"; do
    [ -e "$f" ] && HAVE=1
done
[ -n "$HAVE" ] || exit 0
mount -o remount,rw "$FLASH" 2>/dev/null || { echo "    FAILED: cannot remount $FLASH rw -- the GTK entry was left in place"; exit 0; }
rm -f "$FLASH/KERNEL.gtk" "$FLASH/KERNEL.gtk.aside" "$FLASH/KERNEL.gtk.new" "$E/etk-gtk.conf" "$E"/etk-gtk+*.conf
rm -rf "$FLASH/dtbs/etk"
OURS=no
case "$(cat "$LC" 2>/dev/null)" in "default etk-stock.conf"|"default etk-gtk.conf") OURS=yes ;; esac
if [ "$STOCK_ENTRY_TOO" = 1 ]; then
    rm -f "$E/etk-stock.conf"
    [ "$OURS" = yes ] && rm -f "$LC"
    echo "    Removed: the GTK kernel, its entry and the etk-stock entry; the rig boots rocknix.conf (needs its Device model set)"
elif [ -f "$E/etk-stock.conf" ]; then
    [ "$OURS" = yes ] && { printf 'default etk-stock.conf\n' > "$LC.new" && mv -f "$LC.new" "$LC"; }
    echo "    Removed: the GTK kernel and its entry. Kept: etk-stock.conf, the stock kernel on a named DTB (./uninstall.sh --stock-entry-too removes it)"
else
    [ "$OURS" = yes ] && rm -f "$LC"
    echo "    Removed: the GTK kernel and its entry; the rig boots rocknix.conf"
fi
sync
mount -o remount,ro "$FLASH" 2>/dev/null
BLSRESTORE
[ "$TUI_ACTIVE" != "1" ] && cat /tmp/etk_uninstall_clean.log
rm -f /tmp/etk_uninstall_clean.log
if [ "$ZAP_VAULT" = "1" ]; then
    tui_log "ETK files + rig vault destroyed"
else
    tui_log "ETK files removed; rig vault preserved"
fi
tui_step_done 2

# ==========================================================
# STEP 3: FINAL STATUS
# No destructive ops — confirms what's left on the host.
# Host-side ./vault is the offsite backup; never auto-deleted.
# ==========================================================
tui_step_start 3
if [ -d "./vault" ] && [ "$(ls -A ./vault 2>/dev/null)" ]; then
    tui_log "Host vault preserved at ./vault — your shader backup is safe"
    HOST_VAULT_STATUS="preserved"
else
    tui_log "No local vault found on host"
    HOST_VAULT_STATUS="absent"
fi
tui_step_done 3

# ==========================================================
# FINISH BANNER
# ==========================================================
TUI_FINISH_BANNER='━━━ KIT DECOMMISSIONED ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
if [ "$ZAP_VAULT" = "1" ]; then
    TUI_FINISH_LINE1='\033[32mSENTRY DISABLED\033[0m  •  \033[32mDAEMONS STOPPED\033[0m  •  \033[33mVAULT ZAPPED\033[0m'
else
    TUI_FINISH_LINE1='\033[32mSENTRY DISABLED\033[0m  •  \033[32mDAEMONS STOPPED\033[0m  •  \033[32mVAULT PRESERVED\033[0m'
fi
if [ "$HOST_VAULT_STATUS" = "preserved" ]; then
    TUI_FINISH_LINE2='Host vault backed up at ./vault — reinstall will push it back.'
else
    TUI_FINISH_LINE2='The rig is clean. No host-side vault to back up.'
fi
TUI_FINISH_LINE3='Reinstall anytime with:  ./install.sh'
TUI_FINISH_VERBOSE_HEAD='RETIREMENT COMPLETE. RIG RESTORED.'
if [ "$ZAP_VAULT" != "1" ]; then
    TUI_FINISH_VERBOSE_BODY="    Reinstall anytime with \033[1;33m./install.sh\033[0m — vault will be pushed back to rig."
else
    TUI_FINISH_VERBOSE_BODY="    Reinstall anytime with \033[1;33m./install.sh\033[0m."
fi
tui_finish
