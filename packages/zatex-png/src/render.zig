//! IR -> pixels: one layout becomes one PNG. Positions come from the
//! core in font units (1000 = 1 em at the ambient size); this file only
//! scales them by px_per_em/1000 and draws — no layout math, ever.
//!
//! The context is y-flipped once, so all content is addressed in the
//! core's top-left-origin coordinates mapped through H - y.
const std = @import("std");
const zatex = @import("zatex");
const backend = @import("backend.zig");
const Font = @import("font.zig").Font;

pub const Error = error{
    RenderInit,
    PngWrite,
};

/// Single-slot canvas cache for batch renders (issue #284): creating
/// a canvas allocates pixels plus the fixed scratch (512 segs, 8192
/// lines, row coverage) per image; a corpus batch renders hundreds of
/// images and frees each one. The pool keeps the last canvas and
/// reuses it whenever the next image has exactly the same dimensions
/// (same formula shape at the same `--px`); on a size mismatch it
/// closes the cached canvas and creates a fresh one — identical to
/// the unpooled path. Reuse is pixel-exact: every render fills the
/// full canvas (background rect over w x h) before drawing, so no
/// stale pixel can survive a hit. Backend-generic (over
/// `backend.impl.Canvas`): backends without scratch (CoreGraphics)
/// still save the context alloc on a hit.
pub const CanvasPool = struct {
    cached: ?backend.impl.Canvas = null,
    w: usize = 0,
    h: usize = 0,
    font_id: u64 = 0,

    pub fn deinit(self: *CanvasPool) void {
        if (self.cached) |*c| c.close();
        self.cached = null;
        self.font_id = 0;
    }

    fn take(self: *CanvasPool, w: usize, h: usize, font_id: u64) error{RenderInit}!backend.impl.Canvas {
        if (self.cached) |c| {
            if (self.w == w and self.h == h) {
                var reused = c;
                self.cached = null;
                if (self.font_id != font_id) {
                    reused.clearFontCache();
                    self.font_id = font_id;
                }
                return reused;
            }
            var old = c;
            old.close();
            self.cached = null;
        }
        const fresh = try backend.impl.Canvas.create(w, h);
        self.w = w;
        self.h = h;
        self.font_id = font_id;
        return fresh;
    }

    fn give(self: *CanvasPool, canvas: backend.impl.Canvas, w: usize, h: usize, font_id: u64) void {
        std.debug.assert(self.cached == null);
        self.cached = canvas;
        self.w = w;
        self.h = h;
        self.font_id = font_id;
    }
};

/// Render `layout` (laid out with `font`'s provider, so advances agree)
/// to `out_path` at `px_per_em` pixels per em with `pad_px` padding.
/// Black on white, 8-bit RGBA PNG.
pub fn renderToPng(
    font: *const Font,
    layout: zatex.ir.Layout,
    px_per_em: u32,
    pad_px: u32,
    out_path: []const u8,
) Error!void {
    return renderToPngPooled(font, layout, px_per_em, pad_px, out_path, null);
}

/// `renderToPng` through a batch canvas pool (null disables pooling —
/// the single-render path). Pool hits render byte-identically: the
/// canvas is fully repainted every render, and a size mismatch
/// recreates instead of reusing.
pub fn renderToPngPooled(
    font: *const Font,
    layout: zatex.ir.Layout,
    px_per_em: u32,
    pad_px: u32,
    out_path: []const u8,
    pool: ?*CanvasPool,
) Error!void {
    const g = geometry(font, layout, px_per_em, pad_px);
    var canvas = if (pool) |p| try p.take(g.w, g.h, font.id) else try backend.impl.Canvas.create(g.w, g.h);
    defer {
        if (pool) |p| p.give(canvas, g.w, g.h, font.id) else canvas.close();
    }
    try renderInto(&canvas, font, layout, g);
    try canvas.writePng(out_path);
}

/// Canvas geometry for one render: dimensions plus the precomputed
/// viewport-fit terms (issue #71/#96 shifts, #270 rule fit). Factored
/// out of `renderToPng` so tests can drive a caller-owned canvas
/// through `renderInto` (issue #286: asserting backend-run counts).
const Geometry = struct {
    w: usize,
    h: usize,
    s: f64,
    pad: f64,
    shift: f64,
    pad_top: f64,
    H: f64,
    px_per_em: u32,
};

fn geometry(font: *const Font, layout: zatex.ir.Layout, px_per_em: u32, pad_px: u32) Geometry {
    const s: f64 = @as(f64, @floatFromInt(px_per_em)) / 1000.0;
    const pad: f64 = @floatFromInt(pad_px);
    // Overflow shifts (issues #71/#96, fused + memoized in #282): one
    // pass over runs/glyphs measures the leftmost ink edge (zero-width
    // overlaps like `\llap` place runs left of the origin, and a canvas
    // starting at 0 clips that ink while KaTeX shows the overflow) and
    // the rightmost ink past the advance width (e.g. `\minuso`'s rlap
    // circle). The per-render memo answers repeat glyphs without
    // re-querying the backend ink boxes. Only the left edge moves the
    // origin (a non-negative shift); the right edge widens the canvas
    // past advance+pad. Zeros keep every other bitmap bit-identical.
    var memo = GlyphMemo{};
    const query = fontQuery(font);
    const shifts = shiftUnits(&memo, query, layout.runs, layout.rules, layout.width);
    const shift: f64 = @as(f64, @floatFromInt(shifts.left)) * s;
    const rshift: f64 = @as(f64, @floatFromInt(shifts.right)) * s;
    const w: usize = @max(1, ceilU(@as(f64, @floatFromInt(layout.width)) * s + 2 * pad + shift + rshift));
    // Top/bottom rule fit (issue #270 review): diagonal cancel
    // strikes overhang the layout box by KaTeX's 0.2em pad (pinned
    // 0.18.7 `enclose.ts`), and a standalone bitmap must contain its
    // ink — KaTeX HTML overflows visibly instead of clipping. Rules
    // only (run ink is contained by construction); zero keeps every
    // other bitmap bit-identical.
    const top_units = topShiftUnits(layout.rules);
    const box_units: i64 = @as(i64, layout.height_above) + @as(i64, layout.depth_below);
    const bot_units = bottomShiftUnits(layout.rules, box_units);
    const top_px: f64 = @as(f64, @floatFromInt(top_units)) * s;
    const bot_px: f64 = @as(f64, @floatFromInt(bot_units)) * s;
    const pad_top: f64 = pad + top_px;
    const h: usize = @max(1, ceilU((@as(f64, @floatFromInt(layout.height_above)) +
        @as(f64, @floatFromInt(layout.depth_below))) * s + 2 * pad + top_px + bot_px));
    // The canvas is y-up (origin bottom-left), so every y-down layout
    // coordinate maps through H - y — glyph baselines and rule rects
    // alike. (On Quartz this means leaving the CTM untouched: flipping
    // it renders glyphs upside down.)
    const H: f64 = @floatFromInt(h);
    return .{ .w = w, .h = h, .s = s, .pad = pad, .shift = shift, .pad_top = pad_top, .H = H, .px_per_em = px_per_em };
}

