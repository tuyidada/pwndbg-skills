# 人机共享终端（Handoff）交接文档

交接日期：2026-12-15

## 1. 交接摘要

本次把 `tmux` 技能从“AI 独占操作交互式 TTY”扩展为“一个活着的 TTY 可由人类和 AI 轮流控制”的共享终端方案，并补上了双方交接时的状态、并发和隐私保护。

目标不是重新启动两个 shell，也不是让人和 AI 各自维护一份上下文，而是让双方使用同一个 pane 中的同一个进程、目录、环境变量、SSH/REPL 会话和屏幕状态：

- AI 遇到需要密码、令牌、验证码、人工选择或复杂交互时，可以把控制权交给人类。
- 人类在终端中完成一部分操作后，可以把同一个终端交还给 AI 继续。
- 人类可以随时抢占控制权；AI 必须停止输入和读取，不能重试或与人类争抢。
- 新共享会话优先运行在私密 tmux socket 上；只有用户明确指定并授权时，才纳管其已有 tmux pane。

本次共享终端实现和审查修复已完成，WSL 回归测试通过，已提交为 git commit。原生 macOS 与 tmux 3.0a 的运行验证仍待具备对应环境后补做。

## 2. 原始问题与定位判断

改动前仓库里有三个技能：

- `tmux`：AI 操作交互式 TTY/REPL，已有私密 socket、`send-keys`、`capture-pane`、提示符等待和只读旁观约定。
- `tmux-guide`：把非交互长任务和常驻服务放到后台 `agent-*` session 中。
- `pwndbg`：专用的 pwndbg/GDB 调试驱动。

原有能力可以“让人类旁观 AI 的终端”，但没有“双方交接控制权”的语义：

- 谁现在是控制者没有记录。
- AI 无法判断人类是否正在输入或已经接管。
- AI 的旧回合可能在人类操作结束后继续发送旧命令。
- 没有读取隐私边界：人类输入密码时，AI 仍可能抓屏。
- 没有防止 `to-human` / `to-ai` 并发切换和多个调用互相覆盖的状态锁。
- `wait-for-text.sh` 只等待文本或超时，不会在人类接管时中止。

因此，这一能力应放在 `tmux` 技能中，而不是 `tmux-guide`：

- `tmux` 已经负责交互式 TTY、按键、提示符和私密 socket。
- `tmux-guide` 的职责是“启动后无人值守运行并在稍后查看日志”，与“人和 AI 在一个活终端中交接”不是同一类问题。
- `pwndbg` 的脚本、状态机和锁都假设只有 AI 输入，不适合默认开放人工接管。

## 3. 最终方案概览

### 3.1 核心模型

每个被纳管的 tmux pane 用 tmux pane options 保存以下状态：

| 状态 | tmux option | 含义 |
|---|---|---|
| 控制者 | `@agent_ctl_owner` | `ai` 或 `human` |
| 代次 | `@agent_ctl_generation` | 每次控制权变化递增，用于拒绝陈旧 AI 回合 |
| 备注 | `@agent_ctl_note` | 最近一次交接原因，经过清理，禁止写秘密 |
| 更新时间 | `@agent_ctl_updated` | Unix 时间戳 |
| 输出游标 | `@agent_ctl_mark` | AI 增量读取的起始位置，对应 `history_size + cursor_y` |

把状态放在 pane option 而不是外部文件，原因如下：

- 状态天然绑定到具体 pane；pane 关闭后状态自动消失，不会留下对应错误会话的陈旧文件。
- 多个命令调用之间不需要重新定位状态文件，也不需要把 socket 路径映射成文件名。
- 备注不会被写入磁盘日志。
- 同一个 tmux server 内的读写可以直接通过 tmux 本身完成。

### 3.2 控制权切换

