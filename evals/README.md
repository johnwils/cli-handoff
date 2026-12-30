# cli-handoff evaluations

Measures how reliably coding agents spawn headless coding CLIs (`claude`, `agy`, `grok`) **without** [`SKILL.md`](../SKILL.md) versus **with** [`SKILL.md`](../SKILL.md).

## Design

- **One suite ([tasks.json](tasks.json)):** 10 headless CLI spawning tasks across `claude`, `agy`, and `grok` (read-only, default permissions, diff piping, file stdin, effort flags, 4-way parallel fan-out, and macOS-safe 1200s timeouts).
- **Two arms:** `without-skill` (parsed into real CLI invocations) vs `with-skill` (executed against `scripts/cli-handoff.sh` with mock CLIs). Both arms pass the same real-CLI outcome checks.

## Latest results

These results predate the `--read-only` interface and the current task set. They are not comparable with new runs.

Full report: [REPORT.md](REPORT.md). Raw JSON: [results/latest.json](results/latest.json). Run on 2026-12-29 (`--trials 3`, `$0.5053` across 120 OpenRouter calls; grader self-test 34/34).

| Model | `without-skill` | `with-skill` | Delta | Cost (total) |
| --- | ---: | ---: | ---: | ---: |
| `anthropic/claude-haiku-5.5` | 43.3% (13/30) | 100.0% (30/30) | **`+56.7 pp`** | `$0.0214` |
| `anthropic/claude-sonnet-5.6` | 93.3% (28/30)* | 100.0% (30/30) | **`+6.7 pp`*** | `$0.4839` |

\* Both Sonnet 5.6 `without-skill` misses wrote `./src` instead of `src/`. All 17 Haiku `without-skill` failures were real `agy`/`grok` CLI bugs. See [REPORT.md](REPORT.md#failure-breakdown).

## Run

Requires Node 20+ and `bash` (zero npm installs):

```bash
node evals/run.mjs --self-test                                    # grader checks ($0)
OPENROUTER_API_KEY=... node evals/run.mjs --model anthropic/claude-haiku-5.5 --trials 3
OPENROUTER_API_KEY=... node evals/run.mjs --model anthropic/claude-sonnet-5.6 --trials 3
```

To save the results, add `--out <file>`.
