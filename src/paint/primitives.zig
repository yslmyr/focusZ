//! Shared draw primitives (architecture review 2026-09-26, A5/A6): the
//! renderer-level helpers widgets draw with (palette rows, overlay panels,
//! scrollbar, buttons) in their own file so a widget can import them WITHOUT
//! importing the whole painter. render.zig is the only dependency.

const num = @import("../num.zig");
const render = @import("../render.zig");

/// Text run at (x, y) in the caller brush (names, list rows, status text).
pub fn drawText(r: *render.Renderer, s: []const u8, x: f32, y: f32, brush: ?render.Brush) void {
    _ = r.drawText(s, x, y, brush);
}

/// Filled rectangle (list rows, carets, separators, panel bands).
pub fn drawRect(r: *render.Renderer, x: f32, y: f32, width: f32, height: f32, brush: ?render.Brush) void {
    r.fillRect(x, y, width, height, brush);
}

/// Filled rounded rectangle with a per-call ARGB color: overlay panels, the
/// palette soft shadow bands and the scrollbar (whose alpha animates per frame).
pub fn drawRoundedRect(r: *render.Renderer, x: f32, y: f32, width: f32, height: f32, radius: f32, argb: u32) void {
    r.fillRoundRectArgb(x, y, width, height, radius, argb);
}

/// Frame of `thickness` px around the rect: four filled edges in the caller
/// brush (focus draw_rect with a line width; corners stay square like focus).
pub fn drawBorder(r: *render.Renderer, x: f32, y: f32, width: f32, height: f32, thickness: f32, brush: ?render.Brush) void {
    drawRect(r, x, y, width, thickness, brush); // top
    drawRect(r, x, y + height - thickness, width, thickness, brush); // bottom
    if (height > 2.0 * thickness) {
        drawRect(r, x, y + thickness, thickness, height - 2.0 * thickness, brush); // left
        drawRect(r, x + width - thickness, y + thickness, thickness, height - 2.0 * thickness, brush); // right
    }
}

/// Button: rounded background + a label inset by `pad` and vertically centered
/// (focus draw_button). Ready for the widget layer; the confirm dialog still
/// paints its buttons as an overlay prompt string.
pub fn drawButton(
    r: *render.Renderer,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    radius: f32,
    bg_argb: u32,
    label: []const u8,
    label_brush: ?render.Brush,
    pad: f32,
) void {
    drawRoundedRect(r, x, y, width, height, radius, bg_argb);
    drawText(r, label, x + pad, y + (height - r.line_height) * 0.5, label_brush);
}

/// Input row: prompt + text + block caret (focus draw_text_input). The caret
/// sits flush with the text origin at the full line height; `caret_w` is the
/// caller cursor width so the overlay and the palette keep their own metrics.
pub fn drawTextInput(
    r: *render.Renderer,
    x: f32,
    y: f32,
    prompt: []const u8,
    prompt_brush: ?render.Brush,
    text: []const u8,
    text_brush: ?render.Brush,
    caret_w: f32,
    caret_brush: ?render.Brush,
) void {
    drawText(r, prompt, x, y, prompt_brush);
    const pw = r.measureText(prompt);
    drawText(r, text, x + pw, y, text_brush);
    const tw = if (text.len > 0) r.measureText(text) else 0.0;
    drawRect(r, x + pw + tw, y, caret_w, r.line_height, caret_brush);
}

/// Scrollbar part - track or thumb (focus draw_scrollbar): a rounded rect whose
/// alpha the caller animates with hover proximity / fade-out.
pub fn drawScrollbar(r: *render.Renderer, x: f32, y: f32, width: f32, height: f32, radius: f32, argb: u32) void {
    drawRoundedRect(r, x, y, width, height, radius, argb);
}

/// Multiply the theme color's baked alpha by the fade opacity (0..1).
/// focus: color_vec4.w *= opacity. ARGB: alpha is the top byte.
pub fn mulAlpha(argb: u32, opacity: f32) u32 {
    if (opacity >= 1.0) return argb;
    if (opacity <= 0.0) return argb & 0x00FFFFFF;
    const scaled: f32 = @as(f32, @floatFromInt((argb >> 24) & 0xFF)) * opacity;
    return (argb & 0x00FFFFFF) | (num.clampIntRange(u32, scaled, 0, 255) << 24);
}
