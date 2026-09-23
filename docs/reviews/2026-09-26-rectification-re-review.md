# focusZ 整改复审报告（2026-09-26 审查整改之后）

审查对象：`docs/reviews/2026-09-26-architecture-review.md` 所列 A1–A8 / B1–B7 整改落地后的当前代码。

- **整改范围**：`95b5764..e40de4f`，约 20 笔提交，39 文件 +1948 / −1992 行
- **复审方法**：三轮多智能体复审。第一轮 10 维度并行复核（83 条原始发现 → 77 条去重），对 28 条 P0–P2 逐条派独立怀疑论者对抗反驳、43 条 P3 批量核验；第二轮针对完备性批判员给出的 9 条未覆盖面定向验证（含 5 条独立复现）；第三轮补验第一轮因验证上限被丢弃的 6 条。合计 **23 条独立复现**（临时目录探针，仓库零改动）。
- **回归门禁**：`zig build test` 82/82 退出 0；`zig build test-render` 116/116 退出 0（两次不同 seed 复跑，剪贴板可用时无跳过）。
- 本报告只审查，未修改任何代码。

---

## 一、总体结论

**整改的架构目标基本达成，但正确性面并未收敛。**

| 维度 | 结论 |
|---|---|
| 报告点名的**结构性缺陷** | 基本修复。A1/A2/A3（slot 生命周期与单表化）、A5（14 模块 SCC → DAG）、B1/B2/B4/B5/B7（双管线、strip 键、UTF-16 样板、机械克隆、库清单）均核实为**真落地**，共 103 项逐条核实通过 |
| 报告点名的**行为分叉** | 大部分收敛，但**三处未真正消**（折行 find 高亮、palette 打字插入、wrap 行表键缺字体维度） |
| **整改引入的新问题** | 8 条，其中 2 条 P1（启动 errdefer 双释放、`toUtf16Z` 契约从「报错」变成「panic/UB」），1 条 P2 是 OOM 下**静默丢槽**（`appendSlot` 无条件 pop） |
| **报告未覆盖的既有问题** | 本轮新发现 **13 条 P1**，其中最重的是**打开某些文件即崩溃**（UTF-8 BOM 分支不校验 → 非法 UTF-8 进渲染器）、**保存静默覆盖外部改动**、**非 UTF-8 文件保存即静默改写**、**正则搜索静默假阴性** |
| 测试与工具链 | `zig build test/test-render` 绿；但仓库自带的 `tools/check_claims.ps1` / `check_layers.ps1` **对当前 HEAD 是红的**（32/39 FAIL），且 `check_claims.ps1` 存在**假 PASS** |

一句话：**这次整改把「结构」修对了，把「行为」修出了一部分新问题，而产品最危险的那几条路径（数据安全、崩溃、静默错误）原本就不在报告视野内。**

---

## 二、整改确实做对了什么（103 项核实的代表）

以下均为逐行/程序化核实，不是采信 README 自述：

