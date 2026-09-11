# 剩余工作交接（P2b-2 / P4 / P3 / P5）

本文件是重构计划的执行交接：**谁接手都能按它落地并验收**。计划全文（v3.1，已批准）见
对话记录；下面是要点、当前状态、剩余任务与验收流程。

## 0. 仓库与上下文

- 仓库：`D:\code\awesome-editor\focusZ`（Zig 0.16.0 + GDI+/D2D 的 focus 编辑器复刻）
- 参考实现：`D:\code\awesome-editor\focus`（Jai 原版；`src/widgets/*.jai`、`modules/Input`、
  `src/platform/*`、`modules/Simp`、`src/draw.jai` 是四层封装的样板）
- 目标架构（已批准）：**平台层 `src/platform/`**（已完成）、**事件层 `src/input/`**（P2a 完成、P2b 待做）、
  **组件层 `src/widgets/`**（待做）、**渲染器 `src/render*`**（只抽 text/strips，待做）；
  `paint.zig` 不改名，`main.zig` 瘦身但不设硬阈值。

## 1. 当前状态（可安全接手）

| 提交 | 内容 |
|---|---|
| `d308174` | P0：基线锁定 + 护栏（自指测试修复、`tools/check_layers.ps1`、`FOCUSZ_FRAME_STATS` 埋点、F8 实机裁定） |
| `602085f` | P1a：`src/platform/{mod,windows}.zig` + 主窗口/消息路径迁移 |
| `e13381e` | P1b：系统服务（剪贴板/文件元数据/DWM/光标/进程/全屏/计时/环境与文件写） |
| `a1c3de6` | P1c：29 个同形薄封装 + 全库前缀迁移；`src/win32.zig` 退役删除 |
| `90da269` | P2a：事件层骨架 `src/input/{event,windows,input}.zig`（影子模式收集，行为不变） |
| `bd39339` | P2b-1：删除 F8 死分支 + 构建面板文案修正 |

基线数据与协议见 `tools/baseline/METRICS.md`；基线期发现见 `tools/baseline/FINDINGS.md`
（**动手前先读这两份**，尤其 FINDINGS #2b/#3/#8）。

当前硬指标：

- `zig build test`：**55/55**；`zig build test-render`：49/49（D2D）、`FOCUSZ_BACKEND=gdip` 47+2skip
- `zig fmt --check src`：干净
- `tools/check_layers.ps1 -Baseline`：hard-A（`w.<fn>(` 调用）违规 **1 文件 / 47 调用，仅 `main.zig`**；
  hard-B 2 调用（main 测试里的 `GdipFlush`）；hard-C 无上向 import
- 允许的 raw 边界：`src/c.zig`、`src/platform/**`、`src/file_io.zig`（文件系统）、`src/build.zig`（进程/管道）；
  白名单 `src/palette.zig`/`src/notify.zig`（P4 结束时必须清零）

## 2. 剩余任务

### P2b-2 事件层派发（最高优先）
1. `src/input/keymap.zig`：`Scope = enum { editors, build, palette, dialog }`、`KeyCombo`、
   `KeyMapping`、**纯函数** `mapEventToAction(a, scope, ev) ?commands.CommandId`（用户 config 绑定优先于默认表）、
   和弦状态机（泛化现有 `overlay.chord`：Ctrl+Alt+W/S/X/D 前缀 + 方向）。
   不新增命令枚举——`commands.CommandId` 已含导航与搜索开关（`commands.zig:47-52/95-96/101-104/211-213`）。
2. `src/actions.zig`：把 `keymap.executeFocusCommand`（1022 行 switch）整体迁出为
   `pub fn execute(a: *App, action: commands.CommandId) void`；内部 `GetKeyState(VK_SHIFT)` 改读 `a.input.mods`。
3. `main.zig`：主循环改 `while (platform.pumpMessage()) {}` 之外，wndProc 改为
   「输入消息 → `input.translate` → `input.push`」，并在泵返回后：
   `a.input.beginFrame() → 抽干 → widgets/键位派发 → a.input.endFrame()`（**顺序必须如此**：
   beginFrame 清上帧派生位，push 在其后）。**保护性回退**：若发现同批消息合并导致拖拽/滚动条异常，
   回退为"消息即帧"（pump 内每条消息后立即派发）。
   IME 不得受影响：不拦截 `WM_IME_*`，`TranslateMessage` 调用点不变；P2 验收**必须**有中文输入法实机场景。
