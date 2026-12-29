# tmux-agent-herd

A tmux plugin that gives you the one thing [Herdr](https://herdr.dev) adds over a
plain terminal multiplexer: **it watches every coding-agent pane and tells you
which agents are working, which are blocked waiting on you, which have finished since you
last looked, and which are idle** -- then lets you jump straight to the one that needs you.

To feel it without touching your sessions: `scripts/demo.sh`, a separate tmux server with
stand-in agents.

It deliberately does NOT reimplement persistence, layout restore, detach-keep-running,
remote attach, or the notification transport -- tmux (plus `tmux-resurrect` /
`tmux-continuum` and OSC-9 passthrough) already do those. This plugin is only the
detect + display + notify + navigate layer.

## What it does

- **Status detection.** A background daemon polls each agent pane and classifies it
  `working` / `blocked` / `done` / `idle` (`unknown` when a signal is ambiguous). Detection
  rules are ported from Herdr's open-source detection manifests (see Attribution).
- **Done, not looked at.** An agent that stops while its window is not on the terminal you used last
  (or that terminal has lost focus) is `done` until you look at it, then `idle`. Finished work does not disappear among idle agents.
- **Sidebar.** `prefix + b` shows a list of every agent on the right of each window: the ones that
  need you first (with what Claude is waiting for), then working, then idle. Click a row to jump.
  From the keyboard, move into it like any pane: arrows or `j`/`k` and Enter, Esc to go back. Other
  typing goes to the agent beside it. It keeps its place and width when you use layout keys. Windows narrower than `@agent_herd_sidebar_min` (a phone, a small split) go without.
- **Tab marks.** `●` blocked, `✓` done, `◐` working in front of a window's name; idle tabs stay plain.
- **Status display.** A colored pill on each agent pane's border (`● blocked`,
  `✓ done`, `◐ working`, `○ idle`) and an aggregate pill on the status line
  (`● 1 ✓ 1 ◐ 2 ○ 25`), its robot icon colored by the most urgent state. It uses catppuccin's
  colors and separators when that theme is loaded.
- **Notifications.** One when a pane becomes `blocked` (tmux message and an OSC-9 desktop toast) and
  one when it becomes `done` (tmux message only). None for a window you are looking at.
- **Navigator.** `prefix + g` opens an fzf popup of all agent panes, most recently active first
  (Claude: when its status last changed), with a live preview; Enter jumps to the pane.
  `prefix + G` jumps to the next blocked agent, in any session, or to the next finished one when
  none is blocked; press again for the one after.
- **`herd` CLI.** `herd list | blocked | goto | jump <pane id> | nav | sidebar | explain <target> | status`.

Supported agents out of the box: **Claude Code**, **Kiro CLI**, **Codex**
(the native-binary agents identifiable by process name). Node/bun-wrapped agents
(Gemini, Copilot, Cursor, OpenCode) need a process-tree walk and are not yet included.

## How detection works (the interesting part)

**Claude Code reports its own status.** Each running Claude keeps
`~/.claude/sessions/<pid>.json` with `status` (`busy` / `idle` / `waiting`) and the time it
last changed. The daemon reads all of them with one `jq` call per poll and matches each
process to its pane by tty. No screen is read for those panes. The files are undocumented,
so a pane with no usable file falls back to the screen rules below, which also serve Kiro
and Codex.

**Screen rules (fallback, Kiro, Codex):**

The daemon reads the pane's recent bottom buffer with `tmux capture-pane -p` and
the pane title with `#{pane_title}`, then applies per-agent rules in priority order
(highest wins), mirroring Herdr's screen-manifest engine:

- Claude Code and Codex encode state in the **OSC pane title**: a braille spinner
  glyph (`⠐ ⠂ ⠹` …) while working, `✳` while idle. That title is the highest-priority
  signal and is nearly free to read.
- **`working` requires motion.** A title spinner alone is not trusted -- the screen
  hash or an elapsed/token counter must have advanced since the previous poll.
  This defeats a *frozen* spinner left behind by a hung or killed agent (which would
  otherwise read "working" forever and mask a real block). See `lib/common.sh:screen_moved`.
- Because the moving-spinner check runs *before* the blocked check, a working agent
  whose output happens to contain an approval-looking string (common when you're
  building agent tooling) resolves to `working` and never trips a false `blocked`.
  A genuinely waiting agent has a static screen, so its stalled spinner is distrusted
  and it falls through to the strict blocked rules.
