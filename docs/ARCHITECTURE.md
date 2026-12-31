# Bol for Mac: architecture

One app, one child process, one optional server.

```
 Bol.app (Swift, menu bar)                          brain (Bun executable, src/typescript)
┌───────────────────────────────────────────┐ JSON ┌───────────────────────────────────────┐
│ Controller: voice bar, inbox, missions    │ lines│ conversations on the Claude Agent SDK │
│ BrainBridge ──────────────────────────────┼─────►│ bol tools (Mac control)               │
│ RemoteAdapter ── RemoteBridge             │◄─────┼ bol-phone tools (phone.ts)            │
└───────────────────────┬───────────────────┘      └───────────────────────────────────────┘
                        │ HTTP + SSE, bearer token, loopback and Tailscale addresses only
                   Bol for Android
```

- `src/swift`: the app. `src/typescript`: the brain; `protocol.ts` lists every message between them.
- `src/remote-bridge`: the server for the phone, a library that knows nothing about the app (`RemoteBackend` is the seam). Off by default. `src/remote-dev` runs it on a fake backend.
- The wire protocol, the voice routes and the threat model are described in the Android repo's `docs/ARCHITECTURE.md`.

## Phone control

1. The phone opens `GET /v1/events` and posts `POST /v1/phone/hello`: app version, the tools it offers now, and `issues`, what it can't offer and why.
2. `PhoneBroker` tracks presence. The phone counts as linked for 20 s after its stream drops, so short network changes don't show.
3. `PhoneStatus` goes to the brain as `phoneStatus`. `phone.ts` offers only the tools both sides know. Each conversation keeps one `bol-phone` server for life and switches tools on and off inside it, because the SDK ignores a new server under a known name.
4. A tool call goes brain → `BrainBridge` → `RemoteAdapter` → `PhoneBroker` → phone, and back by request id. Commands are never queued or replayed.

What the phone reads (notifications, screen text, pictures) is untrusted data. `private-results.ts` keeps it out of Bol's threads and Claude Code's transcript, and the log gets only "done" or an error.

### When something is unavailable

- An issue is `{area, title, reason, canFix}`. `canFix: false` means the phone itself undoes the fix.
- Screen tools are missing from the hello while Android's accessibility service is off. If the phone gave a reason, the brain keeps `phone_screen` as a stand-in whose description is that reason, so the model explains it once and uses links, apps and search instead. Calling it answers at once, without the phone.
- Settings → Remote (`PhoneSection`, worded by `PhoneSummary`) shows the link, app version, tool count, last seen and the reasons.

### Measuring the link

`bol.log` has `phone: stream opened/closed`, `phone: hello … battery N%` and `phone: linked/offline`. `scripts/phone-soak.py` reads only those lines for 24 hours, leaves out the time the Mac slept, and writes `~/.bol/phone-soak-summary.txt`. It never contacts the phone. `pkill -TERM -f phone-soak.py` ends it early with a summary so far.
