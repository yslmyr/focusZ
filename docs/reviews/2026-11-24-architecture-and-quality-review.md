# focusZ 架构与代码质量综合审查报告（2026-11-24；2026-11-29 复审修订版）

> **审查范围**：当前磁盘工作区全量源码（`src/**/*.zig` 共 68 个文件、43,739 物理行 / 40,490 非空行；含 `build.zig` 127 行、`src/c.h`、32 个未提交修改文件 `+4563/-695` 行与未跟踪的 `src/projects.zig` 1,136 行），以及 `tools/` 测试与门禁脚手架。自 `2026-11-24 01:59` 以来源码零改动，全部行号与磁盘现状严格一致。
> **审查方式**：4 个只读审计分片并行深挖（静态图与核心引擎 / 渲染与帧循环 / 工作区与 LSP / 测试与门禁实测）+ 首轮对抗复核（`2026-11-24`）+ 独立二审源码逐条核验与修订（`2026-11-29`，详见附录 B）。修订过程未改动任何源码、构建脚本或可执行文件，仅更新本报告。

---

## 一、执行摘要与基线门禁实测结果

### 1.1 总体判断

自 `2026-09-26` 架构整改与 `2026-11-04` LSP 评审以来，focusZ 的底层原语安全与单一缓冲区正确性已取得实质性进步：`SmallBuf` 与 `num` 纯叶子原语上线、全局 `lineContentBig`/`active_lang` 清零、LSP P0 级（CJK F12 偏移、管道无限阻塞、`absPathInto` 相对路径诊断、死进程回收）均已落地，新近还完成了 Focus 式 VSync 平滑滚动管线与多项目工作区注册表（`src/projects.zig`）。

然而，**多模块组合状态与新近增量改造形成了新的结构性风险集中带**，主要体现在四方面：

1. **分屏与多项目生命周期断裂**：`splitPane` 共享 `*Buffer` 但把 `dirty` 留在 `Editor`、把 `path/mtime/encoding/had_crlf` 留在 `BufferSlot`，导致兄弟分屏可静默丢编辑，且一侧 Save As / Move / Delete 后另一侧 `Ctrl+S` 会把内容写回旧路径甚至静默复活已删除文件（P1-1）；分屏后在第二窗格直接 `Ctrl+W` 还会让两窗格共用同一个 `*Editor`（P2-6）。`projects.zig` 切换项目未清理内置 LSP server（耗尽 `max_servers = 4`，P1-4），保留脏文件会污染目标项目会话（P2-9），带文件参数启动一次后会擦除 `focused.session` 中的 `project:` 使下次无参启动不再自动回到原项目（P3-16，注册表内文件列表仍保留），且 `config.loadConfig` 存在早退泄漏旧配置、同目录双解析并篡改构建命令、全局遮蔽项目级 `[lsp.*]` 三重高危缺陷（P1-2/3/5）。
2. **输入破坏、窗口循环与长期被掩盖的 GDI+ 回归**：默认绑定的 `Alt+J/K/E/D/H/L` 持续平滑滚动在先松 `Alt` 后不仅不会停止，还会按键盘重复速率把字母持续写入文档（P1-11，代码级确认）；此外存在 Win32 模态拖拽缩放 `WM_PAINT` 假绘冻屏（P1-9）、`WM_DPICHANGED` 未处理（P1-10）、`sortLines` 撕裂 UTF-8 续字节（P1-12）以及 OOM 破坏撤销/多光标原子性（P1-13..16）。另查明 `paint/chrome.zig` 传入 `radius = 0.0` 导致 GDI+ `fillRoundRect` 失效、**GDI+ 渲染测试 #23 实测失败**（P1-8）实为 **`2026-09-27` 提交 `62ef0844` 起长期存在的历史回归**（并非 11-24 新引入），只因 `build.zig` 未将 `FOCUSZ_BACKEND` 纳入缓存键且默认跑 D2D 而被 `zig build test-render` 的 `cached` 绿灯长期掩盖（P1-17）。
3. **架构耦合回潮**：`2026-09-26` 复审一度归零的强连通分量（SCC）因 `A6` 拆分后的结构别名墙、`history`/`deferred`/`lsp/manager` 接入与新增 `src/projects.zig` 嵌入 `App` 而**回弹为 4 个文件级 SCC（共 23 文件，含 13 文件上层 SCC #1）+ 1 个 `paint/ <-> widgets/` 目录级双边环**，且 `tools/check_layers.ps1` 漏检 `projects.zig` 与 `paint/`（P1-18）。
4. **未提交工作区与交付标识滞后**：`git status` 存在 **33 个未提交项**（32 个修改文件 + 未跟踪 `src/projects.zig`）；`app.zig:25` 的 `build_stamp` 仍停留在 `"d2-scc-dag"`，未能区分 `2026-09-26` 之后的 LSP、项目管理与 VSync 平滑滚动迭代。

### 1.2 缺陷分布总览（2026-11-29 复审校准后）

| 严重度 | 数量 | 核心风险域 |
|---|---|---|
| **P0（正常路径必崩/必毁数据）** | **0** | 单窗格与常规加载/退出 P0 历史问题已修；分屏场景丢编辑与默认按键先松 `Alt` 写字符归入 P1 |
| **P1（高危崩溃 / 数据破坏 / 冻屏 / 严重卡顿 / 门禁失真）** | **19** | 分屏 `dirty`/路径失步与旧文件复活、配置/LSP 跨项目污染、大仓库同步卡顿、GDI+ #23 长期失败、模态 resize 冻屏、DPI 缺失、`Alt+J/K` 先松 `Alt` 写字符、`sortLines` 撕裂 UTF-8、OOM 破坏 undo/多光标原子性、门禁盲区与失效 |
| **P2（架构耦合 / 可自愈故障 / 视觉与性能退化 / 边界缺陷 / 测试债务）** | **38** | 4 个 SCC 与 `App` 膨胀、分屏 `Ctrl+W` `*Editor` 别名、单侧关闭误发 `didClose`（1s 自愈）、脏文件污染目标会话、构建面板状态失真、`.frame_pump` 淡出延迟、`wrapSegments` 二阶越界与 `[256]` 截断、分屏折行抖动/滚动条错算、`Alt+<key>` 吞首字、测试覆写 `focused.session` 等 |
| **P3（工程清理 / 边界微瑕 / 死代码 / 仓库卫生）** | **16** | 死导出/样板、`tools/` 358 文件 / 60.2MB 膨胀、全局 `var` 残留、测试依赖 CWD、分屏搜索缓存重复、扫描深层目录静默截断、`globSegment` `[...]` 未实现、带文件参数启动后不再自动恢复项目等 |

### 1.3 基线门禁与构建产物实测

| 检查项 | 执行命令 / 产物 | 实测结果 | 关键细节与备注 |
|---|---|---|---|
| **代码规模** | `src/**/*.zig` + `build.zig` | **68 文件**（63 生产 + 5 测试），**43,739** 物理行 / **40,490** 非空行 | `build.zig` 127 行；工作区 32 修改 + `src/projects.zig`（1,136 行） |
| **分层检查** | `pwsh -NoProfile -ExecutionPolicy Bypass -File tools/check_layers.ps1` | **exit 0（RESULT: PASS）** | `[hard-A]`..`[hard-F]` 表面全 0 违规；但规则漏检 `projects.zig`、`paint/` 等（见 P1-18） |
| **格式化** | `zig fmt --check build.zig src/` | **exit 0** | 全仓格式合规 |
| **单元测试** | `zig build test --summary all` + 仓库根直跑 `test.exe` | **exit 0**（27/27 cached）；直跑 **234/234 通过**（0 skipped） | `test.exe` 编译于 `11-24 02:00:57`；含 4 个空 `test_0` 容器块；非仓库根 CWD 跑 `projects.zig` 失败（233/234，见 P3-13） |
| **D2D 渲染测试** | `zig build test-render` + 仓库根 `$env:FOCUSZ_BACKEND='d2d'` 直跑 `test.exe` | **exit 0**；直跑 **65/65 通过** | 含误泄入的 `64/65 editor.test_0`、`65/65 actions.test_0`；非仓库根 CWD 跑 #26 失败（64/65，见 P3-13） |
| **GDI+ 渲染测试** | `$env:FOCUSZ_BACKEND='gdip'` 直跑同一渲染 `test.exe` | **exit 1**；**60 passed, 4 skipped, 1 failed** | 跳过 4 项 D2D 专属测试（#4/#5/#6/#20）；**#23 自 `09-27` 起失败**（`overlay shadow missing at top-3: px=d0d0d base=d0d0d`）；`zig build test-render` 会缓存假绿 |
| **声明一致性** | `pwsh -NoProfile -ExecutionPolicy Bypass -File tools/check_claims.ps1` | **exit 1（40/45 passed）** | 5 项断言因正则未同步近期重构而失败（`A10b`, `A10l`, `A11b`, `B1a`, `B1b`） |
| **根目录二进制同步** | `focusZ.exe` vs `zig-out\bin\focusZ.exe` | **已同步**（SHA256 一致） | 均为 `3,010,560` 字节，`2026-11-24 02:04:04`，`SHA256 = F35E535BA5...` |

> [!WARNING]
> **测试副作用提示（已发生）**：`src/test_main.zig:1218-1244` 的 `saveSessionThrottled` 测试直接覆写当前工作目录的 `focused.session` 且不做备份与恢复。`2026-11-24 15:18:36` 审查实测跑单测时，已将仓库根目录真实 `focused.session` 覆盖为 9 字节 `active:0\n`（详见 P2-38）。在修复该测试隔离前，**仓库根运行单元测试务必先备份 `focused.session`**。

---

## 二、架构评估与依赖结构演化

### 2.1 分层健康度与静态指标

底层核心继续保持良好的低耦合纪律：
- **12 个零项目依赖生产模块**：`c.zig`（仅 `win32`）、`commands.zig`、`field.zig`、`input/event.zig`、`langs_data.zig`、`lsp/protocol.zig`、`num.zig`、`regex.zig`、`render/hash.zig`、`small_buf.zig`、`token.zig`、`wchar.zig`（其中 `small_buf.zig` 与 `num.zig` 仅 `@import("std")`）。
- **全局状态大幅收敛**：全仓 32 个模块/容器级可变 `var`（27 生产 + 5 测试 `lsp/e2e.zig`），**共享可变暂存缓冲区（如历史 `lineContentBig`）已归零**；27 个生产 `var` 均为原子计数（2）、OS/窗口/trace 单例（7）、帧转储环境变量缓存（3）与进程级 DWrite/单色字体度量缓存（15）。
- **危险转换与吞错现状**：
  - `catch {}`：**9 生产 / 5 测试 = 14 处**（仅 `buffer.zig:180` 与 `editor/multicursor.zig:484` 等少数路径未打日志，其中 `buffer.zig:180` 构成 P1-13 风险）；`catch |_| {}`：**0 处**。
  - `catch unreachable`：**6 生产位点（含 `file_io.zig:922` 模块级测试助手）/ 15 测试块内 = 21 处**。
  - `@intFromFloat`：**3 生产 / 90 测试 = 93 处**，生产全数经 `num.zig`（`:16, :21`）与 `viewport.zig:61` 有限性/边界守卫；`@intCast` 303/76/379、`@ptrCast` 170/49/219、`@alignCast` 24/2/26。

### 2.2 `@import` 依赖图与 SCC 演化（对照 `2026-09-26`）

通过独立解析 `src/` 全量 68 个 `.zig`（及 63 个生产文件）的 `@import` 边并运行 Tarjan 算法，**全量图与生产图均存在 4 个非平凡 SCC（共涉及 23 个文件）**，外加 1 个目录级双向循环：

1. **SCC #1（13 文件，上层业务与状态根巨型环）**：
   `app.zig`, `config.zig`, `deferred.zig`, `editor_manager.zig`, `history.zig`, `lsp/manager.zig`, `palette.zig`, `palette/draw.zig`, `palette/filter.zig`, `palette/win.zig`, `projects.zig`, `search.zig`, `viewport.zig`。
   - *演化对比*：相比 `2026-09-26` 原报告的 14 文件 SCC（当时在整改后一度降为 0），`actions.zig`、`notify.zig`、`overlay.zig`、`paint.zig`、`theme_manager.zig`、`widgets/build_panel.zig`、`widgets/dialog.zig` 已经脱离 SCC；但随着 `A6` 拆分子文件、`deferred`/`history`/`lsp/manager` 接入以及 **`src/projects.zig` 直接被嵌入 `App` 结构体（`app.zig:589`）同时反向导入 6 个业务模块**，环体演化为 13 文件。其中 `palette/filter.zig:273` 为刷新搜索缓存直接将 `self.host` 强转回 `*app.App` 并导入 `search.zig`，击穿了 `palette.zig:116` 声明的 A5 宿主回调隔离。
