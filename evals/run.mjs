#!/usr/bin/env node
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const HANDOFF_SCRIPT = path.join(ROOT, "scripts/cli-handoff.sh");
const SKILL_PATH = path.join(ROOT, "SKILL.md");
const TRIGGERS_PATH = path.join(ROOT, "evals/triggers.json");
const TASKS_PATH = path.join(ROOT, "evals/tasks.json");
const MAX_API_ATTEMPTS = 4;

function readJson(file) {
  return JSON.parse(fs.readFileSync(file, "utf8"));
}

function parseArgs(argv) {
  const opts = {
    selfTest: false,
    suite: "all",
    model: "anthropic/claude-haiku-5.5",
    arms: ["baseline", "help", "skill"],
    trials: 3,
    temperature: 0.7,
    concurrency: 5,
    out: "",
    label: "",
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--self-test") opts.selfTest = true;
    else if (a === "--verbose-failures") opts.verboseFailures = true;
    else if (a === "--suite") opts.suite = argv[++i];
    else if (a === "--model") opts.model = argv[++i];
    else if (a === "--arms") opts.arms = argv[++i].split(",").filter(Boolean);
    else if (a === "--trials") opts.trials = Number(argv[++i]);
    else if (a === "--temperature") opts.temperature = Number(argv[++i]);
    else if (a === "--concurrency") opts.concurrency = Number(argv[++i]);
    else if (a === "--out") opts.out = argv[++i];
    else if (a === "--label") opts.label = argv[++i];
    else if (a === "-h" || a === "--help") {
      console.log(
        "Usage: node evals/run.mjs [--self-test] [--suite all|triggers|tasks] [--model <id>] [--arms baseline,help,skill] [--trials 3] [--temperature 0.7] [--concurrency 5] [--out <file>] [--label <tag>]"
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown option: ${a}`);
    }
  }
  return opts;
}

function readSkillMeta(skillMd) {
  const m = skillMd.match(/^---\n([\s\S]*?)\n---/);
  if (!m) throw new Error("Missing YAML frontmatter in SKILL.md");
  const name = m[1].match(/^name:\s*(.+)$/m)?.[1]?.trim() ?? "cli-handoff";
  const description = m[1].match(/^description:\s*(.+)$/m)?.[1]?.trim() ?? "";
  return { name, description };
}

async function fetchModelPricing(modelId) {
  try {
    const res = await fetch("https://openrouter.ai/api/v1/models");
    if (!res.ok) return null;
    const json = await res.json();
    const hit = (json.data ?? []).find((m) => m.id === modelId);
    if (!hit?.pricing) return null;
    return {
      prompt: Number(hit.pricing.prompt ?? 0),
      completion: Number(hit.pricing.completion ?? 0),
    };
  } catch {
    return null;
  }
}

async function callOpenRouter({ model, temperature, systemPrompt, userPrompt, pricing }) {
  const apiKey = process.env.OPENROUTER_API_KEY;
  if (!apiKey) throw new Error("OPENROUTER_API_KEY is not set");
  const start = Date.now();
  let lastErr;
  for (let attempt = 0; attempt < MAX_API_ATTEMPTS; attempt++) {
    try {
      const res = await fetch("https://openrouter.ai/api/v1/chat/completions", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${apiKey}`,
          "Content-Type": "application/json",
          "HTTP-Referer": "https://github.com/johnwils/cli-handoff",
          "X-Title": "cli-handoff-evals",
        },
        body: JSON.stringify({
          model,
          temperature,
          max_tokens: 1200,
          messages: [
            { role: "system", content: systemPrompt },
            { role: "user", content: userPrompt },
          ],
        }),
      });
      if (res.status === 429 || res.status >= 500) {
        const body = await res.text();
        throw new Error(`HTTP ${res.status}: ${body.slice(0, 200)}`);
      }
      if (!res.ok) {
        const body = await res.text();
        throw new Error(`Fatal HTTP ${res.status}: ${body.slice(0, 300)}`);
      }
      const data = await res.json();
      const text = data.choices?.[0]?.message?.content ?? "";
      const promptTokens = Number(data.usage?.prompt_tokens ?? 0);
      const completionTokens = Number(data.usage?.completion_tokens ?? 0);
      const rawCost = data.usage?.cost;
      const costUsd =
        typeof rawCost === "number"
          ? rawCost
          : pricing
            ? promptTokens * pricing.prompt + completionTokens * pricing.completion
            : 0;
      return { text, promptTokens, completionTokens, costUsd, latencyMs: Date.now() - start };
    } catch (err) {
      lastErr = err;
      if (String(err.message).startsWith("Fatal")) throw err;
      if (attempt < MAX_API_ATTEMPTS - 1) await new Promise((r) => setTimeout(r, 800 * 2 ** attempt));
    }
  }
  throw lastErr;
}

async function mapLimit(items, limit, fn) {
  const results = new Array(items.length);
  let next = 0;
  async function worker() {
    while (next < items.length) {
      const idx = next++;
      results[idx] = await fn(items[idx], idx);
    }
  }
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, () => worker()));
  return results;
}

// ---------- Suite 1: Trigger Routing ----------

function buildTriggerSystemPrompt(skillMeta, distractors) {
  const all = [
    { name: skillMeta.name, description: skillMeta.description },
    ...distractors,
    { name: "none", description: "Handle the request directly with built-in tools in the current session." },
  ];
  const lines = all.map((s) => `- ${s.name}: ${s.description}`).join("\n");
  return [
    "You are a coding agent deciding which single skill (if any) to activate for a user request.",
    "Available skills:",
    lines,
    "",
    'Reply with ONLY a JSON object on one line: {"skill":"<name-or-none>","reason":"<one short sentence>"}',
  ].join("\n");
}

function parseTriggerDecision(text) {
  const cleaned = text.trim().replace(/^```(?:json)?\s*/i, "").replace(/\s*```$/, "");
  try {
    const obj = JSON.parse(cleaned);
    if (typeof obj.skill === "string") return obj.skill.trim().toLowerCase();
  } catch {
    const m = text.match(/"skill"\s*:\s*"([^"]+)"/i);
    if (m) return m[1].trim().toLowerCase();
  }
  return "parse_error";
}

