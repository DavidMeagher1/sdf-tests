const std = @import("std");

pub const max_levels: u32 = 8;
pub const max_prims: u32 = 32;

pub const Config = struct {
    w0: u32 = 181,
    h0: u32 = 121,
    n0: u32 = 8,
    levels: u32 = 7,
    t0_mul: f32 = 6.0,
    half_w: f32 = 3.0,
    half_h: f32 = 2.0,
};

pub const CascadeMeta = extern struct {
    offset: u32,
    w: u32,
    h: u32,
    dirs: u32,
    dp: f32,
    t0: f32,
    t1: f32,
    pad: f32,
};

pub const Layout = struct {
    metas: [max_levels]CascadeMeta = undefined,
    count: u32 = 0,
    total_texels: u32 = 0,
    origin: [2]f32 = .{ 0, 0 },
    dx0: f32 = 0,
};

// Flatland radiance cascades (Sannikov, "Radiance Cascades", Flatland section):
// cascade i has probe spacing dp0 * 2^i, direction count n0 * 2^i, and
// covers the radiance interval [t0, t1]:
//   cascade 0: [0, t0_base]
//   cascade i: [2^(i-1) * t0_base, 2^i * t0_base]
// Adjacent intervals are merged front-to-back down to cascade 0.
pub fn layout(cfg: Config) Layout {
    var out = Layout{};
    const levels = std.math.clamp(cfg.levels, 1, max_levels);
    const w0 = @max(cfg.w0, 2);
    const h0 = @max(cfg.h0, 2);
    const n0 = @max(cfg.n0, 4);
    const dx0 = (2.0 * cfg.half_w) / @as(f32, @floatFromInt(w0 - 1));
    const t_base = cfg.t0_mul * dx0;

    out.origin = .{ -cfg.half_w, -cfg.half_h };
    out.dx0 = dx0;

    var offset: u32 = 0;
    var w = w0;
    var h = h0;
    var dirs = n0;
    var dp = dx0;
    for (0..levels) |i| {
        var meta = CascadeMeta{
            .offset = offset,
            .w = w,
            .h = h,
            .dirs = dirs,
            .dp = dp,
            .t0 = 0,
            .t1 = t_base,
            .pad = 0,
        };
        if (i > 0) {
            const shift: u5 = @intCast(i - 1);
            const ti = t_base * @as(f32, @floatFromInt(@as(u32, 1) << shift));
            meta.t0 = ti;
            meta.t1 = ti * 2.0;
        }
        out.metas[i] = meta;
        offset += w * h * dirs;
        // +2 padding probes so every parent probe can be bilinearly sampled
        // from its child cascade at exactly (parent_index / 2).
        w = (w - 1) / 2 + 2;
        h = (h - 1) / 2 + 2;
        dirs *= 2;
        dp *= 2.0;
    }
    out.count = levels;
    out.total_texels = offset;
    return out;
}

pub fn maxRange(l: *const Layout) f32 {
    if (l.count == 0) return 0;
    return l.metas[l.count - 1].t1;
}

pub fn viewDiagonal(cfg: Config) f32 {
    return @sqrt(4.0 * cfg.half_w * cfg.half_w + 4.0 * cfg.half_h * cfg.half_h);
}
