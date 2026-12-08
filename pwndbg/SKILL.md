---
name: pwndbg
description: >
  Drive an interactive pwndbg/GDB session inside a dedicated tmux TTY with incremental
  line-diff output, deterministic state/error detection, and shared pwntools sessions.
  Use whenever the user wants to dynamically debug an ELF binary, diagnose a segfault
  or crash, inspect live registers, stack frames, memory mappings, or glibc heap bins
  (tcache/fastbin/unsorted/chunks), set breakpoints or watchpoints, step through stripped
  or PIE executables, find crash offsets, or attach GDB to a pwntools script (gdb.attach /
  gdb.debug) — including Chinese prompts like 调试 ELF、分析段错误/崩溃、查看寄存器/栈/堆、
  下断点、单步跟踪、挂 pwndbg/gdb 调试器、CTF 二进制题动态调试, even if the user does not
  explicitly mention pwndbg or tmux. Do NOT use for static-only disassembly or decompilation
  without running the target, macOS/LLDB-only debugging, or source-level Python/JS debugging.
compatibility: >
  Requires Linux or WSL with tmux, gdb, pwndbg loaded via ~/.gdbinit, and python3.
  Attaching to an existing PID requires kernel.yama.ptrace_scope=0 or root.
license: MIT
---

# pwndbg

Control a real-TTY `pwndbg`/`gdb` session in a fixed tmux session (`agent-pwndbg` on
`$CLAUDE_TMUX_SOCKET_DIR/claude.sock`) through [`scripts/pwndbg.sh`](scripts/pwndbg.sh).
Never attach directly. Every command captures only the **new lines** produced since the
prior prompt, strips command echo, truncates past 80 lines (saving full raw output to
`last.out`), and classifies GDB errors into explicit exit codes.

> All paths below are relative to this skill's directory. Set `P=<skill-dir>/scripts/pwndbg.sh`
> and ensure `scripts/pwndbg.sh` and `scripts/pwndbg-gdb` are executable (`chmod +x`).

## Choose Your Mode

