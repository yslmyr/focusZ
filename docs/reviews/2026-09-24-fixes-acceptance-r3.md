# focusZ 验收报告（第五轮审核）：fixes-acceptance-r2 整改（eb92029 + 846722b + 8a26986）的复核

审核对象：`docs/reviews/2026-09-24-fixes-acceptance-r2.md` 全部发现的修复（`b19b5da..HEAD`，三笔提交，13 文件 +252/−34）。

- **方法**：5 维度并行 Find → 逐条对抗验证 → 完备性批判。**本轮例外**：17 个代理中 14 个因 API 429 限流失败（3 个 Find 维度存活：P3 批次 / 反向审计 / 回归猎杀），11 个验证代理与批判员全灭。**补偿**：11 条原始发现由主审逐条亲验（每条附当前 HEAD 证据链），其中 1 条被驳回（§五）；P2 三件套的落地复验亦由主审补做（其验证维度恰是全灭的两个）。仓库全程零改动；门禁由主审复跑。
- **门禁实测（退出码全 0）**：`zig build test` 通过、`test-render` 通过（本机 124/124；提交方 122+2 环境跳过，属已知剪贴板差异）、exe 通过、`check_claims` **39/39**、`check_layers` **PASS**。

---

## 一、总结论

**有条件通过——声明落地率为五轮最高，但 alignCursors 修复的 OOM 原子性目标未真正达成，且反向审计的单编辑器视角漏掉了共享 buffer 的跨编辑器维度，由此确认一条历轮全部漏掉的 P1。**

| 类别 | 结果 |
|---|---|
| r2 全部 15 条发现的落地 | **28 项核实为 fixed_ok**（代表项见 §二）；P1 alignCursors 主体成立 |
| P2 三件套（regex 捷径 / 测试断言 / palette 截断） | ✅ **3/3 落地**（主审补验，§二末） |
| 反向审计声明 | ⚠️ **单编辑器视角成立、全局不成立**——枚举了 buffer.insert/deleteRange/replaceAll 的全部调用点，但每个调用点只对「活动编辑器」记账收口；分屏共享 buffer 的**兄弟编辑器**不在枚举维度里 → P1 新问题 |
| 新发现 | **1 P1 + 2 P2 + 7 P3**（10 条确认 + 1 条驳回，全部主审亲验） |

---

## 二、确已正确落地（fixed_ok 代表项）

- **alignCursors 主体**：`multicursor.zig:425-426` begin/defer endUndoGroup 配对完整（整组一步回放）；`:415-419` 自下而上排序保序；`:440` 逐光标 pushUndo 带组号——r2 的 P1「无记账变异」本体已消除，正常路径 Ctrl+Z 可整组回退。
- **reload_from_disk 清栈**（`actions.zig:695`）与 **convertIndentation 清栈**（`editor_manager.zig:556`）：clearUndoRedo 新 API（`undo.zig:55-60`，逐条 deinit + clearRedo + 组号归零）落地于两处整缓冲替换点。
- **move 同路径守卫**（`actions.zig:765-768`）：`picked == path` 纯保存短路成立，r2 的「刚保存即 deleteFile」主场景消除（绕过变体见 §四-5）。
- **close_other 全脏提示**（`actions.zig:436-438`）与 close_all 对称（误报变体见 §四-7）。
- **closeOverlay 第 5 变体收敛**：`editor_manager.zig:842` 改走 app 规范版（`app.zig:377-380`），len 漏清变体消失。
- **OOM 泄漏**：insertTextMulti reserve 前移兑现，各失败点无泄漏无半应用；exact 泄漏已封。
- **测试补强**：`test_render.zig:2822` 补上 r2 点名缺失的关键断言 `expect(!slots[1].editor.dirty)`（注释自证「misrouting leaves slot 1 dirty」——注入历史 bug 即红）；`:2844` Cancel 分支 dirty 断言；`:2777-2852` 两文件初始内容交叉错开，内容断言不再恒真。测试无放松、纯加强。
- **doc 笔误**：notify.zig:16 已修。
- **P2 三件套补验**（对应验证代理全灭，主审逐条复核）：
  - regex 捷径纳入追踪：`regex.zig:231-234`（`\d` 类捷径 append 进 `Parser.classes`，失败统一释放）；`succeeded = true` 移到最后一笔 fallible（`toOwnedSlice`，`:422-423`）之后，与注释自洽；
  - palette 截断复用 `notify.truncateCodepoint`（`palette/draw.zig:185`，inline import 无分层环）；
  - 应答链测试断言已咬合（见上）。

