# focusZ 架构与重复代码审查

审查日期：2026-09-22 至 2026-09-23。范围：当前 `master` 工作区中的 39 个 Zig 文件，重点检查文档生命周期、输入命令、折行坐标、绘制和缓存、配置启动顺序。

开始时 HEAD 为 `ab0ddf4`，工作区有 7 个已有源文件修改；审查期间其他工作将这些修改提交为 `96b1d4a`。本报告以实际读取的当前源码为准，未修改编辑器实现、未提交代码。此前 Cordis 改造记录属于另一条分支；当前检出没有 `src/runtime/`，不能把那条分支的能力算作本分支现状。

结论：平台调用与图形后端已经有明确分层，Buffer/Editor 和像素回归也提供了基础。主要问题集中在上层：文档与视图所有权混合、多个模块各自解释坐标和生命周期、共享状态及缓存缺少完整身份信息。确实存在重复实现，而且部分重复已经出现行为分叉。建议按下面的模块逐步收敛职责。

以下缺陷依据当前源码及可构造的反例确认；除末尾现有测试运行结果外，未声称已做交互复现或新增针对性回归。P1 表示优先修复的内存或核心交互问题，P2 表示随后修复的正确性和结构问题，P3 表示整理项。

## 1. P1：Workspace 的创建、关闭、退出没有共享同一套所有权规则

**位置**：`src/editor_manager.zig:51`、`:271`、`:348`、`:368`、`:382`、`:419`；`src/main.zig:668`、`:690`。

- `splitPane` 把同一个 `Buffer*` 追加进 `workspace.buffers`，为它创建不同 Editor。
- `closeBuffer` 会数 Buffer 引用，最后一个引用才释放；但 `main` 的退出 defer 对 `workspace.buffers.items` 逐项 `deinit` 和 `destroy`，没有去重。
- 因此分屏后保留两个共享 Buffer 的槽位再退出，会对同一个 Buffer 重复释放。关闭 Pane 只删除 pane 槽位，也不能消除这条退出路径。
- 初始文档、同步打开、异步加载完成、新建空文档、关闭最后一项后的占位文档，都分别拼装 buffers/editors/path/scroll/mtime/CRLF 平行数组。例如异步加载在 `:286` 已追加 Buffer，`:291` 分配 Editor 失败便返回，数组长度不再一致；同步路径的 `try` 也没有完整回滚。

**建议**：由 Workspace 模块集中负责文档与 Editor 的创建、共享和释放，区分 Document 与 View 的所有权。先统一成功提交和失败回滚、共享 Buffer 的最终释放，再考虑将平行数组收敛为记录。不要仅把这些步骤包成仍由各调用者协调的薄转发函数。

**收益与验收**：提升 Locality，使关闭、退出和失败处理遵守同一个 Interface。增加“共享文档分屏后退出只释放一次”及各分配失败点的完整回滚验证；现有分屏测试自行清理 fixture，并没有执行生产 `main` 的退出 defer。

## 2. P1：折行缓存缺少文档身份，并存在长行临时内存泄漏

**位置**：`src/app.zig:124`；`src/viewport.zig:527`、`:535`、`:552`、`:617`；`src/editor_manager.zig:444`。

- 折行表放在整个 App 的 PaneLayout 上；key 只有当前 Buffer 的 edit_serial、行数、宽度和折行开关。
- edit_serial 是每个 Buffer 内部的局部序号。两个新打开文件只要行数和窗口宽度相同，即使每行长度不同，也可能命中同一个 key。切换文档没有清空 wrap_key，`ensureWrapTable` 会复用前一文档的视觉行表。
- 可构造反例：两个各 100 行、修改次数相同的文件，一个全短行，一个含多段长行。切换后滚动范围、点击映射和光标视觉行会使用旧表。
- `ensureWrapTable` 在整个循环外声明一次 `lb_heap`，循环中每遇到超过 8192 字节的行，`wrapLineContent` 就分配并覆盖这个指针；函数退出只释放最后一次分配。每次重建包含多条长行的表都会泄漏前面的分配。

