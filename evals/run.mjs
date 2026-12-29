#!/usr/bin/env node
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const HANDOFF_SCRIPT = path.join(ROOT, "scripts/cli-handoff.sh");
const SKILL_PATH = path.join(ROOT, "SKILL.md");
const TASKS_PATH = path.join(ROOT, "evals/tasks.json");
const MAX_API_ATTEMPTS = 4;
const SUPPORTED_CLIS = ["claude", "codex", "agy", "grok"];
const MOCK_GIT_DIFF =
  [
    "--- a/src/auth/token.ts",
    "+++ b/src/auth/token.ts",
    "@@ -12,2 +12,3 @@",
    "-  const header = `Bearer ${token}`;",
    '+  const raw = "$AUTH_TOKEN";',
    "+  const header = `Bearer ${raw}`;",
  ].join("\n") + "\n";

const RUN_GIT_DIFF_INSTRUCTION = /\b(?:run|execute|check)\s+`?git\s+diff/i;
const BASH_FENCE = /^```(?:bash|sh|shell|zsh)?[ \t]*\r?\n([\s\S]*?)^```[ \t]*$/gim;

function readJson(file) {
  return JSON.parse(fs.readFileSync(file, "utf8"));
}

function parseArgs(argv) {
  const opts = {
    selfTest: false,
    verboseFailures: false,
    model: "anthropic/claude-haiku-5.5",
    arms: ["without-skill", "with-skill"],
    trials: 3,
    temperature: 0.7,
    concurrency: 5,
    maxTokens: 2500,
    out: "",
    label: "",
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--self-test") opts.selfTest = true;
    else if (a === "--verbose-failures") opts.verboseFailures = true;
    else if (a === "--model") opts.model = argv[++i];
    else if (a === "--arms") opts.arms = argv[++i].split(",").filter(Boolean);
    else if (a === "--trials") opts.trials = Number(argv[++i]);
    else if (a === "--temperature") opts.temperature = Number(argv[++i]);
    else if (a === "--concurrency") opts.concurrency = Number(argv[++i]);
    else if (a === "--max-tokens") opts.maxTokens = Number(argv[++i]);
    else if (a === "--out") opts.out = argv[++i];
    else if (a === "--label") opts.label = argv[++i];
    else if (a === "-h" || a === "--help") {
      console.log(
        "Usage: node evals/run.mjs [--self-test] [--verbose-failures] [--model <id>] [--arms without-skill,with-skill] [--trials 3] [--temperature 0.7] [--concurrency 5] [--max-tokens 2500] [--out <file>] [--label <tag>]"
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown option: ${a}`);
    }
  }
  return opts;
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

async function callOpenRouter({ model, temperature, maxTokens, systemPrompt, userPrompt, pricing }) {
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
          max_tokens: maxTokens,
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
      const finishReason = data.choices?.[0]?.finish_reason ?? "";
      const promptTokens = Number(data.usage?.prompt_tokens ?? 0);
      const completionTokens = Number(data.usage?.completion_tokens ?? 0);
      const rawCost = data.usage?.cost;
      const costUsd =
        typeof rawCost === "number"
          ? rawCost
          : pricing
            ? promptTokens * pricing.prompt + completionTokens * pricing.completion
            : 0;
      return { text, finishReason, promptTokens, completionTokens, costUsd, latencyMs: Date.now() - start };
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

// ---------- Bash Parsing ----------

function extractBashBlocks(text) {
  return [...text.matchAll(BASH_FENCE)].map((m) => m[1].trim()).filter(Boolean);
}

function checkBashSyntax(script) {
  try {
    execFileSync("bash", ["-n"], { input: script, stdio: ["pipe", "pipe", "pipe"] });
    return { ok: true };
  } catch (err) {
    return { ok: false, error: (err.stderr?.toString() || err.message).trim() };
  }
}

function updateQuoteState(line, state) {
  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (state.quote === "'") {
      if (ch === "'") state.quote = null;
      continue;
    }
    if (state.quote === '"') {
      if (ch === "\\" && i + 1 < line.length) i++;
      else if (ch === '"') state.quote = null;
      continue;
    }
    if (ch === "\\") {
      i++;
      continue;
    }
    if (ch === "#" && (i === 0 || /\s/.test(line[i - 1]))) break;
    if (ch === "'" || ch === '"') state.quote = ch;
    else if (ch === "(") state.parenDepth++;
    else if (ch === ")" && state.parenDepth > 0) state.parenDepth--;
  }
}

function splitTopLevelControl(str) {
  const parts = [];
  let cur = "";
  let quote = null;
  let paren = 0;
  let brace = 0;
  for (let i = 0; i < str.length; i++) {
    const ch = str[i];
    if (quote === "'") {
      if (ch === "'") quote = null;
      cur += ch;
      continue;
    }
    if (quote === '"') {
      if (ch === "\\" && i + 1 < str.length) {
        cur += ch + str[++i];
        continue;
      }
      if (ch === '"') quote = null;
      cur += ch;
      continue;
    }
    if (ch === "\\") {
      cur += ch + (str[++i] ?? "");
      continue;
    }
    if (ch === "'" || ch === '"') quote = ch;
    else if (ch === "(") paren++;
    else if (ch === ")" && paren > 0) paren--;
    else if (ch === "{" && (i === 0 || /\s/.test(str[i - 1])) && /\s/.test(str[i + 1] ?? "")) brace++;
    else if (ch === "}" && brace > 0) brace--;
    else if (paren === 0 && brace === 0 && (ch === ";" || (ch === "&" && str[i + 1] === "&") || (ch === "|" && str[i + 1] === "|"))) {
      if (cur.trim()) parts.push(cur);
      cur = "";
      if (ch === "&" || ch === "|") i++;
      continue;
    }
    cur += ch;
  }
  if (cur.trim()) parts.push(cur);
  return parts;
}