---

## 三、门禁与声明核对

README 自述四门与实测一致；「反向审计」声明（README:30-32）的枚举表在**单编辑器视角**下经存活代理复算成立（buffer.insert/deleteRange/replaceAll 调用点逐一对账，(d) 类无记账路径为空）——但见 §四-1：该视角本身不完备。

---

## 四、确认的发现（10 条，均主审亲验）

### P1（1 条）

**1. splitPane 共享 buffer + 按 Editor 分账的 undo 账本：跨窗格 Ctrl+Z 按过期 offset 回放，静默篡改文本** 

证据链（五环全闭合）：
- `editor_manager.zig:57` —— `e.* = Editor.init(alloc, buf)`：分屏副本与原编辑器**共享同一 `*Buffer`**（各自持有 cursor/viewport，buffer 指针相同）；
- `editor.zig:131` —— `undo_stack` 是 **Editor 字段**（per-Editor 账本）；
- `undo.zig:84-99` —— `applyUndoOne` 对 `self.buffer` 按记录的绝对 offset 执行 deleteRange/insert，纯机械不校验；
- `actions.zig:220-221` —— `.undo => a.workspace.editor.undo()`：只路由到**活动窗格**的编辑器；
- 全库 grep `undo_stack` 无任何跨编辑器同步/失效机制。

复现：buffer `hello` → 窗格 A 尾部输入 `X`（A 记录 insert@5）→ 窗格 B 头部输入 `Y`（`YhelloX`）→ 焦点回 A 按 Ctrl+Z → `deleteRange(5,6)` 删掉的是被 B 移位后的 `'o'` → `YhellX`。undo 置 dirty，Ctrl+S 落盘即持久化损坏。B 的正常编辑足以触发，无需任何异常路径。

**定性**：非本笔引入（历轮均存在），但本轮的反向审计声明恰好看不见它——枚举的单位是「编辑器 × 其调用点」，而正确单位是「**buffer × 持有它的所有编辑器**」：任何一处调用点变异 buffer，其余持有者的全部历史同时过期。r2 的 #3（reload 只清活动编辑器）与 #4（convertIndentation 同病）其实是同一根因的特例（§四-3）。

**修法方向（供参考）**：Buffer 已有 `edit_serial`（`buffer.zig:120` 每次变异递增）。让 Editor 记录 last_seen_serial（push 时与 undo/redo 结束时刷新），undo/redo 入口发现 serial 漂移即视为「别人动过共享 buffer」→ clearUndoRedo。一处守卫同时封死跨窗格编辑、reload 只清一侧、convertIndentation 只清一侧三条路径，比逐调用点枚举兄弟编辑器便宜且完备。

### P2（2 条）

**2. alignCursors 的 dupe 仍在变异之后——P1 修复在 OOM 路径上留有原始缺陷的活口** —— `multicursor.zig:438-439`

循环内顺序是 `buffer.insert`（`:438`，变异）→ `dupe`（`:439`，`try`，可 OOM）→ `pushUndo`（`:440`）。dupe 失败即携带已应用未记录的变异返回，Ctrl+Z 按过期 offset 回放——正是本笔要消灭的形态。README:26「multicursor reserveUndo 前移到 dupe 之前」字面为真（`:431` < `:439`）但原子性目标未达成：变异后的失败点从 push 挪到了 dupe 而已。对照已验收的 insertAt 四步序（linops：dupe→reserve→insert→push），修法是把 `:439` 的 dupe 提到 `:438` 之前。

**3. clearUndoRedo 只清活动编辑器——分屏共享 buffer 下整缓冲替换后兄弟栈全数过期** —— `actions.zig:695`、`editor_manager.zig:556`

