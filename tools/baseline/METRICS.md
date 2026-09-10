# focusZ 重构基线（P0a / P0b）

- 日期：2026-09-10
- 被测二进制：`zig-out/bin/focusZ.exe`（ReleaseFast，GUI 子系统）
- 后端：**D2D/DWrite**（`FOCUSZ_TRACE` 确认 `renderer up: backend=d2d`）；对照跑 `FOCUSZ_BACKEND=gdip`
- 显示器：1440x900（逻辑）；应用 DPI 缩放 200%% → 默认窗口 2026x1471 物理像素（**越界**，见 FINDINGS #4）
- 工具链：Zig 0.16.0；`tools/check_layers.ps1` 需用 pwsh 7 运行（Windows PowerShell 5.1 解析不过，见 FINDINGS #8）

## 1. 测试基线

| 命令 | 结果 |
|---|---|
| `zig build test` | **46/46** |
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

采集命令（重构后照跑同一脚本并与本表比较）：

```powershell
& .\tools\_regctl.ps1 -Scenario wheel -Scroll down -FrameStats tools\baseline\frame_stats_wheel.txt -OutFile tools\baseline\ctl_wheel_c.png
& .\tools\_regctl.ps1 -Scenario typing -FrameStats tools\baseline\frame_stats_typing.txt -OutFile tools\baseline\ctl_typing_c.png
```

原始输出：`frame_stats_wheel.txt` / `frame_stats_typing.txt` / `frame_stats_smoke.txt`。
（注：`-FrameStats` 模式下驱动发 WM_CLOSE 走正常退出路径，帧样本才会落盘。）

## 4. 分层指标基线（`tools/check_layers.ps1 -Baseline`）

硬判据 1（raw Win32 `w.`/`gdip.` 前缀只允许在 `src/c.zig`/`src/platform/**`/白名单）：

- 白名单：`src/palette.zig`=109、`src/notify.zig`=73（P4 结束时清零）
- 违规：**15 个文件 / 1021 处命中**（P1 结束时目标：仅剩白名单；P4 结束：0）
  —— 数字含 P0b 帧耗时埋点带来的 app.zig +11（FrameStats 直接调 Win32）

| 文件 | 命中 |
|---|---|
| src/render.zig | 412 |
| src/main.zig | 204 |
| src/keymap.zig | 99 |
| src/build.zig | 76 |
| src/editor_manager.zig | 52 |
| src/file_io.zig | 43 |
| src/win32.zig | 34 |
| src/config.zig | 32 |
| src/search.zig | 14 |
| src/paint.zig | 13 |
| src/theme_manager.zig | 11 |
| src/viewport.zig | 8 |
| src/build_panel.zig | 7 |
| src/app.zig | 14 |
| src/overlay.zig | 2 |

硬判据 2（上向 import）：**none**

指标（不设阈值，仅记录曲线）：27 个文件 / 15 360 行；`main.zig`=2478、`render.zig`=2042、`editor.zig`=1344、`paint.zig`=1060、`keymap.zig`=1022、`palette.zig`=893、`editor_manager.zig`=709、`build.zig`=518。
（P0b 埋点后复测；曲线后续阶段用 `tools/check_layers.ps1 -Baseline` 的 [metrics] 段对照。）

## 5. A6 受控对比协议

**驱动**：`tools/_regctl.ps1`（P0b 新增）

1. `-ResetFixture`：确定性 fixture（1110 行）重写 `_t.txt`
2. 固定几何：`SetWindowPos(0,0,1200,800)` —— 使窗口完全落在屏幕内
3. 收敛等待：`-SettleMs 1600`（滚轮 tween 0.1s + 滚动条 1s hold + 0.35s fade）
4. 场景动作：`smoke / typing / overlay / build / split / fonts` + `-Scroll down|up`

**比较**：`tools/imgdiff.ps1 -A <base> -B <new> [-Ignore x,y,w,h]`
判据：`IDENTICAL`，或差异**全部**落在 `-Ignore` 矩形内时 `PASS(ignored=N)`；否则 `FAIL`。

**可重复性实测**（同一场景连跑两遍，D2D，受控驱动）：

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
> caret 说明：块状光标闪烁周期 5s，理论上两次运行相位可能不同（实测差异形态是一块 21x54 的 caret 区域）。受控驱动固定时序下实测为 IDENTICAL；若将来出现闪烁相位差，用 `-Ignore` 框住 caret 列即可（不要放宽到整行）。

## 6. 基线截图清单（`tools/baseline/`）

- 受控（A6 基线）：`ctl_smoke_{a,b}.png`、`ctl_wheel_{a,b}.png`、`ctl_typing_{a,b}.png`、`ctl_overlay_{a,b}.png`、`ctl_build_{a,b}.png`、`ctl_split_{a,b}.png`、`ctl_fonts_{a,b}.png`（各 1200x800）
- 手动回归（A5 参考，`_reg.ps1` 全场景）：50 个文件，日志 `reg_all.log`
- 探针：`f8_0_start.png`、`f8_1_panel_open.png`、`f8_2_after_f8.png`、`f8_3_after_f8_twice.png`（F8 行为裁定，见 FINDINGS #2）
- 解析：以 `a` 作为基线快照；重构后用同一驱动重采并与 `a` 比较

> 截图（~6 MB）不入 git（`.gitignore` 已加 `tools/baseline/*.png`）；文本记录入库。
