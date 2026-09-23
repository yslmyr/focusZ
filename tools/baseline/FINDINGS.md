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

## 2b. 受控驱动的 build 场景没有真正打开面板（P2b-1 发现；**P6 已闭环**）

- 三次采集（P0a/P1b/P1c 的 `ctl_build_*`）与最新一次（文案修正后）**全部 IDENTICAL**，
  说明 `tools/_regctl.ps1` 的 build 场景里 `Ctrl+B` 没有生效（面板从未出现）。
- **P6 定性：三条独立缺陷叠加**（对账证据见 `CLAIMS-AUDIT.md` §5）：
  1. **注入路径**：`Drv::Key` 用 20ms 间隔连发 keybd_event（Ctrl↓ B↓ B↑ Ctrl↑），应用线程
     取到 `WM_KEYDOWN(B)` 时同步键态里 Ctrl 已经松开（focusZ 的修饰位来自 `GetKeyState`）；
     对照 split 场景用的 `Mods`+`Tap`（45ms 保持 + 两次 Tap 之间不松）是成功的。桌面锁屏时更彻底：
     注入的修饰键进入安全桌面，应用侧 `GetKeyState` 恒为 0。
     修法：驱动改为 **queued `PostMessage`**（真实 `WM_KEYDOWN`/`WM_CHAR`/`WM_*BUTTON`，应用照常
     pump→collect→dispatch），修饰位由 `FOCUSZ_TEST_INPUT=1` 下的 `WM_APP_TEST_KEY` 显式携带；
     未设该环境变量时应用完全忽略这条消息。
  2. **抓取路径**：`CopyFromScreen` 在锁屏时只能抓到锁屏壁纸；`PrintWindow(PW_RENDERFULLCONTENT)`
     对 D2D flip-model swapchain 返回**旧表面**——实测 Ctrl+B 后应用自绘帧里面板已出现（占客户区
     底部 25%），同一时刻的 PrintWindow 图里完全没有。
     修法：新增 `FOCUSZ_FRAME_DUMP=<path>`（应用画完一帧就把 back buffer 写成 raw BGRA + `<path>.size`），
     驱动在每次断言前 `InvalidateRect + UpdateWindow` 强制同步重绘再读该文件。
  3. **没有断言**：场景只看"两次截图像不像"，不检查"该变的变了没有"。
- 现状（P6）：`build` 场景 6/6 断言通过 —— `build-panel-open diff=906660`（bbox 正是 1200x800 里
  面板所在的底部 25%）、`action toggle_build_panel` trace、`build done exit=1 errors=9` trace。

## 3. 通知窗口从不显示（**P6 已定性并修复**）

- 原观察：`notifywin` 场景 `DumpWindows` 显示 `vis=False`；`notify`/`notifyearly` 抓图报 "not visible"。
  场景动作是：输入 `Z` → `Ctrl+S` 保存 → 等 2 s（`editor_manager.zig` 确有 `a.notify.push(note)`）。
- **P6 定性：两个独立原因**
  1. 那个场景的 `Ctrl+S` **根本没有到达应用**（驱动注入失效，同 #2b ①）→ push 从未发生。
     修好注入后 `DumpWindows` 稳定给出 `FocusedNotify ... vis=True`。
  2. **真缺陷在 `notify.zig` 的 `alphaNow()`**：累加器初值写成 255，于是"保持期"也走进了淡出分支，
     返回 `255-255 = 0`。`LayeredSurface.present(alpha)` 把它当 `UpdateLayeredWindow` 的
     `SourceConstantAlpha`——**0 = 全透明**。即窗口 `WS_VISIBLE`、内容也画了，但整段 hold（2.5s）
     完全透明，只在最后 350ms 淡出时闪一下，与"从不显示"的观察完全一致。
- **修复**：累加器初值 255 → 0（淡出仍走 0→255，外层 `255 - a` 得到 255→0），函数注释里本来就写明的
  "hold 全不透明、fade 255→0"恢复成立。**不改** ShowWindow 时机（仍是 `SW_SHOWNOACTIVATE`）、
  不抢焦点（`WM_MOUSEACTIVATE = MA_NOACTIVATE`、`SWP_NOACTIVATE` 未动）、不升级 D2D
  （notify 依旧持有独立 GDI+ renderer）。
