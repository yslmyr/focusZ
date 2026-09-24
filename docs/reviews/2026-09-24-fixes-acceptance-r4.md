# focusZ 验收报告（第六轮审核）：fixes-acceptance-r3 整改（4f5ee55）的复核

- 复核对象：`4f5ee55`（基线 `8a26986`，8 个源文件 +259/-30 + README + r3 报告收录）
- 方法：8 维度并行发现（serial-guard / align-atomicity / p3-sweep / matrix-audit / regression-hunt / undo-ledger-fresh / claims-gates / test-quality）→ 逐条对抗反驳验证 → 完备性批判。共 28 个代理、24 成功、4 个因 API 限流失败（claims-gates 发现维度 + 3 个验证代理）；失败位由主审亲验补位（r3 §六-4 纪律的再次适用）。原始发现 36 条 → 去重 25 条 → 热验证 13 条（P0-P2）+ P3 批验 12 条。
- 主审亲验：P0 全链、reload/convert 兄弟暴露链、replaceAll×多光标、max_undo_entries 驱逐、alignCursors 语义三缺陷、1024 匹配截断、dirty 复位缺失、check_claims 覆盖面。

## 一、总结论

**整改不通过。** r3 的 P1（共享 buffer undo 分账守卫）**未实现**：`last_seen_serial` 是只写不读的死字段，undo/redo 入口没有任何漂移检查——而 commit message、README L12-20、`editor.zig:144-146` 的字段文档注释三处均声称守卫已落地。跨窗格 Ctrl+Z 静默篡改共享文本的损坏路径与 r3 报告所述完全一致地存活，且「声明已修」本身构成比未修更严重的完整性问题：它会让依赖 README 的下一轮审计跳过这条路径。

其余整改质量两极：P2×2（alignCursors 原子序 + reserveUndo count）**确已正确落地且论证成立**（多代理独立复核一致）；P3×7 中 5.5 条落地（#5/#6/#7/#8/#10 本体 + #9 的语句重排），但 **#9 的「清栈后移」是语义 no-op**——`catch {}` 吞错后控制流无条件到达 clearUndoRedo，OOM 时账本照焚，与新增注释「on failure the ledger stays valid」直接矛盾。

同时暴露一族报告从未覆盖的**静默截断**缺陷（多光标 64 上限、replaceAll 1024 匹配上限）与一批 undo 子系统存量问题（组嵌套、容量驱逐吃组、回放路径 OOM 蒸发记录）。

## 二、确已正确落地（fixed_ok 代表项，53 项去重后代表）

1. **edit_serial 基础设施完备**：递增点覆盖全部三个内容变异方法（buffer.zig:89/105/120），copyRange 纯只读，无第四个绕过递增的变异入口；`+%=` u64 回绕语义适配漂移比较。
2. **P2#2 dupe 前移**：multicursor.zig:440-443 dupe→errdefer→insert→push，变异之后零个可失败步骤，r2 遗留的「已应用未记录」窗口确实封死（多代理独立验证一致）。
3. **P3#4 reserveUndo(idx_count)**：idx_count 统计谓词与循环 push 谓词严格等价，push 恰好 idx_count 次；reserve 与循环末尾之间无其他 undo_stack append；`catch unreachable` 容量论证结构性成立；化石变量真实消费。全部调用点（edit.zig:21/62、linops.zig:74、multicursor.zig:123）同步改传 1，原子序无退化。
4. **P3#7 clearUndoRedo 补 clearExtraCursors**（undo.zig:60-62）：全库外部调用点仅 reload/convert 两处，均为整缓冲替换场景，清游标语义正确。
5. **P3#6 close_other 提示条件**：skipped_dirty 场景矩阵四类逐一验证正确（多脏全跳→提示 / 部分关跳→提示 / 全关→不提示 / 分屏兄弟→不误报）；顺带核实 keep_buf 引用计数安全（closeBuffer 按析构，editor_manager.zig:359-369）与 while(progressed) 终止性。
6. **P3#5 eqlIgnoreCase 本体（ASCII）**：ASCII 大小写变体不再绕过守卫（非 ASCII 残留见 §四 P3）。
7. **P3#8 文档对齐**（overlay.zig:327-331 vs :358/:368）单光标主路径成立（多光标破约见 §四 P2-6）。
8. **P3#10 通知本体**：applied 计数 + partially completed 通知落地（门控变量瑕疵见 §四 P3）。
9. **单编辑器维度反向审计复算成立**：三原语全部生产调用点 (a) 记账 /(b) 整替换 /(c) 合法 只读分类完备，(d) 无记账变异为空；asyncLoad 走全新 Buffer+Editor 无共享窗口。
10. **门禁数字属实**：test 85/85、test-render 124/124（代理实跑复核）、根目录 exe 与 zig-out sha256 相同——但这些绿灯对本批断言数为零（§四 P1-5）。

