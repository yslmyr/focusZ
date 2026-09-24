# focusZ 验收报告（第七轮审核）：fixes-r4 整改（fde3c31 + ee228f1）的复核

- 复核对象：`fde3c31` + `ee228f1`（基线 `4f5ee55`；7 个源文件 +411/-30，含 test_render +105）
- 方法：8 维度并行发现（guard-fp-hunt / eviction-audit / tests-quality / truncation-family / p2-p3-sweep / regression-hunt / claims-gates / undo-fresh）→ 逐条对抗反驳验证 → 完备性批判。共 45 个代理、43 成功、2 个验证位限流（由另一验证代理与主审亲验补位）。原始发现 61 条 → 去重 50 条 → 热验证 28 条 + P3 批验 23 条。
- 主审亲验：P0 的可运行 repro（临时测试文件，15/16 红 1，跑毕即删）、驱逐 standalone 分支逐数字推演、BMP 折叠 UTF-8 逐字节推演、1024 off-by-one、buffer.zig:120 自增顺序、toggle_block_comment 截断链、pushUndo 洗白时序。

## 一、总结论

**整改不通过——但性质与上一轮不同。** r4 的 P0 是「声称已修而代码不存在」（诚信问题）；本轮守卫**真实写入了**（读取点 grep = 2，r3/r4 的零读取确已消除），catch-return 真语义化、遗留节披露诚实、69 项 fixed_ok 大多扎实。本轮的问题是**工程设计**：守卫两头失效——

- **对内假阳性**：`deleteRangeRecorded` 是全库唯一「先记账后变异」的 pushUndo 调用点（历史原因：deleteRange 不可失败，push 前置是最强原子序），pushUndo 尾部重同步记下的是**删除前**的 serial → **每次退格/删除/剪切后，第一次 Ctrl+Z 不是回滚而是焚毁全部 undo 历史**。主审可运行 repro 实锤（16 测 1 红），与 85/85、127/127 全绿共存的原因：全部 212 个测试中「删除→undo」序列为零。
- **对外被洗白**：pushUndo 尾部重同步是**无条件**的——兄弟窗格变异共享 buffer 后，本侧只要再敲一键，漂移即被覆盖为「已观察」，此后 Ctrl+Z 畅通无阻地按陈旧 offset 回放。r3 P1 的原始损坏路径（跨窗格静默篡改）换了个形态存活：多敲一键即绕过。README「一处守卫同时封死三条路径」在交错序列下不成立。

另有驱逐重写引入的 standalone 全清回归（P1）、一条报告未发现的数据丢失级截断（toggle_block_comment，P1）。

## 二、确已正确落地（fixed_ok 代表项，69 项去重后）

1. **守卫本体在场**：undo.zig:102-105/:150-153 入口比较 + 五处重同步写入（editor.zig:152、undo.zig:69/84/123/167），grep 读取=2/写入=5 与自述一致；r3/r4 的「零读取」确已消除。
2. **2741 测试真咬合守卫**：删守卫后 A.undo 按陈旧 offset 吃掉 'd'，:2777 文本断言实红——README 注入自证声明在该测试范围内为真。
3. **reload/convert 的 catch return 真语义化**（actions.zig:729-739、editor_manager.zig:557-562）：失败在任何状态变更前 return，成功路径按序 replaceAll→dirty→元数据→clearUndoRedo→夹紧——r4 P3-a/f/g/h 落地。
4. **P2-6 主阵地**：replaceAll 前清 extra_cursors（overlay.zig:363）——单光标路径成立，一次 Ctrl+Z 整批回退（1546 测试通过）。
5. **P3-b 零垫早退**（multicursor.zig:437）：位于组打开内但 defer 收组，无泄漏。
6. **驱逐打开组豁免在 r4 点名场景成立**：栈整体为打开组时全组保留、组头存活（2808 测试覆盖该分支且该分支行为正确）。
7. **applyUndoOne dupe 前移 + errdefer**（undo.zig:132-133）：r4 P2-8b 的 undo 侧泄漏封死。
8. **64/1024 通知代码在场且接线真实**；totalCursorCount 判据与截断点精确对齐（>64 ⟺ extras≥64）。
9. **计数属实**：test 85/85、test-render 127/127（代理实跑）；fde3c31 恰 +3 test 块 +2 helper；exe 同步（sha256）。

