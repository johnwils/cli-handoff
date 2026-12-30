# cli-handoff evaluations

Measures how reliably coding agents spawn headless CLIs (`claude`, `agy`, `grok`) **without** [`SKILL.md`](../SKILL.md) versus **with** [`SKILL.md`](../SKILL.md).

## Design

- **Tasks ([tasks.json](tasks.json)):** 10 headless CLI tasks across `claude`, `agy` and `grok`. Covers ephemeral read-only runs, diff piping, multiline prompt files, normal-permission handoffs, `--effort`, leading-slash prompts, 4-way parallel reviews and macOS-safe 1200s timeouts.
- **Execution ([run.mjs](run.mjs)):** Runs both arms in a temporary `bash` sandbox with mock `claude`, `agy`, `grok`, `git` and `npm` binaries. Validates real CLI flags from installed `--help` and grades both arms on the same checks.

## Latest results

Run on 2026-12-29 (`--trials 3`, 120 OpenRouter calls, `$0.5905` total, grader self-test 35/35):

| Model | `without-skill` | `with-skill` | Delta | Cost |
| --- | ---: | ---: | ---: | ---: |
| `anthropic/claude-haiku-5.5` | 46.7% (14/30) | 100.0% (30/30) | **`+53.3 pp`** | `$0.0242` |
| `anthropic/claude-sonnet-5.6` | 60.0% (18/30) | 100.0% (30/30) | **`+40.0 pp`** | `$0.5663` |

Every `without-skill` failure was a real CLI gap. Models hallucinated `agy` and `grok` flags, missed `grok` read-only and MCP rules, or skipped `agy --settings` blocks and `--disable-slash-commands` (Sonnet missed all 3 `agy` read-only tasks).

## Run

Requires Node 22+ and `bash` (zero npm installs):

```bash
node evals/run.mjs --self-test                                    # grader checks ($0)
OPENROUTER_API_KEY=... node evals/run.mjs --model anthropic/claude-haiku-5.5 --trials 3
OPENROUTER_API_KEY=... node evals/run.mjs --model anthropic/claude-sonnet-5.6 --trials 3
```

Add `--out <file>` to save JSON results.
