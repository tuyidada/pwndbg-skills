# pwndbg-skills

面向 AI Agent 的 **pwndbg / GDB 交互式调试技能集**，基于 `tmux` 真实 TTY 运行。

核心思路：把 `pwndbg` 跑在固定命名的 `tmux` session（`agent-pwndbg`）中，AI 通过封装脚本用 `send-keys` 发命令、用 `capture-pane` **只读取本条命令的新增输出**；Skill 文档则指导 AI「优先用哪些命令、如何解读输出、何时等待/喂输入/打断」。相比 MCP 封装，既保留了完整原生 `pwndbg` context 与 `pwntools` 同会话协作能力，又能显著压低 token 消耗。

## 目录结构

```text
pwndbg-skills/
├── README.md
├── tmux/                       # 基础 skill：私密 socket 约定与交互式 CLI 控制
│   ├── SKILL.md
│   └── scripts/
│       ├── find-sessions.sh
│       ├── shared-session.sh  # 人机共享 pane：控制权、代次、守卫输入/抓屏、attach 命令
│       └── wait-for-text.sh
├── tmux-guide/                 # 后台任务规范：agent- 前缀、禁 attach、禁 kill-server
│   └── SKILL.md
└── pwndbg/                     # 核心 skill：固定会话 pwndbg 驱动 + 调试策略
    ├── SKILL.md                # AI 调试主指引（工作流、退出码、命令优先级、打断决策）
    ├── scripts/
    │   ├── pwndbg.sh           # 唯一 CLI 入口（增量读取、状态机、flock 锁、pwntools 钩子）
    │   └── pwndbg-gdb          # pwntools context.gdb_binary 封装（稳定预加载 profile）
    ├── assets/
    │   ├── pre.gdb             # -ix 预加载：读符号前关闭 debuginfod / 分页 / 确认
    │   └── agent.gdb           # -x 加载：精简 context + ctx-quiet/slim/std/full 切换
    └── references/
        ├── commands.md         # 按 token 成本排序的 pwndbg 命令速查与输出解读
        └── pwntools.md         # 与 pwntools（gdb.attach / gdb.debug）共享会话指南
```

三个 skill 的明确定位与边界：
- `tmux`：**通用交互式 TTY / REPL 与人机共享终端控制器**（`python3`、`lldb`、`psql`、`mysql`、`node`、`ssh` 等），工作在私密 socket（`$CLAUDE_TMUX_SOCKET_DIR/claude.sock`，常规场景严格使用 `-S "$SOCKET"`），提供 `find-sessions.sh`、`shared-session.sh` 与支持 `-S`/`-L`、控制权感知的 `wait-for-text.sh`。
- `tmux-guide`：**非交互后台长任务与常驻服务运行器**（>2 分钟编译/测试/训练、dev server、端口转发、120s 超时兜底），使用默认 tmux 服务的 `agent-` 前缀 session + `sleep infinity` 保活保留退出码，严禁 attach 与 `kill-server`。
- `pwndbg`：**Linux ELF / pwndbg / pwntools 专用动态调试器**，复用 `tmux` 的私密 socket 与 `tmux-guide` 的 `agent-` 安全边界，在固定 session `agent-pwndbg`（`io` + `gdb` 双窗口）上实现增量读取、状态机、错误码、`agent.gdb` 与 `pwntools` 共享会话。

## 核心特性

