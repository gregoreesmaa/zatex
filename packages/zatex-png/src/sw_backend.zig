//! Pure-Zig software backend: the portable endgame for every OS
//! without a native text stack. Glyph outlines come from the font file
//! itself (the shared `cff` module: CFF/Type2 interpreter), coverage
//! from a scanline rasterizer (`sw_raster.zig`), PNG from
//! `std.compress.flate` (`sw_png.zig`). Zero host dependencies beyond
//! libc (for `malloc`, already linked): no FreeType, no fontconfig, no
//! DirectWrite.
//!
//! Canvas convention matches the interface: caller floats in pixels,
//! origin bottom-left, y-up. CFF outlines are natively y-up, so glyph
//! origins map directly (the core-to-canvas flip still lives in
//! portable `render.zig`, which feeds this backend bottom-left
//! coordinates like every other backend).
const std = @import("std");
const cff = @import("cff");
const sw_raster = @import("sw_raster.zig");
const sw_png = @import("sw_png.zig");

/// Segments reused across glyphs of one canvas: 512 holds every
/// fixture-stack glyph (worst is 164 segs across all 15 loadable
/// faces, 3x headroom — pinned by the test below); overflow blanks
/// that glyph, exactly like the measure path (extents/ink use the
/// same 512 budget), so layout and pixels stay consistent.
/// Flattened lines per glyph draw (same policy as segments): 8192
/// holds the worst fixture glyph even at the CLI's `--px 512` max
/// with a 16x brace stretch plus shear (5219 measured, 1.5x
/// headroom); overflow truncates deterministically.
const SCRATCH_SEGS = 512;
const SCRATCH_LINES = 8192;

/// Glyph outline memo (issue #286): `drawGlyph` re-parses (`cff.outline`)
/// every glyph occurrence, so repeated glyphs re-pay the full CFF
/// charstring execution per occurrence. Entries memoize the parsed
/// FONT-UNIT segments (position- and transform-free — the interpreter
/// output depends only on the glyph), flattening and filling still run
/// per occurrence through the exact old code path, so pixels are
/// bit-identical with or without a hit. (Flattened device lines are
/// NOT memoized: curve subdivision rounds translation-dependently, so
/// translate-on-use would drift coverage by ulps.)
///
/// Bounded: at most `MAX_CACHED_GLYPHS` entries of at most
/// `MAX_CACHED_SEGS` segments each; further distinct glyphs evict the
/// oldest slot (ring) and re-parse on each use (old behavior, no worse).
/// Invalidated by construction on font/provider change: the cache lives
/// on the canvas, and a new font means a new render's canvas.
const MAX_CACHED_GLYPHS = 256;
const MAX_CACHED_SEGS = 2048;

const GlyphKey = struct {
    face: usize, // the `*const Font` identity (pointer bits)
    gid: u16,
};

/// Identity-hash context over the packed key bytes: the bits are
/// already the full comparison identity, so they hash raw.
const GlyphKeyCtx = struct {
    pub fn hash(_: GlyphKeyCtx, k: GlyphKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&k.face));
        h.update(std.mem.asBytes(&k.gid));
        return h.final();
    }
    pub fn eql(_: GlyphKeyCtx, a: GlyphKey, b: GlyphKey) bool {
        return a.face == b.face and a.gid == b.gid;
    }
};

const CachedGlyph = struct {
    segs: []cff.Seg, // owned, font-unit outline segments
};

