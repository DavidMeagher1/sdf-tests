const std = @import("std");
const rc = @import("rc.zig");

test "default cascade layout scales probe spacing, directions and intervals" {
    const cfg = rc.Config{};
    const l = rc.layout(cfg);
    try std.testing.expectEqual(@as(u32, 7), l.count);
    try std.testing.expectEqual(@as(f32, -3.0), l.origin[0]);
    try std.testing.expectEqual(@as(f32, -2.0), l.origin[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), l.metas[0].t0, 1e-6);
    try std.testing.expectApproxEqAbs(l.metas[0].t1, l.metas[0].dp * cfg.t0_mul, 1e-6);
    try std.testing.expectEqual(@as(u32, 181), l.metas[0].w);
    try std.testing.expectEqual(@as(u32, 121), l.metas[0].h);
    try std.testing.expectEqual(@as(u32, 8), l.metas[0].dirs);
    try std.testing.expect((l.metas[0].w - 1) * 2 == (l.metas[0].h - 1) * 3);
    try std.testing.expectApproxEqAbs(0.0, l.metas[0].t1 / l.metas[0].dp - cfg.t0_mul, 1e-6);

    var i: u32 = 1;
    while (i < l.count) : (i += 1) {
        const prev = l.metas[i - 1];
        const cur = l.metas[i];
        try std.testing.expectEqual(prev.dirs * 2, cur.dirs);
        try std.testing.expectApproxEqAbs(prev.dp * 2.0, cur.dp, 1e-6);
        try std.testing.expectApproxEqAbs(prev.t1, cur.t0, 1e-5);
        try std.testing.expectApproxEqAbs(cur.t0 * 2.0, cur.t1, 1e-5);
        try std.testing.expectEqual(prev.offset + prev.w * prev.h * prev.dirs, cur.offset);
    }
}

test "default cascades cover the view diagonal" {
    const cfg = rc.Config{};
    const l = rc.layout(cfg);
    try std.testing.expect(rc.maxRange(&l) >= rc.viewDiagonal(cfg));
    try std.testing.expectApproxEqAbs(@as(f32, 6.0 / 180.0), l.dx0, 1e-6);
}

test "child cascade padding covers every parent probe sample" {
    const cfg = rc.Config{ .w0 = 65, .h0 = 45, .n0 = 8, .levels = 7 };
    const l = rc.layout(cfg);
    var i: u32 = 0;
    while (i + 1 < l.count) : (i += 1) {
        const p = l.metas[i];
        const c = l.metas[i + 1];
        const fx_max = @as(f32, @floatFromInt(p.w - 1)) * 0.5;
        const fy_max = @as(f32, @floatFromInt(p.h - 1)) * 0.5;
        const x0: u32 = @intFromFloat(@floor(fx_max));
        const y0: u32 = @intFromFloat(@floor(fy_max));
        try std.testing.expect(x0 + 1 < c.w);
        try std.testing.expect(y0 + 1 < c.h);
        try std.testing.expectEqual(p.dirs * 2, c.dirs);
    }
}

test "cascade total memory stays bounded by cascade 0 with padding" {
    const cfg = rc.Config{};
    const l = rc.layout(cfg);
    const m0 = l.metas[0].w * l.metas[0].h * l.metas[0].dirs;
    // Theoretical Sannikov sum is < 2 * M0; +1 padding probe per axis at
    // each coarse level adds some overhead at these grid sizes.
    try std.testing.expect(l.total_texels < m0 * 5 / 2);
    try std.testing.expect(l.total_texels > m0);
}

test "layout clamps levels and handles single cascade" {
    const l1 = rc.layout(.{ .levels = 1 });
    try std.testing.expectEqual(@as(u32, 1), l1.count);
    try std.testing.expectEqual(l1.metas[0].w * l1.metas[0].h * l1.metas[0].dirs, l1.total_texels);
    try std.testing.expectEqual(@as(f32, 0.0), l1.metas[0].t0);

    const lmax = rc.layout(.{ .levels = 99 });
    try std.testing.expectEqual(rc.max_levels, lmax.count);
}