/// Draw `layout` into a caller-owned canvas sized by `geometry` for
/// the same arguments (background + rules + runs; no layout math —
/// `g` carries every viewport term). `renderToPng` is the file-writing
/// wrapper; tests call this directly to observe backend counters.
fn renderInto(
    canvas: *backend.impl.Canvas,
    font: *const Font,
    layout: zatex.ir.Layout,
    g: Geometry,
) Error!void {
    const s = g.s;
    const pad = g.pad;
    const shift = g.shift;
    const pad_top = g.pad_top;
    const H = g.H;

    // Paint coalescing (issue #286): runs/rules sharing one paint draw
    // without re-setting it. The tracker starts empty so the first use
    // always sets; fill and stroke track separately (split-state
    // canvases like Quartz set each half only when ITS color changes,
    // single-state ones alias like before — the call count just drops).
    var paint = PaintTracker.empty();

    // White background, black ink.
    paint.setFill(canvas, 0xFFFFFFFF);
    canvas.fillRect(0, 0, @floatFromInt(g.w), @floatFromInt(g.h));
    paint.setFill(canvas, null);
    // Rules (fraction bars, vincula, colorbox backgrounds) are plain
    // filled rects, each in its own paint (issue #35). Diagonal
    // strikes (issue #107) stroke corner-to-corner across the same
    // rect instead: `up` from bottom-left, `down` from top-left.
    for (layout.rules) |r| {
        if (r.diag != .none) continue;
        const rx = @as(f64, @floatFromInt(r.x)) * s + pad + shift;
        const rw = @as(f64, @floatFromInt(r.w)) * s;
        const rh = @as(f64, @floatFromInt(r.h)) * s;
        const ry = ruleOriginY(r.y, r.h, s, pad_top, H);
        paint.setFill(canvas, r.color);
        canvas.fillRect(rx, ry, rw, rh);
    }

    // Runs: one backend run per (run size, face) group, glyph origins
    // stepped with the same integer advances the core measured, scaled
    // once to pixels. Grouping is a stable partition by face (issue
    // #286): the pen steps left-to-right through the glyphs once
    // (single `drawFace` per glyph), recording positions; faces then
    // draw in first-appearance order. Positions are face-independent
    // (unified advances), so every glyph lands exactly where the old
    // split loop put it — one `beginRun` per face instead of one per
    // intrusion. Runs never merge across colors, so one paint set per
    // run is exact (issue #35); faces inside a run share the run's.
    // Long runs process in bounded chunks (stack scratch per chunk),
    // the pen origin carrying across chunk boundaries.
    for (layout.runs) |run| {
        const px_size: f64 = @as(f64, @floatFromInt(run.size_units)) *
            @as(f64, @floatFromInt(g.px_per_em)) / 1000.0;
        if (px_size <= 0 or run.glyphs.len == 0) continue;
        // Raster stretch (issues #31/#37): the core lays out the
        // construction width and stamps the stretch factor; ink and
        // pen advances scale together so stepped origins stay exact.
        const sx: f64 = @as(f64, @floatFromInt(run.x_scale)) / 1000.0;
        // Faux-italic slant as a dimensionless ratio (issue #77).
        const sh: f64 = @as(f64, @floatFromInt(run.x_shear)) / 1000.0;
        paint.setFill(canvas, run.color);
        const base_y: f64 = glyphBaseY(run.baseline_y, s, pad_top, H);
        var x_units: i64 = run.x;
        var gi: usize = 0;
        while (gi < run.glyphs.len) {
            const n = @min(PARTITION_CHUNK, run.glyphs.len - gi);
            // Pass 1 (pen walk): step origins, resolve each glyph's
            // face once, record first-appearance face order.
            var order: [max_faces]FaceDraw = undefined;
            var nfaces: usize = 0;
            var face_of: [PARTITION_CHUNK]usize = undefined;
            var face_gid: [PARTITION_CHUNK]u16 = undefined;
            var pen: [PARTITION_CHUNK]f64 = undefined;
            var k: usize = 0;
            while (k < n) : (k += 1) {
                const gid = run.glyphs[gi + k];
                pen[k] = @as(f64, @floatFromInt(x_units)) * s + pad + shift;
                if (font.drawFace(gid)) |df| {
                    face_of[k] = faceIndexOf(order[0..nfaces], df.handle) orelse blk: {
                        // The shipped stacks cap at `fontstack.max_faces`
                        // (18) faces, well under `max_faces` slots; the
                        // assert documents the invariant.
                        std.debug.assert(nfaces < order.len);
                        order[nfaces] = .{ .handle = df.handle };
                        nfaces += 1;
                        break :blk nfaces - 1;
                    };
                    face_gid[k] = df.gid;
                } else {
                    // Unowned id (no face loaded it): still step the
                    // pen; nothing draws.
                    face_of[k] = null_face;
                }
                const step: i64 = @divTrunc(
                    @as(i64, font.advance1000(gid)) * @as(i64, run.size_units),
                    1000,
                );
                // Identity scales step exactly as before.
                x_units += @divTrunc(step * @as(i64, run.x_scale), 1000);
            }
            // Pass 2 (draw): one backend run per face, glyphs in chunk
            // order (stable partition — same relative order per face).
            for (order[0..nfaces]) |fd| {
                var rf = try canvas.beginRun(fd.handle, px_size, sx, sh, run.mirrored);
                var j: usize = 0;
                while (j < n) : (j += 1) {
                    const fi = face_of[j];
                    if (fi != null_face and order[fi].handle == fd.handle) rf.drawGlyph(face_gid[j], pen[j], base_y);
                }
                rf.end();
            }
            gi += n;
        }
    }

    // Cancel strikes paint over the body (pinned 0.18.7 `enclose.ts`:
    // "Write the \cancel stroke on top of inner"); rect rules never
    // overlap ink and stay underneath.
    for (layout.rules) |r| {
        if (r.diag == .none) continue;
        const rx = @as(f64, @floatFromInt(r.x)) * s + pad + shift;
        const rw = @as(f64, @floatFromInt(r.w)) * s;
        const rh = @as(f64, @floatFromInt(r.h)) * s;
        paint.setStroke(canvas, r.color);
        // Canvas y of the rect's top and bottom edges (Quartz y-up).
        const y_top = H - (@as(f64, @floatFromInt(r.y)) * s + pad_top);
        const y_bot = y_top - rh;
        const t = @as(f64, @floatFromInt(r.thick)) * s;
        if (r.diag == .up) canvas.strokeLine(rx, y_bot, rx + rw, y_top, t) else canvas.strokeLine(rx, y_top, rx + rw, y_bot, t);
    }
}

