// Minimal backtracking regex (tree compiler + VM).
// Supports: literals . [class] (group) | * + ? ^ $ \d \w \s \D \W \S \n \t
const std = @import("std");
const Allocator = std.mem.Allocator;

const Class = struct {
    bits: [32]u8 = @splat(0),
    negate: bool = false,
    fn set(self: *Class, c: u8) void {
        self.bits[c / 8] |= @as(u8, 1) << @intCast(c % 8);
    }
    fn rawHas(self: *const Class, c: u8) bool {
        return (self.bits[c / 8] >> @intCast(c % 8)) & 1 != 0;
    }
    fn has(self: *const Class, c: u8, case_fold: bool) bool {
        const hit = if (case_fold)
            self.rawHas(c) or self.rawHas(std.ascii.toLower(c)) or self.rawHas(std.ascii.toUpper(c))
        else
            self.rawHas(c);
        return if (self.negate) !hit else hit;
    }
};

const Node = union(enum) {
    empty,
    char: u8,
    any,
    class: *Class,
    concat: struct { l: *Node, r: *Node },
    alt: struct { l: *Node, r: *Node },
    star: *Node,
    plus: *Node,
    opt: *Node,
    bol,
    eol,
};

const Inst = union(enum) {
    char: u8,
    any,
    class: *Class,
    split: struct { a: u32, b: u32 },
    jmp: u32,
    bol,
    eol,
    match,
};

pub const Regex = struct {
    allocator: Allocator,
    prog: []Inst,
    case_fold: bool,
    /// True when the last find() gave up because the step budget ran out —
    /// callers must treat the null result as "search incomplete", not
    /// "no match" (the old engine silently under-reported, c).
    last_exhausted: bool = false,

    /// Shared across ALL start points of one find() call (the old per-start
    /// MAX_STEPS multiplied by every offset — worst case 2e11 steps on a
    /// 1MB line, freezing the UI; b).
    const max_steps_total = 2_000_000;
    /// Cap recursion depth: pathological patterns ((a*)*) nest one frame per
    /// character; 8k frames keeps us far from the 1MB default stack.
    const max_depth = 8192;

    pub fn deinit(self: *Regex) void {
        for (self.prog) |inst| switch (inst) {
            .class => |c| self.allocator.destroy(c),
            else => {},
        };
        self.allocator.free(self.prog);
    }

    pub fn find(self: *Regex, text: []const u8, from: usize) ?struct { start: usize, end: usize } {
        if (from > text.len) return null;
        self.last_exhausted = false;
        var budget: usize = max_steps_total;
        var s = from;
        while (s < text.len and (text[s] & 0xC0) == 0x80) s += 1;
        while (s <= text.len) {
            if (self.run(0, text, s, &budget, 0)) |e| {
                // A FOUND match means this find() delivered a complete
                // result: clear the flag a depth-pruned EARLIER start
                // position may have set, or the status bar reports
                // "budget exceeded" for perfectly good matches
                // (fixes-recheck P2 #5: .*y on a 9000-byte line).
                self.last_exhausted = false;
                // M10: a match may END inside a multi-byte codepoint (the
                // engine is byte-oriented); snap forward to the boundary so
                // highlighted/jumped ranges are always valid UTF-8.
                var end = e;
                while (end < text.len and (text[end] & 0xC0) == 0x80) end += 1;
                return .{ .start = s, .end = end };
            }
            if (budget == 0) {
                self.last_exhausted = true;
                return null;
            }
            if (s == text.len) break;
            s += 1;
            while (s < text.len and (text[s] & 0xC0) == 0x80) s += 1;
        }
        return null;
    }

    fn run(self: *Regex, pc: u32, text: []const u8, pos: usize, budget: *usize, depth: u32) ?usize {
        if (depth > max_depth) {
            // Pathological patterns can blow the depth budget without
            // draining the step budget — returning null silently made the
            // search UI report "no results" with matches on screen
            // (re-review #13, same reporting channel as the step budget:
            // H6c no silent misses).
            self.last_exhausted = true;
            return null;
        }
        var p = pc;
        var at = pos;
        while (true) {
            if (budget.* == 0) return null;
            budget.* -= 1;
            switch (self.prog[p]) {
                .char => |c| {
                    if (at >= text.len) return null;
                    const t = text[at];
                    const eq = if (self.case_fold)
                        std.ascii.toLower(t) == std.ascii.toLower(c)
                    else
                        t == c;
                    if (!eq) return null;
                    at += 1;
                    p += 1;
                },
                .any => {
                    if (at >= text.len or text[at] == '\n') return null;
                    at += 1;
                    p += 1;
                },
                .class => |cl| {
                    if (at >= text.len) return null;
                    if (!cl.has(text[at], self.case_fold)) return null;
                    at += 1;
                    p += 1;
                },
                .split => |sp| {
                    if (self.run(sp.a, text, at, budget, depth + 1)) |e| return e;
                    p = sp.b;
                },
                .jmp => |t| {
                    p = t;
                },
                .bol => {
                    if (at != 0 and text[at - 1] != '\n') return null;
                    p += 1;
                },
                .eol => {
                    if (at != text.len and text[at] != '\n') return null;
                    p += 1;
                },
                .match => return at,
            }
        }
    }
};

