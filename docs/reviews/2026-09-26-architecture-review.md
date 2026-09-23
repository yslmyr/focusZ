# focusZ 架构与重复代码审查（2026-09-26）

审查范围：当前工作区 39 个 Zig 文件。本报告基于**当前源码独立复核**，并对照 `docs/reviews/2026-09-23-architecture-review.md` 与 `docs/architecture-review-2026-09-23.md` 的历史结论，区分「已修复 / 部分修复 / 仍存在」。未改代码、未提交。

## 总体判断

底层分层是健康的：`buffer → editor` 零上层依赖，`platform/`、`render/`、`input/` 目录化清晰，`app.zig` 作为状态根取代全局变量是正确方向。历史 P1 中**约一半已落地修复**（`lineContentBig` 下沉、`appendSlot`/`removeSlot`、UTF 解码合并、`rememberClosedEditor` 接线、退出双重释放去重、折行长行泄漏）。

主要问题集中在三块：

1. **迁移收官未清场**——原子化 API 已存在，但两条入口仍绕过/破坏它，其中一处已是实锤 bug。
2. **同一语义双轨实现**——命令分发、折行/非折行绘制、单行输入框编辑、strip 缓存键，均已出现行为分叉。
3. **上层 14 模块强连通**——`App` 聚合一切 + 函数别名墙，使任何上层改动都波及整个分量。

---

## 一、架构问题

### A1 [P0·bug] `newUntitledBuffer` 双写 `had_crlf`，平行数组失步

**位置**：`src/editor_manager.zig:338-341`、`:471`

```zig
_ = try appendSlot(a, bp, ep, null, .{});          // 内部已 append had_crlf
try a.workspace.had_crlf.append(a.allocator, false); // 又 append 一次
```

`appendSlot:471` 已写入 `had_crlf`，`:341` 再写一次。每新建一个 untitled，`had_crlf` 比其他 5 个数组多 1 项，后续 `removeSlot`/`saveFile:816` 按下标读会逐渐错位。

**连带问题**（同函数）：`:333/:336` 的 `errdefer destroy(bp/ep)` 与 `appendSlot` 失败回滚里的 `deinit+destroy`（`:452-462`）在中后段失败时**双重销毁**；若额外的 `:341` append 失败，槽位已提交、errdefer 却把仍被数组引用的指针销毁。`openFile:310-317` 的 errdefer 与 `appendSlot` 回滚同样双重释放，且 `:310` 只 `destroy` 不 `deinit`。

**建议**：删掉 `:341`；`appendSlot` 契约改为「成功=接管所有权，失败=已回收」，调用方不得再保留覆盖同一指针的 errdefer；`appendSlot`/`removeSlot` 尾部加 6 数组等长 assert。

### A2 [P1] `finishAsyncLoad` 绕过 `appendSlot`，OOM 路径仍会永久失步

**位置**：`src/editor_manager.zig:247-264`

六路手工 `append … catch return`，正是 `appendSlot:429-434` 注释描述的场景。同步 `openFile:322` 已原子化，异步路径没有——同一语义两套生命周期。

**建议**：改为 `appendSlot(a, bp, ep, path_owned, .{ .had_crlf = …, .mtime = … })`。

### A3 [P1] Workspace 仍是 6 个平行 ArrayList

**位置**：`src/app.zig:60-68`

`buffers / editors / file_paths / scroll_lines / had_crlf / file_mtimes` 按下标锁步。`appendSlot`/`removeSlot` 只是把样板收口，**数据结构本身未变**——任何直接 `items[i]` 的读写（全库约 90 处）仍在赌长度一致。A1 就是这种结构的直接产物。

**连带死状态**：`Workspace.scroll_lines` 全部写入点只 append 0（`:262`、`:470`），无真实写入；但 `closeBuffer:400` 仍把它拷进 `editor.viewport.scroll_line`——**每次关闭 buffer 都把目标视图滚动重置到顶**。`Pane.scroll_line/scroll_x`（`app.zig:33-34`）创建后从未读写。真源是 `Editor.EditorViewport`（`editor.zig:29-37`）。

