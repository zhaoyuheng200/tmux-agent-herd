#!/usr/bin/env bash
# navigator.sh -- fzf picker over agent panes, most recently active first.
# Intended to run inside `display-popup -E` (like the user's existing `bind f`).
# Enter jumps to the chosen pane via switch-client/select-window/select-pane.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"

socket="$(tmux display-message -p '#{socket_path}' 2>/dev/null || echo default)"
sockkey="$(printf '%s' "$socket" | cksum | cut -d' ' -f1)"
STATE_JSON="${TMUX_TMPDIR:-/tmp}/agent-herd/$sockkey/state.json"
[ -f "$STATE_JSON" ] || { echo "no agent state yet (daemon not running?)"; sleep 1; exit 0; }

# Rows sort most recently active first. The daemon supplies the time (ts): for Claude,
# when its status last changed; for other agents, the window's last output.
# Field 1 is the target, hidden from the list; the rest is icon state target age title.
rows="$(jq -r '.panes | sort_by(-(.ts // 0))[] | [.target, .state, (.ts // 0), .title] | @tsv' "$STATE_JSON" 2>/dev/null \
  | awk -F'\t' -v now="$(date +%s)" '
      BEGIN { icon["blocked"] = "●"; icon["working"] = "◐"; icon["idle"] = "○" }
      {
        s = now - $3; if (s < 0) s = 0
        age = $3 == 0 ? "-" : s < 60 ? s "s" : s < 3600 ? int(s / 60) "m" : s < 86400 ? int(s / 3600) "h" : int(s / 86400) "d"
        printf "%s\t%s %-8s %-24s %4s  %s\n", $1, ($2 in icon ? icon[$2] : "◌"), $2, $1, age, $4
      }')"

[ -n "$rows" ] || { echo "no agent panes detected"; sleep 1; exit 0; }

sel="$(printf '%s\n' "$rows" | fzf --ansi --reverse --no-sort --delimiter='\t' --with-nth=2.. \
        --header='agents (most recently active first) -- enter to jump' \
        --preview 'tmux capture-pane -p -t {1} -S -25' \
        --preview-window=right,60%,wrap 2>/dev/null || true)"
[ -n "$sel" ] || exit 0

target="${sel%%$'\t'*}"
[ -n "$target" ] || exit 0
win="${target%.*}"
tmux switch-client -t "$win" 2>/dev/null || tmux select-window -t "$win" 2>/dev/null || true
tmux select-window -t "$win" 2>/dev/null || true
tmux select-pane -t "$target" 2>/dev/null || true