2. **SCC #2（6 文件，`editor/` 声明别名环）**：
   `editor.zig`（`:100-187` 导出全部子模块方法）↔ `editor/{edit,linops,motion,multicursor,undo}.zig`（各自反向导入 `../editor.zig`，且 `multicursor.zig:14` 导入 `linops.zig`）。
3. **SCC #3（2 文件，`paint/` 内部环）**：`paint/caret.zig` ↔ `paint/pane.zig`。
4. **SCC #4（2 文件，`render/` 后端环）**：`render.zig` ↔ `render/d2d.zig`。
5. **目录级环（`paint/` ↔ `widgets/`）**：`paint/chrome.zig:10,13` 导入 `widgets/{confirm,build_panel}.zig`，而 `widgets/{dialog,editors,mod}.zig` 导入 `paint.zig`。
6. **残留小跨层边**：`build_run.zig`、`palette/filter.zig`、`widgets/dialog.zig`、`widgets/editors.zig` 导入 `render.zig` 仅为了 `render.trace`（实际是 `platform.trace` 的转发，见 `render.zig:80`）；`palette/draw.zig:12` 导入 `paint/primitives.zig` 因 `check_layers.ps1:125` 只禁止 `'paint.zig'` 而逃逸检查。

### 2.3 状态根耦合与生命周期边界

`App`（`src/app.zig:510-655`）目前以内联值形式直接聚合 14+ 子系统与超过 200 KB 定长数组（`Search.arena` 128 KB、`FrameStats.samples` 64 KB、3 份完整 `Renderer`、`lsp_cfg_*`、`lsp_diag_*`、`compl_labels`、`ProjectRegistry`、`Deferred` 队列等）。将控制器状态与持久化注册表按值塞入 `App`，不仅迫使所有子模块双向导入 `app.zig`，也导致：
- `paintFullFrame`（`paint.zig:248-283`）靠临时篡改 `a.workspace.buffer` / `a.workspace.editor` / `a.layout.draw_*` 全局视图字段来逐一绘制分屏，与 App 级单实例 `wrap_first_row` 和 `visibleRows()` 产生重入冲突；
- `Buffer`（内容、行索引、语言、edit_serial）、`Editor`（光标、undo 账本、viewport、**`dirty`**）与 `BufferSlot`（`path`、`had_crlf`、`mtime`、`encoding`）三层职责错位，一旦分屏共享 `*Buffer`，文件级元数据与脏状态即撕裂。

### 2.4 历史问题追踪矩阵（`2026-09-26` 审查/复审、`09-27` 遗留 & `2026-11-04` LSP 评审）

| 来源与编号 | 历史问题摘要 | 当前状态 | 核验证据与演化说明 |
|---|---|---|---|
| `09-26` A1/A2/A3 | `newUntitledBuffer` 双写、异步绕过 `appendSlot`、6 平行数组 + `had_crlf` 漏释放 | **已修复** | `app.zig:92,116` 收敛为 `ArrayList(BufferSlot)`，`appendSlot` 合同统一，`scroll_lines`/`Pane.scroll_*` 已移除 |
| `09-26` A4 | `legacyKeySwitch` 命令双轨分发 | **已修复** | `legacyKeySwitch` 已彻底移除；但 `widgets/editors.zig:176` `systemKeyFallback` 仍残留 `Alt+D` 等硬编码退路（P2-20） |
| `09-26` A5 | 14 文件 SCC + `render.zig -> highlight.zig` | **部分修复** | `render.zig -> token.zig` 已断边；但上层 SCC 回弹至 13 文件（含 `projects.zig`）+ `editor/` 6 + `paint/` 2 + `render/` 2（P2-1/2） |
| `09-26` A6 | `paint/main/editor/palette/render` 巨型单文件拆分 | **部分修复** | 已拆目录，但 `editor/linops.zig` 仍 1,459 行、`viewport.zig` 2,010 行、`editor_manager.zig` 1,870 行 |
| `09-26` A7 | 启动 `loadConfig` 与 `project_root` 顺序、exe 目录定位 | **部分修复** | exe 目录绝对路径与无参数会话后二次 `loadConfig` 已修（`main.zig:634,856`）；但现存在早退残留、同目录双解析篡改构建命令、全局遮蔽项目 LSP 新问题（P1-2/3/5） |
| `09-26` A7b | `wrap_key` 缺文档身份，分屏绘制串文档 | **部分修复** | `wrapTableKey`（`viewport.zig:803-823`）已混入 `@intFromPtr(buffer)` 与 `char_advance`；但表仍为 App 级单实例，分屏折行每帧抖动重建（P2-27） |
| `09-26` B1/B2/B3/B4/B7 | 绘制双管线、`stripKey` 三方言、单行输入框重复、UTF-16 样板、`sys_libs` 三遍 | **已修复** | `drawRowDecorations`/`drawTokens`/`stripKey`/`render/hash.zig`/`field.zig`/`wchar.toUtf16Z`/`sys_libs` 均已统一落地 |
| `09-26` B5/B6/A8 | 机械克隆、别名墙与死命令、命名撞车 | **部分修复** | `deleteAtAllCursors`/`SmallBuf`/`translate.zig`/`build_run.zig` 已落地；但 `editor.zig`/`palette.zig`/`render.zig` 仍有别名墙与少数死导出 |
| `09-26` 复审 P0-1 | `Ctrl+W` 关闭脏文件无确认 | **部分修复** | 单窗格已恢复（`actions.zig:458`）；但分屏共享 `*Buffer` 时兄弟 `dirty` 失步重新导致静默丢编辑（本轮 P1-1） |
| `09-26` 复审 P1 #2/#3/#4/#5/#6/#7/#8/#9/#10/#11/#13/#15/#16/#17 | UTF-8 BOM 校验、`&l` 悬垂指针、`notify` 字节截断、defaults 构建名 `.rodata` 释放、启动 errdefer、`toUtf16Z` 契约、`build_run` `name` UAF、stale wrap 表越界、`CancelIoEx`、保存 mtime 冲突、regex 深度耗尽、`draw_w=0`、wrap 字体键、`starts[0]` | **已修复** | 逐一核对源码均已补齐：`file_io.zig:753`、`actions.zig:134`、`notify.zig:86`、`config.zig:578`、`main.zig:164`、`wchar.zig:15`、`build_run.zig:108`、`viewport.zig:876,895,786,818,755`、`build_system.zig:430`、`editor_manager.zig:1651`、`regex.zig:107` |
| `09-26` 复审 P1 #12 | 保存始终转为无 BOM UTF-8 丢失原编码 | **部分修复** | `editor_manager.zig:1669-1675` 已弹窗提示 `n_saved_conv`（非静默），但磁盘原编码仍被单向改写（P2-21） |
| `09-26` 复审 P1 #14 | 项目 `[[build commands]]` `key_binding` 无确认执行任意命令 | **部分修复** | `widgets/mod.zig:175-179` 已触发 `n_keybind_run` toast 告知，但无信任确认门禁且命令面板不可见 |
| `09-26` 复审 §8 盲区 | `SetProcessDPIAware` 不响应 `WM_DPICHANGED` | **仍存在（升级 P1）** | `main.zig:404` 仅打 trace 不重构资源与字号（见 P1-10） |
| **`09-27` 遗留回归 (`62ef0844`)** | `paint/chrome.zig:208,215` 以 `radius = 0.0` 调用 `fillRoundRectArgb` 致 GDI+ #23 失败 | **长期失败（掩盖至今）** | 零半径调用与测试 #23 均源自 `2026-09-27` 提交 `62ef0844`，`render.zig` GDI+ `fillRoundRect` 自初始提交 `552dea3` 未变；被 `test-render` 缓存盲区（P1-17）与默认 D2D 掩盖至今（见 P1-8） |
| `11-04` LSP P0-1/P0-2/P0-4 | F12 反函数、读线程阻塞 `writePipe` 死锁、相对路径无诊断 | **已修复** | `lsp/manager.zig:797` 改用 `utf16UnitsToByte`；`platform/windows.zig:449` 实现带超时 overlapped `writePipe`；`diagKey`（`lsp/manager.zig:446`）统一绝对化 |
| `11-04` LSP P0-3 | server 池只增不减与死进程占位 | **部分修复** | `serverFor`（`lsp/manager.zig:210-222`）已回收 `!isAlive()` 进程；但存活的跨项目内置 server 在切换项目时不清理，4 次切换后仍打满 `max_servers = 4`（本轮 P1-4） |
| `11-04` LSP P1 | 补全 serial/重试/文件归属、诊断版本过滤、`didChange` 切换冲刷、`lsp_defs` 重载泄漏、`doc_versions` 全局共享、分屏诊断张冠李戴 | **已修复** | `lsp/manager.zig:344-420,518-522`、`config.zig:371-374`、`lsp/client.zig:324-330,1025-1029`、`paint/pane.zig:106` 均已修复（保留的仅是 `closeBuffer` 无条件 `onClose` 漏点，1s 自愈，见 P2-7） |
| **本轮新引入（`11-23/24`）** | VSync 循环 + `projects.zig` + `check_layers`/`check_claims` 漂移 | **本轮新引入** | `in_main_pump` 模态 resize 冻屏（P1-9）、`Alt+J/K` hold 滚动先松 `Alt` 持续滚屏并写字符（P1-11）、`.frame_pump` 相位漂移（P2-25）、`projects.zig` LSP 残留/会话污染/CLI 不再自动恢复项目（P1-2..5、P2-8/9、P2-15/16、P3-16）、`check_claims` 5 项 FAIL（P1-19） |

---

## 三、分级缺陷清单

### P0 严重故障（0 项）

经两轮对抗与源码复核确认：无单一常规打开/单窗格编辑路径必触发崩溃或无条件毁数据的 P0 级新缺陷。

---

### P1 架构、并发、崩溃、数据破坏与门禁高风险（19 项）

#### P1-1 分屏共享 `*Buffer` 元数据与 `dirty` 失步导致静默丢编辑与旧路径写回/复活
- **位置**：`src/editor_manager.zig:49-103, 206-252, 1651-1665`；`src/actions.zig:458, 794-860, 886-958`；`src/widgets/dialog.zig:189-198`
- **机理**：`splitPane` 创建第二个 `BufferSlot` 与第二个 `*Editor` 指向同一个 `*Buffer`。然而 `dirty` 存储在各 `Editor` 实例上，而 `path`/`had_crlf`/`encoding`/`mtime` 存储在各 `BufferSlot` 上。编辑一侧时 `applyEditNotification`（`:206-238`）同步了兄弟光标、滚屏和 undo，却**从未同步 `sibling.dirty = true`**；反之，在活动分屏执行 `saveFileImpl`（`:1664-1665`）、`reload_from_disk`（`actions.zig:810-813`）、`save_as`/`move_current_file`/`delete_current_file`/`convert_buffer_to_*`（`actions.zig:835-958`）时，仅更新 `slots[active]`。
- **影响**：
  1. 在分屏 A 编辑后按 `Ctrl+W` 选 `Don't Save` 关闭分屏 A，存活的兄弟分屏 B 持有已被修改的 `*Buffer`，但其 `dirty == false`，之后关闭 B、退出软件或切换项目均不会弹窗确认而**静默丢弃全部未保存修改**；
  2. 在分屏 A 普通保存后，兄弟分屏 B 仍保持旧 `mtime` 与错位 `dirty` 状态，触发虚假“磁盘冲突”弹窗（两槽共享同一 `*Buffer`，普通 `Ctrl+S` 不会用旧内容覆盖新内容）；
  3. **真实文件破坏路径**：在分屏 A 执行 **Save As / Move / Delete** 后，兄弟槽位 B 仍持有旧 `path`——此后在 B 按 `Ctrl+S` 会把共享缓冲区的新内容写回旧路径；在 Move / Delete 场景下，旧文件已从磁盘删除（`platform.fileMtime` 返回 `null`，`editor_manager.zig:1653` 的 `now != null` 不成立），**连冲突弹窗都不会触发**，直接静默复活已被移动或删除的旧文件。
- **修复建议**：将文档固有属性（`dirty`、`path`、`had_crlf`、`encoding`、`mtime`）下沉至 `Buffer`（或抽离共享 `Document`），分屏视图仅持有视口与光标状态；或在所有修改/保存/元数据变更出口遍历 `slot.buffer == buf` 的兄弟槽位强制同步。

