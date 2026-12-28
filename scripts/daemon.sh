#!/usr/bin/env bash
# daemon.sh -- single long-lived poller for tmux-agent-herd.
#
# Every AGENT_HERD_INTERVAL seconds it: discovers agent panes, classifies each
# (carrying the prior poll's screen-hash + counter so the detector can prove
# motion), publishes state into tmux user-options and an atomic state.json, and
# fires an edge-triggered notification when a pane transitions into "blocked".
#
# It is flock-guarded (one instance per tmux socket) and exits when the tmux
# server goes away, so `bind r` / tpm re-sourcing can relaunch it idempotently.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
DETECT="$ROOT/scripts/detect.sh"
NOTIFY="$ROOT/scripts/notify.sh"

get_opt() { tmux show-option -gqv "$1" 2>/dev/null; }
INTERVAL="$(get_opt @agent_herd_interval)"; INTERVAL="${INTERVAL:-1}"
KNOWN_CMDS="claude claude-code kiro kiro-cli codex"

# Per-tmux-socket runtime dir (multi-server safe). tmux exposes the socket path
# via #{socket_path}; fall back to a fixed name if unavailable.
socket="$(tmux display-message -p '#{socket_path}' 2>/dev/null || echo default)"
sockkey="$(printf '%s' "$socket" | cksum | cut -d' ' -f1)"
RUN_DIR="${TMUX_TMPDIR:-/tmp}/agent-herd/$sockkey"
mkdir -p "$RUN_DIR"
STATE_JSON="$RUN_DIR/state.json"
LOCK="$RUN_DIR/daemon.lock"

# Single-instance guard: hold an exclusive lock on our own fd for our lifetime.
exec 9>"$LOCK"
if ! flock -n 9; then exit 0; fi

# Status-line pill: catppuccin's palette and separators when loaded, else macchiato
# colors and square ends. Read once; restart the daemon after a theme change.
opt_or() { local v; v="$(get_opt "$1")"; printf '%s' "${v:-$2}"; }
C_RED="$(opt_or @thm_red '#ed8796')"
C_PEACH="$(opt_or @thm_peach '#f5a97f')"
C_GREEN="$(opt_or @thm_green '#a6da95')"
C_CRUST="$(opt_or @thm_crust '#181926')"
C_SURFACE="$(opt_or @thm_surface_0 '#363a4f')"
SEP_L="$(get_opt @catppuccin_status_left_separator)"
SEP_R="$(get_opt @catppuccin_status_right_separator)"
ICON="$(opt_or @agent_herd_icon $'\xf3\xb0\x9a\xa9 ')"   # nf-md-robot

# summary_pill <blocked> <working> <idle>: icon cap in the most urgent state's color,
# then the non-zero counts. Prints nothing when there are no agents.
summary_pill() {
  local cap="" body=""
  [ "$3" -gt 0 ] && { cap="$C_GREEN"; body=" #[fg=$C_GREEN]○ $3"; }
  [ "$2" -gt 0 ] && { cap="$C_PEACH"; body=" #[fg=$C_PEACH]◐ $2$body"; }
  [ "$1" -gt 0 ] && { cap="$C_RED";   body=" #[fg=$C_RED]● $1$body"; }
  [ -n "$cap" ] || return 0
  printf '%s' "#[fg=$cap,bg=default]$SEP_L#[fg=$C_CRUST,bg=$cap]$ICON" \
    "#[bg=$C_SURFACE]$body#[fg=$C_SURFACE,bg=default]$SEP_R#[default]"
}

is_known() { case " $KNOWN_CMDS " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
agent_of() {
  case "$1" in
    claude|claude-code) echo claude ;;
    kiro|kiro-cli) echo kiro ;;
    codex) echo codex ;;
    *) echo "" ;;
  esac
}

# Claude Code keeps one file per live process in sessions/<pid>.json with its own
# status (busy / idle / waiting) and when that last changed. Reading them all is one
# jq call, and it is what Claude says about itself, so it beats scraping the screen.
# The files are undocumented: a pane with no usable file falls back to detect.sh.
CLAUDE_SESSIONS="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/sessions"
declare -A TTY_OF_PID=()              # pid -> tty, looked up once per process
declare -A REG_STATE=() REG_TS=()     # tty -> state / epoch of the last status change

