---
name: pwndbg
description: |
  通过固定命名的 tmux session 驱动 pwndbg/gdb（真实 TTY），用 send-keys 发命令、capture-pane 只读取增量输出，
  并可与 pwntools 脚本共享同一个调试会话。TRIGGER：用户要求用 gdb/pwndbg 调试 ELF、分析崩溃/段错误、
  查看寄存器/栈/堆/内存映射、单步跟踪、下断点、给 pwntools 脚本挂调试器（gdb.attach / gdb.debug）、CTF 二进制题调试。
  依赖 tmux skill 的 socket 约定（$CLAUDE_TMUX_SOCKET_DIR/claude.sock）与 tmux-guide 的 agent- 前缀约定。
---

# pwndbg Skill

把 pwndbg 跑在**固定命名**的 tmux session `agent-pwndbg` 里，AI 永不 attach，只通过
[`scripts/pwndbg.sh`](scripts/pwndbg.sh) 发命令、读**本条命令新增的输出**。

```
tmux socket: $CLAUDE_TMUX_SOCKET_DIR/claude.sock   (默认 /tmp/claude-tmux-sockets/claude.sock)
session    : agent-pwndbg
  ├─ window "io"  : 普通 shell，跑 pwntools 驱动脚本 / 被调程序的 IO
  └─ window "gdb" : pwndbg（每次 start / pwntools 拉起都是全新窗口）
```

为什么不用裸 `capture-pane -S -200`：每次都会重复读入旧的 context，token 成倍浪费。
`pwndbg.sh cmd` 记录发送前的绝对行号（history_size + cursor_y），等新 `pwndbg>` 出现后只截取增量输出、自动剥离首行 `pwndbg>...` 命令回显，超过 80 行自动截断并把全文存到 `last.out`（需要时用 `rg`/`last` 精确查，不要重跑）。

## 0. 前置条件

- Linux / WSL / macOS（gdb 需 Linux 目标），已装 `tmux`、`gdb`、pwndbg（`~/.gdbinit` 里 source 了 pwndbg）。
- 附加到已有进程需要 `kernel.yama.ptrace_scope=0` 或 root；报 `ptrace: Operation not permitted` 时告诉用户，不要自行改系统设置。
- 下文 `P` 指 `<本 skill 目录>/scripts/pwndbg.sh`，先 `chmod +x` 一次（如需 `scripts/pwndbg-gdb` 也一并 `chmod +x`）。

## 1. 核心循环

```bash
P=./pwndbg/scripts/pwndbg.sh
$P start ./chall                 # 建 session + 启动 gdb（切换新目标时加 -f 或先 stop）
$P cmd 'checksec'                # 一次一条 gdb 命令，仅返回纯输出（不含命令回显）
$P cmd 'starti'                  # PIE / 无 DWARF / stripped 通用：先停在入口加载基址
$P cmd 'breakrva 0x1234'         # PIE 相对偏移下断（自定义 ld-linux 启动时改用 bmap <目标名> <rva>）
$P cmd -T 3 'continue'           # 可能等输入的命令给短超时
$P input -e '(> |Size:)' '1'     # 菜单交互：匹配下个提示秒返 RC=0（或用 -W 不等待；期望断下时不加 -e）
$P status                        # prompt | running | pager | confirm | dead | none
$P stop                          # 结束
```

启动后**必须**把监视命令告诉用户（`start` 会打印）：
`tmux -S /tmp/claude-tmux-sockets/claude.sock attach -r -t agent-pwndbg`（`-r` 只读，避免误按键）。

### 退出码 = 下一步动作

| 码 | 含义 | 你该做什么 |
|---|---|---|
| 0 | 回到 `pwndbg>` 且命令正常 | 读输出，继续 |
| 2 | 超时仍在运行 | 见 §4「什么时候打断」 |
| 3 | 分页器 `--Type <RET>` | `$P keys q Enter`，然后 `cmd 'set pagination off'` |
| 4 | `(y or n)` 确认 | `$P keys y Enter` / `keys n Enter` |
| 5 | gdb 窗口已退出或缺失 | `$P tail 30` 看原因，再 `start` |
| 6 | 拒绝发送（当前状态不匹配） | 先查 `$P status` 处理当前状态，**不要**强行 send-keys |
| 7 | GDB 命令报错或 attach 失败 | 读报错信息修正命令/地址（勿当成成功继续往下走） |
| 8 | 会话锁超时（`PWNDBG_LOCK_TIMEOUT`） | 另有调用占用 gdb 会话，等其结束或用 `$P int` 打断 |

