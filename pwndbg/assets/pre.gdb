# pre.gdb — loaded via `-ix` BEFORE ~/.gdbinit and BEFORE opening any binary.
# Silences debuginfod prompts/warnings and interactive pagers before GDB reads symbols.

python
import gdb

for _c in (
    "set debuginfod enabled off",
    "set pagination off",
    "set confirm off",
):
    try:
        gdb.execute(_c, to_string=True)
    except gdb.error:
        pass
end
