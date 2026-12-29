"""Draws every sidebar: each agent, the ones that need you first. Usage: sidebar.py <run dir>

One process serves all the sidebar panes. A pane itself runs only a waiting `sh`, to stay open; this opens
its terminal, draws the daemon's state.json there and reads its keys and clicks. The panes are listed
in <run dir>/bars, which sidebar.sh rewrites when one is added. It exits when no pane is left.
Click a row or press Enter to jump; arrows, j/k or the wheel move; Esc goes back. Anything else typed
here was meant for the agent, so it is passed on to the pane beside it.
"""
import fcntl
import json
import os
import re
import select
import subprocess
import sys
import termios
import time
import tty
import unicodedata

STATE = os.path.join(sys.argv[1], "state.json")
BARS = os.path.join(sys.argv[1], "bars")
HERD = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "bin", "herd")
GROUPS = [("NEEDS YOU", ("blocked", "done")), ("WORKING", ("working",)), ("IDLE", ("idle", "unknown"))]
ICON = {"blocked": "●", "done": "✓", "working": "◐", "idle": "○"}
THEME = {"blocked": ("@thm_red", "#ed8796"), "done": ("@thm_blue", "#8aadf4"),
         "working": ("@thm_peach", "#f5a97f"), "idle": ("@thm_green", "#a6da95"),
         "text": ("@thm_fg", "#cad3f5"), "dim": ("@thm_overlay_1", "#8087a2"),
         "here": ("@thm_surface_0", "#363a4f"), "cursor": ("@thm_surface_1", "#494d64")}


KEYS = re.compile(
    r"\x1b\[<(?P<button>\d+);\d+;(?P<row>\d+)(?P<press>[Mm])"
    r"|\x1b(?:\[[0-9;?]*|O)(?P<csi>[@-~])"      # arrows, focus in/out, and keys that mean nothing here
    r"|\x1b[^\x1b]"                              # Alt+key: nothing here
    r"|(?P<key>[jk\r\n\x1b])"
    r"|(?P<text>[^\x00-\x1f\x7f][^\x1b]*)", re.S)


def tmux(*args):
    return subprocess.run(["tmux", *args], capture_output=True, text=True).stdout.strip()


def rgb(value, fallback):
    value = value if re.fullmatch(r"#[0-9a-fA-F]{6}", value) else fallback
    return ";".join(str(int(value[i:i + 2], 16)) for i in (1, 3, 5))


COLOR = {name: rgb(tmux("show-option", "-gqv", option), default) for name, (option, default) in THEME.items()}


def cells(char):
    if unicodedata.combining(char):
        return 0
    return 2 if unicodedata.east_asian_width(char) in "WF" else 1


def fit(text, width):
    """text cut or padded to exactly width columns, with nothing in it the terminal would obey."""
    out, used = "", 0
    for char in text:
        if not char.isprintable():
            continue
        if used + cells(char) > width:
            while out and used > width - 1:
                used -= cells(out[-1])
                out = out[:-1]
            out, used = out + "…", used + 1
            break
        out, used = out + char, used + cells(char)
    return out + " " * (width - used)


def age(ts):
    s = max(0, int(time.time()) - ts)
    if not ts:
        return ""
    return "now" if s < 60 else f"{s // 60}m" if s < 3600 else f"{s // 3600}h" if s < 86400 else f"{s // 86400}d"


def name(pane):
    title = re.sub(r"^[\s✳✻·\u2800-\u28ff]+", "", pane["title"]).strip()
    return title or pane["agent"]


def load():
    try:
        with open(STATE) as f:
            panes = json.load(f)["panes"]
    except (OSError, ValueError, KeyError):
        return None
    groups = []
    for label, states in GROUPS:
        members = [p for p in panes if p["state"] in states]
        members.sort(key=lambda p: (states.index(p["state"]), -p["ts"]))
        if members:
            groups.append((label, members))
    return groups


def build(groups, cursor, width, window):
    """Screen lines as (text, pane id or None)."""
    def paint(color, text, bg=None, bold=False):
        return (f"\x1b[48;2;{COLOR[bg]}m" if bg else "") + ("\x1b[1m" if bold else "") + \
            f"\x1b[38;2;{COLOR[color]}m{text}\x1b[0m"

    lines = []
    for label, members in groups:
        if lines:
            lines.append(("", None))
        lines.append((paint("dim", fit(f" {label} {len(members)}", width), bold=True), None))
        for p in members:
            state = p["state"]
            bg = "cursor" if p["id"] == cursor else "here" if p["window"] == window else None
            when = age(p["ts"])
            session = p["target"].rsplit(".", 1)[0]
            color = state if state in ICON else "dim"
            title_width = max(1, width - 5 - len(when))
            loud = state in ("blocked", "done")
            lines.append((paint(color, f" {ICON.get(state, '◌')} ", bg)
                          + paint("dim" if label == "IDLE" else "text", fit(name(p), title_width), bg, loud)
                          + paint("dim", f" {when} ", bg), p["id"]))
            if label != "IDLE":     # idle agents are the long tail: one line each
                note = p.get("why") or {"done": "finished", "blocked": "waiting for you"}.get(state, "")
                lines.append((paint("dim", fit(f"   {session}" + (f" · {note}" if note else ""), width), bg), p["id"]))
    return lines or [(paint("dim", fit(" no agents running", width)), None)]


def mtime(path):
    try:
        return os.stat(path).st_mtime_ns
    except OSError:
        return None