- **A1 双写与双重销毁**：`newUntitledBuffer` 只剩一次 `appendSlot`；`appendSlot` 失败路径只回滚数组、不触碰对象所有权，六个调用点的 errdefer 恰好互补（`editor_manager.zig:244-251/307-318/331-344/394-401`、`main.zig:607-615`）。旧 `openFile` 只 `destroy` 不 `deinit` 的泄漏已补。
- **A3 Workspace 单表化**：六平行数组 → `Workspace.slots: ArrayList(BufferSlot)`（`app.zig:73-85`）；全库无 `file_paths/file_mtimes/scroll_lines` 残留；59 处下标 + 7 处迭代点逐对核对语义等价；退出路径 6 个 deinit 收敛为 1 个（`main.zig:634-654`），分屏共享 Buffer 的 seen-set 去重正确。
- **A5 SCC 归零（程序化复核）**：独立解析全库 44 个 `.zig` 的 `@import` 边跑 Tarjan——**HEAD 的 SCC>1 计数 = 0**（302 边）；同一脚本在基线 `95b5764` 上检出 1 个 **14 节点** SCC，与报告所述一致，证明检测器有效、归零非假象。`app.zig` 闭包 25 文件且无回指。
- **A5 搬迁均为逐字等价**：`paint/primitives.zig` 8 个原语、`token.zig`、`widgets/confirm.zig`、`invalidate` 四件入 `app.zig`、`displayPath` 入 `app.zig`——空白归一化比对全部一致，移动未改行为。
- **B1/B2/B4**：`drawRowDecorations` 单一实现（`paint.zig:604-665`）、`drawTokens(comptime merge)` 归一（`paint.zig:563-595`）、`stripKey` 单一出口且整行键补宽度 + lang 全宽（`paint.zig:92-96`）、FNV-1a 收敛 `render/hash.zig`（带标准向量单测）、`wchar.toUtf16Z` 43 处样板收敛——且**独立复核证实了整改者的两个技术判断**：std 0.16 `utf8ToUtf16Le` 确实不做输出边界检查（ReleaseFast 下越界写实测可见）；旧样板「恰好写满时 NUL 落点越界」为真（`search.zig` 的 `[1024]u16` 上超长项目根会真越界）。
- **A4 命令分发收敛**：逐分支核对旧 `legacyKeySwitch` 的 34 个分支——裸箭头/Home/End/Backspace/Delete/PageUp/PageDown、`Ctrl+Shift+*` 系列、`Ctrl+/[/]` 的 ctrl/ctrlShift 双拼写均已有语义等价表行；分页改视觉行语义与旧 legacy 分支逐句等价；`legacyKeySwitch`/`handleKey` 空壳整体删除。
- **B6/B7/A8**：13 个空转命令三处痕迹清干净（零引用）；~189 个函数别名就地展开无误指（逐一比对旧别名目标模块）；`sys_libs` 三目标共用、无库丢失；`build_run.zig` / `input/translate.zig` 改名后无同名 pub fn。
- **测试面未被削弱**：`git diff` 中测试声明只有 4 条新增、**0 条删除**；`test_render.zig` 删除的 168 行全是夹具样板（五数组 append、`utf8ToUtf16Le`+NUL 样板、`p.app=a`），删除的 `expect*` 计数为 0。

---

## 三、必须优先处理（P0 / P1）

### P0

#### 1. `Ctrl+W` 关闭脏缓冲无任何确认，静默销毁未保存内容

- **位置**：`src/input/keymap.zig:192` → `src/actions.zig:375` → `src/editor_manager.zig:346`
- **事实**：`closeBuffer` 全函数无 `dirty` 判定，无条件 `deinit`+`destroy` Buffer；全库唯一给关闭确认框上膛的 `dialog.openClose`（`widgets/dialog.zig:222`）**零调用方**；而其应答函数 `answer`（注释自陈「focus's unsaved dialog on Ctrl+W」）是完整可用的。对照 quit 路径 `requestQuit`（`dialog.zig:172`）**有**逐 slot 脏检查。
- **归因（重要）**：**行为回归早于本次整改**。`95b5764` 时 `keymap.zig:192` 已绑定 Ctrl+W → `.close_editor`，且 `keyEvent` 是 keymap 先消费并 `return true`，因此 `widgets/editors.zig:402` 的 `openClose(a)`（唯一调用点）**当时已是不可达死代码**。整改提交 `192d268` 删 legacy switch 时，连带删掉了这个「唯一但已死」的调用点——**整改抹掉了该功能最后的痕迹，但不是行为退化的原因**。
- **修法应在动作层**：`.close_editor =>` 加脏检查 → 复用 `openClose`/`answer` 通道（不是复活 legacy 分支）。
- 附带：未命名（untitled）脏缓冲被关闭后**不可恢复**（`rememberClosedEditor` 只存路径）。

### P1

#### 崩溃 / UB 类

