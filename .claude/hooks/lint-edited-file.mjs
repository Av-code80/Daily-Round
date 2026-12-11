// PostToolUse hook: lint the file Claude just edited.
// Claude Code sends the tool call as JSON on stdin; the edited path is
// in tool_input.file_path. Exit 2 = feed the lint errors back to Claude
// so it fixes them in the same turn. Exit 0 = nothing to report.
import { spawnSync } from 'node:child_process'
import { existsSync } from 'node:fs'
import path from 'node:path'

let raw = ''
for await (const chunk of process.stdin) raw += chunk

const filePath = JSON.parse(raw)?.tool_input?.file_path
if (typeof filePath !== 'string' || !/\.(ts|tsx)$/.test(filePath) || !existsSync(filePath)) {
  process.exit(0) // not a TypeScript file: nothing to lint
}

const projectDir = process.env.CLAUDE_PROJECT_DIR ?? process.cwd()
const eslint = path.join(projectDir, 'node_modules', '.bin', 'eslint')

const result = spawnSync(eslint, ['--no-warn-ignored', filePath], {
  cwd: projectDir,
  encoding: 'utf8',
})

if (result.status === 0) process.exit(0)

// Lint errors (status 1) or ESLint crash (status 2): surface both, never hide them.
process.stderr.write(`ESLint failed on ${filePath}:\n${result.stdout}${result.stderr}`)
process.exit(2)
