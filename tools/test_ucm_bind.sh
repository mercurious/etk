#!/bin/sh
# ============================================================
# test_ucm_bind.sh — discrimination suite for config/etk-ucm-bind.sh (STEP 6.76)
# ------------------------------------------------------------
# The Flip 2 internal-mic UCM overlay binds at boot ONLY when every gate holds
# (Flip 2 · OS not mic-native · booted DT carries "Internal Mic" · stock file == the
# overlay's base sha · not already bound); every failed gate must leave stock UCM and say why.
# Mic-native (ROCKNIX 20261202, our #3596): the booted DT routes "Internal Mic" and the stock
# HiFi-RP.conf defines SectionDevice."Mic" inside If.flip2-mic/True -> no bind, no STALE
# log; `--native` answers the same question for install.sh. The synthetic native file is
# the 20261101 stock (reconstructed below) + upstream's block, verbatim in shape.
# Optional real files: REAL_UCM_NATIVE=<20261202 HiFi-RP.conf> REAL_UCM_OLD=<20261101 one>.
# Also an anti-drift check: config/ucm/sm8250-HiFi-RP.flip2.conf minus the ETK
# header and the documented delta must hash to ETK_UCM_BASE_SHA — the overlay is
# provably "stock + our delta", nothing else.
# Runs on the host and the rig's BusyBox sh (mount is a stub; writes only in tmp):
#   host: sh tools/test_ucm_bind.sh
#   rig:  scp config/etk-ucm-bind.sh config/ucm/sm8250-HiFi-RP.flip2.conf
#         tools/test_ucm_bind.sh to /tmp; ssh 'sh /tmp/test_ucm_bind.sh /tmp'
# Exit 0 = all pass; nonzero = failure count.
# ============================================================
set -u
ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
BIND="$ROOT/config/etk-ucm-bind.sh"; [ -f "$BIND" ] || BIND="$ROOT/etk-ucm-bind.sh"
OVL="$ROOT/config/ucm/sm8250-HiFi-RP.flip2.conf"; [ -f "$OVL" ] || OVL="$ROOT/sm8250-HiFi-RP.flip2.conf"
[ -f "$BIND" ] && [ -f "$OVL" ] || { echo "FATAL: bind script / overlay not found under $ROOT"; exit 99; }
T="${TMPDIR:-/tmp}/ucmbind_test.$$"; mkdir -p "$T"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
check() { D="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$D"; else bad "$D"; fi; }
if ! command -v sha256sum >/dev/null 2>&1; then
    mkdir -p "$T/shim"; printf '#!/bin/sh\nshasum -a 256 "$@"\n' > "$T/shim/sha256sum"; chmod +x "$T/shim/sha256sum"; PATH="$T/shim:$PATH"
fi
BASE=$(sed -n 's/^ETK_UCM_BASE_SHA="\(.*\)"/\1/p' "$BIND")

echo "== anti-drift: overlay = stock + documented delta"
# strip: the leading '#' header block + its blank line, the Headset ConflictingDevice
# stanza, and the appended Mic device (a blank line, then to EOF)
awk '
    !body && /^#/ { next }
    !body && /^$/ { body=1; next }
    { body=1 }
    skip==2 { skip=0; if ($0 == "") next }
    /^\tConflictingDevice \[$/ && !seen { skip=1; seen=1 }
    skip==1 { if ($0 ~ /^\t\]$/) skip=2; next }
    { print }
