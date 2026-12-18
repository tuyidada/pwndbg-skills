#!/usr/bin/env bash
# pwndbg.sh - drive a pwndbg/gdb instance living in a fixed tmux session.
#
# The controller sends commands with send-keys and reads only the
# *new* output produced by each command (diffed by absolute pane line numbers),
# so every call costs only as many tokens as the command actually printed.
#
# Subcommands (run `pwndbg.sh help` for details):
#   start [-f] [gdb args..] create session + launch gdb (-f restarts even if target exists)
#   cmd   "<gdb cmd>"       run one gdb command, print only its output (strips echo)
#   batch [-f file]         run multi-line gdb commands via `source` (commands/define/python)
#   wait  [-e re] [-T s]    wait for gdb prompt (or -e inferior regex), print new output
#   int                     send Ctrl-C (interrupt inferior), wait for prompt
#   input [-e re|-W] "<tx>" type printable text + Enter to inferior stdin (-e expect, -W no-wait)
#   keys  <tmux keys...>    raw send-keys (e.g. `keys q Enter`, `keys y Enter`)
#   status                  prompt | running | pager | confirm | dead | none
#   tail  [N]               last N visible/history lines (default 40)
#   last  [sed range]       full raw output of the previous cmd/wait (from file)
#   term  <command...>      pwntools context.terminal hook (see references/pwntools.md)
#   io    [-w s] "<text>"   type a line into the session's io window (driver script / shell)
#   io-keys <tmux keys...>  raw keys to the io window (e.g. `io-keys C-c`)
#   io-tail [N]             last N lines of the io window
#   wait-gdb [-T s]         after `io` launched a pwntools script: wait for the NEW gdb window + prompt
#   attach-cmd              print the native read-write tmux attach command
#   stop                    close the debugger and io panes created by this driver
set -uo pipefail

SOCKET_ROOT="${CLAUDE_TMUX_SOCKET_DIR:-${TMPDIR:-/tmp}/claude-tmux-sockets}"
SOCKET_DIR="$SOCKET_ROOT"
SOCKET="${PWNDBG_SOCKET:-}"
TMUX_SERVER=(-L default)
if [[ -n "$SOCKET" ]]; then
  TMUX_SERVER=(-S "$SOCKET")
  if [[ "$SOCKET" != "$SOCKET_DIR/claude.sock" ]]; then
    socket_key=$(printf '%s' "$SOCKET" | cksum | cut -d ' ' -f 1)
    SOCKET_DIR="$SOCKET_DIR/socket-$socket_key"
  fi
else
  SOCKET_DIR="$SOCKET_DIR/default"
fi
SESSION="${PWNDBG_SESSION:-agent-pwndbg}"
WIN="${PWNDBG_WINDOW:-gdb}"
GDB_WINDOW="=$SESSION:=$WIN"
IO_WINDOW="=$SESSION:=io"
TARGET="$GDB_WINDOW"
IO_TARGET="$IO_WINDOW"
PANE_FORMAT='#{pane_id}:#{pid}:#{session_id}:#{pane_pid}'
STATE_DIR="${PWNDBG_STATE_DIR:-$SOCKET_DIR/$SESSION.state}"
SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PRE_PROFILE="${PWNDBG_PRE_PROFILE:-$SKILL_DIR/assets/pre.gdb}"
PROFILE="${PWNDBG_PROFILE:-$SKILL_DIR/assets/agent.gdb}"
GDB_BIN="${PWNDBG_GDB:-gdb}"

TIMEOUT="${PWNDBG_TIMEOUT:-10}"         # seconds to wait for the prompt
MAXLINES="${PWNDBG_MAXLINES:-80}"       # truncate printed output beyond this
LOCK_TIMEOUT="${PWNDBG_LOCK_TIMEOUT:-60}" # seconds to wait for session flock
GDB_LOCK="$SOCKET_DIR/$SESSION.gdb.lock"
IO_LOCK="$SOCKET_DIR/$SESSION.io.lock"
INTERVAL=0.15

# Do NOT match bare '>' — many target binaries print '> ' while waiting on read()!
# Use `pwndbg.sh batch` for multi-line GDB blocks (commands / define / python).
DEFAULT_PROMPT_RE='^(pwndbg>|\(gdb\)|gef➤)[[:space:]]*$'
PROMPT_RE="${PWNDBG_PROMPT_RE:-$DEFAULT_PROMPT_RE}"
PAGER_RE='(--Type <RET> for more|--More--|\(END\)|Quit anyway\?)'
CONFIRM_RE='\(y or n\)|\(y or \[n\]\)|\[y/N\]|\[Y/n\]'

LAST_RAW=""
LAST_OUT=""

# Always close FD 9 so a newly spawned tmux server daemon never inherits our flock!
t() { tmux "${TMUX_SERVER[@]}" "$@" 9>&-; }

die() { echo "pwndbg.sh: $*" >&2; exit 1; }

# Serialize concurrent invocations (e.g. multiple agents or parallel tool calls)
# so mark/output never interleave. Uses flock on Linux with a mkdir fallback.
acquire_lock() {
  local lockfile="$1"
  mkdir -p "$SOCKET_DIR"
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$lockfile"
    if ! flock -w "$LOCK_TIMEOUT" 9; then
      echo "[pwndbg.sh] lock timeout (${LOCK_TIMEOUT}s) on $lockfile — another pwndbg.sh call is still running." >&2
      exit 8
    fi
  else
    local lockdir="${lockfile}.d" deadline
    deadline=$(( $(date +%s) + LOCK_TIMEOUT ))
    while ! mkdir "$lockdir" 2>/dev/null; do
      if (( $(date +%s) >= deadline )); then
        echo "[pwndbg.sh] lock timeout (${LOCK_TIMEOUT}s) on $lockdir — another pwndbg.sh call is still running." >&2
        exit 8
      fi
      sleep 0.1
    done
    trap 'rmdir "'"$lockdir"'" 2>/dev/null || true' EXIT
  fi
}

have_session() { t has-session -t "=$SESSION" 2>/dev/null; }

created_pane() {
  local record="$STATE_DIR/$1.pane" window="$2" reference
  [[ -s "$record" ]] || return 1
  read -r reference < "$record" || return 1
  t list-panes -t "$window" -F "$PANE_FORMAT" 2>/dev/null | grep -Fx -- "$reference" >/dev/null || return 1
  printf '%s\n' "${reference%%:*}"
}

