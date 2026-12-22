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
var cam_body_idx: ?sdf.Index = null;
var extra_orb_base = [7][3]f32{
    .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 },
};
var point_lights = [3]sdf.Index{ 0, 0, 0 };
var grid_scale: f32 = 1.0;
var scene_extent: f32 = 0.0;
var scene_mode: u32 = 0;
var orb_total: usize = 10;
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
    scene_mode = if (mode == 1) 1 else 0;
}

export fn light_scale_get() f32 {
    return light_scale;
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
    .{ .albedo = .{ 0.55, 0.78, 0.90, 0.22 }, .params = .{ 0.0, 0.04, 0.90, 1.45 } }, // 18 window glass (mirror/window test)
    .{ .albedo = .{ 0.93, 0.95, 0.98, 1.0 }, .params = .{ 1.0, 0.02, 0.50, 1.50 } }, // 19 mirror (mirror/window test)
    .{ .albedo = .{ 0.55, 0.55, 0.58, 1.0 }, .params = .{ 0.0, 0.85, 0.30, 1.50 } }, // 20 matte room wall/floor (mirror/window test)
    .{ .albedo = .{ 0.82, 0.84, 0.88, 1.0 }, .params = .{ 0.0, 0.90, 0.25, 1.50 }, .emission = .{ 1.00, 0.98, 0.95, 0.55 } }, // 21 studio backdrop behind camera (mirror/window test)
    .{ .albedo = .{ 1.00, 0.92, 0.78, 1.0 } }, // 22 point light: mirror key (mirror/window test)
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
    orb_total = 10;
    cam_body_idx = null;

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
            const kind = (i + j * 2) % 8;
            const rest_h: f32 = switch (kind) {
                0 => 0.45,
                1 => 0.20,
                2 => 0.45,
                3 => 0.55,
                4 => 0.50,
                5 => 0.42,
                6 => 0.42,
                else => 0.45,
            };
            const lift: f32 = 2.6 * (0.5 + 0.5 * @sin(fi * 1.9 + fj * 2.7));
            const base = [3]f32{ x, -0.5 + rest_h + lift, z };

            const node: sdf.SDF(3) = switch (kind) {
                0 => .{ .material = mat, .centroid = base, .shape = .{ .ellipsoid = .{ .radii = @splat(0.45) } } },
                1 => .{ .material = mat, .centroid = base, .shape = .{ .toroid = .{ .major_radius = 0.30, .minor_radius = 0.17 } } },
                2 => .{ .material = mat, .centroid = base, .shape = .{ .orthotope = .{ .half = .{ 0.34, 0.34, 0.34 }, .round = 0.10 } } },
                3 => .{ .material = mat, .centroid = base, .shape = .{ .orthoplex = .{ .radius = 0.55 } } },
                4 => .{ .material = mat, .centroid = base, .shape = .{ .cylinder = .{ .half_axis = .{ 0.0, 0.26, 0.0 }, .radius_a = 0.24, .radius_b = 0.24, .round = 0.24 } } }, // capsule
                5 => .{ .material = mat, .centroid = base, .shape = .{ .cylinder = .{ .half_axis = .{ 0.0, 0.42, 0.0 }, .radius_a = 0.34, .radius_b = 0.0, .round = 0.0 } } }, // cone
                6 => .{ .material = mat, .centroid = base, .shape = .{ .cylinder = .{ .half_axis = .{ 0.0, 0.32, 0.0 }, .radius_a = 0.28, .radius_b = 0.10, .round = 0.10 } } }, // rounded cone
                else => .{ .material = mat, .centroid = base, .shape = .{ .cylinder = .{ .half_axis = .{ 0.0, 0.42, 0.0 }, .radius_a = 0.25, .radius_b = 0.25, .round = 0.03 } } }, // cylinder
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

    // Studio backdrop behind the camera: gives the gallery mirror a lit
    // surface to reflect and feeds soft bounce light into the room.
    try scene.tree_3d.append(allocator, .{
        .material = 21,
        .centroid = .{ 0.0, 3.5, 12.1 },
        .shape = .{ .orthotope = .{ .half = .{ 10.5, 4.0, 0.1 } } },
    });

    // Mirror wall behind the floating object cloud so the main gallery has a
    // reflective focal surface; the camera body orb reflects in it.
    try scene.tree_3d.append(allocator, .{
        .material = 19,
        .centroid = .{ 0.0, 2.2, -10.7 },
        .shape = .{ .orthotope = .{ .half = .{ 5.1, 2.7, 0.07 }, .round = 0.02 } },
    });

    // Camera body orb: an emissive sphere that follows the camera just behind
    // it (position updated every frame in _update), visible in mirrors and
    // feeding a little bounce light into the gallery.
    try scene.tree_3d.append(allocator, .{
        .material = 10,
        .centroid = .{ 0.0, 2.393, 11.078 },
        .shape = .{ .ellipsoid = .{ .radii = @splat(0.36) } },
    });
    cam_body_idx = @intCast(scene.tree_3d.items.items.len - 1);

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

// Window and mirror test room (?scene=mirrors): opaque room, two glass window
// panes on each side near the camera, a large mirror panel on the back wall, a
// mirror sphere, side mirror panels, and a cluster of colored/metallic objects
// plus three emissive hero orbs in front of the mirror. Uses materials 18
// (window glass), 19 (mirror), 20 (matte room) and the existing palette.
fn buildMirrorRoom() !void {
    scene.tree_3d = try sdf.Tree(3).init(allocator);
    scene.tree_2d = try sdf.Tree(2).init(allocator);
    objs = .empty;
    scene_extent = 0.0;
    grid_scale = 1.0;
    orb_total = 3;
    cam_body_idx = null;
    camera.fov = 1.2;

    // Bright studio backdrop wall behind the camera (emissive material 21):
    // mirrors and glass reflect a lit surface instead of the dark sky, and the
    // backdrop also feeds RC bounce light. No ceiling, so the directional key
    // still lights the open-top room.
    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ 0.0, -1.0, 0.5 }, .shape = .{ .orthotope = .{ .half = .{ 9.25, 1.0, 8.0 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ 0.0, 4.0, -6.5 }, .shape = .{ .orthotope = .{ .half = .{ 9.25, 5.0, 0.25 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ -9.25, 4.0, 0.75 }, .shape = .{ .orthotope = .{ .half = .{ 0.25, 5.0, 7.5 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 20, .centroid = .{ 9.25, 4.0, 0.75 }, .shape = .{ .orthotope = .{ .half = .{ 0.25, 5.0, 7.5 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 21, .centroid = .{ 0.0, 4.0, 10.75 }, .shape = .{ .orthotope = .{ .half = .{ 9.25, 5.0, 0.25 } } } });

    // Back mirror panel (4.6 x 2.8 half extents) and side wall mirrors.
    try scene.tree_3d.append(allocator, .{ .material = 19, .centroid = .{ 0.0, 3.4, -6.12 }, .shape = .{ .orthotope = .{ .half = .{ 4.6, 2.8, 0.06 }, .round = 0.02 } } });
    try scene.tree_3d.append(allocator, .{ .material = 19, .centroid = .{ -8.92, 3.2, 0.6 }, .shape = .{ .orthotope = .{ .half = .{ 0.06, 2.6, 3.4 }, .round = 0.02 } } });
    try scene.tree_3d.append(allocator, .{ .material = 19, .centroid = .{ 8.92, 3.2, 0.6 }, .shape = .{ .orthotope = .{ .half = .{ 0.06, 2.6, 3.4 }, .round = 0.02 } } });

    // Mirror sphere in front of the back mirror.
    try scene.tree_3d.append(allocator, .{ .material = 19, .centroid = .{ 0.0, 2.35, -1.8 }, .shape = .{ .ellipsoid = .{ .radii = .{ 0.85, 0.85, 0.85 } } } });

    // Window panes: floor-to-lintel glass sheets on both sides near the camera,
    // with steel mullions/sills so they read as windows. Objects behind show
    // through the glass; reflections are weighted by glass alpha.
    const pane_x = [_]f32{ -5.75, -4.0, 4.0, 5.75 };
    for (pane_x) |px| {
        try scene.tree_3d.append(allocator, .{ .material = 18, .centroid = .{ px, 2.7, 4.6 }, .shape = .{ .orthotope = .{ .half = .{ 0.82, 1.55, 0.04 }, .round = 0.02 } } });
    }
    for ([_]f32{ -4.875, 4.875 }) |cx| {
        try scene.tree_3d.append(allocator, .{ .material = 13, .centroid = .{ cx, 1.08, 4.6 }, .shape = .{ .orthotope = .{ .half = .{ 2.25, 0.07, 0.09 } } } });
        try scene.tree_3d.append(allocator, .{ .material = 13, .centroid = .{ cx, 4.32, 4.6 }, .shape = .{ .orthotope = .{ .half = .{ 2.25, 0.07, 0.09 } } } });
        try scene.tree_3d.append(allocator, .{ .material = 13, .centroid = .{ cx - 0.875, 2.7, 4.6 }, .shape = .{ .orthotope = .{ .half = .{ 0.07, 1.62, 0.10 } } } });
        try scene.tree_3d.append(allocator, .{ .material = 13, .centroid = .{ cx + 0.875, 2.7, 4.6 }, .shape = .{ .orthotope = .{ .half = .{ 0.07, 1.62, 0.10 } } } });
    }

    // Objects in front of the back mirror: translucent, metallic, glossy and
    // window-glass spheres plus emissive hero orbs.
    try scene.tree_3d.append(allocator, .{ .material = 0, .centroid = .{ -2.9, 1.35, -3.4 }, .shape = .{ .ellipsoid = .{ .radii = .{ 0.72, 0.72, 0.72 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 14, .centroid = .{ 2.6, 1.35, -3.8 }, .shape = .{ .ellipsoid = .{ .radii = .{ 0.66, 0.66, 0.66 } } } });
    try scene.tree_3d.append(allocator, .{ .material = 15, .centroid = .{ 1.45, 0.72, -2.7 }, .shape = .{ .orthotope = .{ .half = .{ 0.5, 0.5, 0.5 }, .round = 0.12 } } });
    try scene.tree_3d.append(allocator, .{ .material = 5, .centroid = .{ -1.5, 0.32, -2.4 }, .shape = .{ .toroid = .{ .major_radius = 0.58, .minor_radius = 0.24 } } });
    try scene.tree_3d.append(allocator, .{ .material = 18, .centroid = .{ 3.9, 1.15, -1.6 }, .shape = .{ .ellipsoid = .{ .radii = .{ 0.8, 0.8, 0.8 } } } });

    // Emissive hero orbs (orb_idx[0..2]); positions are animated in _update.
    const hero_init = [3][3]f32{
        .{ 0.35, 1.75, -0.45 },
        .{ -0.85, 1.70, 0.35 },
        .{ 1.05, 2.15, -0.95 },
    };
    const hero_mats = [_]u32{ 10, 11, 12 };
    const hero_radii = [_]f32{ 0.42, 0.36, 0.34 };
    var oi: usize = 0;
    while (oi < 3) : (oi += 1) {
        try scene.tree_3d.append(allocator, .{
            .material = hero_mats[oi],
            .centroid = hero_init[oi],
            .shape = .{ .ellipsoid = .{ .radii = @splat(hero_radii[oi]) } },
        });
        orb_idx[oi] = @intCast(scene.tree_3d.items.items.len - 1);
    }

    // Camera body orb: emissive sphere just behind the default close mirror
    // camera; follows the camera in _update and reflects in the mirrors.
    try scene.tree_3d.append(allocator, .{
        .material = 10,
        .centroid = .{ 0.0, 2.714, -3.141 },
        .shape = .{ .ellipsoid = .{ .radii = @splat(0.36) } },
    });
    cam_body_idx = @intCast(scene.tree_3d.items.items.len - 1);

    try scene.tree_3d.append(allocator, .{
        .material = 3,
        .shape = .{ .light_directional = .{ .direction = .{ 0.3, 1.0, 0.4 }, .intensity = 1.0 * light_scale, .angle = 0.07 } },
    });
    const point_mats = [_]u32{ 4, 8, 9 };
    const point_intensity = [_]f32{ 10.0 * light_scale, 10.0 * light_scale, 6.0 * light_scale };
    const point_range = [_]f32{ 12.0, 12.0, 10.0 };
    const point_radius = [_]f32{ 0.12, 0.30, 0.06 };
    var k: usize = 0;
    while (k < 3) : (k += 1) {
        point_lights[k] = @intCast(scene.tree_3d.items.items.len);
        try scene.tree_3d.append(allocator, .{
            .material = point_mats[k],
            .centroid = .{ 2.0, 2.0, 0.0 },
            .shape = .{ .light_point = .{ .intensity = point_intensity[k], .range = point_range[k], .radius = point_radius[k] } },
        });
    }

    // Vanity-style point light mounted at the top of the back mirror: it sits
    // on the mirror plane (z=-5.72, just in front of the mirror face at
    // z=-6.06) and lights the objects in front of the mirror from the mirror
    // side (their mirror-facing sides/top surfaces, i.e. what the mirror
    // reflection shows), with the lamp itself reflected as a bright bulb.
    try scene.tree_3d.append(allocator, .{
        .material = 22,
        .centroid = .{ 0.0, 5.65, -5.72 },
        .shape = .{ .light_point = .{ .intensity = 60.0 * light_scale, .range = 14.0, .radius = 0.20 } },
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
    if (scene_mode == 1) {
        buildMirrorRoom() catch |e| print("mirror scene error: {}\n", .{e}) catch {};
    } else {
        buildScene() catch |e| print("scene error: {}\n", .{e}) catch {};
    }
    encodeScene() catch |e| print("encode error: {}\n", .{e}) catch {};
    setupVolume();
    buildRcLayout();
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
    } else if (scene_mode == 1) {
        // Window/mirror test room: close in front of the back mirror (camera
        // position/target captured from the console via __fudum.info().camera).
        camera.pos = .{ 0.0, 2.6998293, -3.5210733, 0.0 };
        camera.tar = .{ 0.0, 2.6611485, -4.5203247, 0.0 };
    } else {
        // Dim gallery: start inside the edge of the floating object cloud.
        const z = @max(@as(f32, 3.5), scene_extent * 0.5 + 2.6);
        camera.pos = .{ 0.0, 2.35, z, 0.0 };
        camera.tar = .{ 0.0, 1.15, 0.0, 0.0 };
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
    while (k + 3 < orb_total) : (k += 1) {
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

    if (cam_body_idx) |bi| {
        const px = camera.pos[0];
        const py = camera.pos[1];
        const pz = camera.pos[2];
        var fx = camera.tar[0] - px;
        var fy = camera.tar[1] - py;
        var fz = camera.tar[2] - pz;
        const fl = @sqrt(fx * fx + fy * fy + fz * fz);
        if (fl > 1e-4) {
            fx /= fl;
            fy /= fl;
            fz /= fl;
        } else {
            fx = 0.0;
            fy = 0.0;
            fz = -1.0;
        }
        const d: f32 = 0.38;
        scene.tree_3d.items.items[bi].data.centroid = .{ px - fx * d, py - fy * d, pz - fz * d };
    }

    encodeScene() catch {};
}
