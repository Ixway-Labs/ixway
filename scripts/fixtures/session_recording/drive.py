#!/usr/bin/env python3
"""PTY driver for the session fixture recordings (stdlib only; run with `python3 -I`).

    python3 -I drive.py --session 1 --log-dir DIR [--rewind|--no-rewind]
    python3 -I drive.py --session 2 --log-dir DIR [--resume-variant b|a] [--run A|B|all]
                        [--variant-a-wait-min 35]
    python3 -I drive.py --probe --log-dir DIR        # tiny TUI probe (no session script)

It spawns bin/launch-claude under a 200x50 pseudo-terminal, reads output
continuously, strips ANSI for matching, and runs the session steps (data at the
bottom of the file; prompts are read from the record-session-*.md fenced blocks so
the two never drift). Progress is judged mainly by the capture database
(gateway_requests rows since a baseline, read-only via capture-instance.sh psql);
screen text is a hint. Permission prompts are answered with Enter, which chooses the
first, plain one-time "Yes" (never "don't ask again"). The ANTHROPIC_* environment
must already be exported (eval "$(./capture-instance.sh env | grep -E '^(export|unset)')");
no environment value or header is ever logged.
"""
import argparse
import fcntl
import os
import re
import select
import signal
import struct
import subprocess
import sys
import termios
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
LAUNCH = "/Users/Shared/ixway-recording/bin/launch-claude"
CAPTURE = os.path.join(HERE, "capture-instance.sh")
ROWS, COLS = 50, 200

ANSI_FWD = re.compile(r"\x1b\[(\d*)C")
ANSI_NL = re.compile(r"\x1b\[\d*(?:;\d*)?[ABEFHfGJ]")
ANSI_CSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
ANSI_OSC = re.compile(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)")
ANSI_OTHER = re.compile(r"\x1b[@-Z\\-_]|\x1b[()][A-Za-z0-9]")

APPROVE_RE = re.compile(
    r"(Do you want to (proceed|make this edit|create|allow|use|trust)|Do you trust|"
    r"Yes, proceed|Use this and all future MCP servers|Yes, I trust)", re.I)
BUSY_RE = re.compile(r"esc to interrupt|ctrl\+c to interrupt", re.I)
IDLE_RE = re.compile(r"\? for shortcuts|shift\+tab to cycle|mode on", re.I)
TOOL_RE = re.compile(r"[●⏺]\s*([A-Za-z][A-Za-z0-9_]*)\(")


def strip_ansi(s):
    s = ANSI_FWD.sub(lambda m: " " * int(m.group(1) or 1), s)
    s = ANSI_NL.sub("\n", s)
    s = ANSI_OSC.sub("", s)
    s = ANSI_CSI.sub("", s)
    s = ANSI_OTHER.sub("", s)
    return s.replace("\r", "")