have_window() {
  TARGET=$(created_pane gdb "$GDB_WINDOW") && return 0
  local pane program
  pane=$(t list-panes -t "$GDB_WINDOW" -F '#{pane_id} #{pane_current_command}' 2>/dev/null) || return 1
  [[ "$pane" != *$'\n'* ]] || return 1
  read -r TARGET program <<< "$pane"
  case "$program" in
    gdb|gdb-*|*-gdb|pwndbg|"${GDB_BIN##*/}") return 0 ;;
    *) [[ "$(cursor_line)" =~ $PROMPT_RE ]] ;;
  esac
}

use_io_pane() {
  IO_TARGET=$(created_pane io "$IO_WINDOW") && return 0
  IO_TARGET=$(t list-panes -t "$IO_WINDOW" -F '#{pane_id}' 2>/dev/null) || die "no unique io window in session $SESSION"
  [[ "$IO_TARGET" != *$'\n'* ]] || die "multiple io panes in $SESSION; attach to select one"
}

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

print_state_hint() {
  case "$1" in
    running) echo "Use 'wait', 'input <text>' (if inferior wants stdin) or 'int'." ;;
    pager)   echo "Use 'keys q Enter'." ;;
    confirm) echo "Use 'keys y Enter' / 'keys n Enter'." ;;
    dead|none) echo "Use 'start' to launch gdb." ;;
  esac
}

save_mark() { mkdir -p "$STATE_DIR"; abs_cursor > "$STATE_DIR/mark"; }
load_mark() { cat "$STATE_DIR/mark" 2>/dev/null || echo 0; }

trim_trailing_blanks() {
  awk '{ lines[NR] = $0; if ($0 ~ /[^[:space:]]/) last = NR } END { for (i = 1; i <= last; i++) print lines[i] }'
}

strip_cmd_echo() {
  awk 'NR == 1 && /^(pwndbg>|\(gdb\)|gef➤)/ { next } { print }'
}

strip_startup_noise() {
  awk '
    /^------- tip of the day/ { in_tip = 1; tip_lines = 0; next }
    in_tip {
      if (/^[[:space:]]*$/ || /^\[agent\.gdb\]/ || /^Reading symbols/ || /^Breakpoint / ||
          /^Temporary breakpoint / || /^Program / || /^LEGEND:/ || /^pwndbg>/ ||
          /^ptrace:/ || /^Attaching to / || /^Could not attach/ || /^warning:/ ||
          /^Error/ || /^Remote / || /^0x/ || tip_lines >= 4) {
        in_tip = 0
        if (/^[[:space:]]*$/) next
      } else {
        tip_lines++
        next
      }
    }
    /^pwndbg: (loaded [0-9]+|created (\$|[0-9]+ ))/ { next }
    /^This GDB supports auto-downloading debuginfo/ { next }
    /^[[:space:]]*<https?:\/\/debuginfod\./ { next }
    /^https?:\/\/debuginfod\./ { next }
    /^Debuginfod has been disabled\./ { next }
    /^To make this setting permanent/ { next }
    /^Enable debuginfod for this session\?/ { next }
    { print }
  '
}

has_attach_error() {
  printf '%s\n' "$1" | grep -Eq \
    -e 'ptrace: (Operation not permitted|No such process)' \
    -e 'Could not attach to process' \
    -e 'Attaching to process [0-9]+ failed' \
    -e 'Remote connection closed' \
    -e 'Connection refused' \
    -e 'Ignoring packet error'
}

has_gdb_error() {
  local text="$1"
  [[ -n "$text" ]] || return 1
  has_attach_error "$text" && return 0
  # Normal execution stops / pwndbg context blocks are not command syntax errors.
  if printf '%s\n' "$text" | grep -Eq \
    -e '^Breakpoint [0-9]+,' \
    -e '^Temporary breakpoint [0-9]+,' \
    -e '^Program received signal ' \
    -e '^\[Inferior [0-9]+ ' \
    -e '^LEGEND: STACK \| HEAP'; then
    return 1
  fi
  printf '%s\n' "$text" | grep -Eq \
    -e '^Undefined (command|info command|show command|set command|maintenance):' \
    -e '^Ambiguous (command|info command|set command):' \
    -e '^No symbol table is loaded\.' \
    -e '^No symbol ".*" in current context\.' \
    -e '^Function ".*" not defined\.' \
    -e '^No function contains ' \
    -e '^Cannot find bounds of current function' \
    -e 'has unknown (type|return type);' \
    -e '^Invalid cast\.' \
    -e '^A syntax error in expression,' \
    -e '^Junk at end of ' \
    -e '^Unmatched (single|double) quote\.' \
    -e '^Unterminated string' \
    -e '^Attempt to (dereference|extract|use a type name)' \
    -e '^There is no member named ' \
    -e '^Left operand of assignment is not an lvalue\.' \
    -e '(^|^(0x[0-9a-fA-F]+|[a-zA-Z0-9_-]+):[[:blank:]]+)Cannot access memory at address ' \
    -e '(^|^[a-zA-Z0-9_-]+:[[:blank:]]+)The program is not being run\.' \
    -e '(^|^[a-zA-Z0-9_-]+:[[:blank:]]+)No executable file specified\.' \
    -e "^You can't do that without a process to debug\." \
    -e "^Don't know how to run\." \
    -e '^Target does not support ' \
    -e '^No registers\.' \
    -e '^No stack\.' \
    -e '^No frame is currently selected\.' \
    -e '^No breakpoint number ' \
    -e '^No source file named ' \
    -e '^No line [0-9]+ in file ' \
    -e '^Invalid number ' \
    -e '^Argument required ' \
    -e '^Too (many|few) arguments' \
    -e "Value can't be converted to integer\." \
    -e '^Error in (testing breakpoint condition|sourced command file)' \
    -e '^Exception occurred:' \
    -e '^Traceback \(most recent call last\):' \
    -e '^usage: [a-zA-Z0-9_-]+' \
    -e '^[a-zA-Z0-9_-]+:[[:blank:]]+(error|ERROR): ' \
    -e '^[a-zA-Z0-9_-]+:[[:blank:]]+(Cannot find |No (such|matching|valid) |Invalid |Unable to )' \
    -e '^[^[:space:]].*: No such file or directory\.?$' \
    -e 'not in executable format:' \
    -e '^Cannot insert breakpoint [0-9]+\.'
}