- `to-human`：把控制者设为 `human`，递增 generation。此后 AI 的 `send`、`keys`、`read`、`snapshot` 全部被拒绝。
- `to-ai`：仅在人类明确表示完成后调用。脚本会先检查同一 session 是否有读写 attach 客户端；有则拒绝切换。切换成功后递增 generation，并把输出游标重置到当前光标位置。
- 人类可在另一个 shell 直接执行 `to-human` 抢占 AI，也可以在聊天中要求 AI 执行 `to-human`。
- 人类可以随时抢占控制权；AI 没有“拒绝归还”的路径。

状态写入顺序也按安全优先设计：

- `to-human` 先写入 `owner=human`，再更新 generation 等字段，使后续守卫立即看到人类控制。
- `to-ai` 最后才写入 `owner=ai`，避免其他命令在状态尚未写完时误以为 AI 已接管。

### 3.3 守卫与互斥

AI 操作被纳管 pane 时必须经过统一脚本，禁止直接对纳管 pane 执行裸 `tmux send-keys` 或 `capture-pane`。脚本在每次 AI 操作前检查：

1. pane 是否存在且未死亡。
2. pane 是否已经纳管。
3. `owner` 是否为 `ai`。
4. 是否有读写 attach 客户端连接到同一 session。
5. 如果调用方传了 `--expect-generation N`，当前 generation 是否仍等于 `N`。

只要任一条件不满足，AI 操作失败并返回 `exit 3`。这解决四类问题：

- 人类控制期间 AI 误发命令。
- 人类还停留在读写 attach 中，AI 已经开始输入，双方键盘交错。
- AI 的旧回合在多次交接之后继续操作新现场。
- 人类接管后 AI 通过抓屏读到敏感信息。

需要明确：这是同一 Unix 账号下的合作式控制租约和防误操作守卫，不是操作系统级安全沙箱。能够直接访问 tmux socket 的其他进程可以绕过脚本；协议要求参与者使用守卫入口。

### 3.4 隐私设计

- `owner=human` 时，AI 的 `read` 和 `snapshot` 一律拒绝，因此 AI 不会在人类输入密码、token 或验证码期间抓取屏幕。
- `to-ai --clear-history` 可以在控制权交还前清除 tmux 历史缓冲，但它不会擦除当前可见屏幕。人类归还前应退出密码提示并用 `clear` 或等价动作清除敏感回显。
- `--note` 只用于简短交接原因，文档明确禁止写秘密。
- 备注在写入前会去掉控制字符、合并换行和制表符、限制为 400 字节；在 tmux 状态栏显示时还会转义 `#`，避免被解释成 tmux format。

### 3.5 锁与并发

`shared-session.sh` 使用按 `socket + pane_id` 区分的状态锁串行化控制权切换和 AI 操作：

- 有 `flock` 时使用 `flock -w`。
- 没有 `flock` 时退回 `mkdir` 锁目录，兼容 macOS。
- tmux 子进程会关闭锁文件描述符，避免新启动的 tmux server 继承锁。
- 锁等待超时返回 `exit 4`。

该锁保证脚本自身不会并发覆盖状态，但本协议按“一个人类角色 + 一个 AI 角色”建模。多个独立 AI Agent 仍需在外部串行化，或使用不同 pane。

## 4. 文件改动说明

### 4.1 新增：`tmux/scripts/shared-session.sh`

这是本次的核心实现，也是共享 pane 的唯一 CLI 入口。支持的命令如下：

