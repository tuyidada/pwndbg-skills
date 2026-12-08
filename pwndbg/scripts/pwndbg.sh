#!/usr/bin/env bash
# pwndbg.sh - drive a pwndbg/gdb instance living in a fixed tmux session.
#
# The agent never attaches; it sends commands with send-keys and reads only the
# *new* output produced by each command (diffed by absolute pane line numbers),
# so every call costs only as many tokens as the command actually printed.
#
# Subcommands (run `pwndbg.sh help` for details):
#   start [gdb args...]     create session + launch gdb with the agent profile
#   cmd   "<gdb cmd>"       run one gdb command, print only its output
#   wait                    wait for the prompt to come back, print new output
#   int                     send Ctrl-C (interrupt inferior), wait for prompt
#   input "<text>"          type a line into the pane (inferior stdin) + Enter
#   keys  <tmux keys...>    raw send-keys (e.g. `keys q Enter`, `keys y Enter`)
#   status                  prompt | running | pager | confirm | dead | none
#   tail  [N]               last N visible/history lines (default 40)
#   last  [N]               full output of the previous cmd/wait (from file)
#   term  <command...>      pwntools context.terminal hook (see references/pwntools.md)
#   io    [-w s] "<text>"   type a line into the session's io window (driver script / shell)
#   io-keys <tmux keys...>  raw keys to the io window (e.g. `io-keys C-c`)
#   io-tail [N]             last N lines of the io window
#   wait-gdb [-T s]         after `io` launched a pwntools script: wait for the NEW gdb window + prompt
#   attach-cmd              print the command a human can use to watch the session
#   stop                    quit gdb and kill the session
set -uo pipefail

SOCKET_DIR="${CLAUDE_TMUX_SOCKET_DIR:-${TMPDIR:-/tmp}/claude-tmux-sockets}"
SOCKET="${PWNDBG_SOCKET:-$SOCKET_DIR/claude.sock}"
SESSION="${PWNDBG_SESSION:-agent-pwndbg}"
WIN="${PWNDBG_WINDOW:-gdb}"
TARGET="$SESSION:$WIN"
STATE_DIR="${PWNDBG_STATE_DIR:-$SOCKET_DIR/$SESSION.state}"
SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROFILE="${PWNDBG_PROFILE:-$SKILL_DIR/assets/agent.gdb}"
GDB_BIN="${PWNDBG_GDB:-gdb}"

TIMEOUT="${PWNDBG_TIMEOUT:-10}"     # seconds to wait for the prompt
MAXLINES="${PWNDBG_MAXLINES:-80}"   # truncate printed output beyond this
INTERVAL=0.15

PROMPT_RE='^(pwndbg>|\(gdb\)|gef➤|>)[[:space:]]*$'
PAGER_RE='(--Type <RET> for more|--More--|\(END\)|Quit anyway\?)'
CONFIRM_RE='\(y or n\)|\(y or \[n\]\)|\[y/N\]|\[Y/n\]'

t() { tmux -S "$SOCKET" "$@"; }

die() { echo "pwndbg.sh: $*" >&2; exit 1; }

have_session() { t has-session -t "$SESSION" 2>/dev/null; }
have_window()  { have_session && t list-windows -t "$SESSION" -F '#{window_name}' 2>/dev/null | grep -qx "$WIN"; }

# absolute line number of the cursor (history_size + cursor_y)
abs_cursor() {
  local h y
  read -r h y < <(t display-message -p -t "$TARGET" '#{history_size} #{cursor_y}' 2>/dev/null) || return 1
  echo $((h + y))
}

hist_size() { t display-message -p -t "$TARGET" '#{history_size}'; }

cursor_line() {
  local y
  y=$(t display-message -p -t "$TARGET" '#{cursor_y}') || return 1
  t capture-pane -p -J -t "$TARGET" -S "$y" -E "$y"
}

pane_dead() { [[ "$(t display-message -p -t "$TARGET" '#{pane_dead}' 2>/dev/null)" == "1" ]]; }

# last ~3 non-empty visible lines, for pager / confirm detection
screen_tail() { t capture-pane -p -J -t "$TARGET" | sed '/^[[:space:]]*$/d' | tail -n 3; }

