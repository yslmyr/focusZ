// Hand-maintained command table (focus command set + focusZ additions).
// NOT generated: do not run tools/_gen_commands.py against this file — that
// one-shot port generator would overwrite the hand-written fuzzyScore
// ranking, replace_in_buffer and the tests below (see the warning header
// in tools/_gen_commands.py).
const std = @import("std");

pub const CommandId = enum {
    do_nothing,
    quit,
    open_another_editor_instance,
    open_project,
    switch_to_project,
    close_project,
    reload_workspace,
    choose_theme,
    edit_current_theme,
    choose_language,
    open_projects_directory,
    open_global_config,
    open_project_config,
    show_default_config,
    toggle_fullscreen,
    toggle_status_bar,
    toggle_build_panel,
    toggle_build_panel_focus,
    build_kill_running_command,
    build_clear_output,
    build_default,
    show_troubleshooting_info,
    show_commands,
    replace_in_buffer,
    search_in_buffer,
    search_in_buffer_dropdown_mode,
    search_in_project,
    find_next_match,
    go_to_line,
    open_file_by_name,
    navigate_to_file,
    navigate_to_file_from_root,
    switch_between_open_files,
    copy,
    cut,
    paste,
    undo,
    redo,
    select_word,
    select_all,
    swap_selections,
    toggle_expand,
    move_up,
    move_up_fast,
    move_up_one_page,
    move_down,
    move_down_fast,
    move_down_one_page,
    move_left,
    move_left_by_character_type,
    move_left_by_character_type_fast,
    move_left_through_word_throttled,
    move_left_through_word,
    move_right,
    move_right_by_character_type,
    move_right_by_character_type_fast,
    move_right_through_word_throttled,
    move_right_through_word,
    jump_to_line_start,
    jump_to_line_end,
    jump_to_file_start,
    jump_to_file_end,
    jump_to_matching_bracket,
    delete_left_char,
    delete_left_by_character_type,
    delete_left_by_character_type_fast,
    delete_left_through_word,
    delete_left_through_word_throttled,
    delete_right_char,
    delete_right_by_character_type,
    delete_right_by_character_type_fast,
    delete_right_through_word,
    delete_right_through_word_throttled,
    delete_to_start_of_line,
    delete_to_end_of_line,
    cut_to_start_of_line,
    cut_to_end_of_line,
    increase_font_size,
    decrease_font_size,
    reset_font_size_to_default,
    strip_trailing_whitespace,
    close_editor,
    close_other_editors_in_pane,
    close_all_editors,
    close_pane,
    close_left_pane,
    close_right_pane,
    close_top_pane,
    close_bottom_pane,
    close_other_panes,
    close_dialog,
    escape,
    go_to_next_build_error,
    go_to_next_build_error_in_side_pane,
    go_to_previous_build_error,
    go_to_previous_build_error_in_side_pane,
    focus_next_ui_element,
    focus_previous_ui_element,
    open_entry,
    open_entry_in_side_pane,
    switch_to_left_pane,
    switch_to_right_pane,
    switch_to_top_pane,
    switch_to_bottom_pane,
    switch_to_side_pane,
    switch_to_pane_1,
    switch_to_pane_2,
    switch_to_pane_3,
    switch_to_pane_4,
    switch_to_pane_5,
    switch_to_pane_6,
    switch_to_pane_7,
    switch_to_pane_8,
    switch_to_pane_9,
    switch_to_pane_10,
    select_word_or_create_another_cursor,
    revert_select_word_or_create_another_cursor,
    move_selection_to_next_word,
    select_all_occurrences,
    create_cursor_above,
    create_cursor_below,
    create_cursors_around,
    align_cursors,
    change_case_to_upper,
    change_case_to_lower,
    change_case_to_caps,
    change_case_cycle,
    add_cursors_to_line_ends,
    add_cursors_to_line_starts,
    duplicate_lines,
    delete_line_and_go_up,
    delete_line,
    move_selected_lines_up,
    move_selected_lines_down,
    join_lines,
    join_lines_no_spaces_in_between,
    sort_lines,
    indent_or_go_to_next_tabstop,
    unindent,
    indent,
    autoindent_region,
    save,
    save_as,
    save_all,
    open_file_directory,
    move_current_file,
    delete_current_file,
    toggle_comment,
    toggle_block_comment,
    select_line,
    scroll_viewport_up,
    scroll_viewport_up_fast,
    scroll_viewport_down,
    scroll_viewport_down_fast,
    scroll_viewport_left,
    scroll_viewport_right,
    move_up_to_empty_line,
    move_down_to_empty_line,
    center_viewport_on_cursor,
    move_cursor_to_viewport_center,
    remove_additional_cursors,
    break_line,
    new_line_below_without_breaking,
    new_line_above_without_breaking,
    create_new_file,
    create_new_file_in_side_pane,
    cursor_go_back,
    cursor_go_forward,
    go_to_previous_buffer,
    go_to_next_buffer,
    toggle_line_wrap,
    toggle_line_numbers,
    toggle_pane_numbers,
    toggle_indent_guides,
    copy_current_line_info,
    copy_current_file_path,
    indentation_detect_from_buffer_contents,
    indentation_use_defaults_for_buffer,
    indentation_convert_to_tabs_for_buffer,
    indentation_convert_to_spaces_for_buffer,
    reload_from_disk,
    convert_buffer_to_crlf,
    convert_buffer_to_lf,
    split_left,
    split_right,
    split_top,
    split_bottom,
    duplicate_editor,
    duplicate_editor_left,
    duplicate_editor_right,
    duplicate_editor_top,
    duplicate_editor_bottom,
    move_editor_left,
    move_editor_right,
    move_editor_top,
    move_editor_bottom,
    reopen_closed_editor,
    keep_editor,
    rotate_panes_clockwise,
    rotate_panes_counterclockwise,
    center_pane_splitter,
    center_all_pane_splitters,

    open_entry_in_explorer,
    open_directory,
    pop_directory,
    toggle_case_sensitive,
    toggle_whole_word,
    toggle_regex_search,
};