| 命令 | 作用 |
|---|---|
| `new SESSION [--owner ai\|human] [--command CMD] [--note TEXT]` | 创建 detached session 并纳管第一个 pane，默认 AI 控制 |
| `adopt -t TARGET [--owner human\|ai] [--note TEXT]` | 显式纳管已有 pane，默认人类控制 |
| `status [-t TARGET]` | 显示控制状态、generation、客户端数量和 foreground command；不读取 pane 内容 |
| `attach -t TARGET [--read-only\|--read-write]` | 只打印给人类使用的 attach 命令，不替 AI 执行 attach |
| `to-human -t TARGET [--note TEXT] [--expect-generation N]` | 把控制权交给人类，立即阻断 AI 操作 |
| `to-ai -t TARGET [--note TEXT] [--expect-generation N] [--clear-history]` | 把控制权交还 AI；存在读写客户端时拒绝 |
| `send -t TARGET [--expect-generation N] -- TEXT` | AI 守卫下发送字面文本和 Enter |
| `keys -t TARGET [--expect-generation N] -- KEY...` | AI 守卫下发送 tmux 特殊键，如 `C-c` |
| `read -t TARGET [--expect-generation N]` | AI 守卫下读取自上次 mark 后的增量输出并推进 mark |
| `snapshot -t TARGET [-n LINES] [--expect-generation N]` | AI 守卫下读取最近若干行，不移动 mark；适合 TUI 或清屏后 |
| `check -t TARGET [--expect-generation N]` | 面向脚本的控制状态检查，返回 `unmanaged`、`ready generation=N` 或 `blocked ...` |

关键实现细节：

- 默认 attach 策略根据控制者决定：`owner=ai` 时输出只读 `attach -r`，`owner=human` 时输出读写 attach。显式 `--read-write` 在 AI 控制时会给出警告。
- `adopt` 只作用于明确的 target，不做 session 扫描；默认 `owner=human`，降低误接管风险。若用户明确要求 AI 接管且没有读写客户端，可传 `--owner ai`。
- `new` 使用 `-S` 私有 socket 时带 `-f /dev/null`，避免加载用户个人配置；使用 `-L` 命名 server 时保留该 server 的原有启动方式。
- `new --command` 通过 `bash -lc` 启动命令；命令如果立即退出，pane 会被 tmux 销毁并返回 `exit 2`，因此该选项更适合长驻交互程序，普通 shell 交互建议省略 `--command`。
- `read` 按 `history_size + cursor_y` 计算游标，并用相对历史行号抓取，只适合按行追加的输出；全屏 TUI 或执行过清屏命令后应使用 `snapshot`。
- session 名称在 `new` 中限制为 `[A-Za-z0-9][A-Za-z0-9_-]*`，所有 tmux target 都以参数形式传递，避免 shell 注入。
- 退出码统一为：`0` 成功，`1` 用法/一般错误，`2` pane 或 server 不存在，`3` 控制冲突，`4` 状态锁超时。

### 4.2 修改：`tmux/scripts/wait-for-text.sh`

修改目的：原脚本只做文本轮询，即使人类在等待期间接管终端，AI 仍会继续抓屏，甚至可能把人类制造的新输出当成旧任务结果。

本次新增：

- 每轮轮询都通过 `shared-session.sh wait-snapshot` 检查当前控制权并在同一把 pane 锁内抓屏。
- 未纳管 pane 保持原有等待能力，但等待期间一旦被纳管，等待会中止，避免继续读取人工控制期间的输出。
- 已纳管且当前可安全由 AI 操作时，记录 generation 并每轮校验。
- 控制权、读写客户端、代次或 pane 状态变化时，脚本关闭等待并返回 `exit 3`，不会回退到裸 `capture-pane`。
- 人类抢占、读写客户端接入、generation 变化、pane 消失或控制检查异常时，脚本中止并返回 `exit 3`，不会继续等待或重发命令。
- `lines` 参数限制在 `1..100000`，与 `snapshot` 的读取上限保持一致。

退出码现在为：

- `0`：匹配到文本。
- `1`：参数错误或超时。
- `3`：共享 pane 的控制权/客户端状态发生变化，或受控操作被拒绝。

### 4.3 修改：`tmux/SKILL.md`

更新内容：

