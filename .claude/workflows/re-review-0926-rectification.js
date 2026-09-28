export const meta = {
  name: 're-review-0926-rectification',
  description: '复审 0926 审查整改：10 维度并行复核 + 对抗性逐条验证 + 完备性批判',
  phases: [
    { title: 'Find', detail: '10 个维度并行复核整改落地情况' },
    { title: 'Verify', detail: '对每条发现做对抗性反驳验证' },
    { title: 'Critic', detail: '完备性批判：还有什么没查' },
  ],
}

const CTX = [
  '仓库：D:\\code\\awesome-editor\\focusZ（Windows 11，Zig 0.16，你的 cwd 已是仓库根；Bash 工具是 git bash 语法）。',
  '背景：docs/reviews/2026-09-26-architecture-review.md 是架构与重复代码审查报告（A1-A8 架构项、B1-B7 重复项）。整改提交范围 95b5764..HEAD（e40de4f），共约 20 笔提交、39 文件 +1948/-1992 行。README.md 顶部三节是整改方的自述主张（可能自夸/遗漏，不可直接采信，须以源码核实）。',
  '任务性质：这是整改后的复审——验证「报告问题是否真的修好」+「整改本身有没有引入新问题」+「当前代码还有什么报告没发现的问题」。',
  '硬性要求：',
  '- 只读审查，禁止修改任何文件。',
  '- 报告里的行号是整改前的，早已漂移；每条发现必须自己重新定位并引用当前 HEAD 的 file:line。',
  '- 每条发现必须附可在源码中复核的具体证据（引用关键代码片段或精确描述），不接受「感觉」「大概」。',
  '- category 取值：incomplete-fix=整改未落地或半落地；regression=整改引入的新问题；new-issue=报告未覆盖的当前问题；residual=报告/README 明示的已知剩余项（仅简记，不展开）。',
  '- severity：P0=数据丢失/崩溃/功能性 bug 实锤；P1=正确性隐患或重大架构问题；P2=可维护性/明确的技术债；P3=风格/小改进。',
  '- fixed_ok 数组：列出你逐项核实「确已正确落地」的整改主张（对照 README 自述逐条核实，而非照抄）。',
  '- 你的最终输出是结构化数据（StructuredOutput），不是给人看的报告；claim/evidence 写实质内容，中文。',
].join('\n')

const FIND = {
  type: 'object',
  properties: {
    findings: {
      type: 'array',
      items: {
        type: 'object',
        properties: {
          title: { type: 'string' },
          category: { type: 'string', enum: ['incomplete-fix', 'regression', 'new-issue', 'residual'] },
          severity: { type: 'string', enum: ['P0', 'P1', 'P2', 'P3'] },
          file: { type: 'string' },
          line: { type: 'integer' },
          claim: { type: 'string' },
          evidence: { type: 'string' },
        },
        required: ['title', 'category', 'severity', 'file', 'claim', 'evidence'],
      },
    },
    fixed_ok: { type: 'array', items: { type: 'string' } },
  },
  required: ['findings', 'fixed_ok'],
}

const VERDICT = {
  type: 'object',
  properties: {
    verdict: { type: 'string', enum: ['CONFIRMED', 'REFUTED', 'UNCERTAIN'] },
    severity: { type: 'string', enum: ['P0', 'P1', 'P2', 'P3'] },
    reasoning: { type: 'string' },
  },
  required: ['verdict', 'severity', 'reasoning'],
}

const BATCH_VERDICT = {
  type: 'object',
  properties: {
    verdicts: {
      type: 'array',
      items: {
        type: 'object',
        properties: {
          index: { type: 'integer' },
          verdict: { type: 'string', enum: ['CONFIRMED', 'REFUTED', 'UNCERTAIN'] },
          severity: { type: 'string', enum: ['P0', 'P1', 'P2', 'P3'] },
          reasoning: { type: 'string' },
        },
        required: ['index', 'verdict', 'severity', 'reasoning'],
      },
    },
  },
  required: ['verdicts'],
}

const CRITIC_SCHEMA = {
  type: 'object',
  properties: {
    gaps: { type: 'array', items: { type: 'string' } },
    notes: { type: 'string' },
  },
  required: ['gaps', 'notes'],
}

