# focusZ 对抗审查报告（r2）

- 审查对象：HEAD `aabeee6`（工作区 `D:\code\awesome-editor\focusZ`，Zig 0.16.0，Windows-only）
- 方法：1 条主线自查（含**可执行验证**）+ 5 路独立子审查（核心数据模型 / Win32+GPU 资源 / 输入·键位·IME·正则 / 文本布局·Unicode / 测试与文档可信度），全部要求给出行号与引码，并先读 `FINDINGS.md`/`CLAIMS-AUDIT.md`/`REMAINING-WORK.md`/`README.md` 排除已知项
- 证据等级标记：
  - 【实测】= 本次实际跑过命令/测试得到结果
  - 【读码】= 我本人逐行读过并核实
  - 【子审】= 子审查给出且附行号引码，我未二次逐行复核（改动前请再确认一次）

---

## 0. 可执行验证结论（本次审查新增的硬证据）

### 0.1 【实测】Enter 键在编辑器里**完全不插入换行**（P0，已复现）

在项目副本里加探针测试，按 Windows 真实消息序列投递（`WM_KEYDOWN VK_RETURN` + `WM_CHAR 0x0D`）：

```
[PROBE] Enter: lines 4 -> 4 (grew 0), cursor=1, overlay=none
[PROBE] Tab:   lines 4 -> 4, active_pane=0, head=<a    aa\nbbb\nccc\n>
[PROBE] Enter over overlay: lines 4 -> 4, overlay=none
```

ReleaseFast 与 ReleaseSafe 两种模式结果一致（`zig build test-render`：86/87，唯一失败就是该探针）。
链路：`keymap.zig:254 plain(.enter, .open_entry)` 命中并 `consumed=true` → `widgets/mod.zig:104-107`
执行动作并 return → `editors.legacyKeySwitch` 的 `VK_RETURN` 分支（`editors.zig:305-311`，唯一换行入口）
永不执行；`actions.zig:471-473` 在 `overlay.kind != .files` 时什么都不做；`WM_CHAR 0x0D` 又被
`editors.handleText`（`editors.zig:148-155`，只认 0x09 与 >=0x20）丢掉。
该行由 `37a33b8 P2b-2：事件层派发…` 引入 —— 与 `FINDINGS #2`（F8 死分支）同类，当时只修了 F8。

### 0.2 【实测】`zig build -Doptimize=ReleaseSafe` **根本编译不过**，文档指定的审计模式不可用

| 命令 | 结果 |
|---|---|
| `zig build`（默认 ReleaseFast） | ✅ 成功 |
| `zig build test`（ReleaseFast） | ✅ 成功（退出码 0） |
| `zig build -Doptimize=Debug` | ✅ 成功 |
| `zig build test -Doptimize=Debug` | ✅ 成功 |
| `zig build -Doptimize=ReleaseSafe` | ❌ **编译失败** |
| `zig build test -Doptimize=ReleaseSafe` | ❌ **编译失败** |
| `zig build test-render -Doptimize=ReleaseSafe` | ❌ **编译失败** |

失败原因（ReleaseSafe 独有，`.zig-cache/o/*/cimport.zig:974/998`）：
```
error: unused local constant
        const extern_local_wcscat_s = struct {   // wcscpy_s 同
```
根因是 mingw `wchar.h` 的 **fortify inline** `wcscat/wcscpy`：translate-c 为它们生成了
"局部 extern 结构体"但从不使用，ReleaseSafe 下这是硬错误。`build.zig:9-14` 明确写着
"Run `zig build -Doptimize=ReleaseSafe` when auditing new code" —— 这条流程今天是断的。

**修复已实测验证**：在 `src/c.zig` 的 `@cImport` 里、`@cInclude("windows.h")` 之前加一行
`@cDefine("_FORTIFY_SOURCE", "0");`。四组对照实验（`zig build-obj -OReleaseSafe`）：

| 变体 | 结果 |
|---|---|
| 原样 | ❌ unused local constant |
| `__MINGW_FORTIFY_LEVEL=0` | ❌ 同上 |
| `_FORTIFY_SOURCE=0` | ✅ 通过 |
| 两者都加 | ✅ 通过 |

加上该行后（项目副本实测）：`zig build test -Doptimize=ReleaseSafe` **69/69 通过**，
`zig build test-render -Doptimize=ReleaseSafe` **86/86 通过**（唯一红色是本报告 0.1 的探针）。
也就是说：**修一行就能让"安全构建 + 泄漏检测"这套验证真正可用，且当前代码在安全模式下是干净的。**

### 0.3 【实测/读码】默认构建里**没有任何安全检查，也没有泄漏检测**

