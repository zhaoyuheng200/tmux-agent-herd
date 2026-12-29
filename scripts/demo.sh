#!/usr/bin/env bash
# demo.sh [start|stop] -- try the plugin on a separate tmux server with stand-in agents.
# With no argument it starts the server if needed and attaches, also from inside tmux: the
# demo's prefix is C-b, so a C-a tmux around it does not take the keys.
#
# Nothing here touches your real sessions: own socket, own Claude status folder. The stand-ins
# are a renamed bash, so tmux sees a process called "claude". They work, ask, finish and rest
# on a loop; press Enter in one to answer it or give it more work.
# HERD_DEMO_STATIC=1 starts them all idle and leaves them so (for scripts/test_live.sh).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOCK="${HERD_DEMO_SOCKET:-herd-demo}"
DIR="/tmp/$SOCK-$(id -u)"
unset TMUX TMUX_PANE
t() { tmux -L "$SOCK" "$@"; }

if [ "${1:-}" = stop ]; then t kill-server 2>/dev/null || true; rm -rf "$DIR"; exit 0; fi
attach() { [ "${1:-}" = start ] || exec tmux -L "$SOCK" attach -t =homelab; exit 0; }
if t has-session 2>/dev/null; then attach "$@"; fi

mkdir -p "$DIR/claude/sessions" "$DIR/bin"
cp "$(command -v bash)" "$DIR/bin/claude"
cat > "$DIR/agent" <<'AGENT'
title="$1" state="$2" static="${HERD_DEMO_STATIC:-}"
say() {
  state="$1"
  printf '{"pid":%s,"kind":"interactive","status":"%s","statusUpdatedAt":%s000,"waitingFor":"%s"}\n' \
    $$ "$1" "$(date +%s)" "${2:-}" > "$CLAUDE_CONFIG_DIR/sessions/$$.json"
  printf '\033]2;✳ %s\a' "$title"
  printf '\n  [%s] %s\n' "$(date +%T)" "$3"
}
trap '' INT   # Ctrl-C must not end the demo
trap 'rm -f "$CLAUDE_CONFIG_DIR/sessions/$$.json"' EXIT
clear; printf '\n  Stand-in for Claude: "%s"\n  Enter       answer it, or give it more work\n  click a row on the right to go to that agent\n  Ctrl-b G    go to the next agent that needs you\n  Ctrl-b b    hide or show the list\n  Ctrl-b d    leave the demo\n' "$title"
while :; do
  case "$state" in
    busy) say busy "" "working..."
          read -r -t $((8 + RANDOM % 25)) _ || true
          if [ $((RANDOM % 3)) = 0 ]; then state=waiting; else state=idle; fi ;;
    waiting) say waiting "permission prompt" "Do you want to proceed?  1. Yes   2. No"; if [ -n "$static" ]; then read -r _; else read -r -t $((40 + RANDOM % 60)) _ || true; fi; state=busy ;;
    *) say idle "" "done."
       if [ -n "$static" ]; then read -r _; else read -r -t $((30 + RANDOM % 90)) _ || true; fi
       state=busy ;;
  esac
done
AGENT

export CLAUDE_CONFIG_DIR="$DIR/claude" HERD_DEMO_STATIC="${HERD_DEMO_STATIC:-}"
cat > "$DIR/tmux.conf" <<CONF
set -g prefix C-b
set -g @agent_herd_sidebar_min 90
set -g mouse on
set -g focus-events on
set -g base-index 1
set -g pane-base-index 1
set -g status-position top
set -g status-left-length 100
set -g default-terminal tmux-256color
set -ga terminal-overrides ",*:Tc"
set -g status-style "bg=#1e2030,fg=#cad3f5"
set -g status-left " #S "
set -g window-status-current-style "bg=#494d64"
set -g @thm_fg "#cad3f5"
CONF
n=0
while IFS='|' read -r session title state; do
  [ -n "${HERD_DEMO_STATIC:-}" ] && state=idle
  run="exec '$DIR/bin/claude' '$DIR/agent' '$title' $state"
  if [ $n = 0 ]; then t -f "$DIR/tmux.conf" new-session -d -x 200 -y 50 -s "$session" -n agent "$run"
  elif t has-session -t "=$session" 2>/dev/null; then t new-window -d -t "=$session:" -n agent "$run"
  else t new-session -d -x 200 -y 50 -s "$session" -n agent "$run"; fi
  n=$((n + 1))
done <<'LIST'
homelab|Rotate the wildcard certificate|busy
homelab|Grafana disk dashboard|idle
homelab|Tailnet policy review|waiting
3d|Fold case front attachment|busy
3d|Backstrap lock design|idle
wow|Fishing tracker charts|busy
chat|Weekly digest email|idle
LIST
t run-shell "$ROOT/agent-herd.tmux"
[ -n "${HERD_DEMO_STATIC:-}" ] || t set -g @agent_herd_sidebar on
attach "$@"