pub const Command = struct { id: CommandId, name: []const u8, hotkey: []const u8 };

pub const all_commands = [_]Command{
    .{ .id = .do_nothing, .name = "do_nothing", .hotkey = "" },
    .{ .id = .quit, .name = "quit", .hotkey = "Alt+F4" },
    .{ .id = .open_another_editor_instance, .name = "open_another_editor_instance", .hotkey = "Ctrl+Shift+Alt+N" },
    .{ .id = .open_project, .name = "open_project", .hotkey = "" },
    .{ .id = .switch_to_project, .name = "switch_to_project", .hotkey = "Ctrl+Alt+P" },
    .{ .id = .close_project, .name = "close_project", .hotkey = "" },
    .{ .id = .reload_workspace, .name = "reload_workspace", .hotkey = "" },
    .{ .id = .choose_theme, .name = "choose_theme", .hotkey = "" },
    .{ .id = .edit_current_theme, .name = "edit_current_theme", .hotkey = "" },
    .{ .id = .choose_language, .name = "choose_language", .hotkey = "" },
    .{ .id = .open_projects_directory, .name = "open_projects_directory", .hotkey = "" },
    .{ .id = .open_global_config, .name = "open_global_config", .hotkey = "" },
    .{ .id = .open_project_config, .name = "open_project_config", .hotkey = "" },
    .{ .id = .show_default_config, .name = "show_default_config", .hotkey = "" },
    .{ .id = .toggle_fullscreen, .name = "toggle_fullscreen", .hotkey = "F11" },
    .{ .id = .toggle_status_bar, .name = "toggle_status_bar", .hotkey = "" },
    .{ .id = .toggle_build_panel, .name = "toggle_build_panel", .hotkey = "Ctrl+B" },
    .{ .id = .toggle_build_panel_focus, .name = "toggle_build_panel_focus", .hotkey = "" },
    .{ .id = .build_kill_running_command, .name = "build_kill_running_command", .hotkey = "" },
    .{ .id = .build_clear_output, .name = "build_clear_output", .hotkey = "" },
    .{ .id = .build_default, .name = "build_default", .hotkey = "F5" },
    .{ .id = .show_troubleshooting_info, .name = "show_troubleshooting_info", .hotkey = "" },
    .{ .id = .show_commands, .name = "show_commands", .hotkey = "Alt+X" },
    .{ .id = .replace_in_buffer, .name = "replace_in_buffer", .hotkey = "Ctrl+H" },
    .{ .id = .search_in_buffer, .name = "search_in_buffer", .hotkey = "Ctrl+F" },
    .{ .id = .search_in_buffer_dropdown_mode, .name = "search_in_buffer_dropdown_mode", .hotkey = "Alt+F" },
    .{ .id = .search_in_project, .name = "search_in_project", .hotkey = "Ctrl+Shift+F" },
    .{ .id = .find_next_match, .name = "find_next_match", .hotkey = "F3" },
    .{ .id = .go_to_line, .name = "go_to_line", .hotkey = "Ctrl+G" },
    .{ .id = .open_file_by_name, .name = "open_file_by_name", .hotkey = "Ctrl+P" },
    .{ .id = .navigate_to_file, .name = "navigate_to_file", .hotkey = "Ctrl+O" },
    .{ .id = .navigate_to_file_from_root, .name = "navigate_to_file_from_root", .hotkey = "Ctrl+Shift+O" },
    .{ .id = .switch_between_open_files, .name = "switch_between_open_files", .hotkey = "Ctrl+Tab" },
    .{ .id = .copy, .name = "copy", .hotkey = "Ctrl+C" },
    .{ .id = .cut, .name = "cut", .hotkey = "Ctrl+X" },
    .{ .id = .paste, .name = "paste", .hotkey = "Ctrl+V" },
    .{ .id = .undo, .name = "undo", .hotkey = "Ctrl+Z" },
    .{ .id = .redo, .name = "redo", .hotkey = "Ctrl+Shift+Z" },
    .{ .id = .select_word, .name = "select_word", .hotkey = "Ctrl+D" },
    .{ .id = .select_all, .name = "select_all", .hotkey = "Ctrl+A" },
    .{ .id = .swap_selections, .name = "swap_selections", .hotkey = "" },
    .{ .id = .toggle_expand, .name = "toggle_expand", .hotkey = "Ctrl+Shift+L" },
    .{ .id = .move_up, .name = "move_up", .hotkey = "Shift+Enter" },
    .{ .id = .move_up_fast, .name = "move_up_fast", .hotkey = "{Shift}+Ctrl+Up" },
    .{ .id = .move_up_one_page, .name = "move_up_one_page", .hotkey = "{Shift}+PgUp" },
    .{ .id = .move_down, .name = "move_down", .hotkey = "{Shift}+Down" },
    .{ .id = .move_down_fast, .name = "move_down_fast", .hotkey = "{Shift}+Ctrl+Down" },
    .{ .id = .move_down_one_page, .name = "move_down_one_page", .hotkey = "{Shift}+PgDn" },
    .{ .id = .move_left, .name = "move_left", .hotkey = "{Shift}+Left" },
    .{ .id = .move_left_by_character_type, .name = "move_left_by_character_type", .hotkey = "{Shift}+Alt+Left" },
    .{ .id = .move_left_by_character_type_fast, .name = "move_left_by_character_type_fast", .hotkey = "" },
    .{ .id = .move_left_through_word_throttled, .name = "move_left_through_word_throttled", .hotkey = "{Shift}+Ctrl+Left" },
    .{ .id = .move_left_through_word, .name = "move_left_through_word", .hotkey = "{Shift}+Meta+Left" },
    .{ .id = .move_right, .name = "move_right", .hotkey = "{Shift}+Right" },
    .{ .id = .move_right_by_character_type, .name = "move_right_by_character_type", .hotkey = "{Shift}+Alt+Right" },
    .{ .id = .move_right_by_character_type_fast, .name = "move_right_by_character_type_fast", .hotkey = "" },
    .{ .id = .move_right_through_word_throttled, .name = "move_right_through_word_throttled", .hotkey = "{Shift}+Ctrl+Right" },
    .{ .id = .move_right_through_word, .name = "move_right_through_word", .hotkey = "{Shift}+Meta+Right" },
    .{ .id = .jump_to_line_start, .name = "jump_to_line_start", .hotkey = "{Shift}+Home" },
    .{ .id = .jump_to_line_end, .name = "jump_to_line_end", .hotkey = "{Shift}+End" },
    .{ .id = .jump_to_file_start, .name = "jump_to_file_start", .hotkey = "{Shift}+Ctrl+Home" },
    .{ .id = .jump_to_file_end, .name = "jump_to_file_end", .hotkey = "{Shift}+Ctrl+End" },
    .{ .id = .jump_to_matching_bracket, .name = "jump_to_matching_bracket", .hotkey = "{Shift}+Ctrl+M" },
    .{ .id = .delete_left_char, .name = "delete_left_char", .hotkey = "{Shift}+Bksp" },
    .{ .id = .delete_left_by_character_type, .name = "delete_left_by_character_type", .hotkey = "{Shift}+Alt+Bksp" },
    .{ .id = .delete_left_by_character_type_fast, .name = "delete_left_by_character_type_fast", .hotkey = "Ctrl+Bksp" },
    .{ .id = .delete_left_through_word, .name = "delete_left_through_word", .hotkey = "{Shift}+Meta+Bksp" },
    .{ .id = .delete_left_through_word_throttled, .name = "delete_left_through_word_throttled", .hotkey = "" },
    .{ .id = .delete_right_char, .name = "delete_right_char", .hotkey = "{Shift}+Del" },
    .{ .id = .delete_right_by_character_type, .name = "delete_right_by_character_type", .hotkey = "{Shift}+Alt+Del" },
    .{ .id = .delete_right_by_character_type_fast, .name = "delete_right_by_character_type_fast", .hotkey = "Ctrl+Del" },
    .{ .id = .delete_right_through_word, .name = "delete_right_through_word", .hotkey = "{Shift}+Meta+Del" },
    .{ .id = .delete_right_through_word_throttled, .name = "delete_right_through_word_throttled", .hotkey = "" },
    .{ .id = .delete_to_start_of_line, .name = "delete_to_start_of_line", .hotkey = "Ctrl+Shift+Bksp" },
    .{ .id = .delete_to_end_of_line, .name = "delete_to_end_of_line", .hotkey = "Ctrl+Shift+Del" },
    .{ .id = .cut_to_start_of_line, .name = "cut_to_start_of_line", .hotkey = "" },
    .{ .id = .cut_to_end_of_line, .name = "cut_to_end_of_line", .hotkey = "Ctrl+K" },
    .{ .id = .increase_font_size, .name = "increase_font_size", .hotkey = "Ctrl+Plus" },
    .{ .id = .decrease_font_size, .name = "decrease_font_size", .hotkey = "Ctrl+Minus" },
    .{ .id = .reset_font_size_to_default, .name = "reset_font_size_to_default", .hotkey = "Ctrl+0" },
    .{ .id = .strip_trailing_whitespace, .name = "strip_trailing_whitespace", .hotkey = "" },
    .{ .id = .close_editor, .name = "close_editor", .hotkey = "Ctrl+W" },
    .{ .id = .close_other_editors_in_pane, .name = "close_other_editors_in_pane", .hotkey = "" },
    .{ .id = .close_all_editors, .name = "close_all_editors", .hotkey = "" },
    .{ .id = .close_pane, .name = "close_pane", .hotkey = "Ctrl+Shift+W" },
    .{ .id = .close_left_pane, .name = "close_left_pane", .hotkey = "" },
    .{ .id = .close_right_pane, .name = "close_right_pane", .hotkey = "" },
    .{ .id = .close_top_pane, .name = "close_top_pane", .hotkey = "" },
    .{ .id = .close_bottom_pane, .name = "close_bottom_pane", .hotkey = "" },
    .{ .id = .close_other_panes, .name = "close_other_panes", .hotkey = "Ctrl+Shift+Alt+W" },
    .{ .id = .close_dialog, .name = "close_dialog", .hotkey = "" },
    .{ .id = .escape, .name = "escape", .hotkey = "Esc" },
    .{ .id = .go_to_next_build_error, .name = "go_to_next_build_error", .hotkey = "F8" },
    .{ .id = .go_to_next_build_error_in_side_pane, .name = "go_to_next_build_error_in_side_pane", .hotkey = "Ctrl+F8" },
    .{ .id = .go_to_previous_build_error, .name = "go_to_previous_build_error", .hotkey = "Shift+F8" },
    .{ .id = .go_to_previous_build_error_in_side_pane, .name = "go_to_previous_build_error_in_side_pane", .hotkey = "Shift+Ctrl+F8" },
    .{ .id = .focus_next_ui_element, .name = "focus_next_ui_element", .hotkey = "Tab" },
    .{ .id = .focus_previous_ui_element, .name = "focus_previous_ui_element", .hotkey = "Shift+Tab" },
    .{ .id = .open_entry, .name = "open_entry", .hotkey = "Enter" },
    .{ .id = .open_entry_in_side_pane, .name = "open_entry_in_side_pane", .hotkey = "Ctrl+Enter" },
    .{ .id = .switch_to_left_pane, .name = "switch_to_left_pane", .hotkey = "Ctrl+Alt+Shift+Left" },
    .{ .id = .switch_to_right_pane, .name = "switch_to_right_pane", .hotkey = "Ctrl+Alt+Shift+Right" },
    .{ .id = .switch_to_top_pane, .name = "switch_to_top_pane", .hotkey = "Ctrl+Alt+Shift+Up" },
    .{ .id = .switch_to_bottom_pane, .name = "switch_to_bottom_pane", .hotkey = "Ctrl+Alt+Shift+Down" },
    .{ .id = .switch_to_side_pane, .name = "switch_to_side_pane", .hotkey = "Ctrl+," },
    .{ .id = .switch_to_pane_1, .name = "switch_to_pane_1", .hotkey = "Ctrl+1" },
    .{ .id = .switch_to_pane_2, .name = "switch_to_pane_2", .hotkey = "Ctrl+2" },
    .{ .id = .switch_to_pane_3, .name = "switch_to_pane_3", .hotkey = "Ctrl+3" },
    .{ .id = .switch_to_pane_4, .name = "switch_to_pane_4", .hotkey = "Ctrl+4" },
    .{ .id = .switch_to_pane_5, .name = "switch_to_pane_5", .hotkey = "Ctrl+5" },
    .{ .id = .switch_to_pane_6, .name = "switch_to_pane_6", .hotkey = "Ctrl+6" },
    .{ .id = .switch_to_pane_7, .name = "switch_to_pane_7", .hotkey = "Ctrl+7" },
    .{ .id = .switch_to_pane_8, .name = "switch_to_pane_8", .hotkey = "Ctrl+8" },
    .{ .id = .switch_to_pane_9, .name = "switch_to_pane_9", .hotkey = "Ctrl+9" },
    .{ .id = .switch_to_pane_10, .name = "switch_to_pane_10", .hotkey = "" },
    .{ .id = .select_word_or_create_another_cursor, .name = "select_word_or_create_another_cursor", .hotkey = "Ctrl+D" },
    .{ .id = .revert_select_word_or_create_another_cursor, .name = "revert_select_word_or_create_another_cursor", .hotkey = "Ctrl+R" },
    .{ .id = .move_selection_to_next_word, .name = "move_selection_to_next_word", .hotkey = "Ctrl+Y" },
    .{ .id = .select_all_occurrences, .name = "select_all_occurrences", .hotkey = "Ctrl+Shift+A" },
    .{ .id = .create_cursor_above, .name = "create_cursor_above", .hotkey = "Alt+Shift+Up" },
    .{ .id = .create_cursor_below, .name = "create_cursor_below", .hotkey = "Alt+Shift+Down" },
    .{ .id = .create_cursors_around, .name = "create_cursors_around", .hotkey = "" },
    .{ .id = .align_cursors, .name = "align_cursors", .hotkey = "Alt+A" },
    .{ .id = .change_case_to_upper, .name = "change_case_to_upper", .hotkey = "" },
    .{ .id = .change_case_to_lower, .name = "change_case_to_lower", .hotkey = "" },
    .{ .id = .change_case_to_caps, .name = "change_case_to_caps", .hotkey = "" },
    .{ .id = .change_case_cycle, .name = "change_case_cycle", .hotkey = "Ctrl+U" },
    .{ .id = .add_cursors_to_line_ends, .name = "add_cursors_to_line_ends", .hotkey = "Alt+Shift+I" },
    .{ .id = .add_cursors_to_line_starts, .name = "add_cursors_to_line_starts", .hotkey = "Alt+Shift+Ctrl+I" },
    .{ .id = .duplicate_lines, .name = "duplicate_lines", .hotkey = "Ctrl+Shift+D" },
    .{ .id = .delete_line_and_go_up, .name = "delete_line_and_go_up", .hotkey = "" },
    .{ .id = .delete_line, .name = "delete_line", .hotkey = "" },
    .{ .id = .move_selected_lines_up, .name = "move_selected_lines_up", .hotkey = "Alt+Up" },
    .{ .id = .move_selected_lines_down, .name = "move_selected_lines_down", .hotkey = "Alt+Down" },
    .{ .id = .join_lines, .name = "join_lines", .hotkey = "Ctrl+J" },
    .{ .id = .join_lines_no_spaces_in_between, .name = "join_lines_no_spaces_in_between", .hotkey = "Ctrl+Shift+J" },
    .{ .id = .sort_lines, .name = "sort_lines", .hotkey = "" },
    .{ .id = .indent_or_go_to_next_tabstop, .name = "indent_or_go_to_next_tabstop", .hotkey = "Tab" },
    .{ .id = .unindent, .name = "unindent", .hotkey = "Shift+Tab" },
    .{ .id = .indent, .name = "indent", .hotkey = "Ctrl+]" },
    .{ .id = .autoindent_region, .name = "autoindent_region", .hotkey = "" },
    .{ .id = .save, .name = "save", .hotkey = "Ctrl+S" },
    .{ .id = .save_as, .name = "save_as", .hotkey = "Ctrl+Shift+S" },
    .{ .id = .save_all, .name = "save_all", .hotkey = "" },
    .{ .id = .open_file_directory, .name = "open_file_directory", .hotkey = "" },
    .{ .id = .move_current_file, .name = "move_current_file", .hotkey = "" },
    .{ .id = .delete_current_file, .name = "delete_current_file", .hotkey = "" },
    .{ .id = .toggle_comment, .name = "toggle_comment", .hotkey = "Ctrl+/" },
    .{ .id = .toggle_block_comment, .name = "toggle_block_comment", .hotkey = "" },
    .{ .id = .select_line, .name = "select_line", .hotkey = "Ctrl+L" },
    .{ .id = .scroll_viewport_up, .name = "scroll_viewport_up", .hotkey = "Alt+K" },
    .{ .id = .scroll_viewport_up_fast, .name = "scroll_viewport_up_fast", .hotkey = "Alt+E" },
    .{ .id = .scroll_viewport_down, .name = "scroll_viewport_down", .hotkey = "Alt+J" },
    .{ .id = .scroll_viewport_down_fast, .name = "scroll_viewport_down_fast", .hotkey = "Alt+D" },
    .{ .id = .scroll_viewport_left, .name = "scroll_viewport_left", .hotkey = "Alt+H" },
    .{ .id = .scroll_viewport_right, .name = "scroll_viewport_right", .hotkey = "Alt+L" },
    .{ .id = .move_up_to_empty_line, .name = "move_up_to_empty_line", .hotkey = "{Shift}+Ctrl+Up" },
    .{ .id = .move_down_to_empty_line, .name = "move_down_to_empty_line", .hotkey = "{Shift}+Ctrl+Down" },
    .{ .id = .center_viewport_on_cursor, .name = "center_viewport_on_cursor", .hotkey = "" },
    .{ .id = .move_cursor_to_viewport_center, .name = "move_cursor_to_viewport_center", .hotkey = "Alt+V" },
    .{ .id = .remove_additional_cursors, .name = "remove_additional_cursors", .hotkey = "" },
    .{ .id = .break_line, .name = "break_line", .hotkey = "Enter" },
    .{ .id = .new_line_below_without_breaking, .name = "new_line_below_without_breaking", .hotkey = "Ctrl+Enter" },
    .{ .id = .new_line_above_without_breaking, .name = "new_line_above_without_breaking", .hotkey = "Ctrl+Shift+Enter" },
    .{ .id = .create_new_file, .name = "create_new_file", .hotkey = "Ctrl+N" },
    .{ .id = .create_new_file_in_side_pane, .name = "create_new_file_in_side_pane", .hotkey = "Ctrl+Shift+N" },
    .{ .id = .cursor_go_back, .name = "cursor_go_back", .hotkey = "Alt+Minus" },
    .{ .id = .cursor_go_forward, .name = "cursor_go_forward", .hotkey = "Alt+Plus" },
    .{ .id = .go_to_previous_buffer, .name = "go_to_previous_buffer", .hotkey = "Ctrl+PgUp" },
    .{ .id = .go_to_next_buffer, .name = "go_to_next_buffer", .hotkey = "Ctrl+PgDn" },
    .{ .id = .toggle_line_wrap, .name = "toggle_line_wrap", .hotkey = "Alt+Z" },
    .{ .id = .toggle_line_numbers, .name = "toggle_line_numbers", .hotkey = "Alt+Shift+L" },
    .{ .id = .toggle_pane_numbers, .name = "toggle_pane_numbers", .hotkey = "" },
    .{ .id = .toggle_indent_guides, .name = "toggle_indent_guides", .hotkey = "" },
    .{ .id = .copy_current_line_info, .name = "copy_current_line_info", .hotkey = "" },
    .{ .id = .copy_current_file_path, .name = "copy_current_file_path", .hotkey = "" },
    .{ .id = .indentation_detect_from_buffer_contents, .name = "indentation_detect_from_buffer_contents", .hotkey = "" },
    .{ .id = .indentation_use_defaults_for_buffer, .name = "indentation_use_defaults_for_buffer", .hotkey = "" },
    .{ .id = .indentation_convert_to_tabs_for_buffer, .name = "indentation_convert_to_tabs_for_buffer", .hotkey = "" },
    .{ .id = .indentation_convert_to_spaces_for_buffer, .name = "indentation_convert_to_spaces_for_buffer", .hotkey = "" },
    .{ .id = .reload_from_disk, .name = "reload_from_disk", .hotkey = "" },
    .{ .id = .convert_buffer_to_crlf, .name = "convert_buffer_to_crlf", .hotkey = "" },
    .{ .id = .convert_buffer_to_lf, .name = "convert_buffer_to_lf", .hotkey = "" },
    .{ .id = .split_left, .name = "split_left", .hotkey = "" },
    .{ .id = .split_right, .name = "split_right", .hotkey = "" },
    .{ .id = .split_top, .name = "split_top", .hotkey = "" },
    .{ .id = .split_bottom, .name = "split_bottom", .hotkey = "" },
    .{ .id = .duplicate_editor, .name = "duplicate_editor", .hotkey = "Ctrl+Shift+," },
    .{ .id = .duplicate_editor_left, .name = "duplicate_editor_left", .hotkey = "" },
    .{ .id = .duplicate_editor_right, .name = "duplicate_editor_right", .hotkey = "" },
    .{ .id = .duplicate_editor_top, .name = "duplicate_editor_top", .hotkey = "" },
    .{ .id = .duplicate_editor_bottom, .name = "duplicate_editor_bottom", .hotkey = "" },
    .{ .id = .move_editor_left, .name = "move_editor_left", .hotkey = "" },
    .{ .id = .move_editor_right, .name = "move_editor_right", .hotkey = "" },
    .{ .id = .move_editor_top, .name = "move_editor_top", .hotkey = "" },
    .{ .id = .move_editor_bottom, .name = "move_editor_bottom", .hotkey = "" },
    .{ .id = .reopen_closed_editor, .name = "reopen_closed_editor", .hotkey = "Ctrl+Shift+T" },
    .{ .id = .keep_editor, .name = "keep_editor", .hotkey = "" },
    .{ .id = .rotate_panes_clockwise, .name = "rotate_panes_clockwise", .hotkey = "" },
    .{ .id = .rotate_panes_counterclockwise, .name = "rotate_panes_counterclockwise", .hotkey = "" },
    .{ .id = .center_pane_splitter, .name = "center_pane_splitter", .hotkey = "" },
    .{ .id = .center_all_pane_splitters, .name = "center_all_pane_splitters", .hotkey = "" },
    .{ .id = .open_entry_in_explorer, .name = "open_entry_in_explorer", .hotkey = "Shift+Enter" },
    .{ .id = .open_directory, .name = "open_directory", .hotkey = "Tab" },
    .{ .id = .pop_directory, .name = "pop_directory", .hotkey = "Bksp" },
    .{ .id = .toggle_case_sensitive, .name = "toggle_case_sensitive", .hotkey = "Alt+C" },
    .{ .id = .toggle_whole_word, .name = "toggle_whole_word", .hotkey = "Alt+W" },
    .{ .id = .toggle_regex_search, .name = "toggle_regex_search", .hotkey = "Alt+R" },
};

