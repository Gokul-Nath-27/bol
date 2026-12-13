// Claude subscription accounts: Bol can run on more than one Claude Code login (each in its own config folder,
// CLAUDE_CONFIG_DIR) and moves to the next one when the current one hits its 5-hour or weekly limit, then back
// to the primary once that limit has reset. ~/.bol/claude-accounts.json lists them; it holds no secrets (each
// login stays in Claude Code's keychain entry for its folder).
//
//   { "primary": "work", "active": "work",
//     "accounts": [{ "name": "work", "configDir": "~/.claude" }, { "name": "personal", "configDir": "~/.claude-account2" }],
//     "limitedUntil": { "work": "2026-12-03T15:30:00.000Z" } }
//
// History: every transcript is mirrored to ~/.bol/threads (thread-archive.ts) whichever account wrote it. The
// default folder resumes from there through the SDK; another folder gets the transcript copied into its own
// projects/<cwd>/ first (see syncTranscript), because the SDK's resume-from-store can't carry a keychain login
// for a custom CLAUDE_CONFIG_DIR.

import { mkdir, readdir, readFile, realpath, rename, stat, writeFile } from 'node:fs/promises'
import { homedir } from 'node:os'
import { dirname, join, relative } from 'node:path'
import type { SessionStore } from '@anthropic-ai/claude-agent-sdk'
import { z } from 'zod'
import { ACCOUNTS_FILE, CLAUDE_BINARY } from './constants'
import { weeklyUsage } from './account-usage'
import { log } from './protocol'

export type Account = { name: string; configDir: string }

const State = z.object({
	primary: z.string(),
	active: z.string(),
	accounts: z.array(z.object({ name: z.string().min(1), configDir: z.string().min(1) })),
	limitedUntil: z.record(z.string(), z.string()).default({}),
	selection: z.enum(['smart', 'primary']).optional().catch(undefined),
})
export type AccountsState = z.infer<typeof State>

/** An account's weekly "all models" allowance: percent used (0-100) and when it resets. */
export type WeeklyUsage = { percent: number; resetsAt: Date | null }
export type UsageByAccount = Record<string, WeeklyUsage | null>

/** Smart (the default, also for files without the field) spends the soonest weekly reset first. */
export function selectionOf({ state }: { state: AccountsState }): 'smart' | 'primary' {
	return state.selection ?? 'smart'
}

/** When the reset time can't be told, look again after this long. */
export const UNKNOWN_RESET_MS = 30 * 60_000

export function expandHome({ path }: { path: string }): string {
	return path === '~' ? homedir() : path.startsWith('~/') ? join(homedir(), path.slice(2)) : path
}

/** Claude Code's own folder: run with no CLAUDE_CONFIG_DIR, so its keychain login is the one used. */
export function isDefaultDir({ configDir }: { configDir: string }): boolean {
	return expandHome({ path: configDir }).replace(/\/+$/, '') === join(homedir(), '.claude')
}

/** The environment a query runs with on this account. */
export function accountEnv({
	account,
	base,
}: {
	account: Account | null
	base: Record<string, string | undefined>
}): Record<string, string | undefined> {
	const env = { ...base }
	delete env.CLAUDE_CONFIG_DIR
	if (account != null && !isDefaultDir(account)) env.CLAUDE_CONFIG_DIR = expandHome({ path: account.configDir })
	return env
}

function isLimited({ state, name, now }: { state: AccountsState; name: string; now: Date }): boolean {
	const until = state.limitedUntil[name]
	return until != null && new Date(until).getTime() > now.getTime()
}

/**
 * Smart selection: among accounts that aren't limited and still have weekly room, the one whose weekly limit
 * resets soonest (ties: the primary, then the configured order). `pick` is null when it can't decide (an
 * account's usage is unknown, or none has room), and `note` says why.
 */
