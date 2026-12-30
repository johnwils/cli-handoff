---
name: cli-handoff
description: Hand off tasks across native coding CLIs you subscribe to (claude, codex, agy, grok) from any shell with no multiplexer or daemon. Use when asked to hand off work to another coding CLI, get a second opinion, switch models mid-task or run parallel read-only audits across CLIs. Do not use for parallel edits to shared files, tasks needing one shared context across sections, trivial local edits or out-of-scope tools (aider, opencode, pi, T3).
compatibility: macOS, Linux and Windows via WSL (requires bash, jq optional)
---

# cli-handoff

Run another native coding CLI directly in a subprocess and capture its output.

Supported CLIs: `claude` (`claude -p`), `codex` (`codex exec`), `agy` (`agy -p`), and `grok` (`grok -p`). Out of scope: `opencode`, `pi`, `aider`, and `T3`.

## When to delegate

- Hand off an in-progress task or switch CLIs.
- Get a second opinion, plan critique, or code review from another model family.
- Run independent read-only audits in parallel.

Skip delegation for trivial edits, parallel writes to coupled files, or cross-file checks that need one shared context.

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
- Headless runs cannot prompt for approval. If your config blocks a needed edit or command, get user approval first, then pass the provider flag: `-- --permission-mode auto` for `claude` or `grok`, `-- --sandbox workspace-write --approve-for-me` for `codex`, or `-- --dangerously-skip-permissions` for `agy`.
- For multiline prompts or diffs, pipe stdin (`<<'EOF'`) or pass `--prompt-file` (`--prompt-file -` reads stdin). `agy` passes prompts via argv and rejects oversized prompts. For large diffs, reference files on disk or use `claude`, `codex`, or `grok`:

```bash
{ printf 'Review this diff:\n\n'; git diff; } | bash "<skill-dir>/scripts/cli-handoff.sh" ask grok --read-only --cwd "$PWD"
```

#### Task handoff template

For unfinished work, include these four sections in stdin or `--prompt-file` (omit `--read-only` if edits are needed):

```text
1. Goal: <target outcome and verification check>
2. What's done: <completed changes, constraints and rejected approaches>
3. What's left: <concrete remaining steps>
4. Files touched: <paths. Reference files instead of paraphrasing code>
```

### 3. Fan out parallel workers

```bash
bash "<skill-dir>/scripts/cli-handoff.sh" fanout --cwd "$PWD" \
  --task "claude:haiku=Audit src/auth.ts for security issues" \
  --task "codex=Audit src/db.ts for N+1 queries" \
  --task "grok=Review src/api.ts for error handling" \
  --task "agy=Find dead code in src/"
```

Use `cli[:model]=@/path/to/prompt.txt` for multiline task prompts (any prompt starting with `@` is read as a file path).

## Rules

- Always call `scripts/cli-handoff.sh` instead of raw CLI commands so `--read-only`, timeouts, and cleanup stay consistent.
- Pass `--read-only` unless the user asks for edits, shell commands, or test runs.
- Set the calling tool's timeout above `--timeout` (default `900`s), or run the command in the background. Stop runs with `INT`, `TERM`, or `HUP` so traps kill worker process trees (`SIGKILL` on `cli-handoff.sh` or a `setsid`-detached child can leave orphans).
- Failed, timed-out (exit `124`), and interrupted runs keep their run directory (`run kept: <dir>` on stderr, rooted at `CLI_HANDOFF_DIR`). Successful runs delete it. Never report non-zero exits as complete.
- Resume default sessions with the command printed on stderr (`<cli> --resume <id>`, or `codex resume <id>`). Resuming `codex` or `agy` requires `jq`. Passing a session flag to `claude` or `grok` skips auto session IDs.
- With `jq`, output contains clean text and `[tool]` lines, and stream errors fail the run. Without `jq`, with `--output-format` after `--`, or with `--json` on `codex`, output is raw with stderr merged and stream error checks turn off.
- Inside a worker (`CLI_HANDOFF_DEPTH` set), `ask` and `fanout` fail unless you pass `--allow-nested`.
- Verify cross-model findings against code and tests before you edit. Summarize output instead of pasting raw logs.

### Read-only caveat

`--read-only` is the only mode the script adds. `fanout` is always read-only. Without it, each CLI uses your own config and permissions.

- `claude`: passes `--safe-mode`, `--no-session-persistence`, `--permission-mode dontAsk`, and only `Read,Glob,Grep,WebSearch,WebFetch`.
- `codex`: passes `--sandbox read-only`, `--ephemeral`, `--no-read-memories`, `--no-subagents`, `--ignore-user-config`, and `--ignore-rules`.
- `grok`: passes `--permission-mode dontAsk`, `--sandbox read-only`, `--no-memory`, `--no-subagents`, `--disallowed-tools FetchMcpResource`, deny rules for `Edit`, `Bash`, and `MCPTool`, and `--tools read_file,grep,list_dir,web_search,web_fetch`. Grok still exposes `glob` and tool discovery, and omits `web_fetch` when disabled in config.
- `agy`: passes `--settings` to deny `write_file(*)`, `command(*)`, `mcp(*)`, `execute_url(*)`, and `download_url(*)`. With `jq`, the script keeps your `permissions.deny` rules. Upstream `agy` deny rules do not block `list_resources`, `read_resource`, `invoke_subagent` (which can create git worktrees with `Workspace: "branch"`), or `schedule`. Do not run `agy --read-only` on untrusted repos.
- Only `--effort` with a non-flag value can follow `--`. The script prints no resume command. `claude` and `codex` do not save the session. If you resume a `grok` or `agy` read-only session by hand, these limits do not apply.
- Read tools can read files outside `--cwd` and through symlinks. Web search stays on (and `WebFetch` on `claude`). Do not run a worker where secrets sit next to untrusted text.
- `claude`, `grok`, and `agy` have no shell (pipe `git diff` into the prompt). `codex` runs read-only commands inside its sandbox and blocks writes. Leave out `--read-only` if the worker must edit files or run write commands.
