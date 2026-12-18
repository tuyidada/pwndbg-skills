#!/usr/bin/env bash
set -euo pipefail

scripts="$(cd "$(dirname "${BASH_SOURCE[0]}")/../scripts" && pwd -P)"
wait_for_text="$scripts/wait-for-text.sh"
find_sessions="$scripts/find-sessions.sh"
test_root=$(mktemp -d "${TMPDIR:-/tmp}/tmux-sessions.XXXXXXXX")
export TMUX_TMPDIR="$test_root"
unset TMUX TMUX_PANE
socket="$test_root/clients.sock"

cleanup() {
  tmux -S "$socket" kill-server 2>/dev/null || true
  tmux -L default kill-server 2>/dev/null || true
  rm -rf -- "$test_root"
}
trap cleanup EXIT

fail() {
  echo "tmux test: $*" >&2
  exit 1
}

expect_exit() {
  local expected="$1" actual=0
  shift
  "$@" || actual=$?
  [[ "$actual" == "$expected" ]] || fail "expected exit $expected, got $actual from: $*"
}

attach_client() {
  tmux -f /dev/null -S "$socket" new-session -d -s "$1" \
    env -u TMUX -u TMUX_PANE tmux -L default attach -t '=work'
  bash "$wait_for_text" -S "$socket" -t "=$1:" -F -p 'SHELL_READY' -T 5
}

type_line() {
  tmux -S "$socket" send-keys -t "=$1:" -l -- "$2" \; send-keys -t "=$1:" Enter
}

pane=$(tmux -f /dev/null -L default new-session -d -P -F '#{pane_id}' \
  -s work env PS1='SHELL_READY ' bash --noprofile --norc -i)
tmux new-session -d -s workshop -n gdb-old sleep 60
created=$(tmux display-message -p -t '=workshop:' '#{t:session_created}')
listing=$(bash "$find_sessions" -q WoRkShOp)
[[ "$listing" == *"workshop (detached, started $created)"* ]] || fail "missing workshop"
[[ "$listing" != *' - work '* ]] || fail "unexpected session in filter"
listing=$(bash "$find_sessions" -q 'wo.k')
[[ "$listing" == *'No sessions found'* ]] || fail "query should match literal text"

attach_client first
attach_client second
[[ "$(tmux display-message -p -t "$pane" '#{session_attached}')" == 2 ]] || fail "both clients should be attached"
type_line first 'shared_value=37'
bash "$wait_for_text" -L default -t "$pane" -F -p 'shared_value=37' -T 3
type_line second 'echo "sum=$((shared_value + 5))"'
bash "$wait_for_text" -t "$pane" -p '^sum=42[[:space:]]*$' -T 3

client_env=$(tmux -S "$socket" display-message -p -t '=first:' '#{socket_path},#{pid},#{session_id}')
TMUX="$client_env" bash "$wait_for_text" -t '=first:' -F -p 'sum=42' -T 3
TMUX="$client_env" bash "$wait_for_text" -L default -t "$pane" -F -p 'sum=42' -T 3
expect_exit 3 bash "$wait_for_text" -S "$socket" -t '=work:' -p missing -T 1 2>"$test_root/missing"
expect_exit 1 bash "$wait_for_text" -t "$pane" -p missing -T 0 2>"$test_root/timeout"
grep -Fq 'sum=42' "$test_root/timeout" || fail "timeout should include recent output"

for client in first second; do
  tmux -S "$socket" send-keys -t "=$client:" C-b d
done
for attempt in {1..50}; do
  [[ "$(tmux display-message -p -t "$pane" '#{session_attached}')" == 0 ]] && break
  sleep 0.05
done
[[ "$(tmux display-message -p -t "$pane" '#{session_attached}')" == 0 ]] || fail "clients failed to detach"
attach_client returning
type_line returning 'echo "resumed=$shared_value"'
bash "$wait_for_text" -t "$pane" -p '^resumed=37[[:space:]]*$' -T 3

driver="$scripts/../../pwndbg/scripts/pwndbg.sh"
if [[ -f "$driver" ]] && command -v gdb >/dev/null; then
  export CLAUDE_TMUX_SOCKET_DIR="$test_root/state"
  export PWNDBG_SESSION=work
  export PWNDBG_WINDOW=gdb
  export PWNDBG_GDB=gdb
  unset PWNDBG_STATE_DIR PWNDBG_SOCKET PWNDBG_PROMPT_RE
  export PWNDBG_PROFILE="$test_root/empty.gdb"
  export PWNDBG_PRE_PROFILE="$PWNDBG_PROFILE"
  touch "$PWNDBG_PROFILE"
  [[ "$(bash "$driver" attach-cmd)" == 'tmux attach -t =work' ]] || fail "unexpected attach command"
  bash "$driver" start -nx
  [[ "$(bash "$driver" status)" == prompt ]] || fail "missing debugger prompt"
  tmux -S "$socket" new-session -d -s work -n gdb sleep 60
  [[ "$(PWNDBG_SOCKET="$socket" bash "$driver" status)" == none ]] || fail "wrong custom server"
  [[ "$(TMUX="$client_env" bash "$driver" status)" == prompt ]] || fail "wrong default server"
  PWNDBG_SOCKET="$socket" bash "$driver" stop
  tmux -S "$socket" has-session -t '=work:=gdb' || fail "custom session lost"
  [[ "$(bash "$driver" status)" == prompt ]] || fail "same-name session lost"
  extra=$(tmux split-window -P -F '#{pane_id}' -t '=work:=gdb' sleep 60)
  [[ "$(bash "$driver" status)" == prompt ]] || fail "focus change lost the debugger"
  expect_exit 6 bash "$driver" start -f -nx
  bash "$driver" stop
  tmux has-session -t "$pane" || fail "original shell was closed"
  tmux has-session -t "$extra" || fail "extra pane was closed"
  [[ "$(bash "$driver" status)" == none ]] || fail "sibling pane mistaken for debugger"

  export PWNDBG_SESSION=workshop
  original=$(tmux new-window -d -P -F '#{pane_id}' -t '=workshop:' -n gdb gdb -nx -q)
  bash "$wait_for_text" -t "$original" -F -p '(gdb)' -T 5
  [[ "$(bash "$driver" status)" == prompt ]] || fail "failed to recognize existing GDB"
  expect_exit 6 bash "$driver" start -f -nx
  bash "$driver" stop
  tmux has-session -t "$original" || fail "user's debugger was closed"
else
  echo "Skipped debugger checks (pwndbg skill or gdb unavailable)"
fi
echo "tmux session tests passed"
