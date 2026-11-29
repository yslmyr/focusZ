// Aggregates all unit tests (build root for `zig build test`).
const std = @import("std");
const langs_data = @import("langs_data.zig");

test {
    _ = @import("small_buf.zig");
    _ = @import("num.zig");
    _ = @import("buffer.zig");
    _ = @import("field.zig");
    _ = @import("render/hash.zig");
    _ = @import("render/strips.zig");
    _ = @import("token.zig");
    _ = @import("notify.zig");
    _ = @import("theme.zig");
    _ = @import("commands.zig");
    _ = @import("highlight.zig");
    _ = @import("wchar.zig");
    _ = @import("i18n.zig");
    _ = @import("render/text.zig");
    _ = @import("regex.zig");
    _ = @import("editor.zig");
    _ = @import("file_io.zig");
    _ = @import("build_system.zig");
    _ = @import("config.zig");
    _ = @import("input/event.zig");
    _ = @import("input/translate.zig");
    _ = @import("input/input.zig");
    _ = @import("input/keymap.zig");
    _ = @import("viewport.zig");
    _ = @import("projects.zig");
    _ = @import("search.zig");
    _ = @import("palette.zig");
    _ = @import("palette/draw.zig");
    _ = @import("palette/filter.zig");
    _ = @import("lsp/protocol.zig");
    _ = @import("lsp/client.zig");
    _ = @import("lsp/actions.zig");
    _ = @import("lsp/e2e.zig");
    _ = @import("test_main.zig");
}

test "language detection" {
    const rust = langs_data.detect("src/main.rs").?;
    try std.testing.expectEqualStrings("rust", rust.name);
    var found_fn = false;
    for (rust.keywords) |kw| {
        if (std.mem.eql(u8, kw, "fn")) found_fn = true;
    }
    try std.testing.expect(found_fn);

    const py = langs_data.detect("script.py").?;
    try std.testing.expectEqualStrings("#", py.line_comment);

    const zig_l = langs_data.detect("a.zig").?;
    try std.testing.expectEqualStrings("zig", zig_l.name);

    try std.testing.expect(langs_data.detect("file.xyzunknown") == null);
}

test "langs_data regression: json detection, java keywords, empty line_comment" {
    const json_l = langs_data.detect("a.json").?;
    try std.testing.expectEqualStrings("json", json_l.name);
    try std.testing.expectEqualStrings("", json_l.line_comment);

    const js_l = langs_data.detect("app.js").?;
    try std.testing.expectEqualStrings("js", js_l.name);
    try std.testing.expectEqualStrings("//", js_l.line_comment);

    const java_l = langs_data.detect("Main.java").?;
    try std.testing.expectEqualStrings("java", java_l.name);
    for (java_l.keywords) |kw| {
        try std.testing.expect(std.mem.indexOfScalar(u8, kw, ' ') == null);
    }

    for ([_][]const u8{ "style.css", "patch.diff", "notes.patch", "README.md", "doc.markdown", "pom.xml", "icon.svg" }) |p| {
        const l = langs_data.detect(p).?;
        try std.testing.expectEqualStrings("", l.line_comment);
    }
}