- `build.zig:17` 默认 `ReleaseFast`，而 `build.zig:68-74`/`:93-101` 把**测试目标也用同一个 optimize**。
  `runtime_safety=false` 时 `@intCast` 越界、整数溢出、切片越界都是 UB 而非 panic：
  README 引以为据的 69/69、86/86 全是在"检查关闭"下跑出来的。
- `main.zig:136/577/578` 用 `std.heap.DebugAllocator`，但其 `safety` 默认值 = `std.debug.runtime_safety`
  （std `heap/debug_allocator.zig:124`），而 `deinit()` 里 `const leaks = if (config.safety) self.detectLeaks() else 0;`
  （同文件 `:496`）—— **ReleaseFast 下泄漏检测被编译掉**。于是 `editor_manager.zig:651-652`
  "让 debug allocator 退出报告保持干净"的注释在发行版里是空话，泄漏回归无法被发现。

---

## P0 — 数据丢失 / 内容破坏（用户一条命令即可触达，且无任何提示）

### P0-1 【实测+读码】Enter 不换行（见 0.1）
- 修：`keymap.zig:254` 改为 `plain(.enter, .break_line)`；`open_entry` 保留在 `palette_defaults:265`/`dialog_defaults:282`。
- 回归：仿 `main.zig:810` 的帧测试，投 `WM_KEYDOWN VK_RETURN` + `WM_CHAR 0x0D`，断言 `lineCount()+1`
  且自动缩进继承 4 空格。

### P0-2 【读码】`convertIndentation(to_tabs=true)` 写的是换行不是制表符
`src/editor_manager.zig:459-467`（命令面板 `indentation_convert_to_tabs_for_buffer`，`actions.zig:627`）：
```zig
if (to_tabs) {
    var u: usize = 0;
    while (u < units) : (u += 1) out.append(alloc, '\n') catch return;   // ← 应为 '\t'
}
...
out.append(alloc, '\n') catch return;   // 且无条件补尾换行（原文件无尾换行时也补）
```
`"    a\n    b\n"` → `"\na\n\nb\n\n"`：缩进全变成空行，`dirty=true`，下一次 Ctrl+S 就把这个写回磁盘。
另有 `spaces/4` 截断：2 空格缩进 → `units=0` → 缩进被整个吞掉。
- 修：`'\t'`；尾换行只在源行本来有换行时补；缩进单位 `@max(1, ...)` 或按 `tab_size` 取整。
- 零测试覆盖（`grep convertIndentation src/test_*.zig` = 0）。

### P0-3 【子审】`sortLines` 把块尾换行拆出的空串排到最前，导致首行空行 + 与下一行合并
`src/editor.zig:1042-1064`：`lineBlockRange`（`:521-526`）含块尾换行 → `splitScalar('\n')` 产出尾空串 →
排序后空串排第一 → 拼回时丢掉末尾换行。`"b\nc\n"` 在第 1 行执行 `sort_lines` → `"\nbc\n"`。
- 修：split/join 时剥掉尾换行，末尾按 `had_nl` 补回。

### P0-4 【读码】Ctrl+C 静默截断大选区（64KB 栈缓冲 + 64K UTF-16 上限）
`src/editor_manager.zig:474-485`：
```zig
pub fn doCopy(a: *App) void {
    var buf: [1024 * 64]u8 = undefined;          // ← doCut 已经改成按需分配，doCopy 漏了
    ...
    text = a.workspace.buffer.copyRange(sel.start, sel.end, &buf);   // copyRange 按 out.len 截断
    clipboardCopy(a, text);
}
```
同文件 `:499-500` 的注释自己写着这个坑（"the old fixed 64KB buffer truncated bigger selections"），
但只修了 `doCut`。第二层：`clipboardCopy`（`:132-138`）用 `[1024*64]u16` + `render.toUtf16`
（`render/text.zig:44` 越界即 `break`，无错误信号）→ 超过 ~64Ki 单元的选区**静默截断**：
粘到别处丢尾部；粘回自己再保存，就把截断后的内容覆盖原文件。粘贴侧 `clipboardReadUtf16`
（`platform/windows.zig:314`）另有 32768 单元硬上限，同样静默截断。
- 修：按 `sel.end - sel.start` / `calcUtf16LeLen` 精确分配（或分块写剪贴板）；`toUtf16` 增加"是否截断"返回值。

### P0-5 【读码】保存失败完全静默
`src/actions.zig:648-650 / 658-660 / 668-670`：`saveFile(a) catch {}`；`saveFile`
（`editor_manager.zig:707-727`）会因只读文件、目标被占用（`MoveFileEx` 失败）、磁盘满、
路径过长（`file_io.zig:70`）返回 `OpenFailed/WriteFailed`。用户按 Ctrl+S 什么都不会发生，
成功路径却会 `notify.push("Saved …")`——只有"成功提示"没有"失败提示"。
- 修：`catch |e| a.notify.push("保存失败: …")`，按错误种类给可操作文案（只读/占用/路径过长）。