- 证据（`tools/_regctl.ps1 -Scenario notify-stack -TraceOut tools/baseline/trace_notify.txt`）：
  `notify push count=1 text="Saved _t.txt"`；`notify paint count=1 alpha=255`（**回归守卫**：修复前是 0）；
  `FocusedNotify vis=True`；三条消息后堆叠高度 44 → 113；通知窗自绘帧 ink=1815，截图
  `ctl_notify_stack_notify.png` 可读到 "Saved" 文本。
  （`-OutFile` 的主帧是编辑窗口；通知窗另存 `<out>_notify.png`。）

## 4. 窗口几何越界 —— A6 早期不可重复的根因

- 屏幕 1440x900（逻辑，VirtualScreen）；应用按 200% DPI 创建客户区 1000x700 → 窗口 **2026x1471 物理像素**，
  **比屏幕还高**。
- `tools/_reg.ps1` 用 `CopyFromScreen` 抓窗口 rect：越界部分是屏幕外的桌面/垃圾像素；窗口位置每次不同
  （实测 49,49 / 74,74 / 196,196 / 343,329）。
- 实测：同一场景两遍比较差异 **217 292 像素**（占满整窗 bbox），完全无法做判据。
- 修复（`tools/_regctl.ps1`）：SetWindowPos 到 (0,0) + 尺寸落在屏幕内 + 固定 fixture + 收敛等待 → 同一场景
  两遍 **IDENTICAL**（7 个场景实测）。这解释了历史上"截图像素对比"为何只能当人工参考。

## 5. build stamp stale (CLOSED 2026-09-26)

- **已解决**：戳随交付推进（c9 → d1-review-0926-batches → d2-scc-dag），
  每轮交付在 README 顶部节与构建戳同步记录；check_claims.ps1 A6a 改为
  断言当前戳字面量且本条目保持关闭（同 commit 规则自此可执行）。
- 原始发现：`build_stamp = "c9-render-abstraction"` 与 README 记录脱节，
  实机标题栏无法回答"跑的是哪一版"。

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
  **P6 更正**：这三个文件仍含少量非 ASCII 字节（实测 check_layers=2、imgdiff=207 字节，来自头部中文说明），
  但都能在 PS 5.1 下**解析并运行**（`tools/check_claims.ps1` 的 A7 断言用 5.1 解析器逐个 ParseFile）。
  规则因此精确化为"参与验收的脚本必须能在 Windows PowerShell 5.1 下解析通过"，而不是"必须全 ASCII"；
  仍含非 ASCII 且未验证的脚本：`_f8_probe.ps1`(186 字节)、`_copy_jump_check.ps1`(3 字节)。


## 10. `zig build test-render` 的剪贴板用例会因剪贴板被占用而失败（环境相关抖动，P6 登记）

- 现象：`zig build test-render` 偶发 `69 pass, 2 fail`，两条失败用例是
  `overlay and palette input fields accept clipboard paste` 与 `copy never scrolls the viewport`
  —— 两者都走**真实剪贴板**（`clipboardCopy`/`clipboardReadText`）。同一二进制 `--listen` 之外
  连跑 3 次全绿；随后 D2D 20/20 + gdip 20/20 全绿。
- 定性：`OpenClipboard` 失败（其它进程占着剪贴板）时用例直接失败而不是跳过；与代码无关。
- 建议（未做）：把"剪贴板不可用"降级为 `error.SkipZigTest`，与 gdip 下 2 个 D2D 专属用例同一处理方式。

## 11. typing 帧耗时 p50 高于 P0 基线（待复测，P6 登记）

- METRICS §3 基线：typing p50 5.98ms（7 帧）；P6 复测：p50 8.48ms / p95 15.74ms / max 18.26ms（7 帧）。
- 超出 ±10% 阈值，但样本只有 7 帧，且本轮桌面处于锁屏（DWM 合成条件不同）；同一轮 wheel 场景测得
  p50 11.98ms（基线 16.51ms，反而更快）。**不作为回归结论**，解锁桌面后复测。

## 12. `check_layers.ps1` 的行数指标随 PowerShell 版本变化（P6 登记）

- 同一提交、同一文件：**pwsh 7** 给 `render.zig=1476 / main.zig=725`，**Windows PowerShell 5.1** 给
  `1471 / 724`（5.1 按 ANSI 解码 BOM-less UTF-8，整文件少读 5 行）。另外 `Measure-Object -Line`
  在两个 shell 里都**不计空行**（render.zig 有 118 个空行，1594 行的文件因此报 1476）。
