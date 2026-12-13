import { describe, expect, test } from 'bun:test'
import { mkdtemp, readFile } from 'node:fs/promises'
import { homedir, tmpdir } from 'node:os'
import { join } from 'node:path'
import type { SessionStoreEntry } from '@anthropic-ai/claude-agent-sdk'
import {
	accountEnv,
	chooseSmart,
	failover,
	isDefaultDir,
	parseAccounts,
	parseLimitText,
	parseResetTime,
	pickAccount,
	projectSlug,
	selectionOf,
	storeFor,
	syncTranscript,
	type AccountsState,
} from '../../src/typescript/accounts'
import { clearUsageCache, keychainService, parseWeekly, weeklyUsage } from '../../src/typescript/account-usage'
import { makeThreadArchive } from '../../src/typescript/thread-archive'

// 2026-12-03 19:39 in Asia/Calcutta (UTC+5:30).
const now = new Date('2026-12-03T14:09:00Z')

describe('parseLimitText', () => {
	test("reads Claude Code's 5-hour limit message and its reset time", () => {
		const hit = parseLimitText({ text: "You've hit your 5-hour limit · resets 9pm (Asia/Calcutta)", now })
		expect(hit?.kind).toBe('5-hour')
		expect(hit?.resetsAt?.toISOString()).toBe('2026-12-03T15:30:00.000Z')
	})

	test('reads a weekly limit with a date', () => {
		const hit = parseLimitText({
			text: "You've hit your weekly limit · resets Dec 9, 5:30am (Asia/Calcutta)",
			now,
		})
		expect(hit?.kind).toBe('weekly')
		expect(hit?.resetsAt?.toISOString()).toBe('2026-12-09T00:00:00.000Z')
	})

	test('reads an Opus limit with a weekday', () => {
		const hit = parseLimitText({ text: "You've reached your Opus limit · resets Mon 10am (UTC)", now })
		expect(hit?.kind).toBe('opus')
		expect(hit?.resetsAt?.toISOString()).toBe('2026-12-07T10:00:00.000Z')
	})

	test('a limit without a readable reset time still counts', () => {
		const hit = parseLimitText({ text: "You've hit your usage limit. Try again later.", now })
		expect(hit).not.toBeNull()
		expect(hit?.resetsAt).toBeNull()
	})

	test('ignores other errors', () => {
		expect(parseLimitText({ text: 'API Error: Rate limit reached', now })).toBeNull()
		expect(parseLimitText({ text: 'Failed to authenticate', now })).toBeNull()
		expect(parseLimitText({ text: 'The answer hit the output token limit', now })).toBeNull()
		expect(parseLimitText({ text: 'You hit the context limit', now })).toBeNull()
	})
})

describe('parseResetTime', () => {
	test('a time already past today means tomorrow', () => {
		expect(parseResetTime({ text: '7pm', timeZone: 'Asia/Calcutta', now })?.toISOString()).toBe(
			'2026-12-04T13:30:00.000Z',
		)
	})

	test('24-hour times and "tomorrow at"', () => {
		expect(parseResetTime({ text: '21:15', timeZone: 'UTC', now })?.toISOString()).toBe('2026-12-03T21:15:00.000Z')
		expect(parseResetTime({ text: 'tomorrow at 9am', timeZone: 'UTC', now })?.toISOString()).toBe(
			'2026-12-04T09:00:00.000Z',
		)
	})

	test('a date early next year seen in December', () => {
		const late = new Date('2026-12-30T10:00:00Z')
		expect(parseResetTime({ text: 'Jan 2, 9am', timeZone: 'UTC', now: late })?.toISOString()).toBe(
			'2027-01-02T09:00:00.000Z',
		)
	})

	test('nonsense is null; an unknown time zone falls back to this Mac', () => {
		expect(parseResetTime({ text: 'soon', now })).toBeNull()
		expect(parseResetTime({ text: '9pm', timeZone: 'Not/AZone', now })).not.toBeNull()
	})
})