**建议**：收敛为 `ArrayList(BufferSlot)`，`BufferSlot = struct { buffer, editor, path, scroll_line, had_crlf, mtime }`；同时删除恒 0 的 `scroll_lines` 与死字段 `Pane.scroll_*`，滚动唯一归属 `EditorViewport`。迁移面大但机械，且能从类型上消灭 A1/A2 这类问题。

### A4 [P1] 命令分发双轨：keymap→execute 与 legacyKeySwitch 并存，已多次分叉

**位置**：`src/widgets/mod.zig:75-108`、`src/widgets/editors.zig:284-449`、`src/actions.zig:116+`、`src/input/keymap.zig`

未匹配 keymap 的事件落入 `legacyKeySwitch` 的 VK 硬编码 switch。两处都实现了删除、复制、保存、分页、查找等。代码注释自证过分叉事故：

- `widgets/mod.zig:50-52`：legacy 曾把 Ctrl+Alt+X（split chord）当成 cut
- `main.zig:997`：Enter 曾被 EDITORS 表抢在 `VK_RETURN` 分支之前

**具体仍存在的语义分叉**（分页）：

| 路径 | 位置 | 语义 |
|---|---|---|
| keymap → `.move_up_one_page` | `actions.zig:271-289` | 按**逻辑行** `lc.line ± rows`，用 `desired_col` |
| legacy `VK_PRIOR/VK_NEXT` | `widgets/editors.zig:408-448` | 按**视觉行** `cursorAbsRow/rowToLineSeg`，用 `lc0.col`，且单独 `scrollToLineTarget` |

另外 `viewport.moveUpVisual/moveDownVisual`（`:635`/`:661`）只有测试调用，生产的 `.move_up`/`.move_down` 仍走 `editor.moveUp/moveDown` 的逻辑行移动——折行下上下键不走视觉行。

