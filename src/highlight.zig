// Line-level syntax highlighting (focus's src/langs/*.jai equivalent, simplified:
// one shared C/Zig-flavored tokenizer instead of 40 language modules).
// Token kinds mirror focus's Token_Type (src/langs/common.jai) so a
// .focus-theme key maps 1:1: code_keyword -> .keyword, code_type -> .type, ...
const std = @import("std");
const langs_data = @import("langs_data.zig");

/// DEPRECATED global kept for the highlight tests' save/restore idiom; the
/// production path passes the language EXPLICITLY per buffer (see
/// Buffer.lang) — a global cannot represent split panes with different
/// languages (architecture review 2026-09-23, P2 语言状态).
pub var active_lang: ?*const langs_data.Lang = null;

pub const TokenKind = enum {
    normal, // code_default: whitespace / characters with no better class
    identifier, // code_identifier
    keyword, // code_keyword
    type, // code_type
    value, // code_value: null/true/false, ALL_CAPS constants
    modifier, // code_modifier
    attribute, // code_attribute: @builtin / #directive
    function, // code_function: word immediately followed by '('
    punctuation, // code_punctuation
    operation, // code_operation
    string, // code_string_literal
    char_literal, // code_char_literal
    number, // code_number
    comment, // code_comment
    multiline_comment, // code_multiline_comment
};

pub const Token = struct {
    start: usize, // byte offset in the line
    len: usize, // byte length
    kind: TokenKind,
};

/// Keywords shared by Zig/C-family languages (used when no language is
/// detected; focus's per-language KEYWORDS otherwise).
const keywords = [_][]const u8{
    "const",    "var",    "fn",       "pub",      "if",             "else",   "while",
    "for",      "return", "struct",   "enum",     "union",          "switch", "try",
    "catch",    "defer",  "errdefer", "orelse",   "async",          "await",  "comptime",
    "extern",   "export", "inline",   "noinline", "usingnamespace", "int",    "float",
    "bool",     "void",   "char",     "short",    "long",           "double", "signed",
    "unsigned", "static", "sizeof",   "typedef",
};

/// focus TYPE_KEYWORDS (src/langs/zig.jai) + common C type names.
const type_keywords = [_][]const u8{
    "i8",      "u8",         "i16",          "u16",            "i32",      "u32",
    "i64",     "u64",        "i128",         "u128",           "isize",    "usize",
    "c_char",  "c_short",    "c_ushort",     "c_int",          "c_uint",   "c_long",
    "c_ulong", "c_longlong", "c_ulonglong",  "f16",            "f32",      "f64",
    "f80",     "f128",       "bool",         "anyopaque",      "void",     "noreturn",
    "type",    "anyerror",   "comptime_int", "comptime_float", "int",      "float",
    "double",  "char",       "short",        "long",           "unsigned", "signed",
    "size_t",  "uint8_t",    "uint16_t",     "uint32_t",       "uint64_t", "int8_t",
    "int16_t", "int32_t",    "int64_t",      "string",         "wchar_t",
};

/// focus VALUE_KEYWORDS (src/langs/zig.jai) + common aliases.
const value_keywords = [_][]const u8{
    "null", "true", "false", "undefined", "nil", "None", "True", "False", "NaN", "Inf",
};

/// Declaration modifiers most languages leave out of their keyword list
/// (language keywords win, so Zig's const/pub stay keywords like focus).
const modifier_keywords = [_][]const u8{
    "public",   "private",  "protected", "internal", "static",       "virtual",
    "override", "abstract", "final",     "sealed",   "readonly",     "constexpr",
    "mutable",  "register", "restrict",  "volatile", "synchronized", "transient",
    "native",   "unsafe",   "lazy",      "partial",  "required",
};

fn inList(list: []const []const u8, word: []const u8) bool {
    for (list) |w| {
        if (std.mem.eql(u8, w, word)) return true;
    }
    return false;
}

fn isKeyword(lang: ?*const langs_data.Lang, word: []const u8) bool {
    if (lang) |l| return inList(l.keywords, word);
    return inList(&keywords, word);
}

/// Line-comment prefix for the given language.
fn lineCommentPrefix(lang: ?*const langs_data.Lang) []const u8 {
    if (lang) |l| return l.line_comment;
    return "//";
}

fn isIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn isDigit(ch: u8) bool {
    return ch >= '0' and ch <= '9';
}

fn isPunct(ch: u8) bool {
    return switch (ch) {
        '(', ')', '[', ']', '{', '}', ',', ';', ':', '.' => true,
        else => false,
    };
}

fn isOperation(ch: u8) bool {
    return switch (ch) {
        '+', '-', '*', '/', '%', '=', '<', '>', '!', '&', '|', '^', '~', '?' => true,
        else => false,
    };
}

/// CONSTANT_CASE: at least two chars, a letter, and nothing but A-Z/0-9/_.
fn isAllCapsConstant(word: []const u8) bool {
    if (word.len < 2) return false;
    var has_alpha = false;
    for (word) |ch| {
        if (ch >= 'A' and ch <= 'Z') {
            has_alpha = true;
        } else if (!(ch >= '0' and ch <= '9') and ch != '_') {
            return false;
        }
    }
    return has_alpha;
}

