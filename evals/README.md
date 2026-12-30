# cli-handoff evaluations

Measures how reliably coding agents spawn headless CLIs (`claude`, `codex`, `agy` and `grok`) **without** [`SKILL.md`](../SKILL.md) versus **with** [`SKILL.md`](../SKILL.md).

## Design

- **Tasks ([tasks.json](tasks.json)):** 12 headless CLI tasks across `claude`, `codex`, `agy` and `grok`. Covers ephemeral read-only runs, diff piping, multiline prompt files, normal-permission handoffs, `--effort`, leading-slash prompts, non-git runs, 4-way parallel reviews and macOS-safe 1200s timeouts.
- **Execution ([run.mjs](run.mjs)):** Runs both arms in a temporary `bash` sandbox with mock `claude`, `codex`, `agy`, `grok`, `git` and `npm` binaries. Validates real CLI flags from installed `--help` and grades both arms on the same checks.

## Latest results

Run on 2026-12-29 (`--trials 3`, 144 OpenRouter calls, `$0.7170` total, grader self-test 41/41):

| Model | `without-skill` | `with-skill` | Delta | Cost |
| --- | ---: | ---: | ---: | ---: |
| `anthropic/claude-haiku-5.5` | 52.8% (19/36) | 100.0% (36/36) | **`+47.2 pp`** | `$0.0289` |
| `anthropic/claude-sonnet-5.6` | 66.7% (24/36) | 100.0% (36/36) | **`+33.3 pp`** | `$0.6881` |

Every `without-skill` failure was a real CLI gap. Models hallucinated `agy` and `grok` flags, missed `codex` and `grok` MCP blocks, or skipped `agy --settings` blocks and `--disable-slash-commands` (Sonnet missed all 3 `agy` read-only tasks).

## Run

Requires Node 22+ and `bash` (zero npm installs):

```bash
node evals/run.mjs --self-test                                    # grader checks ($0)
OPENROUTER_API_KEY=... node evals/run.mjs --model anthropic/claude-haiku-5.5 --trials 3
OPENROUTER_API_KEY=... node evals/run.mjs --model anthropic/claude-sonnet-5.6 --trials 3
```

Add `--out <file>` to save JSON results.
