#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT_DIR/scripts/cli-handoff.sh"

PASS=0
FAIL=0

unset CLI_HANDOFF_DEPTH CLI_HANDOFF_DIR

TMP_BASE="${TMPDIR:-/tmp}"
TMP_BASE="${TMP_BASE%/}"
MOCK_DIR="$(mktemp -d "$TMP_BASE/cli-handoff-mocks.XXXXXX")"
WORK_DIR="$(mktemp -d "$TMP_BASE/cli-handoff-work.XXXXXX")"

cleanup() {
  rm -rf "$MOCK_DIR" "$WORK_DIR"
}
trap cleanup EXIT INT TERM

for cli in claude agy grok; do
  cat > "$MOCK_DIR/$cli" <<EOF
#!/usr/bin/env bash
printf 'CLI=%s\n' "$cli"
printf 'CWD=%s\n' "\$PWD"
printf 'CLAUDECODE=%s\n' "\${CLAUDECODE:-unset}"
printf 'CLAUDE_CODE_EFFORT_LEVEL=%s\n' "\${CLAUDE_CODE_EFFORT_LEVEL:-unset}"
printf 'CLI_HANDOFF_DEPTH=%s\n' "\${CLI_HANDOFF_DEPTH:-unset}"
idx=1
prev=""
for arg in "\$@"; do
  printf 'ARG%d=%s\n' "\$idx" "\$arg"
  if [[ "\$prev" == "--settings" && -f "\$arg" ]]; then
    printf 'SETTINGS=%s\n' "\$(tr -d '\n' < "\$arg")"
  fi
  prev="\$arg"
  idx=\$((idx + 1))
done
stdin_data=""
if [[ ! -t 0 ]]; then
  raw_stdin="\$(cat; printf X)"
  stdin_data="\${raw_stdin%X}"
  if [[ -n "\$stdin_data" ]]; then
    printf 'STDIN=%s\n' "\$stdin_data"
    printf 'STDIN_LEN=%d\n' "\${#stdin_data}"
  fi
fi
payload="\$* \$stdin_data"
if [[ "\$payload" == *"__GRANDCHILD__"* ]]; then
  target="\${payload#*__GRANDCHILD__}"
  target="\${target%%[[:space:]]*}"
  sleep 30 &
  grandchild_pid=\$!
  printf '%s %s\n' "\$\$" "\$grandchild_pid" > "\$target"
  wait "\$grandchild_pid"
fi
if [[ "\$payload" == *"__TOUCH__"* ]]; then
  touch_target="\${payload#*__TOUCH__}"
  touch_target="\${touch_target%%[[:space:]]*}"
  printf '%s\n' "\$\$" > "\$touch_target"
  sleep 10
fi
if [[ "\$payload" == *"__STREAM__"* ]]; then
  printf '%s\n' '{"type":"text","data":"Hello "}' '{"type":"text","data":"stream"}' '{"type":"tool_call","title":"read_file","rawInput":{"path":"a.txt"}}' '{"type":"end"}'
  echo WARN-SANDBOX >&2
fi
if [[ "\$payload" == *"__CLAUDE_STREAM__"* ]]; then
  printf '%s\n' '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Claude "}}}' '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"a.txt"}}]}}' '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"live"}}}' '{"type":"result","is_error":false}'
  echo WARN-CLAUDE >&2
fi
if [[ "\$payload" == *"__CLAUDE_IS_ERROR__"* ]]; then
  printf '%s\n' '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"partial "}}}' '{"type":"result","is_error":true,"result":"Prompt is too long"}'
  echo WARN-CLAUDE-ERR >&2
  exit 0
fi
if [[ "\$payload" == *"__AGY_STREAM__"* ]]; then
  printf '%s\n' '{"event":"init","conversation_id":"conv-test-123"}' '{"event":"step_update","step_update":{"state":"ACTIVE","step_type":"tool","tool_name":"read_file","tool_info":{"name":"read_file","parameters":{"Path":"a.txt"}}}}' '{"event":"step_update","step_update":{"state":"ACTIVE","step_type":"agent_response","text_delta":"Agy "}}' '{"event":"step_update","step_update":{"state":"DONE","step_type":"agent_response","text_delta":"live\n"}}' '{"event":"result","result":{"status":"SUCCESS"}}'
  echo WARN-AGY >&2
fi
if [[ "\$payload" == *"__CLAUDE_NODELTA__"* ]]; then
  printf '%s\n' '{"type":"result","is_error":false,"result":"Total cost: \$0.01"}'
fi
if [[ "\$payload" == *"__PARTIAL__"* ]]; then
  printf '%s\n' '{"type":"text","data":"partial-text"}'
  echo TIMEOUT-STDERR >&2
  sleep 10