class Bar:
    """One sidebar pane: its terminal, and where its cursor and scroll position are."""

    def __init__(self, pane, window, path):
        self.pane, self.window = pane, window
        self.cursor, self.focused, self.top = None, False, 0
        self.shown, self.size, self.lines = None, None, []
        self.fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        tty.setraw(self.fd)
        # Alternate screen, no cursor, mouse, focus events.
        self.write("\x1b[?1049h\x1b[?25l\x1b[?1000h\x1b[?1006h\x1b[?1004h")

    def write(self, text):
        data = text.encode()
        while data:
            try:
                data = data[os.write(self.fd, data):]
            except BlockingIOError:
                if not select.select([], [self.fd], [], 0.5)[1]:
                    self.shown = None       # stuck terminal: do not hold up the others, redraw later
                    return

    def herd(self, *args):
        subprocess.Popen([HERD, *args], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         env={**os.environ, "TMUX_PANE": self.pane}, start_new_session=True).wait()

    def leave(self):
        """Make the window's own pane active, so typing goes to the agent on the way back."""
        if tmux("display-message", "-p", "-t", self.pane, "#{pane_active}") == "1":
            tmux("select-pane", "-l", "-t", self.window)

    def pass_on(self, text):
        """Give focus and the text to the window's own pane, in one step so that what is typed
        next cannot overtake it."""
        if tmux("display-message", "-p", "-t", self.pane, "#{pane_active}") == "1":
            back = ["select-pane", "-l", "-t", self.window, ";"]
        else:
            back = []       # focus has already moved; these keys were on their way
        if "\r" in text or "\n" in text:      # a paste: keep it one, so its line ends do not submit
            tmux(*back, "set-buffer", "-b", "herd", "--", text, ";",
                 "paste-buffer", "-d", "-p", "-b", "herd", "-t", self.window)
        else:
            tmux(*back, "send-keys", "-t", self.window, "-l", "--", text.rstrip(";") + "\\;" * (len(text) - len(text.rstrip(";"))))

    def jump(self, pane):
        self.leave()
        self.herd("jump", pane)

    def draw(self, groups):
        order = [p["id"] for _, members in groups for p in members]
        if self.focused and self.cursor not in order:
            self.cursor = order[0] if order else None
        size = os.get_terminal_size(self.fd)
        self.lines = build(groups, self.cursor if self.focused else None, size.columns, self.window)
        if self.focused:        # keep the cursor's rows in view
            rows = [i for i, (_, pane) in enumerate(self.lines) if pane == self.cursor]
            if rows:
                self.top = max(min(self.top, rows[0]), rows[-1] - size.lines + 1)
        self.top = max(0, min(self.top, len(self.lines) - size.lines))
        frame = [text for text, _ in self.lines[self.top:self.top + size.lines]]
        if size != self.size or frame != self.shown:
            self.size, self.shown = size, frame
            # Synchronized update, each line cleared as it is drawn: no flicker.
            self.write("\x1b[?2026h\x1b[H" + "\r\n".join(f"{t}\x1b[K" for t in frame) + "\x1b[J\x1b[?2026l")

    def read(self, groups):
        data = os.read(self.fd, 4096).decode(errors="replace")
        if not data:
            raise OSError("pane closed")
        order = [p["id"] for _, members in groups for p in members]

        def move(step):
            if self.cursor in order:
                self.cursor = order[max(0, min(len(order) - 1, order.index(self.cursor) + step))]

        for m in KEYS.finditer(data):
            button, row, press, csi, key, text = m.group("button", "row", "press", "csi", "key", "text")
            if button in ("64", "65"):
                down = button == "65"
                self.top += 3 if down else -3
                if self.focused:
                    move(1 if down else -1)
            elif button == "0" and press == "M":
                line = self.top + int(row) - 1
                if line < len(self.lines) and self.lines[line][1]:
                    self.jump(self.lines[line][1])
            elif csi == "I":
                self.focused = True
                here = [p["id"] for _, members in groups for p in members if p["window"] == self.window]
                self.cursor = here[0] if here else order[0] if order else None
            elif csi == "O":
                self.focused = False
            elif csi in ("A", "B") or key in ("j", "k"):
                move(1 if csi == "B" or key == "j" else -1)
            elif key in ("\n", "\r") and self.cursor:
                self.jump(self.cursor)
            elif key == "\x1b":
                self.leave()
            elif text:
                self.pass_on(text)


def main():
    lock_path = os.path.join(sys.argv[1], "sidebar-draw.lock")
    lock = open(lock_path, "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return      # already running, and it will see the new list of panes
    bars, groups, state_seen, bars_seen, empty_since = {}, [], None, None, time.monotonic()
    while True:
        try:        # the files were cleaned out of /tmp: another copy will take over
            if os.stat(lock_path).st_ino != os.fstat(lock.fileno()).st_ino:
                return
        except OSError:
            return
        if (now := mtime(BARS)) != bars_seen and now:
            bars_seen = now
            with open(BARS) as f:
                for pane, window, path in (line.split() for line in f):
                    if pane not in bars:
                        try:
                            bars[pane] = Bar(pane, window, path)
                        except (OSError, termios.error):
                            pass    # closed again already
        if (now := mtime(STATE)) != state_seen:
            state_seen, fresh = now, load()
            groups = groups if fresh is None else fresh
        ready = select.select([b.fd for b in bars.values()], [], [], 0.1)[0]
        for bar in list(bars.values()):
            try:
                if bar.fd in ready:
                    bar.read(groups)
                bar.draw(groups)
            except (OSError, termios.error):    # its pane has closed
                os.close(bar.fd)
                del bars[bar.pane]
        if bars:
            empty_since = time.monotonic()
        elif time.monotonic() - empty_since > 3:
            return


main()
