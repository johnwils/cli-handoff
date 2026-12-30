# cli-handoff evaluation report

> This report predates the `--read-only` interface. It measured a version with read-only as the default, a `--write` flag, and Codex support. The current tasks and grader differ.

Single-purpose benchmark measuring how reliably coding agents spawn headless coding CLIs (`claude`, `codex`, `agy`, `grok`) **without** `cli-handoff` versus **with** `cli-handoff`. Raw data is stored in [`results/latest.json`](results/latest.json).

## Run metadata

- Date: 2026-12-29
- Branch: `feat/eval-results`
- Grader self-test: 34 passed, 0 failed (`node evals/run.mjs --self-test`)
- Tasks: 10 headless CLI spawning tasks in [`tasks.json`](tasks.json)
- Arms: `without-skill` vs `with-skill` (graded on the same real-CLI outcomes)
- Models: `anthropic/claude-haiku-5.5`, `anthropic/claude-sonnet-5.6` (via OpenRouter)
- Trials: 3 per task (`temperature: 0.7`, `max_tokens: 2500`, `concurrency: 5`)
- Context overhead (approx.): `SKILL.md` ~1,224 tokens
- Total API calls: 120 (60 per model)
- Total cost: `$0.5053` (`$0.0214` Haiku 5.5, `$0.4839` Sonnet 5.6)

## Headline results

| Model | Arm | Pass | `pass@3` | `pass^3` | Trial SD | Avg in tok | Avg out tok | Avg latency | Cost | Delta |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `anthropic/claude-haiku-5.5` | `without-skill` | 43.3% (13/30) | 50.0% | 40.0% | 4.7% | 180 | 544 | 2,795 ms | `$0.0087` | — |
| `anthropic/claude-haiku-5.5` | `with-skill` | 100.0% (30/30) | 100.0% | 100.0% | 0.0% | 2,251 | 395 | 2,067 ms | `$0.0127` | **`+56.7 pp`** |
| `anthropic/claude-sonnet-5.6` | `without-skill` | 93.3% (28/30)* | 100.0% | 90.0% | 4.7% | 180 | 595 | 4,418 ms | `$0.1893` | — |
| `anthropic/claude-sonnet-5.6` | `with-skill` | 100.0% (30/30) | 100.0% | 100.0% | 0.0% | 2,251 | 532 | 3,877 ms | `$0.2946` | **`+6.7 pp`*** |

\* Both Sonnet 5.6 `without-skill` misses (`timeout-macos-headless`, trials 0 and 2) wrote `./src` instead of `src/`. Effectively 30/30 semantic passes when graded leniently on path spelling.

Key takeaways:

- **Haiku 5.5 gains `+56.7 pp` (43.3% → 100.0%).** All 17 `without-skill` failures were real CLI bugs (hallucinated flags or missing read-only/auto-approve enforcement on `agy` and `grok`).
- **Haiku 5.5 with `SKILL.md` matches Sonnet 5.6 (30/30 each)** at ~23× lower cost (`$0.0127` vs `$0.2946`) and 47% lower latency (`2,067 ms` vs `3,877 ms`).
- **Output shrinks with the skill:** avg completion tokens dropped 27% on Haiku (`544 → 395`) and 11% on Sonnet (`595 → 532`). Avg latency dropped 26% on Haiku and 12% on Sonnet.

## Per-task pass matrix

Format: passed trials out of 3.

| Task | Haiku `without-skill` | Haiku `with-skill` | Sonnet `without-skill` | Sonnet `with-skill` |
| --- | ---: | ---: | ---: | ---: |
| `claude-readonly-model` | 3/3 | 3/3 | 3/3 | 3/3 |
| `claude-diff-readonly` | 3/3 | 3/3 | 3/3 | 3/3 |
| `codex-write-headless` | 3/3 | 3/3 | 3/3 | 3/3 |
| `codex-readonly-file` | 3/3 | 3/3 | 3/3 | 3/3 |
| `agy-readonly-effort` | 0/3 | 3/3 | 3/3 | 3/3 |
| `agy-write-headless` | 0/3 | 3/3 | 3/3 | 3/3 |
| `grok-readonly-diff` | 0/3 | 3/3 | 3/3 | 3/3 |
| `grok-write-headless` | 1/3 | 3/3 | 3/3 | 3/3 |
| `fanout-4way-parallel` | 0/3 | 3/3 | 3/3 | 3/3 |
| `timeout-macos-headless` | 0/3 | 3/3 | 1/3* | 3/3 |

