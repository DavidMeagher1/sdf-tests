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

var scene: sdf.Scene = undefined;
var program: []encode.Instr = &.{};
var diff_idx: sdf.Index = 0;
var light_idx: sdf.Index = 0;
var cam_override: bool = false;
var cam_override_pos: [3]f32 = .{ 0.0, 4.0, 4.0 };
var cam_override_tar: [3]f32 = .{ 0.0, 0.0, 0.0 };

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

const materials = [_]encode.Material{
    .{ .albedo = .{ 0.90, 0.45, 0.25, 0.3 } }, // body: translucent orange
    .{ .albedo = .{ 0.20, 0.65, 0.75, 0.3 } }, // cut interior: teal
    .{ .albedo = .{ 0.35, 0.35, 0.38, 0.6 } }, // floor: translucent gray
    .{ .albedo = .{ 1.00, 0.95, 0.85, 1.0 } }, // directional light: warm white
    .{ .albedo = .{ 0.55, 0.65, 1.00, 1.0 } }, // point light: cool blue
};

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

fn buildScene() !void {
    scene.tree_3d = try sdf.Tree(3).init(allocator);
    scene.tree_2d = try sdf.Tree(2).init(allocator);

    try scene.tree_3d.append(allocator, .{
        .shape = .{ .ellipsoid = .{ .radii = .{ 1.0, 1.0, 1.0 } } },
    });
    try scene.tree_3d.append(allocator, .{
        .op = .difference,
        .material = 1,
        .centroid = .{ 0.0, 0.7, 0.0 },
        .shape = .{ .ellipsoid = .{ .radii = @splat(0.6) } },
    });
    diff_idx = @intCast(scene.tree_3d.items.items.len - 1);
    try scene.tree_3d.append(allocator, .{
        .material = 2,
        .centroid = .{ 0.0, -1.5, 0.0 },
        .shape = .{ .orthotope = .{ .half = .{ 10.0, 1.0, 10.0 } } },
    });
    try scene.tree_3d.append(allocator, .{
        .material = 3,
        .shape = .{ .light_directional = .{ .direction = .{ -0.7, 1.0, 0.4 }, .intensity = 1.0, .angle = 0.07 } },
    });
    light_idx = @intCast(scene.tree_3d.items.items.len);
    try scene.tree_3d.append(allocator, .{
        .material = 4,
        .centroid = .{ 2.0, 2.0, 1.0 },
        .shape = .{ .light_point = .{ .intensity = 8.0, .range = 8.0, .radius = 0.18 } },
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
    camera.shadow_dim[0] = (@as(u32, @intFromFloat(camera.res[0])) + 1) / 2;
    camera.shadow_dim[1] = (@as(u32, @intFromFloat(camera.res[1])) + 1) / 2;
}

// Baked SDF volume setup (Claybook / UE mesh distance field style):
// one 3D grid over the scene bounds, evaluated on the GPU each frame.
fn setupVolume() void {
    const bounds = encode.sceneBounds(program) orelse {
        camera.vol_dim = .{ 0, 0, 0, 0 };
        return;
    };
    const vol = encode.volumeFor(bounds, 0.5, 0.12, 224);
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
    buildScene() catch |e| print("scene error: {}\n", .{e}) catch {};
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
    } else {
        camera.pos = .{ 0.0, 4.0, 4.0, 0.0 };
        camera.tar = .{ 0.0, 0.0, 0.0, 0.0 };
    }

    scene.tree_3d.items.items[diff_idx].data.centroid = .{
        0.5 * @cos(time),
        0.5 + 0.5 * @sin(time),
        0.0,
    };
    scene.tree_3d.items.items[light_idx].data.centroid = .{
        2.0 * @cos(time),
        2.0 + 0.5 * @sin(time),
        2.0 * @sin(time),
    };
    encodeScene() catch {};
}