## 三、门禁与声明核对

- 「读取点 = 2」「五处写入」：**属实**。「注入缺陷自证」：对 2741 成立、对 2780/2808 不成立（见 §四-10），且无脚本/日志记录、不可复核——作为落地标准是一次性人工动作，持续性防线（check_claims 读取点断言）仍在遗留节（诚实登记）。
- README「全库 [N]T 定长缓冲清点……两个静默截断已收口」：**计数失实**——至少 4 处显示级未入清单（错误表 256/折行段 256/高亮 64/绘制光标 64），且漏掉了数据丢失级的 toggle_block_comment 32000（§四-4）。「已收口」针对的 64/1024 本身也只收了一半（§四-5）。
- check_claims 39/39：对本批守卫/驱逐/截断声明断言数仍为零（遗留节自认）。五门连续第三轮与 P0 级问题共存（r3 未修+全绿、r4 未写+全绿、r5 假阳性+全绿）。

## 四、确认的发现

### P0（1 条）

**1. 守卫对自家删除假阳性：每次退格/删除/剪切后第一次 Ctrl+Z 焚毁全部 undo 历史且不回滚** —— `edit.zig:77-79` × `undo.zig:69,102`（fde3c31 引入的回归；主审 repro 实锤 + fleet 双确认）

时序：`deleteRangeRecorded` 中 pushUndo（:77，尾部重同步把 last_seen 锁到删除前 serial S）→ `buffer.deleteRange`（:79，serial→S+1）。此后全库无任何写点，下一次 `undo()` 入口比较即判「漂移」→ `clearUndoRedo` 焚毁**全部** undo+redo（含刚记录的删除条目本身）并 return——删除不被撤销、历史全灭。触发面：Backspace/Delete/选区删除/cut/删除类 linops 的每一次调用。主审 repro（insertText→deleteRangeRecorded→undo→断言文本恢复）在 HEAD 上实红；85/127 全绿的原因是全库 212 测试无一「删除→undo」序列。修法（一行）：`deleteRangeRecorded` 的 `buffer.deleteRange` 之后补 `self.last_seen_serial = self.buffer.edit_serial;`（insert 族全部是变异-后-push 序，天然正确；全库唯一坏点就是这一处）。

### P1（4 条）

**2. pushUndo 尾部重同步无条件洗白外来漂移：交错序列绕过守卫，r3 P1 原始损坏路径存活** —— `undo.zig:69`（fleet 三源命中 + 双验证确认 + 主审时序亲验）

守卫只在 undo/redo 入口读取漂移；pushUndo 尾部无条件重同步。序列：A 记账（S1）→ 兄弟 B 变异（S2，A 的全部旧 offset 作废）→ A 再敲一键（pushUndo 把 last_seen 洗白为 S3）→ A Ctrl+Z：守卫通过，旧记录按陈旧 offset 回放——deleteRange 删错字节/insert 重复文本，undo 尾置 dirty 可落盘。**守卫只保护「外来变异后立即 undo」的窄序列**；README「一处守卫同时封死三条路径」不成立。修法方向：漂移检查移到**各编辑 op 的变异之前**（检查时自身尚未变异，不会误触发；外来漂移在下次自身编辑前焚陈账本、新账从干净状态开始）——注意不能放 pushUndo 入口（自身 reserve→mutate→push 序列会误清，r3 报告已警告过该陷阱）；clearUndoRedo 清 undo_group=0，需保组恢复或参数化。

**3. 驱逐重写的 standalone 路径整栈清空：第 4097 次普通击键静默摧毁全部撤销历史（含刚记录的本次编辑）** —— `undo.zig:48-64`（fde3c31 引入的回归；主审逐数字推演 + fleet 三源确认）

`undo_group==0`（普通打字/删除的每一条 push，从不包组）时 cut 初值 len-1 且回退循环整体在 `if (undo_group != 0)` 内不执行，`while (i <= cut)` 含端点 = len 次 `orderedRemove(0)`——整栈连同刚 push 的当前记录一并销毁。旧代码（4f5ee55）是每次逐出最旧一条的 4096 滚动窗口。触发面：任意编辑会话累计 4096 条后下一次击键；`>4096` 的关闭组在 endUndoGroup 后第一次普通击键同样整清（P2-7 的「组头豁免」在组关闭一个击键后即失效）。2808 测试只走打开组豁免分支，127/127 全绿完全掩盖。修法：standalone 恢复逐条（或按组边界驱逐至容量内、不切裂组），打开组豁免保留。

