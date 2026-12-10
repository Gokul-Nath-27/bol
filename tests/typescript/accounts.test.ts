import { describe, expect, test } from 'bun:test'
import { mkdtemp, readFile } from 'node:fs/promises'
import { homedir, tmpdir } from 'node:os'
import { join } from 'node:path'
import type { SessionStoreEntry } from '@anthropic-ai/claude-agent-sdk'
import {
	accountEnv,
	failover,
	isDefaultDir,
	parseLimitText,
	parseResetTime,
	pickAccount,
	projectSlug,
	storeFor,
	syncTranscript,
	type AccountsState,
} from '../../src/typescript/accounts'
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

	test('a manual pick sticks, even over a limited account, until it hits a limit', () => {
		const pinned = { ...state, active: 'personal', pinned: 'personal' }
		expect(pickAccount({ state: pinned, now })?.name).toBe('personal')
		const limited = { ...pinned, limitedUntil: { personal: '2026-12-03T18:00:00Z' } }
		expect(pickAccount({ state: limited, now })?.name).toBe('personal')
		const hit = failover({ state: pinned, name: 'personal', until: new Date('2026-12-03T18:00:00Z'), now })
		expect(hit.next?.name).toBe('work')
		expect(hit.state.pinned).toBeUndefined()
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
