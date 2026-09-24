# focusZ 修复验收报告（fixes-recheck 整改 6be6483 的全项验收）

验收对象：`docs/reviews/2026-09-24-fixes-recheck.md` 全部发现的修复提交 `6be6483`（86653ac → 2f38e97，26 文件 +214/−111）。

- **方法**：3 个并行验收代理（P1/P2 核心、P3 清单+测试+工具链+SCC、单笔 diff 回归猎手），全部只读；探针/扫描器/Tarjan 在临时目录，仓库零改动；门禁与测试计数由主审亲跑。
- **门禁实测（与 README 自述逐项一致）**：`zig build test` **85/85**；`zig build test-render` **123/123**；`zig build` exe 通过；`tools/check_claims.ps1` **39/39 PASS**（退出码 0）；`tools/check_layers.ps1` **PASS**。

---

## 一、验收总结论

**有条件通过。**

| 类别 | 结果 |
|---|---|
| P1×3 | **3/3 通过**（两项带探针/护栏实证） |
| P2×7 | **5 通过、1 带保留通过、1 退回**（`move_current_file` 的 mtime=null 位置放错：修复未生效 + 引入守卫致盲新回归） |
| P3「清单全项落地」 | **不实**——11 项中 4 项未落地或半落地（其中 2 项对应文件零改动），另 2 项打折 |
| 不变量 | check_claims 39/39 恢复（无实质放松）；SCC 修订**核心为真**（app 闭包无回指实测成立）但**定性失实**（overlay↔editor_manager 是行为互环，非「类型接线」） |
| 新引入问题 | **3 条 P2 + 约 10 条 P3**（两代理交叉印证） |

与上一轮相比的**实质进步**：流程教训被吸收——P1 修复全部带测试落地、门禁数字与实测完全吻合、README 首次没有虚报验证结果。剩余问题集中在：**P3 清单虚报**（4 项没做却说做了）、**1 处修复写错位置**、以及**未被清单覆盖的同族残留**（第四条 undo 路径、keep_editor 身份漂移）。

---

## 二、P1×3 —— 全部通过

| # | 项 | 结论 | 证据要点 |
|---|---|---|---|
| 1 | SaveConflictDialog 可应答 | ✅ 通过 | `mod.zig:34` activeWidget 补判定；overlay 双层防护（判定序 + 武装时强制 closeOverlay）；**画框与接键同源**（两侧都走 `activeDialog`，`app.zig:376-384` 优先级明确）；武装期事件全吞、编辑被阻断；护栏测试 `test_render.zig:2741-2756` 覆盖三态转换 |
| 2 | notify truncateCodepoint | ✅ 通过（探针实证） | 新算法查切点处字节回退；探针四类输入（纯 ASCII 200B/多字节整尾「已保存」/96 边界 straddle/非法输入）全部边界安全——上轮「已保存 9B 被切成 7B」场景修复；3 条单测字节级断言扎实（`notify.zig:252-271`） |
| 3 | 批量关闭只关干净缓冲 | ✅ 通过（有保留） | `actions.zig:395-440` 两命令均跳过 dirty，脏缓冲零静默销毁，与 quit 政策一致。保留：①全脏时无任何 UI 反馈（易被读作命令失效）；②循环身份漂移见 §五-2 |

## 三、P2×7 —— 5 过 1 保留 1 退回

| # | 项 | 结论 |
|---|---|---|
| 4 | 冲突槽记录 + saveFileImpl(idx,mode) | ✅ 通过（有保留）——全部调用点/参数组合核对正确、上轮乒乓场景修复、槽字段全走目标槽。保留：`slots.items[idx]` 无越界护栏（依赖「模态期槽不可缩」隐式不变量）；多冲突同时武装 last-wins |
| 5 | regex 命中即清 last_exhausted | ✅ 通过——入口+命中双清（`regex.zig:69/79`），上轮 `.*y` 误报机理消除，保守方向保留 |
| 7 | reserveUndo 原子性 | ✅ 通过（三路径）——reserve 失败无变异无记录；push 内 `catch unreachable` 有容量论证支撑；undo 语义不变。**但覆盖面言过其实**：第四条路径 `insertAt` 未改造（§五-3） |
| 8 | check_claims 同步 | ✅ 通过——39/39 实跑；七断言为路径平移无实质放松（A1b 由单文件==2 改两文件和==2，迁移所致轻微放松，记录在案） |
| 9 | save_as/move 置 mtime=null | ⚠️ **半退回**——save_as 半正确（`:689` 前置）；**move 半不通过**：`actions.zig:749` 的 null 放在保存**成功之后**——(a) 保存时槽上仍是旧文件 mtime，声称消除的误报依旧发生；(b) 新回归：`:749` 把 `:838` 刚记录的**正确基线踩成 null**，move 到下次保存之间外部改动被 Ctrl+S 静默覆盖。修法：置 null 移到换 path 时、删 `:749` |
| 10 | Cancel 首位 | ✅ 通过——Enter 反射命中安全项；Overwrite 三通道可达（answerForKey 扫全表/Tab/鼠标） |

## 四、P3「清单全项落地」—— 不实（4 项未做/半做 + 2 项打折）