pub const Font = struct {
    alloc: std.mem.Allocator,
    bytes: []u8,
    outlines: cff.CffFont,
    upm: u16,

    /// Open the font file for drawing. Advances still come from the
    /// portable `otmath` reader in `font.zig`; this handle draws glyphs
    /// and reports ink boxes from the same file's CFF outlines.
    pub fn load(alloc: std.mem.Allocator, path: []const u8, upm: u16) error{ FontLoad, OutOfMemory }!Font {
        var threaded = std.Io.Threaded.init(alloc, .{});
        defer threaded.deinit();
        const bytes = std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, alloc, .limited(32 * 1024 * 1024)) catch return error.FontLoad;
        errdefer alloc.free(bytes);
        const outlines = cff.load(bytes) catch return error.FontLoad;
        return .{ .alloc = alloc, .bytes = bytes, .outlines = outlines, .upm = upm };
    }

    pub fn close(self: *Font) void {
        self.alloc.free(self.bytes);
    }

    /// True ink extents from CFF outlines, scaled to core thousandths:
    /// [height_above, depth_below]. Blank or undecodable glyphs report
    /// [0, 0] (the rasterizer blanks them identically, so layout and
    /// pixels stay consistent with each other). Shared with the blessed
    /// file provider (issue #192): measure == draw by construction.
    pub fn extents1000(self: *const Font, glyph: u16) [2]i32 {
        var scratch: [512]cff.Seg = undefined;
        return cff.extents1000(&self.outlines, self.upm, glyph, &scratch);
    }

    /// True ink box from CFF outlines, y up from the baseline at 1000
    /// units, unclipped (v4 provider hook). Blank or undecodable
    /// glyphs report all zeros, which the core skips. Shared with the
    /// blessed file provider (issue #192).
    pub fn inkBounds1000(self: *const Font, glyph: u16) [4]i32 {
        var scratch: [512]cff.Seg = undefined;
        return cff.inkBounds1000(&self.outlines, self.upm, glyph, &scratch);
    }
};

pub const Canvas = struct {
    alloc: std.mem.Allocator,
    w: usize,
    h: usize,
    pixels: []u8, // top-left row-major RGBA
    fill: sw_raster.Color,
    segs: []cff.Seg,
    lines: []sw_raster.Line,
    row_cov: []f32,
    /// Glyph outline memo (issue #286): parsed font-unit segments per
    /// (face, gid), owned by the canvas. Entries are written on first
    /// draw; the table starts empty so canvases that never draw glyphs
    /// (rules-only formulas) pay nothing but the empty table header.
    glyphs: std.HashMap(GlyphKey, CachedGlyph, GlyphKeyCtx, 80),
    glyph_order: [MAX_CACHED_GLYPHS]GlyphKey = undefined,
    nglyphs: usize = 0,
    /// Counting hooks for the miss/hit test below (`parse_count`
    /// increments on every `cff.outline`, including uncached sizes).
    parse_count: u64 = 0,
    hit_count: u64 = 0,
    /// Backend-run count for the face-partition test in `render.zig`
    /// (one `beginRun` per face group, not per intrusion).
    run_count: u64 = 0,

    pub fn create(w: usize, h: usize) error{RenderInit}!Canvas {
        const alloc = std.heap.c_allocator;
        // White by construction (issue #285): the only caller
        // (`render.zig`) clears every canvas to white before drawing,
        // so start cleared — one memset instead of memset + a
        // full-image `fillRect`. `render.zig` keeps its explicit
        // clear (backends with undefined init, e.g. CoreGraphics,
        // still need it); here it takes the cheap integer-store
        // path, not a per-pixel blend.
        const pixels = alloc.alloc(u8, w * h * 4) catch return error.RenderInit;
        @memset(pixels, 255);
        errdefer alloc.free(pixels);
        const segs = alloc.alloc(cff.Seg, SCRATCH_SEGS) catch return error.RenderInit;
        errdefer alloc.free(segs);
        const lines = alloc.alloc(sw_raster.Line, SCRATCH_LINES) catch return error.RenderInit;
        errdefer alloc.free(lines);
        const row_cov = alloc.alloc(f32, w) catch return error.RenderInit;
        return .{
            .alloc = alloc,
            .w = w,
            .h = h,
            .pixels = pixels,
            .fill = sw_raster.black,
            .segs = segs,
            .lines = lines,
            .row_cov = row_cov,
            .glyphs = std.HashMap(GlyphKey, CachedGlyph, GlyphKeyCtx, 80).init(alloc),
        };
    }

    pub fn clearFontCache(self: *Canvas) void {
        var it = self.glyphs.iterator();
        while (it.next()) |e| self.alloc.free(e.value_ptr.segs);
        self.glyphs.clearRetainingCapacity();
        self.nglyphs = 0;
    }

    pub fn close(self: *Canvas) void {
        self.clearFontCache();
        self.glyphs.deinit();
        self.alloc.free(self.pixels);
        self.alloc.free(self.segs);
        self.alloc.free(self.lines);
        self.alloc.free(self.row_cov);
    }

    pub fn setFill(self: *Canvas, r: f64, g: f64, b: f64, a: f64) void {
        self.fill = .{ .r = r, .g = g, .b = b, .a = a };
    }

    /// The software canvas keeps one paint state: strokes use the
    /// fill color (backends with split state, like Quartz, override
    /// this with a real stroke paint — see `cg_backend`).
    pub fn setStroke(self: *Canvas, r: f64, g: f64, b: f64, a: f64) void {
        self.setFill(r, g, b, a);
    }

    pub fn fillRect(self: *Canvas, x: f64, y: f64, w: f64, h: f64) void {
        sw_raster.fillRect(self.pixels, self.w, self.h, x, y, w, h, self.fill);
    }

    pub fn strokeLine(self: *Canvas, x0: f64, y0: f64, x1: f64, y1: f64, t: f64) void {
        sw_raster.strokeLine(self.pixels, self.w, self.h, x0, y0, x1, y1, t, self.fill);
    }

    pub fn beginRun(self: *Canvas, font: *const Font, size_px: f64, x_scale: f64, x_shear: f64, mirrored: bool) error{RenderInit}!Run {
        self.run_count += 1;
        return .{ .canvas = self, .font = font, .size_px = size_px, .x_scale = x_scale, .x_shear = x_shear, .mirrored = mirrored };
    }

    /// Write the canvas as 8-bit RGBA PNG to `out_path`.
    pub fn writePng(self: *Canvas, out_path: []const u8) error{PngWrite}!void {
        sw_png.writeRgba(self.alloc, out_path, self.w, self.h, self.pixels) catch return error.PngWrite;
    }
};

