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

# Anything written to this pipe wakes the daemon early: the window-change hooks use it, so
# "done" clears the moment you look at a pane. Opened read-write, so it never sees EOF.
WAKE="$RUN_DIR/wake"
[ -p "$WAKE" ] || { rm -f "$WAKE"; mkfifo "$WAKE"; }
exec 8<>"$WAKE"

# Status-line pill: catppuccin's palette and separators when loaded, else macchiato
# colors and square ends. Read once; restart the daemon after a theme change.
opt_or() { local v; v="$(get_opt "$1")"; printf '%s' "${v:-$2}"; }
C_RED="$(opt_or @thm_red '#ed8796')"
C_PEACH="$(opt_or @thm_peach '#f5a97f')"
C_BLUE="$(opt_or @thm_blue '#8aadf4')"
C_FG="$(opt_or @thm_fg default)"
C_GREEN="$(opt_or @thm_green '#a6da95')"
C_CRUST="$(opt_or @thm_crust '#181926')"
C_SURFACE="$(opt_or @thm_surface_0 '#363a4f')"
SEP_L="$(get_opt @catppuccin_status_left_separator)"
SEP_R="$(get_opt @catppuccin_status_right_separator)"
ICON="$(opt_or @agent_herd_icon $'\xf3\xb0\x9a\xa9 ')"   # nf-md-robot

# summary_pill <blocked> <done> <working> <idle>: icon cap in the most urgent state's color,
# then the non-zero counts. Prints nothing when there are no agents.
summary_pill() {
  local cap="" body=""
  [ "$4" -gt 0 ] && { cap="$C_GREEN"; body=" #[fg=$C_GREEN]○ $4"; }
  [ "$3" -gt 0 ] && { cap="$C_PEACH"; body=" #[fg=$C_PEACH]◐ $3$body"; }
  [ "$2" -gt 0 ] && { cap="$C_BLUE";  body=" #[fg=$C_BLUE]✓ $2$body"; }
  [ "$1" -gt 0 ] && { cap="$C_RED";   body=" #[fg=$C_RED]● $1$body"; }
  [ -n "$cap" ] || return 0
  printf '%s' "#[fg=$cap,bg=default]$SEP_L#[fg=$C_CRUST,bg=$cap]$ICON" \
    "#[bg=$C_SURFACE]$body#[fg=$C_SURFACE,bg=default]$SEP_R#[default]"
}

# tab_mark <rank>: the mark in front of a window's name. Idle windows stay plain.
tab_mark() {
  case "$1" in
    3) printf '%s' "#[fg=$C_RED]●#[fg=$C_FG] " ;;
    2) printf '%s' "#[fg=$C_BLUE]✓#[fg=$C_FG] " ;;
    1) printf '%s' "#[fg=$C_PEACH]◐#[fg=$C_FG] " ;;
  esac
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
declare -A REG_STATE=() REG_TS=() REG_WHY=()   # tty -> state / epoch of its last change / what it waits for

