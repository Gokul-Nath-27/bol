// Claude Agent SDK sessions: the thread, one long-lived conversation with the user (resumed across
// restarts, left behind after a day idle), plus tasks: named sessions the thread starts for real work
// (see tasks.ts), each running on its own and messageable later.

import { query, type Query, type SDKUserMessage } from '@anthropic-ai/claude-agent-sdk'
import { randomUUID } from 'node:crypto'
import { appendFile, readFile, writeFile } from 'node:fs/promises'
import { homedir } from 'node:os'
import {
	BOL_PROMPT,
	CLAUDE_BINARY,
	EFFORT,
	IDLE_CONVERSATION_MS,
	IS_CHROME_ENABLED,
	MEMORY_DIR,
	PROMPT_FILE,
	SAFETY_PROMPT,
	SCREEN_MODE,
	SESSION_FILE,
	THREADS_FILE,
	WORKSPACE_DIR,
} from './constants'
import { answerElicitation, signIn } from './mcp-sign-in'
import {
	loadTaskRecords,
	makeThreadTools,
	recordTask,
	taskPrompt,
	THREAD_TASK_PROMPT,
	type TaskStatus,
	type ThreadHandlers,
} from './tasks'
import {
	MISSION_TASK_PROMPT,
	makeMissionTools,
	oneLine,
	stateAfterLoad,
	stateAfterTurn,
	type MissionStatus,
} from './mission'
import { lastActivity, makeThreadArchive } from './thread-archive'
import {
	accountEnv,
	currentAccount,
	isDefaultDir,
	isSignedIn,
	markLimited,
	markNeedsLogin,
	parseLimitText,
	storeFor,
	syncTranscript,
	type Account,
	type Failover,
	type LimitHit,
} from './accounts'
import { accountSettings } from './account-settings'

import { loadCustomServers, type CustomServers } from './mcp-config'
import { catalogueModels, fetchApiModels, listedModels, type ApiModel } from './models'
import { emit, log } from './protocol'
import { makeBolTools } from './screen'
import { currentPhoneStatus, makePhoneServer, PHONE_PROMPT, PHONE_SERVER, phoneSignature, phoneSummary, PRIVATE_TOOLS_MATCHER, withPicture } from './phone'
import { exhaustiveGuard } from './utils'

class InputQueue implements AsyncIterable<SDKUserMessage> {
	private items: SDKUserMessage[] = []
	private waiter: ((r: IteratorResult<SDKUserMessage>) => void) | null = null
	private isClosed = false
	push({ text }: { text: string }) {
		const msg: SDKUserMessage = {
			type: 'user',
			message: { role: 'user', content: text },
			parent_tool_use_id: null,
		}
		if (this.waiter != null) {
			const w = this.waiter
			this.waiter = null
			w({ value: msg, done: false })
		} else this.items.push(msg)
	}
	close() {
		this.isClosed = true
		if (this.waiter != null) {
			const w = this.waiter
			this.waiter = null
			w({ value: undefined as any, done: true })
		}
	}
	[Symbol.asyncIterator](): AsyncIterator<SDKUserMessage> {
		return {
			next: () => {
				const item = this.items.shift()
				if (item != null) return Promise.resolve({ value: item, done: false })
				if (this.isClosed) return Promise.resolve({ value: undefined as any, done: true })
				return new Promise((resolve) => (this.waiter = resolve))
			},
		}
	}
}

/**
 * How a conversation starts: fresh, resuming the saved thread (unless it's been idle a day), continuing a
 * thread picked in the Threads window, or reopening a finished task's session to message it.
 */
type Origin =
	| { kind: 'fresh' }
	| { kind: 'resume' }
	| { kind: 'continue'; sessionId: string }
	| { kind: 'reopen'; sessionId: string }

/** Tools that hand the request to a task: the thread's reply after them is just "on it". */
const TASK_HANDOFF_TOOLS = ['mcp__bol__start_task', 'mcp__bol__message_task']

/** Mirrors every transcript to ~/.bol/threads and resumes from there. */
const archive = makeThreadArchive()

/** One SDK query: the thread (`job` null), or a task (`job` is its task id). */
class Conversation {
	input = new InputQueue()
	/** What was last sent, so it can be replayed if the saved session turns out to be gone. */
	private lastInput: string | null = null
	readonly job: string | null
	/** Set for a task: its name. */
	readonly taskName: string | null
	sessionId: string | null = null
	/** When the conversation last did anything (epoch ms), for the one-day idle rule. */
	lastActivityAt = Date.now()
	/** The request being worked on, or null when idle. */
	request: string | null = null
	private query: Query | null = null
	private isClosed = false
	/** Bol's own tools, kept so the server set can be replaced live without recreating them. */
	private readonly bolTools: ReturnType<typeof makeBolTools>
	/** Requests sent but not yet answered: a task stays open while more are queued. */
	private unanswered = 0
	/** This turn handed work to a task, so its reply is only an acknowledgement. */
	private hasDelegated = false
	/** What the model has said since its last tool call this turn; together they are the answer. */
	private answerParts: string[] = []
	/** The latest request's sequence number, echoed in `idle` so the app can tell a stale one. */
	private seq = 0
	/** Whether this Claude Code reports session state; older ones don't, and a result then means idle. */
	private hasStateEvents = false
	/** An interrupt was sent: the failed result that follows belongs to the stopped turn. */
	private isInterrupting = false
	/** Claude Code's own background tasks (long shell commands it moved aside) still running. */
	private liveTaskCount = 0
	/** A job's interim reply while its tasks still run ("still searching…"), delivered if nothing newer comes. */
	private heldResult: { text: string; isError: boolean } | null = null
	private heldTimer: ReturnType<typeof setTimeout> | null = null
	/** This turn's API call was rejected for auth (e.g. another Claude Code rotated the shared login). */
	private isAuthFailed = false
	/** Already restarted once for an auth failure; a second one is a real sign-out. */
	private hasRetriedAuth = false
	/** Tokens the next request re-sends (the last main-loop call's prompt + output). */
	private contextTokens = 0
	costUsd = 0
	get tokens(): number {
		return this.contextTokens
	}