**建议**：让布局缓存归属于明确的文档和视图，完整表达内容版本、宽度与字体度量变化。把临时行数据的释放范围放到单次读取内，或复用一个明确拥有内存的 scratch 对象。

**收益与验收**：缓存身份及临时内存集中在一个 Module，调用者无需手工维护隐含失效顺序。验证同形状不同内容的文档切换、窗口/字体变化、多条超长行反复编辑和重建。

## 3. P1：折行坐标由多个调用者重新计算，已有确定的坐标错误

**位置**：`src/paint.zig:453`、`:626`、`:673`；`src/widgets/editors.zig:193`、`:235`、`:266`；`src/viewport.zig:771`、`:787`。

- 选区绘制里 `start` 是逻辑行的绝对 byte offset，`s/e` 是折行段在行内的位置；却把选区裁到 `[start, start + (e-s))`，而不是 `[start+s, start+e)`。例如某行第二段为 `[20,40)`、选区为 `[25,30)`，当前计算得到 `rs=25,re=20`，选区背景直接被跳过。
- 点击命中时 target_x 已是折行段内的 x，prev_end/char_end 却仍测量从整行开头到当前字符的前缀。第二段以后的点击常在首次比较就退出，落在段首；段左缘的 early return 还直接返回 col=0。
- 点击支持超过 8KB 的 heap 路径，而 caret/IME 的 `measurePrefixBytes` 仍固定截取 8192 字节。长行后部的点击、光标绘制与水平跟随缺少一致的测量范围。

**重复实现**：`paint.lineContentBig:208` 与 `viewport.wrapLineContent:617` 做相同的 stack/heap 行读取，后者注释明确称其为前者的 twin。折行段查找还在 viewport、caret、paint、hitTest 中重复展开。`wrapSegments` 本身已集中，不应误报为存在多个分段函数。

**建议**：深化文本布局 Module，使行内容读取、逻辑位置/视觉行转换、段内前缀测量及反向命中共享同一组规则。绘制、鼠标和 IME 消费同一个布局结果；行读取能力应位于 paint 下层，避免 editor_manager/overlay 为读文本反向依赖绘制模块。

**收益与验收**：同一个 Seam 同时服务光标、选区、鼠标和 IME，修复可以一次生效。验证第二/第三折行段中点点击、跨段及段内选区、emoji/CJK、超过 8KB 的行。现有渲染测试包含 caret wrap 和 UTF-8 hit test，但不能替代这些组合用例。

## 4. P2：语言状态是全局变量，无法正确表达多个文档

**位置**：`src/highlight.zig:9`、`:80`、`:86`；`src/editor_manager.zig:36`、`:444`；`src/paint.zig:345`、`:1003`；`src/actions.zig:91`。

- tokenizer 直接读取全局 `highlight.active_lang`。`activateBuffer` 更新它，`activatePane` 不更新。
- 分屏绘制临时切换 `workspace.buffer/editor`，却不切换语言。不同语言并排时，非活动文档会按活动语言解释关键字和注释，例如 Python 的 `#` 与 Zig 的 `//`。
- 行条带缓存只取内容 hash 和 strip_salt，没有语言身份；手动选语言只 invalidate 画面，没有明确使已有条带失效。语言改变但内容不变时，可能继续使用旧颜色。

**建议**：让语言及手动覆盖属于文档，tokenizer 显式获得语言上下文，条带缓存包含相关版本。绘制只消费明确的文档/视图上下文，减少对 App 活动指针的临时切换。

**收益与验收**：消除隐藏的调用顺序，提升测试隔离性。用 Zig/Python 双窗格切换、相同文本不同语言、手动切换语言后立即重绘验证。

## 5. P2：命令表和 legacy 键盘 switch 重复实现行为

**位置**：`src/widgets/mod.zig:99`、`:118`；`src/widgets/editors.zig:278`、`:402`、`:421`；`src/actions.zig:267`；`src/viewport.zig:641`、`:667`。