| # | 位置 | 问题 | 整改相关？ |
|---|---|---|---|
| 2 | `src/file_io.zig:334` | **UTF-8 BOM 分支剥离 BOM 后不校验**，非法 UTF-8 直接成为 Buffer 内容。**端到端实测**：`focusZ.exe <BOM+坏字节文件>` 在 Debug/ReleaseSafe 下 `panic: attempt to unwrap error: Utf8ExpectedContinuation`，栈 `std/unicode.zig:405 → render/text.zig:36 toUtf16 → render.zig:1599 measureText → paint.zig:891`（首帧）；ReleaseFast 越界读。**这是「非法 UTF-8 进 `catch unreachable` 走查器」家族的可达路径实证**，同族还有 `search.zig:87`（工作区搜索命中即入 palette 结果行，**无需打开文件**） | 否（既有） |
| 3 | `src/actions.zig:59` | `paletteChooseLanguage` 用按值 `for` 捕获的 `&l` 写入长生命周期的 `buffer.lang` —— **悬垂栈指针**，之后每帧 `tokenizeLineLang` 解引用 `keywords/line_comment`。探针复现：函数返回后读取三模式全崩 | 否（既有） |
| 4 | `src/notify.zig:80` | `notify.push` 按**原始字节**截断（96/160）后直接喂给 `catch unreachable` 的 UTF-8 走查器。末字节是首字节 → 越界切片；中文环境下不需罕见输入 | 否（既有） |
| 5 | `src/editor_manager.zig:736` | defaults-only `[[build commands]]` 合成的 `name` 指向 `.rodata` 字面量，退出清理对其 `alloc.free` → **实测崩溃**（Debug 段错误 / ReleaseFast `panic: Invalid free`）。仓库自带 focus-config 为具名式故默认不触发 | 否（既有） |
| 6 | `src/main.zig:615` | 启动期四个 errdefer 在 `:621 appendSlot` **成功移交所有权后仍 armed**；`:634` 大清理 defer 注册更晚、执行更早，会先销毁 slot 内对象，随后 errdefer 逆序再销毁一遍 → 双释放 + UAF。触发：`:627 panes.append` 或其后任一 `try` 失败（默认 ReleaseFast 下静默 UB）。代码注释自称「the errdefers above are the single cleanup path」——对 appendSlot 自身失败成立，漏了成功之后 | **是**（7a69213 引入） |
| 7 | `src/wchar.zig:16` | `toUtf16Z` 的计数循环用 `std.unicode.Utf8Iterator`（内部 `catch unreachable`）：孤立续字节/截断尾这类输入，从旧样板的「优雅返回 error」变成 **panic（Debug/ReleaseSafe）/ UB（ReleaseFast 默认）**。43 个调用点的 catch 分支对该输入类失效。可达性经追源为产品内不可达（所有输入路径已被 `utf16ToUtf8Alloc`/`encodeOrFffd`/`emitChunk` 消毒），但**契约被静默改写**且零测试 | **是**（06981c6 引入） |
| 8 | `src/build_run.zig:102-104` | `if (name_owned) free(name); name = try dupe(...); name_owned = true;` —— dupe 失败时 `name` 停在已释放地址而 `name_owned` 仍为 true。三条下游全踩雷：每帧 `paint.zig:1155` 悬垂读；下次构建 `:102` 再 free；退出 `cleanupGlobals:730` 再 free。探针实测：页被 unmap 时 `Segmentation fault`（Debug 与 ReleaseFast 皆崩） | 否（既有） |
| 9 | `src/viewport.zig:552` + `:606` | `ensureWrapTable` 扩容 `realloc` 失败时保留**陈旧行表**（注释称「callers below clamp their row math」不实）：`rowToLineSeg:593` 与 **`lineStartRow:606`** 用 `lineCount()` 而非 `slice.len` 作二分上界且无 `.len` 守卫 → ReleaseSafe `panic: index out of bounds`，ReleaseFast 读脏/0xC0000005。且失败不更新 `wrap_key`，每次重入同一失败路径。**`lineStartRow` 在每帧光标几何路径上，比原发现指认的点更早触发** | 否（既有） |
| 10 | `src/build_system.zig:399` | 构建线程读循环的 `OVERLAPPED`/读缓冲是**循环体栈变量**，`CancelIoEx` 后只 `WaitForSingleObject(ev, 2000)` 就无条件 `break`；取消完成晚于 2s 时，函数已返回、**内核仍会向已死的栈帧写入** | 否（既有） |

#### 数据安全 / 静默错误类