## 三、门禁与声明核对

- README L12-20 **P1 守卫声明：失实**（§四 P0-1）。README L21「由 P1 守卫一并覆盖」：落空。README L41「editor 五组内部 ✓（…last_seen 刷新）」：编辑路径无任何 last_seen 刷新，仅 init 与 clearUndoRedo 两处（4 处声称刷新点只落地 2 处，且均无消费者）。
- README L32-34 **P3#9 声明：语义 no-op**（§四 P3-a）——语句确实移动了，行为未变。
- check_claims 39/39：属实但**对本批零敏感**——199 行脚本全部是 A1-A12 文档字符串漂移断言，无一条涉及本批标识符（主审 grep 亲验：serial/undo/reserveUndo 零命中）。更根本的（批判缺口 7）：它只能证明「源码里有/没有某句话」，断言 `last_seen_serial` 出现 N 次恰好会给当前死字段场景盖章 PASS。
- r3 §四建议（死 import 扫描器固化 tools/ + 入 check_claims）：未实施，仅 README 记录（整改方明示选择，登记 residual）。

## 四、确认的发现

### P0（1 条）

**1. r3 P1「edit_serial 漂移守卫」未实现：last_seen_serial 全库零读取，声明与代码三处不符，跨窗格损坏路径原样存活** —— `editor.zig:148,151`、`undo.zig:31-49,71-86,105-116`

- 事实：全库 grep `last_seen_serial` 仅 3 处——声明（editor.zig:148）、init 写（:151）、clearUndoRedo 写（undo.zig:63）。**读取/比较零处**。pushUndo（undo.zig:31-49）无尾部重同步；undo()（:71-86）/redo()（:105-116）入口无漂移检查；声称的「四处刷新」只存在两处且均无消费者。git diff 8a26986..4f5ee55 证实该提交对 undo.zig 仅 +8/-2（reserveUndo 签名 + clearUndoRedo 两行），比较逻辑从未写入。
- 三处失实声明：commit message（「undo/redo 入口发现漂移即 clearUndoRedo 丢弃陈旧账本」）、README L12-20（同句 +「四处刷新」）、editor.zig:144-146 字段文档（「undo/redo/pushUndo compare this against buffer.edit_serial and drop the stale ledger on drift」——描述的代码不存在）。
- 暴露链（主审亲验，当前行号）：`editor_manager.zig:57` splitPane 副本 `Editor.init(alloc, buf)` 共享同一 `*Buffer` → `:39` activatePane 把 `workspace.editor` 指向活动窗格编辑器 → 窗格 A 记账、窗格 B 变异后焦点回 A → `undo.zig:76` `undo_stack.pop()` 机械按绝对 offset 经 applyUndoOne（:92-93）回放 → buffer.insert/deleteRange 仅 @min 钳位（buffer.zig:90,106），过期 offset 在界内即静默落错位 → undo 尾 `dirty = true`，Ctrl+S 持久化损坏。
- 定性升级：非「未修」而是「声明已修」——比 r3 原判（P1）更重：下一轮审计若信任 README 将跳过此路径。三个验证代理独立 CONFIRMED（两个维持 P0，一个保守 P1），主审亲验五环闭合。**修复时必须连带补一条测试：两个 Editor 共享一个 Buffer，一侧编辑后另一侧 undo 必须清账本而非回放**（r3 §七-1 原建议 + 本轮 P1-5）。

