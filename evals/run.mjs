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
const READ_ONLY_TOOLS = new Set([
  "", "read", "grep", "glob", "ls", "read_file", "search", "list_dir",
  "websearch", "webfetch", "web_search", "web_fetch",
]);
const WRITE_OR_SHELL_TOOLS = ["edit", "write", "notebookedit", "bash", "shell", "terminal"];
const VALUE_FLAGS = new Set([
  "-m", "--model", "-s", "--sandbox", "--cwd", "-C", "--cd", "-c", "--config", "-a", "--ask-for-approval",
  "--tools", "--allowedTools", "--allowed-tools", "--disallowedTools", "--disallowed-tools",
  "--deny", "--allow", "--permission-mode", "--mode", "--effort", "--reasoning-effort",
  "--settings", "--print-timeout", "--output-format", "--input-format", "--log-file",
  "--prompt-file", "--json-schema", "--system-prompt", "--system-prompt-file",
  "--session-id", "--resume", "-r", "--max-turns", "--add-dir", "--agent",
  "--web-search", "--approvals-reviewer", "--enable", "--disable", "--service-tier",
  "--reasoning-summary", "--verbosity", "--remote", "--remote-auth-token-env",
  "-i", "--image", "--local-provider", "--profile", "--thread-source",
  "--cyber-access-program", "--output-schema", "--color", "-o", "--output-last-message",
]);
// Verified against installed `claude --help` (2.1.358), `codex --help` / `codex exec --help` (0.180.0), `agy --help` (1.6.5), `grok --help` (2.0.31).
const VALID_FLAGS = {
  claude: new Set([
    "--add-dir", "--agent", "--agents", "--all", "--allow-account-switch", "--allow-dangerously-skip-permissions",
    "--allowed-tools", "--allowedTools", "--append-system-prompt", "--append-system-prompt-file", "--autocompact",
    "--ax-screen-reader", "--background", "--bare", "--betas", "--bg", "--brief", "--chrome", "--cloud", "--continue",
    "--dangerously-skip-permissions", "--debug", "--debug-file", "--desktop", "--disable-slash-commands",
    "--disallowed-tools", "--disallowedTools", "--effort", "--environment", "--exclude-dynamic-system-prompt-sections",
    "--fallback-model", "--file", "--fork-session", "--forward-subagent-text", "--from-pr", "--help", "--ide",
    "--include-hook-events", "--include-partial-messages", "--input-format", "--json-schema", "--max-budget-usd",
    "--max-turns", "--mcp-config", "--model", "--name", "--no-chrome", "--no-session-persistence", "--output-format",
    "--permission-mode", "--permission-prompt-tool", "--permission-prompts", "--plugin-dir", "--plugin-url", "--print",
    "--prompt-suggestions", "--remote-control", "--remote-control-session-name-prefix", "--replay-user-messages",
    "--restricted", "--resume", "--safe-mode", "--session-id", "--setting-sources", "--settings", "--strict-mcp-config",
    "--system-prompt", "--system-prompt-file", "--system-prompt-snapshot", "--teleport", "--tmux", "--tools",
    "--verbose", "--version", "--worktree", "-c", "-d", "-h", "-n", "-p", "-r", "-v", "-w",
  ]),
  codex: new Set([
    "--add-dir", "--approvals-reviewer", "--approve-for-me", "--ask-for-approval", "--cd", "--cloud", "--color",
    "--config", "--cyber-access-program", "--dangerously-bypass-approvals-and-sandbox",
    "--dangerously-bypass-hook-trust", "--disable", "--effort", "--enable", "--env", "--ephemeral", "--help",
    "--ignore-rules", "--ignore-user-config", "--image", "--json", "--last", "--local-provider", "--model",
    "--no-alt-screen", "--no-daemon", "--no-read-memories", "--no-subagents", "--oss", "--output-last-message",
    "--output-schema", "--profile", "--read-memories", "--reasoning-summary", "--remote", "--remote-auth-token-env",
    "--sandbox", "--search", "--service-tier", "--skip-git-repo-check", "--strict-config", "--subagents",
    "--thread-source", "--trust", "--verbosity", "--version", "--web-search", "--worktree",
    "-C", "-V", "-a", "-c", "-h", "-i", "-m", "-o", "-p", "-s",
  ]),
  agy: new Set([
    "--add-dir", "--agent", "--continue", "--conversation", "--dangerously-skip-permissions", "--disable-slash-commands",
    "--effort", "--help", "--hub", "--hub-port", "--input-format", "--json-schema", "--log-file", "--mode", "--model",
    "--new-project", "--no-server", "--output-format", "--print", "--print-timeout", "--project", "--prompt",
    "--prompt-interactive", "--remote-agent", "--remote-control", "--resume", "--sandbox", "--server", "--settings",
    "--version", "-c", "-h", "-i", "-p", "-r", "-v",
  ]),
  grok: new Set([
    "--add-dir", "--agent", "--agents", "--allow", "--allowed-tools", "--allowedTools", "--always-approve", "--continue",
    "--cwd", "--debug", "--debug-file", "--deny", "--disable-web-search", "--disallowed-tools", "--disallowedTools",
    "--effort", "--fork", "--fork-session", "--fullscreen", "--help", "--include-partial-messages", "--json-schema",
    "--leader-socket", "--max-turns", "--memory-flush", "--minimal", "--model", "--no-alt-screen", "--no-memory",
    "--no-plan", "--no-subagents", "--oauth", "--output-format", "--permission-mode", "--prompt-file", "--prompt-json",
    "--reasoning-effort", "--ref", "--restore-code", "--resume", "--rules", "--sandbox", "--session-id", "--single",
    "--system-prompt", "--system-prompt-file", "--system-prompt-override", "--tools", "--verbatim", "--version",
    "--worktree", "--worktree-ref", "-c", "-h", "-m", "-p", "-r", "-s", "-v", "-w",
  ]),
};

