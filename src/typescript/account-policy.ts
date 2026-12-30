// The one place that decides which Claude account Bol runs on. Pure: no files, no clock, no network.

import type { Account, AccountSettings, TimeRule } from './account-settings'

export type WeeklyUsage = { percent: number; resetsAt: Date | null }
export type UsageById = Record<string, WeeklyUsage | null>

export type RuntimeState = {
	active: string | null
	limitedUntil: Record<string, string>
	needsLogin: string[]
}

export type Decision = {
	pick: Account | null
	reason: string
	isAllLimited: boolean
	resumesAt: Date | null
}

export function limitedUntil({ state, id, now }: { state: RuntimeState; id: string; now: Date }): Date | null {
	const text = state.limitedUntil[id]
	if (text == null) return null
	const at = new Date(text)
	return at.getTime() > now.getTime() ? at : null
}

export function clockText({ date, now }: { date: Date; now: Date }): string {
	const time = date.toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit' })
	if (date.toDateString() === now.toDateString()) return time
	return `${date.toLocaleDateString('en-US', { weekday: 'short' })} ${time}`
}

function minutes({ text }: { text: string }): number {
	const [h, m] = text.split(':').map(Number)
	return h! * 60 + m!
}

const isoDay = (date: Date) => ((date.getDay() + 6) % 7) + 1

export function ruleMatches({ rule, now }: { rule: TimeRule; now: Date }): boolean {
	const from = minutes({ text: rule.from })
	const to = minutes({ text: rule.to })
	const at = now.getHours() * 60 + now.getMinutes()
	const today = rule.days.includes(isoDay(now))
	if (from === to) return today
	if (from < to) return today && at >= from && at < to
	const yesterday = rule.days.includes(isoDay(new Date(now.getTime() - 86_400_000)))
	return (today && at >= from) || (yesterday && at < to)
}

function usable({ usage, now }: { usage: WeeklyUsage | null | undefined; now: Date }): WeeklyUsage | null {
	if (usage == null || !Number.isFinite(usage.percent)) return null
	if (usage.resetsAt != null && usage.resetsAt.getTime() <= now.getTime()) return null
	return usage
}

function rank({
	settings,
	candidates,
	usage,
	now,
}: {
	settings: AccountSettings
	candidates: Account[]
	usage: UsageById
	now: Date
}): { pick: Account; reason: string } {
	const first = candidates[0]!
	const byList = () => ({
		pick: first,
		reason:
			first.id === settings.accounts.find((a) => a.isEnabled)?.id
				? `${first.name} is first in your list`
				: `${first.name} is the first free account in your list`,
	})
	if (settings.strategy === 'priority' || candidates.length === 1) return byList()
	const known = candidates.map((a) => ({ account: a, usage: usable({ usage: usage[a.id], now }) }))
	if (known.some((k) => k.usage == null)) {
		const missing = known.filter((k) => k.usage == null).map((k) => k.account.name)
		return { pick: first, reason: `${first.name} is first in your list (no usage yet for ${missing.join(', ')})` }
	}
	const order = (a: Account) => candidates.indexOf(a)
	if (settings.strategy === 'mostHeadroom') {
		const best = [...known].sort(
			(a, b) => a.usage!.percent - b.usage!.percent || order(a.account) - order(b.account),
		)[0]!
		return {
			pick: best.account,
			reason: `${best.account.name} has the most weekly room (${Math.round(best.usage!.percent)}% used)`,
		}
	}
	const resets = (k: (typeof known)[number]) => k.usage!.resetsAt?.getTime() ?? Infinity
	const best = [...known].sort((a, b) => resets(a) - resets(b) || order(a.account) - order(b.account))[0]!
	const at = best.usage!.resetsAt
	return {
		pick: best.account,
		reason:
			at == null
				? `${best.account.name} is first in your list`
				: `${best.account.name} resets its weekly limit first (${clockText({ date: at, now })})`,
	}
}

export function decide({
	settings,
	state,
	usage = {},
	now,
	stay,
}: {
	settings: AccountSettings
	state: RuntimeState
	usage?: UsageById
	now: Date
	stay?: string
}): Decision {
	const enabled = settings.accounts.filter((a) => a.isEnabled)
	if (enabled.length === 0)
		return { pick: null, reason: 'Every account is turned off', isAllLimited: false, resumesAt: null }
	const signedIn = enabled.filter((a) => !state.needsLogin.includes(a.id))
	if (signedIn.length === 0)
		return { pick: enabled[0]!, reason: 'No account is signed in', isAllLimited: false, resumesAt: null }
	const free = signedIn.filter((a) => limitedUntil({ state, id: a.id, now }) == null)
	const candidates = free.filter((a) => (usable({ usage: usage[a.id], now })?.percent ?? 0) < 100)

	if (candidates.length === 0) {
		const soonest = [...signedIn].sort(
			(a, b) =>
				(limitedUntil({ state, id: a.id, now })?.getTime() ?? Infinity) -
				(limitedUntil({ state, id: b.id, now })?.getTime() ?? Infinity),
		)[0]!
		const at =
			limitedUntil({ state, id: soonest.id, now }) ?? usable({ usage: usage[soonest.id], now })?.resetsAt ?? null
		return {
			pick: soonest,
			reason: `Every account is at its limit${at == null ? '' : `; ${soonest.name} is back at ${clockText({ date: at, now })}`}`,
			isAllLimited: true,
			resumesAt: at,
		}
	}
	const done = (pick: Account, reason: string): Decision => ({ pick, reason, isAllLimited: false, resumesAt: null })

	const staying = stay == null ? undefined : free.find((a) => a.id === stay)
	if (staying != null) return done(staying, `A running task stays on ${staying.name}`)

	let prefix = ''
	if (settings.mode === 'manual') {
		const pinned = settings.accounts.find((a) => a.id === settings.pinned)
		if (pinned != null && candidates.includes(pinned)) return done(pinned, `You picked ${pinned.name}`)
		if (pinned == null) prefix = 'The picked account is gone, so Smart: '
		else if (!pinned.isEnabled) prefix = `${pinned.name} is turned off, so `
		else if (state.needsLogin.includes(pinned.id)) prefix = `${pinned.name} needs signing in again, so `
		else {
			const until = limitedUntil({ state, id: pinned.id, now })
			prefix = `${pinned.name} is at its limit${until == null ? '' : ` until ${clockText({ date: until, now })}`}, so `
		}
	}

	const rule = settings.rules.find((r) => ruleMatches({ rule: r, now }) && candidates.some((a) => a.id === r.account))
	if (rule != null) {
		const pick = candidates.find((a) => a.id === rule.account)!
		return done(pick, `${prefix}your time rule puts ${pick.name} first now`)
	}
	const ranked = rank({ settings, candidates, usage, now })
	return done(ranked.pick, prefix + ranked.reason)
}