- 技能标题和 frontmatter description 增加人机共享终端、接管、交还等触发场景。
- 明确 `tmux` 同时是交互式 TTY 控制器和人机共享会话控制器。
- 新增完整的共享会话章节，包含创建、AI 输入/读取、`to-human`、人类 attach、`to-ai`、`snapshot` 示例。
- 写明控制状态模型、generation 校验、只读/读写客户端策略、敏感输入规则、控制权抢占、已有 session 纳管和信任边界。
- 强调 AI 不得对纳管 pane 使用裸 `send-keys`/`capture-pane`，必须走脚本守卫。
- 补充 `wait-for-text.sh` 的 `exit 3` 语义和资源说明。
- 将兼容性写为 tmux 3.0a+（共享模式使用 pane options）。

### 4.4 修改：`README.md`

更新内容：

- 目录结构加入 `shared-session.sh`。
- 更新 `tmux` 技能的整体定位，明确其包含人机共享终端。
- 在“核心特性”中说明 pane 状态、控制权守卫、代次校验、只读/读写客户端策略和隐私保护。
- 新增“人机共享终端（handoff）”快速开始和安全约定章节。
- 将 `shared-session.sh` 加入首次使用时的 `chmod +x` 列表。
- 环境要求标注共享模式需要 tmux 3.0a+。

### 4.5 修改：`tmux-guide/SKILL.md`

更新目的：避免技能路由错误。原 `tmux-guide` 只说明交互式 REPL 应使用 `tmux`，没有覆盖“共享终端 / 人机交接 / 接管现有 session”。

本次在 description 和技能选择表中增加：

> Shared human-AI TTY / handoff / takeover of a live terminal session -> `tmux`

后台长任务和常驻服务仍由 `tmux-guide` 负责，不被本次改动改变。

## 5. 使用流程

### 5.1 新建共享终端

```bash
SOCKET="${CLAUDE_TMUX_SOCKET_DIR:-${TMPDIR:-/tmp}/claude-tmux-sockets}/claude.sock"
SHARE=./tmux/scripts/shared-session.sh

$SHARE -S "$SOCKET" new shared-repl
```

默认 `owner=ai`、`generation=1`。输出会同时给出：

- `status` 字段；
- 给人类只读旁观的 `human_attach_read_only`；
- 给人类读写的 `human_attach_read_write`。

如果人类先操作，使用：

```bash
$SHARE -S "$SOCKET" new shared-repl --owner human
```

### 5.2 AI 输入和读取

```bash
$SHARE -S "$SOCKET" send -t shared-repl:0.0 -- 'python3 -q'
$SHARE -S "$SOCKET" read -t shared-repl:0.0
$SHARE -S "$SOCKET" snapshot -t shared-repl:0.0 -n 80
```

交接后建议带上 generation，防止旧 AI 回合误操作：

```bash
$SHARE -S "$SOCKET" send -t shared-repl:0.0 -g 3 -- 'ls -la'
```

### 5.3 AI 交给人类

```bash
$SHARE -S "$SOCKET" to-human -t shared-repl:0.0 \
  --expect-generation 1 \
  --note 'need human input at prompt'
```

这一步只切换控制权，不会杀掉当前进程。输出中包含新的 generation 和人类可执行的读写 attach 命令。人类如原本在只读旁观，需要先 detach，再使用读写 attach 命令进入同一 session。

如果人类需要立即抢占 AI，也可以在另一个 shell 执行 `to-human`，或在聊天中要求 AI 执行。

### 5.4 人类交还给 AI

人类流程：

1. 完成需要人工处理的操作。
2. 如果输入过密码、token、验证码，退出相关提示并清除可见回显。
3. 断开读写 attach，或重新 attach 为只读。
4. 在聊天中明确告诉 AI 已完成，可以继续。

AI 流程：

```bash
$SHARE -S "$SOCKET" to-ai -t shared-repl:0.0 \
  --expect-generation 2 \
  --clear-history \
  --note 'human finished'

$SHARE -S "$SOCKET" snapshot -t shared-repl:0.0 -n 60
```

原因：