| # | 位置 | 问题 | 整改相关？ |
|---|---|---|---|
| 11 | `src/editor_manager.zig:778-798` | **`saveFile` 不做任何磁盘态校验**：不读 mtime、不读 `disk_modified`、无 dirty 门。`disk_modified` 唯一消费者是状态栏文案（`paint.zig:1219`），且状态栏可整体隐藏。**已端到端复现**：外部写入后 Ctrl+S，外部内容被 `MoveFileExW(REPLACE_EXISTING)` 整文件替换、无备份、无提示；保存后 mtime 刷新使警告自清。附带：`reload_from_disk` 不刷新 mtime，手动重载后状态栏常驻假警报 | 否（既有） |
| 12 | `src/file_io.zig` + `src/app.zig:73-79` | **编码单向且无处记录**：`loadFile` 把 UTF-16LE/BE(BOM)、UTF-8 BOM、ACP(GBK) 统一转 UTF-8；`saveBuffer` 永远写裸 UTF-8、不写 BOM、不逆转换；`BufferSlot` 无 encoding 字段、状态栏不显示。**已复现**：未编辑即 Ctrl+S 也重写文件（22B→14B 等）；MB2WC 默认字符静默替换（`caf\xE9\n` → `caf?`，丢 2 字节）；UTF-16 孤代理 → U+FFFD 写回。README 已把它写成已知限制，但**用户视角是静默数据损坏** | 否（既有，README 有记录） |
| 13 | `src/regex.zig:91` | **depth 剪枝无报告通道**：`if (depth > max_depth) return null;` 不置 `last_exhausted`（唯一置位点是 `budget==0`），而 `search.zig:207` 的 `truncated` 单点依赖它 → UI 显示「无结果」而匹配就在眼前。**独立复现**：`^a*c` 在 8000 字节行 MATCH、8200/9000/20000 行静默 no-match；泛化成立（`x.*needle` 在 9007 字节行、单行压缩 JSON 的 `"id":.*"name"` 在 9028 字节行） | 否（既有） |
| 14 | `src/config.zig:287` + `src/input/keymap.zig:402` | **项目配置的 `key_binding` 静默执行任意命令**：`matchBuild` 在用户绑定之后、硬编码默认之前命中即 `consumed=true` 返回，无确认框；命令来自项目 `focus-config` 的 `[[build commands]]`，`build_working_dir` 同源，`CreateProcessW` 直接执行（build 成功还会接着跑 `run_command`）。且这些绑定**不出现在命令面板**（palette 只列静态 `commands.all_commands`）。**已用仓库自带 exe 端到端复现**。仓库自带 focus-config 本身就演示了 `key_binding: Ctrl-Alt-Shift-L` + `ping -n 30` | 否（既有） |

#### 正确性隐患类

| # | 位置 | 问题 | 整改相关？ |
|---|---|---|---|
| 15 | `src/viewport.zig:512` | **非绘制路径读 `layout.draw_w = 0`**：该字段只在绘制期被 save→set→restore，全库无其它写点。于是运行期一切非绘制调用得 `wrapTextWidth = −68` → `wrapSegments` 直接 `return 1`，**折行数学在生产整体退化为「一行一段」**（Up/Down、PgUp/PgDn、折行点击、编辑后滚屏跟随、IME 锚点全受影响；`hitTest` 返回垃圾列）。测试全绿是因为每个折行测试都先 `CaretFx.syncLayout()` 手动预置了该字段——**测试预置的正是生产里恒为 0 的那个值** | 否（既有；但 A4 的折行收敛因此是死代码） |
| 16 | `src/viewport.zig:537` | **wrap 行表键仍缺「字体度量」维度**：键的宽度项 `= draw_w − gutterWidth − 2·padLeft`，后两者是 `dpi` 常量、与字号无关，而真实分段依据是随字号变的 `measureText`。Ctrl+Plus/Minus/0 改字号后键一字不变 → `ensureWrapTable` 早退 → **行模型与绘制不一致**（光标行错位、`maxScroll` 偏小致文档末不可达），需编辑/resize/切换文档才自愈。A7b 只补了「文档身份」，字体是同一「键缺维度」的剩余面 | **半落地** |
| 17 | `src/viewport.zig:489` | `wrapSegments` 提前 `return 1` 时**未写 `starts[0]`**，`wrapSegOf:657` 用 `undefined` 数组接收后无条件读 `starts[k]` → ReleaseSafe 实测 panic、ReleaseFast 读栈残留。除 `wrapSegOf` 外 `paint.zig:417`、`paint.zig:747`、`widgets/editors.zig:166` 同样读段 0 | 否（既有） |

---

## 四、整改半落地清单（incomplete-fix）

报告点名或 README 自述「已修」但实际只做了一半的：

