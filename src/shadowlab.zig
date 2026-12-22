const std = @import("std");
const sdf = @import("sdf.zig");
const encode = @import("encode.zig");
const tiles = @import("tiles.zig");
const bricks = @import("bricks.zig");

extern "env" fn __js_print(ptr: [*]const u8, len: usize) void;

pub const app_shader = @embedFile("web/shader.wgsl");
pub const lab_shader = @embedFile("shadowlab/lab.wgsl");
pub const comp_shader = @embedFile("shadowlab/comp.wgsl");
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
var scene_ready: bool = false;
var program: []encode.Instr = &.{};
var objs: std.ArrayList(Obj) = .empty;
var point_lights = [3]sdf.Index{ 0, 0, 0 };
var grid_scale: f32 = 1.0;
var closeup: bool = false;
var scene_mode: u32 = 0;
var grid_n: u32 = 3;
var cam_override: bool = false;
var cam_override_pos: [3]f32 = .{ 0.0, 4.0, 4.0 };
var cam_override_tar: [3]f32 = .{ 0.0, 0.0, 0.0 };
var cam_default_pos: [3]f32 = .{ 0.0, 2.6, 7.8 };
var cam_default_tar: [3]f32 = .{ 0.0, 1.5, -1.0 };

// Per light slot: source size used by the per-light variant and the reference:
// directional lights store half-angle in radians, point lights store radius.
var light_aux: [8][4]f32 = .{
    .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 },
    .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 },
};

const Obj = struct {
    idx: sdf.Index,
    base: [3]f32,
    phase: f32,
    cut: ?sdf.Index = null,
};

// Alpha drives thin-shell opacity/transparency and tints the occluded part
// (same material convention as the app and stress pages).
const materials = [_]encode.Material{
    .{ .albedo = .{ 0.90, 0.45, 0.25, 0.3 } }, // 0 orange, translucent
    .{ .albedo = .{ 0.20, 0.65, 0.75, 0.3 } }, // 1 teal, translucent
    .{ .albedo = .{ 0.55, 0.56, 0.60, 1.0 } }, // 2 matte gray receiver
    .{ .albedo = .{ 1.00, 0.95, 0.85, 1.0 } }, // 3 directional light: warm white
    .{ .albedo = .{ 0.55, 0.65, 1.00, 1.0 } }, // 4 point light: cool blue
    .{ .albedo = .{ 0.75, 0.35, 0.85, 0.45 } }, // 5 purple, translucent
    .{ .albedo = .{ 0.35, 0.80, 0.40, 0.75 } }, // 6 green, translucent
    .{ .albedo = .{ 0.95, 0.85, 0.30, 0.9 } }, // 7 yellow, near opaque
    .{ .albedo = .{ 1.00, 0.50, 0.35, 1.0 } }, // 8 point light: warm orange
    .{ .albedo = .{ 0.40, 1.00, 0.75, 1.0 } }, // 9 point light: mint
    .{ .albedo = .{ 0.80, 0.25, 0.20, 1.0 } }, // 10 opaque red caster
    .{ .albedo = .{ 0.25, 0.45, 0.95, 0.5 } }, // 11 blue, translucent
    .{ .albedo = .{ 0.78, 0.78, 0.76, 1.0 } }, // 12 matte white receiver
    .{ .albedo = .{ 0.55, 0.38, 0.25, 1.0 } }, // 13 matte brown caster
};

const grid_mats = [_]u32{ 0, 1, 5, 6, 7 };

export fn app_shader_ptr() [*]const u8 {
    return app_shader.ptr;
}

export fn app_shader_len() usize {
    return app_shader.len;
}

export fn lab_shader_ptr() [*]const u8 {
    return lab_shader.ptr;
}

export fn lab_shader_len() usize {
    return lab_shader.len;
}

export fn comp_shader_ptr() [*]const u8 {
    return comp_shader.ptr;
}

