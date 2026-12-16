// PreToolUse hook: keep Claude away from real secret files (.env, .env.local, ...).
// Runs BEFORE the tool call. Exit 2 = block the call and tell Claude why.
// .env.example is allowed: it is committed and holds no secrets.
// Guardrail, not a security boundary: a determined shell trick can still get
// around the Bash check. Real protection = secrets never on the dev machine.
import path from 'node:path'

let raw = ''
for await (const chunk of process.stdin) raw += chunk
const { tool_name: toolName, tool_input: toolInput } = JSON.parse(raw)

const isSecretFile = (filePath) => {
  const name = path.basename(filePath)
  return /^\.env(\..+)?$/.test(name) && name !== '.env.example'
}

// ".env" or ".env.something" preceded by start, space, slash or quote
// (so process.env.FOO and next-env.d.ts do not match).
const SECRET_IN_COMMAND = /(?<![\w.-])\.env(?!\.example\b)(\.[\w.-]+)?(?![\w-])/

let blocked = false
if (toolName === 'Bash') {
  blocked = SECRET_IN_COMMAND.test(toolInput?.command ?? '')
} else if (toolName === 'Grep') {
  // Grep prints file CONTENT, so a secret path or a ".env*" glob leaks secrets.
  const searchPath = toolInput?.path ?? ''
  const glob = toolInput?.glob ?? ''
  const globTargetsEnv =
    /(^|[/{,])\.env/.test(glob) && path.basename(glob) !== '.env.example'
  blocked = (searchPath !== '' && isSecretFile(searchPath)) || globTargetsEnv
} else if (typeof toolInput?.file_path === 'string') {
  blocked = isSecretFile(toolInput.file_path)
}

if (blocked) {
  process.stderr.write(
    'Blocked: .env files hold real secrets and are off limits to the agent. ' +
      'Edit .env.example instead, or ask the user to change the secret file.\n',
  )
  process.exit(2)
}
process.exit(0)