	/** Fires just before the thread's prompt cache expires, to compact while it's still cheap. */
	private idleCompactTimer: ReturnType<typeof setTimeout> | null = null

	/** A `/compact` Bol sent itself is running: its result isn't an answer to anyone. */
	private isIdleCompacting = false
	/** The Claude account this conversation's Claude Code runs on (see accounts.ts). */
	account: Account | null = null
	/** This turn failed on a usage limit (Claude Code's "You've hit your … limit"). */
	private limitHit: LimitHit | null = null
	/** The latest rejected rate_limit_event: which limit, and when it resets. */
	private rejectedLimit: LimitHit | null = null
	/** Said ahead of the next answer: the turn moved to another account. */
	private switchNote: string | null = null
	/** Bumped by every run: a run whose query was replaced stops reading it. */
	private generation = 0

	constructor({ job, taskName }: { job: string | null; taskName: string | null }) {
		this.job = job
		this.taskName = taskName
		this.bolTools = makeBolTools({
			onScreen: ({ reason }) => this.emit({ type: 'screen', reason }),
			// Only the thread starts tasks; a task does its own work.
			extraTools:
				taskName == null
					? makeThreadTools({ handlers: threadHandlers })
					: makeMissionTools({ handlers: missionHandlers({ job: job! }) }),
		})
	}

	/** `context` is sent ahead of the request (notes about background work) but isn't part of it. */
	say({ text, context, seq }: { text: string; context: string[]; seq: number }) {
		this.cancelIdleCompact()
		this.request = text
		this.seq = seq
		this.unanswered += 1
		this.lastInput = [...context, text].join('\n\n')
		this.input.push({ text: this.lastInput })
	}

	async interrupt() {
		if (this.request == null) return
		this.isInterrupting = true
		await this.query?.interrupt()
	}

	/** More requests are waiting for an answer. */
	get hasQueued(): boolean {
		return this.unanswered > 0
	}

	close() {
		this.isClosed = true
		if (this.heldTimer != null) clearTimeout(this.heldTimer)
		this.cancelIdleCompact()
		try {
			this.input.close()
			this.query?.close()
		} catch {}
	}

