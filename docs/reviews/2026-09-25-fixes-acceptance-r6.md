# focusZ 验收报告（第八轮审核）：fixes-r5 整改（0daab4f + 8597ac8）的复核

- 复核对象：`0daab4f` + `8597ac8`（基线 `ee228f1`；9 个源文件 +447/-67，undo.zig +214 含 6 条内联测试）
- 方法：8 维度并行发现（guard-final / eviction-v2 / notify-flags / fixes-sweep / regression-hunt / claims-gates / undo-fresh / matrix-final）→ 逐条对抗反驳验证 → 完备性批判。共 34 个代理、32 成功、2 个验证位限流（主审补位）。原始发现 48 条 → 去重 32 条 → 热验证 18 条 + P3 批验 14 条。
- 主审亲验：redo 反转双 repro（16 测 2 红，跑毕即删）、2780 现状逐行、cursor_overflow 接线矩阵、buffer/overlay/toggle diff、91/133 与五门实跑（exe sha256 一致、check_layers PASS 由主审补验）。

## 一、总结论

**整改不通过——但结构是八轮最特殊的一次。** 本轮**工程主体质量为历轮最高**：r5 处置表的 P0 与 P1-2/3/4 全部真实落地且经时序矩阵全面复验无盲区（全库变异路径 100% 经仪表化原语/回放 per-step resync/显式清账，假阳性与洗白双双闭合），88 项 fixed_ok 扎实。不通过的三个支点：

1. **一条休眠 P0 被挖出：redo 回放方向反转**——初始提交即存在，八轮全部漏掉（含本主审的前七轮）。undo 镜像入 redo 栈时翻转 kind，而 applyRedoOne 按原语义正向应用：**每一次成功的 redo 都执行反向操作**（撤销插入后 redo 吃掉邻字节、撤销删除后 redo 重复注入文本）。主审双 repro 实锤。它恰好藏在 r5 报告列为 P3 的「redo 全仓零行为测试」盲区里。
2. **声明全面超前于实况且恶化**：标题「全项落地」失实——本轮**首次没有遗留节**（r4 轮有且被 r5 表扬），r5 报告 ≥10 项处置/P3 处于「未修+未登记+未复审」三无状态；「2780 删手动 clearUndoRedo」未执行（:2798 原样保留，测试仍空转）；「打字/退格/移动全覆盖」三重失实（退格/移动零置位、打字置位但通知挂在三个无关动作臂上永不即时弹出）。
3. **P2 实缺陷**：关闭组在滚动窗口边界被切裂（r4 P2-7 症状延迟一个击键重现）、checkForeignDrift 在复合操作开组后触发会把整批散组化、buffer.insert 仍在 ensureGap 前自增 serial（insert OOM 毒化 → 下次击键焚有效账本并谎报原因）。

## 二、确已正确落地（fixed_ok 代表项，88 项去重后代表）

1. **P0 一行修**：edit.zig:86 deleteRange 后补 resync——全库唯一「先记账后变异」路径闭合；undo.zig:221-241 测试为真门（删该行则守卫把自身删除判漂移、文本断言红）。该行同时是 replaceAll 批内第二条 insertText 不自触发的关键。
2. **P1-2 守卫重设计落地且经四维矩阵终验**：checkForeignDrift 五处入口全部在自身首次变异之前（edit.zig:13/:63、linops.zig:72、multicursor.zig:105/:412）；pushUndo 只写不读（:87，r3 陷阱避开）；undo()/redo() 入口检查保留（:120/:171，兜住「外来变异后直接 undo」窄序列）；交错测试的**第二次 undo 断言是真门**（回退入口检查则陈旧 insert@4 回放吃 'd'，断言红）。
3. **覆盖完备性终验无盲区**：全库 buffer.insert/deleteRange/replaceAll 生产调用点 100% 汇入仪表化原语（changeCase/moveLines/toggleComment/strip/autoindent/paste/toggle_block_comment/deleteAtAllCursors/word-delete 逐条推演）、回放 per-step resync 或紧随 clearUndoRedo；runBenchmark 本地 buffer 不持 Editor 不在域内。
4. **P1-3 滚动窗口**：前缀单次 copyForwards（O(n)，顺带收口 O(n²)）、standalone k=len-cap 保尾、打开组尾部 run 豁免；两条新测试对 r4 全清实现实红（len=0≠cap），len==cap 区分不变量钉住 wipe-vs-window。
5. **P1-4 toggle_block_comment** >32000 拒绝+notify，边界正确（恰 32000 通过、32001 拒绝），数据丢失链封死。
6. **时序 P2 批**：buffer.replaceAll 自增后移（OOM 不毒化）；replaceNext 前清游标；replaceAll 零命中早退（保游标+历史）；1024 off-by-one 改 match_overflow 标志（恰 1024 不再误报）；applyRedoOne dupe 前移+errdefer；预留移到 pop 前。
7. **2808 门效修复属实**：断言改 len==4500 + 整组回退到 0——对 4f5ee55（无豁免逐条滚动）实红。
8. **门禁全部独立复核**：test 91/91、test-render 133/133（主审实跑）、check_claims 39/39（批判员实跑）、check_layers PASS 与 exe sha256 一致（主审补验 g7）；+6 测试块计数属实。
9. 两条通知措辞与行为一致；分屏 flag 归因正确（per-Editor，激活侧消费）。

