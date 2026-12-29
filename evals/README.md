# cli-handoff evaluations

Tests whether [`SKILL.md`](../SKILL.md) improves cross-CLI delegation versus no skill (`baseline`) and `scripts/cli-handoff.sh --help` (`help`), and checks trigger routing precision and recall.

## Suites

- **Suite 1 ([triggers.json](triggers.json)):** 20 prompts (10 positive, 10 near-miss negatives) routed from YAML frontmatter against `code-review`, `git-workflow`, `shell-scripting`, and `none`.
- **Suite 2 ([tasks.json](tasks.json)):** 10 tasks (6 natural, 4 ops edge cases) executed safely against `scripts/cli-handoff.sh` with mock CLIs (`claude`, `codex`, `agy`, `grok`).

## Run

Requires Node 20+ and `bash` (zero npm installs):

```bash
node evals/run.mjs --self-test                                    # 65 grader checks ($0)
OPENROUTER_API_KEY=... node evals/run.mjs --model anthropic/claude-haiku-5.5 --trials 3
```