- `to-ai` 会拒绝仍有读写客户端连接的 session，防止人与 AI 同时输入。
- `--clear-history` 清理可能残留敏感内容的 tmux 历史。
- 交接后先 `snapshot` 重新理解现场，不假设人类的操作符合 AI 之前的计划，也不重放旧命令。

### 5.5 纳管人类已有的 tmux pane

只有用户明确指定并授权某个 pane 时才执行：

```bash
$SHARE -S "$SOCKET" adopt -t existing-session:0.0
```

默认按 `owner=human` 纳管；如果用户明确要求 AI 接管且确认没有读写客户端，使用：

```bash
$SHARE -S "$SOCKET" adopt -t existing-session:0.0 --owner ai
```

若目标在用户默认 tmux server 上，并且用户明确授权该 session，可使用：

```bash
$SHARE -L default adopt -t existing-session:0.0
```

不应在未经用户明确授权时枚举或纳管个人 tmux session，也不应默认操作 default server。新共享终端优先使用私密 `-S "$SOCKET"`。

### 5.6 状态查询与人工 attach 命令

```bash
$SHARE -S "$SOCKET" status -t shared-repl:0.0
$SHARE -S "$SOCKET" status
$SHARE -S "$SOCKET" attach -t shared-repl:0.0
```

`status` 只显示状态、命令名和客户端数量，不读取 pane 内容。

`attach` 只打印命令，不执行 attach。AI shell 是非交互的，直接 attach 会阻塞到超时；人类应复制输出命令在自己的终端中运行。

### 6.8 跨平台边界与锁恢复

- macOS 上如果进程被 `SIGKILL` 或主机异常中断，`mkdir` 回退锁可能残留。再次遇到该 pane 的锁超时后，先确认没有 shared-session 命令正在运行，再对报错中给出的空锁目录执行 `rmdir`。
- macOS 的 `sockaddr_un.sun_path` 最多容纳 103 个路径字节加结束符。脚本会在执行 tmux 前检查 `-S` 路径长度；使用较短的 `CLAUDE_TMUX_SOCKET_DIR`。
- 实际运行验证在 Ubuntu 24.04 WSL2、tmux 3.6a、Bash 5.2 下完成。持久回归脚本还模拟了 Darwin 的 socket 路径检查，并在禁用 `flock` 的环境中检查 mkdir 锁释放与 stale-lock 超时。它们覆盖了这两段逻辑的分支，没有替代原生 macOS Bash 3.2/BSD 工具和 tmux 3.0a 的整体验证；原生 Linux 发行版也未单独复测。

## 6. 安全边界与已知限制

这是交接时需要特别说明的部分。

### 6.1 不是 OS 级隔离

脚本的守卫只能约束遵守协议的调用方。能直接访问同一 tmux socket 的进程仍然可以绕过脚本：

- tmux 自身无法识别每一次输入来自人类还是 AI。
- 人类在 AI 控制期间直接用读写客户端输入，脚本无法阻止已经发出的单个命令与后续输入交错。
- 当前守卫会在下一次 AI 操作前检测读写客户端并失败关闭，但不能撤回已经发送到 PTY 的字节。
- 因此约定是“一次只有一个写入者”：人类旁观使用只读 attach；要接管时先走 `to-human` 并切换为读写 attach。

### 6.2 同主机、同用户、同文件系统命名空间

人类和 AI 必须能够访问同一个 socket 文件。典型支持场景包括：

- 同一 Linux 主机上的同一用户；
- WSL/容器中，人类可通过 `docker exec`、`wsl` 或等价方式进入同一环境；
- 远程主机上，人类可通过 SSH 进入同一机器。

如果 AI 运行在隔离沙箱里，而人类只能看到聊天窗口或宿主机 shell，需要额外的终端桥接或远程 attach 通道；本次没有实现这类桥接。

### 6.3 只剩一个人类角色和一个 AI 角色

`owner=ai` 不对不同 AI 进程做身份区分。状态锁只能保证共享脚本调用不会破坏状态，不能让两个 AI Agent 各自拥有独立的“AI 租约”。多个 AI Agent 应使用不同 pane，或在外部先串行化调用。