/// Per-render glyph memo (issue #282): one backend query per
/// distinct unified glyph per render instead of one per occurrence
/// per walk (left shift + right shift + grouping + draw = up to 6
/// faceOf+outline-box queries each). The shift pass warms it;
/// grouping and draw reuse it.
///
/// Direct-mapped 16-entry array keyed on the unified glyph id (the
/// #159 memo precedent: collisions only evict, the key is always
/// validated, so output is bit-identical). Each entry holds the
/// advance, the full ink box, and the owning face (a comparable token
/// plus its face-local gid). Stack-local in `renderToPng`; zero heap.
///
/// Misses call through the query seam exactly like the uncached code
/// would (advance/ink fall back to 500/zeros inside the font for
/// unowned ids; faces stay null), so values are bit-identical — only
/// the call counts drop.
const memo_slots: usize = 16;

/// Owning face for one glyph: an opaque comparable token for the
/// backend handle (grouping compares tokens) plus the face-local gid
/// the draw loop feeds the backend.
const FaceKey = struct {
    h: *const anyopaque,
    gid: u16,
};

const MemoEntry = struct {
    valid: bool = false,
    unified: u16 = 0,
    adv: i32 = 0,
    ink: [4]i32 = .{ 0, 0, 0, 0 },
    adv_ink_set: bool = false,
    face: ?FaceKey = null,
    face_set: bool = false,
};

const GlyphMemo = struct {
    entries: [memo_slots]MemoEntry = [_]MemoEntry{.{}} ** memo_slots,

    fn slot(self: *GlyphMemo, glyph: u16) *MemoEntry {
        const e = &self.entries[@as(usize, glyph) % memo_slots];
        if (!e.valid or e.unified != glyph) e.* = .{ .valid = true, .unified = glyph };
        return e;
    }
};

/// Query seam behind the memo: integer thousandths like the core
/// measures, so the shift walk stays exact. Production wires the
/// `Font` methods; tests wire stubs with counters.
const GlyphQuery = struct {
    ptr: *const anyopaque,
    advance1000: *const fn (ptr: *const anyopaque, glyph: u16) i32,
    inkBounds1000: *const fn (ptr: *const anyopaque, glyph: u16) [4]i32,
    faceOf: *const fn (ptr: *const anyopaque, glyph: u16) ?FaceKey,
};

fn fontQuery(font: *const Font) GlyphQuery {
    const W = struct {
        fn adv(ptr: *const anyopaque, glyph: u16) i32 {
            const f: *const Font = @ptrCast(@alignCast(ptr));
            return f.advance1000(glyph);
        }
        fn ink(ptr: *const anyopaque, glyph: u16) [4]i32 {
            const f: *const Font = @ptrCast(@alignCast(ptr));
            return f.inkBounds1000(glyph);
        }
        fn face(ptr: *const anyopaque, glyph: u16) ?FaceKey {
            const f: *const Font = @ptrCast(@alignCast(ptr));
            const d = f.drawFace(glyph) orelse return null;
            return .{ .h = @ptrCast(d.handle), .gid = d.gid };
        }
    };
    return .{ .ptr = font, .advance1000 = W.adv, .inkBounds1000 = W.ink, .faceOf = W.face };
}

/// Memoized advance (fills on first use per distinct glyph).
fn memoAdvance(memo: *GlyphMemo, q: GlyphQuery, glyph: u16) i32 {
    const e = memo.slot(glyph);
    if (!e.adv_ink_set) {
        e.adv = q.advance1000(q.ptr, glyph);
        e.ink = q.inkBounds1000(q.ptr, glyph);
        e.adv_ink_set = true;
    }
    return e.adv;
}

/// Memoized ink box (shares the `memoAdvance` fill).
fn memoInk(memo: *GlyphMemo, q: GlyphQuery, glyph: u16) [4]i32 {
    _ = memoAdvance(memo, q, glyph);
    return memo.slot(glyph).ink;
}

/// Memoized owning face (fills on first use per distinct glyph,
/// independently of the advance/ink fill above).
fn memoFace(memo: *GlyphMemo, q: GlyphQuery, glyph: u16) ?FaceKey {
    const e = memo.slot(glyph);
    if (!e.face_set) {
        e.face = q.faceOf(q.ptr, glyph);
        e.face_set = true;
    }
    return e.face;
}

/// Fused viewport shift (issue #282): one pass over runs/glyphs
/// computing BOTH canvas shifts — the left overflow (issue #71:
/// `\llap` ink left of the origin) and the right overflow (issue #96:
/// `\minuso`-style ink past the advance width). The per-glyph
/// arithmetic is the two old twin-walk bodies sharing one origin step
/// and one memo lookup, so the values equal the twins exactly while
/// each glyph's backend ink box is queried once per render instead of
/// twice here plus the draw-time queries.
///
/// Walks glyph origins exactly like the draw loop: origin stepping
/// uses the same integer advances, and each glyph contributes its true
/// ink edges (ink box is origin-relative thousandths, y-up: mirrored
/// ink, issue #97, spans [-right, -left] about the origin). Faux-
/// italic shear (issue #77) slides ink horizontally with height — the
/// shift is linear, so the extremes sit at the ink top/bottom — and
/// mirrored runs shear the other way (the backend negates the slant
/// with the flip). Rules contribute their rect edges. Pure viewport
/// fit — box coordinates are untouched, so zero shifts render
/// bit-identical output to before.
fn shiftUnits(
    memo: *GlyphMemo,
    q: GlyphQuery,
    runs: []const zatex.ir.Run,
    rules: []const zatex.ir.Rule,
    width: u32,
) struct { left: u32, right: u32 } {
    var left: i64 = 0;
    var edge: i64 = width;
    for (rules) |r| {
        if (@as(i64, r.x) < left) left = @as(i64, r.x);
        const rright: i64 = @as(i64, r.x) + @as(i64, r.w);
        if (rright > edge) edge = rright;
    }
    for (runs) |run| {
        if (run.glyphs.len == 0) continue;
        var x_units: i64 = run.x;
        for (run.glyphs) |g| {
            const ink = memoInk(memo, q, g);
            // Mirror of the twin: mirrored ink spans [-right, -left]
            // about the origin, so the left edge hangs off the ink
            // right and the right edge off the negated ink left; plain
            // runs hang off the ink left/right respectively.
            const ink_lo: i64 = if (run.mirrored) ink[2] else ink[0];
            const ink_ro: i64 = if (run.mirrored) -@as(i64, ink[0]) else ink[2];
            const ink_le = @divTrunc(ink_lo * @as(i64, run.size_units) * @as(i64, run.x_scale), 1000 * 1000);
            const ink_re = @divTrunc(ink_ro * @as(i64, run.size_units) * @as(i64, run.x_scale), 1000 * 1000);
            var ledge = if (run.mirrored) x_units - ink_le else x_units + ink_le;
            var redge = x_units + ink_re;
            if (run.x_shear != 0) {
                const top_u = @divTrunc(@as(i64, ink[3]) * @as(i64, run.size_units), 1000);
                const bot_u = @divTrunc(@as(i64, ink[1]) * @as(i64, run.size_units), 1000);
                const sh_top = @divFloor(@as(i64, run.x_shear) * top_u, 1000);
                const sh_bot = @divFloor(@as(i64, run.x_shear) * bot_u, 1000);
                if (run.mirrored) {
                    ledge -= @max(@as(i64, 0), @max(sh_top, sh_bot));
                    redge -= @min(@as(i64, 0), @min(sh_top, sh_bot));
                } else {
                    ledge += @min(@as(i64, 0), @min(sh_top, sh_bot));
                    redge += @max(@as(i64, 0), @max(sh_top, sh_bot));
                }
            }
            if (ledge < left) left = ledge;
            if (redge > edge) edge = redge;
            const step: i64 = @divTrunc(
                @as(i64, memoAdvance(memo, q, g)) * @as(i64, run.size_units),
                1000,
            );
            x_units += @divTrunc(step * @as(i64, run.x_scale), 1000);
        }
    }
    return .{
        .left = if (left < 0) @intCast(-left) else 0,
        .right = if (edge > @as(i64, width)) @intCast(edge - @as(i64, width)) else 0,
    };
}