### 规则

1. **一次一条命令、串行调用**，不要用 `;` 拼多条，也**不要用 `&&` 直接串联可能返回 RC=2 的命令**（`cmd 'run'`/`continue`/`wait` 在目标停在自身 `> ` 提示符时返回 RC=2 属正常现象；自动化脚本需显式检查退出码，或对菜单提示符用 `$P wait -e '> '` / `$P input -e '> '` 使其返回 RC=0）。脚本内置 `flock` 会话锁防止并行调用导致 mark/输出串台（默认等 60s，超时返回 RC=8；`int`/`status`/`tail`/`last`/`term` 不被 gdb 锁阻塞，`io` 用独立锁不会与 `wait` 死锁）。
2. 需要多行 GDB 块（`commands ... end`、`define ... end`、`python ... end`）时用 `$P batch <<'EOF' ... EOF`（通过 `source` 原子执行），**不要**手动进入交互式 `>` 子提示符。
3. 只用 `cmd`/`batch` 发 gdb 命令；`input` 仅用于被调程序等待**可打印 ASCII 文本**输入时（菜单导航用 `-e '<提示正则>'` 或 `-W` 秒返 RC=0，避免每行盲等超时；含 NUL / 控制字符 / 换行 / 长原始二进制 payload **严禁**用 `input`/`io`，必须改用 pwntools 管道或 `run < payload.bin`）；`keys` 只用于控制键/应答。
4. 别 attach、别 `kill-server`、别动非 `agent-` 前缀的 session（继承 tmux-guide 约定）。
5. 输出默认超过 80 行截断（防大输出爆上下文）；查看大段 `heap`/`vmmap`/`list` 时，优先用 `rg -n 'pattern' /tmp/claude-tmux-sockets/agent-pwndbg.state/last.out` 或 `$P last 120,180p`，确需一次看全则加 `-n 250` 或 `-n 0`（不截断）。
6. `start` 启动时会自动通过 `-ix assets/pre.gdb` + `DEBUGINFOD_URLS=""` 关闭 debuginfod 警告，并加载 `assets/agent.gdb`（精简 context 为 `regs disasm code stack backtrace`、每段≤8行）；`start` 仅打印有效启动信息，完整原始日志在 `last.out`。

## 2. 命令优先级（先用便宜的、信息密度高的）

按"先全局、再定位、后细节"的顺序。完整清单与输出解读见 [references/commands.md](references/commands.md)。

| 目的 | 首选 | 避免 |
|---|---|---|
| 二进制概况 | `checksec`、`info functions <regex>`、`got` | 不带过滤的 `info functions`（几千行） |
| 断点（无 DWARF/stripped/自定义 loader） | PIE：`starti` → `breakrva 0x1234`；自定义 `ld-linux` 启动：`bmap <目标名> 0x1234`（或先 `patchelf`）；非 PIE：`break *0x401234`；有符号无 DWARF：`break *&main` / `break *((char*)&main + 42)` | 直接 `break *main+42`（无 DWARF 报 `has unknown type`）；无 DWARF 直接 `break main`；自定义 `ld-linux` 启动时直接用 `piebase`/`breakrva`（会指到 `ld-linux`！） |
| 内存布局 | `vmmap`、`vmmap <addr>`、`xinfo <addr>` | `info proc mappings`（无权限/对齐差） |
| 当前状态 | `context`（或 `ctx-slim` 后 `context`） | 连续多次 `info registers` |
| 看内存 | `telescope <addr> 12`、`hexdump <addr> 64`、`x/8gx` | `x/1000gx`、无长度的 hexdump |
| 指针归属 | `xinfo`、`telescope`（自动解引用链） | 手算偏移 |
| 反汇编 | `nearpc 12`、`disass <func>` 前先确认函数不大 | 对 libc 大函数 `disass` |
| 控制流 | `breakrva` / `break *addr`、`nextcall`、`nextret`、`stepuntilasm <mnem>`、`finish` | 用 `si` 循环几百次 |
| 堆 | `bins`、`pipe heap \| grep -c Allocated`、`vis_heap_chunks <n>`、`malloc_chunk <addr>`、`try_free <addr>` | 大堆上直接 `vis_heap_chunks` 不限数量 |
| 搜索 | `search -t string 'xxx'`、`search -8 0x... <mapping>` | 全地址空间无类型搜索 |
| 偏移 | `cyclic 200` / `cyclic -l <value>`、`distance a b`、`p/x $rsp - <addr>` | 手数字节 |
| 符号/基址 | `piebase`、`mbase <目标名>`（自定义 loader 下取真实基址）、`libc`、`p &symbol`、`info symbol <addr>` | 猜基址或在 `ld-linux` 下误信 `piebase` |

