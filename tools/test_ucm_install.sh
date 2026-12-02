#!/bin/bash
# ==========================================================
# tools/test_ucm_install.sh -- install.sh STEP 6.76 (Flip 2 internal mic: UCM overlay trio)
# ==========================================================
# Runs install.sh's real STEP 6.76 block (extracted) with a stub `ssh` that executes each
# remote command on a FAKE RIG in a temp dir (/storage, /sys/, /usr/share/alsa and
# /proc/mounts rewritten into it; for `sh -s` the piped script is rewritten too) and a stub
# systemctl that records calls and keeps the unit's wants-link. Two OS shapes:
#   20261202 (mic-native, our #3596): the booted DT routes "Internal Mic" and the stock
#     HiFi-RP.conf nests SectionDevice."Mic" under If.flip2-mic/True -> install says
#     "Flip 2 internal mic: native (ROCKNIX)", disables + removes etk-ucm.service and the
#     overlay (a 0.11.0 trio already on the rig included), and prints no [WARN];
#   20261101: the trio installs exactly as before.
# Plus STEP 6.4's OpenABL kit-DTB line: a stock tree that already carries the mic is INFO,
# not "[WARN] ... the internal mic stays off". Never contacts a rig.
# Optional real stock files: REAL_UCM_NATIVE=<20261202 HiFi-RP.conf> REAL_UCM_OLD=<20261101>.
#
#   tools/test_ucm_install.sh                  # working tree -- must PASS
#   tools/test_ucm_install.sh --against HEAD   # pre-change -- must FAIL
set -u
cd "$(dirname "$0")/.." || exit 1
REV=""; [ "${1:-}" = "--against" ] && REV="${2:?--against needs a revision}"
FAIL=0; PASS=0
ok()   { PASS=$((PASS+1)); printf 'ok   %s\n' "$*"; }
fail() { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$*"; }
TD=$(mktemp -d /tmp/etk_ucminst_XXXXXX)
[ -n "${KEEP:-}" ] && echo "sandbox: $TD" || trap 'rm -rf "$TD"' EXIT
S="$TD/src"; mkdir -p "$S/config/ucm"
for f in install.sh uninstall.sh config/etk-ucm.service config/etk-ucm-bind.sh config/ucm/sm8250-HiFi-RP.flip2.conf; do
    if [ -n "$REV" ]; then git show "$REV:$f" > "$S/$f" 2>/dev/null || : > "$S/$f"; else cp "$f" "$S/$f"; fi
done

awk '/^# STEP 6\.76:/ {i=1} /^# STEP 6\.8:/ {exit} i {print}' "$S/install.sh" > "$TD/block.sh"
[ -s "$TD/block.sh" ] && bash -n "$TD/block.sh" && ok "STEP 6.76 block extracted and parses" || { fail "no parseable STEP 6.76 block"; echo "test_ucm_install: $PASS passed, $FAIL failed"; exit 1; }
for w in 'systemctl disable etk-ucm.service' /storage/.config/system.d/etk-ucm.service /storage/.config/etk-ucm-bind.sh 'rm -rf /storage/.config/etk-ucm'; do
    grep -qF "$w" "$S/uninstall.sh" && ok "uninstall.sh still removes the trio: $w" || fail "uninstall.sh lost: $w"
done

UCM=usr/share/alsa/ucm2/Qualcomm/sm8250/HiFi-RP.conf
DT=sys/firmware/devicetree/base
CFG=storage/.config
# the 20261101 stock file = the overlay's base (the anti-drift reconstruction of tools/test_ucm_bind.sh)
awk '!body && /^#/ { next } !body && /^$/ { body=1; next } { body=1 }
     skip==2 { skip=0; if ($0 == "") next }
     /^\tConflictingDevice \[$/ && !seen { skip=1; seen=1 }
     skip==1 { if ($0 ~ /^\t\]$/) skip=2; next } { print }' config/ucm/sm8250-HiFi-RP.flip2.conf \
  | awk '/^SectionDevice."Mic" \{$/ { exit } { buf[++n]=$0 } END { while (n > 0 && buf[n] == "") n--; for (i = 1; i <= n; i++) print buf[i] }' > "$TD/ucm.old"
# the 20261202 stock file: the same + upstream's If.flip2-mic block (Mic nested under True)
{ cat "$TD/ucm.old"; printf '\nIf.flip2-mic {\n\tCondition {\n\t\tType String\n\t\tHaystack "${sys:firmware/devicetree/base/model}"\n'
  printf '\t\tNeedle "Retroid Pocket Flip2"\n\t}\n\tTrue {\n\t\tSectionDevice."Mic" {\n\t\t\tComment "Internal Microphone"\n\n'
  printf '\t\t\tConflictingDevice [\n\t\t\t\t"Headset"\n\t\t\t]\n\n\t\t\tEnableSequence [\n\t\t\t\tcset "name='"'"'TX_DEC0 Volume'"'"' 96"\n\t\t\t]\n\n'
  printf '\t\t\tValue {\n\t\t\t\tCapturePriority 50\n\t\t\t\tCapturePCM "hw:${CardId},2"\n\t\t\t}\n\t\t}\n\t}\n}\n'; } > "$TD/ucm.native"

# mkrig <case> <ucm file> <routing: mic|stock> [trio]: a Flip 2; "trio" = a 0.11.0 install already on it
mkrig() {
    R=$TD/rig/$1; rm -rf "$R"; mkdir -p "$R/$DT/sound" "$R/$(dirname "$UCM")" "$R/proc" "$R/stubs" "$R/$CFG"
    printf 'retroidpocket,rpflip2\0qcom,sm8250\0' > "$R/$DT/compatible"
    printf 'Microphone\0Internal Mic\0' > "$R/$DT/sound/widgets"
    if [ "$3" = mic ]; then printf 'AMIC2\0MIC BIAS2\0DMIC4\0Internal Mic\0DMIC4\0MIC BIAS3\0' > "$R/$DT/sound/audio-routing"
    else printf 'AMIC2\0MIC BIAS2\0' > "$R/$DT/sound/audio-routing"; rm -f "$R/$DT/sound/widgets"; fi
    cp "$2" "$R/$UCM"
    printf '/dev/root / squashfs ro 0 0\n' > "$R/proc/mounts"
    if [ "${4:-}" = trio ]; then
        mkdir -p "$R/$CFG/system.d/multi-user.target.wants" "$R/$CFG/etk-ucm"
        cp config/etk-ucm.service "$R/$CFG/system.d/etk-ucm.service"; cp config/etk-ucm-bind.sh "$R/$CFG/etk-ucm-bind.sh"
        cp config/ucm/sm8250-HiFi-RP.flip2.conf "$R/$CFG/etk-ucm/HiFi-RP.conf"
        ln -s /storage/.config/system.d/etk-ucm.service "$R/$CFG/system.d/multi-user.target.wants/etk-ucm.service"
    fi
    cat > "$R/stubs/systemctl" << STUB
#!/bin/sh
echo "systemctl \$*" >> "$R/systemctl.log"
case "\$1" in
  enable)  mkdir -p "$R/$CFG/system.d/multi-user.target.wants"; ln -sfn "\$2" "$R/$CFG/system.d/multi-user.target.wants/\$(basename "\$2")" ;;
  disable) rm -f "$R/$CFG/system.d/multi-user.target.wants/\$2" ;;
esac
exit 0
STUB
    chmod +x "$R/stubs/systemctl"
}
cat > "$TD/runner.sh" << 'RUNNER'
# install.sh's environment for one STEP 6.76 run; ssh = run on the fake rig $R
RIG_SSH=root@rig G= N= Y= C=
say() { printf 'SAY %s\n' "$1"; }
rw() { sed -e "s#/storage#$R/storage#g" -e "s#/sys/#$R/sys/#g" -e "s#/usr/share/alsa#$R/usr/share/alsa#g" -e "s#/proc/mounts#$R/proc/mounts#g"; }
ssh() {
    local cmd; shift; cmd=$(printf '%s' "$1" | rw); echo "SSH $1" >> "$R/ssh.log"
    case "$1" in
        *"sh -s"*) rw | PATH="$R/stubs:$PATH" sh -c "$cmd" ;;
        *)         PATH="$R/stubs:$PATH" sh -c "$cmd" ;;
    esac
}
. "$BLOCK" < /dev/null
RUNNER
step() {  # step <case> [VAR=val ...] -> $R/say
    R=$TD/rig/$1; shift
    ( cd "$S" && env -i PATH="$PATH" HOME="$TD" R="$R" BLOCK="$TD/block.sh" "$@" bash "$TD/runner.sh" > "$R/say" 2>&1 )
}
says() { grep -qF -- "$2" "$TD/rig/$1/say"; }
trio_gone() { local R=$TD/rig/$1; [ ! -e "$R/$CFG/system.d/etk-ucm.service" ] && [ ! -e "$R/$CFG/etk-ucm-bind.sh" ] && [ ! -e "$R/$CFG/etk-ucm" ] \
              && [ ! -L "$R/$CFG/system.d/multi-user.target.wants/etk-ucm.service" ]; }
