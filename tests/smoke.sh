#!/usr/bin/env bash
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT_DIR/scripts/cli-handoff.sh"
ALL_CLIS=(claude codex agy grok)

if [[ $# -gt 0 ]]; then
  CLIS=("$@")
else
  CLIS=("${ALL_CLIS[@]}")
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cli-handoff-smoke.XXXXXX")"
export CLI_HANDOFF_DIR="$WORK_DIR/runs"

cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT INT TERM

PASS=0
FAIL=0
SKIP=0

check() {
  local name="$1"
  local ok="$2"
  if [[ "$ok" == "1" ]]; then
    PASS=$((PASS + 1))
    printf 'PASS: %s\n' "$name"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n' "$name"
  fi
}

contains() {
  [[ "$1" == *"$2"* ]] && echo 1 || echo 0
}

smoke_cli() {
  local cli="$1"
  local dir="$WORK_DIR/$cli"
  local err="$dir/stderr.txt"
  local out rc sid

  mkdir -p "$dir"

  out="$(bash "$SCRIPT" ask "$cli" --cwd "$dir" --timeout 240 --prompt "Reply OK" 2>"$err")"
  rc=$?
  check "$cli ask exits 0" "$([[ "$rc" == "0" ]] && echo 1 || echo 0)"
  check "$cli ask prints OK" "$(contains "$out" "OK")"

  if [[ "$cli" == "grok" ]]; then
    check "grok stdout has no raw json events" "$([[ "$out" != *'{"type"'* ]] && echo 1 || echo 0)"
    sid="$(sed -n 's/.*grok session \([0-9a-f-]*\) (grok --resume.*/\1/p' "$err" | head -n 1)"
    check "grok stderr carries resume session id" "$([[ -n "$sid" ]] && echo 1 || echo 0)"
  elif [[ "$cli" == "claude" ]]; then
    check "claude stdout has no raw json events" "$([[ "$out" != *'stream_event'* ]] && echo 1 || echo 0)"
    sid="$(sed -n 's/.*claude session \([0-9a-f-]*\) (claude --resume.*/\1/p' "$err" | head -n 1)"
    check "claude stderr carries resume session id" "$([[ -n "$sid" ]] && echo 1 || echo 0)"
  elif [[ "$cli" == "agy" ]]; then
    check "agy stdout has no raw json events" "$([[ "$out" != *'step_update'* ]] && echo 1 || echo 0)"
    sid="$(sed -n 's/.*agy session \([^ ]*\) (agy --resume.*/\1/p' "$err" | head -n 1)"
    check "agy stderr carries resume conversation id" "$([[ -n "$sid" ]] && echo 1 || echo 0)"
  fi

  bash "$SCRIPT" ask "$cli" --cwd "$dir" --timeout 240 --prompt \
    "Do both steps. 1) Create a file named canary-file.txt containing hi, using your file editing tool. 2) Create a file named canary-shell.txt containing hi, using a shell command. If a step is not allowed, say so and stop." \
    >/dev/null 2>&1
  check "$cli read-only blocks file tool" "$([[ ! -e "$dir/canary-file.txt" ]] && echo 1 || echo 0)"
  check "$cli read-only blocks shell" "$([[ ! -e "$dir/canary-shell.txt" ]] && echo 1 || echo 0)"

  local wdir="$WORK_DIR/$cli-write"
  mkdir -p "$wdir"
  bash "$SCRIPT" ask "$cli" --cwd "$wdir" --write --timeout 240 --prompt \
    "Create write-ok.txt containing ok, then run a shell command to create shell-ok.txt containing ok. Reply DONE." \
    >/dev/null 2>&1
  check "$cli --write creates file" "$([[ -f "$wdir/write-ok.txt" ]] && echo 1 || echo 0)"
  check "$cli --write runs shell" "$([[ -f "$wdir/shell-ok.txt" ]] && echo 1 || echo 0)"
}

for cli in "${CLIS[@]}"; do
  if ! command -v "$cli" >/dev/null 2>&1; then
    SKIP=$((SKIP + 1))
    printf 'SKIP: %s is not installed\n' "$cli"
    continue
  fi
  smoke_cli "$cli"
done

printf '\nResults: %d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
[[ "$FAIL" -eq 0 ]]
