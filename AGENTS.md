# cli-handoff

One zero-dependency Bash script (`scripts/cli-handoff.sh`) runs `claude`, `codex`, `agy` and `grok` directly in isolated subprocesses via `detect`, `ask` and `fanout`.

## Files

- `SKILL.md` and `README.md`: keep the read-only caveat and handoff template identical.
- `tests/test_cli_handoff.sh`: mock CLI test suite covering all 4 CLIs, streaming, guards and process-tree cleanup.
- `tests/smoke.sh`: `--flags-only` runs a $0 CLI flag-contract and version-drift check. Without `--flags-only`, it calls real CLIs and spends tokens. Never run live mode without approval.
- `evals/`: skill eval suite (`node evals/run.mjs --self-test` costs $0; live runs call OpenRouter).

## Done-check

Run the CI-backed checks before every commit (CI runs them on Ubuntu and macOS):

```bash
bash -n scripts/cli-handoff.sh tests/test_cli_handoff.sh tests/smoke.sh
shellcheck scripts/cli-handoff.sh tests/test_cli_handoff.sh tests/smoke.sh
diff -u <(sed -n '/^### Read-only caveat$/,$p' SKILL.md) <(sed -n '/^### Read-only caveat$/,/^### Runtime behavior$/p' README.md | sed '$d' | sed '${/^$/d;}')
diff -u <(sed -n '/^```text$/,/^```$/p' SKILL.md) <(sed -n '/^```text$/,/^```$/p' README.md)
bash tests/test_cli_handoff.sh
/bin/bash tests/test_cli_handoff.sh   # macOS Bash 3.2
node evals/run.mjs --self-test
```

Run the local-only check when local CLIs are installed (does not run in CI):

```bash
bash tests/smoke.sh --flags-only
```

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