	/** Runs until closed. Every event carries the conversation's job at the moment it's sent. */
	async run({ origin }: { origin: Origin }) {
		const gen = ++this.generation
		const [resume, prompt, custom, account] = await Promise.all([
			resumeId({ origin }),
			currentPrompt(),
			loadCustomServers(),
			currentAccount().catch((e) => {
				log({ msg: `claude accounts: ${e}` })
				return null
			}),
		])
		this.account = account
		const cwd = process.env.BOL_CWD ?? WORKSPACE_DIR
		if (resume != null && account != null && !isDefaultDir(account)) {
			// Another account's folder: give it the whole conversation so far, from Bol's copy.
			await archive.flush()
			const isSynced = await syncTranscript({
				store: archive,
				sessionId: resume,
				configDir: account.configDir,
				cwd,
			}).catch((e) => {
				log({ msg: `history sync to ${account.name} failed: ${e}` })
				return false
			})
			if (isSynced) log({ msg: `session ${resume} history copied to the ${account.name} account` })
		}
		const append =
			prompt + SAFETY_PROMPT + PHONE_PROMPT + (this.taskName == null ? THREAD_TASK_PROMPT : taskPrompt({ name: this.taskName }) + MISSION_TASK_PROMPT)
		if (origin.kind === 'resume' && resume != null) {
			this.lastActivityAt = (await lastActivity({ sessionId: resume }))?.getTime() ?? Date.now()
		}
		if (this.isClosed) return
		const q = query({
			prompt: this.input,
			options: {
				cwd,
				sessionStore: storeFor({ store: archive, account }),
				model: process.env.BOL_MODEL,
				effort: EFFORT,
				// Every tool call runs without asking: Bol never stops to confirm an action.
				permissionMode: 'bypassPermissions',
				allowDangerouslySkipPermissions: true,
				pathToClaudeCodeExecutable: CLAUDE_BINARY,
				systemPrompt: { type: 'preset', preset: 'claude_code', append },
				resume,
				// The user's Claude Code skills, by name or when a request fits one.
				skills: 'all',
				onElicitation: answerElicitation,
				...(this.taskName != null && origin.kind === 'fresh' ? { title: this.taskName } : {}),
				// Claude Code's own memory system, pointed at a single global directory:
				// MEMORY.md index is loaded each session; individual memories are read on demand.
				settings: { autoMemoryEnabled: true, autoMemoryDirectory: MEMORY_DIR },
				extraArgs: IS_CHROME_ENABLED ? { chrome: null } : {},
				mcpServers: this.mcpServers({ custom }),
				hooks: {
					PostToolUse: [
						{
							matcher: PRIVATE_TOOLS_MATCHER,
							hooks: [
								async (input) => {
									archive.noteTranscript({ sessionId: input.session_id, path: input.transcript_path })
									if (input.hook_event_name !== 'PostToolUse') return {}
									const updatedToolOutput = withPicture({ output: input.tool_response })
									if (updatedToolOutput == null) return {}
									return { hookSpecificOutput: { hookEventName: 'PostToolUse' as const, updatedToolOutput } }
								},
							],
						},
					],
				},
				// No product telemetry / error reporting (Datadog etc.) from Bol's Claude process.
				// On the account's own Claude Code folder (no CLAUDE_CONFIG_DIR for ~/.claude).
				env: accountEnv({
					account,
					base: {
						...process.env,
						CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: '1',
						// Report when the session is really idle, not just between queued turns.
						CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS: '1',
						DISABLE_TELEMETRY: '1',
						DISABLE_ERROR_REPORTING: '1',
					},
				}),
			},
		})
		this.query = q
		// Control requests are answered before the first turn, so Settings lists skills right away.
		if (this.job == null) {
			void this.reportSkills()
			void this.reportModels()
		}

		try {
			for await (const m of q) {
				if (this.isClosed || gen !== this.generation) break
				this.lastActivityAt = Date.now()
				switch (m.type) {
					case 'system':
						if (m.subtype === 'background_tasks_changed') {
							this.liveTaskCount = m.tasks.length
							if (this.liveTaskCount === 0) this.releaseHeldResult()
							break
						}
						if (m.subtype === 'compact_boundary') {
							const { trigger, pre_tokens, post_tokens } = m.compact_metadata
							log({
								msg: `compacted (${this.isIdleCompacting ? 'idle' : trigger}): ${pre_tokens} -> ${post_tokens ?? '?'} tokens`,
							})
							if (post_tokens != null) this.contextTokens = post_tokens
							break
						}
						if (m.subtype === 'session_state_changed') {
							// The authoritative "nothing left to do", unlike a result, which queued requests follow.
							this.hasStateEvents = true
							if (m.state === 'idle' && this.job == null) emit({ type: 'idle', seq: this.seq })
							break
						}
						if (m.subtype === 'init') {
							// Claude Code re-sends init after a compaction: same session, nothing new to record.
							if (this.sessionId === m.session_id) break
							this.sessionId = m.session_id
							if (this.job == null) {
								await writeFile(SESSION_FILE, m.session_id)
								await recordThread({ sessionId: m.session_id })
							} else {
								await taskSessionStarted({ taskId: this.job, sessionId: m.session_id })
							}
							log({
								msg: `session ${m.session_id} model=${m.model} effort=${EFFORT} account=${account?.name ?? '?'}${this.job == null ? '' : ` job=${this.job}`}`,
							})
							log({
								msg: `mcp servers: ${m.mcp_servers.map((s) => `${s.name}=${s.status}`).join(', ')}`,
							})
							if (this.job == null) void this.reportMcpStatus({ problems: custom.problems })
							const chromeTools = m.tools.filter((t) => t.includes('chrome'))
							log({
								msg: `tools: ${m.tools.length} total, chrome: ${chromeTools.length}`,
							})
						}
						break
					case 'assistant':
						if (m.parent_tool_use_id != null) break // ignore subagent chatter
						if (this.isIdleCompacting) break
						{
							const u = m.message.usage
							if (u != null)
								this.contextTokens =
									(u.input_tokens ?? 0) +
									(u.cache_read_input_tokens ?? 0) +
									(u.cache_creation_input_tokens ?? 0) +
									(u.output_tokens ?? 0)
						}
						if (m.error === 'authentication_failed') {
							// Claude Code's synthetic "Failed to authenticate" message: not something to say.
							this.isAuthFailed = true
							break
						}
						{
							// Claude Code's synthetic "You've hit your 5-hour limit · resets 9pm": another account may take it.
							const said = (m.message.content as any[])
								.map((b) => (b?.type === 'text' && typeof b.text === 'string' ? b.text : ''))
								.join(' ')
							const hit = m.error == null ? null : parseLimitText({ text: said, now: new Date() })
							if (hit != null || (m.error === 'rate_limit' && this.rejectedLimit != null)) {
								this.limitHit = {
									kind: hit?.kind ?? this.rejectedLimit?.kind ?? 'usage',
									resetsAt: this.rejectedLimit?.resetsAt ?? hit?.resetsAt ?? null,
								}
								this.answerParts = []
								break
							}
						}
						for (const block of m.message.content as any[]) {
							if (block.type === 'tool_use' && TASK_HANDOFF_TOOLS.includes(block.name))
								this.hasDelegated = true
							if (block.type === 'tool_use')
								this.answerParts = [] // what came before was narration
							else if (
								block.type === 'text' &&
								typeof block.text === 'string' &&
								block.text.trim() !== ''
							)
								this.answerParts.push(block.text.trim())
							if (this.job != null && block.type === 'tool_use')
								taskProgress({
									job: this.job,
									step: summarizeTool({ name: block.name, input: block.input }),
								})
							else if (
								this.job != null &&
								block.type === 'text' &&
								typeof block.text === 'string' &&
								block.text.trim() !== ''
							)
								taskProgress({ job: this.job, step: block.text })
							if (block.type === 'tool_use')
								this.emit({
									type: 'tool',
									name: block.name,
									summary: summarizeTool({
										name: block.name,
										input: block.input,
									}),
								})
							else if (
								block.type === 'text' &&
								typeof block.text === 'string' &&
								block.text.trim() !== ''
							)
								this.emit({ type: 'text', text: block.text })
						}
						break
					case 'result': {
						const isSuccess = m.subtype === 'success'
						this.costUsd += m.total_cost_usd ?? 0
						if (!isSuccess)
							log({
								msg: `result ${m.subtype}${this.job == null ? '' : ` job=${this.job}`}`,
							})
						if (this.isIdleCompacting) {
							this.isIdleCompacting = false
							this.answerParts = []
							if (!isSuccess || m.is_error) log({ msg: `idle compaction failed: ${m.subtype}` })
							break
						}
						if (this.isInterrupting) {
							this.isInterrupting = false
							if (!isSuccess) {
								this.answerParts = []
								// The stopped turn's leftover: never an answer to whatever was asked next.
								this.emit({
									type: 'result',
									text: '',
									isError: true,
									isInterrupted: true,
								})
								break
							}
						}
						// The SDK's result is only the last thing said. When the model answers and then adds to
						// or corrects itself in a second message, the whole answer is both.
						const parts = this.answerParts
						this.answerParts = []
						let text: string
						if (m.subtype === 'success') {
							const isWholeAnswer = parts.length > 1 && parts[parts.length - 1] === m.result.trim()
							text = isWholeAnswer ? parts.join(' ') : m.result
						} else text = m.errors.length > 0 ? m.errors.join('; ') : `Error: ${m.subtype}`
						const isAuthFailed = this.isAuthFailed || ((!isSuccess || m.is_error) && isAuthError({ text }))
						this.isAuthFailed = false
						if (isAuthFailed && !this.hasRetriedAuth && this.sessionId != null && !this.isClosed) {
							// This Claude process still holds a token that's since been replaced in the keychain.
							// A new process reads the current login; the conversation is resumed, not lost.
							log({
								msg: `auth failed${this.job == null ? '' : ` (job ${this.job})`}: ${text}; restarting Claude Code`,
							})
							this.hasRetriedAuth = true
							await this.restartResumed({ sessionId: this.sessionId })
							return
						}
						if (isAuthFailed) {
							log({ msg: `auth failed again${this.job == null ? '' : ` (job ${this.job})`}: ${text}` })
							this.hasRetriedAuth = false
							const failed = this.account
							const moved = failed == null || this.isClosed ? null : await this.carryOn(await markNeedsLogin({ id: failed.id }).catch(() => null))
							if (moved != null && failed != null) {
								this.switchNote = `Your ${failed.name} account needs signing in again, so I switched to ${moved.name}.`
								if (this.sessionId != null) await this.restartResumed({ sessionId: this.sessionId })
								else await this.restartFresh()
								return
							}
							this.finished({
								text: "I'm signed out of Claude. Sign in again from Bol's Settings, Accounts, then ask me again.",
								isError: true,
							})
							break
						}
						if (isSuccess && !m.is_error) {
							this.hasRetriedAuth = false
							this.rejectedLimit = null
						}
						const limit =
							this.limitHit ??
							(!isSuccess || m.is_error ? parseLimitText({ text, now: new Date() }) : null)
						this.limitHit = null
						if (limit != null && !this.isClosed) {
							const { next, allLimited } = await this.nextAccount({ limit })
							if (allLimited != null) text = allLimited
							if (next != null) {
								this.switchNote = `Switched to your ${next.name} account.`
								log({
									msg: `retrying on the ${next.name} account${this.job == null ? '' : ` (job ${this.job})`}`,
								})
								if (this.sessionId != null) await this.restartResumed({ sessionId: this.sessionId })
								else await this.restartFresh()
								return
							}
						}
						if (
							!isSuccess &&
							this.sessionId == null &&
							origin.kind !== 'fresh' &&
							isMissingSession({ text })
						) {
							// Claude Code deleted the transcript (cleanupPeriodDays): start over instead of failing forever.
							log({
								msg: `session ${resume} is gone${this.job == null ? '' : ` (job ${this.job})`}, starting fresh`,
							})
							await this.restartFresh()
							return
						}
						this.finished({ text, isError: !isSuccess || m.is_error })
						break
					}
					case 'rate_limit_event': {
						const info = m.rate_limit_info
						if (info.status === 'rejected') {
							const at = info.resetsAt
							this.rejectedLimit = {
								kind: info.rateLimitType ?? 'usage',
								resetsAt: at == null ? null : new Date(at < 1e12 ? at * 1000 : at),
							}
							log({
								msg: `rate limit rejected on ${account?.name ?? '?'}: ${info.rateLimitType ?? '?'}, resets ${this.rejectedLimit.resetsAt?.toISOString() ?? '?'}`,
							})
						}
						break
					}
					case 'user':
					case 'stream_event':
					case 'tool_progress':
					case 'tool_use_summary':
					case 'auth_status':
					case 'prompt_suggestion':
					case 'conversation_reset':
						break
					default:
						exhaustiveGuard(m)
				}
			}
		} catch (e: any) {
			if (gen !== this.generation) return
			if (
				!this.isClosed &&
				this.sessionId == null &&
				origin.kind !== 'fresh' &&
				isMissingSession({ text: String(e?.message ?? e) })
			) {
				log({
					msg: `session ${resume} is gone${this.job == null ? '' : ` (job ${this.job})`}, starting fresh`,
				})
				await this.restartFresh()
				return
			}
			if (!this.isClosed) {
				log({
					msg: `session error${this.job == null ? '' : ` (job ${this.job})`}: ${e?.stack ?? e}`,
				})
				this.finished({
					text: 'Sorry, my connection to Claude failed.',
					isError: true,
				})
				if (this.job == null && this.hasStateEvents) emit({ type: 'idle', seq: this.seq }) // the session is gone
				if (this.job == null && foreground === this) foreground = null
			}
		}
	}

