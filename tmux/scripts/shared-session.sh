#!/usr/bin/env bash
set -euo pipefail
umask 077

usage() {
  cat <<'USAGE'
Usage: shared-session.sh (-S socket-path|-L socket-name) COMMAND [options]

Manage one tmux pane shared between a human and an AI. State is stored on the
pane, so it follows the live TTY and disappears when the pane closes.

Commands:
  new SESSION [--owner ai|human] [--command CMD] [--note TEXT]
      Create a detached session on the selected server and mark pane 0.0 shared.

  adopt -t TARGET [--owner human|ai] [--note TEXT]
      Mark an existing pane shared. Default owner is human.

  status [-t TARGET]
      Show control state and client counts (never pane contents).

  attach -t TARGET [--read-only|--read-write]
      Print the human attach command. Default is read-only while AI owns the
      pane and read-write while the human owns it.

  to-human -t TARGET [--note TEXT] [--expect-generation N]
      Make the human the controller. AI send/read operations are then refused.
      A human may also run this from another shell to preempt the AI.

  to-ai -t TARGET [--note TEXT] [--expect-generation N] [--clear-history]
      Return control to AI after the human is done. Refused while any
      read-write client is attached to the session.

  send -t TARGET [--expect-generation N] -- TEXT
      AI-only guarded literal input: send TEXT and Enter.

  keys -t TARGET [--expect-generation N] -- KEY [KEY...]
      AI-only guarded special keys, for example: C-c Enter.

  read -t TARGET [--expect-generation N]
      AI-only incremental output for line-oriented streams since the saved mark,
      then advance the mark. Use snapshot for full-screen TUIs or screen clears.

  snapshot -t TARGET [-n LINES] [--expect-generation N]
      AI-only current viewport/history snapshot without moving the mark.

  wait-snapshot -t TARGET [-n LINES] [--expect-generation N] [--expect-unmanaged]
      Check control and capture output atomically for wait-for-text.sh.

  check -t TARGET [--expect-generation N]
      Script-facing guard. Prints "unmanaged" or "ready generation=N" (exit 0);
      prints "blocked ..." and exits 3 on human control, a read-write client,
      a changed generation, or a dead pane.

Global options:
  -S, --socket-path PATH   tmux socket path (required unless -L is used)
  -L, --socket NAME        tmux socket name (required unless -S is used)
  -h, --help               show this help

Exit codes: 0 ok, 1 usage/error, 2 pane/server missing, 3 control conflict,
4 state lock timeout.
USAGE
}

die() {
  local message="$1"
  local code="${2:-1}"
  echo "shared-session.sh: $message" >&2
  exit "$code"
}

DEFAULT_SOCKET_DIR="${CLAUDE_TMUX_SOCKET_DIR:-${TMPDIR:-/tmp}/claude-tmux-sockets}"
LOCK_ROOT="${CLAUDE_TMUX_LOCK_DIR:-$DEFAULT_SOCKET_DIR/.locks}"
LOCK_TIMEOUT="${CLAUDE_TMUX_LOCK_TIMEOUT:-10}"
SOCKET_PATH=""
SOCKET_NAME=""
SOCKET_MODE=""
TMUX_OPTS=()
LOCK_FILE=""
LOCK_DIR_CREATED=""

cleanup_lock() {
  if [[ -n "$LOCK_DIR_CREATED" ]]; then
    rmdir "$LOCK_DIR_CREATED" 2>/dev/null || true
  fi
}
trap cleanup_lock EXIT