# Print output from the saved mark to just before the current cursor line
# (or including it when $1 == incl). $2 is mode: cmd | startup | plain.
# Saves full text to $STATE_DIR/last.out and sets LAST_RAW / LAST_OUT.
emit_since_mark() {
  local incl="${1:-}" mode="${2:-plain}" mark h y start end raw out n
  mark=$(load_mark)
  (( mark < 0 )) && mark=0
  h=$(hist_size); y=$(t display-message -p -t "$TARGET" '#{cursor_y}')
  start=$((mark - h))
  end=$y; [[ "$incl" == incl ]] || end=$((y - 1))
  if (( end < start )); then
    raw=""
  else
    raw="$(t capture-pane -p -J -t "$TARGET" -S "$start" -E "$end")"
  fi
  raw="$(printf '%s\n' "$raw" | trim_trailing_blanks)"
  LAST_RAW="$raw"

  case "$mode" in
    cmd)
      out="$(printf '%s\n' "$raw" | strip_cmd_echo | trim_trailing_blanks)"
      LAST_OUT="$out"
      if [[ -n "$out" ]]; then printf '%s\n' "$out" > "$STATE_DIR/last.out"; else : > "$STATE_DIR/last.out"; fi
      ;;
    startup)
      if [[ -n "$raw" ]]; then printf '%s\n' "$raw" > "$STATE_DIR/last.out"; else : > "$STATE_DIR/last.out"; fi
      out="$(printf '%s\n' "$raw" | strip_startup_noise | trim_trailing_blanks)"
      LAST_OUT="$out"
      ;;
    *)
      out="$raw"
      LAST_OUT="$out"
      if [[ -n "$out" ]]; then printf '%s\n' "$out" > "$STATE_DIR/last.out"; else : > "$STATE_DIR/last.out"; fi
      ;;
  esac

  [[ -n "$out" ]] || return 0
  n=$(printf '%s\n' "$out" | wc -l)
  if (( MAXLINES > 0 && n > MAXLINES )); then
    local head=$((MAXLINES * 2 / 3)) tl=$((MAXLINES / 3))
    (( head < 1 )) && head=1
    printf '%s\n' "$out" | head -n "$head"
    echo "... [$((n - head - tl)) lines omitted (total $n); full text: $STATE_DIR/last.out — use 'last 1,100p', 'rg <pat> $STATE_DIR/last.out', or re-run with '-n 250' / '-n 0'] ..."
    (( tl > 0 )) && printf '%s\n' "$out" | tail -n "$tl"
  else
    printf '%s\n' "$out"
  fi
}

# Wait until a *new* prompt appears (cursor moved past mark) or something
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
  local rc="$1" mode="${2:-plain}"
  case "$rc" in
    0)
      emit_since_mark "" "$mode"
      case "$mode" in
        cmd)
          if has_gdb_error "$LAST_OUT"; then return 7; fi ;;
        startup)
          if has_attach_error "$LAST_RAW" || has_gdb_error "$LAST_OUT"; then return 7; fi ;;
        *)
          if has_attach_error "$LAST_OUT"; then return 7; fi ;;
      esac
      ;;
    2) emit_since_mark incl "$mode"; echo "[pwndbg.sh] STILL RUNNING after ${TIMEOUT}s (no prompt). Inferior is executing or blocked on input. Next: 'wait -T N', 'input ...', or 'int'." ;;
    3) emit_since_mark incl "$mode"; echo "[pwndbg.sh] PAGER active. Send 'keys q Enter' (or 'keys Enter' for more). Then 'set pagination off'." ;;
    4) emit_since_mark incl "$mode"; echo "[pwndbg.sh] CONFIRMATION prompt. Answer with 'keys y Enter' or 'keys n Enter'." ;;
    5) emit_since_mark incl "$mode" 2>/dev/null; echo "[pwndbg.sh] gdb pane is DEAD or session missing. Use 'start' to relaunch." ;;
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
  mkdir -p "$SOCKET_DIR" "$STATE_DIR" || return 1
  local reference
  local io_options=(-d -P -F "$PANE_FORMAT" -n io -c "$PWD"
    -e "PWNDBG_SESSION=$SESSION" -e "PWNDBG_SOCKET=$SOCKET"
    -e "PWNDBG_WINDOW=$WIN" -e "CLAUDE_TMUX_SOCKET_DIR=$SOCKET_ROOT"
    -e "PWNDBG_STATE_DIR=${PWNDBG_STATE_DIR:-}")
  if have_session; then
    if t list-windows -t "=$SESSION" -F '#{window_name}' | grep -Fx io >/dev/null; then
      use_io_pane
      return 0
    fi
    reference=$(t new-window -t "=$SESSION:" "${io_options[@]}") || return 1
  else
    reference=$(t new-session -s "$SESSION" -x 220 -y 50 "${io_options[@]}") || return 1
    t set-option -t "=$SESSION:" history-limit 200000 || return 1
  fi
  printf '%s\n' "$reference" > "$STATE_DIR/io.pane" || return 1
  IO_TARGET="${reference%%:*}"
}

gdb_pane_id() { t display-message -p -t "$TARGET" '#{pane_id}' 2>/dev/null || echo none; }

spawn_gdb_window() {
  local previous="" reference
  local window_options=(-d)
  if ! have_session; then
    window_options=()
  elif t list-windows -t "=$SESSION" -F '#{window_name}' | grep -Fx -- "$WIN" >/dev/null; then
    if ! previous=$(created_pane gdb "$GDB_WINDOW") ||
       [[ "$(t display-message -p -t "$previous" '#{window_panes}')" != 1 ]]; then
      echo "[pwndbg.sh] existing $WIN window preserved. Attach to $SESSION or choose another PWNDBG_WINDOW." >&2
      return 6
    fi
    if [[ "$(t display-message -p -t "$previous" '#{window_active}')" == 1 ]]; then
      window_options=()
    fi
  fi
  ensure_session || return 1
  reference=$(t new-window "${window_options[@]}" -t "=$SESSION:" -n "$WIN" -c "$PWD" \
    -P -F "$PANE_FORMAT" "$1") || return 1
  if [[ -n "$previous" ]] && ! t kill-pane -t "$previous"; then
    t kill-pane -t "${reference%%:*}" || return 1
    return 1
  fi
  printf '%s\n' "$reference" > "$STATE_DIR/gdb.pane" || return 1
  TARGET="${reference%%:*}"
  t set-option -w -t "$TARGET" remain-on-exit on || return 1
  echo -1 > "$STATE_DIR/mark"
}

