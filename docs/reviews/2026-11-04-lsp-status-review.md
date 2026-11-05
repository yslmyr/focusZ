# 2026-11-04 LSP 工程状态与设计评审

> 范围：master @ e20da42（2026-10-26 01:37）。只读评审，未改源码；工作区干净。
> 方式：4 个独立智能体并行（进度盘点 / 协议与客户端 / 管理器与集成 / 实跑验证），Lead 交叉复核关键结论。

## 结论（先看这里）

1. **进度**：LSP 已到「TypeScript 系 + Python(pyright) 单机可用 MVP」。2026-10-24 至 10-26 的 9 笔提交（b341002..e20da42，21 文件 +2803/−4，src/lsp 四文件约 2150 行）打通了进程/协议/语言注册表/配置接入，并落地补全弹窗、F12 跳转、诊断 gutter+下划线、hover 命令；默认测试与 TS/pyright 端到端测试全绿。
   - 报告原文**不在仓库**：docs/、.zcode/plans、README、tools/、git 全历史与分支都没有。提交只引用到「报告第 3 步」（eaed435 配置驱动）和「第 4 步」（6361153 pyright 二语言）→ **能核对的进度到第 4 步**；第 5 步及以后无法核对。
   - 注意：2026-09-28/29 一批提交里的「报告第 4~9 步」属于另一份 focus 功能对照报告，步号不可与 LSP 报告混用。
2. **设计有结构性问题**：分层骨架（protocol 纯逻辑 / client 进程线程 / manager 语言与池 / App 状态）方向正确，解帧与传输层质量不错；但有 **三处结构性缺口**（进程/IO 模型、生命周期归属、请求模型），以及 **4 个确定性 P0 级缺陷**。当前状态能演示、能日常轻度使用，但会「越用越坏」，不适合直接扩展特性或多项目重度使用。
3. **建议**：先修 4 个 P0（局部改动）→ 再按三个阶段补结构性缺口 → 然后才加特性。加语言（注册表+配置）成本低，可以继续；加特性（签名帮助/引用/重命名/格式化/增量同步）会立刻撞墙。

## 一、进度盘点

### 1.1 提交链（9 笔）

| 提交 | 日期 | 内容 |
|---|---|---|
| b341002 | 10-24 | TS 客户端主体：stdio 进程、Content-Length 解帧、URI/UTF-16 换算、诊断环、hover、Volta 探测、e2e 验收 |
| 2690495 | 10-24 | 对抗审查修复：解帧 64MB 上限与 desync 重同步、handshake 强制直发、死进程写守卫 |
| 1ab9d6c | 10-25 | 语言注册表 Definition + (语言,root) server 池（上限 4）；内置 TS/Python |
| eaed435 | 10-25 | focus-config `[lsp.<name>]`（command/extensions/language_id）→ 报告第 3 步 |
| 6361153 | 10-25 | pyright 探测与握手测试 → 报告第 4 步；`lsp` 分支停在这里 |
| 64f08d3 | 10-25 | 多语言审查修复：config exts 悬垂、双语言 pending 覆盖、reload 泄漏 |
| ce46042 | 10-25 | 可见功能三件套：补全弹窗、F12 定义、诊断下划线 |
| 2417610 | 10-26 | 空补全预热重试、空定义提示 |
| e20da42 | 10-26 | 四根因修复：argv 文件永无 didOpen、F12/Ctrl+Space 从未绑定、空答三态、serial 0 幻影匹配 |

### 1.2 能力矩阵