| 位置 | 报告/自述 | 实际 |
|---|---|---|
| `src/paint.zig:647` | B1「折行 find 高亮按段扫描」是点名的分叉 | **函数体统一了，语义没统一**：折行传本段窗口、非折行传整行，跨折行边界的匹配**两段都不画**（非当前匹配则完全无高亮） |
| `src/palette.zig:777` | B3「三件套归一」「overlay/palette 插入/退格/粘贴各一份收敛」 | **只迁了 backspace 与 paste**；palette 的 WM_CHAR 打字路径仍是自带 `@memcpy`，容量守卫 `text_len+4 < len` 与 `field.insert` 的 `len+s.len >= len` 不等价（252 字节时行为分叉） |
| `src/config.zig:316` | 「loadConfig 幂等化——顺带修复 onProjectPick 每次泄漏一份」 | **只释放外层数组**，每条命令的 5 个堆串全部泄漏；`search.zig:541` 的注释自己写着「strings leak once per switch」 |
| `src/main.zig:733` | A7「解析 CLI → 恢复会话得 project_root → loadConfig → 建窗」 | **只落地会话一半**：带 CLI 文件参数启动、或由文件列表标记回溯出的项目根，项目 focus-config 永不加载（`file_arg == null` 与 loadSession 成功双门限） |
| `src/build_run.zig:18` | A5「断边」 | 保留的 paint re-export 墙仍有 5 个消费者，其中 `build_run.zig`/`theme_manager.zig` 对 paint 的依赖**唯一用途**就是取已归属状态根的 `invalidate` |
| `src/app.zig:418` | A5「palette/notify/dialog 纯状态类型抽到无依赖文件」 | **只对 dialog 落地**（`confirm.zig`）；palette/notify 仍被状态根按值内嵌，`app.zig` 闭包包含两个重量级窗口实现 |
| `src/overlay.zig:107` | A4「命令分发双轨收敛为单轨」 | **没覆盖 overlay**：`handleKey` 仍是对 `ev.vk` 的硬编码 `switch`；`keymap.Scope = {editors, build, palette, dialog}` 无 overlay 作用域，用户 `[[keymap]]` 无法重绑定（注：A4 报告的位置段本就没列 overlay，属范围外，非漏做） |
| `src/overlay.zig:9` 等 | B6「死 import 清理」 | **只清了 build_panel.zig 一个文件**；全库仍有 **42 个零引用私有 import**（12 个文件），302 条导入边里约 14% 语义上不存在——「SCC 归零」的图指标被死边虚增（但不掩真环，独立验证仍为 DAG） |
| `src/buffer.zig:398` 等 | B5「UTF-8 退格 ×4 → `prevUtf8Start`」 | **该行未落地**：`buffer.zig:398/406`、`regex.zig:78/85` 仍各自手写续字节回退，只有 overlay/palette 三点经 `field.backspace` 覆盖 |

---

## 五、整改引入的回归（8 条）

| 位置 | 严重度 | 内容 |
|---|---|---|
| `src/main.zig:615` | P1 | 启动 errdefer 所有权移交后未解除 → 双释放 + UAF（见 §三-6） |
| `src/wchar.zig:16` | P1 | `toUtf16Z` 契约从「报错」变「panic/UB」（见 §三-7） |
| `src/editor_manager.zig:458` | P2 | **`appendSlot` 的 errdefer 是无条件 `pop()`**：单 append 失败时列表长度根本没变，这个 pop 删掉的是**最后一个已存在的合法槽位**，而调用方只清理自己新建的 b/e/path → 该槽位的 Buffer/Editor/path 变成不可达泄漏；`workspace.active` 可能等于新长度，后续 `updateTitle`/`saveFile`/`checkDiskModification` 越界读，`openBufferList` 空表除零。批次③（53f4c07）删掉了旧版 `len>idx` 守卫。**与函数自己的契约注释直接矛盾** |
| `src/paint.zig:879` | P2 | 非折行管线 **indent guides 被不透明「当前行高亮」吞掉**：合并把层级顺序画反了（现在先 guides 后 decorations，而后者整行覆盖）；折行路径恰好相反（guides 压在 selection 之上）——同一功能两种布局渲染不一致，与「消分叉」的目标相悖 |
| `src/paint.zig:1352` | P2 | 为断 `paint→widgets/dialog` 边，**在 paint.zig 就地复制了一份**与 `dialog.zig` 逐字相同的 `activeDialog`/`activeButtons`。「当前哪个确认框激活」因此有两处实现（DRY 回归）；`app.zig` 已持有 confirm 状态，迁入不新增边 |
| `src/config.zig:345` | P2 | exe 目录绝对候选与 CWD 相对候选**无去重、无短路**：CWD == exe 目录（本仓库的常态交付形态：根目录同时有 `focusZ.exe` 与 `focus-config`）时同一份配置**解析两次**，构建命令与键位翻倍、`key_binding` 索引漂移 |
| `src/config.zig:373` | P2 | 重载失败路径**先删后建**：释放动作在函数最前、`if (!loaded_any) return;` 在其后 → 本轮读不到配置时键位/构建命令被清空且不重建，而值型设置（行号/折行/tab_size）保留上一轮值 → 半新半旧；重载成功时设置也不重置（跨项目串味） |
| `src/test_render.zig:1242` | P2 | 两个真实剪贴板测试由 `return error.ClipboardFailed` 放宽为 `return error.SkipZigTest`。但「剪贴板被别进程锁住」与「我们自己的 clipboardCopy/ReadText 坏了」在测试里**都表现为 null**，后者不再让门禁变红，且 1242 行这一句会让整个粘贴测试（该功能唯一覆盖）余下断言全部跳过 |