while [[ $# -gt 0 ]]; do
  case "$1" in
    -S|--socket-path)
      [[ $# -ge 2 ]] || die "option $1 requires a value"
      SOCKET_PATH="$2"
      shift 2
      ;;
    -L|--socket)
      [[ $# -ge 2 ]] || die "option $1 requires a value"
      SOCKET_NAME="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      die "unknown global option: $1"
      ;;
    *)
      break
      ;;
  esac
done

[[ $# -gt 0 ]] || {
  usage >&2
  exit 1
}

COMMAND="$1"
shift

if [[ -n "$SOCKET_NAME" && -n "$SOCKET_PATH" ]]; then
  die "use either -S or -L, not both"
fi
if [[ -z "$SOCKET_NAME" && -z "$SOCKET_PATH" ]]; then
  die "-S socket-path or -L socket-name is required"
fi
if [[ -n "$SOCKET_PATH" ]]; then
  SOCKET_PATH_BYTES="$(printf '%s' "$SOCKET_PATH" | wc -c | tr -d '[:space:]')"
  if (( SOCKET_PATH_BYTES > 103 )) && [[ "$(uname -s)" == Darwin ]]; then
    die "socket path exceeds 103 bytes (${SOCKET_PATH_BYTES}); use a shorter CLAUDE_TMUX_SOCKET_DIR or a shorter -S path"
  fi
fi
if ! command -v tmux >/dev/null 2>&1; then
  die "tmux not found in PATH"
fi

if [[ -n "$SOCKET_NAME" ]]; then
  TMUX_OPTS=(-L "$SOCKET_NAME")
  SOCKET_MODE="name"
  SOCKET_IDENTITY="name:$SOCKET_NAME"
else
  TMUX_OPTS=(-S "$SOCKET_PATH")
  SOCKET_MODE="path"
  SOCKET_IDENTITY="path:$SOCKET_PATH"
fi

t() {
  tmux "${TMUX_OPTS[@]}" "$@" 9>&-
}

shell_quote() {
  local input="${1-}"
  local output=""
  local char
  local i
  LC_ALL=C
  for (( i=0; i<${#input}; i++ )); do
    char="${input:i:1}"
    if [[ "$char" == "'" ]]; then
      output+="'\\''"
    else
      output+="$char"
    fi
  done
  printf "'%s'" "$output"
}

tmux_cli_prefix() {
  if [[ "$SOCKET_MODE" == "name" ]]; then
    printf 'tmux -L %s' "$(shell_quote "$SOCKET_NAME")"
  else
    printf 'tmux -S %s' "$(shell_quote "$SOCKET_PATH")"
  fi
}

sanitize_note() {
  local value="${1-}"
  value="${value//$'\r'/ }"
  value="${value//$'\n'/ }"
  value="${value//$'\t'/ }"
  value="$(printf '%s' "$value" | LC_ALL=C tr -d '\000-\037\177')"
  value="$(printf '%s' "$value" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  local bytes
  bytes="$(printf '%s' "$value" | wc -c | tr -d '[:space:]')"
  if (( bytes > 400 )); then
    die "note is too long (max 400 bytes)"
  fi
  printf '%s' "$value"
}

require_option_value() {
  local option="$1"
  local count="$2"
  if (( count < 2 )); then
    die "option $option requires a value"
  fi
}

validate_generation() {
  local value="$1"
  if [[ -n "$value" && ! "$value" =~ ^[0-9]+$ ]]; then
    die "generation must be a non-negative integer"
  fi
}

resolve_pane() {
  local target="$1"
  local format
  local info
  [[ -n "$target" ]] || die "target is required"
  format=$'#{session_name}\t#{window_index}\t#{pane_index}\t#{pane_id}\t#{pane_dead}\t#{pane_current_command}\t#{history_size}\t#{cursor_y}\t#{version}'
  if ! info="$(t display-message -p -t "$target" "$format" 2>/dev/null)"; then
    die "tmux target not found or server unavailable: $target" 2
  fi
  IFS=$'\t' read -r SESSION_NAME WINDOW_INDEX PANE_INDEX PANE_ID PANE_DEAD PANE_CMD HIST_SIZE CURSOR_Y SERVER_VERSION <<< "$info"
  [[ -n "${PANE_ID:-}" ]] || die "could not resolve tmux target: $target" 2
  TARGET_DISPLAY="${SESSION_NAME}:${WINDOW_INDEX}.${PANE_INDEX}"
}

tmux_version_supported() {
  local version="${1-}"
  local major
  local minor
  local suffix

  [[ "$version" =~ ^([0-9]+)\.([0-9]+)([a-z]*)$ ]] || return 1
  major="${BASH_REMATCH[1]}"
  minor="${BASH_REMATCH[2]}"
  suffix="${BASH_REMATCH[3]}"
  if (( major > 3 || (major == 3 && minor > 0) )); then
    return 0
  fi
  if (( major < 3 )); then
    return 1
  fi
  [[ "$minor" == 0 && "$suffix" =~ ^[a-z]+$ ]]
}

require_supported_tmux() {
  if ! tmux_version_supported "$SERVER_VERSION"; then
    die "shared sessions require tmux 3.0a or newer (server reports '${SERVER_VERSION:-unknown}')"
  fi
}

get_pane_option() {
  t show-options -p -v -t "$PANE_ID" "$1" 2>/dev/null || true
}

set_pane_option() {
  t set-option -p -q -t "$PANE_ID" "$1" "$2" || die "could not update pane state"
}

read_state() {
  OWNER="$(get_pane_option @agent_ctl_owner)"
  if [[ -n "$OWNER" ]]; then
    require_supported_tmux
  fi
  GEN="$(get_pane_option @agent_ctl_generation)"
  NOTE="$(get_pane_option @agent_ctl_note)"
  UPDATED="$(get_pane_option @agent_ctl_updated)"
  MARK="$(get_pane_option @agent_ctl_mark)"
  [[ "$GEN" =~ ^[0-9]+$ ]] || GEN=0
  [[ "$MARK" =~ ^[0-9]+$ ]] || MARK=0
}

current_cursor_abs() {
  local format
  local h
  local y
  format=$'#{history_size}\t#{cursor_y}'
  if ! IFS=$'\t' read -r h y < <(t display-message -p -t "$PANE_ID" "$format" 2>/dev/null); then
    die "could not read pane cursor" 2
  fi
  [[ "$h" =~ ^[0-9]+$ && "$y" =~ ^[0-9]+$ ]] || die "could not parse pane cursor" 2
  printf '%s' "$((h + y))"
}

attached_counts() {
  RW_CLIENTS=0
  RO_CLIENTS=0
  local format
  local session
  local readonly
  local client_name
  format=$'#{session_name}\t#{client_readonly}\t#{client_name}'
  while IFS=$'\t' read -r session readonly client_name; do
    [[ -n "$session" ]] || continue
    if [[ "$session" == "$SESSION_NAME" ]]; then
      if [[ "$readonly" == "1" ]]; then
        RO_CLIENTS=$((RO_CLIENTS + 1))
      else
        RW_CLIENTS=$((RW_CLIENTS + 1))
      fi
    fi
  done < <(t list-clients -F "$format" 2>/dev/null || true)
}

refresh_status() {
  read_state
  attached_counts
  STATUS_REASON=""
  if [[ -z "$OWNER" ]]; then
    CONTROL_STATUS="unmanaged"
    return 0
  fi
  if [[ "$PANE_DEAD" == "1" ]]; then
    CONTROL_STATUS="blocked"
    STATUS_REASON="pane_dead"
    return 0
  fi
  if (( GEN <= 0 )); then
    CONTROL_STATUS="blocked"
    STATUS_REASON="invalid_generation"
    return 0
  fi
  if [[ "$OWNER" == "human" ]]; then
    CONTROL_STATUS="blocked"
    STATUS_REASON="human_control"
    return 0
  fi
  if [[ "$OWNER" != "ai" ]]; then
    CONTROL_STATUS="blocked"
    STATUS_REASON="unknown_owner"
    return 0
  fi
  if (( RW_CLIENTS > 0 )); then
    CONTROL_STATUS="blocked"
    STATUS_REASON="rw_client_attached"
    return 0
  fi
  CONTROL_STATUS="ready"
}

acquire_pane_lock() {
  mkdir -p "$LOCK_ROOT" 9>&-
  chmod 700 "$LOCK_ROOT" 2>/dev/null || true
  local key
  key="$(printf '%s\0%s' "$SOCKET_IDENTITY" "$PANE_ID" | cksum | awk '{print $1 "-" $2}')"
  LOCK_FILE="$LOCK_ROOT/${key}.lock"

  if command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK_FILE"
    if ! flock -w "$LOCK_TIMEOUT" 9; then
      die "state lock timeout (${LOCK_TIMEOUT}s) on $LOCK_FILE" 4
    fi
  else
    local lockdir="${LOCK_FILE}.d"
    local deadline
    deadline=$(( $(date +%s) + LOCK_TIMEOUT ))
    while ! mkdir "$lockdir" 2>/dev/null; do
      if (( $(date +%s) >= deadline )); then
        die "state lock timeout (${LOCK_TIMEOUT}s) on $lockdir; if this lock is stale, confirm no shared-session command is active for this pane, then remove the empty lock directory with rmdir" 4
      fi
      sleep 0.1
    done
    LOCK_DIR_CREATED="$lockdir"
  fi
}

guard_ai() {
  local expected_generation="${1-}"
  validate_generation "$expected_generation"
  refresh_status
  if [[ "$CONTROL_STATUS" == "unmanaged" ]]; then
    die "pane is not a managed shared session; run adopt first" 3
  fi
  if [[ "$CONTROL_STATUS" != "ready" ]]; then
    die "AI control blocked (${STATUS_REASON}, owner=${OWNER}, generation=${GEN}, rw_clients=${RW_CLIENTS})" 3
  fi
  if [[ -n "$expected_generation" && "$expected_generation" != "$GEN" ]]; then
    die "generation changed (expected=${expected_generation}, actual=${GEN}); re-read control state before acting" 3
  fi
}

attach_command() {
  local readonly_flag="${1-}"
  printf '%s attach%s -t %s' "$(tmux_cli_prefix)" "$readonly_flag" "$(shell_quote "$TARGET_DISPLAY")"
}

notify_pane() {
  local message="$1"
  message="${message//#/##}"
  t display-message -t "$PANE_ID" "$message" 2>/dev/null || true
}

print_state_summary() {
  printf 'target=%s\n' "$TARGET_DISPLAY"
  printf 'pane_id=%s\n' "$PANE_ID"
  printf 'controller=%s\n' "$OWNER"
  printf 'generation=%s\n' "$GEN"
  printf 'updated=%s\n' "$UPDATED"
  printf 'note=%s\n' "$NOTE"
  printf 'attached_read_only=%s\n' "$RO_CLIENTS"
  printf 'attached_read_write=%s\n' "$RW_CLIENTS"
  printf 'human_attach_read_only=%s\n' "$(attach_command ' -r')"
  printf 'human_attach_read_write=%s\n' "$(attach_command '')"
}

cmd_new() {
  local session=""
  local owner="ai"
  local init_command=""
  local note_input=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --owner)
        require_option_value "$1" "$#"
        owner="$2"
        shift 2
        ;;
      --command)
        require_option_value "$1" "$#"
        init_command="$2"
        shift 2
        ;;
      --note)
        require_option_value "$1" "$#"
        note_input="$2"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      --)
        shift
        if [[ $# -eq 0 || -n "$session" ]]; then
          die "provide exactly one session name"
        fi
        session="$1"
        shift
        if [[ $# -gt 0 ]]; then
          die "unexpected arguments after session name"
        fi
        ;;
      -*)
        die "unknown option for new: $1"
        ;;
      *)
        if [[ -n "$session" ]]; then
          die "provide exactly one session name"
        fi
        session="$1"
        shift
        ;;
    esac
  done

  [[ -n "$session" ]] || die "new requires a session name"
  [[ "$session" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || die "session name must match [A-Za-z0-9][A-Za-z0-9_-]*"
  [[ "$owner" == "ai" || "$owner" == "human" ]] || die "--owner must be ai or human"

  if [[ "$SOCKET_MODE" == "path" ]]; then
    mkdir -p "$(dirname "$SOCKET_PATH")" 9>&- || die "could not create socket directory" 2
  fi

  local new_args=(-d -s "$session" -n main -x 200 -y 50 -c "$PWD")
  if [[ -n "$init_command" ]]; then
    new_args+=(bash -lc "$init_command")
  fi
  if [[ "$SOCKET_MODE" == "path" ]]; then
    t -f /dev/null new-session "${new_args[@]}" \
      || die "could not create tmux session (it may already exist): $session" 2
  else
    t new-session "${new_args[@]}" \
      || die "could not create tmux session (it may already exist): $session" 2
  fi

  resolve_pane "${session}:0.0"
  if [[ "$PANE_DEAD" == "1" ]]; then
    die "new pane exited immediately; use a long-lived command or omit --command" 2
  fi
  if ! tmux_version_supported "$SERVER_VERSION"; then
    t kill-session -t "$session" >/dev/null 2>&1 || true
    die "shared sessions require tmux 3.0a or newer (server reports '${SERVER_VERSION:-unknown}'); removed the uninitialized session"
  fi

  acquire_pane_lock
  read_state
  if [[ -n "$OWNER" ]]; then
    die "new pane is unexpectedly already managed (owner=${OWNER})" 3
  fi

  local next_note
  local mark
  if [[ -n "$note_input" ]]; then
    next_note="$(sanitize_note "$note_input")"
  else
    next_note="control: $owner"
  fi
  mark="$(current_cursor_abs)"

  set_pane_option @agent_ctl_generation 1
  set_pane_option @agent_ctl_note "$next_note"
  set_pane_option @agent_ctl_updated "$(date +%s)"
  set_pane_option @agent_ctl_mark "$mark"
  set_pane_option @agent_ctl_owner "$owner"
  notify_pane "[control] ${owner} owns ${TARGET_DISPLAY}: ${next_note}"

  read_state
  attached_counts
  print_state_summary
}

cmd_adopt() {
  local target=""
  local owner="human"
  local note_input=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -t|--target)
        require_option_value "$1" "$#"
        target="$2"
        shift 2
        ;;
      --owner)
        require_option_value "$1" "$#"
        owner="$2"
        shift 2
        ;;
      --note)
        require_option_value "$1" "$#"
        note_input="$2"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "unknown option for adopt: $1"
        ;;
    esac
  done

  [[ -n "$target" ]] || die "adopt requires -t TARGET"
  [[ "$owner" == "ai" || "$owner" == "human" ]] || die "--owner must be ai or human"

  resolve_pane "$target"
  if ! tmux_version_supported "$SERVER_VERSION"; then
    die "shared sessions require tmux 3.0a or newer (server reports '${SERVER_VERSION:-unknown}')"
  fi
  acquire_pane_lock
  read_state
  if [[ -n "$OWNER" ]]; then
    die "pane is already managed (owner=${OWNER}, generation=${GEN})" 3
  fi
  if [[ "$owner" == "ai" ]]; then
    attached_counts
    if (( RW_CLIENTS > 0 )); then
      die "cannot adopt for AI while ${RW_CLIENTS} read-write client(s) are attached to ${SESSION_NAME}" 3
    fi
  fi

  local next_note
  local mark
  if [[ -n "$note_input" ]]; then
    next_note="$(sanitize_note "$note_input")"
  else
    next_note="adopted existing pane for $owner"
  fi
  mark="$(current_cursor_abs)"

  set_pane_option @agent_ctl_generation 1
  set_pane_option @agent_ctl_note "$next_note"
  set_pane_option @agent_ctl_updated "$(date +%s)"
  set_pane_option @agent_ctl_mark "$mark"
  set_pane_option @agent_ctl_owner "$owner"
  notify_pane "[control] ${owner} owns ${TARGET_DISPLAY}: ${next_note}"

  read_state
  attached_counts
  print_state_summary
}

cmd_status() {
  local target=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -t|--target)
        require_option_value "$1" "$#"
        target="$2"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "unknown option for status: $1"
        ;;
    esac
  done

  if [[ -n "$target" ]]; then
    resolve_pane "$target"
    read_state
    attached_counts
    if [[ -z "$OWNER" ]]; then
      printf 'target=%s\npane_id=%s\nmanaged=no\n' "$TARGET_DISPLAY" "$PANE_ID"
      return 0
    fi
    local ai_ready="no"
    if [[ "$OWNER" == "ai" && "$PANE_DEAD" != "1" && "$GEN" -gt 0 && "$RW_CLIENTS" -eq 0 ]]; then
      ai_ready="yes"
    fi
    printf 'target=%s\n' "$TARGET_DISPLAY"
    printf 'pane_id=%s\n' "$PANE_ID"
    printf 'managed=yes\n'
    printf 'controller=%s\n' "$OWNER"
    printf 'generation=%s\n' "$GEN"
    printf 'updated=%s\n' "$UPDATED"
    printf 'note=%s\n' "$NOTE"
    printf 'foreground=%s\n' "$PANE_CMD"
    printf 'pane_dead=%s\n' "$PANE_DEAD"
    printf 'attached_read_only=%s\n' "$RO_CLIENTS"
    printf 'attached_read_write=%s\n' "$RW_CLIENTS"
    printf 'ai_ready=%s\n' "$ai_ready"
    return 0
  fi

  local format
  local output
  local found=0
  local target_name
  local pane_id
  local owner
  local generation
  local updated
  local command_name
  local pane_dead
  local note
  format=$'#{version}\t#{?#{@agent_ctl_owner},#{@agent_ctl_owner},unmanaged}\t#{session_name}:#{window_index}.#{pane_index}\t#{pane_id}\t#{@agent_ctl_generation}\t#{@agent_ctl_updated}\t#{pane_current_command}\t#{pane_dead}\t#{@agent_ctl_note}'
  if ! output="$(t list-panes -a -F "$format" 2>/dev/null)"; then
    die "no tmux server found on selected socket" 2
  fi

  local server_version
  while IFS=$'\t' read -r server_version owner target_name pane_id generation updated command_name pane_dead note; do
    [[ "$owner" == ai || "$owner" == human ]] || continue
    SERVER_VERSION="$server_version"
    require_supported_tmux
    if (( found == 0 )); then
      printf 'TARGET\tPANE\tCONTROLLER\tGEN\tUPDATED\tCOMMAND\tDEAD\tNOTE\n'
      found=1
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$target_name" "$pane_id" "$owner" "$generation" "$updated" "$command_name" "$pane_dead" "$note"
  done <<< "$output"

  if (( found == 0 )); then
    echo "No managed shared panes on selected socket"
  fi
}

cmd_attach() {
  local target=""
  local explicit_readonly=false
  local explicit_readwrite=false
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -t|--target)
        require_option_value "$1" "$#"
        target="$2"
        shift 2
        ;;
      --read-only)
        explicit_readonly=true
        shift
        ;;
      --read-write)
        explicit_readwrite=true
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "unknown option for attach: $1"
        ;;
    esac
  done

  [[ -n "$target" ]] || die "attach requires -t TARGET"
  if [[ "$explicit_readonly" == true && "$explicit_readwrite" == true ]]; then
    die "use either --read-only or --read-write"
  fi

  resolve_pane "$target"
  read_state
  attached_counts
  if [[ -z "$OWNER" ]]; then
    die "pane is not a managed shared session; run adopt first" 3
  fi

  local use_readonly
  if [[ "$explicit_readonly" == true ]]; then
    use_readonly=true
  elif [[ "$explicit_readwrite" == true ]]; then
    use_readonly=false
  elif [[ "$OWNER" == "human" ]]; then
    use_readonly=false
  else
    use_readonly=true
  fi

  if [[ "$use_readonly" == false && "$OWNER" == "ai" ]]; then
    echo "shared-session.sh: warning: AI owns this pane; a write attach will cause AI guards to refuse operations until detached" >&2
  fi

  if [[ "$use_readonly" == true ]]; then
    attach_command ' -r'
    printf '\n'
  else
    attach_command ''
    printf '\n'
  fi
}