cmd_attach_cmd() {
  printf 'tmux'
  if [[ -n "$SOCKET" ]]; then
    printf ' -S %q' "$SOCKET"
  fi
  printf ' attach -t %q\n' "=$SESSION"
}

cmd_start() {
  command -v tmux >/dev/null || die "tmux not found"
  local fresh=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -f|--fresh) fresh=1; shift ;;
      --) shift; break ;;
      *) break ;;
    esac
  done
  mkdir -p "$SOCKET_DIR" "$STATE_DIR"
  local new_sig="$*"
  if (( fresh == 0 )) && have_window && ! pane_dead; then
    local old_sig=""
    if created_pane gdb "$GDB_WINDOW" >/dev/null; then
      old_sig="$(cat "$STATE_DIR/start_args" 2>/dev/null || true)"
    fi
    if [[ -n "$new_sig" && "$new_sig" != "$old_sig" ]]; then
      echo "[pwndbg.sh] session $SESSION already has a live debugger (started with: '${old_sig:-unknown}'). Check the target with $(cmd_attach_cmd)."
      return 6
    fi
    echo "[pwndbg.sh] resuming session $SESSION (state: $(state)) — $(cmd_attach_cmd)"
    return 0
  fi
  local q="" a
  for a in "$@"; do q+=" $(printf '%q' "$a")"; done
  spawn_gdb_window "exec env DEBUGINFOD_URLS= PWNDBG_NO_AUTOUPDATE=1 $(printf '%q' "$GDB_BIN") -q -ix $(printf '%q' "$PRE_PROFILE") -x $(printf '%q' "$PROFILE")$q" || return $?
  printf '%s' "$new_sig" > "$STATE_DIR/start_args"
  TIMEOUT=$(( TIMEOUT < 30 ? 30 : TIMEOUT ))
  wait_prompt; local rc=$?
  report "$rc" startup
  rc=$?
  echo "[pwndbg.sh] session $SESSION — $(cmd_attach_cmd)"
  return "$rc"
}

cmd_cmd() {
  parse_opts "$@"
  [[ ${#ARGS[@]} -gt 0 ]] || die "usage: cmd [-T sec] [-n maxlines] '<gdb command>'"
  have_window || die "no gdb window in session $SESSION; run start first"
  local st; st=$(state)
  if [[ "$st" != prompt ]]; then
    echo "[pwndbg.sh] refusing to send: gdb is not at a prompt (state: $st)."
    print_state_hint "$st"
    return 6
  fi
  save_mark
  t send-keys -t "$TARGET" -l -- "${ARGS[*]}"
  t send-keys -t "$TARGET" Enter
  wait_prompt; report $? cmd
}

# Run multi-line GDB blocks (commands / define / python) atomically via `source`
# without ever entering GDB's interactive `>` sub-prompt.
cmd_batch() {
  local file=""
  ARGS=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -T) TIMEOUT="$2"; shift 2 ;;
      -n) MAXLINES="$2"; shift 2 ;;
      -f) file="$2"; shift 2 ;;
      --) shift; ARGS+=("$@"); break ;;
      *) ARGS+=("$1"); shift ;;
    esac
  done
  have_window || die "no gdb window in session $SESSION; run start first"
  local st; st=$(state)
  if [[ "$st" != prompt ]]; then
    echo "[pwndbg.sh] refusing to send: gdb is not at a prompt (state: $st)."
    print_state_hint "$st"
    return 6
  fi
  local src="$STATE_DIR/batch.gdb"
  if [[ -n "$file" ]]; then
    [[ -f "$file" ]] || die "file not found: $file"
    src="$(cd "$(dirname "$file")" && pwd)/$(basename "$file")"
  elif [[ ${#ARGS[@]} -gt 0 ]]; then
    printf '%s\n' "${ARGS[@]}" > "$src"
  else
    cat > "$src"
  fi
  [[ -s "$src" ]] || die "batch: empty script"
  save_mark
  t send-keys -t "$TARGET" -l -- "source $src"
  t send-keys -t "$TARGET" Enter
  wait_prompt; report $? cmd
}

cmd_wait() {
  local expect_re=""
  ARGS=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -T) TIMEOUT="$2"; shift 2 ;;
      -n) MAXLINES="$2"; shift 2 ;;
      -e|--expect) expect_re="$2"; shift 2 ;;
      --) shift; ARGS+=("$@"); break ;;
      *) ARGS+=("$1"); shift ;;
    esac
  done
  have_window || die "no gdb window in session $SESSION; run start first"
  if [[ -n "$expect_re" ]]; then
    wait_prompt_or_expect "$expect_re"; local rc=$?
    if (( rc == 10 )); then
      emit_since_mark incl plain
      echo "[pwndbg.sh] matched -e '$expect_re' (inferior still running)"
      return 0
    fi
    report "$rc" plain
    return $?
  fi
  wait_prompt; report $? plain
}

cmd_int() {
  TIMEOUT=5
  parse_opts "$@"
  have_window || die "no gdb window in session $SESSION"
  save_mark
  t send-keys -t "$TARGET" C-c
  wait_prompt; local rc=$?
  # a prompt that was already there counts too
  if [[ $rc -eq 2 && "$(state)" == prompt ]]; then rc=0; fi
  report "$rc" plain
}

# Wait for gdb prompt OR (when $1 is non-empty) a regex appearing in NEW inferior output
# below the saved mark line (so an old '> ' on the mark line never false-matches).
wait_prompt_or_expect() {
  local expect_re="$1" deadline mark cur st h y start new_txt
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
    if [[ -n "$expect_re" ]]; then
      h=$(hist_size); y=$(t display-message -p -t "$TARGET" '#{cursor_y}')
      local eff_mark="$mark"
      (( eff_mark < 0 )) && eff_mark=-1
      start=$((eff_mark - h + 1))
      if (( y >= start )); then
        new_txt="$(t capture-pane -p -J -t "$TARGET" -S "$start" -E "$y")"
        if printf '%s\n' "$new_txt" | grep -Eq -- "$expect_re"; then
          return 10
        fi
      fi
    fi
    (( $(date +%s) >= deadline )) && return 2
    sleep "$INTERVAL"
  done
}