- README/METRICS 里的历史数字取的是 5.1 口径；引用行数时必须注明运行 shell。

## 13. 组件层 overlay 的"列表行点击/提交"当前不可达（P6 登记）

- `src/overlay.zig` 的 `rowAt`/`mousePress`/`mouseRelease` 只对 `.commands`/`.files` 生效，但
  `openOverlay` 的全部调用点只有 `.find`/`.replace`/`.go_to_line`/`.confirm`（`actions.zig:214-220`），
  而 `.commands`/`.files` 走的是**独立 palette 窗口**（`a.palette.open(...)`）。因此行点击路径在生产里
  不可达（与 #2 的 F8 死分支同类），只有"框外关闭"可达。
- 处置（P6）：`overlay-mouse` 场景断言可达路径（点条内不关闭、点框外关闭并回到开面板前的底带状态）；
  行点击逻辑**当前没有任何测试覆盖**（本轮只登记；生产路径不可达，要覆盖需直接构造 `.files` overlay 的
  in-process 单测）；README 的措辞相应收紧为"鼠标：框外关闭可达；列表行点击为未接线路径"。

## 14. IME 候选窗不跟随光标（用户实机报告，2026-09-10；本批已实现定位，候选窗跟随待人工确认）

- **缺陷**：中文输入法可以输入，但**输入法的候选选择列表出现在窗口左上角**，不跟随编辑器光标。
- **根因**：全项目（含参考实现 focus，Jai 原版）**从未处理 IME 窗口定位** ——
  `grep -i 'Imm|WM_IME' src/` 与 `focus/src/` 均为空，`ImmSetCompositionWindow` /
  `ImmSetCandidateWindow` 一次都没被调用过，Windows 只能把组合窗与候选窗放在它自己的默认位置。
- **修法**（两次提交）：
  - `ea26a75`：光标客户区像素位置抽成**单一纯函数** `paint.caretClientPos`（`caretRowOffset` +
    `caretOrigin`），`drawPaneBody` 的光标块绘制改为复用同一函数（只有一处真相）；取整用 `@floor`，
    与 `Renderer.fillRect` 对 x/y 的 floor 一致 → 锚点就是绘制块的首个像素。
  - `35787ef`：平台层 `setImeCompositionPos(win, x, y)`（`ImmGetContext` 失败即 return →
    `COMPOSITIONFORM{CFS_FORCE_POSITION}` + `CANDIDATEFORM{dwIndex=0, CFS_CANDIDATEPOS}` →
    `defer ImmReleaseContext`），`paint.syncImePos` 带位置缓存（没移动就不进 IMM）；触发点为
    `WM_IME_STARTCOMPOSITION` / `WM_IME_COMPOSITION`（**不拦截，仍走 DefWindowProc**）、
    每输入帧尾、帧泵 tween 帧、`WM_SIZE`；`build.zig` 三个目标都链 `imm32`。
- **自动化证据**：`src/test_render.zig` 7 个新用例（锚点与**绘制块像素 bbox** 逐像素相等、多窗格、
  gutter/水平滚动、折行段行、滚动亚像素余量、锚点只在移动时才推、无 HWND no-op + 真实 HWND 不泄漏
  上下文）。本机真实 HWND 上 `ImmGetContext` 成功（用例打印 `context=true`），即两次 `ImmSet*Window`
  真的执行了；`cjk` 场景证明 `WM_CHAR` 路径未回归。
- **待人工确认**：候选窗/组合窗**是否真的贴着光标**。自动化只能证明"锚点 == 绘制块首像素"与
  "IMM 调用成功且上下文未泄漏" —— 候选窗是系统/输入法自己画的顶层窗口，无法在进程内断言。
  人工验证步骤见 `README.md` 首节「IME 组合窗/候选窗跟随光标」。

## 15. GDI+ 回退后端的 fillRect 比 D2D 偏移 1px（本批实测登记）

- 实测（`src/test_render.zig` 的光标用例，同一份代码、同一个整数矩形 `fillRect(10, 12, 20, 8)`）：
  D2D 后端实心像素 bbox = (10,12)-(29,19)；GDI+ 后端 = (11,13)-(28,19)（GDI+ 把矩形画在半像素处，
  抗锯齿后实心区上下左右各缩 1px）。
