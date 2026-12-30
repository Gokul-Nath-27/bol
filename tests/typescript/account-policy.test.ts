import { describe, expect, test } from 'bun:test'
import { decide, ruleMatches, type RuntimeState } from '../../src/typescript/account-policy'
import { parseAccountSettings, type AccountSettings } from '../../src/typescript/account-settings'

const at = (iso: string) => new Date(iso)
const early = at('2026-12-01T00:00:00Z')

const base = parseAccountSettings({
	value: {
		accounts: [
			{ id: 'work', name: 'Work', configDir: '~/.claude' },
			{ id: 'personal', name: 'Personal', configDir: '~/.claude-account2' },
		],
	},
})
const with_ = (patch: Partial<AccountSettings>): AccountSettings => ({ ...base, ...patch })
const smart = with_({ strategy: 'soonestReset' })
const fresh: RuntimeState = { active: 'work', limitedUntil: {}, needsLogin: [] }
const limited = (limits: Record<string, string>): RuntimeState => ({ ...fresh, limitedUntil: limits })

// personal 57% resets Wed 8:30; work 2% resets Sun 5:30.
const usage = {
	work: { percent: 2, resetsAt: at('2026-12-06T00:00:00Z') },
	personal: { percent: 57, resetsAt: at('2026-12-02T03:00:00Z') },
}

const pick = (args: Parameters<typeof decide>[0]) => decide(args).pick?.id

describe('decide: priority', () => {
	test('the top account is used until it is limited, then back once it resets', () => {
		expect(pick({ settings: base, state: fresh, now: early, usage })).toBe('work')
		const state = limited({ work: '2026-12-01T05:00:00Z' })
		expect(pick({ settings: base, state, now: early })).toBe('personal')
		expect(pick({ settings: base, state, now: at('2026-12-01T05:01:00Z') })).toBe('work')
	})

	test('list order is the priority, so reordering changes the pick', () => {
		const reordered = with_({ accounts: [...base.accounts].reverse() })
		expect(pick({ settings: reordered, state: fresh, now: early })).toBe('personal')
		expect(decide({ settings: reordered, state: fresh, now: early }).reason).toBe('Personal is first in your list')
	})

	test('disabled and signed-out accounts are skipped', () => {
		const off = with_({ accounts: [{ ...base.accounts[0]!, isEnabled: false }, base.accounts[1]!] })
		expect(pick({ settings: off, state: fresh, now: early })).toBe('personal')
		expect(pick({ settings: base, state: { ...fresh, needsLogin: ['work'] }, now: early })).toBe('personal')
		expect(
			decide({ settings: base, state: { ...fresh, needsLogin: ['work', 'personal'] }, now: early }).reason,
		).toBe('No account is signed in')
	})

	test('an exhausted weekly allowance counts as limited', () => {
		const full = { ...usage, work: { percent: 100, resetsAt: usage.work.resetsAt } }
		expect(pick({ settings: base, state: fresh, now: early, usage: full })).toBe('personal')
	})
})

describe('decide: soonest reset', () => {
	test('spends the account whose weekly limit resets first', () => {
		expect(pick({ settings: smart, state: fresh, now: early, usage })).toBe('personal')
		const flipped = { ...usage, work: { percent: 90, resetsAt: at('2026-12-01T12:00:00Z') } }
		expect(pick({ settings: smart, state: fresh, now: early, usage: flipped })).toBe('work')
	})

	test('limited or exhausted accounts are skipped', () => {
		expect(pick({ settings: smart, state: limited({ personal: '2026-12-01T05:00:00Z' }), now: early, usage })).toBe(
			'work',
		)
		const full = { ...usage, personal: { percent: 100, resetsAt: usage.personal.resetsAt } }
		expect(pick({ settings: smart, state: fresh, now: early, usage: full })).toBe('work')
	})

	test('equal resets go by list order; no running window goes last', () => {
		const same = { work: usage.personal, personal: usage.personal }
		expect(pick({ settings: smart, state: fresh, now: early, usage: same })).toBe('work')
		const noWindow = { ...usage, work: { percent: 0, resetsAt: null } }
		expect(pick({ settings: smart, state: fresh, now: early, usage: noWindow })).toBe('personal')
	})

	test('unknown or stale usage falls back to list order', () => {
		expect(pick({ settings: smart, state: fresh, now: early, usage: { work: usage.work, personal: null } })).toBe(
			'work',
		)
		const stale = { ...usage, personal: { percent: 10, resetsAt: at('2026-11-30T00:00:00Z') } }
		expect(pick({ settings: smart, state: fresh, now: early, usage: stale })).toBe('work')
	})

	test('a limited account needs no usage data', () => {
		const state = limited({ personal: '2026-12-01T05:00:00Z' })
		expect(pick({ settings: smart, state, now: early, usage: { work: usage.work, personal: null } })).toBe('work')
	})
})

