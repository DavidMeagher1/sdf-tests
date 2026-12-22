const std = @import("std");
const sdf = @import("sdf.zig");
const encode = @import("encode.zig");
const tiles = @import("tiles.zig");
const bricks = @import("bricks.zig");

extern "env" fn __js_print(ptr: [*]const u8, len: usize) void;

pub const raymarch_shader = @embedFile("web/shader.wgsl");
pub var print_buffer: [64 * 1024]u8 = undefined;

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
var grid_scale: f32 = 1.0;
var closeup: bool = false;
var cam_override: bool = false;
var cam_override_pos: [3]f32 = .{ 0.0, 4.0, 4.0 };
var cam_override_tar: [3]f32 = .{ 0.0, 0.0, 0.0 };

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

const Obj = struct {
    idx: sdf.Index,
    base: [3]f32,
    phase: f32,
    cut: ?sdf.Index = null,
};

// Diverse stress palette mirroring the app's 18 material records: translucent
// dielectrics, metals, glossy ceramic, emissive orbs, translucent metal and
// translucent emitter (docs/materials.md, stress diversity branch).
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
    .{ .albedo = .{ 1.00, 0.50, 0.16, 1.0 }, .params = .{ 0.0, 1.0, 0.0, 1.5 }, .emission = .{ 1.00, 0.50, 0.16, 1.5 } }, // 10 emissive warm
    .{ .albedo = .{ 0.16, 0.62, 1.00, 1.0 }, .params = .{ 0.0, 1.0, 0.0, 1.5 }, .emission = .{ 0.16, 0.62, 1.00, 1.5 } }, // 11 emissive cyan
    .{ .albedo = .{ 0.25, 0.95, 0.22, 1.0 }, .params = .{ 0.0, 1.0, 0.0, 1.5 }, .emission = .{ 0.25, 0.95, 0.22, 1.5 } }, // 12 emissive green
    .{ .albedo = .{ 0.72, 0.75, 0.80, 1.0 }, .params = .{ 1.0, 0.28, 0.50, 1.5 } }, // 13 brushed steel (metallic)
    .{ .albedo = .{ 1.00, 0.72, 0.28, 1.0 }, .params = .{ 1.0, 0.18, 0.50, 1.5 } }, // 14 gold (metallic)
    .{ .albedo = .{ 0.88, 0.88, 0.92, 1.0 }, .params = .{ 0.0, 0.12, 0.80, 1.5 } }, // 15 glossy ceramic
    .{ .albedo = .{ 0.40, 0.62, 0.95, 0.45 }, .params = .{ 1.0, 0.16, 0.50, 1.5 } }, // 16 translucent blue metal
    .{ .albedo = .{ 1.00, 0.35, 0.25, 0.45 }, .params = .{ 0.0, 0.60, 0.50, 1.5 }, .emission = .{ 1.00, 0.35, 0.25, 1.4 } }, // 17 translucent warm emitter
};

const grid_mats = [_]u32{ 0, 1, 5, 6, 7, 15, 13, 14, 16, 17 };

export fn shader_ptr() [*]const u8 {
    return raymarch_shader.ptr;
}

export fn shader_len() usize {
    return raymarch_shader.len;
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
    const nf: f32 = @floatFromInt(n);
    const spacing: f32 = if (n <= 8)
        (if (n > 1) @min(1.7, 8.0 / (nf - 1.0)) else 1.7)
    else
        1.2;
    const extent = (nf - 1.0) * spacing;
    grid_scale = @max(1.0, extent / 8.0);
    const floor_half = @max(10.0, extent * 0.5 + 2.0);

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
            const base = [3]f32{ x, -0.5 + rest_h, z };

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

    try scene.tree_3d.append(allocator, .{
        .material = 3,
        .shape = .{ .light_directional = .{ .direction = .{ 0.3, 1.0, 0.4 }, .intensity = 1.0, .angle = 0.07 } },
    });

    const point_mats = [_]u32{ 4, 8, 9 };
    const s2 = grid_scale * grid_scale;
    const point_intensity = [_]f32{ 10.0 * s2, 10.0 * s2, 6.0 * s2 };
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

var scene_ready = false;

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
    const vol = encode.volumeFor(bounds, 0.5, 0.20, 224);
    camera.vol_min = .{ vol.min[0], vol.min[1], vol.min[2], 0 };
    camera.vol_size = .{ vol.size[0], vol.size[1], vol.size[2], 0 };
    camera.vol_dim = .{ vol.dim[0], vol.dim[1], vol.dim[2], 0 };
}

export fn _init(grid: u32) void {
    build(grid) catch |e| print("stress scene error: {}\n", .{e}) catch {};
    encodeScene() catch |e| print("encode error: {}\n", .{e}) catch {};
    setupVolume();
}

export fn _update(time: f32) void {
    camera.time = time;
    const g = grid_scale;
    if (cam_override) {
        camera.pos[0] = cam_override_pos[0];
        camera.pos[1] = cam_override_pos[1];
        camera.pos[2] = cam_override_pos[2];
        camera.tar[0] = cam_override_tar[0];
        camera.tar[1] = cam_override_tar[1];
        camera.tar[2] = cam_override_tar[2];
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