#### P1-2 `config.loadConfig` 早退路径泄漏上一项目的键位、构建与 LSP 配置
- **位置**：`src/config.zig:450-458`
- **机理**：切换或关闭项目后，若当前无全局 `focus-config` 且目标目录（或无项目状态）也无 `focus-config`，`loaded_any` 为 `false`。`loadConfig` 在 `:450-455` 重置了 6 个标量布尔/数值设置后，于 `:457` 执行 `if (!loaded_any) return;`，直接跳过了 `applyParsedConfig` 中的释放逻辑（`:469-481`）。
- **影响**：上一个项目的 `a.keymap.user`、`a.keymap.build`、`a.build_commands`、`a.lsp_cfg_*` 定义以及运行中的配置型 LSP server 全部继续生效，跨项目持续“串味”。
- **修复建议**：在 `if (!loaded_any) return;` 之前即释放并清空 `a.keymap.user`、`a.keymap.build`、`a.build_commands`，并调用 `freeLspCfg(a)`。

#### P1-3 `config.loadConfig` 在 `CWD == project_root`（或 `exe_dir == project_root`）时双解析 `focus-config` 并篡改构建命令
- **位置**：`src/config.zig:282-307, 416-445`
- **机理**：`loadConfig` 仅在 `:416-418` 用大小写敏感的 `std.mem.eql` 对 `cwd == exe_dir` 的全局候选做去重，既未兼容 Windows 路径大小写差异，也完全未检查 `cwd == a.layout.project_root` 或 `exe_dir == a.layout.project_root`。从项目根目录启动、或用位于仓库根目录的 `focusZ.exe` 打开自身仓库时，同一份 `focus-config` 会在 `cand` 循环（`:422-429`）和 `project_root` 分支（`:431-445`）各解析一次。
- **影响**：不仅导致 `[[keymap]]`、`[[build commands]]` 和 `[lsp.*]` 全部翻倍、迅速占满 `[lsp.*]` 的 8 槽上限并使构建按键索引偏移；更严重的是，第二次解析进入 `[[build commands]]` 段首时，因第一次解析已压入命名命令导致 `cfg.build_commands.items.len > 0`（`:282`），段首的默认 `key: value`（如 `build_working_dir:`、`timeout_in_seconds:`、`key_binding:`）会直接**改写第一次解析出的最后一条命名命令**而非写入 `cfg.build_defaults`（与 P2-13 同源放大）。
- **修复建议**：维护已解析配置文件路径集合（通过大小写无关与斜杠规范化比对 `projects.pathsEqualIgnoreCase`），跳过任何重复路径；同时修复 `parse()` 在每文件进入 `[[build commands]]` 时使用文件内局部状态指向 `build_defaults`。

#### P1-4 项目切换泄漏内置 LSP server 并耗尽 `max_servers = 4` 上限
- **位置**：`src/projects.zig:520-528`；`src/lsp/manager.zig:33, 194-226, 288-325`
- **机理**：`applyProjectRootState` 调用 `config.loadConfig(a)`，后者仅通过 `stopConfigServers`（`:288-303`）停止 `s.def` 指针落入 `a.lsp_cfg_defs` 的服务，而对内置 `&builtin_defs[...]`（`typescript`/`python`）的运行实例不作处理。同时，若切项目保留了旧项目脏缓冲区（`kept_dirty`），`tick()` 遍历所有槽位调用 `serverForPath` -> `rootFor`（`:195`）时无条件返回新 `a.layout.project_root`。
- **影响**：在 4 个项目间切换后 `a.lsp_servers`（上限 `max_servers = 4`）被旧项目内置 server 占满，后续项目所有语言服务静默失效；保留的旧项目脏文件还会被交叉 `didOpen` 到新项目的语言服务器中。
- **修复建议**：切换 `project_root` 时回收无对应项目打开槽位的闲置 server（或提供按 `root` 淘汰 LRU/闲置 server 机制），并为脏文件按真实所属根目录或关闭迁移策略隔离 `rootFor`。

#### P1-5 全局 `[lsp.*]` 定义遮蔽项目级覆盖
- **位置**：`src/config.zig:180-185, 505-564`；`src/lsp/manager.zig:136-143`
- **机理**：`loadConfig` 按“先全局、后项目”的顺序解析并追加到 `cfg.lsp_defs`，`applyParsedConfig` 正序填入 `a.lsp_cfg_defs[0..]`，但 `definitionFor`（`lsp/manager.zig:137-143`）从下标 `0` 正向扫描且先匹配先返回。
- **影响**：全局 `focus-config` 中定义的 `[lsp.*]` 扩展名永远优先于项目本地 `focus-config` 覆盖，与“项目配置优先于全局”的既定语义相反，同时还额外占用 8 槽配额。
- **修复建议**：在 `applyParsedConfig` 中按 `[lsp.<name>]` 名称或扩展名由后者覆盖前者去重合并，或将 `definitionFor` 改为逆序扫描 `a.lsp_cfg_defs`。

#### P1-6 调色板无过滤缓存导致大仓库 `WM_PAINT`/`WM_MOUSEMOVE` 逐帧 `O(N)` 重算卡顿
- **位置**：`src/palette/win.zig:247, 274`；`src/palette/draw.zig:109, 128-133, 145, 178, 267-279`；`src/palette/filter.zig:43-253`
- **机理**：`Palette` 未缓存过滤与排序结果。在 `.files` 模式下，每次 `WM_PAINT` 调用 `filteredFiles`（遍历最高 25,000 条路径做模糊打分），每次 `WM_MOUSEMOVE`（经 `updateHoverFromY` -> `rowAt` -> `matchCount`）与滚轮事件也全量重扫 `file_list`；`.themes`/`.languages` 绘制循环在每行（12 次/帧）中重跑完整的 `nthTheme`/`nthLanguage` 排序；`trimPathPrefixToFit` 则按 UTF-8 码点逐一调用 `r.measureText`（GDI+ `GdipMeasureString`）。
- **影响**：大仓库下打开 `Ctrl+P`、移动鼠标悬停或滚动列表会反复卡死 UI 线程。
- **修复建议**：在 `Palette` 上缓存当前查询文本对应的有序结果集（仅在输入变化或 `onFilesUpdated` 时重建），使绘制与鼠标命中变为 `O(1)` 读数组；`trimPathPrefixToFit` 改用二分或后缀单次测量估算。

#### P1-7 全局搜索 `buildSearchCache` 同步阻塞 UI 线程且 `runSearch` 逐键全行转小写
- **位置**：`src/search.zig:45-118, 238-283`
- **机理**：打开 `Ctrl+Shift+F` 时，`buildSearchCache` 在 UI 线程同步遍历最多 25,000 个工作区文件，每个文件触发 `fileSize` + `loadFile` 两次 Win32 打开/读取调用，直到累计 64 MB；随后每次键入都会在 `runSearch` 中对最高 64 MB 缓存逐行拷贝转小写（超过 8 KB 的长行每次键入堆分配一次）。
- **影响**：中型以上项目按下 `Ctrl+Shift+F` 或键入搜索词时会阻塞主消息泵数百毫秒至数秒。
- **修复建议**：将工作区文本快照加载（至少磁盘读盘阶段）移入可取消的后台任务或限制单次加载预算，并为 `runSearch` 引入防抖或预小写/免拷贝 ASCII 大小写无关匹配。

#### P1-8 GDI+ `fillRoundRect(..., radius = 0)` 静默不绘制（Overlay 阴影丢失与 GDI+ 测试 #23 长期失败根因）
- **位置**：`src/render.zig:923-939`；`src/paint/chrome.zig:208, 215`；`src/test_render.zig:1619-1627`
- **机理**：`paintOverlay`（自 `2026-09-27` 提交 `62ef0844` 起）使用 `fillRoundRectArgb(..., 0.0, ...)` 绘制 Find/Replace/GoToLine 浮条上方的 8 行接触阴影与 1px 顶边暗线。D2D 的 `FillRoundedRectangle` 正常接受 `radius = 0`，但 GDI+ 分支（自初始提交 `552dea3` 未变）计算 `r = 0.0` 后向 4 次 `GdipAddPathArc` 传入宽度/高度 `2.0 * r == 0.0`，GDI+ 返回 `InvalidParameter` 并留下空 `GpPath`，导致 `GdipFillPath` 什么也不画。
- **影响**：GDI+ 回退后端下 Overlay 顶边分割线与接触阴影完全不可见，且渲染测试 #23 自 `2026-09-27` 起一直确定性失败（`px=d0d0d base=d0d0d`），仅因默认跑 D2D 与 P1-17 缓存盲区才未暴露。
- **修复建议**：在 `Renderer.fillRoundRect`（`render.zig:924`）增加快路径：`if (r <= 0.0) { self.fillRect(x, y, w, h, brush); return; }`（或为 `fillRoundRectArgb` 提供纯矩形 ARGB 路径）。

#### P1-9 Win32 模态拖拽缩放/移动循环中 `in_main_pump` 滞留导致 `WM_PAINT` 假绘冻屏
- **位置**：`src/main.zig:431-443, 900-902`；`src/platform/windows.zig:250-258`
- **机理**：`main.zig:900-902` 在 `pumpMessagesNonBlocking()` 前将 `a.window.in_main_pump` 置为 `true`，之后才复位。当用户点击窗口标题栏或拖拽边框（`WM_NCLBUTTONDOWN` -> `DefWindowProcW`）进入 Windows 内部模态 `SC_MOVE`/`SC_SIZE` 消息循环时，`DispatchMessageW` 在鼠标松开前不会返回，`in_main_pump` 全程保持 `true`。每次 `WM_SIZE` 无效化窗口后，OS 模态泵派发的 `WM_PAINT` 落入 `if (a.window.in_main_pump)` 分支（`:432-443`），只调用 `BeginPaint`/`EndPaint` 而不执行 `paint.paint()`。
- **影响**：用户拖拽改变窗口大小或移动窗口的整个过程中，窗口内容完全冻结、留白或花屏，直到松开鼠标才重绘。
- **修复建议**：处理 `WM_ENTERSIZEMOVE` / `WM_EXITSIZEMOVE`（或进入 `defaultProc` 处理系统非客户区模态前临时清除 `in_main_pump`），允许模态缩放循环内同步执行 `paint.paint()`。

#### P1-10 缺少 Per-Monitor DPI 适配与 `WM_DPICHANGED` 处理
- **位置**：`src/main.zig:404`；`src/platform/windows.zig:53-55, 1750-1757`；`src/render.zig:619-625`
- **机理**：`platform.setup()` 仅调用 `SetProcessDPIAware()`（System DPI V1），`desktopDpi()` 始终查询 `GetDC(null)`（主屏 DPI），且 `wndProc` 对 `WM_DPICHANGED`（`main.zig:404`）仅写 trace 后交由 `DefWindowProcW`，未更新主窗口与 `palette`/`notify` 悬浮窗的 `dpi_scale`、字体度量、字号与 swapchain。
- **影响**：在多显示器不同缩放比环境下将编辑器拖到副屏时，Windows 进行模糊的位图拉伸或窗口尺寸/字号与鼠标点击坐标错配。
- **修复建议**：启用 Per-Monitor V2 DPI 感知（`SetProcessDpiAwarenessContext` / manifest），按 `GetDpiForWindow(hwnd)` 计算 DPI，并在 `WM_DPICHANGED` 时采用系统建议矩形及重建三套 `Renderer` 资源与 `char_advance`。

#### P1-11 Hold 平滑滚动（默认 `Alt+J/K/E/D/H/L`）先松 `Alt` 导致持续滚屏并向文档写入字符
- **位置**：`src/input/keymap.zig:244-249`；`src/widgets/mod.zig:117-120, 152-158, 184-191`；`src/input/input.zig:138-146`；`src/widgets/editors.zig:79-113`
- **机理**：默认键表将视口持续滚动绑定在 `Alt+J/K/E/D/H/L`（`keymap.zig:244-249`）。用户长按 `Alt+J` 触发 `startHoldSmoothScroll(..., 'J')` 后，若先松开 `Alt` 再松开 `J`：(1) `VK_MENU` 的 key-up 进入 `widgets/mod.zig:152-158`，因 `rel_key != hold_scroll_key ('J')` 不会调用 `stopHoldSmoothScroll`，视口继续以 60 行/秒持续滚动；(2) `J` 键随后的 OS 自动重复变为无修饰键的 `WM_KEYDOWN('J')` + `WM_CHAR('j')`，`keyEvent` 未命中任何绑定返回 `false`，`noteKeyboardOutcome`（`input.zig:138-146`）也不抑制文本输入，于是 `WM_CHAR('j')` 直接落入 `editors.handleText`（`editors.zig:79`）。同时，因 `widgets/mod.zig:184` 带有 `!platform.testInputEnabled()`，自动化驱动（开启 `FOCUSZ_TEST_INPUT=1`）完全绕过了 hold scroll，从未覆盖该链路。（注：本项为代码级确认，未做 GUI 实测。）
- **影响**：默认快捷键日常松键时序稍有偏差（先松 `Alt`）即导致文档在持续滚屏过程中按键盘重复速率静默插入一串 `jjjj...` / `kkkk...` 垃圾字符，造成静默文档破坏。
- **修复建议**：在 `startHoldSmoothScroll` 中记录触发时的修饰键掩码（或任何修饰键 `VK_MENU`/`VK_CONTROL`/`VK_SHIFT` 释放时若 `hold_scroll_dir != .none` 立刻停止 hold scroll）；更稳妥的做法是在 `hold_scroll_dir != .none` 期间拦截与 `hold_scroll_key` 同键的自动重复及文本回声，并在修饰键不匹配时立即 `stopHoldSmoothScroll`。