const DIMS = [
  {
    key: 'slot-lifecycle',
    prompt: CTX + '\n\n你的维度：批次①③——slot 生命周期与 Workspace 结构化（A1/A2/A3）。核查点：\n' +
      '1. src/editor_manager.zig 的 appendSlot 所有权契约：README 自述「失败只回滚数组，b/e/path 所有权归还调用方」——逐个检查全部调用点（openFile/newUntitledBuffer/finishAsyncLoad/测试夹具）的 errdefer 是否恰好与该契约互补：既无双重销毁，也无失败路径泄漏（注意 destroy 与 deinit 与 free 的配对）。特别看 finishAsyncLoad 的可错内层拆分。\n' +
      '2. Workspace.slots: ArrayList(BufferSlot) 迁移：全库 grep 是否还有按多数组下标锁步访问的残留；slots 迭代与删除时的下标安全（closeBuffer/removeSlot 删除时是否倒序或正确跳过）；分屏共享同一 buffer 的两个 slot 在退出/关闭时的去重是否仍正确（main.zig seen-set）。\n' +
      '3. 死状态清除：Workspace.scroll_lines、Pane.scroll_line/scroll_x、async_had_crlf 是否真删干净（全库 grep）；closeBuffer 是否仍会把目标视图滚回顶部。\n' +
      '4. 退出路径：main.zig 退出 defer 是否 deinit 了 slots（单一容器后应只需一次）以及其余每个 ArrayList/堆资源；对照 grep 找还有没有漏 deinit 的 App 字段。\n' +
      '5. BufferSlot 内字段的生命周期：path 是 owned？shared_buffer 场景（分屏）下 slot 销毁时 buffer/editor 的所有权归属与释放顺序。',
  },
  {
    key: 'scc-dag',
    prompt: CTX + '\n\n你的维度：批次⑤——SCC 打散成 DAG（A5）。README 自述主张：全库 44 个 Zig 文件导入图 Tarjan SCC>1 计数归零，app.zig 成为纯汇点（闭包 25 文件无一回指）。核查方式必须是程序化的，不许肉眼估：\n' +
      '1. 写脚本（python 或 node 均可，经 Bash 运行）解析 src/ 下全部 .zig 文件的 @import("...") 项目内边（相对路径归约、目录走 mod.zig），建图跑 Tarjan，输出：节点数、SCC>1 的分量列表、app.zig 的导入闭包与是否有回指边。与 README 主张对照。\n' +
      '2. 语义层检查（图上看不出的）：paint/notify/dialog 的 re-export 墙是否只是转发、有无业务逻辑残留；palette 的 host *anyopaque 回调（main 十个类型化包装）是否有类型安全漏洞（指针漂移/生命周期）；overlay 的 Overlay.commit_command 宿主钩子模式是否引入隐式耦合。\n' +
      '3. 整改是否引入新的不合理依赖：例如底层模块（render/、paint/primitives、token、confirm、field）是否保持零上层依赖；有无模块借 re-export 间接拿到原本禁止的依赖。\n' +
      '4. render→highlight 的 TokenKind 刺穿是否真修复（src/token.zig），render.zig 当前 import 列表核实。',
  },
  {
    key: 'dispatch',
    prompt: CTX + '\n\n你的维度：批次②⑥——命令分发收敛与清场（A4 + B6 命令部分）。README 自述：legacyKeySwitch 与 handleKey 空壳整体删除，legacy 独有分支全部迁入 keymap 默认表；13 个空转命令删除；main/editors/actions 共 ~189 个函数别名就地展开。核查点：\n' +
      '1. 功能保真——用 git show 95b5764:src/widgets/editors.zig 取出被删的 legacyKeySwitch 全部分支，逐分支核对当前 keymap 默认表（src/input/keymap.zig）+ actions.execute（src/actions.zig）+ systemKeyFallback 是否语义等价覆盖：键位、修饰符拼写（ctrl 与 ctrlShift 双拼写）、shift 扩展选区、多光标、分页 tween、F3/F4/F5、Esc、Ctrl+]/[ 等。找出任何「旧表有、新表无」的行为丢失。\n' +
      '2. 空转命令删除是否误删仍被引用的命令（全库 grep 每个被删命令名）；palette 列表与 commands.zig 表是否同步。\n' +
      '3. 别名展开是否改动了语义（抽查 main.zig/widgets/editors.zig 的展开 diff：模块前缀指对了没有——历史上 wrapSegments 曾两边指不同模块）。\n' +
      '4. 新增 find_next_match/build_default 两命令的接线完整性（keymap、actions、palette 过滤可见性）。\n' +
      '5. keymap 匹配器的修饰键精确相等逻辑：裸箭头/Home/End/Backspace 迁入后，与 IME/无修饰键场景的兼容（有没有把带修饰的键误路由）。',
  },
  {
    key: 'paint-pipeline',
    prompt: CTX + '\n\n你的维度：批次②——折行/非折行绘制双管线合并与 strip 键（B1 + B2）。README 自述：drawRowDecorations 单一实现（当前行/selection/find 以「行内可见字节窗口」为参数，selection 基址统一 line_start+s）；drawTokens comptime merge 归一两个变体；drawIndentGuides 折行首段共享；stripKey(content,seg,wrap_w) 单一出口、整行键补宽度、lang 全宽指针混入；getOrRenderStrip 收拢三处同形块；FNV-1a 收敛 src/render/hash.zig。核查点：\n' +
      '1. src/paint.zig 当前结构：折行与非折行两条路径是否真消费同一 drawRowDecorations；参数（可见窗口 s/e）在两条路径下计算是否正确——尤其折行段窗口与整行窗口的字节区间语义。\n' +
      '2. selection/find/当前行高亮在两路径下的行为等价性（合并前已知分叉：find 折行按段、非折行扫整行——合并后统一成什么？是否有一侧行为退化为另一侧）。indent guides 折行模式现在画不画、在哪画，与合并前行为差异是什么。\n' +
      '3. stripKey 单一出口：全库 grep 所有 strip 哈希点，确认无残余方言；键含 wrap_w 后，窗口 resize 时旧 strip 缓存是否正确失效（有没有清空逻辑，还是靠键自然分流——容量会不会无界增长）；lang 指针全宽混入的实际效果。\n' +
      '4. getOrRenderStrip：find/begin-store/direct-draw 三形归一后的正确性（beginStrip 未配对 storeStrip 的路径、失败路径的条目悬挂）。\n' +
      '5. strip_covers 长行旁路（报告 B2 提过）现状如何。',
  },
  {
    key: 'field-wchar',
    prompt: CTX + '\n\n你的维度：批次②④——Field 收口与 UTF-16 样板（B3 + B4）。README 自述：src/field.zig 三原语（insert/backspace/pasteBytes 零依赖），overlay/palette 三件套归一，replace 字段 select 重置分叉统一，新增整码点容量边缘单测；wchar.toUtf16Z 收敛 43 处两行 NUL 样板，并声称「std 0.16 utf8ToUtf16Le 不做输出边界检查（超长输入越界写）+ 旧样板写满时 NUL 落点越界——toUtf16Z 先计数预留，超长写入前失败」。核查点：\n' +
      '1. src/field.zig 逐行审：insert/backspace/pasteBytes 是否按完整 code point 边界操作（前导/连续字节判断、容量边缘截断策略——拒绝还是截半）；select 状态机；有无 UTF-8 破坏路径。\n' +
      '2. overlay.zig/palette.zig 迁移后调用点：宿主刷新回调是否都对（每个 Field 使用点的 select/重绘/脏区）；有没有宿主仍私留一份旧逻辑。\n' +
      '3. src/wchar.zig toUtf16Z：先计数预留的实现是否真无越界（std.utf8ToUtf16Le 的边界语义、NUL 终止写入位置、返回错误路径）；「std 不查边界」这个主张本身核实（看调用方式是否本来就该传对容量）。\n' +
      '4. 全库 grep utf8ToUtf16Le / utf8ToUtf16LeAlloc 残余调用点：每处是否已处理边界+NUL；render/text.zig toUtf16 截断版还剩哪些调用方（测量场景是否真安全）。\n' +
      '5. build_system 本地 utf8ToUtf16Z 的同型隐患修复核实。',
  },
  {
    key: 'startup-config',
    prompt: CTX + '\n\n你的维度：批次⑦——启动流程与配置身份（A7）。README 自述：loadConfig 幂等化（重载前释放 owned 表，顺带修 onProjectPick 每次泄漏一份）；会话恢复命名 project_root 后立即重载（此前带会话启动时项目 focus-config 从未生效）；全局配置定位改 exe 目录绝对路径（platform.exeDirPath），CWD 拼写作回退。核查点：\n' +
      '1. src/main.zig 启动序列：解析 CLI → loadSession → 命名 project_root → 重载 loadConfig → 建窗 的实际顺序与错误路径（loadSession 失败/会话无 project_root 时的行为）。\n' +
      '2. src/config.zig loadConfig 幂等性：重入时每个 owned 字段（主题表/键表/字符串）先释放再重建的完备性——找漏释放（泄漏）与双重释放；project_root 为空串与 null 的分支差异。\n' +
      '3. onProjectPick 切项目：换根、刷文件列表、重载配置的完整性；重载失败时旧配置是否半损（配置半新半旧的状态）。\n' +
      '4. platform.exeDirPath：实现正确性（UTF-16 路径、长路径、尾部反斜杠拼接）；CWD 回退分支何时触发。\n' +
      '5. 窗口建立后还有没有依赖「配置已就绪」的初始化顺序问题（主题、字体、键位）。',
  },
  {
    key: 'wrap-cache',
    prompt: CTX + '\n\n你的维度：批次②——wrap 行表文档身份（A7b）。README 自述：wrapTableKey 混入 buffer 指针（全宽），同形文档碰撞、分屏同帧复用、closeBuffer/启动直指 buffer 三类不重置路径全部失效化。核查点：\n' +
      '1. src/viewport.zig wrapTableKey 的构成与查找/插入路径；键里 buffer 指针 + 哪些维度（宽度/字体/换行模式），缺了什么会导致错误复用（例如字号运行时改变、tab 宽度改变）。\n' +
      '2. 指针身份的固有风险：buffer 释放后新 buffer 恰好分配在同一地址 → 撞到陈旧条目。检查条目淘汰机制（LRU/容量上限/文档关闭时清除）是否存在；若表无界增长也是问题。\n' +
      '3. activatePane / activateBuffer / paintFullFrame 逐 pane 换 buffer 三条路径现在的键安全性；分屏两个 pane 同帧先后绘制同一 buffer 与不同 buffer 的行为。\n' +
      '4. wrap 表的失效时机：编辑文本、改折行开关、resize；有没有路径改了内容但键未变导致读到旧折行（键只含指针不含内容哈希的话，靠什么失效？找失效调用点）。',
  },
  {
    key: 'regression-hunt',
    prompt: CTX + '\n\n你的维度：纯回归猎手——不对照报告条目，直接精读整改 diff 找「整改引入的新 bug」。方法：\n' +
      '1. 先跑 git diff --stat 95b5764 HEAD 拿全景，然后逐文件精读 git diff 95b5764 HEAD -- <file>，重点是大机械迁移：src/widgets/editors.zig（-380 行，legacyKeySwitch 删除+别名展开）、src/test_render.zig（-198 行）、src/widgets/dialog.zig（拆出 confirm.zig）、src/main.zig（别名展开+启动序列改动）、src/editor_manager.zig（BufferSlot 迁移）、src/paint.zig（双管线合并）。\n' +
      '2. 猎物类型：移植时丢了一行/丢了一个条件；合并两份代码时取错了其中一份的语义；重命名/换模块前缀后指错函数；所有权转移后原释放点没删/没补；测试被删或断言被放松（对比 95b5764 的测试与现在的测试，找出被删除的断言所覆盖的行为现在是否还有测试）；errdefer 与回滚路径的配对错位。\n' +
      '3. 特别核对「批量替换」痕迹：59 处下标访问替换、43 处 toUtf16Z 替换、~189 个别名展开——抽查每一类替换中最复杂的 5 处。\n' +
      '4. 只报你有代码级证据的问题；每条给 diff 侧与当前代码侧的对照证据。',
  },
  {
    key: 'arch-fresh',
    prompt: CTX + '\n\n你的维度：全新视角的当前态架构评审——不看整改对照，把当前 HEAD 当作陌生代码库做一次软件工程评审。核查点：\n' +
      '1. 模块分层现状：src/ 44 文件的依赖方向、目录化（platform/ render/ input/ widgets/ paint/）是否名实相符；找出仍然「什么都依赖」或「被谁都依赖」的模块及其合理性。\n' +
      '2. 大文件现状（行数统计）：paint.zig/main.zig/editor.zig/palette.zig/render.zig 当前行数与职责混杂度；A6 未动的实际代价评估。\n' +
      '3. 整改新引入的抽象是否过度/不足：*anyopaque host 回调、re-export 墙、Field/confirm/primitives 等新单元的接口质量（内聚、命名、参数合理性）。\n' +
      '4. 状态管理：App 状态根模式现状——还有没有全局变量/DEPRECATED 全局（highlight.active_lang 现状）；invalidate 四件归属 app 后调用面是否清晰。\n' +
      '5. 错误处理一致性：catch return/error.trace 忽略的模式分布；OOM 路径的处理哲学是否一致。\n' +
      '6. 报告没发现的全新问题（并发/重入：wndProc 重入、异步加载线程与 UI 线程的数据竞争——asyncLoadThread 改动后现状）。',
  },
  {
    key: 'test-quality',
    prompt: CTX + '\n\n你的维度：测试质量与护栏。核查点：\n' +
      '1. 测试面变化：git diff 95b5764 HEAD -- src/test_render.zig src/test_all.zig 精读——被删的 198 行里有没有「连行为覆盖一起被删」的断言（对比删除前后每块测试覆盖的场景清单）；新模块 field.zig/token.zig/confirm.zig/paint/primitives.zig/render/hash.zig/wchar.zig 各自有没有测试、测什么。\n' +
      '2. README 自述的新增测试逐条核实：整码点容量边缘单测、FNV-1a 测试向量、剪贴板锁定转 SkipZigTest 的条件正确性（会不会把真失败也吞成 skip——SkipZigTest 的判定条件是只认 OpenClipboard 拒绝访问吗）。\n' +
      '3. 测试隔离：test_render 的「借槽 hack 改栈上记录借用」——这个改法有没有留下悬垂引用/测试间共享状态；82 个 zig build test 与 114-116 个 test-render 的数字与当前代码对得上吗（数一下测试声明）。\n' +
      '4. 关键正确性面有没有测试缺口：appendSlot 失败回滚路径、Field 码点边界、stripKey 碰撞、wrap 表失效——这些整改核心有没有回归测试；没有的话列缺口。\n' +
      '5. main.zig 内嵌 ~620 行测试现状（README 自述未移出）。',
  },
]

