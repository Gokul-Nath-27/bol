import { afterEach, expect, test } from 'bun:test'
import { mkdtempSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { PHONE_SERVER, PHONE_TOOLS } from '../../src/typescript/phone'

let stop: (() => void) | null = null
afterEach(() => stop?.())

function startBrain() {
	const home = mkdtempSync(join(tmpdir(), 'bol-brain-test-'))
	const listings = join(home, 'listings')
	const brain = Bun.spawn([process.execPath, join(import.meta.dir, '../../src/typescript/index.ts')], {
		env: {
			PATH: process.env.PATH,
			HOME: home,
			BOL_CHROME: '0',
			BOL_CLAUDE_PATH: join(import.meta.dir, 'fixtures/fake-claude.ts'),
			FAKE_CLAUDE_LOG: listings,
		},
		stdin: 'pipe',
		stdout: 'ignore',
		stderr: 'ignore',
	})
	stop = () => brain.kill()
	return {
		phoneOffers: (count: number, issues: object[] = []) => {
			const tools = PHONE_TOOLS.slice(0, count).map(({ name, v }) => ({ name, v }))
			brain.stdin.write(JSON.stringify({ type: 'phoneStatus', connected: count > 0, tools, locked: false, issues }) + '\n')
			brain.stdin.flush()
		},
		/** Waits for Claude Code to see exactly the first `count` phone tools, and returns what it last saw. */
		seenTools: async (count: number): Promise<string[]> => {
			let seen: string[] = []
			for (let tries = 0; tries < 60; tries++) {
				const text = await Bun.file(listings).text().catch(() => '')
				const phone = text
					.split('\n')
					.filter((line) => line !== '')
					.map((line) => JSON.parse(line) as { server: string; tools: string[] })
					.filter((listing) => listing.server === PHONE_SERVER)
				seen = phone.at(-1)?.tools ?? []
				if (seen.length === count) break
				await Bun.sleep(50)
			}
			return seen
		},
	}
}

test('a running conversation sees phone tools appear, disappear and come back', async () => {
	const names = (count: number) => PHONE_TOOLS.slice(0, count).map((t) => t.name as string)
	const { phoneOffers, seenTools } = startBrain()
	phoneOffers(18)
	expect(await seenTools(18)).toEqual(names(18))
	phoneOffers(25)
	expect(await seenTools(25)).toEqual(names(25))
	phoneOffers(18)
	expect(await seenTools(18)).toEqual(names(18))
	phoneOffers(18, [{ area: 'screen', title: 'Screen', reason: 'Kept off.', canFix: false }])
	expect(await seenTools(19)).toEqual([...names(18), 'phone_screen'])
	phoneOffers(0)
	phoneOffers(25)
	expect(await seenTools(25)).toEqual(names(25))
}, 20_000)
