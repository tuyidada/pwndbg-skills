# pwndbg-skills

面向 AI Agent 的三个独立技能，分别处理 Linux 程序现场调试、交互式终端和无人值守任务。三者都用到 tmux，可以按需单独安装。

## 怎么选

| 用户想做的事 | 选用 | 操作边界 |
|---|---|---|
| “用 GDB 复现这个 Linux 程序的段错误，看看停在哪一帧” | [`pwndbg`](pwndbg/SKILL.md) | 由 `pwndbg.sh` 管理专用调试会话，默认使用私密 socket 上的 `agent-pwndbg`，用户可只读旁观 |
| “分个窗格”“开一个 Python REPL，等我输入”“把这个终端交还给我” | [`tmux`](tmux/SKILL.md) | 管理会话、窗口和窗格。新建时用私密 socket，需要轮流输入时走[人机交接流程](tmux/references/handoff.md) |
| “用 tmux 在后台跑测试，结束后告诉我结果”“启动开发服务器并确认就绪” | [`tmux-guide`](tmux-guide/SKILL.md) | 默认在 `-L default` 上新建 `agent-<任务>`，用 `remain-on-exit` 保留输出和退出状态，只管理本次创建的任务 |
| “解释这段崩溃日志”“这条 tmux 命令是什么意思” | 通常无需加载这三个技能 | 根据已有材料回答，无需启动程序或访问终端 |

按当前步骤判断。后台测试失败后，先读退出码和日志。需要用 GDB 复现时再切换到 `pwndbg`。单次超时或预计耗时较长都不足以决定后台重跑。三个技能不需要层层调用，同一窗格只交给一个控制器。

## 目录结构

```text
pwndbg-skills/
├── README.md
├── tmux/                       # 交互式终端、分屏与人机交接
│   ├── SKILL.md
│   ├── references/handoff.md   # 共享 pane 的接管、归还与恢复
│   ├── tests/shared-session.sh # 会话查找、交接与等待回归测试
│   └── scripts/
│       ├── find-sessions.sh
│       ├── shared-session.sh  # 人机共享 pane：控制权、代次、守卫输入/抓屏、attach 命令
│       └── wait-for-text.sh
├── tmux-guide/                 # 无人值守任务、服务就绪与退出状态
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

## 核心特性

- **增量输出 + 自动截断**：发命令前记录绝对光标行号（`history_size + cursor_y`），仅返回该命令产生的新输出并自动剥离首行 `pwndbg>...` 回显；超过 80 行截断显示，完整内容写入 `last.out` 供 `rg`/`last` 检索，需要一次看全可加 `-n 250` 或 `-n 0`（不截断）。
- **启动降噪、自定义 loader 支持与四档 context**：`-ix assets/pre.gdb` + `DEBUGINFOD_URLS=""` 消除 debuginfod 警告，过滤 `tip of the day` 等启动样板；`assets/agent.gdb` 默认精简 context 为每段 ≤8 行（提供 `ctx-quiet/slim/std/full` 切换），并内置 `mbase <name>` / `bmap <name> <rva>` 解决自定义 `ld-linux` 启动时 `piebase`/`breakrva` 指错对象的问题。
- **状态机、防误复用与快速菜单输入**：自动区分 GDB prompt（不误判目标程序的 `> ` 提示符）、程序运行中、分页器、`(y or n)` 确认、窗口死亡与 GDB/pwndbg 报错；`start` 遇到不同目标时拒绝静默复用（RC=6，用 `start -f` 一键重启）；`wait` 与 `input` 均支持 `-e <regex>`（`input` 另支持 `-W`），匹配菜单提示符立刻返 RC=0，自动化脚本可直接安全串联。
- **多行原子执行（`batch`）**：通过临时文件 + `source` 执行 `commands` / `define` / `python` 块，避免进入 GDB 的 `>` 子提示符。
- **并发安全（`flock`）**：内置按 session 隔离的 `flock` 锁（含 `mkdir` 兼容回退），防止多 agent 或并行工具调用导致 mark / 输出串台；`int` 与只读查询不阻塞，`io` 窗口使用独立锁避免与 `wait` 死锁。
- **与 `pwntools` 共享同一会话**：`context.terminal` + `context.gdb_binary` 把 `gdb.attach` / `gdb.debug` 拉进固定 `gdb` 窗口，脚本跑在同 session 的 `io` 窗口；`term` 保持存活以匹配 `wait_for_debugger` 契约，避免 `debugger exited` 竞态。
- **人机共享终端与显式交接**：同一 pane 的控制者、代次、交接备注和输出游标保存在 tmux pane options 中；AI 只能通过守卫入口发送/读取，`owner=human` 或存在读写 attach 客户端时一律拒绝。支持已有 pane 纳管、只读旁观、读写接管、代次校验、敏感历史清理和等待中断。

## 环境要求

- `tmux` 和 `tmux-guide` 可在 Linux、WSL 或 macOS 上使用，需要 Bash 和 tmux。人机交接需要 tmux 3.0a 或更高版本。
- macOS `-S` socket 路径须短于 104 字节；异常中断遗留的 `.d` 锁目录在确认没有活跃调用后可用 `rmdir` 清理。
- `pwndbg` 需在 Linux 或 WSL 上运行，另外需要支持 Python 的 GDB、已加载的 pwndbg 和 python3。只有与已有脚本联调时才需要 pwntools。附加进程若被系统拒绝，报告错误并保留主机权限设置。

首次使用时，按安装的技能为需要直接运行的脚本赋予执行权限。

```bash
chmod +x pwndbg/scripts/pwndbg.sh pwndbg/scripts/pwndbg-gdb
chmod +x tmux/scripts/find-sessions.sh tmux/scripts/shared-session.sh tmux/scripts/wait-for-text.sh
```

## 人机共享终端（handoff）

目标是一个活着的 TTY 在人类和 AI 之间交接：相同进程、目录、环境变量、SSH/REPL 状态都不重启，只在两个角色之间切换控制权。

```bash
SOCKET="${CLAUDE_TMUX_SOCKET_DIR:-${TMPDIR:-/tmp}/claude-tmux-sockets}/claude.sock"
SHARE=./tmux/scripts/shared-session.sh

