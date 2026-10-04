# focusZ (Zig + GDI+)

## Zig 0.17.0 工具链

当前构建要求 **Zig 0.17.0**，Windows 原生平台及 GDI+/D2D 双后端保持不变。
迁移依据：[0.17.0 发布说明](https://ziglang.org/download/0.17.0/release-notes.html)。
下方历史记录中的 0.16 构建命令与 API 说明不代表当前工具链。

- `@cImport` 已移除：原预处理定义与头文件移入 `src/c.h`，`build.zig`
  使用官方 `translate-c` 包生成 `win32` 模块；`src/c.zig` 保留统一导入门面。
  显式启用 `default_init`，保持原 C 结构体字段的零初始化行为。程序和测试
  分别使用自身优化级别的绑定，所有源码共享同一组 C 类型。
- `build.zig.zon` 固定兼容 0.17 的 `translate-c` 提交与内容哈希，避免跟随
  已升级到 0.18 开发版的上游 main。首次构建需要获取它及其 Aro 依赖；
  `zig-pkg/` 是 0.17 的本地依赖缓存，不纳入版本控制。
- 构建 API 改用 `std.lang.Optimize` 与小写 `debug/safe/fast/small`；
  `zig build run -- ...` 改由 `addPassthruArgs` 转发参数。
- 枚举反射改用 `field_names`；堆分配格式化改用 `Allocator.print`；
  枚举整数转换改用 `@backingInt` / `@fromBackingInt`，主分配器改用
  `SafeAllocator`；已移除的数组重复语法由 `@splat` / 编译期测试文本构造替代。
- `@bitCast` 已审计：项目现有调用均为标量整数/浮点转换，不涉及此次改变
  语义的数组、向量或被禁止的 extern struct/union 转换。
- Windows 图标资源编译 API 在 0.17 仅被弃用、尚未移除，本轮保留；未来
  升级 0.18 时再迁移外部资源编译包。

```sh
zig version                         # 应为 0.17.0；多版本共存时用该版本完整路径
zig build                           # fast，产物 zig-out/bin/focusZ.exe
zig build -Doptimize=debug           # 调试构建
zig build -Doptimize=safe            # 安全检查构建
zig build test test-render           # 测试默认 safe，与主程序优化级别独立
zig build run -- --bench             # 验证运行参数转发并执行性能基准
zig fmt --check build.zig build.zig.zon src
```

若冷启动获取依赖时报 `HttpConnectionClosing` 或旧全局包缓存解包后哈希不匹配，
可使用 Windows 备用引导流程（需要系统 `curl.exe` 和 `tar.exe`）：

```powershell
# $zig 可设为 Zig 0.17.0 的 zig.exe 完整路径；不需要修改系统 PATH。
$zig = 'zig'
.\tools\bootstrap-zig-deps.ps1 -Zig $zig
& $zig build
```

脚本从两级 `build.zig.zon` 读取锁定提交和哈希，下载官方提交归档，
校验归档及解包目录的 Zig 内容哈希，再填充 `zig-pkg/`。它不会覆盖已有的
无效包缓存；遇到此情况会给出路径，供人工移走后重试。该流程仍需网络，
不代表项目已供应商化或支持无依赖缓存的离线构建。

本次迁移验证：fast/debug 构建通过，单元测试 **120/120**，渲染测试
**143/143**，`run -- --bench` 通过，`check_layers` PASS，`check_claims`
**45/45**。备用脚本已在空依赖目录完成下载、双重哈希校验及构建验证。
当前 Windows 工作区文件为 CRLF，直接 `zig fmt --check` 会将行尾差异报为
需要格式化；只读归一化为 LF 后，63 个 Zig/ZON 文件的格式内容检查全部通过，
本轮未做全库行尾重写。

## Linux 移植第 1 步：strip 缓存像素化（2026-09-27）

Linux 移植评估（见对话归档）的第 1 步：**strip 缓存的规范表示从原生
位图对象改为像素缓冲**。此前 StripEntry 持有 GDI+ GpBitmap /
D2D ID2D1Bitmap1（后端类型化，软件合成器无法消费）；现在：

- **pixels（[]u32，预乘 ARGB，pitch==w）是规范数据**——Linux 软件
  后端可直接 memcpy/blend 消费，测试可直接断言墨迹
- **view 是后端派生的 blit 优化**：GDI+ 用 GdipCreateBitmapFromScan0
  **零拷贝包**像素缓冲；D2D 在 store 时一次 CreateBitmap 上传，
  之后逐帧 DrawBitmap 与旧路径等价
- storeStrip 流程：画入原生 scratch → 读回像素（GDI+ LockBits /
  D2D CPU_READ staging + Map，复用 readbackPixelsD2d 习语）→ 释放
  scratch → 从像素派生 view。像素化失败（~never：OOM/LockBits/Map）
  回落缓存原生 scratch——行不丢，该条目暂失可移植性
- 释放顺序不变量：view 先于 pixels（GDI+ view 可能别名像素）
- strip 缓冲用 c_allocator（进程级生命周期，与被替换的 GDI 对象
  同为非跟踪分配）

**测试门**：strip cache entries are pixel buffers——双后端画 pane 后
逐条断言 pixels 非空且含墨迹、无一回落原生路径。**注入档案**：禁用
两个 pixelize → 测试实红（backend 0: 0/8 pixelized）→ 恢复全绿。

验证：test 101/101（+1 strips 单元测试）、test-render 147/147
（+1，滚动帧/strip 相关既有断言全过——像素化 blit 与原生 blit 视觉
等价）、check_claims 45/45、check_layers PASS、fmt 零违规；exe 同步。

## 主字体切换：Fira Code → Cascadia Mono（2026-09-27）

内嵌字体改为 **Cascadia Mono**（OFL，microsoft/cascadia-code，取自
系统 C:\Windows\Fonts\CascadiaMono.ttf）：选 **Mono** 变体而非 Code
——无连字，逐码点 advance 数学无需连字特例（等宽测量快路径的 A/B
等值断言从「连字对恰好总宽相等」的经验命题变为构造性成立）。

改动面：embed 资产换名（fira_code_ttf → cascadia_mono_ttf）、
DWrite 家族候选表收敛为单条 "Cascadia Mono"、GDI+ 回退族名 4 处
调用点（main/notify/palette/theme_manager）与 21 处测试从
Consolas 改为 Cascadia Mono——GDI+ 回退与内嵌字体的度量从此一致
（此前 Consolas 回退与内嵌 Fira Code 度量不同）。中文字形仍走系统
回退链（微软雅黑→Noto→宋体→日韩兜底），不受影响。

验证：test 100/100、test-render 143/143（mono 快路径/CJK 行网格/
滚动帧自洽全过——换字体零回归）、check_claims 45/45、check_layers
PASS、fmt 零违规；exe 同步；安装包 1.0.1 重建。

## i18n（中/英）+ Windows 安装包（2026-09-27）

**界面本地化**：`src/i18n.zig` 单表双语（en/zh-Hans），覆盖对话框
（保存/不保存/取消/覆盖、关闭/退出/覆盖冲突三组问答）、overlay 输入
提示（查找/替换/跳转行/Y-N 确认）、palette 提示（打开/搜索/项目/
主题/语言/界面语言）、状态栏（行列/多光标）、构建面板标题（含
Ctrl+B/F4 快捷键提示的中文化）、全部 notify（保存/构建/主题/撤销
丢弃/光标上限/替换上限等 19 处，含动态格式串）。表规则：每键两种
语言的占位符集合一致（复数用独立词键组合）；`bufFmt` 运行时迷你
格式器（std.fmt 要求 comptime 格式串，本地化模板是数据）。

**默认语言**：系统 UI 语言（GetUserDefaultUILanguage 主语言 0x04=
中文，否则回退英语）。用户选择持久化于 `focused.lang`（跟随
focused.theme 约定）。

**语言选项**：palette 新增 `ui_langs` 模式（跟随系统/English/中文），
命令 `choose_interface_language` 可入键位表。对话框按钮键位（Y/S/D/
N/C/O/Esc）与文字解耦——标签本地化、助记不变。

**安装包**：`installer/focusz.iss`（Inno Setup 6）+ `tools/make-
installer.ps1`。产物 `installer/focusZ-<ver>-setup.exe`（~2.7MB）：
自包含 exe（Fira Code 内嵌）+ themes/ + README，开始菜单/桌面图标，
卸载器；应用目录授 Users 写权限（focused.session/theme/lang 运行时
落在 exe 旁）。安装向导本身仅英文（简中 .isl 非官方不随包分发，加回
方法见 iss 注释）。

**验证**：test 99/99（+3：表完整性/占位符奇偶/解析回环）、
test-render 142/142（按钮默认英文标签保底，语言切换运行时刷新）、
check_claims 45/45（A1b/A1c/B1d 三断言随文案搬入 i18n 表更新绑定）、
check_layers PASS、fmt 零违规。

## 第七轮整改：acceptance-r6 报告整改 + 遗留节重建（2026-09-25）

按 `docs/reviews/2026-09-25-fixes-acceptance-r6.md`（对 0daab4f 的复核：
不通过——但工程主体落地扎实；败于休眠 P0 redo 反转 + 声明三重失实 +
P2 批）整改，一笔提交。构建戳保持 d2-scc-dag。

**P0 redo 方向反转（初始提交遗留，八轮首见）**：undo 镜像入 redo 栈时
翻转 kind 而 applyRedoOne 按原语义正向应用——每次成功 redo 执行反向
操作（撤销插入后 redo 吃邻字节 / 撤销删除后 redo 重复注入）。修复：
镜像保 kind，redo 回推同语义；主审双 repro 进测试门。
**注入档案**：翻回翻转写法 → 两条 redo 测试实红 → 恢复全绿。

**P1×3**：
- 2780 一词修（`sibling.clearUndoRedo()` → `a.clearUndoRedo()`——
  reload 清活动侧，兄弟靠守卫）。**注入档案**：删 undo 入口守卫 →
  2741 与修好的 2780 **双红**——该测试从空转转为真门；
- 通知体系重接：cursor_overflow 置位**三个真实入口**（insertTextMulti /
  deleteAtAllCursors / alignCursors——打字/退格/对齐；moveAllVertical
  亦置位但该函数尚未接线，为占位——方向键移动本就不处理多光标，
  r7 复核更正），消费单一汇点 afterEdit（execute 尾部与全部文本
  输入路径都经过）；totalCursorCount 克隆删除；空账本遇漂移不再
  弹「history dropped」假通知；
- 上一轮「全项落地」标题与 ≥10 项三无（未修+未登记+未复审）——本节
  自带遗留节如实登记（见下）。

**P2×5**：驱逐改整组切片（capLedger 抽出，关闭组不再被切半——组头
驱逐=Ctrl+Z 静默半组；顺带 redo_stack 首次纳入容量上限）；
checkForeignDrift 焚账保组（保存/恢复 undo_group，复合操作不再散组
化——**注入档案**：删保组两行 → 保组测试实红）；buffer.insert 自增
后移到 ensureGap 之后、deleteRange no-op 早退不自增（OOM/no-op 不再
毒化 serial）；BMP 折叠改 **UTF-16 码元**比较（旧实现折的是 UTF-8
字节——Latin-1 大小写对差异在续字节，折叠分支全是死代码）；reload/
convert 夹紧改码点边界（clampToCodepoint，Buffer.at 转 pub）。

**P3 杂项**：toggle_block_comment 死守卫删除；路径折叠文档归位到
utf16UnitUpper；undo/redo 逐步置 dirty（组中段 OOM 不再漏标）；B1b-B1f
check_claims 断言 6 条（45/45）绑定**读取点**而非出现计数。

**注入档案汇总（r6 §六-5 强制项，本轮全部执行并留档于本节）**：
①翻回 redo 镜像翻转 → 2 红；②删 drift 保组 → 1 红；③删 undo 入口
守卫 → 2741/2780 双红。三组注入后均恢复、全绿复跑。

**验证**：zig build test 96/96（+5：redo×2、保组、空账本、>cap 组
undo/redo 双侧整组传输）；test-render 138/138（+5 同批）；check_claims
45/45（+6 绑定读取点）；check_layers PASS；根目录 exe 已同步（sha256
一致）。自检补漏一处：回填侧容量豁免最初写成 0——undo 超大组会在
中途把「正在构建的同一组」整组逐掉（redo 侧半组截断），改为豁免
edit.group（尾组语义）并以双侧整组传输测试钉住。

**遗留节（如实登记，未修项）**：
- 多光标纵向移动缺失（moveAllVertical 从未接线，方向键只动主光
  标——r7 复核确认的存量功能缺口；置位已占位，接线即生效）；
- >1023 UTF-16 单位路径的大小写改名守卫回退精确比较（r2 场景残留）；
- reload/convert 只复位/夹紧活动侧编辑器——分屏兄弟 dirty/游标悬置
  （展示级）；
- 显示级定长截断族未收口：错误表 256 / 折行段 256 / 高亮 64 / 绘制
  光标 64（[N]T 清点按消费侧损害分级后的显示级清单）；
- toUtf16Z catch return 静默族：>1023 单位路径 reload/save 零反馈；
- 三条通知（history dropped / cursor limit / match limit）无
  FOCUSZ_TRACE 断言（notify 在 hwnd==null 的无头测试零副作用）；
- u32 组号绕回（2^32 次组分配，理论不可达）；
- replaceNext 匹配探针只比 needle 前 256 字节（>256 needle 漏替换）；
- alignCursors 三个语义缺陷（视觉列/同行冲突/游标回写——需视觉列
  模型，独立批次重写）+ caller 侧 OOM 静默；
- 组配对审计（error/早退路径的 begin/endUndoGroup 泄漏矩阵）未制度化
  ——本轮移动多处 return 位置，抽查未中雷。

## 第六轮整改：acceptance-r5 报告全项落地（2026-09-24）

按 `docs/reviews/2026-09-24-fixes-acceptance-r5.md`（对 fde3c31 的复核：
**整改不通过**——守卫写入但两头失效：P0 删除假阳性 + P1 洗白；P1×4 +
P2×8 + P3×11）整改，一笔提交（0daab4f）。构建戳保持 d2-scc-dag。

**P0 删除假阳性**：deleteRangeRecorded 是全库唯一「先记账后变异」的
pushUndo 调用点——pushUndo 尾部重同步记下删除**前**的 serial，每次
退格/删除/剪切后第一次 Ctrl+Z 焚毁全部 undo 历史且不回滚。一行修
（deleteRange 后补重同步）+ 删除→undo 行为测试（r5 主审 repro 原文），
注入缺陷实红。

**P1-2 洗白**：pushUndo 尾部重同步无条件——兄弟变异后本侧再敲一键，
漂移被覆盖，Ctrl+Z 按陈旧 offset 回放（r3 P1 原始损坏路径换形态存活）。
**守卫重设计**：漂移检查下沉到五个编辑原语入口（insertText/
deleteRangeRecorded/insertAt/insertTextMulti/alignCursors，变异之前），
外来漂移在下次自身编辑前焚陈账本、新账干净开始；pushUndo 保持只写
不读。交错序列测试含**第二次 undo 断言**（陈旧记录不得回放——正是
r4 遗漏的断言），注入缺陷实红。

**P1-3 驱逐全清回归**：r4 重写使 standalone 第 4097 次击键整栈清空。
改回前缀滚动窗口（O(n) 单次搬移）：standalone 逐最旧、刚 push 的记录
存活尾部；打开组豁免保留（尾部 run 不动）。4097 击键与关闭大组后
击键两场景测试钉住 len==cap 与整组回退。

**P1-4/5 截断补漏**：toggle_block_comment 选区 >32000 改拒绝+notify
（原截断拷贝接 deleteSelection 整删=数据丢失级，[N]T 清点漏项）；
64 光标通知从 align_cursos 动作下沉到 insertTextMulti/alignCursors
原语（cursor_overflow 标志）——打字/退格/移动主场景全覆盖。

**P2×8**：buffer.replaceAll 自增后移（OOM 不毒化 serial）；replaceNext
前清游标；回放 per-step 重同步+组容量预留移到 pop 前+applyRedoOne 对称
mirror；replaceAll 零命中早退（保游标与历史——r4 修复删掉 count 门控
造成回归）；守卫命中置 history_dropped 标志经动作层 notify。

**P3**：1024 off-by-one 改 match_overflow 标志；字段文档对齐（pushUndo
只写不读）；**测试门效修复**——2780 删手动 clearUndoRedo（守卫自己
干活）、2808 改断言 len==4500+整组回退（旧断言在未修代码上同样通过）。

**新行为测试全部进 zig build test**（r5 §七-8 流程要求）：91/91
（+6），两处注入缺陷（P0 resync 行、P1-2 入口检查）分别实红验证。

**验证**：zig build test 91/91；test-render 133/133；exe 通过；
check_claims 39/39；check_layers PASS；根目录 exe 已同步。

## 第五轮整改：acceptance-r4 报告全项落地（2026-09-24）

按 `docs/reviews/2026-09-24-fixes-acceptance-r4.md`（对 4f5ee55 的复核：
**整改不通过**——P0 假修 + P1×4 + P2×5 + P3×11）整改，一笔提交（fde3c31）。
构建戳保持 d2-scc-dag。

**P0 承认与修正**：r3 声称的 edit_serial 漂移守卫是**假修**——
last_seen_serial 全库 3 处全为写入、零读取，undo/redo 入口无漂移检查，
commit message/README/字段文档三处失实。本轮把守卫真正写进去：
undo()/redo() 入口比较漂移即 clearUndoRedo 并 return；pushUndo 尾部/
undo·redo 尾部重同步；读取点 grep = 2（此前 0）。

**行为测试（注入缺陷自证变红）**：共享 buffer 三态测试（A 记账→B 变异
→A.undo 清账本且文本无损——**注入缺陷移除守卫后实红验证后恢复**）；
reload 替换→兄弟窗格守卫 no-op；4500 条单组驱逐豁免。这批测试是本批
修复的门——r4 报告指出三道门对本批断言数为零正是 P0 共存的原因。

**P1 截断族**：多光标 64 上限→totalCursorCount>64 通知；replaceAll
1024 匹配→count==starts.len 通知「later matches skipped」。全库 [N]T
定长缓冲清点：256 文本字段已被 field 码点边界保护、路径/工作缓冲有
明确容量语义，两个静默截断（64/1024）已收口。

**P2×5**：replaceAll 前清 extra_cursors（begin 嵌套+多光标文本损坏
双修）；容量驱逐整组豁免；回放路径组容量预留+dupe errdefer；
alignCursors 零垫早退。

**P3**：reload/convert 改 catch return（失败保账本/元数据/dirty——
r3 的「清栈后移」语义 no-op 修正为真语义）；reload 复位 dirty；缩短后
夹紧游标；move 守卫 Unicode BMP 折叠+大小写改名改写槽内 path；元数据
随成功门控。

**遗留（如实列出）**：P2-9 alignCursors 视觉列/同行冲突/游标回写三
语义缺陷（本轮只修了零垫门控——完整重写需要视觉列模型，独立批次）；
P2-10 alignCursors 批内 OOM 的 caller 侧通知；P3-d 完整 NTFS upcase
表（BMP 折叠为近似）；P3-i next_group u32 绕回（理论性）；P3-j undo
UX 不对称；P3-k 新通知的无头断言（FOCUSZ_TRACE 场景层）；check_claims
对本批声明的断言绑定（读取点正则而非计数）。

**验证**：zig build test 85/85；zig build test-render 127/127（+3 行为
测试，注入缺陷自证）；zig build exe 通过；check_claims 39/39；
check_layers PASS；根目录 exe 已同步。

## 第四轮整改：acceptance-r3 报告全项落地（2026-09-24）

按 `docs/reviews/2026-09-24-fixes-acceptance-r3.md`（对 eb92029+b19b5da
的复核：P1×1 + P2×2 + P3×7，全部主审亲验）整改，一笔提交。构建戳保持
d2-scc-dag。

**P1×1 共享 buffer 的 undo 分账（历轮全部漏掉）**：splitPane 的分屏
副本与原编辑器共享同一 *Buffer，而 undo 账本是 Editor 字段——跨窗格
Ctrl+Z 按过期 offset 回放、静默篡改共享文本，Ctrl+S 即落盘持久化。
落地报告推荐的 **Buffer.edit_serial 漂移守卫**：Editor 记录
last_seen_serial（pushUndo 尾部/undo·redo 尾部/clearUndoRedo/init 四
处刷新）；undo/redo 入口发现漂移即 clearUndoRedo 丢弃陈旧账本；
pushUndo 尾部重同步使自身变异不误触发。一处守卫同时封死三条路径：
跨窗格编辑、reload 只清活动侧、convertIndentation 只清活动侧——
**反向审计枚举单位随之升级为 buffer × 持有它的全部编辑器**。

**P2×2**：
- alignCursors：record dupe 提前到 buffer.insert 之前（r2 修复在
  OOM 路径留有「已应用未记录」活口）；reserveUndo 加 count 参数，
  按 idx_count 预留 N 槽（旧 `reserve()` 只预留 1 槽却 push 最多
  N-1 次，第 2 条起 OOM 命中 unreachable；idx_count 化石转正）；
- clearUndoRedo 只清活动编辑器——由 P1 守卫一并覆盖，无需逐槽遍历。

**P3×7**：
- move 同路径守卫改大小写无关（std.ascii.eqlIgnoreCase——NTFS 下
  "README.txt" vs "readme.txt" 是同一文件，旧守卫可绕过后删除唯一
  副本）；
- clearUndoRedo 补 clearExtraCursors（陈旧 offset 游标与陈旧账本
  同生命周期）；
- reload/convertIndentation 的 clearUndoRedo 后移到 replaceAll 成功
  之后（原先清后换在 OOM 时白焚历史——replaceAll 本身是原子替换，
  失败时缓冲原样，账本仍有效）；
- overlay.replaceAll 批内 OOM 补通知「partially completed」+ 批后
  clearExtraCursors（count>0 门控）；
- overlay.replaceAll 函数头文档对齐实现（整批一组，非「每替换一步」
 ——旧文档是化石）；
- close_other 提示条件改「跳过了脏槽」（原 !closed_any 在分屏兄弟
 场景误报）；
- notify doc 笔误（\`text\`\`text\`)已在上轮修正（r3 观察滞后）。

**反向审计（矩阵枚举）**：buffer.insert/deleteRange/replaceAll 全部
调用点反向枚举——actions reload ✓（清栈+后移）、editor_manager
convertIndentation ✓（清栈+后移）、editor 五组内部 ✓（reserveUndo
原子化+last_seen 刷新）、undo.zig 回放 ✓（合法——undo/redo 本身就
是账本消费）、overlay/palette/paint ✓（只读或经 editor 方法）——
单编辑器视角无遗漏；跨编辑器维度由 serial 守卫结构性收口。

**验证**：zig build test 85/85；zig build test-render 124/124；zig
build exe 通过；check_claims 39/39；check_layers PASS；根目录 exe
已同步。

## 第三轮整改：acceptance-r2 报告全项落地（2026-09-24）

按 `docs/reviews/2026-09-24-fixes-acceptance-r2.md`（对 ea8853b+b19b5da
的复核：P1×1 + P2×3 + P3×11 + 流程批评）整改，一笔提交（eb92029）。
构建戳保持 d2-scc-dag。

**P1×1**：alignCursors 是**第五条**无记账变异路径（Alt+A 对齐后
Ctrl+Z 按过期 offset 回放、静默篡改文本）——beginUndoGroup + reserve
Undo + 逐光标 push 补记账，一次 Ctrl+Z 整步撤销。

**P2×3**：
- regex \d/\w/\s 捷径分支纳入 Parser.classes 追踪（此前只追
  parseClass 侧，\d( 等失败模式泄漏）；succeeded 标志移到最后一笔
  try 之后（toOwnedSlice OOM 时已追踪 classes 反而不释放）；
- palette 标签截断改调 notify.truncateCodepoint（原手写边界检查查的
  是被包含字节——notify 上上轮修掉的同一 bug 形态复刻）；
- 应答链测试补强：内容交叉错开（buffer=modified / disk=external）使
  内容断言咬合；补 dirty 位断言（验证员注入历史 bug 仍全绿的失明
  断言）；补 Cancel 分支（不写盘、槽保持 dirty）。

**P3**：move_current_file 补 picked==path 守卫（同路径=纯保存，不再
deleteFile 删掉刚保存的文件）；reload_from_disk 清 undo/redo 栈
（clearUndoRedo 新 API）；convertIndentation 同病同修；multicursor
reserveUndo 前移到 dupe 之前；closeOverlay 四份内联拷贝收敛到状态根
（含漏清 len 的第 5 份变体）；close_other/keep_editor 全脏时 notify
提示（与 close_all 对称）；notify doc 笔误；死 import 复扫清除。

**反向审计（终结「第 N 条路径」发现模式）**：从 buffer.insert/
deleteRange/replaceAll 全部调用点反向枚举——actions reload ✓（清栈）、
editor_manager convertIndentation ✓（清栈）、editor 五组内部 ✓
（reserveUndo 原子化）、undo.zig 回放 ✓（合法）、overlay ✓（经
editor 方法）、palette ✓、paint ✓（只读）——无遗漏路径。

**SCC**：overlay↔editor_manager 行为互环已于 b19b5da 断开；Tarjan
剩余 4 环全为组↔根/兄弟 decl-alias 类型环（README 修订后的认可形态）。

**验证**：zig build test 85/85；zig build test-render 122 过 + 2 环境
跳过（剪贴板探针）；zig build exe 通过；check_claims 39/39；
check_layers PASS；根目录 exe 已同步。

## 验收整改：fixes-acceptance 报告全项落地（2026-09-24）

按 `docs/reviews/2026-09-24-fixes-acceptance.md`（对 6be6483 的全项验收：
P1 3/3 过、P2 5 过 1 保留 1 退回、P3「清单全项」判不实）整改，一笔提交
（ea8853b）。构建戳保持 d2-scc-dag。

**退回项重修**：move_current_file 的 mtime=null 移到换 path 时
（saveFile 之前）——原位置保存仍对照旧基线误报冲突，且踩掉 saveFile
刚记录的正确新基线；保存失败回滚时 mtime 一并恢复。

**验收新 P2×3**：
- keep_editor/close_other 身份锚定：保留对象按 buffer 指针记录，
  sweep 后按指针重定位——旧实现 closeBuffer 索引漂移会关掉用户当前
  缓冲（[A,B,C] active=A 终态 [B]）；
- insertAt 纳入 reserveUndo 原子化（第四条先变异后记账路径）；
- save_conflict 应答链测试落地（双槽临时文件 + 伪 mtime → 武装记录
  槽 1 → active 恢复 0 → Overwrite 落槽 1 + 背景槽不动断言）。

**P3 兑现/补完（逐项对账）**：palette 标签 >512 截断回退落地（码点
边界裁剪，不再整行丢）；reload_from_disk 记录 encoding；config 值型
重置提前到 loaded_any 闸门前（无配置也回落默认值）；regex Class 全
泄漏修（Parser.classes 追踪 + 失败统一释放，单 errdefer 只盖一个点）；
dialog.zig 按钮序注释对齐事实；notifySaveFailure 错位修（后台槽
Overwrite 失败报冲突槽文件名）；OOM 泄漏两处；insertText clearRedo
移到 insert 成功后（OOM 不白丢 redo）；死 import 复扫；check_claims
A1b 严格化（chrome==2 且 root strays==0）。

**SCC 定性更正**：overlay↔editor_manager 为双向真调用行为互环（非
「类型接线」），README 更正并列入待断边清单；「app 闭包无回指」经
验收复核仍成立，继续作为不变量。

**新增测试**：save_conflict 应答链测试（test_render，124/124）。

**验证**：zig build test 85/85；zig build test-render 124/124；zig build
exe 通过；check_claims 39/39；check_layers PASS；根目录 exe 已同步。

## 复核整改：fixes-recheck 报告全项落地（2026-09-24）

按 `docs/reviews/2026-09-24-fixes-recheck.md`（5 代理对 22 项修复的再
复核，报告 3 P1/7 P2/P3 清单 + 两条不变量声明失真）整改，一笔提交
（6be6483）。构建戳保持 d2-scc-dag。

**P1×3**：① SaveConflictDialog 死对话框——activeWidget 补
save_conflict 判定（此前画在屏上但事件全进 editors，不可应答）；
② notify 截断算法写反（首版查切点前字节、对照全文长度——任何以
多字节结尾的通知都被切碎）——重写为查切点处回退，抽纯函数
truncateCodepoint + 三单测；③ 批量关闭静默销毁——close_other/close_all
改「只关干净缓冲，脏缓冲保持打开」。

**P2×7**：④ Overwrite 记录冲突槽（App.save_conflict_slot，
saveFileImpl 参数化 (idx, mode)——修无限乒乓与误毁第三文件）；⑤
regex 命中即清 last_exhausted（消正常匹配误报 budget exceeded）；
⑦ undo 记账-变异原子化（reserveUndo 先于变异，三写入路径，双半应用
窗口同关）；⑧ check_claims 七断言随 A6 新路径同步（39/39 恢复）；
⑨ save_as/move 换路径置 mtime=null；⑩ SaveConflict 的 Cancel 放首位
（Enter 默认安全项）。

**P3 报告清单全项**：paint 悬空 import、死 import 重扫 21 处、main
清理 defer 前移（OOM 窗口期 slot 0 泄漏）、splitPane/reload 传编码、
palette 标签截断回退、present_pixels 释放、无配置时值型重置、overlay
外部点击 invalidate、regex Class errdefer、滚动条第三处 totalVisualRows、
测试名/注释腐化四处。

**SCC 不变量修订**：decl-alias 接线天然构成组↔根类型环，原「SCC>1
归零」字面不成立——README 明文修订为「app.zig 闭包无回指（纯汇点）」
仍成立，环为类型接线非行为耦合，不再以 SCC 计数作门禁。

**行为互环断边（验收整改续）**：overlay↔editor_manager 行为互环已断——
closeOverlay 移入 app 状态根（与 invalidate 同款），editor_manager 不再
import overlay.zig；overlay 侧 clipboardReadText 改走 file_io、死亡的
openFile import 删除。Tarjan 实测剩余 4 个环全部为组文件↔根/兄弟的
decl-alias 类型环；app 闭包 34 文件无回指，纯汇点成立。

**新增测试**：truncateCodepoint 三态单测（test_all，85/85）；
save_conflict 门测试（test_render，123/123）。流程教训照单全收：本轮
三条 P1 全部源于「新写代码无测试」，本轮修复全部带测试落地。

**验证**：zig build test 85/85；zig build test-render 123/123；zig build
exe 通过；check_claims 39/39；check_layers PASS；根目录 exe 已同步。

## A6 完成篇：render 与 palette 拆分（2026-09-24）

复审点名的五大文件拆分**全部完成**（ec83d92 → dc7bba7，两笔），构建戳
保持 d2-scc-dag。

- **render.zig 1719→1235 行** + render/d2d.zig（486）：复审点名的
  「render/d2d.zig 收设备链」——14 个 D2D 设备链方法（tryInitD2d/resize
  三兄弟/attachHwnd/mapFramePixels/readbackPixelsD2d/presentSwapchain/
  releaseDeviceChain/recoverDeviceLost/revertToGdip/endFrameDraw/
  tryUpgradeToD2d/wpg）以普通函数迁入，结构体 decl alias 接线；
  d2d.zig 经 render 限定引用 trace/共享常量（根侧 pub 化）；
- **palette.zig 952→209 行** + palette/{win 417, draw 208, filter 320}
  ——窗口生命周期与消息泵（win）、GDI+ 绘制与行几何（draw）、过滤/搜索
  /提交（filter）；结构体级常量 pub 化；pathTail 经 filter→draw 兄弟
  直引（根跳转会触发 Zig 递归 decl 解析问题，绕开）。

**A6 总账**：editor 1658→568+5 组、paint 1381→508+3 组、main 1398→795
（测试移出）、render 1719→1235+1 组、palette 952→209+3 组。最大文件从
1719 行降至 ~1300（test_main 625 是纯测试；其余全部 <1300，正文模块
除 render 1235 外均 <800）。自荐拆分线（复审 A6 表）全部落地。

**SCC 不变量修订（fixes-recheck §三-6）**：decl-alias 接线天然构成组
文件↔根文件的类型级环，原「Tarjan SCC>1 归零」按字面已不成立。修订后
的不变量是复审认可的替代表述：**app.zig 闭包无回指（app 仍为纯汇点）**
——业务环已解散；组文件↔根的环是类型接线而非行为耦合，随组文件存在
而存在，不再以 SCC 计数作为门禁。

**验证**：zig build test 82/82；zig build test-render 119/119；zig build
exe 通过；根目录 exe 已同步。

## A6 续：overlay 死机制摘除 / main 测试移出 / paint 拆分（2026-09-24）

复审遗留续整三笔（ecd0493 → 395d291），构建戳保持 d2-scc-dag。

**批次D overlay 死机制摘除 + 三护栏**（ecd0493，净 -191 行）：
1. overlay .commands/.files 列表机制整体摘除（FINDINGS #13：从不在此
   窗口打开，palette 窗口拥有该流程）——OverlayKind 缩四值，listCount/
   rowAt/mousePress/mouseRelease/filteredCommands/filteredFiles/commit
   两臂/handleKey 列表臂/paint 列表绘制块全删；Overlay.select/
   mouse_press/commit_command 字段删除；open_entry(_in_side_pane) 臂
   空置；mouse 语义简化为外部点击关闭；
2. **剪贴板探针**：platform.clipboardAccessible()（OpenClipboard 探测）——
   环境性锁死显式 Skip，剪贴板可用时 roundtrip 失败即真失败（原 Skip
   会掩盖自身剪贴板损坏，复审测试护栏项落地）；
3. loadConfig 值型设置应用前重置 focus 默认（跨项目串味修复）；
4. Palette.created 护栏（paste 经 undefined allocator 分配）。

**批次E main 测试移出**（f2f331e）：main.zig 1398→795 行（入口/wndProc/
帧循环单一职责）；9 个集成测试 601 行迁 test_main.zig，test_render 接线，
119/119 不变。

**批次F paint.zig 拆分**（395d291）：**1381→508 行** +
paint/{pane 560, caret 190, chrome 312}.zig——strip 键/行装饰/折行与非
折行正文循环/gutter/滚动条（pane）、光标几何+IME 锚定+overlay 输入
caret（caret）、构建面板/状态栏/overlay 提示条/确认框（chrome）；sibling
import + 裸调用限定，paint.zig 全量 re-export。与 editor 轮同一手法；
paint 无字符字面量干扰，跨组限定由编译器驱动收敛。

**剩余（下轮）**：render.zig（1543，设备链 render/d2d.zig ~450 行是
复审点名的第一刀）与 palette.zig（952，win/draw/filter）拆分。

**验证**：zig build test 82/82；zig build test-render 119/119；zig build
exe 通过；根目录 exe 已同步。

## 复审遗留清理 + A6 首批（2026-09-24）

复审报告遗留清单续整（ebfe9c6 → 97531b3，三笔），构建戳保持 d2-scc-dag。

**批次A 正确性残留九项**（ebfe9c6）：
1. **#9 wrap 表越界**：rowToLineSeg/lineStartRow 以表长（非 lineCount）
   为上界 + 空表兜底（realloc 失败的陈旧表此前可 panic/读脏）；
   rowToLineSeg 非 wrap 短路（一次 PgDn 不再建全文档行表）；
2. **#10 OVERLAPPED**：读循环 OVERLAPPED/缓冲提为函数级 + 取消后无限期
   等待（此前取消完成晚于 2s 即写已死栈帧）；
3. regex 解析改 arena：部分解析树泄漏（三类语法错误全中）整体消灭，
   freeTree 删除；Class 数据保持长生命周期 alloc（双轨制）；
4. **OOM 洞**：insertText/deleteRangeRecorded 改「先记账后变异」——
   pushUndo 失败不再留「已改、无 undo、dirty=false」半应用态；
5. splitPane panes.append 失败补 deinit 重复 Editor；6. openFile content
   defer 全路径释放；7. delete/move_current_file 旧路径泄漏补 free；
8. 折行滚动条几何改 totalVisualRows（thumb 4 倍偏差/拖动落点偏修）。

**批次B 清场**（206d620）：
9. **41 处零引用 import 扫描删除**（12 文件；首轮脚本 off-by-one 误删
   邻行，按 git diff -U0 恢复后以修正扫描器收敛）；
10. 退出资源补齐：themes.list/search.cache/closed_paths/wrap_first_row
    释放 + palette/notify renderer shutdown；
11. A8 代码内别名随文件名（build_run/translate）；palette 底栏
    「self.results」文案修正；strips 注释 512；platform.dpiScale 死代码
    删除；overlay commit_command 非空 assert。

**批次C A6 首批**（97531b3）：
12. **editor.zig 拆分**：1658→568 行；~60 操作方法以普通函数迁入
    editor/{undo,multicursor,linops,motion,edit}.zig（1042 行），结构体
    decl alias 接线、self.method() 跨组调用形式不变；组文件仅依赖
    editor/buffer/std。抽取教训入册：fn 跨度的花括号配平会被字符字面量
    `'{'/'}'` 干扰（autoindentRegion 尾部从 git 原文恢复）；留守项
    cutToLineStart/End、selectWordAt 行为不变。

**已核实但本轮不做**：双窗格异宽行表映射（App 级单表固有，需按窗格
分表）；剪贴板 SkipZigTest 掩盖自身损坏（需平台探针）；重载后值型设置
跨项目串味（需默认值追踪）；overlay .commands/.files 死机制整体摘除
（与 paint/actions 交织，随 A6 paint 拆分轮处理）；palette/notify/render/
main 拆分；Palette.host undefined 护栏；createForHdc GpGraphics 护栏。

**验证**：zig build test 82/82；zig build test-render 119/119；zig build
exe 通过；check_claims 39/39；根目录 exe 已同步。

## 复审整改：2026-09-26 整改复审报告的 22 项落地（2026-09-26）

按 `docs/reviews/2026-09-26-rectification-re-review.md`（三轮多智能体复审，
23 条独立复现）整改，落地前三代理逐项核实（两处位置修正：main 双释放真
实触发点是 ：634 大清理 defer 之后的 try；BOM 分支实际在 convertToUtf8）。
六笔（432b5b9 → f271b12），构建戳保持 **d2-scc-dag**。

**批次① 止血**（432b5b9）：
1. **P0 Ctrl+W 关脏缓冲无确认静默销毁**：.close_editor 加 dirty 检查 →
   openClose/answer 通道（机器完整但唯一调用方随 legacy switch 消亡；
   行为回归早于整改，修在动作层）；
2. **#2 打开文件即崩**：convertToUtf8 的 UTF-8 BOM 分支补 utf8ValidateSlice，
   非法走 sanitizeToUtf8（坏字节此前直达渲染器 catch-unreachable，首帧 panic）；
3. **#6 启动 errdefer 双释放**（上轮引入）：抽内层 setupFirstSlot，errdefer
   随成功出作用域；
4. **#8 build_run 先 free 后 dupe**：悬垂 name+name_owned → 先 dupe 后 free；
5. **回归#3（上轮引入）appendSlot 无条件 errdefer pop**：失败时弹出最后
   一个合法槽位 → 删除（单 append 原子）；
6. **#3 paletteChooseLanguage `&l` 悬垂栈指针** → for (&langs) |*l|。

**批次② 折行数学**（f36e36b）：
7. **#15 wrapTextWidth 逃逸绘制期**（draw_w 非绘制期恒 0 → 折行导航/点击/
   IME/行表全按 1 段/行退化，A4 折行收敛曾是生产死代码）：绘制期用逐窗格
   draw_w、否则回退 paneRect(active).w；
8. **#17 wrapSegments early return 补 starts[0]=0**（undefined 读）；
9. **#16 wrapTableKey 混入 char_advance**（字号/DPI 重建后刷新，行表不再
   陈旧到下次编辑）；
10. guides 层级统一（上轮 B1 引入的双管线相反序）；
11. activeDialog/activeButtons 收敛 app.zig 单一副本。

**批次③ 消静默**（5a724b2）：12. regex depth 剪枝置 last_exhausted
（病理模式静默假阴性）；13. notify.push 码点边界截断（中文通知 panic 路径）；
14. palette 结果行标签 [96]→[512]（超长行整行不绘制）；15. palette
WM_CHAR 迁 field.insert（容量守卫归一）。

**批次④ 半落地**（7b2c20a）：16. build_run/theme_manager invalidate 走
app_mod（断 paint 最后两边）；17. loadConfig 先读后换 + 深释放每命令 5 串
+ CWD==exe 目录候选去重（同份配置解析两次→键位/构建命令翻倍）；附带
**#5** 合成命令 name 从 .rodata 改堆分配（退出非法 free 崩溃）。

**批次⑤ 数据安全（轻量实现）**（2603bd5）：
18. **#11 保存冲突确认**：saveFile 拆 check/overwrite，写盘前比对 mtime，
    不一致武装 SaveConflictDialog（Overwrite/Cancel），resolve 第三路由；
19. **#12 编码知情**：file_io.Encoding 五态 + sniffEncoding + loadFileEnc，
    BufferSlot/AsyncLoader 记录，非 UTF-8 保存 notify「as UTF-8 (source: x)」；
20. **#14 key_binding 透明化**：命中时 notify 显示命令名与来源；
21. reload_from_disk 刷新 mtime（假冲突告警伴生修）。

**批次⑥ 护栏+工具**（f271b12）：
22. appendSlot FailingAllocator 失败注入测试（空表 + 手工 capacity==len 表
    两用例——DebugAllocator 尺寸类会绕过注入的教训入注释）；
23. wrap_key 字体维度测试 + overlay replace select 重置断言；
24. check_layers allowlist 随 8a84a8b 更名同步；check_claims 七处同步
    （A2b 锚定去假绿/A2g/A4a/A4b/A6a 戳闭环/A10d sys_libs），**复测
    check_layers PASS、check_claims 39/39 PASS（原 32/39）**；FINDINGS #5
    同 commit 关闭。

**已核实但本轮不做（如实列出）**：#7 toUtf16Z 对孤立续字节输入从「报错」
变 panic（产品内所有输入路径已消毒、不可达，契约测试留待）；#9 wrap 表
realloc 失败保留陈旧表的越界（修法需触碰 OOM 降级语义）；#10 OVERLAPPED
栈生命周期；#15 附带的双窗格异宽行表映射（App 级单表固有）；test_render
剪贴板跳过会掩盖自身剪贴板损坏（需平台探针区分）；重载成功后值型设置跨
项目串味（需默认值追踪）；⑥清场 42 处死 import/退出资源/palette renderer
shutdown/overlay 死代码；A6 五大文件拆分。

**验证**：zig build test 82/82；zig build test-render 119/119（+3 护栏）；
zig build exe 通过；check_layers/check_claims 双 PASS；根目录 exe 已同步。

## 审查整改第五批⑤主体：SCC 打散成 DAG（2026-09-26 续）

承接第四批的⑤首PR（3f91f89），本轮六笔（06a38ab→8268fec）把审查 A5 的
**14 模块强连通分量完全打散——全库 44 个 Zig 文件导入图 Tarjan SCC>1
计数归零，app.zig 成为纯汇点**（闭包 25 文件无一回指）。构建戳
**d2-scc-dag**。验证脚本随附思路：解析全部 @import 边（含 ../ 归约）跑
Tarjan，整改前后对照。

1. **confirm.zig 下沉**（06a38ab）：dialog 纯状态（Result/Tone/Button/
   GenericConfirmDialog/按钮表/Close|QuitDialog/ActiveDialog）零 App
   依赖成文件；app.zig 聚合 confirm/quit_confirm 只依赖类型；dialog.zig
   保留 App 耦合编排并全部 re-export（调用面零改动）；
2. **invalidate 四件入状态根**（ab28e4b）：invalidate/invalidateNow/
   invalidateScroll/invalidateScrollbar 移入 app.zig（Painter 簿记本就
   归属状态根），paint re-export；overlay/dialog 的重绘请求改调 app_mod
   ——paint↔overlay 单向化；
3. **palette 三边全断**（f4c9240）：host: *anyopaque + allocator 直存
   （九回调 *App→*anyopaque，main 十个类型化包装）、绘制原语下沉
   paint/primitives.zig（palette 直导）、clipboardReadText 下沉 file_io
   （审查点名的 palette 函数体内 import editor_manager 删除）；
4. **最后四刀**（8268fec）：editor_manager→paint（invalidate 走 app）、
   overlay→actions（Overlay.commit_command 宿主钩子，main 接
   actions.executeCommand）、paint→search（displayPath 移 app beside
   Search 状态）、paint→dialog（paint 读 confirm.zig 纯类型 + 本地
   activeDialog/activeButtons）。

**教训两则**：① Zig 惰性分析——测试不走的路径（paint 确认框布局、
loadConfig、palette.create）编译错误只在 exe/test-render 构建暴露，
改底层 API 必须 `zig build`（exe）验证；② `self.app`→`self.host` 类
盲替换会误伤 `self.applyAction`（前缀撞车），需编译器兜底。

**剩余项（如实列出）**：A6 五大文件拆分（paint/main/editor/palette/
render 按职责分目录）——review 唯一未动的 A 类项；main.zig ~620 行
内嵌测试移出；config→app 边（现不构成环，纯单向，优先级降）。

**验证**：zig build test 82/82；zig build test-render 114/116（2 环境
跳过，剪贴板状态反复）；zig build exe 通过；根目录 exe 已同步。

## 审查整改第四批③④⑤⑥⑦：BufferSlot 结构化 / 样板沉淀 / 清场 / 启动流程 / SCC 首PR（2026-09-26）

承接同日批次①②（7a69213→2901dd3），本轮连续执行报告路线图的其余五批
（53f4c07 → 3f91f89，共 11 笔）。构建戳 **d1-review-0926-batches**。

**批次③ Workspace 结构化（A3，53f4c07，净 -150 行）**：
1. 六平行数组 → `Workspace.slots: ArrayList(BufferSlot){buffer, editor,
   path, had_crlf, mtime}`——列表失步在类型上不可能（A1 类 bug 根除）；
   59 处下标 + 7 处迭代点机械替换；appendSlot 单 append、
   assertSlotLockstep 删除（恒真）；测试夹具 12 处五数组 append 收敛为
   单 slots.append；test_render 借槽 hack 改栈上记录借用（保持测试分配
   器零泄漏）。

**批次④ 样板沉淀（06981c6 / c4012d5 / b178390 / 6b28a34）**：
2. **B4** `wchar.toUtf16Z`：43 处两行 NUL 样板收敛；**发现 std 0.16
   utf8ToUtf16Le 不做输出边界检查**（超长输入越界写）+ 旧样板恰好写满时
   NUL 落点越界——toUtf16Z 先计数预留，超长写入前失败；build_system
   本地 utf8ToUtf16Z 的「先转换后检查」同型隐患一并修；
3. **B5** 六组机械克隆：copyRangeToClipboard（doCopy/doCut/actions.copy
   三份归一）、editor.deleteAtAllCursors（两个 ~90% 同构 Multi 删除）、
   viewport.jumpToLine（overlay/build_panel 跳行样板）、platform.
   registerToolWindowClass（palette/notify 窗口类注册）、dialog.
   unsaved_buttons+answerForKey（两份逐字同按钮表）、viewport.
   rectContains（五处点矩形比较）；
4. **B7** build.zig 三处 12 库链接清单 → 顶层 sys_libs 常量；
   build_panel.zig 8 个零引用 import 删除；
5. 测试护栏：两个真实剪贴板测试在剪贴板被其他进程锁死时（OpenClipboard
   拒绝访问，PowerShell 独立进程复现同因）转 SkipZigTest——与 D2D-only
   测试同一规则，剪贴板可用时断言仍全量。

**批次⑥ 清场（2fdcc47 / 1a78473 / 766c024，净 -234 行）**：
6. **B6 空转命令出表**：13 个死命令（do_nothing、show_troubleshooting_
   info、switch_to_pane_5..10、indentation_detect_*、center_*、
   open_directory/pop_directory——注释声称 palette 内处理实为彻底死路）
   enum+表+空臂三处痕迹全删，删前全量 grep 确认零引用；
7. **B6 别名墙**：main 77 + editors 65 + actions 47 个函数别名就地展开
   为 `模块.函数()`（-167 行），两份墙漂移隐患消灭；类型别名与被外部
   引用的 pub fn 保留；
8. **A8 改名**：src/build_panel.zig → **build_run.zig**（构建执行+错误
   导航，与 widgets/build_panel.zig 面板视图消歧）；src/input/windows.zig
   → **input/translate.zig**（消息→Event 翻译层，与 platform/windows.zig
   原生绑定层消歧）。

**批次⑦ 启动流程（A7，b36f0e9）**：
9. loadConfig 幂等化（重载前释放 owned 表）——顺带修复 6ad06e7 的
   onProjectPick 重载每次泄漏一份；会话恢复命名 project_root 后立即重
   载（此前带会话启动时项目 focus-config 从未生效）；全局配置定位改
   exe 目录绝对路径（原注释声称 exe-dir 实为 CWD 相对），CWD 拼写作
   回退。

**批次⑤ 首PR（A5，3f91f89）**：
10. src/token.zig 纯枚举（TokenKind/Token），highlight 再导出，render
    改依赖 token.zig——render→highlight 层边界刺穿修复；notify.create
    改收 theme 值参断 notify→app 边（14 模块 SCC 少一节点）。

**剩余项（如实列出，未完成）**：⑤ 主体——palette/dialog 的 App 字段
回调注入、config→app 边、overlay 与 paint 分离、A6 五大文件拆分
（paint/main/editor/palette/render 按职责分目录；前置③已完成，可逐
PR）；B5 遗留小项：palette rowAt（窗口相对数学非矩形命中）、B4 的
toUtf16 截断版仅剩测量场景合理保留。

**验证**：zig build test 82/82；zig build test-render 114 过 / 2 环境跳
过（剪贴板锁定）；根目录 exe 已同步。

## 审查整改第三批①②：slot 所有权契约 / 分发收敛 / 消分叉（2026-09-26）

按 `docs/reviews/2026-09-26-architecture-review.md`（批次①修 bug + 批次②消分叉，
共 6 笔 7a69213 → c108af2）。落地前先以三只独立探索代理逐条核实报告主张，
**四处置修正**后再动手：A4 的「legacy 独有分支」清单有误（多光标
Ctrl+D/L/U、Ctrl+]/[ 已在 keymap 默认表，legacy 对应分支是死代码；Ctrl+`
分支不存在）；B3 的 UTF-8 截断 bug 在 542b2f3 已修（报告描述修复前代码）；
A7 的 onProjectPick 重载在 6ad06e7 已修（剩会话恢复启动 + exe 目录定位两
缺口，归批次⑦）；下标访问实测 59 处而非约 90。

**批次① slot 生命周期**（7a69213）：
1. **A1(P0) 双写**：newUntitledBuffer 在 appendSlot 之外再 append 一次
   had_crlf——每建一个 untitled 该数组多 1 项，saveFile 按下标读错、
   LF/CRLF 回写风格错乱。删除多余 append；
2. **A1 双重销毁**：appendSlot 契约改为「失败只回滚数组，b/e/path 所有权
   归还调用方」，五处调用点 errdefer 补全 deinit+destroy+free（openFile
   原只 destroy 不 deinit 的泄漏一并修）；opts.shared_buffer 死参数删除；
3. **A2**：finishAsyncLoad 六路手工 catch-return append 改走 appendSlot
   （拆出可错内层，errdefer 单一清理路径）；
4. **A3 死状态**：删恒 0 的 Workspace.scroll_lines 与从未读写的
   Pane.scroll_line/scroll_x（滚动唯一归属 EditorViewport）；
   closeBuffer 不再把目标视图滚动重置到顶；async_had_crlf 自产自销字段
   删除；退出 defer 补 had_crlf.deinit；appendSlot/removeSlot 增五数组等
   长 debug assert（分屏夹具补齐种子）。

**批次② 消分叉**：
5. **A4 命令分发收敛**（192d268）：分页 .move_up/down_one_page 改视觉行
   语义（cursorAbsRow+rowToLineSeg+tween，原与 legacy 分页两套语义）；
   折行上下键改调 moveUpVisual/moveDownVisual（补 shift 扩展选区）；
   legacy 独有分支全部迁入 keymap 默认表（裸箭头/Home/End/Backspace/
   F3/F5/F4/Esc/分页 + Ctrl+Shift 拼写行——匹配器非 plain 行修饰键精确
   相等，旧 if(ctrl) 臂需 ctrl/ctrlShift 双拼写保持行为）；新增
   find_next_match/build_default 两命令；**legacyKeySwitch 与 handleKey
   空壳整体删除**；systemKeyFallback 保持；
6. **B3 Field 收口**（a2ed3e0）：src/field.zig 三原语
   （insert/backspace/pasteBytes，零依赖），overlay/palette 三件套归一；
   replace 字段 select 重置分叉统一；新增整码点容量边缘单测；
7. **B2 strip 键单一出口**（93aee93）：src/render/hash.zig 收敛两份
   FNV-1a（u8/u16 通用，附测试向量）；stripKey(content, seg, wrap_w)
   三方言归一（整行键补宽度；lang 全宽指针混入弃 & 0xFFFF）；
   getOrRenderStrip 收拢三处 find/begin-store/draw 同形块；
8. **A7b wrap 身份**（bbd5e67）：wrapTableKey 混入 buffer 指针（全宽），
   同形文档碰撞、分屏同帧复用、closeBuffer/启动直指 buffer 三类不重置
   路径全部失效化；
9. **B1 双管线合并**（c108af2）：drawRowDecorations（当前行/selection/
   find 以「行内可见字节窗口」为参数单一实现，selection 基址统一
   line_start+s）；drawTokens 归一两个 token 变体（comptime merge）；
   drawIndentGuides 共享（折行首段行绘制，默认关闭不变）。

**剩余项（如实列出，未完成）**：批次③ Workspace → BufferSlot 结构化（59
处 .items 读取）、批次④ 样板沉淀（B4/B5/B7）、批次⑤ SCC 打散与大文件
拆分（前置③）、批次⑥ 清场（别名墙/空转命令/改名）、批次⑦ 启动流程
（会话恢复后重载配置 + exe 目录定位）。已知既有假红：test_render 两个
真实剪贴板测试跨测试竞争（偶发、重跑即绿，与本批无关）。

**验证**：zig build test 81/81；zig build test-render 115/115（D2D）；
根目录 exe 已同步。

## 审查整改第二批：坐标/输入 bug、语言入文档、slot 原子化、配置重载（2026-09-23）

继续两份架构审查的剩余项（542b2f3 → 6ad06e7，共 5 笔）：

**真 bug 修复**（542b2f3）：
1. 折行**点击段内 x**：命中比较测行首前缀而点击 x 是段内——段 1 以后的点击
   全部落段首；段左缘 early return 返回 col=0。改段内相对测量 + 段左缘返回
   seg_base；
2. `measurePrefixBytes` 固定 8KB 截断——光标/IME 与点击的行内容范围不一致，
   补堆路径；
3. overlay/palette 粘贴按字节容量截断，接近满时多字节字符写入前半即断
   （非法 UTF-8）——只接受完整码点；
4. **GDI+ 弹框文字沉底**：gdip drawChunk 无行盒居中——补
   `GdipGetFontHeightGivenDPI` 行距、整数像素偏移（镜像 D2D 语义），
   GDI+ 居中测试转绿。

**结构收敛**（8a84a8b / 77cf5f8）：
5. `src/build.zig` → **build_system.zig**（与根 Zig 构建脚本消歧，12 处
   import 同步）；
6. overlay/build_panel **几何单源**：paintOverlay/paintBuildPanel 改调
   `overlay.box()` / `build_panel.rect()`（旧：命中与绘制各一份公式靠注释
   同步）；
7. **行内容读取下沉** `Buffer.lineContentBig`——paint/viewport 的手工孪生
   删除，10 处调用点统一（heap free 随 buffer.allocator）；
8. **file_io UTF-16 解码去重**：字节变体先换端序再走共享合并解码器。

**语言入文档**（P2 #4）：
9. `Buffer.lang` 字段；`tokenizeLineLang` 显式接收语言（全局变量仅测试
   兼容）；strip 键混入语言身份（同内容换语言不再用旧色条带，手动选语言
   立即失效条带）；activateBuffer/启动/手动选语言三设置点同步——分屏双
   文档异语言不再互串。

**Workspace/导航**（c250344 / 6ad06e7）：
10. **slot 原子化**：`appendSlot/removeSlot` 唯一入口，任一分配失败整体回
    滚（owned 销毁、shared 只弹出）——splitPane 的 catch{} 无回滚与
    async/newUntitled 的 try 链中途 return 失步路径全部消除；closeBuffer
    兜底补失败清理；
11. **共享 Buffer 退出双释放**：splitPane 把同一 *Buffer 追加两个槽，退出
    defer 逐项销毁双释放——去重只释放首次出现；
12. legacy PageUp/Down **折行感知**（按绝对视觉行落点）；
13. **项目切换重载配置**（P2 #7 核心）：onProjectPick 设置新根后重跑
    loadConfig——项目 focus-config 的键位/构建命令对恢复/切换的项目生效。

**剩余项（如实列出，未完成）**：① Workspace 平行数组 → 记录结构（原子化
入口已消除正确性风险，91 处 .items 读取的结构迁移留待独立批次）；②
paint/render/editor 大文件拆分（路线图标注"逐 PR"）；③ overlay/palette
单行输入 Module 统一（bug 已修，结构统一未做）；④ 命令表/legacy switch
行为合并（页移动已 wrap 感知，其余分叉未逐项迁移）；⑤ 补充发现 12 条未
核实项；⑥ GDI+ 两个 fast-path 像素对比失败（scroll 0.4px 64px 差 / tween
9253px 差）为既有差异，未归因未修复。

**验证**：D2D test-render 与 test 全绿（112/112）；GDI+ 107 过/3 跳/2 失
败（较审查基线 3 失败少 1——居中已修）；根目录 exe 已同步。

## 审查整改第一批：拆雷 / P1 真 bug / 死代码与重复收敛（两份 2026-09-23 架构审查）

按 `docs/architecture-review-2026-09-23.md`（41-agent 审查，37 条确认）与
`docs/reviews/2026-09-23-architecture-review.md`（P1/P2 分级版）的整改路线图，
本轮落地批次①②与批次③的高价值子集；每步全测试回归。

**批次①拆雷**（d7ae7d3）：`_gen_commands.py` 移入 tools/ 并加破坏性警告头
（重跑实测删 replace_in_buffer/fuzzyScore 致编译失败）；`commands.zig` 头注释
正名为手写维护；`focused.theme`（本机绝对路径）停止 git 跟踪并入 .gitignore；
删除 `.zig-cache/orig_main.zig` 手工备份。

**批次 B（第一份审查 P1 真 bug）**（9da8e34）：
1. 折行表重建的行堆缓存在循环外只释放最后一次——作用域移入循环（多条
   >8KB 行反复重建泄漏）；
2. 折行表键缺文档身份（edit_serial 是 Buffer 局部序号，同形状不同内容的
   两文档切换复用旧表）——`activateBuffer` 切换时失效；
3. 折行选区裁剪把段起点当行起点（`[start, start+(e-s))`），第二段以后的
   选区被整体丢弃——改为 `[start+s, start+e)` 段内测量；
4. 异步大文件加载的 `loadFileRawPageAlloc` 复制读取循环却跳过编码检测
   （>512KB 的 UTF-16/GBK 异步加载即乱码）——删除副本改用
   `loadFile(page_allocator)`；`convertToUtf8` 的 ACP 分支改调共享
   `utf16ToUtf8Alloc`（顺带合并 ACP 代理对）。

**批次②清死代码 + 功能接线**（本轮）：
1. main.zig **32 个零引用别名**删除（按审查名单逐个验证出现次数）；
2. `rememberClosedEditor` **接线**：closeBuffer 的路径 free 改为所有权转入
   环形历史——Ctrl+Shift+T/Ctrl+T 重开命令从"永远空转"恢复；reopen 分支
   修正所有权（openFile 成功才消费槽、失败保留历史）；
3. 死函数删除：`utf8ToWideBuf`（file_io）、`drawBorder`/`drawButton`
   （paint，"ready for the widget layer" 却零调用）、`hotAt`（widgets/mod）；
4. 行号条带重复提取：`drawGutterNumber` + `gutter_strip_salt` 命名常量，
   折行/非折行两份逐字重复块收敛为一。

**未做（单独立项）**：Workspace 六数组 → 记录结构（迁移面 ~91 处，大改）；
折行坐标/文本布局 Module 深化（P1#3 中点击第二段段内 x 修正在上轮折行系列
已完成）；语言状态入文档；命令表/legacy switch 合并；单行输入框统一；项目
配置启动顺序；paint/editor/render 拆分；`src/build.zig` 改名；补充发现的
12 条未核实项。渲染验收的 GDI+ 三处失败（scroll frames 0.4px / tween shift
/ 居中 gap 9-13）待定位——GDI+ 下弹框文字垂直居中偏差疑似 GdipDrawString
与 DWrite 的 y 语义差，另行处理。

**验证**：`zig build test` 与 `zig build test-render` 全绿（112/112），
根目录 exe 已同步。

## 折行滚动模型改为绝对视觉行（用户批准方案，2026-09-22）

**背景**：上轮修复后遗留——折行下滚轮步进、滚动条长度、可见行数仍按**逻辑
行**计算（滚轮一格跳过多个视觉行、滚动条 thumb 过长、长折行文件滚不到底）。
按批准方案把滚动位置模型改为**绝对视觉行**。

**模型**：wrap 开启时 `viewport.scroll_line`（同一字段，语义重定义）=
**首可见绝对视觉行**；tween/px 机制原样复用（1 行 = 1 视觉行 = line_height）。
新增**行→首视觉行映射表**（`Layout.wrap_first_row` + `wrap_total`，键 =
`edit_serial ^ 行数 ^ 折行宽位模式 ^ wrap`，编辑/resize/切换自动重建，容量
跨帧复用，分配走 page_allocator——与渲染缓存同为进程级缓存）。核心换算：

- `ensureWrapTable / totalVisualRows / rowToLineSeg（二分）/ lineStartRow /
  cursorAbsRow`（viewport.zig）；
- `maxScrollPx / clampScroll`：内容高与上限按**视觉行总数**；
- `ensureCursorVisible`：**绝对行号精确判断**——`abs = cursorAbsRow`，
  `abs < scroll_row` 或 `abs >= scroll_row + 可见行数` 时滚动到
  `abs -| (可见行数-1)`；水平跟随仍跳过（wrap 永不横滚）；
- `drawWrappedLines`：从 `rowToLineSeg(scroll_line)`（行, 段）起画——首行
  可以从任意段开始，续行不画行号；
- `wrapRowOfCursor` 退化为查表（`cursorAbsRow - scroll_line`），删掉逐行
  累计的 O(视口行数×段切分) 旧实现；
- **点击映射**（`widgets/editors.zig hitTest`）：`scroll_row + 行内偏移`
  查表得（行, 段），替换旧的逻辑行逐步循环——旧法在折行下点击越靠下偏得
  越多；
- **滚动条**内容高按视觉行总数（thumb 长度/范围真实）；
- **go-to-line / 构建面板定位**：`lineStartRow(line) -| rows/2`。

**回归面**：滚轮 tween 机制未动（px 域），像素对比测试（含 wrap=True 循环）
全绿；点击定位有既有 13 处 hitTest 断言 + 新增映射表/点击/精确滚动三个测试。

**测试**：`wrap row table: totals, row->line, click mapping`（表构建 35 行=
折行首行 4 段 + 30 行 + 尾随空行；rowToLineSeg 三点；点击视觉行→逻辑行）
与 `ensureCursorVisible scrolls by absolute visual row in wrap`（屏内不动；
屏外精确滚到 `abs-(R-1)`，断言 tween 目标——落地由既有 tween 测试覆盖）。
**110→112 全绿**（表分配用 page_allocator 后，先前 wrap 循环滚动测试的缓存
泄漏也随之消失）。

**已知边界**：多光标 Up/Down/页面光标移动（PgUp/PgDn 移光标）仍按逻辑行；
会话恢复的滚动位置在 wrap 下是近似值。

## 折行在编辑器中央、撑不满（用户报告，2026-09-22）

**现象**：折行不在编辑器右缘，而在约中央处就折了，行没有撑满编辑器。

**真因**：`wrapSegments` 按 **cpr 个字节**切段，cpr 按 ASCII 数字宽校准
（`text_w / digit_advance`）。中文一个字 **3 字节**、显示宽约 1.7 个 ASCII 列
——35 字节的段只装 ~11 个汉字 ≈ **53% 宽度**，恰好"在中央折行"。纯 ASCII
内容字节≈列，所以此前看不出。

**修法**：`wrapSegments` 改为**按实测宽度切段**——逐字符测量（DWrite 测量，
单字符按串缓存），累计宽度越过 `text_w` 即折到下一行；`wrapTextWidth` 提供
可用宽（pane 宽 - 行号栏 - 两侧 pad）。调用面全部随签名更新：paint 的
`wrapRowOfCursor / caretPrefixWidth / drawWrappedLines`、viewport 的
`wrapSegOf`、**widgets/editors.zig 的点击→视觉行映射**（漏改会让点击错位，
编译器当场抓住）；strip 缓存键的 cpr 因子换成量化后的 text_w（resize 失效
语义不变）。`wrapCharsPerRow` 删除。

**与 focus 的偏差说明**：focus 是固定字符网格（char_x_advance 一致），"每行
N 字符"即填满；本移植的 CJK 经 DWrite 回退字体按比例宽渲染，只能按实测宽度
切段才能等价"填满"。

**红/绿**：`wrap fills the editor width with CJK text`（60 汉字行：首段实测
宽度 ≥85% 且 ≤100% 文本区宽）——修前 CJK 段 ~53% 红，修后 **100%** 绿。实机
目验（Alt+Z 开折行、Unicode 注入中文长行）：折行点在右缘、续行无行号、无渗入。
`test-render` 110/110、`test` 全绿，exe 已同步。

**驱动注**：焦点合成测试键的修饰位 1=Ctrl/2=Shift/4=Alt——之前驱动测试发
`PostTestKey(0x5A, 1)` 实为 **Ctrl+Z（撤销）**，Alt+Z 折行开关从未真正开过；
应发 mods=4。

## 折行 Up/Down 按视觉行导航 + 滚屏不再与行号重叠（用户报告，2026-09-22）

**现象**：① 第一行折行后，从第二视觉行上移直接跳到第一逻辑行的第一段——应该
落在折行后的上一段；② 折行下的滚屏计算还是折行前的逻辑行模型；③ 滚屏会导致
编辑器内容与行号栏重叠显示。

**真因与修法**：
1. **Up/Down 按逻辑行移动**。新增 `viewport.moveUpVisual/moveDownVisual`——按
   **视觉行（折行段）**导航：段 k→k-1/k+1 保持**段内相对列**（等宽网格上即
   视觉列）；段 0 上移 = 上一逻辑行的**最后一段**，末段下移 = 下一逻辑行的段
   0；`actions` 分发按 `line_wrap` 切换。`wrapSegments` 从 paint 挪到 viewport
   （paint 反向 import 会成环）。
2. **滚屏把 scroll_x 推大 → 全部行左移渗入行号栏**（③的重叠根源）：
   `ensureCursorVisible` 的水平跟随测**行首整前缀**——折行下深列的前缀远超视
   宽，scroll_x 被推到几百像素，所有行画在 textOriginX-scroll_x 处整体左移
   进 gutter。折行模式**水平永不滚动**（每行已是折行宽度），改为跳过水平跟随
   并钉 `scroll_x = 0`。

**已知边界**（折行滚动模型的大改，另行确认再做）：滚轮步进/滚动条长度/可见行
数仍按逻辑行计（症状②的完整修复需要把滚动位置模型从"逻辑行"改为"绝对视觉
行"，涉及绘制循环、滚轮、滚动条、点击映射多处——大改，先给方案再动）。

**红/绿**：`wrap-aware Up/Down move by visual row`（段 1→Up→段 0 同相对列→
Down 原位；行 1 上移→行 0 末段→Down 回行 1）；`wrap mode never scrolls
horizontally in ensureCursorVisible`（深列光标下 scroll_x 钉 0）。`test-render`
110/110、`test` 全绿，exe 已同步。

## 折行后右移跨段，光标横向位置停在折行前（用户报告，2026-09-22）

**现象**：自动折行开启时，光标移到行末继续右移——到了下一视觉行，但横向位置
还停在折行前的地方（继续右移则一路越走越偏，最终被文本区裁剪掉看不见）。

**真因**：`caretOrigin.x`（paint+IME 共用的光标几何）测的是**行首到列的整
前缀**宽度，折行不感知。段 k 里的列会测出 k 段宽度的前缀：右移跨段瞬间
（col=35→36，段 1 从 35 起）x = 36 字符宽 ≈ 上一行 col=35 的 x——视觉上
"横向位置没动"。光标块宽度的推算（`w_full - (x-origin)`）同样整前缀，跨段后
块宽虚大到被文本区裁剪吃掉。

**修法**：新增 `caretPrefixWidth(a, lc, col)`——折行时从**段首**起测
（`col - seg_start` 段内相对列），无折行即普通行前缀；`caretOrigin.x` 与光标
块宽同源换用。IME 锚点（`caretClientPos`）走同一几何，自动跟随。

**红/绿**：`test_render` `caret x resets to the wrap segment start when
crossing a wrap boundary`（120 字符行 wrap，光标放段 1 首字符：x 应 =
文本原点 + 1 字符宽）——修前红（got 473 / want 71，恰为整前缀宽），修后绿。
初版实现还暴露了一处自我 bug（段首偏移后仍传整行列数）被同测试当场抓住，
一并修正。`test-render` 107/107、`test` 全绿，exe 已同步。

**已知边界**（未动，与 focus 对齐另议）：折行模式下 Up/Down 仍按逻辑行移动
（focus 按视觉行）；如需要再说。

## Cancel 文字与底色同色不可见 + 横向滚动文字渗入行号栏（用户报告，2026-09-22）

**现象一**：Cancel 按钮文字与按钮颜色几乎一样，看不到文字（主题化后暴露）。
**现象二**：光标右移触发横向滚动后，编辑器文字与行号栏重叠显示；另观察到
"没有横向滚动条"。

**现象一根因**：focus `draw_button` 的按钮底色是 **vec4 alpha 0.6（悬停 0.7）
的半透明色**，画在弹框盒上，文字一律 UI_DEFAULT——按钮色永远与盒色混合，任何
主题下都与文字拉开对比。移植层此前是**实色底** + 自创的"warning 用深字"特例：
主题一旦把 ui_neutral 与 ui_default 配成同亮度（用户主题正是），文字即隐形。

**修法一**：按钮底色改 `fillRoundRectArgb(tone | 0x99)`（悬停 `0xB3`）——focus
的 0.6/0.7 alpha 原语义；文字统一 ui_default（与 focus 一致，删除特例）；上一批
的白罩 hover 逻辑删除（alpha 0.6→0.7 本身就是 focus 的悬停表现）。

**现象二根因**：行内容 strip 画在 `textOriginX`（= 行号栏右缘 - scroll_x），
`scroll_x > 0` 时 strip 左端落进行号栏区域，而**没有任何裁剪**。focus 用双
scissor：编辑区整体一层、行号面板独立一层。

**修法二**：`drawPaneBody` 每行先画行号，随后把当前行/缩进参考线/选区/查找高亮/
行内容全部包进**文本区 clip**（行号右缘 → pane 右缘）；循环后的光标绘制同样
包进文本区 clip。

**横向滚动条**：focus 编辑器**也没有横向滚动条**（`draw_scrollbar` 只有竖向
调用；横向滚动靠光标跟随自动滚）——现状即 focus parity，不补。

**红/绿**：`confirm dialog button fill blends with the box like focus`
（Cancel 纯底像素 == tone*0.6+box*0.4，悬停帧 == *0.7，逐通道 ±3）；`horizontal
scroll never draws text over the line numbers`（300 字符长行 + scroll_x=320
真实 paint，行号栏内亮色像素 == 0）。`test-render` 106/106、`test` 全绿，exe 已
同步。实机帧目验不可用（锁屏态两后端转储均黑），以像素测试为准。

## 弹框按钮文字沉底 → 行单元居中（用户报告，2026-09-22）

**现象**：弹框按钮文字没有垂直居中，沉在按钮底部。头部条与消息行同病（同一段
居中算术）。

**真因**：`drawText` 的 y 契约是**行单元顶**——D2D 路径内部还会加
`(line_height - dw_line_h)/2` 把字形行盒居中进单元（`render.zig drawChunk`，
为了让基线落进编辑器行网格）。弹框却按"y = 字形顶"用 `(h - font_px)/2` 计算，
两组偏移叠加，文字整体下沉 `(dw_line_h - font_px)/2`——96dpi 实测墨迹带
top gap 14px / bottom gap 7px（沉 7px），200% DPI 下加倍。

**修法**：头部、消息、按钮三处统一改为**行单元居中**——
`(h - r.line_height) / 2`：把整个行单元放进盒子里居中，字形行盒由渲染器居中
进单元，视觉墨迹即对称。像素断言：按钮墨迹带上下留空差 ≤±2px。

**红/绿**：`test_render` `confirm dialog button text is vertically centered`
（真实 paint，按钮内亮灰墨迹带 vs 按钮矩形：修前 14/7 红，修后对称绿）。
`test-render` 104/104、`test` 全绿，exe 已同步。

## 弹框配色跟随主题：shadow_dark / background3/4 / ui_* 全链接入槽（用户报告，2026-09-22）

**现象**：弹框（阴影颜色）应配主题。排查确认：确认框的**每一个颜色**在换主题后都
纹丝不动——不止阴影，盒底、头部条、三个按钮的色调全部保持内置默认。

**对照 focus**：`draw.jai draw_generic_confirm_dialog` 的用色**全部走主题槽**——
盒子 `BACKGROUND_3`、头部条 `BACKGROUND_4`（1px 分隔线 BACKGROUND_1）、阴影
`SHADOW_DARK`、按钮/文字 `UI_*`；`config_parser.jai` 把 `background3/4`、
`shadow_dark`、`ui_default/ui_warning/ui_error/ui_neutral` 都列为主题键，默认值在
`config/default.focus-config`（RRGGBBAA：shadow_dark 0E161C7F、background3
1A2831FF、background4 21333FFF）。主题换，弹框全跟。

**真因**：`theme.zig applyKey` 只认编辑器侧的键——`shadow_dark`、`background3/4`、
`ui_*` 全部被丢弃。用户的 solarized-dark 主题里 `ui_error: FC32FFFF`（品红）、
`ui_warning: CB4B16FF`、`ui_neutral: 073642FF` 全部无效，弹框永远是内置的暗红/橙/灰。

**修法**（theme.zig）：
1. `applyKey` 增 7 键：`background3→dialog_bg`、`background4→dialog_header`、
   `ui_default/ui_warning/ui_error/ui_neutral` 直取（parseRgba 已做 RRGGBBAA→ARGB）。
2. `shadow_dark` 特殊处理：主题携带的是 focus 语义的**贴边 alpha**（0x7F=50%），
   而移植层阴影是 8 层叠加，槽里存**单层 alpha**——`shadowLayerAlpha` 按
   `1-(1-a)^8 == edge` 换算（0x7F → 0x15），RGB 直取。
3. 内置默认值对齐 focus 原值：dialog_bg 242424→**1A2831**（BACKGROUND_3）、
   dialog_header 2E2E2E→**21333F**（BACKGROUND_4）。主题未覆盖的键保持这些默认
   ——与 focus 对缺键的行为一致。

**红/绿**：`theme.zig` `dialog colors follow the theme`（七键样例 → 七槽断言 +
shadow 分层换算 0x150E161C）；`test_render` `confirm dialog colors follow the
loaded theme`（solarized 样例主题 → makeResources → 武装弹框 → 真实 paint，
Don't Save 按钮核心 ≥90% 像素为主题 ui_error FC32FF 品红——锁 parse→槽→刷子→
绘制全链）。`test-render` 103/103、`test` 全绿，exe 已同步。

**测试基建注**：`readbackPixels` 返回 **u32 切片**（ARGB 序，与 Theme 同序），
按字节下标访问会 4 倍越界；主题验证用渲染测试而非实机帧转储——本机近期
FOCUSZ_FRAME_DUMP 连 gdip 钉住也出黑帧（疑似锁屏态）。

## 确认框按钮无 hover 响应（用户报告，2026-09-22）

**现象**：确认对话框的按钮不响应鼠标悬停——移上去没有任何视觉反馈。

**对照 focus**：`draw.jai draw_button` 的即时态——`is_hovering_over(button_ui_id)`
时底色 alpha 0.6→**0.7**（悬停变亮），按下时按钮下沉 1px；聚焦按钮另带描边环
（上一批已做）。移植层的按钮是固定 tone 底色 + 点击命中，完全没有悬停态。

**修法**：
1. `dialog.handleEvent` 增加 `mouse_move` 分支：与绘制/点击**共用同一份
   `confirmDialogLayout`** 做命中测试，更新 `App.confirm_hover`，**变化才
   invalidate**（在消息行上游走零重绘）；弹框活跃时 move 事件被模态吞掉，
   不再漏给滚动条等。
2. `drawConfirmDialog` 对悬停按钮叠 `0x26FFFFFF` 亮罩（`fillRoundRectArgb`
   现成的按帧刷子模式，不加主题槽）——移植层按钮是实色，用亮罩近似 focus
   的 alpha 抬升。
3. `requestQuit` / `openClose` / `resolve` 三处重置 hover，防跨弹框残留。

**红/绿**：`main.zig` `confirm dialog buttons track mouse hover`（move 到
buttons[1] → hover=1、移开 → none、同几何点击应答 Don't Save）；`test_render`
`confirm dialog hover lifts the hovered button`（hover none vs hover 两帧真实
paint 像素对比：悬停按钮内 **4675px 变化、按钮外 0px**——锁定"只有悬停的按钮
变"）。`test-render` 101/101、`test` 全绿。GUI 目验受桌面其他窗口干扰
（orca 截图两度捕到无关窗口），以像素测试为准。

**测试基建注**：`paint(a, dc)` 用屏幕 DC 时按**桌面尺寸**出帧（`dcClientRect`），
与 640x480 的布局假设错位——离屏渲染一律过兼容内存 DC（wheel 测试同坑）；
冷帧直绘与热帧 strip blit 有亚像素 AA 差，像素对比前先空paint一帧预热。

## 中英文混排"行高不一致"排查：钉死 DWrite 行度量 + 设备恢复自别名崩溃（用户实机报告，2026-09-22）

**现象**：编辑器中英文混排显示高度不一致。

**排查结论（像素级实测，orca computeruse 截图 + 帧转储 + node 扫描）**：
1. **行网格在渲染层不漂移**——gggg / gg中gg / gggg 三行的行首 gg 格内墨迹偏移
   实测 **0px**（96dpi 测试环境、200% DPI 实机窗口、GDI+ 后端三处一致），修复前后相同：
   `D2D1RenderTarget::DrawTextW` 把 run 画在 **format 基字体**的基线上，回退 run
   只按自身字形相对该基线出墨，行位置不随内容移动。
2. **真正的漂移在 layout 层**：不钉行距时 DWrite 按行内 run 计算每行度量，含回退 CJK
   的行比纯拉丁行**高 ~11%**（14pt/96dpi 实测 25.49 vs 22.97，基线 19.75 vs 17.23）。
   渲染路径今天恰好不读它，但任何 `GetLineMetrics` 消费方/多行 layout 一用就现形。
3. 混排行里**中文字形本身**相对英文的高低/字重差（中字下探基线 ~0.29em、笔画偏细）是
   YaHei×Fira Code Retina 的字体固有度量，与 Edge（同为 DWrite、同字体回退链）一致，
   非行错位、非 focusZ 缺陷；GDI+ 路径的中字则偏小居中——两后端字形外观略异，行网格同齐。

**对照 focus**：`main.jai` 的 `line_height = floor(font_main.default_line_spacing *
line_height_scale_percent/100)`——行高只由主字体决定，与行内容无关。DWrite 需要
`SetLineSpacing(UNIFORM)` 才有同样的不变量。

**修法**：
1. `render/text.zig makeDWriteFormat`：先用 "Mg" 探针读自然行盒（dw_line_h/dw_baseline/
   line_height 的来源），随后 `SetLineSpacing(UNIFORM, height, baseline)` 钉死——
   此后 DWrite 对任何内容的 layout 都用主字体行网格。
2. 顺手修 `render.zig recoverDeviceLost`：设备丢失恢复把 `last_family` 自己传回
   `makeResources`，`@memcpy` 自别名在 ReleaseSafe 直接 panic（基线上的 swapchain
   测试即崩）——同指针时跳过拷贝。

**红/绿**：新测试 `d2d mixed CJK/Latin lines keep the line grid content-invariant`
——渲染墨迹断言（gggg 与 gg中gg 同 y 绘制、行首 gg 墨迹顶相等）+ `GetLineMetrics`
断言（latin/mixed 行高与基线相等）；撤掉 SetLineSpacing 时 metrics 断言红
（25.49≠22.97）、渲染断言绿（与排查结论 1 一致）。`test-render` 99/99
（swapchain 测试不再崩）、`test` 全绿。

**实机**：`tools/repro_mixline.ps1`（起 exe + CRLF fixture + FOCUSZ_FRAME_DUMP +
poke）+ `tools/_mixline_scan.mjs`（模色背景/亮度阈值分带、行号簇剔除、格内偏移判定）；
orca 截图转裸帧同扫。注意 D2D 的 app 自身 readback 在锁屏/翻转模型下可能全黑
（已知症状），此时用截图路径。主目录 exe 已同步。

## 脏文件退出"无法退出"→ 自绘按钮对话框（用户实机报告 + 验收迭代，2026-09-22）

**现象**：新建文件（Ctrl+N）改脏后点 X，程序看起来死住——没有对话框、按键也不响应；
很久以后底部冒出一行灰字提示（"弹出很慢，并且不是对话框形式"）。修复后再测："第一次点 X
还是不出现，再点一次才出现"，且对话框"不在编辑器中央、没有阴影轮廓、与编辑器没有层次"。

**真因**：
1. `requestQuit`（X 按钮 WM_CLOSE / Alt+F4 汇入的唯一闸口）武装确认时只改内存状态，
   **不排帧**；而空闲窗口没有任何重绘驱动（无光标闪烁定时器；磁盘轮询只在 mtime 翻转时画；
   `overlay.handleKey` 尾部的 invalidate 在"刚打开"那一刻不会跑）。确认框要等无关事件
   （改窗口大小/切焦点）逼出一次 WM_PAINT 才显示——在此之前它已用模态吞掉所有输入，
   所以"像死机"。
2. 首次点 X 仍不可见：普通 invalidate 依赖排队 WM_PAINT，真实标题栏点击路径上它可能被
   按钮跟踪态压住。**改为 `invalidateNow` = invalidate + `UpdateWindow`**，绕过消息队列，
   武装即呈现。

**对照 focus**：确认框是自绘按钮对话框——`draw.jai draw_generic_confirm_dialog`
（圆角盒 + 头部条 + 消息行 + 右对齐按钮行，focus 按钮带描边环；`draw_button` 点击即应答、
点盒外 `close_dialog(.CANCEL)`）；文案与键位取 `widgets/unsaved_buffers.jai`
（Save `Y/S/A`、Don't Save `D/N`、Cancel `ESC/C`）；语义是 deferred quit
（`deferred_actions.jai defer_action_quit`：Save 先保存再退出）。原实现是底部一行 Y/N
文字提示，且 Y=直接放弃退出。

**修法**：
1. `openOverlay` 补 `invalidate`（顺带修掉 Ctrl+F 查找栏"首字符输入前不可见"的同病）。
2. 对话框做成组件：`dialog.zig GenericConfirmDialog` 的 `Button` 增加 `tone`
   （warning/destructive/neutral → theme `ui_warning/ui_error/ui_neutral`，focus 默认色
   F8AD34/772222/4C4C4C）；`paint.zig confirmDialogLayout`（**绘制与鼠标命中共用一份几何**，
   滚动条 sbThumbGeom 的模式）+ `drawConfirmDialog`。
3. 键位/语义照 focus：Enter=焦点按钮(Save)、Tab 循环、杂字符**只吞不应答**（原实现任意字符
   取焦点答案，焦点换成 Save 后按个 x 就会保存+退出）；Save=逐个保存脏缓冲（未命名走
   GetSaveFileNameW）后**重过退出闸**，仍有脏则重新弹框；Don't Save=放弃并退出；Cancel=撤回。
   Ctrl+W 关闭确认同款三按钮。
4. 同类排查：`save_all` 动作只翻 `workspace.active` 不切 buffer，会把当前缓冲内容写进所有
   脏文件路径（P0 级数据损坏）→ 改 `activateBuffer` 全切换。
5. 验收迭代：盒子居中于**编辑区**（客户区减状态栏）；阴影按 focus 原参数
   （外扩 `char_x_advance*2`、贴边密度 50%——8 层 ×8.3% alpha 叠加近似 focus 的
   shadow_dark 软边、**无**自加描边）；圆角 `floor(char_size/2)`；头部条顶圆角、底方角。

**红/绿**：main.zig 两个测试——`quitting with a dirty buffer asks first...`（脏→确认、
杂字符不应答、Esc 撤回、D 放过）与 `quitting with Save (Y) writes dirty buffers...`
（Y 保存到盘后重过闸）；`zig build test` **77/77**、`test-render` **98/98**。

**实机**（消息驱动，`tools/repro_quit.ps1`，含 `-NewFile` 走 Ctrl+N 的原始复现路径）：
WM_CLOSE 与 Alt+F4 两条路径确认框 **100-170ms 自绘**（修复前 3s 不画）、D 应答 ~0.5s 退出、
鼠标点 Don't Save 按钮退出、点盒外取消、Esc 撤回；几何实测盒子中心 674 对编辑区中心 675、
顶角圆弧 dy0→inset 10、阴影剖面 40px 内 13,13,13→13,19,19。受控场景
smoke/typing/overlay/cjk/global-keys **26 断言 0 失败**。

**工程注**：`create_new_file` 的另一半（`editor_manager.newUntitledBuffer` 定义）当时未提交，
一次 `git add src/actions.zig` 只把调用方扫进了提交 → HEAD 引用未定义符号、独立编译不过；
后续提交补齐并用 `git worktree add` 干净检出验证 HEAD 可独立构建（0703f70 复现失败、
补齐后通过）。

## 双击选中单词对中文/标点/空白失效（用户实机报告，2026-09-22）

**现象**：双击选词"失效"——英文单词正常，中文、标点、空白串毫无反应。

**真因**：双击与 Ctrl+D 共用的词判定只认 ASCII 字节（`std.ascii.isAlphanumeric or '_'`，
逐字节检查）。中文的 UTF-8 首字节永远不是 ASCII 字母 → 词扩展结果为空 → 直接不画选区。
实机复现对照：同一二进制双击英文单词出现选中矩形（~+3400 像素），双击中文 ≈0；窗口类样式
含 CS_DBLCLKS、消息链（collect→dispatch→mouseDoubleClick）逐层检查完好——坏的只有词分类。

**对照 focus**：`editors.jai select_word` + `utils.jai get_char_type`——按码点分类
（word=一切非分隔符码点，**CJK 全算**、数字、`_`；number=数字与 `.`，故 `3.14` 一段；
space；other=换行），AND 收窄扫描、行边界停、点在词后标点/行尾/EOF 时**借左词**。

**修法**：新增 `Buffer.codepointAt`（逐字节解码，间隙安全；注意 Zig 0.16
`utf8CodepointSequenceLength` 收**码点值**，按首字节须用 `utf8ByteSequenceLength`）与
`editor.selectWordAt`，双击与 Ctrl+D 两处共用。顺手按"检查所有同类"全量排查了
highlight/search 的 ASCII 判定（属另两个子系统，未动）。

**红/绿**：4 个新单测（CJK/标点/空白/借左词/3.14/行边界/空缓冲）先行写红；`test` **76/76**
（当时总数）、`test-render` 双模式通过。

**实机**：`tools/repro_dblclick.ps1`（SendMessageW 消息级双击 + 帧转储墨迹断言）——中文双击
从 ≈0 变为 **+8341 像素**选中矩形，英文路径无回归。

## 剪贴板 OpenClipboard 竞态静默丢弃复制/粘贴（回归中发现，2026-09-22）

**现象**：`test-render` 的"popup 粘贴"用例偶发失败（98/98 → 97/98 一次）——真实剪贴板往返里
`clipboardCopy("Y")` 写入失败，palette 粘贴读回上一次的 "42"。

**真因**：Windows 剪贴板独占是瞬态竞态（剪贴板管理器、另一个编辑器窗口、刚被销毁的属主进程
都会短暂持有），而 `clipboardWrite` / `clipboardReadUtf16` 对 `OpenClipboard` 失败一律
**静默 return**——复制无声丢失（用户可见：Ctrl+C 偶尔什么也没复制）。

**修法**：新增 `openClipboard(owner)`——5 次 × 10ms 有界重试（最坏 ~40ms，仅争用时），
写/读都走它。

**验证**：修复前在 kill 掉 app 实例后必现该失败；修复后连跑 3 次 `test-render` **98/98**。

## Ctrl+F 查找框直输英文无效、仅 IME 可进：overlay 吞字符键武装回声预算（用户实机报告，2026-09-11）

**现象**：Ctrl+F 打开的查找框里直接敲英文**一个都不进**；切到输入法（中文模式）组字提交反而能正常入框。

**真因**：`overlay.handleKey` 对所有按键无条件 `return true`（`overlay.zig`）。分发器
`drainInputFrame → noteKeyboardOutcome(handled=true)` 据此给**可打印键**武装 1 个回声抑制额度
（`text_input_count`），于是每个字符 keydown 紧随到达的**真实 WM_CHAR** 在 50ms TTL 内被
`Input.next()` 当回声丢弃，永远到不了 `overlay.handleText`。IME 侥幸能进：组字吃掉了 keydown 的
回声时机，提交串晚于 TTL，额度已作废。FINDINGS #16 修的"首字被吃"是同一机制的预算**挂起**，
本条是预算**每键必中**。诊断细节见 FINDINGS #20。

**对照 focus**：`go_to_line_dialog.jai:16` 把普通键交还内层 Text_Input（返回 **false**），字符经
TEXT_INPUT 事件入框；只有真正消费的键返回 true。

**修法**（两处）：
1. `overlay.handleKey` 尾部 `wantsTextInput(ev)`：无 Ctrl/Alt 且产生文本的键（printable KeyCode；
   OEM/小键盘键 KeyCode 非 printable、按 VK 段补齐）返回 **false** 放行，其余维持原消费。
2. 删掉 `widgets/mod.zig keyEvent` 里对 overlay 的二次路由：widget 分支已给过 overlay 首否决权，
   落空的键按 focus 的主循环走**全局键表**（裸键表无字母绑定、legacy switch 默认 false，穿透安全）。

**红/绿**：新增单测 `plain characters typed in an overlay reach its field`（main.zig，逐字符
KEYDOWN+WM_CHAR —— 既有测试只投裸 WM_CHAR，真键盘从不产生那种序列，所以一直绿着）
修复前红：字段只剩 `"."`（OEM 键 count=0 幸存、字母被吃）；`zig build test-render` 修复后 **86/86**。

**受控场景**：`overlay` 追加 `Send-Key` 直输两键 + `overlay text cp=` trace 计数断言（恰 7 条：
`const` 5 + keydown 直输 2），单跑 **5/5**。全量 `run_scenarios.ps1`：键盘相关场景全绿
（typing 2/2、overlay 5/5、global-keys 13/13、palette-keys 12/12、cjk 5/5）；失败均为环境/既有：
`blur` 5 条（前台被抢，需空闲桌面，见上一节）、`overlay-mouse-still-open` 1 条（100000 阈值对本次
24450 的开框像素差失配 —— **用修复前二进制复跑同样失败**，与本修复无关；其意图已由同场景
`inside-keeps-open` 覆盖）。

**同批登记（未修）**：用户先报"Ctrl+Shift+F 直接卡死"，复测不能复现。嫌疑是 `openSearchPalette`
在 UI 线程同步枚举 + 读盘（上限 64MB），冷盘时表现为秒级以上停顿；复现脚本
`tools/repro_csF.ps1` 已留库，复现前不动代码。见 FINDINGS #21。

**验收（本批）**：`zig build` ✓；`zig build test` **69/69**；`zig build test-render` **86/86**；
`zig fmt --check src` 干净；`check_layers.ps1` PASS。

**仍需人工确认**：Ctrl+F / Ctrl+G / Ctrl+H 各 overlay 直接敲英文、数字、空格、`./[` 等 OEM 符号
是否入框；带 Shift 的符号（`?` `>`）与中文 IME 提交是否照常。

## 审查 r2 落地（批次 0-3 + 工程链，2026-09-12）

对抗审查报告（`tools/baseline/ADVERSARIAL-REVIEW-r2.md`：Enter 不换行等 0.1-0.3 三条实测 +
P0/P1/P2/P3 全量清单）按其落地顺序分四批修复，逐条先坐实再修，详见 **FINDINGS #22**：
批次 0（`451d107`）Enter 键位 / 缩进转换 '\t' / `_FORTIFY_SOURCE=0` / tab_size 钳制；
批次 1（`9201741`）剪贴板精确分配 / 保存失败通知 / 统一退出闸口（X 与 Alt+F4 都过脏检查）；
批次 2（`0e46afa`）replaceAll UAF / nextOccurrence 堆溢出 / 命中按码点 / watermark / insert 原子性；
批次 3（`b171e67`）build kill 兜底 + 读循环硬超时 / joinAsyncLoad / 鼠标坐标符号 / revertToGdip。
工程链：**测试目标默认 ReleaseSafe**（`-Dtest-optimize` 可覆盖；exe 仍 ReleaseFast）——
旧行为下 69/69 是在关闭安全检查时跑出来的；repro_csF.ps1 退出码可判失败。

**验收（批次 0-3，本批）**：`zig fmt --check src` ✓；`zig build test` **72/72**（默认即
ReleaseSafe）；`zig build test-render` **92/92**（双模式）；`zig build` ✓（ReleaseFast）；
`check_layers.ps1` PASS；受控场景 **73/74**（唯一失败 `overlay-mouse-still-open` 为既有
阈值失配 —— 修复前二进制复跑同样失败，意图由同场景 `inside-keeps-open` 覆盖）。

**未竟（有意保留，见 FINDINGS #22）**：P1-8 的 tryInitD2d 早退泄漏与 swapchain 失败白窗
（前置条件不可构造，不动已验证的 D2D 主路径）；批次 4 的 P2-1 高亮语言、P2-2 面板索引、
P2-4 Tab 语义、P2-5 和弦失效、P2-6 构建面板尾部、P2-7 异步编码、P2-8 undo 清理、P2-3 正则；
批次 5 的 P3-7 分层/计数守卫、P3-8 驱动新鲜度、P3-9 文档计数更正。

**对抗审查（同日跟进）**：独立评审子代理 + 同类全量自查后修掉一个 Important 残留 ——
**AltGr（Ctrl+Alt）字符此前仍打不进查找框**：focus 的机制是 dialog 把 Ctrl+Alt 键也交还、
分发器 alt 在场即清预算；`wantsTextInput` 现对 `ctrl and alt` 交还（纯 Alt 仍消费，Alt+A =
replace-all）。单测补 AltGr/小键盘帧（字段断言 `ok.@6`）。另两条按 parity 记录不修：用户
config 绑**无修饰键**时 overlay 内敲该键会触发动作（focus 逐字相同，parseKeyCombo 已加警示）；
Alt+字母消费后预算挂 50ms（focus 无 TTL 挂更久，我们占优）。评审称 focus 的 alt 清零在
handled 分支外 —— 查实为 else 分支内，`noteKeyboardOutcome` 未动。复验：test 69/69、
test-render 86/86、overlay 场景 5/5。详见 FINDINGS #20 续。

## 失焦"隐藏末行"：滚动 tween 落点把 (scroll_line, scroll_px) 拆成一行（用户实机报告，2026-09-10）

**现象**：光标停在文件最后一行时，编辑器窗口**失去焦点**后末行消失，只剩倒数第二行贴在底部。

**结论：失焦不碰视口。** 受控驱动采到的真实失焦消息序列是
`WM_NCACTIVATE(0) -> WM_ACTIVATE(WA_INACTIVE) -> WM_ACTIVATEAPP(0) -> WM_KILLFOCUS`，**没有 WM_SIZE**
（`client ` trace 行数不变，`client=2374x1529` 与 `client_real=2374x1529` 全程相同），
`viewport killfocus scroll_line=1084 scroll_px=59825.2340 ... rows=26 lines=1111 pane_h=1479.0000 lh=55.138466`
与失焦前逐字段一致 —— 与 focus 原版语义一致（`draw.jai:915`：`editor_is_active := ... &&
Input.input_application_has_focus` 只改绘制外观）。失焦只是**触发了下一次全量重绘**，而那次重绘把真实状态画了出来。

**真因**：滚动 tween 的**落点那一帧**先从四舍五入后的 px 取 `scroll_line`、之后才把 `scroll_px` 吸附到 target，
于是两者差了一行。实测（1111 行、rows=26、max_scroll=1085、lh=55.138466）：`@round(1085*lh) = 59825` →
`floor(59825/lh) = 1084`，而吸附后的 px 正好压在 1085 行的边界上（`activePaneYOff == 0`，没有半行补画），
绘制窗口因此是 `[1084, 1109]`（`pane draw first=1084 last=1109 lines=1111`）—— **末行永远不画**。

**为什么只有失焦才看得见**：滚动快路径只位移 back buffer 并重绘暴露带，小数帧里画过的"末行半行"像素被留了下来；
而落点那一 tick 因为 `scroll_anim_active` 已变 false 走了"滚动条保持期"分支**没有排帧**，屏幕就停在上一帧。
于是**下一次全量重绘**（失焦/exposure 必然带来）才把真相画出来。诊断细节与命令见 FINDINGS #19。

**修法**（两处，都在滚动模型内）：
1. `viewport.rowFromPx(a, px)` 成为**唯一的 px -> 行**换算；tween 每帧（含落点）都从**最终生效的 px** 取行 ——
   落点先吸附 `scroll_px = target`，再由它取 `scroll_line`（`floor(px/lh)` 与 `activePaneYOff` 从此同源）；
   细粒度滚轮路径也改走同一函数。
2. 帧泵记住 `was_animating`：**落点那一 tick 照常排帧**（`invalidateScroll` + `UpdateWindow`），
   落点位置立刻上屏，不再依赖后面偶然发生的全量重绘。失焦路径同时抽成具名函数 `main.zig::onKillFocus`
   （语义不变：只清 IME 组合门闩），供回归用例走真实路径。

**红/绿**：`zig build test` 的 `the cursor-follow tween lands on the last row and a focus loss leaves it there`
修复前红（`expected 1085, found 1084`）；`zig build test-render` 的
`a full repaint after a focus loss keeps the last line's pixels on screen` 修复前红（`gutter_ink=0`）。

**受控场景 `blur`**（`tools/_regctl.ps1 -Scenario blur`，已纳入 `tools/run_scenarios.ps1`；
**跑一轮要起应用 + 抢焦点 + 14.5MB 帧转储，比较慢，建议单独抽时间跑**）：
焦点先真正交给编辑器（SendInput 点客户区 + 断言 `GetForegroundWindow == 编辑器`），`Ctrl+End` 到末行
（blur 用专门的 fixture：1110 行、**末行有字**），驱动进程再激活**自己的顶层窗口**把焦点抢走
（真实 `WM_KILLFOCUS`，断言 trace 段里新增 `msg 0x8 `），随后强制一次全量重绘并断言 12 条：
末行被覆盖（`pane draw last == lines-1`）、末行行底在窗格内、末行行带有文本墨迹（修复前 ~0、修复后 4240–5194）、
失焦期间**没有 WM_SIZE**、`viewport killfocus scroll_line` 未变、失焦前后末行 ink 相同。
**修复前该场景红 2 条**（`the paint stops at row 1108 of 1110`、`the full repaint after the focus loss dropped the last line`）。

**验收（本批）**：`zig build` ✓；`zig build test` **69/69**；`zig build test-render` **85/85**（D2D）、
**83/85 + 2skip**（gdip）；`zig fmt --check src` 干净；`check_layers.ps1` 严格模式 hard-A/B/C 全 0；
`check_claims.ps1` **38/38**。

**受控场景实测（这台机器、活动桌面）**：`tools/run_scenarios.ps1` 13 场景 **67/72 断言**；
失败的 5 条是 `overlay-mouse` 2 条（底部带没回到开面板前状态）与 `blur` 3 条
（`foreground` 被别的窗口占着 → 抢焦点失败 → 构不成真实失焦）。两者都是**共享/活动桌面**导致的环境问题：
`blur` 单独跑、桌面空闲时 **12/12 通过**（本批实测 2 次；期间另有 1 次因焦点被抢失败）。
**这两个场景与 A6 帧对比（`imgdiff.ps1 -PairList`）需要在桌面空闲时单独复跑**，见文末人工确认项。

**仍需人工确认**：
1. 在不同滚动位置（滚轮滚到底、拖滚动条到底、Ctrl+End）与**分屏**下，失焦前后末行是否都还在；
2. 抽时间在**空闲桌面**上单跑受控回归：`powershell -File tools\_regctl.ps1 -Scenario blur -OutFile x.png`
   （期望 12/12 断言）、`powershell -File tools\run_scenarios.ps1`（期望 13 场景全绿），
   以及 A6 帧对比 `tools/imgdiff.ps1 -PairList <pairs.txt>`（期望差异只有既有的三类）。


## 滚屏卡顿：交互帧等 vsync + 保持期空转重绘（用户第三轮复测，2026-09-10）

用户确认前两项已修复（组合串字号 ✓、palette/overlay 跟随 ✓），第三项「滚轮/拖动滚动条滚屏有明显卡顿」
仍在。这一轮先解决**度量问题**，再修真正的两处浪费。

**度量更正（重要）**：A9 的 `paint()` 帧耗时一直被**受控驱动自己的帧转储**污染 —— `_regctl.ps1` 默认
开 `FOCUSZ_FRAME_DUMP`，应用每一帧都要 GPU→CPU 读回 2374x1529（≈14.5MB）再写盘，于是每帧凭空多出
15–25ms；此前「20–30ms 抖动」的结论都建立在这上面。性能测量必须 `-FrameDump $false`。
（更正登记在 FINDINGS #17，真因与修法在 FINDINGS #18。）

**真因（帧转储关闭后实测，per-frame trace）**：

1. **交互帧每帧都在等 vblank**：`Renderer.present` 用 `Present(sc, 1, 0)`，滚动 tween / 拖动滚动条
   的每一帧都在里面阻塞一个 vsync 周期（`present` p50 16.8ms，而 D2D 绘制工作只有 1.4–2.4ms）。
   应用被合成器节拍钉住，下一轮输入只能排队 —— 这就是「拖不动/一顿一顿」的来源。
2. **1s 保持期内空转重绘**：滚完一次后滚动条进入 1s「保持期」，此间像素完全不变，帧泵却每 10ms
   重绘一帧（152 帧里 112 帧是这种滚动条-only 重绘），应用在这 1.3s 内一直卡在 vsync 上。

**修法**：

- `viewport.sbPaintNeeded`：跑 `sbOpacity`（推进保持→淡出状态机）但**不绘制**；帧泵在保持期/已淡出时
  直接 return，不再 `UpdateWindow`。淡出真正开始时仍会画（状态机就在这一步推进）。一次滚轮爆发的
  帧数 **152 → 69**。
- `Renderer.present(dst, w, h, animated)`：交互帧（tween / 拖动 / 淡出）用 **sync interval 0**，不再等
  vblank；普通重绘仍用 1。窗口化 flip-model swapchain 由 DWM 合成最新完成帧，不撕裂。

**实测**（`tools/_regctl.ps1 -Scenario wheel -Scroll down -FrameDump $false -FrameStats …`，解锁桌面）：

| 构建 | 帧数 | p50 | p95 | max |
|---|---|---|---|---|
| 修复前 | 152 | **16.51ms** | 16.89ms | 30.14ms |
| 修复后 | 69 | **3.75 / 4.11ms** | 7.21 / 7.83ms | 17.5 / 29.4ms |

16.51ms ≈ 一个 60Hz vsync 周期，正是「每帧等 vblank」的签名。原始数字见
`tools/baseline/frame_stats_wheel_nodump_ab.txt`。

**A6**：smoke / overlay / wheel / split / fonts 五场景与上一批、与同一二进制的另一次运行逐像素对比
（`tools/baseline/_ime_perf_pairs.txt`），差异仍只有既有三类（光标 5s 闪烁相位 / 单行文本 1px / 无），
**没有新的差异类别**；帧内容本身不变（改的只是呈现时机与是否重绘）。

**验收**：`zig build` ✓；`zig build test` **69/69**；`zig build test-render` **83/83**（D2D）/ gdip 81/83+2skip；
`zig fmt --check src` 干净；`check_layers.ps1` 严格模式全 0；`check_claims.ps1` **33/33**（新增 A10l/A10m）；
A6 五场景 10/10 断言。

**仍需你人工确认**：滚轮滚屏 / 拖动滚动条是否还卡（自动化只能证到帧耗时与帧内容，卡顿感是主观的）。
若仍有，下一步可查硬件/驱动、多显示器 DPI，或把帧泵从 10ms 定时器改成 focus 那样的连续 vsync 循环。
## IME 复测反馈修复：组合串字号 + palette/overlay 跟随 + 首字被吃 + 滚屏卡顿（2026-09-10，用户复测）

用户复测确认**候选列表已跟随光标 ✓**，随后报告四件事，逐条定位并修复：

1. **组合串（拼音，如 `ceshi`）字号很小**：IME 组合窗用它自己的默认字体（96dpi 系统面），在 200% DPI
   的窗口里远小于编辑器文字。修法：平台层 `setImeCompositionFont(win, face, height_px)`
   （`ImmSetCompositionFontW`，`lfHeight = -物理像素高`，face 用系统安装的 `Consolas` —— 嵌入的
   Fira Code 在 IME 进程里不可见），在 `WM_IME_STARTCOMPOSITION` 由 `paint.syncImeFont` 推一次。
   **实测回读**：真实 HWND 上 `ImmGetCompositionFontW` 得到 `lfHeight=-37 face=Consolas`
   （14pt @192dpi = 37px）—— 字号真的进了 IME，不是只调了 API。
2. **分屏后新窗格里第一次输入的第一个字被吃掉**：与分屏本身无关，是**输入抑制预算挂起**的缺陷。
   被消费的按键（`Ctrl+Alt+X` 和弦、`Alt+<字母>` 开 palette）会武装 `Input.suppress_text_input`，
   等它的 WM_CHAR 回声来花掉；但 `Ctrl+Alt`/`Alt` 组合在真实键盘上是 `WM_SYSKEYDOWN`，
   **不会产生任何 WM_CHAR**，预算于是一直挂着，把用户**下一个**字符当回声丢掉（之后恢复正常）。
   修法：预算加 `suppress_ttl_ms = 50ms` 有效期（回声在同一个消息批次里到达；过期即作废）。
   红/绿证据：`main.zig` 的 `a consumed chord does not eat the next typed character` —— TTL 临时改大
   时红（`expected 721, found 720`，正是用户描述的丢字），改为 50ms 后绿。
3. **palette 等其他 widget 组合同样有问题**：主窗口的锚点管不到别的窗口。修法：①主窗口
   `caretClientPos` 现在**优先**返回 overlay 输入行的 caret（`overlayInputCaretPos`，与 `paintOverlay`
   共用同一张 prompt 表，Ctrl+F/H/G 打字时组合窗贴到那一行）；②palette 是独立顶层窗口，给它自己的
   `WM_IME_*` 处理 + `inputCaretPos()`/`syncIme()`（与 palette 绘制共用 `promptText()`）。
4. **滚轮/拖滚动条滚屏明显卡顿**：测量得 `setImeCompositionPos`（4 次 IMM 调用）**29.3µs/次**、
   `syncImePos`（含光标测量）**0.6µs/次**；第一批把这两个调用挂在**每帧**上（输入帧尾 + 帧泵 tween），
   真实输入法进程在场时这笔开销不能忽略。修法：`App.window.ime_composing` 门 ——
   **只有组合进行中**（`WM_IME_STARTCOMPOSITION` .. `WM_IME_ENDCOMPOSITION`）才测量并调 IMM，
   其余时间两次调用退化为一次 bool 判断（滚屏路径 **0** 次 IMM 调用）。
   同时登记 FINDINGS #17：解锁桌面下 wheel 的 paint p50 本身在 20–30ms 抖动（`Present(1,0)` 等 vsync），
   **单轮 frame stats 不足以判定性能回归**，要看低方差的度量（本批用的是单次调用耗时 + 每帧调用次数）。

**验收**：`zig build` ✓；`zig build test` **69/69**；`zig build test-render` D2D **82/82**、
gdip **80/82 + 2skip**；`zig fmt --check src` 干净；`check_layers.ps1` 严格模式 hard-A/B/C 全 0；
`check_claims.ps1` **31/31**；A6 12 场景 **60/60 断言** + 帧像素对比（见下）。

**A6 本批实测**（`tools/run_scenarios.ps1`；帧对比 `tools/imgdiff.ps1 -PairList tools/baseline/_ime_pairs3.txt`，
**A6 本批实测**（`tools/run_scenarios.ps1`；帧对比 `tools/imgdiff.ps1 -PairList tools/baseline/_ime_pairs3.txt`，
容忍区沿用 5s 光标闪烁 `125,55,40,70`）：

| 对比组 | 结果 |
|---|---|
| 改前基线 vs 本批（跨 3 个批次） | smoke / overlay / wheel **IDENTICAL**，其余 1109–7709 px |
| 上一批 vs 本批 | overlay / fonts / wheel / global-keys / 通知窗 **IDENTICAL**，其余 1210–9298 px |
| 本批同一二进制跑两遍（方差基线） | overlay / overlay-mouse / fonts / wheel / palette-keys / notify-stack / cjk / 通知窗 **IDENTICAL**，其余 6401–11718 px（smoke 7611 与上一组**同值同 bbox**） |

差异仍只有三类（与上一批的定性一致；改前两次同二进制对比是 7666 / 17547 px）：①光标 5s 闪烁相位
（1210 / 1265 / 1416 px，bbox 就是光标块）；②某一行文本整体下移 1px（6401 / 9298 / 11718 px，bbox 是一行
文本带；改前 `ctl_typing_r1` vs `ctl_typing_r2` 在同区间也是 6401）；③构建耗时文案（build 面板
`2.1s` vs `0.8s`、global-keys 状态栏 `exit code 1 in 2.0s` vs `0.8s`）。**本批没有引入新的差异类别。**

**仍需人工确认**（自动化只能证到 API 与几何正确，组合窗/候选窗是系统或输入法自己画的窗口）：

1. 输入中文时，**组合串（拼音）字号**是否与编辑器文字相称（不再是小字）；
2. 在 **palette**（Alt+X / Ctrl+P）与**查找/替换/跳转行**里打字，组合窗是否贴着该输入行；
3. 滚轮滚屏 / 拖动滚动条是否还有明显卡顿 —— 若仍在，说明与 IME 路径无关（该路径已 0 次 IMM 调用），
   下一步查滚动渲染本身（见 FINDINGS #17：vsync Present + 10ms 帧泵）。
## IME 组合窗/候选窗跟随光标（缺陷修复，2026-09-10 用户实机报告）

**缺陷**：中文输入法可以输入，但**输入法的候选选择列表出现在窗口左上角**，不跟随编辑器光标。

**根因**：全项目（含参考实现 focus，Jai 原版）**从未处理 IME 窗口定位** —— `grep -i 'Imm|WM_IME' src/`
与 `focus/src/` 均为空，从没调用过 `ImmSetCompositionWindow` / `ImmSetCandidateWindow`。IMM 的默认行为
就是把组合窗与候选窗放在它自己的默认位置（窗口左上角附近），与光标在哪无关。

**修法**（两次提交，各自完整验收）：

1. `ea26a75` — 光标客户区像素位置抽成**单一纯函数**：`paint.caretRowOffset`（折行取段行，否则取距首行
   的行数）+ `paint.caretOrigin`（x = 窗格原点 + gutter + padLeft − scroll_x + `measurePrefixBytes`；
   y = 窗格原点 + padTop + 行 × lineHeight + 亚像素偏移）+ `paint.caretClientPos`（活动窗格、`paneRect`
   原点、`activePaneYOff` 亚像素余量）。`drawPaneBody` 的光标块绘制**改为复用同一函数**（只有一处真相）；
   取整用 `@floor`，与 `Renderer.fillRect` 对 x/y 的 floor 一致 → 锚点就是绘制块的首个像素。
2. `35787ef` — 接入 IMM：平台层 `platform.setImeCompositionPos(win, x, y)`（`ImmGetContext` 失败即
   return；`COMPOSITIONFORM{CFS_FORCE_POSITION}` 钉组合窗 + `CANDIDATEFORM{dwIndex=0,
   CFS_CANDIDATEPOS}` 钉候选列表；`defer ImmReleaseContext`），`paint.syncImePos(a, force)` 带位置缓存
   （**没移动就不进 IMM**）。触发点：`WM_IME_STARTCOMPOSITION` / `WM_IME_COMPOSITION`（**不拦截消息**，
   仍交回 DefWindowProc）、每个输入帧尾（打字/退格/方向键/Home/End/PgUp/PgDn/Ctrl+G/鼠标点击/滚轮/
   切窗格/折行开关）、帧泵 tween 帧、`WM_SIZE`。`build.zig` 的 exe / test / test-render **三个目标**
   都链 `imm32`（少一个 `zig build test` 就链不上）。

**不变量**：不拦截任何 `WM_IME_*`、`TranslateMessage` 调用点不变 → `WM_CHAR` 路径、代理对合并、
`text_input_count` 抑制全部未动（`cjk` 场景不回归）；palette/notify 是独立窗口，本轮不做其 IME 定位
（保持系统默认行为，无回归）。

**新增单测**（`src/test_render.zig`，7 例）：①锚点与**绘制块像素 bbox** 逐像素相等（D2D；GDI+ 回退
后端本身把矩形画在 +0.5px 处、允许 1px，见 FINDINGS #15）；②多窗格（左右/上下）含窗格原点；
③gutter 开关与水平滚动；④折行段行；⑤滚动亚像素余量；⑥锚点只在光标移动时才推（缓存 + force）；
⑦无 HWND 时 no-op、真实 HWND 上连续定位不泄漏上下文（本机实测 `ImmGetContext` 成功：`context=true`）。

**验收**：`zig build` ✓；`zig build test` 68/68；`zig build test-render` D2D 76/78、gdip 74/78 + 2skip
—— 唯一失败的 2 例是 FINDINGS #10 的**剪贴板环境问题**（桌面锁屏、`LogonUI` 占用剪贴板），已用
`git stash` 在父提交 `ea26a75` 上复现**同样 2 例**失败，与本批无关；`zig fmt --check src` 干净；
`check_layers.ps1` 严格模式 hard-A/B/C 全 0。

**A6 本批实测**（`tools/run_scenarios.ps1`：**12/12 场景、60/60 断言通过**，与 P6 基线一致；
帧像素对比 `powershell -File tools/imgdiff.ps1 -PairList tools/baseline/_ime_pairs.txt`，容忍区沿用 5s
光标闪烁的 `125,55,40,70`）：

| 对比组 | 结果 |
|---|---|
| 改前基线 vs 本批（12 场景 + 通知窗） | overlay / split / wheel / palette-keys / cjk / 通知窗 **IDENTICAL**；其余 7611 / 1265 / 1210 / 636 / 1416 / 7666 / 1109 像素差异 |
| 同一新二进制跑两遍（run1 vs run2，方差基线） | typing / overlay / build / split / wheel / 通知窗 **IDENTICAL**；smoke 7611（**同 bbox**）、overlay-mouse 1210、fonts 1416、palette-keys 1210、notify-stack 6401、global-keys 1210、cjk 1265 |

差异**逐条定性**，全部落在改前就存在的跑批方差内（改前的两次同二进制对比：`ctl_typing_r1` vs
`ctl_typing_r2` = 7666 像素、`ctl_typing_run` vs `ctl_typing_r2` = 17547 像素）：

1. **光标闪烁相位**（1210 / 1265 / 1416 像素，bbox 就是光标块）：闪烁是墙钟 5s 周期
   （`since_input < 1000 or blink_on`），两次运行的相位不可控；候选窗是系统顶层窗口，不在应用自绘帧里，
   与「候选窗跟随光标」这件事无关；
2. **某一行文本整体下移 1px**（6401 像素，bbox y=1004..1043；把 A 的 y 行与 B 的 y+1 行比较差异为 0）：
   条带缓存/子像素余量的既有抖动 —— 改前 `ctl_typing_r1` vs `ctl_typing_r2` 在同一区间也是 **6401**；
3. **构建耗时文案**（build 场景 636 像素：面板里 `2.1s` vs `0.8s`；global-keys 场景 1109 像素：状态栏
   `exit code 1 in 2.0s` vs `0.8s`）：真实编译时长每次不同。

结论：本批**没有引入任何新的像素差异类别**；光标绘制与改前逐像素一致（`zig build test-render` 的像素
用例同样通过）。

**候选窗是否真的贴着光标：用户复测已确认 ✓**（2026-09-10：「编辑器中输入法候选列表正常」）。
下面这组步骤保留为复现/回归口径；自动化能证到的仍只是「锚点 == 绘制块首像素」+「IMM 调用成功」，
候选窗是系统/输入法自己画的顶层窗口，进程内无法断言：

1. `zig build` 后运行 `zig-out\bin\focusZ.exe`（或 `zig build run`），打开一个文本文件；
2. 切到中文输入法，在**编辑器中部**输入拼音 —— 候选列表窗口的左上角应落在**光标块**上（Microsoft
   拼音把候选窗左上角放在该点；不同输入法可自行微调，但绝不该再停在窗口左上角）；
3. **窗口底部**（光标在最后一行）再打几个字；
4. **右侧窗格**：Ctrl+Alt+X 分屏 → 点右窗格 → 再输入，候选列表应贴着右窗格里的光标；
5. `Alt+Z` 打开折行、滚轮滚到别处，再输入一次，确认候选列表跟着**新光标位置**；
6. 组合进行中用方向键/Home/End 移动光标，确认候选窗跟着走（这是 `WM_IME_COMPOSITION` + 每输入帧尾
   两个触发点的作用）。

注意：IMM 的这两个调用是**建议**（`CFS_FORCE_POSITION` / `CFS_CANDIDATEPOS`），个别第三方输入法可能
完全自绘候选窗而忽略它；此时表现与修复前一致（不是回归）。

## P6 收尾：声称对账 + 驱动断言化 + 通知可见性 + CJK 实机路径（2026-09-11）

对抗审查判定"主体验收通过、3 项收尾未闭环"后的收尾批次，四件事各自独立提交：

1. **声称 vs 代码逐条对账**（`tools/baseline/CLAIMS-AUDIT.md` + `tools/check_claims.ps1`）：
   把 README/METRICS/FINDINGS 里所有"已改/已做/已实测/已通过"逐条用 grep 或重跑核对，
   20 条最易漂移的事实落成可执行断言（失败即 exit 1）。**最重要的发现是 A6 空断言**：
   `ctl_overlay_a ≡ ctl_smoke_b`（IDENTICAL）、`ctl_build_a ≡ ctl_overlay_a`，与 smoke 的差异只有
   caret 区 1210 px —— v1 驱动的 overlay/build 场景按键从未送达应用，那些"IDENTICAL 通过"
   只证明"两次一样"，不证明"两次都对"（FINDINGS #2b）。
2. **受控驱动修好 + 新增 5 个受控场景**（`tools/_regctl.ps1`、`tools/run_scenarios.ps1`）：
   ①注入改 queued `PostMessage`（真实 WM_KEYDOWN/WM_CHAR/WM_*BUTTON），修饰位由测试开关
   `FOCUSZ_TEST_INPUT=1` 下的 `WM_APP_TEST_KEY` 显式携带（锁屏时注入的修饰键进不了应用线程）；
   ②抓取改用 `FOCUSZ_FRAME_DUMP`（应用自绘帧，锁屏/遮挡下依然有效且必定是最新 —— PrintWindow
   对 D2D flip-model swapchain 会返回旧表面）；③**每个动作后跟 ASSERT**（差异像素 / 窗口可见性 /
   `FOCUSZ_TRACE` 行），失败即非零退出。新场景：`overlay-mouse`、`palette-keys`、`notify-stack`、
   `global-keys`、`cjk`。
3. **通知可见性定性并修复**（FINDINGS #3 闭环）：真因是 `notify.zig` 的 `alphaNow()` 把保持期也算进
   淡出（累加器初值 255），返回给 `UpdateLayeredWindow` 的 `SourceConstantAlpha` 恒为 0 —— 窗口
   `WS_VISIBLE`、内容也画了，但整段 2.5s hold 全透明。修法：初值改 0（淡出 255→0 不变）。
   不改 ShowWindow 时机、不抢焦点、不升级 D2D。
4. **CJK / emoji 的 WM_CHAR 路径实机验证**（`cjk` 场景）：用 `WM_CHAR` 注入「你好，世界」+
   surrogate pair 😀，断言字形墨迹像素 + `FOCUSZ_TRACE` 的 `text_input cp=0x4F60 / cp=0x1F600`。
   **注意**：这覆盖的是 **IME 提交之后的 WM_CHAR 路径**；真实 IME 组合（候选窗、`WM_IME_*`）的
   **窗口定位**已在后续批次实现（见文首「IME 组合窗/候选窗跟随光标」一节），候选窗是否贴着光标
   仍需人工确认。

**验收**：`zig build test` 68/68；`zig build test-render` 71/71（D2D）/ 69+2skip（gdip）；
`zig fmt --check src` 干净；`check_layers.ps1` 严格模式 hard-A/B/C 全 0；
`tools/run_scenarios.ps1` 12 个场景 **60/60 断言通过**（逐项数字见该脚本输出与 CLAIMS-AUDIT.md）。

## 四层架构落地（2026-09-10，P2b-2 / P3 / P4 / P5）

focus 的四层封装在本批次全部就位：**平台层 `src/platform/`**（P1：窗口/消息/系统服务 + 29 个同形
薄封装）、**事件层 `src/input/`**（P2：消息→事件→键位表/动作）、**组件层 `src/widgets/`**（P4）、
**渲染器**抽小为 `src/render/{text,strips}.zig`（P3），像素测试脚手架另立 `src/test_render.zig`（P5）。
每层边界见下文「四层边界」。

- **P2b-2 事件层派发**（`37a33b8`）：wndProc 只做「输入消息 → `input.translate` → `input.push`」，
  主循环每帧 `beginFrame → 抽干 → widgets/键位派发 → endFrame`（顺序不可换：beginFrame 清上帧
  派生位，push 在其后）；`keymap.zig` 的 1022 行 switch 整体迁到 `actions.zig::execute`，
  修饰键判定读 `a.input.mods` 而非 `GetKeyState`；`main.zig` 的 Win32 输入调用清零（hard-A 0）。
- **P4 组件层**（`51fb195`）：`src/widgets/mod.zig` 提供 `ActiveWidget`/`activeWidget`/`dispatch`/
  `update`/`hotAt`（focus `main.jai:298` 语义：活动组件先于全局键位表）；overlay（含鼠标列表
  点击/框外关闭）、build_panel（仅面板可见时的面板内事件）、palette（保留独立窗口 + `Scope.palette`
  默认键位表，字符输入与 Ctrl+V 仍自处理）、notify（只 update + draw）、editors（`main.hitTest`
  迁移，**命中数学逐行不变**）；`overlay` 的鼠标收件里只有**"框外关闭"可达**（列表行点击只对
  `.commands`/`.files` 生效，而这两个 kind 走独立 palette 窗口——见 FINDINGS #13）；
  `overlay.kind == .confirm` 泛型化为 `GenericConfirmDialog`；
  palette/notify 的 raw 调用清零，check_layers 白名单清空。notify 不属组件层调度：它由自己的 10ms
  `WM_TIMER` 驱动 `update`/淡出，组件层只负责 editors/overlay/build_panel/dialog。
- **P3 渲染器缩小拆分**（`90d5898`）：抽出 `src/render/text.zig`（字体集合 / DWrite 回退构建 /
  测量缓存 / UTF-16 / `fallbackGlyphAvailable`）与 `src/render/strips.zig`（strip 条目 / 每帧预算 /
  gen 失效 / `drawStrip`）；**双后端与 frame/back buffer/present/shiftFrame 不动**，不可变项
  （shiftFrame 经 aux 的两段区域拷贝、`frame_bmp` 身份恒定、strip 用第二个 device context、
  clip 用 ALIASED、设备丢失连续 3 次失败回落 GDI+、增量滚动快速路径判定）全部保持；
  render.zig **2042 → 1471 行**（新增 text.zig 456 / strips.zig 227，用 `anytype` 接收 Renderer
  以避免 `src/render/**` 回指 render.zig 的 import 环）。
- **P4 收尾：共享图元**（`a2f6fd4`）：`paint.zig` 补上 focus draw.jai 词汇的薄封装
  `drawRect` / `drawRoundedRect` / `drawBorder` / `drawButton` / `drawTextInput` / `drawScrollbar`
  （+ `drawText`），palette/notify 的形状与文字绘制改走它们——同形转发，像素一致；
  palette 人工截图（`_reg.ps1 -Scenario palette`）与 A6 七场景复验通过。
- **P5 像素测试迁移 + 分层判据归零**（本批次）：`main.zig` 的 14 个像素/后端测试整体迁到新建的
  `src/test_render.zig`（`build.zig` 的 `test-render` 根改指它；该文件回指 `main.zig`，
  输入帧测试仍在本套件内运行）；`tools/check_layers.ps1` 给 `src/test_render.zig` 加测试脚手架
  例外（可直接建离屏 DC 读像素），于是 **hard-A / hard-B / hard-C 首次全 0**，
  `check_layers.ps1`（严格模式）不再需要 `-Baseline` 就能 PASS。`main.zig` 1839 → 724 行。

顺带（`12a7061`）：two-pane / split 像素用例固定 caret 闪烁相位——caret 走墙钟 5s 周期，
相位边界落在两次比较帧之间时会误报一个 11x27（=297px）的 caret 单元差异；修复后两种后端
各 20 次连续运行 0 失败。

**验收（每阶段同一套命令）**：`zig build`；`zig build test` **68/68**；`zig build test-render`
**71/71**（D2D）；`FOCUSZ_BACKEND=gdip zig build test-render` **69 pass + 2 skip**；
`zig fmt --check src` 干净；帧耗时（wheel down）p50 10.13ms / p95 16.69ms / max 37.36ms
（P0 基线 16.51 / 16.91 / 79.75）。

> ⚠️ **本段原先声称的 A6 结论（"overlay/build … 全 IDENTICAL"）在 P6 对账中被判定为空断言**：
> v1 驱动用 `keybd_event` 注入，overlay/build 两个场景的按键从未送达应用，两次跑的都是"什么都没发生"
> 的同一状态（`ctl_overlay_a ≡ ctl_smoke_b`、`ctl_build_a ≡ ctl_overlay_a`，与 smoke 的差异只有
> caret 区 1210 px）。详见 `tools/baseline/CLAIMS-AUDIT.md` §5 与 FINDINGS #2b；
> P6 重写了驱动并给每个动作加了断言，正确结果见下方「P6 收尾」一节。

## 测试工具优先级（用户决策，2026-09-10）

<!-- test-tool-priority: orca-first -->

**优先 orca computer-use，行不通再用 PowerShell 脚本（`tools/_regctl.ps1` / `run_scenarios.ps1` / `imgdiff.ps1` 等）。**

理由（本会话实证）：

- **orca 的观测面是"人眼所见的桌面"**，能看见**应用自绘帧之外**的东西：IME 组合串与候选窗、系统对话框、
  DWM 边框/阴影、其他窗口、多显示器与 DPI、真实输入法与键盘布局，以及"卡不卡"的手感。
  本会话中"IME 候选窗不跟随光标""组合串字号过小""末行失焦隐藏"都是这一层才暴露的。
- **PS 脚本的观测面是应用自绘帧 + 内部状态**（`FOCUSZ_FRAME_DUMP` / trace 证人行 / 事件表 / 像素 diff）：
  它能逐字节比较、断言内部不变量、批量与 CI（`run_scenarios` 13 场景 60+ 断言、`check_claims` 38 条），
  但**看不到帧外像素**，且合成输入（`PostMessage`）不等于真实输入。

判定与回退（避免把规则用成教条）：

1. 现象/交互落在**帧外或端到端**（IME、系统 UI、跨窗口、真实输入法、DPI/多显示器、手感初筛）→ **orca 优先**。
2. 现象落在**帧内或需要内部不变量**（文本/光标/滚动/面板/覆盖层/像素一致/事件表）→ 用 PS 脚本，
   更便宜、可逐字节、可批量、可进 CI。
3. orca **行不通**时才回退 PS 脚本（并在提交信息或记录里写明原因）：
   - 需要数百次可重复断言或无人值守 CI（无桌面会话）；
   - 需要逐字节像素或内部状态（`scroll_line`、事件表、AA 差异）而 orca 只能给视觉判定；
   - orca 在该场景识别不稳定（OCR/视觉假阳假阴）。
4. 无论走哪条路，都必须守住已登记的判据纪律：
   - 截图/断言前**先断言状态变化**（FINDINGS #2b：不允许"两张图一样"当成功）；
   - 性能测量必须 `-FrameDump $false`（FINDINGS #17：帧转储本身让每帧多 15–25 ms）；
   - **禁止空断言**（`ctl_overlay_a ≡ ctl_smoke_b` 曾让 build/overlay "IDENTICAL 通过" 失效）；
   - 发现"帧外缺陷"后尽量固化成可断言回归（探针读回真实值 + trace 交叉断言），否则下次仍只能靠人工撞到。

## F8 死分支删除 + 构建面板文案修正（2026-09-10，P2b-1）

**F8 是死代码 + 文案自相矛盾**：`main.zig` 的 legacy 键分支里有一个 `VK_F8 → 切换构建面板`，
但 `keymap.zig:327` 先把 F8 映射为 `go_to_next_build_error` 并消费按键——该分支**不可达**；
面板文案却写着 "(F8 hide)"，应用宣称的与实际相反。

权威语义取 focus 默认配置（`focus/config/default.focus-config:341,407-410`）：
`Ctrl-B = toggle_build_panel`、`F8 = go_to_next_build_error`、`Shift-F8 = go_to_previous_build_error`。
实机探针（`tools/_f8_probe.ps1`）证实：Ctrl+B 后面板出现（718 410 px 变化），按 F8 后
**面板不变**（差异仅 484 px，落在右侧滚动条列）——即 F8 从不隐藏面板。

处理：删除不可达分支（不构成行为变化），面板文案改为
`(Ctrl+B hide)` / `(F4 next / Shift-F4 prev / Ctrl+B hide)`——**只修错误的那一段**，
`F4 / Shift-F4` 是可达的真实行为（`main.zig` 的 `gotoBuildError(a, hwnd, !shift)`），保持不动。
验证：`zig build`、`zig build test` 55/55、`zig fmt --check src` 干净；F8 探针复跑
`f8_1_panel_open` vs `f8_2_after_f8` **IDENTICAL**（删除后按 F8 仍无可见效果，行为不变）；
A6 受控对比 overlay **IDENTICAL**。


focusZ 是对 **focus 编辑器**（`D:\code\awesome-editor\focus`，Jai 实现）的 Zig 0.16.0 + GDI+ 复刻。本文中及代码注释里的 "focus" 均指该项目，其完整源码（`src/`、`modules/`、`config/`、`langs/`）可直接对照参考。

## Ctrl+C 视口跳动 + 整行复制不可达（2026-09-10，c15-copy-no-scroll）

用户报告：**滚动到编辑器最下面只显示半行时按 Ctrl+C，屏幕跳动到下方显示完整行**。根因：Ctrl+C 由 keymap 的 `.copy` 接管，选中复制后落到 `executeFocusCommand` 尾部统一的 `afterEdit`——其中的 `ensureCursorVisible`（光标跟随）把半可见的光标行推到完整可见。复制不改变任何状态，本就不该走 afterEdit（focus 从不为 copy 滚动视口）。

排查还暴露**第二个真 bug**：`.copy` 无选区时直接 return——而 focus 语义是"无选区复制整行"（主 switch 的 `doCopy` 实现了但永远不可达，因为 keymap 先消费了按键）——**无选区 Ctrl+C 实际上什么都没复制**。

修复：`.copy` 无选区改走 `doCopy`（恢复整行复制），无论哪种情况都提前 return 跳过统一 afterEdit；主 switch 后备路径的 `'C'` 分支同时置 `handled=false`（该标志只控制 afterEdit，消息仍被消费；剪切/粘贴保持 afterEdit——它们是真实编辑）。回归测试：光标行置于窗底半可见行（`scroll_line = caret - rows + 1`，floor 行数下天然存在）断言 copy 后 `scroll_line/scroll_px/px_target` 不变 + 整行复制恢复；实机 `tools/_copy_jump_check.ps1`：Ctrl+End→上滚一格（光标行出窗）→Ctrl+C，前后整窗截图**逐字节一致**，剪贴板 = `row 80\n`（整行含换行，focus 语义）。


## 弹出窗体粘贴修复（2026-09-10，c14-popup-paste）

用户报告 **Ctrl+F / Ctrl+Shift+F 弹出的窗体不能粘贴**。排查结论：**所有**弹窗的
Ctrl+V 都是死的——主窗口 overlay 键路由（Ctrl+F/H/G）与 palette 窗口 wndProc
（Ctrl+Shift+F 工程搜索、Alt+X、Ctrl+P、Ctrl+Alt+P、主题/语言面板）的
WM_KEYDOWN 都只处理 ESC/回车/退格/方向/翻页，`'V'` 落进空 `else` 被吞；
WM_CHAR 的 0x16 控制字符回显又被 `cp >= 0x20` 过滤。notify 通知窗是纯展示，
无输入，不需要处理。

修复：`editor_manager` 抽出无上下文的 `clipboardReadText`（palette 不持
`*App` 也能用）；主窗口 overlay 加 `overlayPaste`（find/replace 双字段/
go-to-line；Y/N confirm 无字段自然忽略）；palette 加 `Palette.paste`
（search 模式粘贴后走 `rerunSearch` 活搜索，主题模式走 preview）。单行
字段把 CRLF 折叠为一个空格（`\r` 丢弃、`\n`→空格），避免多行复制把
模式串撑爆。测试走**真实剪贴板**往返断言 8 个字段场景（运行测试会短暂
替换剪贴板内容）；实机验证 `tools/_paste_check.ps1`：剪贴板注入
"const"→Ctrl+F→Ctrl+V 截图读回 `Find: const`；"fn"→Ctrl+Shift+F→Ctrl+V
读回 `Search: fn` 且结果列表实时刷新。



## D2D 完工三件事（2026-09-10，c13-d2d-complete）

c11 回归时 D2D 后端"能用、默认启用、不崩"，但离完成差三件事，本批次全部关闭：

1. **strip 缓存在窗格裁剪下恢复工作**（也是当时唯一失败的测试 tween shift
   frames 的根因）。修法不是在裁剪内换靶（两次实测都是 strip 收到 0 像素：
   `SetTarget` 不允许在已压裁剪时调用，而把裁剪重压到 strip 靶上会把坐标
   系重释到 strip 空间），而是给 strip 开**同一 D2D 设备上的第二个设备上下
   文**（`strip_ctx`）：strip 在自己的上下文里无裁剪渲染（等价于 GDI+ 路径
   换入 strip Graphics），帧上下文的窗格裁剪全程不动，成品仍在裁剪内
   `DrawBitmap` blit。配套修 paint.zig 的滚动快速路径：**向上滚动时无条件
   重绘底部边缘带**——目标位置整行对齐（`scroll_yoff == 0`）时干净重绘在
   底部空隙什么都不画，而 shift 进去的陈旧文字像素必须擦掉（这就是
   `got ff404449 want ff0d0d0d` 那半行的来源）。shiftFrame 也简化为经 aux
   的两次区域拷贝（不再整帧拷贝+交换 frame/aux 身份）。
2. **DWrite 字体回退真正接通**（c9 的迁移动机）。原实现 text format 建在
   只含内嵌 Fira Code 的自定义集合上且无回退链，中文/emoji 仍是豆腐块。现
   在 `IDWriteFactory2::CreateFontFallbackBuilder` 建三条映射（emoji →
   Segoe UI Emoji；CJK → YaHei 等六候选；兜底 → Segoe UI Symbol），目标
   家族在系统集合解析，`IDWriteTextFormat1::SetFontFallback` 挂到 format
   上（绘制与测量同享）。测试用 `MapCharacters` 探针（`fallbackGlyphAvailable`
   + 手写最小 `IDWriteTextAnalysisSource`）权威断言映射成立，并按墨迹像素
   数区分真字形与空心豆腐框；实机截图确认 你好世界/😀🚀✨ 均为真实字形
   （补上了 c11 未覆盖项）。注意语义：**布局分析器先查基础字体覆盖、只对
   缺失字符走回退**；`MapCharacters` 本身不做基础覆盖检查（'A' 也会命中
   兜底映射），探针已按分析器语义先查基础字体。
3. **flip-model swapchain 呈现**替换全帧 CPU 拷贝（2000×1400 下每帧 11MB
   的 `mapFramePixels`+`SetDIBitsToDevice`）。窗口渲染器（`attachHwnd`）
   改为：常驻 **canvas 纹理**（`CreateTexture2D` + BIND_RENDER_TARGET）作
   D2D 靶位图——flip 每帧丢弃后缓冲内容，增量滚动模型必须有一块持久的帧
   存储——present 时一次 `CopyResource` 进后缓冲再 `Present(1,0)`。实测
   `CreateBitmapFromDxgiSurface` 对 DXGI 表面位图**只接受
   `TARGET|CANNOT_DRAW`**（TARGET 单独用返回 E_INVALIDARG）；CANNOT_DRAW
   不影响 `CopyFromBitmap`（shift 与测试读回都靠它）。无窗口渲染器（测试）
   保持设备位图 + CPU 拷贝路径，`readbackPixels` 两条路径通用。设备丢失
   （`D2DERR_RECREATE_TARGET`/Present 失败）自动重建整条设备链，连续三次
   失败永久回落 GDI+；`present()` 因此改回 bool，失败时 paint 侧标记全量
   重绘。

顺手清理：D3D11 设备加 `SINGLETHREADED`（全部渲染调用都在 UI 线程）；两个
上下文显式 `SetTextAntialiasMode(GRAYSCALE)`（GDI+ 路径是
AntiAliasGridFit，ClearType 会在透明 strip 上出彩色镶边）；位图去掉遗留的
`GDI_COMPATIBLE`。新增测试：字体回退探针 + 绘制墨迹、隐藏真窗口的
swapchain 双帧呈现。`zig build test`、`test-render` D2D/GDI+ 双后端全绿
（46/46）；实机 smoke（中文/emoji 截图）与 wheel（滚回后状态栏 0 像素差）
通过，trace 无设备丢失。

## 命令面板/通知空白（用户报告，根治）（2026-09-10，c12-overlay-renderers）

用户报告 **Alt+X 命令面板没了**。实测：面板窗口确实被创建、`FocusedPalette` 可见、
位置尺寸都对，但**整窗全透明**——`UpdateLayeredWindow` 上传的 DIB 里不透明像素是
**0/1744200**。

**根因**：`Palette` 与 `Notify` 共用**主 renderer**（`self.renderer = &a.renderer`），
却拿它往**自己的内存 DC** 画（`createForHdc` → 32bpp DIB → `UpdateLayeredWindow`）。
c10 让主 renderer 升级到 D2D 后，这条路径就死了：D2D 帧**从来不创建 GDI+ Graphics**，
`createForHdc` 绑上去之后每个绘制调用都静默 no-op。面板于是画出一张全透明位图。
更糟的是主 renderer 是共享的，切后端会连带影响主窗口。

**修法**（结构上分清职责）：

- `Renderer.startup()` 只做 GDI+ 初始化；D2D 升级拆成显式的
  `tryUpgradeToD2d()`，**只有窗口 renderer 调用**它。
- `Palette` / `Notify` 各自持有**独立**的 `Renderer`（不再共享 `a.renderer`），
  在 `create()` 里初始化，并且**永不升级 D2D**——它们要往外部 DC 画。
- `rebuildRendererResources()` 一并重建两个覆盖层 renderer 的资源，
  所以字号/主题变化时覆盖层跟着走。
- 防御性兜底：`createForHdc` 若发现自己是 D2D renderer，直接 `revertToGdip()`
  并记 trace，而不是静默画出空白。

**验证**：面板 `backend=gdip`、`opaque=1644361/1690650`，截图确认命令列表、快捷键、
选中高亮全部正常（见 `tools/_reg.ps1 -Scenario palette`）。回归套件 cursor/wheel/
overlay/build 全过。测试侧 renderer 也补上 `tryUpgradeToD2d()`，否则像素套件会
悄悄退回 GDI+ 而失去 D2D 覆盖。

| 套件 | 结果 |
|---|---|
| `zig build test` | 46/46 |
| `zig build test-render`（D2D） | 44/45 |
| `FOCUSZ_BACKEND=gdip zig build test-render` | 45/45 |
| `zig fmt --check src` | 全绿 |
| 命令面板 / 通知（实机） | 正常 |

教训：**共享一个 renderer 跨两种绘制模型（内部 device context vs 外部 DC）是设计
缺陷**，D2D 只是把它暴露出来。这类“静默无输出”最难查——没有报错，只有一张空位图。
## D2D 实机交互回归（2026-09-10，c11-interaction-regression）

白屏修复后做的一轮**实机交互回归**（不是单元测试，是驱动真实窗口）：新增
`tools/_reg.ps1` + `tools/_drive_cs.cs` 作为可复用回归驱动——Win32 消息 +
`keybd_event` **真实注入**。后者是必须的：应用在消息处理里用 `GetKeyState`
判定修饰键，而 `SendMessage` 不会更新该状态，合成的 Ctrl/Alt 组合会被误判
（实测 `Ctrl+Alt+X` 被当成 `Ctrl+X` 即剪切，一度误判为分屏 bug）。断言用
"窗口截图 + 状态栏像素读回（Ln/Col）+ 磁盘哈希"。

- **14 项全过**：打字/脏标记、撤销、End/Home、Ctrl+End（Ln 1111）、PageUp、
  滚轮平滑滚动（滚回后首帧字节完全一致）、分屏右/下、窗格切换、关窗格、
  Ctrl+F 查找覆盖层、Ctrl+H 替换覆盖层、Ctrl+B 构建面板 + F5 实时输出与
  错误解析、Ctrl+`+`/`0` 字号、fixture 磁盘 MD5 不变。
- **两个"假 bug"** 都定位为驱动时序问题，不是应用缺陷：①分屏和弦"丢一行、
  文件变脏"＝按住修饰键的方式不对；②Ctrl+End"没跳到末尾"＝丢键。用
  `FOCUSZ_BACKEND=gdip` 跑同样的（错误）驱动会复现**一模一样**的现象，
  这本身就是与后端无关的证据。
- 完整报告见 [`tools/REGRESSION-D2D.md`](tools/REGRESSION-D2D.md)；单场景复现：
  `& .\tools\_reg.ps1 -Scenario split -File '_t.txt'`
  （场景：smoke typing cursor jumpend wheel split splitprobe overlay build fonts）。
- **未覆盖**：中文/emoji 输入与字体回退、多光标选词（Ctrl+D）、工程级查找
  （Ctrl+Shift+F）、会话恢复、长时间打字/滚动稳定性。
  > **P6 更新**：字体回退已由 `test_render.zig` 的 d2d 字体回退用例覆盖（断言回退链给出真实字形，
  > 非 notdef）；中文/emoji 的 **WM_CHAR 路径**（IME 提交之后的输入）已由
  > `tools/_regctl.ps1 -Scenario cjk` 实机覆盖 —— trace 收到 `text_input cp=0x4F60 bytes=3`
  > …`cp=0x1F600 bytes=4`（代理对合并成一个 4 字节码点、光标落在 15），字形墨迹 diff=18137 / 17147。
  > **真实 IME 组合**（候选窗、`WM_IME_*` 消息、组合串上下屏）：**已实现定位，待人工确认候选窗跟随**
  > —— P6 时这里是"未验证"，缺陷修复批次补上了 IMM 定位（见文首「IME 组合窗/候选窗跟随光标」一节）；
  > 另外本轮未观测到 emoji 的色彩墨迹增量（回退字体给的是单色字形）。
## D2D/DWrite 后端本体（2026-09-10，c10-d2d-backend）

c9 的抽象层把渲染收敛到 render.zig 的同一组入口，本批次把 Direct2D +
DirectWrite 后端从"骨架 + 编译不过"做成**可运行、默认启用、可一键回退**的
第二条渲染路径：

- **打通编译（原 8 个错误）**：mingw 的 vtbl 是嵌套 Base 而非扁平化方法表，
  派生接口只暴露自己新增的方法——新增 `asBase`/`asBrush` 做基类上转型；
  `CopyFromBitmap`/`DrawTextW` 在基接口上，`CreateInMemoryFontFileReference`
  少传 owner，`GetDC` 的 mode 是值不是指针。**IID 自持**：DEFINE_GUID 只声明
  extern，而 mingw 的 libdwrite.a 不导出 `IID_IDWriteFactory`/`Factory3`/
  `Factory5`/`IDWriteFontSetBuilder1`（libd2d1.a 则导出自己的），这四个 GUID
  按 SDK 值在 Zig 里定义，链接自持。
- **后端交接**：`startup()` 会在 App 已经 resize 过后备缓冲之后才升级到 D2D，
  而两个后端的缓冲不可互换（GDI+ 是内存 DC + DDB，D2D 是 device context 位图）。
  现在 Renderer 记住最后一次 `resizeBackBuffer` 请求并在切换后重放；重放失败
  则**整体**退回 GDI+（不留半切换状态）。`FOCUSZ_BACKEND=gdip|d2d` 可钉住后端。
- **D2D 三处真问题**（都是像素对比测试逼出来的）：
  ① `GdipSetSmoothingMode(a.renderer.graphics, …)` 在 D2D 帧里传空指针——
     D2D 帧从不创建 GDI+ Graphics，直接访问违例；改为
     `renderer.setShapeSmoothing()` / `flushGraphics()` 两个后端无关入口。
  ② `shiftFrame` 用**同一张位图**既当源又当目标，而
     `ID2D1Bitmap::CopyFromBitmap` 对重叠区域是**未定义行为**（GDI+ 的
     BitBlt 会正确处理）。改为双缓冲：整帧先拷到另一张、再拷位移区，然后
     **交换前台缓冲**——位移不再重复分配位图，增量滚动的像素也因此是对的。
     位移前还必须 `EndDraw`（D2D 会批处理，不关闭会话读到的是未定稿像素），
     且只重绘一条带（状态栏/另一窗格）是靠整帧拷贝带过去的。
  ③ `PushAxisAlignedClip` 用 `PER_PRIMITIVE`：D2D 的"逐图元"裁剪本身**会抗锯齿**，
     边缘落在小数 y 时被混色而不是硬切；GDI+ 的 `GdipSetClipRect` 是硬裁。
     增量滚动的带边界按构造就落在行中间，两者必须一致——改用 `ALIASED`。
  ④ **白屏（用户报告，根治）**：D2D 的 `SetTarget` **不能在有 axis-aligned clip
     压栈时调用**。strip 缓存要换靶到自己那张小位图，而 paint 给每个窗格都压了
     裁剪——于是 strip 位图**一个像素都没落盘**（实测：有裁剪 0 像素、无裁剪
     8000 像素），blit 出去全是透明，整窗就成了白色。这个失败还是**静默**的：
     只有部分路径能从 `EndDraw` 看到 `D2DERR_WRONG_STATE`(0x88990016) /
     `D2DERR_WRONG_RESOURCE_DOMAIN`(0x88990001)，而把裁剪弹掉再推回去语义也
     不恢复。现在的策略是**有裁剪时不做 strip**（`beginStripD2d` 返回 false，
     调用方退回直接绘制）——正确性优先，代价是全帧重绘时不吃 strip 缓存。
     同批另一处：呈现从 `ID2D1GdiInteropRenderTarget::GetDC` 改为
     **CPU 读回 + `SetDIBitsToDevice`**（interop 的 GDI 模式往返会把设备上下文
     弄坏，紧随其后的 `EndDraw` 必失败）。
- **验证**：`zig build test-render` D2D 43/45、`FOCUSZ_BACKEND=gdip` 45/45、
  `zig build test` 46/46、`zig fmt --check src` 全绿、GUI exe 构建通过，并经实机
  截图确认（语法高亮/行号/状态栏/滚动条均正常）。余下 2 项是**增量滚动路径的
  像素精确性**（两个后端各自自比）：D2D 与 GDI+ 在亚像素文字/半透明圆角矩形上
  不会逐位相同，残留差异集中在一个 13 行带内；需要"两后端逐位一致"这条强断言
  时用 `FOCUSZ_BACKEND=gdip` 跑。
- **可观测性**：`FOCUSZ_TRACE=<文件>` 把启动时的后端选择（以及 D2D 不可用的
  原因）写进文件——写文件而非 stderr，因为 GUI 子系统没有控制台。用来分辨
  "静默留在 GDI+"与"后端真的生效"；实测 D2D 生效时该文件只有一行
  `renderer up: backend=d2d`。

## 渲染层抽象 + 滚动到底修复（2026-09-10，c9-render-abstraction）

**渲染迁移第一步：抽象层（为 D2D/DWrite 后端铺路）**。调研结论：Zig
生态没有 focus 所用 Simp（GL 即时渲染 + freetype）的等价物——sokol-zig/
SDL3/mach-gpu 只解决画图，编辑器级文本栈（shaping、CJK/emoji 回退、
亚像素）全都缺席；Windows 上 DWrite 是金标准。因此先把渲染环节抽象
出来（render.zig 本就承担此角色），保持 GDI+ 为首个后端，后续 D2D
后端可平插：

- **不透明句柄**：`Brush`/`Strip`（`*anyopaque`）替换散布全项目的
  `GpSolidFill`/`GpBitmap` 具体类型——消费方零泄漏（实测无一需要改
  类型注解）。
- **呈现下沉 Renderer**：后备缓冲（DC/位图）从 Painter 移入
  Renderer，paint.zig 只调 `resizeBackBuffer/beginBackFrame/
  shiftFrame/present/readbackPixels`；测试像素读回统一走
  `readbackPixels`。D2D 后端换掉这些内部实现即可，paint 管线不动。
- **顺带修出三个潜伏 bug**（抽象化让测试真正跑起来后暴露）：
  ① `paint()` 用 `GetClientRect(WindowFromDC(memDC))` 读到栈上未定义
  值（内存 DC 无窗口）——旧测试靠垃圾值"碰巧跳过绘制"从未真正执行；
  现以 App 跟踪的 client 尺寸做种值。② `paintStatusBar` 读
  `file_paths[active]` 在空表时越界（段错误）——加边界保护。③
  "wheel-scrolling two-pane" 测试自身两处缺陷（右窗格 editor_idx 错
  指左编辑器；冷/热条带缓存的 AA 微差需同态对比）——修正后该回归
  测试首次真实生效。

**滚动到底部最后一行被裁/弹回倒数第二行（用户报告，根治）**：
`visibleRows` 用窗格全高 `r.h` 计算可见行数，但行从 `padTop` 偏移开始
绘制——多算一行。滚到 max 时最后一行底边溢出窗格被裁，完整可见的
底行停在倒数第二行。改为 `(r.h - padTop) / lineHeight`，一处修复对齐
全部 10 个调用点（clampScroll/maxScrollPx/ensureCursorVisible/翻页/
构建面板行数）。新增回归测试：max 滚动下断言末行底边在窗格内 +
maxScrollPx 能露出全文底边；真机 Ctrl+End 视觉验证底行 = 1110 =
总行数、完整无裁切。

## 官方风格指南全量清理（2026-09-10，c8.1-style）

对照 [Zig 0.16.0 Style Guide](https://ziglang.org/documentation/0.16.0/#Style-Guide)
全面体检并清理（`zig fmt --check` 全绿，46 单测 + 渲染像素套件全过，F5
构建管线标记文件端到端复验）：

- **空白/格式**：全量 `zig fmt`（16 个文件；顺带消除了早期重构留下的
  `foo(a, )` 式尾随参数）。
- **调试代码**：删除 dbg5.txt 追踪器（DBG_TRACE/dbgTrace ×3 份）、
  paint 统计（PaintStats/dbg_sec/dbg_hits/dbg_miss）、F12 后备缓冲转储
  （dumpBackBuffer）及其绑定；连带清除 38+ 个拆分时代遗留的死转发别名
  与孤儿注释（文档归位到真正的声明处，如 runSearch/IncKind）。
- **命名**：指南禁止类型名含 Manager/State —— `EditorManager`→`Workspace`、
  `ThemeManager`→`Themes`、`OverlayState`→`Overlay`、`SearchState`→`Search`；
  自有常量 ALL_CAPS→snake_case 28 个（build_stamp/cursor_history/hold_ms…
  ；Win32 镜像名 VK_*/WM_APP_*/GENERIC_READ 按"既定惯例"条款保留）。
- **注释**：剥离约 40 处 "N3:/M4:(review H2)" 式历史标记（保留技术事实，
  如"回显行不参与错误解析"），模块头部的"从 main.zig 搬出"重构叙事
  压缩为一行；focus 源码引用与不变量注释全部保留。
- **长行**：>160 列的非数据行全部重排（指南目标 100 列、数据表豁免）。

## 后台线程构建系统（2026-09-10，c8-build）

对照 focus `src/build_system.jai` + `build_system_windows.jai`，构建从
"UI 线程 + cmd.exe 重定向临时文件 + 泵消息" 重写为后台线程模型：

- **进程模型**：`std.Thread` 构建线程（focus：单线程 Thread_Group），
  `CreateProcessW` 直接启动（不再经 cmd.exe），stdout+stderr 合并进一条
  **overlapped 命名管道**（focus：create_process_with_single_output_pipe），
  读循环 100ms 唤醒以响应 kill/超时。子进程挂到 **Job Object**
  （KILL_ON_JOB_CLOSE：编辑器退出子树必死）；kill 路径 = 
  `TerminateJobObject`（focus：build_kill_running_command → kill_process）。
- **输出流**：线程把输出追加进互斥锁（SRWLOCK）保护的 `pending` 缓冲并
  PostMessage 唤醒（WM_APP_BUILD_OUTPUT/DONE）；UI 线程随时取走增量刷新
  面板——构建输出**实时**上屏，构建期间编辑器全程可编辑（focus：
  build_mutex + stdout String_Builder + build_system_update 拉取）。
- **build + run 两段**：`build_command` 成功（退出码 0）后才跑
  `run_command`；各段前回显 `> 命令` 行；超时仅作用于 build 段
  （`timeout_in_seconds: 0` = 不限时，同 focus）。结束时按结果输出
  `Finished in Ns` / `exit code N` / `TIMED OUT` / `KILLED` 摘要行。
- **[[build commands]] 配置**（config.zig 接入，替代 v1 跳过）：段内
  `[名字]` 子段声明多命令，声明时**快照继承**段级默认值（focus：
  `command.* = defaults`）；字段 build_command / run_command /
  build_working_dir / run_working_dir / timeout_in_seconds /
  `key_binding:`（把该命令绑到快捷键，focus：add_keymap_for_build_command，
  在用户键位表之后、硬编码默认之前匹配）。F5 = 首个命令（或仅默认值时
  合成的默认命令）；无配置时回退 `zig build`。
- **编码安全**：子进程输出可能是 GBK 等非 UTF-8（中文 Windows 的
  ping/cl 等），`emitChunk` 在入库前清洗——非法序列替换为 U+FFFD，
  跨管道读分块的码点经 carry 缓冲重组，CRLF 去 CR。这是实测崩溃的
  根治（drawText 的 UTF-8 遍历遇 GBK 字节 panic，APPCRASH c000041d）。
- **错误解析**：`> ` 回显行不再参与 file:line 匹配（focus 只解析输出
  范围；回显行含命令文本时会误报）。
- **验证**：46 个单元测试（新增：[[build commands]] 继承/键绑定解析、
  GBK 清洗、跨块码点重组）；orca computer-use 驱动端到端（hotkey
  CmdOrCtrl+Alt+Shift+L 启动 ping）+ 截图视觉判定：F5 demo 构建输出/
  errors:1/Finished ✓、running… 状态 + GBK 输出实时上屏不崩溃 ✓、
  kill 后 KILLED 摘要 + 进程存活 ✓。

## focus-config 解析（2026-09-10，c7-config）

对照 focus `src/config_parser.jai` 实现配置文件加载（v1 子集），新增
`src/config.zig`：

- **格式**：`[N]` 版本头、`[[settings]]` 的 `key: value` 行（含 `#` 行内
  注释）、`[[keymap]]` 下 `[context]` 分组的 `Ctrl-Shift-A  action` 绑定行
  （修饰键从左拆分，同 focus `split_from_left`；键名映射对齐
  STRING_TO_CODE_MAP：ArrowUp/Escape/F1-F12/Enter/Tab/Plus/单字符等）。
- **查找顺序**：exe 目录 `global.focus-config`/`focus-config` → CWD →
  项目根 `focus-config`（后加载覆盖先加载；键位表按"新者优先"扫描，
  对应 focus 的 first-match-wins）。
- **生效**：用户绑定在 `focusKeymap` 中**先于**硬编码默认匹配——配置文件
  可重绑全部 205 个命令；v1 接入的设置：`show_line_numbers`、
  `draw_indent_guides`、`line_wrap_is_on_by_default`、`tab_size`（Tab 插入
  与缩进线按配置生效）。未知动作/修饰键静默忽略（同 focus 容错）。
- **验证**：解析单元测试（设置值、绑定数、修饰键/键码、非法行丢弃）；
  端到端：`show_line_numbers:false` 启动即无行号 ✓；F2 绑
  `toggle_fullscreen` 投递后窗口 1013×736 → 1440×900 ✓；F2 绑 `quit`
  消息循环退出 ✓。`[[build commands]]` 段在 c8 接入（见上节）；
  `[workspace]`、`[ignore]` 等段仍跳过（后续版本）。

## 右窗格点击定位修复（2026-09-10，c6b-pane-hittest）

分屏后右侧窗格点击时光标总落在行尾：`hitTest` 的列映射
`target_x = x - gutter - pad + scroll_x` **漏减了窗格原点 `r.x`**——左窗格
`r.x=0` 碰巧正确，右窗格被多算约半屏像素，列扫描总是越过整行而被钳到
行尾。补上 `- r.x`（`inScrollbar`/`sbProximityT` 本就正确使用 `r.x`，仅
此一处遗漏）。新增回归测试：右窗格文本起点点击 → 第 0 列；第 3 字符处
点击 → 第 2-4 列。这是遗留 bug，c6 的独立编辑器模型让右窗格真正可用后
才暴露。

## 视口下沉到编辑器（2026-09-10，c6-editor-viewport）

对照 focus 源码（`src/editors.jai`）确认的架构差异并修复分屏滚动串扰：

- **focus 的模型**：`Editor` 自带 `Viewport`（滚动状态属于编辑器）；
  `action_duplicate_editor` 为新窗格**创建独立 Editor**（复制光标与视口），
  同一 buffer 两个编辑器。切换窗格零状态搬运。
- **focusZ 原模型**：全局唯一视口 + `activatePane` 在 Pane 槽位间
  save/restore 滚动行号——分屏后"滚右屏 → 点左屏滚动 → 点回右屏"时，
  状态搬运与真实输入时序交错导致右屏显示左屏的滚动位置（点回后需再
  滚动才恢复）。像素级仿真三次未复现，最终由 focus 源码对照定位。
- **修复**：`EditorViewport`（scroll_line/x、tween 全套）下沉到
  `Editor`；`activatePane` 只切换 buffer/editor 指针；`splitPane` 按
  focus 语义创建独立编辑器（共享 `*Buffer`，`closeBuffer` 引用计数
  保证最后一个引用者才释放）；`paintFullFrame` 逐窗格循环的滚动
  save/restore 整段删除（视口随换入的编辑器自动正确）。
- 验证：回归测试改走真实 `splitPane` 路径（独立编辑器、滚右屏 →
  点左屏滚动 → 点回右屏，逐像素对照干净重绘）；`zig build test` /
  `test-render` 全绿；真实键盘冒烟（Ctrl+Alt+X→Right 和弦分屏 +
  方向键滚动）确认分屏与滚动独立。

## 功能盘点 + 查找替换（2026-09-10，c5-replace）

**对照 focus 的功能盘点**：205 个命令全部注册且可执行（15 个良性空操作：
pane 5-10 超出 4 窗格网格、splitter 居中不适用 50/50 布局、构建终止等）；
33 种语言关键字高亮（自 focus `src/langs` 生成）；28 套主题。剩余真缺口：
查找替换（本次补上）、focus-config 键位/设置解析（现为硬编码 focus 默认）、
可配置字体回退链、后台线程构建。

**查找替换（Ctrl+H，本次新增）**：双栏覆盖层（Find/Replace，Tab 切换），
回车替换当前匹配并跳到下一个（覆盖层保持打开便于连续替换），Alt+A 全部
替换，Esc 关闭。每次替换是一条 undo；全部替换合并为单条 undo
（`beginUndoGroup/endUndoGroup`）。替换走 `insertText`（选区替换），
匹配高亮复用现有 find 机制。

**渲染后端评估结论**：GDI+ 满帧实测 26-31ms（每条带 DrawImage 约
0.5-1ms，CPU 光栅化、无批处理）——c4 的 BitBlt 位移路径只覆盖滚动帧，
按键帧天花板仍在。建议迁移 **Direct2D + DirectWrite（D3D11 之上）**而非
DX12：DWrite 直接解决字体回退（中文/emoji）并带来连字与精确 metrics；
D2D 批量字形渲染预期整帧 <3ms；flip-model swapchain + waitable object
可整体替换 WM_TIMER 帧泵。DX12 需自建字形光栅化/atlas/同步，工程量
3-5 倍且像素回归基线全部重校，对文本编辑器无对应收益。

## 分屏后滚轮作用于悬停窗格（2026-09-10，c4-hover-wheel）

用户报告：拆分后的新编辑器上滚轮"不刷新、保持和左边一样，点击左边才刷新"。
排查结论：滚轮处理器只滚动**活动**窗格——在新拆分的窗格上滚动时，如果它
不是活动窗格，滚轮实际滚的是另一个窗格，悬停的窗格毫无视觉反应；点击
触发全量重绘后才看起来"恢复"。渲染管线本身经两个新增像素级回归测试
验证无误（双窗格、右侧活动、滚轮 tween + 定时器帧走真实 paint 分发，
同缓冲与异缓冲两种布局均与干净重绘逐像素一致）。

修复（对齐 focus 语义）：`WM_MOUSEWHEEL` 先把光标屏幕坐标换算为客户区
坐标、`paneAt` 命中悬停窗格；若与活动窗格不同则 `activatePane` 切换
（视口是活动窗格作用域的全局状态）并全量重绘，再执行滚动。滚动条拖拽
与箭头键行为不变。

## 平滑滚动丢帧修复（2026-09-10，c3-smooth-scroll）

按住方向键时滚动丢帧的根因有三层，逐层修复（对齐 focus 的"复用上一帧 + 内容键控缓存"模型）：

- **条带缓存被光标移动清空**：`afterEdit` 对纯光标移动也调 `invalidateStrips`，
  而条带每帧只允许新建 8 条——按住方向键时缓存永远追不齐，每帧都直接
  光栅化约 40 行（实测 miss=26/帧）。新增 `Buffer.edit_serial`（三个变更
  方法自增）+ `Painter.last_edit_serial`：仅内容真变更时失效缓存。
- **增量滚动路径从未生效**：`statusBarHeight = lineHeight×0.9` 是小数
  （lineHeight≈26.23px），窗格高度永远带小数，而 `scrollStepPaint` 的
  整数窗格守卫因此恒假——所有"scroll"帧其实都在整帧重绘（trace 里的
  mode 是请求类型而非实际路径）。`textAreaHeight` 现向下取整对齐像素
  网格，状态栏吸收亚像素余量。
- **tween 帧改为位移复用（focus 式）**：新增 `scrollStepPaint` 快速路径——
  自上次绘制以来仅滚动位置变化且位移为整像素时，后备缓冲自 `BitBlt`
  平移，只重画新暴露的行带（行对齐）+ 顶部/底部跨边行 + 滚动条列。
  tween 应用位置取整（`updateScrollTween` 四舍五入），保证相邻帧差恒为
  整像素；折行模式保守回退到重组路径。配套：`drawStrip` 定位改 floor
  （负 y 时 trunc 与整数位移不可交换）；行号槽填充关闭抗锯齿（位置固定
  的覆盖层，AA 边缘无法随内容位移复用）；`paint()` 先按流逝时间推进
  tween（WM_TIMER 是最低优先级消息，被输入洪泛合并后帧仍时间正确）。
- 量化：按住下方向键 90 次采样，满帧平均 23-35ms → tween 帧 `panes=0`
  （BitBlt 路径）；条带 miss 26/帧 → 0-6（新暴露行）。新增像素级回归
  测试（位移帧 vs 干净重绘，双向、行号/折行场景），`zig build test`
  （22）/ `test-render`（23）全绿；150 次连续下压压测存活。

## 命令面板重实现 + 通知系统 + main.zig 拆分（2026-09-10，c2-module-split）

- **palette.zig → `Palette` 结构体**：状态全部变字段（`App.palette` 实例），
  自己的 wndProc 经 `GWLP_USERDATA` 恢复实例指针（与主窗口同一模式）；
  每个宿主回调（`on_command`/`run_search`/`on_theme_preview`…）首参携带
  `*App`，main 侧的 `ap()` 接线指针与包装结构体全部删除——面板仍是
  focus 式独立无边框窗体（分层窗口 + 软阴影 + 实时过滤）。
- **新增 notify.zig（通知）**：focus 式瞬时通知——独立分层弹出窗，
  编辑器底部居中、最多 3 条堆叠，停留 2.5s 后 0.35s 淡出，10ms 定时器驱动；
  已接入保存（`Saved <文件名>`）、主题提交（`Theme: <名>`）、构建完成
  （`<面板名>: N errors`）三类事件，`MA_NOACTIVATE` 保证不抢焦点。
- **main.zig 按 focus 模块结构拆分**（4925 → 1965 行）：
  `editor_manager.zig`（缓冲区/会话/剪贴板，对应 editors.jai）、
  `paint.zig`（后备缓冲/窗格绘制/条带缓存，对应 draw.jai）、
  `keymap.zig`（默认键表 + 命令分发）、`search.zig`（finder/工作区搜索）、
  `overlay.zig`（go-to-line/find 覆盖层）、`theme_manager.zig`、
  `build_panel.zig`、`viewport.zig`、`app.zig`。各模块经别名引用兄弟
  函数，调用点保持不变；`BUILD_STAMP`/`WM_APP_LOAD_DONE` 移入 app.zig。
- 验证：`zig build` / `zig build test`（22）/ `zig build test-render`（22）
  全绿；PostMessage 冒烟（`tools/smoke_theme.ps1`）确认面板输入过滤→
  主题提交→通知窗显示（`FocusedNotify visible=True`）→重启后主题恢复。

## 全局状态重组（2026-09-10，c1-app-state）

参考 focus（Jai）的分层状态设计，把 main.zig 里约 102 个 `g_*` 全局变量收进
类型化结构体，改为指针传递：

- `src/app.zig` — `App` 根结构体，按集群分组持有全部状态：
  `Editor_Manager`（缓冲区/编辑器并行列表 + 关闭/光标历史）、`Viewport`
  （像素滚动 tween + 滚动条淡入淡出状态机）、`PaneLayout`、`WindowChrome`、
  `OverlayState`、`SearchState`、`BuildPanel`、`Painter`（后备缓冲 + 增量重绘
  记账）、`ThemeManager`、`AsyncLoader`。app.zig 本身零全局。
- `src/viewport.zig` — 滚动/滚动条/窗格几何/文本度量子系统（35 个函数，
  focus 的 editors.jai Viewport + draw.jai scrollbar 对应物），main.zig 通过
  别名绑定保持调用点不变。
- 去全局化：`main()` 在栈上持有唯一 `App` 实例；`wndProc` 通过
  `GWLP_USERDATA`（WM_NCCREATE 存入 lpParam）恢复指针；所有有状态函数签名
  首参为 `a: *App`；palette 回调经 `palette.app` 接线指针取回；测试各自构造
  本地 `App` 实例。main.zig 仅剩 `gpa` 分配器单例。
- 分配器统一：搜索缓存/主题列表/构建输出等原先借道 `editor.allocator`
  （生命周期与活动缓冲区耦合，存在跨分配器 free 风险），现统一走
  `App.allocator`（main 的 GPA）。
- 顺带修复：Debug 构建下 `LoadImageW` 共享图标句柄非 8 对齐导致的安全检查
  panic（Debug 跳过图标，ReleaseFast 不受影响）；删除死变量
  `g_last_jump_from`。
- 验证：`zig build` / `zig build test`（22 项）/ `zig build test-render` 全绿；
  `tools/smoke_theme.ps1` 以 PostMessage 驱动完整主题提交流程（面板 → 输入
  过滤 → 回车 → 主题列表 → 提交），配合像素采样确认重启后主题恢复。

## 平滑滚动残影修复（2026-09-07，b5-scroll-repaint）

- 原因：增量滚动搬移旧帧后，暴露区域只清行号背景，透明文字叠在旧正文上；逐帧取整滚动距离还会累积位置偏差。滚动条局部补画也遗漏了其下方的选区和当前行背景。
- 修复：保留 0.1 秒平滑动画、文字条带缓存和双缓冲，每个滚动/滚动条淡出帧从干净背景重绘活动窗格；窗格边界落在非整数像素时回退完整重绘。背景覆盖关闭抗锯齿，裁剪边界按 [GDI+ 像素中心规则](https://learn.microsoft.com/en-us/windows/win32/api/gdiplusenums/ne-gdiplusenums-pixeloffsetmode) 对齐，避免窗格边缘残留。
- 验证：`zig build test`（22 项）和 `zig build test-render`（11 项）。绘制回归直接调用 GDI+ 离屏绘制，对单窗格、左右/上下分屏、折行、奇偶窗口尺寸进行 132 组逐像素比较，覆盖连续小数位移、反向滚动、重复滚动条绘制和消失后的背景恢复。旧代码的 11 个初始位置全部失败，修复后全部一致。
- Debug 模式的两组测试同样通过；测试发现的后备位图旧句柄 `@alignCast` 崩溃已修正，按 `SelectObject` 的不透明 `HGDIOBJ` 类型保存。
- 构建：`zig build` 默认 ReleaseFast，产物为 `zig-out/bin/focusZ.exe`。本次同时更新项目根目录 `focusZ.exe`，标题版本为 `b5-scroll-repaint`。尚未进行真实鼠标操作的人工观感验收。

**目标**: 照 focus 原路——手写 Win32 窗口 + GDI+ 渲染 + 自建缓冲区，
追求低输入延迟，不依赖任何编辑器框架。

## 当前状态 (M7)

- [x] M0 全部：窗口、GDI+ 渲染、文本显示、滚动
- [x] Gap buffer 文本缓冲区（增量行索引，单元测试覆盖）
- [x] 编辑核心：插入/删除/回车、UTF-8 字符边界、光标移动（方向键/Home/End）
- [x] 选区：Shift+方向键、鼠标点击/拖动、Ctrl+A
- [x] Undo/Redo（Ctrl+Z / Ctrl+Y，命令栈）
- [x] 文件加载（命令行参数）+ Ctrl+S 保存（Win32 CreateFileW/ReadFile/WriteFile）
- [x] 渲染：行号、当前行高亮、选区高亮、闪烁光标（hit test 定位）
- [x] 脏标记（标题栏 *）
- [x] 鼠标滚轮滚动
- [x] 压力测试通过（30 字符输入/退格/回车/撤销/重做/全选删除）
- [x] 双缓冲渲染（内存位图 + BitBlt），拦截 WM_ERASEBKGND——点击/编辑零闪烁（24 帧连拍验证）
- [x] FiraCode 字体（focus 默认字体，@embedFile 嵌入 exe）+ PrivateFontCollection 加载
- [x] 灰度抗锯齿（AntiAliasGridFit，接近 focus 的 FreeType 灰度渲染，深色背景无 ClearType 彩边）
- [x] GenericTypographic 布局（去内部 leading，字距紧凑）
- [x] 行高从字体真实 metrics 计算：(ascent+descent)/em × 14pt × dpi/72 × 120%（focus 的默认设置，实测 26.23px @96dpi），文本/高亮/光标/hit-test 全部统一——修复了"当前行高亮盖住上一行文字"的错位 bug
- [x] DPI 感知（SetProcessDPIAware + 布局按 dpi/96 缩放）——修复 200% 高分屏上画面被系统位图拉伸变糊的问题（focus 清晰感的另一半来源）
- [x] 测量上下文与绘制上下文分离——hitTest 不再用已失效的每帧内存 DC，点击定位精确到字符（中点规则）
- [x] 光标输入后强制显示 500ms（focus 式行为）——修复"方向键移动后光标消失"（闪烁相位吞掉重绘）
- [x] 滚轮 delta 用 @bitCast 而非 @intCast 转 i16——修复向下滚动时无符号 0xFF88 转有符号溢出 panic 导致程序退出
- [x] 字体改 UnitPixel + 物理像素尺寸（14pt×dpi/72）——绘制（96dpi 内存 DC）与测量（192dpi 窗口 DC）的 DPI 不再影响字体物理大小
- [x] measure context 初始化提前到 win.show() 之前——修复首次渲染行号测量为空导致"点击后行号左移"（前后截图 diff=0 验证）

## M2 命令面板

- [x] 命令注册表（src/commands.zig）：命令 id/名称/快捷键 + 大小写不敏感子序列模糊匹配（单元测试）
- [x] 命令面板（Alt+X，focus 默认键位）：底部输入条 + 过滤列表 + 上下选择 + 回车执行 + Esc 取消
- [x] Go to line（Ctrl+G）：输入行号跳转（光标居中滚动）
- [x] 命令面板里执行全部命令：Save/Go to line/Undo/Redo/Select all
- [x] Alt 组合键经 WM_SYSKEYDOWN 路由（Alt+字母是系统键，不走 WM_KEYDOWN）
- [x] StringFormat 克隆 + MeasureTrailingSpaces——修复 GDI+ 默认忽略尾随空白导致光标在空格/tab 后测量宽度缺失（实测空格前后光标 x 差 21-22px = 一个空格宽）
- [x] Tab stops 每 4em 对齐（tab_size=4，与 focus 一致）

## M3 语法高亮 + 主题 + 查找

- [x] theme.zig：.focus-theme 解析器（RGBA→ARGB 字节序转换，单元测试），内置默认暗色主题
- [x] 命令行 `--theme <path>` 加载任意 focus 主题（实测 nord：背景 46,52,64 精确匹配）
- [x] 主题切换面板：focus 的 28 套 `.focus-theme` 原样复制到 `themes/`，命令面板 `choose_theme` 列出并即时应用（实测 28 套全部解析成功，nord bg=2E3440）；搜索顺序 `themes` → `../themes` → `../../themes` → `config/themes`…，两条路径都命中：根目录 exe 与 `zig-out/bin` exe 各 28 套。修复 `configFilePath` 用 `std.fs.path.resolve` 归一化——`listFilesRecursive` 给根加 `\\?\` 前缀后 `..` 不再被系统解析，旧的 `join` 版本任何带 `..` 的候选目录都永远返回空
- [x] highlight.zig：行级 tokenizer，15 种 Token_Kind 对齐 focus 的 Token_Type（normal/identifier/keyword/type/value/modifier/attribute/function/punctuation/operation/string/char_literal/number/comment/multiline_comment），Zig+C 关键字表 + TYPE/VALUE/MODIFIER 共享表 + 大写类型启发式 + 左括号前的函数名 + 块注释/字符字面量/@builtin 与 #directive，单元测试
- [x] theme.zig 补齐 code_* 键映射（code_type/value/modifier/attribute/function/punctuation/operation/char_literal/identifier/multiline_comment，background1 → overlay_bg），默认值取 focus `config/default.focus-config`；渲染器每个 TokenKind 一把 GDI+ 画刷
- [x] 渲染按 token 颜色分段绘制（nord 实测：关键字 81A1C1、类型 8FBCBB、函数 88C0D0、数字 D699B5、注释 EBCB8B）
- [x] **主题实时预览**：主题列表里每移动一格（↑↓/翻页/鼠标点击/输入过滤）立刻把该主题应用到编辑器；Esc/失焦还原打开前的主题，回车保留。新增 `palette.on_theme_preview` / `on_theme_cancel` 回调 + `theme_committing` 标志；`tools/themepreview.ps1` 用 PrintWindow 采样实测：打开=FFFFFF(basic-light)、↓=303446(catppuccin-frappe)、↓=EFF1F5(catppuccin-latte)、↑ 回 303446、输入 nord=1D2129、Esc 回 0D0D0D、回车提交 nord ✓
- [x] 修掉 `makeResources` 的重复调用泄漏：每次换主题/字号都新建字体+格式+字体集合+约 18 把画刷却从不释放（实时预览会按每次按键触发），现在先 `releaseResources()` 再重建；面板背景改为跟随主题（浅色主题不再黑底深字）
- [x] 查找：Ctrl+F overlay 输入、回车跳到下一个匹配并选中、F3 推进（循环回绕）、全文件匹配高亮（search_result 色）

## M4 多文件 + finder

- [x] 多 buffer 架构：buffer/editor/路径/滚动位置 并行数组 + 活动指针（切换即重指，现有代码零改动）
- [x] 文件打开：Ctrl+P 模糊 finder（Win32 FindFirstFileW 递归枚举 cwd，跳过 .git/zig-out 等，子序列匹配，上下选择回车打开）
- [x] Buffer 切换：Ctrl+PageUp/PageDown、Ctrl+Tab（focus 键位），各 buffer 独立光标/滚动/脏标记
- [x] 重复打开已打开的文件 → 激活现有 buffer
- [x] 修复：递归枚举的所有权转移（appendSlice 复制指针后只 free 数组壳）、loadFile 分配长度匹配（realloc 收缩）

## M5 工程化收尾

- [x] 状态栏：左 Ln/Col，右 文件名 + 脏标记 + [modified on disk] + 总行数（focus 的 status_bar_show_line_col）
- [x] 关闭 buffer：Ctrl+W（focus 的 close_editor），关闭后激活相邻 buffer，全关时新建空 untitled
- [x] 异步大文件加载：>512KB 走后台线程（std.Thread + page_allocator），WM_APP 消息回主线程激活——UI 不卡
- [x] 文件修改检测：WM_TIMER 每秒比较 mtime（GetFileAttributesExW），外部修改 → 状态栏提示；保存后记录新 mtime

## 构建

```
zig build          # Zig 0.17.0，默认 fast -> zig-out/bin/focusZ.exe
zig build run      # 构建并运行
zig build test test-render # 默认 safe 的逻辑/渲染测试
```

## Zig 0.16.0 踩坑记录（迁移笔记）

focus 原项目是 Jai 语言。本仓库是 Zig 0.16.0 重写。0.16 相比 0.13/0.14 的破坏性变更：

| 变更 | 旧写法 | 0.16 写法 |
|---|---|---|
| 链接库 | `exe.linkSystemLibrary("gdi32")` | `exe.root_module.linkSystemLibrary("gdi32", .{})` |
| libc | `exe.linkLibC()` | `exe.root_module.link_libc = true` |
| usingnamespace | `pub usingnamespace @cImport(...)` | 直接 `pub const w = @cImport(...)` |
| 宽字符串字面量 | `L"str"` | 已移除，用 `std.unicode.utf8ToUtf16Le` |
| GPA | `std.heap.GeneralPurposeAllocator` | `std.heap.DebugAllocator` |
| ArrayList | managed 有 `.init(gpa)` | unmanaged `Aligned`：`.initCapacity(gpa, n)`，方法显式传 allocator |
| argsAlloc | `std.process.argsAlloc` | 移除（Io 接口） |
| std.fs.cwd | `std.fs.cwd()` | 移除（Io 接口） |
| utf8ToUtf16Le | 写 null 终止符 | **不写**，需手动清零 + 设终止符 |
| WINAPI callconv | `callconv(w.WINAPI)` | `callconv(.winapi)` |
| IDC_ARROW 等宏 | `w.IDC_ARROW` | mingw token-paste 宏翻译失败，用 `@ptrFromInt(32512)` |
| gdiplus.h | 直接 include | 需先 `@cInclude("propidl.h")`（PROPID 依赖） |
| GpXxx handle | `void* GpGraphics` | mingw 是 opaque `typedef void GpGraphics` → Zig 用 `?*gdip.GpGraphics` |

## 架构映射（focus -> 本项目）

四层封装（对应 focus 的 platform / Input / widgets / Simp+draw）：

| focus (Jai) | 本项目 (Zig) | 说明 |
|---|---|---|
| `first.jai` / `src/main.jai` | `src/main.zig` | 入口 + 消息泵 + 帧循环（P5 后 724 行） |
| `src/platform/*`（`platform_windows.jai`、`Window_Creation`、`file.jai`…） | **`src/platform/`**（`mod.zig` + `windows.zig`） | 平台层：窗口/消息、系统服务（剪贴板/文件元数据/DWM/光标/进程/计时/环境）、147 处薄封装；`src/c.zig` 是唯一 raw 绑定 |
| `modules/Input`（`input.jai`） | **`src/input/`**（`event.zig` + `windows.zig` + `input.zig` + `keymap.zig`） | 事件层：Win32 消息 -> 事件表 -> 帧内队列 -> 键位表（`Scope` + 和弦状态机）-> `commands.CommandId`；动作实现 `actions.zig::execute` |
| `src/widgets/*.jai`（`editors.jai`、`generic_confirm_dialog.jai`…） | **`src/widgets/`**（`mod.zig` + `editors.zig` + `dialog.zig` + `build_panel.zig`）+ `overlay.zig` / `palette.zig` / `notify.zig` | 组件层：活动组件判定 + `dispatch` / `update` / `hotAt`；palette/notify 各持独立 Renderer、永不升级 D2D |
| `src/draw.jai`（`draw_rect` / `draw_rounded_rect` / `draw_text` / `draw_scrollbar`…） | **`paint.zig`**（+ 共享图元 `drawRect` / `drawRoundedRect` / `drawBorder` / `drawButton` / `drawTextInput` / `drawScrollbar`） | 绘制语义层：窗格/行号/光标/选区/状态栏/滚动条，全部经 Renderer 的后端无关入口 |
| `modules/Simp`（GL 即时渲染）+ FreeType | **`src/render.zig` + `src/render/text.zig` + `src/render/strips.zig`** | 渲染器：GDI+ 与 D2D/DWrite 双后端、后备缓冲/present/shiftFrame、字体回退与测量缓存、行条带缓存 |
| `src/buffer.jai` / `src/history.jai` | ✅ `buffer.zig`（gap buffer + 块和行索引）/ `editor.zig`（undo/redo 命令栈） | M1 已做 |
| `src/langs/*.jai` | ✅ `highlight.zig` + `langs_data.zig` | 共享 C/Zig 风格 tokenizer，15 种 `TokenKind`，33 种语言关键字表 |
| `config/*.focus-theme` / `default.focus-config` | ✅ `themes/`（28 套原样复制）/ `config.zig` | `choose_theme` 面板切换主题；`[[settings]]` / `[[keymap]]` / `[[build commands]]` 解析 |
| `build_system*.jai` | ✅ `src/build.zig` + `build_panel.zig` | 后台线程 + Job Object + 命名管道，构建输出实时上屏 |

### 四层边界（可执行判据：`tools/check_layers.ps1`）

自下而上四层，**只允许向上调用**：下层不得 import 上层（hard-C），raw Win32 / 图形调用只许出现在
边界文件里（hard-A / hard-B）。`src/render/**` 不回指 `render.zig`（新抽出的两个模块以 `anytype`
接收 Renderer），因此渲染器内部也没有 import 环。

1. **平台层 `src/platform/`** —— 唯一允许调用 Win32 的地方（`mod.zig` 是与 OS 无关的门面，
   `windows.zig` 是 147 处 `w.<fn>(` 的实现，`src/c.zig` 是唯一 raw cImport 绑定）。上层文件里
   不允许出现 `w.<fn>(` 调用（常量/类型引用豁免：它们是数据/布局，不是行为）。
2. **事件层 `src/input/`** —— 只依赖平台层：`windows.zig`（消息 -> `Event`）、`input.zig`
   （帧内队列 + 派生位）、`keymap.zig`（纯函数 `mapEventToAction`：用户配置键位优先于默认表，
   和弦状态机 `Ctrl+Alt+W/S/X/D`）。键位表只产出 `commands.CommandId`，不认识 `App`。
3. **组件层 `src/widgets/`** —— 组件先于全局键位表（`dispatch`），面板内事件由组件自己处理；
   palette / notify 是**独立 OS 窗口**（各自持有 Renderer、永不升级 D2D、`createForHdc` 遇 D2D 态
   先 `revertToGdip`），且只经平台层薄封装调用系统服务。
4. **渲染器 `src/render.zig` + `src/render/`** —— 图形调用的唯一实现地：`gdip.<fn>(` 只许出现在
   `src/c.zig`、`src/platform/**`、`src/render*` 与 `src/test_render.zig`（测试脚手架例外，见
   P5）。`paint.zig` 属绘制语义层，只用后端无关入口（`fillRect` / `fillRoundRectArgb` /
   `drawText` / `drawStrip`…）。

判据现状（P5 后）：**hard-A 0 调用 / hard-B 0 调用 / hard-C 无上向 import**，严格模式
`tools/check_layers.ps1`（不带 `-Baseline`）直接 PASS。允许的边界文件：`src/c.zig`、
`src/platform/**`、`src/file_io.zig`（文件系统）、`src/build.zig`（进程/管道）、
`src/test_render.zig`（像素测试脚手架）。


## 里程碑路线

- **M0** ✅ 窗口 + GDI+ 渲染 + 文本显示 + 滚动
- **M1** ✅ 编辑核心：gap buffer、光标/选区、undo/redo、文件读写（Win32 直绑）
- **M2** ✅ 命令注册表 + 命令面板（Alt+X）+ go-to-line（Ctrl+G）
- **M3** ✅ 语法高亮（tokenizer）+ 主题系统（--theme / choose_theme 面板）+ 查找（Ctrl+F/F3）
- **M4** ✅ 多 buffer + Ctrl+P finder + 切换（Ctrl+PageUp/Down、Ctrl+Tab）
- **M5** 异步 IO + 文件监听 + 大文件性能（piece table）

## M6 收官五项

- [x] 10 万行优化：行索引改为「行长数组(u32) + 块和（每 256 行一块）」——打字（不动换行）O(1)（实测 199µs/op → 9µs/op，约 22 倍）；换行类编辑才有尾部搬移 + 块和重建；`--bench` 基准模式量化（100K 行加载 33ms、同点打字 9µs/op、随机插入 ~2ms/op[受 4.8MB gap 搬移支配]、byteToLineCol ~1µs）
- [x] 关闭未保存确认：Ctrl+W 遇 dirty 弹 "Close anyway? (Y/N)"，Y 关闭/N 取消/Enter 默认取消（防误触）；修复 Ctrl+W 自身的控制码回声（WM_CHAR 0x17）瞬间取消 overlay 的 bug
- [x] 非 BMP 字符：WM_CHAR 代理对合并（高代理缓存 + 低代理合成 UTF-8 4 字节，孤代理丢弃，BMP 中断复位）——src/wchar.zig 纯函数 + 4 个单元测试
- [x] 文件编码检测：UTF-8 BOM 剥离 / UTF-16LE+BE BOM 转码 / UTF-8 校验 / 无效回退系统代码页（GBK）——实测 GBK 你好 → 保存为 UTF-8 E4BDA0E5A5BD，UTF-16LE BOM 文件 → 纯 UTF-8；保存统一写 UTF-8
- [x] 水平滚动：光标水平跟随（超出视口自动滚动）、Shift+滚轮、侧倾滚轮（WM_MOUSEHWHEEL）、行号槽固定不动——实测 400 字符行 End 后光标在右缘、行首滚出左侧

## M7 交互四项

- [x] 双击选中单词：CS_DBLCLKS + WM_LBUTTONDBLCLK，[A-Za-z0-9_] 词边界扩展选中（实测：双击 world → 输 X → "hello X"）
- [x] 命令面板独立窗体（palette.zig，仿 focus 的浮动 commands 窗口）：自有 HWND/wndProc/双缓冲 GDI+ 绘制，位于主窗标题栏下方居中；Alt+X 命令 / Ctrl+P 文件 / Ctrl+Shift+F 检索三模式共用；失焦自动关闭、提交后焦点归还主窗（实测：Alt+X → "close" → 回车 → Close editor 执行）
- [x] 工作区检索（对齐 focus finder 模型）：**实时搜索**（每次击键即时重跑，无需回车执行）；**智能大小写**（needle 含大写才敏感，Alt-C 手动切换，对齐 search_is_case_sensitive_when_uppercase_present）；**整词匹配**（Alt-W 切换，词边界检查）；**工作区内存快照**（打开时一次性预载全部文本文件——跳过二进制扩展名/含 NUL/大于 512KB/总量 64MB 上限，关闭时释放，对应 focus 的预载 buffer 模型）；结果列表 file:line:text、上限 256 行、**滚动窗口 + 翻页（PageUp/PageDown）+ 回绕上下键**；状态栏显示结果数/匹配总数/Aa/W 开关状态（实测：输入 fib 即出结果、单回车跳转打开 README.md；两次开/关 + 自然退出零内存错误）
- [x] 异形窗体：WS_POPUP 无边框 + 自绘标题栏（标题文字 + _ / □ / X 按钮）+ 圆角区域（CreateRoundRectRgn，最大化时取消）+ WM_NCHITTEST 拖拽/八向边缘缩放 + 双击标题栏最大化 + WM_GETMINMAXINFO 最小尺寸（实测：点击自绘 X 按钮 → 进程退出）
- [x] 无白边：去掉 WS_THICKFRAME（系统给 popup 画的 1px 浅色描边正是"白边"来源），边缘缩放仍经 WM_NCHITTEST 的模态尺寸循环生效
- [x] 命令面板光标对齐：光标改为与文本 origin 平齐、整行高（原先 y=pad+2.0 使光标落在字形下方）
- [x] 命令面板"输入没有内容"：itemCount() 用空切片调用导致 filteredCommands 早退返回 0 → 面板被裁成 ~72px 单行条、列表全被裁掉；拆分计数（不封顶）/收集（封顶）两函数后窗口恢复 1440x597（实测 paint 诊断确认），另加 SW_SHOWNOACTIVATE+UpdateWindow 显示保险、去掉 palette 的 WS_BORDER
- [x] 顺带修复 M6 遗留 bug：块和快路径 u32 下溢（选词替换删除触发 panic）；onSearchPick 漏 afterEdit 导致标题不刷新

## M8 补齐批次（按差距清单顺序）

- [x] 剪贴板：Ctrl-C/X/V（CF_UNICODETEXT，Win32 OpenClipboard/SetClipboardData/GetClipboardData）；无选区时复制/剪切整行（focus 语义）；实测粘贴两份 "    X\n" ✓
- [x] 自动缩进：回车继承当前行前导空白（光标在缩进区内只缩进到光标处）；实测 "    base" 回车后输入继承 4 空格 ✓
- [x] 块状光标（focus 默认 cursor_as_block）：覆盖字符单元 + 反色重绘字符，行尾用默认宽度；闪烁周期对齐 focus（5s 全周期，输入后 1s 强制可见）
- [x] 行操作命令组：Alt-D/Ctrl-Shift-D 复制行（IME 会吞 Ctrl-Shift-D 的机器用 Alt-D）、Alt-↑/↓ 移动行、Ctrl-J 合并行、Ctrl-]/[ 缩进/反缩进（4 空格单位，tab 吃满单位）、Ctrl-/ 注释切换（// ，全注释才移除）、Ctrl-L 选行、Ctrl-Delete/Backspace 删到行尾/行首、Ctrl-U 大小写循环（lower→UPPER→Title）、Ctrl-Enter 下方建行不破坏当前行；实测复制+注释+缩进 E2E ✓
- [x] 构建系统（build.zig）：解析 focus 格式 [[build commands]]（build_command/build_working_dir，无配置默认 zig build）、cmd.exe 执行 + 输出重定向临时文件、等待期间消息泵保持 UI 响应、底部构建面板（F8 开关，标题行含错误计数，error 行高亮）、F4/Shift-F4 错误跳转（解析 file:line:col 与 MSVC file(line,col) 风格）；实测 F5 构建后 F4 跳转 main.zig:171 ✓

## M8.2 检索包含当前编辑文件

- [x] 检索快照改为 focus 模型：已打开 buffer 用**内存内容**（未保存修改可见、行号与所见一致），未打开文件才读盘；打开文件即使不在 cwd 枚举范围内也进快照；实测只存在于内存的词（未保存）检索命中并跳回同一 buffer（脏标记保留）✓

## M9 五连：多光标/分屏/折行/语言/会话

- [x] 多光标：cursor/anchor 为主光标 + extra_cursors 列表；编辑按位置降序应用到全部光标后合并去重；Ctrl-D 选词/加下一个出现处（从最远选区续搜、回绕、跳过已选）、Ctrl-Shift-↑/↓ 上下加光标、Alt-Shift-I 行尾加光标、Esc 收拢；渲染全部选区+块光标、状态栏显示 +N cursors；实测三个 "foo" 三次 Ctrl-D 一次输入同时替换 ✓
- [x] 分屏：pane 网格（最多 4，1/两列/两行/2x2），Ctrl-Alt-→/↓ 拆分、Ctrl-Alt-Shift-方向切换、Ctrl-Shift-W 关 pane、点击激活；每 pane 独立 editor/buffer/滚动、活动 pane 描边（paint 期间临时交换全局指针逐 pane 绘制）；实测拆分→导航→关闭全流程存活 ✓
- [x] 折行（Alt-Z 切换）：贪心字节段换行（平均字宽估算+UTF-8 边界对齐）、段级渲染（行号仅首段、当前行/选区/查找/token 按段裁剪）、hitTest 段内定位、光标段行计算；实测 300 字符长行换行开关+导航+编辑落盘正确 ✓
- [x] 33 种语言（从 focus langs 机械提取 KEYWORDS 生成 langs_data.zig）+ 扩展名检测 + 每语言行注释符（#/--//::）+ 单元测试；activateBuffer/openFile 按路径切换语言
- [x] 会话：退出（WM_DESTROY）保存打开文件列表+激活项到 focused.session，无参数启动恢复（含未动占位 buffer 移除——修复了 closeBuffer 关错 buffer 的坑）；实测 sess_a.txt 退出→重启标题恢复 ✓

## M9.3 窗口边缘视觉改进（参考 focus）

- [x] 边缘无区分的根因：手写 SetWindowRgn 圆角**杀掉了 DWM 阴影**，且无任何描边——深色窗口浮在深色桌面上无边界
- [x] 重做为现代 borderless-with-shadow 方案：恢复 WS_THICKFRAME（阴影+贴边分屏）+ **WM_NCCALCSIZE 返回 0**（系统边框不可见=无白边，最大化时回缩补偿）+ **DwmSetWindowAttribute 圆角**（Win11，替代 region）+ 自绘 **1px 半透明灰描边**（theme.window_border=0x50888888，四边像素实测 R≈44-53 vs 背景 13 ✓）
- [x] 功能回归：双击标题最大化/还原 ✓、最大化下输入存活 ✓、自绘关闭按钮退出 ✓、构建+18 测试 ✓

0

- [x] 滚轮"没有响应"根因：高分辨率滚轮/触摸板发送 **<120 的 delta**，被 @divTrunc(delta,120) 归零——改为**累积余数**（每 40 单位滚 1 行 = 每格 3 行，fractional delta 正确累进）；实测 30×(-8) 高精度滚动存活 ✓
- [x] 闪退：四种组合复现（干净+真实输入 / crafted 会话 / 残留绝对路径会话+main.zig / posted 消息）全部存活——清理了 bin 里残留的 focused.session（会话恢复路径污染源）；若仍复现需用户侧具体栈信息
- [x] 标题栏按钮 **hover 反馈**（此前功能缺失）：WM_MOUSEMOVE 检测按钮热区 + TrackMouseEvent(WM_MOUSELEAVE) 清除 + 重绘高亮——普通按钮半透明白底、**关闭按钮红色调**（0x50CC4444）；像素实测 hover 时关闭区红色偏差 40.7 vs 空闲 0 ✓

## M10.3 最大化/滚动条/平滑滚动（参考 focus）

- [x] **最大化盖任务栏修复**：WS_CAPTION（系统按工作区最大化）+ WM_NCCALCSIZE 最大化时按 frame 回缩；实测 client=(0,0,2880,1704) == 工作区，任务栏 96px 完全可见（此前 WS_POPUP 无标题最大化覆盖任务栏）
- [x] **滚动条按 focus 重做**（draw.jai draw_scrollbar）：
  - 颜色修正：内置主题曾把 focus 的 RRGGBBAA 转错成黄色（0x19CCCC33），改为 focus 默认 teal：scrollbar 33CCCC19 / hover 33CCCC4C / background 10191F4C → ARGB 0x1933CCCC / 0x4C33CCCC / 0x4C10191F；thumb 用 hover 色（focus 即如此）
  - 宽度 = floor(1.5*char_advance)（focus floor(1.5*char_size)）；thumb 高 = area*(area/content)，最小 5px、缩 1px、圆角、像素级对位滚动目标
  - **淡入淡出**（focus min/max_opacity + fade_in_sensitivity=10 chars + fade_out_delay=1s）：透明度 = max(光标接近度, 滚动后保留 1s 的淡出动画，拖拽=1)；事件驱动消息循环用 50ms 定时器（WM_TIMER id=2，结束后 KillTimer）驱动 hold→fade 逐帧绘制
  - **抓取语义**：按在 thumb 上=带 grab 偏移拖动；点在轨道=跳转使 thumb 居中（focus scrollbar_grab_point）
  - 实测：滚动后 +150/+650ms thumb 可见（teal 30%），+1750ms 淡出；光标近至 32px 时拇指 83% 透明度浮现 ✓
- [x] **平滑滚动全链路**（focus viewport.scroll_y tween，0.1s linear，retarget 从当前 applied 值）：
  - 滚轮整格（120）走 tween；高分辨率 delta<120 直接设置 target（focus smooth_scroll = delta%120 语义）
  - **PgUp/PgDn 改为 focus 语义**：光标按页移动 + 视口 tween 跟随（保持相对行），消除了"光标追随把视口拽回 0"的对抗；实测 TWEEN 120→1363 不再被拉回
  - 光标跟随（ensureCursorVisible）走 tween；clampScroll 仅实际越界时 snap（不再无条件取消 tween）
  - 实测 tween 轨迹 3.0→63.7→101.3→120px 亚行滑行 ✓
- [x] 稳定性：定时器/淡出生命周期正确（空闲 80s CPU=0、GDI 恒定 23/21、无自旋无闪退）；zig build + zig build test（22 tests）通过

## M9.2 悬空指针闪退（架构级修复）

- [x] 根因：g_buffer/g_editor 是指向 ArrayList 内部存储的裸指针——append 触发 realloc 或 closeBuffer 的 orderedRemove 移位后指针悬空，下一次按键（移动逻辑）访问已释放内存即闪退。两个用户报告的场景（bin 直接运行+下箭头 / 检索跳转+方向键）都是这条链
- [x] 修复：buffer/editor 改为**堆上独立分配**（ArrayList 存指针），对象地址在数组增长/删除间恒稳；生命周期位点（init/openFile/异步加载/closeBuffer/会话恢复/defer 清理/paint pane 循环）全部改造
- [x] 实测：bin 直接运行+下箭头×5 ✓、检索跳转+方向键组合（↓×6 ↑×3 End Home）✓、完整回归（跳转→输入→保存→palette 关闭→输入→方向键）存活无错误 ✓

## M9.1 跳转后编辑区无响应

- [x] 两处根因修复：
  1. **焦点加固**：palette 隐藏可能把线程焦点留在 NULL（全部输入死掉）——close 后若焦点为空/仍指向隐藏面板，SetForegroundWindow + SetFocus 双重归还主窗；onSearchPick 跳转后同样双恢复
  2. **pane 索引崩溃**：搜索跳转打开文件（buffer idx=1）后关闭该 buffer，pane 的 editor_idx 修正条件漏了"正好指向被删 editor"的情况 → 下一次 paint 越界 panic（进程退出）。修正：指向被删项的 pane 钳到新范围 + paint 端防御性 clamp
- [x] 回归：跳转→输入→保存→palette 关闭→再输入，全程存活无错误 ✓

## M8.3 直接运行 exe 时检索无结果

- [x] 根因：双击运行时 cwd = exe 所在目录（zig-out\bin，仅二进制文件）→ 枚举为空。修复：检索根 = 当前文件目录（若有）否则 cwd，然后**向上找项目根**（含 .git/build.zig/focus-config/package.json 等标记的目录，最多到盘根；无标记则用原目录）；实测 cwd=bin 直接运行 → 检出 25 文件/21 可搜 → "main" 命中跳转 ✓

## M8.1 点击回归修复

- [x] hitTest 丢失的 titleBarH 偏移在 M8 批量替换中被回退（点击 y 含标题栏 64px ≈ 一行多）——恢复偏移 + 构建面板区域点击钳制到文本区末行；实测第二行 "world" 双击替换精确命中 ✓

## 已知限制（M8 后）

- 文件修改检测只提示不重载/对比（避免覆盖未保存编辑）
- 保存统一 UTF-8（原 GBK 文件保存后变 UTF-8）
- 随机位置大文件插入仍受 gap 搬移支配（~2ms/op @4.8MB；真 piece table 可进一步消除）
- 标题栏按钮无悬停高亮；palette 列表不支持鼠标点击选择（纯键盘）
- 检索为 ASCII 大小写不敏感（非 ASCII 按字节精确匹配）
- 构建命令同步执行（等待期间泵消息，UI 半响应）；Ctrl-Shift-D 在带 IME 的系统被系统吞掉，用 Alt-D
- 行操作的 undo 按单条编辑记录（focus 会分组）；多光标/分屏/折行/项目会话仍未做
- IME：候选窗跟随光标已由用户复测确认 ✓；palette/查找行的组合窗跟随、组合串字号、以及滚屏是否仍有卡顿
  仍需人工复测（步骤见文首「IME 复测反馈修复」）；notify 无输入行，不做

## 已知 GDI+ 平台细节

- GDI+ 只有 C++ 类接口和 flat C API；本项目只用 flat API（`Gdip*` 前缀）
- ClearType 抗锯齿已启用（TextRenderingHintClearTypeGridFit）
- 颜色格式：GDI+ ARGB 是 0xAARRGGBB（与 focus 主题的 RGB 值兼容，加 0xFF alpha 前缀即可）
