const std = @import("std");
const sdf = @import("sdf.zig");
const encode = @import("encode.zig");
const tiles = @import("tiles.zig");
const bricks = @import("bricks.zig");
const rc3d = @import("rc3d.zig");

extern "env" fn __js_print(ptr: [*]const u8, len: usize) void;

pub const app_shader = @embedFile("web/shader.wgsl");
pub const rc_shader = @embedFile("rc3dstress/rc.wgsl");
pub const comp_shader = @embedFile("rc3dstress/composite.wgsl");
pub var print_buffer: [128 * 1024]u8 = undefined;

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

var scene: sdf.Scene = undefined;
var program: []encode.Instr = &.{};
var objs: std.ArrayList(Obj) = .empty;
var point_lights = [3]sdf.Index{ 0, 0, 0 };
var orb_idx = [10]sdf.Index{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
var orb_total: usize = 3;
var extra_orb_base = [7][3]f32{
    .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 },
};
var emit_count: u32 = 0;
var scene_mode: u32 = 0;
var light_scale: f32 = 1.0;
var scene_extent: f32 = 0.0;
var grid_scale: f32 = 1.0;
var closeup: bool = false;
var cam_override: bool = false;
var cam_override_pos: [3]f32 = .{ 0.0, 4.0, 4.0 };
var cam_override_tar: [3]f32 = .{ 0.0, 0.0, 0.0 };
var grid_n: u32 = 3;

// RC cascade config (set from JS before _init) and meta buffer.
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

const Obj = struct {
    idx: sdf.Index,
    base: [3]f32,
    phase: f32,
    cut: ?sdf.Index = null,
};

// Diverse stress palette (same 18 records as the app; docs/materials.md).
// Emitters 10-12 use albedo * 1.5 radiance; 17 is a translucent warm emitter.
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
    .{ .albedo = .{ 1.00, 0.50, 0.16, 1.0 }, .params = .{ 0.0, 1.0, 0.0, 1.5 }, .emission = .{ 1.00, 0.50, 0.16, 1.5 } }, // 10 RC emitter: warm
    .{ .albedo = .{ 0.16, 0.62, 1.00, 1.0 }, .params = .{ 0.0, 1.0, 0.0, 1.5 }, .emission = .{ 0.16, 0.62, 1.00, 1.5 } }, // 11 RC emitter: cyan
    .{ .albedo = .{ 0.25, 0.95, 0.22, 1.0 }, .params = .{ 0.0, 1.0, 0.0, 1.5 }, .emission = .{ 0.25, 0.95, 0.22, 1.5 } }, // 12 RC emitter: green
    .{ .albedo = .{ 0.72, 0.75, 0.80, 1.0 }, .params = .{ 1.0, 0.28, 0.50, 1.5 } }, // 13 brushed steel (metallic)
    .{ .albedo = .{ 1.00, 0.72, 0.28, 1.0 }, .params = .{ 1.0, 0.18, 0.50, 1.5 } }, // 14 gold (metallic)
    .{ .albedo = .{ 0.88, 0.88, 0.92, 1.0 }, .params = .{ 0.0, 0.12, 0.80, 1.5 } }, // 15 glossy ceramic
    .{ .albedo = .{ 0.40, 0.62, 0.95, 0.45 }, .params = .{ 1.0, 0.16, 0.50, 1.5 } }, // 16 translucent blue metal
    .{ .albedo = .{ 1.00, 0.35, 0.25, 0.45 }, .params = .{ 0.0, 0.60, 0.50, 1.5 }, .emission = .{ 1.00, 0.35, 0.25, 1.4 } }, // 17 translucent warm emitter
};

const grid_mats = [_]u32{ 0, 1, 5, 6, 7, 15, 13, 14, 16, 17 };

export fn _set_closeup(on: u32) void {
    closeup = on != 0;
}

export fn _set_camera_override(active: u32, px: f32, py: f32, pz: f32, tx: f32, ty: f32, tz: f32) void {
    cam_override = active != 0;
    if (cam_override) {
        cam_override_pos = .{ px, py, pz };
        cam_override_tar = .{ tx, ty, tz };
    }
}

export fn _set_rc(w0: u32, h0: u32, az0: u32, pol0: u32, levels: u32, t0: f32) void {
    rc_cfg.w0 = w0;
    rc_cfg.h0 = h0;
    rc_cfg.az0 = az0;
    rc_cfg.pol0 = pol0;
    rc_cfg.levels = levels;
    rc_cfg.t0 = t0;
}

export fn _set_emit(count: u32) void {
    emit_count = @min(count, 64);
}

export fn _set_scene(mode: u32) void {
    scene_mode = if (mode == 1) 1 else 0;
}

export fn _set_light_scale(scale: f32) void {
    light_scale = @max(0.0, @min(scale, 4.0));
}