trio_in() { local R=$TD/rig/$1; cmp -s "$R/$CFG/etk-ucm/HiFi-RP.conf" "$S/config/ucm/sm8250-HiFi-RP.flip2.conf" \
            && cmp -s "$R/$CFG/etk-ucm-bind.sh" <(tr -d '\r' < "$S/config/etk-ucm-bind.sh") \
            && cmp -s "$R/$CFG/system.d/etk-ucm.service" <(tr -d '\r' < "$S/config/etk-ucm.service") \
            && [ -L "$R/$CFG/system.d/multi-user.target.wants/etk-ucm.service" ]; }

native_case() {  # native_case <case> <ucm file> <label>
    mkrig "$1" "$2" mic trio; step "$1"; local R=$TD/rig/$1
    says "$1" "Flip 2 internal mic: native (ROCKNIX)" && ok "$3: install says 'Flip 2 internal mic: native (ROCKNIX)'" || fail "$3: no native line: $(cat "$R/say")"
    grep -q '^systemctl disable etk-ucm.service$' "$R/systemctl.log" 2>/dev/null && ! grep -q '^systemctl enable' "$R/systemctl.log" \
        && ok "$3: etk-ucm.service disabled, never enabled" || fail "$3: systemctl calls: $(tr '\n' '|' < "$R/systemctl.log" 2>/dev/null)"
    trio_gone "$1" && ok "$3: the 0.11.0 trio on the rig is removed (unit, wants-link, bind script, overlay)" || fail "$3: trio left on the rig: $(cd "$R/$CFG" && find . | tr '\n' ' ')"
    grep -q '\[WARN\]' "$R/say" && fail "$3: a [WARN] was printed: $(grep WARN "$R/say")" || ok "$3: no [WARN] (no false base=STALE)"
    cmp -s "$R/$UCM" "$2" && ok "$3: stock HiFi-RP.conf untouched" || fail "$3: stock UCM modified"
}
old_case() {  # old_case <case> <ucm file> <label>
    mkrig "$1" "$2" mic; step "$1"; local R=$TD/rig/$1
    trio_in "$1" && ok "$3: the trio installs as before (overlay, bind script, unit == config/, enabled)" || fail "$3: trio not installed: $(cat "$R/say")"
    says "$1" "Flip 2 internal mic: UCM overlay staged" && ok "$3: 'UCM overlay staged' (base=match)" || fail "$3: install line: $(grep -i mic "$R/say")"
    says "$1" "native" && fail "$3: read as native" || ok "$3: not read as native"
    grep -q '\[WARN\]' "$R/say" && fail "$3: a [WARN] was printed: $(grep WARN "$R/say")" || ok "$3: no [WARN]"
}

