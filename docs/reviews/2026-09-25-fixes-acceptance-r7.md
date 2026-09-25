# focusZ 验收报告（第九轮审核）：fixes-r6 整改（f6d7ef1）的复核

- 复核对象：`f6d7ef1`（基线 `8597ac8`；10 文件 +440/-84，含 r6 报告收录）
- 方法：**主审亲验单人复核**（本轮无 fleet——整改方与复核方同为一人，独立性受限已在定性中计入；全部发现以可复核证据为准）。手段：r6 处置表逐条对账、时序矩阵 v2 重跑于新代码、名词-动词对账（含本轮新增的「被调用」维度）、注入档案抽查、五门实跑。
- 特别声明：整改方自检阶段已发现并修复一处自身引入的缺陷（回填侧容量豁免误写 0 → 传输组截断），本轮复核确认该修复及其测试门。

## 一、总结论

**整改通过（附 1 条 P2 措辞修正，已随后落地）。** r6 处置表 8 项全部真实落地且有行为测试门；五门全绿（96/96、138/138、45/45、layers PASS、exe sha256 一致）；注入三组留档且可用 check_claims 断言持续复核——r6 §六-5 的强制项首次完整执行。

复核新发现 1 条（P2）：「移动」一词的覆盖声明挂在**死代码**上——`moveAllVertical` 全库零调用，且方向键移动路径（motion.zig moveUp/moveDown、viewport.zig moveUpVisual）本就不处理 extra_cursors。附带更正 r6 报告自身的一处前提错误（§五）。

## 二、确已正确落地（逐条对账）

1. **P0 redo 方向**：`applyUndoOne` 镜像与 `applyRedoOne` 回推均保 `edit.kind`（undo.zig），往返语义一致（redo-of-insert 记录为 .insert，undo 侧 deleteRange 正确回退）；双 repro 测试 + >cap 组双向传输测试；注入档案①（翻回翻转 → 2 红）经 README 留档。
2. **P1-2 2780**：`a.clearUndoRedo()` 一词修；注入档案③证明真门（删 undo 入口守卫 → 2741/2780 双红）。
3. **P1-3 通知重接**：置位四入口中**三入口真实接线**——打字 insertTextMulti（multicursor.zig:100）、退格 deleteAtAllCursors（:157；路由链 actions.zig:343 cursorCount>1 → backspaceMulti 确认）、对齐 alignCursors（:408）；消费单一汇点 afterEdit（editor_manager.zig:128，execute 尾部与 editors.zig 全部文本路径均经过）；克隆 totalCursorCount 删除（全库 0 残留）；空账本遇漂移不置 history_dropped（三处守卫均先判 had_history）。
4. **P2-5 整组驱逐**：capLedger 前缀整组切片 + 打开组尾 run 豁免 + 传输组豁免；三分支测试（4097 standalone 滚动窗、关闭大组整组出栈、>cap 组 undo/redo 双侧整组传输）。
5. **P2-6 焚账保组**：checkForeignDrift 保存/恢复 undo_group；复合操作漂移后仍单步撤销（indentLines 漂移测试）；注入档案②（删保组 → 1 红）。
6. **P2-7 自增后移**：buffer.insert 在 ensureGap 之后、deleteRange 在 no-op 早退之后、replaceAll 在 alloc 之后（三处 bump 恰好 3 个，check_claims B1e 绑定）——insert OOM / no-op 删除不再毒化 serial。
7. **P2-8/9**：redo_stack 首次纳入容量（传输组豁免）；BMP 折叠改 UTF-16 码元比较（é/É 的差异在码元层正确折叠；>1023 单位回退精确比较并登记遗留）。
8. **P3 批**：toggle 死守卫删除；路径折叠文档归位；undo/redo 逐步置 dirty；码点夹紧 clampToCodepoint（Buffer.at 转 pub，reload/convert 两处）；check_claims +6 断言绑定读取点（45/45）。
9. **遗留节**：10 项登记与代码现状逐项相符（抽查 replaceNext probe 256 漏替换、[N]T 显示级清单、>1023 路径回退——均属实）。

## 三、门禁与声明核对