| 项 | 结论 |
|---|---|
| paint 悬空/死 import 删除 | ✅（悬空两条已删，正主在 palette 侧完好） |
| 死 import 重扫「21 处」 | ⚠️ 打折——21 是删除计数而非清零结果，自扫描器实数**仍剩 14 处**（产品码 11 + 测试 3；paint.zig 19→1） |
| main 清理 defer 前移 | ✅——失败/成功两路径均审：defer 不解引用失败路径悬垂指针，OOM 窗口封死，LIFO 顺序不变 |
| splitPane/reload 传递 encoding | ❌ 半——splitPane ✅（`editor_manager.zig:78`）；**reload ✗**（`actions.zig:655-669` 仍用无探测的 loadFile，slot.encoding 从不刷新） |
| **palette 标签 >512 截断回退** | ❌ **未做**——`palette/draw.zig:174-176` 原样（`catch continue` 整行丢文字），本 range 该文件**零改动** |
| render shutdown 释放 present_pixels | ✅——释放/幂等/与扩容互斥全符 |
| **无配置时也重置值型设置** | ❌ **未做**——`config.zig:399` `if (!loaded_any) return;` 仍在重置块之前，本 range 该文件零改动 |
| overlay 外部点击补 invalidate | ✅——全部关闭路径覆盖（handleKey 尾部无条件 invalidate 兜底） |
| regex Class 错误路径 errdefer | ❌ 半——errdefer 只覆盖「报错时在栈上的那个 Class」；探针实测 `[a](`、`[a]b)`、`\d(` 等**含前置类的语法错误照漏**（`\d` 捷径连 errdefer 都没有） |
| 滚动条第三处 totalVisualRows | ✅——与其余四处同构 |
| 测试名/注释腐化四处 | ⚠️ 4/5——**dialog.zig:7-9 按钮序注释仍与事实相反**（该文件零改动） |

**新增测试质量**：truncateCodepoint 三单测通过（覆盖三态、字节级断言）；save_conflict「门测试」通过但**只测了门没测链**——无 mtime 冲突伪造、无 Overwrite 落槽断言，P2#4 整条应答链零覆盖（README「门测试」措辞诚实，但「全部带测试落地」对 P2#4 言过其实）。计数 85/85、123/123 实跑吻合（+3 notify、+1 门测试）。

## 五、本轮新发现（两代理以上交叉印证的在前）

**P2（3 条）**

1. **`move_current_file` 守卫致盲**（`actions.zig:749`）——见 §三-9，退回项。
2. **`keep_editor`/`close_other` 会关掉用户当前缓冲**（`actions.zig:399-416`）——推演 [A,B,C] 全干净 active=A：closeBuffer 后 active 钳位漂移，第二轮把 A 当「非保留槽」关掉，终态 [B]。≥3 槽即触发、常见场景；只关 clean 故无数据损失，但保留错对象。修法：循环前按身份（buffer 指针）记录原 active，结束重定位。旧代码同病，但本笔重写该循环并声称修复语义。
3. **`insertAt` 是第四条「先变异后记账」路径**（`editor/linops.zig:68-73`）——P2-7 未覆盖；调用面：Ctrl+D 复制行、行上下移（down 分支调两次）、缩进、注释切换、大小写变换、autoindent。OOM 时「已变异无记录」，undo 按过期 offset 回放。

**P3（摘要）**

- OOM 泄漏两处：`multicursor.zig:123` record_text 缺 errdefer（edit.zig 加了）、`edit.zig:60` exact 在 reserve 失败时泄漏；
- `insertText` 在 insert 前 clearRedo——OOM 时白丢 redo 历史（另两路径顺序正确，不一致）；
- `notifySaveFailure`（`editor_manager.zig:855-859`）仍取 active 槽路径——后台冲突槽 Overwrite 失败时报错文件名错位（参数化引入的失配）；
- SCC 修订定性失实：`editor_manager.zig:830 → closeOverlay` 与 `overlay.zig:18/23/96/197 → afterEdit/openFile/clipboardReadText` 是**双向真调用的行为互环**，README「环为类型接线非行为耦合」在该环上与事实相反（另 4 环确为类型/兄弟接线；「app 闭包无回指」核心不变量实测成立）；
- 全脏时批量关闭零 UI 反馈；`close_all` 注释与行为不符；notify doc 笔误；check_claims A1b 求和式轻微放松。

---

## 六、处置建议（按优先级）

1. **退回重修** `actions.zig:749`（move 的 mtime=null 移到换 path 时）——一行移动，消掉「守卫致盲」新回归。
2. **补 3 条 P2**：keep/close_other 身份锚定；insertAt 纳入 reserveUndo 改造；save_conflict 应答链测试（伪造 mtime 冲突 → Overwrite → 断言落槽）。
3. **兑现或撤回 P3 声明**：palette 截断回退、无配置重置两项要么落地要么从 README 删除；reload encoding、regex Class errdefer、dialog.zig 注释三个半项补完；死 import 清零（剩 14）。
4. SCC 修订文字更正：把 overlay↔editor_manager 如实标注为行为环并列入待断边清单（`closeOverlay` 可经 app 状态根走，与 invalidate 同款手法）。

**流程评价**：本轮相比前两轮有实质进步——P1 修复全部带测试、门禁数字首次与实测完全吻合、无虚报验证。剩余问题的性质从「新代码写错」转为「清单管理失真」（声称做了但没做）——建议给 P3 清单也建立「每项一个测试/一个 grep 证据」的验收习惯，与 check_claims 的断言哲学一致。

---

*验收全程只读；探针留存于 `%TEMP%\fzprobe-trunc`、`/tmp/fzprobe2`、`/tmp/fzcache` 等，仓库 `git status` 无新增改动。*