| 能力 | 状态 | 证据 |
|---|---|---|
| initialize / initialized | ✅ | client.zig:157,595-606；⚠️ 不解析 server capabilities |
| textDocument/didOpen | ✅ | client.zig:292-325；argv 首槽靠 manager.tick 每秒自愈（manager.zig:256-271） |
| didChange（全文同步 + 300ms 去抖） | ✅ | client.zig:362-397；manager.zig:28,416-443 |
| didClose | ✅ | client.zig:399-425 |
| didSave / $/cancelRequest | ❌ | 全仓无 |
| publishDiagnostics | ⚠️ | 接收正常（client.zig:816-888），但只用于 gutter/下划线/计数，**错误文本从不显示**；版本过滤未实现 |
| completion | ✅ | client.zig:440,963-983；弹窗 manager.zig:501-514 + pane.zig:617-649 |
| definition | ⚠️ | client.zig:435,727-759；跳转 manager.zig:561-596（CJK 列换算缺陷见 P0-1） |
| hover | ⚠️ | 仅命令面板命令（commands.zig:586，无默认键位、无鼠标悬停）；文本截断 1024B、markdown 原样 |
| shutdown / exit | ⚠️ | client.zig:228-248；shutdown 不等应答就发 exit |
| server→client 请求 | ⚠️ | 只处理 workspace/configuration，固定回 `[{}]`（client.zig:793-814）；其余回 null |
| 语言 | ✅/⚠️ | 内置 TS(.ts/.tsx/.js/.jsx/.mjs) + Python(.py/.pyi)；任意语言可经 `[lsp.*]` 配置（上限 8 定义/8 扩展，超出静默） |
| UI 键位 | ✅ | F12 → lsp_goto_definition、Ctrl+Space → lsp_completion_trigger（keymap.zig:257-258） |
| 中文界面 | ⚠️ | 仅 1 条 LSP 文案（i18n.zig:73），状态栏与 hover 文本为英文 |
| 测试 | ✅/⚠️ | `zig build test` 含 protocol 4 单测 + e2e + pyright 握手（127/127，0 skip）；client/manager 0 单测，e2e 只覆盖 ASCII |

### 1.3 报告步骤判断

- 可核对：第 1~2 步（客户端、注册表/池，提交未标注但内容对应）、第 3 步（配置驱动）、第 4 步（pyright 二语言）。
- 不可核对：第 5 步及以后。ce46042 的「可见功能三件套」未被提交标注为第几步，不能坐实；按内容推测属于第 5 步之后。
- 报告原文不存在意味着：**无法判断原计划还有哪些步骤未做**。本评审只能按代码能力清单判断完成度。

### 1.4 分支事实

- `master` @ e20da42；`lsp` 分支 @ 6361153，是 master 祖先（master 多 4 笔）。
- `lsp-design` @ 1116c61（2026-09-18）是 renderer/runtime 重构分支，40 笔提交无一条与 LSP 相关，**不要**与 LSP 工作混淆。

## 二、实跑验证（全部通过）

环境：zig 0.17.0；node v24.11.1（Volta）；typescript-language-server 6.0.2；typescript 5.9.3；pyright 1.1.414。

| 命令 | 结果 | 备注 |
|---|---|---|
| `zig build` | PASS（exit 0） | 首次 263.6s，缓存后 1s |
| `zig build test` | PASS（exit 0） | 缓存命中时输出 0 行；fresh cache 强制实跑 87.2s；直跑测试二进制 **127/127，0 skipped** |
| `zig build test-render` | PASS（exit 0） | 直跑 **147/147** |
| `tools/check_layers.ps1` | PASS | 0 violations（65 文件 / 28936 行） |
| `tools/check_claims.ps1` | PASS | 45/45 |
| LSP e2e | **真实执行，非 SKIP** | 92/127 为 tsserver 全链路（握手→didOpen→诊断→修复→shutdown）；113/127 为 pyright 握手；夹具自动清理 |

两个注意点：
1. `zig build test` 的 run step 命中缓存时输出为空，**不能凭 0 行日志判断「跑过了」**；发布前要用 fresh cache 或直跑测试二进制。
2. test-render 日志末尾会出现 `failed command:`，是 Zig 0.17 对成功步骤也打印的装饰性输出（Maker.zig:2857 / Run.zig:2695），exit 0 + summary success 才作准。

exe / 版本同步：
- 根目录 `focusZ.exe`（10-26 01:35:30，3277312B）晚于最后源码修改（01:32:35），时间上与 HEAD 同步；本次重建的 `zig-out/bin/focusZ.exe` 同尺寸但 **SHA256 不同**（构建不可字节复现）。
- 标题栏 build stamp 仍是 `d2-scc-dag`（app.zig:25，自 2026-09-23 未变），LSP 的 9 笔提交没有 bump → **无法从二进制证明它包含哪版 LSP 修复**。发布纪律需补：bump stamp + 重建根目录 exe。

## 三、缺陷清单

### P0（确定性错误/卡死/核心功能失效）

1. **F12 跳转列换算用了反函数** — manager.zig:587
   `col_byte = protocol.byteToUtf16Units(content[0..min(col16, line_len)])`，正确应调 `protocol.utf16UnitsToByte(content[0..line_len], col16)`（protocol.zig:173）。
   ASCII 行碰巧恒等（所以 GUI 实测通过）；目标行含中文/emoji 时落点偏移，cursor 可能落在 UTF-8 多字节序列中间，后续编辑/保存会破坏该行。属于局部一行修复 + 补 CJK 测试。