echo "== 20261202 (mic-native), upgrading a rig that carries the 0.11.0 trio"
native_case nat "$TD/ucm.native" "synthetic 20261202"
[ -n "${REAL_UCM_NATIVE:-}" ] && [ -f "$REAL_UCM_NATIVE" ] && native_case realnat "$REAL_UCM_NATIVE" "REAL 20261202 HiFi-RP.conf"

echo "== 20261101: the trio as before"
old_case old "$TD/ucm.old" "synthetic 20261101"
[ -n "${REAL_UCM_OLD:-}" ] && [ -f "$REAL_UCM_OLD" ] && old_case realold "$REAL_UCM_OLD" "REAL 20261101 HiFi-RP.conf"
mkrig bound "$TD/ucm.old" mic trio; cp config/ucm/sm8250-HiFi-RP.flip2.conf "$TD/rig/bound/$UCM"
printf 'x /usr/share/alsa/ucm2/Qualcomm/sm8250/HiFi-RP.conf none rw,bind 0 0\n' >> "$TD/rig/bound/proc/mounts"
sed -i "s#/usr/share/alsa#$TD/rig/bound/usr/share/alsa#" "$TD/rig/bound/proc/mounts"; step bound
says bound "Flip 2 internal mic: UCM overlay active" && trio_in bound \
    && ok "20261101 with the overlay bound (path reads the overlay's own Mic): 'overlay active', never native" || fail "bound: $(grep -i mic "$TD/rig/bound/say")"