class Screen:
    """Minimal VT100 screen model: enough for Ink's in-place redraws (cursor moves, erases)."""
    CSI = re.compile(r"\x1b\[([0-?]*)([ -/]*)([@-~])")

    def __init__(self):
        self.g = [[" "] * COLS for _ in range(ROWS)]
        self.r = self.c = 0
        self.pend = ""

    def _scroll(self):
        self.g.pop(0)
        self.g.append([" "] * COLS)

    def _down(self):
        if self.r == ROWS - 1:
            self._scroll()
        else:
            self.r += 1

    def feed(self, s):
        s = self.pend + s
        self.pend = ""
        i, n = 0, len(s)
        while i < n:
            ch = s[i]
            if ch == "\x1b":
                m = self.CSI.match(s, i)
                if m:
                    self._csi(m.group(1), m.group(3))
                    i = m.end()
                    continue
                if re.fullmatch(r"\x1b(\[[0-?]*[ -/]*)?", s[i:]) or (
                        s.startswith("\x1b]", i) and not re.search(r"\x07|\x1b\\", s[i:])):
                    self.pend = s[i:]
                    return
                if s.startswith("\x1b]", i):
                    j = i + 2
                    while j < n and s[j] != "\x07" and not s.startswith("\x1b\\", j):
                        j += 1
                    i = j + (1 if j < n and s[j] == "\x07" else 2)
                    continue
                i += 2
                continue
            i += 1
            if ch == "\r":
                self.c = 0
            elif ch == "\n":
                self._down()
            elif ch == "\b":
                self.c = max(0, self.c - 1)
            elif ch == "\t":
                self.c = min(COLS - 1, (self.c // 8 + 1) * 8)
            elif ch >= " ":
                if self.c >= COLS:
                    self.c = 0
                    self._down()
                self.g[self.r][self.c] = ch
                self.c += 1

    def _csi(self, p, f):
        if p.startswith("?") or p.startswith(">"):
            return
        a = [int(x) if x.isdigit() else 0 for x in p.split(";")] if p else []
        a0 = a[0] if a and a[0] else 1
        if f == "A":
            self.r = max(0, self.r - a0)
        elif f in "Be":
            self.r = min(ROWS - 1, self.r + a0)
        elif f in "Ca":
            self.c = min(COLS - 1, self.c + a0)
        elif f == "D":
            self.c = max(0, self.c - a0)
        elif f == "E":
            self.r, self.c = min(ROWS - 1, self.r + a0), 0
        elif f == "F":
            self.r, self.c = max(0, self.r - a0), 0
        elif f in "G`":
            self.c = min(COLS - 1, a0 - 1)
        elif f == "d":
            self.r = min(ROWS - 1, a0 - 1)
        elif f in "Hf":
            self.r = min(ROWS - 1, (a[0] or 1) - 1) if a else 0
            self.c = min(COLS - 1, (a[1] or 1) - 1) if len(a) > 1 else 0
        elif f == "K":
            mode = a[0] if a else 0
            if mode == 0:
                self.g[self.r][self.c:] = [" "] * (COLS - self.c)
            elif mode == 1:
                self.g[self.r][:self.c + 1] = [" "] * (self.c + 1)
            else:
                self.g[self.r] = [" "] * COLS
        elif f == "J":
            mode = a[0] if a else 0
            if mode == 0:
                self.g[self.r][self.c:] = [" "] * (COLS - self.c)
                for k in range(self.r + 1, ROWS):
                    self.g[k] = [" "] * COLS
            elif mode == 1:
                for k in range(self.r):
                    self.g[k] = [" "] * COLS
            else:
                self.g = [[" "] * COLS for _ in range(ROWS)]
        elif f == "X":
            self.g[self.r][self.c:self.c + a0] = [" "] * min(a0, COLS - self.c)
        elif f == "L":
            for _ in range(a0):
                self.g.insert(self.r, [" "] * COLS)
                self.g.pop()
        elif f == "M":
            for _ in range(a0):
                self.g.pop(self.r)
                self.g.append([" "] * COLS)
        elif f == "S":
            for _ in range(a0):
                self._scroll()

    def lines(self):
        return [("".join(row)).rstrip() for row in self.g]

    def text(self):
        return "\n".join(self.lines())


class Log:
    def __init__(self, path):
        self.fh = open(path, "a", buffering=1)
        self.t0 = time.time()

    def __call__(self, msg):
        line = "[%7.1fs %s] %s" % (time.time() - self.t0, time.strftime("%H:%M:%S"), msg)
        self.fh.write(line + "\n")
        print(line, flush=True)


class Capture:
    """Read-only view of gateway_requests rows newer than a baseline."""

    def __init__(self, log):
        self.log = log
        self.base = None

    def psql(self, sql):
        r = subprocess.run([CAPTURE, "psql", "-At", "-F", "|", "-c", sql], stdin=subprocess.DEVNULL,
                           capture_output=True, text=True, timeout=60)
        if r.returncode != 0:
            raise RuntimeError("psql failed: " + r.stderr.strip()[:200])
        return r.stdout.strip()

    def set_baseline(self):
        self.base = self.psql("select coalesce(max(requested_at),'epoch')::text from gateway_requests")
        self.log("capture baseline requested_at > %s" % self.base)

    def stats(self):
        out = self.psql(
            "select count(*), count(*) filter (where completed_at is null), "
            "count(*) filter (where completed_at is null and first_byte_at is not null), "
            "coalesce(string_agg(distinct status, ','),'') from gateway_requests "
            "where requested_at > '%s'" % self.base)
        total, inflight, streaming, statuses = (out.split("|") + ["", "", "", ""])[:4]
        return {"total": int(total or 0), "inflight": int(inflight or 0),
                "streaming": int(streaming or 0), "statuses": statuses}

    def table(self):
        return self.psql(
            "select to_char(requested_at,'HH24:MI:SS'), status, coalesce(http_status::text,''), "
            "coalesce(left(agent_id,6),''), stream, coalesce(requested_model,'') from gateway_requests "
            "where requested_at > '%s' order by requested_at" % self.base)


class Driver:
    def __init__(self, log, cap, args):
        self.log, self.cap, self.args = log, cap, args
        self.buf = []
        self.text = ""          # stripped text since spawn
        self.lock = threading.Lock()
        self.approved = 0
        self.tools_seen = {}
        self.proc = None
        self.fd = None
        self.mark = 0           # approval scan offset
        self.alive = False
        self.send_base = 0
        self.last_approve = 0

    # ---- process / io
    def spawn(self, argv):
        master, slave = os.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, 0, 0))
        env = dict(os.environ)
        env["TERM"] = "xterm-256color"
        env["COLUMNS"], env["LINES"] = str(COLS), str(ROWS)

        def pre():
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        argv = list(argv) + ["--permission-mode", self.args.permission_mode]
        self.log("spawn: launch-claude %s" % " ".join(argv))
        self.proc = subprocess.Popen([LAUNCH] + argv, stdin=slave, stdout=slave, stderr=slave,
                                     env=env, preexec_fn=pre, close_fds=True)
        os.close(slave)
        self.fd = master
        self.text, self.mark, self.alive = "", 0, True
        self.scr = Screen()
        threading.Thread(target=self._reader, daemon=True).start()

    def _reader(self):
        while True:
            try:
                r, _, _ = select.select([self.fd], [], [], 0.5)
                if not r:
                    if self.proc.poll() is not None:
                        break
                    continue
                data = os.read(self.fd, 65536)
            except OSError:
                break
            if not data:
                break
            raw = data.decode("utf-8", "replace")
            with self.lock:
                self.text += strip_ansi(raw)
                self.scr.feed(raw)
        self.alive = False

    def send(self, s):
        os.write(self.fd, s.encode())

    def norm_tail(self, n=2500):
        with self.lock:
            t = self.text[-n:]
        return re.sub(r"[ \t]+", " ", t)

    def screen_text(self):
        with self.lock:
            return self.scr.text()

    def tail_lines(self, n=30):
        lines = [l for l in self.screen_text().split("\n") if l.strip()]
        return "\n".join("    | " + l[:COLS] for l in lines[-n:])

    def checkpoint(self, label):
        try:
            st = self.cap.stats()
        except Exception as e:  # keep driving; DB is a signal, not a hard dependency
            st = {"err": str(e)}
        self.log("CHECKPOINT %s db=%s approvals=%d\n%s" % (label, st, self.approved, self.tail_lines()))

    # ---- approvals / hints
    def scan(self):
        """Auto-approve permission prompts (Enter = first option = plain one-time Yes)."""
        with self.lock:
            fresh = self.text[self.mark:]
            self.mark = len(self.text)
        for m in TOOL_RE.finditer(fresh):
            self.tools_seen[m.group(1)] = self.tools_seen.get(m.group(1), 0) + 1
        if time.time() - self.last_approve < 3:
            return False
        scr = re.sub(r"\s+", " ", self.screen_text())
        m = APPROVE_RE.search(scr)
        if m and re.search(r"1\. ?Yes", scr[m.start():]):
            snippet = scr[m.start():][:360]
            time.sleep(0.6)
            self.send("\r")
            self.approved += 1
            self.last_approve = time.time()
            self.log("approve #%d (Enter on first option): %s" % (self.approved, snippet))
            return True
        return False

    def busy(self):
        """Working hint is newer than the last idle footer marker (frames are re-drawn in place)."""
        return bool(BUSY_RE.search(self.screen_text()))

    # ---- step primitives
    def sleep(self, secs):
        end = time.time() + secs
        while time.time() < end and self.alive:
            self.scan()
            time.sleep(0.5)

    def wait_text(self, pattern, timeout=120):
        rx = re.compile(pattern, re.I)
        start = len(self.text)
        end = time.time() + timeout
        while time.time() < end:
            self.scan()
            if rx.search(re.sub(r"\s+", " ", self.screen_text())):
                return True
            time.sleep(0.5)
        self.log("TIMEOUT waiting for text /%s/" % pattern)
        return False

    def wait_idle(self, min_new=1, quiet=10, timeout=600, label=""):
        """Done when >= min_new new rows exist, none in flight, no new row for `quiet` s,
        and the screen no longer shows the working hint."""
        t0 = time.time()
        base_total = self.send_base
        last_change, last_total = time.time(), base_total
        while time.time() - t0 < timeout:
            self.scan()
            time.sleep(1.5)
            if not self.alive:
                self.log("process exited while waiting (%s)" % label)
                return False
            st = self.cap.stats()
            if st["total"] != last_total or st["inflight"]:
                last_total, last_change = st["total"], time.time()
            if int(time.time() - t0) % 30 == 0:
                self.log("  waiting %s: db=%s busy_hint=%s quiet=%.0fs" % (
                    label, st, self.busy(), time.time() - last_change))
            quiet_for = time.time() - last_change
            if (st["total"] - base_total >= min_new and not st["inflight"]
                    and quiet_for >= quiet and (not self.busy() or quiet_for >= 45)):
                self.log("idle after %.0fs: db total=%d (+%d) statuses=%s %s" % (
                    time.time() - t0, st["total"], st["total"] - base_total, st["statuses"], label))
                return True
        self.log("TIMEOUT wait_idle %s" % label)
        self.checkpoint("timeout " + label)
        return False

    def wait_stream_text(self, anchor, min_lines, timeout=120):
        """Rows are written to the capture DB only when a request completes, so a stream in
        progress is invisible there; use the screen: N text lines below the echoed prompt."""
        end = time.time() + timeout
        while time.time() < end:
            self.scan()
            lines = self.screen_text().split("\n")
            idx = [k for k, l in enumerate(lines) if anchor in l]
            if idx:
                below = [l for l in lines[idx[-1] + 1:] if l.strip() and "\u2500" not in l]
                marks = [k for k, l in enumerate(below) if l.lstrip().startswith("\u23fa")]
                if marks and len(below) - marks[0] >= min_lines:
                    return True
            time.sleep(0.4)
        return False

    def type_text(self, s):
        for ch in s:
            self.send(ch)
            time.sleep(0.01)

    def paste(self, s):
        self.send("\x1b[200~" + s + "\x1b[201~")

    def exit_cli(self):
        self.send("\x1b")
        time.sleep(0.5)
        self.send("\x15")  # Ctrl-U: clear any leftover input so "/exit" is not appended to it
        time.sleep(0.3)
        self.type_text("/exit")
        time.sleep(0.8)
        self.send("\r")
        for _ in range(40):
            if self.proc.poll() is not None:
                break
            time.sleep(0.5)
        if self.proc.poll() is None:
            self.log("process did not exit; SIGTERM")
            os.killpg(self.proc.pid, signal.SIGTERM)
            time.sleep(2)
        self.alive = False
        self.log("process exit code %s" % self.proc.poll())

    # ---- step runner
    def run(self, steps):
        for step in steps:
            kind, arg = step[0], (step[1] if len(step) > 1 else None)
            if kind in ("type", "paste_send", "type_paste_send", "slash", "rewind_resend", "exit"):
                self.send_base = self.cap.stats()["total"]
            self.log("STEP %s %s" % (kind, (arg if isinstance(arg, (int, float)) else repr(arg)[:70])))
            if kind == "wait":
                self.sleep(arg)
            elif kind == "type":
                self.type_text(arg)
                time.sleep(0.5)
                self.send("\r")
            elif kind == "paste_send":
                self.paste(arg)
                time.sleep(1.5)
                self.send("\r")
            elif kind == "type_paste_send":
                self.type_text(arg[0])
                self.type_text(" ")
                self.paste(arg[1])
                time.sleep(1.5)
                self.send("\r")
            elif kind == "raw":
                self.type_text(arg)
            elif kind == "esc":
                self.send("\x1b")
            elif kind == "slash":
                self.type_text(arg)
                time.sleep(1.0)
                self.send("\r")
            elif kind == "wait_text":
                self.wait_text(arg)
            elif kind == "idle":
                self.wait_idle(min_new=step[2] if len(step) > 2 else 1, label=step[3] if len(step) > 3 else "")
            elif kind == "checkpoint":
                self.checkpoint(arg)
            elif kind == "cancel_stream":
                ok = self.wait_stream_text("I would like a long", 5)
                self.log("response text streaming on screen=%s; pressing Esc after %ss" % (ok, arg))
                self.sleep(arg)
                self.send("\x1b")
                time.sleep(2)
            elif kind == "rewind_resend":
                self.rewind_resend(arg)
            elif kind == "exit":
                self.exit_cli()
            else:
                raise SystemExit("unknown step " + kind)

    def rewind_resend(self, p3):
        """Quick Esc Esc opens the Rewind list (verified in the probe); pick the last user
        message, choose restore-conversation-only, resend. Falls back to re-sending P3."""
        self.send("\x1b")
        time.sleep(0.15)
        self.send("\x1b")
        time.sleep(2)
        self.checkpoint("after Esc Esc (rewind list?)")
        if self.args.rewind and re.search(r"Rewind", self.screen_text()):
            self.send("\x1b[A")      # Up: from "(current)" to the previous user message (P3)
            time.sleep(0.7)
            self.checkpoint("rewind list after Up (P3 selected?)")
            self.send("\r")
            time.sleep(1.5)
            self.checkpoint("rewind options")
            # "1. Restore conversation" is the highlighted default (verified in the probe/dry run)
            self.send("\r")
            time.sleep(2.5)
            self.checkpoint("after restore")
            scr = self.screen_text()
            if re.search(r"\u276f ?(I would like a long|\[Pasted)", scr):
                self.send("\r")
                self.log("rewind path: restored P3 resent with Enter")
                return
            self.log("P3 not visible in the input box after restore; falling back to paste")
        else:
            self.log("rewind list not detected (or --no-rewind); fallback: re-send P3 directly")
        self.send("\x1b")
        time.sleep(1)
        self.send("\x15")  # clear any restored/partial input first
        time.sleep(0.3)
        self.paste(p3)
        time.sleep(1.5)
        self.send("\r")


