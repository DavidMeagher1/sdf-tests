const std = @import("std");
const fudum = @import("fudum");
const sdf = @import("sdf.zig");
const encode = @import("encode.zig");
const tiles = @import("tiles.zig");
const bricks = @import("bricks.zig");
const rc3d = @import("rc3d.zig");

extern "env" fn __js_print(ptr: [*]const u8, len: usize) void;

pub const raymarch_shader = @embedFile("web/shader.wgsl");
pub const rc_shader = @embedFile("web/rc.wgsl");
pub const comp_shader = @embedFile("web/comp.wgsl");
pub const refl_shader = @embedFile("web/refl.wgsl");
pub const reflfog_shader = @embedFile("web/reflfog.wgsl");
pub const vol_shader = @embedFile("web/vol.wgsl");
pub var print_buffer: [1024 * 1024]u8 = undefined;

const allocator = std.heap.wasm_allocator;

pub const Camera = extern struct {
    res: [2]f32,
    time: f32,
    fov: f32,
    pos: [4]f32,
    tar: [4]f32,
    vol_min: [4]f32,
    vol_size: [4]f32,
    vol_dim: [4]u32,
    shadow_dim: [4]u32,
    brick_dim: [4]u32,
    brick_extra: [4]u32,
};

var camera: Camera = .{
    .res = .{ 720, 480 },
    .time = 0.0,
    .fov = 1.5708,
    .pos = .{ 0.0, 0.0, 4.0, 0.0 },
    .tar = .{ 0.0, 0.0, 0.0, 0.0 },
    .vol_min = .{ 0, 0, 0, 0 },
    .vol_size = .{ 0, 0, 0, 0 },
    .vol_dim = .{ 0, 0, 0, 0 },
    .shadow_dim = .{ 0, 0, 0, 0 },
    .brick_dim = .{ 0, 0, 0, 0 },
    .brick_extra = .{ 0, 0, 0, 0 },
};

const GRID_N: u32 = 10;
const GRID_SPACING: f32 = 1.8;
const LIGHT_SCALE_DEFAULT: f32 = 0.15;
const EMIT_STRENGTH: f32 = 1.5;

const Obj = struct {
    idx: sdf.Index,
    base: [3]f32,
    phase: f32,
    cut: ?sdf.Index = null,
};

var scene: sdf.Scene = undefined;
var program: []encode.Instr = &.{};
var objs: std.ArrayList(Obj) = .empty;
var orb_idx = [10]sdf.Index{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
var extra_orb_base = [7][3]f32{
    .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 },
};
var point_lights = [3]sdf.Index{ 0, 0, 0 };
var grid_scale: f32 = 1.0;
var scene_mode: u32 = 0;
var scene_extent: f32 = 0.0;
var light_scale: f32 = LIGHT_SCALE_DEFAULT;
var cam_override: bool = false;
var cam_override_pos: [3]f32 = .{ 0.0, 2.35, 10.7 };
var cam_override_tar: [3]f32 = .{ 0.0, 1.15, 0.0 };

// Radiance cascades app config (URL-overridable before _init) and layout.
var rc_cfg: rc3d.Config = .{
    .w0 = 72,
    .h0 = 48,
    .az0 = 8,
    .pol0 = 8,
    .levels = 4,
    .t0 = 1.0,
};
var rc_layout: rc3d.Layout = undefined;
var rc_meta_buf: [rc3d.max_levels]rc3d.CascadeMeta = undefined;

export fn _set_camera_override(active: u32, px: f32, py: f32, pz: f32, tx: f32, ty: f32, tz: f32) void {
    cam_override = active != 0;
    if (cam_override) {
        cam_override_pos = .{ px, py, pz };
        cam_override_tar = .{ tx, ty, tz };
    }
}

export fn _set_light_scale(scale: f32) void {
    light_scale = std.math.clamp(scale, 0.0, 4.0);
}

export fn _set_scene(mode: u32) void {
    scene_mode = std.math.clamp(mode, 0, 6);
}

export fn light_scale_get() f32 {
    return light_scale;
}

export fn _node_count() u32 {
    return if (program.len > 0) program[0]._pad[0] else 0;
}

export fn _instr_count() u32 {
    return @intCast(program.len);
}

export fn _light_count() u32 {
    return camera.shadow_dim[2];
}