cmd_to_human() {
  local target=""
  local note_input=""
  local expected_generation=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -t|--target)
        require_option_value "$1" "$#"
        target="$2"
        shift 2
        ;;
      --note)
        require_option_value "$1" "$#"
        note_input="$2"
        shift 2
        ;;
      -g|--expect-generation)
        require_option_value "$1" "$#"
        expected_generation="$2"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "unknown option for to-human: $1"
        ;;
    esac
  done

  [[ -n "$target" ]] || die "to-human requires -t TARGET"
  validate_generation "$expected_generation"

  resolve_pane "$target"
  acquire_pane_lock
  read_state
  if [[ -z "$OWNER" ]]; then
    die "pane is not a managed shared session; run adopt first" 3
  fi
  if [[ -n "$expected_generation" && "$expected_generation" != "$GEN" ]]; then
    die "generation changed (expected=${expected_generation}, actual=${GEN})" 3
  fi
  if [[ "$OWNER" != "ai" && "$OWNER" != "human" ]]; then
    die "pane has unknown controller: $OWNER" 3
  fi

  local next_note="$NOTE"
  if [[ -n "$note_input" ]]; then
    next_note="$(sanitize_note "$note_input")"
  elif [[ "$OWNER" != "human" ]]; then
    next_note="control: human"
  fi

  if [[ "$OWNER" == "ai" ]]; then
    local next_gen=$((GEN + 1))
    set_pane_option @agent_ctl_owner human
    set_pane_option @agent_ctl_generation "$next_gen"
    set_pane_option @agent_ctl_updated "$(date +%s)"
    set_pane_option @agent_ctl_note "$next_note"
    notify_pane "[control] human owns ${TARGET_DISPLAY}: ${next_note}"
  elif [[ -n "$note_input" ]]; then
    set_pane_option @agent_ctl_note "$next_note"
    set_pane_option @agent_ctl_updated "$(date +%s)"
  fi

  read_state
  attached_counts
  print_state_summary
}

