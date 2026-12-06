//! Fixed-seed grammar fuzzer over parse → expand → layout (issue #23).
//!
//! In-process, zero-dependency, deterministic: a `DefaultPrng` with a
//! pinned seed renders nested tex from a small grammar (radicals,
//! fracs, delim scaling, scripts, tables, styles) into a stack buffer
//! and drives the stub-provider layout path. Every render must be
//! total (ok or an honest cap error — never a panic or hang) and
//! deterministic; ok layouts satisfy the shared `invariants` (shared
//! with the #24 probes, not redefined here). No allocator is used
//! anywhere: caller buffers only, per `docs/ir.md`. Coverage: caps are
//! asserted by name against `contract` (`max_input_len`,
//! `max_nesting_depth`, `max_expand`).
const std = @import("std");
const zatex = @import("zatex");
const zatex_mathml = @import("zatex_mathml");
const inv = @import("invariants");
const otmath = @import("otmath.zig");
const cff = @import("cff.zig");

/// Fixed seed: the same corpus every run, on every machine.
const seed: u64 = 0x23F422;

fn stubProvider() zatex.MetricsProvider {
    const S = struct {
        fn glyphId(_: *const anyopaque, _: u16, cp: u21) u16 {
            return @intCast(cp & 0xFFFF);
        }
        fn advance(_: *const anyopaque, _: u16, _: u16) i32 {
            return 500;
        }
        fn ruleThickness(_: *const anyopaque, _: u16, _: zatex.RuleKind) i32 {
            return 40;
        }
    };
    return .{
        .ctx = &.{},
        .glyphId = S.glyphId,
        .advance = S.advance,
        .ruleThickness = S.ruleThickness,
    };
}