// Materials (docs/materials.md): albedo RGB + thin-shell alpha, PBR params
// (metallic, roughness, specular, ior), optional emission RGB + strength.
const materials = [_]encode.Material{
    .{ .albedo = .{ 0.90, 0.45, 0.25, 0.3 }, .params = .{ 0.0, 0.65, 0.50, 1.5 } }, // 0 orange, translucent
    .{ .albedo = .{ 0.20, 0.65, 0.75, 0.3 }, .params = .{ 0.0, 0.55, 0.50, 1.5 } }, // 1 teal, cut interior
    .{ .albedo = .{ 0.35, 0.35, 0.38, 0.6 }, .params = .{ 0.0, 0.42, 0.50, 1.5 } }, // 2 floor, translucent gray
    .{ .albedo = .{ 1.00, 0.95, 0.85, 1.0 } }, // 3 directional light: warm white
    .{ .albedo = .{ 0.55, 0.65, 1.00, 1.0 } }, // 4 point light: cool blue
    .{ .albedo = .{ 0.75, 0.35, 0.85, 0.45 }, .params = .{ 0.0, 0.45, 0.55, 1.5 } }, // 5 purple, translucent
    .{ .albedo = .{ 0.35, 0.80, 0.40, 0.75 }, .params = .{ 0.0, 0.70, 0.50, 1.5 } }, // 6 green, translucent
    .{ .albedo = .{ 0.95, 0.85, 0.30, 0.9 }, .params = .{ 0.0, 0.30, 0.60, 1.5 } }, // 7 yellow, nearly opaque
    .{ .albedo = .{ 1.00, 0.50, 0.35, 1.0 } }, // 8 point light: warm orange
    .{ .albedo = .{ 0.40, 1.00, 0.75, 1.0 } }, // 9 point light: mint
    .{ .albedo = .{ 1.00, 0.50, 0.16, 1.0 }, .params = .{ 0.0, 1.0, 0.0, 1.5 }, .emission = .{ 1.00, 0.50, 0.16, EMIT_STRENGTH } }, // 10 emissive warm
    .{ .albedo = .{ 0.16, 0.62, 1.00, 1.0 }, .params = .{ 0.0, 1.0, 0.0, 1.5 }, .emission = .{ 0.16, 0.62, 1.00, EMIT_STRENGTH } }, // 11 emissive cyan
    .{ .albedo = .{ 0.25, 0.95, 0.22, 1.0 }, .params = .{ 0.0, 1.0, 0.0, 1.5 }, .emission = .{ 0.25, 0.95, 0.22, EMIT_STRENGTH } }, // 12 emissive green
    .{ .albedo = .{ 0.72, 0.75, 0.80, 1.0 }, .params = .{ 1.0, 0.28, 0.50, 1.5 } }, // 13 brushed steel (metallic)
    .{ .albedo = .{ 1.00, 0.72, 0.28, 1.0 }, .params = .{ 1.0, 0.18, 0.50, 1.5 } }, // 14 gold (metallic)
    .{ .albedo = .{ 0.88, 0.88, 0.92, 1.0 }, .params = .{ 0.0, 0.12, 0.80, 1.5 } }, // 15 glossy ceramic
    .{ .albedo = .{ 0.40, 0.62, 0.95, 0.45 }, .params = .{ 1.0, 0.16, 0.50, 1.5 } }, // 16 translucent blue metal (showcase)
    .{ .albedo = .{ 1.00, 0.35, 0.25, 0.45 }, .params = .{ 0.0, 0.60, 0.50, 1.5 }, .emission = .{ 1.00, 0.35, 0.25, 1.4 } }, // 17 translucent warm emitter (showcase)
    .{ .albedo = .{ 0.55, 0.78, 0.90, 0.22 }, .params = .{ 0.0, 0.04, 0.90, 1.45 } }, // 18 window glass
    .{ .albedo = .{ 0.93, 0.95, 0.98, 1.0 }, .params = .{ 1.0, 0.02, 0.50, 1.50 } }, // 19 mirror
    .{ .albedo = .{ 0.55, 0.55, 0.58, 1.0 }, .params = .{ 0.0, 0.85, 0.30, 1.50 } }, // 20 matte room wall/floor
    .{ .albedo = .{ 0.82, 0.84, 0.88, 1.0 }, .params = .{ 0.0, 0.90, 0.25, 1.50 }, .emission = .{ 1.00, 0.98, 0.95, 0.55 } }, // 21 studio backdrop
    .{ .albedo = .{ 1.00, 0.92, 0.78, 1.0 } }, // 22 point light: mirror key
    .{ .albedo = .{ 0.95, 0.20, 0.15, 0.32 }, .params = .{ 0.0, 0.08, 0.90, 1.45 } }, // 23 red stained glass
    .{ .albedo = .{ 0.20, 0.90, 0.35, 0.32 }, .params = .{ 0.0, 0.08, 0.90, 1.45 } }, // 24 green stained glass
    .{ .albedo = .{ 0.25, 0.45, 1.00, 0.32 }, .params = .{ 0.0, 0.08, 0.90, 1.45 } }, // 25 blue stained glass
};

const grid_mats = [_]u32{ 0, 1, 5, 6, 7, 15, 13, 14, 16, 17 };

export fn shader_ptr() [*]const u8 {
    return raymarch_shader.ptr;
}

export fn shader_len() usize {
    return raymarch_shader.len;
}

export fn rc_shader_ptr() [*]const u8 {
    return rc_shader.ptr;
}

export fn rc_shader_len() usize {
    return rc_shader.len;
}

export fn comp_shader_ptr() [*]const u8 {
    return comp_shader.ptr;
}

export fn comp_shader_len() usize {
    return comp_shader.len;
}

export fn refl_shader_ptr() [*]const u8 {
    return refl_shader.ptr;
}

export fn refl_shader_len() usize {
    return refl_shader.len;
}

export fn reflfog_shader_ptr() [*]const u8 {
    return reflfog_shader.ptr;
}

export fn reflfog_shader_len() usize {
    return reflfog_shader.len;
}

export fn vol_shader_ptr() [*]const u8 {
    return vol_shader.ptr;
}

export fn vol_shader_len() usize {
    return vol_shader.len;
}