---

## 六、技术债与清理（P2 / P3 摘要）

- **架构残留**：`viewport.zig` 是第四个「上帝模块」（48 个 pub fn 中 46 个首参 `*App`；`padLeft/padTop/cursorWidth` 这类只读 1 个字段的纯几何量也收整个状态根）；`actions.execute` 单函数 685 行 / 158 臂（穷尽 switch 有编译器兜底，但评审面集中）；`paint.zig` 复制 `activeDialog` 见 §五。
- **未释放资源**：退出路径漏 `a.themes.list`（唯一释放点在 `refreshThemeList`）、`a.search.cache`（只挂 `palette.on_close`）、`closed_paths`；`wrap_first_row` 与 `present_pixels` 走 `page_allocator` 且全库无 free（连 DebugAllocator 报告都不进）；palette/notify 两个浮窗的 `renderer` 从未 `shutdown`（GDI+ token + 各 ~25 支画笔/字体，进程退出由 OS 回收，零用户影响）。`cleanupGlobals` 自称要让退出报告干净，实际做不到。
- **小泄漏**：`delete_current_file` 把 owned path 置 null 却不释放；`move_current_file` 成功后旧 path 成孤儿；`splitPane` 的 `panes.append` 失败路径漏 deinit 新 Editor；`openFile` 的 `Buffer.init` 失败时刚读入的文件内容泄漏。
- **正则引擎**：`regex.compile` 解析失败路径**泄漏整棵解析树**（`defer freeTree` 注册在 `try parser.parseAlt()` 之后；`UnterminatedClass`/`UnbalancedParen`/`UnexpectedEnd` 全泄漏）——探针实锤，用户输入可达。
- **OOM 哲学**：76 处真实可执行的 `catch {}` 静默吞错（81 处含注释），`catch |err|` 为 0；但 `buffer.zig` 的 `@panic` 是**有注释背书的刻意分层**（「变异后不变量已破坏 → 必须响亮失败」），不算矛盾。**真正的洞是「变异之后、记账之前」**：`editor.zig:770 deleteRangeRecorded` 的顺序是 分配副本 → `buffer.deleteRange`（变异）→ `try pushUndo`，`pushUndo` 失败即产生「文本已改、无 undo 记录、dirty 仍为 false、副本泄漏」；`deleteAtAllCursors` 把它放大成半应用批量删除（3 光标 `fail_at=2` 实测 len 16→15）。
- **overlay 死代码**：`.commands`/`.files` 列表机制与 `a.overlay.select` 的全部读点不可达（生产只开 `.find/.replace/.go_to_line`）；`Overlay.commit_command` 可空钩子、静默丢弃（唯一赋值点 `main.zig:697`）。
- **命名与文案**：A8 只改了文件名，代码内别名仍用旧名（`main.zig:19`/`actions.zig:25` 的 `build_panel` 指向 `build_run.zig`；`input/input.zig:15` 的 `windows` 指向 `translate.zig`）；搜索面板脚注把内部字段名当文案输出（`palette.zig:987` 的 `"{d} self.results"`）；`strips.zig` 注释写 128 与常量 512 不符；`platform.dpiScale()` 是死代码。
- **其它**：`Palette.host/allocator` 以 `undefined` 为默认值（粘贴路径会拿 undefined allocator 去分配）；`palette.paint` 在 `createForHdc` 之后提前 return 会留下悬垂 `GpGraphics`（现状不可达，属护栏缺失）；`palette` 结果行标签缓冲只有 96 字节而 `arenaPut` 允许 160 → 超长行命中的结果**整行不绘制**（静默丢结果）；折行模式滚动条几何仍按逻辑行数算（thumb 长度约 4 倍偏差、拖动落点偏）；`rowToLineSeg` 不判 `line_wrap`，折行关闭时按一次 PgDn 也建整份文档行表。