phase('Find')
log('10 个维度并行复核整改（基线 95b5764 → HEAD e40de4f）')
const found = (await parallel(
  DIMS.map((d) => () => agent(d.prompt, { label: 'find:' + d.key, phase: 'Find', schema: FIND }))
))
  .map((r, i) => ({ dim: DIMS[i].key, result: r }))
  .filter((x) => x.result)

// 去重：跨维度同文件近邻行 + 同类别视为同一发现（此处需要全部结果，barrier 合理）
const byKey = new Map()
for (const { dim, result } of found) {
  for (const f of result.findings || []) {
    const k = f.file + '#' + (f.line ? Math.floor(f.line / 8) : 'x') + '#' + f.category
    if (byKey.has(k)) {
      byKey.get(k).dims.push(dim)
    } else {
      byKey.set(k, Object.assign({}, f, { dims: [dim] }))
    }
  }
}
const unique = Array.from(byKey.values())
const fixedOk = found.flatMap((x) => x.result.fixed_ok || [])
const raw = found.reduce((n, x) => n + (x.result.findings || []).length, 0)
log('原始发现 ' + raw + ' 条 → 去重后 ' + unique.length + ' 条（已核实落地 ' + fixedOk.length + ' 项）')

phase('Verify')
const rank = { P0: 0, P1: 1, P2: 2, P3: 3 }
unique.sort((a, b) => rank[a.severity] - rank[b.severity])
const hot = unique.filter((f) => f.severity !== 'P3').slice(0, 28)
const p3 = unique.filter((f) => f.severity === 'P3')
if (hot.length < unique.filter((f) => f.severity !== 'P3').length) {
  log('注意：' + (unique.filter((f) => f.severity !== 'P3').length - hot.length) + ' 条 P0-P2 超出验证上限28，降级为未验证')
}
const refute = (f) =>
  '你是怀疑论审查员，任务是设法【反驳】下面这条代码审查发现。仓库 D:\\code\\awesome-editor\\focusZ（cwd 已是仓库根，Zig 0.16，只读，禁止改文件）。\n' +
  '发现：' + f.title + '\n类别：' + f.category + '｜主张严重度：' + f.severity + '\n位置：' + f.file + (f.line ? ':' + f.line : '') + '\n主张：' + f.claim + '\n证据：' + f.evidence + '\n' +
  '反驳要求：\n' +
  '1. 打开当前源码核实引用的行与代码是否属实；找反证：调用方约束、类型系统兜底、别处已处理、测试覆盖、实际不可达路径。\n' +
  '2. 该主张若是「整改没修好」，检查是否其实修在别处；若是「整改引入回归」，对照 git show 95b5764:<file> 确认整改前行为差异真实存在。\n' +
  '3. verdict 判定：CONFIRMED=证据在当前 HEAD 成立且严重度站得住；REFUTED=主张误读代码/已处理/不可达；UNCERTAIN=依赖运行时环境或无法静态定论。\n' +
  '4. 保守重估 severity（夸大的降级；漏报真实影响的说明理由）。reasoning 给出你实际核查了什么、看到了什么，200 字内。'

