# pwndbg 命令速查（面向 AI：便宜 → 昂贵，附输出解读）

所有单行命令通过 `$P cmd '<命令>'` 发送（自动剥离首行 `pwndbg>...` 回显，报错返回 RC=7）；多行块通过 `$P batch` 发送。估算行数指在 `agent.gdb` 精简配置下的大致输出量。

## 1. 启动与运行控制

| 命令 | 说明 | 输出量 |
|---|---|---|
| `file ./bin` / `set args a b` | 载入二进制 / 设置参数 | 1-2 行 |
| `starti` | 停在第一条指令（动态链接器入口），PIE 映射已就绪，最适合随后 `breakrva` | context |
| `entry` | 停在 ELF 入口（`_start`），无 `main` 符号时可用 | context |
| `start` | 停在 `main`（仅当存在 `main` 符号时有效） | context |
| `run < input.txt` | 从文件喂 stdin，避免交互 | 视程序 |
| `continue` / `c` | 继续 | context |
| `ni` / `si` | 单步（跨/进 call） | context |
| `nextcall` / `nextret` / `nextjmp` / `nextsyscall` | 跑到下一个 call / ret / 跳转 / syscall | context |
| `stepuntilasm <mnemonic>` | 跑到指定助记符 | context |
| `xuntil <addr>` | 跑到指定地址（临时断点） | context |
| `finish` | 跑完当前函数，打印返回值 | context + 1 行 |
| `kill` / `run` | 重启被调程序（confirm 已关闭） | |

## 2. 断点（重点避开无 DWARF / stripped 坑）

```
# --- 最稳妥（无 DWARF / stripped 均可用）---
starti                     # PIE 先跑这一步加载基址
breakrva 0x1196            # PIE：相对主程序基址偏移下断（推荐！别名 brva）
bmap clock 0x25fe          # 自定义 ld-linux 启动时：按目标映射 basename 取基址再 +rva（agent.gdb 内置）
mbase clock                # 查看目标真实基址并写入 $mbase（不误返回 ld-linux 基址）
break *0x401196            # 非 PIE / 已知运行时绝对地址
tbreak *0x401196           # 一次性断点

# --- 有 .symtab 但无 DWARF ---
info functions main        # 先确认输出里有实际地址/符号行（只返回表头说明无匹配符号）
break *&main               # 函数入口（无 DWARF 时比 break main 更稳，后者可能报 Function "main" not defined）
break *((char*)&main + 42) # 函数内偏移必须强转 (char*)&sym；不要写 break *main+42（报 has unknown type）

# --- 共享库未加载前（如 run 前断 system）---
set breakpoint pending on  # agent.gdb 默认 pending off 以防拼写错误静默失效
break system               # 或更推荐：先 starti / 断在程序里后再 break system

# --- 条件 / 观察点 / syscall ---
break *0x401234 if $rax == 0
watch *(long*)0x4040a0     # 写观察点（硬件）
rwatch / awatch            # 读 / 读写观察点
catch syscall read write   # syscall 断点
info breakpoints / delete N / disable N
```

> **提示**：
> - 未运行程序时执行 `breakrva` 会报 `breakrva: The program is not being run.`（RC=7），必须先 `starti` 或 `entry`。
> - 用 `./ld-linux-x86-64.so.2 --library-path . ./clock` 启动时，`piebase` / `breakrva` 指向的是 `ld-linux` 而非 `./clock`！优先 `patchelf` 副本，否则在 `./clock` 已映射后用 `mbase clock`（或 `mbase /clock`）/`bmap clock 0x25fe`（已自动过滤 `[vvar_vclock]` 等伪映射，未映射时报错返回 RC=7）。
> - **stripped 二进制找 `main`**：`$P cmd 'entry'` → 看传给 `__libc_start_main` 的第一个参数（x86-64 为 `lea rdi, [rip + ...]` 后的 `$rdi`），或在 shell 里 `objdump -d ./chall` 取 RVA 后用 `starti` + `breakrva <rva>`（`disass main` 在 stripped 上会报 `No symbol table is loaded.`，RC=7）。

**静默日志断点**（用 `$P batch` 原子执行，不进入 `>` 子提示符，极省 token）：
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

## 3. 状态查看