# Send one printable ASCII line + Enter to the running inferior's stdin.
# Options:
#   -e <regex>  return RC=0 immediately once new inferior output matches <regex> (fast menu nav)
#   -W          no-wait: send, settle 0.2s, print output, return RC=0 even if inferior stays running
#   -T <sec>    prompt/expect timeout (default 2)
#   -n <lines>  max printed lines (0 = unlimited)
cmd_input() {
  TIMEOUT=2
  local expect_re="" nowait=0
  ARGS=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -T) TIMEOUT="$2"; shift 2 ;;
      -n) MAXLINES="$2"; shift 2 ;;
      -e|--expect) expect_re="$2"; shift 2 ;;
      -W|--no-wait) nowait=1; shift ;;
      --) shift; ARGS+=("$@"); break ;;
      *) ARGS+=("$1"); shift ;;
    esac
  done
  have_window || die "no gdb window in session $SESSION; run start first"
  if [[ "$(state)" == prompt ]]; then
    echo "[pwndbg.sh] refusing: gdb is at its prompt, so this text would be run as a gdb command. Use 'cmd' for gdb commands; 'input' is for the inferior's stdin while it is running."
    return 6
  fi
  save_mark
  t send-keys -t "$TARGET" -l -- "${ARGS[*]}"
  t send-keys -t "$TARGET" Enter
  if (( nowait == 1 )); then
    sleep 0.2
    local st; st=$(state)
    case "$st" in
      prompt)  report 0 plain; return $? ;;
      pager)   report 3 plain; return $? ;;
      confirm) report 4 plain; return $? ;;
      dead|none) report 5 plain; return $? ;;
      *)
        emit_since_mark incl plain
        echo "[pwndbg.sh] sent (inferior still running)"
        return 0 ;;
    esac
  fi
  wait_prompt_or_expect "$expect_re"; local rc=$?
  if (( rc == 10 )); then
    emit_since_mark incl plain
    echo "[pwndbg.sh] matched -e '$expect_re' (inferior still running)"
    return 0
  fi
  if (( rc == 2 )) && [[ -z "$expect_re" ]]; then
    emit_since_mark incl plain
    echo "[pwndbg.sh] STILL RUNNING after ${TIMEOUT}s (no gdb prompt). For menu prompts that stay running, use 'input -e \"<prompt>\" ...' or 'input -W ...'."
    return 2
  fi
  report "$rc" plain
}

cmd_keys() {
  TIMEOUT=3
  if [[ "${1:-}" == -T ]]; then TIMEOUT="$2"; shift 2; fi
  have_window || die "no gdb window in session $SESSION; run start first"
  save_mark
  t send-keys -t "$TARGET" "$@"
  sleep 0.2
  wait_prompt; local rc=$?
  if [[ $rc -eq 2 && "$(state)" == prompt ]]; then rc=0; fi
  report "$rc" plain
}

cmd_tail() {
  have_window || die "no gdb window in session $SESSION"
  t capture-pane -p -J -t "$TARGET" -S "-${1:-40}" | trim_trailing_blanks | tail -n "${1:-40}"
}

cmd_last() {
  local f="$STATE_DIR/last.out" range="${1:-}"
  [[ -f "$f" ]] || die "no saved output"
  if [[ -n "$range" ]]; then
    [[ "$range" == *p ]] || range="${range}p"
    sed -n "$range" "$f"
  else
    cat "$f"
  fi
}