pub const Run = struct {
    canvas: *Canvas,
    font: *const Font,
    size_px: f64,
    /// Horizontal raster stretch (1 = identity): wide accents and
    /// brace spans (issues #31/#37).
    x_scale: f64,
    /// Faux-italic slant (0 = upright): dotless i/j lean (issue #77).
    x_shear: f64,
    /// Horizontally mirrored ink about the glyph origin
    /// (`\reflectbox`, issue #97): negated x-scale and slant flatten
    /// the outline into its mirror image (nonzero winding is
    /// sign-blind, so counters survive the flip).
    mirrored: bool,

    pub fn drawGlyph(self: *Run, glyph: u16, x: f64, y: f64) void {
        const c = self.canvas;
        const scale = self.size_px / @as(f64, @floatFromInt(self.font.upm));
        if (scale <= 0) return;
        // Shear is a dimensionless ratio (device px shift per device
        // px above the baseline), so it passes through unscaled.
        const mx: f64 = if (self.mirrored) -1 else 1;
        // Memo lookup (issue #286): parsed font-unit segments keyed by
        // (face, gid). On a hit the segments come from the cache;
        // flatten + fill below run unchanged, so hit pixels equal
        // fresh pixels bit for bit.
        const key = GlyphKey{ .face = @intFromPtr(self.font), .gid = glyph };
        const segs = if (c.glyphs.get(key)) |hit| blk: {
            c.hit_count += 1;
            break :blk hit.segs;
        } else blk: {
            c.parse_count += 1;
            const fresh = cff.outline(&self.font.outlines, glyph, c.segs) catch return;
            if (fresh.len == 0) return;
            if (fresh.len > MAX_CACHED_SEGS) {
                // Too large to memoize: draw uncached exactly like
                // before (deterministic blank-or-draw, no cache shed).
                break :blk fresh;
            }
            const owned = c.alloc.dupe(cff.Seg, fresh) catch break :blk fresh;
            // Oldest-slot ring eviction when the table is full: free
            // the victim's segments before reusing its key slot.
            if (c.glyphs.count() >= MAX_CACHED_GLYPHS) {
                const victim = c.glyph_order[c.nglyphs % MAX_CACHED_GLYPHS];
                if (c.glyphs.fetchRemove(victim)) |kv| c.alloc.free(kv.value.segs);
            }
            c.glyphs.put(key, .{ .segs = owned }) catch {
                // Memo skipped (OOM): free the dupe and still draw
                // from `fresh` — the cache only skips work, never
                // gates drawing.
                c.alloc.free(owned);
                break :blk fresh;
            };
            c.glyph_order[c.nglyphs % MAX_CACHED_GLYPHS] = key;
            c.nglyphs += 1;
            break :blk owned;
        };
        if (segs.len == 0) return;
        const lines = sw_raster.flatten(segs, mx * scale * self.x_scale, scale, x, y, mx * self.x_shear, c.lines);
        sw_raster.fillLines(c.pixels, c.w, c.h, lines, c.fill, c.row_cov);
    }

    pub fn end(self: *Run) void {
        _ = self;
    }
};