/// A word is a function name when the next non-blank char is '(' (focus's
/// C-family tokenizers mark the token before a call paren as .function).
fn followedByParen(line: []const u8, from: usize) bool {
    var j = from;
    while (j < line.len and (line[j] == ' ' or line[j] == '\t')) j += 1;
    return j < line.len and line[j] == '(';
}

/// Tokenize one line. Returns the number of tokens written to out.
/// Adjacent normal runs are merged into single tokens.
pub fn tokenizeLine(line: []const u8, out: []Token) usize {
    return tokenizeLineLang(line, active_lang, out);
}

/// Tokenize with an EXPLICIT language (the per-document state; the global
/// above only backs this compatibility wrapper).
pub fn tokenizeLineLang(line: []const u8, lang: ?*const langs_data.Lang, out: []Token) usize {
    var n: usize = 0;
    var i: usize = 0;
    const lc = lineCommentPrefix(lang);
    const block_comments = std.mem.eql(u8, lc, "//"); // C family only

    // Bounded emit : when out is full, merge the token into the
    // previous one instead of writing past the caller's buffer (the old code
    // had no bound at all — a 65-token line silently smashed the stack).
    const E = struct {
        fn emit(o: []Token, cnt: *usize, start: usize, len: usize, kind: TokenKind) void {
            const c = cnt.*;
            if (c < o.len) {
                o[c] = .{ .start = start, .len = len, .kind = kind };
                cnt.* = c + 1;
            } else if (c > 0) {
                // out full: extend the last token to cover this span
                const last = &o[c - 1];
                const new_end = @max(last.start + last.len, start + len);
                last.start = @min(last.start, start);
                last.len = new_end - last.start;
                cnt.* = c; // count stays at o.len; span not lost
            }
        }
    };

    while (i < line.len) {
        const ch = line[i];

        // line comment (language-specific prefix)
        if (lc.len > 0 and i + lc.len <= line.len and std.mem.eql(u8, line[i .. i + lc.len], lc)) {
            E.emit(out, &n, i, line.len - i, .comment);
            break;
        }

        // block comment: "/* ... */" on one line, otherwise to end of line
        // (line-level tokenizer: no state across lines)
        if (block_comments and ch == '/' and i + 1 < line.len and line[i + 1] == '*') {
            const start = i;
            i += 2;
            while (i + 1 < line.len and !(line[i] == '*' and line[i + 1] == '/')) i += 1;
            i = if (i + 1 < line.len) i + 2 else line.len;
            E.emit(out, &n, start, i - start, .multiline_comment);
            continue;
        }

        // string literal (double quote, with backslash escapes)
        if (ch == '"') {
            const start = i;
            i += 1;
            while (i < line.len and line[i] != '"') {
                if (line[i] == '\\' and i + 1 < line.len) i += 2 else i += 1;
            }
            if (i < line.len) i += 1; // closing quote
            E.emit(out, &n, start, i - start, .string);
            continue;
        }

        // char literal
        if (ch == '\'' and i + 2 < line.len) {
            const start = i;
            i += 1;
            if (line[i] == '\\') i += 1;
            i += 1; // the char itself
            if (i < line.len and line[i] == '\'') i += 1;
            E.emit(out, &n, start, i - start, .char_literal);
            continue;
        }

        // number
        if (isDigit(ch) or (ch == '.' and i + 1 < line.len and isDigit(line[i + 1]))) {
            const start = i;
            i += 1;
            while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '.' or line[i] == '_')) i += 1;
            E.emit(out, &n, start, i - start, .number);
            continue;
        }

        // attribute / directive: @builtin (Zig), #include (C)
        if ((ch == '@' or ch == '#') and i + 1 < line.len and isIdentStart(line[i + 1])) {
            const start = i;
            i += 1;
            while (i < line.len and isIdentChar(line[i])) i += 1;
            E.emit(out, &n, start, i - start, .attribute);
            continue;
        }

        // identifier / keyword / type / value / modifier / function
        if (isIdentStart(ch)) {
            const start = i;
            i += 1;
            while (i < line.len and isIdentChar(line[i])) i += 1;
            const word = line[start..i];
            var kind: TokenKind = .identifier;
            if (isKeyword(lang, word)) {
                kind = .keyword;
            } else if (inList(&modifier_keywords, word)) {
                kind = .modifier;
            } else if (inList(&type_keywords, word)) {
                kind = .type;
            } else if (inList(&value_keywords, word)) {
                kind = .value;
            } else if (isAllCapsConstant(word)) {
                kind = .value;
            } else if (followedByParen(line, i)) {
                kind = .function;
            } else if (word.len > 1 and word[0] >= 'A' and word[0] <= 'Z') {
                kind = .type;
            }
            E.emit(out, &n, start, i - start, kind);
            continue;
        }

        // punctuation / operation runs (merged while the class matches)
        if (isPunct(ch) or isOperation(ch)) {
            const punct = isPunct(ch);
            const start = i;
            i += 1;
            while (i < line.len and if (punct) isPunct(line[i]) else isOperation(line[i])) i += 1;
            E.emit(out, &n, start, i - start, if (punct) .punctuation else .operation);
            continue;
        }

        // other: merge consecutive non-token chars into a normal run
        const start = i;
        i += 1;
        while (i < line.len and
            !isIdentStart(line[i]) and
            !isDigit(line[i]) and
            line[i] != '"' and line[i] != '\'' and
            line[i] != '@' and line[i] != '#' and
            !isPunct(line[i]) and !isOperation(line[i]) and
            !(lc.len > 0 and i + lc.len <= line.len and std.mem.eql(u8, line[i .. i + lc.len], lc)))
        {
            i += 1;
        }
        E.emit(out, &n, start, i - start, .normal);
    }
    return n;
}

