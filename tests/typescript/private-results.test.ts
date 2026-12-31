import { afterAll, describe, expect, test } from 'bun:test'
import { appendFile, mkdtemp, readFile, rm, stat, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { NOTIFICATIONS_MARKER } from '../../src/typescript/phone'
import { scrubTranscript, withoutNotifications } from '../../src/typescript/private-results'

const dir = await mkdtemp(join(tmpdir(), 'bol-private-'))
afterAll(() => rm(dir, { recursive: true, force: true }))

const text = `${NOTIFICATIONS_MARKER}\n1 notification. {"from":"Ram","text":"the secret plan ₹ 🙂"}`
const result = {
	type: 'user',
	uuid: 'u2',
	message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 't', content: [{ type: 'text', text }] }] },
	toolUseResult: [{ type: 'text', text }],
}
const other = { type: 'user', uuid: 'u1', message: { role: 'user', content: 'what did I miss?' } }

describe('notification contents never stay on disk', () => {
	test('archive entries lose the contents and nothing else', () => {
		const { entries, isChanged } = withoutNotifications({ entries: [other, result] })
		expect(isChanged).toBe(true)
		expect(entries[0]).toEqual(other)
		expect(JSON.stringify(entries)).not.toContain('secret')
		expect((entries[1] as typeof result).message.content[0]!.content[0]!.text).toBe(NOTIFICATIONS_MARKER)
		expect(withoutNotifications({ entries }).isChanged).toBe(false)
	})

	test('a transcript is blanked in place, stays valid and can still be appended to', async () => {
		const file = join(dir, 's.jsonl')
		await writeFile(file, [other, result, other].map((e) => JSON.stringify(e)).join('\n') + '\n')
		const size = (await stat(file)).size
		await scrubTranscript({ file })
		expect((await stat(file)).size).toBe(size)
		await appendFile(file, JSON.stringify(other) + '\n')
		const raw = await readFile(file, 'utf8')
		expect(raw).not.toContain('secret')
		const lines = raw.trim().split('\n').map((line) => JSON.parse(line))
		expect(lines).toHaveLength(4)
		expect(lines[1].uuid).toBe('u2')
	})
})