# Build a clean launcher script for `cmd_term`, injecting -ix pre.gdb and -x agent.gdb
# across all pwntools invocation shapes:
#   - direct gdb argv (`gdb -q ...`)
#   - single shell command string (`"gdb -q ..."`) or `sh -c "..."`
#   - temporary shell wrapper script (`#!/bin/sh ...`)
#   - temporary Python `_create_execve_script` wrapper (`#!/usr/bin/env python3 ...`)
#   - fallback: prepend `source pre.gdb / agent.gdb` to pwntools' `-x /tmp/pwn*.gdb`
build_term_launch() {
  local launch="$STATE_DIR/term-launch.sh"
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$PRE_PROFILE" "$PROFILE" "$STATE_DIR" "$@" <<'PYEOF' || return 1
import os
import re
import shlex
import sys

pre_profile, profile, state_dir = sys.argv[1], sys.argv[2], sys.argv[3]
args = sys.argv[4:]
launch_path = os.path.join(state_dir, "term-launch.sh")
wrapped_path = os.path.join(state_dir, "term-wrapped")

GDB_BIN_RE = re.compile(r"^(?:gdb(?:[-.][a-zA-Z0-9_+-]+)?|pwndbg|[a-zA-Z0-9_+-]+-gdb)$")
INTERP_RE = re.compile(r"^(?:(?:ba|da|z)?sh|python3?(?:\.[0-9]+)?)$")
CMD_START_RE = re.compile(
    r"(?P<prefix>(?:^|&&|\|\||;)[ \t]*(?:(?:exec|command)[ \t]+)?(?:[A-Za-z_][A-Za-z0-9_]*=(?:'[^']*'|\"[^\"]*\"|\S+)[ \t]+)*)"
    r"(?P<bin>'[^']*'|\"[^\"]*\"|[^\s;&|]+)",
    re.MULTILINE,
)


def is_gdb_bin(tok):
    clean = tok.strip().strip("'\"")
    base = os.path.basename(clean)
    if base == "pwndbg-gdb":
        return False
    return bool(GDB_BIN_RE.match(base))


def inject_argv(argv):
    if not argv or not is_gdb_bin(argv[0]):
        return None
    if profile in argv:
        return argv
    return [argv[0], "-ix", pre_profile, "-x", profile] + argv[1:]


def fallback_patch_gdbscript(text):
    patterns = (
        r"(?:-x|--command)(?:[ \t]+|=)['\"]?([^'\"\s;]+)['\"]?",
        r"b?['\"](?:-x|--command)['\"]\s*,\s*b?['\"]([^'\"]+)['\"]",
    )
    for pat in patterns:
        for m in re.finditer(pat, text):
            p = m.group(1)
            if os.path.isfile(p) and os.access(p, os.W_OK):
                try:
                    with open(p, "r", encoding="utf-8", errors="ignore") as f:
                        old = f.read()
                    if profile not in old:
                        with open(p, "w", encoding="utf-8") as f:
                            f.write(f"source {pre_profile}\nsource {profile}\n{old}")
                    return True
                except OSError:
                    pass
    return False


def inject_python_script(text):
    if profile in text:
        return text, True

    # Universal prelude: monkeypatch os.execv* so BOTH inline calls like
    # `os.execve('/usr/bin/gdb', ['/usr/bin/gdb', ...], env)` AND variable-based
    # calls automatically receive `-ix pre.gdb -x agent.gdb` and clean env.
    prelude = (
        "\n# [pwndbg.sh] intercept os.execv* to inject pre.gdb + agent.gdb\n"
        "import os as _pwn_os\n"
        "def _pwn_is_gdb(tok):\n"
        "    s = tok.decode('utf-8', 'ignore') if isinstance(tok, bytes) else str(tok)\n"
        "    b = _pwn_os.path.basename(s)\n"
        "    if b == 'pwndbg-gdb':\n"
        "        return False\n"
        "    return b in ('gdb', 'pwndbg') or b.startswith(('gdb-', 'gdb.')) or b.endswith('-gdb')\n"
        "def _pwn_patch_argv(path, argv):\n"
        "    argv = list(argv)\n"
        "    if not argv or not (_pwn_is_gdb(argv[0]) or _pwn_is_gdb(path)):\n"
        "        return argv\n"
        f"    _pre, _prof = {pre_profile!r}, {profile!r}\n"
        "    if any((x.decode('utf-8', 'ignore') if isinstance(x, bytes) else str(x)) == _prof for x in argv):\n"
        "        return argv\n"
        "    _ins = ['-ix', _pre, '-x', _prof]\n"
        "    if isinstance(argv[0], bytes):\n"
        "        _ins = [x.encode() for x in _ins]\n"
        "    return [argv[0]] + _ins + argv[1:]\n"
        "def _pwn_patch_env(env):\n"
        "    if env is None:\n"
        "        return None\n"
        "    env = dict(env)\n"
        "    _is_b = any(isinstance(k, bytes) for k in env)\n"
        "    env.pop('DEBUGINFOD_URLS', None)\n"
        "    env.pop(b'DEBUGINFOD_URLS', None)\n"
        "    env[b'PWNDBG_NO_AUTOUPDATE' if _is_b else 'PWNDBG_NO_AUTOUPDATE'] = b'1' if _is_b else '1'\n"
        "    return env\n"
        "_pwn_orig_execve = _pwn_os.execve\n"
        "def _pwn_execve(path, argv, env, *a, **kw):\n"
        "    return _pwn_orig_execve(path, _pwn_patch_argv(path, argv), _pwn_patch_env(env), *a, **kw)\n"
        "_pwn_os.execve = _pwn_execve\n"
        "_pwn_orig_execv = _pwn_os.execv\n"
        "def _pwn_execv(path, argv):\n"
        "    _pwn_os.environ.pop('DEBUGINFOD_URLS', None)\n"
        "    _pwn_os.environ['PWNDBG_NO_AUTOUPDATE'] = '1'\n"
        "    return _pwn_orig_execv(path, _pwn_patch_argv(path, argv))\n"
        "_pwn_os.execv = _pwn_execv\n"
        "_pwn_orig_execvp = _pwn_os.execvp\n"
        "def _pwn_execvp(file, argv):\n"
        "    _pwn_os.environ.pop('DEBUGINFOD_URLS', None)\n"
        "    _pwn_os.environ['PWNDBG_NO_AUTOUPDATE'] = '1'\n"
        "    return _pwn_orig_execvp(file, _pwn_patch_argv(file, argv))\n"
        "_pwn_os.execvp = _pwn_execvp\n"
        "_pwn_orig_execvpe = _pwn_os.execvpe\n"
        "def _pwn_execvpe(file, argv, env):\n"
        "    return _pwn_orig_execvpe(file, _pwn_patch_argv(file, argv), _pwn_patch_env(env))\n"
        "_pwn_os.execvpe = _pwn_execvpe\n"
    )

    # Also keep ctypes hook for pwntools _create_execve_script (libc.execve bypasses os.execve)
    ctypes_hook = (
        "\n# [pwndbg.sh] patch ctypes argv/env before libc.execve\n"
        "try:\n"
        "    if 'env' in globals() and isinstance(env, dict):\n"
        "        env = _pwn_patch_env(env)\n"
        "    if 'argv' in globals() and argv:\n"
        "        argv = _pwn_patch_argv(globals().get('exe', argv[0]), argv)\n"
        "except Exception:\n"
        "    pass\n"
    )

    # Insert prelude after shebang, coding comments, blank lines, and `from __future__` imports
    lines = text.splitlines(True)
    ins_idx = 0
    while ins_idx < len(lines):
        s = lines[ins_idx].strip()
        if s == "" or s.startswith("#") or s.startswith("from __future__ import "):
            ins_idx += 1
        else:
            break
    patched = "".join(lines[:ins_idx]) + prelude + "".join(lines[ins_idx:])

    # If the script calls ctypes/libc execve, inject ctypes_hook right before env_list / c_argv / libc.execve
    for pat in (
        r"(?m)^[ \t]*env_list[ \t]*=",
        r"(?m)^[ \t]*c_argv[ \t]*=",
        r"(?m)^[ \t]*libc\.execv(?:e|p|pe)?[ \t]*\(",
    ):
        m = re.search(pat, patched)
        if m:
            patched = patched[: m.start()] + ctypes_hook + patched[m.start() :]
            break
    return patched, True


def inject_shell_text(text, depth=0):
    if profile in text:
        return text, True
    inject_str = f" -ix {shlex.quote(pre_profile)} -x {shlex.quote(profile)}"

    for m in CMD_START_RE.finditer(text):
        tok = m.group("bin")
        if is_gdb_bin(tok):
            pos = m.end("bin")
            return text[:pos] + inject_str + text[pos:], True

    # Handle `sh -c '...'` / `bash -c "..."`
    sh_c = re.search(
        r"\b(?:ba|da|z)?sh[ \t]+-c[ \t]+(['\"])(.*?)\1",
        text,
        re.DOTALL,
    )
    if sh_c and depth < 2:
        q, inner = sh_c.group(1), sh_c.group(2)
        inner_patched, ok = inject_shell_text(inner, depth + 1)
        if ok:
            # Avoid breaking outer single quotes if inner now contains single quotes
            if q == "'" and "'" in inner_patched:
                inner_patched = inner_patched.replace("'", "'\"'\"'")
            return text[: sh_c.start(2)] + inner_patched + text[sh_c.end(2) :], True

    # Handle nested temp wrapper script invoked directly or via sh/python (depth <= 1)
    if depth < 1:
        nested_out = os.path.join(state_dir, "term-wrapped-inner")
        for m in CMD_START_RE.finditer(text):
            raw_bin = m.group("bin")
            candidate = raw_bin.strip("'\"")
            if INTERP_RE.match(os.path.basename(candidate)):
                # Look at the next token after the interpreter (e.g. `python3 /tmp/pwnlib-execve-xxx.py`)
                nxt = re.match(r"[ \t]+('[^']*'|\"[^\"]*\"|[^\s;&|]+)", text[m.end("bin") :])
                if nxt:
                    sub_path = nxt.group(1).strip("'\"")
                    if os.path.isfile(sub_path) and sub_path != wrapped_path:
                        if patch_script_file(sub_path, nested_out, depth + 1):
                            s = m.end("bin") + nxt.start(1)
                            e = m.end("bin") + nxt.end(1)
                            return text[:s] + shlex.quote(nested_out) + text[e:], True
            elif os.path.isfile(candidate) and candidate != wrapped_path:
                if patch_script_file(candidate, nested_out, depth + 1):
                    return (
                        text[: m.start("bin")]
                        + shlex.quote(nested_out)
                        + text[m.end("bin") :],
                        True,
                    )

    return text, fallback_patch_gdbscript(text)


def patch_script_file(src_path, dst_path, depth=0):
    try:
        with open(src_path, "rb") as f:
            raw = f.read()
    except OSError:
        return False
    # Never rewrite ELF or other binary files
    if b"\x00" in raw or raw.startswith(b"\x7fELF"):
        return False
    text = raw.decode("utf-8", errors="ignore")
    first_line = text.splitlines()[0] if text else ""
    is_py = ("python" in first_line and first_line.startswith("#!")) or (
        "ctypes.CDLL" in text and "execve" in text
    ) or ("os.execve" in text)
    if is_py:
        patched, ok = inject_python_script(text)
    else:
        patched, ok = inject_shell_text(text, depth)
    if not ok:
        return False
    if not is_py and not patched.startswith("#!"):
        patched = "#!/bin/sh\n" + patched
    with open(dst_path, "w", encoding="utf-8") as f:
        f.write(patched)
    os.chmod(dst_path, 0o700)
    return True


def write_launch(body):
    with open(launch_path, "w", encoding="utf-8") as f:
        f.write(
            "#!/bin/sh\n"
            'export DEBUGINFOD_URLS=""\n'
            "export PWNDBG_NO_AUTOUPDATE=1\n"
            f"{body}\n"
        )
    os.chmod(launch_path, 0o700)


# Dispatch based on argument shape passed by pwntools
if not args:
    sys.exit(1)

injected_argv = inject_argv(args)
if injected_argv is not None:
    write_launch("exec " + " ".join(shlex.quote(a) for a in injected_argv))
elif (
    len(args) == 3
    and os.path.basename(args[0]) in ("sh", "bash", "dash", "zsh")
    and args[1] == "-c"
):
    patched, _ = inject_shell_text(args[2])
    write_launch(f"exec {shlex.quote(args[0])} -c {shlex.quote(patched)}")
elif (
    len(args) == 2
    and os.path.basename(args[0]) in ("sh", "bash", "dash", "zsh", "python", "python3")
    and os.path.isfile(args[1])
):
    if patch_script_file(args[1], wrapped_path):
        write_launch(f"exec {shlex.quote(args[0])} {shlex.quote(wrapped_path)}")
    else:
        write_launch(f"exec {shlex.quote(args[0])} {shlex.quote(args[1])}")
elif len(args) == 1 and os.path.isfile(args[0]):
    if patch_script_file(args[0], wrapped_path):
        write_launch(f"exec {shlex.quote(wrapped_path)}")
    else:
        write_launch(f"exec {shlex.quote(args[0])}")
elif len(args) == 1:
    patched, _ = inject_shell_text(args[0])
    write_launch(patched)
else:
    write_launch("exec " + " ".join(shlex.quote(a) for a in args))
PYEOF
    echo "$launch"
    return 0
  fi

  # Minimal bash fallback if python3 is unavailable
  local run="$*" first rest
  first="${run%% *}"; rest="${run#"$first"}"
  if [[ "$(basename -- "$first")" == *gdb* ]]; then
    run="$first -ix $(printf '%q' "$PRE_PROFILE") -x $(printf '%q' "$PROFILE")$rest"
  fi
  cat > "$launch" <<EOF
#!/bin/sh
export DEBUGINFOD_URLS=""
export PWNDBG_NO_AUTOUPDATE=1
$run
EOF
  chmod 700 "$launch"
  echo "$launch"
}

