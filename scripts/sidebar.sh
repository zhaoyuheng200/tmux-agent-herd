#!/usr/bin/env bash
# sidebar.sh toggle|changed|layout|prune|strip-save <file> -- manage the sidebar panes.
#
# tmux has no pane that stays put while windows change, so each window gets its own sidebar
# pane the first time it is on screen. One process (sidebar.py) draws the same list in all of
# them; the panes run only an sh that waits forever, to stay open. That way a window is
# resized once, not at every switch. It is always the rightmost full-height pane: tmux then
# numbers it last, so no other pane's index moves.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
opt() { tmux show-option -gqv "$1" 2>/dev/null; }
RUN_DIR="$(opt @agent_herd_run_dir)"

sidebars() { tmux list-panes -a -f '#{@agent_sidebar}' -F "$1" 2>/dev/null; }

# Give every window on screen a sidebar, or take it away where the window is too narrow.
ensure() {
  [ "$(opt @agent_herd_sidebar)" = on ] || return 0
  local min width win w zoomed have last other
  min="$(opt @agent_herd_sidebar_min)"; width="$(opt @agent_herd_sidebar_width)"; width="${width:-38}"
  # Nothing is ever written to this pipe. Reading it costs a pane far less than tail or sleep would.
  [ -p "$RUN_DIR/hold" ] || mkfifo "$RUN_DIR/hold"
  while read -r win w zoomed; do
    have="$(tmux list-panes -t "$win" -f '#{@agent_sidebar}' -F '#{pane_id}' 2>/dev/null)"
    if [ "$w" -lt "${min:-140}" ]; then
      [ -n "$have" ] && tmux kill-pane -t "$have"
    elif [ -z "$have" ] && [ "$zoomed" = 0 ]; then   # splitting would undo the zoom
      have="$(tmux split-window -d -h -f -l "$width" -t "$win" -P -F '#{pane_id}' \
        "exec sh -c 'exec 3<>\"\$1\"; read _ <&3' herd-sidebar '$RUN_DIR/hold'")" || continue
      tmux set-option -p -t "$have" @agent_sidebar 1 \; \
           set-option -p -t "$have" pane-border-format '' \; \
           select-pane -t "$have" -T herd-sidebar 2>/dev/null
    elif [ "$zoomed" = 0 ]; then
      # A layout key, a rotated window or a resized terminal can move or stretch it: put it back.
      last="$(tmux list-panes -t "$win" -F '#{pane_id} #{pane_at_top}#{pane_at_bottom}#{pane_at_right} #{pane_width}' | tail -1)"
      if [ "${last% *}" != "$have 111" ]; then
        other="$(tmux list-panes -t "$win" -f '#{?@agent_sidebar,0,1}' -F '#{pane_id}' | tail -1)"
        [ -n "$other" ] && tmux join-pane -d -h -f -l "$width" -s "$have" -t "$other"
      elif [ "${last##* }" != "$width" ]; then
        tmux resize-pane -t "$have" -x "$width"
      fi
    fi
  done < <(tmux list-clients -F '#{window_id} #{window_width} #{window_zoomed_flag}' | sort -u)
  # Tell the drawing process which panes there are, and start it if it is not running. It must
  # not inherit the lock on fd 7, or the next hook would wait for it forever.
  sidebars '#{pane_id} #{window_id} #{pane_tty}' > "$RUN_DIR/bars.new"
  if ! cmp -s "$RUN_DIR/bars.new" "$RUN_DIR/bars" || flock -n "$RUN_DIR/sidebar-draw.lock" true; then
    mv -f "$RUN_DIR/bars.new" "$RUN_DIR/bars"
    [ -s "$RUN_DIR/bars" ] && tmux run-shell -b "exec python3 -I '$HERE/sidebar.py' '$RUN_DIR'" 7>&-
  fi
}

# A window whose last real pane has closed should close too.
prune() {
  local id n
  while read -r id n; do
    [ "$n" = 1 ] && tmux kill-pane -t "$id"
  done < <(sidebars '#{pane_id} #{window_panes}')
}

# Two hooks can fire at once; without the lock both would add a sidebar.
locked() { [ -d "$RUN_DIR" ] || return 0; ( flock 7; "$@" ) 7>"$RUN_DIR/sidebar.lock"; }

case "${1:-}" in
  toggle)
    if [ "$(opt @agent_herd_sidebar)" = on ]; then
      tmux set-option -gq @agent_herd_sidebar off
      sidebars '#{pane_id}' | while read -r id; do tmux kill-pane -t "$id"; done
    else
      tmux set-option -gq @agent_herd_sidebar on
      locked ensure
    fi ;;
  changed)
    # The timeout covers a daemon that has died: the write would wait for a reader forever.
    [ -p "$RUN_DIR/wake" ] && timeout 1 bash -c 'echo > "$1"' _ "$RUN_DIR/wake"
    locked ensure ;;
  layout) locked prune; locked ensure ;;
  prune) locked prune ;;
  strip-save)
    [ -f "${2:-}" ] || exit 0
    awk -F'\t' '!($1 == "pane" && $7 == "herd-sidebar")' "$2" > "$2.herd" && mv -f "$2.herd" "$2" ;;
  *) echo "usage: sidebar.sh toggle|changed|prune|strip-save <file>" >&2; exit 2 ;;
esac
exit 0