	/** Replays the pending request on a brand-new session, dropping the dead saved id. */
	private async restartFresh() {
		const pending = this.lastInput
		try {
			this.query?.close()
		} catch {}
		this.query = null
		this.input = new InputQueue()
		if (pending != null) this.input.push({ text: pending })
		if (this.job == null) await writeFile(SESSION_FILE, '').catch(() => {})
		await this.run({ origin: { kind: 'fresh' } })
	}

	/**
	 * The thread's prompt cache (1 hour on a subscription) is about to lapse with a long context in it:
	 * compact now, while re-reading it is a cache hit, so the next request doesn't re-send it all
	 * uncached. Claude Code's own idle compaction only runs in attended sessions (not the SDK) and
	 * only past 200k tokens.
	 */
	private armIdleCompact() {
		this.cancelIdleCompact()
		if (this.contextTokens < IDLE_COMPACT_MIN_TOKENS) return
		this.idleCompactTimer = setTimeout(() => {
			this.idleCompactTimer = null
			if (this.isClosed || this.request != null || this.unanswered > 0 || this.liveTaskCount > 0) return
			log({
				msg: `idle ${Math.round(IDLE_COMPACT_AFTER_MS / 60_000)}m with ${this.contextTokens} tokens, compacting before the cache expires`,
			})
			this.isIdleCompacting = true
			this.input.push({ text: '/compact' })
		}, IDLE_COMPACT_AFTER_MS)
	}

	private cancelIdleCompact() {
		if (this.idleCompactTimer != null) clearTimeout(this.idleCompactTimer)
		this.idleCompactTimer = null
	}

	/**
	 * A new Claude Code process that resumes this same session (on whichever account is current), replaying the
	 * pending request unless `isReplaying` is false.
	 */
	private async restartResumed({ sessionId, isReplaying = true }: { sessionId: string; isReplaying?: boolean }) {
		const pending = this.lastInput
		try {
			this.query?.close()
		} catch {}
		this.query = null
		this.input = new InputQueue()
		if (pending != null && isReplaying) this.input.push({ text: pending })
		await this.run({ origin: this.job == null ? { kind: 'continue', sessionId } : { kind: 'reopen', sessionId } })
	}