### P0-6 【读码】退出**不检查未保存**（两条退出路径都不检查）
- X 按钮：`WM_CLOSE` → 不在 `main.zig:391` 的 collect 列表 → 落到 `platform.defaultProc`（`main.zig:418`）
  → `DestroyWindow` → `WM_DESTROY`（`main.zig:262-276`：`shutdownBuild/saveSession/destroyBackBuffer/cleanupGlobals/quit`）。
- Alt+F4：`keymap.zig:236 alt(.f4, .quit)` → `actions.zig:126 .quit => platform.postQuitMessage(0)`
  → 消息循环 `break`（`main.zig:797-807`）——**连 `WM_DESTROY` 都不走**，于是 `saveSession`、
  `shutdownBuild`、`cleanupGlobals` 全部跳过（构建线程不 join、会话不保存、资源靠进程退出兜）。
- `saveSession`（`editor_manager.zig:526-558`）只存**路径**，不存内容、不存脏标记。
- 只有 Ctrl+W 走确认框（`widgets/editors.zig:394-398` → `widgets/dialog.zig:129-173`）。
- 顺带：`input/input.zig:236 WM_CLOSE => push(.quit)` 是**死代码**（WM_CLOSE 从不进 `Input.collect`），
  而 `widgets/mod.zig:79` 对 `.quit` 事件直接 return false —— 设计里那条"退出事件"链路从未接通。
- 修：① `WM_CLOSE`/`.quit` 统一走"有脏 buffer 就弹确认（保存/放弃/取消）"；② 两条退出路径都收敛到
  一个 `requestQuit()`，保证 `shutdownBuild + joinAsyncLoad + saveSession + cleanupGlobals` 必被执行；
  ③ 删除或接活 `input.zig:236` 的死分支。

### P0-7 【读码】`Buffer.replaceAll` 分配失败后指针悬垂（UAF）
`src/buffer.zig:111-123`：
```zig
if (self.text.len > 0) self.allocator.free(self.text);
self.line_lens.clearRetainingCapacity();
...
self.text = try self.allocator.alloc(u8, cap);   // ← 失败时 self.text 仍指向已 free 的旧块
```
调用方全部 `catch {}`（`actions.zig:637` 粘贴、`:629-639` 重载、`editor_manager.zig:469` 缩进转换）→
后续 `at()/copyRange()` 读已释放内存。`deleteRange` 对同类失败选择 `@panic`（`:104-108`），策略自相矛盾。
- 修：先分配成功再 free 旧块（`const nt = try alloc(...); if (self.text.len>0) free(self.text); self.text = nt;`），
  或与 `deleteRange` 统一为 panic。

### P0-8 【子审】`nextOccurrence` 长行复用同一块堆分配 → 堆溢出
`src/editor.zig:437-444`：`heap` 只按**第一**个 >16KB 的行分配，遇到更长的行时又用更大的 len 切同一块内存
（`heap.?[0 .. lineLenNoNewline+1]` 无容量检查），ReleaseFast 下 `lineSlice` 按该 len 拷字节 → 溢出。
可达：`Ctrl+D`/`Ctrl+Shift+A`/`Ctrl+Y`（`editor.zig:408/930/950`）。
- 修：记录 `heap_cap`，`need > heap_cap` 时重新分配（或每行单独分配）。

### P0-9 【子审，std 源码已核实】鼠标命中把 UTF-16 码元当 UTF-8 字节累加 → 光标落在字符中间
`src/widgets/editors.zig:263-273`：按 `w16_dst[i]` 逐个累加 `utf8CodepointSequenceLength`。
已核实 std `unicode.zig:17-23` 对代理项**不做拒绝**：`utf8CodepointSequenceLength(0xD83D) == 3`，
而 `toUtf16`（`render/text.zig:39-42`）把非 BMP 字符输出为**两个**码元 → 一个 4 字节字符被算成 6 字节，
循环还能停在高低代理之间。后果：`editor.cursor` 落在 UTF-8 续字节上，`Backspace`
（`editor.zig:807-809` → `prevChar`/`deleteRangeRecorded`）删掉半个字符，文件变非法 UTF-8 且可保存。
同类：`viewport.measurePrefix`（`viewport.zig:481-490`）→ 选区/查找高亮矩形错位。
- 修：按码点走（代理对算 1 个码点 / 4 字节），返回前把 col 吸附到字符边界；三处 `hitTest` 消费者
  （`editors.zig:569/633/693`）加边界断言。建议抽成项目内**唯一**的 "UTF-8 字节前缀 → UTF-16 前缀" 映射函数。