const Gen = struct {
    rnd: std.Random,
    buf: *[512]u8 = undefined,
    pos: usize = 0,
    /// Set after a word-command atom: the next letter-starting atom
    /// needs a separating space, else the lexer fuses them
    /// (`\alpha` + `x` = undefined `\alphax`).
    gap: bool = false,
    /// A formula holds at most one equation tag (a second `\tag`
    /// is KaTeX-invalid); reset per `gen` call.
    tag_used: bool = false,

    fn put(self: *Gen, s: []const u8) !void {
        if (self.gap and s.len > 0 and isAlpha(s[0])) {
            if (self.pos + 1 > self.buf.len) return error.NoSpace;
            self.buf[self.pos] = ' ';
            self.pos += 1;
        }
        self.gap = false;
        if (self.pos + s.len > self.buf.len) return error.NoSpace;
        @memcpy(self.buf[self.pos..][0..s.len], s);
        self.pos += s.len;
        if (isWordCommand(s)) self.gap = true;
    }

    fn isAlpha(c: u8) bool {
        return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
    }

    fn isWordCommand(s: []const u8) bool {
        // Backslash + letters (greedy lexer): the atoms below that
        // need a trailing gap before a letter.
        const words = [_][]const u8{ "\\alpha", "\\infty", "\\leq", "\\sum", "\\int", "\\quad" };
        for (words) |w| if (std.mem.eql(u8, s, w)) return true;
        return false;
    }

    fn atom(self: *Gen) []const u8 {
        const atoms = [_][]const u8{
            "x", "y", "2", "\\alpha", "\\infty",
            "+",  "-",  "=",  "\\leq", "(",
            ")", ",",  "\\sum", "\\int", "\\,",
        };
        return atoms[self.rnd.uintLessThan(usize, atoms.len)];
    }

    /// Render one formula of nesting `depth` into `buf`; null when the
    /// bound bites (counted as a skip, never a failure).
    fn gen(self: *Gen, depth: u8, buf: *[512]u8) ?[]const u8 {
        self.buf = buf;
        self.pos = 0;
        self.tag_used = false;
        self.emit(depth) catch return null;
        return buf[0..self.pos];
    }

    fn emit(self: *Gen, depth: u8) !void {
        if (depth == 0 or self.rnd.uintLessThan(u8, 100) < 35) {
            try self.put(self.atom());
            return;
        }
        switch (self.rnd.uintLessThan(u8, 13)) {
            0 => {
                try self.put("\\sqrt{");
                try self.emit(depth - 1);
                try self.put("}");
            },
            1 => {
                try self.put("\\frac{");
                try self.emit(depth - 1);
                try self.put("}{y}");
            },
            2 => {
                try self.put("\\frac{y}{");
                try self.emit(depth - 1);
                try self.put("}");
            },
            3 => {
                try self.put("{");
                try self.emit(depth - 1);
                try self.put("}^{2}");
            },
            4 => {
                try self.put("{");
                try self.emit(depth - 1);
                try self.put("}_{i}");
            },
            5 => {
                try self.put("\\left(");
                try self.emit(depth - 1);
                try self.put("\\right)");
            },
            6 => {
                try self.put("\\begin{matrix}");
                try self.emit(depth - 1);
                try self.put("&");
                try self.emit(depth - 1);
                try self.put("\\\\");
                try self.emit(depth - 1);
                try self.put("&");
                try self.emit(depth - 1);
                try self.put("\\end{matrix}");
            },
            7 => {
                try self.put("{\\displaystyle ");
                try self.emit(depth - 1);
                try self.put("}");
            },
            8 => {
                try self.put("\\sum_{");
                try self.emit(depth - 1);
                try self.put("}^{n}");
            },
            9 => {
                // At most one equation tag per formula (a second is
                // KaTeX-invalid); later hits degrade to a plain group.
                // Starred iff a coin lands so both paren shapes run.
                if (self.tag_used) {
                    try self.put("{");
                    try self.emit(depth - 1);
                    try self.put("}");
                } else {
                    self.tag_used = true;
                    if (self.rnd.uintLessThan(u8, 2) == 0) try self.put("\\tag{1}") else try self.put("\\tag*{a}");
                    try self.emit(depth - 1);
                }
            },
            10 => {
                try self.put("\\overline{");
                try self.emit(depth - 1);
                try self.put("}");
            },
            11 => {
                try self.put("\\underline{");
                try self.emit(depth - 1);
                try self.put("}");
            },
            12 => {
                try self.put("\\overbrace{");
                try self.emit(depth - 1);
                try self.put("}^{n}");
            },
            else => {
                try self.put("{");
                try self.emit(depth - 1);
                try self.put("}");
            },
        }
    }

    /// Script-free flat h-list material (no nesting, one baseline).
    fn flat(self: *Gen, buf: *[256]u8) ?[]const u8 {
        const atoms = [_][]const u8{ "x", "y", "2", "\\alpha", "+", "=", "(", ")", ",", "{x}", "\\,", "\\quad" };
        var pos: usize = 0;
        var gap = false;
        const n = 1 + self.rnd.uintLessThan(usize, 10);
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const a = atoms[self.rnd.uintLessThan(usize, atoms.len)];
            if (gap and a.len > 0 and isAlpha(a[0])) {
                if (pos + 1 > buf.len) return null;
                buf[pos] = ' ';
                pos += 1;
            }
            gap = isWordCommand(a);
            if (pos + a.len > buf.len) return null;
            @memcpy(buf[pos..][0..a.len], a);
            pos += a.len;
        }
        return buf[0..pos];
    }
};

fn layoutOnce(src: []const u8, display: bool, runs: []zatex.ir.Run, rules: []zatex.ir.Rule, glyphs: []u16) zatex.LayoutError!zatex.ir.Layout {
    var diag = zatex.Diag.empty();
    return zatex.layoutDiag(src, .{ .display_mode = display }, stubProvider(), runs, rules, glyphs, &diag);
}

/// Invariant failures print the reproducer plus the IR text (never
/// pixels), then fail.
fn failWithSrc(src: []const u8, l: zatex.ir.Layout, e: anyerror) anyerror {
    var tbuf: [2048]u8 = undefined;
    std.debug.print("\ninvariant failed on: {s}\n  ir: {s}\n", .{ src, inv.layoutText(l, &tbuf) });
    return e;
}

