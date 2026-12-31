import AVFoundation
import AppKit
import Carbon.HIToolbox

/// The voice loop: ⌘J -> speech-to-text -> Enter -> brain (Agent SDK) -> text-to-speech -> follow-up.
///
/// The microphone is only open while Bol is listening to you; the rest of the time it's released
/// for other apps. Main thread only.
final class Controller {
	enum ListenMode: Equatable {
		/// ⌘J pressed.
		case manual
		/// Right after a reply, no ⌘J needed.
		case followUp
		/// The dictation key: what you say is pasted into `app` (the app in front), not sent to Bol.
		case dictation(app: String?)

		/// What's said goes to Bol (not pasted into an app).
		var isForBol: Bool {
			if case .dictation = self { return false }
			return true
		}
	}

	enum State: Equatable {
		case starting
		case idle
		case listening(ListenMode)
		case thinking
		/// Reading a reply aloud; `then` is what to listen for afterwards.
		case speaking(then: ListenMode?)
	}

	/// What the brain is doing with the last request.
	private enum BrainTask {
		case idle
		case working
		/// Interrupted by the user: the result still on its way is dropped.
		case cancelled
	}

	/// One utterance being captured. Callbacks from an older one are ignored by identity.
	private final class Listening {
		let mode: ListenMode
		let session: SpeechToTextSession
		let startedAt = Date()
		var lastChangeAt = Date()
		/// What's been said, pasted and typed so far.
		var text = ListeningText()
		/// Last edit in the voice bar's text field.
		var lastTypedAt = Date.distantPast
		/// Speech that became final while you were typing: it joins the end once you pause.
		var heldSpeech: [String] = []
		/// Batch transcribers give no live text, so speech is detected from the mic level.
		var hasHeardSpeech = false
		var isFinishing = false
		/// Shown on screen and ducking other apps. A dictation waits a moment first, since a quick
		/// fn shortcut (fn-Delete) is dropped and shouldn't flash the bar or dip the music.
		var isRevealed = true
		var tick: Timer?

		init(mode: ListenMode, session: SpeechToTextSession) {
			self.mode = mode
			self.session = session
		}

		var rawText: String { text.raw }

		/// The utterance, or "" if it has no actual words.
		var commandText: String { text.command }
	}

	/// One reply being spoken. Callbacks from an older one are ignored by identity.
	private final class Speech {}

	var config: Config
	let audio = AudioCapture()
	let brain: BrainBridge
	let speaker = Speaker()
	let hud = HUD()
	let computer = ComputerControl()
	let ducker = AudioDucker()
	let dictationKeys = DictationKeyMonitor()
	let dictations = DictationHistory()

	/// Fired on every state or activity change (menu bar icon + menu).
	var onStateChange: (() -> Void)?
	var onBrainState: ((BrainState) -> Void)?
	var onMCPStatus: ((MCPStatusReport) -> Void)?
	var onSkills: (([BrainBridge.Skill]) -> Void)?
	var onModels: (([ModelCatalog.Reported]) -> Void)?
	var onAccounts: ((AccountsReport) -> Void)?
	/// Show a task in the Threads window (the updates list's Open).
	var onOpenTask: ((String) -> Void)?
	/// An MCP sign-in started (`isWaiting`) or ended, for Settings.
	var onMCPSignIn: ((_ name: String, _ isWaiting: Bool) -> Void)?

	private(set) var state = State.starting {
		didSet {
			if state != oldValue { Log.info(message: "state: \(oldValue) -> \(state)") }
			if !isListeningForBol { hud.endInput() }
			updateEscKey()
			updateEnterKeys()
			updatePasteKey()
			updateMic()
			updateDucking()
			onStateChange?()
			if state == .idle, !unreadItems.isEmpty {
				DispatchQueue.main.async { [weak self] in self?.drain(source: "state") }
			}
		}
	}

	private(set) var lastReply = ""
	/// The last reply as Claude wrote it (with its paragraphs and lists), for the voice bar.
	private var lastReplyText = ""
	/// Files dropped on the voice bar, sent with the next request.
	private var pendingFiles: [URL] = []
	private(set) var lastPrompt = ""
	/// What the brain is doing right now (latest tool), for the menu.
	private(set) var activity = ""
	/// Tasks the thread started that are still running, oldest first. They never hold the mic.
	private(set) var tasks: [(job: String, name: String)] = []

	/// What the thread is doing with your latest request.
	private var brainTask = BrainTask.idle
	/// You asked Bol to stay with you on this request ("in the foreground"): its work shows in the voice
	/// bar. Otherwise Bol works out of sight and comes back when it's done or has a question.
	private var isThreadShown = false
	/// Numbers each request sent to the brain; an `idle` for an older one is stale.
	private var requestSeq = 0
	/// Background results and questions that arrived mid-conversation, spoken once Bol is free (see `drain`).
	let store = InboxStore(file: Constants.inboxFile)
	/// What the badge, the menu bar and the updates list show.
	let inboxModel = InboxModel.shared
	let missionModel = MissionModel.shared
	private(set) lazy var badge = InboxBadge(model: inboxModel, hud: hud)
	private var inbox: [InboxItem] { store.items }
	private(set) lazy var remote = RemoteAdapter(controller: self)
	/// You pressed Esc twice in a row: the queue waits until you ask for it.
	private var isQueueHeld = false
	/// When the first of a burst of results arrived (see `InboxSpeech.batchPause`).
	private var burstStartedAt = Date.distantPast
	/// Unread items Bol already told you about (at launch): they wait for you to ask.
	private var announced = Set<String>()
	/// Updates said aloud here, alone or in a summary: the phone doesn't repeat them.
	private(set) var toldAloud = Set<String>()
	/// When you last asked something from the phone, unless you have talked to this Mac since.
	private var lastPhoneRequestAt: Date?
	/// The tasks a summary just told you about: "yes" reads them.
	private var summaryIds: [String] = []
	/// Updates you asked to hear ("what did I miss"): read aloud even in silent mode.
	private var asked = Set<String>()
	/// No new item starts before this (a pause between items, or after Stop).
	private var drainPausedUntil = Date.distantPast
	/// When Esc last skipped something being spoken.
	private var lastSkipAt = Date.distantPast
	/// The item being read aloud right now, and when it started.
	private var speakingItemId: String?
	/// The last item that was read aloud (or cut off), for "skip" and "read it again".
	private var lastSpokenItemId: String?
	private var speakingStartedAt = Date()
	/// Re-runs the drain every second, so an item can't wait on a state change that never comes.
	private var drainWatchdog: Timer?
	private var listening: Listening?
	private var speech: Speech?
	private var hasStarted = false
	/// Settings is playing a voice sample: other apps go quiet for it as for a reply.
	private var isPlayingSample = false
	private var escKey: HotKey?
	/// Return and keypad Enter, captured only while Bol listens: they send what you said.
	private var enterKeys: [HotKey] = []
	/// ⌘V, captured only while Bol listens: pastes text into the request, or files and images as attachments.
	private var pasteKey: HotKey?

	// Audio fan-out, guarded by audioQueue: a short ring buffer (audio from before speech-to-text
	// connects) and the session currently receiving audio.
	private let audioQueue = DispatchQueue(label: "bol.audio")
	private var ring = Data()
	private let ringCapacity = Int(Constants.micRingBufferSeconds) * Constants.micBytesPerSecond
	private var audioTarget: SpeechToTextSession?

	init(config: Config) {
		self.config = config
		brain = BrainBridge(config: config)
		store.onChange = { [weak self] in self?.inboxChanged() }
		inboxModel.onPlay = { [weak self] id in self?.play(item: id) }
		inboxModel.onPlayAll = { [weak self] in self?.readUpdates() }
		inboxModel.onDismiss = { [weak self] id in self?.dismiss(item: id) }
		inboxModel.onOpen = { [weak self] id in self?.open(item: id) }
		inboxModel.onDismissAll = { [weak self] in self?.clearUpdates() }
		missionModel.observe(inbox: inboxModel)
		missionModel.onReply = { [weak self] id, text in self?.message(task: id, text: text) }
		missionModel.onStop = { [weak self] id in self?.stop(task: id) }
		missionModel.onChange = { [weak self] in self?.onStateChange?() }
		hud.model.inputLevel = { [weak self] in self?.audio.level ?? 0 }
		hud.model.outputLevel = { [weak self] in self?.speaker.level ?? 0 }
		hud.model.isSilent = config.isSilentMode
		applyDucking(config: config)
		// Esc is captured while the bar is up, so a second Esc can close a reply.
		hud.model.onVisibilityChange = { [weak self] _ in self?.updateEscKey() }
		hud.model.onClose = { [weak self] in self?.closeFromHUD() }
		hud.model.onDrop = { [weak self] urls in self?.attach(files: urls) }
		hud.model.onRemoveAttachment = { [weak self] url in self?.detach(file: url) }
		hud.model.onEdit = { [weak self] text in self?.inputEdited(text: text) }
		hud.model.onSubmit = { [weak self] in self?.enterPressed() }
		hud.model.onCancel = { [weak self] in self?.escapePressed() }
		hud.model.onPaste = { [weak self] in self?.pasteFromClipboard(isIntoField: true) ?? true }
		// While the bar has the keyboard its text field handles Return, Esc and ⌘V, so the hotkeys step aside.
		hud.onKeyChange = { [weak self] _ in
			self?.updateEscKey()
			self?.updateEnterKeys()
			self?.updatePasteKey()
		}
		// The voice bar would cover what's under it, and invite clicks on itself.
		computer.onCapturing = { [weak self] isCapturing in self?.hud.setHiddenFromCapture(isHidden: isCapturing) }
		computer.onSendingKeys = { isSending in HotKey.setAllSuspended(isSuspended: isSending) }
	}