- **增量输出 + 自动截断**：发命令前记录绝对光标行号（`history_size + cursor_y`），仅返回该命令产生的新输出并自动剥离首行 `pwndbg>...` 回显；超过 80 行截断显示，完整内容写入 `last.out` 供 `rg`/`last` 检索，需要一次看全可加 `-n 250` 或 `-n 0`（不截断）。
- **启动降噪、自定义 loader 支持与四档 context**：`-ix assets/pre.gdb` + `DEBUGINFOD_URLS=""` 消除 debuginfod 警告，过滤 `tip of the day` 等启动样板；`assets/agent.gdb` 默认精简 context 为每段 ≤8 行（提供 `ctx-quiet/slim/std/full` 切换），并内置 `mbase <name>` / `bmap <name> <rva>` 解决自定义 `ld-linux` 启动时 `piebase`/`breakrva` 指错对象的问题。
- **状态机、防误复用与快速菜单输入**：自动区分 GDB prompt（不误判目标程序的 `> ` 提示符）、程序运行中、分页器、`(y or n)` 确认、窗口死亡与 GDB/pwndbg 报错；`start` 遇到不同目标时拒绝静默复用（RC=6，用 `start -f` 一键重启）；`wait` 与 `input` 均支持 `-e <regex>`（`input` 另支持 `-W`），匹配菜单提示符立刻返 RC=0，自动化脚本可直接安全串联。
- **多行原子执行（`batch`）**：通过临时文件 + `source` 执行 `commands` / `define` / `python` 块，避免进入 GDB 的 `>` 子提示符。
- **并发安全（`flock`）**：内置按 session 隔离的 `flock` 锁（含 `mkdir` 兼容回退），防止多 agent 或并行工具调用导致 mark / 输出串台；`int` 与只读查询不阻塞，`io` 窗口使用独立锁避免与 `wait` 死锁。
- **与 `pwntools` 共享同一会话**：`context.terminal` + `context.gdb_binary` 把 `gdb.attach` / `gdb.debug` 拉进固定 `gdb` 窗口，脚本跑在同 session 的 `io` 窗口；`term` 保持存活以匹配 `wait_for_debugger` 契约，避免 `debugger exited` 竞态。
- **人机共享终端与显式交接**：同一 pane 的控制者、代次、交接备注和输出游标保存在 tmux pane options 中；AI 只能通过守卫入口发送/读取，`owner=human` 或存在读写 attach 客户端时一律拒绝。支持已有 pane 纳管、只读旁观、读写接管、代次校验、敏感历史清理和等待中断。

## 环境要求

- Linux / WSL（或 macOS 远程调试 Linux 目标）
- `tmux`（人机共享终端模式需 3.0a+）、`gdb`、`pwndbg`（已在 `~/.gdbinit` 中加载）、`python3`
- macOS `-S` socket 路径须短于 104 字节；异常中断遗留的 `.d` 锁目录在确认没有活跃调用后可用 `rmdir` 清理。
- 如需与脚本联调：`pwntools`；使用 `gdb.attach` 附加已有进程需要 `kernel.yama.ptrace_scope=0`（或改用 `gdb.debug`）

首次使用先赋予执行权限：

```bash
chmod +x pwndbg/scripts/pwndbg.sh pwndbg/scripts/pwndbg-gdb \
         tmux/scripts/find-sessions.sh tmux/scripts/shared-session.sh \
         tmux/scripts/wait-for-text.sh
```

## 人机共享终端（handoff）

目标是一个活着的 TTY 在人类和 AI 之间交接：相同进程、目录、环境变量、SSH/REPL 状态都不重启，只在两个角色之间切换控制权。

```bash
SOCKET="${CLAUDE_TMUX_SOCKET_DIR:-${TMPDIR:-/tmp}/claude-tmux-sockets}/claude.sock"
SHARE=./tmux/scripts/shared-session.sh

$SHARE -S "$SOCKET" new shared-repl
$SHARE -S "$SOCKET" send -t shared-repl:0.0 -- 'python3 -q'
$SHARE -S "$SOCKET" read -t shared-repl:0.0

# AI 遇到必须人工处理的步骤，交出控制权（generation 1 -> 2）
$SHARE -S "$SOCKET" to-human -t shared-repl:0.0 \
  --expect-generation 1 --note 'need human input'

# 人类运行脚本打印的 human_attach_read_write 命令完成操作；
# 处理敏感输入后清除回显/退出密码提示，再 detach 或重连为只读，然后告诉 AI 继续
$SHARE -S "$SOCKET" to-ai -t shared-repl:0.0 \
  --expect-generation 2 --clear-history --note 'human finished'
$SHARE -S "$SOCKET" snapshot -t shared-repl:0.0 -n 60
```

安全约定：