/// Fixture bytes for tests: `@embedFile` cannot leave the package and
/// the test runner makes no CWD promise, so tests read the vendored
/// fixture through the build-provided absolute path.
pub fn fixtureBytes(alloc: std.mem.Allocator) ![]u8 {
    const path = @import("build_options").fixture_font;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    return std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, alloc, .limited(32 * 1024 * 1024));
}

// The glyph memo (issue #286) caches parsed font-unit segments:
// repeated draws of the same (face, gid) must skip `cff.outline`
// across positions, sizes, mirrors, and shears (the cached segments
// are transform-free), distinct glyphs must miss, and the cached path
// must draw the same pixels as the fresh path.
test "glyph memo hits on repeats across transforms" {
    const alloc = std.testing.allocator;
    const bytes = try fixtureBytes(alloc);
    defer alloc.free(bytes);
    var font = Font{ .alloc = alloc, .bytes = bytes, .outlines = try cff.load(bytes), .upm = 1000 };
    var cv = try Canvas.create(64, 64);
    defer cv.close();

    // Find a drawable glyph.
    var gid: u16 = 1;
    while (gid < font.outlines.num_glyphs) : (gid += 1) {
        const segs = cff.outline(&font.outlines, gid, cv.segs) catch continue;
        if (segs.len > 0) break;
    }
    try std.testing.expect(gid < font.outlines.num_glyphs);

    var run = try cv.beginRun(&font, 24, 1, 0, false);
    const p0 = cv.parse_count;
    run.drawGlyph(gid, 8, 32);
    try std.testing.expectEqual(p0 + 1, cv.parse_count);
    // Repeat at another position: memo hit, no new parse.
    run.drawGlyph(gid, 24, 32);
    try std.testing.expectEqual(p0 + 1, cv.parse_count);
    try std.testing.expectEqual(@as(u64, 1), cv.hit_count);
    // Mirrors, sizes, and shears share the entry: the cached segments
    // are transform-free, only flatten inputs change.
    var mir = try cv.beginRun(&font, 24, 1, 0, true);
    mir.drawGlyph(gid, 40, 32);
    try std.testing.expectEqual(p0 + 1, cv.parse_count);
    mir.end();
    var run2 = try cv.beginRun(&font, 48, 1, 0, false);
    run2.drawGlyph(gid, 8, 32);
    try std.testing.expectEqual(p0 + 1, cv.parse_count);
    var run3 = try cv.beginRun(&font, 24, 1, 0.25, false);
    run3.drawGlyph(gid, 8, 32);
    try std.testing.expectEqual(p0 + 1, cv.parse_count);
    try std.testing.expectEqual(@as(u64, 4), cv.hit_count);
    // A distinct glyph misses.
    run.drawGlyph(gid + 1, 8, 32);
    try std.testing.expectEqual(p0 + 2, cv.parse_count);
    run.end();
    run2.end();
    run3.end();
}

