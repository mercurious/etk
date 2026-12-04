#!/bin/bash
# live_ab.sh — A/B the periodic-submit switch (`/tmp/gtk-submit-every`) over races the operator drives, measured
# the same way as submit_ab.sh, so freeze_gate.py scores both. The Engineer marks each race from the operator's
# calls ("go" / "done"); nothing here presses a button.
#
#   live_ab.sh start OUT                 frame sampler on (every 2 s), switch off
#   live_ab.sh sampler OUT               (re)start only the frame sampler, keeping the state
#   live_ab.sh arm   OUT EVERY           set the switch for the next race (0 = off)
#   live_ab.sh go    OUT LABEL           the race starts: open a segment under the current arm (LABEL = track/title)
#   live_ab.sh done  OUT                 the race ended: close the segment
#   live_ab.sh stop  OUT                 sampler off, switch removed, dmesg + RPCS3.log banked, freeze_gate.py report
#
# OUT/{arms.jsonl,replays.jsonl} hold one line per segment (freeze_gate's names: a "replay" is a segment, "slot" its
# label); OUT/state.json carries the current arm and the open segment between calls.
# Frames come from the MangoHud per-frame CSV over ssh (OUT/flips.txt: host epoch, frame count), not from Pitlink:
# a link that drops mid-session (2026-12-04, HELLO: no reply) must not take the measurement with it. MangoHud counts
# ~2-3% more frames than Pitlink flips; the bias is the same in both arms. A relaunch restarts the count.
LA_HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
RIG="${RIG:-car12}"
cmd="$1"; out="$2"
[ -n "$cmd" ] && [ -n "$out" ] || { sed -n 2,14p "$0"; exit 2; }
st="$out/state.json"
jset() { jq "$@" "$st" > "$st.tmp" && mv "$st.tmp" "$st"; }   # update state.json in place, never truncating it

case "$cmd" in
start|sampler)
    mkdir -p "$out"
    if [ "$cmd" = start ]; then
        ssh -o ConnectTimeout=5 "$RIG" 'rm -f /tmp/gtk-submit-every' || exit 1
        echo '{"every": 0, "t_go": null, "label": null}' > "$st"
    fi
    [ -f "$out/sampler.pid" ] && kill "$(cat "$out/sampler.pid")" 2>/dev/null
    nohup bash -c '
        while :; do
            n=$(timeout 5 ssh -o ConnectTimeout=3 "$0" '"'"'f=$(ls -t /dev/shm/etk_shm/mangolog/*.csv 2>/dev/null | grep -v _summary | head -1); [ -n "$f" ] && wc -l < "$f"'"'"' 2>/dev/null)
            [ -n "$n" ] && echo "$(date +%s.%N) $n" >> "$1/flips.txt"
            sleep 2
        done' "$RIG" "$out" >/dev/null 2>&1 &
    echo $! > "$out/sampler.pid"
    echo "sampler pid $(cat "$out/sampler.pid"), switch every $(jq .every "$st")"
    ;;
arm)
    every="${3:?EVERY}"
    ssh -o ConnectTimeout=5 "$RIG" "echo $every > /tmp/gtk-submit-every" || exit 1
    jset --argjson e "$every" '.every = $e' || exit 1
    echo "$(date +%T) arm: every $every"
    ;;
go)
    [ "$(jq .t_go "$st")" = null ] || { echo "a segment is already open: done first"; exit 1; }
    jset --arg l "${3:?LABEL}" --argjson t "$(date +%s)" '.t_go = $t | .label = $l' || exit 1
    echo "$(date +%T) go: $3 under every $(jq .every "$st")"
    ;;
done)
    [ "$(jq .t_go "$st")" != null ] || { echo "no open segment: go first"; exit 1; }
    k=$(cat "$out/replays.jsonl" 2>/dev/null | wc -l)
    jq -c --argjson k "$k" '{k: $k, slot: .label, every: .every, t_set: .t_go}' "$st" >> "$out/arms.jsonl"
    jq -c --argjson t "$(date +%s)" '{slot: .label, t_start: .t_go, t_end: $t}' "$st" >> "$out/replays.jsonl"
    jset '.t_go = null'
    echo "$(date +%T) done: segment $k ($(tail -1 "$out/replays.jsonl"))"
    ;;
stop)
    [ -f "$out/sampler.pid" ] && kill "$(cat "$out/sampler.pid")" 2>/dev/null
    ssh -o ConnectTimeout=5 "$RIG" 'rm -f /tmp/gtk-submit-every'
    # dmesg stamps run on CLOCK_MONOTONIC, which stops in suspend; /proc/uptime does not, so anchor on monotonic
    ssh -o ConnectTimeout=5 "$RIG" \
        'python3 -c "import time; print(\"# mono=%.6f epoch=%.6f\" % (time.monotonic(), time.time()))"; dmesg | grep -E "a6xx|keepalive|hangcheck"' \
        > "$out/dmesg.txt"
    python3 "$LA_HERE/../pitlink/pitlink.py" garage log from=0 \
        grep='GTK_PERIODIC_SUBMIT|anti-lock|force-signal|Stopping emulator' --out "$out/rsx_log.txt" >/dev/null
    python3 "$LA_HERE/freeze_gate.py" "$out"
    ;;
*) sed -n 2,14p "$0"; exit 2 ;;
esac
