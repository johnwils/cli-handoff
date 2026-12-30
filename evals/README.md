# cli-handoff evaluations

Measures how reliably coding agents spawn headless CLIs (`claude`, `agy`, `grok`) **without** [`SKILL.md`](../SKILL.md) versus **with** [`SKILL.md`](../SKILL.md).

## Design

- **Tasks ([tasks.json](tasks.json)):** 10 headless CLI spawning tasks across `claude`, `agy`, and `grok` (read-only, default permissions, diff piping, prompt files, `--effort`, 4-way parallel fan-out, and macOS-safe 1200s timeouts).
- **Execution ([run.mjs](run.mjs)):** Runs both `without-skill` and `with-skill` commands in a temporary `bash` sandbox with mock `claude`, `agy`, `grok`, and `git` binaries, grading both arms on the same real-CLI outcome checks.

## Run

Requires Node 22+ and `bash` (zero npm installs):

```bash
node evals/run.mjs --self-test                                    # grader checks ($0)
OPENROUTER_API_KEY=... node evals/run.mjs --model anthropic/claude-haiku-5.5 --trials 3
OPENROUTER_API_KEY=... node evals/run.mjs --model anthropic/claude-sonnet-5.6 --trials 3
```

Add `--out <file>` to save JSON results.