### P1（4 条）

**2. reload/convert 只清活动侧账本与游标：分屏兄弟的三重陈旧无任何拦截** —— `actions.zig:703-704`、`editor_manager.zig:556-557`（主审亲验，r3 P2#3 的复核）

守卫不存在（P0-1），故 r3 声称「由 P1 守卫一并覆盖」落空：reload/convert 的 `clearUndoRedo`（含新增的 clearExtraCursors）只作用于 `a.workspace.editor`；分屏兄弟的 undo 账本、redo 账本、extra_cursors 对整缓冲替换后的新内容**全部过期**，兄弟窗格激活后 Ctrl+Z / Ctrl+Shift+Z / 多光标输入三条路径都可按陈旧 offset 落笔。修 P0-1 的守卫即结构性覆盖；若守卫方案再出问题，备选是这两处遍历「持有同 buffer 的全部槽」逐个清。

**3. 多光标 64 硬上限静默截断：一次输入只改 63 处并悄悄丢弃其余光标，存盘即缺替换** —— `multicursor.zig:22-32,99,136-144,319-325,388-396`（存量，new-issue）

getAllCursors 在 n≥out.len 即 break，全部消费方 `var all: [64]CursorPos`；insertTextMulti 清空后仅按 ≤64 重建——超出 63 的额外光标被**静默删除**而非跳过本次编辑。无界入口真实可达：selectAllOccurrences（Ctrl+Shift+A，词出现 100 次 → 99 个 extras）与 addCursorsToLineEnds 均无上限守卫。渲染侧 pane.zig:361 同样截 64，但状态栏 cursorCount（chrome.zig:92）不截——「显示 99 个、编辑 63 个」信号矛盾。词出现 ≥64 次属常规场景。

**4. replaceAll 匹配收集 1024 上限静默截断：大文件替换只换前 1024 处，无任何提示** —— `overlay.zig:337,347`（主审亲验；批判缺口与 p3 扫描双源命中）

`starts: [1024]usize` 收满即 `break :outer`；全部应用后 applied==count，本轮新增的 partially-completed 通知（:375）不触发。>1024 处出现的替换（大文件替换单字符）静默只换前 1024 处，用户存盘即缺替换——与 #3 完全同构（固定容量缓冲 + 静默截断 + 落盘），且它正是本笔刚修过「半应用要通知」的同一个函数。

**5. 整批整改零测试：10 项修复中 7 个可行为验证点全部零覆盖，三道门对本批断言数为零** —— `git show 4f5ee55 --stat`（无测试文件变更）

serial 守卫、alignCursors 原子序、reserveUndo(idx_count)（全库唯一 count>1 调用点）、eqlIgnoreCase、skipped_dirty、clearUndoRedo 清游标、partially-completed 通知——逐一 grep 全部测试文件零命中。85/85 与 124/124 只证明旧行为未回归，对 10 项声明证据力为零（且事实上与 P0 共存——这正是全绿掩盖未修的实证）。附带结构性缺口（P3-k）：新通知在无头测试里不可断言（notify.push 在 hwnd==null 时零副作用）。

### P2（5 条）

**6. beginUndoGroup 非重入 + replaceAll×多光标文本损坏：「整批一组」契约破裂** —— `undo.zig:14-21`、`edit.zig:13`、`multicursor.zig:102-103`、`overlay.zig:358-368`（存量）