### P0-10 【读码】`insertTextMulti` 缺 overlap watermark
`src/editor.zig:247-260` 直接按降序对每个光标 delete+insert，没有 `backspaceMulti`（`:285-306`，注释
"M11 overlap guard"）与 `deleteForwardMulti` 的 watermark 钳制 → 选择区间互相覆盖时按陈旧偏移删除，
丢字/重复插入。可达：Ctrl+D 两次 + Shift+End 后打字。
- 修：照抄 watermark 模式（`cur = @min(cp.cursor, watermark)`，删除后 `watermark = @min(watermark, s)`）。

---

## P1 — 崩溃 / 挂死 / UB / 跨进程越界

### P1-1 【实测】ReleaseSafe 编不过（见 0.2）+ 测试目标复用 exe 的 optimize（见 0.3）
- 修（两处，都可小改）：
  1. `src/c.zig`：`@cDefine("_FORTIFY_SOURCE", "0");`（已实证）。
  2. `build.zig`：给测试单独一个 `test_optimize` 选项，默认 `.ReleaseSafe`（exe 保持 ReleaseFast）；
     并在验收流程里把 `zig build test -Doptimize=ReleaseSafe` 变成硬门槛。

### P1-2 【子审】`tab_size: 0` → 绘制缩进指导线时除零（ReleaseFast 下是 #DE 崩溃）
`config.zig:252-253`（`parseUnsigned` 接受 0，无钳制）→ `config.zig:340` → `paint.zig:848-860`
`(indent - 1) / a.painter.tab_size`。两行配置文件即可让编辑器首帧崩溃。
- 修：加载时 `@max(1, @min(64, v))`；绘制处再用局部 `const ts = @max(tab_size, 1)` 兜底。

### P1-3 【读码】`jumpToMatchingBracket` 在闭括号上 `depth -= 1` 下溢
`src/editor.zig:982-989`：反向查找时光标自身就是 `close`，首轮 `depth(0) -= 1`。安全构建 panic，
ReleaseFast 回绕到 ~2^64 → `Ctrl+M` 在闭括号上永远无效（功能半死）。
- 修：首轮跳过光标自身（`i = if (forward) buf.nextChar(at) else buf.prevChar(at)`）或反向时 `depth` 初始为 1。

### P1-4 【读码】build 进程 kill 可能完全无效 → 面板永久 running + 退出时 UI 线程死等
`src/build.zig:301-304` 忽略 `AssignProcessToJobObject` 失败，`:311-315` 仍存 `hjob`；
`requestKill`（`:177-186`）`if (hjob != null) TerminateJobObject else if (hproc != null) TerminateProcess` ——
空 job 上 Terminate 成功但什么都不杀，`else if` 永远不可达；子进程/孙进程持有管道写端 → 读循环等不到 EOF
→ 面板永远"running…"，F5 一直答"Build already running"，退出时 `shutdownBuild` 的 `t.join()`
（`build_panel.zig:225`）把 UI 线程锁死（窗口关了进程不退，只能任务管理器）。
- 修：记录 assign 是否成功；`requestKill` 里 job 与 `hproc` **都**杀；读循环在 kill/timeout 后设硬超时兜底。

### P1-5 【读码+子审】异步加载线程在退出时无人 join
`editor_manager.zig:250-258` 起线程，唯一 join 在 `finishAsyncLoad`（`:260-263`，仅由
`WM_APP_LOAD_DONE` 触发）。窗口在 >512KB 文件加载中被关掉：`WM_DESTROY` 只做 `cleanupGlobals`，
main 的 defer 释放 workspace/renderer 后返回，线程随后往 **main 已退栈的 `app_instance`** 写
`a.loader.content`/`a.loader.done` 并向已销毁 HWND PostMessage；`page_allocator` 的 content 也泄漏。
- 修：加 `joinAsyncLoad(a)`（join + `page_allocator.free(loader.content)`），在 `WM_DESTROY` 与 main defer 各调一次。

### P1-6 【读码】`clipboardReadUtf16` 先解引用再判上限
`platform/windows.zig:314`：`while (src16[len] != 0 and len < 1024*32) len += 1;` —— 条件求值顺序反了，
越界读 `src16[32768]`。剪贴板内容由**其他进程**写入，非 NUL 结尾的 HGLOBAL 直接构成越界读。
- 修：`while (len < 1024 * 32 and src16[len] != 0) len += 1;`，并考虑改用 `GlobalSize` 判长（顺带修 P0-4 的粘贴截断）。

### P1-7 【子审】鼠标 client 坐标按无符号解码（拖出窗口左上角得到 65531）
`input/input.zig:242-248` 的 `pointX/pointY` 用 `& 0xFFFF` 取无符号；正确写法已在
`input/windows.zig:157-161`（`@bitCast(i16)`）。后果：滚动条拖到顶边 → `frac=1` → **跳到文件末尾**；
向左拖选区 → `target_x` 巨大 → **选到行尾**。`palette.zig:742/757/775` 同类。
- 修：统一符号扩展，抽公共函数。