const Parser = struct {
    const max_parse_depth: u32 = 128;

    alloc: Allocator,
    classes: std.ArrayList(*Class) = .empty,
    arena: std.heap.ArenaAllocator,
    pat: []const u8,
    i: usize = 0,
    depth: u32 = 0,

    fn node(self: *Parser, n: Node) !*Node {
        const p = try self.arena.allocator().create(Node);
        p.* = n;
        return p;
    }

    fn peek(self: *Parser) ?u8 {
        if (self.i >= self.pat.len) return null;
        return self.pat[self.i];
    }

    fn parseAlt(self: *Parser) anyerror!*Node {
        if (self.depth >= max_parse_depth) return error.PatternTooDeep;
        self.depth += 1;
        defer self.depth -= 1;

        var l = try self.parseConcat();
        while (self.peek() == '|') {
            self.i += 1;
            const r = try self.parseConcat();
            l = try self.node(.{ .alt = .{ .l = l, .r = r } });
        }
        return l;
    }

    fn parseConcat(self: *Parser) anyerror!*Node {
        var first: ?*Node = null;
        var prev: ?*Node = null;
        while (self.peek()) |ch| {
            if (ch == '|' or ch == ')') break;
            const r = try self.parsePiece();
            const empty = try self.node(.empty);
            const c = try self.node(.{ .concat = .{ .l = r, .r = empty } });
            if (prev) |p| {
                p.concat.r = c;
            } else {
                first = c;
            }
            prev = c;
        }
        return first orelse self.node(.empty);
    }

    fn parsePiece(self: *Parser) anyerror!*Node {
        var a = try self.parseAtom();
        const q = self.peek() orelse return a;
        if (q == '*') {
            self.i += 1;
            a = try self.node(.{ .star = a });
        } else if (q == '+') {
            self.i += 1;
            a = try self.node(.{ .plus = a });
        } else if (q == '?') {
            self.i += 1;
            a = try self.node(.{ .opt = a });
        }
        return a;
    }

    fn parseAtom(self: *Parser) anyerror!*Node {
        const ch = self.peek() orelse return error.UnexpectedEnd;
        switch (ch) {
            '.' => {
                self.i += 1;
                return self.node(.any);
            },
            '(' => {
                self.i += 1;
                const inner = try self.parseAlt();
                if (self.peek() != ')') return error.UnbalancedParen;
                self.i += 1;
                return inner;
            },
            '[' => return self.parseClass(),
            '\\' => {
                self.i += 1;
                const e = self.peek() orelse return error.TrailingEscape;
                self.i += 1;
                switch (e) {
                    'd', 'D', 'w', 'W', 's', 'S' => {
                        const cl = try self.alloc.create(Class);
                        // Track shortcut classes too: the fixes-recheck r2
                        // P2 probe showed \d( \w( \s( leaking — only
                        // parseClass-side boxes were tracked.
                        self.classes.append(self.alloc, cl) catch {
                            self.alloc.destroy(cl);
                            return error.OutOfMemory;
                        };
                        cl.* = .{};
                        fillClass(cl, std.ascii.toLower(e));
                        if (std.ascii.isUpper(e)) cl.negate = true;
                        return self.node(.{ .class = cl });
                    },
                    'n' => return self.node(.{ .char = '\n' }),
                    't' => return self.node(.{ .char = '\t' }),
                    else => return self.node(.{ .char = e }),
                }
            },
            '^' => {
                self.i += 1;
                return self.node(.bol);
            },
            '$' => {
                self.i += 1;
                return self.node(.eol);
            },
            else => {
                self.i += 1;
                return self.node(.{ .char = ch });
            },
        }
    }

    fn fillClass(cl: *Class, kind: u8) void {
        switch (kind) {
            'd' => {
                var n: u16 = '0';
                while (n <= '9') : (n += 1) cl.set(@intCast(n));
            },
            'w' => {
                var n: u16 = '0';
                while (n <= '9') : (n += 1) cl.set(@intCast(n));
                n = 'a';
                while (n <= 'z') : (n += 1) cl.set(@intCast(n));
                n = 'A';
                while (n <= 'Z') : (n += 1) cl.set(@intCast(n));
                cl.set('_');
            },
            's' => {
                cl.set(' ');
                cl.set('\t');
                cl.set('\r');
                cl.set('\n');
            },
            else => {},
        }
    }

    fn parseClass(self: *Parser) anyerror!*Node {
        self.i += 1;
        const cl = try self.alloc.create(Class);
        // Track EVERY class the parse creates: the single-errdefer only
        // covered the class alive at the error point — earlier classes of
        // the same broken pattern still leaked (fixes-recheck P3 probe:
        // "[a](", "[a]b)", "\d(").
        self.classes.append(self.alloc, cl) catch {
            self.alloc.destroy(cl);
            return error.OutOfMemory;
        };
        cl.* = .{};
        if (self.peek() == '^') {
            cl.negate = true;
            self.i += 1;
        }
        var first = true;
        while (true) {
            var ch = self.peek() orelse return error.UnterminatedClass;
            if (ch == ']' and !first) break;
            first = false;
            self.i += 1;
            if (ch == '\\') {
                const e = self.peek() orelse return error.UnterminatedClass;
                self.i += 1;
                switch (e) {
                    'd', 'w', 's' => {
                        fillClass(cl, e);
                        continue;
                    },
                    'n' => ch = '\n',
                    't' => ch = '\t',
                    else => ch = e,
                }
            }
            if (self.peek() == '-' and self.i + 1 < self.pat.len and self.pat[self.i + 1] != ']') {
                self.i += 1;
                var hi = self.peek() orelse return error.UnterminatedClass;
                self.i += 1;
                if (hi == '\\') {
                    const e = self.peek() orelse return error.UnterminatedClass;
                    self.i += 1;
                    switch (e) {
                        'd', 'w', 's' => {
                            cl.set(ch);
                            cl.set('-');
                            fillClass(cl, e);
                            continue;
                        },
                        'n' => hi = '\n',
                        't' => hi = '\t',
                        else => hi = e,
                    }
                }
                var n: u16 = ch;
                while (n <= hi) : (n += 1) cl.set(@intCast(n));
            } else {
                cl.set(ch);
            }
        }
        self.i += 1;
        return self.node(.{ .class = cl });
    }
};

