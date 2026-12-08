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
`pwndbg.sh cmd` 记录发送前的绝对行号（history_size + cursor_y），等新 prompt 出现后只截取中间那段，
超过 80 行自动截断并把全文存到 `last.out`，需要时用 `rg`/`sed` 精确查，而不是重跑命令。

## 0. 前置条件

- Linux / WSL / macOS（gdb 需 Linux 目标），已装 `tmux`、`gdb`、pwndbg（`~/.gdbinit` 里 source 了 pwndbg）。
- 附加到已有进程需要 `kernel.yama.ptrace_scope=0` 或 root；报 `ptrace: Operation not permitted` 时告诉用户，不要自行改系统设置。
- 下文 `P` 指 `<本 skill 目录>/scripts/pwndbg.sh`，先 `chmod +x` 一次。

## 1. 核心循环

```bash
P=./pwndbg/scripts/pwndbg.sh
$P start ./chall                 # 建 session + 启动 gdb（自动加载 assets/agent.gdb）
$P cmd 'checksec'                # 一次一条 gdb 命令，只返回这条命令的输出
$P cmd 'break *main+42'
$P cmd -T 3 'run'                # 可能等输入的命令给短超时
$P status                        # prompt | running | pager | confirm | dead | none
$P stop                          # 结束
```

启动后**必须**把监视命令告诉用户（`start` 会打印）：
`tmux -S /tmp/claude-tmux-sockets/claude.sock attach -r -t agent-pwndbg`（`-r` 只读，避免误按键）。

### 退出码 = 下一步动作

| 码 | 含义 | 你该做什么 |
|---|---|---|
| 0 | 回到 `pwndbg>` | 读输出，继续 |
| 2 | 超时仍在运行 | 见 §4「什么时候打断」 |
| 3 | 分页器 `--Type <RET>` | `$P keys q Enter`，然后 `cmd 'set pagination off'` |
| 4 | `(y or n)` 确认 | `$P keys y Enter` / `keys n Enter` |
| 5 | gdb 窗口已退出 | `$P tail 30` 看原因，再 `start` |
| 6 | 拒绝发送（不在 prompt） | 先处理当前状态，**不要**强行 send-keys |

### 规则

1. **一次一条命令**，不要用 `;` 或换行拼多条；等返回码再决定下一步。
2. 只用 `cmd` 发 gdb 命令；`input` 只用于被调程序正在等 stdin 时；`keys` 只用于控制键/应答。
3. 别 attach、别 `kill-server`、别动非 `agent-` 前缀的 session（继承 tmux-guide 约定）。
4. 输出被截断时：`rg -n 'pattern' /tmp/claude-tmux-sockets/agent-pwndbg.state/last.out` 或 `$P last 120,180p`，**不要**加大窗口重跑。
5. 每次停下 pwndbg 都会自动打印 context；agent.gdb 已精简为 `regs disasm code stack backtrace`、每段≤8行。

## 2. 命令优先级（先用便宜的、信息密度高的）

按"先全局、再定位、后细节"的顺序。完整清单与输出解读见 [references/commands.md](references/commands.md)。

| 目的 | 首选 | 避免 |
|---|---|---|
| 二进制概况 | `checksec`、`info functions <regex>`、`got` | 不带过滤的 `info functions`（几千行） |
| 内存布局 | `vmmap`、`vmmap <addr>`、`xinfo <addr>` | `info proc mappings`（无权限/着色） |
| 当前状态 | `context`（或 `ctx-slim` 后 `context`） | 连续多次 `info registers` |
| 看内存 | `telescope <addr> 12`、`hexdump <addr> 64`、`x/8gx` | `x/1000gx`、无长度的 hexdump |
| 指针归属 | `xinfo`、`telescope`（自动解引用链） | 手算偏移 |
| 反汇编 | `nearpc 12`、`disass <func>` 前先确认函数不大 | 对 libc 大函数 `disass` |
| 控制流 | `break *addr` / `b func`、`nextcall`、`nextret`、`stepuntilasm <mnem>`、`finish` | 用 `si` 循环几百次 |
| 堆 | `heap`（先看 chunk 数量）、`bins`、`vis_heap_chunks <n>`、`malloc_chunk <addr>`、`try_free <addr>` | 大堆上直接 `vis_heap_chunks` 不限数量 |
| 搜索 | `search -t string 'xxx'`、`search -8 0x... <mapping>` | 全地址空间无类型搜索 |
| 偏移 | `cyclic 200` / `cyclic -l <value>`、`distance a b`、`p/x $rsp - <addr>` | 手数字节 |
| 符号/基址 | `piebase`、`libc`、`p &symbol`、`info symbol <addr>` | 猜基址 |

