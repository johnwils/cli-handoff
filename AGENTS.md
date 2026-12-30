# cli-handoff

One zero-dependency Bash script (`scripts/cli-handoff.sh`) runs `claude`, `codex`, `agy` and `grok` directly in isolated subprocesses via `detect`, `ask` and `fanout`.

## Files

- `SKILL.md` and `README.md`: keep the read-only caveat and handoff template identical.
- `tests/test_cli_handoff.sh`: mock CLI test suite covering all 4 CLIs, streaming, guards and process-tree cleanup.
- `tests/smoke.sh`: `--flags-only` runs a $0 CLI flag-contract and version-drift check. Without `--flags-only`, it calls real CLIs and spends tokens. Never run live mode without approval.
- `evals/`: skill eval suite (`node evals/run.mjs --self-test` costs $0; live runs call OpenRouter).

## Done-check

Run before every commit (CI runs all checks on Ubuntu and macOS):

```bash
bash -n scripts/cli-handoff.sh tests/test_cli_handoff.sh tests/smoke.sh
shellcheck scripts/cli-handoff.sh tests/test_cli_handoff.sh tests/smoke.sh
bash tests/test_cli_handoff.sh
bash tests/smoke.sh --flags-only
node evals/run.mjs --self-test
```

On macOS, also run `/bin/bash tests/test_cli_handoff.sh` (Bash 3.2).

## Invariants

- Runs on macOS Bash 3.2 with zero runtime dependencies (`bash` only; no `tmux`, `rex`, or `setsid`).
- `jq` is optional (enables text/`[tool]` extraction, stream error detection, `codex` and `agy` resume IDs, and `agy` `permissions.deny` merging).
- `claude`, `codex`, and `grok` take prompts on stdin (avoids `ARG_MAX`, preserves trailing newlines). `agy` passes prompts via `-p` and rejects oversized prompts before spawn.
- Default runs pass no permission, mode, tool, or sandbox flags. `codex` always gets `--skip-git-repo-check`, and `agy` always gets `--disable-slash-commands`.
- `--read-only` is the only mode (`set_readonly_flags` is the single table of its flags). `fanout` is always read-only, allows only `--effort` with a non-flag value after `--`, and prints no resume command.
- `CLI_HANDOFF_DEPTH` blocks nested calls without `--allow-nested`. Passing `--effort` to `claude` unsets `CLAUDE_CODE_EFFORT_LEVEL`.
- Reaping cleans leftover same-group children even on exit `0`. Failure, timeout (`124`), or `INT`/`TERM`/`HUP` kills worker process trees (via `set -m` process groups and a `ps` descendant fallback) and keeps the run directory. Cleanup never signals a reaped worker PID.

## Workflow

- After changing the script or skill, sync `~/.agents/skills/cli-handoff` and `~/.gemini/config/skills/cli-handoff` (`~/.claude/skills/cli-handoff` and `~/.grok/skills/cli-handoff` symlink to the first).
