// Notification text from the phone lives in memory only: it's cut out of Bol's thread archive before writing, and
// blanked in Claude Code's own transcript right after Claude Code writes it.

import type { SessionStoreEntry } from '@anthropic-ai/claude-agent-sdk'
import { open } from 'node:fs/promises'
import { NOTIFICATIONS_MARKER } from './phone'

function redacted(value: unknown): unknown {
	if (typeof value === 'string') {
		const at = value.indexOf(`${NOTIFICATIONS_MARKER}\n`)
		return at < 0 ? value : value.slice(0, at) + NOTIFICATIONS_MARKER
	}
	if (Array.isArray(value)) return value.map(redacted)
	if (value != null && typeof value === 'object')
		return Object.fromEntries(Object.entries(value).map(([key, item]) => [key, redacted(item)]))
	return value
}

/** The same entries without notification contents; `isChanged` when there were any. */
export function withoutNotifications({ entries }: { entries: SessionStoreEntry[] }): {
	entries: SessionStoreEntry[]
	isChanged: boolean
} {
	let isChanged = false
	const kept = entries.map((entry) => {
		if (!JSON.stringify(entry).includes(NOTIFICATIONS_MARKER)) return entry
		const next = redacted(entry) as SessionStoreEntry
		if (JSON.stringify(next) !== JSON.stringify(entry)) isChanged = true
		return next
	})
	return { entries: kept, isChanged }
}

/** Blanks notification contents in place. Lines keep their length, so Claude Code can go on appending meanwhile. */
export async function scrubTranscript({ file }: { file: string }) {
	const handle = await open(file, 'r+')
	try {
		const bytes = await handle.readFile()
		const marker = Buffer.from(NOTIFICATIONS_MARKER)
		for (let start = 0; start < bytes.length; ) {
			const newline = bytes.indexOf(10, start)
			const end = newline < 0 ? bytes.length : newline
			const line = bytes.subarray(start, end)
			if (newline >= 0 && line.includes(marker)) {
				const { entries, isChanged } = withoutNotifications({ entries: [JSON.parse(line.toString('utf8'))] })
				const next = Buffer.from(JSON.stringify(entries[0]))
				if (isChanged && next.length <= line.length) {
					await handle.write(Buffer.concat([next, Buffer.alloc(line.length - next.length, ' ')]), 0, line.length, start)
				}
			}
			start = end + 1
		}
	} finally {
		await handle.close()
	}
}
