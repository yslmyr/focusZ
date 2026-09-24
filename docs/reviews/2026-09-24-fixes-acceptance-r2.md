# focusZ 审核报告（第三轮）：fixes-acceptance 整改（ea8853b + b19b5da）的复核

审核对象：`docs/reviews/2026-09-24-fixes-acceptance.md` 全部发现的修复（`2f38e97..b19b5da`，两笔提交，17 文件 +343/−37）。

- **方法**：5 维度并行复核（退回项+P2×3 / P3 兑现 / 行为环断开 / 测试质量 / 回归猎杀）→ 15 条发现逐条对抗验证（0 驳回 0 存疑）→ 完备性批判。探针/Tarjan/扫描器在临时目录，仓库零改动；门禁由主审亲跑。
- **门禁实测（与 README 逐项一致）**：`zig build test` **85/85**、`test-render` **124/124**、exe 通过、`check_claims` **39/39 PASS**、`check_layers` **PASS**（批判员代验：57 文件无违例）。

---

## 一、总结论

**有条件通过。上轮全部「退回/新增 P2」均已正确修复（多项带反例复演与探针实证），行为环真断开；但 P3 兑现清单有三处打折，且本轮发现 1 条历轮都漏掉的 P1 新问题（alignCursors 无记账变异）。**

| 类别 | 结果 |
|---|---|
| 退回项（move mtime） | ✅ **重修正确**——三条路径推演全过，冲突对 move 结构性不可能 |
| 验收新 P2×3 | ✅ **3/3 落地**——身份锚定反例复演通过（[A,B,C]→[A]）、insertAt 原子化 8 调用点全过、应答链测试存在 |
| P3 兑现清单 | ⚠️ 多数落地，**4 项打折**：palette 截断复制了旧 bug 变体、regex `\d` 捷径未追踪、死 import 仅删 2/14、multicursor errdefer 缺 |
| 行为环断开 | ✅ **真断开**——自跑 Tarjan：SCC 5→4，editor_manager↔overlay 环消失，app 闭包不变量保持，app.zig 未变胖，无回调注入（fail-fast 接线） |
| 测试质量 | ⚠️ 应答链测试的**核心断言空转**（注入历史 bug 后测试仍全绿），承诺的第三条断言不存在 |
| 新发现 | **1 P1 + 3 P3 新问题**（alignCursors / move 同路径删文件 / reload 不清 undo 栈 / 应答链分支缺口） |

---

## 二、确已正确落地（47 项核实的代表）

- **move mtime 重修**（`actions.zig:743-787`）：null 在换 path 时前置；成功路径新基线完整保留；失败回滚 path+mtime 双恢复、picked 由 defer 释放；「对照旧基线误报」与「踩掉新基线」两缺陷彻底消除；冲突武装对 move 结构性不可能（null 短路 + OFN 把关 + 模态独占）。
- **身份锚定**（`actions.zig:395-431`）：按 `*Buffer` 指针锚定对索引漂移免疫——[A,B,C] 全干净 active=A 终态 [A] 且指回 A；分屏共享 buffer 的重复槽一并跳过；dirty 交互与数据保护一致。
- **insertAt 原子化**（`linops.zig:71-79`）：dupe→reserve→insert→push，OOM 各点无泄漏无半应用；8 个调用面成功路径逐项等价。
- **insertText clearRedo 移序 / deleteRange exact 泄漏**：均正确（insert 成功到 push 之间无失败点；reserve 前移根除 exact 泄漏）。
- **P3 兑现**：reload 经 `loadFileEnc` 记录 encoding（补齐唯一缺口）；config 值型重置提前到闸门前（无配置回落默认、全局<项目合并不变、与 App 默认零漂移）；dialog 注释对齐事实；notifySaveFailure 报冲突槽文件名（取槽时机与落盘槽同索引）；A1b 严格化（chrome==2 且 root strays==0）。
- **行为环断开**（b19b5da）：`closeOverlay` 2 行纯状态重置入 app.zig + overlay 侧 comptime re-export（调用面零改动）；`clipboardReadText` 改走 file_io（同一函数零行为差）；openFile 死 import 删除；afterEdit 保留为合法单向边。Tarjan 复验：**SCC>1 从 5 → 4**，editor_manager↔overlay 消失，其余 4 环均为已声明的类型接线；app 闭包 35 文件无回指。手法与验收处方逐字吻合（「与 invalidate 同款」）。