	// MARK: Startup

	func start() {
		guard !hasStarted else { return }
		hasStarted = true
		audio.onPCM16k = { [weak self] data in
			guard let self else { return }
			self.audioQueue.async {
				self.ring.append(data)
				if self.ring.count > self.ringCapacity { self.ring.removeFirst(self.ring.count - self.ringCapacity) }
				self.audioTarget?.send(pcm: data)
			}
		}
		audio.onError = { [weak self] error in self?.micFailed(error: error) }
		brain.onEvent = { [weak self] event in self?.handleBrain(event: event) }
		dictationKeys.onOutput = { [weak self] output in self?.handleDictation(output: output) }
		dictations.load()
		applyDictation(settings: config.dictation)

		// The brain doesn't need the mic: start it now rather than after a permission prompt is answered.
		brain.start()
		startDrainWatchdog()
		goIdle()
		inboxChanged()
		remote.apply(config: config)
		announceItemsFromBefore()
		Log.info(message: "bol: ready")
		AVCaptureDevice.requestAccess(for: .audio) { isGranted in
			DispatchQueue.main.async {
				if isGranted {
					self.updateMic()
				} else {
					self.hud.error(
						title: "Microphone access denied",
						detail: "Enable Bol in System Settings → Privacy & Security → Microphone.")
				}
			}
		}
	}

	// MARK: Public actions (menu / hotkeys / settings)

	/// ⌘J: start talking. Interrupts speech. It never sends: Enter does (see `enterPressed`).
	func talkNow() {
		lastPhoneRequestAt = nil
		switch state {
		case .listening(.dictation):
			abortListening()  // talk to Bol instead
			beginListening(mode: .manual)
		case .listening:
			hud.focusInput()  // already listening: type into the bar (a follow-up doesn't take the keyboard by itself)
		case .speaking, .starting, .idle, .thinking:
			stopSpeaking()
			beginListening(mode: .manual)
		}
	}

	func stopEverything() {
		pendingFiles = []
		hud.model.attachments = []
		computer.cancel()
		stopSpeaking(as: .skipped)
		if case .listening = state { abortListening() }
		if brainTask == .working {
			brainTask = .cancelled
			brain.interrupt()
			remote.cancelPrompts()
		}
		Log.info(message: "stop: everything stopped (the inbox is untouched)")
		hud.notice(title: "Stopped", icon: "stop.fill", hideAfter: 1.0)
		drainPausedUntil = Date().addingTimeInterval(Constants.stopPauseSeconds)
		goIdle(lingerSeconds: 1.0)
		scheduleDrain(after: Constants.stopPauseSeconds)
	}

	/// One line for logs and scripted tests.
	var debugDescription: String {
		"state=\(state) task=\(brainTask) shown=\(isThreadShown) tasks=\(tasks.count) unread=\(unreadItems.count) pending=\(pendingCount) held=\(isQueueHeld) badge=\(badge.isVisible) bar=\(hud.model.isVisible) listening=\(listening != nil) speech=\(speech != nil) mic=\(audio.isRunning)"
	}

	/// The request on screen can be moved out of sight.
	var canSendToBackground: Bool { brainTask == .working && isThreadShown }

	/// The thread is working on a request out of sight.
	var isWorkingInBackground: Bool { brainTask == .working && !isThreadShown }

	/// "Send it to the background": Bol keeps working on it, out of sight, and you're free right away.
	func sendToBackground() {
		guard canSendToBackground else {
			hud.notice(title: "Nothing to send to the background", icon: "tray", hideAfter: 1.8)
			goIdle(lingerSeconds: 1.8)
			return
		}
		isThreadShown = false
		hud.notice(
			title: "Working on it in the background", detail: lastPrompt, icon: "tray.and.arrow.down", hideAfter: 2.2)
		goIdle(lingerSeconds: 2.2)
		onStateChange?()
	}

	func stopTasks() {
		guard !tasks.isEmpty else { return }
		for (job, _) in tasks { brain.stop(task: job) }
		let count = tasks.count
		tasks.removeAll()
		onStateChange?()
		hud.notice(title: count == 1 ? "Task stopped" : "\(count) tasks stopped", icon: "stop.fill", hideAfter: 1.6)
	}

	func openThread(task job: String) {
		if let item = store.unread.first(where: { $0.taskId == job }) { open(item: item.id) } else { onOpenTask?(job) }
	}

	func stop(task job: String) {
		brain.stop(task: job)
		tasks.removeAll { $0.job == job }
		onStateChange?()
	}

	func speakMissionSummary() {
		let text = missionModel.summaryText()
		Log.info(message: "mission: \(text)")
		lastPrompt = "Mission Control"
		goIdle()
		if config.isSilentMode {
			hud.notice(title: "Mission Control", detail: text, icon: "square.grid.2x2", hideAfter: 8)
			return
		}
		speak(text: text, then: config.isFollowUpEnabled ? .followUp : nil)
	}

	/// A follow-up typed into a task in the Threads window.
	func message(task job: String, text: String) {
		brain.message(task: job, text: text)
	}

	/// Files dropped on the voice bar: they go out with what you say next, so Bol starts listening (or
	/// keeps listening) for what to do with them. Claude runs on this Mac, so it reads them by path.
	/// Each drop adds to the files already waiting (a second screenshot joins the first), until they're sent.
	func attach(files urls: [URL]) {
		let all = Self.adding(files: urls, to: pendingFiles)
		let new = Array(all.dropFirst(pendingFiles.count))
		guard !new.isEmpty else { return }
		pendingFiles = all
		hud.model.attachments = pendingFiles
		hud.model.isDragActive = false
		Log.info(message: "attached: \(new.map(\.path).joined(separator: ", "))")
		switch state {
		case .listening(.manual), .listening(.followUp):
			listening?.lastChangeAt = Date()  // more time to say what to do with it
		case .listening(.dictation):
			abortListening()
			beginListening(mode: .manual)
		case .speaking, .starting, .idle, .thinking:
			stopSpeaking()
			beginListening(mode: .manual)
		}
	}

	/// `existing`, then each of `files` not already among them, in order.
	static func adding(files: [URL], to existing: [URL]) -> [URL] {
		var all = existing
		for file in files where !all.contains(file) { all.append(file) }
		return all
	}

	/// A file taken off the bar (its chip's ×): it won't go out with the request.
	func detach(file url: URL) {
		guard pendingFiles.contains(url) else { return }
		pendingFiles.removeAll { $0 == url }
		hud.model.attachments = pendingFiles
		Log.info(message: "detached: \(url.path)")
		if case .listening = state { listening?.lastChangeAt = Date() }
	}

	/// Sends what you said to the thread, with any dropped files. Unless you asked Bol to stay with you, it
	/// works out of sight and comes back when it's done or has a question.
	private func sendToThread(text: String, isShown: Bool) {
		NSSound(named: "Pop")?.play()
		summaryIds = []  // a new request: the summary's question is no longer being asked
		let files = pendingFiles
		pendingFiles = []
		hud.model.attachments = files  // shown with the request while Bol works on it
		let isAddedToTask = brainTask == .working
		let shownText = text.isEmpty ? (files.count == 1 ? files[0].lastPathComponent : "\(files.count) files") : text
		lastPrompt = shownText
		activity = ""
		brainTask = .working
		isThreadShown = isShown
		requestSeq += 1
		brain.say(text: Self.message(text: text, files: files), seq: requestSeq)
		if isShown {
			hud.thinking(prompt: shownText, isAddedToTask: isAddedToTask)
			state = .thinking
		} else {
			hud.notice(title: "On it", detail: shownText, icon: "tray.and.arrow.down", hideAfter: 1.4)
			goIdle(lingerSeconds: 1.4)
		}
		onStateChange?()
	}

	/// A request from the Android app: out of sight like a background request, and the reply goes back to the phone.
	func sendFromRemote(text: String, files: [URL]) {
		summaryIds = []
		lastPhoneRequestAt = Date()
		if brainTask != .working { isThreadShown = false }
		lastPrompt = text.isEmpty ? "Attachment" : text
		activity = ""
		brainTask = .working
		requestSeq += 1
		brain.say(text: Self.message(text: text, files: files), seq: requestSeq)
		Log.info(message: "remote: request sent to the brain")
		onStateChange?()
	}

	/// The phone's microphone opened: whatever is being said here would end up in the request.
	func phoneIsListening(_ isListening: Bool) {
		if isListening {
			if case .speaking = state {
				Log.info(message: "remote: the phone is listening, so speech stops here")
				stopSpeaking(as: .interrupted)
				hud.replied(reply: lastReplyText, prompt: lastPrompt, hideAfter: 2.5)
				goIdle(lingerSeconds: 2.5)
			}
			drainPausedUntil = max(drainPausedUntil, Date().addingTimeInterval(Constants.phoneListeningSeconds))
		} else {
			drainPausedUntil = Date().addingTimeInterval(Constants.phoneSettleSeconds)
			scheduleDrain(after: Constants.phoneSettleSeconds)
		}
	}

	/// You last talked from the phone, so it is the one to speak up; this Mac shows results without a word.
	private var isPhoneInUse: Bool {
		guard let last = lastPhoneRequestAt, Date().timeIntervalSince(last) < Constants.phoneInUseSeconds else {
			return false
		}
		return remote.isPhoneLinked
	}

	func interruptFromRemote() {
		guard brainTask == .working else { return }
		brainTask = .cancelled
		brain.interrupt()
		onStateChange?()
	}