test "glyph memo draws hit pixels identical to fresh pixels" {
    const alloc = std.testing.allocator;
    const bytes = try fixtureBytes(alloc);
    defer alloc.free(bytes);
    var font = Font{ .alloc = alloc, .bytes = bytes, .outlines = try cff.load(bytes), .upm = 1000 };
    var fresh = try Canvas.create(96, 96);
    defer fresh.close();
    var memo = try Canvas.create(96, 96);
    defer memo.close();

    var gid: u16 = 1;
    while (gid < font.outlines.num_glyphs) : (gid += 1) {
        const segs = cff.outline(&font.outlines, gid, fresh.segs) catch continue;
        if (segs.len > 0) break;
    }
    try std.testing.expect(gid < font.outlines.num_glyphs);

    // Fresh path: flatten-at-position (memo disabled by clearing the
    // table before each draw so every draw re-parses).
    var fr = try fresh.beginRun(&font, 32, 1, 0, false);
    const xs = [_]f64{ 6, 22, 38, 54 };
    for (xs) |x| {
        fresh.glyphs.clearRetainingCapacity();
        fresh.nglyphs = 0;
        fr.drawGlyph(gid, x, 48);
    }
    fr.end();
    // Memo path: first draw parses, the rest hit.
    var mr = try memo.beginRun(&font, 32, 1, 0, false);
    for (xs) |x| mr.drawGlyph(gid, x, 48);
    mr.end();
    try std.testing.expectEqual(@as(u64, 3), memo.hit_count);
    try std.testing.expectEqualSlices(u8, fresh.pixels, memo.pixels);
}

// Lives here (not in sw_raster.zig) because only this file's tests
// execute under `zig build test` (issue #106: sw_raster/sw_png test
// blocks are compiled but never run).
test "flatten shears ink right with height above baseline (issue #77)" {
    // Vertical stroke x=10 from the baseline (y=0) to y=100, drawn
    // with the baseline at oy=50: shear 0.25 leaves the base at
    // x=10 and moves the top to 10+0.25*100=35. Shear 0 is the
    // old path exactly.
    const seg = [_]cff.Seg{
        .{ .x = .{ 10, 0, 0, 10 }, .y = .{ 0, 0, 0, 100 }, .is_curve = false },
    };
    var out: [4]sw_raster.Line = undefined;
    const sheared = sw_raster.flatten(&seg, 1, 1, 0, 50, 0.25, &out);
    try std.testing.expectEqual(@as(usize, 1), sheared.len);
    try std.testing.expectEqual(@as(f32, 10), sheared[0].x0);
    try std.testing.expectEqual(@as(f32, 50), sheared[0].y0);
    try std.testing.expectEqual(@as(f32, 35), sheared[0].x1);
    try std.testing.expectEqual(@as(f32, 150), sheared[0].y1);
    const plain = sw_raster.flatten(&seg, 1, 1, 0, 50, 0, &out);
    try std.testing.expectEqual(@as(f32, 10), plain[0].x1);
    try std.testing.expectEqual(@as(f32, 150), plain[0].y1);
}