#### P1-12 `sortLines` 恢复光标未对齐 UTF-8 码点边界导致续字节撕裂
- **位置**：`src/editor/linops.zig:1055-1101`；`src/editor.zig:384-410`
- **机理**：`sortLines` 在排序前克隆所有光标与选区的绝对字节偏移 `cs`，删除并重插排序后的行块，最后直接调用 `self.setCursors(cs, orig_primary, orig_focus)`。`setCursors` 不做码点边界检查。
- **影响**：当被排序行长度不等且包含多字节 UTF-8 字符时，原合法绝对偏移会落入多字节序列内部。例如缓冲区为 `"中\nzzzz"`（第 1 行 `"中\n"` 占字节 `0..3`，第 2 行 `"zzzz"` 占字节 `4..7`），光标位于第 2 行偏移 2（`"zz|zz"`，合法绝对字节偏移 `6`）；排序后文本变为 `"zzzz\n中"`（`"zzzz\n"` 占 `0..4`，`'中'` 占 `5..7` 即 `0xE4 0xB8 0xAD`），恢复的绝对偏移 `6` 恰好落入 `'中'` 的续字节 `0xB8` 处。后续输入直接向多字节序列中插入 ASCII 字节，破坏文档 UTF-8 完整性，并可连带触发 `wrapSegments` 二阶越界风险（P2-26）。
- **修复建议**：对恢复后的每个光标/锚点先通过码点边界钳制（如 `clampPosToBuffer`）再传给 `setCursors`。

#### P1-13 `Buffer.deleteRange` 吞掉通知 OOM 且 `flushSiblingEditors` 缺乏 `edit_serial` 回退
- **位置**：`src/buffer.zig:178-180`；`src/editor_manager.zig:243-252`
- **机理**：`Buffer.deleteRange` 的 `notifications.append(...) catch {}` 在注释中声称 *"edit_serial already bumped above so sibling editors still fall back to resync"*；然而 `flushSiblingEditors`（`editor_manager.zig:245`）首行即写 `if (buf.notifications.items.len == 0) return;` 提前返回，从未检查兄弟编辑器的 `slot.editor.last_seen_serial != buf.edit_serial`。
- **影响**：一旦分屏共享缓冲区在删除路径上遇到 `notifications` 扩容 OOM，兄弟编辑器不会迁移或钳制其光标与 `viewport.scroll_line`，在之后绘制兄弟分屏时 `scroll_line >= buf.lineCount()` 或 `cursor > buf.len` 可直接触发 `lineStart`/缓冲区越界错误。
- **修复建议**：在 `flushSiblingEditors` 发现 `buf.notifications.items.len == 0` 时扫描全部同 `*Buffer` 兄弟，若 `slot.editor.last_seen_serial != buf.edit_serial` 则强制执行光标/滚屏钳制、清理过期账本并同步 `last_seen_serial`；或在可失败的编辑入口预先保留 `notifications` 容量。

#### P1-14 `undo()` / `redo()` 未预留 `Buffer.notifications` 容量导致组回滚中途 OOM 破坏原子性
- **位置**：`src/editor/undo.zig:274-315, 352-395`；`src/buffer.zig:134`
- **机理**：`undo()` 与 `redo()` 在弹出组内元素前预留了 `cursors_buf`、`redo_stack`/`undo_stack` 和 `buffer.ensureGap`，却**未预留 `self.buffer.notifications`**。在组回放循环调用 `applyUndoOne`/`applyRedoOne` -> `buffer.insert` 时，`buffer.zig:134` 会执行 `try self.notifications.ensureUnusedCapacity(self.allocator, 1)`。
- **影响**：若某多光标撤销组第 2..K 条记录触发 `notifications` OOM，`applyUndoOne` 的 `errdefer edit.deinit` 会释放该已弹出的 `Edit` 记录，而前 K-1 条变更已写入 `Buffer`，永久破坏组原子性并丢失历史记录。
- **修复建议**：在 `undo()` / `redo()` 弹栈之前预先调用 `try self.buffer.notifications.ensureUnusedCapacity(self.allocator, group_len)`（及 `rgroup_len`）。

#### P1-15 `applyEditAcrossCursors` 循环内 `deleteRangeRecorded` 调用 `setSinglePos`，中途 OOM 抹除多光标
- **位置**：`src/editor/multicursor.zig:107-159`；`src/editor/edit.zig:94`
- **机理**：`applyEditAcrossCursors` 按逆序遍历多个光标执行 `try self.deleteRangeRecorded(s, e)` 和 `try self.insertAt(s, plan.insert)`，仅在最后（`:156`）通过 `setCursors` 恢复全部光标。然而 `deleteRangeRecorded` 在 `:94` 无条件调用 `self.setSinglePos(s)` 清空 `cursors_buf`。
- **影响**：若在批量替换或删除第 2 个光标后发生 OOM（例如 `insertAt` 或下一次 `deleteRangeRecorded` 的复制分配失败），文档处于半修改状态，且原本的所有多光标已被 `setSinglePos` 永久坍缩为单个光标。
- **修复建议**：将 `deleteRangeRecorded` 中的 `setSinglePos(s)` 仅限于单操作/非组内调用（`if (self.undo_group == 0)`），并在 `applyEditAcrossCursors` 入口预留 `buffer.ensureGap`、通知和所有 undo 文本容量或构建回滚快照。

#### P1-16 `applyEditNotification` 遗留兄弟 `col_sel` 过期状态，且 `clearUndoRedo` 误杀兄弟多光标
- **位置**：`src/editor_manager.zig:206-238`；`src/editor.zig:284-296, 384-441`；`src/editor/undo.zig:206-227`
- **机理**：兄弟分屏接收编辑通知时更新了 `cursors_buf` 和 `scroll_line`，但未清除 `e.col_sel`（`ColumnBoxState` 仍保存旧行号）；当检测到重叠编辑（`:228`）时调用 `e.clearUndoRedo()`，而该函数内部除清空账本外还调用 `clearExtraCursors()`，将兄弟分屏上的全部额外光标折叠删除。同样地，`setPrimaryAt`/`setCursors`/`addCursor` 也未重置 `col_sel`。
- **修复建议**：在 `applyEditNotification` 中置 `e.col_sel = null`；`src/editor/undo.zig:206-219` 已存在私有函数 `clearLedgersOnly(self: *Editor)`，只需将其导出（经 `editor.zig` 暴露）并在 `editor_manager.zig:228` 改调 `e.clearLedgersOnly()`。

#### P1-17 `build.zig` 未把 `FOCUSZ_BACKEND` 纳入缓存键，导致切换后端时 `zig build test-render` 假绿
- **位置**：`build.zig:109-126`；`src/render.zig:70-77`
- **机理**：`render_tests` 未绑定任何 `-Dbackend` 构建选项或构建期环境变量，仅依赖运行期 `platform.readEnv("FOCUSZ_BACKEND")`。按文档先跑 D2D 再执行 `$env:FOCUSZ_BACKEND='gdip'; zig build test-render` 时，`std.Build` 认为目标完全无变化而命中 `+- run test cached`，直接以 exit 0 跳过 GDI+ 实跑（长期掩盖 #23 失败）。
- **修复建议**：在 `build.zig` 中暴露 `-Dbackend=all|d2d|gdip` 选项，并通过 `run.setEnvironmentVariable("FOCUSZ_BACKEND", ...)` 拆分 `d2d` 与 `gdip` 两步串联到 `test-render`。

#### P1-18 分层门禁 `tools/check_layers.ps1` 漏检 `src/projects.zig` / `src/paint/` 与别名化 Win32 调用
- **位置**：`tools/check_layers.ps1:54, 56, 79, 120-167`
- **机理**：`upRules`（`:120-128`）仅覆盖 8 个旧模块且采用手工黑名单：`src/projects.zig` 不在任何禁止列表中（导致 `app.zig -> projects.zig -> editor_manager.zig -> app.zig` 静默通过）；`paint/` 无规则；`palette` 规则写了 `'paint.zig'` 却漏掉 `'paint/'`（放行 `palette/draw.zig:12 -> ../paint/primitives.zig`）；`$rxGdipOs` 仅黑名单列出 **15 个**调用（漏检 `gdip.WaitMessage`、`gdip.DwmFlush` 等）；`$rxCall` 只匹配字面 `w.`/`gdip.`；`test_render.zig` 被放入 `$isCore`（`:79`）而获得多余的 `hard-D`/`hard-E` 豁免。
- **修复建议**：将黑名单改写为覆盖全仓 68 个文件的显式分层秩/白名单检查，将 `hard-E` 改为仅允许 GDI+/D2D/DWrite/DXGI 前缀的白名单，并将 `test_render.zig` 豁免收窄为仅 `hard-A/B/F`。

#### P1-19 声明一致性门禁 `tools/check_claims.ps1` 失效（40/45，5 项 FAIL）
- **位置**：`tools/check_claims.ps1:134, 163, 183, 207, 209-210`
- **机理**：以下 5 项正则仍锚定重构前的旧语法：`A10b` 查 `@floor(p.x)`（已迁 `num.floorInt`）；`A10l` 查 `if (animated) 0 else 1`（`render/d2d.zig:100` 已改恒等 VSync `Present(sc, 1, 0)`）；`A11b` 查 `was_animating`（`widgets/mod.zig:226-227` 已拆 `was_v_anim`/`was_x_anim`）；`B1a` 查 `.kind = edit.kind,`（`undo.zig:313, 393` 已直接透传 `edit`）；`B1b` 查 `>= 6` 处 `checkForeignDrift()`（编辑原语已收敛为 `edit.zig:78`/`linops.zig:85`/`multicursor.zig:108` 共 3 处）。
- **修复建议**：同步更新该 5 条断言以校验当前真实不变量（如 `B1b` 断言除 `undo.zig`/`edit.zig:88`/`linops.zig:89` 外不存在任何直接 `buffer.insert`/`deleteRange` 调用）。

---

### P2 架构耦合、可自愈故障、视觉/性能与边界债务（38 项）