- 影响面：只在 GDI+ 回退路径（`FOCUSZ_BACKEND=gdip` 或 D2D 不可用）可见 1px 位移；既有像素用例
  都是同后端自比，所以从未暴露。新光标用例因此在 D2D 下要求逐像素相等、GDI+ 下允许 1px（用例内注明）。
- 未处理：不改 `Renderer.fillRect`（会动全部 A6 基线像素），登记备查。

## 16. 输入抑制预算挂起会吃掉下一个字符（用户报告；本批已修）

- **现象**（2026-09-10 用户复测）：Ctrl+Alt+X 分屏后，在新窗格里打的**第一个字消失**，之后恢复正常。
- **根因**：被消费的按键会武装 `Input.suppress_text_input`（等它的 WM_CHAR 回声来花掉预算）。
  但 `Ctrl+Alt+<字母>`（分屏/移动/复制窗格和弦）与 `Alt+<字母>`（开 palette）在真实键盘上是
  **WM_SYSKEYDOWN**，Windows 不会为它产生任何 WM_CHAR —— 预算从此一直挂着，直到用户下一个字符
  到达，于是那一个字符被当成回声丢掉。驱动场景测不出来：受控驱动显式 `PostMessage` 了 WM_CHAR 回声。
- **修法**：预算加 50ms 有效期（`input.zig` 的 `suppress_ttl_ms`）：回声在同一个消息批次里到达
  （微秒级），超过有效期就说明这个键没有回声，预算作废而不是吃真字符。
- **回归守卫**：`main.zig` 的 `a consumed chord does not eat the next typed character`
  （TTL 临时改大即红：`expected 721, found 720`）＋ `input.zig` 的 `a stale suppression budget never`
  `eats a real character`（同一窗口内仍会丢弃回声，原意不变）。

## 17. A9 帧耗时数字曾被驱动的 FOCUSZ_FRAME_DUMP 污染（本批更正）

- **更正（本批复核）**：上面这段把抖动归因于 vsync 相位是**不完整**的 —— 那些数字里很大一部分是
  **受控驱动自己的帧转储开销**：`tools/_regctl.ps1` 默认开 `FOCUSZ_FRAME_DUMP`，应用**每一帧**都要
  `readbackPixels`（GPU→CPU 读回 2374x1529 ≈ 14.5MB）+ 写盘，A9 的 `paint()` 因此多出 15–25ms/帧。
- **正确口径**：性能测量必须 `-FrameDump $false`（只有像素/断言对比才需要转储）。关掉后实测
  （解锁桌面、同一场景 `wheel -Scroll down`）：修复前 **152 帧 / p50 16.51ms / p95 16.89ms / max 30.14ms**；
  修复后（见 #18）**69 帧 / p50 3.75 & 4.11ms / p95 7.21 & 7.83ms**。
- 修复前的 16.51ms 正好是一个 vsync 周期：交互帧每帧都在 `Present(sc, 1, 0)` 等 vblank，而 152 帧里
  有 112 帧是保持期内**逐像素相同**的滚动条重绘（见 #18）。历史 `frame_stats_wheel*.txt` 都含这份
  转储开销，只能同口径自比，METRICS.md 的绝对值不能当真实帧耗时。

## 18. 交互帧等 vsync + 保持期空转重绘 —— 滚屏卡顿的真因（本批修复，用户第三轮复测）

- **现象**：滚轮滚屏与拖动滚动条滚屏都有「明显的卡顿」（用户 2026-09-10 第三轮反馈）。
- **定位**（临时 per-frame trace，帧转储关闭）：`present()` 的耗时 99% 是等 vblank（p50 16.8ms），
  而 D2D 绘制工作只有 1.4–2.4ms；一次滚轮爆发 152 帧中有 **112 帧**是 1s「保持期」里像素完全相同
  的滚动条重绘 —— 应用在这 1.3s 内一直卡在合成器节拍上，下一轮滚轮/拖动只能排队。
- **修法**：①`viewport.sbPaintNeeded`（跑 `sbOpacity` 但不绘制）让帧泵在保持期/已淡出时**跳过重绘**
  （152 → 69 帧）；②`Renderer.present(..., animated)`：交互帧（tween / 拖动滚动条 / 淡出）用
  **sync interval 0**，不再等 vblank（p50 16.51 → 3.75ms，p95 16.89 → 7.21ms）。