### 6.4 敏感内容不保证被彻底擦除

- `owner=human` 时 AI 不能抓屏，这是主要的隐私保护。
- `to-ai --clear-history` 清除 tmux scrollback，但不会清除当前可见屏幕。
- shell 历史、程序自身日志、应用输出的持久化文件不归本协议管理。
- 人类在终端里输入过秘密后，仍应主动执行 `clear`、退出相关工具或清空应用显示。
- 交接备注不应包含秘密；建议只写“已完成”“需要 sudo”“等待人工选择”等简短说明。

### 6.5 `read` 的适用范围

`read` 使用 tmux 历史行号游标，适合 shell、构建日志、REPL 等按行追加的输出。它不适合以下情况：

- 全屏 TUI 反复重绘；
- 执行过 `clear` 或全屏清屏命令；
- 程序主动重排屏幕内容；
- 需要完整当前画面而不是增量日志。

这些场景应使用 `snapshot`，或在人类交还后先 `snapshot` 再继续。

### 6.6 新建命令和 pane 生命周期

- `new --command <cmd>` 以 `bash -lc <cmd>` 方式启动命令。如果命令立即结束，pane 会随会话销毁，状态也消失；需要长期交互时建议省略 `--command`，先进入 shell 再通过 `send` 启动程序。
- 关闭 pane 会同时销毁控制状态；关闭前应确认人类没有未完成的交互步骤或未保存状态。

### 6.7 仓库文件权限

新脚本沿用仓库现有约定，git 索引中的脚本是普通权限；首次使用需要按 README 执行：

```bash
chmod +x tmux/scripts/shared-session.sh tmux/scripts/wait-for-text.sh \
         tmux/scripts/find-sessions.sh
```

## 7. 验证记录

### 7.1 语法与差异检查

已完成：

- Git Bash `bash -n tmux/scripts/shared-session.sh`
- Git Bash `bash -n tmux/scripts/wait-for-text.sh`
- WSL Bash 再次 `bash -n` 两个脚本
- `git diff --check`，无空白或补丁格式错误

### 7.2 WSL + tmux 3.6a 行为测试

原始临时行为测试曾覆盖以下 23 项：

1. `new` 初始化 AI 控制，generation 为 1。
2. 重复创建同名 session 返回 2。
3. `send`、`snapshot`、`read` 守卫流程正常，`snapshot` 不推进输出 mark。
4. 传入错误 generation 时 `send` 返回 3。
5. `to-human` 切换控制者、递增 generation，并输出读写 attach 命令。
6. 人类控制时 `send` 被拒绝。
7. 人类控制时 `read` 被拒绝。
8. 人类控制时 `snapshot` 被拒绝。
9. 人类控制时 `wait-for-text.sh` 在启动阶段返回 3。
10. `to-ai` 交还控制权并递增 generation。
11. 控制权-aware 的 `wait-for-text.sh` 正常工作，随后 `read` 获取新增输出。
12. AI 等待期间人类执行 `to-human`，等待脚本被中断并返回 3。
13. 存在读写客户端时，AI `send` 被拒绝。
14. 存在读写客户端时，AI `snapshot` 被拒绝。
15. 存在读写客户端时，AI `wait-for-text.sh` 被拒绝。
16. 存在读写客户端时，`to-ai` 拒绝交还。
17. 读写客户端断开后，AI 控制可恢复。
18. 只读 attach 旁观不会阻塞 AI `send` 和等待。
19. `adopt` 纳管已有 pane 时默认 `owner=human`。
20. 已纳管 pane 可由人类交还 AI 后正常发送并等待输出。
21. 未纳管 pane 保持原 `wait-for-text.sh` 行为，`status` 返回 `managed=no`。
22. `new --owner human` 的初始人类控制路径正常，初始 AI 输入会被拒绝。
23. 多行备注清理、`#` 字符存储与展示转义，以及 `keys -- C-c` 特殊键发送正常。

