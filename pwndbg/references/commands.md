# pwndbg Command Reference

Send single-line commands via `$P cmd '<command>'` (command echo is stripped automatically;
GDB/pwndbg errors return `RC=7`). Send multi-line blocks (`commands`, `define`, `python`)
via `$P batch <<'EOF' ... EOF`. Output costs assume the default `agent.gdb` slim profile.

## Contents

1. [Execution Control](#1-execution-control)
2. [Breakpoints & Watchpoints](#2-breakpoints--watchpoints)
3. [State Inspection](#3-state-inspection)
4. [Memory & Search](#4-memory--search)
5. [Binary & Module Info](#5-binary--module-info)
6. [glibc Heap (ptmalloc)](#6-glibc-heap-ptmalloc)
7. [Utilities & Filtering](#7-utilities--filtering)

---

## 1. Execution Control

| Command | Purpose | Output Cost |
|---|---|---|
| `file ./bin` / `set args a b` | Load target / set CLI arguments | Low (1–2 lines) |
| `starti` | Stop at first instruction (loader entry); maps PIE base for `breakrva` | Slim context |
| `entry` | Stop at ELF `_start`; works on stripped binaries with no `main` | Slim context |
| `start` | Stop at `main` (requires `main` symbol) | Slim context |
| `run < /tmp/in.bin` | Feed raw/binary stdin from file (bypasses PTY limits) | Depends on target |
| `continue` / `c` | Resume execution | Slim context |
| `ni` / `si` | Step over / into one instruction | Slim context |
| `nextcall` / `nextret` / `nextjmp` / `nextsyscall` | Run to next call / ret / branch / syscall | Slim context |
| `stepuntilasm <mnemonic>` | Run until matching instruction mnemonic | Slim context |
| `xuntil <addr>` | Run to address via temporary breakpoint | Slim context |
| `finish` | Run until current function returns and print return value | Slim context |
| `kill` / `run` | Restart inferior (`confirm off` is pre-set) | Low |

## 2. Breakpoints & Watchpoints

```gdb
# --- Reliable everywhere (PIE, stripped, no DWARF) ---
starti                       # load PIE mappings first (`breakrva` before run returns RC=7)
breakrva 0x1196              # PIE relative offset from main executable (alias: brva)
bmap clock 0x25fe            # custom ld-linux: target basename base + RVA (built into agent.gdb)
mbase clock                  # print target base into $mbase (excludes [vvar_vclock]/[stack]/etc.)
break *0x401196              # non-PIE or known runtime virtual address
tbreak *0x401196             # one-shot breakpoint

# --- .symtab present, no DWARF ---
info functions main          # verify real symbol lines exist (header-only = no match)
break *&main                 # safer than `break main` when DWARF is absent
break *((char*)&main + 42)   # cast required; `break *main+42` fails with "has unknown type"

# --- Shared-library symbol before libc is loaded ---
set breakpoint pending on    # agent.gdb sets `pending off` by default to catch typos early
break system                 # alternative: break after `starti` / inside target when libc is mapped

# --- Conditional, hardware watchpoints, syscalls ---
break *0x401234 if $rax == 0
watch *(long*)0x4040a0       # hardware write watchpoint
rwatch / awatch              # read / read-write watchpoints
catch syscall read write     # break on syscall entry/exit
info breakpoints / delete N / disable N
```

**Recipes for common traps:**
- **Custom `ld-linux` / libc:** When launched via `./ld-linux-x86-64.so.2 --library-path . ./clock`,
  `piebase` and `breakrva` resolve against `ld-linux`. Prefer `patchelf --set-interpreter ...
  --set-rpath .` on a copy; otherwise wait until `clock` is mapped and use `bmap clock 0x25fe`
  (or `mbase /clock` for path-suffix matching; returns `RC=7` if not yet mapped).
- **Finding `main` on stripped binaries:** Run `entry`, inspect the first argument passed to
  `__libc_start_main` (`$rdi` on x86-64 right before the call), or get the RVA from `objdump -d`
  and use `starti` + `breakrva <rva>`. (`disass main` on stripped binaries returns `RC=7`.)
- **Silent logging breakpoint** (replaces noisy continue loops; uses `$P batch` so GDB never
  enters the interactive `>` sub-prompt):
  ```bash
  $P batch <<'EOF'
  break *0x401234
  commands
    silent
    printf "rdi=%lx rsi=%lx\n", $rdi, $rsi
    continue
  end
  EOF
  ```

## 3. State Inspection

| Command | When to Use | Key Output Cues |
|---|---|---|
| `context` / `context regs` / `context disasm` / `context stack` / `context backtrace` | Inspect current stop (or one pane) | `►` next insn; `*REG` changed |
| `ctx-quiet` / `ctx-slim` / `ctx-std` / `ctx-full` | Tune per-stop verbosity (`agent.gdb`) | Use `ctx-quiet` in loops |
| `regs` | Registers only | `—▸` recursive deref chain |
| `nearpc 12` / `pdisass 12` | Disassembly around `$pc` | `✔` taken / `✘` not taken |
| `bt` | Call stack | Frame `#0` is current frame |
| `retaddr` | Saved return addresses on stack | Highlights code-section pointers |
| `canary` | Stack canary value & stack slot | Least-significant byte is `00` |
| `info frame` | Saved `rip`/`rbp` addresses for current frame | Exact stack slot addresses |
| `procinfo` / `pid` | Process metadata, open FDs, PID | Low–medium |

## 4. Memory & Search

| Command | Purpose | Cost / Note |
|---|---|---|
| `vmmap` / `vmmap libc` / `vmmap <addr>` | Virtual memory mappings | **Filter by name/addr** when large; use `-n 0` if full map needed |
| `xinfo <addr>` | Mapping ownership + offset from base/page/symbol | Low; ideal for crash triage |
| `telescope <addr> [n]` | Recursive pointer dereference (default `n=8`) | Low–medium |
| `stack [n]` | Shorthand for `telescope $sp n` | Low–medium |
| `hexdump <addr> <len>` | Hex + ASCII dump | **Always pass `<len>`** (e.g. `64`) |
| `x/8gx <addr>` / `x/s <addr>` / `x/5i $pc` | Native GDB memory / string / instruction exam | Low |
| `search -t string 'flag' [mapping]` | Search ASCII string in memory | Scope to `[mapping]` when possible |
| `search -8 0xdeadbeef [mapping]` / `search -x 4142` | Search 8-byte int / raw hex bytes | Medium |
| `distance <a> <b>` | Signed/hex offset between two addresses | Low |
| `p/x <expr>` / `p &sym` / `info symbol <addr>` | Expression eval & address-to-symbol lookup | Low |
| `dump binary memory /tmp/x.bin <start> <end>` | Export large region for offline shell/Python analysis | Zero stdout bloat |
| `set {long}0x4040a0 = 0x41` / `set $rax = 0` | Patch memory or registers for hypothesis testing | Low |

## 5. Binary & Module Info

| Command | Purpose |
|---|---|
| `checksec` | RELRO, Canary, NX, PIE, FORTIFY summary |
| `got` / `gotplt` / `plt` | GOT entries and resolved vs. lazy PLT targets |
| `piebase` / `mbase <name>` / `libc` / `ld` | Module base addresses (use `mbase <name>` under custom `ld-linux`) |
| `elfsections` | ELF section table |
| `info functions <regex>` / `info variables <regex>` | Symbol lookup — **always supply `<regex>`** |
| `rop --grep 'pop rdi'` | Gadget search (slow; always filter with `--grep`) |
| `aslr` | Show or toggle GDB's `disable-randomization` setting |

## 6. glibc Heap (ptmalloc)

Check `bins` first for global free-list state, then count chunks with
`pipe heap | grep -c Allocated` before dumping the full heap.

| Command | Purpose | Output Cost |
|---|---|---|
| `arena` / `arenas` | `main_arena` metadata & thread arenas | Low |
| `bins` | Summary of tcache, fast, unsorted, small, and large bins | Medium |
| `tcachebins` / `fastbins` / `unsortedbin` | Single bin category | Low |
| `heap` | Walk all chunks in active arena | **High on large heaps** |
| `vis_heap_chunks <n> [addr]` | Visual chunk layout (**always pass `<n>`**, e.g. `10`) | Medium–high |
| `malloc_chunk <addr>` | Decode single chunk header (`size`, flags, `fd`/`bk`) | Low |
| `find_fake_fast <addr>` | Locate valid fake fastbin size fields near `<addr>` | Medium |
| `try_free <addr>` | Dry-run `free()` security checks and report failing check | Medium |
| `mp` / `top_chunk` | `mp_` malloc parameters / current top chunk | Low |

**Reading `bins` output:**
Entries display as `0x20 [  2]: 0x5555...2a0 —▸ 0x5555...2c0 ◂— 0`, where `[  2]` is the count.
On glibc ≥ 2.32, pwndbg automatically demangles safe-linked tcache `next` pointers. A chain
pointing outside `[heap]` or tagged `[corrupted]` signals corrupted heap metadata.

## 7. Utilities & Filtering

- **Crash offsets:** `cyclic 200` generates a De Bruijn pattern; at crash run `cyclic -l $rsp`
  or `cyclic -l 0x6161616c` to get exact byte offset.
- **Process context:** `errno`, `argv`, `envp`.
- **Signal & fork handling:**
  - `handle SIGALRM ignore nostop noprint` — stop challenge timers from killing the process mid-inspection.
  - `set follow-fork-mode child` / `set detach-on-fork off` — trace forked children.
- **In-GDB filtering (`pipe`, GDB ≥ 12):** `pipe info functions | grep -i read`,
  `pipe heap | grep -c Allocated`, `pipe vmmap | grep rw-p`.
- **Large outputs:** `$P cmd -n 250 'heap'` or `$P cmd -n 0 'vmmap'` overrides the 80-line cap;
  otherwise run `$P last 1,100p` or search the `last.out` path printed with the truncation message.