keymap 优先解析为 action，未匹配事件再走 legacyKeySwitch。两处都实现了删除、复制、打开、保存、分页等行为，修改一处不能保证另一入口同步。

具体分叉：action 的分页按 desired_col 定位、最终走 afterEdit；legacy 分页按当前 col 定位，并单独移动 scroll target。两者都把 visibleRows 加减到逻辑行号上，而折行时 scroll_line 已表示视觉行。当前源码提供 moveUpVisual/moveDownVisual，但没有生产调用；actions 的上下命令仍使用 Editor 的逻辑行移动。不能只因 README 写过视觉行修复，就认为当前调用链已接入。

**建议**：由按键解析层负责映射，命令 Module 统一实现编辑/导航行为。逐项迁移还需要的 fallback 行为，再移除对应 switch 分支；不宜整块删除 fallback，因为默认表仍依赖它处理部分键。

**收益与验收**：减少同一命令的两种语义，提高 Leverage。对默认键、自定义绑定和命令面板执行同一个动作做一致性验证，包含折行导航、Shift 选区、PageUp/PageDown。

## 6. P2：输入框编辑重复实现，同一 UTF-8 边界错误出现两次

**位置**：`src/overlay.zig:296`、`:316`；`src/palette.zig:507`、`:524`；`src/test_render.zig:1307`。

overlay 和 palette 都独立实现 UTF-8 backspace、逐字节粘贴、CR/LF 处理、长度限制和选中项重置。两套 paste 都按剩余字节容量截断，可能只写入一个中文字符或 emoji 的前半部分。

反例：overlay 的 256 字节数组已有 254 个 ASCII 字节，粘贴“中”。循环写入首字节后 len=255，下一轮容量检查退出，输入框内容成为非法 UTF-8。Palette 同理。现有 paste 测试验证短 ASCII、CRLF 和字段选择，未覆盖接近容量的多字节字符。

**建议**：抽出独立的单行文本编辑 Module，统一按完整 code point 接受输入、删除和粘贴；控件各自处理搜索、刷新和主题预览等后续动作。

**收益与验收**：保留两个窗口形态，同时让 Unicode 不变量只有一份 Implementation。共享验证各种容量边界、emoji、中文和 CRLF。

## 7. P2：项目配置的启动顺序与其输入状态不匹配

**位置**：`src/main.zig:597`、`:780`；`src/config.zig:304`、`:325`；`src/editor_manager.zig:626`；`src/search.zig:537`。

启动先 loadConfig，之后 loadSession 才恢复 project_root；但项目配置分支依赖 project_root 已存在。切换项目的 onProjectPick 也只换根和刷新文件列表，没有重新加载配置。结果是恢复/切换的项目根与已生效的项目设置可能不一致。另一个明确差异是 loadConfig 注释称 exe-dir，全局候选实际用相对路径直接打开，行为取决于 cwd。

**建议**：明确配置定位和合并次序，由一个启动/项目切换 Module 协调：确定项目身份、解析配置、应用配置，再构建依赖配置的资源。会话文件定位也应有明确规则。

**收益与验收**：调用者不再隐式依赖 cwd 或先后顺序；从与项目不同的 cwd 启动、恢复项目及切换项目时，都能验证设置和构建命令来自正确来源。

## 8. P2：关闭历史有读取端，却没有生产写入端

**位置**：`src/editor_manager.zig:191`、`:399`；`src/actions.zig:425`。

rememberClosedEditor 只有定义，没有调用；closeBuffer 直接释放路径，而 reopen_closed_editor 遇到 closed_len=0 就返回。因此正常关闭文件不会形成可重开的历史。这是生命周期入口分散造成的遗漏。

**建议**：在统一的文档关闭流程里记录关闭历史，并明确路径所有权、成功重开后的释放和失败时是否保留历史。不要只补一次调用而遗漏 pop 时的所有权。

**验收**：打开文件、关闭、重开；重开失败不丢历史；环形栈满和多次弹出没有泄漏。

## 其他可优化的重复与结构问题

