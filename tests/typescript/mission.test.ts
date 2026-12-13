import { describe, expect, test } from 'bun:test'
import { MissionFieldsSchema, oneLine, stateAfterLoad, stateAfterTurn } from '../../src/typescript/mission'
import { TaskRecordSchema } from '../../src/typescript/tasks'

describe('stateAfterTurn', () => {
	test('a finished turn is done, or failed on error', () => {
		expect(stateAfterTurn({ current: 'running', isError: false })).toBe('done')
		expect(stateAfterTurn({ current: 'running', isError: true })).toBe('failed')
	})

	test('a task that asked or reported a block keeps that state when its turn ends', () => {
		expect(stateAfterTurn({ current: 'needs_input', isError: false })).toBe('needs_input')
		expect(stateAfterTurn({ current: 'blocked', isError: true })).toBe('blocked')
	})
})

describe('stateAfterLoad', () => {
	test('old records without a state are done', () => {
		expect(stateAfterLoad({ state: undefined })).toBe('done')
	})

	test('a task that was running when Bol quit is failed, others keep their state', () => {
		expect(stateAfterLoad({ state: 'running' })).toBe('failed')
		expect(stateAfterLoad({ state: 'needs_input' })).toBe('needs_input')
		expect(stateAfterLoad({ state: 'blocked' })).toBe('blocked')
	})
})

describe('record fields', () => {
	test('an old record parses with every mission field missing', () => {
		const parsed = MissionFieldsSchema.parse({ taskId: 'a', name: 'x' })
		expect(parsed.state).toBeUndefined()
		expect(parsed.step).toBeUndefined()
	})

	test('an unknown state or a wrong type is dropped instead of failing the record', () => {
		const parsed = MissionFieldsSchema.parse({ state: 'weird', tokens: 'many', step: 'Reading' })
		expect(parsed.state).toBeUndefined()
		expect(parsed.tokens).toBeUndefined()
		expect(parsed.step).toBe('Reading')
	})
})

describe('oneLine', () => {
	test('collapses whitespace and cuts long text', () => {
		expect(oneLine({ text: ' a\n\n b  c ' })).toBe('a b c')
		const cut = oneLine({ text: 'x'.repeat(300) })
		expect(cut.length).toBe(140)
		expect(cut.endsWith('…')).toBe(true)
	})
})

describe('task record lines', () => {
	const base = { taskId: 'n', name: 'New', sessionId: 's2', threadId: null, at: '2026-01-02T00:00:00Z' }

	test('an old line and a new line both parse', () => {
		expect(TaskRecordSchema.parse(base).state).toBeUndefined()
		const next = TaskRecordSchema.parse({ ...base, state: 'needs_input', question: 'Which one?', tokens: 1200 })
		expect(next.state).toBe('needs_input')
		expect(next.question).toBe('Which one?')
		expect(next.tokens).toBe(1200)
	})
})