pub fn compile(allocator: Allocator, pattern: []const u8, case_fold: bool) !Regex {
    // Arena-backed parse (rectification re-review §六 regex): every
    // syntactically-broken pattern used to leak the PARTIAL tree — the
    // freeTree defer sat after `try parseAlt()` and never ran on parse
    // errors. Arena memory dies wholesale on every path; the generated
    // program copies what it needs into its own allocations.
    var parser = Parser{ .alloc = allocator, .arena = std.heap.ArenaAllocator.init(allocator), .pat = pattern };
    // Classes are heap boxes that normally move into the compiled program
    // (Regex.deinit frees them); on ANY failure below they must be freed
    // here, or every broken pattern containing a class leaked (fixes-recheck
    // P3 — the single errdefer only covered one of several error points).
    var succeeded = false;
    defer {
        parser.arena.deinit();
        if (!succeeded) for (parser.classes.items) |cl| allocator.destroy(cl);
        parser.classes.deinit(allocator);
    }
    const tree = try parser.parseAlt();
    if (parser.i != pattern.len) return error.TrailingGarbage;

    var prog = std.ArrayList(Inst).empty;
    errdefer prog.deinit(allocator);
    const E = struct {
        alloc: Allocator,
        prog: *std.ArrayList(Inst),

        const max_gen_depth: u32 = 512;

        fn emit(self: @This(), inst: Inst) !u32 {
            const idx: u32 = @intCast(self.prog.items.len);
            try self.prog.append(self.alloc, inst);
            return idx;
        }

        fn gen(self: @This(), n: *const Node, depth: u32) anyerror!void {
            if (depth >= max_gen_depth) return error.PatternTooDeep;
            switch (n.*) {
                .empty => {},
                .char => |c| _ = try self.emit(.{ .char = c }),
                .any => _ = try self.emit(.any),
                .class => |c| _ = try self.emit(.{ .class = c }),
                .bol => _ = try self.emit(.bol),
                .eol => _ = try self.emit(.eol),
                .concat => {
                    var cur: *const Node = n;
                    while (true) {
                        switch (cur.*) {
                            .concat => |c2| {
                                try self.gen(c2.l, depth + 1);
                                cur = c2.r;
                            },
                            else => {
                                try self.gen(cur, depth + 1);
                                break;
                            },
                        }
                    }
                },
                .alt => |ar| {
                    const sp = try self.emit(.{ .split = .{ .a = 0, .b = 0 } });
                    const a_start: u32 = @intCast(self.prog.items.len);
                    try self.gen(ar.l, depth + 1);
                    const jmp = try self.emit(.{ .jmp = 0 });
                    const b_start: u32 = @intCast(self.prog.items.len);
                    try self.gen(ar.r, depth + 1);
                    const end: u32 = @intCast(self.prog.items.len);
                    self.prog.items[sp] = .{ .split = .{ .a = a_start, .b = b_start } };
                    self.prog.items[jmp] = .{ .jmp = end };
                },
                .star => |inner| {
                    const sp = try self.emit(.{ .split = .{ .a = 0, .b = 0 } });
                    const body: u32 = @intCast(self.prog.items.len);
                    try self.gen(inner, depth + 1);
                    _ = try self.emit(.{ .jmp = sp });
                    const after: u32 = @intCast(self.prog.items.len);
                    self.prog.items[sp] = .{ .split = .{ .a = body, .b = after } };
                },
                .plus => |inner| {
                    const body: u32 = @intCast(self.prog.items.len);
                    try self.gen(inner, depth + 1);
                    const sp = try self.emit(.{ .split = .{ .a = 0, .b = 0 } });
                    const after: u32 = @intCast(self.prog.items.len);
                    self.prog.items[sp] = .{ .split = .{ .a = body, .b = after } };
                },
                .opt => |inner| {
                    const sp = try self.emit(.{ .split = .{ .a = 0, .b = 0 } });
                    const body: u32 = @intCast(self.prog.items.len);
                    try self.gen(inner, depth + 1);
                    const after: u32 = @intCast(self.prog.items.len);
                    self.prog.items[sp] = .{ .split = .{ .a = body, .b = after } };
                },
            }
        }
    }{ .alloc = allocator, .prog = &prog };

    try E.gen(tree, 0);
    _ = try E.emit(.match);

    const owned_prog = try prog.toOwnedSlice(allocator); // last fallible step: classes belong to owned_prog from here
    succeeded = true;
    return .{
        .allocator = allocator,
        .prog = owned_prog,
        .case_fold = case_fold,
    };
}