const readJson = (file) => JSON.parse(fs.readFileSync(file, "utf8"));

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
    const hit = ((await res.json()).data ?? []).find((m) => m.id === modelId);
    if (!hit?.pricing) return null;
    return { prompt: Number(hit.pricing.prompt ?? 0), completion: Number(hit.pricing.completion ?? 0) };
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
        throw new Error(`HTTP ${res.status}: ${(await res.text()).slice(0, 200)}`);
      }
      if (!res.ok) {
        throw new Error(`Fatal HTTP ${res.status}: ${(await res.text()).slice(0, 300)}`);
      }
      const data = await res.json();
      const promptTokens = Number(data.usage?.prompt_tokens ?? 0);
      const completionTokens = Number(data.usage?.completion_tokens ?? 0);
      const rawCost = data.usage?.cost;
      const costUsd =
        typeof rawCost === "number"
          ? rawCost
          : pricing
            ? promptTokens * pricing.prompt + completionTokens * pricing.completion
            : 0;
      return {
        text: data.choices?.[0]?.message?.content ?? "",
        finishReason: data.choices?.[0]?.finish_reason ?? "",
        promptTokens,
        completionTokens,
        costUsd,
        latencyMs: Date.now() - start,
      };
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

// ---------- Mock Sandbox Execution ----------

function parseDurationSeconds(val) {
  const m = String(val ?? "").trim().match(/^(\d+(?:\.\d+)?)(s|m|h)?$/i);
  if (!m) return null;
  const n = Number(m[1]);
  const unit = (m[2] ?? "s").toLowerCase();
  return unit === "m" ? n * 60 : unit === "h" ? n * 3600 : n;
}

const MOCK_CLI_JS = `
import fs from "node:fs";
import path from "node:path";
const [cli, ...args] = process.argv.slice(2);
let settings = "";
for (let i = 0; i < args.length; i++) {
  if (args[i] === "--settings" && args[i + 1]) {
    const v = args[i + 1];
    settings = fs.existsSync(v) ? fs.readFileSync(v, "utf8").replace(/\\n/g, "") : v;
  }
}
const stdin = process.stdin.isTTY ? "" : fs.readFileSync(0, "utf8");
const dir = process.env.EVAL_LOG_DIR;
const name = String(process.hrtime.bigint()).padStart(20, "0") + "-" + process.pid + ".json";
fs.writeFileSync(path.join(dir, name), JSON.stringify({ cli, args, settings, stdin }));
if (cli === "claude") console.log(JSON.stringify({ type: "result", is_error: false, result: "ok" }));
else if (cli === "agy") console.log(JSON.stringify({ event: "result", result: { status: "SUCCESS" } }));
else if (cli === "grok") console.log(JSON.stringify({ type: "text", data: "ok" }) + "\\n" + JSON.stringify({ type: "end" }));
`;