/// Top-overflow shift in layout units (>= 0): diagonal cancel strikes
/// overhang the layout box top by KaTeX's 0.2em pad (pinned 0.18.7
/// `enclose.ts`), and a standalone bitmap must contain its ink —
/// KaTeX HTML overflows visibly instead of clipping. Rules only (run
/// ink is contained by construction); zero keeps every other bitmap
/// bit-identical.
fn topShiftUnits(rules: []const zatex.ir.Rule) u32 {
    var top: i64 = 0;
    for (rules) |r| {
        if (@as(i64, r.y) < top) top = @as(i64, r.y);
    }
    return if (top < 0) @intCast(-top) else 0;
}

/// Bottom-overflow shift in layout units (>= 0): mirror of
/// `topShiftUnits` for rule ink past the box bottom.
fn bottomShiftUnits(rules: []const zatex.ir.Rule, box_units: i64) u32 {
    var bot: i64 = box_units;
    for (rules) |r| {
        const edge: i64 = @as(i64, r.y) + @as(i64, r.h);
        if (edge > bot) bot = edge;
    }
    return if (bot > box_units) @intCast(bot - box_units) else 0;
}

test "vertical shifts cover rule overhang, else zero" {
    // A cancel-style diagonal overhanging the box both ways (pinned
    // 0.18.7 `enclose.ts`: the vlist keeps the inner box while the
    // strike laps 0.2em past it): the canvas grows to contain the
    // rule instead of clipping it (issue #270 review).
    const rules = [_]zatex.ir.Rule{
        .{ .x = 0, .y = -200, .w = 572, .h = 853, .diag = .up, .thick = 46 },
    };
    try std.testing.expectEqual(@as(u32, 200), topShiftUnits(&rules));
    try std.testing.expectEqual(@as(u32, 200), bottomShiftUnits(&rules, 453));
    try std.testing.expectEqual(@as(u32, 0), topShiftUnits(&[_]zatex.ir.Rule{}));
    try std.testing.expectEqual(@as(u32, 0), bottomShiftUnits(&[_]zatex.ir.Rule{}, 453));
    // Contained rules shift nothing.
    const inside = [_]zatex.ir.Rule{
        .{ .x = 0, .y = 0, .w = 100, .h = 40 },
    };
    try std.testing.expectEqual(@as(u32, 0), topShiftUnits(&inside));
    try std.testing.expectEqual(@as(u32, 0), bottomShiftUnits(&inside, 453));
}

/// Counting query seam for the shift tests and the #282 energy
/// pins: full ink boxes like the backend serves, plus per-query call
/// counters. Pins below assert exact counts (#159 style), so
/// unfusing the shift pass or dropping the memo fails the suite like
/// a correctness regression.
const CountQuery = struct {
    adv_calls: usize = 0,
    ink_calls: usize = 0,
    face_calls: usize = 0,
    shear_box: bool = true,

    var face_a: u8 = 0;
    var face_b: u8 = 0;

    fn adv(ptr: *const anyopaque, g: u16) i32 {
        const self: *CountQuery = @ptrCast(@alignCast(@constCast(ptr)));
        self.adv_calls += 1;
        return if (g == 'x') 500 else if (g == 's') 306 else 400;
    }
    fn ink(ptr: *const anyopaque, g: u16) [4]i32 {
        const self: *CountQuery = @ptrCast(@alignCast(@constCast(ptr)));
        self.ink_calls += 1;
        // `x` overhangs 50 each side; `s` is the sheared dotless-j
        // shape (LM ȷ proportions); everything else is inset. Without
        // the shear box the top/bottom read zero and sheared runs
        // keep the unsheared bound exactly (floor terms vanish).
        if (g == 'x') return .{ -50, 0, 550, 700 };
        if (g == 's') {
            if (self.shear_box) return .{ -40, -205, 346, 442 };
            return .{ -40, 0, 346, 0 };
        }
        return .{ 10, 0, 390, 0 };
    }
    fn face(ptr: *const anyopaque, g: u16) ?FaceKey {
        const self: *CountQuery = @ptrCast(@alignCast(@constCast(ptr)));
        self.face_calls += 1;
        // Two faces by glyph parity (stable tokens for grouping).
        const h: *const anyopaque = if (g % 2 == 0) @ptrCast(&face_a) else @ptrCast(&face_b);
        return .{ .h = h, .gid = g };
    }

    fn iface(self: *CountQuery) GlyphQuery {
        return .{
            .ptr = @ptrCast(self),
            .advance1000 = adv,
            .inkBounds1000 = ink,
            .faceOf = face,
        };
    }
};