## 三、确认的发现（15 条，全部经对抗验证）

### P1（1 条）

**1. `alignCursors` 是第五条「无记账变异」路径** —— `src/editor/multicursor.zig:426`
Alt+A 对齐光标时直接 `buffer.insert(...)` 垫空格：无 reserveUndo、无 pushUndo、不 clearRedo（`:428` 只置 dirty）。对齐后 Ctrl+Z/Ctrl+Y 按过期 offset 回放——**静默篡改文本且 undo 置 dirty 可被 Ctrl+S 落盘**。验证员逐一排除反证（Edit 结构无校验、回放纯机械、buffer 只夹紧不报错、无快照、undo 清 extra_cursors 也挡不住）。历轮「第三/四条路径全覆盖」的完备性声明均未审计到它——与 #3（reload 不清栈）同属一类，说明「写入路径清单」应该改为从 `buffer.insert/deleteRange/replaceAll` 的**全部调用点**反向审计。

### P2（3 条）

**2. regex Class 泄漏修复不完整：`\d/\D/\w/\W/\s/\S` 捷径分支未被追踪** —— `src/regex.zig:230`
`Parser.classes` 只追踪 parseClass 侧；parseAtom 的字符类捷径仍不进集合，失败释放遍历不到。**探针实测**：`\d(`、`\d\d(`、`\w(`、`\s(`、`\D\W(` 全部泄漏（栈帧直指 :230）；`[\d](` 与 6 个合法模式全干净。可达：Alt+R regex 模式下逐键重编译，DebugAllocator 会话内不回收。

**3. 应答链测试的「Overwrite 落槽」断言空转** —— `src/test_render.zig:2761-2808`
缓冲区与磁盘初始内容相同 → 内容断言对任何路由恒真。**验证员做了一般审查做不到的事：把历史 bug（`:802` 改回 `a.workspace.active`）注入后全套件仍 122/124 全绿**——即该测试对它声称兜住的回归完全失明。提交信息声称三断言（内容/干净位/背景槽），实际干净位断言**不存在**（`:2797` 只有注释）——而它恰是唯一非空转的形式（误路由时槽 1 dirty 保持 true）。修法两行：补 `expect(!slots[1].editor.dirty)`，并把两文件初始内容交叉错开。

**4. palette 标签截断复制了 notify 已修过的旧 bug 变体** —— `src/palette/draw.zig:182`
「码点边界裁剪」检查的是**切点前一字节**（被包含字节）而非切点处字节（被排除字节）——正是 `notify.zig` 上一轮修掉的同一个错误形态；切点落在完整码点末尾时裁掉本可放下的码点并**产出非法 UTF-8 尾**，进 Zig 0.16 `catch unreachable` 走查器：Debug/ReleaseSafe panic、出货默认 ReleaseFast 是 UB（后果重于原判）。仓库里就有正确实现（`notify.zig:21-30` 的 `truncateCodepoint`，带 3 条单测）**却未复用**。另：前缀自身 >512（≥169 字 CJK 基名）仍整行丢。修法：调 `truncateCodepoint`。

### P3（11 条，摘要）