- 证据：`tools/baseline/frame_stats_wheel_nodump_ab.txt`（同场景开关转储 + 修复前后）、
  `tools/baseline/_ime_perf_pairs.txt`（A6 五场景像素对比：与上一批/`_ime_run4` 比只有既有差异类别）。
- 单测：`src/test_render.zig` 的 `the scrollbar hold skips repaints until the fade starts`；
  `check_claims` 的 A10l/A10m 断言这两处不再被改回去。

## 19. 光标在末行时失焦"隐藏末行" —— 滚动 tween 落点把 (scroll_line, scroll_px) 拆成一行（本批定性）

**现象**（用户实机，2026-09-10）：光标停在文件最后一行时，编辑器窗口失去焦点后末行消失，只剩倒数第二行贴在底部。

**证据链**（受控驱动 + `FOCUSZ_TRACE`；本批新增的证人行：`msg 0x..`（激活/失焦/尺寸类消息）、
`viewport <tag> scroll_line/scroll_px/scroll_px_target/yoff/rows/lines/client/client_real/pane_y/pane_h/lh`、
`pane draw first=.. last=.. lines=.. rows=.. extra=.. scroll_line=.. yoff=.. band=..`、
`clamp scroll_line A->B ..`）：

1. **失焦不碰视口**（与 focus 原版语义一致）。真实失焦那一刻收到的消息与随后的状态：
   `msg 0x86 (WM_NCACTIVATE 0) -> msg 0x6 (WM_ACTIVATE WA_INACTIVE) -> msg 0x1C (WM_ACTIVATEAPP 0) -> msg 0x8 (WM_KILLFOCUS)`，
   **没有 WM_SIZE**（trace 里 `client ` 行数不变，`client=2374x1529`/`client_real=2374x1529` 全程相同），
   `viewport killfocus scroll_line=1084 scroll_px=59825.2340 yoff=0.0000 rows=26 lines=1111 pane_h=1479.0000 lh=55.138466`
   —— 与失焦前逐字段一致。`src/main.zig` 的 WM_KILLFOCUS 只清 IME 组合门闩；上游 focus `draw.jai:915`
   `editor_is_active := editor_id == active_editor_id && Input.input_application_has_focus` 只改**绘制外观**。
2. **真正改 scroll_line 的是滚动 tween 的落点**。`Ctrl+End`（或滚轮滚到底）走
   `afterEdit -> clampScroll -> ensureCursorVisible -> scrollToLineTarget -> startScrollTween`；
   落点那一 tick 的旧代码是「先 `scroll_px = @round(start + (target-start)*t)`，再从**这个四舍五入后的 px**
   取 `scroll_line = floor(px/lh)`，**之后**才把 `scroll_px` 吸附成 target」。实测（1111 行、rows=26、
   max_scroll=1085、lh=55.138466）：`target = 59825.234`（= f32(1085*lh)）→ `@round = 59825` →
   `floor(59825/55.138466) = 1084`，而吸附后的 px 恰好落在 **1085 行的边界**上（`activePaneYOff == 0`，
   没有"半行探出"来补画一行）→ 绘制窗口 = `[scroll_line, scroll_line+rows-1] = [1084, 1109]`：
   **末行 1110 永远不画**（`pane draw first=1084 last=1109 lines=1111`），而同一时刻 `floor(scroll_px/lh)`
   明明是 1085 —— **(scroll_line, scroll_px) 自相矛盾，差了一行**。
3. **为什么"直到失焦才看见"**：滚动快路径（BitBlt 位移 + 只重绘暴露带）把小数帧里画过的"末行半行"像素留在
   back buffer 里；而落点那一 tick 因为 `scroll_anim_active` 已变 false、`sbPaintNeeded()` 又是 false，
   走了 `widgets/mod.zig::update` 的**提前 return（保持期不重绘）** —— 落点状态**没有排帧**。
   屏幕因此停在上一帧（看起来末行还在），直到**下一次全量重绘**（失焦 / exposure 必然带来）才把真相画出来。
   即：失焦不是原因，而是照出真相的那面镜子。

**证据（可复跑）**：

- 定位期的临时 trace（修复前）：
  `tween landed start=0.0000 target=59825.2340 px=59825.2340 lh=55.138466 rows_scrolled=1084`；
  `pane draw first=1084 last=1109 lines=1111 rows=26 extra=0 scroll_line=1084 yoff=0.000 band=full`。