**降噪技巧**
- 单步很多次 / 断点在循环里：先 `cmd ctx-quiet`，结束后 `cmd ctx-std`；需要时手动 `context regs` 或 `context disasm`。
- 只看一段 context：`context stack` / `context regs`。
- 条件断点替代反复 continue：`break *0x401234 if $rdi == 0x10`，或 `commands` 里 `silent` + `printf` + `continue`（见 commands.md）。
- 需要大段数据时用 `pipe`/`dump` 落盘再在 shell 里用 `rg`：`cmd 'dump binary memory /tmp/m.bin $rsp $rsp+0x400'`。

## 3. 解读输出（重点看什么）

- **停止原因**在输出最前面：`Breakpoint N, 0x...`、`Program received signal SIGSEGV`、`[Inferior 1 (process X) exited normally/with code NN]`。
  先读这一行再看 context。
- **DISASM 段**：`►` 指向**即将执行**的指令；条件跳转后会标 `✔`/`✘`（是否跳转）；`call` 会标出解析后的参数。
- **REGS 段**：被上一步修改的寄存器会被标记（`*RAX`）；值后面的 `—▸` 是解引用链，末尾是字符串/符号/指令。
- **STACK 段**：每行 `偏移│地址 —▸ 值`，`◂— ` 后面是最终值；看到 `__libc_start_call_main+NN` 一类就是返回地址。
- **vmmap 颜色/标记**：capture 后颜色丢失，以权限列 `r-xp / rw-p` 与路径判断：`[heap] [stack] libc.so.6 ld-linux` 及二进制本体。
- **SIGSEGV 定位三步**：`context disasm` 看 `►` 处访存操作数 → `xinfo <那个地址>` 判断是否未映射/权限不符 → `bt` / `context backtrace` 找调用者。
- **heap 输出**：`Allocated chunk | PREV_INUSE`、`Free chunk (tcachebins)` 等；`bins` 里 `tcachebins` / `fastbins` / `unsortedbin` 链为 `0x..  —▸ 0x..  ◂— 0`；
  出现 `[corrupted]` 或链指向非 heap 地址时说明元数据被改写，报告给用户。
- 输出里出现 `Cannot access memory at address` = 地址未映射或已 unmap；`<optimized out>` = 无调试信息，改看寄存器。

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

必须打断（`$P int` 或 `keys q Enter`）的情况：
- 输出刷屏（巨型 hexdump、无限递归打印、`search` 结果爆炸）。
- 程序被 `alarm()` 之类计时器即将杀死而你还需要现场：先 `int`，再 `cmd 'handle SIGALRM ignore'` 或在启动时就设置。
- 已经等了两轮 `wait` 仍无进展。

不要打断的情况：
- 程序刚 `run`/`continue` 后在等输入——这是正常的，喂输入即可。
- pwntools 正在 `gdb.attach` 的等待期（脚本在等 tracer 附加，gdb 窗口正在加载符号）。

## 5. 与 pwntools 共享会话

详见 [references/pwntools.md](references/pwntools.md)。要点：

```python
from pwn import *
context.terminal = ['/abs/path/to/pwndbg/scripts/pwndbg.sh', 'term']   # 关键：gdb 被拉进 agent-pwndbg:gdb
p = process('./chall')
gdb.attach(p, gdbscript='b *main+42\ncontinue')
```

- `term` 会在固定 session 里重建 `gdb` 窗口并预加载 agent.gdb；AI 用 `$P io 'python3 solve.py'` 跑脚本，再 `$P wait-gdb` 等新 gdb 窗口就绪 → `$P cmd ...`。
- 程序 IO 归 pwntools，gdb 窗口里只有调试信息——这是最干净的分工。
- 脚本跑在同一 session 的 `io` 窗口：`$P io 'python3 solve.py'`（`io-tail` 看脚本输出，`io-keys C-c` 中断脚本）；脚本里用 `pause()` 做同步点，AI 在 gdb 侧看完再 `$P io ''`（回车）放行。
- 交互式 python 必须带 `PYTHON_BASIC_REPL=1`（继承 tmux skill 规则）。

## 6. 常见坑

- `start` 时 session 已存在会**复用**（不会重启）；需要干净环境先 `stop`。
- 首次加载 pwndbg 较慢，`start` 默认等 30s；超时就 `$P wait -T 30`。
- 程序 fork：先 `cmd 'set follow-fork-mode child'` / `'set detach-on-fork off'` 再运行。
- 关闭 ASLR 是 gdb 默认行为（`disable-randomization on`）；与远程/pwntools 普通运行的地址不同，计算偏移时用 `piebase`/`libc` 基址相对值。
- 发送含 `$`、引号的命令：外层用单引号 `$P cmd 'p $rsp+8'`，脚本内部用 `send-keys -l` 原样发送。
- 想让用户接手：给出 attach 命令（去掉 `-r`），并提醒用户 detach 用 `Ctrl+b d`，不要在里面 `quit`。

## 7. 收尾

调试结束：`$P stop`（会 quit gdb 并 kill `agent-pwndbg`）。不清理其它 session。向用户汇报结论时引用关键输出行（停止原因、地址、寄存器值），不要贴整段 context。
