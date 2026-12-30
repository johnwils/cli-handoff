---
name: cli-handoff
description: Delegate and hand off tasks across native coding CLIs you subscribe to (claude, agy, grok) from any shell with no multiplexer or daemon. Use when asked to hand off work to another coding CLI, get a cross-model second opinion, switch models mid-task, or fan out independent read-only audits across CLIs. Do not use for parallel edits to shared files, tasks requiring one shared context across sections, trivial local edits, or out-of-scope tools (codex, aider, opencode, T3).
compatibility: macOS, Linux, and Windows via WSL (requires bash; jq optional)
---

# cli-handoff

Run another native coding CLI directly in a subprocess and capture its output.

Supported CLIs: `claude` (`claude -p`), `agy` (`agy -p`), `grok` (`grok -p`). Out of scope: `codex`, `opencode`, `pi`, `aider`, `T3`.

## When to delegate

- Hand off an in-progress task or switch CLIs.
- Get a second opinion, plan critique, or code review from another model family.
- Fan out independent read-only audits in parallel.

Skip for trivial edits, parallel writes to coupled files, or cross-file checks needing one shared context.

## Workflow

Script path: `<skill-dir>/scripts/cli-handoff.sh`.

### 1. Detect installed CLIs

```bash
bash "<skill-dir>/scripts/cli-handoff.sh" detect
```

### 2. Ask one CLI

Each CLI runs with your own permissions unless you pass `--read-only`. Worker output goes to stdout. Status and resume commands go to stderr.

```bash
bash "<skill-dir>/scripts/cli-handoff.sh" ask agy --read-only --cwd "$PWD" --prompt "List the top 3 risks in src/."
bash "<skill-dir>/scripts/cli-handoff.sh" ask claude --model haiku --cwd "$PWD" --prompt "Add unit tests for src/parser.ts."
bash "<skill-dir>/scripts/cli-handoff.sh" ask agy --read-only --cwd "$PWD" --timeout 1200 --prompt "Review the plan." -- --effort high
```

- Pass `--model` for a specific model, `--read-only` for reviews and audits, `--timeout <seconds>` (default `900`), and `-- <args...>` for provider flags.
- Headless runs cannot prompt for approval. If your config blocks a needed edit or command, pass the provider flag (`-- --permission-mode auto` for `claude`/`grok`, `-- --dangerously-skip-permissions` for `agy`) only with user approval.
- For multiline prompts or diffs, pipe stdin (`<<'EOF'`) or pass `--prompt-file`:

```bash
{ printf 'Review this diff:\n\n'; git diff; } | bash "<skill-dir>/scripts/cli-handoff.sh" ask grok --read-only --cwd "$PWD"
```

#### Task handoff template

For unfinished work, include these four sections in stdin or `--prompt-file` (omit `--read-only` if edits are needed):

```text
1. Goal: <target outcome and verification check>
2. What's done: <completed changes, constraints, and rejected approaches>
3. What's left: <concrete remaining steps>
4. Files touched: <paths; reference files instead of paraphrasing code>
```

### 3. Fan out parallel workers

```bash
bash "<skill-dir>/scripts/cli-handoff.sh" fanout --cwd "$PWD" \
  --task "claude:haiku=Audit src/auth.ts for security issues" \
  --task "claude:haiku=Audit src/db.ts for N+1 queries" \
  --task "grok=Review src/api.ts for error handling" \
  --task "agy=Find dead code in src/"
```

Use `cli[:model]=@/path/to/prompt.txt` for multiline task prompts.

## Rules

- Always call `scripts/cli-handoff.sh` instead of raw CLI commands so `--read-only`, timeouts, and cleanup stay consistent.
- Pass `--read-only` unless the user asks for edits, shell commands, or test runs.
- Set the calling tool's timeout above `--timeout` (default `900`s), or run in the background. `INT`, `TERM`, and `HUP` kill worker process trees.
- Failed, timed-out (exit `124`), and interrupted runs keep their run dir (`run kept: <dir>` on stderr; `CLI_HANDOFF_DIR` sets the root). Successful runs delete it. Never report non-zero exits as complete.
- Resume default sessions with the command printed on stderr (`<cli> --resume <id>`; `agy` requires `jq`). Passing a session flag to `claude` or `grok` skips auto session IDs.
- With `jq`, output is clean text and `[tool]` lines, and stream errors fail the run. Without `jq` or with `--output-format` after `--`, output is raw with stderr merged and stream error checks are off.
- Inside a worker (`CLI_HANDOFF_DEPTH` set), `ask` and `fanout` fail without `--allow-nested`.
- Verify cross-model findings against code and tests before editing. Summarize output instead of pasting raw logs.

### Read-only caveat

`--read-only` is the only mode the script adds. `fanout` is always read-only. Without it, each CLI uses your own config and permissions.

- `claude`: `--safe-mode`, `--no-session-persistence`, `--permission-mode dontAsk`, and only `Read,Glob,Grep,WebSearch,WebFetch`.
- `grok`: `--permission-mode dontAsk`, `--sandbox read-only`, `--no-memory`, `--no-subagents`, deny rules for `Edit`, `Bash`, and `MCPTool`, and only `read_file,grep,list_dir,web_search,web_fetch`.
- `agy`: `--settings` denies `write_file(*)`, `command(*)`, `mcp(*)`, `execute_url(*)`, and `download_url(*)`. With `jq`, the script keeps your `permissions.deny` rules.
- Only `--effort` can follow `--`. The script prints no resume command. (`claude` does not save the session; if you resume a `grok` or `agy` read-only session by hand, the limits do not apply.)
- Web search and fetch stay on. Do not run a worker where secrets sit next to untrusted text.
- There is no shell. Pipe `git diff` into the prompt. Leave out `--read-only` if the worker must run commands.