export fn _set_rc(w0: u32, h0: u32, az0: u32, pol0: u32, levels: u32, t0: f32) void {
    rc_cfg.w0 = w0;
    rc_cfg.h0 = h0;
    rc_cfg.az0 = az0;
    rc_cfg.pol0 = pol0;
    rc_cfg.levels = levels;
    rc_cfg.t0 = t0;
}

export fn rc_meta_ptr() [*]const u8 {
    return @ptrCast(&rc_meta_buf);
}

export fn rc_meta_bytes() usize {
    return @sizeOf(rc3d.CascadeMeta) * rc3d.max_levels;
}

export fn rc_total_texels_get() u32 {
    return rc_layout.total_texels;
}

export fn rc_total_probes_get() u32 {
    return rc_layout.total_probes;
}

export fn camera_ptr() [*]const u8 {
    return @ptrCast(&camera);
}

export fn camera_len() usize {
    return @sizeOf(Camera);
}

export fn program_ptr() [*]const u8 {
    return @ptrCast(program.ptr);
}

export fn program_bytes() usize {
    return program.len * @sizeOf(encode.Instr);
}

export fn materials_ptr() [*]const u8 {
    return @ptrCast(&materials);
}

export fn materials_bytes() usize {
    return materials.len * @sizeOf(encode.Material);
}

export fn tile_ptr() [*]const u8 {
    return tiles.ptr();
}

export fn tile_bytes() usize {
    return tiles.bytes();
}

pub fn print(comptime fmt: []const u8, args: anytype) !void {
    var writer = std.Io.Writer.fixed(&print_buffer);
    try writer.print(fmt, args);
    const written = writer.buffered();
    __js_print(written.ptr, written.len);
}

// Dim gallery main scene: 10x10 grid of floating objects in layered clusters
// above a translucent floor, with three moving point lights plus the
// directional key. No emissive materials yet (materials feature branch later).
fn buildScene() !void {
    scene.tree_3d = try sdf.Tree(3).init(allocator);
    scene.tree_2d = try sdf.Tree(2).init(allocator);
    objs = .empty;

    const n = GRID_N;
    const nf: f32 = @floatFromInt(n);
    const spacing = GRID_SPACING;
    const extent = (nf - 1.0) * spacing;
    scene_extent = extent;
    grid_scale = @max(1.0, extent / 8.0);
    const floor_half = @max(@as(f32, 10.0), extent * 0.5 + 3.0);

    try scene.tree_3d.append(allocator, .{
        .material = 2,
        .centroid = .{ 0.0, -1.5, 0.0 },
        .shape = .{ .orthotope = .{ .half = .{ floor_half, 1.0, floor_half } } },
    });

    var i: u32 = 0;
    while (i < n) : (i += 1) {
        var j: u32 = 0;
        while (j < n) : (j += 1) {
            const fi: f32 = @floatFromInt(i);
            const fj: f32 = @floatFromInt(j);
            const x = (fi - (nf - 1.0) * 0.5) * spacing;
            const z = (fj - (nf - 1.0) * 0.5) * spacing;
            const phase = (fi * 7.0 + fj * 13.0) * 0.37;
            const mat = grid_mats[@intCast((i * 3 + j * 5 + i * j) % grid_mats.len)];
            const kind = (i + j * 2) % 4;
            const rest_h: f32 = switch (kind) {
                0 => 0.45,
                1 => 0.20,
                2 => 0.45,
                else => 0.55,
            };
            const lift: f32 = 2.6 * (0.5 + 0.5 * @sin(fi * 1.9 + fj * 2.7));
            const base = [3]f32{ x, -0.5 + rest_h + lift, z };

            const node: sdf.SDF(3) = switch (kind) {
                0 => .{ .material = mat, .centroid = base, .shape = .{ .ellipsoid = .{ .radii = @splat(0.45) } } },
                1 => .{ .material = mat, .centroid = base, .shape = .{ .toroid = .{ .major_radius = 0.30, .minor_radius = 0.17 } } },
                2 => .{ .material = mat, .centroid = base, .shape = .{ .orthotope = .{ .half = .{ 0.34, 0.34, 0.34 }, .round = 0.10 } } },
                else => .{ .material = mat, .centroid = base, .shape = .{ .orthoplex = .{ .radius = 0.55 } } },
            };
            try scene.tree_3d.append(allocator, node);
            const idx: sdf.Index = @intCast(scene.tree_3d.items.items.len - 1);

            var obj = Obj{ .idx = idx, .base = base, .phase = phase, .cut = null };
            if ((i * 2 + j) % 3 == 0) {
                try scene.tree_3d.appendTo(allocator, idx, .{
                    .op = .difference,
                    .material = 1,
                    .centroid = base,
                    .shape = .{ .ellipsoid = .{ .radii = @splat(0.22) } },
                });
                obj.cut = @intCast(scene.tree_3d.items.items.len - 1);
            }
            try objs.append(allocator, obj);
        }
    }

    // Showcase pair near the camera so alpha+metallic and alpha+emission are
    // obvious: translucent blue metal on the left, translucent warm emitter on
    // the right, each with grid objects visible through it.
    try scene.tree_3d.append(allocator, .{
        .material = 16,
        .centroid = .{ -3.6, 2.7, 7.1 },
        .shape = .{ .ellipsoid = .{ .radii = .{ 0.62, 0.62, 0.62 } } },
    });
    try scene.tree_3d.append(allocator, .{
        .material = 17,
        .centroid = .{ 3.6, 2.7, 7.1 },
        .shape = .{ .ellipsoid = .{ .radii = .{ 0.62, 0.62, 0.62 } } },
    });

    // Emissive orbs: 3 moving hero orbs (warm / cyan / green) above the centre
    // plus 7 drifting emitters scattered through the dim gallery.
    const orb_mats = [_]u32{ 10, 11, 12, 10, 11, 12, 10, 11, 12, 10 };
    const orb_radii = [_]f32{ 0.46, 0.40, 0.36, 0.36, 0.38, 0.34, 0.38, 0.32, 0.35, 0.33 };
    var orb_init = [10][3]f32{
        .{ 0.35, 1.75, -0.45 },
        .{ -0.85, 1.70, 0.35 },
        .{ 1.05, 2.15, -0.95 },
        .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 },
    };
    {
        const he = @max(extent * 0.5, 1.5);
        const extra_frac = [7][3]f32{
            .{ -0.62, -0.55, 1.45 },
            .{ 0.60, -0.50, 1.95 },
            .{ -0.42, 0.58, 2.15 },
            .{ 0.64, 0.48, 1.55 },
            .{ -0.05, -0.72, 2.35 },
            .{ 0.18, 0.74, 1.30 },
            .{ -0.72, 0.08, 2.55 },
        };
        var k: usize = 0;
        while (k < 7) : (k += 1) {
            const p = [3]f32{ extra_frac[k][0] * he, extra_frac[k][2], extra_frac[k][1] * he };
            extra_orb_base[k] = p;
            orb_init[3 + k] = p;
        }
    }
    var oi: usize = 0;
    while (oi < 10) : (oi += 1) {
        try scene.tree_3d.append(allocator, .{
            .material = orb_mats[oi],
            .centroid = orb_init[oi],
            .shape = .{ .ellipsoid = .{ .radii = @splat(orb_radii[oi]) } },
        });
        orb_idx[oi] = @intCast(scene.tree_3d.items.items.len - 1);
    }

    try scene.tree_3d.append(allocator, .{
        .material = 3,
        .shape = .{ .light_directional = .{ .direction = .{ 0.3, 1.0, 0.4 }, .intensity = 1.0 * light_scale, .angle = 0.07 } },
    });

    const point_mats = [_]u32{ 4, 8, 9 };
    const s2 = grid_scale * grid_scale;
    const point_intensity = [_]f32{ 10.0 * s2 * light_scale, 10.0 * s2 * light_scale, 6.0 * s2 * light_scale };
    const point_range = [_]f32{ 9.0 * grid_scale, 9.0 * grid_scale, 7.0 * grid_scale };
    const point_radius = [_]f32{ 0.12 * grid_scale, 0.30 * grid_scale, 0.06 * grid_scale };
    var k: usize = 0;
    while (k < 3) : (k += 1) {
        point_lights[k] = @intCast(scene.tree_3d.items.items.len);
        try scene.tree_3d.append(allocator, .{
            .material = point_mats[k],
            .centroid = .{ 2.0, 2.0, 0.0 },
            .shape = .{ .light_point = .{ .intensity = point_intensity[k], .range = point_range[k], .radius = point_radius[k] } },
        });
    }
}

