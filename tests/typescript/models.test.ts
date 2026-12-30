import { describe, expect, test } from 'bun:test'
import type { ModelInfo } from '@anthropic-ai/claude-agent-sdk'
import { listedModels } from '../../src/typescript/models'

const row = (value: string, resolvedModel: string | undefined, description: string): ModelInfo => ({
	value,
	resolvedModel,
	displayName: value,
	description,
})

describe('listedModels', () => {
	test('one row per resolved model, recommended marked, default row dropped', () => {
		const listed = listedModels({
			models: [
				row('default', 'claude-opus-5-5', 'Opus 5.5 · Best for everyday, complex tasks'),
				row('opus', 'claude-opus-5-5', 'Opus 5.5 · Best for everyday, complex tasks'),
				row('sonnet', 'claude-sonnet-5-5', 'Sonnet 5.5 · Efficient for routine tasks'),
			],
		})
		expect(listed.map((m) => m.id)).toEqual(['claude-opus-5-5', 'claude-sonnet-5-5'])
		expect(listed.map((m) => m.isRecommended)).toEqual([true, false])
		expect(listed[0]?.displayName).toBe('opus')
	})

	test('keeps a default that resolves to a model not otherwise listed', () => {
		const listed = listedModels({
			models: [row('default', 'claude-new-6', 'New 6 · Newest'), row('haiku', 'claude-haiku-5-5', 'Haiku 5.5')],
		})
		expect(listed.map((m) => m.id)).toEqual(['claude-haiku-5-5', 'claude-new-6'])
	})

	test('falls back to the alias when no resolved model is given', () => {
		expect(listedModels({ models: [row('default', undefined, ''), row('opus', undefined, 'Opus')] })).toEqual([
			{ id: 'opus', displayName: 'opus', description: 'Opus', isRecommended: false },
		])
	})
})
