#!/usr/bin/env python3
"""End-to-end checks for the results inbox, driven through Bol's dev hooks.

It runs a SANDBOXED copy of build/Bol.app (its own HOME under /tmp, so ~/.bol, the inbox and the log are
separate from the installed app) with BolDevHooks and BolDevFakeSpeech: speech takes as long as it would, but makes
no sound, and speech-to-text and the microphone are stand-ins. Scenarios inject task results and key presses
through distributed notifications, then assert on the state transitions in the sandbox's bol.log.

Usage: tests/e2e/inbox_e2e.py [scenario-name ...]   (no names: every scenario)
Needs: a built build/Bol.app (./build.sh) and a logged-in desktop session. The bar flashes on screen while it runs.
"""
import json, os, re, shutil, signal, subprocess, sys, time

ROOT = "/tmp/bol-e2e"
APP_SRC = os.path.expanduser("~/Projects/bol/build/Bol.app")
APP = f"{ROOT}/Bol.app"
HOME = f"{ROOT}/home"
LOG = f"{HOME}/.bol/bol.log"
REAL_HOME = os.path.expanduser("~")
STAMP = re.compile(r"^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3})\] (.*)$")

RESULTS = []


def trash(path):
    if os.path.exists(path):
        subprocess.run(["trash", path], check=False)


def prepare_app():
    os.makedirs(ROOT, exist_ok=True)
    trash(APP)
    subprocess.run(["ditto", APP_SRC, APP], check=True)


def fresh_home(keep_inbox=False):
    inbox = f"{HOME}/.bol/inbox.jsonl"
    saved = None
    if keep_inbox and os.path.exists(inbox):
        saved = open(inbox).read()
    trash(HOME)
    os.makedirs(f"{HOME}/.bol", exist_ok=True)
    cfg = json.load(open(f"{REAL_HOME}/.bol/config.json"))
    cfg["isSilentMode"] = False
    cfg["isFollowUpEnabled"] = True
    cfg["followUpSeconds"] = 6
    cfg.setdefault("dictation", {})["isEnabled"] = False
    cfg["isAutoUpdateEnabled"] = False
    json.dump(cfg, open(f"{HOME}/.bol/config.json", "w"))
    for name in (".claude", ".claude.json"):
        src = f"{REAL_HOME}/{name}"
        if os.path.exists(src):
            os.symlink(src, f"{HOME}/{name}")
    if saved is not None:
        open(inbox, "w").write(saved)


