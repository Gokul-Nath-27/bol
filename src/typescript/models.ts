// The models the signed-in account can use, as Settings lists them: the live catalogue from the Models API (the one
// claude.ai and the desktop app draw on), with Claude Code's supportedModels() marking the recommended one and
// filling in when the API can't be reached.

import type { ModelInfo } from '@anthropic-ai/claude-agent-sdk'
import { accessToken } from './account-usage'
import type { Account } from './account-settings'

export type ListedModel = { id: string; displayName: string; description: string; isRecommended: boolean }
export type ApiModel = { id: string; display_name?: string; created_at?: string }

const MODELS_ENDPOINT = 'https://api.anthropic.com/v1/models'
const FAMILIES = ['opus', 'fable', 'sonnet', 'haiku']

/** One row per model, in Claude Code's order; its "default" row only marks the recommended one. */
export function listedModels({ models }: { models: ModelInfo[] }): ListedModel[] {
	const isDefault = (m: ModelInfo) => m.value === 'default'
	const recommended = models.find(isDefault)?.resolvedModel
	const seen = new Set<string>()
	const listed: ListedModel[] = []
	for (const m of [...models.filter((m) => !isDefault(m)), ...models.filter(isDefault)]) {
		const id = m.resolvedModel ?? m.value
		if (seen.has(id) || (isDefault(m) && m.resolvedModel == null)) continue
		seen.add(id)
		listed.push({ id, displayName: m.displayName, description: m.description, isRecommended: id === recommended })
	}
	return listed
}

const familyOf = (id: string) => id.replace(/^claude-/, '').split('-')[0] ?? id
const undated = (id: string) => id.replace(/-\d{8}$/, '')

/** The API's catalogue grouped by family (Opus, Fable, Sonnet, Haiku, then others), newest first in each. A dated id
 *  is dropped when its undated alias is listed too. Claude Code's rows give descriptions and the recommended one. */
export function catalogueModels({ api, sdk = [] }: { api: ApiModel[]; sdk?: ModelInfo[] }): ListedModel[] {
	const ids = new Set(api.map((m) => m.id))
	const fromSdk = new Map(listedModels({ models: sdk }).map((m) => [m.id, m]))
	const recommended = [...fromSdk.values()].find((m) => m.isRecommended)?.id
	const rank = (id: string) => {
		const i = FAMILIES.indexOf(familyOf(id))
		return i < 0 ? FAMILIES.length : i
	}
	const time = (m: ApiModel) => Date.parse(m.created_at ?? '') || 0
	const seen = new Set<string>()
	return api
		.filter((m) => m.id !== '' && !(m.id !== undated(m.id) && ids.has(undated(m.id))))
		.filter((m) => !seen.has(m.id) && seen.add(m.id) != null)
		.sort(
			(a, b) =>
				rank(a.id) - rank(b.id) ||
				familyOf(a.id).localeCompare(familyOf(b.id)) ||
				time(b) - time(a) ||
				b.id.localeCompare(a.id),
		)
		.map((m) => {
			const sdkRow = fromSdk.get(m.id)
			const name = m.display_name?.replace(/^Claude /, '') ?? m.id
			const detail = sdkRow?.description.split(' · ').slice(1).join(' · ') ?? ''
			return {
				id: m.id,
				displayName: name,
				description: detail === '' ? '' : `${name} · ${detail}`,
				isRecommended: m.id === recommended,
			}
		})
}

/** Every page of the Models API for one account's login; null when it has no usable login or the call fails. */
export async function fetchApiModels({ account }: { account: Account }): Promise<ApiModel[] | null> {
	const token = await accessToken({ account })
	if (token == null) return null
	const models: ApiModel[] = []
	let after: string | undefined
	for (let page = 0; page < 20; page++) {
		const url = `${MODELS_ENDPOINT}?limit=100${after == null ? '' : `&after_id=${encodeURIComponent(after)}`}`
		const res = await fetch(url, {
			headers: {
				Authorization: `Bearer ${token}`,
				'anthropic-beta': 'oauth-2025-04-20',
				'anthropic-version': '2023-06-01',
			},
			signal: AbortSignal.timeout(15_000),
		})
		if (!res.ok) throw new Error(`models endpoint answered ${res.status}`)
		const body = (await res.json()) as { data?: ApiModel[]; has_more?: boolean; last_id?: string }
		models.push(...(body.data ?? []).filter((m) => typeof m?.id === 'string'))
		if (body.has_more !== true || body.last_id == null) break
		after = body.last_id
	}
	return models
}
