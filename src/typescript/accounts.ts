// Runtime state of Bol's Claude accounts: which one is active, which are limited until when, which need signing
// in again. ~/.bol/claude-accounts-state.json, written only by the brain, keyed by the accounts' stable ids and
// never holding secrets (each login stays in Claude Code's own keychain entry for its folder).
//
// History: every transcript is mirrored to ~/.bol/threads (thread-archive.ts) whichever account wrote it. The
// default folder resumes from there through the SDK; another folder gets the transcript copied into its own
// projects/<cwd>/ first (see syncTranscript), because the SDK's resume-from-store can't carry a keychain login
// for a custom CLAUDE_CONFIG_DIR.

import { mkdir, readFile, realpath, rename, writeFile } from 'node:fs/promises'
import { homedir } from 'node:os'
import { dirname, join, relative } from 'node:path'
import type { SessionStore } from '@anthropic-ai/claude-agent-sdk'
import { z } from 'zod'
import { ACCOUNTS_STATE_FILE, CLAUDE_BINARY, LEGACY_ACCOUNTS_FILE } from './constants'
import { accountSettings, type Account, type AccountSettings } from './account-settings'
import {
	decide,
	limitedUntil,
	type Decision,
	type RuntimeState,
	type UsageById,
	type WeeklyUsage,
} from './account-policy'
import { weeklyUsage } from './account-usage'
import { emit, log } from './protocol'

export type { Account, UsageById, WeeklyUsage }

const StateSchema = z.object({
	active: z.string().nullable().catch(null).default(null),
	limitedUntil: z.record(z.string(), z.string()).catch({}).default({}),
	needsLogin: z.array(z.string()).catch([]).default([]),
	lastReason: z.string().optional().catch(undefined),
})
export type AccountsState = RuntimeState & { lastReason?: string }

/** When the reset time can't be told, look again after this long. */
export const UNKNOWN_RESET_MS = 30 * 60_000

export function expandHome({ path }: { path: string }): string {
	return path === '~' ? homedir() : path.startsWith('~/') ? join(homedir(), path.slice(2)) : path
}

/** Claude Code's own folder: run with no CLAUDE_CONFIG_DIR, so its keychain login is the one used. */
export function isDefaultDir({ configDir }: { configDir: string }): boolean {
	return expandHome({ path: configDir }).replace(/\/+$/, '') === join(homedir(), '.claude')
}

export function accountEnv({
	account,
	base,
}: {
	account: Pick<Account, 'configDir'> | null
	base: Record<string, string | undefined>
}): Record<string, string | undefined> {
	const env = { ...base }
	delete env.CLAUDE_CONFIG_DIR
	if (account != null && !isDefaultDir(account)) env.CLAUDE_CONFIG_DIR = expandHome({ path: account.configDir })
	return env
}

const samePath = (a: string, b: string) =>
	expandHome({ path: a }).replace(/\/+$/, '') === expandHome({ path: b }).replace(/\/+$/, '')

/** The old claude-accounts.json (name-keyed), re-keyed to the ids the app gave the same folders. */
export function seedFromLegacy({ text, settings }: { text: string; settings: AccountSettings }): AccountsState {
	const legacy = z
		.object({
			active: z.string().optional(),
			accounts: z.array(z.object({ name: z.string(), configDir: z.string() })),
			limitedUntil: z.record(z.string(), z.string()).default({}),
		})
		.parse(JSON.parse(text))
	const idOf = (name: string) => {
		const dir = legacy.accounts.find((a) => a.name === name)?.configDir
		return dir == null ? undefined : settings.accounts.find((a) => samePath(a.configDir, dir))?.id
	}
	const limited: Record<string, string> = {}
	for (const [name, until] of Object.entries(legacy.limitedUntil)) {
		const id = idOf(name)
		if (id != null) limited[id] = until
	}
	return {
		active: legacy.active == null ? null : (idOf(legacy.active) ?? null),
		limitedUntil: limited,
		needsLogin: [],
	}
}