const state: AccountsState = {
	primary: 'work',
	active: 'work',
	accounts: [
		{ name: 'work', configDir: '~/.claude' },
		{ name: 'personal', configDir: '~/.claude-account2' },
	],
	limitedUntil: {},
}

describe('accounts', () => {
	test('the primary is used unless it is limited', () => {
		expect(pickAccount({ state, now })?.name).toBe('work')
		const limited = { ...state, limitedUntil: { work: '2026-12-03T15:30:00Z' } }
		expect(pickAccount({ state: limited, now })?.name).toBe('personal')
		// Back to the primary once its reset time has passed.
		expect(pickAccount({ state: limited, now: new Date('2026-12-03T15:31:00Z') })?.name).toBe('work')
	})

	test('with every account limited, the one that resets first', () => {
		const both = { ...state, limitedUntil: { work: '2026-12-05T00:00:00Z', personal: '2026-12-03T18:00:00Z' } }
		expect(pickAccount({ state: both, now })?.name).toBe('personal')
	})

	test('failover marks the account and moves to a free one', () => {
		const first = failover({ state, name: 'work', until: new Date('2026-12-03T15:30:00Z'), now })
		expect(first.next?.name).toBe('personal')
		expect(first.state.active).toBe('personal')
		expect(first.state.limitedUntil.work).toBe('2026-12-03T15:30:00.000Z')
		const second = failover({ state: first.state, name: 'personal', until: new Date('2026-12-03T18:00:00Z'), now })
		expect(second.next).toBeNull()
	})

	test('the default folder runs without CLAUDE_CONFIG_DIR, another one with it', () => {
		expect(isDefaultDir({ configDir: '~/.claude' })).toBe(true)
		expect(isDefaultDir({ configDir: join(homedir(), '.claude/') })).toBe(true)
		expect(isDefaultDir({ configDir: '~/.claude-account2' })).toBe(false)
		const base = { CLAUDE_CONFIG_DIR: '/tmp/stale', PATH: '/bin' }
		expect(accountEnv({ account: state.accounts[0]!, base }).CLAUDE_CONFIG_DIR).toBeUndefined()
		expect(accountEnv({ account: state.accounts[1]!, base })).toEqual({
			PATH: '/bin',
			CLAUDE_CONFIG_DIR: join(homedir(), '.claude-account2'),
		})
	})
})

describe('syncTranscript', () => {
	const entry = (uuid: string, text: string): SessionStoreEntry => ({ type: 'user', uuid, message: { content: text } })

	test("copies the session and its subagents into the other account's project folder", async () => {
		const configDir = await mkdtemp(join(tmpdir(), 'bol-account-'))
		const cwd = await mkdtemp(join(tmpdir(), 'bol-cwd-'))
		const slug = await projectSlug({ cwd })
		const store = {
			async load(key: { sessionId: string; subpath?: string }) {
				if (key.subpath == null) return [entry('a', 'hello'), entry('b', 'again')]
				return key.subpath === 'subagents/agent-1' ? [entry('c', 'sub')] : null
			},
			async listSubkeys() {
				return ['subagents/agent-1', '../../escape']
			},
		}
		const id = '00000000-0000-4000-8000-000000000001'
		const dir = join(configDir, 'projects', slug)
		// A stale copy from an earlier switch is replaced by the full history.
		await Bun.write(join(dir, `${id}.jsonl`), JSON.stringify(entry('a', 'hello')) + '\n')
		expect(await syncTranscript({ store, sessionId: id, configDir, cwd })).toBe(true)
		const main = (await readFile(join(dir, `${id}.jsonl`), 'utf8')).trim().split('\n')
		expect(main.map((l) => JSON.parse(l).uuid)).toEqual(['a', 'b'])
		const sub = await readFile(join(dir, id, 'subagents', 'agent-1.jsonl'), 'utf8')
		expect(JSON.parse(sub.trim()).uuid).toBe('c')
	})

	test("reports a session Bol doesn't have", async () => {
		const configDir = await mkdtemp(join(tmpdir(), 'bol-account-'))
		const store = { load: async () => null, listSubkeys: async () => [] }
		expect(await syncTranscript({ store, sessionId: 'x', configDir, cwd: tmpdir() })).toBe(false)
	})

	test('project folder names match Claude Code', async () => {
		expect(await projectSlug({ cwd: '/nonexistent/.bol/work space' })).toBe('-nonexistent--bol-work-space')
	})

	test('another account still mirrors to Bol, but resumes from its own folder', async () => {
		const archive = makeThreadArchive()
		const custom = storeFor({ store: archive, account: state.accounts[1]! })
		expect(await custom.load({ projectKey: 'p', sessionId: 'whatever' })).toBeNull()
		expect(custom.append).toBe(archive.append)
		expect(storeFor({ store: archive, account: state.accounts[0]! })).toBe(archive)
	})
})