test "fused shift covers runs and rules, else zero" {
    var cq = CountQuery{};
    var memo = GlyphMemo{};
    const q = cq.iface();
    // No negative ink: zero shifts (bit-identical canvas).
    const runs_ok = [_]zatex.ir.Run{
        .{ .font_id = 0, .size_units = 1000, .x = 0, .baseline_y = 0, .glyphs = &[_]u16{'y'} },
    };
    var sh = shiftUnits(&memo, q, &runs_ok, &.{}, 400);
    try std.testing.expectEqual(@as(u32, 0), sh.left);
    try std.testing.expectEqual(@as(u32, 0), sh.right);
    // llap shape: run at -500 whose glyph overhangs a further 50.
    const runs_lap = [_]zatex.ir.Run{
        .{ .font_id = 0, .size_units = 1000, .x = -500, .baseline_y = 0, .glyphs = &[_]u16{'x'} },
        .{ .font_id = 0, .size_units = 1000, .x = 0, .baseline_y = 0, .glyphs = &[_]u16{'y'} },
    };
    sh = shiftUnits(&memo, q, &runs_lap, &.{}, 500);
    try std.testing.expectEqual(@as(u32, 550), sh.left);
    try std.testing.expectEqual(@as(u32, 0), sh.right);
    // Origins step by advances inside a run: the walk sees the first
    // `x` at -500 (ink to -550), not just the run origin; the second
    // `x` at 0 reaches ink-right 550 past width 500.
    const runs_step = [_]zatex.ir.Run{
        .{ .font_id = 0, .size_units = 1000, .x = -500, .baseline_y = 0, .glyphs = &[_]u16{ 'x', 'x' } },
    };
    sh = shiftUnits(&memo, q, &runs_step, &.{}, 500);
    try std.testing.expectEqual(@as(u32, 550), sh.left);
    try std.testing.expectEqual(@as(u32, 50), sh.right);
    // Rules contribute their rect edges (right edge 60 stays inside
    // width 500, so only the left edge shifts).
    const rules = [_]zatex.ir.Rule{
        .{ .x = -40, .y = 0, .w = 100, .h = 10 },
    };
    sh = shiftUnits(&memo, q, &runs_ok, &rules, 500);
    try std.testing.expectEqual(@as(u32, 40), sh.left);
    try std.testing.expectEqual(@as(u32, 0), sh.right);
    // Mirrored ink (issue #97) hangs off the ink right on the left
    // and off the negated ink left on the right: `y` mirrored at 0
    // reaches 0-390 left and 0-10 right; `x` mirrored at -500 reaches
    // -500-550 left and -500+50 right.
    const runs_mir = [_]zatex.ir.Run{
        .{ .font_id = 0, .size_units = 1000, .x = 0, .baseline_y = 0, .glyphs = &[_]u16{'y'}, .mirrored = true },
        .{ .font_id = 0, .size_units = 1000, .x = -500, .baseline_y = 0, .glyphs = &[_]u16{'x'}, .mirrored = true },
    };
    sh = shiftUnits(&memo, q, &runs_mir, &.{}, 500);
    try std.testing.expectEqual(@as(u32, 1050), sh.left);
    try std.testing.expectEqual(@as(u32, 0), sh.right);
}

test "fused shift covers right overhang (issue #96)" {
    // `\minuso` shape: the rlap circle's ink runs past the minus
    // advance, the way `\llap` ink runs left of the origin.
    var cq = CountQuery{};
    var memo = GlyphMemo{};
    const q = cq.iface();
    // Ink inside the advance: zero shifts (bit-identical canvas).
    const runs_ok = [_]zatex.ir.Run{
        .{ .font_id = 0, .size_units = 1000, .x = 0, .baseline_y = 0, .glyphs = &[_]u16{'y'} },
    };
    var sh = shiftUnits(&memo, q, &runs_ok, &.{}, 400);
    try std.testing.expectEqual(@as(u32, 0), sh.left);
    try std.testing.expectEqual(@as(u32, 0), sh.right);
    // Overhanging glyph: `x` ink reaches 550 past a 500 width.
    const runs_over = [_]zatex.ir.Run{
        .{ .font_id = 0, .size_units = 1000, .x = 0, .baseline_y = 0, .glyphs = &[_]u16{'x'} },
    };
    sh = shiftUnits(&memo, q, &runs_over, &.{}, 500);
    try std.testing.expectEqual(@as(u32, 50), sh.left);
    try std.testing.expectEqual(@as(u32, 50), sh.right);
    // Rules contribute their rect right edge.
    const rules = [_]zatex.ir.Rule{
        .{ .x = 450, .y = 0, .w = 100, .h = 10 },
    };
    sh = shiftUnits(&memo, q, &runs_ok, &rules, 500);
    try std.testing.expectEqual(@as(u32, 0), sh.left);
    try std.testing.expectEqual(@as(u32, 50), sh.right);
    // Mirrored ink spans [-right, -left]: `x` mirrored at 500 reaches
    // 500+50 off the ink left, and hangs 500-550 off the ink right.
    const runs_mir = [_]zatex.ir.Run{
        .{ .font_id = 0, .size_units = 1000, .x = 500, .baseline_y = 0, .glyphs = &[_]u16{'x'}, .mirrored = true },
    };
    sh = shiftUnits(&memo, q, &runs_mir, &.{}, 500);
    try std.testing.expectEqual(@as(u32, 50), sh.left);
    try std.testing.expectEqual(@as(u32, 50), sh.right);
}

test "fused shift follows shear at ink extremes (issue #77)" {
    // Sheared dotless-j shape: ink left -40, top 442, bottom -205
    // (LM ȷ proportions). Shear 250 drags the descender tail left by
    // floor(250*205/1000) = 52, so the left edge is 0-40-52 = -92.
    // The top leans right (+110): 346+110 = 456 past width 400. A
    // query without the shear box keeps the unsheared bound.
    var cq = CountQuery{};
    var memo = GlyphMemo{};
    const q = cq.iface();
    const runs = [_]zatex.ir.Run{
        .{ .font_id = 0, .size_units = 1000, .x = 0, .baseline_y = 0, .glyphs = &[_]u16{'s'}, .x_shear = 250 },
    };
    var sh = shiftUnits(&memo, q, &runs, &.{}, 400);
    try std.testing.expectEqual(@as(u32, 92), sh.left);
    try std.testing.expectEqual(@as(u32, 56), sh.right);
    cq.shear_box = false;
    memo = .{};
    sh = shiftUnits(&memo, q, &runs, &.{}, 400);
    try std.testing.expectEqual(@as(u32, 40), sh.left);
    try std.testing.expectEqual(@as(u32, 0), sh.right);
    // Mirrored shear (issue #97) leans the other way: the top (+110)
    // drags left, so the edge is 0-346-110 = -456; the bottom (-52)
    // lifts right to 0+40+52 = +92 past a zero width. Without the
    // shear box the bounds stay put (0-346 left, 0+40 right).
    const runs_mir = [_]zatex.ir.Run{
        .{ .font_id = 0, .size_units = 1000, .x = 0, .baseline_y = 0, .glyphs = &[_]u16{'s'}, .x_shear = 250, .mirrored = true },
    };
    cq.shear_box = true;
    memo = .{};
    sh = shiftUnits(&memo, q, &runs_mir, &.{}, 400);
    try std.testing.expectEqual(@as(u32, 456), sh.left);
    try std.testing.expectEqual(@as(u32, 0), sh.right);
    cq.shear_box = false;
    memo = .{};
    sh = shiftUnits(&memo, q, &runs_mir, &.{}, 400);
    try std.testing.expectEqual(@as(u32, 346), sh.left);
    try std.testing.expectEqual(@as(u32, 0), sh.right);
}