2. **读线程同步阻塞写管道 → 与 server 互等、UI 冻结** — client.zig:550-562 → 793-814 → 493-508
   读线程在 handleMessage 里应答 server 请求时直接 `WriteFile`；`platform.writePipe`（windows.zig:397-406）是阻塞写、无 overlapped、无超时，且全程持 write_lock。server「活着但不读 stdin」时读线程阻塞占锁 → 没人读 stdout → 双方互等；UI 线程之后的 didChange/补全 send 卡在锁上 → 编辑器冻结；stop() 也无法推进。2690495 加的 processAlive 只挡「已死进程」。
3. **server 池只增不减、无健康检查 → 核心功能永久静默** — manager.zig:31,192-195,640-648；client.zig:561,505
   池满 4 返回 null 且无提示；server 崩溃后 state=.stopped，但 serverFor 仍按 (def,root) 返回旧 client，send 因 processAlive 静默丢弃；全仓唯一 stop 在退出。后果：切换 4 个项目根，或 server 崩一次后，该语言本 session 永久无补全/诊断，且池位不释放。
4. **相对路径启动时诊断/下划线永不显示** — main.zig:650-656,707-712；manager.zig:621-626,360-373；client.zig:819-826
   argv 路径原样存进 slot.path（可能相对）；URI 只在发送时绝对化；诊断回包按 URI 解出**绝对**路径存档，而 manager/paint 用 slot.path 比较。`focusZ src\\a.ts` 这类常见启动方式下，补全/跳转可用，但诊断、gutter、下划线、状态栏计数全部为空。
   （e2e 与 GUI 实测都用绝对路径，掩盖了这一点。）

### P1（功能缺陷/明显隐患）

**补全状态机**
- 关闭不取消在途请求：closeCompletion 只清 retries，不清 compl_request_serial（manager.zig:536-547）；tick 收到非空应答即 `compl_open=true`（305-341）→ Esc/点击/接受后迟到响应让弹窗自己再弹。
- 重试预算失效：tick 的重试路径调用 requestCompletion，而它每次重置 `compl_retries=2`（manager.zig:276-278,512）→ 连续空答时 1.5s 一轮无限请求；预热结束后停手也可能弹出过期候选。
- 无请求归属：请求与 harvest 都读当前 active buffer（manager.zig:314,501-513），acceptCompletion 也不校验 path（517-533）→ 切 tab/分屏后旧文件候选可能被接受进新文件。
- 无取消/超时/在途上限：全仓无 $/cancelRequest，每次按键都发新请求，迟到响应只靠 serial 相等过滤。

**诊断模型**
- **版本过滤不存在**：client.zig:8-9,65 的注释称「stale ones are dropped」，实际 version 只存不用（827-829），takeDiagnostics（900-912）/storeDiags（manager.zig:379-400）无比较 → 迟到的旧诊断可覆盖新诊断。b341002 提交的「版本过滤」说法不成立。
- 错误文本不可见：msg 已存 240B（client.zig:43,851-857），但全库只有 e2e 读取 → 用户看不到具体错误。
- 双 4 槽环：client diags[4]（client.zig:90）+ App lsp_diag_paths[4]（app.zig:498）→ 第 5 个有诊断的文件被回收/丢失，gutter 消失、状态栏少计。
- 分屏张冠李戴：paint 循环给每个 pane 换 buffer/editor（paint.zig:263-274）但不换 workspace.active，pane.zig:97-98 仍按 active 文件取诊断 → 非活动 pane 显示活动文件的诊断标记。
- 下划线与 wrap：pane.zig:128-129 把 UTF-16 单位数当字节数切前缀（混合中英文行会错位）；wrap 模式不画下划线（118）。
- 未 flush 期间按旧列画新文本 → 短时漂移。