test "grammar fuzz: totality and invariants over nested constructs" {
    var prng = std.Random.DefaultPrng.init(seed);
    var g = Gen{ .rnd = prng.random() };
    var n_ok: usize = 0;
    var n_cap: usize = 0;
    var n_skip: usize = 0;
    var i: usize = 0;
    while (i < 1500) : (i += 1) {
        var buf: [512]u8 = undefined;
        const src = g.gen(3, &buf) orelse {
            n_skip += 1;
            continue;
        };
        // Inline and display: limit placement and sizing both run.
        // `\tag` is display-gated by design (KaTeX rejects it in text
        // mode), so tagged formulas only run display; the text-mode
        // rejection is pinned by sweep rows and unit tests instead.
        for ([_]bool{ false, true }) |display| {
            if (!display and std.mem.indexOf(u8, src, "\\tag") != null) continue;
            var ra: [128]zatex.ir.Run = undefined;
            var la: [32]zatex.ir.Rule = undefined;
            var ga: [2048]u16 = undefined;
            var rb: [128]zatex.ir.Run = undefined;
            var lb: [32]zatex.ir.Rule = undefined;
            var gb: [2048]u16 = undefined;
            const r1 = layoutOnce(src, display, &ra, &la, &ga);
            const r2 = layoutOnce(src, display, &rb, &lb, &gb);
            const opts: zatex.LayoutOptions = .{ .display_mode = display };
            if (r1) |l1| {
                // Totality: the second run agrees.
                const l2 = try r2;
                inv.expectSameLayout(l1, l2) catch |e| {
                    return failWithSrc(src, l1, e);
                };
                inv.expectNonNegative(l1) catch |e| {
                    return failWithSrc(src, l1, e);
                };
                inv.expectContained(l1) catch |e| {
                    return failWithSrc(src, l1, e);
                };
                // The MathML emitter is total on the same input too.
                var ma: [4096]u8 = undefined;
                var mb: [4096]u8 = undefined;
                const m1 = try zatex_mathml.render(src, opts, &ma);
                const m2 = try zatex_mathml.render(src, opts, &mb);
                try std.testing.expectEqualStrings(m1, m2);
                n_ok += 1;
            } else |e1| {
                // Honest caps are expected outcomes; anything else (in
                // particular Invalid on grammar-valid input) fails loudly
                // with the reproducer attached.
                if (e1 == error.Invalid) {
                    std.debug.print("\nfuzz Invalid on grammar input: {s}\n", .{src});
                    return error.TestUnexpectedResult;
                }
                try std.testing.expectError(e1, r2);
                n_cap += 1;
            }
        }
    }
    std.debug.print("\nfuzz: {d} ok, {d} cap-limited, {d} over-budget skips\n", .{ n_ok, n_cap, n_skip });
    try std.testing.expect(n_ok > 2400);
}

test "grammar fuzz: sqrt nesting grows monotonically" {
    // Each level owns its source and output buffers; wrapping never
    // shrinks the ink box.
    const fixed = [_][]const u8{ "x", "x+y", "\\frac{a}{b}" };
    for (fixed) |b0| {
        var nest: Nest = .{};
        nest.push(b0) catch continue;
        var d: u8 = 0;
        while (d < 3) : (d += 1) {
            nest.wrapSqrt() catch continue;
        }
        try nest.expectGrown();
    }
    var prng = std.Random.DefaultPrng.init(seed ^ 0x9e37);
    var g = Gen{ .rnd = prng.random() };
    var k: usize = 0;
    while (k < 20) : (k += 1) {
        var bbuf: [512]u8 = undefined;
        const base = g.gen(1, &bbuf) orelse continue;
        // Tagged bases only lay out in display mode (this nest is
        // text-mode); the fuzz loop above covers them.
        if (std.mem.indexOf(u8, base, "\\tag") != null) continue;
        // Copy out of the scratch buffer: levels below borrow it.
        var nest: Nest = .{};
        nest.push(base) catch continue;
        nest.wrapSqrt() catch continue;
        nest.wrapSqrt() catch continue;
        try nest.expectGrown();
    }
}

const Nest = struct {
    srcs: [4][512]u8 = undefined,
    lens: [4]usize = .{ 0, 0, 0, 0 },
    top: usize = 0,
    runs: [4][128]zatex.ir.Run = undefined,
    rules: [4][32]zatex.ir.Rule = undefined,
    glyphs: [4][2048]u16 = undefined,

    fn push(self: *Nest, src: []const u8) !void {
        if (src.len > self.srcs[0].len) return error.NoSpace;
        @memcpy(self.srcs[0][0..src.len], src);
        self.lens[0] = src.len;
        self.top = 1;
    }

    fn wrapSqrt(self: *Nest) !void {
        if (self.top >= self.srcs.len) return error.NoSpace;
        const prev = self.srcs[self.top - 1][0..self.lens[self.top - 1]];
        const dst = &self.srcs[self.top];
        var pos: usize = 0;
        for ([_][]const u8{ "\\sqrt{", prev, "}" }) |s| {
            if (pos + s.len > dst.len) return error.NoSpace;
            @memcpy(dst[pos..][0..s.len], s);
            pos += s.len;
        }
        self.lens[self.top] = pos;
        self.top += 1;
    }

    fn expectGrown(self: *Nest) !void {
        var lays: [4]zatex.ir.Layout = undefined;
        var k: usize = 0;
        while (k < self.top) : (k += 1) {
            lays[k] = try layoutOnce(
                self.srcs[k][0..self.lens[k]],
                false,
                &self.runs[k],
                &self.rules[k],
                &self.glyphs[k],
            );
            try inv.expectNonNegative(lays[k]);
            try inv.expectContained(lays[k]);
            if (k > 0) try inv.expectGrowsOrEqual(lays[k - 1], lays[k]);
        }
    }
};