- `multicursor.zig:123` record_text 的 errdefer 仍缺（「OOM 泄漏两处」只修了 deleteRange 侧一半）；
- **`actions.zig:775` move 选同一路径：刚保存成功的文件随即被 `deleteFile` 删除**，干净位使丢失静默，退出即永久丢失（新发现，`picked == path` 无守卫）；
- `actions.zig:684` reload_from_disk 全量替换但**不清 undo/redo 栈**——revert 后 Ctrl+Z 按过期 offset 回放（与 #1 同类；全库无 clearUndo API）；
- regex `compile` 的 `succeeded` 标志置位早于最后一次 `try`（`toOwnedSlice` OOM 时已追踪的 classes 反而不释放，与自身注释相悖；基线本就无清理，属 incomplete）；
- 死 import「复扫清除」不实：ea8853b 实际只删 2 处，产品码仍剩 7 处（三方计数矛盾 14/7/21，口径未统一）；
- `closeOverlay` 状态重置现存 **4 份拷贝**（app 规范版 + editor_manager/dialog×2 内联，另有第 5 份漏清 len 的变体）——「归状态根」原则收口了调用未收口副本；
- `dialog.zig:197/241` 为一枚已搬走的函数保留纯转发 overlay 边；
- 应答链剩余分支零覆盖：Cancel（默认焦点 Enter 直达）、Overwrite 失败路径（本轮 P3 修复本体）、多槽连环 last-wins；
- 测试文件系统卫生（固定名写 CWD、无环境跳过——沿用既有惯例，nit）；
- notify doc 笔误（`` `text``text` ``）在处方中被静默丢弃（批判员发现：两笔提交均未触碰 notify.zig）；
- close_other/keep_editor 在「其余槽全脏」时仍零关闭零提示（close_all 修了、同族没修——处方只落半边）。

## 四、批判员补充验证（负结果，记录在案）

- `check_layers` PASS 声明经实跑属实（57 文件无违例）——b19b5da 恰改 import 结构，此环此前缺验，现已补上；
- `saveFileOverwrite` 内联通知与 `notifySaveFailure` 逐字段一致，消息无漂移；
- 构建戳 `d2-scc-dag` 与 `app.zig:23` 现值一致；
- 「根目录 exe 已同步」只有 mtime 旁证（相差 11 秒），无字节级证明——建议以重定向 cache 重建比对后方可声称。

---

## 五、处置建议

| 序 | 内容 | 对应 |
|---|---|---|
| 1 | **alignCursors 补记账**（与 insertAt 同款四步）+ **reload_from_disk 清 undo/redo 栈**——并建议把「写入路径」的审计方法改为从 `buffer.insert/deleteRange/replaceAll` 全部调用点反向枚举，终结「第 N 条路径」的发现模式 | §三-1 |
| 2 | palette 截断改调 `truncateCodepoint`（仓库内现成实现+单测）；regex 捷径分支纳入 `Parser.classes` 追踪 + `succeeded` 移到最后一笔 try 之后 | §三-2/4 |
| 3 | 应答链测试补 `!slots[1].dirty` 断言 + 两文件初始内容交叉错开（使内容断言非空转）；补 Cancel/Overwrite 失败两分支 | §三-3 |
| 4 | move 补 `picked == path` 守卫（同路径=纯保存，跳过 deleteFile）；multicursor 补 errdefer；死 import 三方对齐口径后清零；close_other/keep_editor 对称补提示；notify doc 笔误一行闭环 | §三-P3 |

**流程评价**：本轮是四轮中质量最高的一次——退回项重修到位、P2×3 全对、行为环干净断开、门禁与自述全数吻合。剩余问题的性质收敛为两类：**「处方执行打折**（死 import 2/14、errdefer 半边、close 提示半边、doc 笔误丢弃）与**「测试写了但没咬合」**（断言空转+承诺断言缺失）。前者的解法是把验收处方也变成 check_claims 式的机械断言；后者的解法是给每个新测试做一次「注入缺陷应变红」的自证（本轮验证员已示范）。

---

*审核全程只读；探针留存于 `%TEMP%\fzprobe*`、`/tmp/fz*`，仓库 `git status` 无新增改动。*
