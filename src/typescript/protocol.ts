// JSON-lines protocol between the Swift app and this process.
//
// stdin  (from app): {type:"say", text, seq} | {type:"messageTask", job, text} | {type:"stopTask", job}
//                    | {type:"interrupt"} | {type:"reset"} | {type:"continue", sessionId}
//                    | {type:"mcpSignIn", name}
//                    | {type:"forgetThread", sessionId}: the user deleted that thread (and its tasks)
//                    | {type:"setModel", model}: Settings picked another model; live sessions and new tasks use it
//                    | {type:"models"}: Settings opened; answered with a `models` event
//                    | {type:"accountsChanged", settings}: config.json's claudeAccounts changed; answered with `accounts`
//                    | {type:"accounts"}: Settings opened; sign-ins are re-checked, then `accounts` is sent
// stdout (to app):   {type:"ready"} | {type:"tool", name, summary} | {type:"text", text}
//                    | {type:"result", text, isError, resultId, isInterrupted?, isDelegated?}
//                    | {type:"screen", reason} | {type:"log", msg}
//                    | {type:"idle", seq} | {type:"control", id, action}
//                    | {type:"mcpStatus", servers: [{name, status, error, source, tools}], problems: [{name, error}]}
//                    | {type:"task", job, name, status, sessionId}: a task started, was messaged, finished or stopped
//                      plus state (running|needs_input|blocked|failed|done), step, question, account, tokens, costUsd, activityAt
//                    | {type:"skills", skills: [{name, description, argumentHint}]}: the skills Bol can use
//                    | {type:"mcpSignIn", name, url, error}: a server's sign-in page was opened (or couldn't be)
//                    | {type:"mcpSignInDone", name, status}: it connected, failed, or the sign-in timed out
//                    | {type:"models", models: [{id, displayName, description, isRecommended}]}: the models the active
//                      account can use, from the Models API (sent at startup and on request)
//                    | {type:"accounts", active, reason, isAllLimited, resumesAt, accounts: [{id, status, limitedUntil}]}:
//                      after every account decision and on request
// Phone control (phone.ts): {type:"phone", id, name, v, args} on stdout; the app relays it over RemoteBridge and
// answers {type:"phoneResult", id, text, isError, image?}, `image` a base64 JPEG. {type:"phoneStatus", connected, tools: [{name, v}], locked, issues}
// arrives on stdin whenever the phone links, drops or changes its enabled tools.
// {type:"mcpStatus"} on stdin asks for one; it's also sent when servers connect or mcp.json changes.
// `control` asks the app to operate the Mac (see control.ts); it answers with
// {type:"controlResult", id, text, isError, images} on stdin, `images` being JPEG paths to attach.
// tool, text, result and screen carry `job` (the task id) when they come from a task.
// `isDelegated`: the thread's turn only handed the request to a task, so its reply is an acknowledgement.
// `idle` means the thread has nothing left to do (queued requests included); `seq` is the
// sequence number of the latest `say` it had received.

import { z } from 'zod'

export const Command = z.discriminatedUnion('type', [
	z.object({ type: z.literal('say'), text: z.string(), seq: z.number().optional() }),
	z.object({ type: z.literal('messageTask'), job: z.string(), text: z.string().min(1) }),
	z.object({ type: z.literal('stopTask'), job: z.string() }),
	z.object({ type: z.literal('interrupt') }),
	z.object({ type: z.literal('reset') }),
	z.object({ type: z.literal('continue'), sessionId: z.string().regex(/^[0-9a-f-]{36}$/) }),
	z.object({ type: z.literal('mcpStatus') }),
	z.object({ type: z.literal('mcpSignIn'), name: z.string().min(1) }),
	z.object({ type: z.literal('forgetThread'), sessionId: z.string().regex(/^[0-9a-f-]{36}$/) }),
	z.object({ type: z.literal('setModel'), model: z.string().min(1) }),
	z.object({ type: z.literal('models') }),
	z.object({ type: z.literal('accountsChanged'), settings: z.unknown() }),
	z.object({ type: z.literal('accounts') }),
	z.object({
		type: z.literal('controlResult'),
		id: z.string(),
		text: z.string(),
		isError: z.boolean(),
		images: z.array(z.string()),
	}),
	z.object({
		type: z.literal('phoneResult'),
		id: z.string(),
		text: z.string(),
		isError: z.boolean(),
		image: z.string().optional(),
	}),
	z.object({
		type: z.literal('phoneStatus'),
		connected: z.boolean(),
		tools: z.array(z.object({ name: z.string(), v: z.number().int() })),
		locked: z.boolean(),
		issues: z
			.array(z.object({ area: z.string(), title: z.string(), reason: z.string(), canFix: z.boolean() }))
			.default([]),
	}),
])
export type Command = z.infer<typeof Command>

export function emit(obj: Record<string, unknown>) {
	process.stdout.write(JSON.stringify(obj) + '\n')
}

export function log({ msg }: { msg: string }) {
	emit({ type: 'log', msg })
}