| 命令 | 何时用 | 解读 |
|---|---|---|
| `context` / `context regs` / `context disasm` / `context stack` / `context backtrace` | 需要当前现场 | `►` 当前指令；`*REG` 刚被修改 |
| `regs` | 只看寄存器 | `—▸` 解引用链 |
| `nearpc 12` / `pdisass 12` | 当前位置附近反汇编 | 条件跳转后 `✔` 跳 / `✘` 不跳 |
| `bt` | 调用栈 | 帧 0 是当前函数 |
| `retaddr` | 栈上的返回地址 | 列出 stack 中指向代码段的值 |
| `canary` | 栈保护值及其在栈上的位置 | 末字节为 `00` |
| `procinfo` / `pid` | 进程信息 | |
| `info frame` | 当前帧 saved rip / rbp 位置 | |

## 4. 内存

| 命令 | 说明 |
|---|---|
| `vmmap` / `vmmap libc` / `vmmap <addr>` | 映射表，可按名字/地址过滤（**优先带过滤**） |
| `xinfo <addr>` | 地址属于哪个映射、相对各基址的偏移 |
| `telescope <addr> [n]` | 按指针宽度递归解引用，n 默认 8 |
| `stack [n]` | `telescope $sp n` |
| `hexdump <addr> [len]` | 十六进制+ASCII，**总是带 len** |
| `x/8gx <addr>` / `x/s <addr>` / `x/5i $pc` | 原生 gdb 查看 |
| `search -t string 'flag' [mapping]` / `search -8 0xdeadbeef` / `search -x 4142` | 搜索内存，带类型与范围 |
| `distance <a> <b>` | 两地址偏移 |
| `p/x <expr>` / `p &sym` / `info symbol <addr>` | 计算与符号解析 |
| `dump binary memory /tmp/x.bin <start> <end>` | 大块内存落盘后在 shell 里分析 |
| `set {long}0x4040a0 = 0x41` / `set $rax = 0` | 修改内存/寄存器做实验 |

## 5. 二进制信息

| 命令 | 说明 |
|---|---|
| `checksec` | RELRO / Canary / NX / PIE / FORTIFY |
| `got` / `gotplt` / `plt` | GOT 表及当前解析状态（未解析的指向 plt） |
| `piebase` / `mbase <name>` / `libc` / `ld` | 各模块基址（自定义 loader 下用 `mbase <目标名>`） |
| `elfsections` | 段表 |
| `info functions <regex>` / `info variables <regex>` | **必须带 regex** |
| `rop --grep 'pop rdi'` | gadget 检索（较慢，带 grep） |
| `aslr` | 查看/切换 gdb 内的 ASLR |

## 6. 堆（glibc ptmalloc）

先用 `bins` 看全局，再按需深入；需要过滤时用 `pipe heap | grep -c Allocated` 先数一下 chunk 数量。

| 命令 | 说明 | 输出量 |
|---|---|---|
| `arena` / `arenas` | main_arena 信息 | 小 |
| `bins` | tcache / fast / unsorted / small / large 全部 bins | 中 |
| `tcachebins` / `fastbins` / `unsortedbin` | 单类 bins | 小 |
| `heap` | 遍历所有 chunk | **chunk 多时很大** |
| `vis_heap_chunks [n] [addr]` | 着色可视化，**总是带 n**（如 10） | 大 |
| `malloc_chunk <addr>` | 单个 chunk 头 | 小 |
| `find_fake_fast <addr>` | 查找可作为 fastbin chunk 的位置 | 中 |
| `try_free <addr>` | 模拟 free 的检查流程，说明会在哪条检查失败 | 中 |
| `mp` / `top_chunk` | malloc 参数 / top chunk | 小 |

解读：`bins` 中每条链格式 `0x20 [  2]: 0x5555...2a0 —▸ 0x5555...2c0 ◂— 0`，方括号是 count；
tcache 的 next 指针在 glibc ≥ 2.32 被 safe-linking 混淆，pwndbg 会显示解码后的值。
链里出现非 heap 区地址或 `[corrupted]` 表示元数据异常。

## 7. 其他实用

- `cyclic 200` 生成 De Bruijn 序列；崩溃后 `cyclic -l $rsp` 或 `cyclic -l 0x6161616c` 得偏移。
- `errno` 查看最近 errno；`argv` / `envp` 查看参数与环境。
- `handle SIGALRM ignore nostop noprint` 防止 alarm 杀进程。
- `set follow-fork-mode child` / `set detach-on-fork off` 跟随子进程。
- `pipe`：gdb ≥ 12 内建 `pipe <cmd> | grep x` 过滤输出，例如 `pipe info functions | grep -i read`。
- `shell <cmd>`：在 gdb 中执行 shell，但优先在 AI 自己的终端执行。