- **AI 独占时人类只读旁观**：`attach` 在 `owner=ai` 时默认生成 `attach -r`；人类使用读写 attach 会让 AI 守卫失败关闭（`exit 3`），直到人类断开或重连只读。
- **人类优先抢占**：人类可在另一个 shell 执行 `to-human`，或直接在对话中要求 AI 执行。`to-human` 后 AI 的 `send` / `keys` / `read` / `snapshot` 全部拒绝；AI 必须停下并等待明确归还，不能自动重试。
- **归还 AI 前必须有明确人工指令**：`to-ai` 只应在人类表示“已完成”后执行；若同 session 仍挂着读写客户端，脚本拒绝归还，避免人类和 AI 同时敲键盘。
- **代次防陈旧操作**：每次所有者变化递增 `generation`；AI 交接后携带 `--expect-generation N`，旧回合的指令会失败。`wait-for-text.sh` 自动记录代次，并在控制权变化或读写客户端出现时以 `exit 3` 中断等待。
- **隐私**：`owner=human` 时 AI 抓屏被拒绝，密码/令牌/验证码不由 AI 读取。人类归还前应让敏感内容离开可视屏幕；`to-ai --clear-history` 会清除 tmux 历史，但不会抹掉当前屏幕，备注也禁止写秘密。
- **接管 AI 的实时理解**：`to-ai` 后先 `snapshot` 再行动，不假设人类期间状态未变，也不重放交接前的旧命令。
- **已有 session**：对用户明确授权的现有 pane 使用 `adopt -t <target>`，默认 `owner=human`，不会扫描或批量纳管其他 pane。若用户明确要求 AI 接管且没有读写客户端连接，可用 `adopt --owner ai`；否则先按人类持有纳管，人类操作完成并退出读写 attach 后通过 `to-ai` 交还。若用户明确要求接管其默认 tmux server 上某个 session，才使用 `-L default` 指定该 server；新共享终端优先使用私密 `-S "$SOCKET"`。
- **安全边界**：这是同一 Unix 账号下的合作式控制租约和防误操作守卫，不是 OS 安全沙箱。能直接访问 tmux socket 的进程可以绕过脚本；人类和 AI 必须能访问同一主机、用户下的同一 socket。共享终端需要明确交接，不保证对“人类绕过协议直接读写输入”的强隔离。

## 快速开始

### 1. 独立调试二进制

```bash
P=./pwndbg/scripts/pwndbg.sh

$P start ./chall              # 创建 agent-pwndbg 并启动 gdb（切换新目标用 start -f ./other 或先 stop）
$P cmd 'checksec'             # 仅返回纯输出，不含命令回显
$P cmd 'starti'               # PIE / 无 DWARF / stripped 通用起步
$P cmd 'breakrva 0x1234'      # PIE 相对偏移下断（自定义 ld-linux 启动时改用 bmap <目标名> <rva>）
$P cmd -T 3 'continue'        # 若程序停在 "> " 等 stdin，返回 RC=2
$P input -e '(> |Size:)' '1'  # 菜单交互：匹配提示立刻返回 RC=0（或用 -W 不等待；原始二进制 payload 用 pwntools）
$P cmd -n 0 'vmmap'           # 需要完整大输出时用 -n 0 临时关闭 80 行截断（或事后查 $P last）
$P cmd 'context'              # 查看精简后的寄存器/反汇编/栈/调用栈
$P int                        # 卡住或刷屏时发送 Ctrl-C 打断
$P stop                       # 退出 gdb 并清理 agent-pwndbg 会话
```

人类随时可只读旁观（不干扰 AI）：

```bash
tmux -S /tmp/claude-tmux-sockets/claude.sock attach -r -t agent-pwndbg
```

### 2. 多行 GDB 块（静默日志断点等）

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

### 3. 与 `pwntools` 共享调试会话

在 `solve.py` 顶部加入（使用绝对路径）：

```python
from pwn import *

PWNDBG_DIR = '/abs/path/to/pwndbg-skills/pwndbg'
context.terminal = [f'{PWNDBG_DIR}/scripts/pwndbg.sh', 'term']
context.gdb_binary = f'{PWNDBG_DIR}/scripts/pwndbg-gdb'
context.binary = elf = ELF('./chall')

p = process(elf.path)
gdb.attach(p, gdbscript='breakrva 0x1234\ncontinue')
p.sendlineafter(b'> ', b'1')
pause()
```

驱动流程：