' "$OVL" | awk '/^SectionDevice."Mic" \{$/ { exit } { buf[++n]=$0 } END { while (n > 0 && buf[n] == "") n--; for (i = 1; i <= n; i++) print buf[i] }' > "$T/stock.recon"
check "reconstructed stock hashes to ETK_UCM_BASE_SHA" [ "$(sha256sum "$T/stock.recon" | cut -d' ' -f1)" = "$BASE" ]
check "overlay defines the Mic device on hw:,2" grep -q 'CapturePCM "hw:${CardId},2"' "$OVL"
check "Mic routes SWR_DMIC3 (the validated slot)" grep -q "TX SMIC MUX0' SWR_DMIC3" "$OVL"

# the 20261202 stock file: 20261101 stock + upstream's If.flip2-mic block (alsa-ucm-conf
# patch 0005, Retroid Pocket Flip2 model condition, Mic nested under True, tab-indented)
{ cat "$T/stock.recon"; printf '\n'; cat <<'UPSTREAM'
If.flip2-mic {
	Condition {
		Type String
		Haystack "${sys:firmware/devicetree/base/model}"
		Needle "Retroid Pocket Flip2"
	}
	True {
		SectionDevice."Mic" {
			Comment "Internal Microphone"

			ConflictingDevice [
				"Headset"
			]

			EnableSequence [
				cset "name='DMIC4_MIXER Switch' 1"
				cset "name='DMIC3 Switch' 1"
				cset "name='TX DEC0 MUX' SWR_MIC"
				cset "name='TX SMIC MUX0' SWR_DMIC3"
				cset "name='TX_AIF1_CAP Mixer DEC0' 1"
				cset "name='TX_DEC0 Volume' 96"
			]

			DisableSequence [
				cset "name='TX_AIF1_CAP Mixer DEC0' 0"
				cset "name='TX SMIC MUX0' ZERO"
				cset "name='DMIC3 Switch' 0"
				cset "name='DMIC4_MIXER Switch' 0"
			]

			Value {
				CapturePriority 50
				CapturePCM "hw:${CardId},2"
			}
		}
	}
}
UPSTREAM
} > "$T/stock.native"

# fixture <name>: every gate passing (20261101 + the kit's mic DTB booted); scenarios then break one gate each
fixture() {
    F="$T/$1"; rm -rf "$F"; mkdir -p "$F"
    cp "$T/stock.recon" "$F/target.conf"
    cp "$OVL" "$F/overlay.conf"
    printf 'retroidpocket,rpflip2\0qcom,sm8250\0' > "$F/compat"
    printf 'Microphone\0Internal Mic\0' > "$F/widgets"
    printf 'AMIC2\0MIC BIAS2\0DMIC4\0Internal Mic\0DMIC4\0MIC BIAS3\0' > "$F/routing"
    printf '/dev/root / squashfs ro 0 0\n' > "$F/mounts"
    printf '#!/bin/sh\necho "$@" >> "%s/mount.calls"\nexit ${MOUNT_RC:-0}\n' "$F" > "$F/mount"; chmod +x "$F/mount"
}
run() {
    F="$T/$1"; shift
    UCMB_TARGET="$F/target.conf" UCMB_OVERLAY="$F/overlay.conf" UCMB_COMPAT="$F/compat" \
    UCMB_WIDGETS="$F/widgets" UCMB_ROUTING="$F/routing" UCMB_MOUNTS="$F/mounts" UCMB_MOUNT="$F/mount" TRIPWIRE_LOG="$F/trip.log" \
    sh "$BIND" "$@" > "$F/out" 2>&1; echo $? > "$F/rc"
}
bound()   { grep -q -- "--bind $T/$1/overlay.conf $T/$1/target.conf" "$T/$1/mount.calls" 2>/dev/null; }
unbound() { [ ! -s "$T/$1/mount.calls" ]; }

echo "== all gates hold -> bind"
fixture good; run good
check "exit 0" [ "$(cat "$T/good/rc")" = 0 ]
check "bind-mounts overlay over target" bound good
check "tripwire logs the bind" grep -q "overlay bound" "$T/good/trip.log"

echo "== each broken gate -> stock UCM, reason logged, exit 0"
fixture rp5; printf 'retroidpocket,rp5\0qcom,sm8250\0' > "$T/rp5/compat"; run rp5
check "not a Flip 2: no bind" unbound rp5
check "not a Flip 2: logged" grep -q "not a Flip 2" "$T/rp5/trip.log"
fixture nodt; printf 'Microphone\0Headset Mic\0' > "$T/nodt/widgets"; run nodt
check "booted DT lacks Internal Mic: no bind" unbound nodt
check "booted DT lacks Internal Mic: logged" grep -q "no 'Internal Mic' widget" "$T/nodt/trip.log"
fixture nowidgets; rm -f "$T/nowidgets/widgets"; run nowidgets
check "stock DTB (no widgets prop at all): no bind" unbound nowidgets
fixture stale; echo "# ROCKNIX changed this" >> "$T/stale/target.conf"; run stale
check "stock file changed: no bind" unbound stale
check "stock file changed: logged stale" grep -q "overlay stale" "$T/stale/trip.log"
fixture noovl; rm -f "$T/noovl/overlay.conf"; run noovl
check "overlay missing: no bind" unbound noovl
fixture again; printf 'x %s none rw,bind 0 0\n' "$T/again/target.conf" >> "$T/again/mounts"; run again
check "already bound: no second bind" unbound again
fixture mfail; MOUNT_RC=1 run mfail
check "mount failure: exit 0 (fail-soft)" [ "$(cat "$T/mfail/rc")" = 0 ]
check "mount failure: logged" grep -q "bind-mount FAILED" "$T/mfail/trip.log"

echo "== mic-native OS (ROCKNIX 20261202): stock DT + stock UCM carry the mic -> no bind, no STALE"
fixture native; cp "$T/stock.native" "$T/native/target.conf"; run native
check "native: exit 0" [ "$(cat "$T/native/rc")" = 0 ]
check "native: no bind" unbound native
check "native: logged as native (ROCKNIX)" grep -q "internal mic native (ROCKNIX)" "$T/native/trip.log"
check "native: no STALE log" sh -c "! grep -q 'stale' '$T/native/trip.log'"
fixture nativestock; cp "$T/stock.native" "$T/nativestock/target.conf"; rm -f "$T/nativestock/overlay.conf"; run nativestock
check "native, overlay retired from the rig: logged native, not 'overlay missing'" \
    sh -c "grep -q 'native (ROCKNIX)' '$T/nativestock/trip.log' && ! grep -q 'overlay missing' '$T/nativestock/trip.log'"
fixture nativenodt; cp "$T/stock.native" "$T/nativenodt/target.conf"; printf 'AMIC2\0MIC BIAS2\0' > "$T/nativenodt/routing"
printf 'Microphone\0' > "$T/nativenodt/widgets"; run nativenodt
check "native UCM but the booted DT does not route Internal Mic: not native, no bind" \
    sh -c "[ ! -s '$T/nativenodt/mount.calls' ] && ! grep -q 'native (ROCKNIX)' '$T/nativenodt/trip.log'"
fixture boundold; cp "$OVL" "$T/boundold/target.conf"; printf 'x %s none rw,bind 0 0\n' "$T/boundold/target.conf" >> "$T/boundold/mounts"; run boundold
check "20261101 with the overlay bound (the path reads the overlay's Mic): never read as native, no second bind" \
    sh -c "[ ! -s '$T/boundold/mount.calls' ] && grep -q 'etk-ucm' '$T/boundold/trip.log' && ! grep -q 'native' '$T/boundold/trip.log'"

echo "== --native (install.sh STEP 6.76 asks the same question): verdict only, never binds or logs"
fixture qnat; cp "$T/stock.native" "$T/qnat/target.conf"; run qnat --native
check "--native on the native OS -> UCM_NATIVE, exit 0" sh -c "[ \"\$(cat '$T/qnat/out')\" = UCM_NATIVE ] && [ \"\$(cat '$T/qnat/rc')\" = 0 ]"
check "--native binds nothing and writes no tripwire" sh -c "[ ! -s '$T/qnat/mount.calls' ] && [ ! -e '$T/qnat/trip.log' ]"
fixture qold; run qold --native
check "--native on 20261101 (kit mic DTB booted) -> UCM_NOT_NATIVE, exit 3" sh -c "[ \"\$(cat '$T/qold/out')\" = UCM_NOT_NATIVE ] && [ \"\$(cat '$T/qold/rc')\" = 3 ]"
check "--native on 20261101 binds nothing" unbound qold
if [ -n "${REAL_UCM_NATIVE:-}" ] && [ -f "$REAL_UCM_NATIVE" ]; then
    fixture realnat; cp "$REAL_UCM_NATIVE" "$T/realnat/target.conf"; run realnat
    check "REAL 20261202 HiFi-RP.conf: native, no bind, no STALE" \
        sh -c "[ ! -s '$T/realnat/mount.calls' ] && grep -q 'native (ROCKNIX)' '$T/realnat/trip.log' && ! grep -q stale '$T/realnat/trip.log'"
    fixture realq; cp "$REAL_UCM_NATIVE" "$T/realq/target.conf"; run realq --native
    check "REAL 20261202 HiFi-RP.conf: --native -> UCM_NATIVE" [ "$(cat "$T/realq/out")" = UCM_NATIVE ]
fi
if [ -n "${REAL_UCM_OLD:-}" ] && [ -f "$REAL_UCM_OLD" ]; then
    fixture realold; cp "$REAL_UCM_OLD" "$T/realold/target.conf"; run realold
    check "REAL 20261101 HiFi-RP.conf: the overlay binds as before" bound realold
    fixture realoq; cp "$REAL_UCM_OLD" "$T/realoq/target.conf"; run realoq --native
    check "REAL 20261101 HiFi-RP.conf: --native -> UCM_NOT_NATIVE" [ "$(cat "$T/realoq/out")" = UCM_NOT_NATIVE ]
fi
for s in good rp5 nodt nowidgets stale noovl again mfail native nativenodt qnat qold; do
    case "$s" in native|nativenodt|qnat) want="$T/stock.native" ;; *) want="$T/stock.recon" ;; esac
    cmp -s "$T/$s/target.conf" "$want" 2>/dev/null || [ "$s" = stale ] || bad "$s: target file modified"
done
ok "target file never written in any scenario"

rm -rf "$T"
echo; echo "$PASS passed, $FAIL failed"
exit $FAIL
