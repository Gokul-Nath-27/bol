#!/usr/bin/env bun
// Stands in for Claude Code: lists each SDK MCP server's tools when it's added and when it says they changed, as the
// real one does, and appends every listing to $FAKE_CLAUDE_LOG.
import { appendFileSync } from 'node:fs'
import { createInterface } from 'node:readline'

const servers = new Set<string>()
const listing = new Map<string, string>()
let seq = 0

const write = (value: unknown) => process.stdout.write(JSON.stringify(value) + '\n')
function ask({ server, method, params = {} }: { server: string; method: string; params?: object }): string {
	const id = `fake-${++seq}`
	const message = { jsonrpc: '2.0', id: seq, method, params }
	write({ type: 'control_request', request_id: id, request: { subtype: 'mcp_message', server_name: server, message } })
	return id
}
const list = (server: string) => listing.set(ask({ server, method: 'tools/list' }), server)
function add(server: string) {
	if (servers.has(server)) return false
	servers.add(server)
	const clientInfo = { name: 'fake-claude', version: '1' }
	ask({ server, method: 'initialize', params: { protocolVersion: '2025-06-18', capabilities: {}, clientInfo } })
	list(server)
	return true
}

createInterface({ input: process.stdin }).on('line', (line) => {
	const m = JSON.parse(line)
	if (m.type === 'control_response') {
		const server = listing.get(m.response?.request_id)
		const tools = m.response?.response?.mcp_response?.result?.tools
		if (server != null && tools != null)
			appendFileSync(
				process.env.FAKE_CLAUDE_LOG!,
				JSON.stringify({ server, tools: tools.map((t: { name: string }) => t.name) }) + '\n',
			)
		return
	}
	if (m.type !== 'control_request') return
	const { request } = m
	if (request.subtype === 'mcp_message' && request.message.method === 'notifications/tools/list_changed') {
		if (servers.has(request.server_name)) list(request.server_name)
	}
	let response: unknown = {}
	if (request.subtype === 'initialize') {
		for (const name of request.sdkMcpServers ?? []) add(name)
		response = { commands: [], agents: [], models: [], account: {}, output_style: 'default', available_output_styles: [] }
	}
	if (request.subtype === 'mcp_set_servers') {
		const names = Object.keys(request.servers)
		const removed = [...servers].filter((name) => !names.includes(name))
		for (const name of removed) servers.delete(name)
		response = { added: names.filter(add), removed, errors: {} }
	}
	write({ type: 'control_response', response: { subtype: 'success', request_id: m.request_id, response } })
})