export fn comp_shader_len() usize {
    return comp_shader.len;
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

export fn light_info_ptr() [*]const u8 {
    return @ptrCast(&light_aux);
}

export fn light_info_bytes() usize {
    return @sizeOf(@TypeOf(light_aux));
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

export fn _set_closeup(on: u32) void {
    closeup = on != 0;
}

export fn _set_scene(mode: u32) void {
    scene_mode = if (mode == 1) 1 else if (mode == 2) 2 else 0;
}

export fn _set_camera_override(active: u32, px: f32, py: f32, pz: f32, tx: f32, ty: f32, tz: f32) void {
    cam_override = active != 0;
    if (cam_override) {
        cam_override_pos = .{ px, py, pz };
        cam_override_tar = .{ tx, ty, tz };
    }
}

export fn _set_sources(angle: f32, r0: f32, r1: f32, r2: f32) void {
    if (angle >= 0.0) light_aux[0][0] = angle;
    if (r0 >= 0.0) light_aux[1][0] = r0;
    if (r1 >= 0.0) light_aux[2][0] = r1;
    if (r2 >= 0.0) light_aux[3][0] = r2;
}

fn resetScene() !void {
    if (scene_ready) {
        scene.tree_3d.deinit(allocator);
        scene.tree_2d.deinit(allocator);
        objs.deinit(allocator);
    }
    scene.tree_3d = try sdf.Tree(3).init(allocator);
    scene.tree_2d = try sdf.Tree(2).init(allocator);
    objs = .empty;
    scene_ready = true;
    light_aux = std.mem.zeroes(@TypeOf(light_aux));
}

fn addEllipsoid(mat: u32, c: [3]f32, r: [3]f32) !sdf.Index {
    try scene.tree_3d.append(allocator, .{
        .material = mat,
        .centroid = .{ c[0], c[1], c[2] },
        .shape = .{ .ellipsoid = .{ .radii = .{ r[0], r[1], r[2] } } },
    });
    return @intCast(scene.tree_3d.items.items.len - 1);
}

fn addBox(mat: u32, c: [3]f32, half: [3]f32, round: f32) !sdf.Index {
    try scene.tree_3d.append(allocator, .{
        .material = mat,
        .centroid = .{ c[0], c[1], c[2] },
        .shape = .{ .orthotope = .{ .half = .{ half[0], half[1], half[2] }, .round = round } },
    });
    return @intCast(scene.tree_3d.items.items.len - 1);
}

fn addCylinder(mat: u32, c: [3]f32, half_axis: [3]f32, ra: f32, rb: f32, round: f32) !sdf.Index {
    try scene.tree_3d.append(allocator, .{
        .material = mat,
        .centroid = .{ c[0], c[1], c[2] },
        .shape = .{ .cylinder = .{ .half_axis = .{ half_axis[0], half_axis[1], half_axis[2] }, .radius_a = ra, .radius_b = rb, .round = round } },
    });
    return @intCast(scene.tree_3d.items.items.len - 1);
}

fn addToroid(mat: u32, c: [3]f32, major: f32, minor: f32) !sdf.Index {
    try scene.tree_3d.append(allocator, .{
        .material = mat,
        .centroid = .{ c[0], c[1], c[2] },
        .shape = .{ .toroid = .{ .major_radius = major, .minor_radius = minor } },
    });
    return @intCast(scene.tree_3d.items.items.len - 1);
}

fn addDirLight(mat: u32, dir: [3]f32, intensity: f32) !void {
    try scene.tree_3d.append(allocator, .{
        .material = mat,
        .shape = .{ .light_directional = .{ .direction = .{ dir[0], dir[1], dir[2] }, .intensity = intensity } },
    });
}

fn addPointLight(mat: u32, c: [3]f32, intensity: f32, range: f32, slot: usize) !void {
    point_lights[slot] = @intCast(scene.tree_3d.items.items.len);
    try scene.tree_3d.append(allocator, .{
        .material = mat,
        .centroid = .{ c[0], c[1], c[2] },
        .shape = .{ .light_point = .{ .intensity = intensity, .range = range } },
    });
}

// Contact hardening + translucent stack scene: opaque receivers, a resting
// sphere, a rounded box, a cylinder, a torus, a near-wall sphere, and three
// offset glass panels that a directional shadow ray crosses in sequence.
fn buildContact() !void {
    cam_default_pos = .{ 0.9, 2.7, 7.8 };
    cam_default_tar = .{ -0.2, 1.7, -1.0 };
    camera.fov = 1.15;

    _ = try addBox(2, .{ 0.0, -0.5, 0.0 }, .{ 8.0, 0.5, 8.0 }, 0.0);
    _ = try addBox(12, .{ 0.0, 3.0, -3.3 }, .{ 8.0, 3.5, 0.25 }, 0.0);
    _ = try addEllipsoid(10, .{ 0.0, 0.8, 0.2 }, .{ 0.8, 0.8, 0.8 });
    _ = try addBox(7, .{ 2.3, 0.9, 0.1 }, .{ 0.8, 0.8, 0.8 }, 0.15);
    _ = try addCylinder(5, .{ -2.4, 1.0, 0.3 }, .{ 0.0, 1.0, 0.0 }, 0.35, 0.5, 0.05);
    _ = try addToroid(0, .{ 0.9, 0.25, -1.3 }, 0.55, 0.2);
    _ = try addEllipsoid(11, .{ 1.4, 2.2, -2.5 }, .{ 0.38, 0.38, 0.38 });
    _ = try addBox(5, .{ -3.50, 1.40, -0.60 }, .{ 1.05, 1.45, 0.07 }, 0.0);
    _ = try addBox(0, .{ -3.31, 1.847, -0.355 }, .{ 1.05, 1.45, 0.07 }, 0.0);
    _ = try addBox(6, .{ -3.12, 2.294, -0.11 }, .{ 1.05, 1.45, 0.07 }, 0.0);
    _ = try addBox(13, .{ 3.6, 2.4, -2.75 }, .{ 0.7, 0.7, 0.25 }, 0.1);

    try addDirLight(3, .{ 0.35, 0.82, 0.45 }, 1.0);
    try addPointLight(4, .{ 3.6, 4.4, 3.6 }, 38.0, 13.0, 0);
    try addPointLight(8, .{ -4.2, 3.2, 3.2 }, 30.0, 12.0, 1);
    try addPointLight(9, .{ 0.5, 2.6, 4.6 }, 10.0, 9.0, 2);
    light_aux[0][0] = 0.06;
    light_aux[1][0] = 0.18;
    light_aux[2][0] = 0.40;
    light_aux[3][0] = 0.07;
}

// Closer view of the glass-panel stack with an opaque sphere to the left and
// a glass sphere to the right, to compare multi-occluder tint accumulation.
fn buildStack() !void {
    cam_default_pos = .{ 0.5, 2.5, 6.4 };
    cam_default_tar = .{ 0.0, 1.6, -0.8 };
    camera.fov = 1.2;

    _ = try addBox(2, .{ 0.0, -0.5, 0.0 }, .{ 7.0, 0.5, 7.0 }, 0.0);
    _ = try addBox(12, .{ 0.0, 2.8, -2.6 }, .{ 7.0, 3.3, 0.2 }, 0.0);
    _ = try addEllipsoid(10, .{ -2.6, 0.9, 0.2 }, .{ 0.9, 0.9, 0.9 });
    _ = try addEllipsoid(11, .{ 1.8, 0.85, 0.0 }, .{ 0.85, 0.85, 0.85 });
    _ = try addBox(7, .{ 2.8, 1.0, -1.3 }, .{ 0.7, 0.7, 0.35 }, 0.1);
    _ = try addBox(0, .{ -0.20, 1.60, 0.90 }, .{ 1.0, 1.5, 0.07 }, 0.0);
    _ = try addBox(5, .{ 0.05, 2.047, 1.145 }, .{ 1.0, 1.5, 0.07 }, 0.0);
    _ = try addBox(6, .{ 0.30, 2.494, 1.39 }, .{ 1.0, 1.5, 0.07 }, 0.0);

    try addDirLight(3, .{ 0.35, 0.82, 0.45 }, 1.0);
    try addPointLight(4, .{ 3.8, 4.2, 3.0 }, 36.0, 12.0, 0);
    try addPointLight(8, .{ -3.8, 3.0, 2.8 }, 28.0, 11.0, 1);
    try addPointLight(9, .{ 0.0, 2.2, 4.0 }, 8.0, 8.0, 2);
    light_aux[0][0] = 0.05;
    light_aux[1][0] = 0.22;
    light_aux[2][0] = 0.50;
    light_aux[3][0] = 0.06;
}

// 1k-SDF stress grid (same layout as src/stress.zig) for performance checks.
fn buildGrid(grid: u32) !void {
    camera.fov = 1.5708;
    const n = std.math.clamp(grid, 1, 32);
    grid_n = n;
    const nf: f32 = @floatFromInt(n);
    const spacing: f32 = if (n <= 8)
        (if (n > 1) @min(1.7, 8.0 / (nf - 1.0)) else 1.7)
    else
        1.2;
    const extent = (nf - 1.0) * spacing;
    grid_scale = @max(1.0, extent / 8.0);
    const floor_half = @max(10.0, extent * 0.5 + 2.0);

    _ = try addBox(2, .{ 0.0, -1.5, 0.0 }, .{ floor_half, 1.0, floor_half }, 0.0);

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

            const idx: sdf.Index = switch (kind) {
                0 => try addEllipsoid(mat, base, .{ 0.45, 0.45, 0.45 }),
                1 => try addToroid(mat, base, 0.30, 0.17),
                2 => try addBox(mat, base, .{ 0.34, 0.34, 0.34 }, 0.10),
                else => blk: {
                    try scene.tree_3d.append(allocator, .{
                        .material = mat,
                        .centroid = .{ base[0], base[1], base[2] },
                        .shape = .{ .orthoplex = .{ .radius = 0.55 } },
                    });
                    break :blk @intCast(scene.tree_3d.items.items.len - 1);
                },
            };

            var obj = Obj{ .idx = idx, .base = base, .phase = phase, .cut = null };
            if ((i * 2 + j) % 3 == 0) {
                try scene.tree_3d.appendTo(allocator, idx, .{
                    .op = .difference,
                    .material = 1,
                    .centroid = .{ base[0], base[1], base[2] },
                    .shape = .{ .ellipsoid = .{ .radii = @splat(0.22) } },
                });
                obj.cut = @intCast(scene.tree_3d.items.items.len - 1);
            }
            try objs.append(allocator, obj);
        }
    }

    try addDirLight(3, .{ 0.3, 1.0, 0.4 }, 1.0);
    const point_mats = [_]u32{ 4, 8, 9 };
    const s2 = grid_scale * grid_scale;
    const point_intensity = [_]f32{ 10.0 * s2, 10.0 * s2, 6.0 * s2 };
    const point_range = [_]f32{ 9.0 * grid_scale, 9.0 * grid_scale, 7.0 * grid_scale };
    var k: usize = 0;
    while (k < 3) : (k += 1) {
        try addPointLight(point_mats[k], .{ 2.0, 2.0, 0.0 }, point_intensity[k], point_range[k], k);
    }
    light_aux[0][0] = 0.07;
    light_aux[1][0] = 0.12 * grid_scale;
    light_aux[2][0] = 0.30 * grid_scale;
    light_aux[3][0] = 0.06 * grid_scale;
}

