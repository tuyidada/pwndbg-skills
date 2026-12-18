# pwndbg-skills

面向 AI Agent 的三个独立技能，分别处理 Linux 程序现场调试、交互式终端和无人值守任务。三者都用到 tmux，可以按需单独安装。

## 怎么选

| 用户想做的事 | 选用 | 操作边界 |
|---|---|---|
| “用 GDB 复现这个 Linux 程序的段错误，看看停在哪一帧” | [`pwndbg`](pwndbg/SKILL.md) | 共享调试会话，默认名为 `agent-pwndbg`。用 `pwndbg.sh` 检查状态并获取增量输出 |
| “分个窗格”“开一个 Python REPL，等我输入”“继续用 work 会话” | [`tmux`](tmux/SKILL.md) | 用原生 `attach` 连接，管理窗口和窗格 |
| “用 tmux 在后台跑测试，结束后告诉我结果”“启动开发服务器并确认就绪” | [`tmux-guide`](tmux-guide/SKILL.md) | 新建后台任务或检查已有任务，用 `remain-on-exit` 保留输出和退出状态 |
| “解释这段崩溃日志”“这条 tmux 命令是什么意思” | 通常无需加载这三个技能 | 根据已有材料回答，无需启动程序或访问终端 |

按当前步骤选择技能。例如后台测试失败后，先读退出码和日志，需要用 GDB 复现时再切换到 `pwndbg`。

## 目录结构