state() {
  have_window || { echo none; return; }
  pane_dead && { echo dead; return; }
  local line tailtxt
  line="$(cursor_line)"
  if [[ "$line" =~ $PROMPT_RE ]]; then echo prompt; return; fi
  tailtxt="$(screen_tail)"
  if grep -Eq -- "$PAGER_RE" <<<"$tailtxt"; then echo pager; return; fi
  if grep -Eq -- "$CONFIRM_RE" <<<"$tailtxt"; then echo confirm; return; fi
  echo running
}

save_mark() { mkdir -p "$STATE_DIR"; abs_cursor > "$STATE_DIR/mark"; }
load_mark() { cat "$STATE_DIR/mark" 2>/dev/null || echo 0; }

# print output from the saved mark to just before the current cursor line
# (or including it when $1 == incl). Saves full text to $STATE_DIR/last.out.
emit_since_mark() {
  local incl="${1:-}" mark h y start end out n
  mark=$(load_mark)
  h=$(hist_size); y=$(t display-message -p -t "$TARGET" '#{cursor_y}')
  start=$((mark - h))
  end=$y; [[ "$incl" == incl ]] || end=$((y - 1))
  if (( end < start )); then out=""; else
    out="$(t capture-pane -p -J -t "$TARGET" -S "$start" -E "$end")"
  fi
  # drop trailing blank lines
  out="$(printf '%s\n' "$out" | sed -e :a -e '/^[[:space:]]*$/{$d;N;ba' -e '}')"
  printf '%s\n' "$out" > "$STATE_DIR/last.out"
  n=$(printf '%s\n' "$out" | wc -l)
  if (( n > MAXLINES )); then
    local head=$((MAXLINES * 2 / 3)) tl=$((MAXLINES / 3))
    printf '%s\n' "$out" | head -n "$head"
    echo "... [$((n - head - tl)) lines omitted; full text: $STATE_DIR/last.out — grep it instead of re-running] ..."
    printf '%s\n' "$out" | tail -n "$tl"
  else
    printf '%s\n' "$out"
  fi
}

# wait until a *new* prompt appears (cursor moved past mark) or something
# needs attention. Exit codes: 0 prompt, 2 still running (timeout),
# 3 pager, 4 confirm, 5 dead.
wait_prompt() {
  local deadline mark cur st
  deadline=$(( $(date +%s) + TIMEOUT ))
  mark=$(load_mark)
  while :; do
    st=$(state)
    case "$st" in
      prompt)
        cur=$(abs_cursor)
        if (( cur > mark )); then return 0; fi ;;
      pager)   return 3 ;;
      confirm) return 4 ;;
      dead|none) return 5 ;;
    esac
    (( $(date +%s) >= deadline )) && return 2
    sleep "$INTERVAL"
  done
}

report() {
  local rc=$1
  case $rc in
    0) emit_since_mark ;;
    2) emit_since_mark incl; echo "[pwndbg.sh] STILL RUNNING after ${TIMEOUT}s (no prompt). Inferior is executing or blocked on input. Next: 'wait -T N', 'input ...', or 'int'." ;;
    3) emit_since_mark incl; echo "[pwndbg.sh] PAGER active. Send 'keys q Enter' (or 'keys Enter' for more). Then 'set pagination off'." ;;
    4) emit_since_mark incl; echo "[pwndbg.sh] CONFIRMATION prompt. Answer with 'keys y Enter' or 'keys n Enter'." ;;
    5) emit_since_mark incl 2>/dev/null; echo "[pwndbg.sh] gdb pane is DEAD or session missing. Use 'start' to relaunch." ;;
  esac
  return "$rc"
}

parse_opts() {  # consumes -T/-n options, leaves rest in ARGS
  ARGS=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -T) TIMEOUT="$2"; shift 2 ;;
      -n) MAXLINES="$2"; shift 2 ;;
      --) shift; ARGS+=("$@"); break ;;
      *) ARGS+=("$1"); shift ;;
    esac
  done
}

# Session layout:  <session>:io  plain shell (run the pwntools driver script here)
#                  <session>:gdb pwndbg (always a *fresh* window -> history starts at 0)
ensure_session() {
  mkdir -p "$SOCKET_DIR" "$STATE_DIR"
  if ! have_session; then
    # history-limit is applied at pane creation, so set it on the session
    # before the gdb window exists.
    t -f /dev/null new-session -d -s "$SESSION" -n io -x 220 -y 50 -c "$PWD" \; \
      set-option -t "$SESSION" history-limit 200000
  fi
}