test "literal and star" {
    var re = try compile(std.testing.allocator, "hel+o", false);
    defer re.deinit();
    const m = re.find("say hello!", 0).?;
    try std.testing.expectEqualStrings("hello", "say hello!"[m.start..m.end]);
}

test "alternation and class" {
    var re = try compile(std.testing.allocator, "[0-9]+|foo", false);
    defer re.deinit();
    const m1 = re.find("abc 123", 0).?;
    try std.testing.expectEqual(@as(usize, 4), m1.start);
    try std.testing.expectEqual(@as(usize, 7), m1.end);
    const m2 = re.find("xyzfoo", 0).?;
    try std.testing.expectEqualStrings("foo", "xyzfoo"[m2.start..m2.end]);
}

test "anchors and group quantifier" {
    var re = try compile(std.testing.allocator, "^(ab)+$", false);
    defer re.deinit();
    try std.testing.expect(re.find("abab", 0) != null);
    try std.testing.expect(re.find("xabab", 0) == null);
}

test "case fold and escapes" {
    var re = try compile(std.testing.allocator, "HELLO", true);
    defer re.deinit();
    const m = re.find("say hello", 0).?;
    try std.testing.expectEqual(@as(usize, 4), m.start);

    var re2 = try compile(std.testing.allocator, "\\d\\d", false);
    defer re2.deinit();
    const m2 = re2.find("a12b", 0).?;
    try std.testing.expectEqual(@as(usize, 1), m2.start);
}