---

## 七、测试与工具链

1. **仓库自带验证脚本对 HEAD 是红的**（用户不可达，但开发者/代理链路可达，且本轮复审正踩在上面）：
   - `tools/check_claims.ps1` 实跑 **32/39 passed、RESULT: FAIL (7 assertions)、exit 1**。七条红中四条由本次整改引入：构建戳推进为 `d2-scc-dag` 却未关 `FINDINGS #5`、`GenericConfirmDialog` 下沉到 `confirm.zig`、`imm32` 计数从 3 变 1、`hotAt` 被批次②删除。脚本 `:77-79` 自己写着不变式「a batch that advances it has to close that finding in the same commit」——**整改违反了它自己定下的规则**（`4dc9cee` 只改了 README + `app.zig`）。
   - `tools/check_layers.ps1` 报 `[hard-A] violations: 1 file(s), 20 call(s)`（`src/build_system.zig`）。根因：`check_layers.ps1:65-67` 的 allowlist 写死 `src/build.zig`，而 `8a84a8b` 已把该文件改名为 `build_system.zig`，`tools/` 未同步。
   - 附带：`check_claims.ps1:51` 的 A2b 断言用未锚定的 `-match` 误匹配 hard-B 的 0/0 行 → **假 PASS**（hard-A 已报 20 calls 时仍打印 `violations = 0`），仅靠 A2c 的「≥2 次」偶然兜住。
2. **测试护栏缺口**（整改的核心正确性面无测试）：
   - `appendSlot` 的失败回滚**零注入测试**——全库 `FailingAllocator` 只在 `buffer.zig:541` 一处；且测试夹具全部绕开 `appendSlot`（17 处直接 `slots.append`），只有 `test_render.zig:1677` 的 `splitPane` 间接跑到成功路径。
   - wrap 行表文档身份无测试（`wrap_key` 在测试里零出现，删掉 doc 混合项测试仍全绿）；`slot.had_crlf` 的读取点（`editor_manager.zig:791`）从未被驱动；B3 的 `select` 重置无断言。
   - `confirm.zig` 无专属测试（**但它在 `test_all` 传递闭包内、会被编译**——探针实测放入测试后 82→83，此点已推翻）；`handleKey` 主路径由 `main.zig` 的集成测试在 test-render 门禁中间接驱动。
   - 被 `-1992/+1948` 改写的零测试模块：`actions/editor_manager/app/paint/render/palette/overlay/notify/search/theme_manager/build_run/widgets/*`——这些只有 `test_render` 的间接覆盖。
3. **未量化的性能面**：仓库自带 `tools/run_scenarios.ps1` + `FOCUSZ_FRAME_STATS`（p50/p95/max）**未跑**。本次改动集中在热路径（`drawTokens` comptime merge、strip 键、wrap 表键、每行 `drawRowDecorations`），复审核实的都是静态证据。建议用 `95b5764` 与 HEAD 各跑一遍出对照。
4. `zig build test` 只聚合 `src/test_all.zig` 的导入闭包；`main.zig` 的 9 个测试要到 `test-render` 目标才被带上——两个门禁的边界值得在文档里写清。

---

## 八、透明度：被驳回的指控与未覆盖的面

**被对抗验证推翻（不作为问题报告）**：

- `build_system.zig` 的 `hproc/hjob/kill_requested` 跨线程协议**全部访问都在同一把 SRWLOCK 内**，无锁外读写；`build.threadMain` 对 `*App` 的字段访问次数为 **0**（App 指针从未传入）；`work.hwnd` 在窗口销毁后 `PostMessage` 被 `WM_DESTROY` 首行的 join 挡住，**不可达**。附带修正：全库只有 **2** 个后台线程（异步加载 + 构建），构建输出不是第三个线程。加载线程的 `a.loader.path`/`window.hwnd` 确为「UI 写、线程读、不在锁内」，但被 spawn 的 happens-before 排序，当前非竞态。→ **线程层是干净的**，这是本次整改范围外的好消息。
- `confirm.zig`「未进单测门禁、根本不编译」——**驳回**：它在传递闭包内（`test_all → viewport.zig:8 → app.zig:19 → confirm.zig`），实验证实其测试会被收集执行。

**本轮未覆盖、需要下一轮的面**（完备性批判员与本报告一致认定）：