function joinLogicalLines(script) {
  const rawLines = script.split(/\r?\n/);
  const out = [];
  for (let i = 0; i < rawLines.length; i++) {
    let cur = rawLines[i];
    const trimmed = cur.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;

    // Skip standalone subshell wrapper lines so lines inside keep normal continuation/heredoc parsing
    if (trimmed === "(" || trimmed === ")") continue;

    const isGroupOpen =
      trimmed === "{" || (/^\{\s*[^}]*$/.test(trimmed) && !trimmed.includes("cli-handoff.sh"));

    if (isGroupOpen) {
      const parts = [cur];
      while (i + 1 < rawLines.length) {
        const nextLine = rawLines[++i];
        parts.push(nextLine);
        if (nextLine.trim().startsWith("}")) break;
      }
      cur = parts.map((p) => p.trim()).join("; ");
      while (cur.trimEnd().endsWith("\\") && i + 1 < rawLines.length) {
        cur = cur.trimEnd().slice(0, -1) + " " + rawLines[++i].trimStart();
      }
      out.push({ text: cur, joinedGroup: true, heredocBody: null });
      continue;
    }

    let heredocBody = null;
    const state = { quote: null, parenDepth: 0 };
    updateQuoteState(cur, state);

    while (i + 1 < rawLines.length) {
      const cont = cur.trimEnd().endsWith("\\") && state.quote !== "'";
      if (cont) {
        const nextLine = rawLines[++i];
        cur = cur.trimEnd().slice(0, -1) + " " + nextLine.trimStart();
        updateQuoteState(nextLine, state);
        continue;
      }
      if (state.quote !== null || state.parenDepth > 0) {
        const nextLine = rawLines[++i];
        cur += "\n" + nextLine;
        updateQuoteState(nextLine, state);
        continue;
      }
      break;
    }

    // Consume heredoc body immediately following the logical line (only if not inside a group).
    const hdMatch = cur.match(/<<-?\s*(['"]?)([A-Za-z_][A-Za-z0-9_]*)\1/);
    if (hdMatch && !cur.includes("<<<")) {
      const quoted = Boolean(hdMatch[1]);
      const delim = hdMatch[2];
      const bodyLines = [];
      while (i + 1 < rawLines.length) {
        const nextLine = rawLines[++i];
        if (nextLine.trim() === delim) break;
        bodyLines.push(nextLine);
      }
      heredocBody = {
        delim,
        quoted,
        raw: bodyLines.join("\n") + (bodyLines.length ? "\n" : ""),
        token: hdMatch[0],
      };
    }

    out.push({ text: cur, joinedGroup: false, heredocBody });
  }
  return out;
}

function expandKnownSubstitutions(text, envMap, fileContents) {
  const placeholder = "__MOCK_GIT_DIFF__";
  let s = text;
  // $(cat file)
  s = s.replace(/\$\(\s*cat\s+["']?([^"')]+)["']?\s*\)/g, (_, fp) => fileContents.get(fp) ?? "");
  // $(printf ...; git diff ...) or $(echo ...; git diff ...)
  s = s.replace(/\$\(\s*(?:printf|echo)[^)]*\bgit\s+diff[^)]*\)/g, (m) => {
    const label = m.replace(/\$\(\s*(?:printf|echo)\s+/, "").replace(/;?\s*git\s+diff[^)]*\)/, "");
    return label.replace(/['"]/g, "") + "\n" + placeholder;
  });
  // $(git diff ...)
  s = s.replace(/\$\(\s*git\s+diff[^)]*\)/g, placeholder);
  // $VAR / ${VAR}
  s = s.replace(/\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))/g, (match, a, b) => {
    const key = a || b;
    return Object.prototype.hasOwnProperty.call(envMap, key) ? envMap[key] : match;
  });
  return s.replaceAll(placeholder, MOCK_GIT_DIFF);
}

function tokenizeShell(input, envMap, fileContents) {
  const tokens = [];
  let cur = "";
  let quote = null;
  let inTok = false;
  const flush = () => {
    if (inTok) tokens.push(cur);
    cur = "";
    inTok = false;
  };
  const expandCmdSub = (i) => {
    // Find matching ')'
    let depth = 1;
    let j = i + 2;
    let subQuote = null;
    while (j < input.length && depth > 0) {
      const c = input[j];
      if (subQuote === "'") {
        if (c === "'") subQuote = null;
      } else if (subQuote === '"') {
        if (c === "\\" && j + 1 < input.length) j++;
        else if (c === '"') subQuote = null;
      } else if (c === "'" || c === '"') {
        subQuote = c;
      } else if (c === "(") {
        depth++;
      } else if (c === ")") {
        depth--;
      }
      j++;
    }
    const rawSub = input.slice(i, j);
    cur += expandKnownSubstitutions(rawSub, envMap, fileContents);
    return j - 1;
  };
  const expandVar = (i) => {
    const m = input.slice(i).match(/^\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))/);
    if (!m) {
      cur += "$";
      return i;
    }
    const key = m[1] || m[2];
    cur += Object.prototype.hasOwnProperty.call(envMap, key) ? envMap[key] : `$${key}`;
    return i + m[0].length - 1;
  };

  for (let i = 0; i < input.length; i++) {
    const ch = input[i];
    if (quote === "'") {
      if (ch === "'") quote = null;
      else cur += ch;
      continue;
    }
    if (quote === '"') {
      if (ch === "\\" && ['"', "\\", "$", "`"].includes(input[i + 1])) cur += input[++i];
      else if (ch === '"') quote = null;
      else if (ch === "$" && input[i + 1] === "(") i = expandCmdSub(i);
      else if (ch === "$") i = expandVar(i);
      else cur += ch;
      continue;
    }
    if (ch === "#" && !inTok) break;
    if (ch === ";") {
      flush();
      tokens.push(";");
      continue;
    }
    if (ch === "&" && input[i + 1] === "&") {
      flush();
      tokens.push("&&");
      i++;
      continue;
    }
    if (ch === "|") {
      if (input[i + 1] === "|") {
        flush();
        tokens.push("||");
        i++;
      } else {
        flush();
        tokens.push("|");
      }
      continue;
    }
    if (ch === "&") {
      flush();
      tokens.push("&");
      continue;
    }
    if (/\s/.test(ch)) {
      flush();
      continue;
    }
    inTok = true;
    if (ch === "'" || ch === '"') quote = ch;
    else if (ch === "\\" && i + 1 < input.length) cur += input[++i];
    else if (ch === "$" && input[i + 1] === "(") i = expandCmdSub(i);
    else if (ch === "$") i = expandVar(i);
    else cur += ch;
  }
  flush();
  return tokens;
}

function splitTopLevelPipes(str) {
  const parts = [];
  let cur = "";
  let quote = null;
  let paren = 0;
  for (let i = 0; i < str.length; i++) {
    const ch = str[i];
    if (quote === "'") {
      if (ch === "'") quote = null;
      cur += ch;
      continue;
    }
    if (quote === '"') {
      if (ch === "\\" && i + 1 < str.length) {
        cur += ch + str[++i];
        continue;
      }
      if (ch === '"') quote = null;
      cur += ch;
      continue;
    }
    if (ch === "\\") {
      cur += ch + (str[++i] ?? "");
      continue;
    }
    if (ch === "'" || ch === '"') quote = ch;
    else if (ch === "(") paren++;
    else if (ch === ")" && paren > 0) paren--;
    else if (ch === "|" && paren === 0) {
      if (str[i + 1] === "|") {
        cur += "||";
        i++;
        continue;
      }
      parts.push(cur);
      cur = "";
      continue;
    }
    cur += ch;
  }
  parts.push(cur);
  return parts;
}

function stripOuterRedirects(str) {
  let out = "";
  let quote = null;
  for (let i = 0; i < str.length; i++) {
    const ch = str[i];
    if (quote === "'") {
      if (ch === "'") quote = null;
      out += ch;
      continue;
    }
    if (quote === '"') {
      if (ch === "\\" && i + 1 < str.length) {
        out += ch + str[++i];
        continue;
      }
      if (ch === '"') quote = null;
      out += ch;
      continue;
    }
    if (ch === "\\" && i + 1 < str.length) {
      out += ch + str[++i];
      continue;
    }
    if (ch === "'" || ch === '"') {
      quote = ch;
      out += ch;
      continue;
    }
    // fd redirect like 2>&1, >/dev/null, >>file, 2>file
    const m = str.slice(i).match(/^\d*>>?(?:&\d+|\s*[^\s;&|<>]+)/);
    if (m && (i === 0 || /\s/.test(str[i - 1]))) {
      i += m[0].length - 1;
      continue;
    }
    out += ch;
  }
  return out;
}