# pwntools hook: context.terminal = ['/abs/path/pwndbg.sh', 'term']
# Spawns the fixed gdb window with pre.gdb + agent.gdb injected, then STAYS ALIVE
# while the gdb pane (and caller) run so pwntools' wait_for_debugger(pid, gdb_pid)
# never falsely aborts with "debugger exited!".
cmd_term() {
  mkdir -p "$SOCKET_DIR" "$STATE_DIR"
  local parent_pid=$PPID
  local launch_script
  launch_script="$(build_term_launch "$@")" || die "failed to prepare term launch script"
  spawn_gdb_window "exec $(printf '%q' "$launch_script")" || return $?
  printf '%s' "pwntools-term:$*" > "$STATE_DIR/start_args"
  local pane_id
  pane_id="$(gdb_pane_id)"
  [[ -n "$pane_id" && "$pane_id" != none ]] || exit 1

  # Detach stdio so callers capturing stdout/stderr never hang waiting for EOF.
  exec </dev/null >/dev/null 2>&1
  trap 'exit 0' TERM INT HUP
  while :; do
    kill -0 "$parent_pid" 2>/dev/null || break
    local cur_id dead
    cur_id="$(t display-message -p -t "$pane_id" '#{pane_id}' 2>/dev/null || true)"
    dead="$(t display-message -p -t "$pane_id" '#{pane_dead}' 2>/dev/null || echo 1)"
    [[ "$cur_id" != "$pane_id" || "$dead" == "1" ]] && break
    sleep 0.2 &
    wait $! 2>/dev/null || break
  done
  exit 0
}