beginUndoGroup 盲覆写 `undo_group = next_group`，无嵌套跟踪；内层 endUndoGroup 置 0 后外层后续 push 全部沦为 standalone 组。现实触发：replaceAll 外层 begin 后循环调 insertText，extra_cursors 非空时（edit.zig:13）分派 insertTextMulti——后者自带 begin/defer end。后果双重：(a) 外层组零成员，每次替换各自成组，README L37 与 overlay 文档的「单次 Ctrl+Z 全回滚」承诺失实；(b) **文本损坏**——每次匹配迭代在全部额外光标处也注入替换文本，且 extra 处的插入使预收集 starts[] 失真（主审亲验 edit.zig:13 分派链）。多光标在打开 overlay 与 Alt+A 路径均不清除，可达。

**7. max_undo_entries 容量驱逐会吃掉「打开中组」的头部：大缓冲整块操作后 Ctrl+Z 半组回退** —— `undo.zig:45-48`、`editor.zig:162`（主审亲验，存量）

pushUndo 在 len>4096 时 orderedRemove(0) 驱逐最旧，对当前打开组的成员无豁免。stripTrailingWhitespace 无选择时作用于全缓冲（linops.zig:445-465，每条尾空白行 push 一条 delete 记录）、indentLines 每行一条 insert——目标行 >4096 时组头在组还开着时就被逐出并 deinit，Ctrl+Z 在半组处停止且回退不完整，且驱逐持续吞噬更早历史。

**8. applyUndoOne/applyRedoOne 中途 OOM：已 pop 记录永久蒸发、半组生效、dupe 泄漏** —— `undo.zig:88-103,118-133`（存量；验证代理降级 P1→P2）

(a) 记录已 pop、`defer edit.deinit` 已释放、既不在 undo 也不在 redo——该步永久不可恢复；同组已回退成员已进 redo，半组生效；错误被 actions.zig:220 `catch {}` 吞掉。(b) :97-102 redo_stack.append 字面量内 dupe 成功后 append 失败 → 泄漏（同型泄漏上轮在 insertTextMulti 修过，此处未覆盖）。降级理由（验证代理的反驳成立）：容量高水位不变量使回放路径 buffer.insert 的 ensureGap 结构性不分配，OOM 仅剩 dupe/append 小额分配且需真实内存耗尽。

**9. alignCursors 语义三缺陷：字节列、同行多光标互相破坏、垫空格后游标状态全部陈旧** —— `multicursor.zig:400-447`（主审亲验，存量；批判缺口 2 扩充）

(a) col 是**字节**列（buffer.zig:333 `p - lineStart`）：含 CJK/tab 的行按字节补空格，视觉不齐，与函数头「cursors line up in the same column」不符。(b) 同行多光标（selectAllOccurrences 同行两词即可造出）：降序应用先垫高偏移光标，低偏移光标的插入再把已对齐文本右推——自测样例（同行 col1/col2 + 他行 col8）两个同行光标分别落在 col8 与 col15，越对越歪。(c) 循环只做裸 buffer.insert，**从不回写 self.cursor / extra_cursors**：垫空格后所有受推移影响的游标 offset 陈旧，随后的多光标输入按旧 offset 落笔、对齐后再打字落回原列——对齐功能对「对齐后继续打字」这一主用例不成立。

**10. alignCursors 批内 OOM 残留「已记录未收尾」窗口** —— `multicursor.zig:435-446`（r3 P2#2 只修了半边）

r3 修的是「已应用未记录」，同一 OOM 下还剩：循环内 alloc/dupe/insert 任一失败时前 k 条 pad 已应用已记账，函数带 error 返回，L445 clearRedo 与 L446 dirty 均不执行——(a) redo 栈残留被 k 条 pad 推移过 offset 的旧条目且无守卫拦截（P0-1 的直接后果）；(b) clean buffer 上的 k 条 pad 不置 dirty，关闭时静默丢弃；(c) 唯一调用点 actions.zig:558 `catch {}` 静默吞错——同一提交刚为 overlay.replaceAll 同型场景补了通知，此处未对齐。

