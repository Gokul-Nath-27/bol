#!/usr/bin/env python3
"""24-hour check of the phone link. Only reads Bol's own log on this Mac; it never contacts the phone.
Stop early: pkill -TERM -f phone-soak.py (a short summary of the time so far is still written)."""
import datetime as dt, json, os, re, signal, subprocess, sys, time

BOL = os.environ.get('SOAK_DIR', os.path.expanduser('~/.bol'))
LOG, OUT, EVENTS = (os.path.join(BOL, n) for n in ('bol.log', 'phone-soak-summary.txt', 'phone-soak.jsonl'))
HOURS = float(os.environ.get('SOAK_HOURS', 24))
STEP = float(os.environ.get('SOAK_STEP', 30))
LINE = re.compile(r'^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\.\d+\] phone: (linked|offline|hello|stream opened|stream closed)(.*)')

class Soak:
    def __init__(self, start):
        self.start, self.up, self.mark = start, None, start
        self.online = self.offline = self.asleep = 0.0
        self.hellos = self.drops = self.outages = 0
        self.longest = 0.0
        self.down_since = None
        self.battery = []

    def advance(self, now, slept=0.0):
        gap = max(0.0, now - self.mark - slept)
        self.asleep += slept
        if self.up: self.online += gap
        elif self.up is False: self.offline += gap
        self.mark = max(self.mark, now)

    def event(self, at, kind, rest):
        self.advance(at)
        if kind == 'hello':
            self.hellos += 1
            found = re.search(r'battery (\d+)%', rest)
            if found: self.battery.append((at, int(found[1])))
        elif kind == 'stream closed': self.drops += 1
        elif kind == 'linked': self.link(at, True)
        elif kind == 'offline': self.link(at, False)

    def link(self, at, is_up):
        if self.up and not is_up:
            self.outages += 1
            self.down_since = at
        if is_up and self.down_since is not None:
            self.longest = max(self.longest, at - self.down_since)
            self.down_since = None
        self.up = is_up

    def summary(self, now, reason):
        self.advance(now)
        if self.down_since is not None: self.longest = max(self.longest, now - self.down_since)
        known = self.online + self.offline
        clock = lambda t: dt.datetime.fromtimestamp(t).strftime('%d %b %H:%M')
        rows = [
            f'Bol phone link check, {clock(self.start)} to {clock(now)} ({span(now - self.start)})', reason,
            f'Linked: {self.online / known:.1%} of the time the Mac was awake ({span(self.online)})' if known else 'Linked: never seen during this check',
            f'Offline: {span(self.offline)} in {self.outages} outage(s), longest {span(self.longest)}',
            f'Short drops and reconnects: {self.drops} stream drops, {self.hellos} hellos from the phone',
            f'Mac asleep: {span(self.asleep)} (the link can\'t work then, so it isn\'t counted as offline)',
        ]
        if len(self.battery) > 1:
            (a, first), (b, last) = self.battery[0], self.battery[-1]
            rows.append(f'Phone battery: {first}% at {clock(a)}, {last}% at {clock(b)}, {len(self.battery)} readings (all apps and any charging included)')
        else: rows.append('Phone battery: not enough readings; it is only noted when the phone reconnects by itself')
        return '\n'.join(rows) + '\n'

def span(seconds):
    minutes = int(seconds // 60)
    return f'{minutes // 60} h {minutes % 60} min' if minutes >= 60 else f'{minutes} min'

def current(path):
    with open(path, errors='replace') as f:
        f.seek(max(0, os.path.getsize(path) - 2_000_000))
        found = [m for m in map(LINE.match, f) if m and m[2] in ('linked', 'offline')]
    return found[-1][2] == 'linked' if found else None

def main():
    start = time.time()
    soak, position, awake = Soak(start), os.path.getsize(LOG), time.monotonic()
    soak.up = current(LOG)
    out = open(EVENTS, 'a', buffering=1)
    note = lambda **k: out.write(json.dumps({'at': dt.datetime.now().isoformat(timespec='seconds'), **k}) + '\n')
    note(event='start', linked=soak.up)
    if os.path.exists(OUT): os.replace(OUT, OUT + '.previous')
    def finish(reason):
        note(event='end', reason=reason)
        open(OUT, 'w').write(soak.summary(time.time(), reason))
        sys.exit(0)
    signal.signal(signal.SIGTERM, lambda *_: finish('Stopped early.'))
    wall = start
    while time.time() - start < HOURS * 3600:
        time.sleep(STEP)
        now, ticks = time.time(), time.monotonic()
        slept = max(0.0, (now - wall) - (ticks - awake))
        wall, awake = now, ticks
        if slept < 5: slept = 0.0
        size = os.path.getsize(LOG)
        if size < position: position = 0
        with open(LOG, 'rb') as f:
            f.seek(position)
            chunk = f.read()
        whole = chunk[:chunk.rfind(b'\n') + 1]
        position += len(whole)
        if slept:
            note(event='mac slept', seconds=round(slept))
            soak.advance(now - 0.001, slept)
        for m in filter(None, map(LINE.match, whole.decode(errors='replace').splitlines())):
            at = time.mktime(time.strptime(m[1], '%Y-%m-%d %H:%M:%S'))
            soak.event(max(soak.mark if slept else start, at), m[2], m[3])
            note(event=m[2], detail=re.sub(r'^.* v', 'v', m[3]) if m[2] == 'hello' else '')
        soak.advance(now)
    finish('Finished: the full time ran.')

if __name__ == '__main__': main()