**4. toggle_block_comment 对 >32000 字节选区静默数据丢失（新发现，[N]T 清点漏掉的数据丢失级成员）** —— `actions.zig:612-626`（fleet 发现，主审亲验）

`copyRange(sel.start, sel.end, out_buf[2..2+@min(len, 32000)])` 截断拷贝 → `insertText`（anchor/cursor 仍框住**整个**选区）先 `deleteSelection` 整删选区、再插回截断文本——选区 32000 字节之后的内容**静默消失**，且 `if (total >= out_buf.len) return` 恰好不拦截（32004 < 33000）。与大文件全选加块注释即触发。与 64/1024 同族但损害级别是数据丢失而非缺替换；README「[N]T 清点已收口」漏掉它。修法：超限 return + notify（同 64/1024 模式）或动态分配。

**5. 64 光标通知只挂在 align_cursors：r4 P1-3 主场景（多光标下打字/退格/移动）仍零通知静默截断** —— `actions.zig:577-581`（fleet 双确认）

通知条件 `totalCursorCount() > 64` 只在 `.align_cursors` 分支执行；r4 点名的「selectAllOccurrences 后打字」链路（edit.zig:13 → insertTextMulti :142-150 静默丢弃第 64 个 extra）、退格（deleteAtAllCursors）、方向键（moveAllVertical）全部无通知。README「已收口」半落地——通知不是属性而是动作钩子，挂在错误的入口上。修法：通知下沉到 getAllCursors 截断点本身（或 insertTextMulti 重建 extras 丢弃处）。

### P2（8 条）

**6. buffer.replaceAll 前置自增 serial：OOM 失败毒化账本，catch-return「失败保账本」被守卫反噬** —— `buffer.zig:120`（主审亲验；fleet uncertain 双源）

`edit_serial +%= 1` 是函数第一句，位于 fallible 的 `alloc`（:127）之前——OOM 时内容原样、serial 已 +1，reload/convert 的 `catch return` 保住的账本在下一次 Ctrl+Z 被漂移守卫整体焚毁（彼时每条记录仍有效）。「失败保账本」的受益窗口止于下一次 undo/redo。修法一行：自增移到 alloc 成功后。

**7. replaceNext 同族未修：多光标存活时仍注入每个额外光标 + 嵌套组破约** —— `overlay.zig:301-325`（对照 :363 只修了 replaceAll）

同文件 40 行之上，:317 裸调 insertText——r4 P2-6 的病根（edit.zig:13 分派）与嵌套 beginUndoGroup 双病俱全，文本损坏路径原样。修法同 replaceAll（前清游标）。

**8. undo/redo 组回放中途 OOM 跳过尾部重同步：下次守卫全清剩余历史（含半程 redo 镜像）** —— `undo.zig:123/167`

尾部 resync 只写在函数最尾；applyUndoOne 的 dupe（:132）或 insert（:136）失败上抛即跳过，而已应用的半组已抬高 serial → 重试 Ctrl+Z 判漂移 → 剩余 undo 组与半程 redo 全焚。OOM-only，但方向是把「半组生效」升级为「全灭」。修法：errdefer 尾部补 resync（或失败路径就地 resync）。

**9. P2-8 半落地三处**：组容量预留置于 pop **之后**（:115/:160 的 try OOM 使 first 既泄漏又蒸发——基线无此窗口，新引入）；预留只保 append，组内逐条 dupe（:132）仍可搁浅已 pop 记录；applyRedoOne（:171-186）完全未同步 mirror 修法——`.delete` redo 先 deleteRange 后内联 dupe，OOM 时**刚删文本永久丢失且账本缺条**（下次 Ctrl+Z 回退过头）。

**10. 三条新测试的门效 1/3：2780 空转、2808 断言错不变量、redo 守卫零覆盖** —— `test_render.zig:2780-2826`（fleet 双确认）