cmd_to_ai() {
  local target=""
  local note_input=""
  local expected_generation=""
  local clear_history=false
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -t|--target)
        require_option_value "$1" "$#"
        target="$2"
        shift 2
        ;;
      --note)
        require_option_value "$1" "$#"
        note_input="$2"
        shift 2
        ;;
      -g|--expect-generation)
        require_option_value "$1" "$#"
        expected_generation="$2"
        shift 2
        ;;
      --clear-history)
        clear_history=true
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "unknown option for to-ai: $1"
        ;;
    esac
  done

  [[ -n "$target" ]] || die "to-ai requires -t TARGET"
  validate_generation "$expected_generation"

  resolve_pane "$target"
  acquire_pane_lock
  read_state
  attached_counts
  if [[ -z "$OWNER" ]]; then
    die "pane is not a managed shared session; run adopt first" 3
  fi
  if [[ -n "$expected_generation" && "$expected_generation" != "$GEN" ]]; then
    die "generation changed (expected=${expected_generation}, actual=${GEN})" 3
  fi
  if [[ "$OWNER" != "ai" && "$OWNER" != "human" ]]; then
    die "pane has unknown controller: $OWNER" 3
  fi
  if [[ "$PANE_DEAD" == "1" ]]; then
    die "cannot give control of a dead pane to AI" 3
  fi
  if (( RW_CLIENTS > 0 )); then
    die "refusing AI control: ${RW_CLIENTS} read-write client(s) still attached to ${SESSION_NAME}; detach or reattach read-only first" 3
  fi

  local next_note="$NOTE"
  if [[ -n "$note_input" ]]; then
    next_note="$(sanitize_note "$note_input")"
  elif [[ "$OWNER" != "ai" ]]; then
    next_note="control: ai"
  fi

  if [[ "$clear_history" == true ]]; then
    t clear-history -t "$PANE_ID" || die "could not clear pane history" 2
  fi

  if [[ "$OWNER" == "human" ]]; then
    local next_gen=$((GEN + 1))
    local mark
    mark="$(current_cursor_abs)"
    set_pane_option @agent_ctl_generation "$next_gen"
    set_pane_option @agent_ctl_updated "$(date +%s)"
    set_pane_option @agent_ctl_note "$next_note"
    set_pane_option @agent_ctl_mark "$mark"
    set_pane_option @agent_ctl_owner ai
    notify_pane "[control] ai owns ${TARGET_DISPLAY}: ${next_note}"
  elif [[ -n "$note_input" ]]; then
    set_pane_option @agent_ctl_note "$next_note"
    set_pane_option @agent_ctl_updated "$(date +%s)"
  fi

  read_state
  attached_counts
  print_state_summary
}

