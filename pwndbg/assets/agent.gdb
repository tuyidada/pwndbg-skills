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

gdb._agent_gdb_loaded = True
if not _already:
    print("[agent.gdb] profile loaded (ctx-quiet / ctx-slim / ctx-std / ctx-full)")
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