### P1-8 【子审】D2D 资源释放只认 `backend` 标志，两处把它翻成 `.gdip` 时 D2D 对象还活着
`render.zig:1092-1094`（DWrite 失败 → `backend = .gdip`）之后：strip 缓存仍持有 `ID2D1Bitmap1`，
而释放走 `strips.zig:146-147` 的 GDI+ 分支 → `GdipDisposeImage` 释放 COM 对象（类型混淆/堆破坏）；
`destroyBackBuffer`（`render.zig:270-294`）的 `.gdip` 分支不释放 swapchain（flip-model 窗口停更）；
`tryInitD2d` 在 `self.d3d_dev = dev` 之后的每个早退都泄漏设备链。
另一处：swapchain 创建失败没有任何回退（`render.zig:693-706` 返回 false，`paint.zig:272` 直接 return）→ 白窗。
- 修：翻转 backend 前走完整 `revertToGdip()`（含 strips/swapchain/设备链）；`tryInitD2d` 用局部变量构建、全成功再赋值；
  swapchain 失败落回 device-bitmap 路径，连续失败再 `revertToGdip`。

### P1-9 【子审】其它小 UB/未初始化
- `notify.zig:117-118`：`getWindowRect` 失败被忽略，`ow` 未初始化即参与布局计算。
- `platform/windows.zig:343-357` `spawnSelf`：`CreateProcessW` 的 `lpApplicationName` 为 NULL 且命令行未加引号
  → 路径含空格时可能执行 `C:\Program.exe`；`n` 也未与缓冲长度比较。
- `build_panel.zig:106`：`timeout_s * 1000`，config 可给 i64 上限值 → 安全构建整数溢出 panic。
- `paint.zig:384-387`：`wrapSegments` 在 `cpr == 0` 早退时不写 `starts[0]`（当前不可达，属埋雷）。

---

## P2 — 功能与正确性缺陷

