// Phone control: tools that act on the user's Android phone through the Swift app's RemoteBridge.
// The Mac owns the schemas; the phone's hello says which names and versions it has enabled, and only
// that intersection is offered to the model, as the `bol-phone` MCP server.

import { createSdkMcpServer, tool, type McpSdkServerConfigWithInstance } from '@anthropic-ai/claude-agent-sdk'
import { z } from 'zod'
import { emit } from './protocol'

export const PHONE_SERVER = 'bol-phone'
const RESULT_TIMEOUT_MS = 150_000

export const PHONE_PROMPT = `
# The user's phone
- When tools named mcp__${PHONE_SERVER}__phone_* are available, the user's Android phone is linked to this Mac and you can act on it: open apps, links and files, share, dial, compose texts, set alarms and timers, add calendar events, navigate, open settings pages and control media. Use them whenever a request is about "my phone".
- When they are absent the phone isn't connected (Tailscale off, phone asleep, or Phone access off in the Bol app): say so in one sentence. Never fall back to adb or USB.
- To get a Mac file onto the phone ("send this report to my phone"), use phone_open_file with its full path. HTML must be self-contained: inline CSS and images.
- Dialing and SMS only open the phone's own screens prefilled; the user taps to call or send. If a result says the phone is locked, tell the user to unlock it: it's ready behind the lock screen.
`

export type PhoneToolRef = { name: string; v: number }
export type PhoneStatus = { connected: boolean; tools: PhoneToolRef[]; locked: boolean }
type PhoneResult = { text: string; isError: boolean }

const settingsPages = [
	'wifi',
	'bluetooth',
	'mobile_data',
	'airplane',
	'battery',
	'display',
	'sound',
	'location',
	'notifications',
	'apps',
	'storage',
	'date',
	'accessibility',
	'security',
	'nfc',
	'hotspot',
	'developer',
	'app_info',
] as const

export const PHONE_TOOLS = [
	{
		name: 'phone_open_app',
		v: 1,
		description:
			'Open an app on the phone by its name ("YouTube", "whatsapp"); the name is matched loosely against the installed apps. ' +
			'Payment and banking apps are blocked on the phone.',
		shape: { name: z.string().min(1).describe('The app name as the user said it') },
	},
	{
		name: 'phone_open_url',
		v: 1,
		description:
			'Open a link on the phone, in its default handler or a given browser. Links that are not http(s) ask the user on the phone first.',
		shape: {
			url: z.string().min(1),
			browser: z.string().optional().describe('An app name or package, e.g. "chrome"; default: the phone decides'),
		},
	},
	{
		name: 'phone_open_file',
		v: 1,
		description:
			"Send a file from this Mac to the phone and open it there. It's saved in the phone's Downloads/Bol folder; " +
			'HTML opens in Chrome. Up to 200 MB.',
		shape: {
			path: z.string().min(1).describe('Absolute path of the file on this Mac'),
			app: z.string().optional().describe('An app name or package to open it with; default: Chrome for HTML'),
		},
	},
	{
		name: 'phone_share',
		v: 1,
		description:
			'Share text, or a file from this Mac, to an app on the phone (e.g. WhatsApp). It opens prefilled and the user taps send.',
		shape: {
			text: z.string().optional(),
			path: z.string().optional().describe('Absolute path of a Mac file to share'),
			app: z.string().optional().describe('Target app name or package; default: the share sheet'),
		},
	},
	{
		name: 'phone_dial',
		v: 1,
		description: "Open the phone's dialer with a number filled in. The user taps call.",
		shape: { number: z.string().min(1) },
	},
	{
		name: 'phone_sms_compose',
		v: 1,
		description: 'Open a prefilled text message on the phone. The user taps send.',
		shape: { number: z.string().min(1), body: z.string().optional() },
	},
	{
		name: 'phone_alarm',
		v: 1,
		description: "Set an alarm in the phone's clock app, dismiss one, or show the alarm list.",
		shape: {
			action: z.enum(['set', 'dismiss', 'show']),
			hour: z.number().int().min(0).max(23).optional().describe('24-hour clock'),
			minute: z.number().int().min(0).max(59).optional(),
			label: z.string().optional(),
			days: z
				.array(z.enum(['mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun']))
				.optional()
				.describe('Repeat days; omit for a one-off'),
		},
	},
	{
		name: 'phone_timer',
		v: 1,
		description:
			"Start a countdown timer in the phone's clock app, or dismiss one. A ringing timer stops at once; one still counting " +
			"can't be cancelled by apps, so dismiss opens the timer page for the user to tap its X.",
		shape: {
			action: z.enum(['set', 'dismiss']),
			seconds: z.number().int().min(1).max(86_400).optional(),
			label: z.string().optional(),
		},
	},
	{
		name: 'phone_calendar_add',
		v: 1,
		description: "Open the phone's calendar with a new event filled in; the user taps save.",
		shape: {
			title: z.string().min(1),
			start: z.string().describe('ISO 8601 local date-time, e.g. 2027-01-04T09:30'),
			end: z.string().optional(),
			allDay: z.boolean().optional(),
			location: z.string().optional(),
			description: z.string().optional(),
		},
	},
	{
		name: 'phone_navigate',
		v: 1,
		description: 'Start directions to a place in Google Maps on the phone.',
		shape: {
			destination: z.string().min(1),
			mode: z.enum(['driving', 'walking', 'bicycling', 'two_wheeler', 'transit']).optional(),
		},
	},
	{
		name: 'phone_open_settings',
		v: 1,
		description: 'Open a settings page on the phone.',
		shape: {
			page: z.enum(settingsPages),
			package: z.string().optional().describe('For app_info: the app name or package'),
		},
	},
	{
		name: 'phone_media',
		v: 1,
		description:
			'Control what is playing on the phone (play, pause, next…), or search and play something, e.g. a song on YouTube Music.',
		shape: {
			action: z.enum(['play', 'pause', 'toggle', 'next', 'previous', 'search']),
			query: z.string().optional().describe('For search: what to play'),
			app: z.string().optional().describe('For search: the app, e.g. "YouTube Music"'),
		},
	},
	{
		name: 'phone_status',
		v: 1,
		description: "Read the phone's state: battery, charging, network, whether it's locked, and ringer mode.",
		shape: {},
	},
] as const satisfies readonly { name: string; v: number; description: string; shape: z.ZodRawShape }[]