	/// What the brain receives: one "[Attached file: …]" line per dropped file, then what you said.
	static func message(text: String, files: [URL]) -> String {
		guard !files.isEmpty else { return text }
		let lines = files.map { "[Attached file: \($0.path)]" }.joined(separator: "\n")
		let request =
			text.isEmpty ? "(Dropped on Bol without a request: take a look and briefly say what it is.)" : text
		return lines + "\n\n" + request
	}

	/// "Talk to Bol" on a thread in the Threads window: that thread becomes the conversation, and Bol listens.
	func continueConversation(sessionId: String) {
		stopEverything()
		brain.continueConversation(sessionId: sessionId)
		brainTask = .idle
		isThreadShown = false  // the closed conversation sends no result to clear a cancelled task
		beginListening(mode: .manual)
		hud.listening(status: "Listening · continuing this thread")
	}

	func newConversation() {
		stopEverything()
		brain.reset()
		brainTask = .idle
		isThreadShown = false  // the closed conversation sends no result to clear a cancelled task
		hud.notice(
			title: "New conversation", detail: "Bol starts fresh from here", icon: "square.and.pencil", hideAfter: 1.6)
	}

	func reloadConfig(config newConfig: Config) {
		let wasSilent = config.isSilentMode
		config = newConfig
		hud.model.isSilent = newConfig.isSilentMode
		if brain.update(config: newConfig) { onBrainState?(.restarting) }
		if wasSilent != newConfig.isSilentMode { silentModeChanged() }
		applyDucking(config: newConfig)
		updateDucking()
		if hasStarted { applyDictation(settings: newConfig.dictation) }
		remote.apply(config: newConfig)
	}

	/// Settings "Play Sample": speak without touching the conversation.
	/// Returns false if Bol is busy (listening or speaking a reply).
	func testVoice(text: String, onEvent: @escaping (Speaker.Event) -> Void, completion: @escaping () -> Void) -> Bool {
		guard !isBusyTalking else { return false }
		isPlayingSample = true
		updateDucking()
		speaker.speak(text: text, config: config, onEvent: onEvent) { [weak self] in
			self?.isPlayingSample = false
			self?.updateDucking()
			completion()
		}
		return true
	}

	func stopTestVoice() {
		if !isBusyTalking { speaker.stop() }
	}

	/// Listening or speaking: the mic or speaker is in use by the conversation.
	var isBusyTalking: Bool {
		switch state {
		case .listening, .speaking: return true
		case .starting, .idle, .thinking: return false
		}
	}

