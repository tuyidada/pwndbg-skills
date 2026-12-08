# 与 pwntools 共享同一个调试会话

目标：pwntools 脚本负责**程序 IO**，pwndbg 负责**观察和控制**，两者都在 `agent-pwndbg` 这个 tmux session 里，
AI 用同一套 `pwndbg.sh` 命令操作，人类用一条 attach 命令就能看到全部。

```
agent-pwndbg
├─ io  : python3 solve.py   ← $P io / io-keys / io-tail
└─ gdb : pwndbg             ← $P cmd / batch / wait / int（由 pwntools 通过 context.terminal 拉起）
```

## 1. 接入方式：`context.terminal` 钩子

pwntools 拉起调试器时执行 `context.terminal + [调试器命令行或临时 wrapper 脚本]`。把 terminal 指向 `pwndbg.sh term`：

```python
from pwn import *

PWNDBG_DIR = '/abs/path/to/pwndbg'
context.terminal = [f'{PWNDBG_DIR}/scripts/pwndbg.sh', 'term']
context.gdb_binary = f'{PWNDBG_DIR}/scripts/pwndbg-gdb'  # 推荐默认加上，零魔法稳定加载 pre.gdb + agent.gdb
context.binary = elf = ELF('./chall')
```

`term` + `pwndbg-gdb` 做的事：
1. 若 session 不存在就创建（含 `io` 窗口）；
2. `pwndbg-gdb` 直接保证任何 pwntools 版本在启动 gdb 时都会注入 `DEBUGINFOD_URLS=""`、`PWNDBG_NO_AUTOUPDATE=1`、`-ix assets/pre.gdb` 与 `-x assets/agent.gdb`（先于 pwntools 自己的 gdbscript 生效）；即使脚本只配了 `context.terminal`，`term` 也会自动拦截 shell wrapper 和 Python `os.execve`/`ctypes` wrapper 完成注入；
3. 杀掉旧的 `gdb` 窗口并新建一个（history 从 0 开始，增量读取不受干扰）；
4. **保持自身存活**并监听该 tmux pane（stdio 已重定向到 `/dev/null`）：当 pwntools 的 `wait_for_debugger(pid, gdb_pid)` 轮询 `gdb_pid` 时不会提前退出误报 `debugger exited!`；当 gdb 窗口退出、脚本退出或收到 `SIGTERM` 时自动干净退出，不残留后台进程。

> 必须使用绝对路径；`term` 使用与 AI 相同的 socket（`$CLAUDE_TMUX_SOCKET_DIR/claude.sock`），
> 若脚本运行环境里改了这个变量，需与 AI 侧保持一致。

## 2. 三种挂载姿势

### a) 附加到运行中的进程（最常用）
```python
p = process(elf.path)
gdb.attach(p, gdbscript='''
breakrva 0x1234
continue
''')
p.sendlineafter(b'> ', b'1')
```
- `gdb.attach` 会阻塞到 gdb 真正附加上目标进程（`TracerPid != 0`）为止，之后脚本继续往下跑。
- PIE 二进制优先用 `breakrva <rva>`；非 PIE 用 `b *0x401234`；有符号无 DWARF 用 `b *&main` 或 `b *((char*)&main + 42)`（不要写 `b *main+42`，无 DWARF 时 `b main` 也可能报 `Function "main" not defined`）。
- **自定义 loader / libc 场景**：若用 `process(['./ld-linux-x86-64.so.2', '--library-path', '.', './clock'])` 启动，`piebase` 和 `breakrva` 指向的是 `ld-linux` 而不是 `./clock`！首选对副本 `patchelf --set-interpreter ./ld-linux-x86-64.so.2 --set-rpath . ./clock_patched`；若不改二进制，`gdb.attach` 附加后 `./clock` 已映射，直接在 `gdbscript` 中用 `bmap clock 0x25fe`（`agent.gdb` 内置命令，精确按目标映射名计算基址）。
- **原始二进制 payload（含 `\x00` / 控制字符 / 换行 / 长字节）**：不要通过 `$P input` / `$P io` 键盘输入，一律用 pwntools 的 `p.send(...)` / `p.sendline(...)` 走原生管道发送。

