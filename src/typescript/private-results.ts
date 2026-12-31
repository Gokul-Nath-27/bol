// Notification and screen contents from the phone live in memory only: they're cut out of Bol's thread archive before writing, and
// blanked in Claude Code's own transcript right after Claude Code writes it.

import type { SessionStoreEntry } from '@anthropic-ai/claude-agent-sdk'
import { open } from 'node:fs/promises'
import { PRIVATE_MARKERS } from './phone'

const isImage = (item: unknown) => (item as { type?: unknown } | null)?.type === 'image'

/** A tool result whose text is marked: its pictures are of the same screen. */
const isPrivate = (items: unknown[]) =>
	items.some((item) => {
		const text = (item as { text?: unknown } | null)?.text
		return typeof text === 'string' && PRIVATE_MARKERS.some((marker) => text.startsWith(marker))
	})

function redacted(value: unknown): unknown {
	if (typeof value === 'string') {
		const found = PRIVATE_MARKERS.map((marker) => ({ marker, at: value.indexOf(`${marker}\n`) }))
			.filter(({ at }) => at >= 0)
			.sort((a, b) => a.at - b.at)[0]
		return found == null ? value : value.slice(0, found.at) + found.marker
	}
	if (Array.isArray(value)) return (isPrivate(value) ? value.filter((item) => !isImage(item)) : value).map(redacted)
	if (value != null && typeof value === 'object')
		return Object.fromEntries(Object.entries(value).map(([key, item]) => [key, redacted(item)]))
	return value
}

/** The same entries without what the phone read; `isChanged` when there were any. */
export function withoutNotifications({ entries }: { entries: SessionStoreEntry[] }): {
	entries: SessionStoreEntry[]
	isChanged: boolean
} {
	let isChanged = false
	const kept = entries.map((entry) => {
		const raw = JSON.stringify(entry)
		if (!PRIVATE_MARKERS.some((marker) => raw.includes(marker))) return entry
		const next = redacted(entry) as SessionStoreEntry
		if (JSON.stringify(next) !== raw) isChanged = true
		return next
	})
	return { entries: kept, isChanged }
}

/** Blanks what the phone read in place. Lines keep their length, so Claude Code can go on appending meanwhile. */
export async function scrubTranscript({ file }: { file: string }) {
	const handle = await open(file, 'r+')
	try {
		const bytes = await handle.readFile()
		const markers = PRIVATE_MARKERS.map((marker) => Buffer.from(marker))
		for (let start = 0; start < bytes.length; ) {
			const newline = bytes.indexOf(10, start)
			const end = newline < 0 ? bytes.length : newline
			const line = bytes.subarray(start, end)
			if (newline >= 0 && markers.some((marker) => line.includes(marker))) {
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