4. 吸收剩余 47 处 main.zig 的 `w.<fn>(` 输入类调用（`TrackMouseEvent/SetCapture/ReleaseCapture/
   ScreenToClient/GetKeyState/PostMessageW` 等 platform 已有薄封装，改前缀即可）。
5. F8 已处理完（P2b-1）；`Shift+F4 = 上一个错误`（`main.zig` 的 `!shift`）必须保留。
6. 护栏单测：同批"按下+抬起"事件位序；滚轮连发（含 <120 小数累进）；键+字符同批的 `text_input_count` 抑制；
   `beginFrame` 后 push 的派生位在派发时可见；键位映射优先级与和弦。

**P2b-2 验收**：`zig build test` 全绿（新增用例计入）；`test-render` 双后端全绿；`zig fmt` 干净；
A6 受控对比（下述命令）关键场景 IDENTICAL 或差异可解释；中文输入法实机打字场景通过（`tools/_reg.ps1` 手测）。

### P4 组件层
- `src/widgets/mod.zig`：`ActiveWidget = enum { editors, overlay, dialog, build_panel }`、
  `activeWidget(a)`、`dispatch(a, ev) bool`（focus `main.jai:298` 的派发语义：活动组件先于全局键位表）、
  `update(a)`、`hotAt(a, x, y)`。
- 迁移：overlay（含 WM_CHAR/WM_KEYDOWN 的 overlay 分支 + **新增鼠标**：列表行点击选中/提交、框外关闭）、
  build_panel（**只处理面板可见时**的面板内事件；Ctrl+B/F8/Shift-F8/F4/Shift+F4/F5 留在全局键位表）、
  palette（保留自有窗口，wndProc 改走 `platform`→`input`→`handleEvent`；键位走 `Scope.palette`
  默认表：Esc/Enter/Backspace/Up/Down/PgUp/PgDn/Tab/Alt+C/W/R；**字符输入与 Ctrl+V 仍由 palette 自处理**）、
  notify（只 update + draw）、editors（`main.hitTest` + 鼠标分支迁移，**命中数学逐行不变**）。
- `overlay.kind == .confirm` 泛型化为 `GenericConfirmDialog(Details)`（focus `widgets/generic_confirm_dialog.jai` 同构）：
  buttons+key_codes+result 枚举；`Ctrl+W` 的 0x17 回声仍忽略；Enter 仍默认安全项。
- `keymap.zig` 里"PostMessageW 转发 WM_SYSKEYDOWN 给 palette"改为直调 palette 方法。
- 共享图元（放 `paint.zig`）：`drawRect/drawRoundedRect/drawBorder/drawButton/drawTextInput/drawScrollbar`，
  palette/notify 的 DIB 绘制改用它们。
- **P4 结束时**：`tools/check_layers.ps1` 的白名单（palette/notify）清零；`c10` 的教训必须保持——
  palette/notify 各持**独立 Renderer**、永不升级 D2D、`createForHdc` 遇 D2D 态先 `revertToGdip` 并 trace。

### P3 渲染器（缩小版，只做两件）
- 抽 `src/render/text.zig`（字体集合/DWrite 回退构建/测量缓存/UTF-16/`fallbackGlyphAvailable`）
  与 `src/render/strips.zig`（strip 条目/预算/gen 失效/`drawStrip`）。
- **不动** `render.zig` 的双后端与 frame/present/shiftFrame；**不可变项**（动工前重读现场）：
  ① `shiftFrame`（`render.zig:736-770`）是 EndDraw → `aux←frame` → `frame←aux` 两段区域拷贝，
  `frame_bmp` 身份恒定（swapchain canvas 要求），失败保留旧像素；② D2D strip 用 `strip_ctx`；
  `SetTarget` 不得在裁剪压栈时调用；clip 用 `ALIASED`；③ 设备丢失重建 + 连续 3 次失败回落 GDI+，
  `present()` 返回 bool；④ 只有窗口 renderer 升级 D2D；⑤ 增量滚动快速路径判定与语义不变。