#### 架构、生命周期、分屏与内存所有权（13 项）
1. **上层 SCC #1（13 文件）与 `paint/ <-> widgets/` 双向环及 `App` 膨胀**：`App` 内联 14+ 子系统与 >200 KB 定长存储；`paint/chrome.zig` 反向导入 `widgets/{confirm,build_panel}`、`overlay`、`projects`、`lsp/manager`，同时 `widgets/` 导入 `paint`；`palette/filter.zig:273` 将 `host` 强转回 `*App` 并导入 `search.zig` 打破 A5 隔离（`app.zig:510-655`, `paint/chrome.zig:10-13,135,158`, `widgets/mod.zig:21,240-272`, `palette/filter.zig:273`）。
2. **内部 SCC #2（`editor/` 6 文件）、SCC #4（`render.zig <-> d2d.zig`）及 `render.trace` / `palette/draw.zig` 借道泄漏**：`editor.zig:100-187` 别名墙引发 6 文件双向环；4 个上层模块导入 `render.zig` 仅为了 `render.trace`（`:80`）；`palette/draw.zig:12 -> ../paint/primitives.zig` 逃逸分层检查。
3. **进程退出路径漏调用 `config.freeLspCfg(a)`**：`main.zig:241-266` 与 `editor_manager.cleanupGlobals`（`:1549-1578`）从未调用 `config.freeLspCfg(a)`，退出时 `a.lsp_cfg_owned` 与 `a.lsp_cfg_exts` 堆字符串泄漏（仅测试 `projects.zig:820` 正确释放）。
4. **`AsyncLoader` 失败静默、双开竞态与项目切换/会话计数错位**：`asyncLoadThread` 中 `loadFileEnc` 失败时 `a.loader.content == null`，`finishAsyncLoadInner`（`editor_manager.zig:444`）直接 `return` 不报警；若同一 >512KB 大文件在加载途中再次 `openFile`，因 `thread != null` 退化为同步打开第 1 个槽位，之后 `WM_APP_LOAD_DONE` 到来不做路径去重而再开第 2 个未共享槽位（`:465, 509-511`）；`projects.switchToProjectInner`（`projects.zig:579-604`）与 `main.zig:857-877` 将挂起的异步加载计入 `opened_count` 导致激活目标文件失败。
5. **分屏操作命令（`.duplicate_editor*`/`.move_editor_*`/`close_*_pane`）破坏槽位/编辑器所有权**：`actions.zig:963-967`（`.duplicate_editor*`）在 `splitPane` 命中 4 分屏上限提早返回时仍执行 `panes[len-1].editor_idx = a.workspace.active` 覆盖第 4 分屏；`.move_editor_*`（`:968-973`）直接让两个分屏共享同一 `editor_idx`（`*Editor` 指针）；`closeActivePane` / `close_*_pane`（`:566-587`, `editor_manager.zig:105-110`，其中 `close_right/bottom_pane` 硬编码下标 `1`）只移除 `Pane` 留下冗余 `BufferSlot` 在 tab 列表中游离。
6. **分屏后在第二窗格直接 `Ctrl+W` 导致双窗格共用同一个 `*Editor`**：`closeBuffer`（`src/editor_manager.zig:617-626`）在移除被关闭槽位后，把指向被删槽位的窗格改指为 `pane.editor_idx = @min(a.workspace.active, new_len -| 1)`，而不会关闭该多余分屏或分配独立 `*Editor`。分屏后在第二个窗格直接按 `Ctrl+W` 关闭槽位 `1`，两窗格同时指向 `slots[0]`，导致光标、选区、滚动位置与 undo 完全镜像；与 P2-5 的 `.move_editor_*` 属于同一种指针别名态，但走的是最日常的分屏关闭路径。
7. **关闭单侧分屏时无条件调用 `lsp.onClose` 误发 `didClose` 并抹除诊断**：`closeBuffer` 统计 `refs` 并仅在 `refs <= 1` 时销毁 `closing_buf`（`src/editor_manager.zig:588-607`），但 `:605-607` 无条件调用 `lsp/manager.onClose(a, closed_path)`，立刻发 `didClose`、清防抖缓冲并抹除 `a.lsp_diag_paths`。因 `lsp/manager.tick()`（`src/lsp/manager.zig:314-325`）会在 1 秒内检测到 `!s.client.knowsDocument(p)` 并用内存缓冲区自愈重发 `didOpen`，影响表现为约 1 秒诊断闪烁与文档版本重置，故由 P1 降级为 P2；仍应将 `onClose` 移入 `if (refs <= 1)` 分支。
8. **`focused.projects` 与 `focused.session`/`theme`/`lang` 持久化基路径分裂**：`projects.registryFilePath`（`projects.zig:259-265`）定位在 exe 同级目录，而 `saveSession`/`loadSession`（`editor_manager.zig:1374-1418`）、`focused.theme`（`theme_manager.zig:134-143`）、`focused.lang`（`actions.zig:105-112`）均使用相对 CWD 路径，导致在用户仓库目录命令行启动时持久化分散并在工作区留下杂散 `focused.*` 文件。
9. **切换项目保留的脏文件污染目标项目会话列表**：`projects.captureCurrentSession`（`src/projects.zig:439-479`）将当前全部带路径 `slots` 无差别写入当前活动项目的 `open_files`，未按 `entry.root` 过滤；当项目 A 的脏文件在切换至项目 B 时被保留，随后退出或再次切项目就会把项目 A 的文件写入项目 B 的持久会话。同时启动恢复路径 `src/main.zig:857-861` 亦无视 `project_root` 打开会话内全部路径。
10. **`openFile` 与 `buildSearchCache` 大小写敏感路径去重**：`editor_manager.zig:498` 与 `search.zig:95` 使用 `std.mem.eql(u8, p, path)` 判重，LSP 返回小写盘符或 CLI 大小写混写时创建未共享的重复缓冲区或重复搜索缓存项。
11. **`loadSession` CRLF 行污染与 1,200 字节 `project:` 上限**：`saveSession`（`editor_manager.zig:1349`）遇到 >1191 字节 `project_root` 会静默丢弃整行；`loadSession`（`:1387-1402`）仅在 `parseWinLine` 中 trim `\r`，若 `focused.session` 为 CRLF 换行则破坏 `active:` 解析并在所有文件路径及 `project:` 末尾残留 `\r`。
12. **嵌套模态对话框（`saveFileDialog`/`pickFolderDialog`）消息泵重入异步变更 `slots`**：Windows 模态文件对话框内部运行消息循环时，`WM_APP_LOAD_DONE`、`WM_TIMER(1)`、`watch_notify_code`、`lsp_notify_code` 与 `WM_APP_BUILD_DONE` 仍直接在 UI 线程执行（例如 `runQuitSaveAll` 遍历 `slots` 途中 `finishAsyncLoad` 插入新槽位）（`main.zig:278-324`, `platform/windows.zig:1646-1717`, `deferred.zig:143-156`）。
13. **`config.zig` 跨文件 `[[build commands]]` 默认段落篡改全局命令**：项目级 `focus-config` 若在 `[[build commands]]` 段首仅写全局默认属性而未先声明子 `[name]`，`config.zig:282-285` 判断 `cfg.build_commands.items.len > 0` 为真（全局配置已压入条目），导致错误修改全局最后一条命名命令而非 `build_defaults`（且与 P1-3 双解析叠加）。

#### `projects.zig`、构建系统、LSP 与输入/编辑边界（11 项）
14. **构建线程从未回写 `killed`/`timed_out` 且忽略 `run_exit_code`**：`build_system.threadMain`（`src/build_system.zig:76-80, 468-480`）接收 `runMonitored` 返回值却未写入 `work.killed`/`work.timed_out`，且丢弃 `run_command` 阶段返回值；`finishBuild`（`src/build_run.zig:180-217`）仅检查 `work.build_exit_code`。进程回收本身正常，仅导致构建面板摘要与 toast 文案失真（如强杀/超时误报 `exit code 1`，`run_command` 失败或被杀仍报 `"Finished"`），故由 P1 降级为 P2。
15. **`projects.zig` 删除/关闭项目 toast 按原始字节截断产生乱码**：`deleteProjectByPath`（`:663-667`）与 `closeActiveProject`（`:694-697`）使用 `@min(src.len, 128)` 直接截断 `name_buf`，中文项目名超 128 字节时把尾字节撕裂传入 `notify.push`（经 `nextCodepointLossy` 渲染为 `U+FFFD` 替换符；宜改用 `wchar.truncateUtf8`）。
16. **`projects.zig` 路径规范化与比较边界漏洞**：`stripForCompare`（`:140-150`）未剥离 `\\?\UNC\` 且未折叠多斜杠；`utf16UnitUpper`（与 `actions.zig:83-87` 重复）仅处理 ASCII 与 Latin-1；`normalizeDirPath` 去掉 `\\?\` 前缀而 `dirExistsOnDisk`/`openFile`/`saveBuffer` 均受限于 1024 UTF-16 缓冲区且无超 260 字符长路径支持（`projects.zig:60-168, 433-437`）。
17. **`lsp/client.zig` `stop()` UI 线程阻塞与 UNC/长路径编解码缺口**：`stop()`（`:291-311`）对每台未响应 server 同步 `waitProcess` 最长 `3s + 1s`，退出 4 台卡死 server 可阻塞 UI 16 秒；`absPathInto`（`:26-44`）将 UNC 与 `\\?\` 当相对路径拼接 `CWD\`；`pathToUri`（`lsp/protocol.zig:107-140`）将 UNC 编码为 `file://///`；`handleDiagnostics`（`lsp/client.zig:1013`）截断丢弃 >512B 路径。
18. **`lsp/manager.zig` 补全失败锁死重试与 F12 跳转缺历史锚点**：`fireCompletion`（`:629-642`）请求失败后不把 `a.compl_request_serial` 归零，导致 `tick()` 永不再触发预热重试；`jumpToDefinitionResult`（`:783-804`）未调用 `history.pushCurrentBeforeJump(a)`（无法 `Alt+-` 回跳）且未做水平 `ensureCursorVisible`。
19. **`palette/filter.zig` 双次 `close()` 冗余**：`.search` 模式 `commit` 先调用 `on_search_pick`（`search.zig:324-327` 内调 `setForegroundWindow`/`setFocus`）触发 `WM_KILLFOCUS -> close(false)`，回到 `palette/filter.zig:320` 又调用一次 `close(true)`（`palette/win.zig:156, 303-305`）。
20. **`widgets/editors.zig` `systemKeyFallback` 绕过用户解绑及无效 OOM 输出**：默认键表（`keymap.zig:247`）虽暂且遮蔽了 `systemKeyFallback` 中的 `Alt+D -> duplicateLinesBelow`，但一旦用户在配置中解绑 `Alt+D`/`X`/`Z`/`Up`/`Down`，`systemKeyFallback`（`:176-229`）仍会劫持按键（`Alt+D` 仍旧走错行为）；`:101-103` `handleText` 的 `std.debug.print` 在 GUI 进程中不可见，应走 `platform.trace` + `notify.push`。
21. **`file_io.zig` 保存剥离非 UTF-8 编码与 `gotoBuildError` CWD 偏差**：`saveBuffer`（`:90-163`）仍将 UTF-16/ACP/BOM 文件统一转为无 BOM UTF-8（现虽有 `n_saved_conv` 弹窗提示，但磁盘原编码仍丢失），且只读目标文件会先落盘 flush 整份 `.tmp` 再因 `MoveFileExW` 失败而删除；`gotoBuildError`（`build_run.zig:264`）按 CWD 而非 `project_root` 打开相对报错路径。
22. **`Alt+<可打印键>`（`WM_SYSKEYDOWN`）触发 50ms 抑制误吞下一字符**：`translate.fromKey`（`input/translate.zig:102-113`）对 `system == true` 的可打印键仍设 `text_input_count = 1`，当 `Alt+F`/`Alt+Z`/`Alt+J` 等被消费时 `noteKeyboardOutcome`（`input/input.zig:140-143`）在执行 `if (ev.mods.alt)` 清零前直接 return，因系统不发 `WM_CHAR`（仅发 `WM_SYSCHAR` 且 `main.zig:412` 不收集），接下来 50ms 内键入的第一个真实字符将被静默吃掉。
23. **水平滚轮与 `Shift+wheel` 忽略 `line_wrap`、未取消水平补间且不追随悬停分屏**：`widgets/editors.zig:565-572, 611-620` 直接累加 `scroll_x`，折行模式下会把文本水平滚入行号区，活跃的 `scroll_x_anim_active` 也会在下一帧将其拉回；`fromHorizontalWheel`（`input/translate.zig:189-192`）未解析屏幕坐标。
24. **`Buffer.copyRange` 缺少 `start <= end` 防护且 `copyRangeInto` OOM `@panic`**：当前所有调用方均传 `start <= end`，故暂无现实下溢触发，但 `Buffer.copyRange`（`buffer.zig:453-460`）未像 `deleteRange` 那样校验 `start <= end` 存在 API 契约隐患；`copyRangeInto`（`editor/linops.zig:39-43`）在调用方全部返回 `!void` 时仍于超 16KB 堆分配 OOM 时 `@panic`。