	/// Dev-only (defaults BolDevHooks): play a typed request as if it had been dictated, for demo recordings.
	func inject(text: String, isInstant: Bool = false) {
		if isInstant {
			// Scripted tests: no typing animation, so requests can land milliseconds apart.
			stopSpeaking()
			handleUtterance(text: text, mode: .manual)
			return
		}
		stopSpeaking()
		hud.listening()
		let words = text.split(separator: " ").map(String.init)
		for i in words.indices {
			DispatchQueue.main.asyncAfter(deadline: .now() + 0.7 + Double(i) * 0.16) { [weak self] in
				self?.hud.transcript(text: words[0...i].joined(separator: " "))
			}
		}
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.7 + Double(words.count) * 0.16 + 0.6) { [weak self] in
			self?.handleUtterance(text: text, mode: .manual)
		}
	}

	// MARK: State helpers

	/// The × on the voice bar: stop if Bol is busy, otherwise just dismiss.
	private func closeFromHUD() {
		switch state {
		case .listening, .thinking, .speaking: stopEverything()
		case .starting, .idle: hud.hide()
		}
	}

	/// Silent mode turned on or off (from the menu or Settings).
	private func silentModeChanged() {
		let isSilent = config.isSilentMode
		if isSilent, case .speaking = state {
			stopSpeaking()
			let linger = readingSeconds(text: lastReply)
			hud.replied(reply: lastReplyText, prompt: lastPrompt, hideAfter: linger)
			goIdle(lingerSeconds: linger)
		}
		if state == .idle {
			hud.notice(
				title: isSilent ? "Silent mode on" : "Silent mode off",
				detail: isSilent ? "Replies appear here without being spoken" : "Bol will speak its replies again",
				icon: isSilent ? "speaker.slash.fill" : "speaker.wave.2.fill", hideAfter: 1.8)
		}
		onStateChange?()
	}

	/// Where Bol rests between conversations: thinking only while you watch a request it's working on.
	private var workingState: State { brainTask == .working && isThreadShown ? .thinking : .idle }

	private func goIdle(lingerSeconds: TimeInterval = 0.6) {
		state = workingState
		// Replies and notices manage their own auto-dismiss timers.
		if state == .idle, !hud.model.phase.isSelfDismissing { hud.hide(after: lingerSeconds) }
	}

	/// Seconds to keep a reply on screen so it can be read.
	private func readingSeconds(text: String) -> TimeInterval {
		let words = text.split(separator: " ").count
		return min(45, max(3, Double(words) * 0.3))
	}

	/// Esc is only captured while Bol is busy or its voice bar is up, so it works normally in other
	/// apps otherwise.
	private func updateEscKey() {
		let isWanted: Bool
		switch state {
		case .listening(.dictation), .speaking, .thinking: isWanted = true
		case .listening: isWanted = !hud.isTakingKeys  // the text field takes Esc itself
		case .starting, .idle: isWanted = hud.model.isVisible
		}
		if isWanted, escKey == nil {
			escKey = HotKey(keyCode: kVK_Escape, modifiers: 0) { [weak self] in self?.escapePressed() }
		} else if !isWanted {
			escKey = nil
		}
	}

	/// Return / Enter are only captured while Bol listens, so they work normally in other apps the
	/// rest of the time.
	private func updateEnterKeys() {
		let isWanted: Bool
		switch state {
		case .listening(.dictation): isWanted = false  // Enter belongs to the app you're dictating into
		case .listening: isWanted = !hud.isTakingKeys  // the text field: Return sends, Shift-Return is a new line
		case .starting, .idle, .thinking, .speaking: isWanted = false
		}
		if isWanted, enterKeys.isEmpty {
			enterKeys = [kVK_Return, kVK_ANSI_KeypadEnter].compactMap { key in
				HotKey(keyCode: key, modifiers: 0) { [weak self] in self?.enterPressed() }
			}
		} else if !isWanted {
			enterKeys = []
		}
	}

	/// ⌘V is only captured while Bol listens for a request (not while dictating into another app, which
	/// pastes on its own), so copy and paste work normally everywhere else.
	private func updatePasteKey() {
		let isWanted: Bool
		switch state {
		case .listening(.dictation): isWanted = false
		case .listening: isWanted = !hud.isTakingKeys  // the text field pastes at its cursor (see `pasteFromClipboard`)
		case .starting, .idle, .thinking, .speaking: isWanted = false
		}
		if isWanted, pasteKey == nil {
			pasteKey = HotKey(keyCode: kVK_ANSI_V, modifiers: cmdKey) { [weak self] in
				_ = self?.pasteFromClipboard(isIntoField: false)
			}
		} else if !isWanted {
			pasteKey = nil
		}
	}

	/// ⌘V while listening: copied files and images are attached as if dropped on the bar; text joins the request
	/// (Return sends it). In the text field (`isIntoField`) the field pastes text itself, at its cursor: this
	/// returns false for it to do that, and true once the clipboard has been dealt with here.
	private func pasteFromClipboard(isIntoField: Bool) -> Bool {
		guard case .listening(let mode) = state, mode.isForBol, let current = listening, !current.isFinishing
		else { return true }
		let board = NSPasteboard.general
		switch BarPaste.content(board: board) {
		case .files(let urls):
			Log.info(message: "paste: \(urls.count) file(s)")
			attach(files: urls)
		case .image:
			guard let url = BarPaste.saveImage(board: board) else {
				Log.info(message: "paste: couldn't read the clipboard image")
				NSSound.beep()
				return true
			}
			Log.info(message: "paste: image -> \(url.path)")
			attach(files: [url])
		case .text(let text):
			Log.info(message: "paste: \(text.count) characters\(isIntoField ? " into the text field" : "")")
			if isIntoField { return false }  // the field's own paste follows, and reports the edit
			guard current.text.append(pasted: text) else { return true }
			current.lastChangeAt = Date()
			show(listening: current)
		case .nothing:
			NSSound.beep()
		}
		return true
	}

	/// Listening for a request to Bol (not dictating into another app).
	private var isListeningForBol: Bool {
		if case .listening(let mode) = state { return mode.isForBol }
		return false
	}

	/// You edited the text in the voice bar (typed, deleted, pasted, undid): that's the request now. It counts as
	/// activity, so the bar doesn't time out while you type; speech heard meanwhile waits for a pause.
	private func inputEdited(text: String) {
		guard isListeningForBol, let current = listening, !current.isFinishing, text != current.text.committed
		else { return }
		current.text.replace(edited: text)
		current.lastChangeAt = Date()
		current.lastTypedAt = Date()
		show(listening: current)
	}

	/// You typed in the bar a moment ago (or are composing with an input method): speech waits.
	private func isTyping(_ current: Listening) -> Bool {
		guard current.mode.isForBol, !current.isFinishing else { return false }
		return Date().timeIntervalSince(current.lastTypedAt) < Constants.typingPauseSeconds || hud.isComposingInput
	}

	/// Speech held back while you typed joins the end of the text.
	private func releaseHeldSpeech(_ current: Listening) {
		guard !current.heldSpeech.isEmpty else { return }
		for text in current.heldSpeech { current.text.append(final: text) }
		current.heldSpeech = []
		show(listening: current)
	}

	/// Puts what's been heard (and typed) on the bar. A request to Bol shows in the text field, with speech still
	/// being recognized under it; a dictation shows it all as one line.
	private func show(listening current: Listening, isHearing: Bool = false) {
		guard current.isRevealed else { return }
		// Batch transcribers show no words until the end: "…" says they're hearing you.
		let isHearing = isHearing || (current.hasHeardSpeech && !current.session.isStreamingInterim)
		if current.mode.isForBol {
			let pending = (current.heldSpeech + [current.text.interim])
				.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
				.filter { !$0.isEmpty }
				.joined(separator: " ")
			hud.input(text: current.text.committed, interim: pending.isEmpty && isHearing ? "…" : pending)
		} else if !current.rawText.isEmpty || isHearing {
			hud.transcript(text: current.rawText.isEmpty ? "…" : current.rawText + (isHearing ? " …" : ""))
		}
	}

	/// Enter while listening sends what was said; with nothing said, it just closes the bar.
	private func enterPressed() {
		guard case .listening = state, let current = listening, !current.isFinishing else { return }
		finishListening()
	}

	/// Esc skips only what it is aimed at, and never touches the results waiting in the inbox:
	/// - speaking: skips this item (the queue goes on after a short pause); a second Esc within 2 s holds the queue.
	/// - listening (a request or a follow-up): closes that window only; the brain request and the queue carry on.
	/// - thinking: cancels the request you're watching; tasks are never touched (only "stop" by voice stops them).
	/// - otherwise it closes the bar; unread items stay.
	private func escapePressed() {
		let now = Date()
		let isSecondEsc = now.timeIntervalSince(lastSkipAt) < Constants.holdEscSeconds
		switch state {
		case .speaking:
			lastSkipAt = now
			if isSecondEsc, !unreadItems.isEmpty || speakingItemId != nil {
				holdQueue()
				return
			}
			stopSpeaking(as: .skipped)
			hud.replied(reply: lastReplyText, prompt: lastPrompt, hideAfter: readingSeconds(text: lastReply) + 2)
			drainPausedUntil = now.addingTimeInterval(Constants.interItemPauseSeconds)
			goIdle()
			scheduleDrain(after: Constants.interItemPauseSeconds)
		case .listening(.dictation):
			abortListening()  // only the dictation: a task Bol is working on carries on
			endDictation()
		case .listening(let mode):
			Log.info(message: "esc: closed the \(mode) window only")
			abortListening()
			pendingFiles = []
			hud.model.attachments = []
			if mode == .followUp {
				hud.replied(reply: lastReplyText, prompt: lastPrompt, hideAfter: 1.0)
			}
			goIdle(lingerSeconds: 0.2)
			drain(source: "esc")
		case .thinking:
			stopEverything()
		case .starting, .idle:
			if isSecondEsc, !unreadItems.isEmpty {
				holdQueue()
			} else {
				hud.hide()
			}
		}
	}

	/// The queue waits until you ask for it ("what did I miss", the badge's Play).
	private func holdQueue() {
		stopSpeaking(as: .interrupted)
		if let item = inbox.first(where: { $0.state == .speaking }) { store.update(id: item.id) { $0.state = .unread } }
		isQueueHeld = true
		let count = unreadItems.count
		Log.info(message: "inbox: held, \(count) unread")
		hud.notice(
			title: count == 1 ? "Holding 1 update" : "Holding \(count) updates",
			detail: "Say \"what did I miss\" to hear it",
			icon: "tray.full", hideAfter: 2.5)
		goIdle(lingerSeconds: 2.5)
		onStateChange?()
	}

	// MARK: Microphone lifecycle

	private var isMicNeeded: Bool {
		switch state {
		case .listening: return true
		case .starting, .idle, .thinking, .speaking: return false
		}
	}

	private func applyDucking(config: Config) {
		ducker.behavior = config.otherAudio
		ducker.level = Float(config.otherAudioLevel)
	}

	/// Other apps go quiet while Bol listens or speaks.
	private func updateDucking() {
		let isTalking: Bool
		switch state {
		case .listening: isTalking = listening?.isRevealed ?? true
		case .speaking: isTalking = true
		case .starting, .idle, .thinking: isTalking = false
		}
		ducker.setDucked(isDucked: isTalking || isPlayingSample)
	}

	private func updateMic() {
		guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, !Self.isSpeechFaked else { return }
		if isMicNeeded, !audio.isRunning {
			audioQueue.sync { ring.removeAll() }
			do {
				try audio.start()
			} catch {
				// Out of this state's didSet, so the change to idle runs its own updates.
				DispatchQueue.main.async { [weak self] in self?.micFailed(error: error) }
			}
		} else if !isMicNeeded, audio.isRunning {
			audio.stop()
			Log.info(message: "audio: mic released")
		}
	}

	/// The mic didn't open (or stopped working): stop listening and say why.
	private func micFailed(error: Error) {
		Log.info(message: "audio: start failed: \(error.localizedDescription)")
		guard case .listening = state else { return }
		abortListening()
		goIdle()
		hud.error(title: "Couldn't start microphone", detail: error.localizedDescription)
	}

	// MARK: Listening

	private func beginListening(mode: ListenMode) {
		endListeningSession()
		let provider = SpeechToTextProviders.active(config: config)
		let session: SpeechToTextSession =
			Self.isSpeechFaked ? FakeSpeechToText() : provider.makeSession(config: config)
		let current = Listening(mode: mode, session: session)
		if case .dictation = mode { current.isRevealed = false }
		listening = current
		hud.model.attachments = pendingFiles
		state = .listening(mode)  // opens the mic

		switch mode {
		case .followUp:
			hud.followUp(previousReply: lastReply, seconds: config.followUpSeconds)
			// A follow-up starts on its own, maybe while you're typing elsewhere: it doesn't take the keyboard
			// until you click the field or press ⌘J.
			hud.beginInput(isFocused: false)
		case .manual:
			hud.listening()
			// After the state change above, so the bar opens first; the frontmost app is noted before it takes keys.
			hud.beginInput(isFocused: true)
		case .dictation(let app):
			DispatchQueue.main.asyncAfter(deadline: .now() + Constants.dictationRevealSeconds) {
				[weak self, weak current] in
				guard let self, let current, current === self.listening, !current.isFinishing else { return }
				current.isRevealed = true
				self.hud.dictating(app: app, isLocked: false)
				self.show(listening: current)
				self.updateDucking()
			}
		}

		session.onTranscript = { [weak self, weak current] transcript in
			guard let self, let current, current === self.listening else { return }
			if transcript.isFinal {
				current.text.interim = ""
				if self.isTyping(current) {
					current.heldSpeech.append(transcript.text)
				} else {
					current.text.append(final: transcript.text)
				}
			} else {
				current.text.interim = transcript.text
			}
			current.lastChangeAt = Date()
			self.show(listening: current)
		}
		session.onError = { [weak self, weak current] problem in
			guard let self, let current, current === self.listening else { return }
			Log.info(message: "stt error: \(problem.title): \(problem.detail)")
			if provider.id == .claude, problem.isOutage { SpeechToTextOutage.record(problem: problem) }
			if provider.id == .claude {
				Task { @MainActor in ServiceHealth.shared.report(item: .speechToText, problem: problem) }
			}
			guard current.rawText.isEmpty else { return }
			self.abortListening()
			self.goIdle()
			let hasFallback =
				provider.id == .claude && problem.isOutage
				&& SpeechToTextProviders.active(config: self.config).id != .claude
			self.hud.error(
				title: problem.title,
				detail: hasFallback ? "Press ⌘J to try again: Bol will listen with OpenAI for now." : problem.detail)
		}

		Task { @MainActor [weak self] in
			let token: String?
			if Self.isSpeechFaked {
				guard let self, current === self.listening else { return }
				session.start(claudeToken: nil)
				return
			}
			switch provider.credential {
			case .claudeSubscription: token = await ClaudeAuth.accessToken(isUserAction: true)
			case .none, .apiKey: token = nil
			}
			guard let self, current === self.listening else { return }
			if provider.credential == .claudeSubscription, token == nil {
				self.abortListening()
				self.goIdle()
				self.hud.error(
					title: "Not signed in to Claude Code",
					detail: "Sign in from Settings → Accounts.")
				return
			}
			session.start(claudeToken: token)
			self.audioQueue.async {
				// Send what was captured while connecting.
				let elapsed =
					Int(Date().timeIntervalSince(current.startedAt) * Double(Constants.micBytesPerSecond)) & ~1
				let bytes = min(self.ring.count, elapsed)
				if bytes > 0 { session.send(pcm: self.ring.suffix(bytes)) }
				self.audioTarget = session
			}
		}

		current.tick = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
			self?.checkEndOfSpeech()
		}
	}

	private func checkEndOfSpeech() {
		guard let current = listening, !current.isFinishing else { return }
		if !current.session.isStreamingInterim, Double(audio.level) > Constants.batchSpeechLevel {
			current.lastChangeAt = Date()
			if !current.hasHeardSpeech {
				current.hasHeardSpeech = true
				show(listening: current, isHearing: true)
			}
		}
		if !current.heldSpeech.isEmpty, !isTyping(current) { releaseHeldSpeech(current) }
		let silenceSeconds = Date().timeIntervalSince(current.lastChangeAt)
		let hasCommand = !current.commandText.isEmpty || current.hasHeardSpeech
		let noSpeechTimeout: Double
		switch current.mode {
		case .followUp: noSpeechTimeout = config.followUpSeconds
		case .manual: noSpeechTimeout = Constants.manualNoSpeechTimeout
		case .dictation: noSpeechTimeout = Constants.maxUtteranceSeconds  // you decide when it ends
		}
		// Pauses never end a turn: once you've said something, only Enter (or the length cap) sends it.
		if !hasCommand, silenceSeconds > noSpeechTimeout, !pendingFiles.isEmpty, current.mode.isForBol {
			finishListening()  // nothing said, but files were dropped: they go on their own
		} else if !hasCommand, silenceSeconds > noSpeechTimeout {
			let mode = current.mode
			abortListening()
			if mode == .followUp {
				// Nobody followed up: settle back to showing the reply, then fade out.
				hud.replied(reply: lastReplyText, prompt: lastPrompt, hideAfter: 2.5)
			}
			goIdle()
		} else if Date().timeIntervalSince(current.startedAt) > Constants.maxUtteranceSeconds {
			finishListening()
		}
	}

	private func finishListening() {
		guard let current = listening, !current.isFinishing else { return }
		releaseHeldSpeech(current)
		current.isFinishing = true
		current.tick?.invalidate()
		current.tick = nil
		audioQueue.sync { audioTarget = nil }
		// Done capturing: release the mic while the transcript is finalized.
		state = workingState
		if case .dictation = current.mode {
			hud.transcribing(text: current.rawText)
		} else if current.session.isStreamingInterim {
			hud.thinking(prompt: current.rawText)
		} else {
			hud.transcribing()
		}
		current.session.onFinished = { [weak self, weak current] in
			guard let self, let current, current === self.listening else { return }
			self.listening = nil
			self.handleUtterance(text: current.commandText, mode: current.mode)
		}
		current.session.flush()
	}

	/// Drops the utterance in progress.
	private func abortListening() {
		guard let current = listening else { return }
		endListeningSession()
		if case .dictation = current.mode { dictationKeys.reset() }  // a held or locked key starts over
		state = .idle
	}

	private func endListeningSession() {
		guard let current = listening else { return }
		listening = nil
		current.tick?.invalidate()
		current.session.cancel()
		audioQueue.sync { audioTarget = nil }
	}

	// MARK: Commands

	private func handleUtterance(text: String, mode: ListenMode) {
		Log.info(message: "heard [\(mode)]: \(text)")
		switch mode {
		case .dictation(let app):
			paste(dictation: text, app: app)
		case .manual, .followUp:
			guard !text.isEmpty else {
				if pendingFiles.isEmpty {
					goIdle()
				} else {
					sendToThread(text: "", isShown: false)  // files dropped, nothing said
				}
				return
			}
			if !summaryIds.isEmpty, let reply = Intent.summaryReply(text: text) {
				switch reply {
				case .readThem:
					goIdle()
					readUpdates()
				case .later:
					summaryIds = []
					Log.info(message: "inbox: summary left for later")
					hud.notice(
						title: "Okay, they'll wait", detail: "They stay in your updates", icon: "tray.full",
						hideAfter: 1.8)
					goIdle(lingerSeconds: 1.8)
				}
				return
			}
			if let command = Intent.inboxCommand(text: text), handle(inboxCommand: command) {
				return
			}
			if Intent.isMissionQuery(text: text) {
				speakMissionSummary()
				return
			}
			if Intent.isBackgroundCommand(text: text) {
				sendToBackground()
				return
			}
			if Intent.isStopCommand(text: text) {
				stopEverything()
				stopTasks()
				return
			}
			// Bol works out of sight unless you ask it to stay with you.
			if let request = Intent.foregroundRequest(text: text) {
				sendToThread(text: request, isShown: true)
			} else {
				sendToThread(text: Intent.backgroundRequest(text: text) ?? text, isShown: false)
			}
		}
	}

	private func handleBrain(event: BrainBridge.Event) {
		defer { remote.observe(event: event) }
		switch event {
		case .ready:
			onBrainState?(.ready)
		case .tool(_, _, _?):
			break  // tasks stay out of the way
		case .narration:
			break  // only the final result is spoken; the phone shows the narration
		case .screen(_, _?):
			showUsingComputer()
		case .result(let text, let isError, let job?, _, let resultId):
			// It stays listed until the brain says it's done (a follow-up may be queued).
			guard let name = tasks.first(where: { $0.job == job })?.name else { return }  // stopped
			Log.info(message: "task reply\(isError ? " (error)" : "") [\(name)]: \(text)")
			let isAsking = missionModel.task(id: job)?.isWaiting ?? false
			enqueue(
				name: name, text: text, isError: isError, taskId: job, id: resultId ?? UUID().uuidString,
				priority: isAsking ? InboxItem.errorPriority : nil)
			onStateChange?()
		case .skills(let skills):
			Log.info(message: "skills: \(skills.map(\.name).joined(separator: ", "))")
			onSkills?(skills)
		case .models(let models):
			Log.info(message: "models: \(models.map(\.id).joined(separator: ", "))")
			onModels?(models)
		case .accounts(let report):
			onAccounts?(report)
		case .mcpSignIn(let name, _, let error?):
			onMCPSignIn?(name, false)
			if state == .idle { hud.error(title: "Couldn't sign in to \(name)", detail: error) }
		case .mcpSignIn(let name, let url, nil):
			onMCPSignIn?(name, url != nil)
			if state == .idle, url != nil {
				hud.notice(
					title: "Sign in to \(name)", detail: "Finish in your browser; Bol connects when you're done",
					icon: "person.crop.circle.badge.checkmark", hideAfter: 4)
			}
		case .mcpSignInDone(let name, let status):
			onMCPSignIn?(name, false)
			brain.requestMCPStatus()
			if state == .idle, status == "connected" {
				hud.notice(title: "\(name) is connected", icon: "checkmark", hideAfter: 2)
			}
		case .task(let job, let name, let status):
			switch status {
			case .running:
				if !tasks.contains(where: { $0.job == job }) { tasks.append((job, name)) }
			case .done, .failed, .stopped:
				// A finished task's result arrives (and is removed) just before this.
				tasks.removeAll { $0.job == job }
			}
			onStateChange?()
		case .mission(let job, let name, let update, let sessionId):
			missionModel.apply(job: job, name: name, update: update, sessionId: sessionId)
		case .mcpStatus(let report):
			let servers = report.servers.map { "\($0.name)=\($0.status)\($0.tools.map { "(\($0))" } ?? "")" }
			let problems = report.problems.map { "\($0.name): \($0.error)" }
			Log.info(
				message:
					"mcp: \(servers.joined(separator: ", "))\(problems.isEmpty ? "" : " | problems: \(problems.joined(separator: "; "))")"
			)
			onMCPStatus?(report)
		case .phone:
			break  // the remote adapter relays it to the phone
		case .control(let id, let action):
			showUsingComputer()
			computer.perform(action: action) { [weak self] result in
				if result.isError { Log.info(message: "control \(action.name.rawValue) failed: \(result.text)") }
				self?.brain.controlResult(id: id, result: result)
			}
		case .idle(let seq):
			guard seq >= requestSeq else { return }  // a newer request is still running
			remote.settle()
			guard brainTask != .idle else { return }
			brainTask = .idle
			if state == .thinking { goIdle() }
			onStateChange?()
		case .interrupted:
			// Only clears a stop still waiting for it; a newer request keeps running untouched.
			guard brainTask == .cancelled else { return }
			brainTask = .idle
			if state == .thinking { goIdle() }
		case .restarted:
			missionModel.markRunningFailed(reason: "Interrupted when Bol restarted")
			remote.cancelPrompts()
			brainTask = .idle
			if state == .thinking { goIdle() }
			guard !tasks.isEmpty else { return }
			recordStoppedTasks(because: "Bol restarted")
			onStateChange?()
			hud.error(title: "Tasks stopped", detail: "Bol's brain restarted, so they didn't finish.")
		case .tool(let name, let summary, nil):
			activity = HUD.describe(tool: name, summary: summary).label
			onStateChange?()
			if state == .thinking { hud.activity(tool: name, summary: summary) }
		case .screen(let reason, nil):
			activity = "Looking at your screen"
			onStateChange?()
			if state == .thinking { hud.looking(reason: reason) } else { showUsingComputer() }
		case .result(let text, let isError, nil, let isDelegated, let resultId):
			// A reply doesn't end the work: queued requests may follow. The brain's `idle` does.
			switch brainTask {
			case .cancelled: return  // stopped by the user; drop what was already on its way
			case .working, .idle: break
			}
			if isError { brainTask = .idle }  // a failed session reports nothing further
			if remote.claim(reply: text, isError: isError, isDelegated: isDelegated) { return }
			Log.info(message: "reply\(isError ? " (error)" : "")\(isDelegated ? " (handed to a task)" : ""): \(text)")
			if !isThreadShown, isDelegated, !isError, HandoffReply.isBareAcknowledgement(text) {
				return  // "On it" was already shown; the task reports when it's done
			}
			if case .listening = state {
				// You're talking or dictating: it waits until you're done.
				enqueue(
					name: resultId == nil && isError ? "Bol" : lastPrompt, text: text, isError: isError,
					id: resultId ?? UUID().uuidString)
				return
			}
			if !isThreadShown {
				enqueue(
					name: resultId == nil && isError ? "Bol" : lastPrompt, text: text, isError: isError,
					id: resultId ?? UUID().uuidString)
				return
			}
			if config.isSilentMode {
				showSilently(text: text)
			} else {
				speak(text: text, then: config.isFollowUpEnabled ? .followUp : nil)
			}
		}
	}

	// MARK: Dev hooks (scripted tests)

	/// Dev-only: hand over a task result as if the brain had sent it, whatever the voice loop is doing.
	func devDeliver(name: String, text: String, isError: Bool, id: String?, age: TimeInterval = 0) {
		let job = "dev-" + name
		if !tasks.contains(where: { $0.job == job }) { tasks.append((job, name)) }
		enqueue(name: name, text: text, isError: isError, taskId: job, id: id ?? UUID().uuidString, age: age)
	}

	/// Dev-only: a request you're watching goes out (no brain call), so its reply can be sent with `devForegroundReply`.
	func devBeginForegroundRequest(prompt: String) {
		if case .listening = state { abortListening() }
		lastPrompt = prompt
		brainTask = .working
		isThreadShown = true
		hud.thinking(prompt: prompt)
		state = .thinking
	}

	/// Dev-only: the reply to a request you are watching, as if the brain had just answered it.
	func devForegroundReply(text: String) {
		if lastPrompt.isEmpty { lastPrompt = "dev request" }
		brainTask = .working
		isThreadShown = true
		state = .thinking
		handleBrain(event: .result(text: text, isError: false, job: nil, isDelegated: false, resultId: nil))
		handleBrain(event: .idle(seq: requestSeq))  // the brain reports it has nothing left right after the reply
	}

	/// Dev-only: the actions a person would take, by name.
	func devPerform(action: String, info: [AnyHashable: Any]) {
		switch action {
		case "escape": escapePressed()
		case "talk": talkNow()
		case "dictateStart": handleDictation(output: .start)
		case "dictateEnd": handleDictation(output: .discard)
		case "type": inputEdited(text: info["text"] as? String ?? "typed")
		case "restartBrain": handleBrain(event: .restarted)
		case "beginRequest": devBeginForegroundRequest(prompt: info["text"] as? String ?? "dev request")
		case "silent":
			var changed = config
			changed.isSilentMode = info["on"] as? Bool ?? true
			reloadConfig(config: changed)
		default: Log.info(message: "dev: unknown inbox action \(action)")
		}
	}

	/// Dev-only: every inbox item, one log line each.
	func devLogInbox() {
		for item in inbox {
			Log.info(
				message:
					"dev inbox: \(item.id) [\(item.name)] \(item.state) error=\(item.isError) replay=\(item.needsReplay) heardMs=\(item.heardMs)"
			)
		}
		Log.info(message: "dev inbox: \(inbox.count) item(s), \(unreadItems.count) unread, \(debugDescription)")
	}

	// MARK: Background jobs

	/// A background task is looking at or operating the screen: say so, so nobody fights it for the
	/// pointer. Refreshed with every action; a foreground task shows its own steps instead.
	private func showUsingComputer() {
		guard state == .idle, !hud.model.isVisible || hud.model.phase == .notice else { return }
		let detail = tasks.count == 1 ? tasks[0].name : ""
		hud.notice(title: "Using computer, stand by", detail: detail, icon: "cursorarrow.click.2", hideAfter: 10)
	}

	/// A background result or reply has arrived: it is kept, then spoken as soon as Bol is free (see `drain`).
	/// `name` is the task, or the request a reply answers.
	func enqueue(
		name: String, text: String, isError: Bool, taskId: String? = nil, id: String = UUID().uuidString,
		age: TimeInterval = 0, priority: Int? = nil
	) {
		let now = Date()
		let isUrgent = isError || priority == InboxItem.errorPriority
		let item = InboxItem(
			id: id, taskId: taskId, name: name.isEmpty ? "Bol" : name, text: text, isError: isError,
			priority: priority, createdAt: now.addingTimeInterval(-age))
		// A result that starts a burst waits a moment for its neighbours; an error never waits.
		let wasQuiet = !unreadItems.contains {
			!$0.isError && $0.priority != InboxItem.errorPriority && !announced.contains($0.id)
				&& now.timeIntervalSince($0.createdAt) < 600
		}
		guard store.add(item) else {
			Log.info(message: "inbox: \(item.id) already here (a replayed result): ignored")
			return
		}
		Log.info(
			message:
				"inbox: + \(item.id) [\(name)]\(isError ? " error" : "") unread=\(unreadItems.count) voice=\(state)")
		remote.added(item: item)
		onStateChange?()
		if !isUrgent, state == .idle {
			if wasQuiet { burstStartedAt = now }
			let until = InboxSpeech.batchPause(firstArrival: burstStartedAt, now: now)
			drainPausedUntil = max(drainPausedUntil, until)
			scheduleDrain(after: until.timeIntervalSince(now))
		}
		drain(source: "arrived")
	}

	/// The tasks still running when Bol restarts or quits die with it: each leaves an error item, so it isn't
	/// forgotten. Results already in the inbox stay.
	func recordStoppedTasks(because reason: String) {
		let stamp = Int(Date().timeIntervalSince1970 * 1000)
		for (job, name) in tasks {
			store.add(
				InboxItem(
					id: "stopped-\(job)-\(stamp)", taskId: job, name: name, text: "Stopped when \(reason).",
					isError: true))
			Log.info(message: "inbox: task \(name) stopped when \(reason)")
		}
		tasks.removeAll()
		onStateChange?()
		drain(source: "tasks stopped")
	}

	/// Told about on launch or in a summary: they wait until you ask, instead of being read out one by one.
	private func announceItemsFromBefore() {
		let now = Date()
		let waiting = store.unread
		announced.formUnion(waiting.map(\.id))
		let recent = waiting.filter { now.timeIntervalSince($0.createdAt) < Constants.launchAnnounceSeconds }
		guard !recent.isEmpty else { return }
		Log.info(message: "inbox: \(recent.count) unread from before the launch (\(waiting.count) in all)")
		playEarcon(.launch)
		hud.notice(
			title: recent.count == 1 ? "You have 1 update from before" : "You have \(recent.count) updates from before",
			detail: "Say \"what did I miss\" to hear them", icon: "tray.full", hideAfter: 6)
	}

	/// The badge, the menu bar and the list follow the store.
	private func inboxChanged() {
		inboxModel.unread = store.pending
		inboxModel.history = store.history
		badge.refresh()
		onStateChange?()
	}

	/// "Play" on an update: read it now (again, if it was heard), whatever else is holding the queue back.
	func play(item id: String) {
		guard let item = store.item(id: id) else { return }
		Log.info(message: "inbox: play \(id) [\(item.name)]")
		if item.state != .unread, item.state != .speaking {
			store.update(id: id) {
				$0.state = .unread
				$0.needsReplay = false
			}
		}
		asked.insert(id)
		isQueueHeld = false
		drainPausedUntil = .distantPast
		if case .speaking = state, speakingItemId != id { stopSpeaking() }
		drain(source: "play")
	}

	/// "Open" on an update: read on screen, in its task's thread, which counts as read.
	func open(item id: String) {
		guard let item = store.item(id: id), let taskId = item.taskId else { return }
		if item.state == .unread { store.update(id: id) { $0.state = .heard } }
		asked.remove(id)
		Log.info(message: "inbox: opened \(id) [\(item.name)] in the Threads window")
		onOpenTask?(taskId)
	}

	/// "Dismiss" on an update: it leaves the unread list and stays in the history.
	func dismiss(item id: String) {
		if speakingItemId == id { stopSpeaking(as: .skipped) }
		store.update(id: id) { $0.state = .dismissed }
		asked.remove(id)
		Log.info(message: "inbox: dismissed \(id)")
	}

	/// A spoken command about the inbox. False means it isn't one in this moment ("skip" with nothing queued is
	/// just a word), so it goes on as a request.
	private func handle(inboxCommand command: Intent.InboxCommand) -> Bool {
		switch command {
		case .whatDidIMiss:
			goIdle()
			readUpdates()
		case .skip:
			guard speakingItemId != nil || !store.pending.isEmpty || lastSpokenItemId != nil else { return false }
			goIdle()
			skipItem()
		case .clear:
			goIdle()
			clearUpdates()
		case .readAgain:
			guard let id = lastSpokenItemId, store.item(id: id) != nil else { return false }
			goIdle()
			play(item: id)
		}
		return true
	}

	/// "Skip": passes over what was being read (or was just interrupted) and goes to the next update.
	func skipItem() {
		if case .speaking = state, speakingItemId != nil {
			stopSpeaking(as: .skipped)
		} else if let id = lastSpokenItemId, store.item(id: id)?.state == .unread {
			store.update(id: id) { $0.state = .skipped }
		}
		isQueueHeld = false
		drainPausedUntil = .distantPast
		if let next = store.unread.first {
			asked.insert(next.id)
			Log.info(message: "inbox: skip -> \(next.id)")
			goIdle()
			drain(source: "skip")
		} else {
			Log.info(message: "inbox: skip: nothing else waiting")
			hud.notice(title: "That was the last one", icon: "tray", hideAfter: 1.6)
			goIdle(lingerSeconds: 1.6)
		}
	}

	/// "Clear updates": every unread update is dismissed (recoverable from the history).
	func clearUpdates() {
		let count = store.pending.count
		if case .speaking = state, speakingItemId != nil { stopSpeaking(as: .skipped) }
		store.dismissAllUnread()
		asked = []
		summaryIds = []
		isQueueHeld = false
		Log.info(message: "inbox: cleared \(count) update(s)")
		if state == .idle, count > 0 {
			hud.notice(
				title: count == 1 ? "Cleared 1 update" : "Cleared \(count) updates", detail: "They stay under Earlier",
				icon: "tray", hideAfter: 1.8)
		}
	}

	/// Unread items, in the order they will be told.
	var unreadItems: [InboxItem] { InboxItem.unread(in: inbox) }

	/// Waiting for you, including the one being read: what the badge says.
	var pendingCount: Int { store.pending.count }

	private func drainContext() -> DrainContext {
		let voice: DrainVoice
		switch state {
		case .starting: voice = .starting
		case .idle: voice = listening == nil ? .idle : .listening
		case .listening(.dictation): voice = .dictating
		case .listening: voice = .listening
		case .thinking: voice = .thinking
		case .speaking: voice = .speaking
		}
		return DrainContext(
			voice: voice, isTyping: hud.isTakingKeys, isHeld: isQueueHeld,
			isSilent: config.isSilentMode || !config.speaksResults || isPhoneInUse,
			now: Date(), pausedUntil: drainPausedUntil, announced: announced,
			summaryThreshold: max(2, config.resultSummaryThreshold),
			speechWindow: TimeInterval(max(1, config.resultSpeechMinutes)) * 60, asked: asked)
	}

	/// Starts the next unread item if Bol is free. Run on every state change and by the watchdog.
	private func drain(source: String) {
		guard hasStarted else { return }
		// An item marked as speaking with nothing playing would wait forever: it goes back in the queue.
		if speech == nil {
			for item in inbox where item.state == .speaking {
				Log.info(message: "inbox: \(item.id) was speaking with no speech: back to unread")
				store.update(id: item.id) { $0.state = .unread }
			}
		}
		switch drainDecision(context: drainContext(), queue: inbox) {
		case .wait:
			return
		case .speak(let id):
			if source == "watchdog" { Log.info(message: "inbox: watchdog started \(id): a state change was missed") }
			speakItem(id: id)
		case .speakSummary(let ids):
			speakSummary(ids: ids)
		case .showSilently(let id):
			showSilently(item: id)
		}
	}

	/// Runs the drain once the pause is over.
	private func scheduleDrain(after seconds: TimeInterval) {
		DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.05) { [weak self] in self?.drain(source: "pause") }
	}

	private func startDrainWatchdog() {
		drainWatchdog?.invalidate()
		drainWatchdog = Timer.scheduledTimer(withTimeInterval: Constants.drainWatchdogSeconds, repeats: true) {
			[weak self] _ in
			self?.drain(source: "watchdog")
		}
	}

	private func speakItem(id: String) {
		guard let item = store.item(id: id) else { return }
		store.update(id: id) { $0.state = .speaking }
		toldAloud.insert(id)
		lastSpokenItemId = id
		Log.info(
			message:
				"inbox: speak \(id) [\(item.name)]\(item.isError ? " error" : "") unread=\(unreadItems.count) text=\(InboxSpeech.spokenText(item: item))"
		)
		playEarcon(item.isError ? .error : .item)
		lastPrompt = item.name
		speak(
			text: InboxSpeech.spokenText(item: item), display: item.text, item: id,
			then: config.isFollowUpEnabled ? .followUp : nil)
	}

	/// Three or more results at once: how many, and which tasks. The items stay unread (and listed) until you ask.
	private func speakSummary(ids: [String]) {
		let items = ids.compactMap { store.item(id: $0) }
		guard !items.isEmpty else { return }
		announced.formUnion(ids)
		toldAloud.formUnion(ids)
		summaryIds = ids
		Log.info(message: "inbox: summary of \(ids.count): \(items.map(\.name).joined(separator: ", "))")
		playEarcon(.item)
		lastPrompt = "Updates"
		let lines = items.map { "\($0.name): \(InboxSpeech.firstClause(text: $0.text))" }.joined(separator: "\n")
		speak(
			text: InboxSpeech.summarySentence(items: items), display: lines,
			then: config.isFollowUpEnabled ? .followUp : nil)
	}

	/// Reads every unread update, newest last ("what did I miss", "yes" after a summary, the badge's Play).
	func readUpdates() {
		let waiting = store.unread
		Log.info(message: "inbox: read updates, \(waiting.count) unread")
		isQueueHeld = false
		summaryIds = []
		drainPausedUntil = .distantPast
		guard !waiting.isEmpty else {
			if state == .idle {
				hud.notice(title: "Nothing new", detail: "No updates waiting", icon: "tray", hideAfter: 1.8)
			}
			return
		}
		if state != .idle { stopSpeaking() }
		// Asked for: read them even in a quiet mode, one by one.
		asked.formUnion(waiting.map(\.id))
		drain(source: "asked")
	}

	private func playEarcon(_ earcon: Earcon) {
		if Self.isSpeechFaked { Log.info(message: "earcon: \(earcon)") } else { earcon.play() }
	}

	/// Silent mode (or results not read aloud): the result chimes, shows on the bar, and stays unread in the badge.
	private func showSilently(item id: String) {
		guard let item = store.item(id: id) else { return }
		// Chime and badge: it stays unread, and waits for you to open, play or dismiss it.
		announced.insert(id)
		Log.info(message: "inbox: quiet: chime and badge only \(id) [\(item.name)]")
		playEarcon(.launch)
		let reply = SpeechText.cleaned(text: item.text)
		lastReply = reply
		lastReplyText = item.text
		hud.replied(reply: item.text, prompt: item.name, hideAfter: readingSeconds(text: reply) + 2)
		onStateChange?()
		// Several finished at once: show the next after this one has been read.
		drainPausedUntil = Date().addingTimeInterval(readingSeconds(text: item.text) + 2.5)
		scheduleDrain(after: readingSeconds(text: item.text) + 2.5)
	}

	/// What happened to the item that was being read aloud.
	private enum SpeechOutcome {
		/// It played to the end.
		case finished
		/// Esc: this one is passed over, and kept in the history.
		case skipped
		/// You started talking over it.
		case interrupted
	}

	private func endSpeakingItem(_ outcome: SpeechOutcome) {
		guard let id = speakingItemId else { return }
		speakingItemId = nil
		guard let item = store.item(id: id) else { return }
		let heardMs = Int(Date().timeIntervalSince(speakingStartedAt) * 1000)
		let totalMs = Int(InboxSpeech.estimatedSeconds(text: InboxSpeech.spokenText(item: item)) * 1000)
		store.update(id: id) {
			switch outcome {
			case .finished:
				$0.state = .heard
			case .skipped:
				$0.state = .skipped
				$0.heardMs = heardMs
			case .interrupted:
				$0.state = InboxSpeech.outcome(afterBargeInHeardMs: heardMs, totalMs: totalMs)
				$0.heardMs = heardMs
				$0.needsReplay = $0.state == .unread
			}
		}
		Log.info(
			message:
				"inbox: \(id) -> \(store.item(id: id)?.state.rawValue ?? "?") (\(outcome)) unread=\(unreadItems.count)")
		onStateChange?()
	}

	/// The next item would start now if Bol were idle: it is the next thing you'll hear, so a follow-up
	/// window would only talk over the queue.
	private var hasQueuedSpeech: Bool {
		var context = drainContext()
		context.voice = .idle
		context.isTyping = false
		context.pausedUntil = .distantPast
		if case .speak = drainDecision(context: context, queue: inbox) { return true }
		return false
	}

	// MARK: Dictation

	/// The dictation key's gestures (see `DictationGesture`).
	private func handleDictation(output: DictationGesture.Output) {
		switch output {
		case .start:
			startDictating()
		case .lock:
			guard case .listening(.dictation) = state, let current = listening else { return }
			if !current.isRevealed {
				current.isRevealed = true
				if case .dictation(let app) = current.mode { hud.dictating(app: app, isLocked: true) }
				updateDucking()
			}
			hud.lockDictation()
		case .finish:
			if case .listening(.dictation) = state { finishListening() }
		case .discard:
			guard case .listening(.dictation) = state, let current = listening else { return }
			endListeningSession()  // not abortListening: a double-tap may follow this tap
			state = .idle
			if current.isRevealed {
				endDictation()
			} else {
				goIdle(lingerSeconds: 0)  // never shown: whatever the bar shows stays
				drain(source: "dictation ended")
			}
		}
	}

	private func startDictating() {
		switch state {
		case .starting, .listening:
			// Bol is already listening to you.
			dictationKeys.reset()
			return
		case .speaking:
			stopSpeaking()
		case .idle, .thinking:
			break
		}
		beginListening(mode: .dictation(app: NSWorkspace.shared.frontmostApplication?.localizedName))
	}

	private func paste(dictation text: String, app: String?) {
		guard !text.isEmpty else {
			endDictation()
			return
		}
		dictations.add(text: text, app: app)
		if Paster.paste(text: text) {
			endDictation()
		} else {
			goIdle()
			hud.error(
				title: "Copied, not pasted",
				detail: "Allow Bol under Privacy & Security → Accessibility to paste into apps. It's on your clipboard."
			)
		}
	}

	/// Pastes the last dictation again (its shortcut, ⌥⇧V by default, or the menu).
	func pasteLastDictation() {
		guard let last = dictations.last else {
			hud.notice(
				title: "Nothing dictated yet", detail: "Hold \(config.dictation.key.label) in any app and speak",
				icon: "text.cursor", hideAfter: 2)
			return
		}
		if !Paster.paste(text: last.text) {
			hud.error(
				title: "Copied, not pasted",
				detail: "Allow Bol under Privacy & Security → Accessibility to paste into apps. It's on your clipboard."
			)
		}
	}

	/// Back to whatever Bol was doing before the dictation.
	private func endDictation() {
		goIdle(lingerSeconds: 0)
		if state == .thinking {
			hud.thinking(prompt: lastPrompt)
		}
		drain(source: "dictation ended")
	}

	private func applyDictation(settings: DictationSettings) {
		dictationKeys.update(settings: settings)
		hud.model.dictationKey = settings.key.glyph
		if !settings.isEnabled, case .listening(.dictation) = state {
			abortListening()
			endDictation()
		}
	}

	// MARK: Speaking

	/// `display` is what the bar shows when it differs from what is said (an error's full text).
	private func speak(text: String, display: String? = nil, item id: String? = nil, then requested: ListenMode?) {
		// No mic connected: listening for a follow-up would only replace the reply with an error.
		let next = requested == .followUp && !AudioCapture.hasInputDevice && !Self.isSpeechFaked ? nil : requested
		stopSpeaking()
		let current = Speech()
		speech = current
		speakingItemId = id
		speakingStartedAt = Date()
		state = .speaking(then: next)
		lastReply = SpeechText.cleaned(text: text)
		lastReplyText = display ?? text
		hud.speaking(reply: lastReplyText, prompt: lastPrompt)
		play(text: text) { [weak self, weak current] in
			guard let self, let current, current === self.speech else { return }
			let finishedItem = self.speakingItemId.flatMap { id in self.inbox.first { $0.id == id } }
			self.stopSpeaking(as: .finished)
			if self.hasQueuedSpeech {
				// More is waiting: no follow-up window (it would talk over the queue). The next item comes after
				// a short pause; a follow-up opens only after the last one.
				self.drainPausedUntil = Date().addingTimeInterval(Constants.interItemPauseSeconds)
				self.goIdle(lingerSeconds: Constants.interItemPauseSeconds)
				self.scheduleDrain(after: Constants.interItemPauseSeconds)
			} else if let next {
				self.beginListening(mode: next)
			} else if let finishedItem, finishedItem.isError {
				self.hud.error(title: "Didn't work out", detail: "\(finishedItem.name): \(finishedItem.text)")
				self.goIdle(lingerSeconds: 8)
			} else {
				let linger = self.readingSeconds(text: self.lastReply)
				self.hud.replied(reply: self.lastReplyText, prompt: self.lastPrompt, hideAfter: linger)
				self.goIdle(lingerSeconds: linger)
			}
		}
	}

	/// Reads `text` aloud. Dev hooks can swap in a silent stand-in that takes as long as the speech would,
	/// so scripted tests run without audio (defaults BolDevFakeSpeech).
	private func play(text: String, completion: @escaping () -> Void) {
		guard Self.isSpeechFaked else {
			speaker.speak(text: text, config: config, completion: completion)
			return
		}
		let seconds = min(InboxSpeech.estimatedSeconds(text: SpeechText.cleaned(text: text)), 30) * Self.fakeSpeechScale
		fakeSpeech?.cancel()
		let work = DispatchWorkItem(block: completion)
		fakeSpeech = work
		DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
	}

	private var fakeSpeech: DispatchWorkItem?
	static var isSpeechFaked: Bool {
		UserDefaults.standard.bool(forKey: Constants.devHooksDefaultsKey)
			&& UserDefaults.standard.bool(forKey: Constants.devFakeSpeechDefaultsKey)
	}
	private static var fakeSpeechScale: Double {
		let scale = UserDefaults.standard.double(forKey: Constants.devFakeSpeechScaleDefaultsKey)
		return scale > 0 ? scale : 1
	}

	/// Silences the speaker. `outcome` is what that means for the inbox item being read, if any.
	private func stopSpeaking(as outcome: SpeechOutcome = .interrupted) {
		endSpeakingItem(outcome)
		fakeSpeech?.cancel()
		fakeSpeech = nil
		guard speech != nil else { return }
		speech = nil  // first, so the speaker's completion for it is ignored
		speaker.stop()
	}

	/// Silent mode: show the reply in the voice bar, no speech, no follow-up listening.
	private func showSilently(text: String) {
		lastReply = SpeechText.cleaned(text: text)
		lastReplyText = text
		hud.replied(reply: lastReplyText, prompt: lastPrompt, hideAfter: readingSeconds(text: lastReply) + 2)
		state = workingState
	}
}

