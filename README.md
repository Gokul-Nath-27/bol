# Bol

**Talk to your Mac. Claude does the work.** Press ⌘J, say what you need, and Claude Code does it on your
Mac, then tells you when it's done. Runs on your Claude subscription. [bol.gokullabs.com](https://bol.gokullabs.com)

This is Gokul-Nath-27's fork of [mehulmpt/bol](https://github.com/mehulmpt/bol), the original Bol, with multi-account
Claude switching, a live model list, Mission Control, the result inbox, a floating Updates panel, and an Android
companion in progress.

## Install

1. Install [Claude Code](https://claude.com/claude-code) and sign in with Claude Pro or Max.
2. Get a build from [Releases](https://github.com/Gokul-Nath-27/bol/releases) or build it from source (below), drag it to Applications, open it.
   Setup takes two minutes.
3. Press **⌘J** anywhere and talk.

macOS 13+, Apple silicon or Intel. The app checks this fork's feed (`https://bol.gokullabs.com/latest.json`) for updates.

> [!WARNING]
> Bol runs Claude Code with **permission checks off**: it acts on your Mac without asking first.

> [!NOTE]
> Listening and plan usage use Anthropic endpoints that aren't public APIs (the ones behind Claude Code's
> `/voice` and `/usage`). If they break, Bol says so and can listen with OpenAI instead. Not affiliated
> with Anthropic.

## What it does

- **Talk:** ⌘J, speak, Enter to send, Esc to stop. Replies are spoken (macOS, OpenAI or Noiz AI voices).
- **Work:** every Claude Code tool, MCP servers, Claude in Chrome, and its own computer use.
- **Models:** Settings → Assistant lists every model your Claude account can use, live from the Anthropic Models API (cached in `~/.bol/models.json`, so new releases appear with no Bol update); the model switches without restarting the brain.
- **Tasks:** long jobs run in the background; Bol comes back when they're done.
- **Never drops a result:** every finished task is saved to `~/.bol/inbox.jsonl` before it is spoken, so a restart
  or an Esc can't lose it. Results wait while Bol is speaking, listening or being typed to, then play in priority
  order with a soft chime between them; errors are spoken first, three or more at once become one summary, and
  long results are cut to two sentences (the full text stays on screen). Esc closes only what it points at: the
  follow-up window, the current utterance or the current item, never the queue. A badge above the bar and in the
  menu bar counts unread updates, with an Updates list (Play, Open, Dismiss). Say "what did I miss", "read my
  updates", "skip", "clear updates" or "read it again"; silent mode chimes and badges without speaking, and
  results older than 30 minutes are never auto-spoken.
- **Mission Control:** one view of every background task, ordered by what needs you: questions and blocked tasks
  first, then failures, finished-unread, running, and earlier work collapsed. Each row shows the task's current
  step (or the exact question it is waiting on), elapsed time, tokens, cost and account, with Reply, Stop and Open
  thread inline, search, and ⌘] to jump to the next task that needs you. A task that goes quiet for 5 minutes is
  flagged. Open it from the menu bar or ⌘⇧M (changeable in Settings → Shortcuts); the menu bar shows how many
  need you. Say "what's everyone doing" or "what needs me" for a spoken summary. Status is stored per task in
  `~/.bol/tasks.jsonl` and updated from the brain's own events.
- **Voice bar:** drag it any time, including while Bol is speaking; attach several files at once, paste with ⌘V,
  or type into it alongside speech.
- **Dictation:** hold fn in any app, speak, let go to paste. Optional.
- **Threads and memory:** every conversation and step, kept in `~/.bol`.
- **Claude accounts:** Settings → Accounts lists every Claude subscription Bol can run on, with session and weekly
  usage. Add account asks for a name and opens Claude's sign-in in your browser (a new folder in
  `~/.bol/accounts`); Import uses an existing Claude Code folder such as `~/.claude` as it is. Drag to set
  priority. Smart (the default) picks the best account and moves on, same conversation, when one hits a limit;
  Manual stays on the one you pick. Advanced holds the Smart strategy (priority, soonest reset, most headroom),
  time rules and on/off per account. The list lives in `config.json` (`claudeAccounts`); the brain keeps which one
  is active or limited in `claude-accounts-state.json`. Logins stay in Claude Code's own keychain entries.

## Develop

```sh
./build.sh --install --run   # build, copy to /Applications, launch
./test.sh                    # while coding: type check, formatting, TypeScript and Swift tests (about 10 s)
./test.sh --full             # before a release or reinstall: the same, plus the signed app in build/ (about 40 s)
```

Way of working: run `./test.sh` after each change. Do the app build and the reinstall once per batch of changes. Always
run `./test.sh --full` for anything touching calls, messages, pairing, permissions or safety rules. Every step has a time
limit (`scripts/limit`) and says what it was waiting for. An optimised app build takes about 25 s after any Swift change:
that's the compiler's whole-module optimiser, which the shipped app needs.

Needs Bun and the Swift command-line tools. For permissions that survive rebuilds, create a code-signing
certificate named "Bol Local Signing" in Keychain Access (or set `BOL_LOCAL_IDENTITY`).

```
src/swift/        the menu-bar app (app, audio, speech-to-text, text-to-speech, hud, dictation, threads, settings…)
src/remote-bridge/ RemoteBridge: the HTTP + SSE server the Bol Android app talks to (off by default, Settings → Remote);
                  its voice routes let the phone listen and speak through the Mac's own providers
src/remote-dev/   bol-remote-dev: RemoteBridge on a fake backend, for curl and phone UI work
src/typescript/   the brain: Claude Agent SDK, compiled to one executable
tests/swift/      Swift Testing suites
tests/remote-bridge/ RemoteBridge suites (protocol, auth, rate limits, a real server on a local port)
tests/typescript/ bun test suites for the brain
fork-site/        this fork's site and update feed (latest.json), the "bol" Cloudflare Worker on workers.dev
website/          the original project's site (agentbol.com), kept as upstream ships it
assets/           app icon, entitlements, DMG window design
```

Speech-to-text and voice providers are plugins: one file each under `providers/`.

## Release

```sh
export BOL_SIGN_IDENTITY="Developer ID Application: <Name> (<TEAM ID>)"
./release.sh 0.2.0 5 "What's new."
```

`release.sh` is the original project's pipeline (it publishes to agentbol.com's R2 bucket and feed), so it doesn't
apply to this fork as is. For this fork, publish builds on GitHub Releases and update `fork-site/public/latest.json`,
then run `fork-site/deploy.sh`. The build number must go up each time. One-time setup is at the top of the script.

## Contributing

Pull requests welcome. Run `./test.sh` first; commits use [Conventional Commits](https://www.conventionalcommits.org).

## License

[MIT](LICENSE), © 2026 Mehul Mohan; forked from [mehulmpt/bol](https://github.com/mehulmpt/bol). Claude is a trademark of Anthropic.