## 三、门禁与声明核对

- README:3 标题「全项落地」：**失实**——无遗留节，≥10 项三无（见 §四-3 与批判缺口：[N]T 清点重做、totalCursorCount 克隆、夹紧字节粒度、toUtf16Z 静默族、通知断言、BMP 折叠、redo 容量、2780、注入留档、replaceNext probe 改记项）。
- README「2780 删手动 clearUndoRedo」：**未执行**（:2798 原样保留，fleet diff 考古确认 0daab4f 对该测试零改动）。
- README「打字/退格/移动主场景全覆盖」：**三重失实**（§四-4）。
- README「注入缺陷（删 resync 行/删入口检查）实红」：代码层为真（两处确为真门），但**零留档**——r5 §七-8 明定「留档进 check_claims」为验收标准，未执行；check_claims 对 r5 批次断言数仍为零，README 仍把五门全绿列为验证证据（连续第四轮）。
- README:26「两场景测试钉住 len==cap 与整组回退」：整组回退在这两条测试中**无断言**（该不变量由 2808 钉住，归属失实）。

## 四、确认的发现

### P0（1 条）

**1. redo 回放方向反转：每次成功的 redo 都执行反向操作** —— `undo.zig:162` × `:203-206`（初始提交 552dea3 遗留，八轮全漏；fleet 发现 + 验证确认 + 主审双 repro 实锤）

applyUndoOne 把记录镜像入 redo 栈时翻转 kind（:162 `.kind = if (edit.kind == .insert) .delete else .insert`），而 applyRedoOne 按原语义正向应用（:203-206 `.insert => insert / .delete => deleteRange`）——翻转的镜像 × 正向的应用 = 方向反转。具体行为：**撤销一个插入后 redo** → deleteRange 该区间——此刻那里是被 undo 恢复出来的后继文本，**吃掉邻字节**（repro 1：`heXllo`→undo→redo 得 `helo` 而非 `heXllo`）；**撤销一个删除后 redo** → 再插一遍 → **文本重复**（repro 2：`hello`→undo→redo 得 `hello` 变 `heXllo` 式重复）。末尾位置时钳位成静默 no-op（redo「失灵」），中段位置时实际损坏。零测试覆盖的原因：全库唯一成功 redo 序列不存在（redo 守卫测试走 drift no-op 路径；r5 P3-k 点名过 redo 零测试但无人顺手查正确性）。修法一行：镜像不翻转 kind（applyRedoOne 的语义改为「重做该记录所述的编辑」——`.insert => insert`），或翻转 applyRedoOne 的应用方向——二选一，配主审双 repro 为行为测试。

### P1（3 条）

**2. 「2780 删手动 clearUndoRedo」声明未执行：reload 漂移测试仍然空转** —— `test_render.zig:2798`（fleet 确认 + 主审预验）

`sibling.clearUndoRedo(); // reload side does this for ITSELF; the sibling relies on the guard` 原样保留——测试仍替守卫干活（清兄弟账本+resync），删守卫依然全绿。commit message 与 README 两处声称已删。正确修法一个词：改为 `a.clearUndoRedo()`（reload 清的是活动侧；兄弟的账本留给守卫焚）——改后删守卫实红。

**3. README「全项落地」标题失实：无遗留节，≥10 项 r5 处置/P3 三无（未修+未登记+未复审）** —— `README.md:3`（fleet + 批判员合计点名）

r4 轮有遗留节且被 r5 表扬为诚实；本轮没有遗留节却挂「全项落地」标题。坐实的三无项：[N]T 清点按消费侧损害重做（§七-4 后半）、totalCursorCount 克隆、夹紧字节粒度劈 UTF-8、toUtf16Z catch return 静默族、三条新通知 FOCUSZ_TRACE 断言、BMP 折叠（遗留登记为「近似」，实为死代码——定性也失实）、applyRedoOne/redo_stack 容量、replaceNext 256 probe 漏替换（r5 §五改记项无去向）、注入留档。

**4. 「打字/退格/移动全覆盖」三重失实：cursor_overflow 通知体系只覆盖三分之一个场景的三分之一** —— `multicursor.zig:106/:411`、`actions.zig:59-68`（fleet 三源 + 主审预验，多重确认）