- **`blocked`** matches structural approval UI in a specific screen region -- e.g.
  Claude's `"do you want to proceed?"` with a `1. Yes` / `2. No` option line, or
  Kiro's `"requires approval"` with `"trust, always allow"`.

Run `scripts/test_live.sh` for the end-to-end test (throwaway tmux servers, real keys and clicks) and
`scripts/test_detect.sh` for the fixture-based regression suite (real captures
plus synthetic blocked/frozen cases). `herd explain <target>` dumps the evidence
for one live pane.

## Install

### TPM

```tmux
set -g @plugin 'neilzhao/tmux-agent-herd'   # or a local path
run '~/.tmux/plugins/tpm/tpm'
```

### Manual (this repo lives at ~/code/tmux-agent-herd)

Add to `~/.config/tmux/tmux.conf` (anywhere after the plugin list, before the final
`tpm` run line is fine):

```tmux
run-shell '~/code/tmux-agent-herd/agent-herd.tmux'
```

Then `prefix + r` to reload. After updating the plugin, stop the old daemon first
(`pkill -f tmux-agent-herd/scripts/daemon.sh`); a reload alone keeps it running. Add `~/code/tmux-agent-herd/bin` to `PATH` to use `herd`.

## Configuration (set before the run-shell line)

| Option | Default | Meaning |
|---|---|---|
| `@agent_herd_interval` | `1` | poll seconds |
| `@agent_notify` | `both` | `both` / `display-message` / `osc9` / `off` |
| `@agent_notify_done` | `display-message` | the same choices, for finished agents |
| `@agent_notify_kiro` | (off) | set `on` to enable Kiro blocked toasts (see Limitations) |
| `@agent_herd_icon` | robot (Nerd Font) | icon on the status-line pill |
| `@agent_herd_key` | `g` | `prefix+<key>` opens the navigator |
| `@agent_herd_goto_key` | `G` | `prefix+<key>` jumps to the next agent that needs you |
| `@agent_herd_sidebar_key` | `b` | `prefix+<key>` shows or hides the sidebar |
| `@agent_herd_sidebar_width` | `38` | columns |
| `@agent_herd_sidebar_min` | `140` | no sidebar in windows narrower than this |

The pane-border pill is opt-in (keeps this plugin from fighting an existing
`pane-border-format`). To enable it, call `scripts/pane_pill.sh <target>` from your
`pane-border-format` -- see `INTEGRATION.md` for the exact snippet for a config that
already has a custom border format.

## Performance

Claude panes cost one `jq` call per poll in total, however many there are. Each pane that
needs the screen rules costs ~50-70 ms of subprocess spawning per poll, so raise
`@agent_herd_interval` if you run many Kiro or Codex panes. For lower overhead there, the daemon is contract-compatible with a drop-in Rust rewrite (roadmap M7)
that does in-process matching and one control-mode connection instead of per-poll forks.

## Limitations

- **No timer hook in tmux**, so detection is sleep-polled, not push -- state can lag
  the interval. Truly event-driven waits need the Rust/control-mode work.
- **Screen-scraped `blocked` is inherently spoofable** by pane *content*. The
  moving-spinner-first ordering removes the common false positive, but the real fix
  is the lifecycle-hook path (roadmap M5: a Claude Code Stop/Notification hook writes
  authoritative state and disables scraping for that pane).
- **Kiro blocked strings** are ported from Herdr's manifest but were not captured live
  here, so Kiro blocked *notifications* are suppressed until you confirm them and set
  `@agent_notify_kiro on`. Detection still classifies Kiro; only the toast is gated.
- **Node/bun-wrapped agents** report `pane_current_command=node` and are not detected
  until process-tree identification lands.

## Roadmap

- **M5** lifecycle-hook authoritative path for Claude Code (spoof-proof, near-zero cost).
- **M6** `herd send` / `herd wait --until blocked|idle` orchestration verbs.
- **M7** Rust daemon (in-process manifest eval, event loop, much lower CPU).
- Broader agent coverage (Gemini, Copilot, Cursor, OpenCode) via process-tree walk.

## Attribution

Detection rules in `patterns/*.sh` are ported from the agent-detection TOML manifests
in [herdrdev/herdr](https://github.com/herdrdev/herdr) (`src/detect/manifests/`),
which is Apache-2.0 licensed. This plugin is an independent reimplementation of the
matching logic for tmux; it does not include Herdr's source. See `LICENSE`/`NOTICE`.