let cached: AccountsState | null = null

export async function loadState({
	settings = accountSettings(),
}: { settings?: AccountSettings } = {}): Promise<AccountsState> {
	if (cached != null) return cached
	const text = await readFile(ACCOUNTS_STATE_FILE, 'utf8').catch(() => null)
	if (text != null) {
		try {
			return (cached = StateSchema.parse(JSON.parse(text)))
		} catch (e) {
			log({ msg: `claude-accounts-state.json unreadable, starting fresh: ${e}` })
		}
	}
	for (const file of [`${LEGACY_ACCOUNTS_FILE}.migrated`, LEGACY_ACCOUNTS_FILE]) {
		const legacy = await readFile(file, 'utf8').catch(() => null)
		if (legacy == null) continue
		try {
			cached = seedFromLegacy({ text: legacy, settings })
			await saveState({ state: cached })
			log({ msg: 'claude accounts: runtime state carried over from claude-accounts.json' })
			return cached
		} catch {}
	}
	return (cached = { active: null, limitedUntil: {}, needsLogin: [] })
}

async function saveState({ state }: { state: AccountsState }) {
	cached = state
	const tmp = `${ACCOUNTS_STATE_FILE}.tmp`
	await writeFile(tmp, JSON.stringify(state, null, '\t') + '\n', { mode: 0o600 })
	await rename(tmp, ACCOUNTS_STATE_FILE)
}

export function resetStateCache() {
	cached = null
}

let queue: Promise<unknown> = Promise.resolve()
function serially<T>(work: () => Promise<T>): Promise<T> {
	const next = queue.then(work)
	queue = next.catch(() => {})
	return next
}

function needsUsage({ settings, state, now }: { settings: AccountSettings; state: AccountsState; now: Date }): boolean {
	if (settings.strategy === 'priority') return false
	const free = settings.accounts.filter(
		(a) => a.isEnabled && !state.needsLogin.includes(a.id) && limitedUntil({ state, id: a.id, now }) == null,
	)
	return free.length > 1
}

export type AccountStatus = 'ok' | 'limited' | 'signedOut' | 'disabled'

export function report({
	settings,
	state,
	decision,
	now,
}: {
	settings: AccountSettings
	state: AccountsState
	decision: Decision
	now: Date
}) {
	return {
		type: 'accounts',
		active: decision.pick?.id ?? null,
		reason: decision.reason,
		isAllLimited: decision.isAllLimited,
		resumesAt: decision.resumesAt?.toISOString() ?? null,
		accounts: settings.accounts.map((a) => {
			const until = limitedUntil({ state, id: a.id, now })
			const status: AccountStatus = !a.isEnabled
				? 'disabled'
				: state.needsLogin.includes(a.id)
					? 'signedOut'
					: until != null
						? 'limited'
						: 'ok'
			return { id: a.id, status, limitedUntil: until?.toISOString() ?? null }
		}),
	}
}

async function decideAndRecord({ stay, state }: { stay?: string; state: AccountsState }): Promise<Decision> {
	const settings = accountSettings()
	const now = new Date()
	const usage: UsageById =
		stay == null && needsUsage({ settings, state, now })
			? await weeklyUsage({ accounts: settings.accounts, now })
			: {}
	const decision = decide({ settings, state, usage, now, stay })
	const limited = Object.fromEntries(
		Object.entries(state.limitedUntil).filter(([id]) => limitedUntil({ state, id, now }) != null),
	)
	const known = new Set(settings.accounts.map((a) => a.id))
	const next: AccountsState = {
		active: decision.pick?.id ?? null,
		limitedUntil: limited,
		needsLogin: state.needsLogin.filter((id) => known.has(id)),
		lastReason: decision.reason,
	}
	if (next.active !== state.active) {
		const from = settings.accounts.find((a) => a.id === state.active)?.name ?? state.active ?? 'none'
		log({ msg: `claude account: ${from} -> ${decision.pick?.name ?? 'none'} (${decision.reason})` })
	}
	if (JSON.stringify(next) !== JSON.stringify(state)) await saveState({ state: next })
	emit(report({ settings, state: next, decision, now }))
	return decision
}

