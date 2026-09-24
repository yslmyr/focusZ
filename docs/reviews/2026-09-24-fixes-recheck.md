# focusZ 整改复核（第二轮）：2026-09-26 复审报告 22 项落地之后的全面检查

检查对象：`docs/reviews/2026-09-26-rectification-re-review.md` 所列问题的修复（`e40de4f..86653ac`，20 笔提交，47 文件 +5638/−4533，覆盖建议批次①–⑦全部 + 批次A/B/D 清理）。

- **方法**：5 个并行复核代理（批次①② / 批次③④⑤ / 批次⑥B D / 批次A+A6 / 全量 diff 回归猎手），全部只读；3 条最重发现由主审亲验源码确认；探针均在系统临时目录，仓库零改动。
- **门禁实测**：`zig build test` **82/82**、`zig build test-render` **119/119**（含 +3 护栏）、`zig build` exe 通过、`tools/check_layers.ps1` **PASS**、`tools/check_claims.ps1` **32/39 FAIL（退出码 1）**。
- 本报告只检查，未修改任何代码。

---

## 一、总体结论

**22 项修复主体真实落地（多项带端到端探针实证），但本轮新写的代码引入了 3 条 P1 级新问题，且两个「项目自立不变量」（SCC 归零、check_claims 全绿）在后续提交中被打破而未声明。**

模式很清晰：**凡是修复「既有代码」的，质量高**（BOM 崩溃探针实证修好、appendSlot 契约+注入测试、五文件拆分 253 函数零漂移）；**凡是「新写代码」的，都在没测试的情况下出了错**（SaveConflictDialog 接线漏一行、notify 截断算法写反、regex 标志误报）——批次③④⑤的新状态机（save_conflict / Encoding / sniffEncoding）测试覆盖为零。

---

## 二、确已正确落地（证据摘要）

| 项 | 证据 |
|---|---|
| **P0 Ctrl+W 关闭确认**（主体） | `actions.zig:382-394` dirty→`openClose`；三答语义正确；与 quit_confirm 互斥自洽 |
| **#2 打开文件即崩（BOM）** | **探针实证**：基线 e40de4f 对 BOM+坏字节 Debug 构建即崩；HEAD 四类样本（含截断 3/4 字节尾）Debug+ReleaseFast 全部存活；`file_io.zig:352-363` validate→sanitize 与 ACP 分支同出口 |
| **#6 启动 errdefer 双释放** | `main.zig:156-174` setupFirstSlot 内层作用域，四个 errdefer 随成功失效；大清理 defer 单次清理 |
| **#8 build_run 先 dupe 后 free** | `build_run.zig:105-108`，无中间失败点 |
| **回归#3 appendSlot pop** | errdefer pop 已删；**注入测试构造有效**（手工 `capacity==len` 化解 DebugAllocator 绕过，断言 OOM+表长不变+前槽完好） |
| **#3 `&l` 悬垂** | `actions.zig:60-63` `\|*l\|`，全库无同类残留 |
| **#15 折行数学复活** | `viewport.zig:519-532` draw_w 绘制期/回退 paneRect；写点全查证为绘制期瞬态；非绘制路径与绘制同源 |
| **#17/#16 starts[0] + 字号维度** | `viewport.zig:492-497/559-562`；键六维齐全（edit_serial/行数/宽度/折行/doc 指针/char_advance），护栏测试在 |
| **guides 层级 / activeDialog 单副本** | 两管线同序（pane.zig:307/426）；唯一实现 `app.zig:376-394`，无第三副本 |
| **#13 regex depth 报告通道** | depth 与 budget 共用 `last_exhausted`（但有误报，见 §三-5） |
| **#15b palette WM_CHAR** | `palette/win.zig:344-366` 迁 `field.insert`，旧 `+4` 守卫删净 |
| **#17b invalidate 断边** | build_run/theme_manager 两文件 paint import 清零 |
| **loadConfig 先读后换+深释放** | 失败保留旧表；每命令 5 串深释放与 cleanupGlobals 镜像无双释放；合成 name 堆分配 |
| **#11 保存冲突守卫（本体）** | mtime 全精度 FILETIME；写后刷新；Cancel 保 dirty；saveBuffer 无旁路调用 |
| **#12 编码知情** | 五态枚举+sniff+loadFileEnc；同步/异步/首槽三路记录；GBK-恰为合法-UTF-8 时不转码不损坏（仅显示 mojibake） |
| **批次B 退出资源** | themes.list/search.cache/closed_paths/wrap_first_row + palette/notify renderer shutdown，与既有释放互斥，**无一处双释放** |
| **overlay 死机制摘除** | enum 四活值；字段/臂/绘制/过滤零残留；活路径（find/replace/go_to_line）完好 |
| **剪贴板探针** | 探针失败才 Skip、可用时失败即真失败；无句柄泄漏 |
| **批次A wrap 守卫** | `viewport.zig:608-641` 表长上界+空表兜底+非 wrap 短路（顺带修正了 wrap-off 不一致） |
| **批次A OVERLAPPED** | 函数级生命周期+取消后 INFINITE 等待；**无挂起**（本地 overlapped 管道 CancelIoEx 即刻完成；hproc 等待被 TerminateProcess 解锁）——回归猎手与本代理双向排除 |
| **A6 五拆分** | **253 个函数全量规范化比对零语义漂移**（强于 README 抽样）；autoindentRegion 恢复正确；test_main 9 测试实证在跑；新文件无死 pub、无跨层偷渡 |