describe('smart account selection', () => {
	const at = (iso: string) => new Date(iso)
	// personal 57% resets Wed 8:30; work 2% resets Sun 5:30.
	const usage = {
		work: { percent: 2, resetsAt: at('2026-12-06T00:00:00Z') },
		personal: { percent: 57, resetsAt: at('2026-12-02T03:00:00Z') },
	}
	const early = at('2026-12-01T00:00:00Z')

	test('spends the account whose weekly limit resets first, even when it is not the primary', () => {
		expect(pickAccount({ state, now: early, usage })?.name).toBe('personal')
	})

	test('goes the other way when the primary resets first', () => {
		const flipped = { ...usage, work: { percent: 90, resetsAt: at('2026-12-01T12:00:00Z') } }
		expect(pickAccount({ state, now: early, usage: flipped })?.name).toBe('work')
	})

	test('an exhausted account is skipped', () => {
		const full = { ...usage, personal: { percent: 100, resetsAt: usage.personal.resetsAt } }
		expect(pickAccount({ state, now: early, usage: full })?.name).toBe('work')
	})

	test('a limited account is skipped', () => {
		const limited = { ...state, limitedUntil: { personal: '2026-12-01T05:00:00Z' } }
		expect(pickAccount({ state: limited, now: early, usage })?.name).toBe('work')
	})

	test('equal resets prefer the primary, then the configured order', () => {
		const same = { work: usage.personal, personal: usage.personal }
		expect(pickAccount({ state, now: early, usage: same })?.name).toBe('work')
		expect(pickAccount({ state: { ...state, primary: 'personal' }, now: early, usage: same })?.name).toBe('personal')
		const three = { ...state, primary: 'gone', accounts: [...state.accounts, { name: 'x', configDir: '~/.claude-x' }] }
		expect(chooseSmart({ state: three, usage: { ...same, x: usage.personal }, now: early }).pick?.name).toBe('work')
	})

	test('an account with no running weekly window goes last', () => {
		const fresh = { ...usage, work: { percent: 0, resetsAt: null } }
		expect(pickAccount({ state, now: early, usage: fresh })?.name).toBe('personal')
	})

	test('unknown usage for a free account falls back to primary-first', () => {
		const missing = { work: usage.work, personal: null }
		expect(chooseSmart({ state, usage: missing, now: early }).pick).toBeNull()
		expect(pickAccount({ state, now: early, usage: missing })?.name).toBe('work')
		const stale = { ...usage, personal: { percent: 10, resetsAt: at('2026-11-30T00:00:00Z') } }
		expect(pickAccount({ state, now: early, usage: stale })?.name).toBe('work')
	})

	test('a limited account does not need usage data', () => {
		const limited = { ...state, limitedUntil: { personal: '2026-12-01T05:00:00Z' } }
		expect(pickAccount({ state: limited, now: early, usage: { work: usage.work, personal: null } })?.name).toBe('work')
	})

	test('every account exhausted falls back to the existing order', () => {
		const full = {
			work: { percent: 100, resetsAt: usage.work.resetsAt },
			personal: { percent: 100, resetsAt: usage.personal.resetsAt },
		}
		expect(pickAccount({ state, now: early, usage: full })?.name).toBe('work')
	})

	test('Primary first ignores usage', () => {
		expect(pickAccount({ state: { ...state, selection: 'primary' }, now: early, usage })?.name).toBe('work')
	})

	test('a running task stays on its account unless that account is limited', () => {
		expect(pickAccount({ state, now: early, usage, stay: 'work' })?.name).toBe('work')
		const limited = { ...state, limitedUntil: { work: '2026-12-01T05:00:00Z' } }
		expect(pickAccount({ state: limited, now: early, usage, stay: 'work' })?.name).toBe('personal')
	})

	test('a file without the selection field means smart; a bad value too', () => {
		expect(selectionOf({ state })).toBe('smart')
		expect(selectionOf({ state: { ...state, selection: 'primary' } })).toBe('primary')
	})

	test('loads an older file without selection, and ignores a bad value', () => {
		const old = '{"primary":"work","active":"work","accounts":[{"name":"work","configDir":"~/.claude"}]}'
		const loaded = parseAccounts({ text: old })
		expect(loaded.limitedUntil).toEqual({})
		expect(selectionOf({ state: loaded })).toBe('smart')
		expect(selectionOf({ state: parseAccounts({ text: old.replace('"active"', '"selection":"primary","active"') }) })).toBe(
			'primary',
		)
		expect(selectionOf({ state: parseAccounts({ text: old.replace('"active"', '"selection":"???","active"') }) })).toBe('smart')
	})

	test('weekly usage is read from the new and the older response shapes', () => {
		const modern = parseWeekly({
			object: {
				limits: [
					{ group: 'session', percent: 40 },
					{ group: 'weekly', percent: 30, scope: { model: { display_name: 'Opus' } } },
					{ group: 'weekly', percent: 57, resets_at: '2026-12-02T03:00:00Z' },
				],
			},
		})
		expect(modern?.percent).toBe(57)
		expect(modern?.resetsAt?.toISOString()).toBe('2026-12-02T03:00:00.000Z')
		expect(parseWeekly({ object: { seven_day: { utilization: 20, resets_at: '2026-12-06T00:00:00Z' } } })?.percent).toBe(20)
		expect(parseWeekly({ object: { five_hour: { utilization: 20 } } })).toBeNull()
	})

	test('keychain service names follow Claude Code', () => {
		expect(keychainService({ configDir: '~/.claude' })).toBe('Claude Code-credentials')
		expect(keychainService({ configDir: '~/.claude-account2' })).toMatch(/^Claude Code-credentials-[0-9a-f]{8}$/)
	})

	test('usage is cached for a few minutes, failures retried sooner', async () => {
		clearUsageCache()
		let calls = 0
		const fetcher = async () => {
			calls++
			return calls === 1 ? null : usage.work
		}
		const accounts = [state.accounts[0]!]
		const t = early.getTime()
		await weeklyUsage({ accounts, now: new Date(t), fetcher })
		await weeklyUsage({ accounts, now: new Date(t + 30_000), fetcher })
		expect(calls).toBe(1)
		await weeklyUsage({ accounts, now: new Date(t + 61_000), fetcher })
		expect(calls).toBe(2)
		await weeklyUsage({ accounts, now: new Date(t + 120_000), fetcher })
		expect(calls).toBe(2)
		await weeklyUsage({ accounts, now: new Date(t + 61_000 + 181_000), fetcher })
		expect(calls).toBe(3)
		clearUsageCache()
		const failing = await weeklyUsage({
			accounts,
			now: early,
			fetcher: async () => {
				throw new Error('offline')
			},
		})
		expect(failing.work).toBeNull()
	})
})