(a) 置位只有两处：insertTextMulti（打字）与 alignCursors——**退格/删字（deleteAtAllCursors）与移动（moveAllVertical）从不置位**，且经 getAllCursors 截断+writeBackCursors 重建后 extras 恰成 63，后续 `>64` 判据恒假——被弃光标零通知。(b) 消费点 selfReportFlags 只挂在 `.undo/.redo/.align_cursors` 三个 switch 臂——**打字的真实事件路径（WM_CHAR→handleText→afterEdit）不经过任何消费点**，已置位的 flag 无限期悬挂，通知迟到且挂在无关动作上。(c) README 声明的三个动词两个完全没接。修法：消费点移到 afterEdit（全编辑路径公共汇点），置位下沉到 getAllCursors 截断点本身。

### P2（6 条）

**5. 关闭组在滚动窗口边界被切裂：>cap 关闭组的头部在下一次击键被永久驱逐，Ctrl+Z 半组静默不完整回退** —— `undo.zig:68-81`（fleet 推演确认：4596 条关闭组 + 1 击键 → k=501 逐掉组头，Ctrl+Z 只回退幸存尾部、栈清空**看似完整**——静默半组）

r4 P2-7 的「Ctrl+Z 永不半组停止」契约只在打开组成立；组一关闭豁免即失效。无救援点（checkForeignDrift 同编辑器不触发、reserveUndo 只扩容）。修法：驱逐按组边界对齐（回退到最旧组的边界再整组逐）或 endUndoGroup 时对超限组整体 trim；补「关闭大组+击键+undo 全回退」测试。

**6. checkForeignDrift 在复合操作开组后触发：clearUndoRedo 清 undo_group，整批散组化 + 「文本暂时消失」中间态** —— `undo.zig:36-42/:98` × 约 12 处复合操作（fleet 双源 + 批判 g11 补强）

注释「At primitive entry no group of ours is open」不成立：sortLines/moveLines/replaceAll/deleteAtAllCursors/indentLines… 先 beginUndoGroup 再到首个仪表化原语；外来漂移在此命中 → clearUndoRedo 置 undo_group=0 → 余下每条 push 各领独立组号——一个复合操作碎成 N 个 undo 步（sortLines 场景：首 Ctrl+Z 只撤插入留空区）。r5 整改注记「clearUndoRedo 清 undo_group=0，需保组恢复或参数化」未执行。修法：checkForeignDrift 保存/恢复 undo_group 与 next_group（或 clearUndoRedo 加 keep_group 参数）。

**7. buffer.insert 仍在 ensureGap 之前自增 edit_serial：insert OOM 毒化 serial，下一次击键即焚有效账本并弹假通知** —— `buffer.zig:89-91`（fleet 双确认）

r5 P2-6 同族只修了 replaceAll 一处。insert 的 ensureGap 可 OOM（:62 alloc），失败时内容未变、serial 已 +1 → 下次任意编辑原语的 checkForeignDrift 把有效账本当外来漂移整本焚毁，且新通知谎报「the shared file changed elsewhere」。同型：deleteRange 在 no-op 早退前也自增（:105-108，潜伏——现调用点均有 resync 兜底）。修法：两处自增后移到确有变更之后。

**8. redo_stack 无容量上限：连续 undo 大组后 redo 侧可超 4096 且永不驱逐** —— `undo.zig:161/:213`（uncertain 补验 + 批判 g10）

容量驱逐只作用于 pushUndo 的 undo_stack；applyUndoOne/applyRedoOne 均裸 append，undo() 的 ensureTotalCapacity 只预留不设限。真实上界=最大单组大小（软上限）。r5 P3 点名未修亦未登记。

**9. BMP 折叠未修且遗留定性失实：登记为「近似」，实为对 UTF-8 的死代码** —— `actions.zig:55-83`（fleet 确认，r5 P2-11 延续）

é/É 的差异在 UTF-8 续字节（0x80-0xBF），不入任何折叠分支；0xE0-0xFE 在合法 UTF-8 仅引导字节。非 ASCII 大小写改名仍绕过守卫走 save+deleteFile。修法：经 toUtf16Z 转 UTF-16 码元折叠（基建已在）。

**10. 注入实红零留档 + check_claims 零新断言：r5 §七-8 验收标准未执行，五门全绿仍列为证据** —— `README.md:42-43`、`tools/check_claims.ps1`（fleet + 批判 g6，连续第四轮）

### P3（14 条，摘）