**降噪技巧**
- 单步很多次 / 断点在循环里：先 `cmd ctx-quiet`，结束后 `cmd ctx-std`；需要时手动 `context regs` 或 `context disasm`。
- 只看一段 context：`context stack` / `context regs`。
- 条件断点替代反复 continue：`break *0x401234 if $rdi == 0x10`，或用 `$P batch` 挂 `silent` + `printf` + `continue`（见 commands.md）。
- 需要大段数据时用 `dump` 落盘再在 shell 里分析：`cmd 'dump binary memory /tmp/m.bin $rsp $rsp+0x400'`。

## 3. 解读输出（重点看什么）

- **停止原因**在输出最前面：`Breakpoint N, 0x...`、`Program received signal SIGSEGV`、`[Inferior 1 (process X) exited normally/with code NN]`。先读这一行再看 context。
- **DISASM 段**：`►` 指向**即将执行**的指令；条件跳转后会标 `✔`/`✘`（是否跳转）；`call` 会标出解析后的参数。
- **REGS 段**：被上一步修改的寄存器会被标记（`*RAX`）；值后面的 `—▸` 是解引用链，末尾是字符串/符号/指令。
- **STACK 段**：每行 `偏移│地址 —▸ 值`，`◂— ` 后面是最终值；看到 `__libc_start_call_main+NN` 一类就是返回地址。
- **vmmap 权限/路径**：capture 后颜色丢失，以权限列 `r-xp / rw-p` 与路径判断：`[heap] [stack] libc.so.6 ld-linux` 及二进制本体。
- **SIGSEGV 定位三步**：`context disasm` 看 `►` 处访存操作数 → `xinfo <那个地址>` 判断是否未映射/权限不符 → `bt` / `context backtrace` 找调用者。
- **heap 输出**：`Allocated chunk | PREV_INUSE`、`Free chunk (tcachebins)` 等；`bins` 里 `tcachebins` / `fastbins` / `unsortedbin` 链为 `0x..  —▸ 0x..  ◂— 0`；出现 `[corrupted]` 或链指向非 heap 地址时说明元数据被改写，报告给用户。
- 输出里出现 `Cannot access memory at address`（RC=7）= 地址未映射或已 unmap；`<optimized out>` = 无调试信息，改看寄存器。

## 4. 什么时候该打断 / 等待（返回码 2 时的决策）

```
cmd 返回 2 (STILL RUNNING)
├─ 输出末尾是程序的提示语（"> " / "Input:" / 菜单）且无新输出 → 程序在等 stdin
│     ├─ 程序 IO 在 gdb 窗口（gdb 直接 run） → $P input 'xxx'
│     └─ 程序 IO 在 pwntools（gdb.attach/debug） → 去 io 窗口驱动脚本，再 $P wait
├─ 预期会命中断点、只是慢（大循环、sleep、网络） → $P wait -T 30（最多等 1-2 次）
├─ 输出在持续刷屏 / CPU 死循环 / 等待超过预期 → $P int（发 Ctrl-C，回到 prompt）
└─ 不确定 → $P tail 15 看现场，再决定；不要盲目 int
```

> 注：`PROMPT_RE` 仅匹配 `pwndbg>` / `(gdb)` / `gef➤`，不会把目标程序的 `> ` 提示符误判为 GDB prompt，因此目标停在 `> ` 读输入时 `status` 正确返回 `running`，`$P input` 可正常发送。

必须打断（`$P int` 或 `keys q Enter`）的情况：
- 输出刷屏（巨型 hexdump、无限递归打印、`search` 结果爆炸）。
- 程序被 `alarm()` 之类计时器即将杀死而你还需要现场：先 `int`，再 `cmd 'handle SIGALRM ignore nostop noprint'` 或在启动时就设置。
- 已经等了两轮 `wait` 仍无进展。

不要打断的情况：
- 程序刚 `run`/`continue` 后在等输入——这是正常的，喂输入即可。
- pwntools 正在 `gdb.attach` 的等待期（脚本在等 tracer 附加，gdb 窗口正在加载符号）。

## 5. 与 pwntools 共享会话

详见 [references/pwntools.md](references/pwntools.md)。要点：