- 失焦前后的自绘帧差异只落在末行带 `bbox=(120,1437)-(2373,1479)`（末行文本像素消失；同一区域剩下的差异是
  caret 5s 闪烁与滚动条淡出），**其它区域逐像素相同** —— 与"视口没动、只是那一次全量重绘没画末行"完全吻合。
- 修复后同一路径：`pane draw first=1085 last=1110 lines=1111 rows=26 extra=0 scroll_line=1085 yoff=0.000`
  （末行 = 最后一行被覆盖），失焦前后的末行带 ink 相同。

**边界（保持不动的既有不变量）**：不改 `visibleRows()` 的 padTop 口径、不改 `clampScroll` 的
"只在真实尺寸变化时收紧"、失焦仍然只改绘制外观（`onKillFocus` 只清 IME 组合门闩）。

**修法**（本提交）：
1. `viewport.rowFromPx(a, px)` 成为**唯一的 px -> 行**换算；tween 的每一帧（含落点）都从**最终生效的 px**
   取行 —— 落点先把 `scroll_px` 吸附到 target，再由它取 `scroll_line`（`floor(px/lh)` 与
   `activePaneYOff` 用的是同一个 px，两者不可能再差一行）。`wheelVertical` 的细粒度滚轮路径改用同一函数。
2. `widgets/mod.zig::update` 记住 `was_animating`：**落点那一 tick 照常 `invalidateScroll` + `UpdateWindow`**，
   落点状态立刻上屏，不再依赖之后偶然发生的全量重绘。
3. 失焦路径抽成具名函数 `main.zig::onKillFocus(a)`（只清 IME 组合门闩），供回归用例走**真实**失焦路径。

**回归（本提交，均可无人值守跑）**：

- `src/main.zig` 的 `the cursor-follow tween lands on the last row and a focus loss leaves it there`：
  真实几何（1110 行 + 末行有字、lh=55.138466、dpi=2、rows=26）；断言 `scroll_line == max_scroll`、
  `rowFromPx(scroll_px) == scroll_line`、末行行底在窗格内、caret 行 == `rows-1`，
  以及 `onKillFocus` 前后 `scroll_line/scroll_px/scroll_px_target` 全不动。
  **修复前**：`expected 1085, found 1084`。
- `src/test_render.zig` 的 `a full repaint after a focus loss keeps the last line's pixels on screen`：
  走真实 `onKillFocus` 后**全量重绘**，断言末行行带（x 跳过 caret、避开滚动条列）的 gutter ink 与文本 ink
  都在、且两次重绘逐像素同值。实测 `gutter_ink=122 / text_ink=1369`；**修复前**：`gutter_ink=0`
  （末行那一行连行号都没画）。

**受控场景 `blur`（本提交，`tools/_regctl.ps1` + `tools/run_scenarios.ps1`）**：
先把焦点真正交给编辑器（SendInput 点客户区，并断言 `GetForegroundWindow == 编辑器`），
`Ctrl+End` 把光标放到末行（blur 用专门的 fixture：1110 行、**末行有字**），
再让**驱动进程自己的顶层窗口**抢走焦点（真实 `WM_KILLFOCUS`，断言 trace 段里出现 `msg 0x8 `），
随后强制一次全量重绘（Poke，即失焦/exposure 会带来的那次）并断言：

| 断言 | 修复后 | 修复前 |
|---|---|---|
| `blur-last-line-covered`（`pane draw last == lines-1`） | rows 1084..1109（末行=1109） | **rows 1083..1108（末行不画）** |
| `blur-last-row-inside-pane`（末行行底 <= 窗格底） | y=1382.4..1437.6 <= 1479 | 同（行 y 由 trace 推出，同样红） |
| `blur-last-line-ink-before`（末行行带文本墨迹） | ink=4240..5194 | **~0** |
| `blur-focused-before-blur` / `blur-focus-really-lost` | 焦点真的在编辑器 -> 真的被抢走 | 同 |
| `blur-killfocus-message`（trace 段内新增 WM_KILLFOCUS） | 0 -> 1 | 同 |
| `blur-no-resize`（失焦期间**没有** WM_SIZE） | 0 条 | 同 |
| `blur-scroll-line-unmoved`（`viewport killfocus scroll_line=1084`） | 命中 1 条 | 命中 `scroll_line=1083`（同样的行，但值是漂移后的） |
| `blur-last-line-covered-after` / `blur-last-line-ink-after` | 末行仍在、ink 相同 | **全量重绘后末行消失** |