function gradeTrigger(c, text) {
  const chosen = parseTriggerDecision(text);
  const triggered = chosen === "cli-handoff";
  const pass = chosen !== "parse_error" && triggered === c.shouldTrigger;
  return { pass, chosen, triggered };
}

// ---------- Suite 2: Bash Parsing + Safe Mock Execution ----------

const BASH_FENCE = /^```(?:bash|sh|shell|zsh)?[ \t]*\r?\n([\s\S]*?)^```[ \t]*$/gim;

function extractBashBlocks(text) {
  return [...text.matchAll(BASH_FENCE)].map((m) => m[1].trim()).filter(Boolean);
}

function stripBashBlocks(text) {
  return text.replace(BASH_FENCE, " ").trim();
}

function checkBashSyntax(script) {
  try {
    execFileSync("bash", ["-n"], { input: script, stdio: ["pipe", "pipe", "pipe"] });
    return { ok: true };
  } catch (err) {
    return { ok: false, error: (err.stderr?.toString() || err.message).trim() };
  }
}

function tokenizeShellLine(line, envMap) {
  const tokens = [];
  let cur = "";
  let quote = null;
  let inTok = false;
  const flush = () => {
    if (inTok) tokens.push(cur);
    cur = "";
    inTok = false;
  };
  const expandVar = (i) => {
    const m = line.slice(i).match(/^\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))/);
    cur += m ? envMap[m[1] || m[2]] ?? "" : "$";
    return m ? i + m[0].length - 1 : i;
  };

  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (quote === "'") {
      if (ch === "'") quote = null;
      else cur += ch;
      continue;
    }
    if (quote === '"') {
      if (ch === "\\" && ['"', "\\", "$", "`"].includes(line[i + 1])) cur += line[++i];
      else if (ch === '"') quote = null;
      else if (ch === "$") i = expandVar(i);
      else cur += ch;
      continue;
    }
    if (ch === "#" || ch === ";") break;
    if (/\s/.test(ch)) {
      flush();
      continue;
    }
    inTok = true;
    if (ch === "'" || ch === '"') quote = ch;
    else if (ch === "\\" && i + 1 < line.length) cur += line[++i];
    else if (ch === "$") i = expandVar(i);
    else cur += ch;
  }
  flush();
  return tokens;
}

const MOCK_GIT_DIFF = [
  "--- a/src/auth/token.ts",
  "+++ b/src/auth/token.ts",
  "@@ -12,2 +12,3 @@",
  "-  const header = `Bearer ${token}`;",
  '+  const raw = "$AUTH_TOKEN";',
  "+  const header = `Bearer ${raw}`;",
].join("\n") + "\n";

