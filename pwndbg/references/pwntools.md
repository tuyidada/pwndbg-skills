# Sharing a Debugging Session with pwntools

Split responsibilities cleanly across the two windows of `agent-pwndbg`: `pwntools` owns
target I/O (including raw binary payloads with `\x00`, control bytes, and multi-stage pipes),
while `pwndbg` owns inspection and execution control. Both live in the same tmux session so
both the agent and user can join with `tmux attach -t '=agent-pwndbg'`.

```text
agent-pwndbg (default tmux server)
├─ io  : python3 solve.py      ◀── $P io / io-keys / io-tail
└─ gdb : pwndbg                ◀── $P cmd / batch / wait / wait-gdb / int
```

## 1. Canonical Hook Setup

Always use **absolute paths** and set both `context.terminal` and `context.gdb_binary`:

```python
from pwn import *

PWNDBG_DIR = '/abs/path/to/pwndbg'
context.terminal = [f'{PWNDBG_DIR}/scripts/pwndbg.sh', 'term']
context.gdb_binary = f'{PWNDBG_DIR}/scripts/pwndbg-gdb'
context.binary = elf = ELF('./chall')
```

**Why both lines work well together:**
- `pwndbg-gdb` unconditionally clears `DEBUGINFOD_URLS`, sets `PWNDBG_NO_AUTOUPDATE=1`, and
  passes `-ix assets/pre.gdb -x assets/agent.gdb` *before* pwntools' temporary `-x` gdbscript —
  zero wrapper-rewriting guesswork across any pwntools version.
- Even if a script omits `context.gdb_binary`, `pwndbg.sh term` still inspects and rewrites
  pwntools' direct argv, `sh -c`, shell wrappers, and Python `os.execve`/`ctypes` wrappers
  to inject `pre.gdb` + `agent.gdb`.
- `pwndbg.sh term` detaches stdio and **stays alive** monitoring the tmux `gdb` pane until the
  pane exits, the Python caller exits, or `SIGTERM` arrives. This satisfies pwntools'
  `proc.wait_for_debugger(pid, gdb_pid)` contract and prevents false `debugger exited!` races.

> Keep the same `PWNDBG_SESSION`, `PWNDBG_WINDOW`, `PWNDBG_SOCKET` and state directory
> in both shells. The driver passes them to new `io` shells. Check these settings
> in an existing shell. For a custom socket use `"$P" attach-cmd` for the full command.

## 2. Attachment Patterns

### A. Attach to a Running Process (`gdb.attach`)
```python
p = process(elf.path)
gdb.attach(p, gdbscript='''
breakrva 0x1234
continue
''')
p.sendlineafter(b'> ', b'1')
```
`gdb.attach` blocks until Linux sets `TracerPid != 0` on `p`, then resumes the script.
- PIE: `breakrva <rva>`
- Non-PIE: `b *0x401234`
- `.symtab` without DWARF: `b *&main` or `b *((char*)&main + 42)` (never `b *main+42`)

### B. Start Under gdbserver (`gdb.debug`)
```python
p = gdb.debug(elf.path, gdbscript='breakrva 0x1234\ncontinue')
```
Starts the binary paused at loader entry (PIE base already mapped) while keeping I/O on `p`.
Use this when the project starts a new process under the debugger and needs to observe initialization.

### C. Toggleable Debug Mode (`args.GDB`)
```python
def start():
    if args.GDB:
        return gdb.debug(elf.path, gdbscript=GDBSCRIPT)
    return process(elf.path)
```
Run with `$P io 'python3 solve.py GDB'` to debug, or omit `GDB` to benchmark/verify standalone.

### D. Custom `ld-linux` / libc Targets
When launching `process(['./ld-linux-x86-64.so.2', '--library-path', '.', './clock'])`,
`piebase` and `breakrva` target `ld-linux`, not `./clock`:
- **Preferred:** patch a copy (`patchelf --set-interpreter ./ld-linux-x86-64.so.2 --set-rpath . ./clock_patched`)
  and run `./clock_patched` directly so `piebase`/`breakrva` work normally.