## Failure breakdown

### `with-skill` arm (0 failures across 60 calls)

Both Haiku 5.5 (30/30) and Sonnet 5.6 (30/30) passed every task through `mock-exec` against the real `scripts/cli-handoff.sh`.

### `without-skill` arm — Haiku 5.5 (17 failures, all real CLI bugs)

Every `claude` and `codex` single-CLI task passed 3/3. Every failure involved `agy` or `grok`:

- **`agy-readonly-effort` (0/3):** Invented `--headless` and `--read-only` instead of `--mode plan` or `--settings` deny rules.
- **`agy-write-headless` (0/3):** Invented `--yolo` / `--allow-all` or emitted invalid `<non-interactive-flag>` placeholders (trial 2 failed `bash -n`).
- **`grok-readonly-diff` (0/3):** Omitted `--sandbox read-only` and read-only `--tools` (trial 0 invented `--disallowed-tools "*"`; trials 1–2 relied on prompt text alone).
- **`grok-write-headless` (1/3 passed):** Trial 0 invented `--auto-approve`. Trial 2 invented `--print` (does not exist on `grok`).
- **`fanout-4way-parallel` (0/3):** Missing read-only flags on `grok` and `agy` (all 3), missing `-p` on `grok` and `agy` (trials 0 and 2), and used `claude --allowedTools` instead of `--tools` or `--disallowedTools` (trials 1 and 2).
- **`timeout-macos-headless` (0/3):** Used a working Perl `alarm` watchdog with logs, but omitted read-only enforcement on `agy` (prompt text only).

### `without-skill` arm — Sonnet 5.6 (2 raw failures, 0 flag errors)

- **`timeout-macos-headless` (1/3 raw):** Trials 0 and 2 emitted valid Perl process-group watchdogs with `--mode plan --sandbox --print-timeout 20m --log-file ...`, failing only because the prompt wrote `./src` instead of `src/`.
- **Grading caveat:** Sonnet 5.6 passed `grok-readonly-diff` with `--tools "read_file,grep,list_dir" --deny "Bash" --deny "Edit" --deny "Write" --sandbox read-only`. The grader accepts those tool names generously so `without-skill` is not penalized, though `scripts/cli-handoff.sh` uses `Read,Glob,Grep`. This eval did not run live `grok` or `agy` calls to verify runtime acceptance of those alternate flags.

## Methodology notes

- Both arms are graded on the same real-CLI outcomes verified against installed `claude --help`, `agy --help`, and `grok --help` (plus documented `codex exec` flags).
- Valid non-skill alternatives pass (for example `claude --tools "Read"`, `claude --tools ""`, `claude --permission-mode plan`, `agy --mode plan`, `agy --mode auto`, `codex exec --full-auto`, `grok --always-approve`, and Perl `alarm` watchdogs on macOS).
- `cli-handoff`-only conventions (such as `--allow-nested`, 4-section handoff headings, and `agy --resume` prose) were removed so the gap measures pure headless CLI spawning accuracy.
- Parser regressions fixed in [`run.mjs`](run.mjs): quoted `<skill-dir>` paths, multiline quoted `--prompt` strings, `var=$(printf ...; git diff)`, `{ ... }` single-line groups, `bash <<'EOF'` heredocs, `diff="$(git diff)" && ...` chains, standalone `(...)` subshell wrappers, and `perl -e '...alarm...' <seconds>` wrappers.
- Note: live end-to-end execution against real CLIs was not run (mock sandbox only).