cmd_send() {
  local target=""
  local expected_generation=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -t|--target)
        require_option_value "$1" "$#"
        target="$2"
        shift 2
        ;;
      -g|--expect-generation)
        require_option_value "$1" "$#"
        expected_generation="$2"
        shift 2
        ;;
      --)
        shift
        break
        ;;
      -*)
        die "unknown option for send: $1 (use -- before text starting with -)"
        ;;
      *)
        break
        ;;
    esac
  done

  [[ -n "$target" ]] || die "send requires -t TARGET"
  (( $# > 0 )) || die "send requires literal text"
  validate_generation "$expected_generation"
  local text="$*"

  resolve_pane "$target"
  acquire_pane_lock
  guard_ai "$expected_generation"
  t send-keys -t "$PANE_ID" -l -- "$text" || die "could not send literal text" 2
  t send-keys -t "$PANE_ID" Enter || die "could not send Enter" 2
  printf 'sent generation=%s\n' "$GEN"
}

cmd_keys() {
  local target=""
  local expected_generation=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -t|--target)
        require_option_value "$1" "$#"
        target="$2"
        shift 2
        ;;
      -g|--expect-generation)
        require_option_value "$1" "$#"
        expected_generation="$2"
        shift 2
        ;;
      --)
        shift
        break
        ;;
      -*)
        die "unknown option for keys: $1 (use -- before key names starting with -)"
        ;;
      *)
        break
        ;;
    esac
  done

  [[ -n "$target" ]] || die "keys requires -t TARGET"
  (( $# > 0 )) || die "keys requires at least one tmux key name"
  validate_generation "$expected_generation"

  resolve_pane "$target"
  acquire_pane_lock
  guard_ai "$expected_generation"
  t send-keys -t "$PANE_ID" -- "$@" || die "could not send keys" 2
  printf 'sent generation=%s\n' "$GEN"
}

cmd_read() {
  local target=""
  local expected_generation=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -t|--target)
        require_option_value "$1" "$#"
        target="$2"
        shift 2
        ;;
      -g|--expect-generation)
        require_option_value "$1" "$#"
        expected_generation="$2"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "unknown option for read: $1"
        ;;
    esac
  done

  [[ -n "$target" ]] || die "read requires -t TARGET"
  validate_generation "$expected_generation"

  resolve_pane "$target"
  acquire_pane_lock
  guard_ai "$expected_generation"

  local format
  local history_size
  local cursor_y
  local mark="$MARK"
  local current
  local start
  local end
  format=$'#{history_size}\t#{cursor_y}'
  if ! IFS=$'\t' read -r history_size cursor_y < <(t display-message -p -t "$PANE_ID" "$format" 2>/dev/null); then
    die "could not read pane position" 2
  fi
  [[ "$history_size" =~ ^[0-9]+$ && "$cursor_y" =~ ^[0-9]+$ ]] || die "could not parse pane position" 2

  current=$((history_size + cursor_y))
  if (( mark > current )); then
    t capture-pane -p -J -t "$PANE_ID" -S 0 -E "$cursor_y" || die "could not capture pane" 2
    set_pane_option @agent_ctl_mark "$current"
    return 0
  fi

  start=$((mark - history_size))
  if (( start < -history_size )); then
    start=$((-history_size))
  fi
  end=$((cursor_y - 1))
  if (( end >= start )); then
    t capture-pane -p -J -t "$PANE_ID" -S "$start" -E "$end" || die "could not capture pane" 2
  fi
  set_pane_option @agent_ctl_mark "$current"
}