- **Unpatched:** after `gdb.attach`, `./clock` is already mapped — use `bmap clock 0x25fe`
  in `gdbscript` (built into `agent.gdb`; ignores `[vvar_vclock]` and parent directory names).

## 3. Agent Synchronization Workflow

```bash
$P io 'python3 solve.py GDB'   # 1. Start driver script in the `io` window
$P wait-gdb -T 40              # 2. Wait for the NEW `gdb` pane + prompt (verifies attach)
$P cmd 'context'               # 3. Inspect state at breakpoint
$P cmd 'continue'              # 4. Resume (RC=2 is normal if target now waits on pwntools I/O)
$P io-tail 20                  # 5. Check script progress / leaked values
```

**Why `wait-gdb` instead of `wait`:**
- `io` records the existing `gdb` pane ID before running the script; `wait-gdb` waits strictly
  for a **new** pane ID so stale prompts from a prior run are never misread.
- `wait-gdb` inspects startup output for `ptrace: Operation not permitted`, `ptrace: No such
  process`, `Could not attach`, `Remote connection closed`, and `gdbscript` errors, returning
  **`RC=7`** instead of silently succeeding.
- If `gdbscript` ends with `continue` and the target blocks waiting for `solve.py` to send data,
  `wait-gdb` timing out with `RC=2` is expected — check `$P io-tail 20` and drive the script.

**Using `pause()` as a clean barrier:**
Place `pause()` in `solve.py` right before a sensitive stage (e.g., before sending an exploit
payload). When `solve.py` hits `pause()`, inspect/patch in GDB → `$P cmd 'continue'` (RC=2) →
release the script with `$P io ''` (sends Enter) → `$P wait` for the next breakpoint.

> If `solve.py` appears hung on `recv*`, check `$P status` first: when GDB is stopped at
> `prompt`, the inferior is frozen until you run `$P cmd 'continue'`.

**Raw binary payloads:** Always send payloads containing `\x00`, control bytes (`\x03`/`\x04`),
newlines, or large raw buffers through `p.send()` / `p.sendline()` inside `solve.py` — never
via `$P input` or `$P io`.

## 4. Interactive Python REPL in `io`

When exploring interactively step by step, always set `PYTHON_BASIC_REPL=1` (Python 3.13+'s
fancy REPL interferes with tmux `send-keys`):

```bash
$P io 'PYTHON_BASIC_REPL=1 python3 -i solve.py GDB'
$P io "p.send(b'A'*64 + p64(0xdeadbeef))"
$P io 'print(p.recvline())'
```

## 5. Troubleshooting

| Symptom | Cause | Resolution |
|---|---|---|
| `wait-gdb` returns `RC=7` with `ptrace: Operation not permitted` | The host denied the attach request | Report the restriction and leave system permissions unchanged |
| `wait-gdb` returns `RC=7` with `ptrace: No such process` | Target exited before attach finished | Add `pause()` after `gdb.attach` or check if target crashes immediately (`$P io-tail 30`) |
| `wait-gdb` returns `RC=5` (no new gdb window) | `term` was never invoked | Check `$P io-tail 30`; verify `context.terminal` uses absolute paths and `chmod +x` |
| `warning: agent.gdb was not auto-loaded` | Custom launcher bypassed wrapper rewrite | Add `context.gdb_binary = '/abs/path/to/pwndbg/scripts/pwndbg-gdb'`, or run `$P cmd 'source /abs/path/agent.gdb'` |
| Existing debugger window preserved on rerun | The window was created outside this driver or has multiple panes | Attach to the existing session and inspect the layout before choosing a separate debugger window |
| `gdb` window shows `Pane is dead` after script exits | Inferior exited and GDB terminated | Normal; inspect final lines with `$P tail 30`, then rerun script to recreate |