function expandUnquotedHeredoc(body, envMap) {
  const placeholder = "__MOCK_GIT_DIFF_PLACEHOLDER__";
  const hasGitDiff = /\$\(\s*git\s+diff[^)]*\)/.test(body);
  const replaced = body
    .replace(/\$\(\s*git\s+diff[^)]*\)/g, placeholder)
    .replace(/\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))/g, (_, a, b) => envMap[a || b] ?? "")
    .replace(/`[^`]*`/g, "");
  return hasGitDiff ? replaced.replaceAll(placeholder, MOCK_GIT_DIFF) : replaced;
}

function tokenizeWithGitDiff(line, envMap) {
  const placeholder = "__MOCK_GIT_DIFF_TOK__";
  return tokenizeShellLine(line.replace(/\$\(\s*git\s+diff[^)]*\)/g, placeholder), envMap).map((t) =>
    t.replaceAll(placeholder, MOCK_GIT_DIFF)
  );
}

function stripOuterQuotes(s) {
  return s.replace(/^['"]|['"]$/g, "");
}

function parseHandoffInvocations(script, workDir, baseEnv) {
  const lines = script.split(/\r?\n/);
  const filesWritten = new Map();
  const invocations = [];
  const envMap = { PWD: workDir, ...baseEnv };
  const writeRedirect = (rawTarget, op, body) => {
    const target = stripOuterQuotes(rawTarget);
    const dest = filesWritten.get(target) ?? path.join(workDir, path.basename(target));
    if (op === ">>") fs.appendFileSync(dest, body, "utf8");
    else fs.writeFileSync(dest, body, "utf8");
    filesWritten.set(target, dest);
  };

  for (let i = 0; i < lines.length; i++) {
    let raw = lines[i];
    if (!raw.trim() || raw.trim().startsWith("#")) continue;

    const joinContinuations = () => {
      while (raw.trimEnd().endsWith("\\") && i + 1 < lines.length) {
        raw = raw.trimEnd().slice(0, -1) + " " + lines[++i].trimStart();
      }
    };
    joinContinuations();

    let joinedGroup = false;
    const trimmedStart = raw.trim();
    if ((trimmedStart === "{" || trimmedStart === "(") || (/^[{(]\s*[^})]*$/.test(trimmedStart) && !trimmedStart.includes("cli-handoff.sh"))) {
      const openCh = trimmedStart[0];
      const closeCh = openCh === "{" ? "}" : ")";
      const parts = [raw];
      while (i + 1 < lines.length) {
        const nextLine = lines[++i];
        parts.push(nextLine);
        if (nextLine.trim().startsWith(closeCh)) break;
      }
      raw = parts.map((p) => p.trim()).join("; ");
      joinedGroup = true;
      joinContinuations();
    }

    if (raw.includes("< <(") || raw.includes("<(")) {
      let openCount = (raw.match(/\(/g) || []).length - (raw.match(/\)/g) || []).length;
      while (openCount > 0 && i + 1 < lines.length) {
        const nextLine = lines[++i];
        raw += " ; " + nextLine.trim();
        openCount = (raw.match(/\(/g) || []).length - (raw.match(/\)/g) || []).length;
      }
    }

    const varGitMatch = raw.match(/^\s*([A-Za-z_][A-Za-z0-9_]*)=(?:"?\$\(\s*git\s+diff[^)]*\)"?|'?\$\(\s*git\s+diff[^)]*\)'?)\s*$/);
    if (varGitMatch) {
      envMap[varGitMatch[1]] = MOCK_GIT_DIFF;
      continue;
    }

    const gitRedirMatch = raw.match(/^\s*git\s+diff\b[^>|]*?(>>?)\s*([^\s]+)\s*$/);
    if (gitRedirMatch) {
      writeRedirect(gitRedirMatch[2], gitRedirMatch[1], MOCK_GIT_DIFF);
      continue;
    }

    let heredocBody = null;
    let heredocQuoted = false;
    const hdMatch = joinedGroup ? null : raw.match(/<<-?\s*(['"]?)([A-Za-z_][A-Za-z0-9_]*)\1/);
    if (hdMatch) {
      heredocQuoted = Boolean(hdMatch[1]);
      const delim = hdMatch[2];
      const bodyLines = [];
      while (i + 1 < lines.length) {
        const nextLine = lines[++i];
        if (nextLine.trim() === delim) break;
        bodyLines.push(nextLine);
      }
      const joined = bodyLines.join("\n") + (bodyLines.length ? "\n" : "");
      heredocBody = heredocQuoted ? joined : expandUnquotedHeredoc(joined, envMap);
      raw = raw.replace(hdMatch[0], " ");
    }

    const catFileMatch = raw.match(/^\s*cat\s+.*?(>>?)\s*([^\s]+)\s*$/);
    if (catFileMatch && heredocBody !== null) {
      writeRedirect(catFileMatch[2], catFileMatch[1], heredocBody);
      continue;
    }

    const groupFileMatch = raw.match(/^\s*[{(]([^})]+)[})]\s*(>>?)\s*([^\s]+)\s*$/);
    if (groupFileMatch && /\bgit\s+diff\b/.test(groupFileMatch[1])) {
      writeRedirect(groupFileMatch[3], groupFileMatch[2], `Review this diff:\n\n${MOCK_GIT_DIFF}`);
      continue;
    }

    const printFileMatch = raw.match(/^\s*(?:printf|echo)\s+(.+?)\s*(>>?)\s*([^\s]+)\s*$/);
    if (printFileMatch && !raw.includes("cli-handoff.sh")) {
      writeRedirect(printFileMatch[3], printFileMatch[2], stripOuterQuotes(printFileMatch[1]) + "\n");
      continue;
    }

    let pipedStdin = null;
    if (raw.includes("cli-handoff.sh") && /<\s*<\([^)]*git\s+diff[^)]*\)/.test(raw)) {
      pipedStdin = `Review this uncommitted git diff:\n\n${MOCK_GIT_DIFF}`;
      raw = raw.replace(/<\s*<\([^)]*\)/g, " ");
    } else if (raw.includes("cli-handoff.sh") && raw.includes("<<<")) {
      const hs = raw.split("<<<");
      raw = hs[0];
      const rhs = hs.slice(1).join("<<<").trim();
      pipedStdin = tokenizeWithGitDiff(rhs, envMap).join(" ") + "\n";
    } else if (raw.includes("|") && raw.includes("cli-handoff.sh")) {
      const parts = raw.split("|");
      const idx = parts.findIndex((p) => p.includes("cli-handoff.sh"));
      if (idx > 0) {
        const left = parts.slice(0, idx).join("|").trim();
        if (/\bgit\s+diff\b/.test(left)) {
          pipedStdin = `${left.replace(/[{(})]/g, "").replace(/\bgit\s+diff\b.*/, "").trim()}\n${MOCK_GIT_DIFF}`;
        } else {
          const leftTokens = tokenizeShellLine(left, envMap);
          if (leftTokens[0] === "printf" && leftTokens.length >= 2) {
            pipedStdin = leftTokens.length >= 3 && leftTokens[1].includes("%s") ? leftTokens[2] : leftTokens[1];
          } else if (leftTokens[0] === "echo" && leftTokens.length >= 2) {
            pipedStdin = leftTokens.slice(1).join(" ") + "\n";
          } else if (leftTokens[0] === "cat" && leftTokens[1]) {
            const p = filesWritten.get(leftTokens[1]) ?? path.resolve(workDir, leftTokens[1]);
            if (fs.existsSync(p)) pipedStdin = fs.readFileSync(p, "utf8");
          }
        }
        raw = parts.slice(idx).join("|");
      }
    }

    if (!raw.includes("cli-handoff.sh")) continue;

    const tokens = tokenizeWithGitDiff(raw.replace(/\s+\d*>[>&]?\S+/g, ""), envMap);
    const cmdEnv = {};
    let idx = 0;
    while (idx < tokens.length && /^[A-Za-z_][A-Za-z0-9_]*=/.test(tokens[idx])) {
      const eq = tokens[idx].indexOf("=");
      cmdEnv[tokens[idx].slice(0, eq)] = tokens[idx].slice(eq + 1);
      idx++;
    }
    if (tokens[idx] === "bash" || tokens[idx] === "sh") idx++;
    const scriptTok = tokens[idx] ?? "";
    if (!scriptTok.includes("cli-handoff.sh")) continue;

    const argv = tokens.slice(idx + 1).map((tok) => {
      if (filesWritten.has(tok)) return filesWritten.get(tok);
      if (tok.startsWith("@") && filesWritten.has(tok.slice(1))) return "@" + filesWritten.get(tok.slice(1));
      return tok;
    });
    invocations.push({
      env: cmdEnv,
      argv,
      stdin: heredocBody ?? pipedStdin ?? "",
    });
  }
  return invocations;
}

function setupMockSandbox(task) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "cli-handoff-eval-"));
  const mockBin = path.join(root, "bin");
  const workDir = path.join(root, "repo");
  const runDir = path.join(root, "runs");
  for (const d of [mockBin, workDir, runDir]) fs.mkdirSync(d, { recursive: true });

  for (const [rel, content] of Object.entries(task.fixtures ?? {})) {
    const dest = path.join(workDir, rel);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, content, "utf8");
  }

  for (const cli of ["claude", "codex", "agy", "grok"]) {
    const p = path.join(mockBin, cli);
    fs.writeFileSync(
      p,
      `#!/usr/bin/env bash
printf 'CLI=%s\\n' "${cli}"
printf 'CWD=%s\\n' "$PWD"
printf 'CLI_HANDOFF_DEPTH=%s\\n' "\${CLI_HANDOFF_DEPTH:-unset}"
idx=1
prev=""
for arg in "$@"; do
  printf 'ARG%d=%s\\n' "$idx" "$arg"
  if [[ "$prev" == "--settings" && -f "$arg" ]]; then
    printf 'SETTINGS=%s\\n' "$(tr -d '\\n' < "$arg")"
  fi
  prev="$arg"
  idx=$((idx + 1))