cmd_snapshot() {
  local target=""
  local expected_generation=""
  local lines=80
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -t|--target)
        require_option_value "$1" "$#"
        target="$2"
        shift 2
        ;;
      -n|--lines)
        require_option_value "$1" "$#"
        lines="$2"
        shift 2
        ;;
      -g|--expect-generation)
        require_option_value "$1" "$#"
        expected_generation="$2"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "unknown option for snapshot: $1"
        ;;
    esac
  done

  [[ -n "$target" ]] || die "snapshot requires -t TARGET"
  [[ "$lines" =~ ^[0-9]+$ && "$lines" -gt 0 && "$lines" -le 100000 ]] \
    || die "lines must be an integer between 1 and 100000"
  validate_generation "$expected_generation"

  resolve_pane "$target"
  acquire_pane_lock
  guard_ai "$expected_generation"
  t capture-pane -p -J -t "$PANE_ID" -S "-${lines}" || die "could not capture pane" 2
}

cmd_wait_snapshot() {
  local target=""
  local expected_generation=""
  local expect_unmanaged=false
  local lines=1000
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -t|--target)
        require_option_value "$1" "$#"
        target="$2"
        shift 2
        ;;
      -n|--lines)
        require_option_value "$1" "$#"
        lines="$2"
        shift 2
        ;;
      -g|--expect-generation)
        require_option_value "$1" "$#"
        expected_generation="$2"
        shift 2
        ;;
      --expect-unmanaged)
        expect_unmanaged=true
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "unknown option for wait-snapshot: $1"
        ;;
    esac
  done

  [[ -n "$target" ]] || die "wait-snapshot requires -t TARGET"
  [[ "$lines" =~ ^[0-9]+$ && "$lines" -gt 0 && "$lines" -le 100000 ]] \
    || die "lines must be an integer between 1 and 100000"
  validate_generation "$expected_generation"
  [[ "$expect_unmanaged" == false || -z "$expected_generation" ]] \
    || die "use either --expect-unmanaged or --expect-generation"
  if ! resolve_pane "$target" 2>&1; then
    exit 3
  fi
  acquire_pane_lock
  refresh_status

  if [[ "$CONTROL_STATUS" == unmanaged ]]; then
    [[ -z "$expected_generation" ]] \
      || die "managed pane state disappeared while waiting" 3
    printf '\036shared-session-state=unmanaged\n'
  else
    [[ "$expect_unmanaged" == false ]] \
      || die "pane became managed while waiting" 3
    [[ "$CONTROL_STATUS" == ready ]] \
      || die "wait blocked by shared-session control (${STATUS_REASON}, owner=${OWNER}, generation=${GEN}, rw_clients=${RW_CLIENTS})" 3
    if [[ -n "$expected_generation" && "$expected_generation" != "$GEN" ]]; then
      die "generation changed (expected=${expected_generation}, actual=${GEN})" 3
    fi
    printf '\036shared-session-state=ready generation=%s\n' "$GEN"
  fi

  t capture-pane -p -J -t "$PANE_ID" -S "-${lines}" \
    || die "could not capture pane" 2
}