/// What a short utterance means, when it's a reply rather than a request.
enum Intent {
	/// The whole utterance asks to move the running request to the background: "send it to the
	/// background", "background it", "keep going in the background".
	static func isBackgroundCommand(text: String) -> Bool {
		let words = normalized(text: text)
		let patterns = [
			"^(please )?((send|move|put|push|run|do|continue|finish|take) )?(it |this |that |the rest )?((to|in|into|on) )?(the )?background( it| this| that)?( please)?$",
			"^(keep going|keep working|carry on|continue|go on|work on it) in the background( please)?$",
		]
		return patterns.contains { words.range(of: $0, options: .regularExpression) != nil }
	}

	/// A request asked to run in the background from the start ("in the background, find…",
	/// "…and do it in the background"); returns the request without that part.
	static func backgroundRequest(text: String) -> String? {
		let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
		let patterns = [
			"^(?i)(in the background|in background|as a background task|background task)[,:.]?\\s+(?<request>.+)$",
			"^(?i)(?<request>.+?)[,.]?\\s+(and )?(do|run|handle) (it|this|that) (in the background|in background)[.!]?$",
			"^(?i)(?<request>.+?)[,.]?\\s+as a background task[.!]?$",
		]
		for pattern in patterns {
			guard let regex = try? NSRegularExpression(pattern: pattern),
				let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
				let range = Range(match.range(withName: "request"), in: trimmed)
			else { continue }
			let request = trimmed[range].trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
			if !request.isEmpty { return request }
		}
		return nil
	}