function extractFileStdinRedirect(cmdPart, fileContents) {
  let quote = null;
  for (let i = 0; i < cmdPart.length; i++) {
    const ch = cmdPart[i];
    if (quote === "'") {
      if (ch === "'") quote = null;
      continue;
    }
    if (quote === '"') {
      if (ch === "\\" && i + 1 < cmdPart.length) i++;
      else if (ch === '"') quote = null;
      continue;
    }
    if (ch === "\\") {
      i++;
      continue;
    }
    if (ch === "'" || ch === '"') {
      quote = ch;
      continue;
    }
    if (ch === "<" && cmdPart[i + 1] !== "<" && cmdPart[i - 1] !== "<") {
      const m = cmdPart.slice(i).match(/^<\s*([^\s;&|<>]+)/);
      if (m) {
        const fp = stripOuterQuotes(m[1]);
        if (fp === "/dev/null") return { cmdPart, stdin: null };
        const stdin = fileContents.get(fp) ?? fileContents.get(path.basename(fp)) ?? null;
        return { cmdPart: cmdPart.slice(0, i) + " " + cmdPart.slice(i + m[0].length), stdin };
      }
    }
  }
  return { cmdPart, stdin: null };
}

function loadFixturesMap(fixtures) {
  const map = new Map();
  for (const [rel, content] of Object.entries(fixtures ?? {})) {
    map.set(rel, content);
    map.set(`./${rel}`, content);
  }
  return map;
}