- **无障碍**：全库 `WM_GETOBJECT`/UIAutomation/IAccessible 零命中，屏幕阅读器读不到任何内容。键盘可达性本身完整，故这是纯粹的「未评估」面——需要一条明确结论（做/不做/已知项），否则它既不在 A 类也不在 B 类。
- **pure 测量**：帧耗时/驱动级 smoke 未跑（见 §七-3）；**DPI 变更**已确认进程为 `SYSTEM_DPI_AWARE(V1)`（`platform/windows.zig:49-53` 的 `SetProcessDPIAware`，无 manifest），`WM_DPICHANGED` **根本不会投递**，拖到不同缩放比显示器由 Windows 位图缩放（发虚）——这是设计取舍还是缺陷需明确表态。
- **未读文件**：`editor.zig` 1542 行整文件、`platform/windows.zig` 大部（消息循环/剪贴板重试/窗口创建）、`render.zig` 大部（`releaseResources`/`revertToGdip`/设备丢失恢复）、`input/translate.zig`、`theme.zig`、`widgets/build_panel.zig`、`build_run.zig` 大部、`buffer.zig` 大部——本轮无维度覆盖。
- 附带发现：`src/platform/windows.zig:87` 的 `const dbg = builtin.mode == .Debug;` 使**项目自荐的 `-Doptimize=ReleaseSafe` 审计构建启动即 panic**（`incorrect alignment`，实测 EXIT=3 四次全中），而 ReleaseFast 正常——这条是临时副本改动 `:73` 为 `true` 后启动成功所定位。

---

## 九、建议实施顺序

| 批次 | 内容 | 理由 |
|---|---|---|
| **① 止血（小时级）** | 修 `file_io.zig:334` BOM 分支校验（**打开文件即崩**）；`main.zig:615` 四个 errdefer 加解除条件；`build_run.zig:102` 先 dupe 到局部再 free 旧值；`editor_manager.zig:458` 的 pop 加 `len > before` 守卫；`actions.zig:59` 的 `&l` 改为索引取址 | 全部是确定性崩溃/UB，修法都是几行，且已各有实测复现 |
| **② 数据安全决策（需产品决定）** | 保存冲突（mtime 比对 + 二次确认）、文件编码策略（记录原编码 / 明确写进 UI）、项目配置信任模型（`[[build commands]]` 是否首次确认） | 这三条不是「改一行」而是**产品语义**，需要明确表态，否则会持续静默损坏用户数据 |
| **③ 消静默错误** | regex depth 剪枝补 `last_exhausted`（与既有 H6c 同类）；`notify.push` 截断按码点边界；`palette` 96 字节标签改为不丢行 | 静默漏报比崩溃更难发现 |
| **④ 收尾整改半落地** | `wrap_key` 混入字体度量；折行 find 跨段高亮；palette WM_CHAR 迁 `field.insert`；`loadConfig` 逐条释放内部串；`invalidate` 直接 import `app.zig`；重载失败路径改为「先读后换」 | 都是 §四清单里的确定项 |
| **⑤ 补护栏** | `appendSlot` 失败注入测试（用 `FailingAllocator`）、wrap 表身份测试、`select` 重置断言；同步 `tools/check_claims.ps1`/`check_layers.ps1`（含 A2b 锚定修复） | 没有护栏，下一次整改还会踩同样的坑 |
| **⑥ 清场** | 42 处死 import、`wrap_first_row`/`present_pixels` 退出释放、palette/notify renderer shutdown、overlay 死代码、A8 代码内别名、`self.results` 文案 | 低风险、可随手做 |
| **⑦ 大文件拆分（A6）** | paint/main/editor/palette/render 按职责分目录 | 报告唯一未动的 A 类项，前置已就绪 |

**回归门槛**：每一步保持 `zig build test`（82/82）与 `zig build test-render`（116/116）可回归；**改底层 API 必须跑 `zig build`（exe）**——Zig 惰性分析使测试不走的路径只在 exe 构建暴露（整改者已在 README 记下这条教训，本轮复审再次证实：`confirm.zig` 的闭包关系、`RELEASE_SAFE` 的对齐问题都只在特定构建下现形）。

---

*本报告为审查结论，未修改任何代码。所有实测证据的探针与副本保留在系统临时目录（`%TEMP%\fz_*`、`%TEMP%\focusz-*`、`%TEMP%\wrapz_probe` 等），可复跑或删除；仓库 `git status` 全程只有 4 个预存未跟踪目录。*
