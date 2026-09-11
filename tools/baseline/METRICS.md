# focusZ 重构基线（P0a / P0b）

- 日期：2026-09-10
- 被测二进制：`zig-out/bin/focusZ.exe`（ReleaseFast，GUI 子系统）
- 后端：**D2D/DWrite**（`FOCUSZ_TRACE` 确认 `renderer up: backend=d2d`）；对照跑 `FOCUSZ_BACKEND=gdip`
- 显示器：1440x900（逻辑）；应用 DPI 缩放 200%% → 默认窗口 2026x1471 物理像素（**越界**，见 FINDINGS #4）
- 工具链：Zig 0.16.0
- **P6 更正**：`tools/check_layers.ps1` 在 pwsh 7 与 Windows PowerShell 5.1 下都能解析并 PASS
  （ASCII 重写后 5.1 也能跑，见 FINDINGS #8）。但它的 `[metrics]` 行数**随 shell 变**：
  同一文件 pwsh 7 报 `render.zig=1476 / main.zig=725`，PS 5.1 报 `1471 / 724`（5.1 按 ANSI 解码
  BOM-less UTF-8，整文件少读 5 行）；两个 shell 的 `Measure-Object -Line` 都不计空行。
  本文档与 README 里的历史行数取 **PS 5.1 口径**，引用时请注明（FINDINGS #12）。
  另：`tools/imgdiff.ps1` 用的是 `Add-Type -ReferencedAssemblies System.Drawing`，**必须用
  Windows PowerShell 5.1** 运行；在 pwsh 7 下会因 `System.Drawing.Common` 未引用而编译失败。

## 1. 测试基线

| 命令 | 结果 |
|---|---|
| `zig build test`（P2a 后） | **55/55**（新增 9 个事件层单测） |
| `zig build test`（P0 基线） | **46/46** |
| `zig build test-render`（D2D 默认） | **49/49** |
| `FOCUSZ_BACKEND=gdip zig build test-render` | **47 pass + 2 skip**（两个 D2D 专属用例按设计跳过） |
| `zig fmt --check src` | 干净 |

## 2. Buffer 基准（`--bench`，附注：**不含渲染路径**）

| 项目 | 总耗时 | 单次 |
|---|---|---|
| load + index 100K lines | 9 143 µs | 9 143 µs/op |
| 1000 same-spot inserts | 4 570 µs | 4 µs/op |
| 200 random-pos inserts | 119 187 µs | 595 µs/op |
| 20x 50-line pastes | 16 699 µs | 834 µs/op |
| 10000 byteToLineCol | 0 µs（计时精度不足） | — |

> README 里记录的旧数字（加载 33ms / 同点打字 9µs/op / 随机插入 ~2ms/op）已过时；以本表为准。
> 注意 `--bench` 只覆盖 Buffer 操作，**不能**当渲染性能判据 —— A9 用第 3 节的帧耗时。

## 3. 帧耗时基线（A9 判据）

度量：`FOCUSZ_FRAME_STATS=<file>`（P0b 埋点，paint 出口按帧记录 QPC 耗时，退出写 p50/p95/max）。
采集：`tools/_regctl.ps1` 同一驱动脚本，重构前后对比，阈值 ±10%%。

| 场景 | 帧数 | p50 | p95 | max |
|---|---|---|---|---|
| wheel down（8 格 + tween 收敛） | 83 | **16.51 ms** | 16.91 ms | 79.75 ms |
| typing（HELLO） | 7 | **5.98 ms** | 6.59 ms | 23.72 ms |
| smoke（静态，仅首帧） | 2 | **5.86 ms** | 5.86 ms | 18.15 ms |
| **P6 复测** wheel down | 75 | **11.98 ms** | 16.81 ms | 25.65 ms |
| **P6 复测** typing（HELLO） | 7 | **8.48 ms** | 15.74 ms | 18.26 ms |