---

## 三、本轮修复引入的新问题（按严重度）

### P1（3 条）

**1. SaveConflictDialog 是「死对话框」** —— `src/widgets/mod.zig:30`
`activeWidget` 只查 `a.confirm / a.quit_confirm`，漏了 `a.save_conflict`。独立 Ctrl+S 撞 mtime 冲突时：对话框画在屏上（`invalidateNow`），但键盘/鼠标事件全部继续进 editors——**无法应答、可以在"模态框"底下继续打字**，再按 Ctrl+S 会重复武装。只有 quit 流程（quit_confirm 同步武装）侥幸可用——恰是唯一被测过的路径。三个代理独立确认；修法一行：补 `a.save_conflict.isActive()`。

**2. notify 截断算法写反，修复无效且触发面扩大** —— `src/notify.zig:82-87`
主审亲手推演 + 两代理独立复现：
```zig
while (n > 0 and (text[n - 1] & 0xC0) == 0x80) n -= 1;  // 查切点前一字节；n==text.len 时也无条件回退
if (n > 0) { const lead = ...(text[n - 1])...;
    if (lead > text.len - (n - 1)) n -= 1; }            // 对照全文长度而非切点 n —— 对合法输入恒为假
```
后果：**任何以多字节字符结尾的通知**（无需截断！「已保存」9 字节被切成 7 字节尾挂孤立 0xE5）都产出非法 UTF-8，直达渲染器 `catch unreachable` 走查器——ReleaseSafe panic、默认 ReleaseFast 是 UB。可达：`Saved {中文文件名}`（无扩展名文件）、`Theme: {中文名}`、本轮新增的 `key binding: run '{命令名}'` 与 `as UTF-8 (source: acp)` 两个更易超长的推送点。正确写法：检查 `text[n]`（切点处）并对照 `n`。

**3. 批量关闭命令仍静默销毁多个脏缓冲** —— `src/actions.zig:395-416`
`close_all_editors` / `close_other_editors_in_pane` 循环调 `closeBuffer`，无 dirty 检查——P0 修复只保住了 Ctrl+W 单缓冲路径，同族批量动作一次静默销毁 N 个未保存缓冲（untitled 连路径都没有，不可恢复）。

### P2（7 条）

**4. Overwrite 应答写错槽 → 无限乒乓** —— `widgets/dialog.zig:159-170` + `editor_manager.zig:798`
退出存盘循环武装冲突后把 active 恢复为原槽；Overwrite 却对**当前 active 槽**执行无检查覆盖——冲突槽永远存不上，quit 对话框再问 Save → 再武装 → 死循环；且若 active 槽磁盘版本也被外部改过，会**无警告销毁外部修改**。修法：武装时记录冲突槽索引。

**5. regex depth 剪枝对完全正确的匹配误报** —— `regex.zig:91-98`
`last_exhausted` 只在 find 入口清零、命中即 return 不清——实测 `.*y` 在 9000 字节行返回**正确匹配** [0,101) 且标志残留 → 状态栏对正常结果报 "regex budget exceeded"。>8192 字节行（压缩/日志）常见。