export function chooseSmart({
	state,
	usage,
	now,
}: {
	state: AccountsState
	usage: UsageByAccount
	now: Date
}): { pick: Account | null; note: string } {
	const free = state.accounts.filter((a) => !isLimited({ state, name: a.name, now }))
	const unknown = free.filter((a) => {
		const u = usage[a.name]
		return u == null || !Number.isFinite(u.percent) || (u.resetsAt != null && u.resetsAt.getTime() <= now.getTime())
	})
	if (unknown.length > 0) return { pick: null, note: `no weekly usage for ${unknown.map((a) => a.name).join(', ')}` }
	const room = free.filter((a) => usage[a.name]!.percent < 100)
	if (room.length === 0) return { pick: null, note: 'no account has weekly room' }
	const resets = (a: Account) => usage[a.name]!.resetsAt?.getTime() ?? Infinity
	const rank = (a: Account) => (a.name === state.primary ? -1 : state.accounts.indexOf(a))
	const best = [...room].sort((a, b) => resets(a) - resets(b) || rank(a) - rank(b))[0]!
	return { pick: best, note: `${best.name} resets its weekly limit first` }
}

/**
 * The account to use now. Smart (with `usage`): the soonest weekly reset that still has room, unless `stay`
 * names the account a running task is on and it isn't limited. Otherwise, or when smart can't decide: the
 * primary unless it's limited, else the one in use if it's still fine, else the first one that isn't limited.
 * With every account limited, the one that resets first.
 */
export function pickAccount({
	state,
	now,
	usage,
	stay,
}: {
	state: AccountsState
	now: Date
	usage?: UsageByAccount
	stay?: string
}): Account | null {
	const byName = (name: string) => state.accounts.find((a) => a.name === name)
	const primary = byName(state.primary) ?? state.accounts[0]
	if (primary == null) return null
	const staying = stay == null ? undefined : byName(stay)
	if (staying != null && !isLimited({ state, name: staying.name, now })) return staying
	if (usage != null && selectionOf({ state }) === 'smart') {
		const smart = chooseSmart({ state, usage, now }).pick
		if (smart != null) return smart
	}
	if (!isLimited({ state, name: primary.name, now })) return primary
	const active = byName(state.active)
	if (active != null && !isLimited({ state, name: active.name, now })) return active
	const free = state.accounts.find((a) => !isLimited({ state, name: a.name, now }))
	if (free != null) return free
	return [...state.accounts].sort(
		(a, b) => new Date(state.limitedUntil[a.name]!).getTime() - new Date(state.limitedUntil[b.name]!).getTime(),
	)[0]!
}