```bash
$P io 'python3 solve.py'      # 在 agent-pwndbg:io 窗口运行脚本
$P wait-gdb -T 40             # 等待新建的 gdb 窗口就绪并校验 attach 是否成功
$P cmd 'context'              # 在 gdb 侧检查现场
$P cmd 'continue'             # 放行程序
$P io ''                      # 给脚本里的 pause() 发回车继续
$P io-tail 20                 # 查看脚本输出
```

## 退出码速查

| 退出码 | 含义 | 常见下一步 |
|---|---|---|
| `0` | 回到 `pwndbg>` 且命令成功 | 读输出，继续 |
| `2` | 超时仍在运行 | 切勿直接 `&&` 串后续命令；按情况等输入（`input -e`/`-W` 或驱动 `io`）、继续等（`wait -e '<提示>'`）或打断（`int`） |
| `3` | 触发分页器 `--Type <RET>` | `keys q Enter` |
| `4` | 出现 `(y or n)` 确认提示 | `keys y Enter` 或 `keys n Enter` |
| `5` | gdb 窗口已退出或会话不存在 | `tail 30` 看原因，再 `start` |
| `6` | 当前状态不匹配（拒绝发送） | 查 `status` 处理当前状态 |
| `7` | GDB/pwndbg 命令报错或 attach 失败 | 根据输出修正命令/地址/ptrace 权限 |
| `8` | 会话锁等待超时 | 等待并行调用结束或 `int` 打断 |

## 常用环境变量

| 变量 | 默认值 | 说明 |
|---|---|---|
| `CLAUDE_TMUX_SOCKET_DIR` | `${TMPDIR:-/tmp}/claude-tmux-sockets` | 私密 tmux socket 目录 |
| `PWNDBG_SOCKET` | `$CLAUDE_TMUX_SOCKET_DIR/claude.sock` | tmux socket 路径 |
| `PWNDBG_SESSION` | `agent-pwndbg` | 固定调试 session 名（保持 `agent-` 前缀） |
| `PWNDBG_GDB` | `gdb` | GDB 可执行文件路径（如 `gdb-multiarch`） |
| `PWNDBG_TIMEOUT` | `10` | 等待 prompt 默认超时秒数 |
| `PWNDBG_MAXLINES` | `80` | 单次输出最大打印行数（超长存 `last.out`） |
| `PWNDBG_LOCK_TIMEOUT` | `60` | 并发 `flock` 等待超时秒数 |
| `PWNDBG_PROMPT_RE` | `^(pwndbg>\|\(gdb\)\|gef➤)[[:space:]]*$` | 自定义 prompt 匹配正则 |

## 设计边界与使用规定

以下两点为本方案的**刻意设计边界**，使用和编写自动化脚本时请直接按规定遵守：

1. **`input` / `io` 仅限可打印 ASCII 文本；二进制 payload 一律走 pwntools 或重定向**
   - `input`/`io` 底层是 `tmux send-keys`（PTY 行规程会拦截 `\x03`/`\x04`/换行且无法传 `\x00`）。
   - 含 NUL、控制字节、多行或 256B+ 原始 payload 时：多阶段交互与完整 exploit 统一用同会话的 `pwntools`（`p.send()` 走原生 pipe），一次性静态输入用 `$P cmd 'run < /tmp/payload.bin'`。
2. **普通 `wait` 只认 GDB prompt，停在目标 `> ` 时返回 RC=2**
   - `RC=0` 严格表示「已回到 `pwndbg>`，可发下一条 `cmd`」；`RC=2` 表示「目标仍在运行（含停在自身菜单 `> `）」，避免混淆调试器状态与被调程序状态。
   - 自动化脚本不要对普通 `wait` / `cmd 'run'` / `cmd 'continue'` 直接使用 `&&`；需要等目标打印菜单提示就继续时，显式使用 `$P wait -e '> '` 或 `$P input -e '> '`（匹配即返 `RC=0`）。

## 接入 AI Agent

将本仓库中的 `tmux/`、`tmux-guide/`、`pwndbg/` 三个目录复制或软链接到你的 Agent skills 目录（例如 `~/.claude/skills/`、`~/.gemini/config/skills/` 或项目 `.agents/skills/`），在提示词中要求用 pwndbg / gdb 调试或给 pwntools 挂调试器时即可自动触发。