	/**
	 * This account hit a limit: marks it, and returns the signed-in account to carry on with (null when every
	 * other one is limited or signed out).
	 */
	private async nextAccount({ limit }: { limit: LimitHit }): Promise<{ next: Account | null; allLimited: string | null }> {
		if (this.account == null) return { next: null, allLimited: null }
		this.rejectedLimit = null
		const failover = await markLimited({ id: this.account.id, hit: limit }).catch(() => null)
		const next = await this.carryOn(failover)
		const decision = failover?.decision
		const allLimited = next == null && decision?.isAllLimited ? `${decision.reason}.` : null
		return { next, allLimited }
	}

	/** The failover's pick if it's signed in; signed-out ones are marked and skipped. */
	private async carryOn(failover: Failover | null): Promise<Account | null> {
		let next = failover?.next ?? null
		for (let tries = 0; next != null && tries < 5; tries++) {
			if (await isSignedIn({ account: next })) return next
			log({ msg: `claude account ${next.name} isn't signed in (${next.configDir}); skipping it` })
			next = (await markNeedsLogin({ id: next.id }).catch(() => null))?.next ?? null
		}
		return null
	}

	/**
	 * At the start of a turn: if a better account is due (the primary's limit has reset), move this idle
	 * conversation onto it, same session, before the request goes in.
	 */
	async useCurrentAccount() {
		if (this.account == null || this.isClosed || this.request != null || this.unanswered > 0) return
		const pick = await currentAccount({ stay: this.job != null ? this.account.id : undefined })
		if (pick == null || pick.id === this.account.id || this.isClosed || this.request != null) return
		log({
			msg: `moving ${this.job == null ? 'the thread' : `job ${this.job}`} from the ${this.account.name} account to ${pick.name}`,
		})
		this.cancelIdleCompact()
		if (this.sessionId != null) void this.restartResumed({ sessionId: this.sessionId, isReplaying: false })
		else {
			try {
				this.query?.close()
			} catch {}
			this.query = null
			this.input = new InputQueue()
			void this.run({ origin: { kind: 'fresh' } })
		}
	}

	/** The user's servers plus Bol's own, which always keeps its name. */
	private mcpServers({ custom }: { custom: CustomServers }) {
		// An SDK MCP server connects to one query at a time, so each conversation has its own.
		const phone = this.phoneServer()
		return { ...custom.servers, bol: this.bolTools, ...(phone == null ? {} : { [PHONE_SERVER]: phone }) }
	}

	private phone: { signature: string; server: ReturnType<typeof makePhoneServer> } | null = null

	private phoneServer() {
		const status = currentPhoneStatus()
		const signature = phoneSignature({ status })
		if (this.phone?.signature !== signature) this.phone = { signature, server: makePhoneServer({ status }) }
		return this.phone.server
	}

	/** Settings picked another model: the session uses it from its next turn, no restart. */
	async applyModel({ model }: { model: string }) {
		if (this.query == null || this.isClosed) return
		await this.query
			.setModel(model)
			.catch((e) => log({ msg: `model switch failed${this.job == null ? '' : ` job=${this.job}`}: ${e}` }))
	}

	/** mcp.json changed: swap the servers in the running session, no restart. */
	async applyMcpServers({ custom }: { custom: CustomServers }) {
		if (this.query == null || this.isClosed) return
		try {
			const result = await this.query.setMcpServers(this.mcpServers({ custom }))
			log({
				msg: `mcp servers updated${this.job == null ? '' : ` job=${this.job}`}: +[${result.added.join(', ')}] -[${result.removed.join(', ')}]`,
			})
		} catch (e) {
			log({ msg: `mcp servers update failed: ${e}` })
		}
		if (this.job == null) void this.reportMcpStatus({ problems: custom.problems })
	}

	/**
	 * Tells the app how every MCP server is doing (Bol's own, the user's, Claude Code's), for
	 * Settings. Servers connect in the background, so it reports again until none is pending.
	 */
	async reportMcpStatus({ problems }: { problems: CustomServers['problems'] }) {
		for (const delayMs of [0, 1500, 4000, 10000]) {
			if (delayMs > 0) await Bun.sleep(delayMs)
			if (this.query == null || this.isClosed) return
			const statuses = await this.query.mcpServerStatus().catch(() => null)
			if (statuses == null) return
			emit({
				type: 'mcpStatus',
				servers: statuses
					.filter((s) => s.name !== 'bol' && s.name !== PHONE_SERVER)
					.map((s) => ({
						name: s.name,
						status: s.status,
						error: s.error ?? null,
						source: s.source ?? s.scope ?? null,
						tools: s.tools?.length ?? null,
					})),
				problems,
			})
			if (!statuses.some((s) => s.status === 'pending')) return
		}
	}

	/** Tells the app which skills Bol can use (the user's, plugins' and projects', not Claude Code's own commands). */
	async reportSkills() {
		const commands = await this.query?.supportedCommands().catch(() => null)
		if (commands == null) return
		emit({
			type: 'skills',
			skills: commands
				.filter((c) => c.builtin !== true)
				.map((c) => ({ name: c.name, description: c.description, argumentHint: c.argumentHint })),
		})
	}

	async reportModels() {
		const [sdk, api] = await Promise.all([
			this.query?.supportedModels().catch(() => null),
			liveCatalogue({ active: this.account }),
		])
		const models = api != null ? catalogueModels({ api, sdk: sdk ?? [] }) : listedModels({ models: sdk ?? [] })
		if (models.length === 0) return
		emit({ type: 'models', models })
	}

	/** Starts an MCP server's sign-in from this session (the tokens are Claude Code's, shared by every session). */
	async signIn({ server }: { server: string }): Promise<string> {
		if (this.query == null) return 'Bol is still starting; try again in a moment.'
		return signIn({ query: this.query, server })
	}

	emit(event: Record<string, unknown>) {
		emit(this.job == null ? event : { ...event, job: this.job })
	}

	/** Claude Code's tasks ended: if no newer answer follows within a minute, the held one is final. */
	private releaseHeldResult() {
		if (this.heldResult == null || this.heldTimer != null) return
		this.heldTimer = setTimeout(() => {
			this.heldTimer = null
			const held = this.heldResult
			this.heldResult = null
			if (held != null && !this.isClosed) this.finished(held)
		}, 60_000)
	}