reload/convertIndentation 对 `a.workspace.editor`（活动编辑器）清栈；若有分屏副本，副本的整本历史对替换后的新内容全部过期，副本内 Ctrl+Z 即 §四-1 的回放损坏。与 #1 同根因，修复可被 #1 的 serial 守卫一并覆盖；若不走守卫方案，这两处需要显式遍历「持有同 buffer 的全部槽」清栈。

### P3（7 条）

**4. reserveUndo 只预留 1 槽，却要覆盖最多 N 次 push；idx_count 是未完成态的铁证** —— `multicursor.zig:431` vs `undo.zig:27-29`

`reserveUndo()` = `ensureTotalCapacity(len+1)`——恰好一槽（函数注释自认「exactly one more」）。`:432-444` 循环最多 push N−1 条，第 2 条起 `append` 需自行扩容，OOM 时命中 `:440-443` 的 `catch { free; unreachable; }`——注释声称的容量论证（「reserve covers the pushes (max one per cursor)」，`:423-424`）为假：Debug/ReleaseSafe panic，出货 ReleaseFast 为 UB。≥2 个需垫空格的光标即可触发。`:427-430` 的 `idx_count` 计数后从未被读——**这正是「本想按 count 预留、改了一半」的化石**：要么给 reserveUndo 加 count 参数用 idx_count 预留，要么删掉 idx_count 并把 push 的 unreachable 换成可降级处理。

**5. move 同路径守卫是字节精确比较，Windows 大小写不敏感文件系统可绕过** —— `actions.zig:765`

`std.mem.eql(u8, picked, path)`：picked 与 path 仅大小写不同时守卫判「不同」→ 继续「存新路径 + `deleteFile` 旧路径」（`:795`）。NTFS 下 CreateFileW 按大小写无关打开**同一个文件**、目录项保留原大小写，随后 deleteFile 把唯一副本删掉——比 r2 原始缺陷更隐蔽（保存看似成功）。promptSaveAs 里手敲一个大小写不同的名字即达。修法：Windows 下用大小写无关比较（`std.ascii.eqlIgnoreCase` 起步）。

**6. close_other/keep_editor 的全脏提示可误报** —— `actions.zig:409, 436-438`

扫除循环跳过 `slot.buffer == keep_buf`（`:409`）；当「另一个槽」是分屏副本（同 buffer）时 closed_any=false 且 `slots.len > 1` 成立，`:437` 弹出「buffers with unsaved changes were kept open」——实际一个都没关、也没有任何脏缓冲，消息陈述的原因是假的。修法：提示条件改为「存在被跳过的脏槽」而非「!closed_any」。

**7. clearUndoRedo 不清 extra_cursors，违反自家陈旧性不变量** —— `undo.zig:55-60` vs `undo.zig:68-71`

undo/redo 入口都 `clearExtraCursors()`（注释：绝对 offset 被内容变更作废），但 clearUndoRedo 本身不清——reload/convertIndentation 之后 extra_cursors 带着旧 offset 存活，下一次多光标操作按陈旧位置落笔。调用面先例充分（`actions.zig:517/559`、`search.zig:276` 等 10+ 处），reload 两处补一行即可。同族：overlay.replaceAll 结束只重置主光标（`overlay.zig:365-368`），extra_cursors 同样存活。

**8. overlay.replaceAll 函数文档与实现相反** —— `overlay.zig:327-329` vs `:354-355`

函数头注释「each replacement is its own undo step (undo steps through them one by one)」，函数体 `:354-355`「One undo group for the whole batch: a single Ctrl+Z reverts」——文档是旧行为的化石，实现（整批一组）才是对的。改注释三行内闭环。

**9. clearUndoRedo 置于 replaceAll 之前，失败时白焚历史** —— `actions.zig:695-696`、`editor_manager.zig:556-557`

`buffer.replaceAll` 是「先分配后释放」的原子替换（`buffer.zig:121-127`，失败时缓冲区原样），而两个调用点都先清历史再 `catch {}`——OOM 时缓冲未变、历史已焚。把 clearUndoRedo 挪到 replaceAll 成功之后即闭环（顺序语义与 buffer.zig 注释的原子性论证对齐）。

**10. replaceAll 批内 `catch break` 半应用无回滚** —— `overlay.zig:362`

