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
trap 'rm -rf "$MOCK_DIR" "$WORK_DIR"' EXIT INT TERM

for cli in claude codex agy grok; do
  cat > "$MOCK_DIR/$cli" <<EOF
#!/usr/bin/env bash
printf 'CLI=%s\nCWD=%s\nCLAUDECODE=%s\nCLAUDE_CODE_EFFORT_LEVEL=%s\nCLAUDE_CODE_EXPERIMENTAL_CODE_MODE=%s\nCLI_HANDOFF_DEPTH=%s\n' \
  "$cli" "\$PWD" "\${CLAUDECODE:-unset}" "\${CLAUDE_CODE_EFFORT_LEVEL:-unset}" "\${CLAUDE_CODE_EXPERIMENTAL_CODE_MODE:-unset}" "\${CLI_HANDOFF_DEPTH:-unset}"
idx=1; prev=""
for arg in "\$@"; do
  printf 'ARG%d=%s\n' "\$idx" "\$arg"
  [[ "\$prev" == "--settings" && -f "\$arg" ]] && printf 'SETTINGS=%s\n' "\$(tr -d '\n' < "\$arg")"
  prev="\$arg"; idx=\$((idx + 1))
done
stdin_data=""
if [[ ! -t 0 ]]; then
  raw_stdin="\$(cat; printf X)"
  stdin_data="\${raw_stdin%X}"
  [[ -n "\$stdin_data" ]] && printf 'STDIN=%s\nSTDIN_LEN=%d\n' "\$stdin_data" "\${#stdin_data}"
fi
payload="\$* \$stdin_data"
if [[ "\$payload" == *"__GRANDCHILD__"* ]]; then
  target="\${payload#*__GRANDCHILD__}"; target="\${target%%[[:space:]]*}"
  sleep 30 &
  grandchild_pid=\$!
  printf '%s %s\n' "\$\$" "\$grandchild_pid" > "\$target"
  wait "\$grandchild_pid"
fi
if [[ "\$payload" == *"__TOUCH__"* ]]; then
  touch_target="\${payload#*__TOUCH__}"; touch_target="\${touch_target%%[[:space:]]*}"
  printf '%s\n' "\$\$" > "\$touch_target"
  sleep 10
fi
if [[ "\$payload" == *"__ORPHAN_EXIT0__"* ]]; then
  orphan_target="\${payload#*__ORPHAN_EXIT0__}"; orphan_target="\${orphan_target%%[[:space:]]*}"
  sleep 30 </dev/null >/dev/null 2>&1 &
  printf '%s\n' "\$!" > "\$orphan_target"
  printf '%s\n' '{"type":"text","data":"ok-orphan"}' '{"type":"end"}'
  exit 0
fi
if [[ "\$payload" == *"__STDERR_SLEEP__"* ]]; then
  touch_target="\${payload#*__STDERR_SLEEP__}"; touch_target="\${touch_target%%[[:space:]]*}"
  echo "STDERR-BEFORE-SIGKILL" >&2
  printf '%s\n' "\$\$" > "\$touch_target"
  sleep 30
fi
if [[ "\$payload" == *"__STREAM__"* ]]; then
  printf '%s\n' '{"type":"text","data":"Hello "}' '{"type":"text","data":"stream"}' '{"type":"tool_call","title":"read_file","rawInput":{"path":"a.txt"}}' '{"type":"end"}'
  echo WARN-GROK >&2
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
if [[ "\$payload" == *"__CLAUDE_EMPTY_ERR__"* ]]; then
  printf '%s\n' '{"type":"result","is_error":true,"result":"","errors":["quota exhausted"]}'
  exit 0
fi
if [[ "\$payload" == *"__AGY_STREAM__"* ]]; then
  printf '%s\n' '{"event":"init","conversation_id":"conv-test-123"}' '{"event":"step_update","step_update":{"state":"ACTIVE","step_type":"tool","tool_name":"read_file","tool_info":{"name":"read_file","parameters":{"Path":"a.txt"}}}}' '{"event":"step_update","step_update":{"state":"ACTIVE","step_type":"subagent","tool_name":"invoke_subagent","subagent_info":{"subagents":[{"role":"Checker"}]}}}' '{"event":"step_update","step_update":{"state":"ACTIVE","step_type":"agent_response","text_delta":"Agy "}}' '{"event":"step_update","step_update":{"state":"DONE","step_type":"agent_response","text_delta":"live\n"}}' '{"event":"result","result":{"status":"SUCCESS"}}'
  echo WARN-AGY >&2
fi
if [[ "\$payload" == *"__CODEX_STREAM__"* ]]; then
  printf '%s\n' '{"type":"thread.started","thread_id":"01a2c4cf-test-7772-b986-e80de38a7abb"}' '{"type":"turn.started"}' '{"type":"item.started","item":{"id":"item_1","type":"command_execution","command":"cat a.txt"}}' '{"type":"item.completed","item":{"id":"item_2","type":"agent_message","text":"Codex live","phase":"final_answer"}}' '{"type":"turn.completed"}'
  echo WARN-CODEX >&2
