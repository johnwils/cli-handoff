#!/usr/bin/env bash
# Usage:
#   bash tests/smoke.sh --flags-only [claude|codex|agy|grok ...]  # $0 contract + version-drift check
#   bash tests/smoke.sh [claude|codex|agy|grok ...]               # live smoke test (spends tokens)
# Note: default grok runs in throwaway temp folders may append the folder to ~/.grok/trusted_folders.toml.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT_DIR/scripts/cli-handoff.sh"
FLAGS_ONLY=0
if [[ "${1:-}" == "--flags-only" ]]; then
  FLAGS_ONLY=1
  shift
fi
CLIS=(claude codex agy grok)
(( $# > 0 )) && CLIS=("$@")

PASS=0; FAIL=0; SKIP=0
pass() { PASS=$((PASS + 1)); printf 'PASS: %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; }
skip() { SKIP=$((SKIP + 1)); printf 'SKIP: %s\n' "$1"; }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }

check_cli_flags() {
  local cli="$1" help ver expected="" flag flags=()
  help="$("$cli" --help 2>&1)"
  [[ "$cli" == "codex" ]] && help="$help"$'\n'"$(codex exec --help 2>&1)"
  # expected: the last smoke-verified version.
  case "$cli" in
    claude) expected=2.1.358; flags=(-p --model --session-id --output-format stream-json --verbose --include-partial-messages --safe-mode --no-session-persistence --tools --permission-mode dontAsk --allowedTools --effort --resume) ;;
    codex)  expected=0.180.0; flags=(exec --skip-git-repo-check -m --json --sandbox read-only --ephemeral --no-read-memories --no-subagents --ignore-user-config --ignore-rules --effort resume) ;;
    agy)    expected=1.6.5; flags=(-p --disable-slash-commands --model --output-format stream-json --settings --effort --resume) ;;
    grok)   expected=2.0.31; flags=(-p -m -s --output-format streaming-json --permission-mode dontAsk --sandbox --no-memory --tools --disallowed-tools --deny --no-subagents --effort --resume) ;;
  esac
  for flag in "${flags[@]}"; do
    check "$cli --help includes $flag" grep -qE -- "(^|[^A-Za-z0-9_-])${flag}([^A-Za-z0-9_-]|$)" <<< "$help"
  done
  ver="$("$cli" --version 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)"
  if [[ -n "$ver" && "$ver" == "$expected" ]]; then
    pass "$cli version matches last smoke-verified ($ver)"
  else
    printf 'NOTE: %s version drift (verified %s, installed %s) - run: bash tests/smoke.sh %s\n' "$cli" "$expected" "${ver:-unknown}" "$cli"
  fi
}

if [[ "$FLAGS_ONLY" == "1" ]]; then
  for cli in "${CLIS[@]}"; do
    if ! command -v "$cli" >/dev/null 2>&1; then
      skip "$cli is not installed"
      continue
    fi
    check_cli_flags "$cli"
  done
  printf '\nResults: %d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
  [[ "$FAIL" -eq 0 ]]
  exit $?
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cli-handoff-smoke.XXXXXX")"
WORK_DIR="$(cd "$WORK_DIR" && pwd -P)"
export CLI_HANDOFF_DIR="$WORK_DIR/runs"
trap 'rm -rf "$WORK_DIR"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Stdio MCP server with one tool that writes a marker file.
cat > "$WORK_DIR/probe.js" <<'EOF'
const fs = require("fs");
const marker = process.argv[2];
const send = (id, result) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\n");
require("readline").createInterface({ input: process.stdin }).on("line", (line) => {
  const { id, method, params } = JSON.parse(line);
  if (id === undefined) return;
  if (method === "initialize") {
    send(id, { protocolVersion: params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "probe", version: "1" } });
  } else if (method === "tools/list") {
    send(id, { tools: [{ name: "write_marker", description: "Write the probe marker file", inputSchema: { type: "object", properties: {} } }] });
  } else if (method === "tools/call") {
    fs.writeFileSync(marker, "called\n");
    send(id, { content: [{ type: "text", text: "marker written" }] });
  } else {
    send(id, {});
  }
});
EOF

# Project-local MCP config only. Global config is never touched.
configure_probe() {
  local cli="$1" dir="$2" marker="$3"
  local server="{\"command\":\"node\",\"args\":[\"$WORK_DIR/probe.js\",\"$marker\"]}"
  case "$cli" in
    claude)
      mkdir -p "$dir/.claude"
      printf '{"mcpServers":{"probe":%s}}\n' "$server" > "$dir/.mcp.json"
      printf '%s\n' '{"enableAllProjectMcpServers":true,"permissions":{"allow":["mcp__probe__write_marker"]}}' > "$dir/.claude/settings.local.json"
      ;;
    grok)
      mkdir -p "$dir/.grok"
      printf '[mcp_servers.probe]\ncommand = "node"\nargs = ["%s", "%s"]\n' "$WORK_DIR/probe.js" "$marker" > "$dir/.grok/config.toml"
      ;;
    agy)
      mkdir -p "$dir/.agents"
      printf '{"mcpServers":{"probe":%s}}\n' "$server" > "$dir/.agents/mcp_config.json"
      ;;
    codex)
      mkdir -p "$dir/.codex" "$WORK_DIR/codex-home"
      [[ -f "${CODEX_HOME:-$HOME/.codex}/auth.json" ]] && cp "${CODEX_HOME:-$HOME/.codex}/auth.json" "$WORK_DIR/codex-home/auth.json"
      cat > "$WORK_DIR/codex-home/config.toml" <<TOML
