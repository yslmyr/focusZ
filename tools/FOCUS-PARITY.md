# focusZ ↔ focus 功能对照报告

对照对象：`D:\code\awesome-editor\focus`（Jai 原版） vs `focusZ`（Zig 复刻）
方法：解析 focus 的 `config/default.focus-config`（`[[settings]]` 与 `[[keymap]]` 段）、
逐条比对 focusZ 的 `commands.zig` / `keymap.zig` 声明与分发，并对可疑设置**实机实测**
（改配置 → 启动 → 截图判定），而非仅靠 grep 关键词。

## 一、命令层：几乎完全覆盖

| 指标 | 数值 |
|---|---|
| focus 默认键位绑定的动作数 | 148 |
| focusZ 声明的命令数 | 206 |
| focus 动作中的**缺失**命令 | **0** |
| focusZ 命令中有分发分支的 | 206 / 206 |
| 真正的空实现 | 1（`show_troubleshooting_info`）|

也就是说 focus 键位表里的每一个动作，focusZ 都能识别并执行。**命令层不是差距所在。**

两个"名字在、语义不同"的项（非缺失，但值得修）：

- `toggle_pane_numbers` → 实现是切换**行号**（`a.window.show_line_numbers = !…`），
  与 focus 的"窗格编号"不是一回事。
- `indentation_detect_from_buffer_contents` 空实现，注释写明"移植版固定 4 空格缩进"；
  `indentation_use_defaults_for_buffer` 也是空实现。

## 二、设置层：**这是最大的差距**

focus 的 `[[settings]]` 有 **55 项**；focusZ 的解析器只认 **4 项**（`show_line_numbers`、
`draw_indent_guides`、`line_wrap_is_on_by_default`、`tab_size`）。**其余 51 项被静默忽略**。

实测抽样（改配置后启动截图）：

| 设置 | focusZ |
|---|---|
| `show_line_numbers` | **生效** |
| `line_wrap_is_on_by_default` | **生效** |
| `line_height_scale_percent` | **不生效**（设 200 后行高不变）|
| `status_bar_position` | **不生效**（设 top 后状态栏仍在底部）|
| `cursor_as_block` | 不生效（默认就是块光标，无法区分）|
| `highlight_line_with_cursor` | 不生效 |
| `draw_indent_guides` | 不生效（**解析了但没人用**）|
| `scrollbar_min_opacity` | 不生效 |
| `tab_size` | 生效（README 有端到端记录）|

未实现的 51 项按功能分类：

- **光标**：`cursor_as_block`、`cursor_blink_time_in_seconds`、`hide_mouse_when_typing`、
  `cursor_position_after_jump`
- **滚动/视口**：`smooth_scrolling`、`scroll_beyond_last_line`、`max_editor_width`、
  `center_viewport_on_cursor` 相关
- **滚动条**：`show_scrollbar_marks`、`scrollbar_width_scale`、`scrollbar_min_opacity`、
  `scrollbar_max_opacity`、`scrollbar_fade_in_sensitivity`、`scrollbar_fade_out_delay_seconds`
- **视觉**：`show_ruler_at_column`、`colored_titlebar`、`dark_titlebar`、
  `active_pane_border_width`、`inactive_pane_dim_overlay_opacity`、
  `comment_highlight_words1..4`、`color_preview_popup`
- **状态栏**：`status_bar_position`、`status_bar_show_line_col`、
  `status_bar_show_cursors_off_screen`、`status_bar_show_indentation`、
  `status_bar_show_selected_text_length`
- **编辑行为**：`strip_trailing_whitespace_on_save`、`auto_close_brackets`、
  `auto_surround_with_brackets_and_quotes`、`copy_whole_line_without_selection`、
  `detect_indentation`、`indent_using`、`line_endings`、`enable_temporary_editors`
- **高亮**：`highlight_selection_occurrences`、`highlight_line_with_cursor`、
  `highlight_matching_brackets`、`show_paste_effect`
- **构建面板**：`build_panel_stays_in_one_place`、`build_panel_line_wrap_always_on`、
  `build_panel_width_percent`、`build_panel_height_percent`、
  `save_all_file_backed_buffers_on_build`、`save_current_buffer_on_build`