> P6 复测条件：桌面处于锁屏（DWM 合成不同）、`tools/_regctl.ps1 -FrameStats`。wheel 的 p50/p95 都在
> P0 基线 ±10% 内且更快；typing 的 p50 高于基线 42%，但样本仅 7 帧 —— 已登记 FINDINGS #11 待复测，
> 本轮不作为回归结论。

采集命令（重构后照跑同一脚本并与本表比较）：

```powershell
& .\tools\_regctl.ps1 -Scenario wheel -Scroll down -FrameStats tools\baseline\frame_stats_wheel.txt -OutFile tools\baseline\ctl_wheel_c.png
& .\tools\_regctl.ps1 -Scenario typing -FrameStats tools\baseline\frame_stats_typing.txt -OutFile tools\baseline\ctl_typing_c.png
```

原始输出：`frame_stats_wheel.txt` / `frame_stats_typing.txt` / `frame_stats_smoke.txt`。
（注：`-FrameStats` 模式下驱动发 WM_CLOSE 走正常退出路径，帧样本才会落盘。）

## 4. 分层指标基线（`tools/check_layers.ps1 -Baseline`）

判据（P1a 精化，v2）：只统计**函数调用** —— `w.<fn>(` / `gdip.<fn>(`；常量与类型引用（`w.WM_PAINT`、
`w.RECT`、`w.WPARAM`…）豁免（它们是数据/布局，不是行为）；`gdip.*` 图形调用允许留在 `src/render*.zig`
（GDI+/D2D/DWrite 绑定就是渲染后端的实现细节，计划 §4.4）。

| 里程碑 | hard-A（Win32 调用） | hard-B（图形调用外溢） | hard-C（上向 import） | main.zig |
|---|---|---|---|---|
| P0b（旧判据 v1：前缀计数） | 15 文件 / 1021 命中 | — | none | 2478 |
| **P1a** | **12 文件 / 223 调用** | 1 文件 / 2 调用（main.zig 测试里的 GdipFlush） | none | **2412** |
| **P1b** | **6 文件 / 109 调用** | 1 文件 / 2 调用（同左，留 P3） | none | 2412 |
| **P2a**（事件层骨架，影子模式） | 1 文件 / 47 调用（不改调用点） | 1 文件 / 2 调用 | none（新增 `input/*` 均无 raw 调用） | 2415 |
| **P1c** | **1 文件 / 47 调用**（仅 `main.zig`：输入调用属 P2 事件层、像素测试脚手架属 P5） | 1 文件 / 2 调用（main 测试） | none | 2415 |

P1c 的手段：platform 追加 29 个**同形薄封装**（`createFileW/closeHandle/readFile/writeHandle/findFirstFile/
findNextFile/findClose/getCurrentDirectory/getFileAttributes/setFocus/postMessage/screenToClient/
setWindowPos/trackMouseEvent/setCapture/getKeyState/deleteFile/shellExecute/getModuleFileName` …），
调用点只改前缀、逻辑零改动；随后全库批量迁移 15 个文件，`src/win32.zig` 退役删除（raw 声明改由
`const w = @import("c.zig").w;` 直接引入）。当前允许边界：`c.zig`、`platform/windows.zig`=108、
`build.zig`=16（进程/管道）、`file_io.zig`=6（文件系统）、白名单 `palette.zig`=37 / `notify.zig`=25（P4 清零）。

P1b 后的允许边界（计划 §4.1 明确保留的实现文件）：`src/c.zig`、`src/platform/windows.zig`=80 调用、
`src/file_io.zig`=26（文件系统）、`src/build.zig`=36（进程/管道，对应 focus `build_system_windows.jai`）；
白名单 `palette.zig`=46、`notify.zig`=30（P4 清零）。
P1b 剩余违规：`main.zig`=68（属 P2 事件层重写）、`win32.zig`=13（待删）、`search.zig`=10、
`editor_manager.zig`=9、`keymap.zig`=5、`theme_manager.zig`=4（P1c）。