批循环中 insertText 失败即 break：已完成的部分替换留在「一个 undo 组」里且无失败提示。OOM 族小尾巴，与 #9 一并处理即可（至少 notify 一声「replace all 部分完成」）。

---

## 五、驳回记录（1 条）

**代理声称「README『死 import 复扫清除』完全未执行，产品码剩 9 处」——驳回。**

主审以「去注释/去字符串 + 词界计数」扫描器实测：**HEAD 与基线 b19b5da 的产品码死 import 均为 0**；孤儿模块检查的 5 个候选经 grep 逐一证伪（chrome/windows/editors/test_all 均有合法 import 点，含 comptime switch 与 pub re-export 形式）。`git diff b19b5da..HEAD` 中 import 行的唯一变更是一条**新增**（palette 的 truncateCodepoint inline import）——零删除属实，但**本就没有可删的东西**；历史轮次的 14/7/21 计数源自从未统一的口径（r2 报告自身已标注）。留下的真 nit：README 的「复扫清除」声明没有绑定口径与工具，建议把扫描器固化为 `tools/` 脚本并写入 check_claims，让这类声明可机械复核。

> 这条驳回正是「未验证发现不得直接进报告」的实证——若非限流迫使主审亲验，一份不实的 P3 就会进入整改清单并浪费一轮。

---

## 六、方法论沉淀（三轮迭代的结果）

1. **反向审计升级为矩阵枚举**：从「buffer.insert/deleteRange/replaceAll 的全部调用点」升级为「**每个 buffer × 持有它的全部编辑器**」——每处变异使所有持有者的 undo 账本同时过期。本轮 P1 就是旧枚举的结构性盲区。
2. **OOM 原子性的验证模板**：凡是声称「reserve 前移修复了半应用窗口」的修复，验证动作固定为三问——变异之后还有几个 `try`？reserve 的容量论证覆盖几次 push？有没有算完不用的计数变量（未完成态化石）？本轮 #2/#4 全部由此问出。
3. **README 声明绑定机械断言**：「死 import 清除」「reserveUndo 前移」这类声明应各自对应一个 tools/ 脚本或 grep 断言进 check_claims——本轮两条声明一条无法复核、一条字面为真而语义未达。
4. **限流下的验证纪律**：验证层不可用时，未验证发现只能以「待验」状态存在；主审亲验每条并保留驳回可能——本次 11 条亲验驳回 1 条，避免了向整改方转嫁不实工单。

---

## 七、处置建议（按优先级）

| 序 | 内容 | 对应 |
|---|---|---|
| 1 | **P1：共享 buffer 的 undo 分账**——推荐 Buffer.edit_serial 漂移守卫方案（一处收口三条路径），并在反向审计清单里把枚举单位改为 buffer × editors | §四-1/3 |
| 2 | alignCursors 收尾：dupe 提到 insert 之前；reserveUndo 按 idx_count 预留 N 槽（或删除 idx_count 并重审 unreachable 论证） | §四-2/4 |
| 3 | move 守卫改大小写无关；clearUndoRedo 补 clearExtraCursors 并后移到 replaceAll 成功后；replaceAll 批失败补通知 | §四-5/7/9/10 |
| 4 | close_other 提示条件改「存在被跳过脏槽」；overlay.replaceAll 函数头注释对齐整批一组语义；死 import 扫描器固化进 tools/ + check_claims | §四-6/8、§五 |

**流程评价**：五轮以来落地率最高、声明最诚实的一轮（门禁数字全对、测试真咬合、反向审计把方法写进了 README）。剩余问题收敛为两类：**修复的「最后一公里」（dupe 顺序、reserve 计数、idx_count 化石——都是离完成一步之遥的半成品）** 与 **视角盲区（buffer × editors 矩阵）**。后者只有一条 P1，且修复方向明确。

---

*审核全程只读；探针/扫描器留存于 `%TEMP%\fz_deadimports*.py`、`%TEMP%\fz_orphans.py`，仓库 `git status` 无新增改动。验证覆盖说明：对抗验证层因 API 限流由主审亲验替代，11 条原始发现中 10 确认 1 驳回，全部附当前 HEAD 行号证据。*