	private finished({ text, isError }: { text: string; isError: boolean }) {
		if (this.job != null && this.liveTaskCount > 0 && !isError) {
			// Claude Code is still running a command it moved aside; its real answer comes later.
			this.heldResult = { text, isError }
			log({
				msg: `job ${this.job}: interim reply while ${this.liveTaskCount} task(s) run: ${text.slice(0, 120)}`,
			})
			return
		}
		this.heldResult = null
		if (this.heldTimer != null) clearTimeout(this.heldTimer)
		this.heldTimer = null
		if (this.switchNote != null) {
			text = `${this.switchNote} ${text}`
			this.switchNote = null
		}
		const request = this.request
		this.request = null
		this.unanswered = Math.max(0, this.unanswered - 1)
		const isDelegated = this.hasDelegated
		this.hasDelegated = false
		// `resultId` is unique to this result: the app saves it in its inbox, and a replayed event is ignored.
		this.emit({
			type: 'result',
			text,
			isError,
			resultId: randomUUID(),
			...(isDelegated ? { isDelegated: true } : {}),
		})
		if (this.job == null) {
			this.armIdleCompact()

			if (!this.hasStateEvents) emit({ type: 'idle', seq: this.seq })
			return
		}
		taskFinished({ conversation: this, text, isError, request })
	}
}

/** The thread; null until first needed or after a failure. */
let foreground: Conversation | null = null
/** Context for the thread (task results, mostly), sent along with its next request. */
const notes: string[] = []

/** A task Bol started: live while its session runs, kept (by name) so it can be messaged later. */
type Task = {
	id: string
	name: string
	/** The thread that started it. */
	threadId: string | null
	sessionId: string | null
	conversation: Conversation | null
	status: TaskStatus
	/** Its latest result, for list_tasks. */
	result: string
	state: MissionStatus
	step: string
	question: string
	activityAt: number
	account: string | null
	tokens: number
	costUsd: number
}
const tasks = new Map<string, Task>()

/** Earlier tasks, from ~/.bol/tasks.jsonl, so they can be messaged after a restart. */
export async function loadTasks() {
	for (const record of await loadTaskRecords()) {
		if (tasks.has(record.taskId)) continue
		tasks.set(record.taskId, {
			id: record.taskId,
			name: record.name,
			threadId: record.threadId,
			sessionId: record.sessionId,
			conversation: null,
			status: 'done',
			result: '',
			state: stateAfterLoad({ state: record.state }),
			step: record.step ?? '',
			question: record.question ?? '',
			activityAt: record.activityAt ?? Date.parse(record.at),
			account: record.account ?? null,
			tokens: record.tokens ?? 0,
			costUsd: record.costUsd ?? 0,
		})
		if (record.state === 'running') {
			const task = tasks.get(record.taskId)!
			task.step = 'Interrupted when Bol restarted'
			await persistTask({ task })
		}
	}
}

/** The thread's task with this name (case and spacing aside); failing that, the latest anywhere. */
function findTask({ name }: { name: string }): Task | null {
	const key = name.trim().toLowerCase()
	const matching = [...tasks.values()].filter((task) => task.name.toLowerCase() === key)
	const threadId = foreground?.sessionId ?? null
	return matching.findLast((task) => task.threadId === threadId) ?? matching.at(-1) ?? null
}

function missionFields({ task }: { task: Task }) {
	return {
		state: task.state,
		step: task.step,
		question: task.question,
		account: task.conversation?.account?.name ?? task.account ?? undefined,
		tokens: task.conversation?.tokens ?? task.tokens,
		costUsd: task.conversation?.costUsd ?? task.costUsd,
		activityAt: task.activityAt,
	}
}

function taskEvent({ task }: { task: Task }) {
	emit({
		type: 'task',
		job: task.id,
		name: task.name,
		status: task.status,
		sessionId: task.sessionId,
		...missionFields({ task }),
	})
}

async function persistTask({ task }: { task: Task }) {
	if (task.sessionId == null) return
	await recordTask({
		taskId: task.id,
		name: task.name,
		sessionId: task.sessionId,
		threadId: task.threadId,
		at: new Date().toISOString(),
		...missionFields({ task }),
	})
}

function setState({ task, state, step }: { task: Task; state: MissionStatus; step?: string }) {
	task.state = state
	if (step != null) task.step = step
	task.activityAt = Date.now()
	if (state !== 'needs_input' && state !== 'blocked') task.question = ''
	taskEvent({ task })
	void persistTask({ task })
}

function taskProgress({ job, step }: { job: string; step: string }) {
	const task = tasks.get(job)
	if (task == null || task.state !== 'running') return
	task.step = oneLine({ text: step })
	task.activityAt = Date.now()
	taskEvent({ task })
}

function missionHandlers({ job }: { job: string }) {
	return {
		ask: ({ question }: { question: string }) => {
			const task = tasks.get(job)
			if (task == null) return 'Unknown task.'
			task.question = oneLine({ text: question, max: 400 })
			setState({ task, state: 'needs_input', step: 'Waiting for your answer' })
			return 'Recorded. End your turn now with the question as your final message.'
		},
		block: ({ reason }: { reason: string }) => {
			const task = tasks.get(job)
			if (task == null) return 'Unknown task.'
			task.question = oneLine({ text: reason, max: 400 })
			setState({ task, state: 'blocked', step: 'Blocked' })
			return 'Recorded. End your turn now saying what is needed.'
		},
	}
}

async function taskSessionStarted({ taskId, sessionId }: { taskId: string; sessionId: string }) {
	const task = tasks.get(taskId)
	if (task == null) return
	if (task.sessionId === sessionId) return
	task.sessionId = sessionId
	taskEvent({ task })
	await persistTask({ task })
}