| # | 问题 | 位置 | 修法 |
|---|---|---|---|
| P2-1 | **分屏后语法高亮串味**：`highlight.active_lang` 是进程级全局，只在 `activateBuffer` 设置；`activatePane`（`editor_manager.zig:36-49`）与绘制 pane 循环（`paint.zig:349-351`）都不更新 → 切栏后用另一栏的语言解析（注释符/关键字全错） | `highlight.zig:9`、`editor_manager.zig:401` | 把 lang 作为参数传进 tokenizer，或在 pane 循环里随 buffer 一起切 |
| P2-2 | 调色板索引与排名列表长度不一致：`matchCount/itemCount` 不设上限，而主题/语言排名数组只有 64、文件 128 → 越界项"可选不可见"，Enter 打开错项或无声取消主题预览 | `palette.zig:313-319` vs `:358-368`/`:415-424` | 计数与列表同源上限；过滤后 `select_idx` 夹取 |
| P2-3 | 正则字符类里 `\D \W \S` 退化成字面 `D/W/S`（`[\D]+` 匹配字母 D） | `regex.zig:279-291` | 支持取反子掩码，或明确报 `UnsupportedClassEscape`（别静默） |
| P2-4 | Tab 语义错：`plain(.tab, .focus_next_ui_element)` 遮蔽了 focus 的 [editors] 优先规则 → 分屏时 Tab 切栏**且**（WM_CHAR 0x09）插入 4 空格；Shift+Tab 也切栏而非反缩进 | `keymap.zig:255` | 按 focus 顺序补 `indent_or_go_to_next_tabstop` 与 Shift+Tab `unindent` 行，再决定 WM_CHAR 是否还插入 |
| P2-5 | 和弦前缀（Ctrl+Alt+W/S/X/D）没有失效机制：只有"下一次键盘按下"才清理，中间任何鼠标/滚轮/开面板都保留 → 之后随手一按就关栏/分栏/关闭其它栏 | `keymap.zig:344-365`、`main.zig:433-438` | 按 focus `keymap.jai:132-160`：非键盘事件、active widget 变化、事件被消费时清 chord |
| P2-6 | 构建面板只显示**前 512 行**的尾部（`starts[512]` 扫描到就停），编译错误尾部永远看不到且无滚动 | `paint.zig:1237-1252` | 环形保留最后 512 个行首，或从尾部回扫 |
| P2-7 | **>512KB 文件绕过编码检测**：`loadFileRawPageAlloc`（`editor_manager.zig:202-245`）只读字节，`finishAsyncLoad` 只 `stripCrlf` → UTF-16/GBK/BOM 大文件乱码（小文件正常）。README:1030 把"编码检测"记为已完成 | `editor_manager.zig:195-245, 260-295` | 异步路径同样调用 `file_io.convertToUtf8`；两条加载路径共用同一个"字节→Buffer"函数 |
| P2-8 | `reload_from_disk`/`convertIndentation` 走 `replaceAll` 但不清 undo/redo → Ctrl+Z 在**新内容**上重放旧偏移（凭空插回已删除文本），转换本身不可撤销 | `actions.zig:629-639`、`editor_manager.zig:469`、`editor.zig:1315-1330` | 加 `Editor.clearHistory()` 并在所有 replaceAll 调用点调用 + 光标归位 |
| P2-9 | 键位转录缺口（focus 默认表里有、这里没有）：Ctrl+Shift+Alt+N/W、Ctrl+Shift+Delete/Backspace、Ctrl+,、Ctrl+Shift+↑/↓、Ctrl+F8/Shift+Ctrl+F8、Alt+Shift+Ctrl+I；另有自创 `ctrlAlt('A')`/`ctrlAlt('N')`（`keymap.zig:162/167`）与 AltGr 冲突（欧文键盘打字会触发全选/新开实例） | `keymap.zig:154-257` | 补齐/对齐；删掉与 AltGr 冲突的自创绑定 |
| P2-10 | 正则递归上限 8192 帧 ≈ UI 线程 1MB 栈；且上限本身从未被测试触及；`[`类模式`]` 语法错误路径泄漏 Class（M9 测试用的是无类模式，抓不到）；`E.gen` OOM 时 `prog` 泄漏 | `regex.zig:55-58/120-123/324-332` | 上限降到实测可承受值（如 1024）+ 空体量词守卫；class 所有权收到 Parser 里；补 `"[a-z])"` 泄漏测试 |
| P2-11 | 全部替换静默停在 1024 个匹配（注释却承诺 every occurrence） | `overlay.zig:494-515` | 动态数组或显式"已截断"提示（搜索路径已有 truncated 语义） |
| P2-12 | 折行模式下每个光标都要从 `scroll_line` 逐行折行走到光标行（可达 64 个光标）→ 大文件单帧百万行级工作量、界面冻结 | `paint.zig:995-1004` + `:404-427` | 折行模式先做"行号是否在可见范围"的 O(1) 剪枝，再算视觉行 |
| P2-13 | config 键位行用**单个空格**分隔会被静默丢弃（focus 用 `split_from_right_by_any` 接受） | `config.zig:168-187` | 按最后一个空白串切分；丢弃时给 trace |
| P2-14 | Tab 渲染为 4em（≈6.7 列）而非 `tab_size` 列；且每段 brush run 一次 DrawString 会**重锚** tab stop，而光标/选区 x 来自整行前缀测量 → 含制表符的行字形与光标错位 | `render.zig:1131-1135`、`render/text.zig:470`、`paint.zig:758-760` | 绘制/测量前把 tab 展开为空格（focus 模型），或整行单次 DrawString + stop = `tab_size*char_advance` |
| P2-15 | 拖选到边界时不自动滚动：`mouseMove` 里 `ensureCursorVisible` 在 `clampScroll` **之前**（与 `afterEdit` 修好的顺序相反），tween 目标被 `syncScrollPx` 清掉 | `widgets/editors.zig:694-699` | 交换两行顺序（与 `editor_manager.zig:102-111` 一致），并给拖选补回归 |
| P2-16 | `.json` 被前面的 `js` 条目抢先，专用 json 语言是死代码（`true/false/null` 不着色） | `langs_data.zig:26-27` | 从 js 的 exts 里删掉 `.json` |
| P2-17 | 多光标上限 64 无任何提示（Ctrl+Shift+A / Alt+Shift+I 在大选区上静默只改 64 处） | `editor.zig:108-118` | 加 `MAX_CURSORS` 常量 + 触顶通知 |
| P2-18 | `dirOfPath` 把 UTF-8 路径按字节 1:1 拷进 UTF-16 缓冲且不判界 → 非 ASCII 目录下 Ctrl+P / Ctrl+Shift+F 静默无结果（并可能写穿 1024 单元栈缓冲）；`getCurrentDirectory` 返回值当长度用（Win32 会返回**所需**长度）可越界写 | `search.zig:386-422`、`:336-341/390/471-476` | `utf8ToUtf16Le` + 长度校验，返回 0 视为"无根目录"（不要退回 cwd） |
| P2-19 | `Buffer.insert` 在行索引重建失败前就已改内容，调用方 `catch {}` → 行索引与内容不再自洽，后续 `at()` 无界索引可能越界读 | `buffer.zig:84-94` vs `:104-108` | 与 deleteRange 统一：先预留索引容量再改内容，或失败即 panic |
| P2-20 | 构建面板按 300 字节切行可能切断 UTF-8；状态栏 `bufPrint` 失败时整段（文件名/脏标记/磁盘修改提示/行数）**整块消失** | `paint.zig:1254`、`:1287-1293` | 退回字符边界；右侧文本量算长度或退化为只显示行数 |