read_claude_registry() {
  REG_STATE=() REG_TS=()
  local files=("$CLAUDE_SESSIONS"/*.json) rows=() new=() row pid status ts tty state
  [ -e "${files[0]}" ] || return 0
  # awk 1 ends every file with a newline, so one caught mid-rewrite fails alone.
  mapfile -t rows < <(awk 1 "${files[@]}" 2>/dev/null | jq -Rr 'fromjson?
    | select((.kind // "interactive") == "interactive" and .pid and .status)
    | [.pid, .status, ((.statusUpdatedAt // .updatedAt // 0) / 1000 | floor)] | @tsv' 2>/dev/null)

  for row in "${rows[@]}"; do
    pid="${row%%$'\t'*}"
    [ -n "${TTY_OF_PID[$pid]:-}" ] || new+=("$pid")
  done
  if [ "${#new[@]}" -gt 0 ]; then
    while read -r pid tty; do
      [ -n "$tty" ] && TTY_OF_PID[$pid]="/dev/${tty#/dev/}"
    done < <(IFS=,; ps -o pid=,tty= -p "${new[*]}" 2>/dev/null)
  fi

  for row in "${rows[@]}"; do
    IFS=$'\t' read -r pid status ts <<<"$row"
    kill -0 "$pid" 2>/dev/null || { unset "TTY_OF_PID[$pid]"; continue; }
    tty="${TTY_OF_PID[$pid]:-}"
    [ -n "$tty" ] || continue
    case "$status" in
      busy) state=working ;;
      waiting) state=blocked ;;
      idle) state=idle ;;
      *) continue ;;                  # a status we do not know: let the screen decide
    esac
    # Two sessions on one tty (one suspended): the most recently active one counts.
    if [ "$ts" -ge "${REG_TS[$tty]:-0}" ]; then REG_STATE[$tty]="$state"; REG_TS[$tty]="$ts"; fi
  done
}

# In-memory maps keyed by pane target -> prior hash / counter / state.
declare -A PREV_HASH PREV_COUNTER PREV_STATE

PREV_SUMMARY=""

cleanup() { tmux set-option -gq @agent_summary "" 2>/dev/null || true; }
trap cleanup EXIT

while :; do
  tmux has-session 2>/dev/null || break   # server gone -> die (no orphan)

  read_claude_registry

  # One discovery call: target|cmd|tty|activity|title  for every pane.
  mapfile -t panes < <(tmux list-panes -a -F \
    '#{session_name}:#{window_index}.#{pane_index}|#{pane_current_command}|#{pane_tty}|#{window_activity}|#{pane_title}' 2>/dev/null)

  declare -A seen=()
  n_blocked=0 n_working=0 n_idle=0
  json_entries=()

  for line in "${panes[@]}"; do
    IFS='|' read -r target cmd tty ts title <<<"$line"
    is_known "$cmd" || continue
    agent="$(agent_of "$cmd")"
    [ -n "$agent" ] || continue
    seen[$target]=1

    ph="${PREV_HASH[$target]:-}"
    pc="${PREV_COUNTER[$target]:-}"

    if [ "$agent" = claude ] && [ -n "${REG_STATE[$tty]:-}" ]; then
      meta="${REG_STATE[$tty]}||"
      ts="${REG_TS[$tty]}"
    else
      # Classify in one capture. --meta prints "state|cur_hash|counter"; we carry
      # the hash+counter into the next poll so the detector can prove motion.
      meta="$("$DETECT" --target "$target" --title "$title" \
                --prev-hash "$ph" --prev-counter "$pc" --meta 2>/dev/null || echo 'unknown||')"
    fi
    state="${meta%%|*}"; rest="${meta#*|}"
    cur_hash="${rest%%|*}"; cur_counter="${rest#*|}"
    [ -n "$state" ] || state=unknown

    PREV_HASH[$target]="$cur_hash"
    PREV_COUNTER[$target]="$cur_counter"

    # Edge-triggered notify: fire once when a pane ENTERS blocked.
    if [ "$state" = blocked ] && [ "${PREV_STATE[$target]:-}" != blocked ]; then
      "$NOTIFY" "$target" "$agent" "$title" 2>/dev/null || true
    fi

    # Publish per-pane option only when state changed; unconditional set-option
    # triggers a pane-border redraw (pane_border_format.sh fork) every poll cycle
    # for every agent pane, causing visible flashing.
    if [ "$state" != "${PREV_STATE[$target]:-}" ]; then
      tmux set-option -pq -t "$target" @agent_state "$state" 2>/dev/null || true
    fi
    PREV_STATE[$target]="$state"

    case "$state" in
      blocked) n_blocked=$((n_blocked+1)) ;;
      working) n_working=$((n_working+1)) ;;
      idle)    n_idle=$((n_idle+1)) ;;
    esac

    esc_title="${title//\\/\\\\}"; esc_title="${esc_title//\"/\\\"}"
    json_entries+=("{\"target\":\"$target\",\"agent\":\"$agent\",\"state\":\"$state\",\"ts\":${ts:-0},\"title\":\"$esc_title\"}")
  done

  # Drop options for panes that disappeared this poll.
  for t in "${!PREV_STATE[@]}"; do
    if [ -z "${seen[$t]:-}" ]; then
      unset 'PREV_STATE[$t]' 'PREV_HASH[$t]' 'PREV_COUNTER[$t]'
      tmux set-option -puq -t "$t" @agent_state 2>/dev/null || true
    fi
  done

  # Aggregate summary option for the status line (only shows non-zero groups).
  new_summary="$(summary_pill "$n_blocked" "$n_working" "$n_idle")"
  tmux set-option -gq @agent_summary "$new_summary" 2>/dev/null || true

  # Atomic state.json for the CLI + navigator.
  {
    printf '{"updated":%s,"panes":[' "$(date +%s 2>/dev/null || echo 0)"
    IFS=,; printf '%s' "${json_entries[*]:-}"; unset IFS
    printf ']}\n'
  } > "$STATE_JSON.tmp" && mv -f "$STATE_JSON.tmp" "$STATE_JSON"

  # Only force a status-line redraw when the summary actually changed;
  # unconditional refresh-client every poll cycle causes visible flashing.
  if [ "$new_summary" != "$PREV_SUMMARY" ]; then
    tmux refresh-client -S 2>/dev/null || true
  fi
  PREV_SUMMARY="$new_summary"

  sleep "$INTERVAL" 9>&-   # do not hold the lock: a killed daemon's sleep would block its replacement
done