| Target / Scenario | Approach | Read Reference |
|---|---|---|
| Standalone ELF, quick triage, or file-fed stdin | `$P start ./bin` → `$P cmd ...` (use `run < payload.bin` for binary stdin) | [`references/commands.md`](references/commands.md) as needed |
| Menu-driven interactive binary (printable ASCII) | `$P cmd -T 3 'run'` → `$P input -e '<prompt>' '1'` (or `-W`) | — |
| Raw binary payloads (`\x00`, `\x03`, newlines, >100B) or exploit dev | Drive I/O in `pwntools` (`io` window) + hook `gdb.attach`/`gdb.debug` into `gdb` window | **Read [`references/pwntools.md`](references/pwntools.md) first** |
| Custom `ld-linux` / libc (`./ld-linux... --library-path . ./bin`) | Prefer `patchelf` on a copy; otherwise break with `bmap <name> <rva>` after target maps | [`references/commands.md`](references/commands.md#2-breakpoints--watchpoints) |

## 1. Execution Loop & Exit-Code Contract

```bash
P=<skill-dir>/scripts/pwndbg.sh
$P start ./chall                 # creates agent-pwndbg (io + gdb), loads pre.gdb + agent.gdb
$P cmd 'checksec'                # one GDB command at a time; returns pure output (echo stripped)
$P cmd 'starti'                  # stops at first instruction so PIE base is mapped
$P cmd 'breakrva 0x1234'         # PIE breakpoint (or `bmap <name> 0x1234` under custom ld-linux)
$P cmd -T 3 'continue'           # short timeout when the inferior may block on input
$P input -e '(> |Size:)' '1'     # menu input: returns RC=0 in ~0.15s once next prompt appears
$P status                        # prompt | running | pager | confirm | dead | none
$P stop                          # quits gdb and removes only agent-pwndbg
```

Right after `start`, share the read-only monitor command it prints so the user can watch
without injecting stray keystrokes:
`tmux -S /tmp/claude-tmux-sockets/claude.sock attach -r -t agent-pwndbg`

Always wrap GDB commands containing `$` in single quotes (`$P cmd 'p/x $rsp+8'`) so the
caller shell does not expand `$rsp` before `pwndbg.sh` sends it literally.

### Exit Codes Drive the Next Step

| RC | Meaning | Next Action |
|---|---|---|
| `0` | Back at `pwndbg>` (or matched `-e` / `-W` settled) | Read output and proceed |
| `2` | Timed out; inferior still running (e.g. blocked on `read()`) | Consult §4 Wait vs. Interrupt — do not chain with `&&` |
| `3` | Pager active (`--Type <RET>`) | `$P keys q Enter`, then `$P cmd 'set pagination off'` |
| `4` | Interactive `(y or n)` prompt | `$P keys y Enter` or `$P keys n Enter` |
| `5` | GDB pane dead or session missing | `$P tail 30` to inspect why, then `$P start -f ...` |
| `6` | Refused — wrong state (or `start` target mismatch) | Run `$P status` and resolve state (or pass `start -f`) |
| `7` | GDB/pwndbg command error or attach failure | Read error text and fix address/symbol/ptrace; never ignore |
| `8` | Session lock timeout (`PWNDBG_LOCK_TIMEOUT`, default 60s) | Wait for concurrent caller or send `$P int` |

## 2. Operational Invariants & Footguns

Understanding *why* these boundaries exist prevents the most common automation failures:

- **Never chain plain `wait`, `run`, or `continue` with `&&`.** Plain `wait` means "wait for
  `pwndbg>`". When the inferior blocks at its own `> ` menu prompt, GDB is not paused, so
  returning `RC=2` keeps "paused in GDB (safe to `cmd`)" strictly separate from "inferior
  waiting on stdin". For menu navigation where staying running is expected, pass `-e '<regex>'`
  to `input` or `wait` (or `-W` to `input`) so it returns `RC=0` immediately on the new prompt.
- **Keep `input`/`io` strictly for printable ASCII.** They use `tmux send-keys` over a PTY,
  whose kernel line discipline turns `\x03` into `SIGINT`, `\x04` into EOF, strips/splits
  newlines, and cannot carry `\x00`. For raw binary payloads, write a file and run
  `$P cmd 'run < /tmp/in.bin'`, or drive the process via `pwntools` (`p.send()` over a raw pipe).
- **Avoid `break *main+N` and `break main` on binaries without DWARF.** Without debug info,
  GDB rejects pointer arithmetic on untyped symbols (`'main' has unknown type`) and may reject
  `break main` (`Function "main" not defined.`). Prefer `starti` + `breakrva <rva>` for PIE,
  `break *0x...` for non-PIE, or `break *&sym` / `break *((char*)&sym + N)` when `.symtab`
  exists. If `info functions <regex>` prints only its header line, no matching symbol exists.
- **Do not trust `piebase` or `breakrva` under explicit `ld-linux` invocation.** Launching
  `./ld-linux-x86-64.so.2 --library-path . ./target` makes `ld-linux` the main executable, so
  `piebase` and `breakrva` resolve against the loader. Prefer `patchelf --set-interpreter ...
  --set-rpath .` on a copy; otherwise, once the target is mapped, use `agent.gdb`'s built-in
  `mbase <name>` and `bmap <name> <rva>` (they filter out kernel pseudo-mappings like
  `[vvar_vclock]`/`[vdso]`/`[stack]` and match basenames only unless `/` is given).
- **Use `batch` for multi-line GDB blocks.** `PROMPT_RE` intentionally excludes bare `>` so
  inferior prompts are never misclassified as GDB. Send `commands ... end`, `define ... end`,
  or `python ... end` atomically via `$P batch <<'EOF' ... EOF` (executes via `source` in one turn).
- **Switching targets and concurrency.** Calling `$P start ./other` while another target is
  alive is refused (`RC=6`) to prevent silently reusing the wrong binary — use `$P start -f ./other`
  or `$P stop` first. `pwndbg.sh` serializes `gdb` operations with `flock` (while keeping `int`,
  `term`, and read-only commands lock-free, and locking `io` independently to avoid deadlocks).
- **Stay within token budgets and tmux boundaries.** Default truncation is 80 lines; inspect
  overflow via `rg -n <pat> .../agent-pwndbg.state/last.out` or `$P last 120,180p`, or pass
  `-n 250` / `-n 0` (unlimited) when full output is genuinely needed (`vmmap`, `heap`). Never
  attach to the session, never run `tmux kill-server`, and never touch non-`agent-` sessions.
- **System ptrace permissions.** If attaching fails with `ptrace: Operation not permitted` (`RC=7`),
  report the block to the user (or switch to `gdb.debug`) — do not modify kernel sysctls yourself.

## 3. Command Selection & Output Triage

Start with cheap, high-signal commands before dumping large regions. For full syntax and
examples, load [`references/commands.md`](references/commands.md).

| Goal | Prefer | Avoid |
|---|---|---|
| Binary overview | `checksec`, `info functions <regex>`, `got` | Unfiltered `info functions` |
| Breakpoints | `starti` → `breakrva <rva>`, `bmap <name> <rva>`, `break *0x...`, `break *((char*)&sym+N)` | `break *main+N` or unverified symbol names |
| Memory layout | `vmmap <filter>`, `xinfo <addr>`, `mbase <name>` | Unfiltered `info proc mappings` |
| Live state | `context` (or `context regs` / `context stack`) | Repeated `info registers` |
| Memory inspection | `telescope <addr> 12`, `hexdump <addr> 64`, `x/8gx` | `x/1000gx` or unsized `hexdump` |
| Disassembly | `nearpc 12`; confirm size before `disass` | `disass` on large libc functions |
| Control flow | `nextcall`, `nextret`, `nextsyscall`, `stepuntilasm <op>`, `xuntil <addr>`, `finish` | Stepping loops with hundreds of `si` |
| Heap (ptmalloc) | `bins`, `pipe heap \| grep -c Allocated`, `vis_heap_chunks 10`, `malloc_chunk <addr>`, `try_free <addr>` | Unbounded `vis_heap_chunks` on large heaps |
| Search & offsets | `search -t string 'x' <map>`, `cyclic 200` / `cyclic -l <val>`, `distance a b` | Unbounded raw search; manual byte counting |

**Context noise control (`agent.gdb` profiles):** default is `ctx-std` (`regs disasm code stack
backtrace`, ≤8 lines each). Switch to `ctx-quiet` before stepping loops or high-frequency
breakpoints, `ctx-slim` for `regs + disasm`, or `ctx-full` once when you need threads/expressions;
restore `ctx-std` afterward. For large binary blobs, dump to disk (`dump binary memory /tmp/m.bin
<start> <end>`) and analyze from the shell.

**Reading pwndbg output efficiently:**
- **Stop reason first:** check the opening line (`Breakpoint N`, `Program received signal SIGSEGV`,
  `[Inferior ... exited]`) before reading context sections.
- **DISASM:** `►` marks the *next* instruction to execute; `✔`/`✘` shows taken/not-taken branch
  prediction; `call` lines annotate resolved arguments.
- **REGS & STACK:** `*REG` flags registers modified since the previous stop; `—▸` traces pointer
  dereferences to strings/symbols; `◂—` marks the terminal value.
- **3-step SIGSEGV triage:** check the faulting memory operand at `►` → run `xinfo <fault-addr>`
  to see whether it is unmapped or lacks permissions → check `bt` for the caller frame.
- **Heap anomalies:** `bins` prints `size [count]: ptr —▸ next ◂— 0` (pwndbg decodes glibc ≥ 2.32
  safe-linked tcache pointers); `[corrupted]` or non-heap pointers indicate metadata corruption.

## 4. Wait vs. Interrupt Decision Tree (When RC=2)

```text
RC=2 (STILL RUNNING)
├─ Output ends at target's prompt (`> `, `Input:`, menu) with no new output
│   ├─ Target I/O in gdb window ──▶ $P input -e '<next-prompt>' '<text>' (or -W)
│   └─ Target I/O in pwntools   ──▶ drive `io` window ($P io ...), then $P wait
├─ Expected to hit a breakpoint soon (loop / sleep / I/O)
│   └─▶ $P wait -T 30 (at most 1–2 waits before interrupting)
├─ Output flooding, infinite loop, or stalled past expectation
│   └─▶ $P int (sends Ctrl-C and returns to pwndbg>)
└─ Unclear state ──▶ $P tail 15 first; never interrupt blindly
```

- **Interrupt immediately** on flooding output (huge hexdump, runaway search), infinite loops,
  or before an `alarm()` kills a needed state (then disable via `handle SIGALRM ignore nostop noprint`).
- **Do not interrupt** when the target is simply waiting for stdin or while `pwntools` is in the
  initial `gdb.attach` symbol-loading window.

## 5. Sharing a Session with pwntools

For full recipes (`gdb.debug`, `pause()` sync, interactive REPL, troubleshooting), read
[`references/pwntools.md`](references/pwntools.md). Always use absolute paths:

```python
from pwn import *

PWNDBG_DIR = '/abs/path/to/pwndbg'
context.terminal = [f'{PWNDBG_DIR}/scripts/pwndbg.sh', 'term']
context.gdb_binary = f'{PWNDBG_DIR}/scripts/pwndbg-gdb'   # guarantees pre.gdb + agent.gdb load
context.binary = elf = ELF('./chall')

p = process(elf.path)
gdb.attach(p, gdbscript='breakrva 0x1234\ncontinue')
```

Run the script in the shared `io` window (`$P io 'python3 solve.py'`), wait for the **new** GDB
pane with `$P wait-gdb -T 40` (returns `RC=7` if attach fails), and use `pause()` in Python +
`$P io ''` to synchronize between script steps and GDB inspection. For interactive Python in `io`,
always prefix `PYTHON_BASIC_REPL=1`.

## 6. Cleanup & Reporting

- Finish with `$P stop` (cleanly quits GDB and kills only `agent-pwndbg`). If handing off to the
  user instead, give the writable attach command (without `-r`) and remind them to detach with
  `Ctrl+b d`.
- Report conclusions concisely with concrete evidence — cite the stop reason, key addresses,
  register/memory values, and offsets rather than pasting entire context blocks.

## Bundled Resources

- [`scripts/pwndbg.sh`](scripts/pwndbg.sh) — Primary tmux controller (`start`, `cmd`, `batch`, `wait`, `input`, `int`, `keys`, `status`, `tail`, `last`, `io`, `wait-gdb`, `term`, `stop`).
- [`scripts/pwndbg-gdb`](scripts/pwndbg-gdb) — GDB wrapper for `pwntools` `context.gdb_binary`.
- [`assets/pre.gdb`](assets/pre.gdb) — `-ix` pre-init disabling `debuginfod`, pagination, and confirm prompts before binary load.
- [`assets/agent.gdb`](assets/agent.gdb) — Post-pwndbg profile: slim context, `ctx-*` toggles, and `mbase`/`bmap` commands.
- [`references/commands.md`](references/commands.md) — Load when looking up specific breakpoint, memory, binary, or glibc heap commands.
- [`references/pwntools.md`](references/pwntools.md) — Load when integrating `pwntools` (`gdb.attach`, `gdb.debug`, binary payloads, REPL, troubleshooting).