test "grammar fuzz: flat hlists keep one baseline" {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x51f7);
    var g = Gen{ .rnd = prng.random() };
    var checked: usize = 0;
    var i: usize = 0;
    while (i < 300) : (i += 1) {
        var buf: [256]u8 = undefined;
        const src = g.flat(&buf) orelse continue;
        var runs: [64]zatex.ir.Run = undefined;
        var rules: [8]zatex.ir.Rule = undefined;
        var glyphs: [512]u16 = undefined;
        const l = try layoutOnce(src, false, &runs, &rules, &glyphs);
        try inv.expectNonNegative(l);
        if (l.runs.len > 0) {
            const y0 = l.runs[0].baseline_y;
            for (l.runs) |r| try std.testing.expectEqual(y0, r.baseline_y);
            checked += 1;
        }
    }
    try std.testing.expect(checked > 250);
}

test "caps honesty: TooLong, TooDeep, ExpansionLimit, NoSpace are exact" {
    // contract caps, referenced by name (never magic numbers here).
    var big: [zatex.max_input_len + 1]u8 = .{'x'} ** (zatex.max_input_len + 1);
    var runs: [8]zatex.ir.Run = undefined;
    var rules: [4]zatex.ir.Rule = undefined;
    var glyphs: [32]u16 = undefined;
    try std.testing.expectError(error.TooLong, layoutOnce(&big, false, &runs, &rules, &glyphs));
    var deep: [zatex.max_nesting_depth + 8]u8 = undefined;
    @memset(&deep, '{');
    try std.testing.expectError(error.TooDeep, layoutOnce(&deep, false, &runs, &rules, &glyphs));
    try std.testing.expectError(error.ExpansionLimit, layoutOnce("\\def\\a{\\a}\\a", false, &runs, &rules, &glyphs));
    // max_expand parity: the counter matches KaTeX's default budget.
    try std.testing.expectEqual(@as(u32, 1000), zatex.max_expand);
    var runs1: [1]zatex.ir.Run = undefined;
    var rules8: [8]zatex.ir.Rule = undefined;
    var glyphs64: [64]u16 = undefined;
    try std.testing.expectError(
        error.NoSpace,
        layoutOnce("\\frac{a}{b}+x", false, &runs1, &rules8, &glyphs64),
    );
}