fi
if [[ "\$payload" == *"__GROK_ERROR__"* ]]; then
  printf '%s\n' '{"type":"text","data":"partial "}' '{"type":"error","message":"model overloaded"}' '{"type":"end"}'
fi
if [[ "\$payload" == *"__AGY_ERROR__"* ]]; then
  printf '%s\n' '{"event":"result","result":{"status":"ERROR","error":"quota exhausted"}}'
fi
if [[ "\$payload" == *"__AGY_BAD_EVENT__"* ]]; then
  printf '%s\n' '{"event":"step_update","step_update":"boom"}'
fi
if [[ "\$payload" == *"__SLEEP__"* ]]; then
  sleep 10
fi
if [[ "\$payload" == *"__FAIL__"* ]]; then
  exit 7
fi
EOF
  chmod +x "$MOCK_DIR/$cli"
done

export PATH="$MOCK_DIR:$PATH"
export CLI_HANDOFF_DIR="$WORK_DIR/runs"

reset_runs() {
  rm -rf "$CLI_HANDOFF_DIR"
  mkdir -p "$CLI_HANDOFF_DIR"
}

count_runs() {
  find "$CLI_HANDOFF_DIR" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' '
}

first_root() {
  find "$CLI_HANDOFF_DIR" -mindepth 1 -maxdepth 1 -type d | head -n 1
}

HAVE_JQ=0
command -v jq >/dev/null 2>&1 && HAVE_JQ=1

assert_contains() {
  local name="$1"
  local haystack="$2"
  local needle="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    PASS=$((PASS + 1))
    printf 'PASS: %s\n' "$name"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n  expected to contain: %s\n  actual:\n%s\n' "$name" "$needle" "$haystack" >&2
  fi
}

assert_not_contains() {
  local name="$1"
  local haystack="$2"
  local needle="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    PASS=$((PASS + 1))
    printf 'PASS: %s\n' "$name"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n  expected not to contain: %s\n  actual:\n%s\n' "$name" "$needle" "$haystack" >&2
  fi
}

assert_eq() {
  local name="$1"
  local expected="$2"
  local actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    PASS=$((PASS + 1))
    printf 'PASS: %s\n' "$name"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' "$name" "$expected" "$actual" >&2
  fi
}

wait_for_pid_exit() {
  local pid="$1"
  for _ in $(seq 1 50); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
  done
  return 1
}

wait_for_files() {
  local file missing
  for _ in $(seq 1 200); do
    missing=0
    for file in "$@"; do
      [[ -s "$file" ]] || missing=1
    done
    [[ "$missing" == "1" ]] || return 0
    sleep 0.1
  done
}

# The CLI's own arguments, one per line, without the ARGn= prefix
cli_args() {
  printf '%s\n' "$1" | sed -n 's/^ARG[0-9]*=//p'
}

# Help & detect
out="$(bash "$SCRIPT" --help)"
assert_contains "help shows 900s default timeout" "$out" "default: 900"
assert_not_contains "help drops --split" "$out" "--split"
assert_not_contains "help drops --session" "$out" "--session"

out="$(bash "$SCRIPT" detect)"
assert_not_contains "detect drops rex" "$out" "rex	"
assert_not_contains "detect drops tmux" "$out" "tmux	"
assert_contains "detect finds claude" "$out" "claude	installed"
assert_not_contains "detect drops codex" "$out" "codex"
assert_contains "detect finds agy" "$out" "agy	installed"
assert_contains "detect finds grok" "$out" "grok	installed"

EMPTY_BIN="$WORK_DIR/empty-bin"
mkdir -p "$EMPTY_BIN"
set +e
out="$(PATH="$EMPTY_BIN" /bin/bash "$SCRIPT" detect)"
rc=$?
set -e
assert_eq "detect exits 1 when no supported CLI is installed" "1" "$rc"
assert_contains "detect reports missing claude" "$out" "claude	missing"

# Validation errors
set +e
err="$(bash "$SCRIPT" ask boguscli --cwd "$WORK_DIR" --prompt "check" 2>&1)"
rc=$?
set -e
assert_eq "unsupported CLI rejected" "1" "$rc"
assert_contains "unsupported CLI error message" "$err" "unsupported CLI"

set +e
err="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR/does-not-exist" --prompt "hi" 2>&1)"
rc=$?
set -e
assert_eq "nonexistent --cwd rejected" "1" "$rc"
assert_contains "nonexistent --cwd error message" "$err" "working directory does not exist"

set +e
err="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --timeout 0 --prompt "hi" 2>&1)"
rc=$?
set -e
assert_eq "timeout 0 rejected" "1" "$rc"
assert_contains "timeout 0 error message" "$err" "positive integer"

