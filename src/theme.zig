// focus .focus-theme parser (config/themes/*.focus-theme)
// Format: "[25]" version header, "[colors]" section, "key: RRGGBBAA" lines.
// NOTE: focus stores RGBA byte order; GDI+ wants ARGB, so we swap.
const std = @import("std");

pub const Theme = struct {
    background: u32 = 0xFF0D0D0D,
    gutter_bg: u32 = 0xFF1A1A1A,
    line_no: u32 = 0xFF7A7A7A,
    text: u32 = 0xFFE4E4E4,
    keyword: u32 = 0xFF81A1C1, // nord-ish default
    comment: u32 = 0xFF87919D,
    string: u32 = 0xFFA3BE8C,
    number: u32 = 0xFFD699B5,
    // focus Token_Type -> code_* keys. Defaults are focus's own
    // config/default.focus-config values (the five above predate this and are
    // kept for the built-in dark theme).
    type: u32 = 0xFF82AAA3, // code_type
    value: u32 = 0xFFD699B5, // code_value (null/true/false, ALL_CAPS constants)
    modifier: u32 = 0xFFE67D74, // code_modifier
    attribute: u32 = 0xFFE67D74, // code_attribute (@builtin, #directive)
    function: u32 = 0xFFD0C5A9, // code_function
    punctuation: u32 = 0xFFBFC9DB, // code_punctuation
    operation: u32 = 0xFFE0AD82, // code_operation
    char_literal: u32 = 0xFFD4BC7D, // code_char_literal
    identifier: u32 = 0xFFBFC9DB, // code_identifier (plain words)
    multiline_comment: u32 = 0xFF87919D, // code_multiline_comment
    cursor: u32 = 0xFFFFD700,
    selection: u32 = 0x553399FF,
    current_line: u32 = 0xFF141414,
    search: u32 = 0x66B48EAD,
    overlay_bg: u32 = 0xFF1E1E1E,
    // Self-drawn confirm dialog (focus draw.jai draw_generic_confirm_dialog):
    // box + header strip borrow the editor's grey ladder; the button tones are
    // focus's defaults verbatim (config/default.focus-config, RRGGBBAA ->
    // AARRGGBB): ui_warning F8AD34FF, ui_error 772222FF, ui_neutral 4C4C4CFF,
    // ui_default (button text) BFC9DBFF.
    dialog_bg: u32 = 0xFF242424,
    dialog_header: u32 = 0xFF2E2E2E,
    // One layer of the dialog's soft shadow: focus's shadow_dark 0E161C7F
    // approximated with 8 stacked layers, each ~12% alpha (1-(1-0.122)^8
    // = 0.64 accumulated at the box edge - a bit denser than focus's 50%
    // because the port's grey editor swallows contrast).
    dialog_shadow: u32 = 0x1F_0E_16_1C,
    // Crisp 1px contour around the dialog box (ui_neutral at 25%): the soft
    // shadow alone gets swallowed on the grey editor.
    dialog_border: u32 = 0x40_4C_4C_4C,
    ui_default: u32 = 0xFFBFC9DB,
    ui_warning: u32 = 0xFFF8AD34,
    ui_error: u32 = 0xFF772222,
    ui_neutral: u32 = 0xFF4C4C4C,
    window_border: u32 = 0x50_88_88_88, // translucent edge line for the borderless window
    // focus default (config/default.focus-config): FCEDFC26 (RRGGBBAA)
    // -> ARGB 0x26FCEDFC.
    indent_guide: u32 = 0x26_FC_ED_FC,
    // focus defaults (config/default.focus-config): scrollbar 33CCCC19,
    // scrollbar_hover 33CCCC4C, scrollbar_background 10191F4C.
    // Those are RRGGBBAA; stored here as GDI+ ARGB (AARRGGBB):
    // 33CCCC19 -> 0x1933CCCC (teal, 10% alpha), 33CCCC4C -> 0x4C33CCCC,
    // 10191F4C -> 0x4C10191F.
    scrollbar: u32 = 0x19_33_CC_CC, // thumb
    scrollbar_hover: u32 = 0x4C_33_CC_CC, // thumb while hovered/dragging
    scrollbar_track: u32 = 0x4C_10_19_1F, // rounded track behind the thumb

    /// Default dark theme (matches the previous hard-coded colors).
    pub fn default() Theme {
        return .{};
    }
};

/// Parse one hex RGBA color ("2E3440FF") into ARGB. Returns null on malformed input.
pub fn parseRgba(s: []const u8) ?u32 {
    var s2 = std.mem.trim(u8, s, " \t\r");
    if (s2.len == 0) s2 = "000000FF";
    if (s2.len != 8) return null;
    var v: u32 = 0;
    for (s2) |ch| {
        const d: u32 = switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => return null,
        };
        v = v * 16 + d;
    }
    const r = (v >> 24) & 0xFF;
    const g = (v >> 16) & 0xFF;
    const b = (v >> 8) & 0xFF;
    const a = v & 0xFF;
    return (a << 24) | (r << 16) | (g << 8) | b;
}

/// Parse a .focus-theme file into a Theme (missing keys keep defaults).
pub fn parse(content: []const u8) ?Theme {
    var theme = Theme.default();
    var in_colors = false;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_colors = std.mem.eql(u8, line, "[colors]");
            continue;
        }
        if (!in_colors) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        const argb = parseRgba(val) orelse continue;
        applyKey(&theme, key, argb);
    }
    return theme;
}

