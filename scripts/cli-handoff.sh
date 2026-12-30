#!/usr/bin/env bash
set -euo pipefail

SUPPORTED_CLIS=(claude agy grok)
CLAUDE_READ_TOOLS="Read,Glob,Grep,WebSearch,WebFetch"
READONLY_FLAGS=()
DEFAULT_TIMEOUT=900
RUN_ROOT=""
WORKER_PIDS=()
WORKER_PGIDS=()
OPT_SHIFT=0
RESOLVED_CWD=""

# shellcheck disable=SC2016
GROK_JQ_FILTER='foreach (inputs, null) as $l (false;
  . or ($l != null and ((try ($l | fromjson | .type == "error") catch false)));
  if $l == null then (if . then ("" | halt_error(42)) else empty end)
  else (try ($l | fromjson) catch null) as $e
    | if ($e|type) != "object" then $l + "\n"
      elif $e.type == "text" then ($e.data // "")
      elif $e.type == "tool_call" then "\n[tool] \($e.title // $e.toolName // "?") \($e.rawInput // {} | tojson | .[0:120])\n"
      elif $e.type == "error" then "\n[error] \($e.message // $e.error // "unknown")\n"
      elif $e.type == "end" then "\n"
      else empty end
  end)'
# shellcheck disable=SC2016
CLAUDE_JQ_FILTER='foreach (inputs, null) as $l ({d:false, e:false};
  if $l == null then .
  else (try ($l | fromjson) catch null) as $e
    | if ($e|type) != "object" then .
      elif $e.type == "stream_event" and $e.event.type == "content_block_delta" and $e.event.delta.type == "text_delta" then .d = true
      elif $e.type == "result" and ($e.is_error == true) then .e = true
      else . end
  end;
  if $l == null then (if .e then ("" | halt_error(42)) else empty end)
  else (try ($l | fromjson) catch null) as $e
    | if ($e|type) != "object" then $l + "\n"
      elif $e.type == "stream_event" and $e.event.type == "content_block_delta" and $e.event.delta.type == "text_delta" then ($e.event.delta.text // "")
      elif $e.type == "assistant" then
        (($e.message.content // [])[] | select(.type == "tool_use")
          | "\n[tool] \(.name // "?") \(.input // {} | tojson | .[0:120])\n")
      elif $e.type == "result" and ($e.is_error == true) then "\n[error] \($e.result // (($e.errors // []) | if length > 0 then join("; ") else null end) // "unknown")\n"
      elif $e.type == "result" then (if .d then "\n" else ($e.result // "") + "\n" end)
      else empty end
  end)'
# shellcheck disable=SC2016
AGY_JQ_FILTER='foreach (inputs, null) as $l (false;
  . or ($l != null and ((try ($l | fromjson | .event == "result" and .result.status != "SUCCESS") catch false)));
  if $l == null then (if . then ("" | halt_error(42)) else empty end)
  else (try ($l | fromjson) catch null) as $e
    | if ($e|type) != "object" then $l + "\n"
      elif $e.event == "step_update" and $e.step_update.step_type == "agent_response" and ($e.step_update.text_delta // "") != "" then $e.step_update.text_delta
      elif $e.event == "step_update" and $e.step_update.step_type == "tool" and $e.step_update.state == "ACTIVE" then
        "\n[tool] \($e.step_update.tool_name // $e.step_update.tool_info.name // "?") \($e.step_update.tool_info.parameters // {} | tojson | .[0:120])\n"
      elif $e.event == "result" and $e.result.status != "SUCCESS" then "\n[error] \($e.result.error // $e.result.status // "unknown")\n"
      else empty end
  end)'
# shellcheck disable=SC2016
AGY_SESSION_AWK='{
  if (!d && /"conversation_id"/ && match($0, /"conversation_id"[ \t\r\n]*:[ \t\r\n]*"[^"]+"/)) {
    s = substr($0, RSTART, RLENGTH)
    sub(/^.*"conversation_id"[ \t\r\n]*:[ \t\r\n]*"/, "", s)
    sub(/"$/, "", s)
    print s > f
    close(f)
    d = 1
  }
  print
  fflush()
}'

die() {
  printf '[cli-handoff] error: %s\n' "$*" >&2
  exit 1
}

log() {
  printf '[cli-handoff] %s\n' "$*" >&2
}

usage() {
  cat <<'EOF'
Usage:
  cli-handoff.sh detect
  cli-handoff.sh ask <cli> [options] [-- <extra-cli-args...>]
  cli-handoff.sh fanout [options] --task "<cli[:model]>=<prompt|@file>" [--task ...] [-- <extra-cli-args...>]

Supported CLIs:
  claude   Anthropic Claude Code
  agy      Google Antigravity CLI
  grok     xAI Grok Build CLI (unified with Cursor CLI)

Options:
  -m, --model <model>       Model ID or alias (ask only)
  -C, --cwd <dir>           Working directory (default: current directory)
  -t, --timeout <seconds>   Timeout in seconds (default: 900)
      --read-only           Block file edits and shell commands (fanout is always read-only).
                            Only --effort may follow --. Default: the CLI's own permissions
      --allow-nested        Allow nested calls from a spawned worker
  -p, --prompt <text>       Prompt text, or pipe stdin (ask only)
      --prompt-file <path>  Read prompt from a file (ask only)
      --task <spec>         Task for fanout: cli=prompt, cli:model=prompt, or cli[:model]=@file
  -h, --help                Show this help

Environment:
  CLI_HANDOFF_DEPTH         Nesting depth in spawned workers. Blocks nested calls without --allow-nested
  CLI_HANDOFF_DIR           Run directory root (default: ${TMPDIR:-/tmp}/cli-handoff). Keeps failed runs
EOF
}

pid_running() {
  local pid="$1"
  local st
  st="$(ps -o stat= -p "$pid" 2>/dev/null | tr -d ' ' || true)"
  [[ -n "$st" && "$st" != Z* ]]
}

collect_descendants() {
  local root="$1"
  ps -eo pid=,ppid= 2>/dev/null | awk -v r="$root" '
    { p = $1; pp = $2; kids[pp] = kids[pp] " " p }
    END {
      q[1] = r; head = 1; tail = 1
      while (head <= tail) {
        cur = q[head++]
        n = split(kids[cur], arr, " ")
        for (i = 1; i <= n; i++) {
          if (arr[i] != "" && !seen[arr[i]]++) {
            q[++tail] = arr[i]
            print arr[i]
          }
        }
      }
    }
  '
}

signal_worker() {
  local sig="$1"
  local pid="$2"
  local pgid="$3"
  local desc d
  desc="$(collect_descendants "$pid" || true)"
  if [[ -n "$pgid" ]]; then
    kill "-$sig" -- "-$pgid" 2>/dev/null || true
  fi
  kill "-$sig" "$pid" 2>/dev/null || true
  if [[ -n "$desc" ]]; then
    for d in $desc; do
      kill "-$sig" "$d" 2>/dev/null || true
    done
  fi
}

# Once a worker is reaped its PID can be reused, so forget it.
forget_worker() {
  WORKER_PIDS[$1]=""
  WORKER_PGIDS[$1]=""
}

reap_worker() {
  local idx="$1"
  local run_dir="$2"
  local pid="${WORKER_PIDS[$idx]}"
  local pgid="${WORKER_PGIDS[$idx]}"
  [[ -n "$pid" ]] || return 0
  wait "$pid" 2>/dev/null || true
  # A failed worker can leave processes in its group. A live group cannot have been reused.
  if [[ -n "$pgid" && "$(cat "$run_dir/exit_code" 2>/dev/null)" != "0" ]] && kill -0 -- "-$pgid" 2>/dev/null; then
    kill -KILL -- "-$pgid" 2>/dev/null || true
  fi
  forget_worker "$idx"
}

kill_worker_indices() {
  local indices=()
  local idx pid pgid alive
  for idx in "$@"; do
    [[ -z "${WORKER_PIDS[$idx]}" ]] || indices+=("$idx")
  done
  (( ${#indices[@]} > 0 )) || return 0

  for idx in "${indices[@]}"; do
    pid="${WORKER_PIDS[$idx]}"
    pgid="${WORKER_PGIDS[$idx]}"
    signal_worker TERM "$pid" "$pgid"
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
    pgid="${WORKER_PGIDS[$idx]}"
    signal_worker KILL "$pid" "$pgid"
    wait "$pid" 2>/dev/null || true
    forget_worker "$idx"
  done
}

on_exit() {
  local rc="$1"
  trap '' INT TERM HUP
  if [[ "$rc" != "0" && ${#WORKER_PIDS[@]} -gt 0 ]]; then
    local all_indices=()
    local i
    for i in "${!WORKER_PIDS[@]}"; do
      all_indices+=("$i")
    done
    kill_worker_indices "${all_indices[@]}"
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
  base="$(cd "$base" && pwd)"
  RUN_ROOT="$(mktemp -d "$base/$(date +%Y%m%d-%H%M%S)-XXXXXX")"
}

new_session_id() {
  local id=""
  if command -v uuidgen >/dev/null 2>&1; then
    id="$(uuidgen | tr '[:upper:]' '[:lower:]')"
  elif [[ -r /proc/sys/kernel/random/uuid ]]; then
    id="$(cat /proc/sys/kernel/random/uuid)"
  fi
  printf '%s' "$id"
}

log_session() {
  local run_dir="$1"
  local cli="$2"
  local id
  if [[ -s "$run_dir/session_id" ]]; then
    id="$(<"$run_dir/session_id")"
    case "$cli" in
      claude) log "claude session $id (claude --resume $id)" ;;
      agy)    log "agy session $id (agy --resume $id)" ;;
      grok)   log "grok session $id (grok --resume $id)" ;;
    esac
  fi
}

emit_worker_stderr() {
  local run_dir="$1"
  local rc="$2"
  local label="${3:-}"
  if [[ "$rc" == "0" && -s "$run_dir/stderr.txt" ]]; then
    if [[ -n "$label" ]]; then
      log "$label stderr:"
    fi
    awk '1' "$run_dir/stderr.txt" >&2
  fi
}

is_supported_cli() {
  local target="$1"
  local cli
  for cli in "${SUPPORTED_CLIS[@]}"; do
    if [[ "$cli" == "$target" ]]; then
      return 0
    fi
  done
  return 1
}

cmd_detect() {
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
  local cli="$1"
  local run_dir="$2"
  case "$cli" in
    claude) READONLY_FLAGS=(--safe-mode --tools "$CLAUDE_READ_TOOLS" --permission-mode dontAsk --allowedTools "$CLAUDE_READ_TOOLS") ;;
    grok)   READONLY_FLAGS=(--permission-mode dontAsk --tools "read_file,grep,list_dir,web_search,web_fetch" --deny Edit --deny Bash --deny MCPTool --no-subagents) ;;
    agy)    READONLY_FLAGS=(--settings "$run_dir/agy-settings.json") ;;
  esac
}

check_readonly_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --effort=?*) shift ;;
      --effort)
        [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || die "--effort requires a value"
        shift 2
        ;;
      *) die "--read-only allows only --effort after --, got: $1" ;;
    esac
  done
}

write_agy_readonly_settings() {
  local dest="$1"
  local user_settings="${HOME}/.gemini/antigravity-cli/settings.json"
  if command -v jq >/dev/null 2>&1 && [[ -r "$user_settings" ]]; then
    if jq -n --slurpfile u "$user_settings" '
      (($u[0].permissions.deny // []) | if type == "array" then . else [] end) as $d
      | {permissions: {deny: ($d + ["write_file(*)", "command(*)", "mcp(*)", "execute_url(*)"] | unique)}}
    ' > "$dest" 2>/dev/null && [[ -s "$dest" ]]; then
      return 0
    fi
  fi
  printf '%s\n' '{"permissions":{"deny":["write_file(*)","command(*)","mcp(*)","execute_url(*)"]}}' > "$dest"
}

has_arg_prefix() {
  local prefix="$1"
  shift
  local a
  for a in "$@"; do
    if [[ "$a" == "$prefix" || "$a" == "$prefix="* ]]; then
      return 0
    fi
  done
  return 1
}

cli_label() {
  local cli="$1"
  local model="$2"
  printf '%s' "$cli${model:+ ($model)}"
}

write_exit_code() {
  local run_dir="$1"
  local code="$2"
  printf '%s\n' "$code" > "$run_dir/exit_code.tmp" && mv "$run_dir/exit_code.tmp" "$run_dir/exit_code"
}

current_depth() {
  local depth="${CLI_HANDOFF_DEPTH:-0}"
  [[ "$depth" =~ ^[0-9]{1,9}$ ]] || depth=1
  # Base 10: a leading zero would otherwise be read as octal, and 08 would fail open.
  printf '%s' "$((10#$depth))"
}

check_recursion_guard() {
  local allow_nested="$1"
  local depth
  depth="$(current_depth)"
  if [[ "$allow_nested" != "1" ]] && (( depth >= 1 )); then
    die "refusing nested cli-handoff call (CLI_HANDOFF_DEPTH=${CLI_HANDOFF_DEPTH:-}). Pass --allow-nested to override."
  fi
}

prepare_common_run() {
  local raw_cwd="$1"
  local timeout="$2"
  [[ -d "$raw_cwd" ]] || die "working directory does not exist: $raw_cwd"
  [[ "$timeout" =~ ^[1-9][0-9]*$ ]] || die "timeout must be a positive integer: $timeout"
  RESOLVED_CWD="$(cd "$raw_cwd" && pwd)"
}

prepare_worker_files() {
  local run_dir="$1"
  local cli="$2"
  local read_only="$3"
  shift 3
  local extra_args=("$@")
  local new_session=0
  local session_id=""
  local flag

  : > "$run_dir/output.txt"

  case "$cli" in
    claude|grok)
      # Read-only runs print no resume command: resuming would drop the restrictions.
      if [[ "$read_only" != "1" ]]; then
        new_session=1
        for flag in --session-id -s --resume -r --continue -c; do
          if has_arg_prefix "$flag" ${extra_args[@]+"${extra_args[@]}"}; then
            new_session=0
            break
          fi
        done
      fi
      ;;
    agy)
      if [[ "$read_only" == "1" ]]; then
        write_agy_readonly_settings "$run_dir/agy-settings.json"
      fi
      ;;
  esac

  if [[ "$new_session" == "1" ]]; then
    session_id="$(new_session_id)"
    if [[ -n "$session_id" ]]; then
      printf '%s\n' "$session_id" > "$run_dir/session_id"
    fi
  fi
}

run_worker() {
  trap - EXIT INT TERM HUP
  set +e
  set +o pipefail

  local run_dir="$1"
  local cli="$2"
  local model="$3"
  local cwd="$4"
  local read_only="$5"
  shift 5
  local extra_args=("$@")

  export CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=0
  unset CLAUDECODE
  export CLI_HANDOFF_DEPTH="$(( $(current_depth) + 1 ))"
  if [[ "$cli" == "claude" ]] && has_arg_prefix "--effort" ${extra_args[@]+"${extra_args[@]}"}; then
    unset CLAUDE_CODE_EFFORT_LEVEL
  fi

  cd "$cwd" || {
    write_exit_code "$run_dir" 1
    exit 1
  }

  local session_id=""
  if [[ -s "$run_dir/session_id" ]]; then
    session_id="$(<"$run_dir/session_id")"
  fi

  local stream_filter=""
  if command -v jq >/dev/null 2>&1 && ! has_arg_prefix "--output-format" ${extra_args[@]+"${extra_args[@]}"}; then
    case "$cli" in
      grok)   stream_filter="$GROK_JQ_FILTER" ;;
      claude) stream_filter="$CLAUDE_JQ_FILTER" ;;
      agy)    stream_filter="$AGY_JQ_FILTER" ;;
    esac
  fi

  local cmd=()
  case "$cli" in
    claude)
      cmd=(claude -p)
      [[ -n "$model" ]] && cmd+=(--model "$model")
      [[ -n "$session_id" ]] && cmd+=(--session-id "$session_id")
      [[ -n "$stream_filter" ]] && cmd+=(--output-format stream-json --verbose --include-partial-messages)
      ;;
    agy)
      local prompt_arg
      prompt_arg="$(cat "$run_dir/prompt.txt")"
      cmd=(agy -p "$prompt_arg" --disable-slash-commands)
      [[ -n "$model" ]] && cmd+=(--model "$model")
      [[ -n "$stream_filter" ]] && cmd+=(--output-format stream-json)
      ;;
    grok)
      cmd=(grok -p)
      [[ -n "$model" ]] && cmd+=(-m "$model")
      [[ -n "$session_id" ]] && cmd+=(-s "$session_id")
      [[ -n "$stream_filter" ]] && cmd+=(--output-format streaming-json)
      ;;
    *)
      write_exit_code "$run_dir" 1
      exit 1
      ;;
  esac

  if [[ "$read_only" == "1" ]]; then
    set_readonly_flags "$cli" "$run_dir"
    cmd+=("${READONLY_FLAGS[@]}")
  fi
  if (( ${#extra_args[@]} > 0 )); then
    cmd+=("${extra_args[@]}")
  fi

  local rc=0
  local pipe_rc=()
  local stage_rc
  : > "$run_dir/stderr.txt"
  if [[ -n "$stream_filter" ]]; then
    if [[ "$cli" == "agy" ]]; then
      "${cmd[@]}" </dev/null 2>>"$run_dir/stderr.txt" \
        | awk -v f="$run_dir/session_id" "$AGY_SESSION_AWK" \
        | jq --unbuffered -nRrj "$stream_filter" > "$run_dir/output.txt" 2>>"$run_dir/stderr.txt"
      pipe_rc=("${PIPESTATUS[@]}")
    else
      "${cmd[@]}" < "$run_dir/prompt.txt" 2>>"$run_dir/stderr.txt" \
        | jq --unbuffered -nRrj "$stream_filter" > "$run_dir/output.txt" 2>>"$run_dir/stderr.txt"
      pipe_rc=("${PIPESTATUS[@]}")
    fi
    rc="${pipe_rc[0]}"
    # A filter crash, or an error event it reported (exit 42), fails a worker that exited 0.
    for stage_rc in "${pipe_rc[@]}"; do
      [[ "$rc" != "0" || "$stage_rc" == "0" ]] || rc=1
    done
    if [[ "$rc" != "0" && -s "$run_dir/stderr.txt" ]]; then
      cat "$run_dir/stderr.txt" >> "$run_dir/output.txt"
    fi
  else
    if [[ "$cli" == "agy" ]]; then
      "${cmd[@]}" </dev/null > "$run_dir/output.txt" 2>&1
    else
      "${cmd[@]}" < "$run_dir/prompt.txt" > "$run_dir/output.txt" 2>&1
    fi
    rc=$?
  fi

  write_exit_code "$run_dir" "$rc"
  exit "$rc"
}

spawn_worker() {
  local run_dir="$1"
  local cli="$2"
  local model="$3"
  local cwd="$4"
  local read_only="$5"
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
  local timeout="$1"
  shift
  local run_dirs=("$@")
  local start="$SECONDS"
  local i all_done

  while true; do
    all_done=1
    for i in "${!run_dirs[@]}"; do
      if [[ ! -f "${run_dirs[$i]}/exit_code" ]]; then
        if pid_running "${WORKER_PIDS[$i]}"; then
          all_done=0
          continue
        fi
        [[ -f "${run_dirs[$i]}/exit_code" ]] || write_exit_code "${run_dirs[$i]}" 1
      fi
      reap_worker "$i" "${run_dirs[$i]}"
    done

    if [[ "$all_done" == "1" ]]; then
      return 0
    fi

    if (( SECONDS - start >= timeout )); then
      local timed_out=()
      for i in "${!run_dirs[@]}"; do
        [[ ! -f "${run_dirs[$i]}/exit_code" ]] && timed_out+=("$i")
      done
      kill_worker_indices ${timed_out[@]+"${timed_out[@]}"}
      local run_dir
      for i in "${timed_out[@]}"; do
        run_dir="${run_dirs[$i]}"
        [[ ! -f "$run_dir/exit_code" ]] || continue
        if [[ -s "$run_dir/stderr.txt" ]]; then
          cat "$run_dir/stderr.txt" >> "$run_dir/output.txt"
        fi
        printf '\n[cli-handoff] timed out after %ss\n' "$timeout" >> "$run_dir/output.txt"
        write_exit_code "$run_dir" 124
      done
      return 124
    fi

    sleep 0.1
  done
}

# Sets the caller's option variables. Returns 1 when the option is not common to ask and fanout.
parse_common_opt() {
  OPT_SHIFT=1
  case "$1" in
    --read-only) read_only=1 ;;
    --allow-nested) allow_nested=1 ;;
    -h|--help)
      usage
      exit 0
      ;;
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
  [[ $# -ge 1 ]] || die "ask requires a CLI name (claude, agy, grok)"
  local cli="$1"
  shift

  if [[ "$cli" == "-h" || "$cli" == "--help" ]]; then
    usage
    return 0
  fi

  is_supported_cli "$cli" || die "unsupported CLI '$cli'. Supported: ${SUPPORTED_CLIS[*]}"
  command -v "$cli" >/dev/null 2>&1 || die "CLI '$cli' is not installed or not on PATH"

  local model=""
  local cwd="$PWD"
  local timeout="$DEFAULT_TIMEOUT"
  local read_only=0
  local allow_nested=0
  local prompt=""
  local prompt_file=""
  local extra_args=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -m|--model)
        [[ $# -ge 2 ]] || die "$1 requires a value"
        model="$2"
        shift 2
        ;;
      -p|--prompt)
        [[ $# -ge 2 ]] || die "$1 requires a value"
        prompt="$2"
        shift 2
        ;;
      --prompt-file)
        [[ $# -ge 2 ]] || die "$1 requires a value"
        prompt_file="$2"
        shift 2
        ;;
      --)
        shift
        extra_args=("$@")
        break
        ;;
      *)
        parse_common_opt "$@" || die "unknown option for ask: $1"
        shift "$OPT_SHIFT"
        ;;
    esac
  done

  check_recursion_guard "$allow_nested"
  [[ "$read_only" != "1" ]] || check_readonly_args ${extra_args[@]+"${extra_args[@]}"}
  prepare_common_run "$cwd" "$timeout"
  cwd="$RESOLVED_CWD"

  local run_dir
  make_run_root
  run_dir="$RUN_ROOT/1-$cli"
  mkdir -p "$run_dir"

  if [[ -n "$prompt_file" ]]; then
    [[ -f "$prompt_file" ]] || die "prompt file not found: $prompt_file"
    cp "$prompt_file" "$run_dir/prompt.txt"
  elif [[ -n "$prompt" ]]; then
    printf '%s' "$prompt" > "$run_dir/prompt.txt"
  elif [[ ! -t 0 ]]; then
    cat > "$run_dir/prompt.txt"
  else
    die "provide a prompt via --prompt, --prompt-file, or stdin"
  fi

  [[ -s "$run_dir/prompt.txt" ]] || die "prompt is empty"

  local label
  label="$(cli_label "$cli" "$model")"
  prepare_worker_files "$run_dir" "$cli" "$read_only" ${extra_args[@]+"${extra_args[@]}"}
  spawn_worker "$run_dir" "$cli" "$model" "$cwd" "$read_only" ${extra_args[@]+"${extra_args[@]}"}
  log "running $label"

  wait_for_runs "$timeout" "$run_dir" || true

  local rc
  rc="$(cat "$run_dir/exit_code")"
  cat "$run_dir/output.txt"
  emit_worker_stderr "$run_dir" "$rc"
  [[ "$read_only" == "1" ]] || log_session "$run_dir" "$cli"
  return "$rc"
}

cmd_fanout() {
  local cwd="$PWD"
  local timeout="$DEFAULT_TIMEOUT"
  # Parallel workers share one tree, so fanout never writes. --read-only is accepted and changes nothing.
  local read_only=1
  local allow_nested=0
  local tasks=()
  local extra_args=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --task)
        [[ $# -ge 2 ]] || die "$1 requires a value"
        tasks+=("$2")
        shift 2
        ;;
      --)
        shift
        extra_args=("$@")
        break
        ;;
      *)
        parse_common_opt "$@" || die "unknown option for fanout: $1"
        shift "$OPT_SHIFT"
        ;;
    esac
  done

  [[ ${#tasks[@]} -gt 0 ]] || die "fanout requires at least one --task '<cli[:model]>=<prompt|@file>'"
  check_recursion_guard "$allow_nested"
  check_readonly_args ${extra_args[@]+"${extra_args[@]}"}
  prepare_common_run "$cwd" "$timeout"
  cwd="$RESOLVED_CWD"

  local labels=()
  local clis=()
  local models=()
  local run_dirs=()
  make_run_root
  local task lhs rhs cli model run_dir
  local n=0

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

    is_supported_cli "$cli" || die "unsupported CLI '$cli'. Supported: ${SUPPORTED_CLIS[*]}"
    command -v "$cli" >/dev/null 2>&1 || die "CLI '$cli' is not installed or not on PATH"

    n=$((n + 1))
    run_dir="$RUN_ROOT/$n-$cli"
    mkdir -p "$run_dir"

    if [[ "$rhs" == @* ]]; then
      local file_path="${rhs#@}"
      [[ -f "$file_path" ]] || die "task prompt file not found: $file_path"
      cp "$file_path" "$run_dir/prompt.txt"
    else
      printf '%s' "$rhs" > "$run_dir/prompt.txt"
    fi

    [[ -s "$run_dir/prompt.txt" ]] || die "task prompt is empty for $lhs"

    prepare_worker_files "$run_dir" "$cli" "$read_only" ${extra_args[@]+"${extra_args[@]}"}
    labels+=("$(cli_label "$cli" "$model")")
    clis+=("$cli")
    models+=("$model")
    run_dirs+=("$run_dir")
  done

  local i
  for (( i=0; i<${#run_dirs[@]}; i++ )); do
    spawn_worker "${run_dirs[$i]}" "${clis[$i]}" "${models[$i]}" "$cwd" "$read_only" ${extra_args[@]+"${extra_args[@]}"}
  done
  log "running ${#tasks[@]} tasks"

  local timed_out_rc=0
  wait_for_runs "$timeout" "${run_dirs[@]}" || timed_out_rc=$?

  local overall_rc=0
  local rc
  for (( i=0; i<${#run_dirs[@]}; i++ )); do
    rc="$(cat "${run_dirs[$i]}/exit_code")"
    if [[ "$rc" != "0" ]]; then
      overall_rc=1
    fi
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
    detect) cmd_detect "$@" ;;
    ask)    cmd_ask "$@" ;;
    fanout) cmd_fanout "$@" ;;
    -h|--help) usage ;;
    *) die "unknown command: $subcmd (expected: detect, ask, fanout)" ;;
  esac
}

main "$@"
