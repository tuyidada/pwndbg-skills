# agent.gdb — loaded by scripts/pwndbg.sh *after* ~/.gdbinit (which loads pwndbg).
# Goal: deterministic, non-interactive, low-token output for an AI driving gdb via tmux.
# Every setting is applied in a try-block so an unknown option (old gdb / old pwndbg)
# never aborts the rest of the profile.

python
import gdb

_already = getattr(gdb, "_agent_gdb_loaded", False)
_AGENT_SETTINGS = [
    # --- never block on interactive prompts ---
    "set pagination off",
    "set height 0",
    "set width 0",
    "set confirm off",
    "set debuginfod enabled off",
    "set breakpoint pending off",      # fail loudly on typos / missing symbols in stripped binaries
    "set verbose off",
    # --- readable, compact output ---
    "set disassembly-flavor intel",
    "set print asm-demangle on",
    "set print elements 64",
    "set print repeats 16",
    "set history save on",
    "set history filename ~/.gdb_history_agent",
    # --- pwndbg: slim context printed on every stop ---
    "set show-tips off",
    "set context-sections regs disasm code stack backtrace",
    "set context-disasm-lines 8",
    "set context-code-lines 8",
    "set context-stack-lines 8",
    "set context-backtrace-lines 4",
    "set context-max-threads 2",
    "set context-clear-screen off",
]

for _c in _AGENT_SETTINGS:
    try:
        gdb.execute(_c, to_string=True)
    except gdb.error as _e:
        if not _already:
            print("[agent.gdb] skipped: %s (%s)" % (_c, _e))

import os

class _MBaseCmd(gdb.Command):
    """Find lowest base address of a mapping: mbase <substring>"""
    def __init__(self):
        super().__init__("mbase", gdb.COMMAND_STATUS)

    @staticmethod
    def find_base(substr):
        inf = gdb.selected_inferior()
        if not inf or inf.pid <= 0:
            raise gdb.GdbError("mbase: The program is not being run.")
        entries = []
        maps_path = "/proc/%d/maps" % inf.pid
        try:
            with open(maps_path, "r") as f:
                for line in f:
                    parts = line.strip().split(None, 5)
                    if len(parts) < 6:
                        continue
                    entries.append((int(parts[0].split("-")[0], 16), parts[5]))
        except OSError:
            out = gdb.execute("info proc mappings", to_string=True)
            for line in out.splitlines():
                parts = line.strip().split()
                if len(parts) >= 5 and parts[0].startswith("0x"):
                    entries.append((int(parts[0], 16), parts[-1]))
        # Exclude kernel pseudo-mappings ([vvar_vclock], [vdso], [stack], [heap], etc.)
        # unless the caller explicitly asked for a bracketed pseudo-mapping.
        if not substr.startswith("["):
            entries = [(a, p) for a, p in entries if not (p.startswith("[") and p.endswith("]"))]

        if "/" in substr:
            # Caller passed a path/suffix (e.g. `/clock`, `./clock`, `/dir/clock`):
            # match only full path or path suffix, never a parent directory of another lib.
            norm = substr[1:] if substr.startswith("./") else substr
            matches = [(a, p) for a, p in entries if p == norm or p.endswith(norm)]
        else:
            # Bare name (e.g. `clock`, `libc`): match ONLY against basename so parent dirs
            # like `/dir/clock/ld-linux-x86-64.so.2` never false-match `clock`.
            matches = [(a, p) for a, p in entries if os.path.basename(p) == substr]
            if not matches:
                matches = [(a, p) for a, p in entries if substr in os.path.basename(p)]

        if not matches:
            raise gdb.GdbError(
                "mbase: Cannot find mapping '%s' (if started via ld-linux at starti, continue until target is mapped or use patchelf)." % substr
            )
        best_addr, best_path = min(matches, key=lambda x: x[0])
        return best_addr, best_path

    def invoke(self, arg, from_tty):
        substr = arg.strip()
        if not substr:
            raise gdb.GdbError("usage: mbase <mapping-substring>")
        base, path = self.find_base(substr)
        gdb.set_convenience_variable("mbase", base)
        print("mbase(%s) = %#x  [%s]  (stored in $mbase)" % (substr, base, path))

class _BMapCmd(gdb.Command):
    """Set breakpoint at <mapping-base> + <rva>: bmap <mapping-substring> <rva>"""
    def __init__(self):
        super().__init__("bmap", gdb.COMMAND_BREAKPOINTS)

    def invoke(self, arg, from_tty):
        parts = arg.strip().split()
        if len(parts) != 2:
            raise gdb.GdbError("usage: bmap <mapping-substring> <rva>")
        substr, rva_s = parts
        base, path = _MBaseCmd.find_base(substr)
        try:
            rva = int(rva_s, 0)
        except ValueError:
            raise gdb.GdbError("bmap: Invalid rva '%s'" % rva_s)
        addr = base + rva
        print("bmap: %s (%#x) + %#x -> %#x" % (path, base, rva, addr))
        gdb.execute("break *%#x" % addr)

if not _already:
    _MBaseCmd()
    _BMapCmd()

gdb._agent_gdb_loaded = True
if not _already:
    print("[agent.gdb] profile loaded (ctx-quiet / ctx-slim / ctx-std / ctx-full | mbase / bmap)")
end

# ---- context profiles: switch verbosity in one command ----
# ctx-quiet : nothing printed on stop (use when stepping in loops / many breakpoints)
# ctx-slim  : registers + disasm only
# ctx-std   : the default agent profile above
# ctx-full  : pwndbg defaults-ish (expensive; use once to get the big picture)
define ctx-quiet
  set context-sections ''
end
define ctx-slim
  set context-sections regs disasm
  set context-disasm-lines 6
end
define ctx-std
  set context-sections regs disasm code stack backtrace
  set context-disasm-lines 8
  set context-stack-lines 8
end
define ctx-full
  set context-sections regs disasm code stack backtrace expressions threads last_signal
  set context-disasm-lines 12
  set context-stack-lines 16
end