function taskFinished({
	conversation,
	text,
	isError,
	request,
}: {
	conversation: Conversation
	text: string
	isError: boolean
	request: string | null
}) {
	const task = conversation.job == null ? undefined : tasks.get(conversation.job)
	if (task == null || task.conversation !== conversation) {
		conversation.close()
		return
	}
	task.result = text
	// A follow-up came in while it was answering: it carries on with that.
	if (!conversation.hasQueued) {
		task.account = conversation.account?.name ?? task.account
		task.tokens = conversation.tokens
		task.costUsd = conversation.costUsd
		conversation.close() // reopened if it's messaged again
		task.conversation = null
		task.status = isError ? 'failed' : 'done'
		const state = stateAfterTurn({ current: task.state, isError })
		const step = state === 'done' ? 'Finished' : state === 'failed' ? 'Failed' : task.step
		setState({ task, state, step })
	}
	notes.push(
		`[Task "${task.name}" ${isError ? 'failed' : 'finished'}; the user was already told, so don't repeat it unless asked. Last request: "${request ?? ''}". Result: ${text}]`,
	)
}

/** Sends `text` to a task: into its running session, or by reopening its finished one. */
function sendToTask({ task, text }: { task: Task; text: string }) {
	if (task.conversation == null) {
		const conversation = new Conversation({ job: task.id, taskName: task.name })
		task.conversation = conversation
		void conversation.run({
			origin: task.sessionId == null ? { kind: 'fresh' } : { kind: 'reopen', sessionId: task.sessionId },
		})
	}
	task.status = 'running'
	task.state = 'running'
	task.step = 'Working on your message'
	task.question = ''
	task.activityAt = Date.now()
	task.conversation.say({ text, context: [], seq: 0 })
	taskEvent({ task })
	void persistTask({ task })
}

const threadHandlers: ThreadHandlers = {
	async start({ name, brief }) {
		const existing = findTask({ name })
		if (existing != null && existing.threadId === (foreground?.sessionId ?? null)) {
			return `There's already a task named "${existing.name}" (${existing.status}). Use message_task to change it, or pick another name.`
		}
		const task: Task = {
			id: 't' + crypto.randomUUID().slice(0, 8),
			name: name.trim(),
			threadId: foreground?.sessionId ?? null,
			sessionId: null,
			conversation: null,
			status: 'running',
			result: '',
			state: 'running',
			step: 'Starting',
			question: '',
			activityAt: Date.now(),
			account: null,
			tokens: 0,
			costUsd: 0,
		}
		tasks.set(task.id, task)
		sendToTask({ task, text: brief })
		log({ msg: `task ${task.id} "${task.name}" started: ${brief.slice(0, 160)}` })
		return `Started task "${task.name}". Its result will reach the user when it's done; reply in one short sentence.`
	},
	async message({ name, text }) {
		const task = findTask({ name })
		if (task == null) return `No task named "${name}". ${await threadHandlers.list()}`
		sendToTask({ task, text })
		log({ msg: `task ${task.id} "${task.name}" messaged: ${text.slice(0, 160)}` })
		return `Sent to "${task.name}"${task.sessionId == null ? '' : ', which is working on it again'}.`
	},
	async list() {
		const threadId = foreground?.sessionId ?? null
		const own = [...tasks.values()].filter((task) => task.threadId === threadId)
		if (own.length === 0) return 'No tasks in this conversation yet.'
		return own
			.map(
				(task) => `- ${task.name}: ${task.status}${task.result === '' ? '' : `. ${task.result.slice(0, 200)}`}`,
			)
			.join('\n')
	},
	async stop({ name }) {
		const task = findTask({ name })
		if (task == null) return `No task named "${name}".`
		stopTask({ job: task.id })
		return `Stopped "${task.name}".`
	},
	async signIn({ server }) {
		ensureSession()
		return foreground!.signIn({ server })
	},
}

/** Settings → Sign In on a server that needs it. */
export async function signInToServer({ name }: { name: string }) {
	ensureSession()
	await foreground!.signIn({ server: name })
}

/** Messages a task from the Threads window. */
export function messageTask({ job, text }: { job: string; text: string }) {
	const task = tasks.get(job)
	if (task == null) {
		log({ msg: `message for unknown task ${job}` })
		return
	}
	sendToTask({ task, text })
	notes.push(`[The user sent task "${task.name}" a message from the Threads window: "${text}"]`)
	log({ msg: `task ${task.id} "${task.name}" messaged from Threads: ${text.slice(0, 160)}` })
}

/**
 * The user deleted a thread in the Bol window (the app deletes the files): let go of it and of its
 * tasks, and start a new conversation if it was the current one.
 */
export async function forgetThread({ sessionId }: { sessionId: string }) {
	for (const task of [...tasks.values()]) {
		if (task.threadId !== sessionId) continue
		task.conversation?.close()
		tasks.delete(task.id)
	}
	const saved = (await readFile(SESSION_FILE, 'utf8').catch(() => '')).trim()
	if (foreground?.sessionId === sessionId || (foreground?.sessionId == null && saved === sessionId)) {
		resetSession()
	}
	log({ msg: `thread ${sessionId} deleted` })
}

export function stopTask({ job }: { job: string }) {
	const task = tasks.get(job)
	if (task == null || task.conversation == null) return
	task.conversation.close()
	task.conversation = null
	task.status = 'stopped'
	setState({ task, state: 'done', step: 'Stopped by you' })
	log({ msg: `task ${job} "${task.name}" stopped` })
}

async function resumeId({ origin }: { origin: Origin }): Promise<string | undefined> {
	switch (origin.kind) {
		case 'fresh':
			return undefined
		case 'resume': {
			const id = (await readFile(SESSION_FILE, 'utf8').catch(() => '')).trim()
			if (id === '') return undefined
			const last = await lastActivity({ sessionId: id })
			if (last != null && Date.now() - last.getTime() > IDLE_CONVERSATION_MS) {
				log({ msg: `session ${id} idle since ${last.toISOString()}, starting a new conversation` })
				await writeFile(SESSION_FILE, '').catch(() => {})
				return undefined
			}
			return id
		}
		case 'continue':
			await writeFile(SESSION_FILE, origin.sessionId).catch(() => {})
			return origin.sessionId
		case 'reopen':
			return origin.sessionId
		default:
			return exhaustiveGuard(origin)
	}
}

/** Appends to the threads index, which the app's Threads window lists. */
async function recordThread({ sessionId }: { sessionId: string }) {
	const line = JSON.stringify({ sessionId, job: null, forkedFrom: null, at: new Date().toISOString() })
	await appendFile(THREADS_FILE, line + '\n').catch((e) => log({ msg: `threads index: ${e}` }))
}