场景是**真实失焦**，必须有前台窗口可抢：这台机器上桌面是活动的（用户/其它进程会抢焦点），
所以 `blur` **要在桌面空闲时单跑**（本批实测：空闲桌面 2 次 12/12 通过；繁忙桌面 1 次 9/12，
失败的三条都是"编辑器拿不到前台"，属于环境而非代码）。同一轮的 `run_scenarios.ps1` 全跑为
**67/72 断言**（`overlay-mouse` 另有 2 条因同一环境原因失败），A6 帧对比也建议在桌面空闲时用
`imgdiff.ps1 -PairList` 复跑。





## 20. overlay 声称消费了字符键 —— 回声预算吃掉查找框的直输英文（用户报告；本批已修）

- **现象**（2026-09-11 用户报告）：Ctrl+F 打开的查找框里**直接敲英文无效**，切输入法反而能进。
- **根因**：`overlay.handleKey` 对**所有**按键 `return true`（含普通字符键）。分发器据此在
  `noteKeyboardOutcome` 里武装 `text_input_count`（可打印键 = 1）个回声抑制额度，于是紧随 keydown
  到达的**真实 WM_CHAR**（50ms TTL 内）被 `Input.next()` 当回声丢弃 —— 字符永远到不了
  `overlay.handleText`。IME 能进只是侥幸：组字吞掉了 keydown 的回声时机，提交串晚于 TTL 到达，
  额度已作废。OEM 键（`.` `/` `[`）当时反而幸存：其 KeyCode 非 printable，`text_input_count=0`，
  武装 0 个额度。
- **对照 focus**（`go_to_line_dialog.jai:16`）：dialog 把普通键交还给内层 Text_Input（返回 false），
  字符经 TEXT_INPUT 事件入框；只有真正消费的键（Enter/Esc/Backspace/方向…）返回 true。
- **修法**：① `overlay.handleKey` 尾部判定 `wantsTextInput`（无 Ctrl/Alt 且产生文本：printable
  KeyCode + OEM/小键盘 VK 段）→ 返回 false 放行；② 删掉 `widgets/mod.zig keyEvent` 里对 overlay 的
  二次路由（widget 分支已给过 overlay 首否决权，落空键应按 focus 走全局键表，而不是弹回 overlay）。
- **测试盲区（为什么一直没发现）**：单测 `one input frame drives...` 与场景 `Send-Text` 都只投
  **裸 WM_CHAR**（真键盘从不产生这种序列——每个字符自带 KEYDOWN）。新增单测
  `plain characters typed in an overlay reach its field` 逐字符模拟 KEYDOWN+WM_CHAR（修复前红：
  字段只剩 `"."`）；场景 `overlay` 追加 `Send-Key` 直输 + `overlay text cp=` trace 计数断言（=7）。

## 21. Ctrl+Shift+F "直接卡死"（用户报告；未复现，未修）

- **现象**（2026-09-11 用户报告，紧接 #20 之前）：Ctrl+Shift+F（`search_in_project` →
  `openSearchPalette`）"直接卡死"。随后用户复测**不能复现**。
- **已做**：`tools/repro_csF.ps1`（起 exe → 投 Ctrl+Shift+F → 轮询 `IsHungAppWindow`/WM_NULL 探针/
  CPU 时间 30 秒）保留在库；本机在 focusZ 仓库文件上跑无挂起。
- **嫌疑（未证实，按系统化调试流程不下结论）**：`openSearchPalette` 在 UI 线程**同步**做
  `refreshFileList`（向上找项目根后 `listFilesRecursive` 深度 8 递归枚举）+ `buildSearchCache`
  （逐文件读盘，上限 64MB）。冷缓存/慢盘/解析出超大根目录时表现为秒级到分钟级的"卡死"。
  复现前不动代码；若再发，先跑 repro 脚本看 CPU 是否在涨（忙等 vs 阻塞），再决定是否把
  快照挪后台线程。

### #20 续：对抗审查跟进（同日）—— AltGr 残留 + 覆盖缺口

- **审查方法**：独立评审子代理（对照 focus main.jai / go_to_line_dialog.jai / Input/windows.jai）
  + 同类全量自查（dialog/palette/build_panel/config/trace/VK_PROCESSKEY）。
