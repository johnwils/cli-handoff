# cli-handoff

Run one coding CLI from inside another in any shell. One zero-dependency Bash script and Agent Skill handle task handoffs, cross-model second opinions, and parallel read-only fan-out using your existing CLI logins.

No `tmux`, no `rex`, no panes, no daemon, no MCP, no API keys, and no telemetry.

## Install

```bash
npx skills add johnwils/cli-handoff -g
```

Requires `bash` (macOS Bash 3.2+ or Linux/WSL). Optional `jq` adds clean text/`[tool]` output, stream error detection, `agy` resume IDs, and `agy` `permissions.deny` merging.

## Supported CLIs

| Command | CLI |
| --- | --- |
| `claude` | Anthropic Claude Code (`claude -p`) |
| `agy` | Google Antigravity CLI (`agy -p`) |
| `grok` | xAI Grok Build CLI, unified with Cursor CLI (`grok -p`) |

Out of scope: Codex CLI, `opencode`, `pi`, `aider`, and `T3`.

## Usage

Triggers from plain English or `/cli-handoff`:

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

| Flag or variable | Purpose |
| --- | --- |
| `-m, --model <model>` | Model ID or alias (`ask`) |
| `-p, --prompt <text>` / `--prompt-file <path>` | Prompt text, file, or stdin (`ask`) |
| `--task <spec>` | `fanout` task: `cli[:model]=prompt` or `cli[:model]=@file` |
| `-C, --cwd <dir>` | Working directory (default: `$PWD`) |
| `-t, --timeout <seconds>` | Timeout in seconds (default: `900`) |
| `--read-only` | Block writes, shell, and MCP (default: CLI's own permissions) |
| `--allow-nested` | Override `CLI_HANDOFF_DEPTH` recursion guard |
| `-- <args...>` | Extra CLI args (only `--effort` with `--read-only`) |
| `CLI_HANDOFF_DIR` | Run directory root (default: `${TMPDIR:-/tmp}/cli-handoff`) |
| `CLI_HANDOFF_DEPTH` | Set in workers to block accidental recursion |

### Read-only caveat

`--read-only` is the only mode the script adds. `fanout` is always read-only. Without it, each CLI uses your own config and permissions.

- `claude`: `--safe-mode`, `--no-session-persistence`, `--permission-mode dontAsk`, and only `Read,Glob,Grep,WebSearch,WebFetch`.
- `grok`: `--permission-mode dontAsk`, `--sandbox read-only`, `--no-memory`, `--no-subagents`, deny rules for `Edit`, `Bash`, and `MCPTool`, and only `read_file,grep,list_dir,web_search,web_fetch`.
- `agy`: `--settings` denies `write_file(*)`, `command(*)`, `mcp(*)`, `execute_url(*)`, and `download_url(*)`. With `jq`, the script keeps your `permissions.deny` rules.
- Only `--effort` can follow `--`. The script prints no resume command. (`claude` does not save the session; if you resume a `grok` or `agy` read-only session by hand, the limits do not apply.)
- Web search and fetch stay on. Do not run a worker where secrets sit next to untrusted text.
- There is no shell. Pipe `git diff` into the prompt. Leave out `--read-only` if the worker must run commands.

### Runtime behavior

- **Default permissions:** The script passes no permission, mode, tool, or sandbox flags. Headless runs cannot ask for approval; pass provider flags after `--` to grant more.
- **Added flags & env:** Adds a session ID for default `claude` and `grok` runs, adds `--disable-slash-commands` for `agy`, unsets `CLAUDECODE`, and unsets `CLAUDE_CODE_EFFORT_LEVEL` when `--effort` is passed to `claude`.
- **Output & exit codes:** Worker output goes to stdout; status, resume commands, and stderr of successful workers go to stderr. `ask` returns the worker exit code, `124` on timeout, or `1` on stream/filter errors. `fanout` returns `124` on any timeout, else `1` on any failure. Without `jq` or with `--output-format` after `--`, stderr merges into stdout and stream error checks are off.
- **Cleanup:** Workers run in their own process groups. Failure, timeout, `INT`, `TERM`, or `HUP` kills worker process trees and keeps the run directory (`run kept: <dir>`). Successful runs delete it.

## Development

```bash
bash -n scripts/cli-handoff.sh
shellcheck scripts/cli-handoff.sh tests/test_cli_handoff.sh tests/smoke.sh
bash tests/test_cli_handoff.sh
node evals/run.mjs --self-test
```

See [evals/README.md](evals/README.md) for the evaluation harness. Manual live smoke test (spends tokens): `bash tests/smoke.sh [cli...]`.

## License

MIT — [LICENSE](LICENSE). Built by [John Wilson](https://www.jdwilson.ca), maker of [Whetstone](https://index9.dev).
