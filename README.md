# cli-handoff

Run one coding CLI from inside another in any shell. One zero-dependency Bash script and agent skill handle task handoffs, second opinions and parallel read-only reviews using your existing subscriptions.

Each worker runs as a plain subprocess with consistent `--read-only` limits, timeouts and cleanup. No API keys or background daemon required.

## Why use the skill

Each coding CLI uses different headless flags, streaming formats and read-only rules. Across 36 benchmark trials in [evals/README.md](evals/README.md), Claude Haiku 5.5 rose from 52.8% to 100% with this skill. Claude Sonnet 5.6 rose from 66.7% to 100%.

## Install

```bash
npx skills add johnwils/cli-handoff -g
```

Requires `bash` (macOS 3.2+ or Linux/WSL). Install optional `jq` for cleaner streaming output, stream error checks and `codex` or `agy` session resume.

## Supported CLIs

| Command | CLI |
| --- | --- |
| `claude` | Anthropic Claude Code (`claude -p`) |
| `codex` | OpenAI Codex CLI (`codex exec`) |
| `agy` | Google Antigravity CLI (`agy -p`) |
| `grok` | xAI Grok Build CLI (`grok -p`) |

Out of scope: `opencode`, `pi`, `aider` and `T3`.

## Usage

Triggers from plain English or `/cli-handoff`:

- "Hand this task off to `claude`."
- "Get a second opinion on this git diff from `codex`."
- "Run 4 parallel read-only audits across `claude` Haiku, `codex`, `grok` and `agy`."

### Task handoff template

```text
1. Goal: <target outcome and verification check>
2. What's done: <completed changes, constraints and rejected approaches>
3. What's left: <concrete remaining steps>
4. Files touched: <paths. Reference files instead of paraphrasing code>
```

## Direct CLI

```bash
bash scripts/cli-handoff.sh detect
bash scripts/cli-handoff.sh ask agy --read-only --prompt "List the top 3 risks in src/."
bash scripts/cli-handoff.sh ask claude --model haiku --prompt "Add tests for src/parser.ts."
bash scripts/cli-handoff.sh fanout \
  --task "claude:haiku=Audit src/auth.ts for security issues" \
  --task "codex=Audit src/db.ts for N+1 queries" \
  --task "grok=Review src/api.ts for error handling" \
  --task "agy=Find dead code in src/"
```

| Flag or variable | Purpose |
| --- | --- |
| `-m, --model <model>` | Model ID or alias (`ask`) |
| `-p, --prompt <text>` / `--prompt-file <path>` | Prompt text, file (`-` for stdin) or stdin (`ask`) |
| `--task <spec>` | `fanout` task: `cli[:model]=prompt` or `cli[:model]=@file` (leading `@` reads a file) |
| `-C, --cwd <dir>` | Working directory (default: `$PWD`) |
| `-t, --timeout <seconds>` | Timeout in seconds (default: `900`) |
| `--read-only` | Block writes, shell and MCP (default: CLI's own permissions) |
| `--allow-nested` | Override `CLI_HANDOFF_DEPTH` recursion guard |
| `-- <args...>` | Extra CLI args (only `--effort` with `--read-only`) |
| `CLI_HANDOFF_DIR` | Run directory root (default: `${TMPDIR:-/tmp}/cli-handoff`) |
| `CLI_HANDOFF_DEPTH` | Set in workers to block accidental recursion |

### Read-only caveat

`--read-only` is the only mode the script adds. `fanout` is always read-only. Without it, each CLI uses your own config and permissions.

- `claude`: passes `--safe-mode`, `--no-session-persistence`, `--permission-mode dontAsk`, and only `Read,Glob,Grep,WebSearch,WebFetch`.
- `codex`: passes `--sandbox read-only`, `--ephemeral`, `--no-read-memories`, `--no-subagents`, `--ignore-user-config`, and `--ignore-rules`.
- `grok`: passes `--permission-mode dontAsk`, `--sandbox read-only`, `--no-memory`, `--no-subagents`, `--disallowed-tools FetchMcpResource`, deny rules for `Edit`, `Bash`, and `MCPTool`, and `--tools read_file,grep,list_dir,web_search,web_fetch`. Grok still exposes `glob` and tool discovery, and omits `web_fetch` when disabled in config.
- `agy`: passes `--settings` to deny `write_file(*)`, `command(*)`, `mcp(*)`, `execute_url(*)`, and `download_url(*)`. With `jq`, the script keeps your `permissions.deny` rules. Upstream `agy` deny rules do not block `list_resources`, `read_resource`, `invoke_subagent` (which can create git worktrees with `Workspace: "branch"`), or `schedule`. Do not run `agy --read-only` on untrusted repos.
- Only `--effort` with a non-flag value can follow `--`. The script prints no resume command. `claude` and `codex` do not save the session. If you resume a `grok` or `agy` read-only session by hand, these limits do not apply.
- Read tools can read files outside `--cwd` and through symlinks. Web search stays on (and `WebFetch` on `claude`). Do not run a worker where secrets sit next to untrusted text.
- `claude`, `grok`, and `agy` have no shell (pipe `git diff` into the prompt). `codex` runs read-only commands inside its sandbox and blocks writes. Leave out `--read-only` if the worker must edit files or run write commands.

### Runtime behavior

- **Default permissions:** The script passes no permission, mode, tool, or sandbox flags. Headless runs cannot ask for approval. Pass provider flags after `--` to grant more.
- **Added flags, env, and prompt size:** Adds a session ID for default `claude` and `grok` runs, `--skip-git-repo-check` for `codex`, and `--disable-slash-commands` for `agy`. Unsets `CLAUDECODE`, and unsets `CLAUDE_CODE_EFFORT_LEVEL` when `--effort` is passed to `claude`. `claude`, `codex`, and `grok` receive prompts on stdin. `agy` passes prompts via argv and fails fast above the safe argv limit.
- **Output and exit codes:** Worker output goes to stdout. Status, resume commands, and stderr from successful workers go to stderr. `ask` returns the worker exit code, `124` on timeout, or `1` on stream or filter errors. `fanout` returns `124` on any timeout or `1` on any failure.
- **Without `jq`:** Output is raw with stderr merged into stdout, and stream error checks turn off. Passing `--output-format` after `--` (or `--json` on `codex`) uses the same raw path.
- **Cleanup:** Workers run in their own process groups. Reaping cleans leftover same-group children even after exit `0`. Failure, timeout, `INT`, `TERM`, or `HUP` kills worker process trees and keeps the run directory (`run kept: <dir>`). Successful runs delete it. `SIGKILL` on `cli-handoff.sh` or a `setsid`-detached child cannot be trapped and can leave orphans.

## Development

```bash
bash -n scripts/cli-handoff.sh tests/test_cli_handoff.sh tests/smoke.sh
shellcheck scripts/cli-handoff.sh tests/test_cli_handoff.sh tests/smoke.sh
bash tests/test_cli_handoff.sh
bash tests/smoke.sh --flags-only
node evals/run.mjs --self-test
```

See [evals/README.md](evals/README.md) for the evaluation harness and full results. Run `bash tests/smoke.sh --flags-only` for a zero-token CLI flag-contract and version-drift check, or `bash tests/smoke.sh [cli...]` for the manual live smoke test (spends tokens).

## License

MIT ([LICENSE](LICENSE)). Built by [John Wilson](https://www.jdwilson.ca), maker of [Whetstone](https://index9.dev).