	/// A request asked to stay in the foreground ("in the foreground, …", "…, keep it in the
	/// foreground", "…, stay with me"); returns the request without that part.
	static func foregroundRequest(text: String) -> String? {
		let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
		let place = "(in the foreground|in foreground|in front of me|here with me|with me)"
		let patterns = [
			"^(?i)(in the foreground|in foreground|foreground|stay with me|keep it in the foreground)[,:.]?\\s+(?<request>.+)$",
			"^(?i)(?<request>.+?)[,.]?\\s+(and )?(do|run|keep|handle|show) (it|this|that) \(place)[.!]?$",
			"^(?i)(?<request>.+?)[,.]?\\s+(and )?(stay with me|in the foreground|in foreground)[.!]?$",
		]
		for pattern in patterns {
			guard let regex = try? NSRegularExpression(pattern: pattern),
				let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
				let range = Range(match.range(withName: "request"), in: trimmed)
			else { continue }
			let request = trimmed[range].trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
			if !request.isEmpty { return request }
		}
		return nil
	}

	private static func normalized(text: String) -> String {
		text.lowercased().components(separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted).joined()
			.split(separator: " ").joined(separator: " ")
	}

	/// Spoken commands about the updates waiting for you.
	enum InboxCommand: Equatable {
		/// "What did I miss", "read my updates": every unread one is read out.
		case whatDidIMiss
		/// "Skip": on to the next.
		case skip
		/// "Clear updates": dismiss them all.
		case clear
		/// "Read it again": the last one, from the start.
		case readAgain
	}

