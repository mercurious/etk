#!/bin/bash
# replay_loop.sh — play GT5P saved replays back to back, unattended, as repeatable race content.
#
#   replay_loop.sh OUT_DIR "0 1" [MAX_LOOPS]     slots = positions in the Replay list, cycled
#   . replay_loop.sh; PRESS=mcp replay_loop OUT_DIR "0 1"     from a shell whose MCP client holds
#                                                             the wheel (the CLI is an observer then)
#
# Start state: GT5P at My Page, cursor anywhere (it finds Replay itself; the game returns there
# when a replay ends). BOOT=1 also taps START through the boot screens and intro movie first.
# Per replay: cross opens the save list (a first press only wakes an idled-away menu), up/down
# picks the slot, cross, cross on "Load this data?". Every step is checked on the panel (grim over
# ssh: the overlay is invisible to the Pitlink tap) and retried, because single taps can drop.
# A replay's end = the top-left menu logo back on two polls in a row. Stops when the rig probe
# writes DONE, MAX_LOOPS is reached, or a step cannot be confirmed (it never presses blind).
# Writes OUT_DIR/replays.jsonl: {"slot","t_start","t_end"} on the host clock (NTP-synced to the rig).
# RL_HOOK=fn: called as `fn N SLOT` just before replay N's load is confirmed (an A/B arm switch).
RL_HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"

rl_press() {  # PRESS=mcp: this shell's MCP tool (it holds the wheel); else the Pitlink CLI
    if [ "${PRESS:-cli}" = mcp ]; then mcp__pitlink_press --buttons "$1" --ms 150 >/dev/null 2>&1
    else python3 "$RL_HERE/../pitlink/pitlink.py" press "$1" --ms 150 >/dev/null 2>&1; fi
}
rl_panel() {
    ssh -o ConnectTimeout=5 "${RIG:-car12}" 'export XDG_RUNTIME_DIR=/var/run/0-runtime-dir WAYLAND_DISPLAY=wayland-1; grim -o DSI-1 -t jpeg -q 60 -s 0.5 -' > "$RL_T/p.jpg" 2>/dev/null \
        && python3 "$RL_HERE/screen.py" panel "$RL_T/p.jpg" 2>/dev/null || echo error
}
rl_in_menu() {  # 0 = the menu logo is up, 1 = not, 2 = no frame
    python3 "$RL_HERE/../pitlink/pitlink.py" frame "$RL_T/f.png" --max-w 320 >/dev/null 2>&1 || return 2
    rl_s=$(python3 "$RL_HERE/screen.py" logo "$RL_T/f.png" "${TMPL:-$RL_HERE/mypage_logo.png}" 2>/dev/null) || return 2
    awk -v s="$rl_s" 'BEGIN{exit !(s > 0.55)}'
}
rl_over() { ssh -o ConnectTimeout=5 "${RIG:-car12}" "test -f ${DONE_FILE:-/tmp/elast/out/DONE}" 2>/dev/null; }
rl_sel() {  # which My Page item is lit: replay | other X0 X1 | none
    python3 "$RL_HERE/../pitlink/pitlink.py" frame "$RL_T/s.png" >/dev/null 2>&1 || { echo none; return; }
    python3 "$RL_HERE/screen.py" sel "$RL_T/s.png" "$RL_HERE/replay_label.png" 2>/dev/null || echo none
}
rl_find_replay() {  # walk the menu until Replay is lit: right until the cursor stops moving, then left
    rl_dir=right; rl_prev=; rl_stuck=0
    for rl_step in $(seq 1 24); do
        rl_s=$(rl_sel)
        [ "$rl_s" = replay ] && return 0
        if [ "$rl_s" != none ] && [ "$rl_s" = "$rl_prev" ]; then rl_stuck=$((rl_stuck + 1)); else rl_stuck=0; fi
        if [ "$rl_stuck" -ge 2 ]; then [ "$rl_dir" = left ] && return 1; rl_dir=left; rl_stuck=0; fi   # end of the row
        rl_prev=$rl_s; rl_press $rl_dir; sleep 0.9
    done
    return 1
}