fn applyKey(theme: *Theme, key: []const u8, argb: u32) void {
    if (std.mem.eql(u8, key, "background0")) {
        theme.background = argb;
    } else if (std.mem.eql(u8, key, "background2")) {
        theme.gutter_bg = argb;
    } else if (std.mem.eql(u8, key, "ui_dim")) {
        theme.line_no = argb;
    } else if (std.mem.eql(u8, key, "code_default")) {
        theme.text = argb;
    } else if (std.mem.eql(u8, key, "code_keyword")) {
        theme.keyword = argb;
    } else if (std.mem.eql(u8, key, "code_comment")) {
        theme.comment = argb;
    } else if (std.mem.eql(u8, key, "code_string_literal")) {
        theme.string = argb;
    } else if (std.mem.eql(u8, key, "code_number")) {
        theme.number = argb;
    } else if (std.mem.eql(u8, key, "code_type")) {
        theme.type = argb;
    } else if (std.mem.eql(u8, key, "code_value")) {
        theme.value = argb;
    } else if (std.mem.eql(u8, key, "code_modifier")) {
        theme.modifier = argb;
    } else if (std.mem.eql(u8, key, "code_attribute")) {
        theme.attribute = argb;
    } else if (std.mem.eql(u8, key, "code_function")) {
        theme.function = argb;
    } else if (std.mem.eql(u8, key, "code_punctuation")) {
        theme.punctuation = argb;
    } else if (std.mem.eql(u8, key, "code_operation")) {
        theme.operation = argb;
    } else if (std.mem.eql(u8, key, "code_char_literal")) {
        theme.char_literal = argb;
    } else if (std.mem.eql(u8, key, "code_identifier")) {
        theme.identifier = argb;
    } else if (std.mem.eql(u8, key, "code_multiline_comment")) {
        theme.multiline_comment = argb;
    } else if (std.mem.eql(u8, key, "background1")) {
        theme.overlay_bg = argb; // focus uses background1 for panels/title bar
    } else if (std.mem.eql(u8, key, "cursor")) {
        theme.cursor = argb;
    } else if (std.mem.eql(u8, key, "selection_active")) {
        theme.selection = argb;
    } else if (std.mem.eql(u8, key, "cursor_line_highlight")) {
        theme.current_line = argb;
    } else if (std.mem.eql(u8, key, "search_result_inactive")) {
        theme.search = argb;
    } else if (std.mem.eql(u8, key, "scrollbar")) {
        theme.scrollbar = argb;
    } else if (std.mem.eql(u8, key, "scrollbar_hover")) {
        theme.scrollbar_hover = argb;
    } else if (std.mem.eql(u8, key, "scrollbar_background")) {
        theme.scrollbar_track = argb;
    } else if (std.mem.eql(u8, key, "indent_guide")) {
        theme.indent_guide = argb;
    }
}

test "parse rgba order" {
    try std.testing.expectEqual(@as(u32, 0xFF2E3440), (parseRgba("2E3440FF")).?);
    try std.testing.expectEqual(@as(u32, 0xFF000000), (parseRgba("000000FF")).?);
    try std.testing.expectEqual(@as(u32, 0x00FF0000), (parseRgba("FF000000")).?);
}

test "parse theme file" {
    const sample =
        \\[25]
        \\[colors]
        \\background0:                            2E3440FF
        \\code_default:                           ECEFF4FF
        \\code_keyword:                           81A1C1FF
        \\code_comment:                           EBCB8BFF
        \\
    ;
    const theme = parse(sample).?;
    try std.testing.expectEqual(@as(u32, 0xFF2E3440), theme.background);
    try std.testing.expectEqual(@as(u32, 0xFFECEFF4), theme.text);
    try std.testing.expectEqual(@as(u32, 0xFF81A1C1), theme.keyword);
    try std.testing.expectEqual(@as(u32, 0xFFEBCB8B), theme.comment);
}

test "token type keys map to their focus colors" {
    const sample =
        \\[25]
        \\[colors]
        \\background1:                            3B4252FF
        \\code_type:                              8FBCBBFF
        \\code_value:                             B48EADFF
        \\code_modifier:                          E67D74FF
        \\code_attribute:                         E67D74FF
        \\code_function:                          88C0D0FF
        \\code_punctuation:                       81A1C1FF
        \\code_operation:                         81A1C1FF
        \\code_char_literal:                      A3BE8CFF
        \\code_identifier:                        BFC9DBFF
        \\code_multiline_comment:                 87919DFF
        \\
    ;
    const t = parse(sample).?;
    try std.testing.expectEqual(@as(u32, 0xFF3B4252), t.overlay_bg); // background1
    try std.testing.expectEqual(@as(u32, 0xFF8FBCBB), t.type);
    try std.testing.expectEqual(@as(u32, 0xFFB48EAD), t.value);
    try std.testing.expectEqual(@as(u32, 0xFFE67D74), t.modifier);
    try std.testing.expectEqual(@as(u32, 0xFFE67D74), t.attribute);
    try std.testing.expectEqual(@as(u32, 0xFF88C0D0), t.function);
    try std.testing.expectEqual(@as(u32, 0xFF81A1C1), t.punctuation);
    try std.testing.expectEqual(@as(u32, 0xFF81A1C1), t.operation);
    try std.testing.expectEqual(@as(u32, 0xFFA3BE8C), t.char_literal);
    try std.testing.expectEqual(@as(u32, 0xFFBFC9DB), t.identifier);
    try std.testing.expectEqual(@as(u32, 0xFF87919D), t.multiline_comment);
}
