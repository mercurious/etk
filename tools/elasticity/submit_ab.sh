#!/bin/bash
# submit_ab.sh — A/B the periodic-submit switch (`/tmp/gtk-submit-every`, read about once a second by a core
# carrying GTK_PERIODIC_SUBMIT) over GT5P saved replays, then judge it with freeze_gate.py.
#
#   . tools/elasticity/submit_ab.sh; PRESS=mcp submit_ab OUT_DIR [REPLAYS=16] [EVERY=100]
#
# Start state: the core pinned and GT5P at My Page (see replay_loop.sh). Replays alternate slot 0 (Daytona) and
# slot 1 (High Speed Ring); per track the arms run off,on,on,off and repeat, so replay N is on when
# (N/2) % 4 is 1 or 2. Run it in the foreground of the shell whose MCP client holds the wheel.
# Writes OUT_DIR/{arms.jsonl,replays.jsonl,flips.txt,loop.txt,dmesg.txt,rsx_log.txt}; the switch file is
# removed on the car at the start and at the end.
SAB_HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
. "$SAB_HERE/replay_loop.sh"

sab_arm() {  # N SLOT: set replay N's arm on the car and log it
    local q=$(( ($1 / 2) % 4 )) every=0
    if [ "$q" = 1 ] || [ "$q" = 2 ]; then every=$SAB_EVERY; fi
    ssh -o ConnectTimeout=5 "${RIG:-car12}" "echo $every > /tmp/gtk-submit-every" || return 1
    echo "{\"k\":$1,\"slot\":$2,\"every\":$every,\"t_set\":$(date +%s.%N)}" >> "$SAB_OUT/arms.jsonl"
}

submit_ab() {
    SAB_OUT="$1"; SAB_EVERY="${3:-100}"; local n="${2:-16}" rc sampler
    mkdir -p "$SAB_OUT"
    ssh -o ConnectTimeout=5 "${RIG:-car12}" 'rm -f /tmp/gtk-submit-every' || return 1
    (   # flips every 2 s on the host clock; a stall shows as a flat count
        while :; do
            f=$(timeout 5 python3 "$SAB_HERE/../pitlink/pitlink.py" status 2>/dev/null | jq -r .ping_flip 2>/dev/null)
            [ -n "$f" ] && [ "$f" != null ] && echo "$(date +%s.%N) $f" >> "$SAB_OUT/flips.txt"
            sleep 2
        done
    ) & sampler=$!
    RL_HOOK=sab_arm replay_loop "$SAB_OUT" "0 1" "$n" 2>&1 | tee "$SAB_OUT/loop.txt"
    rc=${PIPESTATUS[0]}
    kill "$sampler" 2>/dev/null
    ssh -o ConnectTimeout=5 "${RIG:-car12}" 'rm -f /tmp/gtk-submit-every'
    # dmesg stamps run on CLOCK_MONOTONIC, which stops in suspend; /proc/uptime does not, so anchor on monotonic
    ssh -o ConnectTimeout=5 "${RIG:-car12}" \
        'python3 -c "import time; print(\"# mono=%.6f epoch=%.6f\" % (time.monotonic(), time.time()))"; dmesg | grep -E "a6xx|keepalive|hangcheck"' \
        > "$SAB_OUT/dmesg.txt"
    python3 "$SAB_HERE/../pitlink/pitlink.py" garage log from=0 \
        grep='GTK_PERIODIC_SUBMIT|anti-lock|force-signal|Stopping emulator' --out "$SAB_OUT/rsx_log.txt" >/dev/null
    echo "loop exit $rc"
    python3 "$SAB_HERE/freeze_gate.py" "$SAB_OUT"
}

if [ "${BASH_SOURCE[0]:-$0}" = "$0" ] && [ $# -ge 1 ]; then submit_ab "$@"; fi
