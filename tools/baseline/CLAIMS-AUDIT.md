# 声称 vs 代码 逐条对账（P6 收尾，2026-09-11）

**范围**：`README.md`（尤其本批变更记录各节）、`tools/baseline/METRICS.md`、`tools/baseline/FINDINGS.md`
里所有"已改 / 已做 / 已实测 / 已通过 / 全绿"类声称。
**方法**：每条给出可复现命令或 `文件:行号`；结论三态 —— ✅一致 / ⚠️口径需修正（已在本文档与本批提交里修正）
/ ❌不符（已修）。
**自动化**：最易漂移的 20 条已落成 `tools/check_claims.ps1`（失败即 exit 1）。

## 0. 本轮环境（影响所有"实测"类声称的解读）

| 事实 | 证据 | 影响 |
|---|---|---|
| 工作站**处于锁屏** | `Get-Process LockApp` 有 1 个进程；`WindowFromPoint(600,400)` = `LockScreenBackstopFrame`（类名）覆盖 0,0-1440x900 | `CopyFromScreen` 抓到的是锁屏壁纸；`keybd_event`/`SendInput` 的按键进入安全桌面，**不进** focusZ 的输入队列 |
| 屏幕 1440x900（本进程 DPI 不感知口径），应用 200% DPI → 窗口物理 2026x1472 | `tools/_regctl.ps1` 打印 `RECT_BEFORE 74,74,1013,736`（=物理的一半）；FINDINGS #4 的"越界"结论仍成立 | A6 的 `a/b` 基线是**虚拟化 1200x800** 截屏 |
| 窗口内容仍可抓取：`PrintWindow(hwnd, hdc, PW_RENDERFULLCONTENT=2)` 有效 | 本轮新增 `Drv::ShotBits`；实拍图 `tools/baseline/_diag_pw_full.png` 显示完整编辑器（标题栏 + 正文） | 锁屏下 A6 改为 **window 抓取**（见 METRICS §5 修订） |
| 消息注入仍有效：`PostMessage(WM_CHAR)` 真的改缓冲区 | `POSTCHAR_B diff=16419 bbox=(133,21)-(1200,117)`（实验记录见 §5） | 受控驱动改用 **queued 消息** 注入，不再依赖前台窗口 |

> 结论：**锁屏环境下"屏幕截图对比"不可用**，但"窗口内容 + 消息注入 + 状态断言"三条链路可用。
> 这正是 FINDINGS #2b "A6 只证明两次一样、不证明两次都对"的升级版教训。

## 1. 构建 / 测试 / 格式

| # | 声称（出处） | 证据（本轮实测） | 结论 |
|---|---|---|---|
| 1.1 | `zig build test` **68/68**（README「四层架构落地」验收段） | `zig build test --summary all` → `3/3 steps succeeded; 68/68 tests passed`；exit 0 | ✅ |
| 1.2 | `zig build test-render`（D2D）**71/71** | 首次运行报 `69 pass, 2 fail`（两个**真实剪贴板**用例：`overlay and palette input fields accept clipboard paste`、`copy never scrolls the viewport`）；重跑 `Build Summary: 3/3 steps succeeded; 71/71 tests passed`；**终端模式连跑 3 次全绿**；随后 **D2D 20/20 次 + gdip 20/20 次全绿** | ⚠️ 环境相关抖动（剪贴板被占用时失败）。已登记 FINDINGS #10 |
| 1.3 | `FOCUSZ_BACKEND=gdip zig build test-render` **69 pass + 2 skip** | 抖动那轮报 `67 pass, 2 skip, 2 fail`；稳定后 20/20 全绿（含 2 skip） | ✅（同上抖动说明） |
| 1.4 | `zig fmt --check src` 干净 | exit 0，无输出 | ✅ |
| 1.5 | README「顺带（12a7061）…两种后端各 20 次连续运行 0 失败」 | 本轮复跑：`D2D_RESULT ok=20 bad=0` / `GDIP_RESULT ok=20 bad=0` | ✅ |

## 2. 分层判据（`tools/check_layers.ps1`）