fi
[[ "\$payload" == *"__CLAUDE_NODELTA__"* ]] && printf '%s\n' '{"type":"result","is_error":false,"result":"Total cost: \$0.01"}'
if [[ "\$payload" == *"__PARTIAL__"* ]]; then
  printf '%s\n' '{"type":"text","data":"partial-text"}'
  echo TIMEOUT-STDERR >&2
  sleep 10
fi
[[ "\$payload" == *"__GROK_ERROR__"* ]] && printf '%s\n' '{"type":"text","data":"partial "}' '{"type":"error","message":"model overloaded"}' '{"type":"end"}'
[[ "\$payload" == *"__AGY_ERROR__"* ]] && printf '%s\n' '{"event":"result","result":{"status":"ERROR","error":"quota exhausted"}}'
[[ "\$payload" == *"__AGY_BAD_EVENT__"* ]] && printf '%s\n' '{"event":"step_update","step_update":"boom"}'
[[ "\$payload" == *"__CODEX_ERROR__"* ]] && printf '%s\n' '{"type":"thread.started","thread_id":"01a2c4cf-err"}' '{"type":"error","message":"model not found"}' '{"type":"turn.failed","error":{"message":"model not found"}}'
[[ "\$payload" == *"__SLEEP__"* ]] && sleep 10
[[ "\$payload" == *"__FAIL__"* ]] && exit 7
exit 0
EOF
  chmod +x "$MOCK_DIR/$cli"
done

export PATH="$MOCK_DIR:$PATH"
export CLI_HANDOFF_DIR="$WORK_DIR/runs"

reset_runs() { rm -rf "$CLI_HANDOFF_DIR"; mkdir -p "$CLI_HANDOFF_DIR"; }
count_runs() { find "$CLI_HANDOFF_DIR" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' '; }
first_root() { find "$CLI_HANDOFF_DIR" -mindepth 1 -maxdepth 1 -type d | head -n 1; }

HAVE_JQ=0
command -v jq >/dev/null 2>&1 && HAVE_JQ=1

ok() { PASS=$((PASS + 1)); printf 'PASS: %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n%s\n' "$1" "$2" >&2; }

assert_contains() {
  if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1" "  expected to contain: $3"$'\n'"  actual:"$'\n'"$2"; fi
}
assert_not_contains() {
  if [[ "$2" != *"$3"* ]]; then ok "$1"; else bad "$1" "  expected not to contain: $3"$'\n'"  actual:"$'\n'"$2"; fi
}
assert_eq() {
  if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "  expected: $2"$'\n'"  actual:   $3"; fi
}
assert_true() {
  local name="$1"; shift
  if "$@"; then ok "$name"; else bad "$name" "  command failed: $*"; fi
}
matches() { [[ "$1" =~ $2 ]]; }

wait_for_pid_exit() {
  for _ in $(seq 1 50); do
    kill -0 "$1" 2>/dev/null || return 0
    sleep 0.1
  done
  return 1
}

wait_for_files() {
  local file missing
  for _ in $(seq 1 200); do
    missing=0
    for file in "$@"; do [[ -s "$file" ]] || missing=1; done
    [[ "$missing" == "1" ]] || return 0
    sleep 0.1
  done
}

# The CLI's own arguments, minus streaming flags added for jq and optional session flag + uuid.
stable_args() {
  local drop='--output-format|stream-json'
  case "$2" in
    claude) drop="$drop|--verbose|--include-partial-messages" ;;
    codex) drop='--json' ;;
    grok) drop='--output-format|streaming-json' ;;
  esac
  [[ -z "${3:-}" ]] || drop="$drop|$3|[0-9a-f-]{36}"
  printf '%s\n' "$1" | sed -n 's/^ARG[0-9]*=//p' | grep -vxE -e "$drop"
}

# Help & detect
out="$(bash "$SCRIPT" --help)"
assert_contains "help shows 900s default timeout" "$out" "default: 900"

out="$(bash "$SCRIPT" detect)"
for cli in claude codex agy grok; do
  assert_contains "detect finds $cli" "$out" "$cli	installed"
done

rc=0
out="$(bash "$SCRIPT" detect --help 2>&1)" || rc=$?
assert_eq "detect --help exits 0" "0" "$rc"
assert_contains "detect --help prints usage" "$out" "Usage:"

rc=0
err="$(bash "$SCRIPT" detect --bogus 2>&1)" || rc=$?
assert_eq "detect rejects unknown option" "1" "$rc"
assert_contains "detect unknown option error" "$err" "unknown option for detect"

