#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: wait-for-text.sh -t target -p pattern [options]

Poll a tmux pane for text and exit 0 when found, 1 on timeout. For panes
managed by shared-session.sh, also exit 3 if control moves to the human, a
read-write client attaches, or the control generation changes.

Options:
  -t, --target       tmux target (session:window.pane), required
  -p, --pattern      regex pattern to look for, required
  -S, --socket-path  tmux socket path (passed to tmux -S)
  -L, --socket       tmux socket name (passed to tmux -L)
                     When omitted, use the TMUX server or the default server.
  -F, --fixed        treat pattern as a fixed string (grep -F)
  -T, --timeout      seconds to wait (integer, default 15)
  -i, --interval     poll interval in seconds (default 0.5)
  -l, --lines        number of history lines to inspect (integer, default 1000)
  -h, --help         show this help
USAGE
}

target=""
pattern=""
socket_path=""
socket_name=""
grep_flag="-E"
timeout=15
interval=0.5
lines=1000

while [[ $# -gt 0 ]]; do
  case "$1" in
    -t|--target)      target="${2-}"; shift 2 ;;
    -p|--pattern)     pattern="${2-}"; shift 2 ;;
    -S|--socket-path) socket_path="${2-}"; shift 2 ;;
    -L|--socket)      socket_name="${2-}"; shift 2 ;;
    -F|--fixed)       grep_flag="-F"; shift ;;
    -T|--timeout)     timeout="${2-}"; shift 2 ;;
    -i|--interval)    interval="${2-}"; shift 2 ;;
    -l|--lines)       lines="${2-}"; shift 2 ;;
    -h|--help)        usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ -z "$target" || -z "$pattern" ]]; then
  echo "target and pattern are required" >&2
  usage
  exit 1
fi

if [[ -n "$socket_name" && -n "$socket_path" ]]; then
  echo "Use either -L or -S, not both" >&2
  exit 1
fi

if ! [[ "$timeout" =~ ^[0-9]+$ ]]; then
  echo "timeout must be an integer number of seconds" >&2
  exit 1
fi

if ! [[ "$lines" =~ ^[0-9]+$ ]] || (( lines < 1 || lines > 100000 )); then
  echo "lines must be an integer between 1 and 100000" >&2
  exit 1
fi

if ! command -v tmux >/dev/null 2>&1; then
  echo "tmux not found in PATH" >&2
  exit 1
fi

tmux_cmd=(tmux)
if [[ -n "$socket_name" ]]; then
  tmux_cmd+=(-L "$socket_name")
elif [[ -n "$socket_path" ]]; then
  tmux_cmd+=(-S "$socket_path")
else
  tmux_environment="${TMUX:-}"
  if [[ -n "$tmux_environment" ]]; then
    socket_path="${tmux_environment%%,*}"
    tmux_cmd+=(-S "$socket_path")
  else
    socket_name=default
    tmux_cmd+=(-L "$socket_name")
  fi
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
control_helper="$script_dir/shared-session.sh"
control_enabled=false
control_generation=""
control_initialized=false

run_wait_snapshot() {
  local expected_generation="${1-}"
  local expect_unmanaged="${2-false}"
  local helper_args=()
  if [[ -n "$socket_name" ]]; then
    helper_args+=(-L "$socket_name")
  elif [[ -n "$socket_path" ]]; then
    helper_args+=(-S "$socket_path")
  fi
  local state_args=()
  if [[ -n "$expected_generation" ]]; then
    state_args=(--expect-generation "$expected_generation")
  elif [[ "$expect_unmanaged" == true ]]; then
    state_args=(--expect-unmanaged)
  fi
  bash "$control_helper" "${helper_args[@]}" wait-snapshot -t "$target" -n "$lines" \
    "${state_args[@]}"
}

if [[ ! -f "$control_helper" ]]; then
  echo "shared-session helper is missing: $control_helper" >&2
  exit 3
fi

# End time in epoch seconds (integer, good enough for polling)
start_epoch=$(date +%s)
deadline=$((start_epoch + timeout))

while true; do
  control_rc=0
  expect_unmanaged=false
  if [[ "$control_initialized" == true && "$control_enabled" == false ]]; then
    expect_unmanaged=true
  fi
  pane_text="$(run_wait_snapshot "$control_generation" "$expect_unmanaged" 2>&1)" || control_rc=$?
  if (( control_rc != 0 )); then
    echo "Wait aborted by shared-session control: $pane_text" >&2
    exit 3
  fi
  control_state="${pane_text%%$'\n'*}"
  case "$control_state" in
    $'\036shared-session-state=unmanaged')
      control_enabled=false
      control_generation=""
      control_initialized=true
      pane_text="${pane_text#"$control_state"}"
      pane_text="${pane_text#$'\n'}"
      ;;
    $'\036shared-session-state=ready generation='*)
      control_enabled=true
      control_initialized=true
      control_generation="${control_state#*generation=}"
      pane_text="${pane_text#"$control_state"}"
      pane_text="${pane_text#$'\n'}"
      ;;
    *)
      echo "Unexpected control state while waiting: $pane_text" >&2
      exit 3
      ;;
  esac

  if printf '%s\n' "$pane_text" | grep $grep_flag -- "$pattern" >/dev/null 2>&1; then
    exit 0
  fi

  now=$(date +%s)
  if (( now >= deadline )); then
    echo "Timed out after ${timeout}s waiting for pattern: $pattern" >&2
    echo "Last ${lines} lines from $target:" >&2
    printf '%s\n' "$pane_text" >&2
    exit 1
  fi

  sleep "$interval"
done