2780 在 undo 前手动对被测 sibling 调 clearUndoRedo（清账本+resync），守卫漂移分支从未执行——**删掉守卫该测试仍绿**（注释自述依赖守卫，代码替守卫干活）。2808 断言 count_groups==1，在未整改的 4f5ee55 代码上同样通过（旧驱逐逐出 404 条剩 4096 同组连续条目，groups 仍 1）——区分修复与否的不变量（len==4500 / undo 可回退 4500 条）未断言。redo() 入口守卫（:150-153）全库零测试调用（生产唯一调用 actions.zig:238）。加上删除→undo 零覆盖——P0 与全绿共存的直接机制。

**11. 「Unicode BMP 折叠」对 UTF-8 路径是死代码** —— `actions.zig:55-70`（主审逐字节推演 + fleet 确认）

utf16UnitUpper 的 0xE0-0xFE 折叠区间按 UTF-16 码元设计（函数名自证），却逐字节套在 UTF-8 上：Latin-1 大小写差异位于 UTF-8 续字节（0x80-0xBF，不入任何折叠分支），0xE0-0xFE 在 UTF-8 只能是引导字节——é/É 改名判「不同文件」→ save+deleteFile 删唯一副本。实际效果 = 纯 ASCII 折叠（与 r3 的 eqlIgnoreCase 等价），「BMP 折叠」声明名不符实（注释与 README 双失实——r4「文档描述不存在的代码」病灶的微缩复现）。修法：经 toUtf16Z 转 UTF-16 后按码元折叠（wchar 基建已在）。

**12. replaceAll 无条件清空 extra_cursors 回归：零匹配也摧毁用户多光标布置** —— `overlay.zig:363`

为修 P2-6 把 clearExtraCursors 前移并删掉了 `count>0` 门控——查找词零命中（替换空操作、内容未变）时用户多光标仍被清空，且 applied==0 的首笔 OOM 同样清（比 r4 P3-e 的原场景触发面更宽）。r3 明示的「零替换保留游标」语义被删除。修法：count==0 时早退（return）再清。

### P3（11 条）