# Default: no permission, mode, tool or sandbox flags
out="$(CLAUDECODE=1 bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --model haiku --prompt "hello world" 2>/dev/null)"
assert_contains "claude ask runs claude" "$out" "CLI=claude"
assert_contains "claude ask unsets CLAUDECODE" "$out" "CLAUDECODE=unset"
assert_contains "claude ask exports CLI_HANDOFF_DEPTH=1" "$out" "CLI_HANDOFF_DEPTH=1"
assert_contains "claude ask sends prompt via stdin" "$out" "STDIN=hello world"
args="$(cli_args "$out" | grep -vE '^(--session-id|[0-9a-f-]{36}|--output-format|stream-json|--verbose|--include-partial-messages)$')"
assert_eq "claude default passes only -p and the model" $'-p\n--model\nhaiku' "$args"

out="$(bash "$SCRIPT" ask grok --cwd "$WORK_DIR" --model grok-code --prompt "edit" 2>/dev/null)"
args="$(cli_args "$out" | grep -vE '^(-s|[0-9a-f-]{36}|--output-format|streaming-json)$')"
assert_eq "grok default passes only -p and the model" $'-p\n-m\ngrok-code' "$args"
assert_contains "grok sends prompt via stdin" "$out" "STDIN=edit"

out="$(bash "$SCRIPT" ask agy --cwd "$WORK_DIR" --prompt "review" 2>/dev/null)"
args="$(cli_args "$out" | grep -vE '^(--output-format|stream-json)$')"
assert_eq "agy default passes only the prompt and --disable-slash-commands" $'-p\nreview\n--disable-slash-commands' "$args"

# --read-only
out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --read-only --prompt "audit" 2>"$WORK_DIR/ro-err")"
args="$(cli_args "$out" | grep -vE '^(--output-format|stream-json|--verbose|--include-partial-messages)$')"
tools="Read,Glob,Grep,WebSearch,WebFetch"
assert_eq "claude read-only flags" $'-p\n--safe-mode\n--tools\n'"$tools"$'\n--permission-mode\ndontAsk\n--allowedTools\n'"$tools" "$args"
assert_not_contains "claude read-only prints no resume command" "$(cat "$WORK_DIR/ro-err")" "--resume"

out="$(bash "$SCRIPT" ask grok --cwd "$WORK_DIR" --read-only --prompt "inspect" 2>"$WORK_DIR/ro-err")"
args="$(cli_args "$out" | grep -vE '^(--output-format|streaming-json)$')"
assert_eq "grok read-only flags" $'-p\n--permission-mode\ndontAsk\n--tools\nread_file,grep,list_dir,web_search,web_fetch\n--deny\nEdit\n--deny\nBash\n--deny\nMCPTool\n--no-subagents' "$args"
assert_not_contains "grok read-only prints no resume command" "$(cat "$WORK_DIR/ro-err")" "--resume"

agy_empty_home="$WORK_DIR/agy-empty-home"
mkdir -p "$agy_empty_home"
out="$(HOME="$agy_empty_home" bash "$SCRIPT" ask agy --cwd "$WORK_DIR" --read-only --prompt "review" -- --effort high 2>/dev/null)"
assert_contains "agy read-only passes --settings" "$out" "=--settings"
assert_contains "agy read-only points to agy-settings.json" "$out" "agy-settings.json"
assert_contains "agy read-only keeps --disable-slash-commands" "$out" "=--disable-slash-commands"
for rule in write_file command mcp execute_url; do
  assert_contains "agy read-only denies $rule(*)" "$out" "\"$rule(*)\""
done
assert_contains "read-only allows --effort" "$out" $'=--effort\nARG'
assert_contains "read-only passes the effort value" "$out" "=high"
out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --read-only --prompt "x" -- --effort=high 2>/dev/null)"
assert_contains "read-only allows --effort=value" "$out" "=--effort=high"

for bad in "--resume x" "--permission-mode auto" "--effort high --dangerously-skip-permissions" "--effort" "--effort --resume"; do
  reset_runs
  set +e
  # shellcheck disable=SC2086
  err="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --read-only --prompt "x" -- $bad 2>&1)"
  rc=$?
  set -e
  assert_eq "read-only rejects -- $bad" "1" "$rc"
  assert_contains "read-only rejects -- $bad with a reason" "$err" "--effort"
  assert_eq "read-only rejects -- $bad before making a run" "0" "$(count_runs)"
done

set +e
err="$(bash "$SCRIPT" fanout --cwd "$WORK_DIR" --task "claude=x" -- --resume y 2>&1)"
rc=$?
set -e
assert_eq "fanout rejects extra args other than --effort" "1" "$rc"
assert_contains "fanout rejection names the argument" "$err" "--resume"

for flag in --write -w; do
  set +e
  err="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" "$flag" --prompt "x" 2>&1)"
  rc=$?
  set -e
  assert_eq "$flag is gone" "1" "$rc"
  assert_contains "$flag is an unknown option" "$err" "unknown option"
