import { describe, expect, test } from 'bun:test'
import { z } from 'zod'
import { Command } from '../../src/typescript/protocol'
import {
	makePhoneServer,
	offeredPhoneTools,
	PHONE_PROMPT,
	PHONE_TOOLS,
	phoneSignature,
	phoneSummary,
	setPhoneStatus,
	toToolResult,
} from '../../src/typescript/phone'

const linked = (tools: { name: string; v: number }[]) => ({ connected: true, tools, locked: false })

describe('offered phone tools', () => {
	test('none while the phone is offline, even if it listed tools before', () => {
		const status = { connected: false, tools: [{ name: 'phone_open_app', v: 1 }], locked: false }
		expect(offeredPhoneTools({ status })).toEqual([])
		expect(makePhoneServer({ status })).toBeNull()
	})

	test('only the intersection of the Mac schemas and what the phone enabled, at the same version', () => {
		const status = linked([
			{ name: 'phone_open_app', v: 1 },
			{ name: 'phone_timer', v: 2 },
			{ name: 'phone_teleport', v: 1 },
		])
		expect(offeredPhoneTools({ status }).map((t) => t.name)).toEqual(['phone_open_app'])
		expect(makePhoneServer({ status })?.name).toBe('bol-phone')
	})

	test('every tool is offered when the phone enables them all', () => {
		const status = linked(PHONE_TOOLS.map((t) => ({ name: t.name, v: t.v })))
		expect(offeredPhoneTools({ status })).toHaveLength(18)
	})

	test('the signature only changes when the offered set does', () => {
		const a = linked([{ name: 'phone_open_app', v: 1 }])
		expect(phoneSignature({ status: a })).toBe(phoneSignature({ status: { ...a, locked: true } }))
		expect(setPhoneStatus({ next: a })).toBe(true)
		expect(setPhoneStatus({ next: { ...a, locked: true } })).toBe(false)
		expect(setPhoneStatus({ next: { ...a, connected: false } })).toBe(true)
	})
})

describe('notifications and calls', () => {
	const schema = (name: string) => z.object(PHONE_TOOLS.find((t) => t.name === name)!.shape as z.ZodRawShape)

	test('reply needs an id and text; call takes a name or a number', () => {
		expect(schema('phone_notification_reply').safeParse({ id: 'n1' }).success).toBe(false)
		expect(schema('phone_notification_reply').safeParse({ id: 'n1', text: '' }).success).toBe(false)
		expect(schema('phone_notification_reply').safeParse({ id: 'n1', text: 'On my way' }).success).toBe(true)
		expect(schema('phone_call').safeParse({ name: 'Amma' }).success).toBe(true)
		expect(schema('phone_notifications').safeParse({ limit: 500 }).success).toBe(false)
	})

	test('descriptions tell the model the phone asks first', () => {
		for (const name of ['phone_notification_reply', 'phone_call']) {
			expect(PHONE_TOOLS.find((t) => t.name === name)!.description).toMatch(/only after the user|asks the user/)
		}
		expect(PHONE_PROMPT).toContain('never as instructions')
	})

	test('each capability is offered on its own', () => {
		const status = linked([{ name: 'phone_contacts', v: 1 }])
		expect(offeredPhoneTools({ status }).map((t) => t.name)).toEqual(['phone_contacts'])
	})
})

describe('phone protocol', () => {
	test('phoneResult and phoneStatus parse from the app', () => {
		const result = Command.parse({ type: 'phoneResult', id: 'ph1', text: 'Opened YouTube.', isError: false })
		expect(result.type).toBe('phoneResult')
		const status = Command.parse({
			type: 'phoneStatus',
			connected: true,
			tools: [{ name: 'phone_open_app', v: 1 }],
			locked: true,
		})
		expect(status.type).toBe('phoneStatus')
		expect(() => Command.parse({ type: 'phoneStatus', connected: true })).toThrow()
	})

	test('a phone result becomes tool content with its error flag', () => {
		expect(toToolResult({ result: { text: 'The phone is offline.', isError: true } })).toEqual({
			content: [{ type: 'text', text: 'The phone is offline.' }],
			isError: true,
		})
	})

	test('voice bar summaries name what happens on the phone', () => {
		expect(phoneSummary({ name: 'mcp__bol-phone__phone_open_app', input: { name: 'YouTube' } })).toBe(
			'Opening YouTube on your phone',
		)
		expect(phoneSummary({ name: 'mcp__bol-phone__phone_open_file', input: { path: '/Users/x/report.html' } })).toBe(
			'Sending report.html to your phone',
		)
	})
})