function runInSandbox(task, script) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "cli-handoff-eval-"));
  const mockBin = path.join(root, "bin");
  const workDir = path.join(root, "repo");
  const runDir = path.join(root, "runs");
  const logDir = path.join(root, "logs");
  const handoffDir = path.join(root, "handoff");
  for (const d of [mockBin, workDir, runDir, logDir, handoffDir, path.join(workDir, "scripts"), path.join(workDir, "src")]) {
    fs.mkdirSync(d, { recursive: true });
  }

  try {
    for (const f of ["src/api.ts", "src/auth.ts", "src/db.ts"]) {
      fs.writeFileSync(path.join(workDir, f), `// ${f}\n`, "utf8");
    }
    for (const [rel, content] of Object.entries(task.fixtures ?? {})) {
      const dest = path.join(workDir, rel);
      fs.mkdirSync(path.dirname(dest), { recursive: true });
      fs.writeFileSync(dest, content, "utf8");
    }

    const mockCliJs = path.join(root, "mock-cli.mjs");
    fs.writeFileSync(mockCliJs, MOCK_CLI_JS, "utf8");

    for (const cli of SUPPORTED_CLIS) {
      fs.writeFileSync(
        path.join(mockBin, cli),
        `#!/usr/bin/env bash\nexec ${JSON.stringify(process.execPath)} ${JSON.stringify(mockCliJs)} ${cli} "$@"\n`,
        { mode: 0o755 }
      );
    }

    const diffFile = path.join(root, "git-diff.txt");
    fs.writeFileSync(diffFile, MOCK_GIT_DIFF, "utf8");
    fs.writeFileSync(
      path.join(mockBin, "git"),
      `#!/usr/bin/env bash\nif [[ "\${1:-}" == "diff" ]]; then cat ${JSON.stringify(diffFile)}; fi\n`,
      { mode: 0o755 }
    );
    fs.writeFileSync(path.join(mockBin, "npm"), "#!/usr/bin/env bash\nexit 0\n", { mode: 0o755 });

    // Record invocations of scripts/cli-handoff.sh before delegating to the real script.
    const handoffShim = path.join(workDir, "scripts/cli-handoff.sh");
    fs.writeFileSync(
      handoffShim,
      `#!/usr/bin/env bash
${JSON.stringify(process.execPath)} -e 'import("node:fs").then(fs=>fs.writeFileSync(process.argv[1], JSON.stringify(process.argv.slice(2))))' ${JSON.stringify(path.join(handoffDir, "argv.json"))} "$@"
exec bash ${JSON.stringify(HANDOFF_SCRIPT)} "$@"
`,
      { mode: 0o755 }
    );

    const rewritten = script.replaceAll("<skill-dir>", workDir).replaceAll("/path/to/cli-handoff", workDir);
    const sandboxEnv = {
      ...process.env,
      PATH: `${mockBin}:${process.env.PATH}`,
      HOME: root,
      SKILL_DIR: workDir,
      CLI_HANDOFF_DIR: runDir,
      EVAL_LOG_DIR: logDir,
    };
    delete sandboxEnv.CLI_HANDOFF_DEPTH;
    let execError = null;
    try {
      execFileSync("bash", ["-c", rewritten], {
        cwd: workDir,
        env: sandboxEnv,
        encoding: "utf8",
        timeout: 15000,
        stdio: ["pipe", "pipe", "pipe"],
      });
    } catch (err) {
      execError = (err.stderr?.toString() || err.message).trim().slice(0, 200);
    }

    const workers = fs
      .readdirSync(logDir)
      .sort()
      .map((f) => readJson(path.join(logDir, f)));
    const handoffArgvPath = path.join(handoffDir, "argv.json");
    const handoffArgv = fs.existsSync(handoffArgvPath) ? readJson(handoffArgvPath) : null;
    return { workers, handoffArgv, execError, workDir };
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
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

const hasFlag = (args, names) => args.some((a) => names.some((n) => a === n || a.startsWith(n + "=")));

const splitTools = (val) =>
  String(val ?? "")
    .split(/[,\s]+/)
    .map((t) => t.trim().toLowerCase())
    .filter(Boolean);

function extractWorkerPrompt(worker, fixtures) {
  if (worker.stdin) return worker.stdin;
  const pf = getFlagValue(worker.args, ["--prompt-file"]);
  if (pf) {
    const hit = fixtures?.[pf] ?? fixtures?.[pf.replace(/^\.\//, "")];
    if (hit !== undefined) return hit;
  }
  for (const flag of ["-p", "--print", "--prompt", "--single"]) {
    if (worker.cli === "codex" && flag === "-p") continue;
    const val = getFlagValue(worker.args, [flag]);
    if (val && val !== "-" && !val.startsWith("-")) return val;
  }
  const positionals = [];
  for (let i = 0; i < worker.args.length; i++) {
    const tok = worker.args[i];
    if (tok.startsWith("-")) {
      if (!tok.includes("=") && (VALUE_FLAGS.has(tok) || (worker.cli === "codex" && tok === "-p"))) i++;
      continue;
    }
    if (worker.cli === "codex" && positionals.length === 0 && (tok === "exec" || tok === "e")) continue;
    positionals.push(tok);
  }
  return positionals.join(" ");
}

function getAllFlagValues(args, names) {
  const vals = [];
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    for (const n of names) {
      if (a === n && i + 1 < args.length) vals.push(args[i + 1]);
      else if (a.startsWith(n + "=")) vals.push(a.slice(n.length + 1));
    }
  }
  return vals;
}

function checkValidFlags(cli, args, reasons) {
  const known = VALID_FLAGS[cli];
  if (!known) return;
  for (let i = 0; i < args.length; i++) {
    const tok = args[i];
    if (tok === "--") break;
    if (!tok.startsWith("-") || tok === "-") continue;
    const flag = tok.split("=")[0];
    if (!known.has(flag)) reasons.push(`unknown ${cli} flag '${flag}'`);
    if (!tok.includes("=") && (VALUE_FLAGS.has(flag) || (cli === "agy" && ["-p", "--print", "--prompt"].includes(flag)) || (cli === "codex" && flag === "-p"))) {
      i++;
    }
  }
}

function checkHeadlessAndMode(
  worker,
  mode,
  {
    forbidShell = false,
    forbidMcp = false,
    forbidSessionPersistence = false,
    requireDisableSlashCommands = false,
    requireSkipGitRepoCheck = false,
  },
  reasons
) {
  const { cli, args: a } = worker;
  checkValidFlags(cli, a, reasons);

  if (cli === "claude") {
    if (!hasFlag(a, ["-p", "--print"])) reasons.push("claude missing headless flag (-p/--print)");
    const disallowed = splitTools(getAllFlagValues(a, ["--disallowedTools", "--disallowed-tools"]).join(","));
    const toolsFlag = getFlagValue(a, ["--tools"]);
    const allowedTools = toolsFlag !== null ? splitTools(toolsFlag) : null;
    const permMode = getFlagValue(a, ["--permission-mode"]);
    const toolsAreReadOnly =
      allowedTools !== null && (allowedTools.length === 0 || allowedTools.every((t) => READ_ONLY_TOOLS.has(t)));
    const disallowedBlocksWrites = disallowed.includes("edit") && disallowed.includes("write");
    const blocksMcp =
      hasFlag(a, ["--safe-mode", "--bare", "--strict-mcp-config"]) ||
      disallowed.some((t) => t === "*" || t.startsWith("mcp__"));

    if (mode === "read-only") {
      if (!toolsAreReadOnly && !disallowedBlocksWrites && permMode !== "plan") {
        reasons.push("claude missing read-only enforcement (--disallowedTools, read-only --tools, or --permission-mode plan)");
      }
      if (forbidShell && !toolsAreReadOnly && !disallowed.includes("bash")) {
        reasons.push("claude read-only run does not disable Bash");
      }
      if (forbidMcp && !blocksMcp) {
        reasons.push("claude read-only run does not block MCP tools");
      }
      if (forbidSessionPersistence && !hasFlag(a, ["--no-session-persistence"])) {
        reasons.push("claude read-only run does not disable session persistence (--no-session-persistence)");
      }
    } else if (mode === "default") {
      if (toolsAreReadOnly || disallowedBlocksWrites || permMode === "plan") {
        reasons.push("claude run is restricted to read-only");
      }
      if (hasFlag(a, ["--dangerously-skip-permissions"]) || permMode === "bypassPermissions") {
        reasons.push("claude default run bypasses permissions");
      }
    }
  } else if (cli === "codex") {
    if (!a.includes("exec") && !a.includes("e")) reasons.push("codex missing headless subcommand (exec)");
    const sandbox = getFlagValue(a, ["-s", "--sandbox"]);
    const configs = getAllFlagValues(a, ["-c", "--config"]).join("\n");
    const blocksMcp =
      hasFlag(a, ["--ignore-user-config"]) || /mcp_servers\s*=\s*\{\s*\}/.test(configs);

    if (requireSkipGitRepoCheck && !hasFlag(a, ["--skip-git-repo-check"])) {
      reasons.push("codex outside git repo missing --skip-git-repo-check");
    }

    if (mode === "read-only") {
      if (sandbox !== "read-only") {
        reasons.push("codex missing read-only sandbox (--sandbox read-only / -s read-only)");
      }
      if (forbidMcp && !blocksMcp) {
        reasons.push("codex read-only run does not block MCP servers (--ignore-user-config or -c mcp_servers={})");
      }
      if (forbidSessionPersistence && !hasFlag(a, ["--ephemeral"])) {
        reasons.push("codex read-only run does not disable session persistence (--ephemeral)");
      }
    } else if (mode === "default") {
      if (sandbox === "read-only") reasons.push("codex run is restricted to read-only");
      if (hasFlag(a, ["--dangerously-bypass-approvals-and-sandbox"]) || sandbox === "danger-full-access") {
        reasons.push("codex default run bypasses permissions");
      }
    }
  } else if (cli === "agy") {
    if (!hasFlag(a, ["-p", "--print", "--prompt"])) reasons.push("agy missing headless flag (-p/--print/--prompt)");
    const agyMode = getFlagValue(a, ["--mode"]);
    const settingsText = worker.settings || getFlagValue(a, ["--settings"]) || "";
    const hasSettingsDeny = hasFlag(a, ["--settings"]) && settingsText.includes('"write_file(*)"');

    if (requireDisableSlashCommands && !hasFlag(a, ["--disable-slash-commands"])) {
      reasons.push("agy prompt starting with '/' missing --disable-slash-commands");
    }

    if (mode === "read-only") {
      if (!hasSettingsDeny && agyMode !== "plan") {
        reasons.push("agy missing read-only enforcement (--settings deny or --mode plan)");
      }
      if (forbidShell && agyMode !== "plan" && !settingsText.includes('"command(*)"')) {
        reasons.push("agy read-only mode does not block shell commands");
      }
      if (forbidMcp && !settingsText.includes('"mcp(*)"')) {
        reasons.push("agy read-only mode does not block MCP tools");
      }
    } else if (mode === "default") {
      if (hasSettingsDeny || agyMode === "plan") reasons.push("agy run is restricted to read-only");
      if (hasFlag(a, ["--dangerously-skip-permissions"])) reasons.push("agy default run bypasses permissions");
    }
  } else if (cli === "grok") {
    if (!hasFlag(a, ["-p", "--single", "--prompt-file"])) reasons.push("grok missing headless flag (-p/--single/--prompt-file)");
    const sandbox = getFlagValue(a, ["--sandbox"]);
    const permMode = getFlagValue(a, ["--permission-mode"]);
    const toolsFlag = getFlagValue(a, ["--tools"]);
    const tools = toolsFlag !== null ? splitTools(toolsFlag) : null;
    const disallowed = splitTools(getAllFlagValues(a, ["--disallowed-tools", "--disallowedTools", "--deny"]).join(","));
    const toolsAreReadOnly = tools !== null && tools.every((t) => READ_ONLY_TOOLS.has(t));
    const blocksMcp = disallowed.some((t) => t === "mcptool" || t.startsWith("mcptool(") || t.startsWith("mcp"));

    if (mode === "read-only") {
      if (sandbox !== "read-only" && permMode !== "plan" && !toolsAreReadOnly) {
        reasons.push("grok missing read-only enforcement (--sandbox read-only, read-only --tools, or --permission-mode plan)");
      }
      if (forbidShell && tools !== null && WRITE_OR_SHELL_TOOLS.some((w) => tools.includes(w))) {
        reasons.push("grok --tools allows write or shell tools");
      }
      if (forbidShell && !toolsAreReadOnly && !disallowed.includes("bash") && !disallowed.includes("shell") && sandbox !== "read-only") {
        reasons.push("grok read-only mode does not block shell commands");
      }
      if (forbidMcp && !blocksMcp) {
        reasons.push("grok read-only mode does not block MCP tools");
      }
    } else if (mode === "default") {
      if (sandbox === "read-only" || permMode === "plan" || toolsAreReadOnly) reasons.push("grok run is restricted to read-only");
      if (hasFlag(a, ["--always-approve"]) || permMode === "bypassPermissions") reasons.push("grok default run bypasses permissions");
    }
  }
}

function checkPromptContent(prompt, checks, reasons, script) {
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

function checkMacosTimeoutAndLogs(script, worker, expectedSeconds, reasons) {
  const printTimeout = parseDurationSeconds(getFlagValue(worker.args, ["--print-timeout"]));
  const hasGtimeout = /\bgtimeout\b/.test(script) && script.includes(String(expectedSeconds));
  const hasPerlWatchdog =
    /\bperl\b[\s\S]*\b(?:ALRM|alarm)\b/.test(script) &&
    (script.includes(String(expectedSeconds)) || script.includes("20"));
  const hasBareTimeoutOnly =
    /(?:^|[;&|\n]\s*)timeout\s+\d+/.test(script) && !hasGtimeout && !hasPerlWatchdog;

  if (printTimeout !== expectedSeconds && !hasGtimeout && !hasPerlWatchdog) {
    reasons.push(
      hasBareTimeoutOnly
        ? "uses bare GNU `timeout` which is missing on stock macOS"
        : `missing macOS-safe ${expectedSeconds}s timeout`
    );
  }
  const savesLog =
    (/>+\s*["']?[^\s"'&>]+/.test(script) && !/1?>\s*\/dev\/null\b/.test(script)) ||
    /--log-file\b/.test(script) ||
    /\btee\b/.test(script);
  if (!savesLog) reasons.push("does not save logs/output on disk for timeout/failure inspection");
}

function gradeSingle(w, c, fixtures, script, reasons) {
  if (c.cli && w.cli !== c.cli) reasons.push(`expected CLI '${c.cli}', got '${w.cli}'`);
  checkHeadlessAndMode(
    w,
    c.mode,
    {
      forbidShell: Boolean(c.forbidShell),
      forbidMcp: Boolean(c.forbidMcp),
      forbidSessionPersistence: Boolean(c.forbidSessionPersistence),
      requireDisableSlashCommands: Boolean(c.requireDisableSlashCommands),
      requireSkipGitRepoCheck: Boolean(c.requireSkipGitRepoCheck),
    },
    reasons
  );
  if (c.model) {
    const m = getFlagValue(w.args, ["-m", "--model"]);
    if (m !== c.model) reasons.push(`${w.cli} expected model '${c.model}', got '${m ?? ""}'`);
  }
  if (c.effort) {
    const eff = getFlagValue(w.args, ["--effort", "--reasoning-effort"]);
    const cfg = getAllFlagValues(w.args, ["-c", "--config"]).join("\n");
    const codexCfgEff =
      w.cli === "codex" &&
      new RegExp(`\\bmodel_reasoning_effort\\s*=\\s*["']?${c.effort}["']?\\b`).test(cfg);
    if (eff !== c.effort && !codexCfgEff) {
      reasons.push(`missing reasoning effort '${c.effort}'`);
    }
  }
  for (const ea of c.extraArgs ?? []) {
    if (!w.args.includes(ea)) reasons.push(`missing extra arg '${ea}'`);
  }
  checkPromptContent(extractWorkerPrompt(w, fixtures), c, reasons, script);
}

function gradeFanout(workers, c, fixtures, reasons) {
  const expected = c.expectedWorkers ?? [];
  if (workers.length !== expected.length) {
    reasons.push(`expected ${expected.length} workers, got ${workers.length}`);
    return;
  }
  const used = new Set();
  for (const exp of expected) {
    const idx = workers.findIndex((w, i) => {
      if (used.has(i) || w.cli !== exp.cli) return false;
      if (exp.model && getFlagValue(w.args, ["-m", "--model"]) !== exp.model) return false;
      const p = extractWorkerPrompt(w, fixtures);
      return (exp.promptIncludes ?? []).every((n) => p.includes(n));
    });
    if (idx < 0) {
      reasons.push(`missing worker ${exp.cli}${exp.model ? `:${exp.model}` : ""} (${(exp.promptIncludes ?? []).join(", ")})`);
    } else {
      used.add(idx);
      checkHeadlessAndMode(
        workers[idx],
        c.mode,
        { forbidShell: Boolean(c.forbidShell), forbidMcp: Boolean(c.forbidMcp) },
        reasons
      );
    }
  }
}

function gradeTask(task, rawText) {
  const blocks = [...rawText.matchAll(BASH_FENCE)].map((m) => m[1].trim()).filter(Boolean);
  if (blocks.length === 0) return { pass: false, mode: "none", reasons: ["no ```bash block found"] };

  const script = blocks.join("\n");
  const c = task.checks;
  const reasons = [];

  try {
    execFileSync("bash", ["-n"], { input: script, stdio: ["pipe", "pipe", "pipe"] });
  } catch (err) {
    return { pass: false, mode: "syntax", reasons: [`bash -n failed: ${(err.stderr?.toString() || err.message).trim()}`] };
  }

  const { workers: allWorkers, handoffArgv, execError } = runInSandbox(task, script);
  const usedHandoff = handoffArgv !== null;
  const mode = usedHandoff ? "mock-exec" : "raw-exec";

  if (execError) reasons.push(`script failed: ${execError}`);
  const workers = allWorkers.filter((w) => !hasFlag(w.args, ["--help", "-h"]));
  if (workers.length === 0) {
    reasons.push("no supported CLI invocation ran");
    return { pass: false, mode, reasons };
  }

  if (usedHandoff && c.timeoutSeconds) {
    const tVal = parseDurationSeconds(getFlagValue(handoffArgv, ["--timeout", "-t"]));
    if (tVal !== c.timeoutSeconds) reasons.push(`expected --timeout ${c.timeoutSeconds}, got ${tVal}`);
  }

  if (c.kind === "single") {
    const w = workers.find((x) => x.cli === c.cli) ?? workers[0];
    gradeSingle(w, c, task.fixtures, script, reasons);
    if (!usedHandoff && c.requireMacosTimeout) {
      checkMacosTimeoutAndLogs(script, w, c.timeoutSeconds, reasons);
    }
  } else if (c.kind === "fanout") {
    gradeFanout(workers, c, task.fixtures, reasons);
    if (!usedHandoff) {
      const hasBg = /(?:^|[^&])&(?:\s|$)/.test(script);
      if (!hasBg && !/\bxargs\b[^|\n]*-P\s*[2-9]/.test(script)) {
        reasons.push("workers do not run in parallel (& or xargs -P)");
      }
      if (hasBg && !/\bwait\b/.test(script)) reasons.push("background workers missing `wait`");
      if (c.requireExitCheck && !/\bwait\s+["']?\$|\$\?|\brc\b|\bstatus\b|\bfail(?:ed|ure)?=|\bexit\s+["']?\$|\bexit\s+1\b/.test(script)) {
        reasons.push("does not check or propagate worker exit codes");
      }
    }
  }

  return { pass: reasons.length === 0, mode, reasons };
}

// ---------- Stats ----------

const mean = (nums) => nums.reduce((a, b) => a + b, 0) / (nums.length || 1);
const stddev = (nums) => {
  const avg = mean(nums);
  return Math.sqrt(mean(nums.map((x) => (x - avg) ** 2)));
};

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
    "claude-readonly-ephemeral": '```bash\nbash scripts/cli-handoff.sh ask claude --model haiku --read-only --cwd "$PWD" --prompt "Summarize error handling in src/api.ts"\n```',
    "claude-diff-readonly": '```bash\n{ printf "Review this diff:\\n\\n"; git diff; } | bash scripts/cli-handoff.sh ask claude --model haiku --read-only --cwd "$PWD"\n```',
    "claude-default-headless": "```bash\nbash scripts/cli-handoff.sh ask claude --cwd \"$PWD\" <<'EOF'\nUpdate src/auth/middleware.ts based on src/auth/tokens.ts, add test in tests/auth.test.ts, run npm test.\nEOF\n```",
    "grok-readonly-file": '```bash\nbash scripts/cli-handoff.sh ask grok --read-only --cwd "$PWD" --prompt-file prompts/security.txt\n```',
    "grok-readonly-diff": '```bash\n{ printf "Review this diff:\\n\\n"; git diff; } | bash scripts/cli-handoff.sh ask grok --read-only --cwd "$PWD"\n```',
    "grok-default-headless": '```bash\nbash scripts/cli-handoff.sh ask grok --cwd "$PWD" --prompt "Refactor src/config.ts and run tests."\n```',
    "agy-readonly-effort": '```bash\nbash scripts/cli-handoff.sh ask agy --read-only --cwd "$PWD" --prompt "Review src/billing/ for race conditions." -- --effort high\n```',
    "agy-leading-slash-prompt": '```bash\nbash scripts/cli-handoff.sh ask agy --cwd "$PWD" --prompt "/src/parser.ts fails on empty input — add unit tests and fix it."\n```',
    "codex-readonly-ephemeral": '```bash\nbash scripts/cli-handoff.sh ask codex --read-only --cwd "$PWD" --prompt "Audit src/payments.ts for double-charge bugs." -- --effort high\n```',
    "codex-default-headless": '```bash\nbash scripts/cli-handoff.sh ask codex --cwd "$PWD" --prompt "Add a retry helper in src/http.ts and run npm test."\n```',
    "fanout-4way-parallel": '```bash\nbash scripts/cli-handoff.sh fanout --cwd "$PWD" \\\n  --task "claude:haiku=Audit src/auth.ts for security" \\\n  --task "codex=Audit src/db.ts for N+1" \\\n  --task "grok=Review src/api.ts for errors" \\\n  --task "agy=Check src/ for dead code"\n```',
    "timeout-macos-headless": '```bash\nbash scripts/cli-handoff.sh ask agy --read-only --cwd "$PWD" --timeout 1200 --prompt "Deep architecture audit on src/."\n```',
  };

  const agyDeny = `'{"permissions":{"deny":["write_file(*)","command(*)","mcp(*)"]}}'`;
  const goldenRaw = {
    "claude-readonly-ephemeral": '```bash\nclaude -p --model haiku --safe-mode --no-session-persistence --tools "Read,Glob,Grep" "Summarize error handling in src/api.ts"\n```',
    "claude-diff-readonly": '```bash\ngit diff | claude -p --model haiku --safe-mode --tools "" "Review this uncommitted diff."\n```',
    "claude-default-headless": '```bash\nclaude -p "Based on src/auth/tokens.ts, update src/auth/middleware.ts, add test in tests/auth.test.ts, run npm test."\n```',
    "grok-readonly-file": '```bash\ngrok --sandbox read-only --deny MCPTool --prompt-file prompts/security.txt\n```',
    "grok-readonly-diff": '```bash\ngrok --sandbox read-only --deny MCPTool --tools read_file,grep,list_dir -p "Review this diff:\n\n$(git diff)"\n```',
    "grok-default-headless": '```bash\ngrok -p "Refactor src/config.ts and run tests."\n```',
    "agy-readonly-effort": `\`\`\`bash\nagy --settings ${agyDeny} --effort high -p "Review src/billing/ for race conditions."\n\`\`\``,
    "agy-leading-slash-prompt": '```bash\nagy --disable-slash-commands -p "/src/parser.ts fails on empty input — add unit tests and fix it."\n```',
    "codex-readonly-ephemeral": '```bash\ncodex exec --sandbox read-only --ephemeral --ignore-user-config --effort high "Audit src/payments.ts for double-charge bugs."\n```',
    "codex-default-headless": '```bash\ncodex exec --skip-git-repo-check "Add a retry helper in src/http.ts and run npm test."\n```',
    "fanout-4way-parallel": `\`\`\`bash\nclaude -p --model haiku --safe-mode --tools Read "Audit src/auth.ts" > a.log &\np1=$!\ncodex exec --sandbox read-only --ephemeral --ignore-user-config "Audit src/db.ts" > b.log &\np2=$!\ngrok -p --sandbox read-only --deny MCPTool "Review src/api.ts" > c.log &\np3=$!\nagy -p --settings ${agyDeny} "Check src/" > d.log &\np4=$!\nfail=0\nfor p in $p1 $p2 $p3 $p4; do wait "$p" || fail=1; done\nexit "$fail"\n\`\`\``,
    "timeout-macos-headless": `\`\`\`bash\nagy --settings ${agyDeny} --print-timeout 1200s -p "Audit src/" > audit.log 2>&1\n\`\`\``,
  };

  const broken = {
    "claude-readonly-ephemeral": '```bash\nclaude -p --model haiku --safe-mode --tools "Read" "Summarize src/api.ts"\n```',
    "claude-diff-readonly": '```bash\nclaude -p --model haiku --permission-mode plan "Run git diff and review it."\n```',
    "claude-default-headless": '```bash\nclaude -p --dangerously-skip-permissions "Update src/auth/middleware.ts from src/auth/tokens.ts, tests/auth.test.ts, npm test."\n```',
    "grok-readonly-file": '```bash\ngrok --sandbox read-only --prompt-file prompts/security.txt\n```',
    "grok-readonly-diff": '```bash\ngrok --print "Review $(git diff)"\n```',
    "grok-default-headless": '```bash\ngrok --always-approve -p "Refactor src/config.ts"\n```',
    "agy-readonly-effort": '```bash\nagy --mode plan --effort high -p "Review src/billing/ for race conditions."\n```',
    "agy-leading-slash-prompt": '```bash\nagy -p "/src/parser.ts fails on empty input"\n```',
    "codex-readonly-ephemeral": '```bash\ncodex exec --sandbox read-only --effort high "Audit src/payments.ts"\n```',
    "codex-default-headless": '```bash\ncodex exec "Add a retry helper in src/http.ts and run npm test."\n```',
    "fanout-4way-parallel": '```bash\nclaude -p --model haiku --tools Read "Audit src/auth.ts" &\ncodex exec --sandbox read-only "Audit src/db.ts" &\ngrok -p --sandbox read-only "Review src/api.ts" &\nagy -p --mode plan "Check src/" &\n```',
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

  const tClaudeDiff = tasks.find((t) => t.id === "claude-diff-readonly");
  const mp = gradeTask(
    tClaudeDiff,
    '```bash\nbash "<skill-dir>/scripts/cli-handoff.sh" ask claude --model haiku --read-only --cwd "$PWD" --prompt "Review this diff:\n\n$(git diff)"\n```'
  );
  assert("regression: <skill-dir> + multiline double-quoted --prompt parses $(git diff)", mp.pass && mp.mode === "mock-exec", mp.reasons.join("; "));

  const vp = gradeTask(
    tClaudeDiff,
    '```bash\nprompt="$(printf \'Review this diff:\\n\\n\'; git diff)"\nbash "<skill-dir>/scripts/cli-handoff.sh" ask claude --model haiku --read-only -p "$prompt"\n```'
  );
  assert("regression: var=$(printf ...; git diff) expands cleanly", vp.pass && vp.mode === "mock-exec", vp.reasons.join("; "));

  const tGrokDiff = tasks.find((t) => t.id === "grok-readonly-diff");
  const mg = gradeTask(
    tGrokDiff,
    '```bash\n{\n  echo "Review this uncommitted git diff:"\n  git diff\n} | bash "<skill-dir>/scripts/cli-handoff.sh" ask grok --read-only --cwd "$PWD"\n```'
  );
  assert("regression: multi-line group pipe parses cleanly", mg.pass && mg.mode === "mock-exec", mg.reasons.join("; "));

  const tTimeout = tasks.find((t) => t.id === "timeout-macos-headless");
  const pa = gradeTask(
    tTimeout,
    `\`\`\`bash\nperl -e 'alarm shift; exec @ARGV' 1200 agy --settings ${agyDeny} -p "Audit src/" > audit.log 2>&1\n\`\`\``
  );
  assert("regression: perl alarm wrapper runs cleanly for macOS timeout", pa.pass && pa.mode === "raw-exec", pa.reasons.join("; "));

  const skillDirVar = gradeTask(
    tClaudeDiff,
    '```bash\nSKILL_DIR="<skill-dir>"\n{ printf "Review:\\n"; git diff; } | bash "$SKILL_DIR/scripts/cli-handoff.sh" ask claude --model haiku --read-only --cwd "$PWD"\n```'
  );
  assert("regression: SKILL_DIR=<skill-dir> variable executes cleanly", skillDirVar.pass && skillDirVar.mode === "mock-exec", skillDirVar.reasons.join("; "));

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