P1a 明细（hard-A 调用数）：`main.zig`=68、`build.zig`=36、`file_io.zig`=26、`editor_manager.zig`=25、
`keymap.zig`=22、`win32.zig`=13（待删）、`search.zig`=10、`paint.zig`=7、`theme_manager.zig`=6、
`viewport.zig`=5、`app.zig`=4、`overlay.zig`=1；白名单 `palette.zig`=46、`notify.zig`=30；允许
`src/platform/windows.zig`=35、`src/c.zig`。

指标（不设阈值，仅记录曲线）：P1a 后 29 个文件 / 15 544 行；`main.zig`=2412、`render.zig`=2042、
`editor.zig`=1344、`paint.zig`=1060、`keymap.zig`=1022、`palette.zig`=893、`editor_manager.zig`=709、`build.zig`=518。
（后续阶段用 `tools/check_layers.ps1 -Baseline` 的 [metrics] 段对照同一条曲线。）

## 5. A6 受控对比协议（P6 v2：先断言状态变化，再比像素）

**驱动**：`tools/_regctl.ps1`（P6 重写；批量入口 `tools/run_scenarios.ps1`）

1. `-ResetFixture`：确定性 fixture（1110 行）重写 `_t.txt`
2. 固定几何：`SetWindowPos(0,0,1200,800)` —— 使窗口完全落在屏幕内
3. 收敛等待：`-SettleMs 1600`（滚轮 tween 0.1s + 滚动条 1s hold + 0.35s fade）
4. 场景动作：`smoke / typing / overlay / overlay-mouse / build / split / fonts / wheel`
   `+ palette-keys / notify-stack / global-keys / cjk`
5. **每个"应有变化"的动作后面跟一条 ASSERT**，判据是三选一（全部可复现、失败即 exit 1）：
   - 窗口内容差异像素数（`ASSERT_OK <name> diff=N bbox=...`）
   - 窗口可见性/尺寸（`DumpWindows`：palette / notify 是独立 OS 窗口）
   - `FOCUSZ_TRACE` 行（`action <id>` / `build done ...` / `build error jump ...` /
     `notify push|paint|hide` / `text_input cp=0x..` / `palette option ...`）

**抓取（P6 起默认）**：`FOCUSZ_FRAME_DUMP=<path>` —— 应用每画完一帧就把 back buffer 写成
raw BGRA + `<path>.size`；驱动先 `InvalidateRect + UpdateWindow` 强制一次同步重绘再读文件，
因此拿到的**一定是当前状态的应用自绘帧**，且不受锁屏/遮挡影响。
`-ScreenCapture` 回到旧的 `CopyFromScreen`；`PrintWindow(PW_RENDERFULLCONTENT)` 只作为 `-FrameDump:$false`
的备选 —— 实测它对 D2D flip-model swapchain 会返回**旧表面**（面板已出现却拍不到，见 FINDINGS #2b ②）。

**比较**：`tools/imgdiff.ps1 -A <base> -B <new> [-Ignore x,y,w,h]`（PNG 之间）或驱动内建的
`[Drv]::Diff/DiffRegion`（raw 帧之间）。判据：`IDENTICAL`，或差异**全部**落在 `-Ignore` 矩形内时
`PASS(ignored=N)`；否则 `FAIL`。caret 容忍区仍是 `125,55,40,70`。

> **P6 警告（务必先读 FINDINGS #2b）**：v1 时代"同一场景两次 IDENTICAL"**不等于**场景正确 ——
> 交叉比对 `tools/baseline/ctl_*.png` 可得：`ctl_overlay_a ≡ ctl_smoke_b`（IDENTICAL）、
> `ctl_build_a ≡ ctl_overlay_a`，两者与 `ctl_smoke_a` 的差异只有 caret 区 1210 px。
> 也就是说 v1 的 overlay/build 场景**按键从未送达应用**，那些"IDENTICAL 通过"是空断言。
> 真实发生变化的场景：typing（diff=16058）、split（26418）、fonts（201376）、wheel（205626）。
> v2 的断言就是为杜绝这种情况加的。