/** The account a conversation starting (or a turn beginning) now should use; records it as the active one. */
export function currentAccount({ stay }: { stay?: string } = {}): Promise<Account | null> {
	return serially(async () => (await decideAndRecord({ stay, state: await loadState() })).pick)
}

export type Failover = { next: Account | null; decision: Decision }

function moveOff({ id, decision }: { id: string; decision: Decision }): Failover {
	const isOther = decision.pick != null && decision.pick.id !== id && !decision.isAllLimited
	return { next: isOther ? decision.pick : null, decision }
}

/** `id` hit a limit: remember until when, and return the account to carry on with (null: none left). */
export function markLimited({ id, hit }: { id: string; hit: LimitHit }): Promise<Failover> {
	return serially(async () => {
		const state = await loadState()
		const now = new Date()
		const until =
			hit.resetsAt != null && hit.resetsAt.getTime() > now.getTime()
				? hit.resetsAt
				: new Date(now.getTime() + UNKNOWN_RESET_MS)
		const decision = await decideAndRecord({
			state: { ...state, limitedUntil: { ...state.limitedUntil, [id]: until.toISOString() } },
		})
		log({ msg: `claude account ${id} hit its ${hit.kind} limit, limited until ${until.toISOString()}` })
		return moveOff({ id, decision })
	})
}

/** `id` failed to authenticate: skip it until it's signed in again. */
export function markNeedsLogin({ id }: { id: string }): Promise<Failover> {
	return serially(async () => {
		const state = await loadState()
		const needsLogin = state.needsLogin.includes(id) ? state.needsLogin : [...state.needsLogin, id]
		log({ msg: `claude account ${id} needs signing in again` })
		return moveOff({ id, decision: await decideAndRecord({ state: { ...state, needsLogin } }) })
	})
}

/** Re-checks every account's sign-in (Settings opened, or the accounts changed), then reports. */
export function refreshAccounts({ checksSignIn = true }: { checksSignIn?: boolean } = {}): Promise<Decision> {
	return serially(async () => {
		const state = await loadState()
		let needsLogin = state.needsLogin
		if (checksSignIn) {
			const settings = accountSettings()
			const results = await Promise.all(
				settings.accounts
					.filter((a) => a.isEnabled)
					.map(async (a) => [a.id, await isSignedIn({ account: a })] as const),
			)
			needsLogin = results.filter(([, ok]) => !ok).map(([id]) => id)
		}
		return decideAndRecord({ state: { ...state, needsLogin } })
	})
}

// ---------------------------------------------------------------- limit detection

export type LimitHit = { kind: string; resetsAt: Date | null }

/**
 * Claude Code's "You've hit your 5-hour limit · resets 9pm (Asia/Calcutta)" (or weekly, Opus…), or null when the
 * text isn't a usage-limit message. `resetsAt` is null when the time can't be read.
 */
export function parseLimitText({ text, now }: { text: string; now: Date }): LimitHit | null {
	const hit =
		/(?:hit|reached|used up|exhausted|out of) (?:your |the )?([\w\s-]*?)\s*(?:usage |session |rate )?limit/i.exec(
			text,
		)
	if (hit == null || /^\s*(?:context|output|token|max|length)/i.test(hit[1] ?? '')) return null
	const kind = (hit[1] ?? '').trim().toLowerCase() || 'usage'
	const reset = /resets?\s+(?:at\s+|on\s+)?([^()·\n]+?)\s*(?:\(([^)]+)\))?\s*(?:[.·]|$)/im.exec(text)
	const resetsAt = reset == null ? null : parseResetTime({ text: reset[1]!, timeZone: reset[2]?.trim(), now })
	return { kind, resetsAt }
}