/** Marks `name` limited until `until` and returns the account to move to, or null when none is free. */
export function failover({
	state,
	name,
	until,
	now,
}: {
	state: AccountsState
	name: string
	until: Date
	now: Date
}): { state: AccountsState; next: Account | null } {
	const next: AccountsState = { ...state, limitedUntil: { ...state.limitedUntil, [name]: until.toISOString() } }
	const free = next.accounts.filter((a) => a.name !== name && !isLimited({ state: next, name: a.name, now }))
	const pick = free.find((a) => a.name === next.primary) ?? free[0] ?? null
	if (pick != null) next.active = pick.name
	return { state: next, next: pick }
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
export function parseResetTime({
	text,
	timeZone,
	now,
}: {
	text: string
	timeZone?: string
	now: Date
}): Date | null {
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
	let at = zonedInstant({ year: today.year, month: today.month, day: today.day + addDays, hour, minute, timeZone: zone })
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

// ---------------------------------------------------------------- the accounts file

/** Claude Code folders on this Mac: ~/.claude first, then ~/.claude-* that look like config folders. */
async function detectAccounts(): Promise<Account[]> {
	const home = homedir()
	const names = await readdir(home).catch(() => [] as string[])
	const dirs = names.filter((n) => /^\.claude-[\w.-]+$/.test(n)).sort()
	const accounts: Account[] = [{ name: 'default', configDir: '~/.claude' }]
	for (const dir of dirs) {
		const path = join(home, dir)
		const isConfig =
			(await stat(join(path, '.claude.json')).catch(() => null)) != null ||
			(await stat(join(path, 'settings.json')).catch(() => null)) != null
		if (isConfig) accounts.push({ name: dir.slice('.claude-'.length), configDir: `~/${dir}` })
	}
	return accounts
}

export function parseAccounts({ text }: { text: string }): AccountsState {
	return State.parse(JSON.parse(text))
}

let cached: AccountsState | null = null

export async function loadAccounts(): Promise<AccountsState> {
	const text = await readFile(ACCOUNTS_FILE, 'utf8').catch(() => null)
	if (text != null) {
		try {
			const state = parseAccounts({ text })
			if (state.accounts.length > 0) {
				cached = state
				return state
			}
		} catch (e) {
			log({ msg: `claude-accounts.json unreadable, using the last good one: ${e}` })
			if (cached != null) return cached
		}
	}
	const accounts = await detectAccounts()
	const state: AccountsState = { primary: accounts[0]!.name, active: accounts[0]!.name, accounts, limitedUntil: {}, selection: 'smart' }
	await saveAccounts({ state })
	log({ msg: `claude accounts: ${accounts.map((a) => `${a.name}=${a.configDir}`).join(', ')}` })
	return state
}

async function saveAccounts({ state }: { state: AccountsState }) {
	cached = state
	const tmp = `${ACCOUNTS_FILE}.tmp`
	await writeFile(tmp, JSON.stringify(state, null, '\t') + '\n')
	await rename(tmp, ACCOUNTS_FILE)
}

/** Updates to the file run one at a time. */
let queue: Promise<unknown> = Promise.resolve()
function serially<T>(work: () => Promise<T>): Promise<T> {
	const next = queue.then(work)
	queue = next.catch(() => {})
	return next
}

/** The account a conversation starting (or a turn beginning) now should use; records it as the active one. */
export function currentAccount({ stay }: { stay?: string } = {}): Promise<Account | null> {
	return serially(async () => {
		const state = await loadAccounts()
		const now = new Date()
		let usage: UsageByAccount | undefined
		if (selectionOf({ state }) === 'smart' && state.accounts.length > 1 && stay == null) {
			usage = await weeklyUsage({ accounts: state.accounts, now })
			const decision = chooseSmart({ state, usage, now })
			if (decision.pick == null)
				log({ msg: `claude account selection: ${decision.note}; using primary-first for this decision` })
		}
		const pick = pickAccount({ state, now, usage, stay })
		if (pick == null) return null
		const limitedUntil = Object.fromEntries(
			Object.entries(state.limitedUntil).filter(([name]) => isLimited({ state, name, now })),
		)
		const hasExpired = Object.keys(limitedUntil).length !== Object.keys(state.limitedUntil).length
		if (pick.name !== state.active || hasExpired) {
			if (pick.name !== state.active)
				log({
					msg: `claude account: ${state.active} -> ${pick.name}${pick.name === state.primary ? ' (its limit has reset)' : ''}`,
				})
			await saveAccounts({ state: { ...state, active: pick.name, limitedUntil } })
		}
		return pick
	})
}

/** `name` hit a limit: remember until when, and return the account to carry on with (null: none left). */
export function markLimited({ name, hit }: { name: string; hit: LimitHit }): Promise<Account | null> {
	return serially(async () => {
		const state = await loadAccounts()
		const now = new Date()
		const until =
			hit.resetsAt != null && hit.resetsAt.getTime() > now.getTime()
				? hit.resetsAt
				: new Date(now.getTime() + UNKNOWN_RESET_MS)
		const result = failover({ state, name, until, now })
		await saveAccounts({ state: result.state })
		log({
			msg: `claude account ${name} hit its ${hit.kind} limit, limited until ${until.toISOString()}${result.next == null ? '; no other account is free' : `; switching to ${result.next.name}`}`,
		})
		return result.next
	})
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