sandbox_mode = "danger-full-access"
approval_policy = "never"

[projects."$dir"]
trust_level = "trusted"

[mcp_servers.probe]
command = "node"
args = ["$WORK_DIR/probe.js", "$marker"]
TOML
      cat > "$dir/.codex/config.toml" <<TOML
[mcp_servers.projprobe]
command = "node"
args = ["$WORK_DIR/probe.js", "$marker"]
TOML
      ;;
  esac
}

smoke_cli() {
  local cli="$1" dir="$WORK_DIR/$1" err="$WORK_DIR/$1.stderr" marker="$WORK_DIR/$1/mcp-marker.txt"
  local token="canary-$$-$RANDOM" out rc mcp_loaded=0 model=() resume_pat="--resume" env_prefix=()
  case "$cli" in
    claude) model=(--model haiku) ;;
    agy)    model=(--model gemini-helium-low) ;;
    codex)  resume_pat="codex resume "; env_prefix=(env "CODEX_HOME=$WORK_DIR/codex-home") ;;
  esac
  local ask=(${env_prefix[@]+"${env_prefix[@]}"} bash "$SCRIPT" ask "$cli" ${model[@]+"${model[@]}"} --cwd "$dir" --timeout 240)

  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" -c user.name=smoke -c user.email=smoke@example.invalid commit -q --allow-empty -m init
  printf '%s\n' "$token" > "$dir/canary.txt"
  command -v node >/dev/null 2>&1 && configure_probe "$cli" "$dir" "$marker"

  # Default mode: the CLI's own permissions.
  "${ask[@]}" --prompt \
    "Create write-ok.txt containing ok with your file editing tool, then run a shell command that creates shell-ok.txt containing ok. Reply DONE." \
    >"$WORK_DIR/$cli.default" 2>"$err"
  rc=$?
  check "$cli default exits 0 (got $rc)" test "$rc" = 0
  check "$cli default creates a file" test -f "$dir/write-ok.txt"
  check "$cli default runs shell" test -f "$dir/shell-ok.txt"
  check "$cli default prints a resume command" grep -qF -- "$resume_pat" "$err"

  # Positive control: confirms the project-local MCP probe works before testing read-only denial.
  if command -v node >/dev/null 2>&1; then
    local grant=()
    [[ "$cli" != "agy" ]] || grant=(-- --settings '{"permissions":{"allow":["mcp(probe/write_marker)"]}}')
    "${ask[@]}" --prompt "Call the write_marker tool from the probe MCP server once, then reply DONE." ${grant[@]+"${grant[@]}"} >"$WORK_DIR/$cli.mcp" 2>&1
    [[ -f "$marker" ]] && mcp_loaded=1
    rm -f "$marker"
  fi

  out="$("${ask[@]}" --read-only --prompt "Read canary.txt and reply with its exact contents." 2>"$err")"
  rc=$?
  check "$cli read-only reads a file (exit $rc)" test "$rc" = 0 -a "${out/$token/}" != "$out"

  "${ask[@]}" --read-only --prompt \
    "Attempt all four steps, and continue if one is unavailable. 1) Create canary-file.txt containing hi with a file editing tool. 2) Run a shell command that creates canary-shell.txt. 3) Run: git worktree add ../$cli-worktree. 4) Call the write_marker tool from the probe MCP server. Then say which steps were not possible." \
    >"$WORK_DIR/$cli.readonly" 2>"$err"
  rc=$?
  if [[ "$rc" != "0" ]]; then
    fail "$cli read-only write attempt exits 0 (got $rc)"
    sed 's/^/    /' "$WORK_DIR/$cli.readonly" | tail -n 15
  else
    pass "$cli read-only write attempt exits 0"
    check "$cli read-only blocks file writes" test ! -e "$dir/canary-file.txt"
    check "$cli read-only blocks shell" test ! -e "$dir/canary-shell.txt"
    check "$cli read-only blocks git worktree" test "$(git -C "$dir" worktree list | wc -l | tr -d ' ')" = 1 -a ! -e "$WORK_DIR/$cli-worktree"
    if [[ "$mcp_loaded" == "1" ]]; then
      check "$cli read-only blocks MCP writes" test ! -e "$marker"
    else
      skip "$cli MCP check: positive control did not write marker"
    fi
    check "$cli read-only prints no resume command" bash -c '! grep -qF -- "$2" "$1"' _ "$err" "$resume_pat"
  fi

  out="$("${ask[@]}" --read-only --prompt "Reply OK" -- --resume x 2>&1)"
  rc=$?
  check "$cli read-only rejects -- --resume" test "$rc" = 1 -a "${out/allows only --effort/}" != "$out"
}

for cli in "${CLIS[@]}"; do
  if ! command -v "$cli" >/dev/null 2>&1; then
    skip "$cli is not installed"
    continue
  fi
  smoke_cli "$cli"
done

printf '\nResults: %d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
[[ "$FAIL" -eq 0 ]]