/// focus fuzzy_match (utils/utils.jai): the query is split on spaces into
/// chunks; any chunk matching as a case-insensitive substring accepts, and
/// otherwise chunks may match as character subsequences. fuzzyScore also
/// replicates focus's ranking so the BEST match floats to the top of the
/// palette: full-string substring > chunk substrings (earlier = better) >
/// char subsequences. 0 means no match.
pub fn fuzzyMatch(pattern: []const u8, text: []const u8) bool {
    return fuzzyScore(pattern, text) > 0;
}

const max_chars: i32 = 400;

pub fn fuzzyScore(pattern: []const u8, text: []const u8) i32 {
    if (pattern.len == 0) return 1;
    if (indexOfNoCase(text, pattern)) |index| {
        // full-string substring: highest rank, earlier = better
        const s: i64 = @as(i64, 400 + @as(i32, @intCast(pattern.len))) *
            (@as(i64, max_chars) - @as(i64, @intCast(index)));
        return @intCast(s);
    }

    var score: i64 = 0;
    var it = std.mem.tokenizeScalar(u8, pattern, ' ');
    while (it.next()) |chunk| {
        if (indexOfNoCase(text, chunk)) |index| {
            const cs: i64 = @as(i64, 200 + @as(i32, @intCast(chunk.len))) *
                (@as(i64, max_chars) - @as(i64, @intCast(index))) -
                @as(i64, @intCast(text.len));
            if (cs >= 0) score += cs; // focus: late matches on long strings can go negative and are dropped
        }
    }
    if (score > 0) return @intCast(score);

    it = std.mem.tokenizeScalar(u8, pattern, ' ');
    while (it.next()) |chunk| {
        var pos: usize = 0;
        var chunk_score: i64 = 0;
        var ok = true;
        for (chunk) |ch| {
            const idx = indexOfCharFrom(text, ch, pos) orelse {
                ok = false;
                break;
            };
            chunk_score += 10 * (@as(i64, max_chars) - @as(i64, @intCast(idx)));
            pos = idx + 1;
        }
        if (ok and chunk_score >= 0) score += chunk_score;
    }
    return @intCast(@max(score, 0));
}