# ----------------------------------------------------------------------- data

def md_blocks(name):
    txt = open(os.path.join(HERE, name)).read()
    return re.findall(r"```\n(.*?)\n```", txt, re.S)


def pick(blocks, start):
    for b in blocks:
        if b.startswith(start):
            return b
    raise SystemExit("prompt starting %r not found in the record script" % start)


def session1_steps(rewind):
    b = md_blocks("record-session-1.md")
    p1, p2 = pick(b, "Please do a read-only survey"), pick(b, "Now summarize")
    p3, p4 = pick(b, "I would like a long"), pick(b, "In one short paragraph")
    return [
        ("wait", 22), ("checkpoint", "after quota-probe wait"),
        ("paste_send", p1), ("idle", None, 3, "P1 (opener + subagent chain)"),
        ("checkpoint", "P1 done"),
        ("type", p2), ("idle", None, 1, "P2"),
        ("paste_send", p3), ("cancel_stream", 4), ("checkpoint", "after cancel"),
        ("rewind_resend", p3), ("idle", None, 1, "P3 resent to completion"),
        ("checkpoint", "P3 done"),
        ("type", p4), ("idle", None, 1, "P4"),
        ("slash", "/compact"), ("idle", None, 1, "compaction"),
        ("checkpoint", "compaction done"),
        ("wait", 65), ("checkpoint", "60 s after compaction (count_tokens?)"),
        ("exit",),
    ]