done

set +e
err="$(bash "$SCRIPT" ask codex --cwd "$WORK_DIR" --prompt "x" 2>&1)"
rc=$?
set -e
assert_eq "codex is unsupported" "1" "$rc"
assert_contains "codex error message" "$err" "unsupported CLI"

if [[ "$HAVE_JQ" == "1" ]]; then
  agy_user_home="$WORK_DIR/agy-user-home"
  mkdir -p "$agy_user_home/.gemini/antigravity-cli"
  printf '%s\n' '{"permissions":{"allow":["mcp(test/tool)"],"deny":["read_file(/secret)"]}}' > "$agy_user_home/.gemini/antigravity-cli/settings.json"
  out="$(HOME="$agy_user_home" bash "$SCRIPT" ask agy --cwd "$WORK_DIR" --read-only --prompt "review" 2>/dev/null)"
  assert_contains "agy read-only merges existing user deny rules" "$out" '"read_file(/secret)"'
  assert_contains "agy read-only merged settings deny write_file(*)" "$out" '"write_file(*)"'
  assert_contains "agy read-only merged settings deny mcp(*)" "$out" '"mcp(*)"'

  printf '%s\n' '{not valid json' > "$agy_user_home/.gemini/antigravity-cli/settings.json"
  out="$(HOME="$agy_user_home" bash "$SCRIPT" ask agy --cwd "$WORK_DIR" --read-only --prompt "review" 2>/dev/null)"
  assert_contains "agy read-only falls back on invalid user settings.json" "$out" '"command(*)"'
fi

# Default runs keep a resumable session
reset_runs
err_file="$WORK_DIR/stderr.txt"
out="$(bash "$SCRIPT" ask grok --cwd "$WORK_DIR" --prompt "inspect" 2>"$err_file")"
err="$(cat "$err_file")"
sid="$(printf '%s\n' "$out" | sed -n '/^ARG[0-9]*=-s$/{n;s/^ARG[0-9]*=//;p;}')"
uuid_re='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
assert_eq "grok gets lowercase uuid session id" "yes" "$([[ "$sid" =~ $uuid_re ]] && echo yes || echo no)"
assert_contains "stderr prints grok --resume command" "$err" "grok session $sid (grok --resume $sid)"
assert_eq "grok session id logs once" "1" "$(grep -cF "grok session $sid" "$err_file")"
assert_eq "exit 0 prunes run root" "0" "$(count_runs)"

out="$(bash "$SCRIPT" ask grok --cwd "$WORK_DIR" --prompt "resume test" -- --resume prev-id 2>/dev/null)"
assert_not_contains "grok explicit --resume skips auto -s" "$out" "=-s"

# Stdin prompts: multiline, trailing newlines, 256KB
# shellcheck disable=SC2016
multiline_prompt=$'Line 1 with "double quotes" and '\''single quotes'\''\nLine 2 with `backticks` and $HOME'
out="$(printf '%s' "$multiline_prompt" | bash "$SCRIPT" ask claude --cwd "$WORK_DIR" 2>/dev/null)"
# shellcheck disable=SC2016
assert_contains "multiline prompt preserves quotes and vars" "$out" 'Line 2 with `backticks` and $HOME'

for stdin_cli in claude grok; do
  trailing_file="$WORK_DIR/trailing-${stdin_cli}.txt"
  printf 'hello\n\n' > "$trailing_file"
  out="$(bash "$SCRIPT" ask "$stdin_cli" --cwd "$WORK_DIR" --prompt-file "$trailing_file" 2>/dev/null)"
  assert_contains "$stdin_cli preserves trailing newlines" "$out" "STDIN_LEN=7"
done

large_prompt="$WORK_DIR/large-prompt.txt"
head -c 262144 /dev/zero | tr '\0' 'a' > "$large_prompt"
out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt-file "$large_prompt" 2>/dev/null)"
assert_contains "large 256KB prompt succeeds via stdin" "$out" "STDIN_LEN=262144"