EMPTY_BIN="$WORK_DIR/empty-bin"
mkdir -p "$EMPTY_BIN"
rc=0
out="$(PATH="$EMPTY_BIN" /bin/bash "$SCRIPT" detect)" || rc=$?
assert_eq "detect exits 1 when no supported CLI is installed" "1" "$rc"
assert_contains "detect reports missing claude" "$out" "claude	missing"

# Validation errors
rc=0
err="$(bash "$SCRIPT" ask boguscli --cwd "$WORK_DIR" --prompt "check" 2>&1)" || rc=$?
assert_eq "unsupported CLI rejected" "1" "$rc"
assert_contains "unsupported CLI error message" "$err" "unsupported CLI"

rc=0
err="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR/does-not-exist" --prompt "hi" 2>&1)" || rc=$?
assert_eq "nonexistent --cwd rejected" "1" "$rc"
assert_contains "nonexistent --cwd error message" "$err" "working directory does not exist"

rc=0
err="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --timeout 0 --prompt "hi" 2>&1)" || rc=$?
assert_eq "timeout 0 rejected" "1" "$rc"
assert_contains "timeout 0 error message" "$err" "positive integer"

for flag in --write -w; do
  rc=0
  err="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" "$flag" --prompt "x" 2>&1)" || rc=$?
  assert_eq "$flag is rejected" "1" "$rc"
  assert_contains "$flag error mentions unknown option" "$err" "unknown option"
done

# Default: no permission, mode, tool, or sandbox flags
out="$(CLAUDECODE=1 CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1 bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --model haiku --prompt "hello world" 2>/dev/null)"
assert_contains "claude ask runs claude" "$out" "CLI=claude"
assert_contains "claude ask unsets CLAUDECODE" "$out" "CLAUDECODE=unset"
assert_contains "claude ask preserves CLAUDE_CODE_EXPERIMENTAL_CODE_MODE" "$out" "CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1"
assert_contains "claude ask exports CLI_HANDOFF_DEPTH=1" "$out" "CLI_HANDOFF_DEPTH=1"
assert_contains "claude ask sends prompt via stdin" "$out" "STDIN=hello world"
assert_eq "claude default passes only -p and model" $'-p\n--model\nhaiku' "$(stable_args "$out" claude --session-id)"

out="$(bash "$SCRIPT" ask grok --cwd "$WORK_DIR" --model grok-code --prompt "edit" 2>/dev/null)"
assert_eq "grok default passes only -p and model" $'-p\n-m\ngrok-code' "$(stable_args "$out" grok -s)"
assert_contains "grok sends prompt via stdin" "$out" "STDIN=edit"

out="$(bash "$SCRIPT" ask agy --cwd "$WORK_DIR" --prompt "review" 2>/dev/null)"
assert_eq "agy default passes only prompt and --disable-slash-commands" $'-p\nreview\n--disable-slash-commands' "$(stable_args "$out" agy)"

out="$(bash "$SCRIPT" ask codex --cwd "$WORK_DIR" --model gpt-5.4 --prompt "fix bug" 2>/dev/null)"
assert_eq "codex default passes only exec, --skip-git-repo-check, model and -" $'exec\n--skip-git-repo-check\n-m\ngpt-5.4\n-' "$(stable_args "$out" codex)"
assert_contains "codex sends prompt via stdin" "$out" "STDIN=fix bug"

# --read-only
out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --read-only --prompt "audit" 2>"$WORK_DIR/ro-err")"
tools="Read,Glob,Grep,WebSearch,WebFetch"
assert_eq "claude read-only flags" \
  $'-p\n--safe-mode\n--no-session-persistence\n--tools\n'"$tools"$'\n--permission-mode\ndontAsk\n--allowedTools\n'"$tools" \
  "$(stable_args "$out" claude)"
assert_not_contains "claude read-only prints no resume command" "$(cat "$WORK_DIR/ro-err")" "--resume"

out="$(bash "$SCRIPT" ask grok --cwd "$WORK_DIR" --read-only --prompt "inspect" 2>"$WORK_DIR/ro-err")"
assert_eq "grok read-only flags" \
  $'-p\n--permission-mode\ndontAsk\n--sandbox\nread-only\n--no-memory\n--tools\nread_file,grep,list_dir,web_search,web_fetch\n--disallowed-tools\nFetchMcpResource\n--deny\nEdit\n--deny\nBash\n--deny\nMCPTool\n--no-subagents' \
  "$(stable_args "$out" grok)"
assert_not_contains "grok read-only prints no resume command" "$(cat "$WORK_DIR/ro-err")" "--resume"

out="$(bash "$SCRIPT" ask codex --cwd "$WORK_DIR" --read-only --prompt "audit" -- --effort high 2>"$WORK_DIR/ro-err")"
assert_eq "codex read-only flags" \
  $'exec\n--skip-git-repo-check\n--sandbox\nread-only\n--ephemeral\n--no-read-memories\n--no-subagents\n--ignore-user-config\n--ignore-rules\n--effort\nhigh\n-' \
  "$(stable_args "$out" codex)"