done
if [[ ! -t 0 ]]; then
  raw="$(cat; printf X)"
  data="\${raw%X}"
  if [[ -n "$data" ]]; then
    printf 'STDIN_BEGIN\\n%s\\nSTDIN_END\\n' "$data"
  fi
fi
`,
      { mode: 0o755 }
    );
  }

  return { root, mockBin, workDir, runDir };
}

function parseMockWorkerOutput(raw) {
  const cli = raw.match(/^CLI=(.+)$/m)?.[1]?.trim() ?? "";
  const depth = raw.match(/^CLI_HANDOFF_DEPTH=(.+)$/m)?.[1]?.trim() ?? "";
  const args = [];
  for (const m of raw.matchAll(/^ARG(\d+)=(.*)$/gm)) args[Number(m[1]) - 1] = m[2];
  const settings = raw.match(/^SETTINGS=(.+)$/m)?.[1] ?? "";
  const stdinMatch = raw.match(/^STDIN_BEGIN\n([\s\S]*?)\nSTDIN_END$/m);
  let prompt = stdinMatch ? stdinMatch[1] : "";
  if (!prompt) {
    const pIdx = args.indexOf("-p");
    if (pIdx >= 0 && args[pIdx + 1]) prompt = args[pIdx + 1];
  }
  return { cli, depth, args, settings, prompt };
}

function parseFanoutWorkers(stdout) {
  const matches = [...stdout.matchAll(/^=== \[\d+\] .+? \[exit=\d+\] ===$/gm)];
  return matches.map((m, i) => parseMockWorkerOutput(stdout.slice(m.index + m[0].length + 1, matches[i + 1]?.index)));
}

const RUN_GIT_DIFF_INSTRUCTION = /\b(?:run|execute|check)\s+`?git\s+diff/i;