const verified = await parallel(
  hot.map((f) => () =>
    agent(refute(f), { label: 'verify:' + f.file.split('/').pop(), phase: 'Verify', schema: VERDICT })
      .then((v) => Object.assign({}, f, { v }))
  )
)

// P3 按 origin 维度分批验证（每批一个怀疑论者逐条核）
const p3ByDim = new Map()
for (const f of p3) {
  const d = f.dims[0]
  if (!p3ByDim.has(d)) p3ByDim.set(d, [])
  p3ByDim.get(d).push(f)
}
const p3Verified = await parallel(
  Array.from(p3ByDim.entries()).map(([dim, list]) => () => {
    const listing = list
      .map((f, i) => '[' + i + '] ' + f.title + ' @ ' + f.file + (f.line ? ':' + f.line : '') + ' — ' + f.claim + '\n证据：' + f.evidence)
      .join('\n\n')
    return agent(
      '你是怀疑论审查员，逐条设法【反驳】下面的 P3 级发现（仓库 cwd 已是根，只读）。每条独立核实当前源码，verdict 取 CONFIRMED/REFUTED/UNCERTAIN，保守重估 severity，reasoning 50 字内。输出 verdicts 数组，index 对应输入序号。\n\n' + listing,
      { label: 'verify-p3:' + dim, phase: 'Verify', schema: BATCH_VERDICT }
    ).then((r) => ({ dim, list, r }))
  })
)