assert_not_contains "codex read-only prints no resume command" "$(cat "$WORK_DIR/ro-err")" "codex resume"

agy_empty_home="$WORK_DIR/agy-empty-home"
mkdir -p "$agy_empty_home"
out="$(HOME="$agy_empty_home" bash "$SCRIPT" ask agy --cwd "$WORK_DIR" --read-only --prompt "review" -- --effort high 2>"$WORK_DIR/ro-err")"
assert_contains "agy read-only passes --settings" "$out" "=--settings"
assert_contains "agy read-only points to agy-settings.json" "$out" "agy-settings.json"
assert_contains "agy read-only keeps --disable-slash-commands" "$out" "=--disable-slash-commands"
for rule in write_file command mcp execute_url download_url; do
  assert_contains "agy read-only denies $rule(*)" "$out" "\"$rule(*)\""
done
assert_contains "read-only allows --effort" "$out" $'=--effort\nARG'
assert_contains "read-only passes effort value" "$out" "=high"
assert_not_contains "agy read-only prints no resume command" "$(cat "$WORK_DIR/ro-err")" "--resume"

out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --read-only --prompt "x" -- --effort=high 2>/dev/null)"
assert_contains "read-only allows --effort=value" "$out" "=--effort=high"

for bad in "--resume x" "--permission-mode auto" "--effort high --dangerously-skip-permissions" "--effort" "--effort --resume" "--effort=--dangerously-skip-permissions" "--effort="; do
  reset_runs
  rc=0
  # shellcheck disable=SC2086
  err="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --read-only --prompt "x" -- $bad 2>&1)" || rc=$?
  assert_eq "read-only rejects -- $bad" "1" "$rc"
  assert_contains "read-only rejects -- $bad with reason" "$err" "--effort"
  assert_eq "read-only rejects -- $bad before making a run" "0" "$(count_runs)"
done

rc=0
err="$(bash "$SCRIPT" fanout --cwd "$WORK_DIR" --task "claude=x" -- --resume y 2>&1)" || rc=$?
assert_eq "fanout rejects extra args other than --effort" "1" "$rc"
assert_contains "fanout rejection names the argument" "$err" "--resume"

if [[ "$HAVE_JQ" == "1" ]]; then
  agy_user_home="$WORK_DIR/agy-user-home"
  mkdir -p "$agy_user_home/.gemini/antigravity-cli"
  printf '%s\n' '{"permissions":{"allow":["mcp(test/tool)"],"deny":["read_file(/secret)"]}}' > "$agy_user_home/.gemini/antigravity-cli/settings.json"
  out="$(HOME="$agy_user_home" bash "$SCRIPT" ask agy --cwd "$WORK_DIR" --read-only --prompt "review" 2>/dev/null)"
  assert_contains "agy read-only merges existing user deny rules" "$out" '"read_file(/secret)"'
  assert_contains "agy read-only merged settings deny write_file(*)" "$out" '"write_file(*)"'
  assert_contains "agy read-only merged settings deny mcp(*)" "$out" '"mcp(*)"'
  assert_contains "agy read-only merged settings deny download_url(*)" "$out" '"download_url(*)"'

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
assert_true "grok gets lowercase uuid session id" matches "$sid" "$uuid_re"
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

out="$(printf 'from dash stdin' | bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt-file - 2>/dev/null)"
assert_contains "--prompt-file - reads stdin" "$out" "STDIN=from dash stdin"

reset_runs
rc=0
err="$(printf 'FROM_STDIN' | bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "" 2>&1)" || rc=$?
assert_eq "empty --prompt with piped stdin fails" "1" "$rc"
assert_contains "empty --prompt error message" "$err" "prompt is empty"
assert_eq "empty --prompt leaves no run root" "0" "$(count_runs)"

reset_runs
rc=0
err="$(printf '   \n\t  \n' | bash "$SCRIPT" ask claude --cwd "$WORK_DIR" 2>&1)" || rc=$?
assert_eq "whitespace-only stdin fails" "1" "$rc"
assert_contains "whitespace-only error message" "$err" "prompt is empty"
assert_eq "whitespace-only leaves no run root" "0" "$(count_runs)"

reset_runs
rc=0
err="$(printf 'STDIN' | bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "FLAG" --prompt-file - 2>&1)" || rc=$?
assert_eq "combining --prompt and --prompt-file fails" "1" "$rc"
assert_contains "combining prompt sources error" "$err" "cannot combine"

out="$(bash -c 'bash "$1" ask claude --cwd "$2" --prompt-file <(printf "from-procsub")' _ "$SCRIPT" "$WORK_DIR" 2>/dev/null)"
assert_contains "--prompt-file accepts process substitution" "$out" "STDIN=from-procsub"

