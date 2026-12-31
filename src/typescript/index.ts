// Bol brain: a long-lived Claude Agent SDK session driven over stdio.
// The Swift menu-bar app spawns this process and talks to it with JSON lines (see protocol.ts).

import { mkdir, writeFile } from 'node:fs/promises'
import { createInterface } from 'node:readline'
import { BOL_PROMPT, CLAUDE_BINARY, DEFAULT_PROMPT_FILE, MEMORY_DIR, THREADS_DIR, WORKSPACE_DIR } from './constants'
import { resolveControl } from './control'
import { resolvePhone, setPhoneStatus } from './phone'
import { watchCustomServers } from './mcp-config'
import { Command, emit, log } from './protocol'
import { loadAccountSettings, setAccountSettings } from './account-settings'
import { refreshAccounts } from './accounts'
import {
	closeSession,
	continueSession,
	ensureSession,
	forgetThread,
	interruptSession,
	loadTasks,
	messageTask,
	refreshPhoneServers,
	reloadCustomServers,
	requestMcpStatus,
	requestModels,
	resetSession,
	say,
	setModel,
	signInToServer,
	stopTask,
} from './session'
import { exhaustiveGuard } from './utils'

await Promise.all([MEMORY_DIR, THREADS_DIR, WORKSPACE_DIR].map((dir) => mkdir(dir, { recursive: true })))
await writeFile(DEFAULT_PROMPT_FILE, BOL_PROMPT.trim() + '\n').catch(() => {})

const rl = createInterface({ input: process.stdin })

rl.on('line', async (line) => {
	let cmd: Command
	try {
		cmd = Command.parse(JSON.parse(line))
	} catch (e) {
		// Phone results hold messages and screens, so they never reach the log.
		const shown = line.includes('"phoneResult"') ? 'phoneResult' : `${line.slice(0, 200)}: ${e}`
		log({ msg: `bad command ${shown}` })
		return
	}
	switch (cmd.type) {
		case 'say':
			say({ text: cmd.text, seq: cmd.seq ?? 0 })
			break
		case 'messageTask':
			messageTask({ job: cmd.job, text: cmd.text })
			break
		case 'stopTask':
			stopTask({ job: cmd.job })
			break
		case 'interrupt':
			await interruptSession().catch((e) => log({ msg: `interrupt failed: ${e}` }))
			break
		case 'reset':
			resetSession()
			log({ msg: 'conversation reset' })
			break
		case 'continue':
			continueSession({ sessionId: cmd.sessionId })
			break
		case 'mcpStatus':
			await requestMcpStatus()
			break
		case 'mcpSignIn':
			await signInToServer({ name: cmd.name })
			break
		case 'forgetThread':
			await forgetThread({ sessionId: cmd.sessionId })
			break
		case 'models':
			await requestModels()
			break
		case 'setModel':
			await setModel({ model: cmd.model })
			break
		case 'accountsChanged':
			if (setAccountSettings({ value: cmd.settings }))
				await refreshAccounts({ checksSignIn: false }).catch((e) => log({ msg: `accounts: ${e}` }))
			break
		case 'accounts':
			await refreshAccounts().catch((e) => log({ msg: `accounts: ${e}` }))
			break
		case 'controlResult':
			resolveControl({ id: cmd.id, text: cmd.text, isError: cmd.isError, images: cmd.images })
			break
		case 'phoneResult':
			resolvePhone({ id: cmd.id, text: cmd.text, isError: cmd.isError, image: cmd.image })
			break
		case 'phoneStatus':
			log({ msg: `phone: ${cmd.connected ? `linked, ${cmd.tools.length} tools` : 'offline'}` })
			if (setPhoneStatus({ next: { connected: cmd.connected, tools: cmd.tools, locked: cmd.locked, issues: cmd.issues } }))
				await refreshPhoneServers()
			break
		default:
			exhaustiveGuard(cmd)
	}
})

rl.on('close', () => {
	closeSession()
	process.exit(0)
})

log({ msg: `claude code: ${CLAUDE_BINARY}` })
await loadAccountSettings()
await loadTasks()
ensureSession()
watchCustomServers({ onChange: () => void reloadCustomServers() })
emit({ type: 'ready' })