```text
pwndbg-skills/
├── README.md
├── tmux/                       # 交互式终端、分屏与人机交接
│   ├── SKILL.md
│   ├── references/handoff.md   # 原生 attach、切换客户端、恢复会话
│   ├── tests/sessions.sh       # 会话查找、读写连接和等待测试
│   └── scripts/
│       ├── find-sessions.sh
│       └── wait-for-text.sh
├── tmux-guide/                 # 无人值守任务、服务就绪与退出状态
│   └── SKILL.md
└── pwndbg/                     # 共享调试会话与调试策略
    ├── SKILL.md                # AI 调试主指引（工作流、退出码、命令优先级、打断决策）
    ├── scripts/
    │   ├── pwndbg.sh           # 调试驱动（增量读取、状态机、flock 锁、pwntools 钩子）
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
- **调试器状态与窗口复用**支持识别 GDB 提示符、程序运行中、分页器、确认提示、窗口退出和命令报错。`start` 遇到目标冲突时返回 6。`start -f` 可以重启驱动创建的单窗格调试窗口。用户自建的窗口或已分屏的窗口可直接通过 `attach` 继续操作。
- **多行原子执行（`batch`）**：通过临时文件 + `source` 执行 `commands` / `define` / `python` 块，避免进入 GDB 的 `>` 子提示符。
- **调试脚本并发调用**使用 `flock` 或 `mkdir` 保护输出记录。`io` 窗口使用独立锁，用户和 AI 都能随时通过 tmux 连接。
- **与 `pwntools` 共享同一会话**：`context.terminal` + `context.gdb_binary` 把 `gdb.attach` / `gdb.debug` 拉进固定 `gdb` 窗口，脚本跑在同 session 的 `io` 窗口；`term` 保持存活以匹配 `wait_for_debugger` 契约，避免 `debugger exited` 竞态。
- **人机共享终端**使用原生 tmux 多客户端连接。双方都能读写，断开客户端后会话继续运行。

## 环境要求

- `tmux` 和 `tmux-guide` 可在 Linux、WSL 或 macOS 上使用，需要 Bash 和 tmux。直接 `attach` 需要交互式终端（PTY）。
- `pwndbg` 需在 Linux 或 WSL 上运行，另外需要支持 Python 的 GDB、已加载的 pwndbg 和 python3。只有与已有脚本联调时才需要 pwntools。附加进程若被系统拒绝，报告错误并保留主机权限设置。

首次使用时，按安装的技能为需要直接运行的脚本赋予执行权限。

```bash
chmod +x pwndbg/scripts/pwndbg.sh pwndbg/scripts/pwndbg-gdb
chmod +x tmux/scripts/find-sessions.sh tmux/scripts/wait-for-text.sh
```

## 通过会话名接着操作

人和 AI 都能创建或进入同一个会话。双方在同一台机器、同一账号下使用默认 tmux 服务器时，交接只需说会话名，例如 `work`。已有的目录、进程和 Shell 变量都留在原来的窗格里。

| 想做的事 | 操作 |
|---|---|
| 创建 `work` | `tmux new-session -s work` |
| 进入已有的 `work` | `tmux attach -t '=work'` |
| 创建或进入 `work` | `tmux new-session -A -s work` |
| 已经在同一个 tmux 服务器中，切到 `work` | `tmux switch-client -t '=work'` |
| 离开并保留现场 | 默认按 `Ctrl+b`，松开后按 `d` |
| 查看会话 | `tmux ls` |

双方可以同时在线、读写和切换窗口。AI 在带 PTY 的终端里运行 `attach`。再次操作前先看当前窗口、窗格、提示符和输入到一半的内容。用户要亲自输入时，AI 暂停输入和轮询，完成后从最新画面接着操作。

- **交互式终端**使用指定的会话名，直接进入用户或 AI 创建的会话。详见 [tmux 连接示例](tmux/references/handoff.md)。
- **后台任务**按会话名进入，例如 `tmux attach -t '=agent-tests'`。任务结束后窗格保留输出和退出码。要继续使用 Shell，可按默认的 `Ctrl+b c` 在同一会话开新窗口。
- **调试会话**默认用 `tmux attach -t '=agent-pwndbg'`，在 `gdb` 与 `io` 窗口间切换。使用已有的 `work` 时可设置 `export PWNDBG_SESSION=work`，然后检查窗口和调试器状态。
- **自定义服务器**需要同时告知 `-L 名称` 或 `-S 路径`。旧版私有会话可用 `tmux -S "${CLAUDE_TMUX_SOCKET_DIR:-${TMPDIR:-/tmp}/claude-tmux-sockets}/claude.sock" attach -t '=work'` 连接。调试脚本使用 `PWNDBG_SOCKET` 指定相同的路径。

## pwndbg 快速开始

### 1. 确认目标和调试器状态

下面以本地程序 `./app` 为例。把 `P` 指向实际安装位置，在项目目录下先检查会话状态。

```bash
P=/absolute/path/to/pwndbg/scripts/pwndbg.sh
"$P" status
```

已有会话先核对目标并查看 `"$P" tail 20`。新会话启动后告诉用户会话名。自定义 socket 时，用 `attach-cmd` 获取完整连接命令。

```bash
"$P" start "$PWD/app" || exit $?
"$P" attach-cmd
```

仅在 `status` 为 `prompt` 时发送调试命令。程序因信号停住时可用 `"$P" cmd 'bt 8'` 查看短调用栈。程序仍在运行时，先用 `"$P" tail 15` 查看输出，再按[调试器状态](pwndbg/SKILL.md)选择等待、输入或打断。

交接时用 detach 保留现场。明确要求清理时，`"$P" stop` 只关闭脚本创建且仍能核对身份的调试和 I/O 窗格。最后一个窗格关闭时会话随之结束。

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
| `CLAUDE_TMUX_SOCKET_DIR` | `${TMPDIR:-/tmp}/claude-tmux-sockets` | 驱动状态和锁文件的根目录，兼容旧版 socket 查找 |
| `PWNDBG_SOCKET` | 留空时使用 `-L default` | 自定义 tmux socket 的绝对路径 |
| `PWNDBG_SESSION` | `agent-pwndbg` | 新建或复用的调试会话名 |
| `PWNDBG_WINDOW` | `gdb` | 调试器所在窗口名 |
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