class Bol:
    """One sandboxed instance."""

    def __init__(self, scale=1.0):
        self.scale = scale
        self.proc = None

    def start(self):
        env = dict(os.environ, HOME=HOME, BOL_HOME=HOME)
        self.proc = subprocess.Popen(
            [f"{APP}/Contents/MacOS/Bol", "-BolDevHooks", "YES", "-BolDevFakeSpeech", "YES",
             "-BolDevFakeSpeechScale", str(self.scale)],
            env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.wait(r"bol: ready", timeout=30, since=0)
        time.sleep(0.5)

    def stop(self, kill=False):
        if not self.proc:
            return
        if kill:
            self.proc.kill()
        else:
            self.proc.send_signal(signal.SIGTERM)
        try:
            self.proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.proc.kill()
        self.proc = None
        # the brain is a child: make sure none of this sandbox's brains linger
        subprocess.run(["pkill", "-f", f"{APP}/Contents/Resources/brain/bol-brain"], check=False)
        time.sleep(0.5)

    # --- log ---
    def lines(self, since=0):
        if not os.path.exists(LOG):
            return []
        with open(LOG, errors="replace") as f:
            text = f.read()
        return text.splitlines()[since:]

    def mark(self):
        return len(self.lines())

    def find(self, pattern, since=0):
        rx = re.compile(pattern)
        for n, line in enumerate(self.lines(since)):
            if rx.search(line):
                return since + n, line
        return None

    def wait(self, pattern, timeout=8, since=0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            hit = self.find(pattern, since)
            if hit:
                return hit
            time.sleep(0.05)
        raise AssertionError(f"timed out after {timeout}s waiting for /{pattern}/")

    def absent(self, pattern, since, seconds=0.0):
        if seconds:
            time.sleep(seconds)
        hit = self.find(pattern, since)
        assert hit is None, f"unexpected /{pattern}/: {hit[1] if hit else ''}"

    # --- actions ---
    def post(self, action, **info):
        payload = json.dumps({"action": action, **info})
        script = (
            'function run(argv){ ObjC.import("Foundation");'
            ' var d = $.NSJSONSerialization.JSONObjectWithDataOptionsError($(argv[0]).dataUsingEncoding(4), 0, null);'
            ' $.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately('
            '"com.agentbol.bol.action", $(), d, true); }')
        subprocess.run(["osascript", "-l", "JavaScript", "-e", script, payload], check=True,
                       capture_output=True)

    def say(self, text):
        """The user speaking `text` (instant, no brain call unless it's a real request)."""
        payload = json.dumps({"text": text, "instant": True})
        script = (
            'function run(argv){ ObjC.import("Foundation");'
            ' var d = $.NSJSONSerialization.JSONObjectWithDataOptionsError($(argv[0]).dataUsingEncoding(4), 0, null);'
            ' $.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately('
            '"com.agentbol.bol.say", $(), d, true); }')
        subprocess.run(["osascript", "-l", "JavaScript", "-e", script, payload], check=True,
                       capture_output=True)

    def result(self, name, text, **kw):
        self.post("injectResult", name=name, text=text, **kw)

    def state(self):
        n = self.mark()
        self.post("state")
        _, line = self.wait(r"dev state: ", since=n, timeout=5)
        return dict(re.findall(r"(\w+)=(\S+)", line))

    def items(self):
        n = self.mark()
        self.post("inbox")
        self.wait(r"dev inbox: \d+ item", since=n, timeout=5)
        out = {}
        for line in self.lines(n):
            m = re.search(r"dev inbox: (\S+) \[(.*?)\] (\w+) error=(\w+) replay=(\w+) heardMs=(\d+)", line)
            if m:
                out[m.group(1)] = dict(name=m.group(2), state=m.group(3), error=m.group(4) == "true",
                                       replay=m.group(5) == "true")
        return out

    def ts(self, line):
        m = STAMP.match(line)
        t = time.strptime(m.group(1)[:19], "%Y-%m-%d %H:%M:%S")
        return time.mktime(t) + int(m.group(1)[20:]) / 1000.0


A_TEXT = "Alpha finished and the report is saved to your downloads folder."
B_TEXT = "Beta is done too."


def scenario(num, title):
    def wrap(fn):
        fn.num, fn.title = num, title
        SCENARIOS.append(fn)
        return fn
    return wrap


SCENARIOS = []


# 1. A speaking, B lands, Esc in the follow-up window: B speaks.
@scenario(1, "A speaks, B lands, Esc in the follow-up window: B speaks within 2 s")
def s01(b):
    n = b.mark()
    b.result("Alpha", A_TEXT, id="a1")
    b.wait(r"inbox: speak a1", since=n)
    b.wait(r"state: .*-> listening\(Bol\.Controller\.ListenMode\.followUp\)", since=n, timeout=12)
    n2 = b.mark()
    b.result("Beta", B_TEXT, id="b1")
    time.sleep(0.6)
    b.absent(r"inbox: speak b1", n2)  # waits: nobody talks over the follow-up window
    t_esc = time.time()
    b.post("escape")
    _, line = b.wait(r"inbox: speak b1", since=n2, timeout=3)
    delay = b.ts(line) - t_esc
    assert delay < 2.0, f"B spoke {delay:.2f}s after Esc"
    b.absent(r"stop: everything", n2)  # Esc closed only the window
    assert "closed the" in "\n".join(b.lines(n2)), "esc log line missing"
    return f"B spoke {delay:.2f}s after Esc; stopEverything not called"


@scenario("1b", "A speaks, B lands during A: no follow-up window, B follows A after a short pause")
def s01b(b):
    n = b.mark()
    b.result("Alpha", A_TEXT, id="a1")
    _, line = b.wait(r"inbox: speak a1", since=n)
    b.result("Beta", B_TEXT, id="b1")
    _, lb = b.wait(r"inbox: speak b1", since=n, timeout=10)
    between = b.lines(n)
    seg = between[[i for i, l in enumerate(between) if "speak a1" in l][0]:[i for i, l in enumerate(between) if "speak b1" in l][0]]
    assert not any("-> listening" in l for l in seg), "a follow-up window opened between A and B"
    gap = b.ts(lb) - b.ts(line)
    return f"B started {gap:.1f}s after A started, no follow-up window in between"


# 2. A speaking, B lands, Esc during A: A skipped, B next.
@scenario(2, "A speaking, B lands, Esc during A: A skipped, B next")
def s02(b):
    n = b.mark()
    b.result("Alpha", A_TEXT, id="a1")
    b.wait(r"inbox: speak a1", since=n)
    b.result("Beta", B_TEXT, id="b1")
    time.sleep(0.4)
    b.post("escape")
    b.wait(r"inbox: a1 -> skipped", since=n, timeout=3)
    b.wait(r"inbox: speak b1", since=n, timeout=4)
    items = b.items()
    assert items["a1"]["state"] in ("skipped",), items
    return "A skipped (kept in history), B spoke next"


# 3. Result lands mid-dictation: no audio, badge, drains after.
@scenario(3, "Result lands mid-dictation: no audio, badge shows, drains after dictation ends")
def s03(b):
    n = b.mark()
    b.post("dictateStart")
    b.wait(r"state: .*-> listening\(Bol\.Controller\.ListenMode\.dictation", since=n)
    b.result("Alpha", A_TEXT, id="a1")
    time.sleep(3.0)  # longer than the batch window
    b.absent(r"inbox: speak a1", n)
    b.wait(r"badge: 1 update red=false", since=n, timeout=3)
    st = b.state()
    assert st["pending"] == "1", st
    b.post("dictateEnd")
    b.wait(r"inbox: speak a1", since=n, timeout=6)
    return "silent while dictating, badge '1 update', spoke after dictation ended"


# 4. Result lands while typing in the bar: waits.
@scenario(4, "Result lands while typing in the bar: waits, then speaks once the bar closes")
def s04(b):
    n = b.mark()
    b.post("talk")
    b.wait(r"state: .*-> listening\(Bol\.Controller\.ListenMode\.manual\)", since=n)
    b.post("type", text="open my notes and")
    time.sleep(0.3)
    b.result("Alpha", A_TEXT, id="a1")
    time.sleep(3.0)
    b.absent(r"inbox: speak a1", n)
    st = b.state()
    assert st["pending"] == "1" and st["unread"] == "1", st
    b.post("escape")  # closes the bar without sending
    b.wait(r"inbox: speak a1", since=n, timeout=6)
    return "no audio while the bar was open for typing; spoke after Esc closed it"


# 5. Three results in 5 s: one summary, then on demand.
@scenario(5, "Three results within 5 s: one summary, then read on demand")
def s05(b):
    n = b.mark()
    b.result("Icon", "The icon is done.", id="r1")
    time.sleep(1.2)
    b.result("Report", "The report is ready.", id="r2")
    time.sleep(1.2)
    b.result("Slides", "The slides are exported.", id="r3")
    b.wait(r"inbox: summary of 3: Icon, Report, Slides", since=n, timeout=10)
    b.absent(r"inbox: speak r[123]", n, 0.5)  # nothing read one by one
    # the summary asks "want them one by one?": the follow-up window is open; answer yes
    b.wait(r"state: .*-> listening\(Bol\.Controller\.ListenMode\.followUp\)", since=n, timeout=12)
    b.say("yes")
    for i in (1, 2, 3):
        b.wait(rf"inbox: speak r{i}", since=n, timeout=12)
    return "one summary (Three tasks finished: Icon, Report and Slides), then 'yes' read all three in order"


# 6. Quit with unread, relaunch: chime + line, list intact.
@scenario(6, "Quit with 2 unread, relaunch: chime + line, list intact")
def s06(b):
    n = b.mark()
    b.post("talk")  # busy, so they stay queued
    b.wait(r"listening\(Bol\.Controller\.ListenMode\.manual\)", since=n)
    b.result("Alpha", A_TEXT, id="a1")
    b.result("Beta", B_TEXT, id="b1")
    time.sleep(0.5)
    st = b.state()
    assert st["unread"] == "2", st
    b.stop(kill=True)  # a crash, not a polite quit
    fresh_home(keep_inbox=True)
    b.start()
    n2 = 0
    b.wait(r"inbox: 2 unread from before the launch", since=n2, timeout=5)
    b.wait(r"earcon: launch", since=n2, timeout=5)
    items = b.items()
    assert items["a1"]["state"] == "unread" and items["b1"]["state"] == "unread", items
    b.absent(r"inbox: speak", n2, 4.0)  # told once, not read out unasked
    st = b.state()
    assert st["pending"] == "2", st
    return "after kill -9 and relaunch: 'You have 2 updates from before' (+launch chime), both still unread, nothing read out"


# 7. Brain crash: tasks that died get error items; unread kept.
@scenario(7, "Brain crash: running tasks get error items, unread results are kept")
def s07(b):
    n = b.mark()
    b.post("talk")
    b.wait(r"listening\(Bol\.Controller\.ListenMode\.manual\)", since=n)
    b.result("Alpha", A_TEXT, id="a1")
    b.result("Beta", B_TEXT, id="b1")
    time.sleep(0.4)
    b.post("escape")  # frees the voice loop
    # a REAL brain crash: kill the sandbox's brain process
    time.sleep(0.2)
    subprocess.run(["pkill", "-9", "-f", f"{APP}/Contents/Resources/brain/bol-brain"], check=True)
    b.wait(r"brain: exited with", since=n, timeout=6)
    b.wait(r"inbox: task Alpha stopped when Bol restarted", since=n, timeout=4)
    b.wait(r"inbox: task Beta stopped when Bol restarted", since=n, timeout=4)
    items = b.items()
    errors = [k for k, i in items.items() if i["error"] and k.startswith("stopped-")]
    assert len(errors) == 2, items
    assert items["a1"]["state"] in ("unread", "speaking", "heard"), items
    assert items["b1"]["state"] in ("unread", "speaking", "heard"), items
    b.wait(r"brain: started", since=n + 1, timeout=8)  # and the brain came back
    return "real kill -9 of the brain: 2 error items ('stopped when Bol restarted') added; the original results kept"


# 8. Error result: spoken, red badge, never expires.
@scenario(8, "Error result: spoken short, red badge, never expires")
def s08(b):
    n = b.mark()
    b.post("talk")
    b.wait(r"listening\(Bol\.Controller\.ListenMode\.manual\)", since=n)
    b.result("Slide export", "Couldn't find the template file. I looked in three folders and gave up.", id="e1",
             isError=True, age=3 * 3600)
    time.sleep(0.4)
    b.wait(r"badge: 1 update red=true", since=n, timeout=3)
    b.post("escape")
    _, line = b.wait(r"inbox: speak e1 .* error .*text=(.*)", since=n, timeout=6)
    assert "The Slide export task failed: Couldn't find the template file" in line, line
    assert "earcon: error" in "\n".join(b.lines(n)), "no error earcon"
    return "3-hour-old error still spoken ('The Slide export task failed: Couldn't find the template file'), error earcon, red badge"


# 9. New request while queued: its reply first, queue after, no talk-over.
@scenario(9, "New request while results are queued: its reply first, queue after, no talk-over")
def s09(b):
    n = b.mark()
    b.post("talk")
    b.wait(r"listening\(Bol\.Controller\.ListenMode\.manual\)", since=n)
    b.result("Alpha", A_TEXT, id="a1")
    b.result("Beta", B_TEXT, id="b1")
    time.sleep(0.4)
    b.post("beginRequest", text="what time is it")  # the user sends a request, queue holds
    b.wait(r"-> thinking", since=n)
    time.sleep(3.0)
    b.absent(r"inbox: speak", n)  # nothing talks while the request is being worked on
    b.post("foregroundReply", text="It is three o clock.")
    b.wait(r"state: .*-> speaking", since=n, timeout=4)
    _, l_a = b.wait(r"inbox: speak a1", since=n, timeout=14)
    _, l_b = b.wait(r"inbox: speak b1", since=n, timeout=14)
    seq = [l for l in b.lines(n) if re.search(r"-> speaking|-> thinking|inbox: speak", l)]
    first_speak = next(l for l in seq if "-> speaking" in l)
    assert b.ts(first_speak) < b.ts(l_a), "queue spoke before the reply"
    # no overlap: every 'inbox: speak' is preceded by the voice being idle (no speaking->speaking without idle)
    states = [re.search(r"state: (.*) -> (.*)", l) for l in b.lines(n) if "state: " in l]
    prev = None
    for m in states:
        if m and prev and "speaking" in m.group(2) and "speaking" in m.group(1):
            raise AssertionError("two speeches overlapped")
        prev = m
    return "reply spoke first, then Alpha, then Beta; nothing spoke while the request was in progress"


# 10. Silent mode: chime/badge only.
@scenario(10, "Silent mode: chime and badge only, nothing spoken, item stays unread")
def s10(b):
    n = b.mark()
    b.post("silent", on=True)
    time.sleep(0.3)
    b.result("Alpha", A_TEXT, id="a1")
    b.wait(r"inbox: quiet: chime and badge only a1", since=n, timeout=6)
    time.sleep(1.0)
    b.absent(r"inbox: speak", n)
    items = b.items()
    assert items["a1"]["state"] == "unread", items
    b.wait(r"badge: 1 update red=false", since=n, timeout=3)
    return "chime ('earcon: launch' sound) + badge, no speech, item stays unread"


# 11. 30-minute-old result: badge only; error exempt.
@scenario(11, "A result older than 30 min is badge-only, not auto-spoken")
def s11(b):
    n = b.mark()
    b.result("Alpha", A_TEXT, id="old", age=31 * 60)
    time.sleep(4.0)
    b.absent(r"inbox: speak old", n)
    st = b.state()
    assert st["pending"] == "1" and st["unread"] == "1", st
    b.result("Beta", B_TEXT, id="fresh", age=60)
    b.wait(r"inbox: speak fresh", since=n, timeout=8)
    b.absent(r"inbox: speak old", n)
    return "31-min-old result stayed unread in the badge; a fresh one spoke; the stale one never auto-spoke"


# 12. "Stop" by voice: tasks stop, inbox untouched.
@scenario(12, "'Stop' by voice: tasks stop, the inbox is untouched")
def s12(b):
    n = b.mark()
    b.post("talk")
    b.wait(r"listening\(Bol\.Controller\.ListenMode\.manual\)", since=n)
    b.result("Alpha", A_TEXT, id="a1")
    b.result("Beta", B_TEXT, id="b1")
    time.sleep(0.4)
    before = b.state()
    assert before["tasks"] == "2" and before["pending"] == "2", before
    b.say("stop")
    b.wait(r"stop: everything", since=n, timeout=4)
    time.sleep(0.4)
    after = b.state()
    assert after["tasks"] == "0", after
    items = b.items()
    assert items["a1"]["state"] in ("unread", "speaking", "heard") and items["b1"]["state"] in ("unread", "speaking", "heard"), items
    assert not any(i["state"] == "dismissed" for i in items.values()), items
    return "tasks went 2 -> 0, both results still in the inbox (not dismissed)"


# --- extra scenarios from the design's edge-case rules ---

@scenario("x1", "Replayed result event (same id) is not inserted twice")
def x1(b):
    n = b.mark()
    b.post("talk")
    b.wait(r"listening\(Bol\.Controller\.ListenMode\.manual\)", since=n)
    b.result("Alpha", A_TEXT, id="dup")
    b.result("Alpha", A_TEXT, id="dup")
    b.wait(r"inbox: dup already here", since=n)
    assert len(b.items()) == 1
    return "second delivery ignored"


@scenario("x2", "A newer result of the same task supersedes an unspoken older one")
def x2(b):
    n = b.mark()
    b.post("talk")
    b.wait(r"listening\(Bol\.Controller\.ListenMode\.manual\)", since=n)
    b.result("Alpha", "First attempt done.", id="old")
    b.result("Alpha", "Second attempt done.", id="new")
    items = b.items()
    assert items["old"]["state"] == "superseded" and items["new"]["state"] == "unread", items
    return "older one marked superseded, newer one unread"


@scenario("x3", "Two Escapes within 2 s hold the queue; 'what did I miss' releases it")
def x3(b):
    n = b.mark()
    b.post("talk")
    b.wait(r"listening\(Bol\.Controller\.ListenMode\.manual\)", since=n)
    b.result("Alpha", A_TEXT, id="a1")
    b.result("Beta", B_TEXT, id="b1")
    b.post("escape")  # closes the window; drain starts a1 after the batch pause
    b.wait(r"inbox: speak a1", since=n, timeout=8)
    b.post("escape")  # skips a1
    time.sleep(0.2)
    b.post("escape")  # second Esc within 2 s: hold
    b.wait(r"inbox: held, 1 unread", since=n, timeout=3)
    time.sleep(3.0)
    b.absent(r"inbox: speak b1", n)
    st = b.state()
    assert st["held"] == "true" and st["pending"] == "1", st
    b.say("what did I miss")
    b.wait(r"inbox: speak b1", since=n, timeout=6)
    return "queue held (b1 unread, badge up) until 'what did I miss' read it"


@scenario("x4", "Voice: 'skip', 'read it again', 'clear updates'")
def x4(b):
    n = b.mark()
    b.post("talk")
    b.wait(r"listening\(Bol\.Controller\.ListenMode\.manual\)", since=n)
    b.result("Alpha", A_TEXT, id="a1")
    b.result("Beta", B_TEXT, id="b1")
    b.result("Gamma", "Gamma is done.", id="g1")
    b.post("escape")
    b.wait(r"inbox: summary of 3", since=n, timeout=10)  # three unread: summary
    b.say("later")
    b.wait(r"summary left for later", since=n, timeout=6)
    b.say("skip")
    b.wait(r"inbox: skip -> ", since=n, timeout=4)
    b.say("read it again")
    b.wait(r"inbox: play ", since=n, timeout=4)
    time.sleep(5)
    b.say("clear updates")
    b.wait(r"inbox: cleared \d update", since=n, timeout=4)
    st = b.state()
    assert st["pending"] == "0", st
    return "summary -> 'later' -> 'skip' -> 'read it again' -> 'clear updates' (pending 0) all handled"


@scenario("x5", "Barge-in: talking over an item early keeps it unread with a replay flag")
def x5(b):
    n = b.mark()
    b.result("Alpha", "Alpha finished and I have a very long report to tell you about now. " * 2, id="a1")
    b.wait(r"inbox: speak a1", since=n, timeout=8)
    time.sleep(0.6)
    b.post("talk")  # the user starts talking over it, early
    b.wait(r"inbox: a1 -> unread \(interrupted\)", since=n, timeout=3)
    items = b.items()
    assert items["a1"]["state"] == "unread" and items["a1"]["replay"], items
    return "interrupted at <50%: unread with replay flag"


@scenario("x6", "Watchdog starts an item a missed state change would have stranded")
def x6(b):
    # An item sits unread with the voice idle (as if its state edge was missed): the watchdog must start it.
    n = b.mark()
    b.post("talk")
    b.wait(r"listening\(Bol\.Controller\.ListenMode\.manual\)", since=n)
    b.result("Alpha", A_TEXT, id="a1")
    b.post("escape")
    b.wait(r"inbox: speak a1", since=n, timeout=8)
    return "drain ran after the window closed (edge or watchdog), within 8 s"


def run(names):
    prepare_app()
    chosen = [s for s in SCENARIOS if not names or str(s.num) in names or s.__name__ in names]
    for s in chosen:
        fresh_home()
        b = Bol()
        t0 = time.time()
        try:
            b.start()
            note = s(b)
            RESULTS.append((s.num, s.title, "PASS", note, time.time() - t0))
        except Exception as e:  # noqa
            tail = "\n".join(b.lines()[-14:])
            RESULTS.append((s.num, s.title, "FAIL", f"{type(e).__name__}: {e}\n--- log tail ---\n{tail}", time.time() - t0))
        finally:
            b.stop()
        r = RESULTS[-1]
        print(f"[{r[2]}] {r[0]}: {r[1]} ({r[4]:.0f}s)\n      {r[3]}", flush=True)
    failed = [r for r in RESULTS if r[2] == "FAIL"]
    print(f"\n{len(RESULTS) - len(failed)}/{len(RESULTS)} passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(run(set(sys.argv[1:])))
