//! zatex-svg — LaTeX math to standalone SVG (outlined glyph paths).
const std = @import("std");

pub const svg = @import("svg.zig");
pub const outlines = @import("outlines.zig");
pub const RenderOptions = svg.RenderOptions;
pub const renderLayout = svg.renderLayout;
pub const renderLayoutWithOptions = svg.renderLayoutWithOptions;
pub const measureLayout = svg.measureLayout;
pub const measureLayoutWithOptions = svg.measureLayoutWithOptions;
pub const render = svg.render;
pub const renderWithOptions = svg.renderWithOptions;

test {
    std.testing.refAllDecls(@import("svg.zig"));
    std.testing.refAllDecls(@import("outlines.zig"));
}

test "zatex_svg public module API re-exports work" {
    const zatex = @import("zatex");
    const cff = @import("cff");
    const S = struct {
        var segbuf: [1]cff.Seg = .{.{
            .x = .{ 0, 0, 0, 500 },
            .y = .{ 0, 0, 0, 700 },
            .is_curve = false,
        }};
        fn segs(_: *const anyopaque, _: u16, _: []cff.Seg) ?[]const cff.Seg {
            return &segbuf;
        }
        fn adv(_: *const anyopaque, _: u16) i32 {
            return 500;
        }
        fn upm(_: *const anyopaque, _: u16) u16 {
            return 1000;
        }
        fn ink(_: *const anyopaque, _: u16, _: []cff.Seg) [4]i32 {
            return .{ 0, 0, 500, 700 };
        }
        fn glyphId(_: *const anyopaque, _: u16, cp: u21) u16 {
            return @intCast(cp & 0xFFFF);
        }
        fn advance(_: *const anyopaque, _: u16, _: u16) i32 {
            return 500;
        }
        fn ruleThickness(_: *const anyopaque, _: u16, _: zatex.RuleKind) i32 {
            return 40;
        }
        var tag: u8 = 0;
    };
    const ol = outlines.Outlines{
        .ptr = &S.tag,
        .glyphSegs = S.segs,
        .advance1000 = S.adv,
        .upmOf = S.upm,
        .inkThou = S.ink,
    };
    const prov = zatex.MetricsProvider{
        .ctx = &S.tag,
        .glyphId = S.glyphId,
        .advance = S.advance,
        .ruleThickness = S.ruleThickness,
    };
    const rules = [_]zatex.ir.Rule{.{ .x = 0, .y = 0, .w = 100, .h = 40 }};
    const layout = zatex.ir.Layout{
        .width = 500,
        .height_above = 700,
        .depth_below = 200,
        .runs = &.{},
        .rules = &rules,
    };
    var segs_buf: [8]cff.Seg = undefined;
    var out: [2048]u8 = undefined;

    const opts = RenderOptions{ .current_color = true, .emit_baseline = true };
    const n = try measureLayoutWithOptions(layout, ol, &segs_buf, opts);
    const doc = try renderLayoutWithOptions(layout, ol, &segs_buf, &out, opts);
    try std.testing.expectEqual(doc.len, n);
    try std.testing.expect(std.mem.indexOf(u8, doc, "fill=\"currentColor\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "style=\"vertical-align:-0.2em\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "data-depth=\"0.2em\"") != null);

    var runs_buf: [8]zatex.ir.Run = undefined;
    var rules_buf: [4]zatex.ir.Rule = undefined;
    var glyphs_buf: [32]u16 = undefined;
    var diag = zatex.Diag.empty();
    const one_shot = try renderWithOptions("x", .{}, opts, prov, ol, &runs_buf, &rules_buf, &glyphs_buf, &segs_buf, &out, &diag);
    try std.testing.expect(std.mem.startsWith(u8, one_shot, "<svg "));
    try std.testing.expect(std.mem.indexOf(u8, one_shot, "fill=\"currentColor\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, one_shot, "data-depth=") != null);
}