cmd_check() {
  local target=""
  local expected_generation=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -t|--target)
        require_option_value "$1" "$#"
        target="$2"
        shift 2
        ;;
      -g|--expect-generation)
        require_option_value "$1" "$#"
        expected_generation="$2"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "unknown option for check: $1"
        ;;
    esac
  done

  [[ -n "$target" ]] || die "check requires -t TARGET"
  validate_generation "$expected_generation"

  resolve_pane "$target"
  acquire_pane_lock
  refresh_status

  if [[ "$CONTROL_STATUS" == "unmanaged" ]]; then
    printf 'unmanaged\n'
    return 0
  fi
  if [[ "$CONTROL_STATUS" == "ready" ]]; then
    if [[ -n "$expected_generation" && "$expected_generation" != "$GEN" ]]; then
      printf 'blocked reason=generation_changed owner=%s generation=%s expected=%s\n' \
        "$OWNER" "$GEN" "$expected_generation"
      exit 3
    fi
    printf 'ready generation=%s\n' "$GEN"
    return 0
  fi

  printf 'blocked reason=%s owner=%s generation=%s rw_clients=%s\n' \
    "$STATUS_REASON" "$OWNER" "$GEN" "$RW_CLIENTS"
  exit 3
}

case "$COMMAND" in
  new)         cmd_new "$@" ;;
  adopt)       cmd_adopt "$@" ;;
  status)      cmd_status "$@" ;;
  attach)      cmd_attach "$@" ;;
  to-human)    cmd_to_human "$@" ;;
  to-ai)       cmd_to_ai "$@" ;;
  send)        cmd_send "$@" ;;
  keys)        cmd_keys "$@" ;;
  read)        cmd_read "$@" ;;
  snapshot)    cmd_snapshot "$@" ;;
  wait-snapshot) cmd_wait_snapshot "$@" ;;
  check)       cmd_check "$@" ;;
  help|-h|--help) usage ;;
  *)           die "unknown command: $COMMAND" ;;
esac