### P5 收尾
- README 的「架构映射（focus -> 本项目）」表更新（`draw.jai`→`paint.zig`、Simp→`render.zig`、
  Input→`input/`、widgets→`widgets/`、新增 `platform/`），补一节"四层边界"。
- 把 `main.zig` 的 14 个像素/后端测试迁到 `src/test_render.zig`（`build.zig` 的 `test-render` 根改指它），
  并在 `tools/check_layers.ps1` 允许清单加入 `src/test_render.zig`（测试脚手架允许直接用 GDI 建离屏 DC）。
  这同时消化 main.zig 的 hard-B 2 处与硬-A 剩余大半。
- 视情况：`editor_manager.zig`→`editors.zig` 改名、hwnd 隐式化（**可选**；若做隐式化，平台层必须
  对空句柄 no-op 并加单测——见 FINDINGS #9）。

## 测试工具优先级（用户决策，2026-09-10）

<!-- test-tool-priority: orca-first -->

**优先 orca computer-use，行不通再用 PowerShell 脚本（`tools/_regctl.ps1` / `run_scenarios.ps1` / `imgdiff.ps1` 等）。**

理由（本会话实证）：

- **orca 的观测面是"人眼所见的桌面"**，能看见**应用自绘帧之外**的东西：IME 组合串与候选窗、系统对话框、
  DWM 边框/阴影、其他窗口、多显示器与 DPI、真实输入法与键盘布局，以及"卡不卡"的手感。
  本会话中"IME 候选窗不跟随光标""组合串字号过小""末行失焦隐藏"都是这一层才暴露的。
- **PS 脚本的观测面是应用自绘帧 + 内部状态**（`FOCUSZ_FRAME_DUMP` / trace 证人行 / 事件表 / 像素 diff）：
  它能逐字节比较、断言内部不变量、批量与 CI（`run_scenarios` 13 场景 60+ 断言、`check_claims` 38 条），
  但**看不到帧外像素**，且合成输入（`PostMessage`）不等于真实输入。

判定与回退（避免把规则用成教条）：

1. 现象/交互落在**帧外或端到端**（IME、系统 UI、跨窗口、真实输入法、DPI/多显示器、手感初筛）→ **orca 优先**。
2. 现象落在**帧内或需要内部不变量**（文本/光标/滚动/面板/覆盖层/像素一致/事件表）→ 用 PS 脚本，
   更便宜、可逐字节、可批量、可进 CI。
3. orca **行不通**时才回退 PS 脚本（并在提交信息或记录里写明原因）：
   - 需要数百次可重复断言或无人值守 CI（无桌面会话）；
   - 需要逐字节像素或内部状态（`scroll_line`、事件表、AA 差异）而 orca 只能给视觉判定；
   - orca 在该场景识别不稳定（OCR/视觉假阳假阴）。
4. 无论走哪条路，都必须守住已登记的判据纪律：
   - 截图/断言前**先断言状态变化**（FINDINGS #2b：不允许"两张图一样"当成功）；
   - 性能测量必须 `-FrameDump $false`（FINDINGS #17：帧转储本身让每帧多 15–25 ms）；
   - **禁止空断言**（`ctl_overlay_a ≡ ctl_smoke_b` 曾让 build/overlay "IDENTICAL 通过" 失效）；
   - 发现"帧外缺陷"后尽量固化成可断言回归（探针读回真实值 + trace 交叉断言），否则下次仍只能靠人工撞到。

## 3. 验收流程（每个阶段都要跑）

