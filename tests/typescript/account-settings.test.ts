import { describe, expect, test } from 'bun:test'
import { mkdtemp, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import {
	DEFAULT_ACCOUNT,
	loadAccountSettings,
	parseAccountSettings,
	setAccountSettings,
} from '../../src/typescript/account-settings'

describe('account settings', () => {
	test("a missing key means Smart, priority order, and Claude Code's own folder", () => {
		const s = parseAccountSettings({ value: undefined })
		expect(s.mode).toBe('smart')
		expect(s.strategy).toBe('priority')
		expect(s.accounts).toEqual([DEFAULT_ACCOUNT])
		expect(s.rules).toEqual([])
	})

	test("reads the app's shape, keeps order, and fills defaults", () => {
		const s = parseAccountSettings({
			value: {
				mode: 'manual',
				pinned: 'personal',
				strategy: 'soonestReset',
				accounts: [
					{ id: 'work', name: 'Work', configDir: '~/.claude' },
					{ id: 'personal', name: 'Personal', configDir: '~/.claude-account2', isEnabled: false },
				],
				rules: [{ account: 'work', days: [1, 2, 3, 4, 5], from: '09:00', to: '19:00' }],
			},
		})
		expect(s.accounts.map((a) => a.id)).toEqual(['work', 'personal'])
		expect(s.accounts[0]!.isEnabled).toBe(true)
		expect(s.accounts[1]!.isEnabled).toBe(false)
		expect(s.pinned).toBe('personal')
		expect(s.rules).toHaveLength(1)
	})

	test('bad values fall back instead of failing; duplicate ids keep the first', () => {
		const s = parseAccountSettings({
			value: {
				mode: 'sometimes',
				strategy: 42,
				rules: [{ account: 'x', from: 'noon', to: '19:00' }],
				accounts: [
					{ id: 'a', name: 'A', configDir: '~/.claude' },
					{ id: 'a', name: 'B', configDir: '~/.claude-b' },
				],
			},
		})
		expect(s.mode).toBe('smart')
		expect(s.strategy).toBe('priority')
		expect(s.rules).toEqual([])
		expect(s.accounts.map((a) => a.name)).toEqual(['A'])
	})

	test('a broken update keeps the last good settings', () => {
		expect(setAccountSettings({ value: { accounts: [{ id: 'w', name: 'W', configDir: '~/.claude' }] } })).toBe(true)
		expect(setAccountSettings({ value: { accounts: [{ id: '', name: 1 }] } })).toBe(false)
	})

	test('loads the key from config.json', async () => {
		const dir = await mkdtemp(join(tmpdir(), 'bol-settings-'))
		const file = join(dir, 'config.json')
		await writeFile(
			file,
			JSON.stringify({
				isSilentMode: true,
				claudeAccounts: {
					strategy: 'mostHeadroom',
					accounts: [{ id: 'p', name: 'P', configDir: '~/.bol/accounts/p' }],
				},
			}),
		)
		const s = await loadAccountSettings({ file })
		expect(s.strategy).toBe('mostHeadroom')
		expect(s.accounts[0]!.id).toBe('p')
	})
})