**建议**：把 legacy 独有分支（多光标 Ctrl+D/L/U、Ctrl+]/[ /`、分页 tween）迁入 `actions.execute`，逐项删除 switch 分支；上下移动在折行时改调 `moveUpVisual`/`moveDownVisual`。不宜整块删 fallback（默认表仍依赖它兜底）。

### A5 [P1] 上层 14 模块强连通分量（SCC）

**位置**：`app.zig:14-18`、`palette.zig:19,525`、`notify.zig:12`、`widgets/dialog.zig:12`、`paint.zig:20,29-32`、`overlay.zig:27-30`、`editor_manager.zig:10,34`、`actions.zig:16,46,57,65` 等

两两互相可达：actions、app、build_panel、config、editor_manager、notify、overlay、paint、palette、search、theme_manager、viewport、widgets/build_panel、widgets/dialog。对照底层：`buffer.zig` 零项目依赖、`editor.zig` 只依赖 buffer——底部层次证明是可行的。

根因是 `App` 聚合了全部子系统状态，且模块间用文件级 `@import` + 函数别名互相伸手（`palette.zig:525` 甚至在函数体内行内 import `editor_manager`）。

独立建图复核：SCC 实际为 **14 个文件**（历史报告写 12），新增 `config.zig`（`config→app` 且 `app→palette→paint→search→config`）与 `widgets/build_panel.zig`。另 `render.zig:13-14` 为 `TokenKind` 反向 import `highlight.zig`，刺穿了「render 只依赖 theme/c/platform」的层边界。

**建议**：palette/notify/dialog 的纯状态类型抽到无依赖文件，`app.zig` 只依赖类型；业务函数改回调注入（`main.zig:749-759` 的 palette host 回调已是该模式）；overlay 状态机与 paint 绘制分离；`TokenKind` 移入 `theme.zig` 或独立纯枚举。目标把 SCC 打散成 DAG。

### A6 [P2] 大文件职责混杂，有天然拆分线

| 文件 | 行数 | 混杂职责 | 拆分建议 |
|---|---|---|---|
| `paint.zig` | 1562 | 绘制原语、back-buffer/invalidate、光标几何+IME、折行/非折行正文、chrome（status/overlay/confirm） | `paint/{primitives,backbuffer,caret,pane,chrome}.zig` |
| `main.zig` | 1424 | 入口/wndProc、~80 行别名墙、9 个内嵌集成测试（约 620 行） | 测试移出；别名墙就地 `mod.fn()` |
| `editor.zig` | 1542 | undo、多光标、行变换、移动 | `editor/{undo,multicursor,linops,motion}.zig` |
| `palette.zig` | 972 | HWND/窗口过程、GDI+ 绘制、六种模式过滤 | `palette/{win,draw,filter}.zig` |
| `render.zig` | 1548 | 设备链、呈现、画刷、原语、strip 包装 | `render/d2d.zig` 收设备链（约 450 行） |

### A7 [P2] 配置启动顺序与项目身份不匹配

**位置**：`src/main.zig:567`（loadConfig）、`:754`（loadSession）、`src/config.zig:304-339`

启动先 `loadConfig`（此时 `project_root` 为空，跳过项目配置分支 `:325`），之后 `loadSession`/文件枚举才可能确定项目根。切换项目 `onProjectPick` 只换根和刷文件列表，不重新 `loadConfig`。另 `loadConfig` 注释称查 exe-dir，实际用相对路径直接打开，行为取决于 cwd。

**建议**：启动流程固定为「解析 CLI → 恢复会话得 project_root → loadConfig → 建窗」；`loadSession` 成功后显式再 `loadConfig`；全局配置定位改为 exe 目录绝对路径。

### A7b [P2] wrap 缓存文档身份只修了一半

**位置**：`viewport.zig:527-532`（key）、`editor_manager.zig:418`（唯一重置点）、`editor_manager.zig:35-48`（`activatePane` 不重置）、`paint.zig:332-361`（分屏绘制临时换 buffer 不重置）

`wrap_key = 0` 只在 `activateBuffer` 做。`activatePane` 切换活动文档、`paintFullFrame` 逐 pane 换 `workspace.buffer` 后调 `drawPaneBody`，都会让 App 级单例 wrap 表停留在「最后画的那个文档」。key 又不含 `*Buffer`，两个同形新建文件即相撞。

**建议**：wrap 表归属 Editor/Pane；或所有切换点统一走 `setActiveBuffer` 原语并强制清 key。

### A8 [P3] 命名撞车（非代码克隆，改名即可）

- `src/build_system.zig` vs 根 `build.zig` vs `src/build_panel.zig` vs `src/widgets/build_panel.zig`——四个 build 相关名
- `src/platform/windows.zig` vs `src/input/windows.zig`——两个 windows

历史审查已比对为**零代码重复**，属职责互补的有意分层，但同名造成持续定位负担。

---

## 二、重复代码

### B1 [P1·行为分叉] 折行/非折行绘制双管线

**位置**：`paint.zig:639-758`（drawWrappedLines）vs `:838-990`（drawPaneBody 内联）

「当前行高亮 / selection / find / strip」四件套两份，约 80 行结构同构。分叉实录：

- selection 字节基址：折行版 `start+s`（`:680-684` 注释记录曾错成 `start+(e-s)`），非折行版 `start`——典型的改一边漏一边
- find 高亮：折行按段 `[s,e)`，非折行扫整行
- indent guides 只有非折行版有

token 绘制也分叉：`drawLineTokens:764`（合并相邻同 brush）vs `drawSegTokens:594`（逐 token + 段裁剪，前缀用 `measureText` 重测）。

**建议**：抽 `drawRowDecorations(...)` 供两布局路径消费；token 合并为 `drawTokens(a, content, s, e, tx0, y, merge)`。

### B2 [P1·行为分叉] strip 缓存键三种方言

**位置**：`paint.zig:613,624` / `:735-736` / `:965`

| 用途 | 键公式 | 问题 |
|---|---|---|
| 行号 | `hash ^ gutter_salt ^ strip_salt` | 合理 |
| 折行段 | `hash ^ seg*G1 ^ wrap_w*G2 ^ lang*G3 ^ strip_salt` | 含宽度 |
| 整行 | `hash ^ lang*G3 ^ strip_salt` | **不含宽度/seg**，长行靠 `strip_covers:969` 旁路 |

lang 用 `@intFromPtr(...) & 0xFFFF`（低 16 位），ASLR 下有碰撞窗口。get-or-render 三元组（findStrip/beginStrip+storeStrip/直绘）三处同形。

**建议**：`stripKey(content, seg, wrap_w, lang)` 单一出口；FNV-1a 收到 `render/hash.zig`（`paint.zig:138` 与 `render/text.zig:433` 两份）；抽 `getOrRenderStrip`。

### B3 [P1·行为分叉+潜在 UTF-8 破坏] 单行输入框编辑 ×2

**位置**：`overlay.zig:295-334` vs `palette.zig:507-543`

backspace / paste / insert 三件套两份，核心循环 100% 相同。分叉：

- overlay replace 字段退格后**不**重置 `select`，主字段重置
- paste 容量判断都是 `len + need >= buf.len`，然后**只写 1 字节**——多字节字符（中文/emoji）在容量边缘会被截断成非法 UTF-8。例如 overlay 256 字节已有 254 个 ASCII，粘贴「中」：写入首字节后 len=255，下一轮退出，内容成为非法 UTF-8

**建议**：抽 `Field { buf, len, select }` + `insert/backspace/paste`，按完整 code point 接受/删除；宿主只留刷新回调。

### B4 [P2] UTF-16 转换双 API + 30 处 NUL 样板

- `render.toUtf16`（`render/text.zig:31`）：容量不足**静默截断**，写 NUL
- `std.unicode.utf8ToUtf16Le`：容量不足**返回 error**，不写 NUL，调用方手工 `buf[n]=0`（全库约 30+ 处两行样板，散布 12 个文件）

`clipboardCopy:137-149` 注释已点名 toUtf16 截断问题并绕开，但 hitTest/measurePrefix 仍在用。

**建议**：`toWideZ(buf, s) !void`（报错+NUL）与 `toWideTrunc`（截断，仅测量）语义分离；至少把「utf8ToUtf16Le + 写 NUL」收成 helper。

### B5 [P2] 机械克隆（低风险合并）

| 重复 | 位置 | 建议 |
|---|---|---|
| `doCopy`/`doCut` 前半段 | `editor_manager.zig:561-602` | `copyRangeToClipboard` |
| `backspaceMulti`/`deleteForwardMulti` | `editor.zig:285-354`（~90% 同构） | `deleteAtAllCursors(dir)` |
| 跳到行样板 | `overlay.zig:436-455` / `build_panel.zig:241-274` | `viewport.jumpToLine` |
| 窗口类注册+trampoline | `palette.zig:184-228,723` / `notify.zig:38-78,224` / `main.zig:222` | `platform.registerToolWindow` |
| dialog 按钮扫描/按钮表 | `widgets/dialog.zig:103-129,145-167` | `answerForKey` + 共享按钮常量 |
| 点矩形包含 ×5 | `overlay.zig:70-92` / `build_panel.zig:38` / `dialog.zig:200,221` / `palette.zig:665` | `Rect.contains` + `listRowAt` |
| UTF-8 退格 ×4 | `overlay.zig:296,303` / `palette.zig:507` / `buffer.zig:398` | `prevUtf8Start` |
| 测试夹具平行 append ×10+ | `test_render.zig` / `main.zig` 测试块 | 复用 `appendSlot` |

### B6 [P3] 别名墙与空壳

- `main.zig:26-105` 与 `widgets/editors.zig:34-99` 各维护 ~70 个函数别名，两份已漂移（`wrapSegments` 一边走 paint re-export、一边直指 viewport）
- `actions.zig:39-78` 40 个别名噪音墙
- `build_panel.zig:7-23` 约 9 个零引用 import（疑似从 overlay/actions 复制未删）
- `executeCommand`/`paletteCommand` 都是 `execute(a, cmd.id)` 空壳
- 空转命令占 palette 列表：`do_nothing`、`show_troubleshooting_info`、`switch_to_pane_5..10`（pane 上限 4）、`indentation_detect_*`、`center_*_splitter`、`open_directory`/`pop_directory`（从命令栏进入时静默丢弃）

### B7 [P3] build.zig 系统库清单 ×3

**位置**：`build.zig:43-55`、`:85-94`、`:112-113`

同一组 `gdi32/gdiplus/user32/.../d2d1/dwrite/d3d11/dxgi` 写了三遍，新增库容易漏目标。

---

## 三、历史问题修复对照

| 历史发现 | 当前状态 | 证据 |
|---|---|---|
| `lineContentBig`/`wrapLineContent` 孪生 | **已修** | 唯一实现 `buffer.zig:364` |
| `rememberClosedEditor` 无调用方 | **已修** | `editor_manager.zig:366` 在 `closeBuffer` 调用 |
| UTF-16 解码 3 份变体 | **已修** | `file_io.zig:313-324,353-355` 统一走 `utf16ToUtf8Alloc` |
| `loadFileRawPageAlloc` 复制 loadFile | **已修** | `asyncLoadThread:213` 直接 `file_io.loadFile(page_allocator, …)` |
| 折行表长行 `lb_heap` 泄漏 | **已修** | `viewport.zig:556-560` 每行独立 heap scope |
| 折行缓存缺文档身份 | **已修** | `activateBuffer:418` 置 `wrap_key = 0` |
| 分屏退出共享 Buffer 双重释放 | **已修** | `main.zig:662-670` seen-set 去重 |
| 行号条带渲染两份 | **已修** | `drawGutterNumber:619` + 命名常量 `gutter_strip_salt` |
| `_gen_commands.py` 覆写手写代码 | **已修** | 移入 `tools/`，头注释与 `commands.zig:1-5` 双重警告 |
| strip 缓存无语言身份 | **部分修复** | 键已含 lang（`:734,:965`），但指针低 16 位 + 三方言（B2） |
| Workspace 平行数组 | **部分修复** | `appendSlot/removeSlot` 已有，但 A1/A2 绕过，结构未收（A3） |
| 命令双轨 | **仍存在** | A4 |
| 12 模块 SCC | **仍存在** | A5 |
| overlay/palette 输入框重复 | **仍存在** | B3 |
| paint.zig 职责混杂 | **仍存在** | A6 |
| 配置启动顺序 | **仍存在** | A7 |
| `highlight.active_lang` 全局 | **部分修复** | 已标 DEPRECATED，生产走 `Buffer.lang`（`highlight.zig:8-12`）；全局仍被测试与 `activateBuffer:410` 维护 |

另：退出 defer（`main.zig:681-685`）deinit 了 buffers/editors/file_paths/scroll_lines/file_mtimes/panes，**漏了 `had_crlf`**，调试分配器退出报告会多一条泄漏。

---

## 四、建议实施顺序

| 批次 | 内容 | 对应 |
|---|---|---|
| ① 修 bug（小时级） | 删 `newUntitledBuffer` 多余 `had_crlf.append`；errdefer 与 `appendSlot` 回滚双重释放交接；`finishAsyncLoad` 改走 `appendSlot`；补平行长度 assert；删恒 0 的 `scroll_lines`/死 `Pane.scroll_*`；退出 defer 补 `had_crlf.deinit` | A1、A2、A3、泄漏 |
| ② 消分叉（1-2 天） | 分页/上下移动统一走视觉行；单行 Field 收口（顺带修 UTF-8 截断）；strip 键单一出口；`drawRowDecorations` 合并两绘制管线；wrap 表归属文档/视图 | A4、A7b、B3、B2、B1 |
| ③ Workspace 结构化（1 天） | 六数组 → `BufferSlot` | A3 |
| ④ 沉淀样板（1-2 天） | B5 全表；UTF-16 helper；build.zig 库清单提取 | B4、B5、B7 |
| ⑤ 打散 SCC（逐 PR） | palette/notify/dialog 回调化；paint/overlay 单向化；大文件按 A6 拆分 | A5、A6 |
| ⑥ 清场（随时） | 别名墙、死 import、空转命令出表、命名撞车改名 | B6、A8 |
| ⑦ 启动流程 | 配置/项目身份/会话的明确次序 | A7 |

## 五、不该做的

- 双渲染后端（GDI+ 与 D2D/DWrite）不是应删重复：palette/notify 分层窗口仍需 GDI+，应共享上层布局契约、保留后端 Adapter。
- `build` 三件套 / 两个 `windows.zig` 是命名问题，不是克隆，改名即可。
- 不宜在 A3/A5 收敛前继续增加只转发整个 `*App` 的模块。

---

*本报告为审查结论与候选顺序，不是已完成的重构。每步应保持 `zig build test` 与 `zig build test-render` 可回归。*