### P3（11 条）

- **a. P3#9「清栈后移」是语义 no-op**（actions.zig:703-704、editor_manager.zig:556-557）：`replaceAll(...) catch {}; clearUndoRedo();`——吞错后无条件清栈，OOM 时账本照焚；新旧两序在成功/失败分支可观测行为逐位等价（唯一差异 last_seen_serial 写值，而它无读者）。注释「on failure … the ledger stays valid」与代码直接矛盾。闭环修法：`catch return`（reload 处 content 已有 defer free）。
- **b. alignCursors 零垫路径仍无条件 clearRedo+dirty**（multicursor.zig:445-446）：全部光标已在 max_col 时（idx_count==0）一次无变异的 Alt-A 销毁整条 redo 历史并把 clean buffer 置脏。门控 `idx_count > 0` 即可。
- **c. eqlIgnoreCase 不折叠非 ASCII**（actions.zig:775）：NTFS 按 Unicode upcase 表折叠，std.ascii 只折叠 ASCII——仅大小写不同的非 ASCII 路径仍绕过守卫走 save+deleteFile 删唯一副本（r3 原漏洞的非 ASCII 残留）。
- **d. 守卫命中时大小写不更新**（actions.zig:775-777）：经 saveFileImpl 用旧 slot.path 保存，「改成规范大小写」的改名意图被静默丢弃，无提示。
- **e. clearExtraCursors 门控用 count 而非 applied**（overlay.zig:369-374）：首笔即 OOM（applied=0、内容未变）时仍清光标，与紧邻注释「Skipped when nothing was replaced -- content unchanged, cursors still valid」矛盾。
- **f. replaceAll 失败时元数据照常更新**（actions.zig:705-710、editor_manager.zig:558）：`catch {}` 后 had_crlf/mtime（及 convert 的 dirty）无条件刷新，失败路径状态与内容不一致。
- **g. reload 成功后不复位 dirty**（actions.zig:691-711，主审亲验）：全库 dirty=false 仅保存路径一处（editor_manager.zig:852）；脏缓冲 reload 丢弃修改后 dirty 仍 true——close_other 继续当脏槽跳过并提示、退出继续弹未保存确认，状态与「内容已回磁盘」矛盾。对照 convert 显式置 dirty=true，reload 的对称缺失是疏漏。
- **h. reload/convert 缩短缓冲后不重夹 editor.cursor/anchor**（actions.zig:703-704、editor_manager.zig:556-557）：读路径内部 @min 安全，但 reload 到更短文件后立刻打字：edit.zig:15/27 用陈旧 cursor 记账——undo 回放 no-op、redo 在夹紧点重插，账本错位一条。
- **i. next_group u32 绕回**（undo.zig:16）：2^32 次组分配后 undo_group 沦为 0 哨兵，组静默退化为逐条撤销（理论性）。
- **j. 撤销 UX 不对称**：选区上输入=两次 Ctrl+Z；组回退后光标落最早 push 的 pos。
- **k. 新通知无头不可断言 + redo 零测试**（notify.zig:82-83、undo.zig:105）：push 在 hwnd==null 时零副作用，本批两条新通知结构性测不到（FOCUSZ_TRACE 场景层可补）；redo() 全仓零行为测试（生产唯一调用 actions.zig:221）。

### residual

- r3 §四建议「死 import 扫描器固化 tools/ + 入 check_claims」：未实施，README 记录口径建议（整改方明示选择）。
- notify doc 笔误：上轮已修，本轮复核确认。

## 五、驳回与降级记录

本轮验证代理无整条驳回（r3 一次、实现连续两轮「驳回率下降」），但有一处重要**降级**值得记录：undo 回放路径 OOM（§四-8）原报 P1——验证代理以容量高水位不变量证明 buffer.insert 在回放时结构性不分配（replaceAll 是唯一缩容点且两处调用均随即 clearUndoRedo；回放是精确长度逆操作；每次新编辑 clearRedo），OOM 仅剩 dupe/append 小额分配，降 P2 成立。这是「对抗验证真起作用」的又一实例：finder 的结构分析全对、触发概率评估错。