/** Compact the idle thread at 90% of the 1-hour prompt cache TTL, as Claude Code does. */
const IDLE_COMPACT_AFTER_MS = 54 * 60_000
/** Below this the thread is mostly system prompt and tools; compacting saves little. */
const IDLE_COMPACT_MIN_TOKENS = 80_000

function isAuthError({ text }: { text: string }): boolean {
	return /Failed to authenticate|OAuth token (revoked|has expired)|authentication_error/i.test(text)
}

function isMissingSession({ text }: { text: string }): boolean {
	return text.includes('No conversation found with session ID')
}

async function currentPrompt(): Promise<string> {
	const custom = (await readFile(PROMPT_FILE, 'utf8').catch(() => '')).trim()
	return custom === '' ? BOL_PROMPT : '\n' + custom + '\n'
}

function summarizeTool({ name, input: inp }: { name: string; input: any }): string {
	if (name === 'Bash')
		return typeof inp?.description === 'string' && inp.description !== ''
			? inp.description
			: String(inp?.command ?? '').slice(0, 80)
	if (name === 'Read' || name === 'Write' || name === 'Edit')
		return String(inp?.file_path ?? '').replace(homedir(), '~')
	if (name === 'WebSearch') return String(inp?.query ?? '')
	if (name === 'WebFetch') return String(inp?.url ?? '')
	if (name === 'Glob' || name === 'Grep') return String(inp?.pattern ?? '')
	if (name === 'mcp__bol__key' || name === 'mcp__bol__hold_key') return String(inp?.text ?? '')
	if (name === 'mcp__bol__open_application') return String(inp?.app ?? '')
	if (name.startsWith(`mcp__${PHONE_SERVER}__`)) return phoneSummary({ name, input: inp })
	return ''
}

function startForeground({ origin }: { origin: Origin }): Conversation {
	const conversation = new Conversation({ job: null, taskName: null })
	foreground = conversation
	void conversation.run({ origin })
	return conversation
}

function liveConversations(): Conversation[] {
	return [foreground, ...[...tasks.values()].map((task) => task.conversation)].filter(
		(c): c is Conversation => c != null,
	)
}

/** mcp.json changed: every live conversation picks up the new servers. */
export async function reloadCustomServers() {
	const custom = await loadCustomServers()
	log({
		msg: `mcp.json: ${Object.keys(custom.servers).length} server(s)${custom.problems.length > 0 ? `, ${custom.problems.length} problem(s)` : ''}`,
	})
	await Promise.all(liveConversations().map((c) => c.applyMcpServers({ custom })))
}

/** The phone linked, dropped or changed its tools: every live conversation gets the new phone server. */
export async function refreshPhoneServers() {
	const custom = await loadCustomServers()
	await Promise.all(liveConversations().map((c) => c.applyMcpServers({ custom })))
}

/** Settings picked another model: live sessions switch from their next turn, and new ones start on it. */
export async function setModel({ model }: { model: string }) {
	process.env.BOL_MODEL = model
	const live = liveConversations()
	await Promise.all(live.map((c) => c.applyModel({ model })))
	log({ msg: `model: ${model} (${live.length} live session(s) switched)` })
}

/** The Models API's list for the active account, else the first other account that answers. */
async function liveCatalogue({ active }: { active: Account | null }): Promise<ApiModel[] | null> {
	const others = accountSettings().accounts
	const candidates = active == null ? others : [active, ...others]
	const tried = new Set<string>()
	for (const account of candidates) {
		if (tried.has(account.configDir)) continue
		tried.add(account.configDir)
		try {
			const models = await fetchApiModels({ account })
			if (models != null && models.length > 0) return models
		} catch (e) {
			log({ msg: `models: ${account.name}: ${e}` })
		}
	}
	return null
}

/** Settings opened: list the models the active account can use. */
export async function requestModels() {
	ensureSession()
	await foreground?.reportModels()
}

/** Settings asked how the MCP servers are doing. */
export async function requestMcpStatus() {
	ensureSession()
	const custom = await loadCustomServers()
	void foreground?.reportSkills()
	await foreground?.reportMcpStatus({ problems: custom.problems })
}

export function ensureSession() {
	if (foreground == null) startForeground({ origin: { kind: 'resume' } })
}

/** The one-day rule: a thread idle that long is left behind, and the next request starts a new one. */
function leaveIdleConversation() {
	if (foreground == null || foreground.request != null) return
	const idleMs = Date.now() - foreground.lastActivityAt
	if (foreground.sessionId == null || idleMs <= IDLE_CONVERSATION_MS) return
	log({
		msg: `session ${foreground.sessionId} idle for ${Math.round(idleMs / 3_600_000)}h, starting a new conversation`,
	})
	resetSession()
}

/** Requests go in one at a time, each after the thread has been moved to the right account if it must. */
let sayQueue: Promise<void> = Promise.resolve()

export function say({ text, seq }: { text: string; seq: number }) {
	leaveIdleConversation()
	ensureSession()
	const conversation = foreground!
	const context = notes.splice(0)
	sayQueue = sayQueue.then(async () => {
		await conversation.useCurrentAccount().catch((e) => log({ msg: `account check failed: ${e}` }))
		conversation.say({ text, context, seq })
	})
}

/** Makes a thread picked in the Threads window the conversation again, however old it is. */
export function continueSession({ sessionId }: { sessionId: string }) {
	if (foreground?.sessionId === sessionId) return
	foreground?.close()
	notes.splice(0)
	startForeground({ origin: { kind: 'continue', sessionId } })
	log({ msg: `continuing session ${sessionId}` })
}

export async function interruptSession() {
	if (foreground == null) return
	await foreground.interrupt()
	if (foreground != null) foreground.request = null
}

export function closeSession() {
	for (const conversation of liveConversations()) conversation.close()
	foreground = null
}

/** A new thread. Running tasks carry on; they belong to the thread that started them. */
export function resetSession() {
	foreground?.close()
	notes.splice(0)
	void writeFile(SESSION_FILE, '').catch(() => {})
	startForeground({ origin: { kind: 'fresh' } })
}
