# focusZ 实机交互回归报告（D2D/DWrite 后端）

日期：2026-09-10
被测二进制：`zig-out/bin/focusZ.exe`（ReleaseFast，GUI 子系统）
后端：**D2D/DWrite**（`FOCUSZ_TRACE` 确认 `renderer up: backend=d2d`），关键场景用
`FOCUSZ_BACKEND=gdip` 做对照
驱动方式：`tools/_reg.ps1` + `tools/_drive_cs.txt`——Win32 消息驱动 + `keybd_event`
真实注入（应用用 `GetKeyState` 判定修饰键，`SendMessage` 不会更新它，必须真实注入）
断言方式：窗口截图 + 状态栏像素读回（`Ln/Col`）+ 磁盘哈希

## 结论

| 场景 | 结果 | 证据 |
|---|---|---|
| 打字 + 脏标记 | 通过 | 输入 HELLO 后 Col 1→6，标题出现 `*` |
| 撤销 | 通过 | Ctrl+Z 后 Col 6→1，文本消失 |
| 光标：End / Home | 通过 | Col 1→72→1 |
| 光标：Ctrl+End / 选择 | 通过 | Ln 1111（文件 1111 行） |
| 光标：PageUp | 通过 | 上移一屏 |
| 滚轮（平滑滚动） | 通过 | 下滚后视图上移 ~51 行；滚回后首帧字节完全一致 |
| 分屏：右 / 下 | 通过 | 两个窗格并存、内容各自正确 |
| 窗格切换（Ctrl+Alt+Shift+方向） | 通过 | 活动窗格黄框转移 |
| 关窗格（Ctrl+Alt+W→方向） | 通过 | 窗格减少 |
| 查找覆盖层（Ctrl+F） | 通过 | "Find: " 提示 + 输入 "const" 回显 |
| 替换覆盖层（Ctrl+H） | 通过 | "Replace:" / "Find:" 两行 |
| 构建面板（Ctrl+B）+ F5 | 通过 | 实时输出、`errors: 0`、`[demo] running...` |
| 字号（Ctrl++ / Ctrl+0） | 通过 | 行高变化、重置回原状 |
| 磁盘完整性 | 通过 | 回归前后 fixture MD5 不变 |

**未发现 D2D 后端导致的交互回归。** 全部 14 项通过。

## 排查过程中的两个"假 bug"（都是测试方法问题，已定位）

1. **点分屏"丢了一行、文件变脏"**：驱动先松开 Ctrl 再发方向键，应用在消息处理
   时读 `GetKeyState`——Ctrl 已经抬起，于是 `Ctrl+Alt+X` 被当成 `Ctrl+X`（剪切）、
   方向键被当成普通方向键。改为**整个和弦期间按住修饰键**后分屏完全正常。
   GDI+ 后端在同样（错误的）驱动下表现出**完全一样**的现象，进一步证明与后端无关。
2. **Ctrl+End "没跳到文件末尾"**：同类的丢键/修饰键时序问题，单独复测后正常
   （Ln 1111）。

## 残留观察（未定性为缺陷）

- 两台后端在分屏状态下都能看到"窗格缩略滚动条"位于窗格右缘；D2D 截图里该
  缩略条比 GDI+ 略窄/略淡。可能是滚动条淡出动画的取样时机差异，未进一步追踪。
- 本次回归**未覆盖**：中文/emoji 输入与字体回退、多光标选词（Ctrl+D）、
  工程级查找（Ctrl+Shift+F）、会话恢复、长时间打字/滚动的稳定性
  （本次每场景运行数秒到数十秒）。

## 复现方式

```powershell
# 单场景
& .\tools\_reg.ps1 -Scenario split -File '_t.txt'
# 可用场景：smoke typing cursor jumpend wheel split splitprobe overlay build fonts where
# 钉住后端做 A/B
$env:FOCUSZ_BACKEND='gdip'; & .\tools\_reg.ps1 -Scenario split -File '_t.txt'
```
