# cli-handoff

One zero-dependency Bash script (`scripts/cli-handoff.sh`) runs `claude`, `codex`, `agy`, and `grok` directly in isolated subprocesses via `detect`, `ask`, and `fanout`.

## Files

- `SKILL.md` (agent skill) and `README.md` (user docs): keep the read-only caveat and handoff template identical.
- `tests/test_cli_handoff.sh`: mock CLI test suite covering all 4 CLIs, streaming, guards, and process-tree cleanup.
- `tests/smoke.sh`: calls real CLIs and spends tokens. Never run without approval.
- `evals/`: skill eval suite (`node evals/run.mjs --self-test` costs $0; all other runs call OpenRouter).

## Done-check

Run before every commit (CI runs all four on Ubuntu and macOS):

```bash
bash -n scripts/cli-handoff.sh
shellcheck scripts/cli-handoff.sh tests/test_cli_handoff.sh tests/smoke.sh
bash tests/test_cli_handoff.sh
node evals/run.mjs --self-test
```

On macOS, also verify `/bin/bash tests/test_cli_handoff.sh` (Bash 3.2).

## Invariants

- Must run on macOS Bash 3.2 with zero runtime dependencies (`bash` only; no `tmux`, no `rex`, no `setsid`).
- `jq` is optional (enables text/`[tool]` extraction, Claude `is_error` exit `1`, `agy` resume IDs, and `agy` `permissions.deny` merging).
- `claude`, `codex`, and `grok` take prompts on stdin (avoids `ARG_MAX` limits, keeps trailing newlines). `agy` passes prompt via `-p "$PROMPT"`.
- Read-only default blocks writes across all 4 CLIs (`claude` blocks `Edit,Write,NotebookEdit,Bash`; `codex` uses `-s read-only`; `agy` uses `--settings` deny; `grok` uses `--tools Read,Glob,Grep --always-approve --sandbox read-only`).
- `--write` works headless without TTY prompts (`claude`/`grok` `--permission-mode auto`, `codex` `-s workspace-write`, `agy` `--dangerously-skip-permissions`).
- `CLI_HANDOFF_DEPTH` blocks nested calls without `--allow-nested`; `--effort` on `claude` unsets `CLAUDE_CODE_EFFORT_LEVEL`.
- Failure, timeout (`124`), or `INT`/`TERM`/`HUP` kills worker process trees (via `set -m` process groups + `ps` descendant fallback) and keeps the run dir.

## Workflow

- Work on a branch, not `main`.
- After changing the script or skill, sync `~/.agents/skills/cli-handoff` and `~/.gemini/config/skills/cli-handoff` (`~/.claude/skills/cli-handoff` and `~/.grok/skills/cli-handoff` symlink to the first).