for stdin_cli in claude codex grok; do
  trailing_file="$WORK_DIR/trailing-${stdin_cli}.txt"
  printf 'hello\n\n' > "$trailing_file"
  out="$(bash "$SCRIPT" ask "$stdin_cli" --cwd "$WORK_DIR" --prompt-file "$trailing_file" 2>/dev/null)"
  assert_contains "$stdin_cli preserves trailing newlines" "$out" "STDIN_LEN=7"
done

large_prompt="$WORK_DIR/large-prompt.txt"
head -c 262144 /dev/zero | tr '\0' 'a' > "$large_prompt"
out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt-file "$large_prompt" 2>/dev/null)"
assert_contains "large 256KB prompt succeeds via stdin" "$out" "STDIN_LEN=262144"

oversized_agy="$WORK_DIR/oversized-agy.txt"
head -c 524289 /dev/zero | tr '\0' 'a' > "$oversized_agy"
reset_runs
rc=0
err="$(bash "$SCRIPT" ask agy --cwd "$WORK_DIR" --prompt-file "$oversized_agy" 2>&1)" || rc=$?
assert_eq "oversized agy prompt fails before exec" "1" "$rc"
assert_contains "oversized agy prompt names argv limit" "$err" "exceeds safe argv limit"
assert_eq "oversized agy prompt leaves no run root" "0" "$(count_runs)"

# Streaming with jq
if [[ "$HAVE_JQ" == "1" ]]; then
  for spec in \
    "grok:__STREAM__:Hello stream:[tool] read_file:{\"type\":WARN-GROK" \
    "claude:__CLAUDE_STREAM__:Claude :[tool] Read:stream_event:WARN-CLAUDE" \
    "codex:__CODEX_STREAM__:Codex live:[tool] shell cat a.txt:item.completed:WARN-CODEX" \
    "agy:__AGY_STREAM__:Agy live:[tool] read_file:step_update:WARN-AGY"; do
    IFS=: read -r s_cli s_marker s_text s_tool s_raw s_warn <<< "$spec"
    reset_runs
    out="$(bash "$SCRIPT" ask "$s_cli" --cwd "$WORK_DIR" --prompt "$s_marker" 2>"$err_file")"
    err="$(cat "$err_file")"
    assert_contains "$s_cli stream renders text" "$out" "$s_text"
    assert_contains "$s_cli stream renders tool line" "$out" "$s_tool"
    assert_not_contains "$s_cli stream hides raw json" "$out" "$s_raw"
    assert_not_contains "$s_cli stream keeps stdout clean of stderr on success" "$out" "$s_warn"
    assert_contains "$s_cli stream forwards stderr warning on success" "$err" "$s_warn"

    reset_runs
    out="$(bash "$SCRIPT" ask "$s_cli" --cwd "$WORK_DIR" --prompt "$s_marker __FAIL__" 2>/dev/null)" || true
    assert_contains "$s_cli stream appends stderr on failure" "$out" "$s_warn"
  done

  out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "__CLAUDE_STREAM__" 2>"$err_file")"
  err="$(cat "$err_file")"
  assert_contains "claude stderr prints resume command" "$err" "(claude --resume "
  assert_eq "claude session id logs once" "1" "$(grep -cF "(claude --resume " "$err_file")"

  out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "resume test" -- --resume prev-id 2>/dev/null)"
  assert_not_contains "claude explicit --resume skips auto --session-id" "$out" "--session-id"

  out="$(bash "$SCRIPT" ask agy --cwd "$WORK_DIR" --prompt "__AGY_STREAM__" 2>"$err_file")"
  assert_contains "agy stderr prints resume command" "$(cat "$err_file")" "agy session conv-test-123 (agy --resume conv-test-123)"
  assert_contains "agy stream renders subagent step" "$out" "[tool] invoke_subagent"

  out="$(bash "$SCRIPT" ask codex --cwd "$WORK_DIR" --prompt "__CODEX_STREAM__" 2>"$err_file")"
  assert_contains "codex stderr prints resume command" "$(cat "$err_file")" "codex session 01a2c4cf-test-7772-b986-e80de38a7abb (codex resume 01a2c4cf-test-7772-b986-e80de38a7abb)"

  out="$(bash "$SCRIPT" ask codex --cwd "$WORK_DIR" --prompt "raw json" -- --json 2>/dev/null)"
  assert_eq "codex explicit --json appears once" "1" "$(printf '%s\n' "$out" | grep -c '^ARG[0-9]*=--json$')"

  reset_runs
  out="$(bash "$SCRIPT" fanout --cwd "$WORK_DIR" --task "grok=__STREAM__" --task "claude=__CLAUDE_STREAM__" 2>"$err_file")"
  err="$(cat "$err_file")"
  assert_not_contains "fanout stream keeps stdout clean of grok stderr" "$out" "WARN-GROK"
  assert_not_contains "fanout stream keeps stdout clean of claude stderr" "$out" "WARN-CLAUDE"
  assert_contains "fanout stream labels grok stderr" "$err" "[1] grok stderr:"
  assert_contains "fanout stream forwards grok stderr" "$err" "WARN-GROK"
  assert_contains "fanout stream labels claude stderr" "$err" "[2] claude stderr:"
  assert_contains "fanout stream forwards claude stderr" "$err" "WARN-CLAUDE"

  out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "override" -- --output-format json 2>/dev/null)"
  assert_not_contains "explicit --output-format disables auto stream-json" "$out" "stream-json"

  out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "__CLAUDE_NODELTA__" 2>/dev/null)"
  # shellcheck disable=SC2016
  assert_contains "claude no-delta result prints result text" "$out" 'Total cost: $0.01'

  for case_spec in \
    "claude:__CLAUDE_IS_ERROR__:[error] Prompt is too long:WARN-CLAUDE-ERR" \
    "claude:__CLAUDE_EMPTY_ERR__:[error] quota exhausted:" \
    "grok:__GROK_ERROR__:[error] model overloaded:" \
    "codex:__CODEX_ERROR__:[error] model not found:" \
    "agy:__AGY_ERROR__:[error] quota exhausted:" \
    "agy:__AGY_BAD_EVENT__:Cannot index:"; do
    IFS=: read -r e_cli e_marker e_needle e_stderr <<< "$case_spec"
    reset_runs
    rc=0
    out="$(bash "$SCRIPT" ask "$e_cli" --cwd "$WORK_DIR" --prompt "$e_marker" 2>/dev/null)" || rc=$?
    assert_eq "$e_cli $e_marker exits 1" "1" "$rc"
    assert_contains "$e_cli $e_marker reports cause" "$out" "$e_needle"
    [[ -n "$e_stderr" ]] && assert_contains "$e_cli $e_marker appends stderr" "$out" "$e_stderr"
    assert_eq "$e_cli $e_marker keeps run root" "1" "$(count_runs)"
  done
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
  --task "codex=task three" \
  --task "agy=task four" 2>"$err_file")"
