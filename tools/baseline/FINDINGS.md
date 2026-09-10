# P0 基线期发现（登记项）

本文件记录 P0 期间核对代码/实机时确认的既有问题与工具约束。**除第 1 项（已在 P0b 修掉）外，其余都是登记**：
它们的修复分别属于 P2（F8）、P4（notify）、P5/后续（build stamp），不在 P0 范围内动手。

## 1. 自指回归测试（P0b 已修）

- `main.zig:2045` 的 "startup load path keeps the trailing empty row (real file)" 断言 `src/paint.zig` 的
  `lineCount()==1127`（硬编码行数）。任何对 paint.zig 的增删 —— P3/P4 计划内就会动它 —— 都会让这条与内容
  无关的回归变红。
- 处理：断言改为按读到的内容推导（磁盘换行数 + 1，文件以换行结尾已由前一行断言保证），语义不变。
  `zig build test` 46/46 仍绿。

## 2. F8 死代码 + 文案自相矛盾（行为已实机裁定；P2 处理）

- `keymap.zig:327` 把 F8 映射到 `go_to_next_build_error` 并**先消费**按键，因此 `main.zig:726-732` 的
  `VK_F8 → 切换构建面板` 分支**不可达**（死代码）。
- `paint.zig:932/934` 的面板文案却写着 `(F8 hide)` / `(F4 next / Shift-F4 prev / F8 hide)`，与实现矛盾。
- 权威语义在 focus 默认配置里：`focus/config/default.focus-config:341,407-410` = `Ctrl-B = toggle_build_panel`、
  `F8 = go_to_next_build_error`、`Shift-F8 = go_to_previous_build_error`（focusZ 的 keymap 与之一致）。
- 实机探针（`tools/_f8_probe.ps1`，截图用 `tools/imgdiff.ps1` 比较）：

  | 比较 | 差异 | bbox | 解读 |
  |---|---|---|---|
  | 启动 → Ctrl+B | 718 410 px | (0,745)-(2025,1470) | 面板确实打开（下半屏变化） |
  | 打开面板 → 按 F8 | **483 px** | (2014,745)-(2025,904) | 仅右侧滚动条列变化，**面板没有消失** |
  | 再按 F8 | 119 px | 同一滚动条列 | 同上 |

  结论：**F8 不切换面板可见性**，走的是 `go_to_next_build_error`（无构建输出时无可见效果）。
- 待办（P2）：删除 `main.zig:726-732` 死分支（不构成行为变化）；文案只修错误的那段 —— 运行态
  `(Ctrl+B hide)`、完成态 `(F4 next / Shift-F4 prev / Ctrl+B hide)`；`F4 / Shift-F4` 是**可达且真实**的行为
  （`main.zig:733` 的 `!shift` 参数），保持不动。`F5`（`main.zig:725`）同样可达。

## 2b. 受控驱动的 build 场景没有真正打开面板（P2b-1 发现，驱动待修）

- 三次采集（P0a/P1b/P1c 的 `ctl_build_*`）与最新一次（文案修正后）**全部 IDENTICAL**，
  说明 `tools/_regctl.ps1` 的 build 场景里 `Ctrl+B` 没有生效（面板从未出现），因此该场景
  既没有覆盖面板绘制，也无法用作文案变更的判据。
- 文本修正本身由代码审查 + `zig build` 确认；"面板标题文案"的像素级验证需要修好驱动
  （例如按键后断言面板高度变化，或用 `_reg.ps1` 的 build 场景做人工确认）。
- 同类风险：任何"按键后应有状态变化"的场景都应在截图前断言该变化（RECT/状态栏/面板高度），
  否则 A6 只证明了"两次都一样"，而不是"两次都对"。

## 3. 通知窗口从不显示（观察；P4 迁移 notify 前需定性）

- `notifywin` 场景的 `DumpWindows`：`FocusedNotify|FocusedNotify|vis=False|100,100,300x80` —— 窗口类已注册、
  窗口已创建，但可见性始终 false；`notify` / `notifyearly` 场景抓图同样报 "not visible"。
- 场景动作是：输入 `Z` → `Ctrl+S` 保存 → 等 2 s；`editor_manager.zig:753` 确有 `a.notify.push(note)` 调用点。
- 影响：P4 迁移 notify 组件时，若把它当作"工作正常的基线"会把缺陷一并搬过去。建议 P4 动工前单独定性
  （push 未触发 / ShowWindow 时机 / 10 ms 淡出计时器把窗口提前隐藏）。

## 4. 窗口几何越界 —— A6 早期不可重复的根因

- 屏幕 1440x900（逻辑，VirtualScreen）；应用按 200% DPI 创建客户区 1000x700 → 窗口 **2026x1471 物理像素**，
  **比屏幕还高**。
- `tools/_reg.ps1` 用 `CopyFromScreen` 抓窗口 rect：越界部分是屏幕外的桌面/垃圾像素；窗口位置每次不同
  （实测 49,49 / 74,74 / 196,196 / 343,329）。
- 实测：同一场景两遍比较差异 **217 292 像素**（占满整窗 bbox），完全无法做判据。
- 修复（`tools/_regctl.ps1`）：SetWindowPos 到 (0,0) + 尺寸落在屏幕内 + 固定 fixture + 收敛等待 → 同一场景
  两遍 **IDENTICAL**（7 个场景实测）。这解释了历史上"截图像素对比"为何只能当人工参考。

## 5. build stamp 陈旧（登记）

- `app.zig:21` `build_stamp = "c9-render-abstraction"`，而 README 已记录到 c15；实机标题栏显示
  `Focused [build c9-render-abstraction]`。
- 影响：实机验证时"跑的到底是哪一版二进制"无法从标题确认（README 里记过 stale-exe 混淆的代价）。
- 建议：P1 顺手改为与当前批次一致，或改成编译期注入的短 hash/时间戳。

## 6. `--bench` 不含渲染路径

- `main.zig:1115-1161` 的五项全是 Buffer 操作（加载/插入/粘贴/byteToLineCol）。A9 已因此改用帧耗时
  （`FOCUSZ_FRAME_STATS`）作为判据，`--bench` 仅作附注。

## 7. 沙箱下的 Zig 构建（工具约束）

- `zig build` 需要写全局缓存（默认 `C:\Users\<user>\AppData\Local\zig`）。文件策略为 workspace-write 时
  会报 `CacheCheckFailed` / `unable to load 'c.zig': AccessDenied`（不是代码错误）。
- 变通：`$env:ZIG_GLOBAL_CACHE_DIR='<workspace>/.zig-cache/global'`。

## 8. tools/*.ps1 的编码约束（本次两次真实踩坑）

- Windows PowerShell 5.1 把**无 BOM 的 UTF-8 脚本按 ANSI/GBK 解码**：中文注释变乱码，而乱码里一旦出现
  引号/反引号就会破坏解析 —— 本次表现为 `switch` 分支与哈希表字面量报 "Unexpected token"（两次都误判为
  语法问题）。
- 规则：`tools/*.ps1` 一律 ASCII（英文注释）；必须写中文时存 UTF-8 with BOM，或用 pwsh 7 运行。
- `tools/check_layers.ps1` / `tools/_regctl.ps1` / `tools/imgdiff.ps1` 已按此规则重写为 ASCII 版。
