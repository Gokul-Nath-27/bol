# Bol

**Talk to your Mac. Claude does the work.** Press ⌘J, say what you need, and Claude Code does it on your
Mac, then tells you when it's done. Runs on your Claude subscription. [agentbol.com](https://agentbol.com)

## Install

1. Install [Claude Code](https://claude.com/claude-code) and sign in with Claude Pro or Max.
2. [Download Bol](https://agentbol.com/download), drag it to Applications, open it. Setup takes two minutes.
3. Press **⌘J** anywhere and talk.

macOS 13+, Apple silicon or Intel. Signed, notarized, and it updates itself when it's idle.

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
- **Two Claude accounts:** when one hits its 5-hour or weekly limit, Bol carries on with the next, same
  conversation, and goes back once the limit resets. List them in `~/.bol/claude-accounts.json`
  (`{"primary": "work", "accounts": [{"name": "work", "configDir": "~/.claude"}, {"name": "personal",
  "configDir": "~/.claude-account2"}]}`) and sign each one in with `CLAUDE_CONFIG_DIR=<dir> claude`, then `/login`.
  Settings → Assistant shows plan usage for every account (5-hour session and weekly bars), the account in use
  first, with Primary and limit-reached labels.
- **Smart account choice:** by default Bol spends the account whose weekly limit resets soonest first, down to
  100%, then the other; running tasks stay put, and limits still fail over. Settings → Assistant switches it to
  Primary first and shows which account is preferred and why.

## Develop

```sh
./build.sh --install --run   # build, copy to /Applications, launch
./test.sh                    # type check, formatting, TypeScript and Swift tests
```

Needs Bun and the Swift command-line tools. For permissions that survive rebuilds, create a code-signing
certificate named "Bol Local Signing" in Keychain Access (or set `BOL_LOCAL_IDENTITY`).

```
src/swift/        the menu-bar app (app, audio, speech-to-text, text-to-speech, hud, dictation, threads, settings…)
src/typescript/   the brain: Claude Agent SDK, compiled to one executable
tests/swift/      Swift Testing suites
tests/typescript/ bun test suites for the brain
website/          agentbol.com and the update feed (latest.json), a Cloudflare Worker
assets/           app icon, entitlements, DMG window design
```

Speech-to-text and voice providers are plugins: one file each under `providers/`.

## Release

```sh
export BOL_SIGN_IDENTITY="Developer ID Application: <Name> (<TEAM ID>)"
./release.sh 0.2.0 5 "What's new."
```

Builds a universal app, signs and notarizes it and its DMG, uploads to R2 (`dl.agentbol.com`), and updates
the feed and `/download`. The build number must go up each time. One-time setup is at the top of the script.

## Contributing

Pull requests welcome. Run `./test.sh` first; commits use [Conventional Commits](https://www.conventionalcommits.org).

## License

[MIT](LICENSE). Claude is a trademark of Anthropic.
