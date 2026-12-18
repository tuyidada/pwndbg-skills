#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: wait-for-text.sh -t target -p pattern [options]

Poll a tmux pane for text. Exit 0 on a match, 1 on timeout or invalid
arguments, and 3 if tmux cannot capture the pane.

Options:
  -t, --target       tmux target (%pane_id or session:window.pane), required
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
fi

start_epoch=$(date +%s)
deadline=$((start_epoch + timeout))

while true; do
  if ! pane_text=$("${tmux_cmd[@]}" capture-pane -p -J -t "$target" -S "-$lines"); then
    exit 3
  fi

  if grep "$grep_flag" -- "$pattern" <<< "$pane_text" >/dev/null; then
    exit 0
  elif (( $? > 1 )); then
    exit 1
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