"$SHARE" -S "$SOCKET" new shared-repl
```

创建成功后记录返回的 `pane_id` 和 `generation`。下例假设返回 `%3` 和 `1`，实际使用时按输出替换。

```bash
TARGET=%3
"$SHARE" -S "$SOCKET" send -t "$TARGET" --expect-generation 1 -- 'PYTHON_BASIC_REPL=1 python3 -q'
"$SHARE" -S "$SOCKET" read -t "$TARGET" --expect-generation 1

# AI 遇到必须人工处理的步骤，交出控制权（generation 1 -> 2）
"$SHARE" -S "$SOCKET" to-human -t "$TARGET" \
  --expect-generation 1 --note 'need human input'
```

**在这里停下，等待人类明确归还。** 人类运行打印的 `human_attach_read_write` 命令，完成操作后清除敏感回显，退出敏感输入提示，断开读写客户端或重连为只读。若需要清除滚动历史，先确认可以丢弃这些记录，再给 `to-ai` 加上 `--clear-history`。

```bash
"$SHARE" -S "$SOCKET" to-ai -t "$TARGET" --expect-generation 2 --note 'human finished'
# 确认归还成功且新代次为 3 后再读取
"$SHARE" -S "$SOCKET" snapshot -t "$TARGET" --expect-generation 3 -n 10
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

## pwndbg 快速开始

### 1. 确认目标和调试器状态

下面以本地程序 `./app` 为例。把 `P` 指向实际安装位置，在项目目录下先检查会话状态。

```bash
P=/absolute/path/to/pwndbg/scripts/pwndbg.sh
"$P" status
```

已有会话先核对目标，保留正在使用的现场。新会话启动后，把 `attach-cmd` 打印的只读旁观命令交给用户。

```bash
"$P" start "$PWD/app" || exit $?
"$P" attach-cmd
```

仅在 `status` 为 `prompt` 时发送调试命令。程序因信号停住时可用 `"$P" cmd 'bt 8'` 查看短调用栈。程序仍在运行时，先用 `"$P" tail 15` 查看输出，再按[调试器状态](pwndbg/SKILL.md)选择等待、输入或打断。收集完结果后，仅对本次新建且无需保留的会话执行 `"$P" stop`。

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

## pwndbg 退出码速查

| 退出码 | 含义 | 常见下一步 |
|---|---|---|
| `0` | 当前操作成功，程序可能还在运行 | `wait -e`、`input -e`、`input -W` 或复用已有会话后先检查 `status` |
| `1` | 调用出错或缺少依赖、会话窗口 | 查看错误信息，核对参数与环境 |
| `2` | 超时仍在运行 | 切勿直接 `&&` 串后续命令；按情况等输入（`input -e`/`-W` 或驱动 `io`）、继续等（`wait -e '<提示>'`）或打断（`int`） |
| `3` | 触发分页器 `--Type <RET>` | `keys q Enter` |
| `4` | 出现 `(y or n)` 确认提示 | `keys y Enter` 或 `keys n Enter` |
| `5` | gdb 窗口已退出或会话不存在 | `tail 30` 看原因，再 `start` |
| `6` | 当前状态不匹配（拒绝发送） | 查 `status` 处理当前状态 |
| `7` | GDB/pwndbg 命令报错或 attach 失败 | 核对命令和目标，报告权限错误 |
| `8` | 会话锁等待超时 | 等待并行调用结束，再检查状态 |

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
   - 对普通 `wait`，`RC=0` 表示已回到调试器提示符，`RC=2` 表示等待超时。`-e` 匹配或 `input -W` 成功时程序仍可能运行，需用 `status` 区分。
   - 自动化脚本不要对普通 `wait` / `cmd 'run'` / `cmd 'continue'` 直接使用 `&&`；需要等目标打印菜单提示就继续时，显式使用 `$P wait -e '> '` 或 `$P input -e '> '`（匹配即返 `RC=0`）。

## 接入 AI Agent

按需将 `tmux/`、`tmux-guide/`、`pwndbg/` 中的完整目录复制或软链接到 Agent 的 skills 目录（如 `~/.codex/skills/`、`~/.claude/skills/` 或项目 `.agents/skills/`）。保留目录内的脚本、配置与参考页。可直接说明要完成的操作，也可点名使用某个技能。