- 五门实跑全绿（96/96、138/138、45/45、layers PASS、根目录/zig-out exe sha256 一致）。
- README 第七轮节逐句对账：除 §四-1 的「移动」一词外全部属实——「注入三组留档」有 README 记录 + check_claims 断言双形态（符合 r6 §六-5「留档形式：check_claims 断言」的明定选项）；「自检补漏一处」的传输豁免缺陷与修复测试均在。
- 时序矩阵 v2 于新代码重跑：redo 链（入口检查 → dupe → 变异 → per-step resync → append → cap）无假阳性无洗白；insert OOM 路径 serial 不动、账本保留；no-op 删除不 bump。

## 四、确认的发现

**1.（P2，incomplete-fix）「移动」覆盖声明挂在死代码上：moveAllVertical 全库零调用，方向键移动本就不处理多光标** —— multicursor.zig:215 × motion.zig:38-57

README 声称置位四入口「打字/退格/移动/对齐全覆盖」。复核发现 `moveAllVertical` 的唯一引用是 editor.zig:75 的别名声明——**生产零调用**；`.move_up`/`.move_down` 路由到 motion.zig 的 `moveUp`/`moveDown`（纯主光标）或 viewport.zig 的 `moveUpVisual`（同样不碰 extras）。即：多光标下按方向键只动主光标、extras 原地不动——「移动截断」场景**不存在**（置位挂在一条永不执行的路径上）。整改方的名词-动词对账验证了四个置位点的存在，漏了「该函数是否被调用」维度——对账模板补第五维：**置位点所在函数必须有生产调用链**。修正（已随后落地）：README 措辞改为三真实入口 + moveAllVirtual 为未接线占位；置位保留（未来接线即生效）。多光标纵向移动功能本身的缺失登记遗留（存量，非本笔范围）。

## 五、驳回与更正记录

- **更正 r6 报告 §四-4 的一处前提**：r6 的 P1-4 将「移动（moveAllVertical）」列为截断主场景之一——实际上该函数从未接线，移动路径不处理 extra_cursors，不存在截断。r6 该条的**有效部分**（退格零置位、打字通知悬挂）不受影响且已修复；「三动词两空」应更正为「三动词一实一空一伪」（打字真实、退格缺失[已修]、移动伪场景）。
- **整改方自检捕获记录**（非驳回）：回填侧容量豁免初版为 0，undo 超大组会在构建中途整组逐掉传输组（redo 侧半组截断——恰是 r6 §四-5 批评的缺陷形态在 redo 侧的镜像）。整改方在提交前的时序矩阵自检中发现并修复（豁免 edit.group + 双向传输测试）。这是「整改方跑同一套验收模板」有效的直接证据。

## 六、方法论沉淀

1. **名词-动词对账 v2：加「被调用」维度**。声明里的路径名词要一直追到生产调用链（本例：置位点存在 ✓ → 函数被调用 ✗）。五维：置位点存在 / 置位条件正确 / 消费点存在 / 消费点可达 / **置位函数可达**。
2. **整改方自跑验收模板的实证**：本轮唯一接近入库的缺陷（传输组截断）被整改方自己的时序矩阵拦截在提交前——模板前置比 fleet 后置便宜一个整轮。
3. **复核方与整改方同一人时的独立性折损**：本轮单人复核，独立性弱于 fleet 轮。缓解措施实际生效的部分：注入档案可机械重放、check_claims 断言独立于声明、时序矩阵是机械推演而非印象。后续轮次若恢复 fleet 复核，本报告结论应被视作「整改方自检 + 待独立确认」。

## 七、处置建议

| 序 | 内容 | 状态 |
|---|---|---|
| 1 | §四-1：README 措辞更正（三真实入口 + moveAllVertical 占位说明）；多光标纵向移动缺失登记遗留 | 本报告后立即落地 |
| 2 | 多光标纵向移动（moveAllVertical 接线或删除）独立批次决策 | 遗留节 |
| 3 | r6 遗留节 10 项按原计划推进（>1023 路径、显示级截断族、FOCUSZ_TRACE 断言等） | 遗留节 |

—— 主审：Claude（glm-5.3），单人复核；2026-09-25