---

## P3 — 资源 / 性能 / 工程与验证可信度

| # | 问题 | 位置 | 修法 |
|---|---|---|---|
| P3-1 | 每次构建泄漏一个命名管道实例 + 句柄：`out_read` 从不关闭；spawn 的各错误路径也不关 4 个句柄 | `build.zig:254/318/329-337`、`:270-300` | 补 `defer closeHandle(spawned.out_read)` 与 `errdefer` |
| P3-2 | `makeResources` 错误路径泄漏私有字体集合/FontFamily/StringFormat（主题预览每次方向键都会重入） | `render.zig:1110-1128` | 每个对象 `errdefer`，或创建即挂到 self 交由 `releaseResources` 管 |
| P3-3 |  **102 处 `catch {}`**（`actions.zig` 47、`widgets/editors.zig` 23、`editor_manager.zig` 9…）把用户可见失败吞掉（保存、打开、剪贴板、导入、撤销） | 全库 | 分三类处理：用户可见的转 notify、可恢复的重试、真正无关紧要的加注释并收敛成 `catch |_| {}` 约定 |
| P3-4 | `file_io.shrinkExact` 的 realloc 失败分支返回**子切片**，与同文件 `loadFile:48-62` 明确写的"分配长度必须匹配否则触发分配器 canary"策略自相矛盾 | `file_io.zig:294-300` | 复制到精确新分配（照 `loadFile` 的写法） |
| P3-5 | `listFilesRecursive` 每个 `try` 失败都会漏掉已积累的 list 与 child | `file_io.zig:165-236` | `errdefer list.deinit` / 逐项释放 |
| P3-6 | 重复常量 `async_load_threshold = 512*1024` 两处 | `main.zig:187`、`editor_manager.zig:29` | 收进一个模块 |
| P3-7 | 验证链路可信度：① `check_layers.ps1` 的 hard-C 对 `src/widgets/` 是**空规则**（`$upRules['widgets'] = @()`），而 widgets 下有 84 处向上 import → README:992/1010 的"hard-C 无上向 import"对该层无意义；② `check_claims` A2a-c 只匹配 check_layers 的**打印文本**，两层同时失效；③ 无测试数量守卫（删一个 `@import` 静默少一批测试，69/69→60/60 无人发现）；④ newest 回归测试其实在 `test-render` 而非 README 所说的 `zig build test`（`test_all.zig` 不含 `main.zig`） | `tools/check_layers.ps1:94-98`、`tools/check_claims.ps1:49-58/87-93`、`src/test_all.zig:5-20`、`README.md:81-83` | 补 widgets 规则或明确豁免并写进 README；check_claims 改为自己重算计数；加 `check_counts.ps1`；README 更正命令名 |
| P3-8 | 驱动可靠性：`_regctl.ps1` 无 exe 新鲜度校验（改了源码仍跑旧 exe 报 PASS，正是 FINDINGS #5 的坑）、`-NoAssert` 可把失败变成功、`gk-alive` 是无条件 `Assert-Ok`（打印 alive=False 也算通过）、`Get-DiffCount` 把无法解析的 diff 当"无变化"、`repro_csF.ps1` 永远 exit 0（无法用它判定 Ctrl+Shift+F 卡死是否复现） | `tools/_regctl.ps1:99-103/205-210/454/911/943-953`、`tools/repro_csF.ps1:67-79` | 加新鲜度比较；要求每场景 `ok>=1`；删 `-NoAssert`；`gk-alive` 按 `HasExited` 分支；diff 无法解析即失败；repro 脚本按结果给退出码 |
| P3-9 | 文档漂移：`README.md:949` 仍写 `zig build` 是 Debug（实际默认 ReleaseFast）；`README.md:96` "38/38" 与今天 `check_claims` 的 39/39 不符；`REMAINING-WORK.md:143` 写 12 个场景（实际 13）；`FINDINGS #5` 引 `app.zig:21`（实际 `:24`）；`README.md:1047` 说回车自动缩进已验证（今天回车根本不换行） | 各处 | 数字改为"命令 + 当场输出"，避免写死计数 |
| P3-10 | `build.zig:56-57` 注释宣称标题栏有构建时间戳，实际是硬编码 `build_stamp = "c9-render-abstraction"`（`app.zig:24`），而 `check_claims` A6a 又把该字面量钉住 —— 修 FINDINGS #5 反而会让审计变红 | `build.zig:56-57`、`tools/check_claims.ps1:81` | 真做 `addOptions` 注入，或删注释；A6a 改成断言"不是该字面量" |
| P3-11 | 测试空白（按风险排序）：`convertToUtf8` 全分支 0 测试（编码损坏=数据丢失类）；`search.zig` 560+ 行 0 测试；`editor_manager.zig` 0 测试（saveFile/checkDiskModification/session）；undo/redo 仅 3 个测试且无 redo；`config.zig` 仅 2 个解析测试；build 面板进程启动/超时/kill 无测试 | — | 按本报告 P0/P1 修复时同步补"红/绿"用例（每条修复都要有能变红的断言） |