/// Const-safe single-font `MetricsProvider` backed by `otmath.Font` +
/// optional `cff.CffFont` (mirrors `FileProvider` without extra module
/// edges so `fuzz` stays self-contained).
const FontBackedProvider = struct {
    font: otmath.Font,
    outlines: ?cff.CffFont,

    fn init(bytes: []const u8) !FontBackedProvider {
        return .{
            .font = try otmath.load(bytes),
            .outlines = cff.load(bytes) catch null,
        };
    }

    fn provider(self: *const FontBackedProvider) zatex.MetricsProvider {
        return .{
            .ctx = @ptrCast(self),
            .glyphId = glyphIdCb,
            .advance = advanceCb,
            .ruleThickness = ruleThicknessCb,
            .extents = extentsCb,
            .glyphVariant = variantCb,
            .italicCorrection = italicCb,
            .kernCorrection = kernCb,
            .inkBounds = inkCb,
        };
    }

    fn glyphIdCb(ctx: *const anyopaque, _: u16, cp: u21) u16 {
        const self: *const FontBackedProvider = @ptrCast(@alignCast(ctx));
        return otmath.glyphId(self.font, cp) catch 0;
    }

    fn advanceCb(ctx: *const anyopaque, _: u16, gid: u16) i32 {
        const self: *const FontBackedProvider = @ptrCast(@alignCast(ctx));
        const raw = otmath.advance(self.font, gid) catch return 500;
        return cff.scale1000(self.font.upm, raw);
    }

    fn ruleThicknessCb(ctx: *const anyopaque, _: u16, kind: zatex.RuleKind) i32 {
        const self: *const FontBackedProvider = @ptrCast(@alignCast(ctx));
        const c: otmath.Const = switch (kind) {
            .fraction_bar => .frac_rule,
            .radical => .radical_rule,
            .overline => .overbar_rule,
            .underline => .underbar_rule,
        };
        const raw = otmath.constant(self.font, c) catch return 40;
        return cff.scale1000(self.font.upm, raw);
    }

    fn extentsCb(ctx: *const anyopaque, _: u16, gid: u16) [2]i32 {
        const self: *const FontBackedProvider = @ptrCast(@alignCast(ctx));
        if (self.outlines) |*cf| {
            var scratch: [512]cff.Seg = undefined;
            return cff.extents1000(cf, self.font.upm, gid, &scratch);
        }
        return .{ 700, 250 };
    }

    fn variantCb(ctx: *const anyopaque, _: u16, gid: u16, min_adv: i32) u16 {
        const self: *const FontBackedProvider = @ptrCast(@alignCast(ctx));
        return otmath.vertVariant(self.font, gid, min_adv) catch gid;
    }

    fn italicCb(ctx: *const anyopaque, _: u16, gid: u16) i32 {
        const self: *const FontBackedProvider = @ptrCast(@alignCast(ctx));
        const raw = otmath.italicCorrection(self.font, gid) catch return 0;
        return cff.scale1000(self.font.upm, raw);
    }

    fn kernCb(ctx: *const anyopaque, _: u16, gid: u16, height: i32, corner: zatex.contract.KernCorner) i32 {
        const self: *const FontBackedProvider = @ptrCast(@alignCast(ctx));
        const c: otmath.KernCorner = switch (corner) {
            .top_right => .top_right,
            .top_left => .top_left,
            .bottom_right => .bottom_right,
            .bottom_left => .bottom_left,
        };
        const raw = otmath.kernCorrection(self.font, gid, height, c) catch return 0;
        return cff.scale1000(self.font.upm, raw);
    }

    fn inkCb(ctx: *const anyopaque, _: u16, gid: u16) [4]i32 {
        const self: *const FontBackedProvider = @ptrCast(@alignCast(ctx));
        if (self.outlines) |*cf| {
            var scratch: [512]cff.Seg = undefined;
            return cff.inkBounds1000(cf, self.font.upm, gid, &scratch);
        }
        return .{ 0, 0, 0, 0 };
    }
};

fn tryLoadFixtureFont(alloc: std.mem.Allocator) ?[]u8 {
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const candidates = [_][]const u8{
        "fixtures/fonts/latinmodern-math.otf",
        "packages/zatex/fixtures/fonts/latinmodern-math.otf",
    };
    for (candidates) |path| {
        if (std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, alloc, .limited(4 * 1024 * 1024))) |bytes| {
            return bytes;
        } else |_| {}
    }
    return null;
}

/// Exercise `layoutDiag` (both modes) and `zatex_mathml.render` on arbitrary
/// untrusted bytes, asserting totality (never panic/hang) and determinism.
fn fuzzRawInput(src: []const u8) !void {
    for ([_]bool{ false, true }) |display| {
        var ra: [256]zatex.ir.Run = undefined;
        var la: [64]zatex.ir.Rule = undefined;
        var ga: [2048]u16 = undefined;
        var rb: [256]zatex.ir.Run = undefined;
        var lb: [64]zatex.ir.Rule = undefined;
        var gb: [2048]u16 = undefined;
        const r1 = layoutOnce(src, display, &ra, &la, &ga);
        const r2 = layoutOnce(src, display, &rb, &lb, &gb);
        if (r1) |l1| {
            const l2 = try r2;
            try inv.expectSameLayout(l1, l2);
        } else |e1| {
            try std.testing.expectError(e1, r2);
        }

        const opts: zatex.LayoutOptions = .{ .display_mode = display };
        var ma: [4096]u8 = undefined;
        var mb: [4096]u8 = undefined;
        const m1 = zatex_mathml.render(src, opts, &ma);
        const m2 = zatex_mathml.render(src, opts, &mb);
        if (m1) |s1| {
            const s2 = try m2;
            try std.testing.expectEqualStrings(s1, s2);
        } else |e1| {
            try std.testing.expectError(e1, m2);
        }
    }
}

