# Connecting to a running terminal

Both clients need access to the same tmux server, typically on the same host
and Unix account. The session name selects the session, and its active window
and pane determine where keystrokes go.

| Situation | Native tmux command |
|---|---|
| Join from a terminal outside tmux | `tmux attach -t '=work'` |
| Switch your own client on the same server | `tmux switch-client -t '=work'` |
| Inspect the panes in a named session | `tmux list-panes -s -t '=work:' -F '#{window_name} #{pane_id} #{pane_current_command}'` |
| Join a named server | `tmux -L lab attach -t '=work'` |
| Join a server with a socket path | `tmux -S "$SOCKET" attach -t '=work'` |

In an agent tool, allocate a PTY for `attach` and use that same terminal for
subsequent keystrokes. If the launcher inherits another server's `$TMUX`, use
a separate PTY outside tmux for attach, or explicitly target `-L default`
for pane operations. Keep other clients connected.

For a handoff, detach your client and report the session name. When returning,
read the live screen again. If the user has moved to another pane, locate the
requested program before typing. For private input, pause terminal reads and
writes until the user asks you to continue.