const MONTHS = ['jan', 'feb', 'mar', 'apr', 'may', 'jun', 'jul', 'aug', 'sep', 'oct', 'nov', 'dec']
const WEEKDAYS = ['sun', 'mon', 'tue', 'wed', 'thu', 'fri', 'sat']

/** The wall clock in `timeZone` at `date`. */
function zonedParts({ date, timeZone }: { date: Date; timeZone: string }) {
	const parts = new Intl.DateTimeFormat('en-US', {
		timeZone,
		hourCycle: 'h23',
		year: 'numeric',
		month: 'numeric',
		day: 'numeric',
		hour: 'numeric',
		minute: 'numeric',
		second: 'numeric',
		weekday: 'short',
	}).formatToParts(date)
	const get = (type: string) => parts.find((p) => p.type === type)?.value ?? ''
	return {
		year: Number(get('year')),
		month: Number(get('month')) - 1,
		day: Number(get('day')),
		hour: Number(get('hour')),
		minute: Number(get('minute')),
		second: Number(get('second')),
		weekday: WEEKDAYS.indexOf(get('weekday').toLowerCase().slice(0, 3)),
	}
}

/** The instant the wall clock in `timeZone` reads this date and time. */
function zonedInstant({
	year,
	month,
	day,
	hour,
	minute,
	timeZone,
}: {
	year: number
	month: number
	day: number
	hour: number
	minute: number
	timeZone: string
}): Date {
	const guess = Date.UTC(year, month, day, hour, minute)
	// The zone's offset at that moment, applied twice to settle across a DST change.
	let t = guess
	for (let i = 0; i < 2; i++) {
		const p = zonedParts({ date: new Date(t), timeZone })
		const asUtc = Date.UTC(p.year, p.month, p.day, p.hour, p.minute, p.second)
		t = guess - (asUtc - t)
	}
	return new Date(t)
}

/** "9pm", "9:30 pm", "21:00", "Dec 5, 9pm", "Dec 5 at 9pm", "Tue 9am" in `timeZone` (default: this Mac's). */
export function parseResetTime({ text, timeZone, now }: { text: string; timeZone?: string; now: Date }): Date | null {
	let zone = timeZone ?? Intl.DateTimeFormat().resolvedOptions().timeZone
	try {
		new Intl.DateTimeFormat('en-US', { timeZone: zone })
	} catch {
		zone = Intl.DateTimeFormat().resolvedOptions().timeZone
	}
	const s = text.trim().toLowerCase()
	const time = /(\d{1,2})(?::(\d{2}))?\s*(am|pm)?\s*$/.exec(s)
	if (time == null) return null
	let hour = Number(time[1])
	const minute = Number(time[2] ?? 0)
	const meridiem = time[3]
	if (meridiem == null && time[2] == null) return null // a bare number isn't a time
	if (meridiem === 'pm' && hour < 12) hour += 12
	if (meridiem === 'am' && hour === 12) hour = 0
	if (hour > 23 || minute > 59) return null
	const head = s.slice(0, time.index).replace(/[,\s]+(at)?\s*$/, '')
	const today = zonedParts({ date: now, timeZone: zone })

	const monthDay = /([a-z]{3})[a-z]*\.?\s+(\d{1,2})/.exec(head)
	if (monthDay != null && MONTHS.includes(monthDay[1]!)) {
		const month = MONTHS.indexOf(monthDay[1]!)
		const day = Number(monthDay[2])
		let at = zonedInstant({ year: today.year, month, day, hour, minute, timeZone: zone })
		// "Jan 2" seen in late December is next year.
		if (at.getTime() < now.getTime() - 24 * 3_600_000)
			at = zonedInstant({ year: today.year + 1, month, day, hour, minute, timeZone: zone })
		return at
	}
	const weekdayIndex = WEEKDAYS.indexOf(head.slice(0, 3))
	let addDays = 0
	if (head !== '' && weekdayIndex >= 0) addDays = (weekdayIndex - today.weekday + 7) % 7
	else if (head === 'tomorrow') addDays = 1
	else if (head !== '' && head !== 'today') return null
	let at = zonedInstant({
		year: today.year,
		month: today.month,
		day: today.day + addDays,
		hour,
		minute,
		timeZone: zone,
	})
	if (at.getTime() <= now.getTime())
		at = zonedInstant({
			year: today.year,
			month: today.month,
			day: today.day + addDays + (addDays === 0 ? 1 : 7),
			hour,
			minute,
			timeZone: zone,
		})
	return at
}