test "raw-byte and malformed-input fuzz: zero panics, crashes, or hangs" {
    var prng = std.Random.DefaultPrng.init(seed ^ 0xB7E15162);
    const rnd = prng.random();

    // 1. Pure random byte streams of varying lengths (0..256).
    var buf: [256]u8 = undefined;
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        const len = rnd.uintLessThan(usize, buf.len + 1);
        rnd.bytes(buf[0..len]);
        try fuzzRawInput(buf[0..len]);
    }

    // 2. Malformed UTF-8 sequences (lone continuations, overlongs, surrogates,
    //    truncated multi-byte sequences, 0xFE/0xFF, NULs) standalone and inside TeX.
    const bad_utf8 = [_][]const u8{
        "\x80",
        "\xBF\x80\x81",
        "\xC0\xAF", // overlong '/'
        "\xC1\xBF", // overlong
        "\xE0\x80\xAF", // 3-byte overlong
        "\xED\xA0\x80", // UTF-16 high surrogate U+D800
        "\xED\xBF\xBF", // UTF-16 low surrogate U+DFFF
        "\xF0\x80\x80\x80", // 4-byte overlong NUL
        "\xF4\x90\x80\x80", // > U+10FFFF
        "\xC2", // truncated 2-byte
        "\xE2\x82", // truncated 3-byte
        "\xF0\x9F\x98", // truncated 4-byte
        "\xFE\xFF",
        "\x00\x00x+\x00y",
        "\\text{\x80\xC0\xAF\xED\xA0\x80\xFE\xFF}",
        "\\mathrm{\xE2\x82}",
        "\\frac{\xF0\x9F\x98}{\xBF}",
        "\\sqrt{\xC1\xBFx}",
        "\\\x80",
        "\\\xFF\xFE",
    };
    for (bad_utf8) |case| try fuzzRawInput(case);

    // 3. Repeated \bf / \color / \displaystyle / \long chains.
    const chains = [_][]const u8{
        "\\bf " ** 64 ++ "x",
        "\\color{red}" ** 64 ++ "x",
        "\\displaystyle " ** 64 ++ "\\frac{a}{b}",
        "\\long" ** 64 ++ "\\def\\a{x}\\a",
        "\\long\\long\\long\\def\\a#1{#1}\\a{y}",
        "\\bf\\it\\rm\\color{blue}\\displaystyle\\textstyle\\scriptstyle\\scriptscriptstyle " ** 16 ++ "x+y",
        "{\\bf " ** 40 ++ "x" ++ "}" ** 40,
        "{\\color{red}" ** 40 ++ "x" ++ "}" ** 40,
    };
    for (chains) |case| try fuzzRawInput(case);

    // 4. 8-arg and 9-arg macros (valid, nested, and malformed).
    const macro_cases = [_][]const u8{
        "\\def\\f#1#2#3#4#5#6#7#8{#1#2#3#4#5#6#7#8}\\f12345678",
        "\\def\\g#1#2#3#4#5#6#7#8#9{#9#8#7#6#5#4#3#2#1}\\g123456789",
        "\\def\\g#1#2#3#4#5#6#7#8#9{\\frac{#1+#2+#3+#4}{#5+#6+#7+#8+#9}}\\g{a}{b}{c}{d}{e}{f}{g}{h}{i}",
        "\\newcommand{\\h}[9]{#1+#2+#3+#4+#5+#6+#7+#8+#9}\\h123456789",
        "\\newcommand{\\k}[8]{#8#7#6#5#4#3#2#1}\\k{a}{b}{c}{d}{e}{f}{g}{h}",
        "\\def\\g#1#2#3#4#5#6#7#8#9{#9}\\g123", // missing args
        "\\def\\bad#0{#0}\\bad",
        "\\def\\bad#1#2#3#4#5#6#7#8#9#10{#1}\\bad",
        "\\def\\rec#1#2#3#4#5#6#7#8#9{\\rec{#2}{#3}{#4}{#5}{#6}{#7}{#8}{#9}{#1}}\\rec123456789",
    };
    for (macro_cases) |case| try fuzzRawInput(case);

    // 5. Huge / extreme \rule dimensions (note: 20-digit dims currently hit
    //    i64 overflow in parse.zig:dimenFromBytes; reported separately).
    const rule_cases = [_][]const u8{
        "\\rule{999999em}{999999em}",
        "\\rule{1000000pt}{1000000pt}",
        "\\rule[-999999em]{999999em}{999999em}",
        "\\rule[999999em]{1em}{1em}",
        "\\rule{999999999em}{1em}",
        "\\rule{1em}{999999999em}",
        "\\rule{0em}{0em}",
        "\\rule{-5em}{-5em}",
        "\\rule{1e9em}{1e9em}",
        "\\rule{999999mu}{999999ex}",
    };
    for (rule_cases) |case| try fuzzRawInput(case);
}

