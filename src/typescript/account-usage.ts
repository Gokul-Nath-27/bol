// Weekly "all models" usage per Claude account, from the endpoint Claude Code's /usage uses (the app's
// Settings reads the same one). Read-only: logins are only read, never refreshed or rewritten.

import { createHash } from 'node:crypto'
import { readFile } from 'node:fs/promises'
import { homedir } from 'node:os'
import { join } from 'node:path'
import type { Account } from './account-settings'
import type { UsageById, WeeklyUsage } from './account-policy'
import { expandHome } from './accounts'
import { log } from './protocol'

const ENDPOINT = 'https://api.anthropic.com/api/oauth/usage'
const KEYCHAIN_SERVICE = 'Claude Code-credentials'
export const USAGE_TTL_MS = 3 * 60_000
export const USAGE_FAILURE_TTL_MS = 60_000

export function parseWeekly({ object }: { object: Record<string, unknown> }): WeeklyUsage | null {
	const date = (v: unknown) => (typeof v === 'string' && !Number.isNaN(Date.parse(v)) ? new Date(v) : null)
	const limits = Array.isArray(object.limits) ? (object.limits as Record<string, any>[]) : []
	const weekly = limits.find((l) => l?.group === 'weekly' && l.scope?.model?.display_name == null)
	if (weekly != null && typeof weekly.percent === 'number')
		return { percent: weekly.percent, resetsAt: date(weekly.resets_at) }
	const old = object.seven_day as Record<string, unknown> | null | undefined
	if (old != null && typeof old.utilization === 'number')
		return { percent: old.utilization, resetsAt: date(old.resets_at) }
	return null
}

/** The keychain service Claude Code keeps a config folder's login under. */
export function keychainService({ configDir }: { configDir: string }): string {
	const path = expandHome({ path: configDir }).replace(/(.)\/+$/, '$1')
	if (path === join(homedir(), '.claude')) return KEYCHAIN_SERVICE
	return `${KEYCHAIN_SERVICE}-${createHash('sha256').update(path).digest('hex').slice(0, 8)}`
}

export async function accessToken({ account }: { account: Pick<Account, 'configDir'> }): Promise<string | null> {
	const dir = expandHome({ path: account.configDir })
	let json: string | null = null
	try {
		const p = Bun.spawn(['/usr/bin/security', 'find-generic-password', '-s', keychainService(account), '-w'], {
			stdout: 'pipe',
			stderr: 'ignore',
		})
		const out = await new Response(p.stdout).text()
		if ((await p.exited) === 0) json = out
	} catch {}
	json ??= await readFile(join(dir, '.credentials.json'), 'utf8').catch(() => null)
	try {
		const oauth = JSON.parse(json ?? '').claudeAiOauth
		return typeof oauth?.accessToken === 'string' && Number(oauth.expiresAt) > Date.now() ? oauth.accessToken : null
	} catch {
		return null
	}
}

export async function fetchWeekly({ account }: { account: Account }): Promise<WeeklyUsage | null> {
	const token = await accessToken({ account })
	if (token == null) return null
	const res = await fetch(ENDPOINT, {
		headers: { Authorization: `Bearer ${token}`, 'anthropic-beta': 'oauth-2025-04-20' },
		signal: AbortSignal.timeout(15_000),
	})
	if (!res.ok) throw new Error(`usage endpoint answered ${res.status}`)
	return parseWeekly({ object: (await res.json()) as Record<string, unknown> })
}

const cache = new Map<string, { at: number; usage: WeeklyUsage | null }>()

/** Every account's weekly usage, refreshed when older than the TTL; null for an account whose usage can't be read. */
export async function weeklyUsage({
	accounts,
	now,
	fetcher = fetchWeekly,
}: {
	accounts: Account[]
	now: Date
	fetcher?: (args: { account: Account }) => Promise<WeeklyUsage | null>
}): Promise<UsageById> {
	const entries = await Promise.all(
		accounts.map(async (account) => {
			const hit = cache.get(account.id)
			const ttl = hit?.usage == null ? USAGE_FAILURE_TTL_MS : USAGE_TTL_MS
			if (hit != null && now.getTime() - hit.at < ttl) return [account.id, hit.usage] as const
			let usage: WeeklyUsage | null = null
			try {
				usage = await fetcher({ account })
			} catch (e) {
				log({ msg: `claude account ${account.name}: weekly usage unavailable: ${e}` })
			}
			cache.set(account.id, { at: now.getTime(), usage })
			return [account.id, usage] as const
		}),
	)
	return Object.fromEntries(entries)
}

export function clearUsageCache() {
	cache.clear()
}