| # | 声称（出处） | 证据 | 结论 |
|---|---|---|---|
| 2.1 | hard-A / hard-B / hard-C **首次全 0**（README P5 段、REMAINING-WORK DoD 3） | 严格模式（无 `-Baseline`）：`violations: 0 file(s), 0 call(s)` ×2、`[hard-C] upward imports none`、`RESULT: PASS`；exit 0 | ✅ |
| 2.2 | `check_layers` 白名单清空 | `check_layers.ps1` 参数默认 `[string]$Whitelist = ''`；报告 allowed 段无 `(whitelist)` 条目 | ✅ |
| 2.3 | 允许边界 = `c.zig` / `platform/**` / `file_io.zig` / `build.zig`（+P5 `test_render.zig`） | 报告 allowed：`src/build.zig`、`src/file_io.zig`、`src/platform/windows.zig=w=147`、`src/test_render.zig=gdip=2` | ✅ |
| 2.4 | METRICS §0「`check_layers.ps1` 需用 pwsh 7 运行（Windows PowerShell 5.1 解析不过）」 | 本轮用 **Windows PowerShell 5.1** 直接运行：同样输出 `RESULT: PASS`，exit 0 | ❌ **已修**：ASCII 重写后 5.1 也能解析；METRICS §0 已改 |
| 2.5 | METRICS/README 的 `render.zig=1471`、`main.zig=724` 等行数 | 同一提交、同一文件：**pwsh 7** 给 `render.zig=1476 / main.zig=725`；**PS 5.1** 给 `1471 / 724`（PS 5.1 把 BOM-less UTF-8 按 ANSI 解码，整文件少读 5 行）；`Measure-Object -Line` 两者都**不计空行**（render.zig 空行 118，故 1594 行文件报 1476） | ⚠️ 口径差异已注明（METRICS §4 修订）；数字本身与 PS 5.1 口径自洽 |

## 3. 规模 / 行数声称

| # | 声称 | 证据 | 结论 |
|---|---|---|---|
| 3.1 | `render.zig` **2042 → 1471**（P3，README 本批段） | `git show 51fb195:src/render.zig` = 2047（pwsh7）/2042（ps51）；`git show 90d5898:src/render.zig` = 1476/1471 | ✅（数字为 PS 5.1 口径） |
| 3.2 | 新增 `render/text.zig` **456** / `render/strips.zig` **227** | 实测 456 / 227（两口径一致） | ✅ |
| 3.3 | `main.zig` **1839 → 724**（P5） | `git show 90d5898:src/main.zig` = 1845/1839；`git show c01a20c:src/main.zig` = 725/724 | ✅（同上口径） |
| 3.4 | `keymap.zig` 的 1022 行 switch 整体迁到 `actions.zig::execute` | `actions.zig:111 pub fn execute`；`input/keymap.zig` 现 481 行且无 `executeFocusCommand` | ✅ |
| 3.5 | P1c「platform 追加 29 个同形薄封装」 | 仅能部分核实：METRICS 列名的 19 个封装在 `src/platform/windows.zig` 均存在；"29"是 P1c 批次计数，当前该文件 `pub fn` 94 个 | ⚠️ 不可逐条复核的历史计数（保留原文，不改） |

## 4. README 四层 / 组件声称

| # | 声称 | 证据 | 结论 |
|---|---|---|---|
| 4.1 | `widgets/mod.zig` 提供 `ActiveWidget`/`activeWidget`/`dispatch`/`update`/`hotAt` | `src/widgets/mod.zig:24/30/39/49/124` | ✅ |
| 4.2 | overlay 含**鼠标**：列表行点击选中/提交、框外关闭 | `src/overlay.zig:102-104`（鼠标分支）、`179-211`（`mousePress`/`mouseRelease`）；但列表行分支只对 `.commands`/`.files` 生效，而这两个 kind 走独立 palette 窗口 → **不可达**（FINDINGS #13） | ⚠️ 部分：框外关闭由 `overlay-mouse` 场景实测；**列表行点击既不可达也无测试**（口径已改） |
| 4.3 | `overlay.kind == .confirm` 泛型化为 `GenericConfirmDialog` | `src/widgets/dialog.zig:27 pub fn GenericConfirmDialog`、`:138 CloseDialog` | ✅ |
| 4.4 | palette「保留独立窗口 + Scope.palette 默认键位表；字符输入与 Ctrl+V 仍自处理」 | `src/input/keymap.zig` Scope.palette；`src/palette.zig:751` WM_CHAR 自处理 | ✅ |
| 4.5 | notify「只 update + draw」（README 本批段 / REMAINING-WORK §P4） | **`src/widgets/` 里没有任何 notify 引用**；`notify.update()` 只被自己的 `WM_TIMER`（`notify.zig:222`）调用 | ❌ **已修**：notify 不属组件层调度，措辞改为"notify 由自身 10ms WM_TIMER 驱动 fade/update，组件层不调度它" |
| 4.6 | `main.zig` 的 Win32 输入调用清零（hard-A 0） | 2.1 的 hard-A 0/0 + `main.zig` 不在 allowed 列表（即无 raw 调用） | ✅ |
| 4.7 | P4 收尾共享图元（`drawRect`/`drawRoundedRect`/`drawBorder`/`drawButton`/`drawTextInput`/`drawScrollbar` + `drawText`） | `src/paint.zig` 六个 `pub fn` 均在；palette/notify 调用点存在 | ✅ |