当前持久回归脚本为 `tmux/tests/shared-session.sh`，使用 `/tmp` 下独立 socket 和 tmux server。脚本验证 new/status/adopt/attach 命令格式、共享 pane 等待、人类控制阻断、`$TMUX` 私有/default socket 选择、未纳管 pane 被纳管时等待中止、Darwin 长 socket 路径检查，以及无 `flock` 时 mkdir 锁释放与 stale-lock 超时。之前临时 PTY 客户端测试覆盖的读写/只读 attach 客户端互斥未纳入持久脚本。

最终在修改 `new` 的启动参数后，还运行了一次 WSL 冒烟测试，验证 `new -> send -> to-human -> 拒绝 AI read -> to-ai -> send -> wait-for-text` 全流程通过。

## 8. 提交记录

提交后工作区应为干净状态。该提交包含以下文件：

```text
M  README.md
M  tmux-guide/SKILL.md
M  tmux/SKILL.md
M  tmux/scripts/wait-for-text.sh
A  tmux/scripts/shared-session.sh
A  tmux/tests/shared-session.sh
A  HANDOFF.md
```

提交信息：`fix shared tmux session handoff guards`。没有创建分支。

## 9. 后续建议

如果要把这版继续演进，优先级建议如下：

1. **扩展跨平台验证**：在原生 macOS Bash 3.2/BSD 工具和原生 Linux 上运行回归测试，并在 tmux 3.0a 验证 pane options 行为；可把临时 PTY attach 客户端互斥用例补入持久测试。
2. **增加 keybinding 快捷接管**：可考虑在私密 socket 上绑定一个 tmux prefix 键，让人类在不离开终端时直接执行 `to-human`。本次没有默认加，因为会改变 tmux 键位行为，需要用户明确接受。
3. **记录命令完成状态**：结合 shell integration 记录每条命令的退出码和开始/结束标记，可让 AI 在接手后更准确判断人类刚刚完成了什么。本次先用 `snapshot` 加提示符检查避免额外依赖。
4. **增加更强的强制互斥**：如果未来需要防止人类在 AI 控制期间通过原始 tmux 客户端同时输入，需要引入终端代理/中间 multiplexer 控制输入通道，而不是仅依赖 tmux 的客户端检查。那会显著增加部署复杂度，不建议作为当前默认方案。
5. **扩展跨环境 attach 指南**：明确不同容器、WSL、SSH 场景下的 socket 共享方式；当前只规定了“必须能访问同一 socket”这一前提。

## 10. 交接检查清单

接手者可以按以下顺序确认实现：

1. 先读 `tmux/SKILL.md` 的 “Shared Human-AI Session & Handoff” 章节，理解控制协议和不变量。
2. 阅读 `tmux/scripts/shared-session.sh` 的以下函数：
   - `resolve_pane`
   - `read_state` / `set_pane_option`
   - `attached_counts`
   - `refresh_status` / `guard_ai`
   - `cmd_to_human` / `cmd_to_ai`
   - `cmd_send` / `cmd_keys` / `cmd_read` / `cmd_snapshot`
3. 阅读 `tmux/scripts/wait-for-text.sh` 中的逐轮 `wait-snapshot` 调用，确认等待循环不会绕过控制守卫。
4. 在 Linux 或 WSL 中准备 tmux 3.0a+，使用 `/tmp` 下独立 `-S` socket 跑一次最小流程。
5. 如后续修改协议，优先保持以下不变量：
   - `owner=human` 禁止 AI 所有输入和抓屏。
   - 有读写客户端时 AI 不得输入，`to-ai` 不得成功。
   - 控制权变化必须递增 generation。
   - `wait-for-text.sh` 在控制权中断时返回 3，不自动重试。
   - 敏感输入只由人类在 `owner=human` 期间直接输入，并由人类决定是否清理显示。