# Streaming with jq
if [[ "$HAVE_JQ" == "1" ]]; then
  reset_runs
  out="$(bash "$SCRIPT" ask grok --cwd "$WORK_DIR" --prompt "__STREAM__" 2>"$err_file")"
  err="$(cat "$err_file")"
  assert_contains "grok stream renders text" "$out" "Hello stream"
  assert_contains "grok stream renders tool line" "$out" "[tool] read_file"
  assert_not_contains "grok stream hides raw json" "$out" '{"type"'
  assert_not_contains "grok stream keeps stdout clean of stderr on success" "$out" "WARN-SANDBOX"
  assert_contains "grok stream forwards stderr warning on success" "$err" "WARN-SANDBOX"

  reset_runs
  set +e
  out="$(bash "$SCRIPT" ask grok --cwd "$WORK_DIR" --prompt "__STREAM__ __FAIL__" 2>/dev/null)"
  set -e
  assert_contains "grok stream appends stderr on failure" "$out" "WARN-SANDBOX"

  reset_runs
  out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "__CLAUDE_STREAM__" 2>"$err_file")"
  err="$(cat "$err_file")"
  assert_contains "claude stream renders text" "$out" "Claude "
  assert_contains "claude stream renders tool line" "$out" "[tool] Read"
  assert_not_contains "claude stream hides raw json" "$out" 'stream_event'
  assert_not_contains "claude stream keeps stdout clean of stderr on success" "$out" "WARN-CLAUDE"
  assert_contains "claude stream forwards stderr warning on success" "$err" "WARN-CLAUDE"
  assert_contains "claude stderr prints resume command" "$err" "(claude --resume "
  assert_eq "claude session id logs once" "1" "$(grep -cF "(claude --resume " "$err_file")"

  out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "resume test" -- --resume prev-id 2>/dev/null)"
  assert_not_contains "claude explicit --resume skips auto --session-id" "$out" "--session-id"

  reset_runs
  set +e
  out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "__CLAUDE_STREAM__ __FAIL__" 2>/dev/null)"
  set -e
  assert_contains "claude stream appends stderr on failure" "$out" "WARN-CLAUDE"

  reset_runs
  out="$(bash "$SCRIPT" ask agy --cwd "$WORK_DIR" --prompt "__AGY_STREAM__" 2>"$err_file")"
  err="$(cat "$err_file")"
  assert_contains "agy stream renders text" "$out" "Agy live"
  assert_contains "agy stream renders tool line" "$out" "[tool] read_file"
  assert_not_contains "agy stream hides raw json" "$out" 'step_update'
  assert_not_contains "agy stream keeps stdout clean of stderr on success" "$out" "WARN-AGY"
  assert_contains "agy stream forwards stderr warning on success" "$err" "WARN-AGY"
  assert_contains "agy stderr prints resume command" "$err" "agy session conv-test-123 (agy --resume conv-test-123)"

  reset_runs
  out="$(bash "$SCRIPT" fanout --cwd "$WORK_DIR" \
    --task "grok=__STREAM__" \
    --task "claude=__CLAUDE_STREAM__" 2>"$err_file")"
  err="$(cat "$err_file")"
  assert_not_contains "fanout stream keeps stdout clean of grok stderr" "$out" "WARN-SANDBOX"
  assert_not_contains "fanout stream keeps stdout clean of claude stderr" "$out" "WARN-CLAUDE"
  assert_contains "fanout stream labels grok stderr" "$err" "[1] grok stderr:"
  assert_contains "fanout stream forwards grok stderr" "$err" "WARN-SANDBOX"
  assert_contains "fanout stream labels claude stderr" "$err" "[2] claude stderr:"
  assert_contains "fanout stream forwards claude stderr" "$err" "WARN-CLAUDE"

  reset_runs
  set +e
  out="$(bash "$SCRIPT" ask agy --cwd "$WORK_DIR" --prompt "__AGY_STREAM__ __FAIL__" 2>/dev/null)"
  set -e
  assert_contains "agy stream appends stderr on failure" "$out" "WARN-AGY"

  out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "override" -- --output-format json 2>/dev/null)"
  assert_not_contains "explicit --output-format disables auto stream-json" "$out" "stream-json"

  out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "__CLAUDE_NODELTA__" 2>/dev/null)"
  # shellcheck disable=SC2016
  assert_contains "claude no-delta result prints result text" "$out" 'Total cost: $0.01'

  reset_runs
  set +e
  out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "__CLAUDE_IS_ERROR__" 2>/dev/null)"
  rc=$?
  set -e
  assert_eq "claude is_error on exit 0 returns 1" "1" "$rc"
  assert_contains "claude is_error prints error text" "$out" "[error] Prompt is too long"
  assert_contains "claude is_error appends stderr" "$out" "WARN-CLAUDE-ERR"
  assert_eq "claude is_error keeps run root" "1" "$(count_runs)"
fi

# No-jq fallback test
NO_JQ_BIN="$WORK_DIR/no-jq-bin"
mkdir -p "$NO_JQ_BIN"
for tool in bash awk grep sed tr cat cp mv chmod rm mkdir mktemp date sleep kill env find head wc ps uuidgen; do
  tpath="$(command -v "$tool" 2>/dev/null || true)"
  [[ -n "$tpath" ]] && ln -sf "$tpath" "$NO_JQ_BIN/$tool"