## 5. A6 受控对比声称（**本轮最重要的发现**）

对账方法：直接对 `tools/baseline/ctl_*.png` 做交叉 `imgdiff`（**不是**只比同名 `a/b` —— 那只能证明"两次一样"）。

| 比较 | 结果 | 解读 |
|---|---|---|
| `ctl_overlay_a` vs `ctl_smoke_b` | **IDENTICAL** | 查找覆盖层**从未出现** |
| `ctl_overlay_a` vs `ctl_smoke_a` | PASS(ignored=1210)，bbox=(133,62)-(154,116) | 差异**只有 caret 区**（1210 px） |
| `ctl_build_a` vs `ctl_overlay_a` | **IDENTICAL** | 构建面板**从未打开**（与 FINDINGS #2b 一致） |
| `ctl_build_a` vs `ctl_smoke_a` | PASS(ignored=1210) | 同上：只有 caret 差异 |
| `ctl_overlay_p5` vs `ctl_overlay_a` / `ctl_build_p5` vs `ctl_build_a` | IDENTICAL | "P5 复验通过"是**空断言** |
| `ctl_typing_a` vs `ctl_smoke_a` | FAIL diff=16058（区外 15543，bbox 首行文本区） | typing 场景**真的**改了内容 |
| `ctl_split_a` vs `ctl_smoke_a` | diff=26418，bbox=(1166,58)-(1199,799) | split 真的生效 |
| `ctl_fonts_a` vs `ctl_smoke_a` | diff=201376 | fonts 真的生效 |
| `ctl_wheel_a` vs `ctl_smoke_a` | diff=205626 | wheel 真的生效 |

**结论**：README「overlay / build … 全 IDENTICAL」与 METRICS §5 的 P1a/P1b/P1c 复验表里
overlay/build 行，属于**空断言**（驱动按键从未送达应用，两次跑的都是"什么都没发生"的同一状态）。
✅ 已修：README 该段改写为本轮实测结论并加了空断言警告；METRICS §5 增补"v2 协议 + 判定前提"；
驱动本身在本批修好——根因是三条独立缺陷叠加（注入路径 / 抓取路径 / 无断言），详见 FINDINGS #2b；
修好后 `build` 场景 6/6 断言通过（`build-panel-open diff=906660`，bbox 正是面板所在的底部 25%），
`overlay` 场景 3/3（`overlay-open diff=174780`）。

## 6. 受控驱动的状态断言（本轮新增，替代"看两张图一样不一样"）

FINDINGS #2b 的教训落地为**每个"按键后应有变化"的场景都必须先断言状态变化**：

| 场景 | 断言（实测输出，`tools/run_scenarios.ps1`） |
|---|---|
| `smoke` | `capture-not-blank ink=35527` |
| `typing` | `typing-inserts-text diff=20131` |
| `overlay` | `overlay-open diff=174780` → `overlay-typed diff=11917` |
| `overlay-mouse` | 打开 `diff=175990` → 点条内 `IDENTICAL`（不关闭）→ 点框外：底带回到开面板前 `IDENTICAL` |
| `build` | `build-panel-open diff=906660`（bbox = 面板所在底部 25%）+ `action toggle_build_panel` + `build done exit=1 errors=9` |
| `split` | `split-right-pane diff=464176` |
| `fonts` | `font-size-up diff=579700` |
| `wheel` | `wheel-scrolls diff=724894` |
| `palette-keys` | Alt+X `FocusedPalette vis=True` → Down `diff=113239` → Esc `vis=False` → Enter `vis=False` → Alt+C/W/R 各一条 `palette option ...` trace |
| `notify-stack` | `notify push count=1 text="Saved _t.txt"`、`notify paint count=1 alpha=255`（回归守卫）、`vis=True`、堆叠 44→113 px、内容 ink=1815 |
| `global-keys` | Ctrl+B `diff=906660`、F5 `diff=35625`、F8/Shift+F8/F4/Shift+F4 → `build error jump file=` ×4 trace（帧变化随 caret 相位，作为旁证） |
| `cjk` | `CJK glyphs diff=17193`、emoji `diff=16944`、`text_input cp=0x4F60`、`text_input cp=0x1F600` |

> 合计 **60/60 断言通过**（12 个场景；`tools/run_scenarios.ps1` 退出码 0，0 个失败场景）。
> **勘误**：本文件与 README 初稿把总数写成 64（按场景数估算而非实测），上一条提交信息里也沿用了
> 该数字；以本节实测的 60/60 为准（场景/断言数：1+2+3+5+6+2+2+2+12+7+13+5 = 60）。
> 说明：`diff` 是应用自绘帧（2374x1529 @200% DPI）上的变化像素数。