replay_loop() {
    rl_out="$1"; rl_slots="$2"; rl_max="${3:-99}"
    rl_k=$(echo $rl_slots | wc -w); RL_T=/tmp/replay_loop.$$; mkdir -p "$rl_out" "$RL_T"
    rl_n=0
    while [ "$rl_n" -lt "$rl_max" ]; do
        rl_slot=$(echo $rl_slots | cut -d' ' -f$((rl_n % rl_k + 1)))
        if [ "${BOOT:-0}" = 1 ] && [ "$rl_n" = 0 ]; then                # boot screens and intro movie
            for rl_try in $(seq 1 30); do rl_in_menu && break; rl_press start; sleep 4; done
        fi
        rl_hits=0; rl_t0=$(date +%s)                             # wait for My Page
        until [ "$rl_hits" -ge 2 ]; do
            if rl_over; then echo "$(date +%T) STOP: probe finished"; return 0; fi
            if [ $(( $(date +%s) - rl_t0 )) -gt 700 ]; then echo "$(date +%T) STOP: no menu after 700 s"; return 1; fi
            if rl_in_menu; then rl_hits=$((rl_hits + 1)); else rl_hits=0; fi
            sleep 3
        done
        rl_st=$(rl_panel)                                        # look first: a dialog may already be up
        if [ "$rl_st" = none ] && ! rl_find_replay; then echo "$(date +%T) STOP: Replay not found on My Page"; return 1; fi
        for rl_try in 1 2 3 4; do                                # open the list
            case "$rl_st" in list*|confirm) break;; esac
            rl_press cross; sleep 2.5; rl_st=$(rl_panel)
        done
        if [ "$rl_st" = confirm ]; then rl_press circle; sleep 1.5; rl_st=$(rl_panel); fi   # a retry overshot into the dialog
        case "$rl_st" in list*) ;; *) echo "$(date +%T) STOP: list did not open (panel: $rl_st)"; return 1;; esac
        for rl_try in 1 2 3 4; do                                # pick the slot
            rl_sel=${rl_st#list }; [ "$rl_sel" = "$rl_slot" ] && break
            if [ "$rl_sel" -lt "$rl_slot" ]; then rl_press down; else rl_press up; fi
            sleep 1.2; rl_st=$(rl_panel)
            case "$rl_st" in list*) ;; *) echo "$(date +%T) STOP: lost the list (panel: $rl_st)"; return 1;; esac
        done
        if [ "${rl_st#list }" != "$rl_slot" ]; then echo "$(date +%T) STOP: could not select slot $rl_slot"; return 1; fi
        for rl_try in 1 2 3; do rl_press cross; sleep 2.5; rl_st=$(rl_panel); [ "$rl_st" = confirm ] && break; done
        if [ "$rl_st" != confirm ]; then echo "$(date +%T) STOP: no load dialog (panel: $rl_st)"; return 1; fi
        if [ -n "${RL_HOOK:-}" ] && ! "$RL_HOOK" "$rl_n" "$rl_slot"; then echo "$(date +%T) STOP: hook failed"; return 1; fi
        for rl_try in 1 2 3; do rl_press cross; sleep 3; rl_st=$(rl_panel); [ "$rl_st" = none ] && break; done
        if [ "$rl_st" != none ]; then echo "$(date +%T) STOP: load dialog stuck (panel: $rl_st)"; return 1; fi
        rl_ts=$(date +%s); echo "$(date +%T) replay $rl_n slot $rl_slot loading"
        sleep 25
        rl_seen=0; rl_hits=0                                     # play it out
        until [ "$rl_hits" -ge 2 ]; do
            if [ $(( $(date +%s) - rl_ts )) -gt 700 ]; then echo "$(date +%T) STOP: replay did not end in 700 s"; return 1; fi
            rl_in_menu; rl_r=$?
            if [ "$rl_r" = 0 ]; then [ "$rl_seen" = 1 ] && rl_hits=$((rl_hits + 1)); elif [ "$rl_r" = 1 ]; then rl_seen=1; rl_hits=0; fi
            sleep 4
        done
        rl_te=$(date +%s); echo "{\"slot\": $rl_slot, \"t_start\": $rl_ts, \"t_end\": $rl_te}" >> "$rl_out/replays.jsonl"
        echo "$(date +%T) replay $rl_n slot $rl_slot done in $((rl_te - rl_ts)) s"
        rl_n=$((rl_n + 1))
    done
    echo "$(date +%T) STOP: max loops"
}

if [ "${BASH_SOURCE[0]:-$0}" = "$0" ] && [ $# -ge 2 ]; then replay_loop "$@"; fi