// ---------------------------------------------------------------- history across accounts

/** Claude Code's project folder name for a working directory. */
export async function projectSlug({ cwd }: { cwd: string }): Promise<string> {
	const resolved = await realpath(cwd).catch(() => cwd)
	const slug = resolved.normalize('NFC').replace(/[^a-zA-Z0-9]/g, '-')
	if (slug.length <= 200) return slug
	return `${slug.slice(0, 200)}-${Bun.hash(resolved).toString(36)}`
}

/**
 * Writes Bol's copy of a session (and its subagents' transcripts) into an account's own
 * `<configDir>/projects/<cwd>/`, so `resume` with the same id finds the whole conversation there. Bol's copy
 * is the full history whichever account wrote it, so it replaces whatever an earlier switch left. Returns
 * whether the main transcript was there to copy.
 */
export async function syncTranscript({
	store,
	sessionId,
	configDir,
	cwd,
}: {
	store: Pick<SessionStore, 'load' | 'listSubkeys'>
	sessionId: string
	configDir: string
	cwd: string
}): Promise<boolean> {
	const projectKey = await projectSlug({ cwd })
	const dir = join(expandHome({ path: configDir }), 'projects', projectKey)
	const main = await store.load({ projectKey, sessionId })
	if (main == null || main.length === 0) return false
	await writeLines({ file: join(dir, `${sessionId}.jsonl`), entries: main })
	const subkeys = (await store.listSubkeys?.({ projectKey, sessionId }).catch(() => [] as string[])) ?? []
	const sessionDir = join(dir, sessionId)
	for (const subpath of subkeys) {
		const file = join(sessionDir, `${subpath}.jsonl`)
		if (relative(sessionDir, file).startsWith('..')) continue
		const entries = await store.load({ projectKey, sessionId, subpath }).catch(() => null)
		if (entries != null && entries.length > 0) await writeLines({ file, entries })
	}
	return true
}

async function writeLines({ file, entries }: { file: string; entries: unknown[] }) {
	await mkdir(dirname(file), { recursive: true, mode: 0o700 })
	const tmp = `${file}.bol-tmp`
	await writeFile(tmp, entries.map((e) => JSON.stringify(e)).join('\n') + '\n', { mode: 0o600 })
	await rename(tmp, file)
}

/**
 * The store a query on this account uses: everything is still mirrored to Bol's copy, but on a custom
 * config folder resuming reads the transcript syncTranscript put there, not a temporary folder the SDK
 * would make (which only carries ~/.claude's keychain login, so the other account would be signed out).
 */
export function storeFor({ store, account }: { store: SessionStore; account: Account | null }): SessionStore {
	if (account == null || isDefaultDir(account)) return store
	return { ...store, load: async () => null }
}

/** Whether Claude Code is signed in on this account (`claude auth status`; it prints no secrets). */
export async function isSignedIn({ account }: { account: Account }): Promise<boolean> {
	try {
		const p = Bun.spawn([CLAUDE_BINARY, 'auth', 'status'], {
			env: accountEnv({ account, base: process.env }),
			stdout: 'pipe',
			stderr: 'ignore',
		})
		const timer = setTimeout(() => p.kill(), 20_000)
		const out = await new Response(p.stdout).text()
		clearTimeout(timer)
		await p.exited
		return JSON.parse(out).loggedIn === true
	} catch {
		return false
	}
}