assert_contains "fanout section 1" "$out" "=== [1] claude (haiku) [exit=0] ==="
assert_contains "fanout section 2" "$out" "=== [2] grok [exit=0] ==="
assert_contains "fanout reads @file prompt" "$out" "STDIN=From file task"
assert_contains "fanout section 3" "$out" "=== [3] codex [exit=0] ==="
assert_contains "fanout section 4" "$out" "=== [4] agy [exit=0] ==="
assert_contains "fanout is read-only for claude" "$out" "=--safe-mode"
assert_contains "fanout is read-only for grok" "$out" "=MCPTool"
assert_contains "fanout is read-only for codex" "$out" "=--ignore-user-config"
assert_contains "fanout is read-only for agy" "$out" '"download_url(*)"'
assert_not_contains "fanout prints no resume command" "$(cat "$err_file")" "--resume"
assert_not_contains "fanout prints no codex resume command" "$(cat "$err_file")" "codex resume"

out="$(bash "$SCRIPT" fanout --cwd "$WORK_DIR" --read-only --task "claude=a=b=c" 2>/dev/null)"
assert_contains "fanout accepts --read-only flag" "$out" "=--safe-mode"
assert_contains "fanout preserves = inside task prompt" "$out" "STDIN=a=b=c"

out="$(bash -c 'bash "$1" fanout --cwd "$2" --task "claude=@"<(printf "fanout-procsub")' _ "$SCRIPT" "$WORK_DIR" 2>/dev/null)"
assert_contains "fanout accepts @process-substitution" "$out" "STDIN=fanout-procsub"

reset_runs
rc=0
err="$(bash "$SCRIPT" fanout --cwd "$WORK_DIR" --task "claude=   " 2>&1)" || rc=$?
assert_eq "fanout rejects whitespace-only task" "1" "$rc"
assert_contains "fanout whitespace-only message" "$err" "task prompt is empty for claude"
assert_eq "fanout whitespace-only cleans run root" "0" "$(count_runs)"

rc=0
out="$(bash "$SCRIPT" fanout --cwd "$WORK_DIR" --task "claude=ok" --task "grok=__FAIL__" 2>/dev/null)" || rc=$?
assert_eq "fanout propagates non-zero exit" "1" "$rc"
assert_contains "fanout records failing exit code" "$out" "=== [2] grok [exit=7] ==="

reset_runs
rc=0
err="$(bash "$SCRIPT" fanout --cwd "$WORK_DIR" --task "malformed-no-equals" 2>&1)" || rc=$?
assert_eq "fanout rejects malformed --task" "1" "$rc"
assert_contains "fanout malformed --task message" "$err" "invalid --task format"

reset_runs
unspawned_marker="$WORK_DIR/should-not-start"
rc=0
err="$(bash "$SCRIPT" fanout --cwd "$WORK_DIR" \
  --task "claude=__TOUCH__$unspawned_marker" \
  --task "grok=@$WORK_DIR/nonexistent-prompt.txt" 2>&1 >/dev/null)" || rc=$?