**文档/配置生命周期**
- didOpen 入口不统一：editor_manager.openFile、setupFirstSlot(argv)、异步加载三处行为不一致，现在靠 manager.tick 每秒轮询自愈（manager.zig:256-271）兜底。
- 文档注册表硬上限 8：client.zig:109,339-347 满则 markOpened 静默失败 → knowsDocument 恒 false → tick 对第 9+ 个文件每秒重发 didOpen，并把 version 重置为 1（documentOpened 固定 set 1）→ 诊断抖动/错位。version 槽也只有 16 个全局静态（client.zig:259-283）。
- 关 tab 不清 pending：manager.zig:446-458 只清诊断，不清 lsp_pending_path → close 后 tick 仍 flush，甚至为已关文件懒启动 server。
- 旁路不同步：reload_from_disk（actions.zig:759-786）、convertIndentation（editor_manager.zig:758-808）、save_as（actions.zig:798-809）都不通知 LSP。
- 配置定义内存：d.name/command/language_id 指向 cfg.lsp_defs 的私有串（config.zig:441-447），而该表在 loadConfig 中**从不释放**（302-307 只 free 三张表）→ 每次 reload 泄漏；注释 408「parse scope 释放」与实现相反；a.lsp_cfg_owned（450-453）是不被引用的死副本。当前不悬垂只因为原串根本没释放——将来若按注释补释放会立即 UAF。
- 配置 reload 后旧 Server.def 指针仍等值（manager.zig:160,169）→ 新定义可能复用老进程。
- 项目切换只改 root（search.zig:571-587），不清理/重启 server，也不给旧文档重新 didOpen；旧文档 pending 会被 flush 到新 root（manager.zig:437-443 → 185）。
- root 判定过粗：无 project_root 时 root=文件目录（manager.zig:184-187）→ 多目录项目每目录一台 server，4 上限很快撞满；无 tsconfig/pyproject 向上查找（注释自称 v2）。

**线程/性能/错误处理**
- UI 线程预算：每键 onChange 整文件拷贝（manager.zig:427-430）；停手 300ms 后整文件 JSON 序列化 + 同步阻塞写（client.zig:362-397）→ 大文件/服务器忙时卡 UI。
- 退出串行等待：每个 server 最多 3s+1s（client.zig:233-237），4 台串行 → 最长约 16s 白屏。
- 探测无负缓存：server 未安装时，tick 每秒重跑 Volta 目录探测（client.zig:1046-1092 FindFirstFileW）。
- 错误全静默：manager.zig:269/410/440/457/513/572 全 `catch {}`；池满、探测失败、server 崩溃、didOpen 失败都表现为「没反应」，无状态栏/日志。

### P2（可维护性/潜伏问题）

- 死代码：App 的 lsp_def_path/lsp_def_path_len/lsp_def_line/lsp_def_col/lsp_def_answer_serial 五个字段只有声明，无任何读写（app.zig:517-521）。
- 泄漏：currentWordPrefix 返回堆内存但调用方未释放（manager.zig:314 vs 491 注释）；Client 结构体只 deinit 不 destroy（manager.zig:640-648）；退出时泄漏（影响小）。
- 并发：Client.state 跨线程无锁读写（readerMain:561 vs send/start/stop），数据竞争隐患；doc_versions 是 struct 内 file-level var，多 Client 共享（client.zig:259-261）。
- initialize 响应判定硬编码 `id == 1`（client.zig:595），没有 awaiting_init 状态；同一 Client 复用/重启即假死。starting 期间出站缓冲无上限（501-503），server 启动挂起会吃内存。
- desync 后缓冲里可能已有完整消息，但要等下一次 feed 才出队（protocol.zig:89-101 + readerMain loop）；server 正等应答时可能永久滞留。
- URI/路径边界：uriToPath 只认小写 `file:///`，不支持 UNC/localhost（protocol.zig:144-145）；absPathInto 对 `C:`（长度 2）读 path[2] 越界、UNC 被当相对路径（client.zig:23-27）。
- capabilities 不全且不解析：只声明 synchronization + publishDiagnostics（client.zig:165-198），无 hover/definition/completion、workspaceFolders、clientInfo；不读 server capabilities；无 didSave/$cancelRequest/超时；shutdown 不等响应就 exit（231-232）。
- 语言细节：.js 也发 languageId "typescript"（manager.zig:112-114）；缺 .mts/.cts；openFile 已开检测大小写敏感（editor_manager.zig:412-418），server 回显小写盘符时可能重复开 tab。
- 注释/实现漂移：manager.zig:34-35 的 {TSSERVER} 占位符从未替换；FOCUSZ_TS_LSP 环境后门留在生产路径（client.zig:1015-1025）。
- 测试盲区：client/manager 0 单测；e2e 只测 ASCII；缺配置语言 spawn、多 server、CJK、版本过滤、9+ 文档、相对路径启动、server 崩溃/池满场景。
- 发布/文档：build stamp 未 bump（app.zig:25）；构建不可字节复现；根目录 exe 未随本次重建更新；README 无 LSP 支持矩阵与配置示例；根 focus-config 无 `[lsp.*]` 示例。

## 四、设计判断

### 4.1 三处结构性缺口

