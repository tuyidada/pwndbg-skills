#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../scripts" && pwd -P)"
shared="$script_dir/shared-session.sh"
wait_for_text="$script_dir/wait-for-text.sh"
find_sessions="$script_dir/find-sessions.sh"
tmux_bin="$(command -v tmux)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/shared-session-test.XXXXXX")"
socket="$test_root/tmux.sock"
tmux_tmpdir="$test_root/tmux-tmp"
mkdir -m 700 -p "$tmux_tmpdir"
export TMUX_TMPDIR="$tmux_tmpdir"
export CLAUDE_TMUX_LOCK_DIR="$test_root/locks"
server_started=false
default_server_started=false

cleanup() {
  if [[ "$server_started" == true ]]; then
    "$tmux_bin" -S "$socket" kill-server >/dev/null 2>&1 || true
  fi
  if [[ "$default_server_started" == true ]]; then
    "$tmux_bin" -L default kill-server >/dev/null 2>&1 || true
  fi
  rm -rf "$test_root"
}
trap cleanup EXIT

fail() {
  echo "shared-session test: $*" >&2
  exit 1
}

assert_contains() {
  local actual="$1"
  local expected="$2"
  [[ "$actual" == *"$expected"* ]] || fail "expected output to contain '$expected', got: $actual"
}

expect_exit() {
  local expected="$1"
  shift
  local actual=0
  "$@" || actual=$?
  [[ "$actual" == "$expected" ]] || fail "expected exit $expected, got $actual from: $*"
}

bash -n "$shared"
bash -n "$wait_for_text"
bash -n "$find_sessions"

"$tmux_bin" -f /dev/null -S "$socket" new-session -d -s unmanaged sleep 300
server_started=true

created="$(bash "$shared" -S "$socket" new managed)"
assert_contains "$created" "controller=ai"
assert_contains "$created" "generation=1"

status="$(bash "$shared" -S "$socket" status)"
assert_contains "$status" "managed:0.0"
[[ "$status" != *"unmanaged:0.0"* ]] || fail "status listed an unmanaged pane"

created_at="$("$tmux_bin" -S "$socket" display-message -p -t '=unmanaged:' '#{t:session_created}')"
[[ -n "$created_at" ]] || fail "missing session creation time"
listing="$(bash "$find_sessions" -S "$socket" -q UNMAN)"
assert_contains "$listing" "unmanaged (detached, started $created_at)"
[[ "$listing" != *" - managed "* ]] || fail "session filter returned an unrelated session"
for query in 'man.ged' '0'; do
  listing="$(bash "$find_sessions" -S "$socket" -q "$query")"
  assert_contains "$listing" "No sessions found"
done

"$tmux_bin" -S "$socket" new-window -d -t managed -n adopted sleep 300
adopted="$(bash "$shared" -S "$socket" adopt -t managed:1.0)"
attach="$(bash "$shared" -S "$socket" attach -t managed:1.0)"
assert_contains "$adopted" "human_attach_read_write=tmux"
attach_target="managed:1.0"
assert_contains "$adopted" "attach -t '$attach_target'"
assert_contains "$attach" "attach -t '$attach_target'"

ai_target="managed:0.0"
bash "$shared" -S "$socket" send -t "$ai_target" --expect-generation 1 -- 'echo SHARED_WAIT_MATCH'
bash "$wait_for_text" -S "$socket" -t "$ai_target" -p '^SHARED_WAIT_MATCH[[:space:]]*$' -T 3
timeout_output="$test_root/timeout.out"
timeout_error="$test_root/timeout.err"
expect_exit 1 bash "$wait_for_text" -S "$socket" -t "$ai_target" -p NEVER_MATCH -T 1 \
  >"$timeout_output" 2>"$timeout_error"
if grep -q 'shared-session-state=' "$timeout_error"; then
  fail "wait timeout exposed its internal control marker"
fi

bash "$shared" -S "$socket" to-human -t "$ai_target" --expect-generation 1 >/dev/null
expect_exit 3 bash "$shared" -S "$socket" snapshot -t "$ai_target" --expect-generation 2
expect_exit 3 bash "$wait_for_text" -S "$socket" -t "$ai_target" -p NEVER_MATCH -T 1

tmux_env="$("$tmux_bin" -S "$socket" display-message -p '#{socket_path},#{pid},#{session_id}')"
export TMUX="$tmux_env"
expect_exit 3 bash "$wait_for_text" -t "$ai_target" -p NEVER_MATCH -T 1
unset TMUX

