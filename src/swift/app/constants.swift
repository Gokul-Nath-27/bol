import Foundation

/// App-wide constants. Provider-specific ones (endpoints, models) live in each provider's file.
enum Constants {
	// MARK: Files (~/.bol)

	/// Scripted tests set BOL_HOME to run a sandboxed copy with its own ~/.bol (NSHomeDirectory ignores $HOME).
	static let bolDirectory = URL(
		fileURLWithPath: ProcessInfo.processInfo.environment["BOL_HOME"] ?? NSHomeDirectory()
	).appendingPathComponent(".bol")
	static let configFile = bolDirectory.appendingPathComponent("config.json")
	static let logFile = bolDirectory.appendingPathComponent("bol.log")
	static let memoryDirectory = bolDirectory.appendingPathComponent("memory")
	static let memoryIndexFile = memoryDirectory.appendingPathComponent("MEMORY.md")
	/// Instructions appended to Claude Code's system prompt (written by Settings, read by the brain).
	static let promptFile = bolDirectory.appendingPathComponent("system_prompt.md")
	/// The brain writes its built-in prompt here so Settings can show and restore it.
	static let defaultPromptFile = bolDirectory.appendingPathComponent("default_system_prompt.md")
	/// The brain appends one line per conversation start or move here (see session.ts), for the Threads window.
	static let threadsFile = bolDirectory.appendingPathComponent("threads.jsonl")
	/// One line per task session: id, name and the thread that started it (written by the brain).
	static let tasksFile = bolDirectory.appendingPathComponent("tasks.jsonl")
	/// The brain's current foreground session id.
	static let sessionFile = bolDirectory.appendingPathComponent("session_id")
	/// Task results waiting to be heard or read, one JSON line per change (see InboxStore).
	static let inboxFile = bolDirectory.appendingPathComponent("inbox.jsonl")
	/// Recent dictations (a week's worth), one JSON line each.
	static let dictationsFile = bolDirectory.appendingPathComponent("dictations.jsonl")
	/// Bol's own copy of every conversation (the brain mirrors each transcript here), kept whatever Claude Code
	/// cleans up.
	static let threadsDirectory = bolDirectory.appendingPathComponent("threads")
	/// Where Bol's Claude Code runs unless Settings picks a folder, so its sessions are a project of their own.
	static let workspaceDirectory = bolDirectory.appendingPathComponent("workspace")
	/// Where Claude Code keeps session transcripts, one folder per working directory.
	static let claudeProjectsDirectory = URL(fileURLWithPath: NSHomeDirectory())
		.appendingPathComponent(".claude/projects")
	/// The models Claude Code last listed, for Settings when the brain can't be asked.
	static let modelsFile = bolDirectory.appendingPathComponent("models.json")

	// MARK: Threads

	/// Context window of the models Bol offers; Claude Code compacts a conversation as it nears this.
	static func contextWindow(model: String) -> Int {
		model.contains("haiku-4") ? 200_000 : 1_000_000
	}

	// MARK: Defaults keys and Info.plist keys

	/// Dev-only hooks (demo recordings, HUD previews): `defaults write <bundle id> BolDevHooks -bool true`.
	static let devHooksDefaultsKey = "BolDevHooks"
	/// Dev-only (with BolDevHooks): replies take as long as the speech would, but make no sound.
	static let devFakeSpeechDefaultsKey = "BolDevFakeSpeech"
	/// Dev-only: scales how long that stand-in speech lasts (0.2 = five times faster).
	static let devFakeSpeechScaleDefaultsKey = "BolDevFakeSpeechScale"
	static let sayNotification = Notification.Name("com.agentbol.bol.say")
	static let previewHUDNotification = Notification.Name("com.agentbol.bol.previewHUD")
	/// Dev-only: run a menu action by name (stop, newConversation, sendToBackground, stopBackground, state, permissions…).
	static let actionNotification = Notification.Name("com.agentbol.bol.action")

	// MARK: Audio

	/// Microphone audio is 16 kHz mono signed 16-bit PCM everywhere after capture.
	static let micSampleRate: Double = 16000
	static let micBytesPerSecond = 32000
	/// The mic delivers audio in chunks this long, `micChunkCount` of them in flight.
	static let micChunkSeconds = 0.08
	static let micChunkCount = 3
	/// Opening the mic taking longer than this means Core Audio is stuck: listening fails with an error rather
	/// than waiting on it.
	static let micOpenTimeoutSeconds = 5.0
	/// When the default input changes mid-listen, the mic reopens on the new one after this pause.
	static let micReopenDelaySeconds = 0.5

	/// Spelling hints for speech-to-text, so "Bol" isn't heard as "bowl" and "Claude" as "cloud".
	static let speechKeyterms = ["Bol", "Claude", "Claude Code"]

	// MARK: Voice loop timing (seconds)

	/// Mic audio kept from before speech-to-text connects, so the first words aren't lost.
	static let micRingBufferSeconds = 3.0
	/// No speech at all after ⌘J for this long cancels listening (once you speak, only Enter sends).
	static let manualNoSpeechTimeout = 20.0
	/// Longest single utterance before it is sent anyway, if Enter never comes.
	static let maxUtteranceSeconds = 600.0
	/// Speech heard while you type in the voice bar waits until you've stopped typing for this long, then
	/// joins the end of the text (so words never land in the middle of what you're typing).
	static let typingPauseSeconds = 1.2
	/// A dictation shows its bar and lowers other apps only once the key is held this long.
	static let dictationRevealSeconds = 0.2
	/// Batch transcribers have no live text, so this mic level counts as speech.
	static let batchSpeechLevel = 0.12
	/// The speaker's audio engine pauses once it has been silent this long, so an idle Bol holds no output
	/// device open (a reply right after another reuses the running engine).
	static let speakerIdleSeconds = 3.0

	// MARK: Results inbox (seconds)

	/// Unread items younger than this are announced when Bol starts ("You have 2 updates from before").
	static let launchAnnounceSeconds: TimeInterval = 24 * 3600

	/// How often the drain re-checks, so a missed state change can't strand an unread result.
	static let drainWatchdogSeconds = 1.0
	/// A second Esc within this long of the first holds the whole queue.
	static let holdEscSeconds = 2.0
	/// Pause between one queued item and the next.
	static let interItemPauseSeconds = 0.7
	/// Pause after Stop, so "Stopped" is seen before the queue goes on.
	static let stopPauseSeconds = 1.2
	/// Nothing is read aloud here while the phone's microphone is open; this long at most, if it never says it closed.
	static let phoneListeningSeconds = 95.0
	/// After that, time for the request to arrive before the queue goes on.
	static let phoneSettleSeconds = 2.0
	/// How long after a request from the phone it stays the one that speaks up.
	static let phoneInUseSeconds: TimeInterval = 30 * 60

	// MARK: Brain

	static let maxBrainRestarts = 5

	// MARK: Terms

	/// The Terms of Service and Privacy Policy version users agree to in setup. Bump it (to the pages' new
	/// effective date) when a change needs agreeing to again: setup then asks once more before Bol starts.
	static let termsVersion = "2026-11-25"
	static let termsURL = URL(string: "https://bol.money-buckets.workers.dev/terms")!
	static let privacyURL = URL(string: "https://bol.money-buckets.workers.dev/privacy")!

	// MARK: Updates

	/// The latest release (fork-site/public/latest.json, served by the bol Worker on workers.dev).
	static let updateFeedURL = URL(string: "https://bol.money-buckets.workers.dev/latest.json")!
	static let updateCheckSeconds: TimeInterval = 6 * 60 * 60
}
