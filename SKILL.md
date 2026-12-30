---
name: cli-handoff
description: Delegate and hand off tasks across native coding CLIs you subscribe to (claude, agy, grok) from any shell with no multiplexer or daemon. Use when asked to hand off work to another coding CLI, get a cross-model second opinion, switch models mid-task, or fan out independent read-only audits across CLIs. Do not use for parallel edits to shared files, tasks requiring one shared context across sections, trivial local edits, or out-of-scope tools (aider, opencode, T3).
compatibility: macOS, Linux, and Windows via WSL (requires bash; jq optional)
---

# cli-handoff

Run another native coding CLI directly in a subprocess and capture its output.

Supported CLIs: `claude` (`claude -p`), `agy` (`agy -p`), `grok` (`grok -p`). Out of scope: `codex`, `opencode`, `pi`, `aider`, `T3`.

## When to delegate

- Hand off an in-progress task or switch CLIs.
- Get a second opinion, plan critique, or code review from another model family.
- Fan out independent read-only audits in parallel.

### When not to delegate

- Trivial or single-file edits you can do directly.
- Parallel writes to shared or coupled files (hand off the writes one at a time).
- Cross-file or cross-section consistency checks needing one shared context.

## Workflow

Script path: `<skill-dir>/scripts/cli-handoff.sh`.

### 1. Detect installed CLIs

Run `detect` first when you do not know which CLIs are installed:

```bash
bash "<skill-dir>/scripts/cli-handoff.sh" detect
```

### 2. Ask one CLI

The CLI runs with your own permissions unless you pass `--read-only`. Output goes to stdout. Status and resume commands go to stderr.

```bash
bash "<skill-dir>/scripts/cli-handoff.sh" ask agy --read-only --cwd "$PWD" --prompt "List the top 3 risks in src/."
bash "<skill-dir>/scripts/cli-handoff.sh" ask claude --model haiku --cwd "$PWD" --prompt "Add unit tests for src/parser.ts."
bash "<skill-dir>/scripts/cli-handoff.sh" ask agy --prompt "Review the migration plan." -- --effort high
```

- Pass `--model` for a specific model, `--read-only` for reviews and audits, and `-- <args...>` for provider flags.
- Headless runs cannot ask you for approval. If your config denies a needed edit or command, pass the provider flag (`-- --permission-mode auto` for `claude` and `grok`, `-- --dangerously-skip-permissions` for `agy`) only when the user approves.
- For multiline prompts, pipe stdin (`<<'EOF'`) or pass `--prompt-file`:

```bash
bash "<skill-dir>/scripts/cli-handoff.sh" ask grok --read-only --cwd "$PWD" <<'EOF'
Review the diff for edge cases. Return concrete bugs with file and line numbers.
EOF
```

#### Task handoff template

For unfinished work, include these four sections in stdin or `--prompt-file` (leave out `--read-only` if edits are needed):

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

- Always call `scripts/cli-handoff.sh` rather than ad-hoc raw CLI invocations so that `--read-only`, timeouts, and cleanup behave the same way.
- Pass `--read-only` unless the user asks for edits, shell commands, or test runs.
- Set the timeout of the calling tool above `--timeout` (default `900` seconds), or run the call in the background. `INT`, `TERM`, and `HUP` kill the worker process trees.
- Failed, timed-out (exit `124`), and interrupted runs keep their run directory. Stderr shows `run kept: <dir>`, and `CLI_HANDOFF_DIR` sets the root. Successful runs delete the directory. Never report exit `124` or a non-zero exit as complete.
- To continue a session, use the command on stderr: `claude --resume <id>`, `agy --resume <id>` (needs `jq`), or `grok --resume <id>`. Read-only runs print none. If you pass a session flag to `claude` or `grok`, the script adds no session ID.
- With `jq`, output is clean text and `[tool]` lines, and a Claude `is_error`, a `grok` error event, or a non-`SUCCESS` `agy` result fails the run. Without `jq`, or if you pass `--output-format` after `--`, you get raw output with stderr merged into it, and those three checks are off.
- Inside a worker (`CLI_HANDOFF_DEPTH` set), `ask` and `fanout` fail unless `--allow-nested` is passed.
- Treat cross-model review findings as hypotheses. Verify against code and tests before editing.
- Summarize worker output for the user instead of pasting raw logs.

### Read-only caveat

`--read-only` is the only mode that the script adds. `fanout` is always read-only. Without it, each CLI uses your own config and permissions.

- `claude`: `--safe-mode`, `--permission-mode dontAsk`, and only the `Read,Glob,Grep,WebSearch,WebFetch` tools.
- `grok`: `--permission-mode dontAsk`, `--no-subagents`, deny rules for `Edit`, `Bash`, and `MCPTool`, and only the `read_file,grep,list_dir,web_search,web_fetch` tools.
- `agy`: `--settings` denies `write_file(*)`, `command(*)`, `mcp(*)`, and `execute_url(*)`. With `jq`, the script keeps your `permissions.deny` rules.
- Each CLI's permission system enforces the limits. The script is not an OS sandbox.
- Web search and fetch stay on. A worker that reads hostile content can send file contents out in a URL or a search query. Do not use a worker where secrets sit next to untrusted text.
- Only `--effort` can follow `--`. The script prints no resume command. If you resume a read-only session by hand, the limits do not apply.
- There is no shell. Put `git diff` output in the prompt. If the worker must run commands, leave out `--read-only`.