fn kindOf(line: []const u8, word: []const u8) TokenKind {
    var toks: [64]Token = undefined;
    const n = tokenizeLine(line, &toks);
    for (toks[0..n]) |t| {
        if (std.mem.eql(u8, line[t.start .. t.start + t.len], word)) return t.kind;
    }
    return .normal;
}

test "keywords and strings" {
    const line = "const x = \"hello\"; // note";
    var toks: [16]Token = undefined;
    const n = tokenizeLine(line, &toks);
    try std.testing.expect(n >= 4);
    try std.testing.expectEqual(TokenKind.keyword, toks[0].kind);
    // find the string token
    var has_string = false;
    for (toks[0..n]) |t| {
        if (t.kind == .string and line[t.start] == '"') has_string = true;
    }
    try std.testing.expect(has_string);
    // last token is the comment
    try std.testing.expectEqual(TokenKind.comment, toks[n - 1].kind);
}

test "numbers" {
    const line = "x = 42 + 0xFF;";
    var toks: [16]Token = undefined;
    const n = tokenizeLine(line, &toks);
    var nums: usize = 0;
    for (toks[0..n]) |t| {
        if (t.kind == .number) nums += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), nums);
}

test "token count is bounded by out.len and spans are not lost" {
    // ~90 tokens: "x=1; " repeated
    var line_buf: [512]u8 = undefined;
    var n: usize = 0;
    while (n + 5 < line_buf.len) : (n += 5) {
        @memcpy(line_buf[n .. n + 5], "x=1; ");
    }
    var toks: [8]Token = undefined;
    const cnt = tokenizeLine(line_buf[0..n], &toks);
    try std.testing.expect(cnt <= toks.len);
    // merged spans must still cover the whole line
    const covered = toks[cnt - 1].start + toks[cnt - 1].len;
    try std.testing.expectEqual(n, covered);
}

test "types, values and function calls" {
    const line = "const Buffer = make(42, null);";
    try std.testing.expectEqual(TokenKind.keyword, kindOf(line, "const"));
    try std.testing.expectEqual(TokenKind.type, kindOf(line, "Buffer"));
    try std.testing.expectEqual(TokenKind.function, kindOf(line, "make"));
    try std.testing.expectEqual(TokenKind.number, kindOf(line, "42"));
    try std.testing.expectEqual(TokenKind.value, kindOf(line, "null"));
}

test "builtin types, constants, attributes and modifiers" {
    try std.testing.expectEqual(TokenKind.type, kindOf("var n: u32 = 0;", "u32"));
    try std.testing.expectEqual(TokenKind.value, kindOf("const MAX_LEN = 8;", "MAX_LEN"));
    try std.testing.expectEqual(TokenKind.attribute, kindOf("const f = @import(\"a\");", "@import"));
    try std.testing.expectEqual(TokenKind.identifier, kindOf("foo = bar;", "bar"));

    // Language keywords win over the shared modifier list (Zig's pub stays a
    // keyword); words missing from the language's table become modifiers.
    const prev = active_lang;
    defer active_lang = prev;
    active_lang = langs_data.detect("x.c");
    try std.testing.expectEqual(TokenKind.modifier, kindOf("static int x;", "static"));
    try std.testing.expectEqual(TokenKind.keyword, kindOf("if (x) return;", "if"));
    active_lang = langs_data.detect("x.zig");
    try std.testing.expectEqual(TokenKind.keyword, kindOf("pub const x = 1;", "pub"));
    try std.testing.expectEqual(TokenKind.type, kindOf("var n: u32 = 0;", "u32"));
}

test "punctuation and operations are split into runs" {
    const line = "a.b = c + d;";
    try std.testing.expectEqual(TokenKind.punctuation, kindOf(line, "."));
    try std.testing.expectEqual(TokenKind.operation, kindOf(line, "="));
    try std.testing.expectEqual(TokenKind.operation, kindOf(line, "+"));
    try std.testing.expectEqual(TokenKind.punctuation, kindOf(line, ";"));
}

test "char literal and block comment" {
    try std.testing.expectEqual(TokenKind.char_literal, kindOf("x = 'a';", "'a'"));
    try std.testing.expectEqual(TokenKind.multiline_comment, kindOf("/* note */ x;", "/* note */"));
    try std.testing.expectEqual(TokenKind.comment, kindOf("x; // note", "// note"));
}