echo "== native needs BOTH halves"
mkrig dtonly "$TD/ucm.old" mic; step dtonly
trio_in dtonly && ! says dtonly "native" && ok "booted DT routes the mic, stock UCM has no Mic (20261101 + kit DTB): trio" || fail "dtonly: $(cat "$TD/rig/dtonly/say")"
mkrig ucmonly "$TD/ucm.native" stock; step ucmonly
! says ucmonly "native (ROCKNIX)" && trio_in ucmonly && ok "stock UCM has Mic but the booted DT does not route it: not native, trio staged" || fail "ucmonly: $(cat "$TD/rig/ucmonly/say")"

echo "== unchanged paths"
mkrig kill "$TD/ucm.native" mic trio; step kill ETK_INTERNAL_MIC=0
trio_gone kill && says kill "Internal-mic UCM overlay removed (kill-switch" && ok "ETK_INTERNAL_MIC=0: trio removed, kill-switch line" || fail "kill-switch: $(cat "$TD/rig/kill/say")"
mkrig rp5 "$TD/ucm.old" mic; printf 'retroidpocket,rp5\0qcom,sm8250\0' > "$TD/rig/rp5/$DT/compatible"; step rp5
says rp5 "skipped: not a Retroid Pocket Flip 2" && [ ! -e "$TD/rig/rp5/$CFG/etk-ucm" ] && ok "not a Flip 2: skipped, nothing written" || fail "rp5: $(cat "$TD/rig/rp5/say")"

echo "== STEP 6.4 (OpenABL): the kit-DTB line for a stock tree that already carries the mic"
awk '/^            case "\$K_DTBV" in$/ {i=1} i {print} i && /^            esac$/ {exit}' "$S/install.sh" > "$TD/dtbv.sh"
dtbv() { ( G= N= Y= C=; say() { printf '%s\n' "$1"; }; K_DTBV="$1"; . "$TD/dtbv.sh" ); }
if [ -s "$TD/dtbv.sh" ]; then
    for v in "stock(already-patched)" "stock(stock-dt-already-routes-internal-mic)" "stock(stock-dt-already-has-widgets)"; do
        o=$(dtbv "$v"); case "$o" in *WARN*|*"stays off"*) fail "$v -> $o" ;; *"already carries the internal mic"*) ok "$v -> INFO, the OS's tree carries the mic" ;; *) fail "$v -> $o" ;; esac
    done
    o=$(dtbv "stock(no-sound-node)"); case "$o" in *"[WARN]"*"stays off"*) ok "stock(no-sound-node) still WARNs (mic really off)" ;; *) fail "no-sound-node -> $o" ;; esac
    o=$(dtbv mic); case "$o" in *"derived from this OS's own tree"*) ok "mic -> kit DTB line unchanged" ;; *) fail "mic -> $o" ;; esac
else fail "no K_DTBV case block in install.sh"; fi

echo "test_ucm_install: $PASS passed, $FAIL failed${REV:+ (against $REV)}"
[ "$FAIL" = 0 ]