read_claude_registry() {
  REG_STATE=() REG_TS=() REG_WHY=()
  local files=("$CLAUDE_SESSIONS"/*.json) rows=() new=() row pid status ts why tty state
  [ -e "${files[0]}" ] || return 0
  # awk 1 ends every file with a newline, so one caught mid-rewrite fails alone.
  mapfile -t rows < <(awk 1 "${files[@]}" 2>/dev/null | jq -Rr 'fromjson?
    | select((.kind // "interactive") == "interactive" and .pid and .status)
    | [.pid, .status, ((.statusUpdatedAt // .updatedAt // 0) / 1000 | floor),
       (.waitingFor // "" | tostring | gsub("[^ -~]|[\"\\\\]"; " "))] | @tsv' 2>/dev/null)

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
    IFS=$'\t' read -r pid status ts why <<<"$row"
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
    if [ "$ts" -ge "${REG_TS[$tty]:-0}" ]; then REG_STATE[$tty]="$state"; REG_TS[$tty]="$ts"; REG_WHY[$tty]="$why"; fi
  done
}

# In-memory maps keyed by pane id -> prior hash / counter / state; window id -> its tab mark.
declare -A PREV_HASH PREV_COUNTER PREV_STATE PREV_MARK

PREV_SUMMARY="$(get_opt @agent_summary)"
TOUCHED=$SECONDS
"$ROOT/scripts/sidebar.sh" layout 9>&- 8>&- &   # after a cleanup below: gives the sidebar its files back

cleanup() { tmux set-option -gq @agent_summary "" 2>/dev/null || true; }
trap cleanup EXIT
trap 'exit 0' TERM   # tmux shows a message over a pane when a run-shell job dies of a signal

while :; do
  tmux has-session 2>/dev/null || break   # server gone -> die (no orphan)

  # /tmp is cleaned of files unused for days. Keep ours fresh, and start over if any is gone:
  # without the lock file a second daemon could start.
  if [ $((SECONDS - TOUCHED)) -ge 3600 ]; then touch -c "$RUN_DIR"/* 2>/dev/null; TOUCHED=$SECONDS; fi
  if [ ! -e "$LOCK" ] || [ ! -p "$WAKE" ]; then exec "${BASH_SOURCE[0]}" 9>&- 8>&-; fi

  read_claude_registry

  # One discovery call: the windows people are looking at (C lines), then every pane (P lines).
  # "Looking at" = shown by the client used last, if its terminal has focus. Not by any client with
  # focus: a phone that dropped off the network stays attached, and focused, for hours.
  declare -A viewed=()
  latest=-1 looking=""
  panes=() server="" misplaced=""
  while IFS= read -r line; do
    case "$line" in
      C\|*)
        IFS='|' read -r _ used win flags <<<"$line"
        if [ "$used" -ge "$latest" ]; then
          latest="$used"
          case "$flags" in *focused*) looking="$win" ;; *) looking="" ;; esac
        fi ;;
      P\|*) panes+=("${line#P|}") ;;
      S\|*) server="$line" ;;
      B\|0\|1111|B\|1\|*) ;;             # a sidebar in its place, or in a zoomed window
      B\|*) misplaced=1 ;;
    esac
  done < <(tmux display-message -p 'S|#{pid}' \; list-clients -F 'C|#{client_activity}|#{window_id}|#{client_flags}' \; list-panes -a -F \
    'P|#{pane_id}|#{window_id}|#{@agent_state}|#{session_name}:#{window_index}.#{pane_index}|#{pane_current_command}|#{pane_tty}|#{window_activity}|#{pane_title}' \; list-panes -a -f '#{@agent_sidebar}' -F \
    'B|#{window_zoomed_flag}|#{pane_at_right}#{pane_at_top}#{pane_at_bottom}#{==:#{pane_width},#{@agent_herd_sidebar_width}}' 2>/dev/null)
  [ -n "$looking" ] && viewed[$looking]=1
  # Rotating or swapping panes fires no hook, so a moved sidebar is noticed here.
  [ -n "$misplaced" ] && "$ROOT/scripts/sidebar.sh" layout 9>&- 8>&-
  # A server restarted within one poll keeps this daemon but reuses pane ids: start afresh.
  if [ "$server" != "${PREV_SERVER:-$server}" ]; then
    PREV_HASH=() PREV_COUNTER=() PREV_STATE=() PREV_MARK=() PREV_SUMMARY=""
  fi
  PREV_SERVER="$server"

  declare -A seen=()
  declare -A rank=()
  n_blocked=0 n_done=0 n_working=0 n_idle=0
  json_entries=()

  for line in "${panes[@]}"; do
    IFS='|' read -r id win published target cmd tty ts title <<<"$line"
    is_known "$cmd" || continue
    agent="$(agent_of "$cmd")"
    [ -n "$agent" ] || continue
    seen[$id]=1
    # First sight of a pane: carry on from what the previous daemon published.
    prev="${PREV_STATE[$id]:-$published}"
    why=""

    ph="${PREV_HASH[$id]:-}"
    pc="${PREV_COUNTER[$id]:-}"

    if [ "$agent" = claude ] && [ -n "${REG_STATE[$tty]:-}" ]; then
      meta="${REG_STATE[$tty]}||"
      ts="${REG_TS[$tty]}"
      why="${REG_WHY[$tty]:-}"
    else
      # Classify in one capture. --meta prints "state|cur_hash|counter"; we carry
      # the hash+counter into the next poll so the detector can prove motion.
      meta="$("$DETECT" --target "$target" --title "$title" \
                --prev-hash "$ph" --prev-counter "$pc" --meta 2>/dev/null || echo 'unknown||')"
    fi
    state="${meta%%|*}"; rest="${meta#*|}"
    cur_hash="${rest%%|*}"; cur_counter="${rest#*|}"
    [ -n "$state" ] || state=unknown

    PREV_HASH[$id]="$cur_hash"
    PREV_COUNTER[$id]="$cur_counter"

    # An agent that stops while nobody is looking is "done" until its window is looked at.
    if [ "$state" = idle ] && [ -z "${viewed[$win]:-}" ]; then
      case "$prev" in working|blocked|done) state=done ;; esac
    fi

    # Edge-triggered notify: once when a pane ENTERS blocked or done, unless it is on screen.
    if [ "$state" != "$prev" ] && [ -z "${viewed[$win]:-}" ]; then
      case "$state" in
        blocked|done) "$NOTIFY" "$state" "$target" "$agent" "$title" 2>/dev/null || true ;;
      esac
    fi

    # Publish per-pane option only when state changed; unconditional set-option
    # triggers a pane-border redraw (pane_border_format.sh fork) every poll cycle
    # for every agent pane, causing visible flashing.
    if [ "$state" != "$published" ]; then
      tmux set-option -pq -t "$id" @agent_state "$state" 2>/dev/null || true
    fi
    PREV_STATE[$id]="$state"

    case "$state" in
      blocked) n_blocked=$((n_blocked+1)); rk=3 ;;
      done)    n_done=$((n_done+1));       rk=2 ;;
      working) n_working=$((n_working+1)); rk=1 ;;
      idle)    n_idle=$((n_idle+1));       rk=0 ;;
      *)       rk=0 ;;
    esac
    [ "$rk" -gt "${rank[$win]:-0}" ] && rank[$win]=$rk

    esc_title="${title//\\/\\\\}"; esc_title="${esc_title//\"/\\\"}"
    json_entries+=("{\"id\":\"$id\",\"window\":\"$win\",\"why\":\"$why\",\"target\":\"$target\",\"agent\":\"$agent\",\"state\":\"$state\",\"ts\":${ts:-0},\"title\":\"$esc_title\"}")
  done

  # Drop options for panes that disappeared this poll.
  for t in "${!PREV_STATE[@]}"; do
    if [ -z "${seen[$t]:-}" ]; then
      unset 'PREV_STATE[$t]' 'PREV_HASH[$t]' 'PREV_COUNTER[$t]'
      tmux set-option -puq -t "$t" @agent_state 2>/dev/null || true
    fi
  done

  # Tab marks: write only what changed, for the same reason as @agent_state.
  for w in "${!rank[@]}" "${!PREV_MARK[@]}"; do
    [ "${rank[$w]:-0}" = "${PREV_MARK[$w]:-0}" ] && continue
    tmux set-option -wq -t "$w" @agent_tab "$(tab_mark "${rank[$w]:-0}")" 2>/dev/null || true
    if [ -n "${rank[$w]:-}" ]; then PREV_MARK[$w]="${rank[$w]}"; else unset 'PREV_MARK[$w]'; fi
  done

  # Aggregate summary option for the status line (only shows non-zero groups).
  new_summary="$(summary_pill "$n_blocked" "$n_done" "$n_working" "$n_idle")"

  # Atomic state.json for the CLI + navigator.
  {
    printf '{"updated":%s,"panes":[' "$(date +%s 2>/dev/null || echo 0)"
    IFS=,; printf '%s' "${json_entries[*]:-}"; unset IFS
    printf ']}\n'
  } > "$STATE_JSON.tmp" && mv -f "$STATE_JSON.tmp" "$STATE_JSON"

  # Write the summary only when it changed: tmux redraws every client's whole screen at each
  # set-option, even to the same value, and once a second that shows as flicker.
  if [ "$new_summary" != "$PREV_SUMMARY" ]; then
    tmux set-option -gq @agent_summary "$new_summary" 2>/dev/null || true
  fi
  PREV_SUMMARY="$new_summary"

  # Wait for the interval or a wake-up, then drain what else arrived.
  if read -r -t "$INTERVAL" -u 8 _; then
    while read -r -t 0.01 -u 8 _; do :; done
  fi
done