phase('Critic')
const confirmedN = verified.filter(Boolean).filter((x) => x.v && x.v.verdict === 'CONFIRMED').length
const criticInput = {
  fixedOk: fixedOk.slice(0, 60),
  confirmedTitles: verified.filter(Boolean).filter((x) => x.v && x.v.verdict === 'CONFIRMED').map((x) => x.severity + ' ' + x.file + ' ' + x.title),
  refutedTitles: verified.filter(Boolean).filter((x) => x.v && x.v.verdict === 'REFUTED').map((x) => x.file + ' ' + x.title),
  uncertainTitles: verified.filter(Boolean).filter((x) => !x.v || x.v.verdict === 'UNCERTAIN').map((x) => x.file + ' ' + x.title),
}
const critic = await agent(
  CTX + '\n\n你是完备性批判员。10 个维度已复审（维度清单：' + DIMS.map((d) => d.key).join(', ') + '）并做了对抗验证。已确认 ' + confirmedN + ' 条、其余见下。你的任务：找「这次复审漏了什么」——未覆盖的审查角度（如：并发/线程安全、内存泄漏全库扫、国际化/编码、性能回归、无障碍、安全面）、未读的关键文件、主张未验证的整改项。只列具体可执行的缺口，不列空话。可以抽查源码佐证缺口真实性。\n\n复审结果摘要：\n' + JSON.stringify(criticInput, null, 1),
  { label: 'completeness-critic', phase: 'Critic', schema: CRITIC_SCHEMA }
)