**6. SCC>1=0 不变量被打破而未声明** —— A6 四拆分 + 批次⑤
HEAD 57 文件、**SCC>1 = 5**（editor↔editor/*、paint/caret↔paint/pane、render↔render/d2d、palette↔palette/*、editor_manager↔overlay）。decl-alias 接线在 Zig 惰性分析下合法、三构建全绿，但 README 仍以「Tarjan SCC>1 计数归零」为成果、A6 各提交盖「构建戳保持 d2-scc-dag」。要么把环拆掉（组文件单向引根），要么明文修订不变量定义（如「app 闭包无回指」仍成立）。

**7. insertText「先记账后变异」的镜像半应用态** —— `editor/edit.zig:20-22`
pushUndo 成功 → clearRedo → `try buffer.insert` 的 ensureGap 可 OOM：留下「有 undo 记录、无变异、redo 已清」的脏组合；后续 Ctrl+Z 经 `applyUndoOne` 无校验 `deleteRange` → **静默删除真实文本**（调用方 `catch {}` 吞错）。OOM-only 但数据损坏级；且 `insertTextMulti`（multicursor.zig:122）仍是旧顺序未覆盖。上一个洞（变异后记账失败）换成了这个洞（记账后变异失败）——正确做法是 undo 记录的 push 与变异同生共死或记账失败可回滚。

**8. check_claims 32/39 FAIL（README 自述 39/39 已过期）** —— A6 拆分搬走符号未回同步
7 条红全是指向旧文件路径的断言（caret/IME→`paint/caret.zig`、Ctrl+B→`paint/chrome.zig`、palette IME→`palette/win.zig`、同步间隔→`render/d2d.zig`）。与上轮 FINDINGS #5 同款「改代码不闭环验证链」。批次⑥建立的同步纪律没有延续到 A6 提交。

**9. save_as / move_current_file 保留旧路径 mtime → 误报冲突** —— `actions.zig:656-665/691-707`
换 path 后 slot.mtime 仍是旧文件的，Save As 覆盖已存在文件必弹误导性冲突框。修法：换路径时置 `slot.mtime = null`。

**10. Enter 默认聚焦 Overwrite（破坏性选项为默认应答）** —— `confirm.zig:170-178`
同文件的 unsaved_buttons 刻意把安全项放首位，本对话框却把「覆盖外部修改」设为 Enter 的反射性结果。

### P3 / 低危（摘要）

- `paint.zig:34/36` 悬空 import（引用已删除的 `filteredCommands/filteredFiles`）——编译地雷，靠惰性分析免报错；
- 死 import 回潮 41→**47 处**（A6 拆分与 overlay 手术后再生）；
- `main.zig:642` 启动 OOM 窗口期泄漏 slot 0（errdefer 内移的边界代价）；
- splitPane 复制槽丢 encoding、reload_from_disk 不刷新 encoding（转码提示在副本/重载后失效）；
- palette 标签 >512B 仍整行丢文字（缓解非根治）；
- present_pixels 仍未释放（上轮点名、本轮未收录）；
- 无任何配置文件时跳过值型重置（`config.zig:399`）→ 旧项目值仍串味；
- overlay 外部点击关闭丢 invalidate → 输入条视觉残影；
- regex 错误路径 Class 仍泄漏（arena 只救了节点，「三类语法错误不再泄漏」仅半真）；
- 滚动条第三处（按下判定闸门 `editors.zig:319`）未换 totalVisualRows；
- ReleaseSafe exe 启动即崩 `incorrect alignment`（7/7 复现，**基线同病非本轮回归**，build.zig 自荐的审计模式仍不可用）；
- 测试名/注释腐化（"resets the list selection" 实际字段已删；dialog.zig:8-9 注释与按钮序矛盾；search.zig:534 泄漏注释已过时；regex.zig:91-98 缩进；test_main.zig 头注释重复两遍）。

---

## 四、被排除的疑点（本轮查过、不成立）

- **OVERLAPPED 无限等待挂起退出**——不成立（两个代理独立排除：本地 overlapped 管道 CancelIoEx 即刻完成；hproc INFINITE 等待被 TerminateProcess 解锁）。
- **A6 搬运函数体漂移**——不成立（253 函数全量比对零差异，含 README 自述曾出错的 autoindentRegion）。
- **退出释放双释放**——不成立（与 cleanupGlobals/WM_DESTROY 职责不相交，全部置空互斥）。
- **设置重置把全局配置值打掉**——不成立（全局<项目合并后应用，全局值保留）。
- **GBK 恰为合法 UTF-8 时静默转码**——不成立（sniff 成 utf8 则字节原样往返，无数据改变）。
- **overlay 手术伤及活路径**——不成立（三活 kind 链完整，Enter 路由有护栏测试）。

---

## 五、建议

| 序 | 内容 | 对应 |
|---|---|---|
| 1 | `mod.zig:30` 补 save_conflict 判定（一行）；notify 截断改查 `text[n]` 对照 `n`（两行）；批量关闭补 dirty 聚合检查 | §三-1/2/3 |
| 2 | Overwrite 记录冲突槽索引；regex 命中即清 `last_exhausted`；Enter 默认改 Cancel；save_as/move 置 `mtime=null` | §三-4/5/9/10 |
| 3 | **给新状态机补测试**：save_conflict 全链（武装/应答/三路由/错槽）、notify 截断边界（多字节结尾/96 边界/中文文件名）、sniffEncoding——本轮 3 条 P1 全部落在这个零覆盖区 | §三 |
| 4 | 决断 SCC 不变量：拆环或修订定义并更新 README/构建戳；check_claims 七条断言随 A6 新路径同步 | §三-6/8 |
| 5 | insertText 的记账-变异原子性（连同 insertTextMulti）；其余 P3 清单随手清 | §三-7 + P3 |

**流程教训**（与前两轮同一根因）：每一批「新写代码」都必须带着测试一起落地，每一次「搬代码/改代码」都必须重跑全部验证链（`zig build test` + `test-render` + `zig build` + 两个 check 脚本）——本轮 3 条 P1 与 2 条声明失真全部违反了这两条。

---

*检查全程只读；探针/脚本保留在系统临时目录（`%TEMP%\fzprobe*`、`/tmp/fz*` 等），仓库 `git status` 无新增改动。*