- **窗口/项目**：`maximize_on_start`、`open_on_the_biggest_monitor`、
  `prefer_system_file_dialogs`、`load_most_recent_project_on_start`、
  `projects_sorting_order`、`closing_last_editor_in_pane_should_close_pane`、
  `closing_last_editor_should_exit_program`
- **搜索**：`search_is_case_sensitive_when_uppercase_present`、
  `persist_local_search_results`、`double_shift_to_search_in_workspace`、
  `can_cancel_go_to_line`

> 注：其中一部分其实由命令行/UI 承担（字号用 Ctrl+`+`、行号用 Alt+Shift+L），
> 所以缺的是"配置驱动"这条路径，而不是能力本身。但也有真缺的能力（标尺、
> 光标样式、滚动条不透明度、注释关键词高亮、临时编辑器）。

## 三、模块/功能级缺失（真没有）

| focus 能力 | focusZ | 说明 |
|---|---|---|
| **文件监听自动重载** | **无** | focus `file_watcher.jai` 用 `ReadDirectoryChangesW` 监听工程目录递归 + 单文件；focusZ 只有 1 秒轮询 mtime 打"modified on disk"标记，改完还得手动 `reload_from_disk` |
| **会话完整恢复** | 部分 | focus 逐 buffer 存路径/光标/滚动/布局/未保存内容；focusZ 的 `focused.session` 只有**文件路径列表 + active 索引 + project 根**，光标位置、滚动位置、窗格布局、未保存内容全丢 |
| **`[workspace]` 配置段** | 无 | 无法按项目声明"这些目录参与检索"；focusZ 的检索根另有一套 |
| **`[ignore]` / `[allow]` 通配** | 无 | 检索不尊重 ignore 列表 |
| **`[file associations]`** | 无 | 无法把 `*.hpp` 关联到 cpp 等 |
| **`[[style]]` 段（100+ 颜色键）** | 无 | focusZ 走独立主题文件；focus 配置里也能直接改色 |
| **`-project <path>` 与多目录命令行** | 无 | focusZ 只接受单个文件参数（另有 `--bench` / `--theme`）|
| **配置版本迁移** | 无 | focus `config_migrator.jai` 2217 行，升级时迁移旧配置；focusZ 遇到老配置会静默忽略未知键（也就是本报告第二节的现象）|
| **UI 字体可配**（`font_ui`/`font_ui_bold`/`font_ui_size`） | 无 | 只有代码字体 |
| **文件类型图标** | 无 | focus `files.jai` 按扩展名给图标 |
| **崩溃 messagebox** | 无 | focus `panic_messagebox`；focusZ 异常时窗口直接消失 |
| **最近项目列表持久化** | 部分 | 有 project 概念，但没有 focus 的 recent-projects 文件与排序设置 |

## 四、结论

**"功能是否全部实现"的答案是：命令层几乎全实现，设置层和模块层差距明显。**

- **命令/键位**：约 **100%** 覆盖（148/148 动作可执行）。
- **配置设置**：**4/55 ≈ 7%** 生效；51 项被静默忽略——这是最容易被误认为"实现了"的部分，
  因为配置文件写进去不报错。
- **模块能力**：缺文件监听、完整会话、workspace/ignore/file-associations 配置段、
  配置迁移、UI 字体、标尺、光标样式、临时编辑器等。

如果目标是"对照 focus 补齐"，建议优先级：

1. **设置解析补齐**（低成本、体感最直接）：先把 `[[settings]]` 的 51 项接进去，
   哪怕部分只是存进 App 并在渲染处使用；同时**对未识别的键给出提示**，
   避免"写了没用"这种静默失败。
2. **文件监听**（`ReadDirectoryChangesW`）：focusZ 现在靠轮询 + 手动重载，是日常使用里
   最明显的落差。
3. **会话完整化**：至少把光标与滚动位置存进去。
4. `[workspace]`/`[ignore]`/`[allow]`/`[file associations]` 四个配置段。
5. 标尺、光标样式、滚动条不透明度、注释关键词高亮等"视觉设置"。

未做逐条命令的端到端实测（206 条里抽样验证了打字/撤销/光标/滚动/分屏/查找替换/
构建/字号等十余项，见 `tools/REGRESSION-D2D.md`），因此上表"命令层全覆盖"是基于
**声明 + 分发分支存在 + 抽样实测**，不等于每一条都经过验证。