fn indexOfCharFrom(haystack: []const u8, needle: u8, from: usize) ?usize {
    const n = std.ascii.toLower(needle);
    var i = from;
    while (i < haystack.len) : (i += 1) {
        if (std.ascii.toLower(haystack[i]) == n) return i;
    }
    return null;
}

fn indexOfNoCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len and std.ascii.toLower(haystack[i + j]) == std.ascii.toLower(needle[j])) j += 1;
        if (j == needle.len) return i;
    }
    return null;
}

test "fuzzy match" {
    try std.testing.expect(fuzzyMatch("svf", "save_file"));
    try std.testing.expect(fuzzyMatch("", "anything"));
    try std.testing.expect(!fuzzyMatch("xyz", "save_file"));
    // focus chunk semantics: spaces bridge underscores
    try std.testing.expect(fuzzyMatch("toggle indent guides", "toggle_indent_guides"));
    try std.testing.expect(fuzzyMatch("toggle indent", "toggle_indent_guides"));
    try std.testing.expect(fuzzyMatch("t i g", "toggle_indent_guides"));
    // full-string substring wins immediately (nocase)
    try std.testing.expect(fuzzyMatch("GUIDES", "toggle_indent_guides"));
    // ranking: the command whose name the whole query describes outscores a
    // command that only matches the first chunk
    try std.testing.expect(fuzzyScore("toggle line numbers", "toggle_line_numbers") >
        fuzzyScore("toggle line numbers", "toggle_line_wrap"));
    // no match scores zero
    try std.testing.expectEqual(@as(i32, 0), fuzzyScore("zzz", "save_file"));
}