assert_eq "fanout rejects invalid later task" "1" "$rc"
assert_true "fanout validates all tasks before spawning" test ! -e "$unspawned_marker"
assert_not_contains "fanout pre-spawn failure does not log session id" "$err" "claude session "
assert_eq "fanout pre-spawn failure cleans run root" "0" "$(count_runs)"

# Failed run keeps artifacts
reset_runs
rc=0
out="$(bash "$SCRIPT" ask grok --cwd "$WORK_DIR" --prompt "__FAIL__" 2>"$err_file")" || rc=$?
err="$(cat "$err_file")"
root="$(first_root)"
assert_eq "failed run returns worker exit code" "7" "$rc"
assert_eq "failed run keeps run root" "1" "$(count_runs)"
assert_true "failed run keeps output.txt" test -f "$root/1-grok/output.txt"
assert_true "failed run keeps session_id" test -s "$root/1-grok/session_id"
assert_contains "failed run logs kept dir" "$err" "run kept: $root"

# Timeout kills worker + grandchild and preserves partial output
reset_runs
gc_timeout="$WORK_DIR/gc-timeout"
rc=0
out="$(bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --timeout 1 --prompt "__GRANDCHILD__$gc_timeout" 2>/dev/null)" || rc=$?
assert_eq "timeout returns 124" "124" "$rc"
assert_contains "timeout logs message" "$out" "timed out after 1s"
assert_eq "timeout keeps run root" "1" "$(count_runs)"
if [[ -s "$gc_timeout" ]]; then
  read -r wp gcp < "$gc_timeout"
  assert_true "timeout kills worker pid" wait_for_pid_exit "$wp"
  assert_true "timeout kills grandchild pid" wait_for_pid_exit "$gcp"
else
  assert_true "timeout grandchild marker created" false
fi

if [[ "$HAVE_JQ" == "1" ]]; then
  reset_runs
  rc=0
  out="$(bash "$SCRIPT" ask grok --cwd "$WORK_DIR" --timeout 2 --prompt "__PARTIAL__" 2>/dev/null)" || rc=$?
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
assert_true "TERM test: worker started" test -s "$gc_term"
read -r wp gcp < "$gc_term"
kill -TERM "$relay_pid"
rc=0; wait "$relay_pid" || rc=$?
assert_eq "TERM exits 143" "143" "$rc"
assert_eq "TERM keeps run root" "1" "$(count_runs)"
assert_true "TERM kills worker pid" wait_for_pid_exit "$wp"
assert_true "TERM kills grandchild pid" wait_for_pid_exit "$gcp"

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
assert_true "INT test: fanout workers started" test -s "$gc_int1" -a -s "$gc_int2"
read -r wp1 gcp1 < "$gc_int1"
read -r wp2 gcp2 < "$gc_int2"
kill -INT "$relay_pid"
rc=0; wait "$relay_pid" || rc=$?
assert_eq "INT exits 130" "130" "$rc"
assert_eq "INT keeps run root" "1" "$(count_runs)"
assert_true "INT kills fanout worker 1" wait_for_pid_exit "$wp1"
assert_true "INT kills fanout grandchild 1" wait_for_pid_exit "$gcp1"
assert_true "INT kills fanout worker 2" wait_for_pid_exit "$wp2"
assert_true "INT kills fanout grandchild 2" wait_for_pid_exit "$gcp2"

# HUP (129) kills worker + grandchild and keeps run root
reset_runs
gc_hup="$WORK_DIR/gc-hup"
bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --timeout 60 --prompt "__GRANDCHILD__$gc_hup" >/dev/null 2>&1 &
relay_pid=$!
wait_for_files "$gc_hup"
assert_true "HUP test: worker started" test -s "$gc_hup"
read -r wp gcp < "$gc_hup"
kill -HUP "$relay_pid"
rc=0; wait "$relay_pid" || rc=$?
assert_eq "HUP exits 129" "129" "$rc"
assert_eq "HUP keeps run root" "1" "$(count_runs)"
assert_true "HUP kills worker pid" wait_for_pid_exit "$wp"
assert_true "HUP kills grandchild pid" wait_for_pid_exit "$gcp"

# Worker exiting 0 with leftover same-group background child still cleans up the orphan
reset_runs
orphan_file="$WORK_DIR/orphan-exit0"
rc=0
out="$(bash "$SCRIPT" ask grok --cwd "$WORK_DIR" --timeout 10 --prompt "__ORPHAN_EXIT0__$orphan_file" 2>/dev/null)" || rc=$?
assert_eq "orphan-on-exit0 returns 0" "0" "$rc"
assert_true "orphan-on-exit0 recorded child pid" test -s "$orphan_file"
if [[ -s "$orphan_file" ]]; then
  read -r opid < "$orphan_file"
  assert_true "orphan-on-exit0 kills leftover same-group child" wait_for_pid_exit "$opid"