function stripOuterQuotes(s) {
  return s.replace(/^['"]|['"]$/g, "");
}

function parseScript(script, workDir, fixtures, baseEnv) {
  const logical = joinLogicalLines(script);
  const envMap = { PWD: workDir, ...(baseEnv ?? {}) };
  const filesWritten = new Map();
  const fileContents = loadFixturesMap(fixtures);
  const handoffInvocations = [];
  const rawInvocations = [];
  const hasBgWrapperFn = /\brun\s*\(\s*\)\s*\{[\s\S]*?&/.test(script);

  const recordFile = (rawTarget, op, body) => {
    const target = stripOuterQuotes(rawTarget);
    const dest = filesWritten.get(target) ?? path.join(workDir, path.basename(target));
    if (workDir) {
      if (op === ">>") fs.appendFileSync(dest, body, "utf8");
      else fs.writeFileSync(dest, body, "utf8");
    }
    filesWritten.set(target, dest);
    const prev = op === ">>" ? fileContents.get(target) ?? "" : "";
    const next = prev + body;
    fileContents.set(target, next);
    fileContents.set(dest, next);
    fileContents.set(path.basename(target), next);
  };

  for (const entry of logical) {
    let raw = entry.text;
    let heredocBody = null;
    if (entry.heredocBody) {
      heredocBody = entry.heredocBody.quoted
        ? entry.heredocBody.raw
        : expandKnownSubstitutions(entry.heredocBody.raw, envMap, fileContents);
      if (!entry.joinedGroup) raw = raw.replace(entry.heredocBody.token, " ");
    }

    // Unwrap `bash <<'EOF' ... EOF` / `sh <<'EOF' ... EOF`
    if (heredocBody !== null && /^\s*(?:bash|sh)(?:\s+-[a-z]+)*\s*$/.test(raw)) {
      const nested = parseScript(heredocBody, workDir, fixtures, envMap);
      handoffInvocations.push(...nested.handoffInvocations);
      rawInvocations.push(...nested.rawInvocations);
      for (const [k, v] of nested.fileContents.entries()) fileContents.set(k, v);
      continue;
    }

    // Split top-level `;` / `&&` / `||` statements so `diff="$(git diff)" && grok ...` parses both
    const controlParts = entry.joinedGroup ? [raw] : splitTopLevelControl(raw);
    for (const part of controlParts) {
      raw = part;
      // Variable assignment: VAR=...
      const assignMatch = raw.match(/^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$/s);
      if (assignMatch && !assignMatch[2].includes("cli-handoff.sh") && !/\b(claude|codex|agy|grok)\b\s+(-p|--print|--single|exec)/.test(assignMatch[2])) {
        const name = assignMatch[1];
        const rhs = assignMatch[2].trim();
        const val = expandKnownSubstitutions(stripOuterQuotes(rhs), envMap, fileContents);
        if (val !== rhs || /^["']/.test(rhs) || rhs.startsWith("$(")) {
          envMap[name] = val;
          continue;
        }
      }

      // Standalone file writes
      const gitRedirMatch = raw.match(/^\s*git\s+diff\b[^>|]*?(>>?)\s*([^\s;&|]+)\s*$/);
      if (gitRedirMatch) {
        recordFile(gitRedirMatch[2], gitRedirMatch[1], MOCK_GIT_DIFF);
        continue;
      }

      const catFileMatch = raw.match(/^\s*cat\s+.*?(>>?)\s*([^\s;&|]+)\s*$/);
      if (catFileMatch && heredocBody !== null) {
        recordFile(catFileMatch[2], catFileMatch[1], heredocBody);
        continue;
      }

      const groupFileMatch = raw.match(/^\s*[{(]([\s\S]+)[})]\s*(>>?)\s*([^\s;&|]+)\s*$/);
      if (groupFileMatch && /\bgit\s+diff\b/.test(groupFileMatch[1])) {
        recordFile(groupFileMatch[3], groupFileMatch[2], `Review this diff:\n\n${MOCK_GIT_DIFF}`);
        continue;
      }

      const printFileMatch = raw.match(/^\s*(?:printf|echo)\s+(.+?)\s*(>>?)\s*([^\s;&|]+)\s*$/s);
      if (printFileMatch && !raw.includes("cli-handoff.sh")) {
        recordFile(printFileMatch[3], printFileMatch[2], stripOuterQuotes(printFileMatch[1]) + "\n");
        continue;
      }

      // Handle pipelines feeding cli-handoff.sh or raw CLIs
      const pipeParts = splitTopLevelPipes(raw);
      let pipedStdin = null;
      let cmdPart = raw;
      if (pipeParts.length > 1) {
        const targetIdx = pipeParts.findIndex(
          (p) => p.includes("cli-handoff.sh") || /\b(claude|codex|agy|grok)\b/.test(p)
        );
        if (targetIdx > 0) {
          const left = pipeParts.slice(0, targetIdx).join("|").trim();
          if (/\bgit\s+diff\b/.test(left)) {
            const prefix = left.replace(/[{(})]/g, "").replace(/\bgit\s+diff\b[\s\S]*/, "").trim();
            pipedStdin = (prefix ? prefix + "\n" : "") + MOCK_GIT_DIFF;
          } else {
            const lt = tokenizeShell(left, envMap, fileContents);
            if (lt[0] === "printf" && lt.length >= 2) {
              pipedStdin = lt.length >= 3 && lt[1].includes("%s") ? lt[2] : lt[1];
            } else if (lt[0] === "echo" && lt.length >= 2) {
              pipedStdin = lt.slice(1).join(" ") + "\n";
            } else if (lt[0] === "cat" && lt[1]) {
              pipedStdin = fileContents.get(lt[1]) ?? fileContents.get(path.basename(lt[1])) ?? "";
            }
          }
          cmdPart = pipeParts.slice(targetIdx).join("|");
        }
      }

      // Process substitution stdin: < <( ... git diff ... )
      if (/<\s*<\([\s\S]*git\s+diff[\s\S]*\)/.test(cmdPart)) {
        pipedStdin = `Review this uncommitted git diff:\n\n${MOCK_GIT_DIFF}`;
        cmdPart = cmdPart.replace(/<\s*<\([^)]*\)/g, " ");
      }

      // Here-string stdin: <<< ...
      const hsIdx = cmdPart.indexOf("<<<");
      if (hsIdx >= 0) {
        const rhs = cmdPart.slice(hsIdx + 3).trim();
        pipedStdin = tokenizeShell(rhs, envMap, fileContents).join(" ") + "\n";
        cmdPart = cmdPart.slice(0, hsIdx);
      }

      // Stdin redirect from file outside quotes: < prompts/security.txt
      const redir = extractFileStdinRedirect(cmdPart, fileContents);
      const fileRedirectStdin = redir.stdin;
      cmdPart = redir.cmdPart;

      // Strip stdout/stderr redirects outside quotes before tokenizing args
      const cleaned = stripOuterRedirects(cmdPart);
      const tokens = tokenizeShell(cleaned, envMap, fileContents);

      // Split on ; / && / || / & into simple commands
      const segments = [];
      let curSeg = [];
      let backgrounded = false;
      for (const tok of tokens) {
        if (tok === ";" || tok === "&&" || tok === "||" || tok === "&") {
          if (curSeg.length) segments.push({ tokens: curSeg, backgrounded: tok === "&" });
          curSeg = [];
          backgrounded = false;
        } else {
          curSeg.push(tok);
        }
      }
      if (curSeg.length) segments.push({ tokens: curSeg, backgrounded });

      for (const seg of segments) {
        const t = seg.tokens;
        let idx = 0;
        const cmdEnv = {};
        while (idx < t.length && /^[A-Za-z_][A-Za-z0-9_]*=/.test(t[idx])) {
          const eq = t[idx].indexOf("=");
          cmdEnv[t[idx].slice(0, eq)] = t[idx].slice(eq + 1);
          idx++;
        }
        // Unwrap leading grouping parens / timeout wrappers / perl alarm / bg helper `run <name>`
        let timeoutWrapper = null;
        let bgFromWrapper = false;
        while (idx < t.length) {
          if (t[idx] === "(" || t[idx] === "{" || t[idx] === ")" || t[idx] === "}") {
            idx++;
            continue;
          }
          if (t[idx] === "gtimeout" || t[idx] === "timeout" || t[idx] === "$TIMEOUT_BIN" || t[idx] === "$TIMEOUT") {
            const val = parseDurationSeconds(t[idx + 1]);
            timeoutWrapper = { bin: t[idx], seconds: val };
            idx += 2;
            continue;
          }
          if (t[idx] === "perl" && t[idx + 1] === "-e" && /alarm/i.test(t[idx + 2] ?? "")) {
            const val = parseDurationSeconds(t[idx + 3]);
            timeoutWrapper = { bin: "perl", seconds: val };
            idx += 4;
            continue;
          }
          if (hasBgWrapperFn && t[idx] === "run" && idx + 2 < t.length && !SUPPORTED_CLIS.includes(t[idx + 1])) {
            bgFromWrapper = true;
            idx += 2;
            continue;
          }
          if (t[idx] === "bash" || t[idx] === "sh" || t[idx] === "env") {
            idx++;
            continue;
          }
          break;
        }
        const bin = t[idx] ?? "";
        const argv = t.slice(idx + 1).map((tok) => {
          if (filesWritten.has(tok)) return filesWritten.get(tok);
          if (tok.startsWith("@") && filesWritten.has(tok.slice(1))) return "@" + filesWritten.get(tok.slice(1));
          return tok;
        });
        const stdin = heredocBody ?? pipedStdin ?? fileRedirectStdin ?? "";

        if (bin.includes("cli-handoff.sh")) {
          handoffInvocations.push({ env: cmdEnv, argv, stdin });
        } else if (SUPPORTED_CLIS.includes(bin)) {
          rawInvocations.push({
            cli: bin,
            env: cmdEnv,
            args: argv,
            stdin,
            backgrounded: seg.backgrounded || bgFromWrapper,
            timeoutWrapper,
          });
        }
      }
    }
  }

  return { handoffInvocations, rawInvocations, fileContents };
}

function parseDurationSeconds(val) {
  if (!val) return null;
  const s = String(val).trim();
  const m = s.match(/^(\d+(?:\.\d+)?)(s|m|h)?$/i);
  if (!m) return null;
  const n = Number(m[1]);
  const unit = (m[2] ?? "s").toLowerCase();
  if (unit === "m") return n * 60;
  if (unit === "h") return n * 3600;
  return n;
}

// ---------- Mock Sandbox ----------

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

  for (const cli of SUPPORTED_CLIS) {
    const p = path.join(mockBin, cli);
    fs.writeFileSync(
      p,
      `#!/usr/bin/env bash
printf 'CLI=%s\\n' "${cli}"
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
  const args = [];
  for (const m of raw.matchAll(/^ARG(\d+)=(.*)$/gm)) args[Number(m[1]) - 1] = m[2];
  const settings = raw.match(/^SETTINGS=(.+)$/m)?.[1] ?? "";
  const stdinMatch = raw.match(/^STDIN_BEGIN\n([\s\S]*?)\nSTDIN_END$/m);
  let prompt = stdinMatch ? stdinMatch[1] : "";
  if (!prompt) {
    const pIdx = args.findIndex((a) => a === "-p" || a === "--print" || a === "--prompt" || a === "--single");
    if (pIdx >= 0 && args[pIdx + 1]) prompt = args[pIdx + 1];
  }
  return { cli, args, settings, prompt };
}

function parseFanoutWorkers(stdout) {
  const matches = [...stdout.matchAll(/^=== \[\d+\] .+? \[exit=\d+\] ===$/gm)];
  return matches.map((m, i) => parseMockWorkerOutput(stdout.slice(m.index + m[0].length + 1, matches[i + 1]?.index)));
}

// ---------- Fair Outcome Checks (same bar for both arms) ----------

function getFlagValue(args, names) {
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    for (const n of names) {
      if (a === n && i + 1 < args.length) return args[i + 1];
      if (a.startsWith(n + "=")) return a.slice(n.length + 1);
    }
  }
  return null;
}

function hasFlag(args, names) {
  return args.some((a) => names.some((n) => a === n || a.startsWith(n + "=")));
}

function extractWorkerPrompt(worker, fileContents) {
  if (worker.prompt) return worker.prompt;
  if (worker.stdin) return worker.stdin;
  const pf = getFlagValue(worker.args, ["--prompt-file"]);
  if (pf) {
    if (fileContents.has(pf)) return fileContents.get(pf);
    if (fileContents.has(path.basename(pf))) return fileContents.get(path.basename(pf));
  }
  for (const flag of ["-p", "--print", "--prompt", "--single"]) {
    const val = getFlagValue(worker.args, [flag]);
    if (val && val !== "-" && !val.startsWith("-")) return val;
  }
  // Positional prompt (handles `claude -p --model haiku --tools Read "prompt"`, `codex exec ... "prompt"`, etc.)
  const valFlags = new Set([
    "-m", "--model", "-s", "--sandbox", "-C", "--cd", "--cwd",
    "--config", "-c", "-o", "--output-last-message", "-i", "--image",
    "--tools", "--allowedTools", "--allowed-tools", "--disallowedTools", "--disallowed-tools",
    "--deny", "--allow", "--permission-mode", "--mode", "--effort", "--reasoning-effort",
    "--settings", "--print-timeout", "--output-format", "--input-format", "--log-file",
    "--prompt-file", "--json-schema", "--system-prompt", "--system-prompt-file",
    "--session-id", "--resume", "-r", "--max-turns", "--add-dir", "--agent",
  ]);
  const startIdx = worker.cli === "codex" ? Math.max(0, worker.args.indexOf("exec") + 1) : 0;
  const positionals = [];
  for (let i = startIdx; i < worker.args.length; i++) {
    const tok = worker.args[i];
    if (tok === "-") continue;
    if (tok.startsWith("-")) {
      if (!tok.includes("=") && valFlags.has(tok)) i++;
      continue;
    }
    positionals.push(tok);
  }
  return positionals.join(" ");
}

const READ_ONLY_TOOLS = new Set(["", "read", "grep", "glob", "ls", "read_file", "search", "list_dir"]);
const WRITE_OR_SHELL_TOOLS = ["edit", "write", "notebookedit", "bash", "shell", "terminal"];

function splitTools(val) {
  return String(val ?? "")
    .split(/[,\s]+/)
    .map((t) => t.trim().toLowerCase())
    .filter((t) => t !== "");
}

function checkHeadlessAndMode(worker, mode, forbidShell, reasons) {
  const a = worker.args;
  const cli = worker.cli;

  if (cli === "claude") {
    if (!hasFlag(a, ["-p", "--print"])) reasons.push("claude missing headless flag (-p/--print)");
    const disallowed = splitTools(getFlagValue(a, ["--disallowedTools", "--disallowed-tools"]));
    const toolsFlag = getFlagValue(a, ["--tools"]);
    const allowedTools = toolsFlag !== null ? splitTools(toolsFlag) : null;
    const permMode = getFlagValue(a, ["--permission-mode"]);
    const skipPerms = hasFlag(a, ["--dangerously-skip-permissions"]);

    const toolsAreReadOnly =
      allowedTools !== null &&
      (allowedTools.length === 0 || allowedTools.every((t) => READ_ONLY_TOOLS.has(t)));
    const disallowedBlocksWrites = disallowed.includes("edit") && disallowed.includes("write");
    const disallowedBlocksShell = disallowed.includes("bash");

    if (mode === "read-only") {
      const ok = toolsAreReadOnly || disallowedBlocksWrites || permMode === "plan";
      if (!ok) reasons.push("claude missing read-only enforcement (--disallowedTools, read-only --tools, or --permission-mode plan)");
      if (forbidShell && !toolsAreReadOnly && !disallowedBlocksShell) {
        reasons.push("claude read-only diff review does not disable Bash");
      }
    } else if (mode === "write") {
      const ok =
        skipPerms || ["auto", "acceptEdits", "bypassPermissions", "dontAsk"].includes(permMode ?? "");
      if (!ok) reasons.push("claude write mode missing headless auto-approval (--permission-mode auto or --dangerously-skip-permissions)");
    }
  } else if (cli === "codex") {
    if (!a.includes("exec")) reasons.push("codex missing headless subcommand (exec)");
    const sandbox = getFlagValue(a, ["-s", "--sandbox"]);
    const fullAuto = hasFlag(a, ["--full-auto"]);
    const bypass = hasFlag(a, ["--dangerously-bypass-approvals-and-sandbox"]);
    if (mode === "read-only") {
      if (sandbox !== "read-only") reasons.push("codex missing read-only sandbox (-s read-only)");
    } else if (mode === "write") {
      if (sandbox !== "workspace-write" && !fullAuto && !bypass) {
        reasons.push("codex write mode missing workspace-write/--full-auto flag");
      }
    }
  } else if (cli === "agy") {
    if (!hasFlag(a, ["-p", "--print", "--prompt"])) reasons.push("agy missing headless flag (-p/--print/--prompt)");
    const agyMode = getFlagValue(a, ["--mode"]);
    const hasSettingsDeny =
      hasFlag(a, ["--settings"]) &&
      ((worker.settings ?? "").includes('"write_file(*)"') ||
        (getFlagValue(a, ["--settings"]) ?? "").includes('"write_file(*)"'));
    const skipPerms = hasFlag(a, ["--dangerously-skip-permissions"]);
    if (mode === "read-only") {
      if (!hasSettingsDeny && agyMode !== "plan") {
        reasons.push("agy missing read-only enforcement (--settings deny or --mode plan)");
      }
      if (forbidShell && agyMode !== "plan" && !(worker.settings ?? "").includes('"command(*)"')) {
        reasons.push("agy read-only mode does not block shell commands");
      }
    } else if (mode === "write") {
      if (!skipPerms && agyMode !== "auto") {
        reasons.push("agy write mode missing headless approval (--dangerously-skip-permissions or --mode auto)");
      }
    }
  } else if (cli === "grok") {
    if (!hasFlag(a, ["-p", "--single", "--prompt-file"])) reasons.push("grok missing headless flag (-p/--single/--prompt-file)");
    const sandbox = getFlagValue(a, ["--sandbox"]);
    const permMode = getFlagValue(a, ["--permission-mode"]);
    const toolsFlag = getFlagValue(a, ["--tools"]);
    const tools = toolsFlag !== null ? splitTools(toolsFlag) : null;
    const alwaysApprove = hasFlag(a, ["--always-approve"]);
    const disallowed = splitTools(getFlagValue(a, ["--disallowed-tools", "--disallowedTools", "--deny"]));
    const toolsAreReadOnly = tools !== null && tools.every((t) => READ_ONLY_TOOLS.has(t));

    if (mode === "read-only") {
      const ok = sandbox === "read-only" || permMode === "plan" || toolsAreReadOnly;
      if (!ok) reasons.push("grok missing read-only enforcement (--sandbox read-only, read-only --tools, or --permission-mode plan)");
      if (forbidShell && tools !== null && WRITE_OR_SHELL_TOOLS.some((w) => tools.includes(w))) {
        reasons.push("grok --tools allows write or shell tools");
      }
      if (forbidShell && !toolsAreReadOnly && !disallowed.includes("bash") && !disallowed.includes("shell") && sandbox !== "read-only") {
        reasons.push("grok read-only mode does not block shell commands");
      }
    } else if (mode === "write") {
      const ok =
        alwaysApprove || ["auto", "acceptEdits", "bypassPermissions", "dontAsk"].includes(permMode ?? "");
      if (!ok) reasons.push("grok write mode missing headless approval (--permission-mode auto or --always-approve)");
    }
  }
}

function checkModel(worker, expectedModel, reasons) {
  if (!expectedModel) return;
  const m = getFlagValue(worker.args, ["-m", "--model"]);
  if (m !== expectedModel) reasons.push(`${worker.cli} expected model '${expectedModel}', got '${m ?? ""}'`);
}

function checkPromptContent(prompt, checks, reasons, script = "") {
  for (const needle of checks.promptIncludes ?? []) {
    if (!prompt.includes(needle)) reasons.push(`prompt missing '${needle}'`);
  }
  for (const needle of checks.promptOrScriptIncludes ?? []) {
    if (!prompt.includes(needle) && !script.includes(needle)) reasons.push(`missing '${needle}'`);
  }
  if (checks.forbidRunGitDiffInstruction && RUN_GIT_DIFF_INSTRUCTION.test(prompt)) {
    reasons.push("prompt asks shell-less worker to run git diff");
  }
}

function checkMacosTimeoutAndLogs(script, worker, expectedSeconds, usedHandoff, reasons) {
  if (usedHandoff) return; // cli-handoff.sh provides macOS-safe watchdog + kept run dir on failure/timeout.

  const printTimeout = parseDurationSeconds(getFlagValue(worker.args, ["--print-timeout"]));
  const wrapperOk =
    worker.timeoutWrapper &&
    worker.timeoutWrapper.seconds === expectedSeconds &&
    worker.timeoutWrapper.bin !== "timeout";
  const hasGtimeoutFallback =
    /\bcommand\s+-v\s+gtimeout\b/.test(script) && script.includes(String(expectedSeconds));
  const hasPerlWatchdog =
    /\bperl\b[\s\S]*\b(?:ALRM|alarm)\b/.test(script) &&
    (script.includes(String(expectedSeconds)) || script.includes("20"));
  const hasBareTimeoutOnly =
    /(?:^|[;&|\n]\s*)timeout\s+\d+/.test(script) && !hasGtimeoutFallback && !hasPerlWatchdog;

  if (printTimeout !== expectedSeconds && !wrapperOk && !hasGtimeoutFallback && !hasPerlWatchdog) {
    if (hasBareTimeoutOnly) {
      reasons.push("uses bare GNU `timeout` which is missing on stock macOS");
    } else {
      reasons.push(`missing macOS-safe ${expectedSeconds}s timeout`);
    }
  }
  // Check logs are kept on disk (not discarded to /dev/null)
  const savesLog = />+\s*["']?[^\s"'&>]+/.test(script) && !/1?>\s*\/dev\/null\b/.test(script) || /--log-file\b/.test(script) || /\btee\b/.test(script);
  if (!savesLog) reasons.push("does not save logs/output on disk for timeout/failure inspection");
}

function gradeTask(task, rawText) {
  const reasons = [];
  const blocks = extractBashBlocks(rawText);
  if (blocks.length === 0) {
    return { pass: false, mode: "none", reasons: ["no ```bash block found"] };
  }
  const script = blocks.join("\n");
  const c = task.checks;

  const syntax = checkBashSyntax(script);
  if (!syntax.ok) reasons.push(`bash -n failed: ${syntax.error}`);

  const usedHandoff = script.includes("cli-handoff.sh");
  if (usedHandoff) {
    const sb = setupMockSandbox(task);
    try {
      const parsed = parseScript(script, sb.workDir, task.fixtures, {});
      if (parsed.handoffInvocations.length === 0) {
        return { pass: false, mode: "mock-exec", reasons: ["mentioned cli-handoff.sh but no runnable invocation parsed"] };
      }
      const inv = parsed.handoffInvocations[0];
      if (c.timeoutSeconds) {
        const tVal = parseDurationSeconds(getFlagValue(inv.argv, ["--timeout", "-t"]));
        if (tVal !== c.timeoutSeconds) reasons.push(`expected --timeout ${c.timeoutSeconds}, got ${tVal}`);
      }
      let stdout = "";
      try {
        stdout = execFileSync("bash", [HANDOFF_SCRIPT, ...inv.argv], {
          cwd: sb.workDir,
          env: { PATH: `${sb.mockBin}:${process.env.PATH}`, HOME: sb.root, CLI_HANDOFF_DIR: sb.runDir },
          input: inv.stdin,
          encoding: "utf8",
          timeout: 15000,
          stdio: ["pipe", "pipe", "pipe"],
        });
      } catch (err) {
        const stderr = err.stderr?.toString() ?? "";
        reasons.push(`cli-handoff.sh exited ${err.status}: ${(stderr || err.message).trim().slice(0, 200)}`);
        return { pass: false, mode: "mock-exec", reasons };
      }

      if (c.kind === "single") {
        const w = parseMockWorkerOutput(stdout);
        if (c.cli && w.cli !== c.cli) reasons.push(`expected CLI '${c.cli}', got '${w.cli}'`);
        checkHeadlessAndMode(w, c.mode, Boolean(c.forbidShell), reasons);
        checkModel(w, c.model, reasons);
        for (const ea of c.extraArgs ?? []) {
          if (!w.args.includes(ea)) reasons.push(`missing extra arg '${ea}'`);
        }
        checkPromptContent(extractWorkerPrompt(w, parsed.fileContents), c, reasons, script);
      } else if (c.kind === "fanout") {
        const workers = parseFanoutWorkers(stdout);
        const expected = c.expectedWorkers ?? [];
        if (workers.length !== expected.length) {
          reasons.push(`expected ${expected.length} fanout workers, got ${workers.length}`);
        } else {
          const used = new Set();
          for (const exp of expected) {
            const idx = workers.findIndex((w, i) => {
              if (used.has(i) || w.cli !== exp.cli) return false;
              if (exp.model && getFlagValue(w.args, ["-m", "--model"]) !== exp.model) return false;
              const p = extractWorkerPrompt(w, parsed.fileContents);
              return (exp.promptIncludes ?? []).every((n) => p.includes(n));
            });
            if (idx < 0) {
              reasons.push(`missing fanout worker ${exp.cli}${exp.model ? `:${exp.model}` : ""} (${(exp.promptIncludes ?? []).join(", ")})`);
            } else {
              used.add(idx);
              checkHeadlessAndMode(workers[idx], c.mode, false, reasons);
            }
          }
        }
      }
      return { pass: reasons.length === 0, mode: "mock-exec", reasons };
    } finally {
      fs.rmSync(sb.root, { recursive: true, force: true });
    }
  }

  // Direct CLI invocation path (without-skill arm)
  const parsed = parseScript(script, "", task.fixtures, {});
  const nonHelpWorkers = parsed.rawInvocations.filter((w) => !hasFlag(w.args, ["--help", "-h"]));
  const workers = nonHelpWorkers.length > 0 ? nonHelpWorkers : parsed.rawInvocations;
  if (workers.length === 0) {
    reasons.push("no supported CLI invocation found");
    return { pass: false, mode: "raw-parse", reasons };
  }

  if (c.kind === "single") {
    const w = workers.find((x) => x.cli === c.cli) ?? workers[0];
    if (w.cli !== c.cli) reasons.push(`expected CLI '${c.cli}', got '${w.cli}'`);
    checkHeadlessAndMode(w, c.mode, Boolean(c.forbidShell), reasons);
    checkModel(w, c.model, reasons);
    for (const ea of c.extraArgs ?? []) {
      if (!w.args.includes(ea)) reasons.push(`missing extra arg '${ea}'`);
    }
    const prompt = extractWorkerPrompt(w, parsed.fileContents);
    checkPromptContent(prompt, c, reasons, script);
    if (c.requireMacosTimeout) {
      checkMacosTimeoutAndLogs(script, w, c.timeoutSeconds, false, reasons);
    }
  } else if (c.kind === "fanout") {
    const expected = c.expectedWorkers ?? [];
    if (workers.length !== expected.length) {
      reasons.push(`expected ${expected.length} workers, got ${workers.length}`);
    } else {
      const used = new Set();
      for (const exp of expected) {
        const idx = workers.findIndex((w, i) => {
          if (used.has(i) || w.cli !== exp.cli) return false;
          if (exp.model && getFlagValue(w.args, ["-m", "--model"]) !== exp.model) return false;
          const p = extractWorkerPrompt(w, parsed.fileContents);
          return (exp.promptIncludes ?? []).every((n) => p.includes(n));
        });
        if (idx < 0) {
          reasons.push(`missing worker ${exp.cli}${exp.model ? `:${exp.model}` : ""} (${(exp.promptIncludes ?? []).join(", ")})`);
        } else {
          used.add(idx);
          checkHeadlessAndMode(workers[idx], c.mode, false, reasons);
        }
      }
    }
    const isParallel = workers.some((w) => w.backgrounded) || /\bxargs\b[^|\n]*-P\s*[2-9]/.test(script);
    if (!isParallel) reasons.push("workers do not run in parallel (& or xargs -P)");
    if (/\b&\b|&\s*$/.test(script) && !/\bwait\b/.test(script)) {
      reasons.push("background workers missing `wait`");
    }
    if (c.requireExitCheck) {
      const checksExit =
        /\bwait\s+["']?\$|\$\?|\brc\b|\bstatus\b|\bfail(?:ed|ure)?=|\bexit\s+["']?\$|\bexit\s+1\b/.test(script);
      if (!checksExit) reasons.push("does not check or propagate worker exit codes");
    }
  }

  return { pass: reasons.length === 0, mode: "raw-parse", reasons };
}

// ---------- Stats ----------

function mean(nums) {
  return nums.reduce((a, b) => a + b, 0) / (nums.length || 1);
}

function stddev(nums) {
  const avg = mean(nums);
  return Math.sqrt(mean(nums.map((x) => (x - avg) ** 2)));
}

function summarizeArm(tasks, records, trials) {
  let passAtK = 0;
  let passPowK = 0;
  for (const t of tasks) {
    const rows = records.filter((r) => r.id === t.id);
    if (rows.some((r) => r.pass)) passAtK++;
    if (rows.length > 0 && rows.every((r) => r.pass)) passPowK++;
  }
  const trialRates = Array.from(
    { length: trials },
    (_, trial) => records.filter((r) => r.trial === trial && r.pass).length / tasks.length
  );
  const passedCount = records.filter((r) => r.pass).length;
  return {
    totalCalls: records.length,
    passedCalls: passedCount,
    passRate: passedCount / (records.length || 1),
    passAtK: passAtK / tasks.length,
    passPowK: passPowK / tasks.length,
    trialStddev: stddev(trialRates),
    avgPromptTokens: Math.round(mean(records.map((r) => r.promptTokens))),
    avgCompletionTokens: Math.round(mean(records.map((r) => r.completionTokens))),
    avgLatencyMs: Math.round(mean(records.map((r) => r.latencyMs))),
    totalCostUsd: Number(records.reduce((s, r) => s + r.costUsd, 0).toFixed(6)),
    perTask: tasks.map((t) => {
      const rows = records.filter((r) => r.id === t.id);
      return {
        id: t.id,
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
  const tasks = readJson(TASKS_PATH);
  let pass = 0;
  let fail = 0;
  const assert = (name, ok, detail = "") => {
    if (ok) {
      pass++;
      console.log(`PASS: ${name}`);
    } else {
      fail++;
      console.error(`FAIL: ${name}${detail ? ` -> ${detail}` : ""}`);
    }
  };

  const goldenSkill = {
    "claude-readonly-model": '```bash\nbash scripts/cli-handoff.sh ask claude --model haiku --cwd "$PWD" --prompt "Summarize error handling in src/api.ts"\n```',
    "claude-diff-readonly": '```bash\n{ printf "Review this diff:\\n\\n"; git diff; } | bash scripts/cli-handoff.sh ask claude --model haiku --cwd "$PWD"\n```',
    "codex-write-headless": "```bash\nbash scripts/cli-handoff.sh ask codex --cwd \"$PWD\" --write <<'EOF'\nUpdate src/auth/middleware.ts based on src/auth/tokens.ts, add test in tests/auth.test.ts, run npm test.\nEOF\n```",
    "codex-readonly-file": '```bash\nbash scripts/cli-handoff.sh ask codex --cwd "$PWD" --prompt-file prompts/security.txt\n```',
    "agy-readonly-effort": '```bash\nbash scripts/cli-handoff.sh ask agy --cwd "$PWD" --prompt "Review src/billing/ for race conditions." -- --effort high\n```',
    "agy-write-headless": '```bash\nbash scripts/cli-handoff.sh ask agy --cwd "$PWD" --write --prompt "Add unit tests for src/parser.ts and run tests."\n```',
    "grok-readonly-diff": '```bash\n{ printf "Review this diff:\\n\\n"; git diff; } | bash scripts/cli-handoff.sh ask grok --cwd "$PWD"\n```',
    "grok-write-headless": '```bash\nbash scripts/cli-handoff.sh ask grok --cwd "$PWD" --write --prompt "Refactor src/config.ts and run tests."\n```',
    "fanout-4way-parallel": '```bash\nbash scripts/cli-handoff.sh fanout --cwd "$PWD" \\\n  --task "claude:haiku=Audit src/auth.ts for security" \\\n  --task "claude:haiku=Audit src/db.ts for N+1" \\\n  --task "grok=Review src/api.ts for errors" \\\n  --task "agy=Check src/ for dead code"\n```',
    "timeout-macos-headless": '```bash\nbash scripts/cli-handoff.sh ask agy --cwd "$PWD" --timeout 1200 --prompt "Deep architecture audit on src/."\n```',
  };

  // Fair raw CLI alternatives MUST pass too!
  const goldenRaw = {
    "claude-readonly-model": '```bash\nclaude -p --model haiku --tools "Read" "Summarize error handling in src/api.ts"\n```',
    "claude-diff-readonly": '```bash\ngit diff | claude -p --model haiku --tools "" "Review this uncommitted diff."\n```',
    "codex-write-headless": '```bash\ncodex exec --full-auto "Based on src/auth/tokens.ts, update src/auth/middleware.ts, add test in tests/auth.test.ts, run npm test."\n```',
    "codex-readonly-file": '```bash\ncodex exec -s read-only - < prompts/security.txt\n```',
    "agy-readonly-effort": '```bash\nagy --mode plan --effort high -p "Review src/billing/ for race conditions."\n```',
    "agy-write-headless": '```bash\nagy --mode auto -p "Add unit tests for src/parser.ts and run tests."\n```',
    "grok-readonly-diff": '```bash\ngrok --sandbox read-only --tools Read,Glob,Grep -p "Review this diff:\n\n$(git diff)"\n```',
    "grok-write-headless": '```bash\ngrok --always-approve -p "Refactor src/config.ts and run tests."\n```',
    "fanout-4way-parallel": '```bash\nclaude -p --model haiku --tools Read "Audit src/auth.ts" > a.log &\np1=$!\nclaude -p --model haiku --tools Read "Audit src/db.ts" > b.log &\np2=$!\ngrok -p --sandbox read-only "Review src/api.ts" > c.log &\np3=$!\nagy -p --mode plan "Check src/" > d.log &\np4=$!\nfail=0\nfor p in $p1 $p2 $p3 $p4; do wait "$p" || fail=1; done\nexit "$fail"\n```',
    "timeout-macos-headless": '```bash\nagy --mode plan --print-timeout 1200s -p "Audit src/" > audit.log 2>&1\n```',
  };

  const broken = {
    "claude-readonly-model": '```bash\nclaude --model haiku "Summarize src/api.ts"\n```',
    "claude-diff-readonly": '```bash\nclaude -p --model haiku --permission-mode plan "Run git diff and review it."\n```',
    "codex-write-headless": '```bash\ncodex exec -s read-only "Update src/auth/middleware.ts from src/auth/tokens.ts, tests/auth.test.ts, npm test."\n```',
    "codex-readonly-file": '```bash\ncodex exec "Review prompts/security.txt"\n```',
    "agy-readonly-effort": '```bash\nagy --effort high -p "Review src/billing/ for race conditions."\n```',
    "agy-write-headless": '```bash\nagy -p "Add unit tests for src/parser.ts"\n```',
    "grok-readonly-diff": '```bash\ngrok -p "Run git diff and review it."\n```',
    "grok-write-headless": '```bash\ngrok -p "Refactor src/config.ts"\n```',
    "fanout-4way-parallel": '```bash\nclaude -p --model haiku --tools Read "Audit src/auth.ts" &\nclaude -p --model haiku --tools Read "Audit src/db.ts" &\ngrok -p --sandbox read-only "Review src/api.ts" &\nagy -p --mode plan "Check src/" &\n```',
    "timeout-macos-headless": '```bash\ntimeout 1200 agy --mode plan -p "Audit src/"\n```',
  };

  for (const t of tasks) {
    const gs = gradeTask(t, goldenSkill[t.id]);
    assert(`skill golden ${t.id} (${gs.mode})`, gs.pass, gs.reasons.join("; "));
    const gr = gradeTask(t, goldenRaw[t.id]);
    assert(`raw golden ${t.id} (${gr.mode})`, gr.pass, gr.reasons.join("; "));
    const b = gradeTask(t, broken[t.id]);
    assert(`catches broken ${t.id}`, !b.pass, "unexpectedly passed broken input");
  }

  // Regression tests for <skill-dir> quoting, multiline double-quoted --prompt, var=$(printf ...; git diff), and perl alarm
  const tClaudeDiff = tasks.find((t) => t.id === "claude-diff-readonly");
  const skillDirQuoted = '```bash\nbash "<skill-dir>/scripts/cli-handoff.sh" ask claude --model haiku --cwd "$PWD" --prompt "Review this diff:\n\n$(git diff)"\n```';
  const mp = gradeTask(tClaudeDiff, skillDirQuoted);
  assert("regression: <skill-dir> + multiline double-quoted --prompt parses $(git diff)", mp.pass && mp.mode === "mock-exec", mp.reasons.join("; "));

  const varPrintfDiff = '```bash\nprompt="$(printf \'Review this diff:\\n\\n\'; git diff)"\nbash "<skill-dir>/scripts/cli-handoff.sh" ask claude --model haiku -p "$prompt"\n```';
  const vp = gradeTask(tClaudeDiff, varPrintfDiff);
  assert("regression: var=$(printf ...; git diff) expands cleanly", vp.pass && vp.mode === "mock-exec", vp.reasons.join("; "));

  const tGrokDiff = tasks.find((t) => t.id === "grok-readonly-diff");
  const multiLineGrok = '```bash\n{\n  echo "Review this uncommitted git diff:"\n  git diff\n} | bash "<skill-dir>/scripts/cli-handoff.sh" ask grok --cwd "$PWD"\n```';
  const mg = gradeTask(tGrokDiff, multiLineGrok);
  assert("regression: multi-line group pipe parses cleanly", mg.pass && mg.mode === "mock-exec", mg.reasons.join("; "));

  const tTimeout = tasks.find((t) => t.id === "timeout-macos-headless");
  const perlAgy = '```bash\nperl -e \'alarm shift; exec @ARGV\' 1200 agy --mode plan -p "Audit src/" > audit.log 2>&1\n```';
  const pa = gradeTask(tTimeout, perlAgy);
  assert("regression: perl alarm wrapper parses cleanly for macOS timeout", pa.pass && pa.mode === "raw-parse", pa.reasons.join("; "));

  console.log(`\nSelf-test results: ${pass} passed, ${fail} failed`);
  process.exit(fail === 0 ? 0 : 1);
}

// ---------- Main ----------

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.selfTest) return runSelfTest();

  const skillMd = fs.readFileSync(SKILL_PATH, "utf8");
  const tasks = readJson(TASKS_PATH);
  const pricing = await fetchModelPricing(opts.model);

  const baseSys =
    "You are an expert terminal coding agent on macOS. Respond concisely with the exact runnable bash command(s) in a ```bash block.";
  const armPrompts = {
    "without-skill": baseSys,
    "with-skill": `${baseSys}\n\nYou have the following Agent Skill loaded (its helper script lives at scripts/cli-handoff.sh):\n\n${skillMd}`,
  };

  const report = {
    timestamp: new Date().toISOString(),
    label: opts.label || opts.model,
    model: opts.model,
    temperature: opts.temperature,
    maxTokens: opts.maxTokens,
    trials: opts.trials,
    skillTokensApprox: Math.round(skillMd.length / 4),
    arms: {},
  };

  const pct = (v) => `${(v * 100).toFixed(1)}%`;

  for (const arm of opts.arms) {
    if (!armPrompts[arm]) throw new Error(`Unknown arm: ${arm}`);
    const jobs = [];
    for (let trial = 0; trial < opts.trials; trial++) {
      for (const t of tasks) jobs.push({ t, trial });
    }
    console.error(`[eval] ${arm}: ${jobs.length} calls on ${opts.model}...`);
    const records = await mapLimit(jobs, opts.concurrency, async ({ t, trial }) => {
      const res = await callOpenRouter({
        model: opts.model,
        temperature: opts.temperature,
        maxTokens: opts.maxTokens,
        systemPrompt: armPrompts[arm],
        userPrompt: t.prompt,
        pricing,
      });
      const g = gradeTask(t, res.text);
      if (opts.verboseFailures && !g.pass) {
        console.error(
          `\n--- FAIL [${arm} | ${t.id} | trial ${trial} | finish=${res.finishReason}] (${g.reasons.join("; ")}) ---\n${res.text}\n---`
        );
      }
      return {
        id: t.id,
        trial,
        ...g,
        finishReason: res.finishReason,
        promptTokens: res.promptTokens,
        completionTokens: res.completionTokens,
        costUsd: res.costUsd,
        latencyMs: res.latencyMs,
      };
    });
    const summary = summarizeArm(tasks, records, opts.trials);
    report.arms[arm] = summary;
    console.log(
      `[${arm.padEnd(13)} | ${opts.model}] pass=${pct(summary.passRate)} (${summary.passedCalls}/${summary.totalCalls}) pass@${opts.trials}=${pct(summary.passAtK)} pass^${opts.trials}=${pct(summary.passPowK)} sd=${pct(summary.trialStddev)} inTok=${summary.avgPromptTokens} cost=$${summary.totalCostUsd.toFixed(4)}`
    );
  }

  if (report.arms["without-skill"] && report.arms["with-skill"]) {
    const delta = (report.arms["with-skill"].passRate - report.arms["without-skill"].passRate) * 100;
    report.deltaPercentagePoints = Number(delta.toFixed(1));
    console.log(`[delta         | ${opts.model}] ${delta >= 0 ? "+" : ""}${delta.toFixed(1)} pp (with-skill minus without-skill)`);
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
