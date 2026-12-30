#!/usr/bin/env bash
set -euo pipefail

SUPPORTED_CLIS=(claude codex agy grok)
AGY_DENY='"write_file(*)","command(*)","mcp(*)","execute_url(*)","download_url(*)"'
DEFAULT_TIMEOUT=900
READONLY_FLAGS=()
RUN_ROOT=""
WORKER_PIDS=()
WORKER_PGIDS=()
OPT_SHIFT=0
RESOLVED_CWD=""

# shellcheck disable=SC2016
SESSION_ID_AWK='{
  if (!d && match($0, /"(conversation_id|thread_id)"[ \t\r\n]*:[ \t\r\n]*"[^"]+"/)) {
    s = substr($0, RSTART, RLENGTH)
    sub(/^.*"(conversation_id|thread_id)"[ \t\r\n]*:[ \t\r\n]*"/, "", s)
    sub(/"$/, "", s)
    print s > f
    close(f)
    d = 1
  }
  print
  fflush()
}'

die() { printf '[cli-handoff] error: %s\n' "$*" >&2; exit 1; }
log() { printf '[cli-handoff] %s\n' "$*" >&2; }

usage() {
  cat <<'EOF'
Usage:
  cli-handoff.sh detect
  cli-handoff.sh ask <cli> [options] [-- <extra-cli-args...>]
  cli-handoff.sh fanout [options] --task "<cli[:model]>=<prompt|@file>" [--task ...] [-- <extra-cli-args...>]

Supported CLIs: claude, codex, agy, grok

Options:
  -m, --model <model>       Model ID or alias (ask only)
  -C, --cwd <dir>           Working directory (default: current directory)
  -t, --timeout <seconds>   Timeout in seconds (default: 900)
      --read-only           Block writes, shell, and MCP (fanout is always read-only;
                            only --effort may follow --). Default: CLI's own permissions
      --allow-nested        Allow nested calls from a spawned worker
  -p, --prompt <text>       Prompt text, or pipe stdin (ask only)
      --prompt-file <path>  Read prompt from a file or - for stdin (ask only)
      --task <spec>         Task for fanout: cli[:model]=prompt or cli[:model]=@file
  -h, --help                Show this help

Environment:
  CLI_HANDOFF_DEPTH         Nesting depth in workers; blocks nested calls without --allow-nested
  CLI_HANDOFF_DIR           Run directory root (default: ${TMPDIR:-/tmp}/cli-handoff)
EOF
}

# Build a streaming jq filter for $1, parsing each JSON line once and halting with 42 on stream errors.
set_stream_filter() {
  local upd body
  # shellcheck disable=SC2016
  case "$1" in
    grok)
      upd='if $e.type == "error" then .e = true else . end'
      body='if $e.type == "text" then ($e.data // "")
        elif $e.type == "tool_call" then "\n[tool] \($e.title // $e.toolName // "?") \($e.rawInput // {} | tojson | .[0:120])\n"
        elif $e.type == "error" then "\n[error] \(($e.message | ne) // ($e.error | ne) // "unknown")\n"
        elif $e.type == "end" then "\n" else empty end'
      ;;
    claude)
      upd='if $e.type == "stream_event" and $e.event.type == "content_block_delta" and $e.event.delta.type == "text_delta" then .d = true
        elif $e.type == "result" and $e.is_error == true then .e = true else . end'
      body='if $e.type == "stream_event" and $e.event.type == "content_block_delta" and $e.event.delta.type == "text_delta" then ($e.event.delta.text // "")
        elif $e.type == "assistant" then (($e.message.content // [])[] | select(.type == "tool_use") | "\n[tool] \(.name // "?") \(.input // {} | tojson | .[0:120])\n")
        elif $e.type == "result" and $e.is_error == true then "\n[error] \(($e.result | ne) // (($e.errors // []) | if length > 0 then join("; ") else null end | ne) // "unknown")\n"
        elif $e.type == "result" then (if .d then "\n" else ($e.result // "") + "\n" end) else empty end'
      ;;
    agy)
      upd='if $e.event == "result" and $e.result.status != "SUCCESS" then .e = true else . end'
      body='if $e.event == "step_update" and $e.step_update.step_type == "agent_response" and ($e.step_update.text_delta // "") != "" then $e.step_update.text_delta
        elif $e.event == "step_update" and ($e.step_update.step_type == "tool" or $e.step_update.step_type == "subagent") and $e.step_update.state == "ACTIVE" then "\n[tool] \($e.step_update.tool_name // $e.step_update.tool_info.name // "?") \($e.step_update.tool_info.parameters // $e.step_update.subagent_info // {} | tojson | .[0:120])\n"
        elif $e.event == "result" and $e.result.status != "SUCCESS" then "\n[error] \(($e.result.error | ne) // ($e.result.status | ne) // "unknown")\n" else empty end'
      ;;
    codex)
      upd='if $e.type == "error" or $e.type == "turn.failed" then .e = true else . end'
      body='if $e.type == "item.completed" and $e.item.type == "agent_message" and ($e.item.text // "") != "" then "\($e.item.text)\n"
        elif $e.type == "item.started" and $e.item.type == "command_execution" then "\n[tool] shell \($e.item.command // "" | .[0:120])\n"
        elif $e.type == "item.started" and $e.item.type == "mcp_tool_call" then "\n[tool] \($e.item.server // "mcp").\($e.item.tool // "?") \($e.item.arguments // {} | tojson | .[0:120])\n"
        elif $e.type == "item.started" and $e.item.type == "file_change" then "\n[tool] file_change \($e.item.changes // [] | tojson | .[0:120])\n"
        elif $e.type == "item.started" and $e.item.type == "web_search" then "\n[tool] web_search \($e.item.query // "" | .[0:120])\n"
        elif $e.type == "error" then "\n[error] \(($e.message | ne) // "unknown")\n"
        elif $e.type == "turn.failed" then "\n[error] \(($e.error.message | ne) // ($e.message | ne) // "unknown")\n"
        else empty end'
      ;;
  esac
  # shellcheck disable=SC2016
  STREAM_FILTER='def ne: if type == "string" and length > 0 then . else null end; foreach ((inputs | [., (try fromjson catch null)]), null) as $x ({d:false, e:false}; if $x == null or ($x[1] | type) != "object" then . else ($x[1] as $e | '"$upd"') end; if $x == null then (if .e then ("" | halt_error(42)) else empty end) elif ($x[1] | type) != "object" then $x[0] + "\n" else ($x[1] as $e | '"$body"') end)'
}

pid_running() {
  local st
  st="$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ' || true)"
  [[ -n "$st" && "$st" != Z* ]]
}

collect_descendants() {
  ps -eo pid=,ppid= 2>/dev/null | awk -v r="$1" '
    { kids[$2] = kids[$2] " " $1 }
    END {
      q[1] = r; h = 1; t = 1
      while (h <= t) {
        n = split(kids[q[h++]], a, " ")
        for (i = 1; i <= n; i++) if (a[i] != "" && !seen[a[i]]++) { q[++t] = a[i]; print a[i] }
      }
    }'
}

signal_worker() {
  local sig="$1" pid="$2" pgid="$3" desc d
  desc="$(collect_descendants "$pid" || true)"
  [[ -n "$pgid" ]] && { kill "-$sig" -- "-$pgid" 2>/dev/null || true; }
  kill "-$sig" "$pid" 2>/dev/null || true
  for d in $desc; do
    kill "-$sig" "$d" 2>/dev/null || true
  done
}

reap_worker() {
  local idx="$1" pid="${WORKER_PIDS[$1]}" pgid="${WORKER_PGIDS[$1]}"
  [[ -n "$pid" ]] || return 0
  wait "$pid" 2>/dev/null || true
  # Any worker (even on exit 0) can leave background processes in its group; a live group cannot have been reused.
  if [[ -n "$pgid" ]] && kill -0 -- "-$pgid" 2>/dev/null; then
    kill -TERM -- "-$pgid" 2>/dev/null || true
    for _ in 1 2 3; do
      kill -0 -- "-$pgid" 2>/dev/null || break
      sleep 0.1
    done
    kill -KILL -- "-$pgid" 2>/dev/null || true
  fi
  WORKER_PIDS[idx]=""
  WORKER_PGIDS[idx]=""
}

kill_worker_indices() {
  local indices=() idx pid pgid alive
  for idx in "$@"; do
    [[ -z "${WORKER_PIDS[$idx]}" ]] || indices+=("$idx")
  done
  (( ${#indices[@]} > 0 )) || return 0

  for idx in "${indices[@]}"; do
    signal_worker TERM "${WORKER_PIDS[$idx]}" "${WORKER_PGIDS[$idx]}"
  done

  for _ in 1 2 3; do
    alive=0
    for idx in "${indices[@]}"; do
      pid="${WORKER_PIDS[$idx]}"
      pgid="${WORKER_PGIDS[$idx]}"
      if pid_running "$pid" || { [[ -n "$pgid" ]] && kill -0 -- "-$pgid" 2>/dev/null; }; then
        alive=1
        break
      fi
    done
    [[ "$alive" == "0" ]] && break
    sleep 0.1
  done

  for idx in "${indices[@]}"; do
    pid="${WORKER_PIDS[$idx]}"
    signal_worker KILL "$pid" "${WORKER_PGIDS[$idx]}"
    wait "$pid" 2>/dev/null || true
    WORKER_PIDS[idx]=""
    WORKER_PGIDS[idx]=""
  done
}

on_exit() {
  local rc="$1"
  trap '' INT TERM HUP
  if [[ "$rc" != "0" && ${#WORKER_PIDS[@]} -gt 0 ]]; then
    kill_worker_indices "${!WORKER_PIDS[@]}"
  fi
  [[ -n "$RUN_ROOT" && -d "$RUN_ROOT" ]] || return 0
  if [[ "$rc" == "0" || ${#WORKER_PIDS[@]} -eq 0 ]]; then
    rm -rf "$RUN_ROOT"
  else
    log "run kept: $RUN_ROOT"
  fi
}
trap 'on_exit $?' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

make_run_root() {
  local tmp="${TMPDIR:-/tmp}"
  local base="${CLI_HANDOFF_DIR:-${tmp%/}/cli-handoff}"
  mkdir -p "$base"
  RUN_ROOT="$(mktemp -d "$(cd "$base" && pwd)/$(date +%Y%m%d-%H%M%S)-XXXXXX")"
}

new_session_id() {
  if command -v uuidgen >/dev/null 2>&1; then
    uuidgen | tr '[:upper:]' '[:lower:]'
  elif [[ -r /proc/sys/kernel/random/uuid ]]; then
    cat /proc/sys/kernel/random/uuid
  fi
}

emit_worker_stderr() {
  local run_dir="$1" rc="$2" label="${3:-}"
  if [[ "$rc" == "0" && -s "$run_dir/stderr.txt" ]]; then
    [[ -n "$label" ]] && log "$label stderr:"
    awk '1' "$run_dir/stderr.txt" >&2
  fi
}

require_cli() {
  [[ " ${SUPPORTED_CLIS[*]} " == *" $1 "* && "$1" != *" "* ]] || die "unsupported CLI '$1'. Supported: ${SUPPORTED_CLIS[*]}"
  command -v "$1" >/dev/null 2>&1 || die "CLI '$1' is not installed or not on PATH"
}

cmd_detect() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help) usage; return 0 ;;
      *) die "unknown option for detect: $1" ;;
    esac
  done
  local tool tool_path found=0
  for tool in "${SUPPORTED_CLIS[@]}"; do
    if tool_path="$(command -v "$tool" 2>/dev/null)"; then
      printf '%s\tinstalled\t%s\n' "$tool" "$tool_path"
      found=1
    else
      printf '%s\tmissing\t-\n' "$tool"
    fi
  done
  [[ "$found" == "1" ]]
}

# Everything --read-only adds to a CLI. This is the only place.
set_readonly_flags() {
  local cli="$1" run_dir="$2" claude_tools="Read,Glob,Grep,WebSearch,WebFetch"
  case "$cli" in
    claude) READONLY_FLAGS=(--safe-mode --no-session-persistence --tools "$claude_tools" --permission-mode dontAsk --allowedTools "$claude_tools") ;;
    codex)  READONLY_FLAGS=(--sandbox read-only --ephemeral --no-read-memories --no-subagents --ignore-user-config --ignore-rules) ;;
    grok)   READONLY_FLAGS=(--permission-mode dontAsk --sandbox read-only --no-memory --tools "read_file,grep,list_dir,web_search,web_fetch" --disallowed-tools FetchMcpResource --deny Edit --deny Bash --deny MCPTool --no-subagents) ;;
    agy)
      write_agy_readonly_settings "$run_dir/agy-settings.json" 2>>"$run_dir/output.txt" || { write_exit_code "$run_dir" 1; exit 1; }
      READONLY_FLAGS=(--settings "$run_dir/agy-settings.json")
      ;;
  esac
}

check_readonly_args() {
  local val
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --effort=*)
        val="${1#--effort=}"
        [[ -n "$val" && "$val" != -* ]] || die "--effort requires a non-flag value"
        shift
        ;;
      --effort)
        [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || die "--effort requires a non-flag value"
        shift 2
        ;;
      *) die "--read-only allows only --effort after --, got: $1" ;;
    esac
  done
}

write_agy_readonly_settings() {
  local dest="$1" user_settings="${HOME}/.gemini/antigravity-cli/settings.json"
  if command -v jq >/dev/null 2>&1 && [[ -r "$user_settings" ]]; then
    if jq -n --slurpfile u "$user_settings" --argjson deny "[$AGY_DENY]" '
      (($u[0].permissions.deny // []) | if type == "array" then . else [] end) as $d
      | {permissions: {deny: ($d + $deny | unique)}}
    ' > "$dest" 2>/dev/null && [[ -s "$dest" ]]; then
      return 0
    fi
  fi
  printf '{"permissions":{"deny":[%s]}}\n' "$AGY_DENY" > "$dest"
}

has_arg_prefix() {
  local prefix="$1" a
  shift
  for a in "$@"; do
    [[ "$a" == "$prefix" || "$a" == "$prefix="* ]] && return 0
  done
  return 1
}

write_exit_code() {
  printf '%s\n' "$2" > "$1/exit_code.tmp" && mv "$1/exit_code.tmp" "$1/exit_code"
}

current_depth() {
  local depth="${CLI_HANDOFF_DEPTH:-0}"
  [[ "$depth" =~ ^[0-9]{1,9}$ ]] || depth=1
  # Base 10: a leading zero would otherwise be read as octal, and 08 would fail open.
  printf '%s' "$((10#$depth))"
}

check_recursion_guard() {
  local depth
  depth="$(current_depth)"
  if [[ "$1" != "1" ]] && (( depth >= 1 )); then
    die "refusing nested cli-handoff call (CLI_HANDOFF_DEPTH=${CLI_HANDOFF_DEPTH:-}). Pass --allow-nested to override."
  fi
}

prepare_common_run() {
  [[ -d "$1" ]] || die "working directory does not exist: $1"
  [[ "$2" =~ ^[1-9][0-9]*$ ]] || die "timeout must be a positive integer: $2"
  RESOLVED_CWD="$(cd "$1" && pwd)"
}

read_prompt_file() {
  local src="$1" dest="$2" kind="$3"
  [[ -r "$src" && ! -d "$src" ]] || die "$kind not found: $src"
  cat "$src" > "$dest"
}

check_prompt_ready() {
  local file="$1" cli="$2" label="${3:-}" bytes limit
  LC_ALL=C grep -q '[^[:space:]]' "$file" || die "${label:+task }prompt is empty${label:+ for $label}"
  [[ "$cli" == "agy" ]] || return 0
  limit=524288
  [[ "$(uname -s)" == "Linux" ]] && limit=120000
  bytes="$(wc -c < "$file" | tr -d ' ')"
  (( bytes <= limit )) || die "agy prompt (${bytes} bytes) exceeds safe argv limit (${limit} bytes); reference files on disk or use claude, codex, or grok"
}

prepare_worker_files() {
  local run_dir="$1" cli="$2" read_only="$3" flag sid
  shift 3
  : > "$run_dir/output.txt"
  [[ "$cli" != "agy" && "$cli" != "codex" && "$read_only" != "1" ]] || return 0
  for flag in --session-id -s --resume -r --continue -c; do
    has_arg_prefix "$flag" "$@" && return 0
  done
  sid="$(new_session_id)"
  [[ -n "$sid" ]] && printf '%s\n' "$sid" > "$run_dir/session_id"
}

run_worker() {
  trap - EXIT INT TERM HUP
  set +e
  set +o pipefail

  local run_dir="$1" cli="$2" model="$3" cwd="$4" read_only="$5"
  shift 5
  local extra_args=("$@")

  unset CLAUDECODE
  export CLI_HANDOFF_DEPTH="$(( $(current_depth) + 1 ))"
  if [[ "$cli" == "claude" ]] && has_arg_prefix "--effort" ${extra_args[@]+"${extra_args[@]}"}; then
    unset CLAUDE_CODE_EFFORT_LEVEL
  fi

  cd "$cwd" || { write_exit_code "$run_dir" 1; exit 1; }

  local session_id="" STREAM_FILTER=""
  [[ -s "$run_dir/session_id" ]] && session_id="$(<"$run_dir/session_id")"
  if command -v jq >/dev/null 2>&1 \
    && ! has_arg_prefix "--output-format" ${extra_args[@]+"${extra_args[@]}"} \
    && ! { [[ "$cli" == "codex" ]] && has_arg_prefix "--json" ${extra_args[@]+"${extra_args[@]}"}; }; then
    set_stream_filter "$cli"
  fi

  local cmd=() stdin_file="$run_dir/prompt.txt"
  case "$cli" in
    claude)
      cmd=(claude -p)
      [[ -n "$model" ]] && cmd+=(--model "$model")
      [[ -n "$session_id" ]] && cmd+=(--session-id "$session_id")
      [[ -n "$STREAM_FILTER" ]] && cmd+=(--output-format stream-json --verbose --include-partial-messages)
      ;;
    codex)
      cmd=(codex exec --skip-git-repo-check)
      [[ -n "$model" ]] && cmd+=(-m "$model")
      [[ -n "$STREAM_FILTER" ]] && cmd+=(--json)
      ;;
    agy)
      stdin_file=/dev/null
      cmd=(agy -p "$(cat "$run_dir/prompt.txt")" --disable-slash-commands)
      [[ -n "$model" ]] && cmd+=(--model "$model")
      [[ -n "$STREAM_FILTER" ]] && cmd+=(--output-format stream-json)
      ;;
    grok)
      cmd=(grok -p)
      [[ -n "$model" ]] && cmd+=(-m "$model")
      [[ -n "$session_id" ]] && cmd+=(-s "$session_id")
      [[ -n "$STREAM_FILTER" ]] && cmd+=(--output-format streaming-json)
      ;;
  esac

  if [[ "$read_only" == "1" ]]; then
    set_readonly_flags "$cli" "$run_dir"
    cmd+=("${READONLY_FLAGS[@]}")
  fi
  (( ${#extra_args[@]} > 0 )) && cmd+=("${extra_args[@]}")
  [[ "$cli" == "codex" ]] && cmd+=(-)

  local rc=0 pipe_rc=() stage_rc
  : > "$run_dir/stderr.txt"
  if [[ -n "$STREAM_FILTER" ]]; then
    if [[ ( "$cli" == "agy" || "$cli" == "codex" ) && "$read_only" != "1" ]]; then
      "${cmd[@]}" < "$stdin_file" 2>>"$run_dir/stderr.txt" \
        | awk -v f="$run_dir/session_id" "$SESSION_ID_AWK" \
        | jq --unbuffered -nRrj "$STREAM_FILTER" > "$run_dir/output.txt" 2>>"$run_dir/stderr.txt"
    else
      "${cmd[@]}" < "$stdin_file" 2>>"$run_dir/stderr.txt" \
        | jq --unbuffered -nRrj "$STREAM_FILTER" > "$run_dir/output.txt" 2>>"$run_dir/stderr.txt"
    fi
    pipe_rc=("${PIPESTATUS[@]}")
    rc="${pipe_rc[0]}"
    # A filter crash, or an error event it reported (exit 42), fails a worker that exited 0.
    for stage_rc in "${pipe_rc[@]}"; do
      [[ "$rc" != "0" || "$stage_rc" == "0" ]] || rc=1
    done
    [[ "$rc" != "0" && -s "$run_dir/stderr.txt" ]] && cat "$run_dir/stderr.txt" >> "$run_dir/output.txt"
  else
    "${cmd[@]}" < "$stdin_file" > "$run_dir/output.txt" 2>&1
    rc=$?
  fi

  write_exit_code "$run_dir" "$rc"
  exit "$rc"
}

spawn_worker() {
  local run_dir="$1" cli="$2" model="$3" cwd="$4" read_only="$5"
  shift 5
  local parent_pgid worker_pid worker_pgid
  parent_pgid="$(ps -o pgid= -p "$$" 2>/dev/null | tr -d ' ' || true)"
  set -m
  ( run_worker "$run_dir" "$cli" "$model" "$cwd" "$read_only" "$@" ) </dev/null >/dev/null 2>&1 &
  worker_pid=$!
  set +m
  worker_pgid="$(ps -o pgid= -p "$worker_pid" 2>/dev/null | tr -d ' ' || true)"
  if [[ -z "$worker_pgid" || "$worker_pgid" != "$worker_pid" || "$worker_pgid" == "$parent_pgid" ]]; then
    worker_pgid=""
  fi
  WORKER_PIDS+=("$worker_pid")
  WORKER_PGIDS+=("$worker_pgid")
}

wait_for_runs() {
  local timeout="$1" start="$SECONDS" i all_done run_dir
  shift
  local run_dirs=("$@")

  while true; do
    all_done=1
    for i in "${!run_dirs[@]}"; do
      if [[ ! -f "${run_dirs[$i]}/exit_code" ]]; then
        if pid_running "${WORKER_PIDS[$i]}"; then
          all_done=0
          continue
        fi
        if [[ ! -f "${run_dirs[$i]}/exit_code" ]]; then
          [[ -s "${run_dirs[$i]}/stderr.txt" ]] && cat "${run_dirs[$i]}/stderr.txt" >> "${run_dirs[$i]}/output.txt"
          write_exit_code "${run_dirs[$i]}" 1
        fi
      fi
      reap_worker "$i"
    done

    [[ "$all_done" == "1" ]] && return 0

    if (( SECONDS - start >= timeout )); then
      local timed_out=()
      for i in "${!run_dirs[@]}"; do
        [[ ! -f "${run_dirs[$i]}/exit_code" ]] && timed_out+=("$i")
      done
      kill_worker_indices ${timed_out[@]+"${timed_out[@]}"}
      for i in "${timed_out[@]}"; do
        run_dir="${run_dirs[$i]}"
        [[ ! -f "$run_dir/exit_code" ]] || continue
        [[ -s "$run_dir/stderr.txt" ]] && cat "$run_dir/stderr.txt" >> "$run_dir/output.txt"
        printf '\n[cli-handoff] timed out after %ss\n' "$timeout" >> "$run_dir/output.txt"
        write_exit_code "$run_dir" 124
      done
      return 124
    fi

    sleep 0.1
  done
}

# Sets caller's option variables via dynamic scope. Returns 1 when not a shared option.
parse_common_opt() {
  OPT_SHIFT=1
  case "$1" in
    --read-only) read_only=1 ;;
    --allow-nested) allow_nested=1 ;;
    -h|--help) usage; exit 0 ;;
    -C|--cwd|-t|--timeout)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      OPT_SHIFT=2
      case "$1" in
        -C|--cwd) cwd="$2" ;;
        -t|--timeout) timeout="$2" ;;
      esac
      ;;
    *) return 1 ;;
  esac
}