```python
from pwn import *
PWNDBG_DIR = '/abs/path/to/pwndbg'
context.terminal = [f'{PWNDBG_DIR}/scripts/pwndbg.sh', 'term']   # gdb 自动进入 agent-pwndbg:gdb
context.gdb_binary = f'{PWNDBG_DIR}/scripts/pwndbg-gdb'          # 推荐默认配上，确保稳定注入 pre.gdb + agent.gdb
p = process('./chall')
gdb.attach(p, gdbscript='breakrva 0x1234\ncontinue')             # PIE 用 breakrva，非 PIE 用 b *0x401234
```

- 即使只配 `context.terminal`，`term` 也会自动拦截 pwntools 的 shell wrapper 与 Python `os.execve`/`ctypes` wrapper 并注入 `-ix pre.gdb -x agent.gdb`；同时配 `context.gdb_binary` 可彻底免去重写逻辑依赖，推荐默认两行一起写。
- `term` 会保持自身存活直到 gdb 窗口或脚本退出，避免 `wait_for_debugger` 误报 `debugger exited`。
- 脚本跑在同一 session 的 `io` 窗口：`$P io 'python3 solve.py'` → `$P wait-gdb -T 40`（`wait-gdb` 会等待**新建**的 gdb 窗口并检测 `ptrace` / attach 失败，失败时返回 RC=7）；脚本里用 `pause()` 做同步点，AI 在 gdb 侧看完再 `$P io ''`（回车）放行。
- 交互式 python 必须带 `PYTHON_BASIC_REPL=1`（继承 tmux skill 规则）。

## 6. 常见坑

- **自定义 loader / libc 启动陷阱**：用 `./ld-linux-x86-64.so.2 --library-path . ./chall` 启动时，Linux/GDB 认为主程序是 `ld-linux`，因此 `piebase` 返回 loader 基址、`breakrva` 会下到 loader 内（如 `_dl_catch_exception`）。首选对副本执行 `patchelf --set-interpreter ./ld-linux... --set-rpath . ./chall_patched`；若必须直接用 `ld-linux` 启动，须**等目标已映射后**再用 `agent.gdb` 内置的 `mbase <目标名>` / `bmap <目标名> <rva>`（已自动排除 `[vvar_vclock]`/`[vdso]`/`[stack]`/`[heap]` 等伪映射且只匹配文件名 basename，未映射时会报 RC=7；也可写带路径后缀的形式如 `mbase /clock`）。
- **二进制原始 payload**：`input` / `io` 走的是 tmux TTY（`send-keys`），无法安全发送 `\x00`、`\x03`/`\x04`、多行或 256B 原始字节；涉及二进制 payload 一律改用 pwntools（`p.send(...)`），或落盘后 `$P cmd 'run < /tmp/in.bin'`。
- **无 DWARF / stripped 断点**：无 DWARF 时 `break main` 也可能报 `Function "main" not defined.`，`break *main+42` 会报 `'main' has unknown type`，`disass main` 会报 `No symbol table is loaded.`（均为 RC=7）。PIE 一律优先 `starti` + `breakrva <rva>`（自定义 loader 用 `bmap`），非 PIE 用 `break *0x...`，有符号表无 DWARF 用 `break *&main` 或 `break *((char*)&main + 42)`；若 `info functions <regex>` 只返回表头无函数行，说明没有匹配符号，改用 `entry` 或 `objdump -d` 取 RVA。
- **切换目标**：`start` 遇到已存活的 gdb 窗口且参数不同时会拒绝执行（RC=6），防止静默复用旧目标；切换目标用 `$P start -f <新目标>` 或先 `$P stop`。
- 首次加载 pwndbg 较慢，`start` 默认等 30s；超时就 `$P wait -T 30`。
- 程序 fork：先 `cmd 'set follow-fork-mode child'` / `'set detach-on-fork off'` 再运行。
- 关闭 ASLR 是 gdb 默认行为（`disable-randomization on`）；与远程/pwntools 普通运行的地址不同，计算偏移时用 `piebase`/`libc` 基址相对值。
- 发送含 `$`、引号的命令：外层用单引号 `$P cmd 'p $rsp+8'`，脚本内部用 `send-keys -l` 原样发送。
- 想让用户接手：给出 attach 命令（去掉 `-r`），并提醒用户 detach 用 `Ctrl+b d`，不要在里面 `quit`。

## 7. 收尾

调试结束：`$P stop`（会 quit gdb 并 kill `agent-pwndbg`）。不清理其它 session。向用户汇报结论时引用关键输出行（停止原因、地址、寄存器值），不要贴整段 context。