#### 渲染、视口滚动、词法、正则、多光标与测试基建（14 项）
25. **滚动条 `.frame_pump` 定时器相位漂移与 `WM_TIMER(2)` 冗余全帧重绘**：`noteScrollActivity`（`src/viewport.zig:189-204`）刷新 `sb_hold_until = qpcNow() + 1s`，但 `frame_pump_armed == true` 时跳过重设 1000ms 定时器，使滚动条淡出最多延迟 ~999ms；同时 `main.zig:320-323` 的 `WM_TIMER(2)` 无条件置 `redraw_requested = true`，在 hold 阶段即使 `stepFrame` 返回 `false` 仍白白多画 1 帧。纯视觉/轻微能耗问题，故由 P1 降级为 P2。
26. **`wrapSegments` 尾字节切片未钳制（二阶越界风险）与 `[256]` 视觉段静默截断**：`wrapSegments`（`src/viewport.zig:751-775`）与已安全钳制的 `lineByteToX`（`:1302`）/ `xToLineByteFrom`（`:1350`）不同，计算 `clen = utf8ByteSequenceLength(content[pos]) catch 1` 后直接切片 `content[pos .. pos + clen]` 而未钳制 `@min(content.len, pos + clen)`。经复核，外部文本全部入口——磁盘加载（`file_io.zig:19-25, 64-69, 742-774` 整文件校验或清洗）、剪贴板粘贴（`file_io.zig:903-907`）、键盘输入（`editors.zig:84`）与 LSP JSON 响应（`lsp/client.zig:720` 经 `std.json.parseFromSlice` 扫描器校验字符串 UTF-8）——均保证合法 UTF-8，“异常文件内容”不会进入缓冲区，因此越界 panic/越界读属于**须先经 P1-12（`sortLines`）等漏洞破坏缓冲区 UTF-8 才会触发的二阶风险**，故整体由 P1 降级为 P2（但防御性 `@min` 补丁仅 1 行，仍建议在批次 1 一并修复）。与此同时，全部调用方（`viewport.zig:849, 939, 954`、`paint/caret.zig:56`、`paint/pane.zig:397`、`widgets/editors.zig:163`）传入固定 `[256]usize` 栈数组（`:766` 达上限后 `break`）导致超长折行静默丢失 256 段之后的渲染/点击命中/导航，依然直接成立；建议改用 `SmallBuf(usize, 256)` 并在可打印 ASCII 走 `char_advance` 快路径。
27. **`A7b` 残余分屏折行表单实例每帧重建、非活动分屏滚动条几何错算与 `activatePane` 亚行归零**：三处分屏视觉/性能缺陷交织（`app.zig:185-191`, `paint.zig:255-283`, `paint/pane.zig:404, 764`, `viewport.zig:206-216, 495-506, 734-743, 803-855`, `editor_manager.zig:44, 219-226`）：(1) `wrap_first_row` 为 `App` 单实例，开启 `line_wrap` 且双分屏（不同文档/拖动分割条/奇偶像素宽差 1px）时每帧为每个分屏 `O(N_lines)` 重建整表；(2) `drawPaneScrollbar` -> `visibleRows` 读 `active_pane` 而非当前绘制的 `draw_h`，导致 3 分屏或非对称分割下非活动分屏滑块几何算错；(3) `activatePane` 调用 `clampScroll` 将亚行 `scroll_px` 硬吸附回整数行，且 `applyEditNotification` 未同步移位兄弟 `scroll_px`。属视觉/性能退化类，由 P1 降级为 P2。
28. **`highlight.tokenizeLineLang` 单引号多字节 UTF-8 拆分致 `U+FFFD` 乱码与染色错误**：`highlight.zig:179-186` 处理 `'` 字面量时固定步进 1 字节，将 `'中'` 或 Python/JS `'中文'` 从多字节序列中间撕开；虽因渲染器走 `nextCodepointLossy` 不崩溃，但会在编辑器正文中渲染出 `U+FFFD` 乱码并破坏单引号字符串高亮。
29. **GDI+ 与 D2D 渲染几何及 10,000px 折行不一致**：`fillRect`（`render.zig:880-904`）D2D 对 `x+w` 取 `@floor` 而 GDI+ 对 `w` 截断 `@trunc`（小数和 `>=1.0` 时差 1px）；`drawChunkF`（`:1106-1141`）垂直居中仅 GDI+ 取整；GDI+ 绘制传入 `Width = 10000.0` 且 `makeResources`（`:664`）未设 `StringFormatFlagsNoWrap`（测量端用 `100000.0`），超宽行在 GDI+ 绘制时意外折行。
30. **`monoFastWidth` 缺失 `< 0x20` 控制符守卫与 `storeStrip` 忽略 D2D `EndDraw` 错误**：`render/text.zig:534, 604-652` 注释声称 tab 走 DWrite 测量，但 `monoCodepointOk` 未对 `cp < 0x20` 返回 `false`（若字体映射了等宽控制符将误按单字宽算）；`strips.zig:244` 忽略 `sctx.EndDraw` 返回的 `HRESULT`（`DXGI_ERROR_DEVICE_REMOVED` 不置 `d2d_device_lost`）；`d2d.zig:363-368` `resizeSwapchain` 失败时残留 `canvas_tex`/`frame_bmp`。
31. **`Renderer.pushClip` 越过 8 层栈深失步及 `popTranslate` 粗暴重置矩阵**：`render.zig:974-1044` 超过 8 层裁剪时 D2D 仍压栈但数组未记账导致 `popClip` 错乱；`popTranslate` 直接设为单位矩阵而非恢复前置变换。
32. **正则引擎 `.class` 忽略 `case_fold`、`parseClass` `\` 转义漏解析与高深度栈溢出风险**：`regex.zig:132-137` 不折叠字符类 ASCII 大小写（如不区分大小写搜 `[a-z]+` 不匹配大写）；`:344` `[a-\]]` 范围上限未解析 `\` 提前闭合；`:58` `max_depth = 8192` 递归帧在 Windows 默认 1MB 栈下在 Debug/ReleaseSafe 模式存爆栈风险。
33. **`i18n.fmtT` 超容量整段丢弃参数与弱占位符校验**：`i18n.zig:213-249` 的 `appendArg` 遇 `NoSpaceLeft` 直接 `return` 却继续追加后续模板（长路径在 `actions.zig:123` 整段消失且后半句仍保留）；`:321-329` `countFmt` 仅数 `'{'` 未校验 `{s}`/`{d}` 序列一致。
34. **多光标/行操作性能与边缘缺陷**：`selectAllOccurrences`（`editor/multicursor.zig:671`）每次命中重扫尾部全行呈 `O(matches * lines)`；`createCursorRelative`（`:543`）全部新光标合并到既有光标时退化为 `focus_index = 0`；`autoindentRegion`（`linops.zig:1266-1305`）内调用 `deleteRangeRecorded` 抹除多光标与选区；5 处 `[8192]u8` 栈行缓截断超长行前导空白；`Buffer.insert`（`buffer.zig:145`）先改写 gap 后 `rebuildLines` OOM `@panic`；针对原始 `\r\n` 传入 `Buffer` 时的 `moveToEmptyLine`（`motion.zig:277`）/ `newLineImpl:1020` / `deleteLineImpl:1154` 边缘错位（注：GUI 常规加载/粘贴经 `stripCrlf` 已归一化为 LF）。
35. **核心新模块与并发故障路径测试盲区**：`search.zig`（仅测同步 `refreshFileList`，0 覆盖异步 `fileIndexWorkerMain`/`finishAsyncFileIndex`/`generation` 取消竞态及 `runSearch` 正则/全词模式）；0 `line_wrap + 分屏` 渲染测试；0 VSync 阻塞/D2D `OCCLUDED`/3-strike 恢复测试（且 `FOCUSZ_TEST_INPUT=1` 绕过 `hold_scroll` 与 `dwmFlush`）；0 `lsp/*` 断线/EOF/切项目响应竞态测试；`projects.zig` 虽已覆盖注册表生命周期、`loadConfig` 联动及调色板 `.projects`/`.projects_delete` 模式（`:928, 1080`），但仍缺宿主调色板入口、`syncStartupProject`、分屏切换、LSP server 回收、P1-2/3/5 跨项目配置回归及保留脏文件会话归属测试；`theme_manager.zig` 与 `build_run.zig` 0 单元测试。
36. **测试分配器逃逸（`page_allocator` / `c_allocator` 绕过泄漏检查）**：`viewport.zig:834` 用 `page_allocator` 分配 `wrap_first_row`，`test_render.zig:68-352` 两项测试未释放造成 OS 页泄漏；`render.zig:177, 182` 默认 `present_alloc = page_allocator` / `cache_alloc = c_allocator`，64/65 渲染测试未切至 `std.testing.allocator`；`search.zig:500, 527` 固定 `ArenaAllocator(page_allocator)` 绕过泄漏检测。
37. **`build.zig` `.filters` 放行未命名 `test_0` 与 `test_main.zig` 注释失实**：`build.zig:116` 的 `"test_render.test."` 无法排除 `editor.zig:1144`、`actions.zig:1304` 的 `test { _ = @import(...); }` 块，致 `test-render` 额外跑 2 个容器块（`test.exe` 也含 4 个空 `test_0`）；`test_main.zig:3-5` 声称被 `test_render.zig` 导入，实际仅被 `test_all.zig:36` 导入。
38. **测试覆写仓库 CWD 真实 `focused.session` 与 `_regctl.ps1`/`run_scenarios.ps1` 脚手架脆弱**：`src/test_main.zig:1218-1244` 直接调用 `saveSessionThrottled` 覆写 CWD 下的 `focused.session` 且无备份/清理——已于 `2026-11-24 15:18:36` 实测期间实际抹毁仓库根目录真实会话（残余 `active:0\n`）；`src/projects.zig:945-950` 删除测试可执行文件所在目录的 `focused.projects`；`tools/run_scenarios.ps1:51` 硬调用旧版 `powershell`（5.1）；`tools/_regctl.ps1:454` 硬编码 `zig-out\bin\focusZ.exe` 无新鲜度或 `-Doptimize=safe` 校验并遗留 14.5MB `tools/frame.raw`。

---

### P3 工程规范、边界微瑕、死代码与仓库清理（16 项）

1. `src/actions.zig:780-787`：`copy_current_line_info` 使用 `[128]u8` 固定栈缓存，路径超过 ~118 字节静默失败不复制。
2. `src/search.zig:216`：正则搜索遇零长匹配（`m.end == m.start`）直接 `break`，漏掉同行后续匹配。
3. `src/build_run.zig:140-145`：`drainBuildOutput` 在 `toOwnedSlice` OOM 时清空 `work.pending` 丢失输出。
4. `src/file_io.zig:726` 与 `src/overlay.zig:198`：`utf16BytesToUtf8Alloc` 的 `const n_units = bytes.len / 2`（由 `:758-759` 调用）静默丢弃 UTF-16 奇数尾字节；`overlayPaste` 向 `clipboardReadText` 传 `null` owner。
5. `src/palette/win.zig:378-387` vs `src/palette/filter.zig:366-394` & `src/actions.zig:208-223`：输入刷新逻辑在 `WM_CHAR`/`backspace`/`paste` 三处重复；`reload_workspace` 只刷文件列表不重载配置/LSP；`edit_current_theme` 恒打开 `a.themes.list[0]`。
6. **退出/早退微泄漏**：`a.deferred`（`app.zig:618`）在 `WM_DESTROY` 中未 `.deinit(allocator)`；`main.zig:634-743` 间若出错早退会跳过 `cleanupGlobals(a)`。
7. **模块级 `var` 单例残余**：`windows.zig:48` `quit_requested` 不复位、`1763` `trace_handle` 无锁同步、`main.zig:129` `frame_paint_seq`、`paint.zig:105-107` 与 `render/text.zig:88-96,539-545`（15 个进程生命周期缓存/COM 单例）。
8. **死代码与构建差异**：`viewport.zig:704` 未用 `var best`、`widgets/mod.zig:266` 死函数 `widgets.update`、`paint/caret.zig:126-130` 过期注释、`platform/windows.zig:79-95` `.debug`/`.safe` 构建禁用窗口图标、`app.zig:25` 过期 `build_stamp = "d2-scc-dag"`。
9. **批处理与精度小瑕疵**：`input/input.zig:68, 188` 单帧多 `WM_SYSKEYDOWN` 时后者覆盖 `syskey`；`viewport.zig:235` `f32` 超过 `~16.7M px`（~700K 行）丧失逐行像素精度。
10. **`editor.zig` / `editor/linops.zig` 死导出与样板**：`cutToLineStart`/`cutToLineEnd`（`editor.zig:634,644`，全库零调用方且截断剪贴板副本）、`copyRangeBig`（`linops.zig:22-36`，零生产调用方）；9 处 `\r\n` 吸附与 8 处游标/undo 组样板未收口。
11. **`build.zig` 与辅助卫生**：`build.zig:80-81` 孤立时间戳注释与 `:125` 过期 `"GDI+ repaint"` 描述；`file_io.zig:921-924` 测试助手 `toWBuf` 落在 `test` 块外模块作用域；`langs_data.zig:56` 文件末尾 `const std = @import("std");`。
12. **`tools/` 目录膨胀与一次性脚本滞留**：`tools/` 磁盘共 **358 文件 / 60,261,333 字节**，Git 追踪 **77 文件 / 378,504 字节**（含约 38 个 9 月一次性诊断 `.ps1`、违背 `.gitignore` 仍被追踪的 `r_*.png`、`tools/focused.session`、`tools/_t2.txt` 及 21 份旧 log）。
13. **测试依赖仓库根目录 CWD**：`src/test_render.zig:1783` 用相对路径读取 `"src/paint.zig"`，`src/projects.zig:960, 989` 用单层 `createDirectory` 在 `<cwd>\.zig-cache\test_projects_tmp` 建临时目录（要求 CWD 下已存在 `.zig-cache\`）；离开仓库根目录直跑 `test.exe` 分别触发 1 个假失败（渲染 64/65、单元 233/234）。
14. **`buildSearchCache` 对分屏共享缓冲区重复入缓存**：`src/search.zig:53-65` 遍历 `a.workspace.slots.items` 拷贝内存内容时未对共享 `*Buffer`（或相同路径）去重，分屏文件在全局搜索（`Ctrl+Shift+F`）中同一命中会出现多次。
15. **目录扫描深度上限 8 静默丢弃且 `globSegment` 未实现 `[...]`**：`src/file_io.zig:186, 363` 与 `src/search.zig:347` 将遍历深度固定为 `8`，`depth == 0` 的深层子目录直接跳过且**不置 `state.truncated = true`**（深层目录树无任何截断提示）；`src/file_io.zig:555-580` `globSegment` 注释宣称支持 `*`, `?`, `[...]`，实现仅处理 `*` 与 `?`。
16. **带文件参数启动一次后下次无参启动不再自动恢复项目**：`src/main.zig:779` 在 `file_arg != null` 时跳过 `loadSession`（`a.layout.project_root` 与 `a.projects.active_idx` 保持 `null`），退出时 `main.zig:256` 仍覆写 `focused.session`（`editor_manager.zig:1348` 不写 `project:` 行）。因 `projects.captureCurrentSession`（`src/projects.zig:440`）在 `active_idx == null` 时直接返回，`focused.projects` 中的项目条目与上次正常退出已写入的 `open_files` 列表均原样保留；实际影响仅为下次无参启动不再自动回到该项目，手动切换一次项目即可恢复（若先前未打开项目，则会覆盖原独立会话文件列表）。

---

## 四、新模块与近期改造专项审查

### 4.1 多项目注册表与切换（`src/projects.zig`，1,136 行）

- **结构评估**：纯解析与持久化部分质量较高——`parseRegistry`（`:317-369`）与 `serializeRegistry`（`:371-396`）带完整 35 步 `FailingAllocator` OOM 扫描测试且能防重复根、`normalizeDirPath`（`:60-111`）妥善处理 `\\?\` 与 `\\?\UNC\` 转换与驱动器根目录 `X:\` 保留；同时已有 4 个单元测试块（`:824, :866, :928, :1080`）覆盖路径规范化、解析/OOM、完整生命周期与 `loadConfig` 联动以及调色板 `.projects`/`.projects_delete` 模式。
- **核心缺陷**：
  1. **架构越权**：`ProjectRegistry` 直接嵌入 `App`，`projects.zig` 反向耦合 `config`、`editor_manager`、`lsp/manager`、`search`、`palette` 等 6 个模块，把原本正在收敛的上层彻底拖回 13 文件 SCC #1（P2-1）。
  2. **项目切换副作用与会话边界漏洞**：`applyProjectRootState` 不停用内置 LSP server（P1-4）；切至无配置项目触发 `loadConfig` 早退泄漏旧配置（P1-2）；`CWD == project_root` 时双解析配置并篡改构建命令（P1-3）；切换保留的脏文件被 `captureCurrentSession` 污染到目标项目会话列表（P2-9）；命令行带文件参数启动一次退出即擦除 `focused.session` 的 `project:` 导致下次无参启动不再自动回到该项目（P3-16，注册表内文件列表不受损）。
  3. **多语种与长路径薄弱**：`deleteProjectByPath` / `closeActiveProject` 按 128 原始字节切片项目名（P2-15）；`stripForCompare` / `pathsEqualIgnoreCase` 缺 `\\?\UNC\` 与超 1024 UTF-16 单位/Unicode 大小写折叠（P2-16）；`focused.projects` 使用 exe 目录而 `focused.session`/`theme`/`lang` 使用 CWD（P2-8）。
  4. **测试覆盖真实缺口**：虽已覆盖基础生命周期、`loadConfig`（`tab_size`）联动与调色板两种项目模式，但仍缺**分屏状态下切换项目、LSP server 回收、P1-2/3/5 跨项目配置回归、保留脏文件的会话归属过滤**，以及宿主调色板入口（`openSwitchProjectPalette`/`openDeleteProjectPalette`）与 `syncStartupProject` 集成测试（P2-35）。

### 4.2 Focus 式 VSync 平滑滚动管线

- **已验证健康的改造**（对抗复核确认）：
  - **同帧重设双倍 `dt` 锯齿已修**：`scroll_frame_qpc` / `scroll_frame_start_px`（及水平 X 对应字段）与 `clampScrollPx` 的帧起点快照（`viewport.zig:253-292, 331-363, 1131-1158`）能正确将同帧多次按键/滚轮合并为 `1*dt`。
  - **QPC 时基一致性已修**：`sb_hold_until`、`sb_fade_start`、`sbOpacity` 与 `noteScrollActivity` 全数使用 QPC tick，消除了毫秒与 QPC 混用导致的滚动条截断失效。
  - **D2D 零回读条带缓存与呈现节拍**：`strips.zig:240-260`、`d2d.zig:79-111`（`SetMaximumFrameLatency(1)`、`scratch_brush` 复用、区分 `DXGI_STATUS_OCCLUDED` `hr > 0` 与设备丢失 `hr < 0`）配合主循环 `waitMessage()` + `dwmFlush()` 回退（`main.zig:887-931`）设计合理。
- **残余缺陷**：高危项为默认 `Alt+J/K` hold 滚动先松 `Alt` 持续滚屏并写字符（**P1-11**）与 `in_main_pump` 模态拖拽 resize/move 冻屏（**P1-9**）；中危视觉/性能/边界项为 `.frame_pump` 1000ms 相位漂移与 `WM_TIMER(2)` 冗余重绘（**P2-25**）、`wrapSegments` 二阶越界与 `[256]` 上限（**P2-26**）、`paintFullFrame` 分屏折行每帧重建与非活动分屏滚动条几何错算（**P2-27**）、以及 `Alt+<key>` 50ms 吞首字与水平滚轮交互缺口（**P2-22/23**）。

### 4.3 测试套件与工具链盲区

- **真假门禁分裂与副作用**：`build.zig` 的 `test-render` 对 `FOCUSZ_BACKEND` 盲视缓存，在无 `-Dbackend` 显式区分下直接跑出“假绿”，长期掩盖了自 `2026-09-27` 起即失败的 **GDI+ 测试 #23**（P1-8 / P1-17）；`check_layers.ps1` 放任 `projects.zig` 与 `paint/` 成环（P1-18）；`check_claims.ps1` 5 项失败处于停摆状态（P1-19）；`test_main.zig:1218` 直接覆写仓库 CWD `focused.session`（P2-38），且测试强依赖仓库根目录 CWD（P3-13）。
- **测试盲区集中在最高风险区**：后台线程竞态（`search.zig` 异步索引、`lsp/client.zig` EOF/重连/project 切换）、分屏 + `line_wrap`、VSync/`OCCLUDED`/`FOCUSZ_TEST_INPUT` 绕过路径（含 hold scroll）、分屏/LSP 项目切换回归、`theme_manager.zig` 与 `build_run.zig` 均缺乏单元或渲染回归护栏（P2-35）。

---

## 五、分阶段可执行重构与修复路线图

建议按以下 5 个批次推进（**在批次 1 完成 `P2-38` 测试会话隔离前，跑 `zig build test` 前请先备份根目录 `focused.session`**；每批次交付前应重跑 `check_layers.ps1`、`check_claims.ps1`、`zig fmt --check`、`zig build test`、`FOCUSZ_BACKEND=d2d` & `gdip` 双后端渲染测试，并在验证通过后执行 `zig build --summary all` 同步根目录 `focusZ.exe`）：

| 阶段 | 优先修复项（对应编号） | 预计收益与验证目标 |
|---|---|---|
| **批次 1：止血、门禁与测试副作用修复**（小时级） | 1. 修复 `Renderer.fillRoundRect` `r <= 0.0` 快路径（P1-8，令 GDI+ 渲染测试 61/61 全绿）<br>2. 修复 `Alt+J/K` hold scroll 修饰键释放即停与防重复写字符（P1-11）<br>3. `test_main.zig:1218` 改用隔离临时会话路径或备份/还原，停止覆写用户 `focused.session`（P2-38）<br>4. 防御性修复 `wrapSegments` 切片上限 `@min(content.len, pos + clen)`（P2-26）<br>5. `build.zig` 增加 `-Dbackend=all\|d2d\|gdip` 消除 `test-render` 缓存假绿（P1-17）；更新 `tools/check_claims.ps1` 5 处陈旧正则恢复 45/45 全绿（P1-19）<br>6. `app.zig:25` 递增 `build_stamp` 并重编译同步根目录 `focusZ.exe` | 双后端渲染测试 100% 真绿；消灭默认热键写脏文档、测试毁真实会话与两处失效门禁 |
| **批次 2：数据安全与分屏/项目/OOM 核心修复**（1–2 天） | 1. 将 `dirty`/`path`/`had_crlf`/`encoding`/`mtime` 收归共享文档或全槽位同步（P1-1），并修复分屏 `Ctrl+W` `*Editor` 别名（P2-6）与 `closeBuffer` 仅在 `refs <= 1` 调 `lsp.onClose`（P2-7）<br>2. `sortLines` 恢复光标对齐码点边界（P1-12）<br>3. `undo`/`redo` 预留 `Buffer.notifications` 容量、`applyEditAcrossCursors` 保护多光标、`flushSiblingEditors` 补 `edit_serial` 回退、`applyEditNotification` 清理 `col_sel` 并导出调用已有 `clearLedgersOnly()`（P1-13..P1-16）<br>4. 修复 `config.loadConfig` 早退清空、路径去重与按文件重置 `build_defaults`、`[lsp.*]` 逆序/覆盖，项目切换回收跨根内置 LSP（P1-2..P1-5, P2-13）<br>5. 修复 `projects.captureCurrentSession` 按项目根过滤脏文件（P2-9）、构建 `killed`/`timed_out`/`run_exit_code`（P2-14）与 `Alt+<key>` 吞首字（P2-22） | 消灭分屏数据丢失/旧文件复活/光标镜像、跨项目配置与会话串味、以及 OOM 与构建报告失真 |
| **批次 3：交互流畅度、DPI 与窗口循环修正**（2–3 天） | 1. 修复 `in_main_pump` 模态缩放/拖动冻屏（P1-9）与 `.frame_pump` 相位漂移/冗余重绘（P2-25）<br>2. 修复 `paintFullFrame` 分屏 `visibleRows`/`draw_h`、按 `Pane` 缓存折行表、`wrapSegments` 突破 `[256]` 上限、`activatePane` 保留亚行（P2-26, P2-27）<br>3. `Palette` 结果集过滤缓存消除 `WM_PAINT`/`WM_MOUSEMOVE` `O(N)` 卡顿（P1-6）；`buildSearchCache` 去同步阻塞、分屏去重与降耗（P1-7, P3-14）<br>4. 接入 Per-Monitor V2 DPI 与 `WM_DPICHANGED`（P1-10）与模态对话框异步重入防护（P2-12） | 解决拖拽白屏、大仓库界面卡顿、跨屏模糊及 3 分屏折行/滚动条错乱 |
| **批次 4：打散 SCC 与强化分层门禁**（逐 PR 推进） | 1. 抽出 `App` 上纯数据类型与 `PaintView` 只读视图，打断 `paint/ <-> widgets/` 环及 `palette/filter.zig -> app/search` 回指（P2-1）<br>2. 将 `projects.zig` 业务动作改为宿主接口或与配置/LSP 解耦，打散 13 文件 SCC #1；将 `editor/*.zig` 的状态提取或单向化打散 SCC #2；调用方改直连 `platform.trace`（P2-2）<br>3. 升级 `tools/check_layers.ps1` 为全 68 文件秩/白名单门禁（P1-18）<br>4. 统一持久化基路径（`session`/`theme`/`lang` vs `projects`）（P2-8）与路径规范化助手 | 重新达成全仓 `@import` DAG，使新模块不再重新制造循环依赖 |
| **批次 5：补全测试覆盖与工程清理**（持续） | 1. 新增测试：分屏脏检查/共享文档/`Ctrl+W`、`line_wrap`+分屏、`search` 异步竞态、`projects` 分屏切换/LSP 回收/脏文件会话隔离、`lsp` 崩溃/断线重连（P2-35）<br>2. 统一测试分配器与 CWD 无关化（P2-36, P3-13）、修复 `build.zig` `.filters`（P2-37）<br>3. 清理剩余 P2（`projects` toast 截断、`highlight` 单引号、`regex`、`i18n`、渲染后端 1px 误差等）与 P3（带文件参数启动保留 `project:` 恢复 P3-16、深度上限 8 标记 `truncated`、`globSegment`、清理 `tools/` 约 38 个历史脚本与大文件） | 消除盲区与仓库噪声，使自动化测试真正兜底关键回归面 |

---

## 附录 A：首轮对抗复核校准、合并去重与已确认安全路径（2026-11-24）

为确保结论精度，首轮对抗复核对 4 份分片原始报告逐条查源码核实后作出以下校准（括注为 2026-11-29 现行编号）：

1. **跨分片合并（1 项）**：`#23 P1-2` 与 `#24 P1-1` 均定位 `paint/chrome.zig:208,215` + `render.zig:925-938`（GDI+ 零半径 `fillRoundRect`），合并为 **P1-8**（原 P1-10）；`#24 P2-1` 与 `#25 P2-1/P2-2` 涉及 SCC 与跨层依赖重叠，整合并细化为 **P2-1 / P2-2**。
2. **对抗降级校准（4 项原分片 P1 降为 P2）**：
   - `Buffer.copyRange` 无 `start <= end` 防护 + `copyRangeInto` OOM `@panic`（原 `#25 P1-5` -> **P2-24**）：全库验证所有现有调用方均传入 `start <= end`，现网不可达 `usize` 下溢；但 API 契约不对称及 `copyRangeInto` `@panic` 属实。
   - `highlight.tokenizeLineLang` 单引号拆分多字节 UTF-8（原 `#25 P1-6` -> **P2-28**）：核实 `render.drawText` 与 `render.toUtf16` 均采用 `nextCodepointLossy`，**不会引发崩溃或 panic**，实际后果是渲染 `U+FFFD` 乱码与破坏 Python/JS 单引号非 ASCII 字符串高亮。
   - `projects.zig:663-667, 694-697` 原始字节截断 `name_buf[128]`（原 `#22 P1-8c` -> **P2-15**）：`notify.push` 与绘制层均经 `truncateUtf8` 与 `nextCodepointLossy` 防护，同样只产出 `U+FFFD` 乱码而非崩溃。
   - `focused.projects` 与 `focused.session/theme/lang` 基路径分裂（原 `#22 P1-8d` -> **P2-8**）：属持久化布局不一致与工作目录污染问题，不导致内存安全或数据损毁崩溃，归入 P2。
3. **细粒度机理修正（6 项）**：
   - `file_io.saveBuffer`（P2-21）：确认 `MoveFileExW` 失败分支（`file_io.zig:160`）已正确 `deleteFile(.tmp)`，不会遗留孤儿 `.tmp`，仅会在只读目标上多余落盘一次。
   - `editors.systemKeyFallback`（P2-20）：确认 `keymap.zig:247` 默认绑定拦截了 `Alt+D`，故冲突与越权仅在用户解绑对应默认热键后暴露。
   - `palette/filter.zig` 双 `close()`（P2-19）：确认 `onSearchPick` 在 `setFocus` 前已执行 `openFile` 且 `freeSearchCache` 幂等，无 UAF 崩溃风险，仅属冗余闭窗与 A5 违例。
   - `editor/motion.zig` / `linops.zig` CRLF 残留（P2-34）：确认 GUI 生产全部加载与粘贴路径均经 `stripCrlf` 转 LF，该缺陷主要影响直接向 `Buffer.init` 传 `\r\n` 的测试或含孤立 `\r` 文件。
   - `monoFastWidth` 控制符守卫（P2-30）：若嵌入字体对控制符返回字形索引 `0` 则自然回退，仅当字体映射与 `mono_adv` 等宽的非零字形时才会误用快路径。
   - `check_layers.ps1` `Get-CodeText`（P1-18）：保留双引号字面量是有意设计（否则 `@import("...")` 无法提取），实际边界缝隙在于 Zig 多行字符串 `\\` 内若出现 `@import` 字样会误匹配。
4. **已验证干净收口的高频路径（不再作为缺陷报告）**：
   - `src/field.zig`（单行输入 UTF-8 边界统一）、`src/search.zig` `FileIndexWorker` 取消/join、`src/file_io.zig` 目录扫描 reparse-point 跳过与 >64KB CRLF 分块写、`src/build_system.zig` `CancelIoEx` + `GetOverlappedResult` + Job 清理、`src/platform/windows.zig` `pickFolderDialog` COM 释放与 `DirWatcher`/`writePipe` overlapped 退场、`src/lsp/client.zig` 无嵌套锁序与有界 `writePipe`、`src/deferred.zig` 嵌套防重入锁存、`src/history.zig` 游标历史防重与槽位重编号、以及 VSync 补间同帧 `dt` 合并与 scrollbar QPC 统一度量。

---

## 附录 B：2026-11-29 独立复审逐项核验与修订记录

针对 2026-11-24 首版报告的第三方独立复审意见（5 处错误、5 处严重度、7 处遗漏、3 处细节瑕疵及 1 项测试副作用）及其二轮校验，已对照磁盘源码与 Git 历史逐条核实，修订明细如下：

### B.1 已核实并更正的 5 处事实错误

1. **GDI+ #23 归因（原 P1-10 -> 现 P1-8）**：经 `git show 62ef0844` 与 `git blame src/render.zig:920-939` 核实，零半径调用与测试 #23 均源自 `2026-09-27` 提交 `62ef0844`，GDI+ `fillRoundRect` 自初始提交 `552dea3` 未改动，确为自 `09-27` 起长期失败的历史回归而非 `11-24` 新引入；已更正 §1.1、§2.4 及 P1-8（同步修复原 §2.4 末行 3 处陈旧编号）。
2. **`projects.zig` 测试覆盖描述（§4.1 第 4 点 & 原 P2-29 -> 现 P2-35）**：经核实 `src/projects.zig` 共 **4 个测试块**（`:824, :866, :928, :1080`），其中 `:928-1078` 已覆盖 add/switch/session restore/dirty 保留/close/delete 与 `config.loadConfig` 联动，`:1080-1136` 已覆盖调色板 `.projects`/`.projects_delete` 模式；已重写 §4.1 第 4 点与 P2-35，改为列举真正缺失的覆盖项。
3. **`wrapSegments` UTF-8 越界触发条件（原 P1-14 -> 现 P2-26）**：核实全部外部文本入口——磁盘加载（`file_io.zig:19-25, 64-69, 742-774`）、剪贴板粘贴（`file_io.zig:903-907`）、键盘输入（`editors.zig:84`）与 LSP JSON 响应（`lsp/client.zig:720` `std.json` 校验）——均保证合法 UTF-8，异常文件内容进不了缓冲区，越界切片属依赖 `P1-12`（`sortLines`）破坏缓冲区 UTF-8 后才可达的二阶风险；保留 `[256]` 段截断结论与批次 1 防御性 `@min` 补丁，并依与 P2-24 统一的标尺将整项校准至 **P2-26**。
4. **`sortLines` 示例校验（原 P1-16 -> 现 P1-12）**：原报告 `"zzzz\n中"`“行 2 偏移 2”确系自相矛盾（`'中'` 3 字节，偏移 2 已在字内）；同时二审核验发现首轮复审给出的替代例 `"中中中\nzzzz"` 亦存在字节算术误差（`"中中中\n"` 为 10 字节，行 2 偏移 2 实为绝对偏移 **12**、落入第 **3** 个 `'中'` 的 `0xB8`，而非偏移 6 / 第 2 个 `'中'`，已获复审方确认）。现采用经逐字节验算无误的最简反例：`"中\nzzzz"`（第 2 行偏移 2 = 绝对偏移 `6`）排序为 `"zzzz\n中"` 后恰好落入 `'中'`（字节 `5..7`）的续字节 `0xB8`。机理 100% 成立，保持 **P1-12**。
5. **`P1-1` 保存危害句修正**：分屏共享同一 `*Buffer`，两槽内容一致，普通 `Ctrl+S` 只会触发虚假磁盘冲突弹窗，不会“覆盖刚保存的内容”。已更正为源码核实的真实危害：A 窗格执行 Save As / Move / Delete（`actions.zig:846-958`）后，B 槽位仍持旧路径，在 B 按 `Ctrl+S` 会把新内容写回旧路径；在 Move / Delete 场景下因 `fileMtime` 返回 `null`（`editor_manager.zig:1653`）甚至不弹窗即静默复活已删除旧文件。

### B.2 严重度校准（共 6 项：1 升 5 降）

| 原编号 | 现编号 | 调整方向 | 源码核实依据 |
|---|---|---|---|
| 原 `P2-19` | **P1-11** | `P2 -> P1` | 默认键位 `Alt+J/K/E/D/H/L`（`keymap.zig:244-249`）先松 `Alt` 不停 hold scroll（`widgets/mod.zig:152-158`），随后重复 `WM_KEYDOWN`+`WM_CHAR` 绕过抑制直写文档（`input.zig:138-146`、`editors.zig:79`），且 `FOCUSZ_TEST_INPUT=1` 绕过自动化覆盖（代码级确认） |
| 原 `P1-2` | **P2-7** | `P1 -> P2` | `lsp/manager.zig:314-325` `tick()` 在 1s 内自愈重发 `didOpen`，仅造成短暂诊断闪烁与版本重置 |
| 原 `P1-7` | **P2-14** | `P1 -> P2` | 仅影响构建面板摘要与 toast 文案，不影响进程回收或数据安全 |
| 原 `P1-13` | **P2-25** | `P1 -> P2` | 滚动条淡出最晚延迟 ~1s 及 hold 阶段多绘 1 帧，纯视觉/轻微能耗问题 |
| 原 `P1-14` | **P2-26** | `P1 -> P2` | 越界切片降为依赖 `P1-12` 的二阶风险，`[256]` 截断属超长行边界限制（与 P2-24/34 标尺对齐） |
| 原 `P1-15` | **P2-27** | `P1 -> P2` | 分屏折行表每帧重建、非活动分屏滚动条几何错算与亚行吸附，属视觉/性能退化类 |

### B.3 补录的 7 处源码实证遗漏、3 处细节修正与 1 项副作用

- **补录遗漏（6 项单列 + 1 项并入 `P1-3`）**：
  - **P2-6**：分屏第二窗格直接 `Ctrl+W` 致两窗格共享同一 `*Editor`（`editor_manager.zig:617-626`）。
  - **P2-9**：切项目保留的脏文件经 `captureCurrentSession`（`projects.zig:439-479`）污染目标项目会话列表，且启动时 `main.zig:857-861` 无视项目全部重开。
  - **融入 P1-3**：同文件双解析时第二次进入 `[[build commands]]` 段首因 `cfg.build_commands.items.len > 0`（`config.zig:282`）直接改写首轮最后一条命名命令，不只是条目翻倍。
  - **P3-13**：测试依赖仓库根目录 CWD（`test_render.zig:1783` 读 `"src/paint.zig"`、`projects.zig:960,989` 单层 `CreateDirectoryW` 要求 `.zig-cache\` 已存在）。
  - **P3-14**：`buildSearchCache`（`search.zig:53-65`）对分屏共享 `*Buffer` 未去重，全局搜索重复命中共用文件。
  - **P3-15**：目录扫描上限 `max_depth = 8`（`file_io.zig:186, 363`、`search.zig:347`）超深目录静默跳过且不置 `truncated`；`globSegment`（`file_io.zig:555-580`）注释声明 `[...]` 但未实现。
  - **P3-16**：带文件参数启动跳过 `loadSession`（`main.zig:779`）而退出覆写 `focused.session`（`main.zig:256`、`editor_manager.zig:1348`），抹掉 `project:` 行致下次无参启动不再自动回到项目；经核 `captureCurrentSession`（`projects.zig:440`）在 `active_idx == null` 时直接返回，`focused.projects` 条目与 `open_files` 原样保留、手动切换即恢复，故归为 P3。
- **细节修正（3 处）**：
  - **P1-16**（原 P1-20）：`clearLedgersOnly()` 已作为私有函数存在于 `src/editor/undo.zig:206-219`，只需导出并替换调用点。
  - **P1-18**（原 P1-22）：`tools/check_layers.ps1:56` `$rxGdipOs` 黑名单实为 **15 个**调用（原误写 16 个）。
  - **P3-4**：UTF-16 奇数尾字节丢弃（`bytes.len / 2`）位于 `src/file_io.zig:726`（`:758-759` 为其调用点）。
- **测试副作用披露（1 项）**：
  - 核实仓库根目录 `focused.session` 为 `9` 字节（`active:0\n`），修改时间 `2026-11-24 15:18:36`，确系 `2026-11-24` 审查期间运行单元测试触发 `src/test_main.zig:1218-1244` 覆写所致；已在 §1.3 增补警示、在 **P2-38** 明确记录，并将修复提前至 **批次 1**。

### B.4 首版（2026-11-24）-> 修订版（2026-11-29）编号映射速查

- **P1 映射**：原 `P1-1 -> P1-1`，`P1-2 -> P2-7`，`P1-3..6 -> P1-2..5`，`P1-7 -> P2-14`，`P1-8..12 -> P1-6..10`，`P1-13..15 -> P2-25..27`，`P1-16..23 -> P1-12..19`；原 `P2-19 -> P1-11`。
- **P2 映射**：原 `P2-1..5 -> P2-1..5`，新增 `P2-6`，原 `P1-2 -> P2-7`，原 `P2-6 -> P2-8`，新增 `P2-9`，原 `P2-7..10 -> P2-10..13`，原 `P1-7 -> P2-14`，原 `P2-11..18 -> P2-15..22`，原 `P2-19 -> P1-11`，原 `P2-20..21 -> P2-23..24`，原 `P1-13..15 -> P2-25..27`，原 `P2-22..32 -> P2-28..38`。
- **P3 映射**：原 `P3-1..12 -> P3-1..12`，新增 `P3-13..16`。