cmd_stop() {
  have_session || { echo "no session"; return 0; }
  local debugger io
  debugger=$(created_pane gdb "$GDB_WINDOW") || debugger=""
  io=$(created_pane io "$IO_WINDOW") || io=""
  if [[ -z "$debugger" && -z "$io" ]]; then
    echo "[pwndbg.sh] session $SESSION has no matching driver panes. Preserved."
    return 0
  fi
  if [[ -n "$debugger" ]]; then
    TARGET="$debugger"
    if [[ "$(state)" == running ]]; then
      t send-keys -t "$debugger" C-c
      sleep 0.3
    fi
    if [[ "$(state)" == prompt ]]; then
      t send-keys -t "$debugger" -l -- quit \; send-keys -t "$debugger" Enter
      sleep 0.5
      if [[ "$(state)" == confirm ]]; then
        t send-keys -t "$debugger" y Enter
        sleep 0.3
      fi
    fi
    if created_pane gdb "$GDB_WINDOW" >/dev/null; then
      t kill-pane -t "$debugger" || return 1
    fi
  fi
  if [[ -n "$io" ]] && created_pane io "$IO_WINDOW" >/dev/null; then
    t kill-pane -t "$io" || return 1
  fi
  rm -f -- "$STATE_DIR"/{gdb.pane,io.pane,mark,last.out,start_args,gdb_pane_before_io,batch.gdb,term-launch.sh,term-wrapped,term-wrapped-inner}
  rmdir -- "$STATE_DIR" 2>/dev/null || true
  echo "[pwndbg.sh] closed driver panes in $SESSION"
}

# io window: plain shell where a pwntools driver script / python REPL runs.
cmd_io() {
  local w=1
  if [[ "${1:-}" == -w ]]; then w="$2"; shift 2; fi
  ensure_session || return 1
  # remember which gdb pane exists now, so `wait-gdb` can detect a new one
  if have_window; then gdb_pane_id; else echo none; fi > "$STATE_DIR/gdb_pane_before_io"
  t send-keys -t "$IO_TARGET" -l -- "$*" \; send-keys -t "$IO_TARGET" Enter || return 1
  sleep "$w"
  cmd_io_tail 20
}

# Wait until pwntools has spawned a NEW gdb window (via `term`), then wait for its prompt
# and verify attach/connect succeeded.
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
      echo "[pwndbg.sh] no new gdb window after ${TIMEOUT}s. Check the io window ($0 io-tail) — did the script call gdb.attach/gdb.debug with context.terminal set?"
      return 5
    fi
    sleep 0.3
  done
  echo "$cur" > "$STATE_DIR/gdb_pane_before_io"
  wait_prompt; local rc=$?
  report "$rc" startup
  rc=$?
  if has_attach_error "$LAST_RAW"; then
    echo "[pwndbg.sh] GDB attach/connect FAILED (see error above)." >&2
    return 7
  fi
  if [[ $rc -eq 0 && "$LAST_RAW" != *"[agent.gdb] profile loaded"* ]]; then
    echo "[pwndbg.sh] warning: agent.gdb was not auto-loaded; run: $0 cmd \"source $PROFILE\" (or set context.gdb_binary to scripts/pwndbg-gdb)" >&2
  fi
  return "$rc"
}

cmd_io_tail() {
  use_io_pane
  t capture-pane -p -J -t "$IO_TARGET" -S "-${1:-40}" | trim_trailing_blanks | tail -n "${1:-40}"
}

usage() { sed -n '2,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; cat <<EOF

Options for cmd/batch/wait/int/input/wait-gdb:
  -T <sec>    prompt timeout (default $TIMEOUT)
  -n <lines>  max printed lines (default $MAXLINES; 0 = unlimited)
Wait/Input options:
  -e <regex>  return RC=0 as soon as new inferior output matches <regex> (wait / input)
  -W          no-wait: 0.2s settle, return RC=0 while inferior stays running (input only)
Env: PWNDBG_SESSION=$SESSION PWNDBG_SOCKET=${SOCKET:-(default server)} PWNDBG_PROFILE=$PROFILE PWNDBG_LOCK_TIMEOUT=$LOCK_TIMEOUT
Exit codes:
  0 prompt back (ok) | 2 still running | 3 pager | 4 confirm | 5 dead/missing
  6 wrong state (refused) | 7 gdb command or attach error | 8 lock timeout
EOF
}

sub="${1:-help}"; shift || true
case "$sub" in
  start)      acquire_lock "$GDB_LOCK"; cmd_start "$@" ;;
  cmd|c)      acquire_lock "$GDB_LOCK"; cmd_cmd "$@" ;;
  batch)      acquire_lock "$GDB_LOCK"; cmd_batch "$@" ;;
  wait)       acquire_lock "$GDB_LOCK"; cmd_wait "$@" ;;
  int)        cmd_int "$@" ;;
  input)      acquire_lock "$GDB_LOCK"; cmd_input "$@" ;;
  keys)       acquire_lock "$GDB_LOCK"; cmd_keys "$@" ;;
  status)     state ;;
  tail)       cmd_tail "$@" ;;
  last)       cmd_last "$@" ;;
  term)       cmd_term "$@" ;;
  io)         acquire_lock "$IO_LOCK"; cmd_io "$@" ;;
  io-keys)    acquire_lock "$IO_LOCK"; use_io_pane; t send-keys -t "$IO_TARGET" "$@"; sleep 0.5; cmd_io_tail 20 ;;
  io-tail)    cmd_io_tail "$@" ;;
  wait-gdb)   acquire_lock "$GDB_LOCK"; cmd_wait_gdb "$@" ;;
  attach-cmd) cmd_attach_cmd ;;
  stop)       acquire_lock "$GDB_LOCK"; cmd_stop ;;
  help|-h|--help) usage ;;
  *) die "unknown subcommand: $sub (try help)" ;;
esac
