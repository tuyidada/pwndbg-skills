# Sharing a live pane

Use [shared-session.sh](../scripts/shared-session.sh) when a human and the agent
alternate control of the **same** running program. The pane holds the controller,
generation, note and output cursor. Closing it destroys that state.

Both participants need access to the same tmux socket on the same host and Unix
account. This is cooperative control. Other clients with socket access can bypass
it. Serialize independent agents or give them separate panes. Keep the same socket
selector and lock directory across calls.

## Create or identify the pane

Set `SKILL_DIR` to the absolute path of the `tmux` skill. For a new shared shell,
run this from the desired working directory. Use `--owner human` if the user goes first.

```bash
SHARE="$SKILL_DIR/scripts/shared-session.sh"
SOCKET="${CLAUDE_TMUX_SOCKET_DIR:-${TMPDIR:-/tmp}/claude-tmux-sockets}/claude.sock"
bash "$SHARE" -S "$SOCKET" new shared-repl
```

Save the returned `pane_id` (e.g. `%3`) as `TARGET`, along with `controller` and
`generation`. Give the user the read-only watch command while the agent owns the
pane. If creation fails, stop before sending input. The optional `new --command`
is for a persistent process. A command that exits immediately can destroy the pane.

For an **existing pane**, use its actual socket and target. Replace `-S "$SOCKET"`
with `-L default` throughout if the user specified the default server.

1. Run `bash "$SHARE" -S "$SOCKET" status -t "$TARGET"`. This reads metadata only.
   Verify the target and pane ID. A managed pane already has a controller.
2. For an unmanaged pane, use `adopt -t "$TARGET"` only with authorization for that
   exact pane. Adoption defaults to human control. Use `--owner ai` only for an
   explicit immediate takeover with no read-write clients attached.
3. If control belongs to the human, wait for an explicit return. A detached
   client alone does not signal permission. Do not adopt a pane being driven by
   an independent controller such as `pwndbg.sh`.

## While the agent owns the pane

Check `ai_ready=yes` in `status`. Pin each action to the generation for this turn.
The following example starts with a newly created AI-owned pane at generation 1.
Use the values returned for the actual pane.

```bash
bash "$SHARE" -S "$SOCKET" send -t "$TARGET" --expect-generation 1 -- 'PYTHON_BASIC_REPL=1 python3 -q'
bash "$SHARE" -S "$SOCKET" read -t "$TARGET" --expect-generation 1
```

- `send` adds Enter. Use `keys` for special keys. `read` advances the output mark
  for line-oriented programs. `snapshot -n 20` includes the screen and recent
  history without advancing that mark.
- Use only guarded input and output. Raw `send-keys` and `capture-pane` bypass
  control checks. [wait-for-text.sh](../scripts/wait-for-text.sh) checks the
  generation from its first poll and aborts if control changes. Avoid polling
  sensitive prompts because timeouts include captured text.
- On a conflict (exit 3), stop reading and sending. Check `status` for the
  controller, generation and read-write clients. Never refresh the generation
  just to retry an old command. Exit 2 indicates a missing pane or server.
  Exit 4 indicates a lock timeout.

## Yield and resume in separate turns

When the human asks to take over or needs to enter sensitive information, yield
before the human types. Keep notes free of sensitive data.

```bash
bash "$SHARE" -S "$SOCKET" to-human -t "$TARGET" --expect-generation 1 --note 'human input'
```

Give the user the printed `human_attach_read_write` command. **Stop here.**
If the human preempts the agent independently, respect that transition too.
The user should finish any sensitive prompt, remove echoed secrets from the visible
screen and detach (normally `Ctrl+b d`) or reconnect read-only.

Only after the human explicitly returns control and there are no read-write clients
in the session, use the generation from the handoff. If sensitive data may remain
in scrollback, have the user clear it or use `to-ai --clear-history` with permission.
This discards scrollback and leaves the visible screen intact.

```bash
bash "$SHARE" -S "$SOCKET" to-ai -t "$TARGET" --expect-generation 2
```

Verify the newly returned generation (3 in this example). Recheck the current
program and prompt before deciding what to do next. Never replay queued input.

```bash
bash "$SHARE" -S "$SOCKET" snapshot -t "$TARGET" --expect-generation 3 -n 10
```

On macOS keep the socket path under 104 bytes. Without `flock`, a crash may leave a
`.lock.d` directory. Only remove that specific empty directory with `rmdir` after
confirming no active command holds it.
