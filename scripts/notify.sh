#!/usr/bin/env bash
# notify.sh <blocked|done> <target> <agent> <title> -- notify that a pane entered that state.
#
# Delivery mode from @agent_notify (default "both"), or for done from @agent_notify_done
# (default "display-message"):
#   display-message : tmux status-line message (always visible, in-terminal)
#   osc9            : OSC 9 desktop notification written to each attached client's
#                     tty -- reaches WezTerm/Mac. NOTE: this is written to the
#                     client tty directly, NOT echoed from here through tmux
#                     allow-passthrough (passthrough only forwards sequences
#                     emitted by a process running *inside* a pane; this daemon
#                     has no in-pane tty, so passthrough would never deliver).
#   both            : both of the above
#   off             : nothing
set -uo pipefail

state="${1:-}"; target="${2:-}"; agent="${3:-}"; title="${4:-}"
[ -n "$target" ] || exit 0

case "$state" in
  done) mode="$(tmux show-option -gqv @agent_notify_done 2>/dev/null)"; mode="${mode:-display-message}"
        icon="✓" color="$(tmux show-option -gqv @thm_blue 2>/dev/null)" words="finished" ;;
  *)    mode="$(tmux show-option -gqv @agent_notify 2>/dev/null)"; mode="${mode:-both}"
        icon="●" color="$(tmux show-option -gqv @thm_red 2>/dev/null)" words="needs you" ;;
esac
[ "$mode" = off ] && exit 0
# The theme's colours, like the status-line pill; plain ones when no theme is loaded.
[ -n "$color" ] || { [ "$state" = done ] && color=blue || color=red; }

# Suppress notifications for agents whose blocked UI is not yet verified live.
# (kiro strings are ported from herdr's manifest; enable once confirmed on your
# installed version by setting @agent_notify_kiro on.)
if [ "$agent" = kiro ] && [ "$(tmux show-option -gqv @agent_notify_kiro 2>/dev/null)" != on ]; then
  exit 0
fi

title="${title//[[:cntrl:]]/ }"
msg="$icon ${title:-$agent} $words ($target)"

if [ "$mode" = display-message ] || [ "$mode" = both ]; then
  # A title is the agent's text, and tmux would run a "#(command)" in it: double every # and %.
  safe="${msg//#/##}"; safe="${safe//%/%%}"
  while IFS= read -r client; do
    tmux display-message -c "$client" "#[fg=$color,bold] $safe" 2>/dev/null || true
  done < <(tmux list-clients -F '#{client_name}' 2>/dev/null)
fi

if [ "$mode" = osc9 ] || [ "$mode" = both ]; then
  # OSC 9 ; <text> BEL -- desktop notification. Write to every attached client tty.
  local_seq="$(printf '\033]9;%s\a' "$msg")"
  while IFS= read -r tty; do
    [ -n "$tty" ] && [ -w "$tty" ] && printf '%s' "$local_seq" > "$tty" 2>/dev/null || true
  done < <(tmux list-clients -F '#{client_tty}' 2>/dev/null)
fi
exit 0
