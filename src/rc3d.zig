const std = @import("std");

pub const max_levels: u32 = 8;
pub const max_prims: u32 = 16;
pub const max_mats: u32 = 10;

pub const Config = struct {
    w0: u32 = 72,
    h0: u32 = 48,
    az0: u32 = 8,
    pol0: u32 = 8,
    levels: u32 = 4,
    t0: f32 = 1.0,
    res_w: u32 = 720,
    res_h: u32 = 480,
};

// Per-cascade descriptor for 3D screenspace probes with world-space radiance
// intervals (Sannikov, "Radiance Cascades", screen-space surface probes).
// Spatial probe spacing doubles in both screen axes per cascade; angular
// resolution doubles in one axis per cascade (alternating azimuth / polar),
// so cascade memory halves per level and total memory stays bounded by ~2x
// cascade 0, like the 2D Flatland layout.
pub const CascadeMeta = extern struct {
    offset: u32,
    probe_offset: u32,
    w: u32,
    h: u32,
    az: u32,
    pol: u32,
    dirs: u32,
    double_az: u32,
    step_x: f32,
    step_y: f32,
    origin_x: f32,
    origin_y: f32,
    t0: f32,
    t1: f32,
    pad0: f32,
    pad1: f32,
};

pub const Layout = struct {
    metas: [max_levels]CascadeMeta = undefined,
    count: u32 = 0,
    total_texels: u32 = 0,
    total_probes: u32 = 0,
};

pub fn layout(cfg: Config) Layout {
    var out = Layout{};
    const levels = std.math.clamp(cfg.levels, 1, max_levels);
    const w0 = @max(cfg.w0, 2);
    const h0 = @max(cfg.h0, 2);
    const az0 = @max(cfg.az0, 2);
    const pol0 = @max(cfg.pol0, 2);
    const step_x = @as(f32, @floatFromInt(cfg.res_w)) / @as(f32, @floatFromInt(w0));
    const step_y = @as(f32, @floatFromInt(cfg.res_h)) / @as(f32, @floatFromInt(h0));
    // Fixed lattice origin for every cascade so child probe j sits exactly on
    // parent probe 2j (needed for exact (ix/2, iy/2) merge sampling).
    const origin_x = 0.5 * step_x;
    const origin_y = 0.5 * step_y;

    var offset: u32 = 0;
    var probe_offset: u32 = 0;
    var w = w0;
    var h = h0;
    var sx = step_x;
    var sy = step_y;
    for (0..levels) |i| {
        const az_shift: u5 = @intCast((i + 1) / 2);
        const pol_shift: u5 = @intCast(i / 2);
        const az = az0 * (@as(u32, 1) << az_shift);
        const pol = pol0 * (@as(u32, 1) << pol_shift);
        const dirs = az * pol;
        var meta = CascadeMeta{
            .offset = offset,
            .probe_offset = probe_offset,
            .w = w,
            .h = h,
            .az = az,
            .pol = pol,
            .dirs = dirs,
            .double_az = if (i % 2 == 0) 1 else 0,
            .step_x = sx,
            .step_y = sy,
            .origin_x = origin_x,
            .origin_y = origin_y,
            .t0 = 0,
            .t1 = cfg.t0,
            .pad0 = 0,
            .pad1 = 0,
        };
        if (i > 0) {
            const shift: u5 = @intCast(i - 1);
            const ti = cfg.t0 * @as(f32, @floatFromInt(@as(u32, 1) << shift));
            meta.t0 = ti;
            meta.t1 = ti * 2.0;
        }
        out.metas[i] = meta;
        offset += w * h * dirs;
        probe_offset += w * h;
        // +2 padding probes per axis so parent probes sample child probes at
        // exact coordinates (ix / 2, iy / 2).
        w = (w - 1) / 2 + 2;
        h = (h - 1) / 2 + 2;
        sx *= 2.0;
        sy *= 2.0;
    }
    out.count = levels;
    out.total_texels = offset;
    out.total_probes = probe_offset;
    return out;
}

pub fn maxRange(l: *const Layout) f32 {
    if (l.count == 0) return 0;
    return l.metas[l.count - 1].t1;
}

pub fn childDirIndices(meta: CascadeMeta, ia: u32, ip: u32) [2]u32 {
    if (meta.double_az != 0) {
        const stride = meta.az * 2;
        const d0 = ip * stride + ia * 2;
        return .{ d0, d0 + 1 };
    }
    const stride = meta.az;
    const d0 = (ip * 2) * stride + ia;
    return .{ d0, d0 + stride };
}
