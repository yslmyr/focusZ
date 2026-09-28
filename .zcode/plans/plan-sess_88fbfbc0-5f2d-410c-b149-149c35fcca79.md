# 2026-09-26 复审报告整改计划

## 零、核实结论（三代理并行核实）

复审报告主张基本全部属实，两处位置修正：main 双释放真实触发点是 ：634 大清理 defer 注册**之后**的 try（:665 renderer.startup 等），非报告所指 ：631；BOM 分支实际在 `convertToUtf8`（:330-336）。另确认我此前引入的两处回归（appendSlot 无条件 pop、paint guides 层级与折行管线相反）属实。

## 一、批次① 止血（P0 + 确定性崩溃，6 项）

1. **P0 Ctrl+W 静默销毁**：actions `.close_editor` 加 dirty 检查 → 复用 `dialog.openClose`/answer 通道（机器完整、零调用方）；
2. **BOM 分支不校验**（打开文件即崩）：convertToUtf8 剥 BOM 后 `utf8ValidateSlice`，非法走既有 `sanitizeToUtf8`（U+FFFD）；
3. **main 启动 errdefer 双释放**：first_buf/first_ed+appendSlot 抽内层 `setupFirstSlot`，errdefer 随成功出作用域消失；
4. **build_run free-before-dupe**：先 dupe 到局部再 free 旧名；
5. **appendSlot errdefer 无条件 pop**（批次③引入的回归）：删除该行（单 append 原子，失败=未入列，所有权自然留在调用方）；
6. **paletteChooseLanguage `&l` 悬垂栈指针**：改 `for (&langs_data.langs) |*l|`（langs 为文件级 const 数组，地址稳定）。

## 二、批次② 折行数学修复（复审 #15/#16/#17 + 两顺带）

7. **wrapTextWidth 逃逸绘制期**（#15，生产折行导航/点击/IME/行表全按 1 段/行退化）：`draw_w > 0` 用之（绘制期逐窗格精确），否则回退 `paneRect(a, active_pane).w`；
8. **wrapSegments early return 不写 starts[0]**（#17，undefined 读）：提前 return 前补 `starts[0]=0`（带长度守卫）；
9. **wrapTableKey 加字体维度**（#16）：混入 `a.viewport.char_advance`（theme_manager 每次字号/DPI 重建后刷新）；
10. **indent guides 层级统一**（批次②引入的分叉回归）：折行管线 guides 移到 drawRowDecorations 之前，与非折行「focus 图层 guides 压在 tints 下」一致；
11. **activeDialog/activeButtons 去重**：入 app.zig（confirm 状态所在地），paint/dialog 删各自副本。

## 三、批次③ 消静默错误

12. regex depth 剪枝置 `last_exhausted = true`（`^a*c` 8200+ 字节行静默假阴性）；
13. notify.push 截断按码点边界回退（中文通知 panic 路径）；
14. palette 结果行标签 [96]→[512]（r.text 上限 160，超长行不再整行不绘制）；
15. palette WM_CHAR 打字路径迁 `field.insert`（容量守卫与 overlay 归一），更新过期注释。

## 四、批次④ 半落地收尾

16. build_run/theme_manager 的 invalidate 改 `app_mod.invalidate`（断对 paint.zig 仅存的依赖）；
17. loadConfig 三修：**先读后换**（读不到配置不再清空旧键位/构建命令）、深释放每条命令 5 个堆串（对照 cleanupGlobals 写法）、exe-dir 与 CWD 候选去重（cwd==exe 目录时跳过重复候选，修复同份配置解析两次→键位/构建命令翻倍）。

## 五、批次⑤ 数据安全（轻量实现——用户未答，取推荐项）

18. **保存冲突确认**：saveFile 比对 slot.mtime 与磁盘 mtime，不一致弹 SaveConflictDetails 确认框（覆盖/取消；quit 的 saveAllDirtyForQuit 路径取消→保持 dirty→quit 门禁重问，语义自洽）；
19. **编码知情**：convertToUtf8 暴露检测编码 → BufferSlot.encoding 字段 → 非 UTF-8 文件保存成功后 notify 提示「以 UTF-8 保存（原 X）」；
20. **key_binding 透明化**：matchBuild 命中时 notify 提示执行的命令名与项目配置来源（完整确认框留待）；
21. reload_from_disk 后刷新 slot.mtime（假警报伴生修）。

## 六、批次⑥ 护栏 + 工具链同步

22. test_render：appendSlot FailingAllocator 失败注入测试（空表 + 预置槽 shrinkAndFree 两用例——旧 pop bug 在两用例下均红）；
23. test_render：wrap_key 字体维度测试（char_advance 变 → key 变）+ overlay replace 退格 select 重置断言；
24. tools/check_layers.ps1 :66 allowlist 改 `src/build_system.zig`；tools/check_claims.ps1 六处同步（A2g 正则、A2b 锚定、A4a 去 hotAt、A4b 指 confirm.zig、A6a 戳闭环 + FINDINGS #5 关闭、A10d sys_libs 感知）。

## 七、交付纪律

- 每批一笔提交（共 6 笔），显式列文件，信息风格沿用「整改（复审 …）」；
- 每批 `zig build test` + `zig build test-render` + `zig build`（exe）三重验证——惰性分析教训：底层 API 改动 exe 必跑；
- 本轮**不 bump 构建戳**（保持 d2-scc-dag，与 check_claims A6a 闭环一致）；
- README 新增复审整改节（含已核实但本轮不做的项：test_render 剪贴板跳过掩盖自身损坏的残余风险、重载成功后值型设置跨项目串味、A6 拆分、全量 P3 清单）；exe 同步；记忆更新。