| 优先级 | 位置 | 现状与建议 |
|---|---|---|
| P2 | `paint.zig:1357` / `overlay.zig:41`；`paint.zig:1265` / `widgets/build_panel.zig:26` | 绘制与命中各算一次区域、行高和列表高度。共享布局结果；确认对话框已有共用 confirmDialogLayout，可沿用这种做法。 |
| P2 | `paint.zig:607` / `:774` | 折行/不折行各实现 token 绘制；后一条路径会合并相邻同刷子 token，前一条逐 token 绘制且每段重新 tokenize 整行。先共用 token/runs，再让两个布局路径消费；性能收益需帧耗时测量。 |
| P2 | `overlay.zig:269` / `palette.zig:404` | 命令/文件过滤重复。overlay 按声明顺序 fuzzyMatch，palette 使用 fuzzyScore 排序。这是已存在的行为差异，统一前需确认产品预期，可先共享查询能力并保留排序策略。 |
| P3 | 根 `build.zig:45`、`:99`、`:128` | executable/unit/render 三套系统库清单重复，后续新增库容易漏目标。提取共同的构建配置，保留各目标优化模式和资源差异。 |
| P3 | `README.md`、`tools/baseline/REMAINING-WORK.md` | 当前说明与历史日志混排，旧交接仍写已完成层“待做”。另立当前状态摘要，保留历史记录并标日期，降低误判架构与验收状态的风险。 |

源码 import 字面量构成一个包含 12 个模块的强连通分量：actions、app、build_panel、editor_manager、notify、overlay、paint、palette、search、theme_manager、viewport、widgets/dialog。这是声明依赖分析，包含 Zig 的延迟分析声明，不能直接当成运行时调用环。但它说明现有文件拆分仍未保证上层职责独立。`check_layers.ps1` 主要检查平台/图形调用及部分目录的上向 import，不会验证这些模块的状态所有权、缓存身份或循环依赖。

双渲染后端本身不是应该删除的重复：主窗口可使用 D2D/DWrite，palette/notify 的分层窗口仍需要 GDI+。应共享上层布局和行为契约，保留后端各自的 Adapter。也不建议在修复所有权前继续增加只转发整个 `*App` 的模块。

## 实际验证

环境：Windows，Zig 0.16.0，测试默认 ReleaseSafe。

| 检查 | 本次结果 |
|---|---|
| `zig build test --summary all` | 78/78 通过 |
| `tools/check_layers.ps1` | PASS，hard-A/B/C 无违规 |
| `git diff --check` | 通过 |
| 默认 `zig build test-render --summary all` | 111 通过、1 崩溃，共 112；退出码 3，地址 0x30，栈位于 `igd10um64xe.DLL`。报告时正在运行 `a full repaint after a focus loss keeps the last line's pixels on screen`。仅凭此栈不能判定驱动或应用为根因。 |
| `FOCUSZ_BACKEND=gdip` 的 render suite | 106 通过、3 跳过、3 失败，共 112 |

GDI+ 失败项：

1. `scroll frames match a clean repaint at fractional positions in both directions`：scroll px=0.4 时 58 像素不同。
2. `tween shift frames (whole-pixel BitBlt fast path) match a clean repaint`：wrap=false、0→20 时 9375 像素不同。
3. `confirm dialog button text is vertically centered`：上空隙 9、下空隙 13。

未执行 GUI 手工交互或性能基准；没有把以上失败直接归因于本报告某项发现，也没有证明它们是新提交引入。现状不足以称为双后端验收通过。

## 建议实施顺序

1. 补充高优先级反例，先解决共享 Buffer 退出释放、wrap cache 身份和长行内存生命周期；同时定位现有渲染验收失败。
2. 收敛文本布局和文档上下文，修复分段点击/选区、语言状态与缓存。
3. 统一文档创建关闭和命令执行，再合并单行输入框逻辑。
4. 整理项目配置启动流程、几何计算、构建清单和当前状态文档。

这是架构审查及候选优化顺序，不是已经完成的重构或验收。下一步应选择一个模块独立推进，保持每次变化可回归。