cmd_ask() {
  [[ $# -ge 1 ]] || die "ask requires a CLI name (claude, codex, agy, grok)"
  local cli="$1"
  shift
  if [[ "$cli" == "-h" || "$cli" == "--help" ]]; then usage; return 0; fi
  require_cli "$cli"

  local model="" cwd="$PWD" timeout="$DEFAULT_TIMEOUT" read_only=0 allow_nested=0 prompt="" prompt_set=0 prompt_file="" prompt_file_set=0 extra_args=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -m|--model)     [[ $# -ge 2 ]] || die "$1 requires a value"; model="$2"; shift 2 ;;
      -p|--prompt)    [[ $# -ge 2 ]] || die "$1 requires a value"; prompt="$2"; prompt_set=1; shift 2 ;;
      --prompt-file)  [[ $# -ge 2 ]] || die "$1 requires a value"; prompt_file="$2"; prompt_file_set=1; shift 2 ;;
      --)             shift; extra_args=("$@"); break ;;
      *)              parse_common_opt "$@" || die "unknown option for ask: $1"; shift "$OPT_SHIFT" ;;
    esac
  done

  [[ "$prompt_set" != "1" || "$prompt_file_set" != "1" ]] || die "cannot combine --prompt and --prompt-file"
  check_recursion_guard "$allow_nested"
  [[ "$read_only" != "1" ]] || check_readonly_args ${extra_args[@]+"${extra_args[@]}"}
  prepare_common_run "$cwd" "$timeout"
  cwd="$RESOLVED_CWD"

  make_run_root
  local run_dir="$RUN_ROOT/1-$cli"
  mkdir -p "$run_dir"

  if [[ "$prompt_file_set" == "1" ]]; then
    if [[ "$prompt_file" == "-" ]]; then
      cat > "$run_dir/prompt.txt"
    else
      read_prompt_file "$prompt_file" "$run_dir/prompt.txt" "prompt file"
    fi
  elif [[ "$prompt_set" == "1" ]]; then
    printf '%s' "$prompt" > "$run_dir/prompt.txt"
  elif [[ ! -t 0 ]]; then
    cat > "$run_dir/prompt.txt"
  else
    die "provide a prompt via --prompt, --prompt-file, or stdin"
  fi
  check_prompt_ready "$run_dir/prompt.txt" "$cli"

  prepare_worker_files "$run_dir" "$cli" "$read_only" ${extra_args[@]+"${extra_args[@]}"}
  spawn_worker "$run_dir" "$cli" "$model" "$cwd" "$read_only" ${extra_args[@]+"${extra_args[@]}"}
  log "running $cli${model:+ ($model)}"

  wait_for_runs "$timeout" "$run_dir" || true

  local rc sid
  read -r rc < "$run_dir/exit_code"
  cat "$run_dir/output.txt"
  emit_worker_stderr "$run_dir" "$rc"
  if [[ "$read_only" != "1" && -s "$run_dir/session_id" ]]; then
    sid="$(<"$run_dir/session_id")"
    if [[ "$cli" == "codex" ]]; then
      log "$cli session $sid (codex resume $sid)"
    else
      log "$cli session $sid ($cli --resume $sid)"
    fi
  fi
  return "$rc"
}

cmd_fanout() {
  # Parallel workers share one tree, so fanout never writes. --read-only is accepted as a no-op.
  local cwd="$PWD" timeout="$DEFAULT_TIMEOUT" read_only=1 allow_nested=0 tasks=() extra_args=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --task) [[ $# -ge 2 ]] || die "$1 requires a value"; tasks+=("$2"); shift 2 ;;
      --)     shift; extra_args=("$@"); break ;;
      *)      parse_common_opt "$@" || die "unknown option for fanout: $1"; shift "$OPT_SHIFT" ;;
    esac
  done

  [[ ${#tasks[@]} -gt 0 ]] || die "fanout requires at least one --task '<cli[:model]>=<prompt|@file>'"
  check_recursion_guard "$allow_nested"
  check_readonly_args ${extra_args[@]+"${extra_args[@]}"}
  prepare_common_run "$cwd" "$timeout"
  cwd="$RESOLVED_CWD"

  local labels=() clis=() models=() run_dirs=() task lhs rhs cli model run_dir file_path n=0
  make_run_root
  for task in "${tasks[@]}"; do
    [[ "$task" == *=* ]] || die "invalid --task format (expected cli[:model]=prompt): $task"
    lhs="${task%%=*}"
    rhs="${task#*=}"
    if [[ "$lhs" == *:* ]]; then
      cli="${lhs%%:*}"
      model="${lhs#*:}"
    else
      cli="$lhs"
      model=""
    fi
    require_cli "$cli"

    n=$((n + 1))
    run_dir="$RUN_ROOT/$n-$cli"
    mkdir -p "$run_dir"
    if [[ "$rhs" == @* ]]; then
      file_path="${rhs#@}"
      read_prompt_file "$file_path" "$run_dir/prompt.txt" "task prompt file"
    else
      printf '%s' "$rhs" > "$run_dir/prompt.txt"
    fi
    check_prompt_ready "$run_dir/prompt.txt" "$cli" "$lhs"

    prepare_worker_files "$run_dir" "$cli" "$read_only" ${extra_args[@]+"${extra_args[@]}"}
    labels+=("$cli${model:+ ($model)}")
    clis+=("$cli")
    models+=("$model")
    run_dirs+=("$run_dir")
  done

  local i
  for (( i=0; i<${#run_dirs[@]}; i++ )); do
    spawn_worker "${run_dirs[$i]}" "${clis[$i]}" "${models[$i]}" "$cwd" "$read_only" ${extra_args[@]+"${extra_args[@]}"}
  done
  log "running ${#tasks[@]} tasks"

  local timed_out_rc=0 overall_rc=0 rc
  wait_for_runs "$timeout" "${run_dirs[@]}" || timed_out_rc=$?

  for (( i=0; i<${#run_dirs[@]}; i++ )); do
    read -r rc < "${run_dirs[$i]}/exit_code"
    [[ "$rc" == "0" ]] || overall_rc=1
    printf '=== [%d] %s [exit=%s] ===\n' "$((i + 1))" "${labels[$i]}" "$rc"
    cat "${run_dirs[$i]}/output.txt"
    printf '\n'
    emit_worker_stderr "${run_dirs[$i]}" "$rc" "[$((i + 1))] ${labels[$i]}"
  done

  [[ "$timed_out_rc" == "0" ]] || return "$timed_out_rc"
  return "$overall_rc"
}

main() {
  [[ $# -ge 1 ]] || { usage >&2; exit 1; }
  local subcmd="$1"
  shift
  case "$subcmd" in
    detect)    cmd_detect "$@" ;;
    ask)       cmd_ask "$@" ;;
    fanout)    cmd_fanout "$@" ;;
    -h|--help) usage ;;
    *)         die "unknown command: $subcmd (expected: detect, ask, fanout)" ;;
  esac
}

main "$@"