fn exerciseFontQueries(bytes: []const u8) void {
    if (otmath.load(bytes)) |f| {
        const probe_cps = [_]u21{ 'x', 'A', 0x2211, 0x03B1, 0x20D7, 0x1D44E, 0xFFFF };
        for (probe_cps) |cp| {
            const gid = otmath.glyphId(f, cp) catch 0;
            _ = otmath.advance(f, gid) catch 0;
            _ = otmath.vertVariant(f, gid, 2000) catch gid;
            _ = otmath.italicCorrection(f, gid) catch 0;
            _ = otmath.kernCorrection(f, gid, 500, .top_right) catch 0;
            _ = otmath.glyfBounds(f, gid) catch .{ 0, 0, 0, 0 };
        }
        _ = otmath.constant(f, .axis_height) catch 0;
        _ = otmath.constant(f, .frac_rule) catch 0;
        _ = otmath.constant(f, .radical_rule) catch 0;
    } else |_| {}

    if (cff.load(bytes)) |cf| {
        var scratch: [256]cff.Seg = undefined;
        const probe_gids = [_]u16{ 0, 1, 2, 10, 42, 65535 };
        for (probe_gids) |gid| {
            _ = cff.outline(&cf, gid, &scratch) catch {};
            _ = cff.extents1000(&cf, 1000, gid, &scratch);
            _ = cff.inkBounds1000(&cf, 1000, gid, &scratch);
        }
    } else |_| {}
}

test "font parser fuzz: mutated OTF/CFF buffers never panic" {
    var prng = std.Random.DefaultPrng.init(seed ^ 0xCFF07F01);
    const rnd = prng.random();

    // 1. Pure random buffers of lengths 0..512.
    var rbuf: [512]u8 = undefined;
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        const len = rnd.uintLessThan(usize, rbuf.len + 1);
        rnd.bytes(rbuf[0..len]);
        exerciseFontQueries(rbuf[0..len]);
    }

    // 2. Synthetic SFNT headers with fuzzed table directory entries.
    var sbuf: [512]u8 = undefined;
    i = 0;
    while (i < 100) : (i += 1) {
        rnd.bytes(&sbuf);
        const otto = (i & 1) == 0;
        if (otto) {
            @memcpy(sbuf[0..4], "OTTO");
        } else {
            @memcpy(sbuf[0..4], "\x00\x01\x00\x00");
        }
        const ntables: u16 = 1 + rnd.uintLessThan(u16, 8);
        sbuf[4] = @intCast(ntables >> 8);
        sbuf[5] = @intCast(ntables & 0xFF);
        const tags = [_][4]u8{ "head".*, "maxp".*, "cmap".*, "hmtx".*, "MATH".*, "CFF ".*, "loca".*, "glyf".* };
        var t: usize = 0;
        while (t < ntables and 12 + (t + 1) * 16 <= sbuf.len) : (t += 1) {
            const base = 12 + t * 16;
            @memcpy(sbuf[base .. base + 4], &tags[t % tags.len]);
        }
        const len = 12 + rnd.uintLessThan(usize, sbuf.len - 11);
        exerciseFontQueries(sbuf[0..len]);
    }

    // 3. Mutated real OTF/CFF font (latinmodern-math.otf) when fixture is present.
    if (tryLoadFixtureFont(std.testing.allocator)) |orig| {
        defer std.testing.allocator.free(orig);

        // Truncations across header, directory, and body boundaries.
        const truncs = [_]usize{ 0, 4, 12, 64, 256, 4096, orig.len / 2, orig.len -| 1 };
        for (truncs) |tlen| {
            exerciseFontQueries(orig[0..@min(tlen, orig.len)]);
        }

        // Targeted and random byte mutations on a writable copy.
        const copy = try std.testing.allocator.alloc(u8, orig.len);
        defer std.testing.allocator.free(copy);
        var m: usize = 0;
        while (m < 100) : (m += 1) {
            @memcpy(copy, orig);
            // Mutate 1..16 bytes, biasing half the mutations toward header/directory.
            const nmut = 1 + rnd.uintLessThan(usize, 16);
            var k: usize = 0;
            while (k < nmut) : (k += 1) {
                const off = if (k == 0 and (m & 1) == 0)
                    rnd.uintLessThan(usize, @min(@as(usize, 512), copy.len))
                else
                    rnd.uintLessThan(usize, copy.len);
                copy[off] ^= @as(u8, 1) << rnd.int(u3);
            }
            exerciseFontQueries(copy);
        }
    }
}