---

## 建议落地顺序

**批次 0（今天，各 1 行）**：P0-1 Enter 键位、P0-2 `'\n'`→`'\t'`、P1-1a `_FORTIFY_SOURCE=0`、
P1-2 `tab_size` 钳制。前两个是"用一下就坏"，后两个是"审计/崩溃"门槛。

**批次 1（数据安全链）**：P0-4 剪贴板精确分配（copy+paste 两侧）、P0-5 保存失败提示、
P0-6 退出未保存保护（统一 `requestQuit()`）、P1-6 剪贴板判界顺序。每条都补一个会变红的测试。

**批次 2（内存安全）**：P0-7 replaceAll 先分配后释放、P0-8 nextOccurrence 容量、
P0-9 命中/测量按码点、P0-10 watermark、P2-19 insert 原子性。

**批次 3（进程/线程/跨进程序列）**：P1-4 build kill 与超时兜底、P1-5 joinAsyncLoad、
P1-7 鼠标坐标符号、P1-8 D2D 回退与释放。

**批次 4（正确性）**：P2-1 高亮语言、P2-2 面板索引、P2-4 Tab 语义、P2-5 和弦失效、
P2-6 构建面板尾部、P2-7 异步编码、P2-8 undo 清理、P2-3 正则。

**批次 5（工程/验证）**：P1-1b 测试 optimize 独立、P3-7 分层/计数守卫、P3-8 驱动新鲜度与退出码、
P3-9 文档计数。

**验收口径建议（写进 README 流程）**：
1. `zig fmt --check src`；
2. `zig build test -Doptimize=ReleaseSafe`（安全构建，必须绿）；
3. `zig build test-render -Doptimize=ReleaseSafe`；
4. `zig build`（ReleaseFast 发行二进制）；
5. `tools/check_layers.ps1`（**严格模式**，不要 `-Baseline`）+ `tools/check_claims.ps1` + `tools/run_scenarios.ps1`。

---

## 未验证 / 低置信度清单（改动前请先确认）

- 【子审】P0-3 sortLines、P0-8 nextOccurrence、P0-9 命中测试、P0-10 watermark、P1-7 鼠标坐标、
  P1-8 D2D 回退、P2-2/3/4/5/6/10/11/12/13/14/15/18 的具体现象均为**读码推理**，未逐条运行复现；
  引用的行号与代码片段可直接复核。
- 【子审】`CreateSwapChainForHwnd` 失败、`AssignProcessToJobObject` 失败、`getCurrentDirectory` 超长
  这些**前置条件**没能在本机构造；本报告对这些条目的结论是"缺回退/缺校验"，不是"今天就必崩"。
- 【读码】P1-4/P1-5 的触发路径（子进程存活 + 关窗）未实机复现；症状（进程不退、栈上写）为推理。
- 【实测】0.1/0.2/0.3 是本次唯一"跑出来的"结论：Enter 探针、ReleaseFast/Debug/ReleaseSafe 三种构建对照、
  `_FORTIFY_SOURCE=0` 四组对照实验、以及加该行后 ReleaseSafe 下 69/69 + 86/86。
  所有实验都在 `%TEMP%\fz_rs` 的**副本**里做，仓库源码未被修改。

---

## 附录：本次新增的可复用回归资产（建议提进仓库）

1. `test "plain characters typed in an editor press Enter and get a newline"`
   —— 投 `WM_KEYDOWN VK_RETURN` + `WM_CHAR 0x0D`，断言 `lineCount()+1` 与自动缩进内容（覆盖 P0-1）。
2. `test "convert indentation to tabs emits tabs"` —— 断言 `"    a\n"` → `"\ta\n"`（覆盖 P0-2）。
3. `test "sort lines keeps the trailing newline"`（覆盖 P0-3）。
4. `test "copy of a selection larger than 64 KiB is not truncated"`（覆盖 P0-4）。
5. `test "save failure surfaces a notification"` —— 只读文件上 `saveFile` 后断言 notify 非空（覆盖 P0-5）。
6. `test "quitting with a dirty buffer asks first"`（覆盖 P0-6）。
7. `test "replaceAll failure leaves the buffer usable"`（覆盖 P0-7，可注入失败分配器）。
8. `test "hit test never returns a column inside a UTF-8 sequence"` —— 用 `"😀漢"` 逐像素 x 扫描（覆盖 P0-9）。
9. `tools/check_counts.ps1` —— 统计两个测试根的 `test` 数量并与 METRICS 记录比对（覆盖 P3-7③）。