test "energy fused shift queries each distinct glyph once" {
    // Two `x` plus one `y` (3 occurrences, 2 distinct): one fused
    // pass costs one advance + one ink query per distinct glyph, and
    // no face queries at all. Unfused twins would cost 2 ink + 1
    // advance per occurrence (9 total); fused-but-uncached one set
    // per occurrence (6).
    var cq = CountQuery{};
    var memo = GlyphMemo{};
    const runs = [_]zatex.ir.Run{
        .{ .font_id = 0, .size_units = 1000, .x = 0, .baseline_y = 0, .glyphs = &[_]u16{ 'x', 'x', 'y' } },
    };
    const sh = shiftUnits(&memo, cq.iface(), &runs, &.{}, 2000);
    try std.testing.expectEqual(@as(u32, 50), sh.left);
    try std.testing.expectEqual(@as(u32, 0), sh.right);
    try std.testing.expectEqual(@as(usize, 2), cq.adv_calls);
    try std.testing.expectEqual(@as(usize, 2), cq.ink_calls);
    try std.testing.expectEqual(@as(usize, 0), cq.face_calls);
}

test "energy memo shares face lookups between grouping and draw" {
    // The draw loop's grouping pass and glyph pass resolve faces
    // through the same memo entries: 4 occurrences over 2 faces cost
    // 2 face queries total, and the later advance/ink fills ride the
    // same entries without extra face calls.
    var cq = CountQuery{};
    var memo = GlyphMemo{};
    const q = cq.iface();
    const glyphs = [_]u16{ 'x', 'y', 'x', 'y' };
    // Grouping pass: one face lookup per occurrence, memoized to 2.
    var groups: usize = 0;
    var gi: usize = 0;
    while (gi < glyphs.len) {
        const f0 = memoFace(&memo, q, glyphs[gi]) orelse return error.TestUnexpectedResult;
        var gj = gi + 1;
        while (gj < glyphs.len) {
            const dn = memoFace(&memo, q, glyphs[gj]) orelse break;
            if (dn.h != f0.h) break;
            gj += 1;
        }
        groups += 1;
        gi = gj;
    }
    // 'x' is even, 'y' is odd: single-face runs of length 1 each.
    try std.testing.expectEqual(@as(usize, 4), groups);
    try std.testing.expectEqual(@as(usize, 2), cq.face_calls);
    // Draw pass over the same glyphs: zero new face queries, and the
    // advance/ink fills land on the same warm entries.
    for (glyphs) |g| {
        _ = memoFace(&memo, q, g) orelse return error.TestUnexpectedResult;
        _ = memoAdvance(&memo, q, g);
        _ = memoInk(&memo, q, g);
    }
    try std.testing.expectEqual(@as(usize, 2), cq.face_calls);
    try std.testing.expectEqual(@as(usize, 2), cq.adv_calls);
    try std.testing.expectEqual(@as(usize, 2), cq.ink_calls);
}

test "energy memo evicts on collision without corrupting edges" {
    // Glyphs 16 apart share a slot: alternating them evicts every
    // time, but the validated key keeps every edge exact and every
    // query re-fires (no false hits).
    var cq = CountQuery{};
    var memo = GlyphMemo{};
    const q = cq.iface();
    var glyphs: [34]u16 = undefined;
    var i: usize = 0;
    while (i < glyphs.len) : (i += 1) glyphs[i] = if (i % 2 == 0) 'x' else 'x' + 16;
    const runs = [_]zatex.ir.Run{
        .{ .font_id = 0, .size_units = 1000, .x = 0, .baseline_y = 0, .glyphs = &glyphs },
    };
    const sh = shiftUnits(&memo, q, &runs, &.{}, 500);
    // Origins step 500/400 alternating (17 `x` + 17 partners = 14900
    // at the last origin, whose inset ink reaches 15290): the first
    // `x` opens the left at -50, the last partner sets the right.
    try std.testing.expectEqual(@as(u32, 50), sh.left);
    try std.testing.expectEqual(@as(u32, 14790), sh.right);
    try std.testing.expectEqual(@as(usize, 34), cq.adv_calls);
    try std.testing.expectEqual(@as(usize, 34), cq.ink_calls);
    try std.testing.expectEqual(@as(usize, 0), cq.face_calls);
}

/// Paint coalescing (issue #286): the renderer used to set fill AND
/// stroke unconditionally per rule/run. Consecutive marks sharing one
/// paint now skip the redundant backend call; fill and stroke track
/// separately (split-state canvases like Quartz set each half only
/// when ITS color changes). `setFill`/`setStroke` take the raw `?u32`
/// IR color so call sites never decode twice.
///
/// Cross-half invalidation: single-state canvases (software, GDI,
/// FreeType — `setStroke` aliases `setFill` there) share one paint
/// cell, so a real set on one half must forget the other half's
/// tracked color. Without this, fill X, stroke Y (aliasing the cell
/// to Y), fill X would elide the last set and draw in Y. Split-state
/// canvases just lose one elision at each fill/stroke transition —
/// the render phases (rect fills, diag strokes, run fills) cross at
/// most twice per render, so the cost is ~zero.
const PaintTracker = struct {
    last_fill: ?u32 = null,
    fill_set: bool = false,
    last_stroke: ?u32 = null,
    stroke_set: bool = false,

    fn empty() PaintTracker {
        return .{};
    }

    fn paintToRgba(color: ?u32) [4]f64 {
        const c = color orelse return .{ 0, 0, 0, 1 };
        const f = struct {
            fn b(v: u32) f64 {
                return @as(f64, @floatFromInt(v)) / 255.0;
            }
        }.b;
        return .{ f((c >> 24) & 0xFF), f((c >> 16) & 0xFF), f((c >> 8) & 0xFF), f(c & 0xFF) };
    }

    /// Fill users: rect rules and glyph runs (diagonal strikes use
    /// `setStroke`). Unchanged fill skips the backend call. Generic
    /// over the canvas so the elision test below can record calls
    /// with a stub.
    fn setFill(self: *PaintTracker, canvas: anytype, color: ?u32) void {
        if (self.fill_set and self.last_fill == color) return;
        const rgba = paintToRgba(color);
        canvas.setFill(rgba[0], rgba[1], rgba[2], rgba[3]);
        self.last_fill = color;
        self.fill_set = true;
        // The backend call may have clobbered the stroke cell too
        // (single-state aliasing); re-set stroke on next use.
        self.stroke_set = false;
    }

    /// Stroke users: diagonal strikes (issue #107). Unchanged stroke
    /// skips the backend call — rect rules and runs never touch it.
    fn setStroke(self: *PaintTracker, canvas: anytype, color: ?u32) void {
        if (self.stroke_set and self.last_stroke == color) return;
        const rgba = paintToRgba(color);
        canvas.setStroke(rgba[0], rgba[1], rgba[2], rgba[3]);
        self.last_stroke = color;
        self.stroke_set = true;
        // The backend call may have clobbered the fill cell too
        // (single-state aliasing); re-set fill on next use.
        self.fill_set = false;
    }
};

/// Chunk size for the run face-partition (issue #286): per-chunk
/// stack scratch stays small (~5 KB) however long an IR run gets; the
/// pen origin carries across chunk boundaries, so positions stay exact.
const PARTITION_CHUNK = 256;