- **Important（已修）**：`wantsTextInput` 把 Ctrl+Alt 一律当非文本键 → **AltGr 字符（欧陆布局的
  `@ [ \` 等，Windows 报告为 Ctrl+Alt）在 overlay 里仍然打不出**。focus 的机制查实：dialog 把
  Ctrl+Alt 键也交还（内层 Text_Input 对不认识的键返回 false）→ main.jai else 分支 arm 后被
  `alt_pressed` 清零 → WM_CHAR 入框（focus 只收 WM_CHAR，AltGr 字符就是 WM_CHAR）。
  修法：`wantsTextInput` 对 `ctrl and alt`（含 Shift 层）返回 true 交还；纯 Alt 仍消费
  （Alt+A = replace-all / 加速键）。代价与 focus 相同：AltGr 撞上已绑定的 Ctrl+Alt 组合
  （P/A/N/W/S/X/D 与和弦前缀）时动作触发而非字符入框 —— 原版亦然。
- **Important（按 parity 记录，不修）**：用户 focus-config 可绑**无修饰键**（parseKeyCombo 接受
  `Y action`），此时 overlay 打开时敲该键 = 动作在背后触发 + 字符被回声预算吃掉。focus 行为
  逐字相同（declined → Action_Editors 表触发 + echo 被吃）。已在 parseKeyCombo doc 注释警示。
- **Minor（不修，已优于原版）**：Alt+<字母> 被消费后预算挂 50ms（其回声是 WM_SYSCHAR，
  focus 的收集器同样不收——windows.jai:251 只防哔声）。focus 无 TTL 会一直挂着；focusZ 有
  FINDINGS #16 的 50ms TTL 兜底。
- **覆盖缺口（已补）**：单测补 AltGr 帧（Ctrl+Alt+'Q' + WM_CHAR '@'）与小键盘帧
  （vk 0x66 + WM_CHAR '6'），字段断言扩为 `ok.@6`。
- **复核裁定**：评审称 focus 的 alt 清零在 handled 分支之外——查实为 **else 分支内**
  （main.jai 缩进 + 语义），focusZ 的 noteKeyboardOutcome 本就逐字对齐，未改。

## 22. 审查 r2 的 P0/P1 落地记录（批次 0-3，本批）

来源：tools/baseline/ADVERSARIAL-REVIEW-r2.md（1 主线自查 + 5 路子审 + 可执行验证）。
按报告的落地顺序分批修复，每条先在仓库坐实再修：

- **批次 0（451d107）**：P0-1 Enter 键位（plain(.enter)=open_entry 遮蔽换行分支，
  改绑 break_line 对齐 focus 默认表）；P0-2 convertIndentation 写 '\n'、无条件补尾换行；
  P1-1a _FORTIFY_SOURCE=0（ReleaseSafe 编不过）；P1-2 tab_size 钳制 [1,64]。
- **批次 1（9201741）**：P0-4 剪贴板 copy/paste 两侧精确分配 + GlobalSize 判界；
  P0-5 保存失败通知；P0-6 统一退出闸口 requestQuit（X/Alt+F4 都过脏检查与完整 teardown）；
  P1-6 clipboardReadUtf16 判界顺序。
- **批次 2（0e46afa）**：P0-7 replaceAll 先分配后释放；P0-8 nextOccurrence heap_cap；
  P0-9 命中/测量按码点步进（utf16CodepointUnits/Bytes 唯一实现）；P0-10 insertTextMulti
  watermark；P2-19 insert 行索引失败 panic。
- **批次 3（本批）**：P1-4 requestKill 同时杀 job+进程、读循环 kill 后 5s 硬超时
  （CancelIoEx 防 stack OVERLAPPED 悬挂）、out_read/spawn 错误路径句柄泄漏；P1-5
  joinAsyncLoad 进 WM_DESTROY；P1-7 pointX/pointY + palette 坐标符号扩展；P1-8 的
  makeResources DWrite 失败改走完整 revertToGdip（裸翻标志会让 strip 缓存里的 COM
  位图走 GdipDisposeImage —— 类型混淆）。
- **P1-8 未竟部分（有意）**：tryInitD2d 早退泄漏设备链、swapchain 创建失败白窗两条
  保持现状 —— 报告自述其前置条件本机不可构造，重排初始化顺序对已验证的 D2D 主路径
  回归风险大于收益。留待有真实复现再做。
- 每批验收：`zig build test`、`zig build test-render` 双模式（ReleaseFast/ReleaseSafe）
  全绿 + `zig fmt --check` + 受控场景。