```powershell
# 1) 构建与测试
zig build
zig build test --summary all
zig build test-render --summary all
$env:FOCUSZ_BACKEND='gdip'; zig build test-render --summary all; Remove-Item Env:FOCUSZ_BACKEND
zig fmt --check src

# 2) 分层判据（硬判据失败即 exit 1；基线模式只报告）
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\check_layers.ps1 -Baseline

# 3) A6 受控对比（P6 起：先断言状态变化，再比像素）
#    每个场景都会 ASSERT（窗口内容差异像素 / 窗口可见性 / FOCUSZ_TRACE 行），
#    任一断言失败即非零退出 —— 不再可能出现"两次都一样（因为按键从未生效）"的空断言。
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\run_scenarios.ps1     # 12 个场景一次跑完 + 断言汇总
# 单场景（-OutFile 必填；PNG 是应用自绘帧，2374x1529@200%DPI）：
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\_regctl.ps1 -Scenario build -OutFile "$b\_x.png"
# 场景：smoke/typing/overlay/overlay-mouse/build/split/fonts/wheel(-Scroll down|up)/
#       palette-keys/notify-stack/global-keys/cjk/blur
#       （blur = 真实失焦：光标停在末行 -> 驱动激活自己的窗口把焦点拿走 -> 断言末行仍在，
#         见 FINDINGS #19）
# 抓取模式：默认 frame（FOCUSZ_FRAME_DUMP：应用自绘帧，锁屏/遮挡下依然有效且必定是最新）；
#           -ScreenCapture 回到旧的 CopyFromScreen；不指定时不再用 PrintWindow（对 D2D swapchain 会返回旧表面）。

# 4) 帧耗时（A9；阈值 ±10%%，对照 tools/baseline/frame_stats_*.txt）
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\_regctl.ps1 -Scenario wheel -Scroll down -FrameStats "$b\frame_stats_wheel_new.txt" -OutFile "$b\ctl_wheel_fs.png"
```

**纪律**：每阶段一个提交；提交前上面 1-4 全绿（或差异已定位并记录）；提交信息写清验收命令与实测数字。

## 4. 硬约束与陷阱（踩过的坑）

1. **`tools/*.ps1` 必须 ASCII**：Windows PowerShell 5.1 把无 BOM 的 UTF-8 脚本按 GBK 解码，
   中文注释变乱码会**破坏解析**（`switch`/哈希表报 "Unexpected token"）。需要中文时存 UTF-8 with BOM 或用 pwsh 7。
2. **读写 Zig 源码要用 `.NET` UTF-8 IO**：`Get-Content -Raw`/`Set-Content` 在 PS 5.1 下会损坏
   emoji/中文（踩过：main.zig 的 `"\u{1F600}"` 被写成 `?？`）。批量改源码用
   `[System.IO.File]::ReadAllText($p,[Text.Encoding]::UTF8)` + `WriteAllText($p,$t,$utf8NoBom)`。
3. **Zig `.{ }` 与枚举**：非穷尽枚举（`_,`）才允许 `@enumFromInt`；`platform.Handle`（HWND）与
   `w.HANDLE` 是不同类型，文件/进程句柄类薄封装用 `w.HANDLE`。
4. **A6 前先断言状态变化**（FINDINGS #2b，P6 已闭环）：`_regctl.ps1` 的 build 场景 `Ctrl+B` 曾从未生效，
   三次采集全 IDENTICAL。P6 的根因与修法（见 FINDINGS #2b/CLAIMS-AUDIT §5）：
   ①驱动注入路径（改用 queued PostMessage + `FOCUSZ_TEST_INPUT` 合成修饰位）；
   ②抓取路径（PrintWindow 对 D2D flip-model swapchain 返回旧表面，改用 `FOCUSZ_FRAME_DUMP`）；
   ③每个"应有变化"的动作都跟一条 ASSERT。**任何新场景都必须带断言**，否则视为未完成。
5. **caret 容忍区**：`-Ignore 125,55,40,70`（块状光标 5s 闪烁周期，相位不可控）；不要把容忍区放大到整行。
6. **不要回退既定设计**：palette/notify 保留独立 OS 窗口；`render.zig` 双后端不搬；`paint.zig` 不改名；
   不做 hwnd 隐式化（除非按 FINDINGS #9 单独评估）。
7. **沙箱**：`zig build` 需要写全局缓存；受限时用
   `$env:ZIG_GLOBAL_CACHE_DIR='<workspace>/.zig-cache/global'`。

## 5. 完成定义（DoD）

1. 四个目录 `platform/ input/ widgets/` 就位（渲染器只抽出 text/strips）；
2. `zig build test` / `test-render`（双后端）/ `zig fmt` 全绿；A6 关键场景一致；
   帧耗时 p50/p95 不劣于基线 ±10%%；
3. `check_layers.ps1`：hard-A/B/C 全 0（白名单清零、`main.zig` 输入调用归零、`test_render.zig` 例外）；
4. README 架构表与四层边界成文；
5. 每阶段独立提交，提交信息含验收数字。