/// Sentinel for unowned glyphs in the partition (`null_face`: no face
/// loaded the id — the pen still steps, but nothing draws).
const null_face: usize = std.math.maxInt(usize);

/// One face's draw group inside an IR-run chunk: the backend handle.
/// The draw loop filters chunk glyphs by handle, so group order is the
/// stable first-appearance order.
const FaceDraw = struct {
    handle: *const backend.impl.Font,
};

/// Face count bound: the shipped stacks top out well below this
/// (`fontstack.max_faces` = 18); more faces than slots assert in
/// debug and draw the first slots' worth in release (same shape as
/// other bounded walks in this renderer).
const max_faces = 32;

fn faceIndexOf(faces: []const FaceDraw, handle: *const backend.impl.Font) ?usize {
    for (faces, 0..) |fd, i| {
        if (fd.handle == handle) return i;
    }
    return null;
}

fn ceilU(v: f64) usize {
    const t: usize = @intFromFloat(v);
    return if (@as(f64, @floatFromInt(t)) < v) t + 1 else t;
}

/// Quartz (y-up) origin y for a glyph-run baseline: the layout core
/// addresses y down from the top of the ink box, so the baseline sits
/// H - y above the context origin.
fn glyphBaseY(baseline_y: i32, s: f64, pad: f64, H: f64) f64 {
    return H - (@as(f64, @floatFromInt(baseline_y)) * s + pad);
}

/// Quartz (y-up) origin y for a rule rect whose layout `y` is its top
/// edge measured down from the top of the ink box: same H - y flip as
/// glyph baselines, minus the rect height (origin is bottom-left).
fn ruleOriginY(y: i32, h_units: u32, s: f64, pad: f64, H: f64) f64 {
    const top_px = @as(f64, @floatFromInt(y)) * s + pad;
    return H - top_px - @as(f64, @floatFromInt(h_units)) * s;
}

test "paint tracker coalesces repeats, splits fill vs stroke (issue #286)" {
    const Stub = struct {
        fills: usize = 0,
        strokes: usize = 0,
        last_fill: [4]f64 = .{ 9, 9, 9, 9 },
        last_stroke: [4]f64 = .{ 9, 9, 9, 9 },
        fn setFill(self: *@This(), r: f64, g: f64, b: f64, a: f64) void {
            self.fills += 1;
            self.last_fill = .{ r, g, b, a };
        }
        fn setStroke(self: *@This(), r: f64, g: f64, b: f64, a: f64) void {
            self.strokes += 1;
            self.last_stroke = .{ r, g, b, a };
        }
    };
    var stub = Stub{};
    var paint = PaintTracker.empty();
    // First use always sets (tracker starts empty): ambient is black.
    paint.setFill(&stub, null);
    try std.testing.expectEqual(@as(usize, 1), stub.fills);
    try std.testing.expectEqual([4]f64{ 0, 0, 0, 1 }, stub.last_fill);
    // Repeat ambient: elided; stroke untouched throughout.
    paint.setFill(&stub, null);
    try std.testing.expectEqual(@as(usize, 1), stub.fills);
    try std.testing.expectEqual(@as(usize, 0), stub.strokes);
    // New fill sets once, then elides; stroke still untouched.
    paint.setFill(&stub, 0xFF0000FF);
    try std.testing.expectEqual(@as(usize, 2), stub.fills);
    try std.testing.expectEqual([4]f64{ 1, 0, 0, 1 }, stub.last_fill);
    paint.setFill(&stub, 0xFF0000FF);
    try std.testing.expectEqual(@as(usize, 2), stub.fills);
    try std.testing.expectEqual(@as(usize, 0), stub.strokes);
    // Stroke tracks separately: same word as fill still sets (other
    // half), then elides; fills stay put.
    paint.setStroke(&stub, 0xFF0000FF);
    try std.testing.expectEqual(@as(usize, 1), stub.strokes);
    try std.testing.expectEqual([4]f64{ 1, 0, 0, 1 }, stub.last_stroke);
    paint.setStroke(&stub, 0xFF0000FF);
    try std.testing.expectEqual(@as(usize, 1), stub.strokes);
    try std.testing.expectEqual(@as(usize, 2), stub.fills);
    // Back to ambient fill re-sets (change, not repeat).
    paint.setFill(&stub, null);
    try std.testing.expectEqual(@as(usize, 3), stub.fills);
    try std.testing.expectEqual([4]f64{ 0, 0, 0, 1 }, stub.last_fill);
    // Cross-half invalidation (single-state aliasing): a stroke between
    // two identical fills forces the second fill to re-set — the stroke
    // call may have clobbered the shared paint cell. Fill, stroke red,
    // fill red: the last fill must reach the backend (fills 4, not 3).
    paint.setFill(&stub, 0xFF0000FF);
    try std.testing.expectEqual(@as(usize, 4), stub.fills);
    paint.setStroke(&stub, 0x0000FFFF);
    try std.testing.expectEqual(@as(usize, 2), stub.strokes);
    paint.setFill(&stub, 0xFF0000FF);
    try std.testing.expectEqual(@as(usize, 5), stub.fills);
    try std.testing.expectEqual([4]f64{ 1, 0, 0, 1 }, stub.last_fill);
    // ...and symmetrically: a fill between two identical strokes
    // forces the second stroke to re-set.
    paint.setStroke(&stub, 0x0000FFFF);
    try std.testing.expectEqual(@as(usize, 3), stub.strokes);
}

test "face partition coalesces intrusions, draws deterministic pixels (issue #286)" {
    // Structural counters are fields, not decls (`@hasDecl` misses
    // them — issue #286 review): only backends keeping `run_count`
    // (software) run this; elsewhere it prunes at comptime.
    if (comptime !@hasField(backend.impl.Canvas, "run_count")) return error.SkipZigTest;
    const dir = std.fs.path.dirname(@import("build_options").fixture_font) orelse ".";
    var p0: [1024]u8 = undefined;
    var p1: [1024]u8 = undefined;
    const lm = try std.fmt.bufPrint(&p0, "{s}/latinmodern-math.otf", .{dir});
    const ams = try std.fmt.bufPrint(&p1, "{s}/katex/KaTeX_AMS-Regular.otf", .{dir});
    const alloc = std.testing.allocator;
    var font = try Font.loadStack(alloc, &.{
        .{ .path = lm, .role = .lm },
        .{ .path = ams, .role = .ams },
    });
    defer font.close();
    const prov = font.provider();
    const a = prov.glyphId(prov.ctx, 0, 'A');
    const star = prov.glyphId(prov.ctx, 0, 0x2605);
    try std.testing.expect(a != 0 and star != 0);
    // A B A across faces: the old split loop opened 3 backend runs
    // (one per intrusion); the stable partition opens 2 (one per face).
    const glyphs = [_]u16{ a, star, a };
    const runs = [_]zatex.ir.Run{
        .{ .font_id = 0, .size_units = 1000, .x = 0, .baseline_y = 600, .glyphs = &glyphs },
    };
    const layout = zatex.ir.Layout{
        .width = 2000,
        .height_above = 800,
        .depth_below = 300,
        .runs = &runs,
        .rules = &.{},
    };
    const g = geometry(&font, layout, 48, 16);
    var c1 = try backend.impl.Canvas.create(g.w, g.h);
    defer c1.close();
    try renderInto(&c1, &font, layout, g);
    try std.testing.expectEqual(@as(u64, 2), c1.run_count);
    // Cold-vs-cold determinism: a second canvas draws identical pixels.
    var c2 = try backend.impl.Canvas.create(g.w, g.h);
    defer c2.close();
    try renderInto(&c2, &font, layout, g);
    try std.testing.expectEqualSlices(u8, c1.pixels, c2.pixels);
    // Memo-hot determinism: re-rendering into the same canvas (all
    // glyph outlines memoized) matches the cold pixels exactly.
    @memset(c1.pixels, 255);
    c1.run_count = 0;
    try renderInto(&c1, &font, layout, g);
    try std.testing.expectEqualSlices(u8, c1.pixels, c2.pixels);
    try std.testing.expectEqual(@as(u64, 2), c1.run_count);
}