bash "$shared" -S "$socket" to-ai -t "$ai_target" --expect-generation 2 >/dev/null
expect_exit 3 bash "$shared" -S "$socket" send -t "$ai_target" --expect-generation 1 -- 'echo STALE_TURN'
snapshot="$(bash "$shared" -S "$socket" snapshot -t "$ai_target" --expect-generation 3 -n 5)"
assert_contains "$snapshot" "SHARED_WAIT_MATCH"
[[ "$snapshot" != *"STALE_TURN"* ]] || fail "a stale turn wrote to the pane"

"$tmux_bin" -f /dev/null -L default new-session -d -s default-only sleep 300
default_server_started=true
"$tmux_bin" -S "$socket" new-session -d -s private-only sleep 300
"$tmux_bin" -L default send-keys -t default-only:0.0 -l -- 'echo DEFAULT_SERVER_SENTINEL'
"$tmux_bin" -L default send-keys -t default-only:0.0 Enter
"$tmux_bin" -S "$socket" send-keys -t private-only:0.0 -l -- 'echo PRIVATE_SERVER_SENTINEL'
"$tmux_bin" -S "$socket" send-keys -t private-only:0.0 Enter
tmux_env="$("$tmux_bin" -S "$socket" display-message -p '#{socket_path},#{pid},#{session_id}')"
export TMUX="$tmux_env"
expect_exit 0 bash "$wait_for_text" -t private-only:0.0 -p PRIVATE_SERVER_SENTINEL -T 2
expect_exit 3 bash "$wait_for_text" -t default-only:0.0 -p DEFAULT_SERVER_SENTINEL -T 1
unset TMUX
"$tmux_bin" -L default kill-server
default_server_started=false

"$tmux_bin" -S "$socket" new-session -d -s pending sleep 300
wait_output="$test_root/wait.out"
wait_error="$test_root/wait.err"
bash "$wait_for_text" -S "$socket" -t pending:0.0 -p NEVER_MATCH -T 4 -i 0.05 \
  >"$wait_output" 2>"$wait_error" &
wait_pid=$!
sleep 0.25
bash "$shared" -S "$socket" adopt -t pending:0.0 >/dev/null
"$tmux_bin" -S "$socket" send-keys -t pending:0.0 -l -- 'echo HUMAN_ONLY_SENTINEL'
"$tmux_bin" -S "$socket" send-keys -t pending:0.0 Enter
wait_rc=0
wait "$wait_pid" || wait_rc=$?
[[ "$wait_rc" == 3 ]] || fail "wait did not stop after an unmanaged pane was adopted (exit $wait_rc)"
if grep -q HUMAN_ONLY_SENTINEL "$wait_error"; then
  fail "wait captured output after the pane was adopted for human control"
fi

long_socket="/tmp/"
for (( index=0; index<115; index++ )); do
  long_socket+="x"
done
long_socket+="/socket"
darwin_bin="$test_root/darwin-bin"
mkdir -m 700 -p "$darwin_bin"
cat >"$darwin_bin/uname" <<'EOF'
#!/usr/bin/env bash
echo Darwin
EOF
chmod +x "$darwin_bin/uname"
long_socket_output="$(PATH="$darwin_bin:$PATH" bash "$shared" -S "$long_socket" new too-long 2>&1 || true)"
assert_contains "$long_socket_output" "socket path exceeds 103 bytes"

no_flock_bin="$test_root/no-flock-bin"
mkdir -m 700 -p "$no_flock_bin"
fallback_root="$test_root/lock-root"
mkdir -m 700 -p "$fallback_root"
for tool in tmux bash mkdir chmod rmdir cksum awk date sleep tr wc sed uname dirname pwd env grep; do
  tool_path="$(command -v "$tool")"
  if [[ "$tool" != bash ]]; then
    ln -s "$tool_path" "$no_flock_bin/$tool"
  fi
done
pane_id="$("$tmux_bin" -S "$socket" display-message -p -t "$ai_target" '#{pane_id}')"
lock_key="$(printf '%s\0%s' "path:$socket" "$pane_id" | cksum | awk '{print $1 "-" $2}')"
lock_dir="$fallback_root/${lock_key}.lock.d"
expect_exit 0 env PATH="$no_flock_bin" CLAUDE_TMUX_LOCK_DIR="$fallback_root" \
  /bin/bash "$shared" -S "$socket" check -t "$ai_target"
[[ ! -e "$lock_dir" ]] || fail "mkdir lock fallback left its lock directory after releasing it"
mkdir "$lock_dir"
expect_exit 4 env PATH="$no_flock_bin" CLAUDE_TMUX_LOCK_DIR="$fallback_root" CLAUDE_TMUX_LOCK_TIMEOUT=0 \
  /bin/bash "$shared" -S "$socket" check -t "$ai_target"
rmdir "$lock_dir"

echo "shared-session tests passed"