done
out="$(PATH="$MOCK_DIR:$NO_JQ_BIN" bash "$SCRIPT" ask grok --cwd "$WORK_DIR" --prompt "plain text" 2>/dev/null)"
assert_contains "grok runs without jq" "$out" "CLI=grok"
assert_not_contains "grok without jq omits streaming-json" "$out" "streaming-json"

# Fanout tests
prompt_file="$WORK_DIR/task.txt"
printf 'From file task' > "$prompt_file"
out="$(bash "$SCRIPT" fanout --cwd "$WORK_DIR" \
  --task "claude:haiku=task one" \
  --task "grok=@$prompt_file" \
  --task "agy=task three" 2>/dev/null)"
assert_contains "fanout section 1" "$out" "=== [1] claude (haiku) [exit=0] ==="
assert_contains "fanout section 2" "$out" "=== [2] grok [exit=0] ==="
assert_contains "fanout reads @file prompt" "$out" "STDIN=From file task"
assert_contains "fanout section 3" "$out" "=== [3] agy [exit=0] ==="

out="$(bash "$SCRIPT" fanout --cwd "$WORK_DIR" --read-only \
  --task "claude=r1" \
  --task "grok=r2" \
  --task "agy=r3" 2>"$err_file")"
assert_contains "fanout is read-only for claude" "$out" "=--safe-mode"
assert_contains "fanout is read-only for grok" "$out" "=MCPTool"
assert_contains "fanout is read-only for agy" "$out" '"execute_url(*)"'
assert_not_contains "fanout prints no resume command" "$(cat "$err_file")" "--resume"

out="$(bash "$SCRIPT" fanout --cwd "$WORK_DIR" --task "claude=r1" 2>/dev/null)"
assert_contains "fanout is read-only without --read-only" "$out" "=--safe-mode"

set +e
out="$(bash "$SCRIPT" fanout --cwd "$WORK_DIR" \
  --task "claude=ok" \
  --task "grok=__FAIL__" 2>/dev/null)"
rc=$?
set -e
assert_eq "fanout propagates non-zero exit" "1" "$rc"
assert_contains "fanout records failing exit code" "$out" "=== [2] grok [exit=7] ==="

reset_runs
set +e
err="$(bash "$SCRIPT" fanout --cwd "$WORK_DIR" --task "malformed-no-equals" 2>&1)"
rc=$?
set -e
assert_eq "fanout rejects malformed --task" "1" "$rc"
assert_contains "fanout malformed --task message" "$err" "invalid --task format"

reset_runs
unspawned_marker="$WORK_DIR/should-not-start"
set +e
err="$(bash "$SCRIPT" fanout --cwd "$WORK_DIR" \
  --task "claude=__TOUCH__$unspawned_marker" \
  --task "grok=@$WORK_DIR/nonexistent-prompt.txt" 2>&1 >/dev/null)"
rc=$?
set -e
assert_eq "fanout rejects invalid later task" "1" "$rc"
assert_eq "fanout validates all tasks before spawning" "no" "$([[ -e "$unspawned_marker" ]] && echo yes || echo no)"
assert_not_contains "fanout pre-spawn failure does not log session id" "$err" "claude session "
assert_eq "fanout pre-spawn failure cleans run root" "0" "$(count_runs)"

# Failed run keeps artifacts
reset_runs
set +e
out="$(bash "$SCRIPT" ask grok --cwd "$WORK_DIR" --prompt "__FAIL__" 2>"$err_file")"
rc=$?
set -e
err="$(cat "$err_file")"
root="$(first_root)"
assert_eq "failed run returns worker exit code" "7" "$rc"
assert_eq "failed run keeps run root" "1" "$(count_runs)"
assert_eq "failed run keeps output.txt" "yes" "$([[ -f "$root/1-grok/output.txt" ]] && echo yes || echo no)"
assert_eq "failed run keeps session_id" "yes" "$([[ -s "$root/1-grok/session_id" ]] && echo yes || echo no)"
assert_contains "failed run logs kept dir" "$err" "run kept: $root"

# Timeout kills worker + grandchild and preserves partial output
reset_runs
gc_timeout="$WORK_DIR/gc-timeout"
set +e
out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --timeout 1 --prompt "__GRANDCHILD__$gc_timeout" 2>/dev/null)"
rc=$?
set -e
assert_eq "timeout returns 124" "124" "$rc"
assert_contains "timeout logs message" "$out" "timed out after 1s"
assert_eq "timeout keeps run root" "1" "$(count_runs)"
if [[ -s "$gc_timeout" ]]; then
  read -r wp gcp < "$gc_timeout"
  assert_eq "timeout kills worker pid" "yes" "$(wait_for_pid_exit "$wp" && echo yes || echo no)"
  assert_eq "timeout kills grandchild pid" "yes" "$(wait_for_pid_exit "$gcp" && echo yes || echo no)"
