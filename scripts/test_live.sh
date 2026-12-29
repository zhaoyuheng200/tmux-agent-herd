#!/usr/bin/env bash
# test_live.sh -- end-to-end test on throwaway tmux servers: one runs the plugin with stand-in
# agents (demo.sh), the other is its "terminal", so real keys and clicks go in and the drawn
# screen can be read back. Set KEEP=1 to leave both running afterwards.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOCK="${HERD_TEST_SOCKET:-herd-test}"   # another name lets two runs go side by side
export HERD_DEMO_SOCKET="$SOCK" HERD_DEMO_STATIC=1
unset TMUX TMUX_PANE
DIR="/tmp/$SOCK-$(id -u)"
t() { tmux -L "$SOCK" "$@"; }
term() { tmux -L "$SOCK-term" "$@"; }
stop() { term kill-server 2>/dev/null; "$ROOT/scripts/demo.sh" stop; }
stop; [ -n "${KEEP:-}" ] || trap stop EXIT
fails=0
# check <what> <command...>: passes when the command succeeds within 5 seconds.
check() {
  local what="$1" i; shift
  for i in $(seq 50); do "$@" >/dev/null 2>&1 && { echo "ok    $what"; return; }; sleep 0.1; done
  echo "FAIL  $what"; fails=$((fails + 1))
}
id_of() { t list-panes -a -F '#{pane_id} #{pane_title}' | grep -F "$1" | cut -d' ' -f1; }
state_is() { [ "$(t show -pqv -t "$1" @agent_state)" = "$2" ]; }
tab_has() { t show -wqv -t "$1" @agent_tab | grep -qF "$2"; }
at() { [ "$(t list-clients -F '#{pane_id}')" = "$1" ]; }
screen_has() { term capture-pane -p | grep -qF "$1"; }
bars() { [ "$(t list-panes -a -f '#{@agent_sidebar}' -F x | wc -l)" = "$1" ]; }
bar_here() { t list-panes -t "$1" -F '#{pane_title}' | grep -q herd-sidebar; }
# set_status <pane> <status> [why]: what Claude itself would write.
set_status() {
  local pid; pid="$(t display -p -t "$1" '#{pane_pid}')"
  printf '{"pid":%s,"kind":"interactive","status":"%s","statusUpdatedAt":%s000,"waitingFor":"%s"}\n' \
    "$pid" "$2" "$(date +%s)" "${3:-}" > "$DIR/claude/sessions/$pid.json"
}

"$ROOT/scripts/demo.sh" start >/dev/null
term -f /dev/null new-session -d -x 200 -y 50 "tmux -L $SOCK attach -t homelab"
sleep 1
A="$(id_of 'Rotate the')" B="$(id_of 'Grafana')" C="$(id_of 'Fold case')" D="$(id_of 'Weekly')"

check "agents start idle"                          state_is "$C" idle
set_status "$C" busy;  check "busy -> working"     state_is "$C" working
check "working marks its tab"                      tab_has "$C" "◐"
set_status "$C" idle;  check "finished unseen -> done" state_is "$C" done
check "done marks its tab"                         tab_has "$C" "✓"
set_status "$A" busy;  check "agent on screen works" state_is "$A" working
set_status "$A" idle;  check "finished on screen -> idle, not done" state_is "$A" idle
set_status "$D" waiting "permission prompt"; check "waiting -> blocked" state_is "$D" blocked

term send-keys C-b b;  check "prefix b shows the sidebar" screen_has "NEEDS YOU 2"
check "it says what the agent waits for"           screen_has "permission prompt"
check "one sidebar so far"                         bars 1
check "agent keeps pane index 1"                   [ "$(t display -p -t "$A" '#{pane_index}')" = 1 ]
[ -n "${SHOT:-}" ] && term capture-pane -ep > "$SHOT"

term send-keys C-b G;  check "prefix G goes to the blocked agent, across sessions" at "$D"
check "the sidebar is there too"                   bar_here "$D"
set_status "$D" busy; check "answered -> working"  state_is "$D" working
term send-keys C-b G;  check "then to the finished one" at "$C"
check "looking at it clears done"                  state_is "$C" idle

settled() { screen_has 'Grafana disk' && ! screen_has 'NEEDS YOU'; }
check "the sidebar follows"                        settled
row="$(term capture-pane -p | grep -nF 'Grafana disk' | tail -1 | cut -d: -f1)"
term send-keys -l "$(printf '\033[<0;170;%sM\033[<0;170;%sm' "$row" "$row")"
check "a click on a row jumps there"               at "$B"
check "the window left behind has its agent active" [ "$(t display -p -t "$C" '#{pane_active}')" = 1 ]

