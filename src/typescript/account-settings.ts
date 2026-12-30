// The user's Claude accounts, from the `claudeAccounts` key of ~/.bol/config.json. The app is its only writer;
// the brain reads it at startup and gets every later change pushed over stdin (`accountsChanged`).

import { readFile } from 'node:fs/promises'
import { z } from 'zod'
import { CONFIG_FILE } from './constants'
import { log } from './protocol'

const Time = z.string().regex(/^\d{1,2}:\d{2}$/)

export const AccountSettingsSchema = z.object({
	mode: z.enum(['smart', 'manual']).catch('smart').default('smart'),
	pinned: z.string().nullable().catch(null).default(null),
	strategy: z.enum(['priority', 'soonestReset', 'mostHeadroom']).catch('priority').default('priority'),
	accounts: z
		.array(
			z.object({
				id: z.string().min(1),
				name: z.string().min(1),
				configDir: z.string().min(1),
				isEnabled: z.boolean().catch(true).default(true),
			}),
		)
		.default([]),
	rules: z
		.array(
			z.object({
				account: z.string(),
				days: z.array(z.number().int().min(1).max(7)).default([1, 2, 3, 4, 5, 6, 7]),
				from: Time,
				to: Time,
			}),
		)
		.catch([])
		.default([]),
})

export type AccountSettings = z.infer<typeof AccountSettingsSchema>
export type Account = AccountSettings['accounts'][number]
export type TimeRule = AccountSettings['rules'][number]

export const DEFAULT_ACCOUNT: Account = { id: 'default', name: 'Claude', configDir: '~/.claude', isEnabled: true }

export function parseAccountSettings({ value }: { value: unknown }): AccountSettings {
	const settings = AccountSettingsSchema.parse(value ?? {})
	const seen = new Set<string>()
	const accounts = settings.accounts.filter((a) => !seen.has(a.id) && seen.add(a.id))
	return { ...settings, accounts: accounts.length > 0 ? accounts : [DEFAULT_ACCOUNT] }
}

let current: AccountSettings | null = null

export function accountSettings(): AccountSettings {
	return current ?? parseAccountSettings({ value: {} })
}

export function setAccountSettings({ value }: { value: unknown }): boolean {
	try {
		current = parseAccountSettings({ value })
		return true
	} catch (e) {
		log({ msg: `claude accounts: settings rejected, keeping the last good ones: ${e}` })
		return false
	}
}

export async function loadAccountSettings({ file = CONFIG_FILE }: { file?: string } = {}): Promise<AccountSettings> {
	const text = await readFile(file, 'utf8').catch(() => null)
	if (text != null) {
		try {
			setAccountSettings({ value: JSON.parse(text).claudeAccounts })
		} catch (e) {
			log({ msg: `config.json unreadable for accounts: ${e}` })
		}
	}
	return accountSettings()
}
