import { tool } from '@anthropic-ai/claude-agent-sdk'
import { z } from 'zod'

export const MissionStatus = z.enum(['running', 'needs_input', 'blocked', 'failed', 'done'])
export type MissionStatus = z.infer<typeof MissionStatus>

export const MissionFieldsSchema = z.object({
	state: MissionStatus.optional().catch(undefined),
	step: z.string().optional().catch(undefined),
	question: z.string().optional().catch(undefined),
	account: z.string().optional().catch(undefined),
	tokens: z.number().optional().catch(undefined),
	costUsd: z.number().optional().catch(undefined),
	activityAt: z.number().optional().catch(undefined),
})
export type MissionFields = z.infer<typeof MissionFieldsSchema>

export const STEP_MAX_CHARS = 140

export function oneLine({ text, max = STEP_MAX_CHARS }: { text: string; max?: number }) {
	const line = text.replace(/\s+/g, ' ').trim()
	return line.length > max ? line.slice(0, max - 1) + '…' : line
}

export function stateAfterTurn({ current, isError }: { current: MissionStatus; isError: boolean }): MissionStatus {
	if (current === 'needs_input' || current === 'blocked') return current
	return isError ? 'failed' : 'done'
}

export function stateAfterLoad({ state }: { state: MissionStatus | undefined }): MissionStatus {
	if (state == null) return 'done'
	return state === 'running' ? 'failed' : state
}

export type MissionHandlers = {
	ask: (args: { question: string }) => string
	block: (args: { reason: string }) => string
}

export function makeMissionTools({ handlers }: { handlers: MissionHandlers }) {
	return [
		tool(
			'ask_user',
			'Ask the user a question you truly cannot answer yourself. Call it, then end your turn with the question as your final message. Their reply arrives as your next message.',
			{ question: z.string().min(1).describe('The exact question, one or two sentences') },
			async ({ question }) => ({ content: [{ type: 'text' as const, text: handlers.ask({ question }) }] }),
		),
		tool(
			'report_blocked',
			'Report that you cannot continue (a login, permission, missing file or decision outside your reach). Call it, then end your turn saying what is needed.',
			{ reason: z.string().min(1).describe('What blocks you and what would unblock it') },
			async ({ reason }) => ({ content: [{ type: 'text' as const, text: handlers.block({ reason }) }] }),
		),
	]
}

export const MISSION_TASK_PROMPT = `
# Asking and blocking
If you truly need the user's answer, call ask_user with the exact question and end your turn with that question. If something outside your reach stops you (a login, a permission, a missing file), call report_blocked and end your turn saying what is needed. Otherwise make sensible choices and finish.
`
