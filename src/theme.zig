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
    // box = BACKGROUND_3, header strip = BACKGROUND_4, button tones = the
    // ui_* slots — all theme-configurable (focus config_parser: background3/
    // background4/shadow_dark/ui_default/ui_warning/ui_error/ui_neutral).
    // Defaults are focus's default.focus-config values (RRGGBBAA -> AARRGGBB).
    dialog_bg: u32 = 0xFF1A2831, // BACKGROUND_3 1A2831FF
    dialog_header: u32 = 0xFF21333F, // BACKGROUND_4 21333FFF
    // One layer of the dialog's soft shadow: focus's shadow_dark 0E161C7F
    // (50% AT the box edge, fading to 0 over a 2-char extent) approximated
    // with 8 stacked layers, each ~8.3% alpha (1-(1-0.083)^8 = 0.5). Theme
    // files carry focus's edge alpha; applyKey converts per-layer.
    dialog_shadow: u32 = 0x15_0E_16_1C,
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
    } else if (std.mem.eql(u8, key, "background3")) {
        theme.dialog_bg = argb; // focus draws the dialog BOX with BACKGROUND_3
    } else if (std.mem.eql(u8, key, "background4")) {
        theme.dialog_header = argb; // ...and the header strip with BACKGROUND_4
    } else if (std.mem.eql(u8, key, "shadow_dark")) {
        // focus's shadow color carries the EDGE alpha at the box rim; the
        // port stacks 8 layers, so store the per-layer alpha that reproduces
        // it: 1-(1-a_layer)^8 == edge.
        const edge: u8 = @intCast(argb >> 24);
        theme.dialog_shadow = (@as(u32, shadowLayerAlpha(edge)) << 24) | (argb & 0x00FFFFFF);
    } else if (std.mem.eql(u8, key, "ui_default")) {
        theme.ui_default = argb;
    } else if (std.mem.eql(u8, key, "ui_warning")) {
        theme.ui_warning = argb;
    } else if (std.mem.eql(u8, key, "ui_error")) {
        theme.ui_error = argb;
    } else if (std.mem.eql(u8, key, "ui_neutral")) {
        theme.ui_neutral = argb;
    } else if (std.mem.eql(u8, key, "indent_guide")) {
        theme.indent_guide = argb;
    }
}

/// The per-layer alpha of the 8-layer shadow approximation that composites
/// to `edge` at the box rim: 1-(1-a)^8 == edge/255 (focus draws ONE rect
/// with that edge alpha and a shader softness; the port has no blur).
fn shadowLayerAlpha(edge: u8) u8 {
    const a: f64 = @as(f64, @floatFromInt(edge)) / 255.0;
    const layer = 1.0 - std.math.pow(f64, 1.0 - a, 1.0 / 8.0);
    return @intFromFloat(@round(layer * 255.0));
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

test "dialog colors follow the theme" {
    // focus config_parser maps shadow_dark / background3 / background4 /
    // ui_default / ui_warning / ui_error / ui_neutral as theme slots and the
    // confirm dialog draws every color through them (draw.jai
    // draw_generic_confirm_dialog: box=BACKGROUND_3, header=BACKGROUND_4,
    // shadow=SHADOW_DARK, buttons/text=ui_*). The port must accept the same
    // keys or a themed editor keeps the built-in dialog palette (user report:
    // 弹框阴影颜色配有匹配主题).
    const sample =
        \\[25]
        \\[colors]
        \\background3:                            1A2831FF
        \\background4:                            21333FFF
        \\shadow_dark:                            0E161C7F
        \\ui_default:                             D8DEE9FF
        \\ui_warning:                             CB4B16FF
        \\ui_error:                               DC322FFF
        \\ui_neutral:                             073642FF
        \\
    ;
    const theme = parse(sample).?;
    // Box/header take the focus slots' ARGB verbatim.
    try std.testing.expectEqual(@as(u32, 0xFF1A2831), theme.dialog_bg);
    try std.testing.expectEqual(@as(u32, 0xFF21333F), theme.dialog_header);
    // Button tones / text color follow the theme.
    try std.testing.expectEqual(@as(u32, 0xFFD8DEE9), theme.ui_default);
    try std.testing.expectEqual(@as(u32, 0xFFCB4B16), theme.ui_warning);
    try std.testing.expectEqual(@as(u32, 0xFFDC322F), theme.ui_error);
    try std.testing.expectEqual(@as(u32, 0xFF073642), theme.ui_neutral);
    // The shadow layer stores focus's EDGE alpha split across the 8 stacked
    // approximation layers: 1-(1-a)^8 must reproduce focus's 0x7F edge, so
    // a = 1-(1-127/255)^(1/8) ~= 0x15. RGB passes through.
    try std.testing.expectEqual(@as(u32, 0x150E161C), theme.dialog_shadow);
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