	/// The whole utterance is one of the inbox commands. A request that merely contains these words isn't.
	static func inboxCommand(text: String) -> InboxCommand? {
		let words = normalized(text: text)
		let lead = "^(ok |okay |please |hey |bol )*"
		let tail = "( please| bol| now| thanks)*$"
		let patterns: [(InboxCommand, String)] = [
			(
				.whatDidIMiss,
				lead
					+ "(what did i miss|what have i missed|what did i miss while i was (away|gone|out|busy)|do i have any updates|any updates|(read|play|tell me|give me|show me) (me )?(my |the |any |all )?(new |unread )?(updates|notifications|results)( to me| out)?|read (them|everything|it all) (to me|out|out loud)|updates)"
					+ tail
			),
			(
				.skip,
				lead
					+ "(skip|skip (it|this|that|this one|that one|this update)|next|next one|next update|next item|skip to the next( one)?)"
					+ tail
			),
			(
				.clear,
				lead
					+ "((clear|dismiss|delete|clear out|dismiss all|clear all)( of)?( all)?( my| the| these| those)?( all)?( updates| notifications| results| unread| inbox| the inbox)|mark (them|all|everything|all of them|my updates) (as )?read)"
					+ tail
			),
			(
				.readAgain,
				lead
					+ "(read (it|that|this|that one|the last (one|update|result)) (again|one more time|once more)|play (it|that|that one) again|say that update again|read the last update)"
					+ tail
			),
		]
		return patterns.first { words.range(of: $0.1, options: .regularExpression) != nil }?.0
	}