test "negated class" {
    var re = try compile(std.testing.allocator, "[^0-9]+", false);
    defer re.deinit();
    const m = re.find("12ab34", 0).?;
    try std.testing.expectEqualStrings("ab", "12ab34"[m.start..m.end]);
}

test "H6: catastrophic pattern terminates and reports exhaustion" {
    var re = try compile(std.testing.allocator, "(a*)*x", false);
    defer re.deinit();
    const big: [4000]u8 = @splat('a');
    const m = re.find(&big, 0); // must return (fast), not crash or freeze
    try std.testing.expect(m == null);
    try std.testing.expect(re.last_exhausted);
}

test "H6: budget exhaustion is not reported for clean misses" {
    var re = try compile(std.testing.allocator, "zebra", false);
    defer re.deinit();
    try std.testing.expect(re.find("hello world", 0) == null);
    try std.testing.expect(!re.last_exhausted);
}

test "M10: match end snaps to a UTF-8 codepoint boundary" {
    var re = try compile(std.testing.allocator, "a.", false);
    defer re.deinit();
    const euro = "a\u{20AC}b"; // a + euro sign (3 bytes) + b
    const m = re.find(euro, 0).?;
    try std.testing.expectEqual(@as(usize, 0), m.start);
    try std.testing.expectEqual(@as(usize, 4), m.end); // whole euro sign
    try std.testing.expect(std.unicode.utf8ValidateSlice(euro[m.start..m.end]));
}

test "M9: trailing garbage does not leak the parse tree" {
    // just a syntax error exercising the early return; leak-checked by the
    // testing allocator.
    try std.testing.expectError(error.TrailingGarbage, compile(std.testing.allocator, "(ab))", false));
}

test "UTF-8 find does not skip character after multi-byte rune or loop mid-codepoint" {
    var re = try compile(std.testing.allocator, "a", false);
    defer re.deinit();

    const euro_a = "\u{20AC}a"; // 3 bytes + 'a' at byte 3
    const m1 = re.find(euro_a, 0).?;
    try std.testing.expectEqual(@as(usize, 3), m1.start);
    try std.testing.expectEqual(@as(usize, 4), m1.end);

    const zh_a = "中文a"; // 6 bytes + 'a' at byte 6
    const m2 = re.find(zh_a, 0).?;
    try std.testing.expectEqual(@as(usize, 6), m2.start);
    try std.testing.expectEqual(@as(usize, 7), m2.end);

    // Starting mid-codepoint inside '中' snaps forward cleanly and finds 'a'
    const m3 = re.find(zh_a, 1).?;
    try std.testing.expectEqual(@as(usize, 6), m3.start);

    var re_end = try compile(std.testing.allocator, "$", false);
    defer re_end.deinit();
    const m_end = re_end.find(zh_a, 0).?;
    try std.testing.expectEqual(@as(usize, 7), m_end.start);
    try std.testing.expectEqual(@as(usize, 7), m_end.end);
}