test "multi-threaded concurrency stress: shared const provider is race-free and deterministic" {
    const corpus = [_]struct { src: []const u8, display: bool }{
        .{ .src = "x+y=z", .display = false },
        .{ .src = "\\frac{-b\\pm\\sqrt{b^2-4ac}}{2a}", .display = true },
        .{ .src = "\\sum_{i=1}^{n} i^2 = \\frac{n(n+1)(2n+1)}{6}", .display = true },
        .{ .src = "\\int_{0}^{\\infty} e^{-x^2}\\,dx = \\frac{\\sqrt{\\pi}}{2}", .display = true },
        .{ .src = "\\left(\\begin{matrix} a & b \\\\ c & d \\end{matrix}\\right)", .display = true },
        .{ .src = "\\overbrace{x+y+z}^{3} + \\underline{\\overline{\\alpha_i^2}}", .display = false },
        .{ .src = "\\tilde{M} + \\hat{x} + \\vec{v} + \\color{red}{\\mathbf{A}}", .display = false },
        .{ .src = "\\def\\sq#1{#1^2}\\sq{a}+\\sq{b}=\\sq{c}", .display = false },
        .{ .src = "\\cancel{x+y} + \\sqrt[3]{\\frac{1}{n}}", .display = true },
        .{ .src = "\\lim_{x\\to 0}\\frac{\\sin x}{x} = 1", .display = true },
    };

    // Load real latinmodern-math.otf into a single const FontBackedProvider
    // when available, falling back to stubProvider() otherwise.
    const font_bytes = tryLoadFixtureFont(std.testing.allocator);
    defer if (font_bytes) |b| std.testing.allocator.free(b);
    const maybe_fp: ?FontBackedProvider = if (font_bytes) |b|
        (FontBackedProvider.init(b) catch null)
    else
        null;
    const prov: zatex.MetricsProvider = if (maybe_fp) |*fp| fp.provider() else stubProvider();

    // Compute reference layouts on the main thread.
    const RefSlot = struct {
        runs: [256]zatex.ir.Run = undefined,
        rules: [64]zatex.ir.Rule = undefined,
        glyphs: [2048]u16 = undefined,
        layout: zatex.ir.Layout = undefined,
    };
    var refs: [corpus.len]RefSlot = undefined;
    for (corpus, 0..) |c, idx| {
        refs[idx].layout = try zatex.layoutFull(
            c.src,
            .{ .display_mode = c.display },
            prov,
            &refs[idx].runs,
            &refs[idx].rules,
            &refs[idx].glyphs,
        );
    }

    const WorkerCtx = struct {
        prov: zatex.MetricsProvider,
        refs: *const [corpus.len]RefSlot,
        err: ?anyerror = null,
    };

    const workerFn = struct {
        fn run(ctx: *WorkerCtx, tid: usize) void {
            var runs: [256]zatex.ir.Run = undefined;
            var rules: [64]zatex.ir.Rule = undefined;
            var glyphs: [2048]u16 = undefined;
            var iter: usize = 0;
            while (iter < 50) : (iter += 1) {
                for (corpus, 0..) |c, idx| {
                    const opts: zatex.LayoutOptions = .{ .display_mode = c.display };
                    const lay = if (((iter + tid + idx) & 1) == 0)
                        zatex.layoutFull(c.src, opts, ctx.prov, &runs, &rules, &glyphs)
                    else blk: {
                        var diag = zatex.Diag.empty();
                        break :blk zatex.layoutDiag(c.src, opts, ctx.prov, &runs, &rules, &glyphs, &diag);
                    };
                    const actual = lay catch |e| {
                        ctx.err = e;
                        return;
                    };
                    inv.expectSameLayout(ctx.refs[idx].layout, actual) catch |e| {
                        ctx.err = e;
                        return;
                    };
                }
            }
        }
    }.run;

    const n_threads = 4;
    var ctxs: [n_threads]WorkerCtx = undefined;
    var threads: [n_threads]std.Thread = undefined;
    for (0..n_threads) |t| {
        ctxs[t] = .{ .prov = prov, .refs = &refs };
        threads[t] = try std.Thread.spawn(.{}, workerFn, .{ &ctxs[t], t });
    }
    for (0..n_threads) |t| {
        threads[t].join();
        if (ctxs[t].err) |e| return e;
    }
}