	/// What you said back to "Three tasks finished… want them one by one?".
	enum SummaryReply: Equatable {
		case readThem
		case later
	}

	static func summaryReply(text: String) -> SummaryReply? {
		let words = normalized(text: text)
		let yes =
			"^(ok |okay |please |bol )*(yes|yeah|yep|yup|sure|go ahead|go on|do it|read (them|it|those|all)( out)?|one by one|read them one by one|yes please|that would be great|why not)( please| one by one| bol| now)*$"
		let later =
			"^(ok |okay |please |bol )*(later|not now|no|nope|not yet|no thanks|no thank you|maybe later|hold (them|on)|leave (them|it)( for later| alone)?|skip (them|it)|dismiss them|i will check later)( please| for now| bol| thanks)*$"
		if words.range(of: yes, options: .regularExpression) != nil { return .readThem }
		if words.range(of: later, options: .regularExpression) != nil { return .later }
		return nil
	}

	/// The whole utterance is a stop phrase ("stop", "never mind that"). A request that merely starts
	/// with one ("Stop the music and open Notes", "Never mind, what's 12 plus 30?") is a request.
	static func isStopCommand(text: String) -> Bool {
		normalized(text: text).range(
			of:
				"^(ok |okay |please |bol )*(stop|cancel|never ?mind|forget it|forget that|abort|shut up|be quiet|quiet)( it| that| this| please| now| talking| everything| bol)*$",
			options: .regularExpression) != nil
	}
}
