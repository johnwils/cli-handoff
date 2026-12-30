# cli-handoff

Run one coding CLI from inside another in any shell. One Bash script and Agent Skill handle task handoffs, cross-model second opinions, and parallel fan-out using your existing CLI logins.

No `tmux`, no `rex`, no panes, no daemon, no MCP, no API keys, and no telemetry. Runs in Ghostty, Rex, iTerm, Terminal.app, VS Code, SSH, and CI.

```text
You (in Claude Code):
> Hand the rest of the OAuth fix to grok so it can finish editing and run tests.

Claude Code:
● Skill(cli-handoff)   # triggers automatically, or run /cli-handoff
● Bash(bash .../scripts/cli-handoff.sh ask grok <<'EOF' ...)
  [cli-handoff] running grok
  Updated src/auth/middleware.ts and added expired-token test in tests/auth.test.ts.
  Ran npm test: 18/18 passing.

Grok updated the middleware and added the expired-token test. All 18 tests pass.
```

## Install

```bash
npx skills add johnwils/cli-handoff -g
```

Requires `bash` (macOS Bash 3.2+ or Linux/WSL). Optional `jq` adds clean text and `[tool]` lines for `claude`, `agy`, and `grok`, error detection for all three, `agy` resume IDs, and `agy` `permissions.deny` merging.

## Supported CLIs

| Command | CLI |
| --- | --- |
| `claude` | Anthropic Claude Code (`claude -p`) |
| `agy` | Google Antigravity CLI (`agy -p`) |
| `grok` | xAI Grok Build CLI, unified with Cursor CLI (`grok -p`) |

Out of scope: OpenAI Codex CLI, multi-model aggregators (`opencode`, `pi`, `aider`) and UI wrappers (`T3`).

## Usage

Triggers automatically from plain English, or invoke explicitly with `/cli-handoff`:

- "Hand this task off to `claude`."
- "Get a second opinion on this git diff from `grok`."
- "Fan out 4 read-only audits across `claude` Haiku, `grok`, and `agy`."

### Task handoff template

```text
1. Goal: <target outcome and verification check>
2. What's done: <completed changes, constraints, and rejected approaches>
3. What's left: <concrete remaining steps>
4. Files touched: <paths; reference files instead of paraphrasing code>
```

## Direct CLI

```bash
bash scripts/cli-handoff.sh detect
bash scripts/cli-handoff.sh ask agy --read-only --prompt "List the top 3 risks in src/."
bash scripts/cli-handoff.sh ask claude --model haiku --prompt "Add tests for src/parser.ts."
bash scripts/cli-handoff.sh fanout \
  --task "claude:haiku=Audit src/auth.ts for security issues" \
  --task "claude:haiku=Audit src/db.ts for N+1 queries" \
  --task "grok=Review src/api.ts for error handling" \
  --task "agy=Find dead code in src/"
```

### Options and environment

| Flag or variable | Purpose |
| --- | --- |
| `-m, --model <model>` | Model ID or alias (`ask`) |
| `-p, --prompt <text>` / `--prompt-file <path>` | Prompt text, file, or stdin (`ask`) |
| `--task <spec>` | `fanout` task: `cli=prompt`, `cli:model=prompt`, or `cli[:model]=@file` |
| `-C, --cwd <dir>` | Working directory (default: `$PWD`) |
| `-t, --timeout <seconds>` | Timeout in seconds (default: `900`) |
| `--read-only` | Block file edits and shell commands (default: the CLI's own permissions) |
| `--allow-nested` | Override `CLI_HANDOFF_DEPTH` recursion guard |
| `-- <args...>` | Pass remaining args to the CLI (only `--effort` with `--read-only`) |
| `CLI_HANDOFF_DIR` | Run directory root (default: `${TMPDIR:-/tmp}/cli-handoff`) |
| `CLI_HANDOFF_DEPTH` | Set inside workers to block accidental recursion |

### Read-only caveat

`--read-only` is the only mode that the script adds. `fanout` is always read-only. Without it, each CLI uses your own config and permissions.

- `claude`: `--safe-mode`, `--permission-mode dontAsk`, and only the `Read,Glob,Grep,WebSearch,WebFetch` tools.
- `grok`: `--permission-mode dontAsk`, `--no-subagents`, deny rules for `Edit`, `Bash`, and `MCPTool`, and only the `read_file,grep,list_dir,web_search,web_fetch` tools.
- `agy`: `--settings` denies `write_file(*)`, `command(*)`, `mcp(*)`, and `execute_url(*)`. With `jq`, the script keeps your `permissions.deny` rules.
- Each CLI's permission system enforces the limits. The script is not an OS sandbox.
- Web search and fetch stay on. A worker that reads hostile content can send file contents out in a URL or a search query. Do not use a worker where secrets sit next to untrusted text.
- Only `--effort` can follow `--`. The script prints no resume command. If you resume a read-only session by hand, the limits do not apply.
- There is no shell. Put `git diff` output in the prompt. If the worker must run commands, leave out `--read-only`.

### Runtime behavior

- **Default permissions:** The script passes no permission, mode, tool, or sandbox flags, so your CLI config decides what a worker can do. A headless run cannot ask you for approval. To grant more, pass provider flags after `--`.
- **What the script does change:** It adds a session ID for `claude` and `grok`, and `--disable-slash-commands` for `agy`. It sets `CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=0` and unsets `CLAUDECODE`.
- **Output:** Worker output goes to stdout. Status, resume commands, and the stderr of a successful worker go to stderr.
- **Exit codes:** `ask` returns the worker exit code, or `124` on timeout. It returns `1` on a Claude `is_error`, a `grok` error event, a non-`SUCCESS` `agy` result, or a `jq` filter failure. `fanout` returns `124` if a worker times out, else `1` if a worker fails.
- **Raw output:** Without `jq`, or if you pass `--output-format` after `--`, worker stderr merges into stdout and the error checks above are off.
- **Cleanup:** Each worker runs in its own process group. A failure, a timeout, `INT`, `TERM`, or `HUP` kills the worker process trees and keeps the run directory (`run kept: <dir>`). Successful runs delete it.

## Evaluations

See [evals/README.md](evals/README.md) and [evals/REPORT.md](evals/REPORT.md) for the `without-skill` vs `with-skill` headless CLI evaluation harness and results.

## Development

```bash
bash -n scripts/cli-handoff.sh
shellcheck scripts/cli-handoff.sh tests/test_cli_handoff.sh tests/smoke.sh
bash tests/test_cli_handoff.sh
node evals/run.mjs --self-test
```

Manual live smoke test (calls real CLIs and spends tokens): `bash tests/smoke.sh [cli...]`.

## License

MIT — [LICENSE](LICENSE). Built by [John Wilson](https://www.jdwilson.ca), maker of [Whetstone](https://index9.dev).