### b) 从第一条指令开始调试
```python
p = gdb.debug(elf.path, gdbscript='breakrva 0x1234\ncontinue')
```
pwntools 用 gdbserver 启动程序并停在入口（PIE 基址已映射），IO 仍走 `p`。适合 `ptrace_scope=1` 无法 `attach` 或需要在初始化前下断的场景。

### c) 用开关控制是否调试
```python
def start():
    if args.GDB:
        return gdb.debug(elf.path, gdbscript=GDBSCRIPT)
    return process(elf.path)
```
运行：`$P io 'python3 solve.py GDB'`；不带 `GDB` 即普通运行，方便对比。

## 3. AI 的协作节奏

```bash
$P io 'python3 solve.py GDB'      # 1. 在 io 窗口运行脚本（io 窗口在 start/term/io 时自动创建）
$P wait-gdb -T 40                 # 2. 等 pwntools 拉起「新的」gdb 窗口并出现 pwndbg>（首次加载符号较慢）
$P cmd 'context'                  # 3. 观察现场
$P cmd 'continue'                 # 4. 放行；若返回 2，说明程序在等 pwntools 发数据
$P io-tail 20                     # 5. 看脚本侧进度 / 报错
```

> **为什么用 `wait-gdb` 而不是 `wait`**：
> - 上一轮的 gdb 窗口可能还停在旧 prompt 上，`wait` 会立刻返回旧输出；`wait-gdb` 记住 `io` 发送前的 gdb pane id，只认新建的窗口。
> - `wait-gdb` 会自动检测 `ptrace: Operation not permitted` / `ptrace: No such process` / `Could not attach` / `gdbscript` 报错，**失败时返回 RC=7**（不再静默返回 0）。
> - 如果 `gdbscript` 末尾写了 `continue` 且目标停在 `read()` 等待脚本输入，`wait-gdb` 超时返回 RC=2 是正常现象，此时看 `$P io-tail 20` 驱动脚本即可。

同步点：在脚本中关键位置放 `pause()`（pwntools 内置，等待回车）。流程：
脚本停在 `pause()` → AI 在 gdb 侧 `cmd` 观察/改内存 → `$P cmd 'continue'`（返回 2 正常）→ `$P io ''` 发回车放行脚本 → `$P wait` 等下一个断点。

> 注意：gdb 停在断点时被调进程是冻结的，脚本里的 `recv*` 会一直等。脚本侧看起来"卡住"时，先查 `$P status`，
> 如果是 `prompt`，说明是 gdb 停着，需要 `continue`。

## 4. 交互式脚本 / REPL

想边调边手动发数据，在 io 窗口开交互式 python：

```bash
$P io 'PYTHON_BASIC_REPL=1 python3 -i solve.py GDB'
$P io "p.sendline(b'AAAA')"
$P io 'print(p.recvline())'
```
`PYTHON_BASIC_REPL=1` 必须带上（新版 REPL 会干扰 send-keys，见 tmux skill）。

## 5. 故障排查

| 现象 | 原因 / 处理 |
|---|---|
| `wait-gdb` 返回 RC=7，报 `ptrace: Operation not permitted` | `ptrace_scope` 限制；告诉用户执行 `echo 0 \| sudo tee /proc/sys/kernel/yama/ptrace_scope` 或改用 `gdb.debug` |
| `wait-gdb` 返回 RC=7，报 `ptrace: No such process` | 目标进程在 attach 完成前就已退出；在 `gdb.attach` 之后加 `pause()` 或先检查程序是否立刻崩溃/退出 |
| `wait-gdb` 返回 RC=5（no new gdb window） | `term` 没被调用：`$P io-tail 30` 看脚本报错，检查 `context.terminal` 是否绝对路径且已 `chmod +x` |
| `wait-gdb` 提示 `warning: agent.gdb was not auto-loaded` | 极少数自定义包装未被识别；在脚本中加 `context.gdb_binary = '/abs/path/to/pwndbg/scripts/pwndbg-gdb'`，或手动 `$P cmd 'source /abs/path/agent.gdb'` |
| 每次运行旧 gdb 被杀 | 设计如此：固定窗口只保留一个调试会话，保证增量读取正确 |
| 脚本退出后 gdb 窗口显示 `Pane is dead` | 被调进程结束、gdb 随之退出；再次运行脚本即可重建 |