gdb_pane_id() { t display-message -p -t "$TARGET" '#{pane_id}' 2>/dev/null || echo none; }
spawn_gdb_window() {
  ensure_session
  t kill-window -t "$TARGET" 2>/dev/null
  t new-window -d -t "$SESSION:" -n "$WIN" -c "$PWD" "$1"
  t set-option -w -t "$TARGET" remain-on-exit on 2>/dev/null
  echo 0 > "$STATE_DIR/mark"
}

cmd_start() {
  command -v tmux >/dev/null || die "tmux not found"
  mkdir -p "$SOCKET_DIR" "$STATE_DIR"
  if have_window; then
    if ! pane_dead; then
      echo "[pwndbg.sh] session $SESSION already exists (state: $(state)). Reusing it. Use 'stop' first for a fresh one."
      return 0
    fi
  fi
  local q="" a
  for a in "$@"; do q+=" $(printf '%q' "$a")"; done
  spawn_gdb_window "$GDB_BIN -q -x $(printf '%q' "$PROFILE")$q"
  TIMEOUT=$(( TIMEOUT < 30 ? 30 : TIMEOUT ))
  wait_prompt; local rc=$?
  report $rc
  echo "[pwndbg.sh] human monitor: tmux -S '$SOCKET' attach -t $SESSION   (read-only: add -r)"
  return $rc
}

cmd_cmd() {
  parse_opts "$@"
  [[ ${#ARGS[@]} -gt 0 ]] || die "usage: cmd [-T sec] [-n maxlines] '<gdb command>'"
  have_window || die "no gdb window in session $SESSION; run start first"
  local st; st=$(state)
  if [[ "$st" != prompt ]]; then
    echo "[pwndbg.sh] refusing to send: gdb is not at a prompt (state: $st)."
    case $st in
      running) echo "Use 'wait', 'input <text>' (if inferior wants stdin) or 'int'." ;;
      pager)   echo "Use 'keys q Enter'." ;;
      confirm) echo "Use 'keys y Enter' / 'keys n Enter'." ;;
    esac
    return 6
  fi
  save_mark
  t send-keys -t "$TARGET" -l -- "${ARGS[*]}"
  t send-keys -t "$TARGET" Enter
  wait_prompt; report $?
}

cmd_wait() {
  parse_opts "$@"
  wait_prompt; report $?
}

cmd_int() {
  TIMEOUT=5
  parse_opts "$@"
  save_mark
  t send-keys -t "$TARGET" C-c
  wait_prompt; local rc=$?
  # a prompt that was already there counts too
  if [[ $rc -eq 2 && "$(state)" == prompt ]]; then rc=0; fi
  report $rc
}

cmd_input() {
  TIMEOUT=3
  parse_opts "$@"
  if [[ "$(state)" == prompt ]]; then
    echo "[pwndbg.sh] refusing: gdb is at its prompt, so this text would be run as a gdb command. Use 'cmd' for gdb commands; 'input' is for the inferior's stdin while it is running."
    return 6
  fi
  save_mark
  t send-keys -t "$TARGET" -l -- "${ARGS[*]}"
  t send-keys -t "$TARGET" Enter
  wait_prompt; report $?
}

cmd_keys() {
  TIMEOUT=3
  if [[ "${1:-}" == -T ]]; then TIMEOUT="$2"; shift 2; fi
  save_mark
  t send-keys -t "$TARGET" "$@"
  sleep 0.2
  wait_prompt; report $?
}

cmd_tail() { t capture-pane -p -J -t "$TARGET" -S "-${1:-40}" | sed -e :a -e '/^[[:space:]]*$/{$d;N;ba' -e '}' | tail -n "${1:-40}"; }

cmd_last() {
  local f="$STATE_DIR/last.out"
  [[ -f "$f" ]] || die "no saved output"
  if [[ -n "${1:-}" ]]; then sed -n "$1p" "$f"; else cat "$f"; fi
}

# pwntools hook: context.terminal = ['/path/pwndbg.sh', 'term']
# pwntools appends the debugger command line (a string or a script path).
# We (re)spawn the fixed gdb window with it, so the agent keeps using `cmd`.
cmd_term() {
  mkdir -p "$SOCKET_DIR" "$STATE_DIR"
  local run="$*" first rest
  # inject the agent profile right after the gdb binary so it runs before
  # pwntools' own -x gdbscript (only possible when pwntools passed a string)
  first="${run%% *}"; rest="${run#"$first"}"
  if [[ "$(basename -- "$first")" == *gdb* ]]; then
    run="$first -x $(printf '%q' "$PROFILE")$rest"
  fi
  spawn_gdb_window "$run"
  # pwntools wants a pid on stdout for some terminals; print the pane pid
  t display-message -p -t "$TARGET" '#{pane_pid}'
}