// Volumetric window lab (?scene=window): dark room with a stained-glass
// window; a strong warm-white directional key from outside casts colored
// volumetric shafts through red, neutral, green and blue panes into the haze,
// with a few objects and a mirror sphere in/around the beam.
fn buildWindowScene() !void {
    scene.tree_3d = try sdf.Tree(3).init(allocator);
    scene.tree_2d = try sdf.Tree(2).init(allocator);
    objs = .empty;
    scene_extent = 0.0;
    grid_scale = 1.0;
    camera.fov = 1.35;

    // Room shell: x [-5.5, 5.5], y [0, 5], z [-5, 6].
    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ 0.0, -0.5, 0.5 }, .shape = .{ .orthotope = .{ .half = .{ 5.75, 0.5, 5.75 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ 0.0, 5.25, 0.5 }, .shape = .{ .orthotope = .{ .half = .{ 5.75, 0.25, 5.75 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ -5.5, 2.5, 0.5 }, .shape = .{ .orthotope = .{ .half = .{ 0.25, 2.5, 5.75 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ 5.5, 2.5, 0.5 }, .shape = .{ .orthotope = .{ .half = .{ 0.25, 2.5, 5.75 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ 0.0, 2.5, 6.25 }, .shape = .{ .orthotope = .{ .half = .{ 5.75, 2.5, 0.25 } } } });

    // Window wall z = -4.75, opening x [-1.7, 1.7], y [0.35, 3.25].
    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ -3.6, 2.5, -4.75 }, .shape = .{ .orthotope = .{ .half = .{ 1.9, 2.5, 0.25 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ 3.6, 2.5, -4.75 }, .shape = .{ .orthotope = .{ .half = .{ 1.9, 2.5, 0.25 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ 0.0, 0.175, -4.75 }, .shape = .{ .orthotope = .{ .half = .{ 1.7, 0.175, 0.25 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ 0.0, 4.125, -4.75 }, .shape = .{ .orthotope = .{ .half = .{ 1.7, 0.875, 0.25 } } } });

    // Four stained-glass panes: red, neutral glass, green, blue.
    const pane_mats = [_]u32{ 23, 18, 24, 25 };
    const pane_x = [_]f32{ -1.275, -0.425, 0.425, 1.275 };
    for (pane_x, 0..) |px, pi| {
        try scene.tree_3d.append(allocator, .{ .material = pane_mats[pi], .centroid = .{ px, 1.8, -4.75 }, .shape = .{ .orthotope = .{ .half = .{ 0.405, 1.43, 0.035 }, .round = 0.015 } } });
    }
    for ([_]f32{ -1.7, -0.85, 0.0, 0.85, 1.7 }) |mx| {
        try scene.tree_3d.append(allocator, .{ .material = 13, .centroid = .{ mx, 1.8, -4.75 }, .shape = .{ .orthotope = .{ .half = .{ 0.04, 1.48, 0.07 } } } });
    }
    for ([_]f32{ 0.3, 3.3 }) |my| {
        try scene.tree_3d.append(allocator, .{ .material = 13, .centroid = .{ 0.0, my, -4.75 }, .shape = .{ .orthotope = .{ .half = .{ 1.76, 0.05, 0.07 } } } });
    }

    // Bright backdrop outside the window so the stained glass reads.
    try scene.tree_3d.append(allocator, .{ .material = 21, .centroid = .{ 0.0, 2.4, -6.6 }, .shape = .{ .orthotope = .{ .half = .{ 3.6, 2.4, 0.1 } } } });

    // Objects in the room / beam.
    try scene.tree_3d.append(allocator, .{ .material = 15, .centroid = .{ -0.35, 0.55, -0.9 }, .shape = .{ .ellipsoid = .{ .radii = .{ 0.55, 0.55, 0.55 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 19, .centroid = .{ 1.25, 0.65, -1.9 }, .shape = .{ .ellipsoid = .{ .radii = .{ 0.65, 0.65, 0.65 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 0, .centroid = .{ -1.55, 0.5, 0.5 }, .shape = .{ .ellipsoid = .{ .radii = .{ 0.5, 0.5, 0.5 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 14, .centroid = .{ 1.6, 0.4, 1.1 }, .shape = .{ .orthotope = .{ .half = .{ 0.35, 0.4, 0.35 }, .round = 0.06 } } });

    // Strong warm-white key from outside/above-left through the window.
    try scene.tree_3d.append(allocator, .{
        .material = 3,
        .shape = .{ .light_directional = .{ .direction = .{ 0.14, 0.55, -1.0 }, .intensity = 3.0 * light_scale, .angle = 0.045 } },
    });
    // Weak warm fill so the room is not completely black outside the beam.
    try scene.tree_3d.append(allocator, .{
        .material = 8,
        .centroid = .{ 2.2, 3.5, 3.2 },
        .shape = .{ .light_point = .{ .intensity = 1.4 * light_scale, .range = 11.0, .radius = 0.16 } },
    });
}

// Reflection stress hall (?n=1..5): camera fills the view with a mirror wall;
// behind the camera are rows of alternating glass / translucent-metal panes
// with steel frames, contact objects resting near the floor, floating mixed
// objects, moving emissive orbs, two static point lights plus three moving
// points and the directional key (6 lights). Exercises the bounded bounce
// loop, alpha thin-shell chains, mirror-on-mirror recursion, contact accuracy
// and per-hit cone shadows under worst-case full-screen reflection fill.
fn buildReflStress(n_in: u32) !void {
    scene.tree_3d = try sdf.Tree(3).init(allocator);
    scene.tree_2d = try sdf.Tree(2).init(allocator);
    objs = .empty;
    const n: u32 = std.math.clamp(n_in, 1, 5);
    const nf: f32 = @floatFromInt(n);
    scene_extent = 0.0;
    grid_scale = 1.0;
    camera.fov = 1.2;

    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ 0.0, -1.0, 0.0 }, .shape = .{ .orthotope = .{ .half = .{ 10.0, 1.0, 10.0 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ 0.0, 4.0, -7.25 }, .shape = .{ .orthotope = .{ .half = .{ 10.0, 5.0, 0.25 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ -10.25, 4.0, 1.5 }, .shape = .{ .orthotope = .{ .half = .{ 0.25, 5.0, 10.5 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ 10.25, 4.0, 1.5 }, .shape = .{ .orthotope = .{ .half = .{ 0.25, 5.0, 10.5 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 21, .centroid = .{ 0.0, 4.0, 11.5 }, .shape = .{ .orthotope = .{ .half = .{ 10.0, 5.0, 0.25 } } } });

    try scene.tree_3d.append(allocator, .{ .material = 19, .centroid = .{ 0.0, 3.4, -6.88 }, .shape = .{ .orthotope = .{ .half = .{ 6.5, 3.3, 0.06 }, .round = 0.02 } } });
    try scene.tree_3d.append(allocator, .{ .material = 19, .centroid = .{ -9.94, 3.2, 0.5 }, .shape = .{ .orthotope = .{ .half = .{ 0.06, 2.8, 4.5 }, .round = 0.02 } } });
    try scene.tree_3d.append(allocator, .{ .material = 19, .centroid = .{ 9.94, 3.2, 0.5 }, .shape = .{ .orthotope = .{ .half = .{ 0.06, 2.8, 4.5 }, .round = 0.02 } } });

    const step = 7.0 / nf;
    var r: u32 = 0;
    while (r < n) : (r += 1) {
        const fr: f32 = @floatFromInt(r);
        const pane_z = 0.2 + fr * step;
        const pane_mat: u32 = if (r % 2 == 0) 18 else 16;
        try scene.tree_3d.append(allocator, .{ .material = pane_mat, .centroid = .{ 0.0, 2.2, pane_z }, .shape = .{ .orthotope = .{ .half = .{ 3.3, 1.5, 0.04 }, .round = 0.02 } } });
        for ([_]f32{ -3.38, 3.38 }) |px| {
            try scene.tree_3d.append(allocator, .{ .material = 13, .centroid = .{ px, 2.2, pane_z }, .shape = .{ .orthotope = .{ .half = .{ 0.07, 1.6, 0.08 } } } });
        }
        for ([_]f32{ 0.66, 3.74 }) |py| {
            try scene.tree_3d.append(allocator, .{ .material = 13, .centroid = .{ 0.0, py, pane_z }, .shape = .{ .orthotope = .{ .half = .{ 3.38, 0.07, 0.08 } } } });
        }
    }

    const contact_mats = [_]u32{ 15, 13, 14, 19, 0, 5, 16, 10, 11, 12, 17, 18, 1, 6, 7 };
    const float_mats = [_]u32{ 0, 1, 5, 6, 7, 15, 13, 14, 16, 17, 18, 19, 10, 11, 12 };
    const spacing_x = 12.4 / nf;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        var j: u32 = 0;
        while (j < n) : (j += 1) {
            const fi: f32 = @floatFromInt(i);
            const fj: f32 = @floatFromInt(j);
            const x = (fi - (nf - 1.0) * 0.5) * spacing_x;
            const z = 0.2 + (fj + 0.5) * step;
            const phase = (fi * 7.0 + fj * 13.0) * 0.37;

            const ckind = (i + j * 2) % 5;
            const cmat = contact_mats[@intCast((i * 3 + j * 5 + i * j) % contact_mats.len)];
            const cshape: sdf.SDF(3) = switch (ckind) {
                0 => .{ .material = cmat, .centroid = .{ x, 0.49, z }, .shape = .{ .ellipsoid = .{ .radii = @splat(0.45) } } },
                1 => .{ .material = cmat, .centroid = .{ x, 0.23, z }, .shape = .{ .toroid = .{ .major_radius = 0.34, .minor_radius = 0.20 } } },
                2 => .{ .material = cmat, .centroid = .{ x, 0.51, z }, .shape = .{ .orthotope = .{ .half = .{ 0.36, 0.36, 0.36 }, .round = 0.10 } } },
                3 => .{ .material = cmat, .centroid = .{ x, 0.60, z }, .shape = .{ .orthoplex = .{ .radius = 0.55 } } },
                else => .{ .material = cmat, .centroid = .{ x, 0.30, z }, .shape = .{ .ellipsoid = .{ .radii = @splat(0.28) } } },
            };
            try scene.tree_3d.append(allocator, cshape);

            const fkind = (i + j * 2 + 1) % 4;
            const fmat = float_mats[@intCast((i * 5 + j * 3 + i * j) % float_mats.len)];
            const lift: f32 = 1.35 + 1.5 * (0.5 + 0.5 * @sin(fi * 1.9 + fj * 2.7));
            const base = [3]f32{ x, lift, z };
            const fshape: sdf.SDF(3) = switch (fkind) {
                0 => .{ .material = fmat, .centroid = base, .shape = .{ .ellipsoid = .{ .radii = @splat(0.42) } } },
                1 => .{ .material = fmat, .centroid = base, .shape = .{ .toroid = .{ .major_radius = 0.30, .minor_radius = 0.17 } } },
                2 => .{ .material = fmat, .centroid = base, .shape = .{ .orthotope = .{ .half = .{ 0.32, 0.32, 0.32 }, .round = 0.10 } } },
                else => .{ .material = fmat, .centroid = base, .shape = .{ .orthoplex = .{ .radius = 0.50 } } },
            };
            try scene.tree_3d.append(allocator, fshape);
            const idx: sdf.Index = @intCast(scene.tree_3d.items.items.len - 1);
            try objs.append(allocator, .{ .idx = idx, .base = base, .phase = phase, .cut = null });
        }
    }

    const orb_mats = [_]u32{ 10, 11, 12, 17, 10, 11, 12, 17, 10, 11 };
    const orb_radii = [_]f32{ 0.46, 0.40, 0.36, 0.38, 0.34, 0.36, 0.32, 0.35, 0.33, 0.34 };
    const extra = [7][3]f32{
        .{ -2.2, 1.6, 1.2 },
        .{ 2.4, 1.8, 2.4 },
        .{ -3.4, 2.4, 3.6 },
        .{ 3.2, 2.2, 4.8 },
        .{ -1.8, 2.8, 5.8 },
        .{ 1.6, 1.5, 6.6 },
        .{ 4.6, 2.9, 3.0 },
    };
    var oi: usize = 0;
    while (oi < 10) : (oi += 1) {
        const init_pos: [3]f32 = if (oi < 3)
            [3]f32{ 0.35 * @as(f32, @floatFromInt(oi + 1)), 1.75, 0.3 }
        else blk: {
            const k = oi - 3;
            extra_orb_base[k] = extra[k];
            break :blk extra[k];
        };
        try scene.tree_3d.append(allocator, .{
            .material = orb_mats[oi],
            .centroid = init_pos,
            .shape = .{ .ellipsoid = .{ .radii = @splat(orb_radii[oi]) } },
        });
        orb_idx[oi] = @intCast(scene.tree_3d.items.items.len - 1);
    }

    try scene.tree_3d.append(allocator, .{
        .material = 3,
        .shape = .{ .light_directional = .{ .direction = .{ 0.3, 1.0, 0.4 }, .intensity = 1.0 * light_scale, .angle = 0.07 } },
    });
    const point_mats = [_]u32{ 4, 8, 9 };
    const point_intensity = [_]f32{ 10.0 * light_scale, 10.0 * light_scale, 6.0 * light_scale };
    const point_range = [_]f32{ 11.0, 11.0, 9.0 };
    const point_radius = [_]f32{ 0.14, 0.30, 0.07 };
    var k: usize = 0;
    while (k < 3) : (k += 1) {
        point_lights[k] = @intCast(scene.tree_3d.items.items.len);
        try scene.tree_3d.append(allocator, .{
            .material = point_mats[k],
            .centroid = .{ 2.0, 2.0, 0.0 },
            .shape = .{ .light_point = .{ .intensity = point_intensity[k], .range = point_range[k], .radius = point_radius[k] } },
        });
    }
    // Mirror key (vanity style) + warm fill: 6 lights total with the three
    // moving points and the directional key.
    try scene.tree_3d.append(allocator, .{
        .material = 22,
        .centroid = .{ 0.0, 5.65, -6.35 },
        .shape = .{ .light_point = .{ .intensity = 70.0 * light_scale, .range = 16.0, .radius = 0.20 } },
    });
    try scene.tree_3d.append(allocator, .{
        .material = 8,
        .centroid = .{ 0.0, 3.6, 5.0 },
        .shape = .{ .light_point = .{ .intensity = 16.0 * light_scale, .range = 16.0, .radius = 0.15 } },
    });
}

fn encodeScene() !void {
    const next = try encode.encode(3, allocator, &scene.tree_3d);
    if (program.len != 0) allocator.free(program);
    program = next;
    tiles.build(program, camera.res[0], camera.res[1], camera.fov, .{ camera.pos[0], camera.pos[1], camera.pos[2] }, .{ camera.tar[0], camera.tar[1], camera.tar[2] });
    const light_start = if (program.len > 0) program[0]._pad[1] else 0;
    const light_count: u32 = if (program.len > light_start) @intCast(program.len - light_start) else 0;
    camera.shadow_dim[2] = light_count;
    const info = bricks.build(
        program,
        .{ camera.vol_min[0], camera.vol_min[1], camera.vol_min[2] },
        .{ camera.vol_size[0], camera.vol_size[1], camera.vol_size[2] },
        .{ camera.vol_dim[0], camera.vol_dim[1], camera.vol_dim[2] },
    );
    camera.brick_dim = .{ info.bdim[0], info.bdim[1], info.bdim[2], info.static_count };
    camera.brick_extra = .{ info.static_start, info.static_len, 0, 0 };
    camera.shadow_dim[3] = info.dynamic_count;
}

export fn _take_static_dirty() u32 {
    return if (bricks.takeStaticDirty()) 1 else 0;
}

export fn _set_scale(scale: f32) void {
    const s = std.math.clamp(scale, 0.25, 1.0);
    camera.res = .{ @round(720.0 * s), @round(480.0 * s) };
    camera.shadow_dim[0] = (@as(u32, @intFromFloat(camera.res[0])) + 3) / 4;
    camera.shadow_dim[1] = (@as(u32, @intFromFloat(camera.res[1])) + 3) / 4;
}

// Baked SDF volume setup (Claybook / UE mesh distance field style):
// one 3D grid over the scene bounds, evaluated on the GPU each frame.
fn setupVolume() void {
    const bounds = encode.sceneBounds(program) orelse {
        camera.vol_dim = .{ 0, 0, 0, 0 };
        return;
    };
    const vol = encode.volumeFor(bounds, 0.5, 0.10, 224);
    camera.vol_min = .{ vol.min[0], vol.min[1], vol.min[2], 0 };
    camera.vol_size = .{ vol.size[0], vol.size[1], vol.size[2], 0 };
    camera.vol_dim = .{ vol.dim[0], vol.dim[1], vol.dim[2], 0 };
}

fn buildRcLayout() void {
    rc_cfg.res_w = @intFromFloat(camera.res[0]);
    rc_cfg.res_h = @intFromFloat(camera.res[1]);
    rc_layout = rc3d.layout(rc_cfg);
    for (0..rc3d.max_levels) |i| {
        rc_meta_buf[i] = if (i < rc_layout.count) rc_layout.metas[i] else std.mem.zeroes(rc3d.CascadeMeta);
    }
}

export fn _init() void {
    if (scene_mode == 6) {
        buildWindowScene() catch |e| print("window scene error: {}\n", .{e}) catch {};
    } else if (scene_mode >= 1) {
        buildReflStress(scene_mode) catch |e| print("reflstress scene error: {}\n", .{e}) catch {};
    } else {
        buildScene() catch |e| print("scene error: {}\n", .{e}) catch {};
    }
    encodeScene() catch |e| print("encode error: {}\n", .{e}) catch {};
    setupVolume();
    if (scene_mode >= 1) {
        // Re-encode with the final volume dims so the brick maps and printed
        // brick counts are valid before the first frame.
        encodeScene() catch |e| print("encode error: {}\n", .{e}) catch {};
    }
    buildRcLayout();
    print("reflstress n={d} nodes={d} lights={d} vol={d}x{d}x{d} bricks={d}+{d} fov={d:.2}\n", .{
        scene_mode,
        if (program.len > 0) program[0]._pad[0] else 0,
        camera.shadow_dim[2],
        camera.vol_dim[0],
        camera.vol_dim[1],
        camera.vol_dim[2],
        camera.brick_dim[3],
        camera.shadow_dim[3],
        camera.fov,
    }) catch {};
}

export fn _update(time: f32) void {
    camera.time = time;
    if (cam_override) {
        camera.pos[0] = cam_override_pos[0];
        camera.pos[1] = cam_override_pos[1];
        camera.pos[2] = cam_override_pos[2];
        camera.tar[0] = cam_override_tar[0];
        camera.tar[1] = cam_override_tar[1];
        camera.tar[2] = cam_override_tar[2];
    } else if (scene_mode == 6) {
        // Volumetric window lab camera: sees the stained-glass window and the
        // colored shafts slanting down across the room.
        camera.pos = .{ 2.6, 1.75, 3.4, 0.0 };
        camera.tar = .{ -0.4, 1.2, -2.2, 0.0 };
    } else if (scene_mode >= 1) {
        // Full-screen mirror view for the reflection stress hall.
        camera.pos = .{ 0.0, 2.7, -4.15, 0.0 };
        camera.tar = .{ 0.0, 2.55, -5.15, 0.0 };
    } else {
        // Dim gallery: start inside the edge of the floating object cloud.
        const z = @max(@as(f32, 3.5), scene_extent * 0.5 + 2.6);
        camera.pos = .{ 0.0, 2.35, z, 0.0 };
        camera.tar = .{ 0.0, 1.15, 0.0, 0.0 };
    }

    // Volumetric window lab is static: keep camera ray tiles in sync and skip
    // the gallery/stress orb and point-light animation.
    if (scene_mode == 6) {
        encodeScene() catch {};
        return;
    }

    for (objs.items) |o| {
        const bob = 0.10 * @sin(time * 1.3 + o.phase);
        const y = o.base[1] + bob;
        scene.tree_3d.items.items[o.idx].data.centroid = .{ o.base[0], y, o.base[2] };
        if (o.cut) |ci| {
            const a = time * 1.5 + o.phase;
            scene.tree_3d.items.items[ci].data.centroid = .{
                o.base[0] + 0.18 * @cos(a),
                y + 0.05,
                o.base[2] + 0.18 * @sin(a),
            };
        }
    }

    const t = time;
    scene.tree_3d.items.items[orb_idx[0]].data.centroid = .{
        0.35 + 0.75 * @cos(t * 0.55 + 0.4),
        1.75 + 0.25 * @sin(t * 0.8),
        -0.45 + 0.55 * @sin(t * 0.4 + 0.2),
    };
    scene.tree_3d.items.items[orb_idx[1]].data.centroid = .{
        -0.85 + 0.55 * @cos(t * 0.5 + 2.0),
        1.70 + 0.25 * @sin(t * 0.7 + 0.5),
        0.35 + 0.45 * @sin(t * 0.47 + 1.0),
    };
    scene.tree_3d.items.items[orb_idx[2]].data.centroid = .{
        1.05 + 0.40 * @sin(t * 0.45 + 1.0),
        2.15 + 0.25 * @cos(t * 0.6),
        -0.95 + 0.35 * @cos(t * 0.5),
    };
    var k: usize = 0;
    while (k < 7) : (k += 1) {
        const ph = @as(f32, @floatFromInt(k)) * 1.37 + 0.6;
        const ang = t * 0.32 + ph;
        const b = extra_orb_base[k];
        scene.tree_3d.items.items[orb_idx[3 + k]].data.centroid = .{
            b[0] + 0.38 * @cos(ang),
            b[1] + 0.20 * @sin(ang * 1.3 + 0.4),
            b[2] + 0.38 * @sin(ang),
        };
    }

    const g = grid_scale;
    scene.tree_3d.items.items[point_lights[0]].data.centroid = .{
        2.5 * g * @cos(t * 0.9),
        2.0 * g + 0.6 * g * @sin(t * 1.3),
        2.5 * g * @sin(t * 0.9),
    };
    scene.tree_3d.items.items[point_lights[1]].data.centroid = .{
        3.0 * g * @cos(t * 0.7 + 2.2),
        2.2 * g + 0.5 * g * @cos(t * 1.1),
        3.0 * g * @sin(t * 0.7 + 2.2),
    };
    scene.tree_3d.items.items[point_lights[2]].data.centroid = .{
        1.8 * g * @cos(t * 1.2 + 4.0),
        1.5 * g + 0.4 * g * @sin(t * 1.7),
        1.8 * g * @sin(t * 1.2 + 4.0),
    };

    encodeScene() catch {};
}