else
  assert_eq "timeout grandchild marker created" "yes" "no"
fi

if [[ "$HAVE_JQ" == "1" ]]; then
  reset_runs
  set +e
  out="$(bash "$SCRIPT" ask grok --cwd "$WORK_DIR" --timeout 2 --prompt "__PARTIAL__" 2>/dev/null)"
  rc=$?
  set -e
  root="$(first_root)"
  assert_eq "grok timeout returns 124" "124" "$rc"
  assert_contains "grok timeout prints partial output" "$out" "partial-text"
  assert_contains "grok timeout appends stderr" "$out" "TIMEOUT-STDERR"
  assert_contains "grok timeout keeps partial output on disk" "$(cat "$root/1-grok/output.txt")" "partial-text"
fi

# TERM (143) kills worker + grandchild and keeps run root
reset_runs
gc_term="$WORK_DIR/gc-term"
bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --timeout 60 --prompt "__GRANDCHILD__$gc_term" >/dev/null 2>&1 &
relay_pid=$!
wait_for_files "$gc_term"
assert_eq "TERM test: worker started" "yes" "$([[ -s "$gc_term" ]] && echo yes || echo no)"
read -r wp gcp < "$gc_term"
kill -TERM "$relay_pid"
set +e
wait "$relay_pid"
rc=$?
set -e
assert_eq "TERM exits 143" "143" "$rc"
assert_eq "TERM keeps run root" "1" "$(count_runs)"
assert_eq "TERM kills worker pid" "yes" "$(wait_for_pid_exit "$wp" && echo yes || echo no)"
assert_eq "TERM kills grandchild pid" "yes" "$(wait_for_pid_exit "$gcp" && echo yes || echo no)"

# INT (130) on fanout kills all workers + grandchildren and keeps run root
reset_runs
gc_int1="$WORK_DIR/gc-int-1"
gc_int2="$WORK_DIR/gc-int-2"
set -m
bash "$SCRIPT" fanout --cwd "$WORK_DIR" --timeout 60 \
  --task "claude=__GRANDCHILD__$gc_int1" \
  --task "grok=__GRANDCHILD__$gc_int2" >/dev/null 2>&1 &
relay_pid=$!
set +m
wait_for_files "$gc_int1" "$gc_int2"
assert_eq "INT test: fanout workers started" "yes" "$([[ -s "$gc_int1" && -s "$gc_int2" ]] && echo yes || echo no)"
read -r wp1 gcp1 < "$gc_int1"
read -r wp2 gcp2 < "$gc_int2"
kill -INT "$relay_pid"
set +e
wait "$relay_pid"
rc=$?
set -e
assert_eq "INT exits 130" "130" "$rc"
assert_eq "INT keeps run root" "1" "$(count_runs)"
assert_eq "INT kills fanout worker 1" "yes" "$(wait_for_pid_exit "$wp1" && echo yes || echo no)"
assert_eq "INT kills fanout grandchild 1" "yes" "$(wait_for_pid_exit "$gcp1" && echo yes || echo no)"
assert_eq "INT kills fanout worker 2" "yes" "$(wait_for_pid_exit "$wp2" && echo yes || echo no)"
assert_eq "INT kills fanout grandchild 2" "yes" "$(wait_for_pid_exit "$gcp2" && echo yes || echo no)"

# Relative --cwd, relative CLI_HANDOFF_DIR, and empty extra_args
mkdir -p "$WORK_DIR/relsub" "$WORK_DIR/relruns"
out="$(cd "$WORK_DIR" && CLI_HANDOFF_DIR="relruns" bash "$SCRIPT" ask claude --cwd relsub --prompt "rel cwd" 2>/dev/null)"
assert_contains "relative --cwd and CLI_HANDOFF_DIR work" "$out" "CWD=$(cd "$WORK_DIR/relsub" && pwd)"

out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "hi" -- --flag "" --next 2>/dev/null)"
assert_contains "empty extra arg is preserved" "$out" $'=--flag\nARG'
assert_contains "arg after empty extra arg stays intact" "$out" "=--next"
empty_pair="$(printf '%s\n' "$out" | grep -A1 '^ARG[0-9]*=--flag$' | tail -n 1)"
assert_eq "empty extra arg value is empty string" "" "${empty_pair#*=}"

# Recursion guard (CLI_HANDOFF_DEPTH + --allow-nested)
reset_runs
set +e
err="$(CLI_HANDOFF_DEPTH=1 bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "nested" 2>&1)"
rc=$?
set -e
assert_eq "CLI_HANDOFF_DEPTH=1 blocks ask" "1" "$rc"
assert_contains "blocked ask mentions --allow-nested" "$err" "--allow-nested"