cmd_stop() {
  have_session || { echo "no session"; return 0; }
  if [[ "$(state)" == running ]]; then t send-keys -t "$TARGET" C-c; sleep 0.3; fi
  t send-keys -t "$TARGET" -l -- "quit"; t send-keys -t "$TARGET" Enter
  sleep 0.5
  t send-keys -t "$TARGET" y Enter 2>/dev/null
  sleep 0.3
  t kill-session -t "$SESSION" 2>/dev/null
  rm -rf "$STATE_DIR"
  echo "[pwndbg.sh] session $SESSION stopped"
}

# io window: plain shell where a pwntools driver script / python REPL runs.
# usage: io [-w sec] "<text>"   (sends text + Enter, waits, prints io tail)
#        io-keys <tmux keys...>   (e.g. io-keys C-c)
#        io-tail [N]
cmd_io() {
  local w=1
  if [[ "${1:-}" == -w ]]; then w="$2"; shift 2; fi
  ensure_session
  # remember which gdb pane exists now, so `wait-gdb` can detect a new one
  if have_window; then gdb_pane_id; else echo none; fi > "$STATE_DIR/gdb_pane_before_io"
  t send-keys -t "$SESSION:io" -l -- "$*"
  t send-keys -t "$SESSION:io" Enter
  sleep "$w"
  cmd_io_tail 20
}

# wait until pwntools has spawned a NEW gdb window (via `term`), then wait for its prompt
cmd_wait_gdb() {
  TIMEOUT=40
  parse_opts "$@"
  local before deadline cur
  before=$(cat "$STATE_DIR/gdb_pane_before_io" 2>/dev/null || echo none)
  deadline=$(( $(date +%s) + TIMEOUT ))
  while :; do
    if have_window; then
      cur=$(gdb_pane_id)
      [[ "$cur" != "$before" ]] && break
    fi
    if (( $(date +%s) >= deadline )); then
      echo "[pwndbg.sh] no new gdb window after ${TIMEOUT}s. Check the io window ($0 io-tail) - did the script call gdb.attach/gdb.debug with context.terminal set?"
      return 5
    fi
    sleep 0.3
  done
  echo "$cur" > "$STATE_DIR/gdb_pane_before_io"
  wait_prompt; report $?
}
cmd_io_tail() { t capture-pane -p -J -t "$SESSION:io" -S "-${1:-40}" | sed -e :a -e '/^[[:space:]]*$/{$d;N;ba' -e '}' | tail -n "${1:-40}"; }

usage() { sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; cat <<EOF

Options for cmd/wait/int/input:  -T <sec> prompt timeout (default $TIMEOUT)
                                 -n <lines> max printed lines (default $MAXLINES)
Env: PWNDBG_SESSION=$SESSION PWNDBG_SOCKET=$SOCKET PWNDBG_PROFILE=$PROFILE
Exit codes: 0 prompt back | 2 still running | 3 pager | 4 confirm | 5 dead | 6 not at prompt
EOF
}

sub="${1:-help}"; shift || true
case "$sub" in
  start)      cmd_start "$@" ;;
  cmd|c)      cmd_cmd "$@" ;;
  wait)       cmd_wait "$@" ;;
  int)        cmd_int "$@" ;;
  input)      cmd_input "$@" ;;
  keys)       cmd_keys "$@" ;;
  status)     state ;;
  tail)       cmd_tail "$@" ;;
  last)       cmd_last "$@" ;;
  term)       cmd_term "$@" ;;
  io)         cmd_io "$@" ;;
  wait-gdb)   cmd_wait_gdb "$@" ;;
  io-keys)    have_session || die "no session"; t send-keys -t "$SESSION:io" "$@"; sleep 0.5; cmd_io_tail 20 ;;
  io-tail)    cmd_io_tail "$@" ;;
  attach-cmd) echo "tmux -S '$SOCKET' attach -r -t $SESSION" ;;
  stop)       cmd_stop ;;
  help|-h|--help) usage ;;
  *) die "unknown subcommand: $sub (try help)" ;;
esac