# A phone that lost its connection: still attached and "focused", showing homelab, never used again.
term new-session -d -x 200 -y 50 -s stale "tmux -L $SOCK attach -t homelab"; sleep 2.1
t switch-client -c "$(t list-clients -F '#{client_activity} #{client_name}' | sort -n | head -1 | cut -d' ' -f2)" -t "$D"
term send-keys -t =0: Left; sleep 1.2
S="$(t list-panes -s -t homelab -f '#{&&:#{window_active},#{?@agent_sidebar,0,1}}' -F '#{pane_id}')"
set_status "$S" busy; check "an agent only a stale client shows works" state_is "$S" working
set_status "$S" idle; check "and is done when it finishes" state_is "$S" done
term kill-session -t stale; t switch-client -t "$B"; term send-keys -t =0: Left
check "looking at it clears it"                    state_is "$S" idle

n="$(t list-panes -a -f '#{@agent_sidebar}' -F x | wc -l)"
term resize-window -x 80 -y 50; check "a narrow terminal loses its sidebar" bars $((n - 1))
term resize-window -x 200 -y 50; check "a wide one gets it back" bars "$n"

W="$(t display -p -t "$B" '#{window_id}')"
bar_ok() { [ "$(t list-panes -t "$W" -F '#{@agent_sidebar} #{pane_width} #{pane_at_right}#{pane_at_top}#{pane_at_bottom}' | tail -1)" = "1 38 111" ]; }
t split-window -t "$B" 'cat'; sleep 0.3
t select-layout -t "$W" even-horizontal; sleep 0.3; check "a layout key does not stretch it" bar_ok
t rotate-window -t "$W"; sleep 0.3;  check "nor does rotating move it"      bar_ok
bar="$(t list-panes -t "$W" -f '#{@agent_sidebar}' -F '#{pane_id}')"; typed="$(t list-panes -t "$W" -f '#{==:#{pane_current_command},cat}' -F '#{pane_id}')"
t select-pane -t "$typed"; t select-pane -t "$bar"; sleep 0.4
term send-keys -l "bring back; no"
has_typed() { t capture-pane -p -t "$typed" | grep -qF "bring back; no"; }
check "typing in the sidebar goes to the pane beside it" has_typed
check "and leaves the sidebar alone"               bars "$n"
t kill-pane -t "$typed"; t select-pane -t "$B"

tmux -L "$SOCK-term" new-session -d -x 80 -y 44 -s phone "tmux -L $SOCK attach -t homelab:2"
no_bar() { ! bar_here "$B"; }
check "a phone joining the window gets no sidebar" no_bar
tmux -L "$SOCK-term" kill-session -t phone;  check "it is back when the phone leaves" bar_here "$B"

rm -rf "$(t show -gv @agent_herd_run_dir)"; sleep 2.5
set_status "$C" busy; check "it recovers when /tmp is cleaned" state_is "$C" working
set_status "$C" idle; check "sidebar too"                    screen_has "NEEDS YOU 1"
daemons() { [ "$(pgrep -f "$ROOT/scripts/daemon.sh" | while read -r p; do tr '\0' '\n' < "/proc/$p/environ" | grep -q "^TMUX=[^,]*/$SOCK," && ps -o ppid=,args= -p "$p"; done | grep -c 'bash.*daemon')" = 1 ]; }
check "still one daemon"                           daemons

printf 'pane\ts\t1\t1\t:*\t1\tagent\t:/\t1\tclaude\t:\npane\ts\t1\t1\t:*\t2\therd-sidebar\t:/\t0\tpython3\t:\n' > "$DIR/save"
"$ROOT/scripts/sidebar.sh" strip-save "$DIR/save"
check "resurrect saves leave the sidebar out"      [ "$(wc -l < "$DIR/save")" = 1 ]

evil="$DIR/pwned"
t select-pane -t "$C" -T "x ##(touch $evil) 100%"; set_status "$C" busy; sleep 1.5
set_status "$C" idle; check "finished again"       state_is "$C" done
sleep 1; check "a title cannot run a command"      [ ! -e "$evil" ]

t kill-pane -t "$C"; check "closing the agent closes its window" bash -c "! tmux -L $SOCK list-panes -a -F '#{window_name} #{session_name}:#{window_index}' | grep -q '3d:1$'"
term send-keys C-b b;  check "prefix b hides every sidebar" bars 0

pid="$(fuser "$(t show -gv @agent_herd_run_dir)/daemon.lock" 2>/dev/null | awk '{print $1}')"
set_status "$D" idle; check "done before a daemon restart" state_is "$D" done
[ -n "$pid" ] && kill "$pid"; sleep 0.3; t run-shell -b "$ROOT/scripts/daemon.sh"; sleep 2
check "still done after it"                        state_is "$D" done
echo; [ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