const vv = verified.filter(Boolean)
return {
  stats: { raw, unique: unique.length, fixedOk: fixedOk.length, verifiedHot: vv.length, p3Batches: p3Verified.filter(Boolean).length },
  fixed_ok: fixedOk,
  confirmed: vv.filter((x) => x.v && x.v.verdict === 'CONFIRMED').map((x) => ({
    severity: x.v.severity, category: x.category, file: x.file, line: x.line, title: x.title,
    claim: x.claim, dims: x.dims, verify_note: x.v.reasoning,
  })),
  uncertain: vv.filter((x) => !x.v || x.v.verdict === 'UNCERTAIN').map((x) => ({
    severity: x.severity, file: x.file, line: x.line, title: x.title, claim: x.claim, note: x.v ? x.v.reasoning : 'agent失败',
  })),
  refuted: vv.filter((x) => x.v && x.v.verdict === 'REFUTED').map((x) => ({ file: x.file, title: x.title, why: x.v.reasoning })),
  p3: p3Verified.filter(Boolean).flatMap(({ dim, list, r }) =>
    (r && r.verdicts ? r.verdicts : []).map((v) => ({
      severity: v.severity, verdict: v.verdict, file: (list[v.index] || {}).file, title: (list[v.index] || {}).title, note: v.reasoning,
    }))
  ),
  critic: critic,
}