test "rules share the glyph H-y mapping" {    // \frac{a}{b} at --px 200: layout baselines 490/1895, bar top 765
    // with h=40, canvas 446 px tall with 16 px padding. The bar must
    // land on the same top-left-origin rows the canvas was sized for
    // (169..177), strictly between the two glyph baselines.
    const s = 0.2;
    const pad = 16.0;
    const H = 446.0;
    // PNG row of a Quartz point y is H - 1 - y.
    const num_row = H - 1 - glyphBaseY(490, s, pad, H); // 113
    const den_row = H - 1 - glyphBaseY(1895, s, pad, H); // 394
    const bar_qy = ruleOriginY(765, 40, s, pad, H);
    const bar_top = H - bar_qy - 40 * s; // PNG row of rect top: 169
    try std.testing.expectEqual(113.0, num_row);
    try std.testing.expectEqual(394.0, den_row);
    try std.testing.expectEqual(169.0, bar_top);
    try std.testing.expect(num_row < bar_top and bar_top < den_row);
}

fn readPoolFile(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    return std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, alloc, .limited(32 * 1024 * 1024));
}

test "canvas pool renders byte-identically, hit and miss" {
    // Pooled renders must be pixel-exact: same-size reuse (hit) fully
    // repaints, and size mismatch (miss) recreates — both compare
    // byte-for-byte against the unpooled path. Unique scratch dir per
    // run (sw_png precedent: test binaries run concurrently).
    const alloc = std.testing.allocator;
    var font = try Font.load(alloc, @import("build_options").fixture_font);
    defer font.close();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // NOTE (issue #284 backends fix): this test calls renderToPng,
    // whose body resolves backend.impl — that forces analysis of
    // sw_backend.zig, whose tests then execute in this suite (issue
    // #106), including the CoreText cross-check. On Apple hosts that
    // body emits CoreGraphics calls, so the render suite links the
    // frameworks on Apple whatever -Dbackend selects (build.zig).
    // Keep it that way: any render path that renders through
    // backend.impl drags the whole software suite along.

    var runs_a: [256]zatex.ir.Run = undefined;
    var rules_a: [64]zatex.ir.Rule = undefined;
    var glyphs_a: [4096]u16 = undefined;
    var runs_b: [256]zatex.ir.Run = undefined;
    var rules_b: [64]zatex.ir.Rule = undefined;
    var glyphs_b: [4096]u16 = undefined;
    var diag = zatex.Diag.empty();
    // Separate buffers per layout: run glyph slices borrow the glyph
    // buffer, so sharing would clobber the first layout.
    const la = try zatex.layoutDiag("x^2+\\frac{a}{b}", .{}, font.provider(), &runs_a, &rules_a, &glyphs_a, &diag);
    // A tiny layout: its canvas differs from `la`'s in both dimensions,
    // so the pool path below exercises a real size miss, not a hit.
    const lb = try zatex.layoutDiag("x", .{}, font.provider(), &runs_b, &rules_b, &glyphs_b, &diag);

    var pool = CanvasPool{};
    defer pool.deinit();
    var pn: [5][256]u8 = undefined;
    const names = [_][]const u8{ "pool_a.png", "pool_b.png", "pool_c.png", "pool_d.png", "pool_e.png" };
    var paths: [5][]const u8 = undefined;
    for (names, 0..) |nm, i| {
        paths[i] = try std.fmt.bufPrint(&pn[i], ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, nm });
    }

    // Unpooled baseline, then two pooled renders of the same layout
    // (miss then hit: both canvases are cached-and-returned).
    try renderToPng(&font, la, 48, 16, paths[0]);
    try std.testing.expect(pool.cached == null);
    try renderToPngPooled(&font, la, 48, 16, paths[1], &pool);
    try std.testing.expect(pool.cached != null);
    try renderToPngPooled(&font, la, 48, 16, paths[2], &pool);
    try std.testing.expect(pool.cached != null);

    // A different-size layout misses (recreates), then the first
    // layout misses again — both still byte-identical. The dimension
    // asserts prove these were real misses, not accidental hits.
    try renderToPngPooled(&font, lb, 48, 16, paths[3], &pool);
    const mw = pool.w;
    const mh = pool.h;
    try renderToPngPooled(&font, la, 48, 16, paths[4], &pool);
    try std.testing.expect(pool.w != mw or pool.h != mh);

    const ba = try readPoolFile(alloc, paths[0]);
    defer alloc.free(ba);
    const bb = try readPoolFile(alloc, paths[1]);
    defer alloc.free(bb);
    const bc = try readPoolFile(alloc, paths[2]);
    defer alloc.free(bc);
    const be = try readPoolFile(alloc, paths[4]);
    defer alloc.free(be);
    try std.testing.expectEqualSlices(u8, ba, bb);
    try std.testing.expectEqualSlices(u8, ba, bc);
    try std.testing.expectEqualSlices(u8, ba, be);

    // Reusing the pool with a distinct Font instance must invalidate the
    // canvas's pointer-keyed font cache and track the new font id.
    var font2 = try Font.load(alloc, @import("build_options").fixture_font);
    defer font2.close();
    try std.testing.expect(font.id != font2.id);
    const prev_id = pool.font_id;
    try renderToPngPooled(&font2, la, 48, 16, paths[2], &pool);
    try std.testing.expectEqual(font2.id, pool.font_id);
    try std.testing.expect(pool.font_id != prev_id);
    const bf2 = try readPoolFile(alloc, paths[2]);
    defer alloc.free(bf2);
    try std.testing.expectEqualSlices(u8, ba, bf2);
}