export fn _set_scale(scale: f32) void {
    const s = std.math.clamp(scale, 0.25, 1.0);
    camera.res = .{ @round(720.0 * s), @round(480.0 * s) };
    camera.shadow_dim[0] = (@as(u32, @intFromFloat(camera.res[0])) + 3) / 4;
    camera.shadow_dim[1] = (@as(u32, @intFromFloat(camera.res[1])) + 3) / 4;
}

fn setupVolume() void {
    const bounds = encode.sceneBounds(program) orelse {
        camera.vol_dim = .{ 0, 0, 0, 0 };
        return;
    };
    const target: f32 = if (scene_mode == 2) 0.20 else 0.12;
    const max_dim: u32 = if (scene_mode == 2) 224 else 192;
    const vol = encode.volumeFor(bounds, 0.5, target, max_dim);
    camera.vol_min = .{ vol.min[0], vol.min[1], vol.min[2], 0 };
    camera.vol_size = .{ vol.size[0], vol.size[1], vol.size[2], 0 };
    camera.vol_dim = .{ vol.dim[0], vol.dim[1], vol.dim[2], 0 };
}

export fn _init(grid: u32) void {
    resetScene() catch |e| print("shadowlab scene error: {}\n", .{e}) catch {};
    if (scene_mode == 0) {
        buildContact() catch |e| print("contact scene error: {}\n", .{e}) catch {};
    } else if (scene_mode == 1) {
        buildStack() catch |e| print("stack scene error: {}\n", .{e}) catch {};
    } else {
        buildGrid(grid) catch |e| print("grid scene error: {}\n", .{e}) catch {};
    }
    encodeScene() catch |e| print("encode error: {}\n", .{e}) catch {};
    setupVolume();
}

export fn _update(time: f32) void {
    camera.time = time;
    const g = grid_scale;
    if (scene_mode == 2) {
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
    } else {
        const src_pos = if (cam_override) cam_override_pos else cam_default_pos;
        const src_tar = if (cam_override) cam_override_tar else cam_default_tar;
        camera.pos[0] = src_pos[0];
        camera.pos[1] = src_pos[1];
        camera.pos[2] = src_pos[2];
        camera.tar[0] = src_tar[0];
        camera.tar[1] = src_tar[1];
        camera.tar[2] = src_tar[2];
        encodeScene() catch {};
    }
}