test "mirrored runs negate x-scale and slant about the origin (issue #97)" {
    // Asymmetric stroke (10,0)-(30,100), baseline at oy=50: negated
    // x-scale mirrors about ox (100-10=90, 100-30=70), and the
    // negated slant leans the top left (70-0.25*100=45).
    const seg = [_]cff.Seg{
        .{ .x = .{ 10, 0, 0, 30 }, .y = .{ 0, 0, 0, 100 }, .is_curve = false },
    };
    var out: [4]sw_raster.Line = undefined;
    const mir = sw_raster.flatten(&seg, -1, 1, 100, 50, -0.25, &out);
    try std.testing.expectEqual(@as(usize, 1), mir.len);
    try std.testing.expectEqual(@as(f32, 90), mir[0].x0);
    try std.testing.expectEqual(@as(f32, 50), mir[0].y0);
    try std.testing.expectEqual(@as(f32, 45), mir[0].x1);
    try std.testing.expectEqual(@as(f32, 150), mir[0].y1);
}

// extents1000 uses a 512-segment stack scratch: assert every fixture
// glyph's outline fits, so layout never silently shrinks a glyph whose
// rasterizer drew it fully. (`big` is the measuring stick, not a cap:
// it stays oversized so the bound is a real measurement.)
test "512 outline segments hold every fixture glyph" {
    const alloc = std.testing.allocator;
    const bytes = try fixtureBytes(alloc);
    defer alloc.free(bytes);
    const outlines = try cff.load(bytes);
    var scratch: [512]cff.Seg = undefined;
    var big: [1024]cff.Seg = undefined;
    var g: usize = 0;
    while (g < outlines.num_glyphs) : (g += 1) {
        const full = cff.outline(&outlines, @intCast(g), &big) catch continue;
        if (full.len > 512) std.debug.print("glyph {d} needs {d} segs\n", .{ g, full.len });
        try std.testing.expect(full.len <= 512);
        _ = try cff.outlineBbox(&outlines, @intCast(g), &scratch);
    }
}

// SCRATCH_LINES (8192) holds every fixture glyph's flattening even at
// the CLI's `--px 512` max with a 16x brace stretch plus shear (the
// absolute worst case; the default `--px 48` peaks at hundreds). The
// stick is heap-allocated so the bound is a real measurement, and the
// outline scratch is the production 512 (every glyph fits it per the
// test above, so flatten sees full paths here).
test "8192 flattened lines hold every fixture glyph at CLI extremes" {
    const alloc = std.testing.allocator;
    const bytes = try fixtureBytes(alloc);
    defer alloc.free(bytes);
    const outlines = try cff.load(bytes);
    var scratch: [512]cff.Seg = undefined;
    const stick = try alloc.alloc(sw_raster.Line, 16384);
    defer alloc.free(stick);
    // px per em, x-stretch, shear: default, max, and max with the
    // brace-span/shear extremes the backends support.
    const scales = [_]struct { px: f64, xs: f64, sh: f64 }{
        .{ .px = 48, .xs = 1, .sh = 0 },
        .{ .px = 512, .xs = 1, .sh = 0 },
        .{ .px = 512, .xs = 16, .sh = 0 },
        .{ .px = 512, .xs = 16, .sh = 0.5 },
        .{ .px = 512, .xs = 1, .sh = 0.5 },
    };
    for (scales) |sc| {
        var worst: usize = 0;
        var g: usize = 0;
        while (g < outlines.num_glyphs) : (g += 1) {
            const segs = cff.outline(&outlines, @intCast(g), &scratch) catch continue;
            if (segs.len == 0) continue;
            const s = sc.px / 1000.0;
            const lines = sw_raster.flatten(segs, s * sc.xs, s, 0, 0, sc.sh, stick);
            if (lines.len > worst) worst = lines.len;
        }
        if (worst > SCRATCH_LINES) std.debug.print("px={d} xs={d} sh={d}: worst {d} lines\n", .{ sc.px, sc.xs, sc.sh, worst });
        try std.testing.expect(worst <= SCRATCH_LINES);
    }
}