## 7. 性能声称

| # | 声称 | 证据 | 结论 |
|---|---|---|---|
| 7.1 | wheel down p50 **10.13ms** / p95 **16.69ms** / max 37.36ms（P5）；P0 基线 16.51/16.91/79.75（README 本批段） | 本轮 `-Scenario wheel -FrameStats`：`frames=75 p50=11.98ms p95=16.81ms max=25.65ms` | ✅ p50/p95 均在基线 ±10% 内（p50 比基线更快 27%）；max 受本轮环境影响（锁屏 + DWM 合成） |
| 7.2 | typing 基线 p50 5.98ms（METRICS §3） | 本轮 `frames=7 p50=8.48ms p95=15.74ms max=18.26ms` | ⚠️ 比 P0 基线 +42%，**超出 ±10% 阈值**；样本仅 7 帧且本轮桌面锁屏，已登记为待复测项（FINDINGS #11），不作为回归结论 |
| 7.3 | METRICS §2 `--bench` 表（9143 / 4570 / 119187 / 16699 µs） | 本轮 `focusZ.exe --bench`：6725 / 3224 / 76364 / 8765 µs | ✅ 同量级且更快（机器状态差异；METRICS 已注明"以本表为准"的旧数字口径） |

## 8. FINDINGS 各项当前状态

| # | 原声称 | 本轮证据 | 状态 |
|---|---|---|---|
| #1 | 自指测试已修（P0b） | 断言按文件内容推导，`zig build test` 68/68 | ✅ 闭环 |
| #2 | F8 死代码 + 文案矛盾 | `main.zig` 死分支已删；`paint.zig:1013/1015` 文案 = `Ctrl+B hide`；`check_claims` A1a/A1b/A1c 断言（`F8 hide` 0 次、`Ctrl+B hide` 2 次、完成态保留 F4 提示） | ✅ 闭环（文献行号已陈旧：`keymap.zig:327`→现 206；`main.zig:726-732` 已删） |
| #2b | 受控驱动 build 场景从未打开面板 | 见 §5；本轮修好驱动 + 加断言 | ✅ 闭环 |
| #3 | 通知窗从不显示 | 见任务 3 结论（FINDINGS #3 已改写为"已定性 + 已修"） | ✅ 闭环 |
| #4 | 窗口几何越界 | 本轮 `RECT_BEFORE 1013x736`（=200% DPI 下物理 2026x1472）；受控驱动仍固定到 1200x800 | ✅ 仍有效（登记保留） |
| #5 | build stamp 陈旧 `c9-render-abstraction` | 窗口标题实测 `untitled • • Focused [build c9-render-abstraction]`；`check_claims` A6a 守住 | ⚠️ **仍未闭环**（登记保留） |
| #6 | `--bench` 不含渲染路径 | 见 7.3，五项全是 Buffer 操作 | ✅ 仍有效 |
| #7 | 沙箱下 Zig 构建需 `ZIG_GLOBAL_CACHE_DIR` | 本轮策略为 danger-full-access，默认缓存可直接写 | ✅ 仍有效（环境相关） |
| #8 | `tools/*.ps1` 编码约束 | 三个 A6/A9 脚本在 PS 5.1 下**解析**无误（`check_claims` A7a）；但它们仍含非 ASCII 字节（check_layers=2、imgdiff=207；`_f8_probe`=186、`_copy_jump_check`=3）——"已重写为 ASCII"不准确 | ⚠️ 已改：规则改为"必须能在 PS 5.1 下解析"（新增自动断言），并列出残留非 ASCII 文件 |
| #9 | hwnd 隐式化（可选，未做） | 代码仍显式传 handle；平台层对空句柄 no-op（`platform.windows.zig:189` 等） | ✅ 未做（与记载一致） |

## 9. 本轮修正清单（随本提交落地）

1. README「四层架构落地」：A6 段改写为**实测口径**（overlay/build 为空断言；给出真实通过项 + 本轮 window 抓取说明）；notify 措辞修正（4.5）。
2. README「P2b-1」：`484 px` → `483 px`（与 FINDINGS #2 表一致）。
3. METRICS §0：删除"5.1 解析不过"的结论，改为"两者均可运行 + 行数口径差异"。
4. METRICS §4：补行数口径说明；§5：补"空断言警告"与 window 抓取协议修订。
5. FINDINGS：#2b/#3 收尾归档；#8 措辞更正；新增 #10（剪贴板用例抖动）、#11（typing 帧耗时待复测）、#12（行数口径）。
6. 新增 `tools/check_claims.ps1`（20 条断言，失败 exit 1）与本文档。