test "compile rejects deeply nested groups without stack overflow or leak" {
    const alloc = std.testing.allocator;
    const depth = 200;
    var pat: [depth * 2 + 8]u8 = undefined;
    @memset(pat[0..depth], '(');
    @memcpy(pat[depth .. depth + 6], "[a-z]a");
    @memset(pat[depth + 6 .. depth * 2 + 6], ')');
    try std.testing.expectError(error.PatternTooDeep, compile(alloc, pat[0 .. depth * 2 + 6], false));
}

test "compile handles long flat concatenation and OOM cleanup cleanly" {
    const alloc = std.testing.allocator;
    const long_pat = try alloc.alloc(u8, 4096);
    defer alloc.free(long_pat);
    @memset(long_pat, 'a');
    var re = try compile(alloc, long_pat, false);
    defer re.deinit();
    const m = re.find(long_pat, 0).?;
    try std.testing.expectEqual(@as(usize, 0), m.start);
    try std.testing.expectEqual(@as(usize, 4096), m.end);

    // Exhaustive OOM injection across every allocation in compile (arena, classes, prog).
    const pat = "([a-z]+|\\d+)foo?";
    var fail_at: usize = 0;
    while (fail_at < 64) : (fail_at += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_at });
        if (compile(failing.allocator(), pat, false)) |compiled| {
            var c = compiled;
            c.deinit();
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

test "case_fold applies to positive and negated character classes" {
    const alloc = std.testing.allocator;

    var re_lo = try compile(alloc, "[a-z]+", true);
    defer re_lo.deinit();
    const m1 = re_lo.find("123HELLO456", 0).?;
    try std.testing.expectEqualStrings("HELLO", "123HELLO456"[m1.start..m1.end]);

    var re_hi = try compile(alloc, "[A-Z]+", true);
    defer re_hi.deinit();
    const m2 = re_hi.find("123hello456", 0).?;
    try std.testing.expectEqualStrings("hello", "123hello456"[m2.start..m2.end]);

    // Negated class with case_fold must exclude both cases of listed letters.
    var re_neg = try compile(alloc, "[^a-z]+", true);
    defer re_neg.deinit();
    try std.testing.expect(re_neg.find("ABCabc", 0) == null);
    const m3 = re_neg.find("ABC123xyz", 0).?;
    try std.testing.expectEqualStrings("123", "ABC123xyz"[m3.start..m3.end]);

    // Case-sensitive class stays strict.
    var re_cs = try compile(alloc, "[a-z]+", false);
    defer re_cs.deinit();
    try std.testing.expect(re_cs.find("HELLO", 0) == null);
}

test "parseClass handles escaped range upper bounds" {
    const alloc = std.testing.allocator;

    // Escaped ']' as upper bound must not terminate the class early.
    var re_bracket = try compile(alloc, "[Z-\\]]+", false);
    defer re_bracket.deinit();
    const m1 = re_bracket.find("Y Z[\\] ^", 0).?;
    try std.testing.expectEqualStrings("Z[\\]", "Y Z[\\] ^"[m1.start..m1.end]);

    // [a-\]] has ch ('a'=97) > hi (']'=93) but still parses cleanly without TrailingGarbage.
    var re_empty_range = try compile(alloc, "[a-\\]]", false);
    defer re_empty_range.deinit();
    try std.testing.expect(re_empty_range.find("]", 0) == null);

    // Escaped control chars in range bounds.
    var re_ctrl = try compile(alloc, "[\\t-\\n]+", false);
    defer re_ctrl.deinit();
    const m2 = re_ctrl.find("x\t\ny", 0).?;
    try std.testing.expectEqualStrings("\t\n", "x\t\ny"[m2.start..m2.end]);

    // Dangling backslash at end of range returns UnterminatedClass without leaking.
    try std.testing.expectError(error.UnterminatedClass, compile(alloc, "[a-\\", false));
}