1. **进程/线程/IO 模型**：读线程既解析又同步写管道；UI 线程直接阻塞写；没有写队列/写线程、没有 IO 超时。只要 server 一次「活但卡住」，两侧互等，整个编辑器冻结。这不是补 if 能解决的，需要重做写路径（独立写线程 + 有界队列，或 overlapped + 超时）。
2. **生命周期归属**：
   - server 侧：池只 append，无淘汰/重启/健康检查/关闭回收 → 越用越坏（崩溃一次或切 4 个根就永久失去该语言能力）。
   - 文档侧：didOpen 三个入口 + tick 每秒轮询自愈 + reload/save_as 旁路，没有单一 owner；漏一条就静默失效，且各自有上限（8 文档/16 版本槽/4 诊断槽）。
3. **请求模型**：id 区间魔法数字（1000/2000/3000）+ 全局 serial 源 + 轮询 harvest + 每类功能一组「槽 + take/arrived 函数」。没有在途请求表、没有超时、没有取消、没有 path 归属。每加一个特性（签名帮助/引用/重命名/格式化/语义高亮）都要重复一遍这段基建，且跨文件、迟到响应必然出错。

### 4.2 可扩展性判断

- 加语言：便宜。Definition + `[lsp.*]` 已闭环，pyright 就是证明。
- 加特性：会撞墙。上面三处缺口不补，每加一个特性成本近似线性上升（新 id 段、新槽、新 take 函数、新分发分支）。
- 多项目/长会话：当前会退化（池满、旧 server 复用新定义、pending 冲新 root）。

### 4.3 成熟度评分（团队三人判断一致）

- 解帧/传输层：8/10（64MB 上限、坏头重同步、半包/粘包/额外头、4 单测；实现质量在这套代码里属最好）。
- 协议会话层：4/10（无请求表/取消/超时、id 判定硬编码、能力声明与响应不完整、错误静默）。
- 整体：5/10。**能演示、能轻度使用；作为「可扩展的 LSP 平台」还不够。**

### 4.4 建议路线

**阶段 0：先修 P0 + 高收益小修（本轮即可）**
1. manager.zig:587 改用 `utf16UnitsToByte`，并加 CJK/emoji 跳转测试。
2. 补全关闭时清 compl_request_serial / 加 path+serial 归属校验；requestCompletion 不重置预算（重试与请求解耦）。
3. 路径规约：在进入 LSP 层前把 slot 路径 canonical 化（绝对化 + 盘符大小写统一）；或诊断按 canonical key 存取。
4. 诊断文本可见化（hover 或状态栏）；版本过滤要么实现，要么删掉注释与字段。
5. 修正注释与死代码（config.zig:408、app.zig:517-521、manager.zig:34-35）。

**阶段 1：补结构性缺口（2~3 轮）**
1. 写路径重做：独立写线程 + 有界队列 + 超时；UI/读线程不再直接阻塞写。
2. server 生命周期：tick 健康检查、崩溃重启或明确提示、池满 LRU 淘汰、关文档 idle 回收、项目切换重同步。
3. 文档生命周期单一 owner：统一 didOpen/didChange/didClose 入口（editor_manager 事件），去掉三入口+轮询自愈；关 tab 清 pending；reload/save_as 走同一入口。
4. 请求模型：在途表 `id -> {method, serial, path, deadline}`，超时清理、$/cancelRequest、按 path 归属；替代 id 分段 + 全局 serial。

**阶段 2：再扩展特性**
- 有了统一请求表和生命周期，签名帮助/引用/重命名/格式化/增量同步才是线性成本。

## 五、证据与复现

- 评审分支：master @ e20da42；工作区评审前后均 `git status --porcelain` 为空；本次只新增本文档。
- 关键文件：src/lsp/{protocol,client,manager,e2e}.zig；集成点 src/{app,main,commands,actions,config,editor_manager,keymap,paint}.zig、src/paint/{pane,chrome}.zig、src/widgets/{mod,editors}.zig、src/platform/windows.zig。
- 复现验证：
  ```
  zig build
  zig build test          # 缓存命中时输出为空，需 fresh cache 或直跑测试二进制
  zig build test-render
  powershell -File tools/check_layers.ps1
  powershell -File tools/check_claims.ps1
  ```
- 方法：4 个只读智能体并行审查 + Lead 抽样复核（F12 换算、相对路径诊断、配置内存、8 文档上限、补全 retry、分屏诊断、死字段、诊断文本均逐条对照源码确认）。推测性结论已在正文标注（如「可能」「推断」）。