- **空账本假通知**：undo/redo 入口与 checkForeignDrift 置 history_dropped 均不查栈非空——分屏新窗格（空账本）首次 Ctrl+Z 弹「历史已丢弃」假情报（fleet #7 + p3 批双确认）。
- **flag 悬挂与迟挂**：迟到的 cursor_overflow 消息可挂在无关动作上；非活动兄弟窗格的 flag 永不被消费（p3 #5）。
- **三条新通知零断言**：FOCUSZ_TRACE 场景未补（r5 §七-7；p3 #4 + 批判 g5）。
- **doc 注释剥离**（本轮引入）：selfReportFlags 插入把路径折叠文档从 utf16UnitUpper 上剥走（Zig `///` 归属下一声明）（p3 #6）。
- **k==0 无短路**：打开组超限期间每次 push 全长 g0 回扫 + copyForwards 全长自拷——大组构建 O(n²) 字节搬运，10 万行文件秒级冻结（p3 #2）。
- **toggle_block_comment 的 total 守卫成死代码**（:641 恒假），复活时也与 refuse+notify 模式相悖（p3 #7）。
- **undo/redo 组中段 OOM 不置 dirty**：已应用半组变异可能漏未保存提示（p3 #10）。
- **deleteAtAllCursors 组后检查不对称**（p3 #12，与 #6 同族）；**replaceNext 组内首检查散组**（p3 #9 同族）。
- **reload/convert 只复位/钳制活动侧**：兄弟 dirty/游标悬置（p3 #14）。
- **u32 组号绕回**全栈计数同号（理论不可达，p3 #11）；**no-op 早退前自增**（p3 #13，#7 已并）。
- **驳回 1 条**（fleet 实测注入三变体验证驱逐测试区分度——部分驳回，暴露关闭组切裂另立 #5）。

## 五、驳回与降级记录

- **驳回（实测型）**：「两条驱逐测试对豁免/切裂零区分度」——反驳者以三变体注入实测：r4 全清→双红、r3 逐条→由 2808 钉住、组边界驱逐→test2 红。区分度存在，原主张驳回；但其发现的**关闭组切裂真实缺陷**另立为 §四-5。
- **降级**：matrix-final 维度自身未产出独立新发现（矩阵全绿是本轮最大 fixed_ok）；drift×overflow 交互（批判 g12）并入 §四-4。

## 六、方法论沉淀

1. **零覆盖路径是缺陷孵化器**：r5 把「redo 全仓零行为测试」列为 P3 无人跟进，P0 在里面睡了八轮。规则升级：**凡「零测试」点，验收时必须顺手做一次正确性 spot-check**（一次调用级推演或 repro），零测试本身不只是覆盖缺口，是未勘探的缺陷矿。
2. **声明的名词-动词对账**：「打字/退格/移动全覆盖」→ 展开为函数名（insertTextMulti/deleteAtAllCursors/moveAllVertical）grep 接线。声明里每个具体名词都是一张对账单；本轮两条 P1 全由此出。
3. **遗留节是诚信锚点**：r4 有（被表扬）→ r5 有 → r6 没有且挂「全项落地」标题。遗留节的缺席本身就是发现：先数报告处置项，再对仓库找三无项。
4. **组配对审计**入下轮清单（g9）：begin/endUndoGroup 在 error/早退路径的泄漏——本轮移动了多处 return 位置恰是高危区，抽查未中雷但应制度化。
5. **注入留档从建议升级为强制**：连续两轮声明实红零留档。「实红」不可复核等于没说——留档形式：注入 diff 存 tools/ 或 check_claims 断言。

## 七、处置建议（按优先级）

| 序 | 内容 | 对应 |
|---|---|---|
| 1 | **P0 redo 方向修**（镜像不翻 kind 或 applyRedoOne 反向应用，一行级）+ 主审双 repro 进 zig build test + 「成功 redo」序列从此有门 | §四-1 |
| 2 | **通知体系重接**：selfReportFlags 移到 afterEdit；cursor_overflow 置位下沉到 getAllCursors 截断点；退格/移动补置位 | §四-4 |
| 3 | **2780 一词修**（`sibling.`→`a.`）+ README「全项落地」改真 + 重建遗留节（≥10 项登记，BMP 折叠改「死代码」定性） | §四-2/3 |
| 4 | **关闭组切裂**：驱逐按组边界对齐或关组时 trim；配「关闭大组+击键+undo 全回退」测试 | §四-5 |
| 5 | **checkForeignDrift 保组**（保存/恢复 undo_group） | §四-6 |
| 6 | **buffer.insert/deleteRange 自增后移**（确有变更后） | §四-7 |
| 7 | **redo_stack 容量**（滚动窗口对称）；空账本不置 history_dropped | §四-8/P3 |
| 8 | **流程强制**：注入留档进仓库；「零测试点正确性 spot-check」入验收清单；组配对审计入下轮 | §六 |

—— 主审：Claude（glm-5.3）；工作流 `acceptance-r6-review`（run wf_e49dccde-d5c），34 agents / 2.55M tokens；2026-09-25