fi

# External SIGKILL of worker subshell surfaces stderr.txt and exits 1
reset_runs
k9_file="$WORK_DIR/k9-worker"
k9_out="$WORK_DIR/k9.out"
bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --timeout 30 --prompt "__STDERR_SLEEP__$k9_file" >"$k9_out" 2>/dev/null &
relay_pid=$!
wait_for_files "$k9_file"
assert_true "SIGKILL subshell test: worker started" test -s "$k9_file"
subshell_pid="$(ps -eo pid=,ppid= | awk -v p="$relay_pid" '$2 == p { print $1; exit }')"
kill -9 "$subshell_pid" 2>/dev/null || true
rc=0; wait "$relay_pid" || rc=$?
assert_eq "SIGKILL of worker subshell exits 1" "1" "$rc"
assert_contains "SIGKILL of worker subshell surfaces stderr.txt" "$(cat "$k9_out")" "STDERR-BEFORE-SIGKILL"
if [[ -s "$k9_file" ]]; then
  read -r k9_child < "$k9_file"
  assert_true "SIGKILL of worker subshell cleans worker group" wait_for_pid_exit "$k9_child"
fi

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
for depth in 1 invalid 08 09; do
  rc=0
  err="$(CLI_HANDOFF_DEPTH=$depth bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "nested" 2>&1)" || rc=$?
  assert_eq "CLI_HANDOFF_DEPTH=$depth blocks ask" "1" "$rc"
  assert_contains "CLI_HANDOFF_DEPTH=$depth mentions --allow-nested" "$err" "--allow-nested"
done

rc=0
err="$(CLI_HANDOFF_DEPTH=1 bash "$SCRIPT" fanout --cwd "$WORK_DIR" --task "claude=nested" 2>&1)" || rc=$?
assert_eq "CLI_HANDOFF_DEPTH=1 blocks fanout" "1" "$rc"
assert_contains "blocked fanout mentions --allow-nested" "$err" "--allow-nested"

out="$(CLI_HANDOFF_DEPTH=1 bash "$SCRIPT" detect)"
assert_contains "CLI_HANDOFF_DEPTH=1 allows detect" "$out" "claude	installed"

out="$(CLI_HANDOFF_DEPTH=1 bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --allow-nested --prompt "ok" 2>/dev/null)"
assert_contains "ask --allow-nested increments depth" "$out" "CLI_HANDOFF_DEPTH=2"

out="$(CLI_HANDOFF_DEPTH=1 bash "$SCRIPT" fanout --cwd "$WORK_DIR" --allow-nested --task "claude=ok" 2>/dev/null)"
assert_contains "fanout --allow-nested succeeds" "$out" "=== [1] claude [exit=0] ==="

# CLAUDE_CODE_EFFORT_LEVEL handling
out="$(CLAUDE_CODE_EFFORT_LEVEL=low bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "keep effort env" 2>/dev/null)"
assert_contains "CLAUDE_CODE_EFFORT_LEVEL preserved without --effort" "$out" "CLAUDE_CODE_EFFORT_LEVEL=low"

out="$(CLAUDE_CODE_EFFORT_LEVEL=low bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "override" -- --effort high 2>/dev/null)"
assert_contains "CLAUDE_CODE_EFFORT_LEVEL unset with --effort high" "$out" "CLAUDE_CODE_EFFORT_LEVEL=unset"

out="$(CLAUDE_CODE_EFFORT_LEVEL=low bash "$SCRIPT" ask claude --cwd "$WORK_DIR" --prompt "override" -- --effort=max 2>/dev/null)"
assert_contains "CLAUDE_CODE_EFFORT_LEVEL unset with --effort=max" "$out" "CLAUDE_CODE_EFFORT_LEVEL=unset"

# Reaped workers are never signalled
kill_log="$WORK_DIR/kill.log"
: > "$kill_log"
(
  export KILL_LOG="$kill_log"
  # shellcheck disable=SC2329
  kill() { printf '%s\n' "$*" >> "$KILL_LOG"; builtin kill "$@"; }
  export -f kill
  bash "$SCRIPT" ask grok --cwd "$WORK_DIR" --prompt "__FAIL__" >/dev/null 2>&1
) || true
assert_eq "cleanup sends no signal to a reaped worker" "" "$(grep -v '^-0 ' "$kill_log" || true)"

# fanout timeout returns 124 and ask --help exits 0
rc=0
bash "$SCRIPT" fanout --cwd "$WORK_DIR" --timeout 1 --task "claude=ok" --task "grok=__SLEEP__" >/dev/null 2>&1 || rc=$?
assert_eq "fanout timeout returns 124" "124" "$rc"

rc=0
out="$(bash "$SCRIPT" ask --help 2>&1)" || rc=$?
assert_eq "ask --help exits 0" "0" "$rc"
assert_contains "ask --help prints usage" "$out" "Usage:"

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