- **1024 通知 off-by-one 误报**（overlay.zig:380）：恰好 1024 处匹配（零跳过）也弹「later matches skipped」——判据 `count == starts.len` 无法区分「正好收满」与「溢出截断」；修法：收集 break 时置 overflow 标志。
- **字段文档再次失实**（editor.zig:144-146）：仍写「undo/redo/**pushUndo** compare this against buffer.edit_serial」——pushUndo 只写不读。r4 同一句谎言在修复后的新实例（改了比较端没改注释）。
- **README [N]T 清点计数失实**：「两个已收口」之外至少 4 处显示级静默截断未列（错误表 256/折行段 256/高亮 64/绘制光标 64），外加 §四-4 的数据丢失级。
- **totalCursorCount 与 cursorCount 逐字节重复**（multicursor.zig:13-15 vs :24-26）：同名两份实现，一处调用，克隆埋漂移隐患。
- **夹紧是字节粒度**（actions.zig:738-739）：@min(cursor,len) 可落在多字节字符中间，下一次击键劈开 UTF-8 序列（prevChar 已有却未用）。
- **驱逐 O(n²)**（undo.zig:59-63）：逐条 orderedRemove(0)，全清场景约 840 万次元素搬移（可感知冻结）；一次前缀切片即可。
- **applyRedoOne 绕过容量上限**（undo.zig:180）：直接 append 无容量检查，>4096 的合法栈经 redo 回填后汇入 standalone 全清路径。
- **通知无头结构性不可断言**（P3-k 延续）：两条新通知零断言、未补 FOCUSZ_TRACE 场景（遗留节自认）。
- **守卫触发零用户反馈**（批判缺口 6）：Ctrl+Z 无声清空全部历史+多光标，与本批为截断族补通知的标准不对称——漂移焚账本至少该 notify 一声。
- **toUtf16Z catch return 静默族**（批判缺口 3）：>1023 UTF-16 单位路径下 reload/save 零反馈 no-op（6+ 处）。
- **遗留确认**：alignCursors 三语义缺陷未变（README 如实登记）；caller 侧 OOM 通知未变；非 ASCII 大小写实际零覆盖（README 称「近似」）。

### residual（README 遗留节核对）

遗留节四项（alignCursors 语义、caller OOM 通知、完整 upcase 表、check_claims 读取点绑定）经逐项核实**确实未修且如实登记**——本轮遗留披露诚实，与 r3 的虚报形成对照。

## 五、驳回与降级记录

- **驳回 1 条**：「replaceNext 匹配探针只比较 needle 前 256 字节可误命中替换」——验证代理核实 `mem.eql` 先比长度（256 ≠ needle.len>256 必 false），不可能误命中；实际是反向小缺陷（>256 needle 漏替换），已按 P3 口径改记。
- **降级**：applyRedoOne 绕过容量上限（→P3：汇入路径而非根因）、组回放 OOM 族多条合并为 §四-8/9。

## 六、方法论沉淀

1. **守卫验尸模板 v2**：r4 的模板是「找到读取点」；本轮证明读取点存在只排除「没写」，写错了照样两头失效。完整模板 = 读取点 × **全部 pushUndo 调用点的变异-记账时序矩阵**（每个调用点回答：push 在变异前还是后？resync 因此记下哪个值？）× **洗白面**（重同步是否无条件、外来漂移能否被自身编辑覆盖）。P0 与 P1-2 分别是矩阵里唯一的「先记账后变异」格与无条件重同步格。
2. **断言的不变量审查**：count_groups==1 在新旧代码上都真——「测试通过」不等于「测试钉住了修复」。区分修复与否的不变量（本例 len==4500）必须在写测试时显式回答：把修复回退掉，这条测试红吗？
3. **空转测试识别**：测试代码替被测机制干了活（手动 clearUndoRedo）→ 删守卫仍绿。审测试先审「删掉被测代码它会不会绿」。
4. **[N]T 清点按消费侧损害分级**：定长缓冲的存在不是问题，截断之后发生了什么才是——错误表 256 截断是显示级，32000 拷贝接 deleteSelection 整删是数据丢失级。清点清单必须含「截断值的下一个消费者」。
5. **五门全绿 × P0 共存第三轮**：r3（未修+全绿）、r4（未写+全绿）、r5（假阳性+全绿）——共同根因是门对新声明零断言 + 关键序列（删除→undo、交错编辑）零覆盖。行为测试进 `zig build test`（每轮整改的验收标准），一次性人工注入不作数。

## 七、处置建议（按优先级）

| 序 | 内容 | 对应 |
|---|---|---|
| 1 | **P0 一行修**：deleteRangeRecorded 的 deleteRange 后补 resync；**配删除→undo 行为测试**（repro 已在主审报告内：insert→delete→undo→文本恢复断言） | §四-1 |
| 2 | **P1-2 守卫重设计**：漂移检查移到各编辑 op 变异**之前**（检查时自身未变异不误触发、外来漂移焚陈账本后新账干净开始）；交错序列测试（A 记账→B 变异→A 编辑→A undo 不得按陈旧 offset 回放）进 test_render | §四-2 |
| 3 | **P1-3 驱逐**：standalone 恢复滚动窗口（或组边界驱逐），>4096 关闭组不被整清；4097 standalone + 4500 组关闭后击键两个场景测试 | §四-3 |
| 4 | **P1-4 toggle_block_comment**：超限 return+notify；[N]T 清点按「消费侧损害」重做并分级 | §四-4/§三 |
| 5 | **P1-5 通知下沉**到截断点（getAllCursors/insertTextMulti 丢弃处） | §四-5 |
| 6 | **P2 批**：buffer.zig:120 自增后移；replaceNext 前清游标；回放失败路径 resync；预留移到 pop 前 + applyRedoOne 对称 dupe 前移；2780 去手动清理、2808 改断言 len/回退数、补 redo 守卫测试；BMP 折叠改 UTF-16 码元；replaceAll count==0 早退 | §四-6~12 |
| 7 | **P3 批**：overflow 标志修 1024 误报；editor.zig 字段文档改真；通知补 FOCUSZ_TRACE 断言；守卫触发补 notify | §四-P3 |
| 8 | **流程**：每轮整改的验收标准固定为「新行为测试进 zig build test + 注入缺陷变红留档（diff 或脚本）进 check_claims」——五门全绿不再单独作为落地证据 | §六-5 |

—— 主审：Claude（glm-5.3）；工作流 `acceptance-r5-review`（run wf_41040381-e26），45 agents / 2.82M tokens；2026-09-24
