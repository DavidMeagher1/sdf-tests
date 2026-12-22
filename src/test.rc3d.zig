const std = @import("std");
const rc = @import("rc3d.zig");

test "default 3D layout scales probes, directions and intervals" {
    const cfg = rc.Config{};
    const l = rc.layout(cfg);
    try std.testing.expectEqual(@as(u32, 4), l.count);
    try std.testing.expectEqual(@as(u32, 72), l.metas[0].w);
    try std.testing.expectEqual(@as(u32, 48), l.metas[0].h);
    try std.testing.expectEqual(@as(u32, 8), l.metas[0].az);
    try std.testing.expectEqual(@as(u32, 8), l.metas[0].pol);
    try std.testing.expectEqual(@as(u32, 64), l.metas[0].dirs);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), l.metas[0].step_x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), l.metas[0].step_y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), l.metas[0].origin_x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), l.metas[0].t0, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), l.metas[0].t1, 1e-6);

    var i: u32 = 1;
    while (i < l.count) : (i += 1) {
        const prev = l.metas[i - 1];
        const cur = l.metas[i];
        try std.testing.expectEqual(prev.offset + prev.w * prev.h * prev.dirs, cur.offset);
        try std.testing.expectEqual(prev.probe_offset + prev.w * prev.h, cur.probe_offset);
        try std.testing.expectApproxEqAbs(prev.step_x * 2.0, cur.step_x, 1e-5);
        try std.testing.expectApproxEqAbs(prev.step_y * 2.0, cur.step_y, 1e-5);
        try std.testing.expectEqual(prev.origin_x, cur.origin_x);
        try std.testing.expectEqual(prev.origin_y, cur.origin_y);
        try std.testing.expectApproxEqAbs(
            cur.origin_x + 3.0 * cur.step_x,
            prev.origin_x + 6.0 * prev.step_x,
            1e-5,
        );
        try std.testing.expectEqual(prev.dirs * 2, cur.dirs);
        try std.testing.expectApproxEqAbs(prev.t1, cur.t0, 1e-5);
        try std.testing.expectApproxEqAbs(cur.t0 * 2.0, cur.t1, 1e-5);
        try std.testing.expectEqual((i - 1) % 2 == 0, prev.double_az == 1);
        if (prev.double_az == 1) {
            try std.testing.expectEqual(prev.az * 2, cur.az);
            try std.testing.expectEqual(prev.pol, cur.pol);
        } else {
            try std.testing.expectEqual(prev.az, cur.az);
            try std.testing.expectEqual(prev.pol * 2, cur.pol);
        }
    }
    try std.testing.expectEqual(@as(u32, 456320), l.total_texels);
    try std.testing.expectEqual(@as(u32, 4749), l.total_probes);
}

test "3D default cascades cover the lab scene range" {
    const cfg = rc.Config{};
    const l = rc.layout(cfg);
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), rc.maxRange(&l), 1e-5);
}

test "child probes cover every parent bilinear sample" {
    const cfg = rc.Config{ .w0 = 65, .h0 = 43, .az0 = 8, .pol0 = 4, .levels = 7 };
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

        const pair_az = rc.childDirIndices(p, p.az - 1, p.pol - 1);
        try std.testing.expect(pair_az[0] < c.dirs and pair_az[1] < c.dirs);
        const pair0 = rc.childDirIndices(p, 0, 0);
        try std.testing.expect(pair0[0] < c.dirs and pair0[1] < c.dirs);
        const ia = pair0[0] % c.az;
        const ip = pair0[0] / c.az;
        const jb = pair0[1] % c.az;
        const jp = pair0[1] / c.az;
        if (p.double_az == 1) {
            try std.testing.expectEqual(@as(u32, 1), jb - ia);
            try std.testing.expectEqual(ip, jp);
        } else {
            try std.testing.expectEqual(ia, jb);
            try std.testing.expectEqual(@as(u32, 1), jp - ip);
        }
    }
}

test "3D cascade memory stays bounded with padding" {
    const cfg = rc.Config{};
    const l = rc.layout(cfg);
    const m0 = l.metas[0].w * l.metas[0].h * l.metas[0].dirs;
    try std.testing.expect(l.total_texels < m0 * 5 / 2);
    try std.testing.expect(l.total_texels > m0);
}

test "3D layout clamps levels and handles single cascade" {
    const l1 = rc.layout(.{ .levels = 1 });
    try std.testing.expectEqual(@as(u32, 1), l1.count);
    try std.testing.expectEqual(l1.metas[0].w * l1.metas[0].h * l1.metas[0].dirs, l1.total_texels);
    const lmax = rc.layout(.{ .levels = 99 });
    try std.testing.expectEqual(rc.max_levels, lmax.count);
}
