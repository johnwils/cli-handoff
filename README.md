# cli-handoff

Run one coding CLI from inside another in any shell. One Bash script and Agent Skill handle task handoffs, cross-model second opinions, and parallel fan-out using your existing CLI logins.

No `tmux`, no `rex`, no panes, no daemon, no MCP, no API keys, and no telemetry. Runs in Ghostty, Rex, iTerm, Terminal.app, VS Code, SSH, and CI.

```text
You (in Claude Code):
> Hand the rest of the OAuth fix to codex with --write so it can finish editing and run tests.

Claude Code:
● Skill(cli-handoff)   # triggers automatically, or run /cli-handoff
● Bash(bash .../scripts/cli-handoff.sh ask codex --write <<'EOF' ...)
  [cli-handoff] running codex
  Updated src/auth/middleware.ts and added expired-token test in tests/auth.test.ts.
  Ran npm test: 18/18 passing.

Codex updated the middleware and added the expired-token test. All 18 tests pass.
```

## Install

```bash
npx skills add johnwils/cli-handoff -g
```

Requires `bash` (macOS Bash 3.2+ or Linux/WSL). Optional `jq` adds clean text/`[tool]` extraction for `claude`, `agy`, and `grok`, Claude `is_error` exit handling, `agy` resume IDs, and `agy` `permissions.deny` merging.

## Supported CLIs

| Command | CLI |
| --- | --- |
| `claude` | Anthropic Claude Code (`claude -p`) |
| `codex` | OpenAI Codex CLI (`codex exec`) |
| `agy` | Google Antigravity CLI (`agy -p`) |
| `grok` | xAI Grok Build CLI, unified with Cursor CLI (`grok -p`) |

Out of scope: multi-model aggregators (`opencode`, `pi`, `aider`) and UI wrappers (`T3`).

## Usage

Triggers automatically from plain English, or invoke explicitly with `/cli-handoff`:

- "Hand this task off to `codex` with `--write`."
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
bash scripts/cli-handoff.sh ask agy --prompt "List the top 3 risks in src/."
bash scripts/cli-handoff.sh ask claude --model haiku --write --prompt "Add tests for src/parser.ts."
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
| `-w, --write` | Allow file edits and shell commands (default: read-only) |
| `--allow-nested` | Override `CLI_HANDOFF_DEPTH` recursion guard |
| `-- <args...>` | Pass remaining args to the CLI |
| `CLI_HANDOFF_DIR` | Run directory root (default: `${TMPDIR:-/tmp}/cli-handoff`) |
| `CLI_HANDOFF_DEPTH` | Set inside workers to block accidental recursion |

### Read-only caveat

- `codex` (`-s read-only`) and `grok` (`--sandbox read-only`) use read-only sandboxes.
- `agy` denies `write_file(*)` and `command(*)` via `--settings` (merging existing `permissions.deny` rules when `jq` is installed).
- `claude` blocks `Edit,Write,NotebookEdit,Bash` via `--disallowedTools`.
- `claude`, `agy`, and `grok` read-only modes have no shell. Put `git diff` output in the prompt instead of asking them to run `git diff`, or pass `--write` when shell or test runs are needed. All four can read repo files directly.

### Runtime behavior

- **Headless write mode (`--write`):** `claude` and `grok` use `--permission-mode auto`, `codex` uses `-s workspace-write`, and `agy` uses `--dangerously-skip-permissions`. No CLI blocks on interactive TTY prompts.
- **Output and exit codes:** Worker output goes to stdout; status, streamed stderr (on exit `0`), and resume commands (`claude --resume`, `agy --resume`, `grok --resume`) go to stderr. `ask` returns the worker exit code, `124` on timeout, or `1` on Claude `is_error`. `fanout` returns `1` if any worker fails.
- **Cleanup:** Each worker runs in its own process group. Failure, timeout, or `INT`/`TERM`/`HUP` kills worker process trees cleanly and keeps the run dir (`run kept: <dir>`). Successful runs delete it.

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