set +e
err="$(CLI_HANDOFF_DEPTH=1 bash "$SCRIPT" fanout --cwd "$WORK_DIR" --task "claude=nested" 2>&1)"
rc=$?
set -e
assert_eq "CLI_HANDOFF_DEPTH=1 blocks fanout" "1" "$rc"
assert_contains "blocked fanout mentions --allow-nested" "$err" "--allow-nested"

set +e
err="$(CLI_HANDOFF_DEPTH=invalid bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "nested" 2>&1)"
rc=$?
set -e
assert_eq "CLI_HANDOFF_DEPTH=invalid fails closed" "1" "$rc"

out="$(CLI_HANDOFF_DEPTH=1 bash "$SCRIPT" detect)"
assert_contains "CLI_HANDOFF_DEPTH=1 allows detect" "$out" "claude	installed"

out="$(CLI_HANDOFF_DEPTH=1 bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --allow-nested --prompt "ok" 2>/dev/null)"
assert_contains "ask --allow-nested increments depth" "$out" "CLI_HANDOFF_DEPTH=2"

out="$(CLI_HANDOFF_DEPTH=1 bash "$SCRIPT" fanout --cwd "$WORK_DIR" --allow-nested --task "claude=ok" 2>/dev/null)"
assert_contains "fanout --allow-nested succeeds" "$out" "=== [1] claude [exit=0] ==="

# CLAUDE_CODE_EFFORT_LEVEL handling
out="$(CLAUDE_CODE_EFFORT_LEVEL=low bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "keep effort env" 2>/dev/null)"
assert_contains "CLAUDE_CODE_EFFORT_LEVEL preserved without --effort" "$out" "CLAUDE_CODE_EFFORT_LEVEL=low"

out="$(CLAUDE_CODE_EFFORT_LEVEL=low bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "override effort" -- --effort high 2>/dev/null)"
assert_contains "CLAUDE_CODE_EFFORT_LEVEL unset with --effort high" "$out" "CLAUDE_CODE_EFFORT_LEVEL=unset"

out="$(CLAUDE_CODE_EFFORT_LEVEL=low bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "override effort eq" -- --effort=max 2>/dev/null)"
assert_contains "CLAUDE_CODE_EFFORT_LEVEL unset with --effort=max" "$out" "CLAUDE_CODE_EFFORT_LEVEL=unset"

# A leading zero in CLI_HANDOFF_DEPTH must not fail open
for depth in 08 09; do
  set +e
  err="$(CLI_HANDOFF_DEPTH=$depth bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "nested" 2>&1)"
  rc=$?
  set -e
  assert_eq "CLI_HANDOFF_DEPTH=$depth blocks ask" "1" "$rc"
  assert_contains "CLI_HANDOFF_DEPTH=$depth gives the guard error" "$err" "refusing nested"
done

# Reaped workers are never signalled (an exported kill function logs every call)
kill_log="$WORK_DIR/kill.log"
: > "$kill_log"
set +e
(
  export KILL_LOG="$kill_log"
  # shellcheck disable=SC2329
  kill() { printf '%s\n' "$*" >> "$KILL_LOG"; builtin kill "$@"; }
  export -f kill
  bash "$SCRIPT" ask grok --cwd "$WORK_DIR" --prompt "__FAIL__" >/dev/null 2>&1
)
set -e
assert_eq "cleanup sends no signal to a reaped worker" "" "$(grep -v '^-0 ' "$kill_log" || true)"

# Error events and filter crashes fail the run
if [[ "$HAVE_JQ" == "1" ]]; then
  for case_spec in "grok:__GROK_ERROR__:[error] model overloaded" "agy:__AGY_ERROR__:[error] quota exhausted" "agy:__AGY_BAD_EVENT__:Cannot index"; do
    IFS=: read -r cli marker needle <<< "$case_spec"
    reset_runs
    set +e
    out="$(bash "$SCRIPT" ask "$cli" --cwd "$WORK_DIR" --prompt "$marker" 2>/dev/null)"
    rc=$?
    set -e
    assert_eq "$cli $marker exits non-zero" "yes" "$([[ "$rc" != "0" ]] && echo yes || echo no)"
    assert_contains "$cli $marker reports the cause" "$out" "$needle"
    assert_eq "$cli $marker keeps run root" "1" "$(count_runs)"
  done
fi

# fanout reports 124 when any worker timed out
set +e
bash "$SCRIPT" fanout --cwd "$WORK_DIR" --timeout 1 --task "claude=ok" --task "grok=__SLEEP__" >/dev/null 2>&1
rc=$?
set -e
assert_eq "fanout timeout returns 124" "124" "$rc"

set +e
out="$(bash "$SCRIPT" ask --help 2>&1)"
rc=$?
set -e
assert_eq "ask --help exits 0" "0" "$rc"
assert_contains "ask --help prints usage" "$out" "Usage:"

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