def session2_steps(which, a_wait_min):
    b = md_blocks("record-session-2.md")
    hdr = pick(b, "Below is a shared reference text")
    opener = open("/Users/Shared/ixway-recording/work/catalogue-guides/paste-opener.txt").read()
    bash = {n: pick([x for x in b if "cat docs/%s" % n in x], "Using only the Bash tool") for n in
            ["guide-1.txt", "guide-2.txt", "guide-3.txt", "motd.txt", "guide-4.txt", "guide-5.txt"]}
    run_a = [
        ("wait", 22), ("checkpoint", "after quota-probe wait"),
        ("type_paste_send", (hdr, opener)), ("idle", None, 2, "P1 25KB opener"),
        ("type", bash["guide-1.txt"]), ("idle", None, 1, "P2"),
        ("type", bash["guide-2.txt"]), ("idle", None, 1, "P3"),
        ("type", bash["guide-3.txt"]), ("idle", None, 1, "P4"),
        ("type", bash["motd.txt"]), ("idle", None, 1, "P5"),
        ("checkpoint", "run A done"), ("exit",),
    ]
    run_b = [
        ("wait", 22), ("checkpoint", "after resume + quota-probe wait"),
        ("type", bash["guide-4.txt"]), ("idle", None, 1, "P6"),
        ("type", bash["guide-5.txt"]), ("idle", None, 1, "P7"),
        ("checkpoint", "run B done"), ("exit",),
    ]
    return run_a, run_b


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--session", choices=["1", "2"])
    ap.add_argument("--probe", action="store_true", help="tiny TUI probe, no session script")
    ap.add_argument("--probe-oneshot", action="store_true",
                    help="permission-prompt probe: two non-read-only Bash commands, then /compact")
    ap.add_argument("--log-dir", required=True)
    ap.add_argument("--rewind", dest="rewind", action="store_true", default=True)
    ap.add_argument("--no-rewind", dest="rewind", action="store_false",
                    help="session 1: skip the rewind UI and just re-send P3")
    ap.add_argument("--resume-variant", choices=["a", "b"], default="b",
                    help="session 2: a = idle gap, b = --mcp-alt --continue (default)")
    ap.add_argument("--variant-a-wait-min", type=int, default=35)
    ap.add_argument("--permission-mode", default="default",
                    help="passed to claude; default 'default' (the clean HOME's settings.json says auto)")
    ap.add_argument("--run", choices=["A", "B", "all"], default="all", help="session 2 runs")
    args = ap.parse_args()
    if not args.session and not args.probe and not args.probe_oneshot:
        ap.error("--session or --probe required")

    os.makedirs(args.log_dir, exist_ok=True)
    name = "probe" if args.probe else "session%s" % args.session
    log = Log(os.path.join(args.log_dir, "%s-%s.log" % (name, time.strftime("%H%M%S"))))
    if not os.environ.get("ANTHROPIC_BASE_URL"):
        raise SystemExit("export the capture env first (capture-instance.sh env)")
    cap = Capture(log)
    cap.set_baseline()
    t_start = time.time()
    drv = Driver(log, cap, args)

    if args.probe_oneshot:
        drv.spawn(["catalogue-notes"])
        drv.run([("wait", 22), ("checkpoint", "launched"),
                 ("type", "Use the Bash tool, and no other tool, to run exactly: python3 -c \"open('scratch-probe.txt','w').write('x')\""),
                 ("wait", 4), ("checkpoint", "after first prompt"), ("idle", None, 1, "write"), ("wait", 4),
                 ("type", "Now use the Bash tool to run exactly: git add scratch-probe.txt"),
                 ("wait", 4), ("checkpoint", "after second prompt"), ("idle", None, 1, "git add"), ("wait", 4),
                 ("checkpoint", "before compact"),
                 ("slash", "/compact"), ("idle", None, 1, "compaction"), ("wait", 100),
                 ("checkpoint", "100 s after compaction"), ("exit",)])
    elif args.probe:
        drv.spawn(["catalogue-notes"])
        drv.run([("wait", 20), ("checkpoint", "launched"),
                 ("type", "Reply with the single word ok."), ("idle", None, 1, "probe prompt"),
                 ("esc",), ("wait", 0.15), ("esc",), ("wait", 2),
                 ("checkpoint", "after quick Esc Esc on empty input (rewind list?)"),
                 ("esc",), ("wait", 1),
                 ("raw", "/rewind"), ("wait", 1.5), ("raw", "\r"), ("wait", 2),
                 ("checkpoint", "after /rewind Enter"), ("raw", "\r"), ("wait", 2),
                 ("checkpoint", "after Enter on message"), ("esc",), ("wait", 1), ("esc",), ("wait", 1), ("exit",)])
    elif args.session == "1":
        drv.spawn(["catalogue-notes"])
        drv.run(session1_steps(args.rewind))
    else:
        run_a, run_b = session2_steps(args.run, args.variant_a_wait_min)
        if args.run in ("A", "all"):
            drv.spawn(["catalogue-guides"])
            drv.run(run_a)
        if args.run in ("B", "all"):
            if args.resume_variant == "a":
                log("variant (a): idle %d min" % args.variant_a_wait_min)
                time.sleep(args.variant_a_wait_min * 60)
                drv.spawn(["catalogue-guides", "--continue"])
            else:
                drv.spawn(["catalogue-guides", "--mcp-alt", "--continue"])
            drv.run(run_b)

    log("TOOLS SEEN ON SCREEN (header counts): %s" % drv.tools_seen)
    log("permission approvals sent: %d" % drv.approved)
    log("capture rows since baseline:\n" + cap.table())
    log("elapsed %.0f s (%.1f min)" % (time.time() - t_start, (time.time() - t_start) / 60))


if __name__ == "__main__":
    main()