type PhoneToolSpec = (typeof PHONE_TOOLS)[number]

let status: PhoneStatus = { connected: false, tools: [], locked: false }
let phoneSeq = 0
const pending = new Map<string, (result: PhoneResult) => void>()

/** The phone tools to offer: the Mac's schemas the connected phone says it supports, same version. */
export function offeredPhoneTools({ status }: { status: PhoneStatus }): PhoneToolSpec[] {
	if (!status.connected) return []
	return PHONE_TOOLS.filter((spec) => status.tools.some((t) => t.name === spec.name && t.v === spec.v))
}

/** Changes when the set of offered tools does, so sessions only swap servers when it matters. */
export function phoneSignature({ status }: { status: PhoneStatus }): string {
	return offeredPhoneTools({ status })
		.map((t) => `${t.name}@${t.v}`)
		.join(',')
}

/** Returns whether the offered tools changed. */
export function setPhoneStatus({ next }: { next: PhoneStatus }): boolean {
	const before = phoneSignature({ status })
	status = next
	return phoneSignature({ status }) !== before
}

export function currentPhoneStatus(): PhoneStatus {
	return status
}

export function resolvePhone({ id, text, isError }: { id: string } & PhoneResult) {
	const resolve = pending.get(id)
	pending.delete(id)
	resolve?.({ text, isError })
}

export function toToolResult({ result }: { result: PhoneResult }) {
	return { content: [{ type: 'text' as const, text: result.text }], isError: result.isError }
}

async function runOnPhone({ spec, args }: { spec: PhoneToolSpec; args: Record<string, unknown> }) {
	const id = `ph${++phoneSeq}`
	const result = await new Promise<PhoneResult>((resolve) => {
		const timer = setTimeout(() => {
			pending.delete(id)
			resolve({ text: 'The Mac did not hear back from the phone.', isError: true })
		}, RESULT_TIMEOUT_MS)
		pending.set(id, (r) => {
			clearTimeout(timer)
			resolve(r)
		})
		emit({ type: 'phone', id, name: spec.name, v: spec.v, args })
	})
	return toToolResult({ result })
}

/** A fresh server per session (an SDK MCP server serves one query at a time), or null when none is offered. */
export function makePhoneServer({ status }: { status: PhoneStatus }): McpSdkServerConfigWithInstance | null {
	const offered = offeredPhoneTools({ status })
	if (offered.length === 0) return null
	return createSdkMcpServer({
		name: PHONE_SERVER,
		version: '1.0.0',
		tools: offered.map((spec) =>
			tool(spec.name, spec.description, spec.shape, (args: Record<string, unknown>) => runOnPhone({ spec, args })),
		),
	})
}

/** A few words for the voice bar while a phone tool runs. */
export function phoneSummary({ name, input }: { name: string; input: any }): string {
	const tool = name.slice(`mcp__${PHONE_SERVER}__`.length)
	const basename = (path: unknown) => String(path ?? '').split('/').pop() ?? ''
	switch (tool) {
		case 'phone_open_app':
			return `Opening ${input?.name ?? 'an app'} on your phone`
		case 'phone_open_file':
			return `Sending ${basename(input?.path)} to your phone`
		case 'phone_open_url':
			return 'Opening a link on your phone'
		case 'phone_timer':
			return input?.action === 'dismiss' ? 'Stopping the timer on your phone' : 'Setting a timer on your phone'
		case 'phone_alarm':
			return input?.action === 'set' ? 'Setting an alarm on your phone' : 'Checking alarms on your phone'
		default:
			return ''
	}
}
