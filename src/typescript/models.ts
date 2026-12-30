// The models Claude Code offers the signed-in account, as Settings lists them. Claude Code names each by alias
// ("opus") and the model it resolves to; Bol keeps the resolved id, so a saved choice names one exact model.

import type { ModelInfo } from '@anthropic-ai/claude-agent-sdk'

export type ListedModel = { id: string; displayName: string; description: string; isRecommended: boolean }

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