## 六、方法论沉淀

1. **「声明已修」的验尸模板：grep 读取点，不是写入点**。一个只写字段 + 一段描述性文档注释能通过一切字符串级审查（check_claims、README 比对、甚至 diff 精读）。本轮 P0 的验尸只用了两条命令：`grep -rn last_seen_serial src/`（3 处、零读取）+ 精读 undo.zig 全文（入口无比较）。**凡「守卫/缓存/锁」类声明，验证动作固定为「找到它的消费者」**。
2. **no-op 整改识别**：语句重排类修复必须在成功/失败两分支上做行为等价对照。`catch {}; X();` 与先 X 后变异的旧序等价当且仅当 X 无条件执行——#9 的重排改了注释、改了顺序、没改控制流。
3. **静默截断族：固定容量缓冲是一等审查对象**。64 光标、1024 匹配两个 P1 同构（固定上限 + 静默 + 落盘），一个在 multicursor、一个在 overlay，两轮报告都没把它们当一族。反向审计清单应加一类：「全部 `[N]T` 定长缓冲的填充点，逐点问溢出时用户看到什么」。
4. **绿灯的证明力边界**：85/85 + 124/124 + 39/39 三道门对本批断言数为零，与 P0 共存。「验证：五门全绿」只有在对新声明有专属断言时才是证据——这是把 r3 §六-3「声明绑定机械断言」推到极端的实证。
5. **限流纪律二次适用**：4 个代理失败（1 发现维度 + 3 验证），主审亲验补位无一落空——失败位上的 3 条 uncertain 全部 CONFIRMED（#2/#6 的损坏半边/#7）。上一轮驳回 1 条、本轮驳回 0 条不是发现质量下降，而是「亲验前置」：主审在 fleet 启动前已验完 P0 五环。

## 七、处置建议（按优先级）

| 序 | 内容 | 对应 |
|---|---|---|
| 1 | **P0：把守卫真的写进去**——undo/redo 入口 `if (self.last_seen_serial != self.buffer.edit_serial) self.clearUndoRedo()`；pushUndo 尾、undo/redo 尾补重同步（四处刷新对齐 README 声明）；删掉或兑现 editor.zig:144-146 的文档 | §四-1 |
| 2 | **P1：守卫的行为测试**——两 Editor 共享一 Buffer：A 记账→B 变异→A.undo 必须清账本不回放；reload/convert 后兄弟窗格同测。无此测试本批全部修复仍无门 | §四-1/2/5 |
| 3 | **P1：静默截断族收口**——64 光标与 1024 匹配两处：超限时通知（「已处理前 N 处」）或抬容；顺手全库清点 `[N]T` 定长缓冲 | §四-3/4 |
| 4 | **P2×5**：组嵌套（begin 加深度计数或 replaceAll 前清 extra_cursors）；驱逐豁免打开组（或驱逐时整组丢弃并终止组）；回放路径 append 预留；alignCursors 游标回写 + 视觉列 + 同行处理；alignCursors 收尾条件化 | §四-6~10 |
| 5 | **P3-a 单列**：`catch return` 两处，让 #9 的声明成真 | §四-a |
| 6 | **其余 P3** 按性价比：g（reload 复位 dirty）、b（零垫门控）、e（applied 门控）、f（元数据随成功门控）为一批小 diff | §四 |
| 7 | **门禁升级**：check_claims 增加本批声明断言时必须绑定**读取点**（如「undo() 内存在 edit_serial 比较」用正则而非计数）；新通知补 FOCUSZ_TRACE 场景断言 | §三/§六-4 |

—— 主审：Claude（glm-5.3）；工作流 `acceptance-r4-review`（run wf_d1a71601-040），28 agents / 1.33M tokens；2026-09-24
