// Which model provider a background task runs on. The thread itself always stays on Claude (the subscription
// login, which is the only thing that loads the claude.ai connectors). A task may run on DeepSeek instead,
// through Claude Code's Anthropic-compatible endpoint; it then has no connectors (Slack, Jira, Gmail, Drive…).
// The DeepSeek key lives in the macOS Keychain, owned by the app, which sends it here over stdin. It is
// only held in memory and never logged.

export type Provider = 'claude' | 'deepseek'
/** Settings: Claude only (default), Smart savings (the thread may pick DeepSeek), or Ask me each time. */
export type ProviderMode = 'claude' | 'smart' | 'ask'

export const DEEPSEEK_MODEL = 'deepseek-flash'
export const DEEPSEEK_LABEL = ' (DeepSeek)'

let mode: ProviderMode = 'claude'
let deepseekKey: string | null = null

export function setProviderState({ mode: m, key }: { mode: ProviderMode; key: string | null }) {
	mode = m
	deepseekKey = key != null && key.trim() !== '' ? key.trim() : null
}

export const hasDeepseekKey = () => deepseekKey != null

/** What start_task does with the thread's choice, given the mode: the provider to use, or a reply for the model. */
export function chooseProvider({
	requested,
	userChose,
}: {
	requested: Provider
	userChose: boolean
}): { provider: Provider; note: string } | { reply: string } {
	if (requested === 'claude') return { provider: 'claude', note: '' }
	if (deepseekKey == null) {
		return { provider: 'claude', note: ' (DeepSeek has no key yet, so it runs on Claude)' }
	}
	if (userChose) return { provider: 'deepseek', note: '' }
	if (mode === 'claude') return { provider: 'claude', note: ' (provider mode is Claude only, so it runs on Claude)' }
	if (mode === 'ask') {
		return {
			reply:
				'Provider mode is "ask me each time": ask the user, in one short question, whether to run this task on DeepSeek (cheaper, no Slack/Jira/Gmail/Drive/Calendar) or Claude. Then call start_task again with their provider and user_chose true.',
		}
	}
	return { provider: 'deepseek', note: '' }
}

/** The env that points a Claude Code process at DeepSeek instead of the Claude subscription. */
export function deepseekEnv({ base }: { base: Record<string, string | undefined> }): Record<string, string | undefined> {
	const env = { ...base }
	delete env.ANTHROPIC_API_KEY
	env.ANTHROPIC_BASE_URL = 'https://api.deepseek.com/anthropic'
	env.ANTHROPIC_AUTH_TOKEN = deepseekKey ?? ''
	for (const k of [
		'ANTHROPIC_MODEL',
		'ANTHROPIC_SMALL_FAST_MODEL',
		'ANTHROPIC_DEFAULT_OPUS_MODEL',
		'ANTHROPIC_DEFAULT_SONNET_MODEL',
		'ANTHROPIC_DEFAULT_HAIKU_MODEL',
	]) {
		env[k] = DEEPSEEK_MODEL
	}
	return env
}