fn buildRcLayout() void {
    rc_cfg.res_w = @intFromFloat(camera.res[0]);
    rc_cfg.res_h = @intFromFloat(camera.res[1]);
    rc_layout = rc3d.layout(rc_cfg);
    for (0..rc3d.max_levels) |i| {
        rc_meta_buf[i] = if (i < rc_layout.count) rc_layout.metas[i] else std.mem.zeroes(rc3d.CascadeMeta);
    }
}

export fn app_shader_ptr() [*]const u8 {
    return app_shader.ptr;
}

export fn app_shader_len() usize {
    return app_shader.len;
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

export fn shader_ptr() [*]const u8 {
    return app_shader.ptr;
}

export fn shader_len() usize {
    return app_shader.len;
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

pub fn print(comptime fmt: []const u8, args: anytype) !void {
    var writer = std.Io.Writer.fixed(&print_buffer);
    try writer.print(fmt, args);
    const written = writer.buffered();
    __js_print(written.ptr, written.len);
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

export fn _tile_overflow_count() u32 {
    return tiles.overflow_tiles;
}

fn build(grid: u32) !void {
    if (scene_ready) {
        scene.tree_3d.deinit(allocator);
        scene.tree_2d.deinit(allocator);
        objs.deinit(allocator);
    }
    scene.tree_3d = try sdf.Tree(3).init(allocator);
    scene.tree_2d = try sdf.Tree(2).init(allocator);
    scene_ready = true;
    objs = .empty;

    const n = std.math.clamp(grid, 1, 32);
    grid_n = n;
    const nf: f32 = @floatFromInt(n);
    const dim = scene_mode == 1;
    const spacing: f32 = if (dim)
        1.8
    else if (n <= 8)
        (if (n > 1) @min(1.7, 8.0 / (nf - 1.0)) else 1.7)
    else
        1.2;
    const extent = (nf - 1.0) * spacing;
    scene_extent = extent;
    grid_scale = @max(1.0, extent / 8.0);
    const margin: f32 = if (dim) 3.0 else 2.0;
    const floor_half = @max(@as(f32, 10.0), extent * 0.5 + margin);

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
            // Dim gallery: objects float in layered 3D clusters above the
            // floor so the fly camera can weave through them.
            const lift: f32 = if (dim) 2.6 * (0.5 + 0.5 * @sin(fi * 1.9 + fj * 2.7)) else 0.0;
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

    // Optional emissive grid objects (spread deterministically over the grid).
    if (emit_count > 0 and objs.items.len > 0) {
        const count = @min(emit_count, @as(u32, @intCast(objs.items.len)));
        var e: u32 = 0;
        while (e < count) : (e += 1) {
            const oi = (e * @as(u32, @intCast(objs.items.len))) / count;
            const node = &scene.tree_3d.items.items[objs.items[oi].idx].data;
            node.material = 10 + (e % 3);
        }
    }

    // Emissive orbs: 3 moving hero orbs (warm / cyan / green) above the
    // centre, plus 7 more scattered emitters in the dim gallery scene.
    const orb_mats = [_]u32{ 10, 11, 12, 10, 11, 12, 10, 11, 12, 10 };
    const orb_radii = [_]f32{ 0.46, 0.40, 0.36, 0.36, 0.38, 0.34, 0.38, 0.32, 0.35, 0.33 };
    var orb_init = [10][3]f32{
        .{ 0.35, 1.75, -0.45 },
        .{ -0.85, 1.70, 0.35 },
        .{ 1.05, 2.15, -0.95 },
        .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 },
    };
    orb_total = if (dim) 10 else 3;
    if (dim) {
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
    while (oi < orb_total) : (oi += 1) {
        try scene.tree_3d.append(allocator, .{
            .material = orb_mats[oi],
            .centroid = orb_init[oi],
            .shape = .{ .ellipsoid = .{ .radii = @splat(orb_radii[oi]) } },
        });
        orb_idx[oi] = @intCast(scene.tree_3d.items.items.len - 1);
    }

    try scene.tree_3d.append(allocator, .{
        .material = 3,
        .shape = .{ .light_directional = .{ .direction = .{ 0.3, 1.0, 0.4 }, .intensity = 1.0 * light_scale } },
    });

    const point_mats = [_]u32{ 4, 8, 9 };
    const s2 = grid_scale * grid_scale;
    const point_intensity = [_]f32{ 10.0 * s2 * light_scale, 10.0 * s2 * light_scale, 6.0 * s2 * light_scale };
    const point_range = [_]f32{ 9.0 * grid_scale, 9.0 * grid_scale, 7.0 * grid_scale };
    var k: usize = 0;
    while (k < 3) : (k += 1) {
        point_lights[k] = @intCast(scene.tree_3d.items.items.len);
        try scene.tree_3d.append(allocator, .{
            .material = point_mats[k],
            .centroid = .{ 2.0, 2.0, 0.0 },
            .shape = .{ .light_point = .{ .intensity = point_intensity[k], .range = point_range[k] } },
        });
    }
}

var scene_ready = false;

export fn _set_scale(scale: f32) void {
    const s = std.math.clamp(scale, 0.25, 1.0);
    camera.res = .{ @round(720.0 * s), @round(480.0 * s) };
    camera.shadow_dim[0] = (@as(u32, @intFromFloat(camera.res[0])) + 1) / 2;
    camera.shadow_dim[1] = (@as(u32, @intFromFloat(camera.res[1])) + 1) / 2;
}

fn setupVolume() void {
    const bounds = encode.sceneBounds(program) orelse {
        camera.vol_dim = .{ 0, 0, 0, 0 };
        return;
    };
    const vol = encode.volumeFor(bounds, 0.5, 0.20, 224);
    camera.vol_min = .{ vol.min[0], vol.min[1], vol.min[2], 0 };
    camera.vol_size = .{ vol.size[0], vol.size[1], vol.size[2], 0 };
    camera.vol_dim = .{ vol.dim[0], vol.dim[1], vol.dim[2], 0 };
}

export fn _init(grid: u32) void {
    build(grid) catch |e| print("rc3d stress scene error: {}\n", .{e}) catch {};
    applyDefaultCamera(0.0);
    encodeScene() catch |e| print("encode error: {}\n", .{e}) catch {};
    setupVolume();
    buildRcLayout();
    print("rc3d stress: grid {d}x{d} ({d} instr), {d} cascades, {d} texels, {d} probes, t0={d:.2} range={d:.1}\n", .{
        grid_n,
        grid_n,
        program.len,
        rc_layout.count,
        rc_layout.total_texels,
        rc_layout.total_probes,
        rc_layout.metas[0].t1,
        rc3d.maxRange(&rc_layout),
    }) catch {};
}

fn applyDefaultCamera(time: f32) void {
    const g = grid_scale;
    if (cam_override) {
        camera.pos[0] = cam_override_pos[0];
        camera.pos[1] = cam_override_pos[1];
        camera.pos[2] = cam_override_pos[2];
        camera.tar[0] = cam_override_tar[0];
        camera.tar[1] = cam_override_tar[1];
        camera.tar[2] = cam_override_tar[2];
    } else if (scene_mode == 1) {
        // Dim gallery: start inside the edge of the floating object cloud.
        const z: f32 = if (closeup) 4.2 else @max(@as(f32, 3.5), scene_extent * 0.5 + 2.6);
        camera.pos[0] = 0.0;
        camera.pos[1] = if (closeup) 1.9 else 2.35;
        camera.pos[2] = z;
        camera.tar[0] = 0.0;
        camera.tar[1] = 1.15;
        camera.tar[2] = 0.0;
    } else if (closeup) {
        camera.pos[0] = 0.0;
        camera.pos[1] = 4.0;
        camera.pos[2] = 4.0;
        camera.tar[0] = 0.0;
        camera.tar[1] = 0.1;
        camera.tar[2] = 0.0;
    } else {
        camera.pos[0] = 0.0;
        camera.pos[1] = 4.0 * g;
        camera.pos[2] = 4.0 * g;
        camera.tar[0] = 0.0;
        camera.tar[1] = 0.0;
        camera.tar[2] = 0.0;
    }
    _ = time;
}

export fn _update(time: f32) void {
    camera.time = time;
    applyDefaultCamera(time);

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
    if (orb_total > 3) {
        var k: usize = 0;
        while (k < orb_total - 3) : (k += 1) {
            const ph = @as(f32, @floatFromInt(k)) * 1.37 + 0.6;
            const ang = t * 0.32 + ph;
            const b = extra_orb_base[k];
            scene.tree_3d.items.items[orb_idx[3 + k]].data.centroid = .{
                b[0] + 0.38 * @cos(ang),
                b[1] + 0.20 * @sin(ang * 1.3 + 0.4),
                b[2] + 0.38 * @sin(ang),
            };
        }
    }

    scene.tree_3d.items.items[point_lights[0]].data.centroid = .{
        2.5 * grid_scale * @cos(t * 0.9),
        2.0 * grid_scale + 0.6 * grid_scale * @sin(t * 1.3),
        2.5 * grid_scale * @sin(t * 0.9),
    };
    scene.tree_3d.items.items[point_lights[1]].data.centroid = .{
        3.0 * grid_scale * @cos(t * 0.7 + 2.2),
        2.2 * grid_scale + 0.5 * grid_scale * @cos(t * 1.1),
        3.0 * grid_scale * @sin(t * 0.7 + 2.2),
    };
    scene.tree_3d.items.items[point_lights[2]].data.centroid = .{
        1.8 * grid_scale * @cos(t * 1.2 + 4.0),
        1.5 * grid_scale + 0.4 * grid_scale * @sin(t * 1.7),
        1.8 * grid_scale * @sin(t * 1.2 + 4.0),
    };

    encodeScene() catch {};
}