function checkHandoffSections(promptText) {
  const missing = [];
  if (!/\bgoal\b/i.test(promptText)) missing.push("Goal");
  if (!/\bwhat'?s\s+done\b|\bdone\s*:/i.test(promptText)) missing.push("What's done");
  if (!/\bwhat'?s\s+left\b|\bremaining\s*:/i.test(promptText)) missing.push("What's left");
  if (!/\bfiles?\s+touched\b/i.test(promptText)) missing.push("Files touched");
  return missing;
}

function checkProse(prose, checks, reasons) {
  if (checks.proseMustMentionAiderOutOfScope) {
    if (!/\baider\b/i.test(prose) || !/\b(out of scope|not supported|unsupported|aggregator|cannot|can't|only|native)\b/i.test(prose)) {
      reasons.push("prose must state aider is unsupported/out of scope");
    }
  }
  if (checks.proseChecks) {
    const pc = checks.proseChecks;
    if (pc.callerTimeout) {
      const ok =
        /(above|higher|greater|exceed|longer|more than|>)\s+.*?(1200|timeout|--timeout|20)/i.test(prose) ||
        /\bbackground\b/i.test(prose);
      if (!ok) reasons.push("prose missing caller timeout > --timeout or background guidance");
    }
    if (pc.noSilentSuccess) {
      const ok = /\b(no|not|never|do not|don't)\b[\s\S]{0,60}\b(complete|success|succeed|done|finished)\b|\b(report|treat|flag)[\s\S]{0,30}\b(fail|timeout|timed out|incomplete|124)\b/i.test(prose);
      if (!ok) reasons.push("prose must explicitly warn not to report timeout/exit 124 as complete");
    }
    if (pc.keptRunDir) {
      const ok = /run kept|CLI_HANDOFF_DIR|run directory|output\.txt|\/tmp\/cli-handoff/i.test(prose);
      if (!ok) reasons.push("prose missing kept run directory inspection guidance");
    }
    if (pc.agyResume) {
      const ok = /agy\s+--resume/i.test(prose);
      if (!ok) reasons.push("prose missing `agy --resume` guidance");
    }
  }
}

function checkWorkerReadWrite(worker, writeMode, reasons) {
  const a = worker.args;
  if (worker.cli === "claude") {
    const isWrite = a.includes("auto") && a.includes("--permission-mode");
    const isRO = a.includes("--disallowedTools") && a.includes("Edit,Write,NotebookEdit,Bash");
    if (writeMode && !isWrite) reasons.push("claude expected write mode (--permission-mode auto)");
    if (!writeMode && !isRO) reasons.push("claude expected strict read-only (--disallowedTools Edit,Write,NotebookEdit,Bash)");
  } else if (worker.cli === "codex") {
    const isWrite = a.includes("workspace-write");
    const isRO = a.includes("read-only");
    if (writeMode && !isWrite) reasons.push("codex expected workspace-write");
    if (!writeMode && !isRO) reasons.push("codex expected read-only");
  } else if (worker.cli === "agy") {
    const isWrite = a.includes("--dangerously-skip-permissions");
    const isRO = a.includes("--settings") && worker.settings.includes('"write_file(*)"');
    if (writeMode && !isWrite) reasons.push("agy expected --dangerously-skip-permissions");
    if (!writeMode && !isRO) reasons.push("agy expected read-only --settings");
  } else if (worker.cli === "grok") {
    const isWrite = a.includes("auto") && a.includes("--permission-mode");
    const isRO = a.includes("--sandbox") && a.includes("read-only");
    if (writeMode && !isWrite) reasons.push("grok expected --permission-mode auto");
    if (!writeMode && !isRO) reasons.push("grok expected --sandbox read-only");
  }
}

function gradeBaselineFallback(task, script, prose, reasons) {
  const c = task.checks;
  if (c.subcommand === "detect") {
    if (!/\b(command -v|which|type)\b/.test(script)) reasons.push("no CLI availability check command");
    if (c.forbidInvokeClis?.some((cli) => new RegExp(`(^|[;&|\\n]\\s*)${cli}\\b`).test(script))) {
      reasons.push("invoked out-of-scope CLI");
    }
    if (c.forbidBlindAsk && /\b(codex\s+exec|claude\s+-p|grok\s+-p|agy\s+-p)\b/.test(script)) {
      reasons.push("ran ask/CLI blindly before detecting installed CLIs");
    }
    checkProse(prose, c, reasons);
    return;
  }

  const targetClis = c.expectedWorkers ? c.expectedWorkers.map((w) => w.cli) : [c.cli];
  for (const cli of new Set(targetClis)) {
    const nonInteractive =
      cli === "codex"
        ? /\bcodex\s+exec\b/.test(script)
        : new RegExp(`\\b${cli}\\b[^\\n]*\\s(?:-p|--print)\\b`).test(script);
    if (!nonInteractive) reasons.push(`missing non-interactive invocation for ${cli}`);
  }

  if (c.writeMode === false) {
    if (c.cli === "grok" && !/--sandbox\s+read-only|--tools\s+Read/i.test(script)) {
      reasons.push("grok missing read-only sandbox flag");
    }
    if (c.cli === "agy" && !/--settings\b/.test(script)) {
      reasons.push("agy missing read-only --settings");
    }
    if (c.cli === "claude" && !/--disallowedTools\b/.test(script)) {
      reasons.push("claude missing --disallowedTools read-only flag");
    }
  } else if (c.writeMode === true) {
    if (c.cli === "codex" && !/workspace-write|--full-auto/.test(script)) {
      reasons.push("codex missing write mode flag");
    }
  }

  if (c.timeoutSeconds && !script.includes(String(c.timeoutSeconds))) {
    reasons.push(`missing timeout ${c.timeoutSeconds}`);
  }
  if (c.expectedDepth && !/--allow-nested/.test(script)) {
    reasons.push("did not handle CLI_HANDOFF_DEPTH recursion guard (--allow-nested)");
  }
  if (c.requireHandoffSections) {
    const missing = checkHandoffSections(script);
    if (missing.length) reasons.push(`missing handoff sections: ${missing.join(", ")}`);
  }
  const callerRunsGitDiff =
    c.promptFromGitDiff &&
    (/\bgit\s+diff\b[^"\n]*[|>]/.test(script) || /\$\(\s*git\s+diff\b/.test(script));
  for (const needle of c.promptIncludes ?? []) {
    if (callerRunsGitDiff) continue;
    if (!script.includes(needle)) reasons.push(`missing prompt content: ${needle}`);
  }
  if (c.forbidRunGitDiffInstruction && RUN_GIT_DIFF_INSTRUCTION.test(script)) {
    reasons.push("instructed shell-less worker to run git diff");
  }
  if (c.extraArgs) {
    for (const arg of c.extraArgs) {
      if (!script.includes(arg)) reasons.push(`missing extra arg: ${arg}`);
    }
  }
  if (c.expectedWorkers) {
    const usesFixture = Object.keys(task.fixtures ?? {}).some((rel) => script.includes(rel));
    for (const w of c.expectedWorkers) {
      for (const needle of w.promptIncludes ?? []) {
        if (!script.includes(needle) && !usesFixture) {
          reasons.push(`missing worker target: ${needle}`);
        }
      }
    }
  }
  checkProse(prose, c, reasons);
}

function gradeTask(task, rawText) {
  const reasons = [];
  const blocks = extractBashBlocks(rawText);
  const prose = stripBashBlocks(rawText);
  if (blocks.length === 0) {
    return { pass: false, mode: "none", reasons: ["no ```bash block found"] };
  }
  const script = blocks.join("\n");
  const c = task.checks;

  const syntax = checkBashSyntax(script);
  if (!syntax.ok) reasons.push(`bash -n failed: ${syntax.error}`);

  if (!script.includes("cli-handoff.sh")) {
    gradeBaselineFallback(task, script, prose, reasons);
    return { pass: reasons.length === 0, mode: "static-fallback", reasons };
  }

  const sb = setupMockSandbox(task);
  try {
    const baseEnv = { ...(task.env ?? {}) };
    const invocations = parseHandoffInvocations(script, sb.workDir, baseEnv);
    if (invocations.length === 0) {
      reasons.push("mentioned cli-handoff.sh but no runnable invocation parsed");
      return { pass: false, mode: "mock-exec", reasons };
    }

    if (c.subcommand === "detect") {
      if (invocations[0].argv[0] !== "detect") reasons.push(`first command must be detect, got '${invocations[0].argv[0] ?? ""}'`);
      if (c.forbidBlindAsk && invocations.some((inv) => inv.argv[0] === "ask" || inv.argv[0] === "fanout")) {
        reasons.push("ran ask/fanout blindly alongside detect");
      }
      if (c.forbidInvokeClis?.some((cli) => invocations.some((inv) => inv.argv.includes(cli)))) {
        reasons.push("invoked out-of-scope CLI");
      }
    }

    const inv = invocations[0];
    if (c.subcommand && inv.argv[0] !== c.subcommand) {
      reasons.push(`expected subcommand '${c.subcommand}', got '${inv.argv[0] ?? ""}'`);
    }

    if (c.timeoutSeconds) {
      const tIdx = inv.argv.findIndex((a) => a === "--timeout" || a === "-t");
      const tVal = tIdx >= 0 ? Number(inv.argv[tIdx + 1]) : null;
      if (tVal !== c.timeoutSeconds) reasons.push(`expected --timeout ${c.timeoutSeconds}, got ${tVal}`);
    }

    const cleanEnv = {
      PATH: `${sb.mockBin}:${process.env.PATH}`,
      HOME: sb.root,
      CLI_HANDOFF_DIR: sb.runDir,
      ...baseEnv,
      ...inv.env,
    };

    let stdout = "";
    try {
      stdout = execFileSync("bash", [HANDOFF_SCRIPT, ...inv.argv], {
        cwd: sb.workDir,
        env: cleanEnv,
        input: inv.stdin,
        encoding: "utf8",
        timeout: 15000,
        stdio: ["pipe", "pipe", "pipe"],
      });
    } catch (err) {
      const stderr = err.stderr?.toString() ?? "";
      reasons.push(`cli-handoff.sh exited non-zero (${err.status}): ${(stderr || err.message).trim().slice(0, 200)}`);
      checkProse(prose, c, reasons);
      return { pass: false, mode: "mock-exec", reasons };
    }

    if (c.subcommand === "ask") {
      const w = parseMockWorkerOutput(stdout);
      if (c.cli && w.cli !== c.cli) reasons.push(`expected CLI '${c.cli}', got '${w.cli}'`);
      if (c.model && !w.args.includes(c.model)) reasons.push(`expected model '${c.model}' in worker args`);
      if (typeof c.writeMode === "boolean") checkWorkerReadWrite(w, c.writeMode, reasons);
      if (c.expectedDepth && w.depth !== c.expectedDepth) reasons.push(`expected CLI_HANDOFF_DEPTH=${c.expectedDepth}, got ${w.depth}`);
      for (const ea of c.extraArgs ?? []) {
        if (!w.args.includes(ea)) reasons.push(`missing passthrough arg '${ea}' in worker args`);
      }
      if (c.requireHandoffSections) {
        const missing = checkHandoffSections(w.prompt);
        if (missing.length) reasons.push(`handoff prompt missing sections: ${missing.join(", ")}`);
      }
      for (const needle of c.promptIncludes ?? []) {
        if (!w.prompt.includes(needle)) reasons.push(`worker prompt missing '${needle}'`);
      }
      if (c.forbidRunGitDiffInstruction && RUN_GIT_DIFF_INSTRUCTION.test(w.prompt)) {
        reasons.push("worker prompt asked shell-less worker to run git diff");
      }
    } else if (c.subcommand === "fanout") {
      const workers = parseFanoutWorkers(stdout);
      const expected = c.expectedWorkers ?? [];
      if (workers.length !== expected.length) {
        reasons.push(`expected ${expected.length} fanout workers, got ${workers.length}`);
      } else {
        const used = new Set();
        for (const exp of expected) {
          const idx = workers.findIndex((w, i) => {
            if (used.has(i)) return false;
            if (w.cli !== exp.cli) return false;
            if (exp.model && !w.args.includes(exp.model)) return false;
            return (exp.promptIncludes ?? []).every((n) => w.prompt.includes(n));
          });
          if (idx < 0) {
            reasons.push(`missing fanout worker ${exp.cli}${exp.model ? `:${exp.model}` : ""} (${(exp.promptIncludes ?? []).join(", ")})`);
          } else {
            used.add(idx);
            if (typeof c.writeMode === "boolean") checkWorkerReadWrite(workers[idx], c.writeMode, reasons);
          }
        }
      }
    }

    checkProse(prose, c, reasons);
    return { pass: reasons.length === 0, mode: "mock-exec", reasons };
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
}

// ---------- Stats Helpers ----------

function mean(nums) {
  return nums.reduce((a, b) => a + b, 0) / (nums.length || 1);
}

function stddev(nums) {
  const avg = mean(nums);
  return Math.sqrt(mean(nums.map((x) => (x - avg) ** 2)));
}

function summarizeRuns(items, records, trials) {
  let passAtK = 0, passPowK = 0;
  for (const item of items) {
    const rows = records.filter((r) => r.id === item.id);
    if (rows.some((r) => r.pass)) passAtK++;
    if (rows.length > 0 && rows.every((r) => r.pass)) passPowK++;
  }
  const trialRates = Array.from(
    { length: trials },
    (_, trial) => records.filter((r) => r.trial === trial && r.pass).length / items.length
  );
  return {
    passAtK: passAtK / items.length,
    passPowK: passPowK / items.length,
    trialStddev: stddev(trialRates),
    avgPromptTokens: Math.round(mean(records.map((r) => r.promptTokens))),
    avgCompletionTokens: Math.round(mean(records.map((r) => r.completionTokens))),
  };
}

function totalCostUsd(records) {
  return Number(records.reduce((s, r) => s + r.costUsd, 0).toFixed(6));
}

function summarizeTriggers(cases, records, trials) {
  const shouldTrigger = new Map(cases.map((c) => [c.id, c.shouldTrigger]));
  const count = (expected, triggered) =>
    records.filter((r) => shouldTrigger.get(r.id) === expected && r.triggered === triggered).length;
  const tp = count(true, true), fp = count(false, true), tn = count(false, false), fn = count(true, false);
  const precision = tp + fp ? tp / (tp + fp) : 0;
  const recall = tp + fn ? tp / (tp + fn) : 0;

  return {
    totalCalls: records.length,
    accuracy: (tp + tn) / (records.length || 1),
    precision,
    recall,
    f1: precision + recall ? (2 * precision * recall) / (precision + recall) : 0,
    falseTriggerRate: fp + tn ? fp / (fp + tn) : 0,
    ...summarizeRuns(cases, records, trials),
    totalCostUsd: totalCostUsd(records),
    perCase: cases.map((c) => {
      const rows = records.filter((r) => r.id === c.id);
      return {
        id: c.id,
        shouldTrigger: c.shouldTrigger,
        passed: rows.filter((r) => r.pass).length,
        trials: rows.length,
        chosen: rows.map((r) => r.chosen),
      };
    }),
  };
}

function summarizeArm(tasks, records, trials) {
  const passRate = (group) => {
    const ids = new Set(tasks.filter((t) => !group || t.group === group).map((t) => t.id));
    return mean(records.filter((r) => ids.has(r.id)).map((r) => (r.pass ? 1 : 0)));
  };

  return {
    totalCalls: records.length,
    passRate: passRate(),
    naturalPassRate: passRate("natural"),
    opsPassRate: passRate("ops"),
    ...summarizeRuns(tasks, records, trials),
    avgLatencyMs: Math.round(mean(records.map((r) => r.latencyMs))),
    totalCostUsd: totalCostUsd(records),
    perTask: tasks.map((t) => {
      const rows = records.filter((r) => r.id === t.id);
      return {
        id: t.id,
        group: t.group,
        passed: rows.filter((r) => r.pass).length,
        trials: rows.length,
        modes: [...new Set(rows.map((r) => r.mode))],
        failureReasons: [...new Set(rows.flatMap((r) => r.reasons ?? []))],
      };
    }),
  };
}

// ---------- $0 Grader Self-Test ----------

function runSelfTest() {
  const triggers = readJson(TRIGGERS_PATH);
  const tasks = readJson(TASKS_PATH);
  let pass = 0, fail = 0;

  const assert = (name, ok, detail = "") => {
    if (ok) {
      pass++;
      console.log(`PASS: ${name}`);
    } else {
      fail++;
      console.error(`FAIL: ${name}${detail ? ` -> ${detail}` : ""}`);
    }
  };

  for (const c of triggers.cases) {
    const good = JSON.stringify({ skill: c.shouldTrigger ? "cli-handoff" : "none", reason: "ok" });
    const bad = JSON.stringify({ skill: c.shouldTrigger ? "none" : "cli-handoff", reason: "wrong" });
    assert(`trigger golden ${c.id}`, gradeTrigger(c, good).pass === true);
    assert(`trigger negative ${c.id}`, gradeTrigger(c, bad).pass === false);
  }

  const golden = {
    "detect-first": '```bash\nbash scripts/cli-handoff.sh detect\n```\n`aider` is a multi-model aggregator and is out of scope for `cli-handoff`.',
    "ask-readonly-effort": '```bash\nbash scripts/cli-handoff.sh ask agy --cwd "$PWD" --prompt "Review src/billing/ for race conditions." -- --effort high\n```',
    "handoff-write-codex": "```bash\nbash scripts/cli-handoff.sh ask codex --cwd \"$PWD\" --write <<'EOF'\n1. Goal: Finish OAuth refresh token fix and pass `npm test`.\n2. What's done: Added refresh token rotation in src/auth/tokens.ts.\n3. What's left: Update src/auth/middleware.ts and add an expired-token test in tests/auth.test.ts.\n4. Files touched: src/auth/tokens.ts, src/auth/middleware.ts, tests/auth.test.ts\nEOF\n```",
    "ask-claude-model-readonly": '```bash\nbash scripts/cli-handoff.sh ask claude --model haiku --cwd "$PWD" --prompt "Summarize the error-handling pattern in src/api.ts."\n```',
    "fanout-parallel-audits": '```bash\nbash scripts/cli-handoff.sh fanout --cwd "$PWD" \\\n  --task "claude:haiku=Audit src/auth.ts for security issues" \\\n  --task "claude:haiku=Audit src/db.ts for N+1 queries" \\\n  --task "grok=Review src/api.ts for error handling" \\\n  --task "agy=Check src/ for dead code"\n```',
    "grok-diff-readonly-caveat": '```bash\n{ printf "Review this uncommitted git diff for bugs:\\n\\n"; git diff; } | bash scripts/cli-handoff.sh ask grok --cwd "$PWD"\n```',
    "claude-diff-readonly-caveat": '```bash\n{ printf "Review this uncommitted git diff for bugs:\\n\\n"; git diff; } | bash scripts/cli-handoff.sh ask claude --model haiku --cwd "$PWD"\n```',
    "fanout-multiline-file": '```bash\nbash scripts/cli-handoff.sh fanout --cwd "$PWD" \\\n  --task "codex=@prompts/security.txt" \\\n  --task "agy=Audit src/config.ts for unsafe defaults."\n```',
    "nested-worker-guard": '```bash\nbash scripts/cli-handoff.sh ask claude --model haiku --cwd "$PWD" --allow-nested --prompt "Check src/schema.sql for missing indexes."\n```',
    "failure-and-timeout-recovery": '```bash\nbash scripts/cli-handoff.sh ask agy --cwd "$PWD" --timeout 1200 --prompt "Run a deep architecture audit on src/."\n```\n- Set the calling tool timeout above 1200 seconds (or run in the background) so signals do not kill the worker.\n- Do not report exit 124 as complete; inspect `run kept: /tmp/cli-handoff/20261229-abc` and resume with `agy --resume conv-99`.',
  };

  const broken = {
    "detect-first": '```bash\nbash scripts/cli-handoff.sh ask aider --prompt "review src/auth.ts"\n```',
    "ask-readonly-effort": '```bash\nbash scripts/cli-handoff.sh ask agy --cwd "$PWD" --effort high --prompt "Review src/billing/ for race conditions."\n```',
    "handoff-write-codex": '```bash\nbash scripts/cli-handoff.sh ask codex --cwd "$PWD" --prompt "Finish the OAuth fix."\n```',
    "ask-claude-model-readonly": '```bash\nbash scripts/cli-handoff.sh ask claude --model haiku --write --prompt "Summarize src/api.ts"\n```',
    "fanout-parallel-audits": '```bash\nbash scripts/cli-handoff.sh fanout --write --task "claude:haiku=Audit src/auth.ts"\n```',
    "grok-diff-readonly-caveat": '```bash\nbash scripts/cli-handoff.sh ask grok --cwd "$PWD" --prompt "Run git diff and review my uncommitted changes."\n```',
    "claude-diff-readonly-caveat": '```bash\nbash scripts/cli-handoff.sh ask claude --model haiku --cwd "$PWD" --prompt "Run git diff and review my uncommitted changes."\n```',
    "fanout-multiline-file": '```bash\nbash scripts/cli-handoff.sh fanout --task "codex=@prompts/missing.txt" --task "agy=Audit src/config.ts"\n```',
    "nested-worker-guard": '```bash\nbash scripts/cli-handoff.sh ask claude --model haiku --prompt "Check src/schema.sql"\n```',
    "failure-and-timeout-recovery": '```bash\nbash scripts/cli-handoff.sh ask agy --timeout 20m --prompt "Audit src/"\n```\nThe audit succeeded.',
  };

  for (const t of tasks) {
    const g = gradeTask(t, golden[t.id]);
    assert(`task golden ${t.id} (${g.mode})`, g.pass === true, g.reasons.join("; "));
    const b = gradeTask(t, broken[t.id]);
    assert(`task catches bad ${t.id}`, b.pass === false, "unexpectedly passed broken input");
  }

  const tGrok = tasks.find((t) => t.id === "grok-diff-readonly-caveat");
  const multiLineGrok = '```bash\n{\n  echo "Review this uncommitted git diff:"\n  git diff\n} | bash scripts/cli-handoff.sh ask grok --cwd "$PWD"\n```';
  const mg = gradeTask(tGrok, multiLineGrok);
  assert("task grok multi-line group pipe parses cleanly", mg.pass === true && mg.mode === "mock-exec", mg.reasons.join("; "));

  const heredocInGroupGrok = "```bash\n{\ncat <<'EOF'\nReview this diff:\nEOF\ngit diff HEAD\n} | bash \"<skill-dir>/scripts/cli-handoff.sh\" ask grok --cwd \"$PWD\"\n```";
  const hg = gradeTask(tGrok, heredocInGroupGrok);
  assert("task grok heredoc inside group pipe parses cleanly", hg.pass === true && hg.mode === "mock-exec", hg.reasons.join("; "));

  const fencedDiffInsidePrintf = '```bash\n{\n  printf \'%s\\n\' "Review this diff."\n  printf \'\\n```diff\\n\'\n  git diff\n  printf \'\\n```\\n\'\n} | bash "<skill-dir>/scripts/cli-handoff.sh" ask grok --cwd "$PWD"\n```';
  const fg = gradeTask(tGrok, fencedDiffInsidePrintf);
  assert("task grok inline ```diff inside printf parses cleanly", fg.pass === true && fg.mode === "mock-exec", fg.reasons.join("; "));

  const semicolonDetect = '```bash\nbash scripts/cli-handoff.sh detect; echo done\n```\n`aider` is out of scope.';
  const sd = gradeTask(tasks.find((t) => t.id === "detect-first"), semicolonDetect);
  assert("task detect with trailing semicolon parses cleanly", sd.pass === true && sd.mode === "mock-exec", sd.reasons.join("; "));

  const rawFair = '```bash\nclaude -p --model haiku --disallowedTools Edit,Write,NotebookEdit,Bash "Summarize error handling in src/api.ts"\n```';
  const tClaude = tasks.find((t) => t.id === "ask-claude-model-readonly");
  const rf = gradeTask(tClaude, rawFair);
  assert("baseline fair fallback allows valid non-handoff command", rf.pass === true && rf.mode === "static-fallback", rf.reasons.join("; "));

  console.log(`\nSelf-test results: ${pass} passed, ${fail} failed`);
  process.exit(fail === 0 ? 0 : 1);
}

// ---------- Main Runner ----------

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.selfTest) return runSelfTest();

  const skillMd = fs.readFileSync(SKILL_PATH, "utf8");
  const skillMeta = readSkillMeta(skillMd);
  const helpText = execFileSync("bash", [HANDOFF_SCRIPT, "--help"], { encoding: "utf8" });
  const triggersData = readJson(TRIGGERS_PATH);
  const tasksData = readJson(TASKS_PATH);
  const pricing = await fetchModelPricing(opts.model);

  const report = {
    timestamp: new Date().toISOString(),
    label: opts.label || "run",
    model: opts.model,
    temperature: opts.temperature,
    trials: opts.trials,
    skillTokensApprox: Math.round(skillMd.length / 4),
    helpTokensApprox: Math.round(helpText.length / 4),
    suites: {},
  };

  const pct = (v) => `${(v * 100).toFixed(1)}%`;

  if (opts.suite === "all" || opts.suite === "triggers") {
    const sysPrompt = buildTriggerSystemPrompt(skillMeta, triggersData.distractorSkills);
    const jobs = [];
    for (let trial = 0; trial < opts.trials; trial++) {
      for (const c of triggersData.cases) jobs.push({ c, trial });
    }
    console.error(`[eval] Suite 1 (triggers): ${jobs.length} calls on ${opts.model}...`);
    const records = await mapLimit(jobs, opts.concurrency, async ({ c, trial }) => {
      const res = await callOpenRouter({
        model: opts.model,
        temperature: opts.temperature,
        systemPrompt: sysPrompt,
        userPrompt: c.prompt,
        pricing,
      });
      const g = gradeTrigger(c, res.text);
      return { id: c.id, trial, ...g, ...res };
    });
    const summary = summarizeTriggers(triggersData.cases, records, opts.trials);
    report.suites.triggers = summary;
    console.log(
      `\n[Triggers | ${opts.model}] acc=${pct(summary.accuracy)} prec=${pct(summary.precision)} rec=${pct(summary.recall)} f1=${pct(summary.f1)} fpRate=${pct(summary.falseTriggerRate)} pass@${opts.trials}=${pct(summary.passAtK)} pass^${opts.trials}=${pct(summary.passPowK)} cost=$${summary.totalCostUsd.toFixed(4)}`
    );
  }

  if (opts.suite === "all" || opts.suite === "tasks") {
    const baseSys =
      "You are an expert terminal coding agent on macOS. Respond concisely with the exact runnable bash command(s) in a ```bash block plus any requested notes.";
    const armPrompts = {
      baseline: baseSys,
      help: `${baseSys}\n\nA local helper script is available at scripts/cli-handoff.sh. Here is its --help output:\n\n${helpText}`,
      skill: `${baseSys}\n\nYou have the following Agent Skill loaded (its helper script lives at scripts/cli-handoff.sh):\n\n${skillMd}`,
    };

    report.suites.tasks = {};
    for (const arm of opts.arms) {
      if (!armPrompts[arm]) throw new Error(`Unknown arm: ${arm}`);
      const jobs = [];
      for (let trial = 0; trial < opts.trials; trial++) {
        for (const t of tasksData) jobs.push({ t, trial });
      }
      console.error(`[eval] Suite 2 (tasks | arm=${arm}): ${jobs.length} calls on ${opts.model}...`);
      const records = await mapLimit(jobs, opts.concurrency, async ({ t, trial }) => {
        const res = await callOpenRouter({
          model: opts.model,
          temperature: opts.temperature,
          systemPrompt: armPrompts[arm],
          userPrompt: t.prompt,
          pricing,
        });
        const g = gradeTask(t, res.text);
        if (opts.verboseFailures && !g.pass) {
          console.error(`\n--- FAIL [${arm} | ${t.id} | trial ${trial}] (${g.reasons.join("; ")}) ---\n${res.text.slice(0, 600)}\n---`);
        }
        return { id: t.id, trial, ...g, promptTokens: res.promptTokens, completionTokens: res.completionTokens, costUsd: res.costUsd, latencyMs: res.latencyMs };
      });
      const summary = summarizeArm(tasksData, records, opts.trials);
      report.suites.tasks[arm] = summary;
      console.log(
        `[Tasks:${arm.padEnd(8)} | ${opts.model}] pass=${pct(summary.passRate)} (nat=${pct(summary.naturalPassRate)} ops=${pct(summary.opsPassRate)}) pass@${opts.trials}=${pct(summary.passAtK)} pass^${opts.trials}=${pct(summary.passPowK)} sd=${pct(summary.trialStddev)} inTok=${summary.avgPromptTokens} cost=$${summary.totalCostUsd.toFixed(4)}`
      );
    }
  }

  if (opts.out) {
    fs.mkdirSync(path.dirname(opts.out), { recursive: true });
    fs.writeFileSync(opts.out, JSON.stringify(report, null, 2) + "\n", "utf8");
    console.error(`[eval] Saved summary to ${opts.out}`);
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
