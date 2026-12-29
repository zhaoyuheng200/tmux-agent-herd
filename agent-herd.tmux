#!/usr/bin/env bash
# agent-herd.tmux -- TPM entry point for tmux-agent-herd.
# Installs config defaults, key bindings, the status-left summary module, and
# launches the background detection daemon (idempotent, so re-sourcing on
# `prefix r` or tpm reload does not spawn a second copy).
set -uo pipefail

CURRENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

set_default() {
  local opt="$1" val="$2"
  [ -z "$(tmux show-option -gqv "$opt" 2>/dev/null)" ] && tmux set-option -gq "$opt" "$val"
}

# --- config defaults (override any of these in tmux.conf BEFORE the run line) ---
set_default @agent_herd_interval "1"           # poll seconds
set_default @agent_notify "both"               # both|display-message|osc9|off
set_default @agent_notify_done "display-message" # same choices, for finished agents
set_default @agent_herd_sidebar_key "b"        # prefix+<key> -> show/hide the sidebar
set_default @agent_herd_sidebar_width "38"
set_default @agent_herd_sidebar_min "140"      # no sidebar in windows narrower than this
set_default @agent_herd_key "g"                # prefix+<key> -> navigator popup
set_default @agent_herd_goto_key "G"           # prefix+<key> -> jump to the next agent that needs you

# Where the daemon keeps its files (same sum as in daemon.sh), for the hooks and the sidebar.
sockkey="$(tmux display-message -p '#{socket_path}' | tr -d '\n' | cksum | cut -d' ' -f1)"
tmux set-option -gq @agent_herd_run_dir "${TMUX_TMPDIR:-/tmp}/agent-herd/$sockkey"

NAV_KEY="$(tmux show-option -gqv @agent_herd_key)"
GOTO_KEY="$(tmux show-option -gqv @agent_herd_goto_key)"

# --- key bindings (mirror the user's existing `bind f` popup idiom) ---
tmux bind-key "$NAV_KEY"  display-popup -E -w 80% -h 80% "$CURRENT_DIR/scripts/navigator.sh"
tmux bind-key "$GOTO_KEY" run-shell "$CURRENT_DIR/bin/herd goto"
tmux bind-key "$(tmux show-option -gqv @agent_herd_sidebar_key)" run-shell -b "$CURRENT_DIR/scripts/sidebar.sh toggle"

# --- hooks: wake the daemon and give the window a sidebar when what's on screen changes ---
# The fixed index makes a reload replace these entries and leaves other hooks alone.
for h in session-window-changed client-session-changed client-attached client-resized client-focus-in; do
  tmux set-hook -g "${h}[770]" "run-shell -b '$CURRENT_DIR/scripts/sidebar.sh changed'"
done
for h in window-resized window-layout-changed; do
  tmux set-hook -g "${h}[770]" "run-shell -b '$CURRENT_DIR/scripts/sidebar.sh layout'"
done
for h in after-kill-pane pane-exited; do
  tmux set-hook -g "${h}[770]" "run-shell -b '$CURRENT_DIR/scripts/sidebar.sh prune'"
done

# --- keep the sidebar out of tmux-resurrect's saves (a restore would bring back an empty shell) ---
set_default @resurrect-hook-post-save-layout "$CURRENT_DIR/scripts/sidebar.sh strip-save"

# --- status-left summary module (append; do NOT clobber the full status-right) ---
# Only append once, even across reloads.
if ! tmux show-option -gv status-left 2>/dev/null | grep -q '@agent_summary'; then
  tmux set-option -ga status-left "#{E:@agent_summary}"
fi

# --- state mark in front of each window name on the tabs ---
for o in window-status-format window-status-current-format; do
  f="$(tmux show-option -gv "$o")"
  case "$f" in
    *@agent_tab*) ;;
    *'#W'*) tmux set-option -g "$o" "${f/'#W'/'#{E:@agent_tab}#W'}" ;;
  esac
done

# --- launch the daemon detached; flock inside guarantees a single instance ---
tmux run-shell -b "$CURRENT_DIR/scripts/daemon.sh"
