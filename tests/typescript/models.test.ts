import { describe, expect, test } from 'bun:test'
import type { ModelInfo } from '@anthropic-ai/claude-agent-sdk'
import { catalogueModels, listedModels } from '../../src/typescript/models'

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

describe('catalogueModels', () => {
	const api = [
		{ id: 'claude-sonnet-5-6', display_name: 'Claude Sonnet 5.6', created_at: '2026-12-21T00:00:00Z' },
		{ id: 'claude-opus-5-6', display_name: 'Claude Opus 5.6', created_at: '2026-12-21T00:00:00Z' },
		{ id: 'claude-fable-5-2', display_name: 'Claude Fable 5.2', created_at: '2026-11-09T18:30:00Z' },
		{ id: 'claude-opus-5-5', display_name: 'Claude Opus 5.5', created_at: '2026-09-21T16:24:00Z' },
		{ id: 'claude-haiku-4-5-20251001', display_name: 'Claude Haiku 4.5', created_at: '2025-10-15T00:00:00Z' },
		{ id: 'claude-haiku-4-5', display_name: 'Claude Haiku 4.5', created_at: '2025-10-15T00:00:00Z' },
		{ id: 'claude-opus-4-5-20251101', display_name: 'Claude Opus 4.5', created_at: '2025-11-24T00:00:00Z' },
		{ id: 'other-model', display_name: 'Other', created_at: '2026-01-01T00:00:00Z' },
	]
	const sdk = [
		row('default', 'claude-opus-5-5', 'Opus 5.5 · Best for everyday, complex tasks'),
		row('opus', 'claude-opus-5-5', 'Opus 5.5 · Best for everyday, complex tasks'),
	]

	test('grouped by family, newest first, dated duplicates of an alias hidden', () => {
		expect(catalogueModels({ api, sdk }).map((m) => m.id)).toEqual([
			'claude-opus-5-6',
			'claude-opus-5-5',
			'claude-opus-4-5-20251101',
			'claude-fable-5-2',
			'claude-sonnet-5-6',
			'claude-haiku-4-5',
			'other-model',
		])
	})

	test('recommended and descriptions come from Claude Code', () => {
		const listed = catalogueModels({ api, sdk })
		expect(listed.find((m) => m.isRecommended)?.id).toBe('claude-opus-5-5')
		expect(listed[1]?.description).toBe('Opus 5.5 · Best for everyday, complex tasks')
		expect(listed[0]).toEqual({
			id: 'claude-opus-5-6',
			displayName: 'Opus 5.6',
			description: '',
			isRecommended: false,
		})
	})
})