test "software extents agree with CoreText ink boxes" {
    // Host-only cross-check (CoreText exists only on Apple targets):
    // any systematic disagreement here shifts LAYOUT, not just pixels,
    // so investigate rather than tolerate. Skipped off-mac; the
    // dimension-equality corpus re-render covers determinism there.
    // The cg import lives inside the comptime branch so this test
    // compiles off-Apple, but on Apple hosts the branch IS taken and
    // the body is analyzed (hence emitted) in every test binary whose
    // import chain analyzes this file — not just this file's own
    // suite root. Zig analyzes an imported file's tests once its
    // declarations are referenced (issue #106): the render suite
    // reaches this file through renderToPng's backend.impl calls, so
    // its binary runs this test too. Every such binary must link the
    // Apple frameworks (see build.zig: the mod/render/sw/nmod test
    // modules link them on Apple whatever -Dbackend selects).
    if (comptime @import("builtin").os.tag != .macos) return error.SkipZigTest;
    if (comptime @import("builtin").os.tag == .macos) {
        const cg = @import("cg_backend.zig");
        const alloc = std.testing.allocator;
        const path = @import("build_options").fixture_font;
        var sw = try Font.load(alloc, path, 1000);
        defer sw.close();
        var cgf = try cg.Font.load(alloc, path, 1000);
        defer cgf.close();
        var worst_glyph: u16 = 0;
        var worst: i32 = 0;
        var over2: usize = 0;
        var g: u32 = 0;
        while (g < sw.outlines.num_glyphs) : (g += 1) {
            const glyph: u16 = @intCast(g);
            const a = sw.extents1000(glyph);
            const b = cgf.extents1000(glyph);
            const d0 = a[0] - b[0];
            const d1 = a[1] - b[1];
            const d: i32 = @max(if (d0 < 0) -d0 else d0, if (d1 < 0) -d1 else d1);
            if (d > worst) {
                worst = d;
                worst_glyph = glyph;
            }
            if (d > 2) over2 += 1;
        }
        std.debug.print("sw-vs-coretext extents: worst={d} (glyph {d}), rows>2: {d}/{d}\n", .{ worst, worst_glyph, over2, sw.outlines.num_glyphs });
        try std.testing.expect(over2 == 0);
    }
}

// The blessed file provider (issue #192) measures through the same
// shared conversion this backend draws with: every glyph's extents
// and ink agree bit-for-bit between layout metrics and pixels.
test "software backend agrees with the file provider bit-for-bit" {
    const fileprovider = @import("fileprovider");
    const alloc = std.testing.allocator;
    const bytes = try fixtureBytes(alloc);
    defer alloc.free(bytes);
    var fp = try fileprovider.FileProvider.init(bytes);
    const prov = fp.provider();
    var sw = try Font.load(alloc, @import("build_options").fixture_font, 1000);
    defer sw.close();
    // Single face, base 0: unified gids are file gids.
    var g: u32 = 0;
    while (g < sw.outlines.num_glyphs) : (g += 1) {
        const u: u16 = @intCast(g);
        try std.testing.expectEqual(sw.extents1000(u), prov.extents.?(prov.ctx, 0, u));
        try std.testing.expectEqual(sw.inkBounds1000(u), prov.inkBounds.?(prov.ctx, 0, u));
    }
}

test {
    // Issue #106: an imported file's tests never execute on their own
    // (the sw binary ran 8 = backend 4 + font 2 + raster 2, with the
    // `sw_png` round-trip absent). Reference every software-stack
    // module so this suite root runs their tests; the tests above run
    // as the root file itself. This block lives ONLY in suite roots
    // (this file, main.zig): it forces the helpers' tests into
    // analysis here. Other suite roots (render.zig) reach this file's
    // tests through ordinary decl references (backend.impl calls),
    // which is why they link the same frameworks (see build.zig).
    std.testing.refAllDecls(@import("cff"));
    std.testing.refAllDecls(@import("sw_raster.zig"));
    std.testing.refAllDecls(@import("sw_png.zig"));
}