describe('decide: most headroom', () => {
	test('the lowest weekly usage wins', () => {
		const headroom = with_({ strategy: 'mostHeadroom' })
		expect(pick({ settings: headroom, state: fresh, now: early, usage })).toBe('work')
		const flipped = { work: { percent: 80, resetsAt: null }, personal: { percent: 10, resetsAt: null } }
		const d = decide({ settings: headroom, state: fresh, now: early, usage: flipped })
		expect(d.pick?.id).toBe('personal')
		expect(d.reason).toBe('Personal has the most weekly room (10% used)')
	})
})

describe('decide: everything limited', () => {
	test('the account that resets first, said as all limited', () => {
		const state = limited({ work: '2026-12-05T00:00:00Z', personal: '2026-12-03T18:00:00Z' })
		const d = decide({ settings: smart, state, now: early, usage })
		expect(d.pick?.id).toBe('personal')
		expect(d.isAllLimited).toBe(true)
		expect(d.resumesAt?.toISOString()).toBe('2026-12-03T18:00:00.000Z')
		expect(d.reason).toStartWith('Every account is at its limit; Personal is back at')
	})

	test('every account turned off picks none', () => {
		const off = with_({ accounts: base.accounts.map((a) => ({ ...a, isEnabled: false })) })
		expect(decide({ settings: off, state: fresh, now: early }).pick).toBeNull()
	})
})

describe('decide: manual', () => {
	const manual = with_({ mode: 'manual', pinned: 'personal' })

	test('always the pinned account while it is free', () => {
		const d = decide({ settings: manual, state: fresh, now: early, usage })
		expect(d.pick?.id).toBe('personal')
		expect(d.reason).toBe('You picked Personal')
	})

	test('falls back to the others when the pinned one is limited, and says why', () => {
		const d = decide({ settings: manual, state: limited({ personal: '2026-12-01T05:00:00Z' }), now: early })
		expect(d.pick?.id).toBe('work')
		expect(d.reason).toStartWith('Personal is at its limit until')
		expect(d.reason).toEndWith('so Work is first in your list')
	})

	test('a removed pinned account behaves like Smart', () => {
		const gone = with_({ mode: 'manual', pinned: 'deleted' })
		expect(pick({ settings: gone, state: fresh, now: early })).toBe('work')
	})
})

describe('decide: running tasks', () => {
	test('a task stays on its account unless that account is limited', () => {
		expect(pick({ settings: smart, state: fresh, now: early, usage, stay: 'work' })).toBe('work')
		expect(
			pick({
				settings: smart,
				state: limited({ work: '2026-12-01T05:00:00Z' }),
				now: early,
				usage,
				stay: 'work',
			}),
		).toBe('personal')
	})
})

describe('time rules', () => {
	const local = (day: number, hour: number, minute = 0) => new Date(2026, 11, 27 + day, hour, minute)
	const weekdays = { account: 'personal', days: [1, 2, 3, 4, 5], from: '09:00', to: '19:00' }

	test('matches its days and hours in local time', () => {
		expect(ruleMatches({ rule: weekdays, now: local(1, 10) })).toBe(true)
		expect(ruleMatches({ rule: weekdays, now: local(1, 19) })).toBe(false)
		expect(ruleMatches({ rule: weekdays, now: local(1, 8, 59) })).toBe(false)
		expect(ruleMatches({ rule: weekdays, now: local(6, 10) })).toBe(false)
	})

	test('a rule across midnight belongs to the day it starts', () => {
		const night = { account: 'personal', days: [5], from: '22:00', to: '06:00' }
		expect(ruleMatches({ rule: night, now: local(5, 23) })).toBe(true)
		expect(ruleMatches({ rule: night, now: local(6, 5) })).toBe(true)
		expect(ruleMatches({ rule: night, now: local(6, 23) })).toBe(false)
		expect(ruleMatches({ rule: night, now: local(5, 5) })).toBe(false)
	})

	test('equal from and to means the whole day', () => {
		expect(
			ruleMatches({ rule: { account: 'x', days: [6, 7], from: '00:00', to: '00:00' }, now: local(7, 13) }),
		).toBe(true)
	})

	test('a matching rule lifts its account first; a limit still fails over', () => {
		const ruled = with_({ rules: [weekdays] })
		const d = decide({ settings: ruled, state: fresh, now: local(1, 10) })
		expect(d.pick?.id).toBe('personal')
		expect(d.reason).toBe('your time rule puts Personal first now')
		expect(pick({ settings: ruled, state: fresh, now: local(6, 10) })).toBe('work')
		const busy = limited({ personal: new Date(local(1, 12)).toISOString() })
		expect(pick({ settings: ruled, state: busy, now: local(1, 10) })).toBe('work')
	})
})