**可重复性实测**（同一场景连跑两遍，D2D，受控驱动；⚠️ 见下方 v2 警告：overlay/build 两行是空断言）：

| 场景 | 结果 |
|---|---|
| smoke | IDENTICAL |
| wheel down（8 格 + 收敛） | IDENTICAL |
| typing（HELLO） | IDENTICAL |
| overlay（Ctrl+F + "const"） | IDENTICAL |
| build（Ctrl+B + F5 + 2.6s） | IDENTICAL |
| split（Ctrl+Alt+X→Right） | IDENTICAL |
| fonts（Ctrl+=） | IDENTICAL |

> 对照：早期用 `tools/_reg.ps1`（窗口位置/尺寸随机、截图含屏幕外区域）跑同一场景，两遍差异达 **21.7 万像素**（占满全窗）。
> 结论：**A6 必须用受控驱动**；`_reg.ps1` 保留给人工/交互回归（A5）。

**P1a 复验**（平台层搬迁后，同驱动重采 smoke/wheel/overlay）：

| 场景 | 基线 a vs P1a | 判定 |
|---|---|---|
| wheel down | IDENTICAL | 通过 |
| overlay | IDENTICAL | 通过 |
| smoke | 1210 px，bbox (133,62)-(154,116) = **caret 区** | `-Ignore 125,55,40,70` → PASS(ignored=1210) |

> 搬迁途中一度漏掉 `applyDwmCaptionColor`（标题栏配色），A6 立刻报出 **78 550 px** 结构性差异 ——
> 这正是受控对比要抓的"看起来没变"的回归。

**P1b 复验**（系统服务搬迁后，同驱动重采 5 个场景）：

| 场景 | 基线 a vs P1b | 判定 |
|---|---|---|
| wheel down | IDENTICAL | 通过 |
| overlay | IDENTICAL | 通过 |
| build（Ctrl+B + F5） | IDENTICAL | 通过 |
| split（Ctrl+Alt+X→Right） | IDENTICAL | 通过 |
| smoke | 1210 px caret 区 | `-Ignore 125,55,40,70` → PASS |

**P1c 复验**（薄封装批量迁移 + win32.zig 退役后，同驱动重采 6 个场景）：

| 场景 | 基线 a vs P1c | 判定 |
|---|---|---|
| smoke / wheel / overlay / build / split / typing | 全部 **IDENTICAL** | 通过（本次连 caret 相位都对齐） |
> caret 说明：块状光标闪烁周期 5s，理论上两次运行相位可能不同（实测差异形态是一块 21x54 的 caret 区域）。受控驱动固定时序下实测为 IDENTICAL；若将来出现闪烁相位差，用 `-Ignore` 框住 caret 列即可（不要放宽到整行）。

## 6. 基线截图清单（`tools/baseline/`）

- 受控（A6 基线）：`ctl_smoke_{a,b}.png`、`ctl_wheel_{a,b}.png`、`ctl_typing_{a,b}.png`、`ctl_overlay_{a,b}.png`、`ctl_build_{a,b}.png`、`ctl_split_{a,b}.png`、`ctl_fonts_{a,b}.png`（各 1200x800）
- 手动回归（A5 参考，`_reg.ps1` 全场景）：50 个文件，日志 `reg_all.log`
- 探针：`f8_0_start.png`、`f8_1_panel_open.png`、`f8_2_after_f8.png`、`f8_3_after_f8_twice.png`（F8 行为裁定，见 FINDINGS #2）
- 解析：以 `a` 作为基线快照；重构后用同一驱动重采并与 `a` 比较

> 截图（~6 MB）不入 git（`.gitignore` 已加 `tools/baseline/*.png`）；文本记录入库。
