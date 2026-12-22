const std = @import("std");
const rc = @import("rc3d.zig");

extern "env" fn __js_print(ptr: [*]const u8, len: usize) void;

const shader_src = @embedFile("cascades3d/shader.wgsl");
pub var print_buffer: [16 * 1024]u8 = undefined;

pub const Prim3 = extern struct {
    kind: u32,
    mat: u32,
    pad0: u32,
    pad1: u32,
    center: [4]f32,
    params: [4]f32,
};

pub const Mat3 = extern struct {
    albedo: [4]f32,
    emission: [4]f32,
};

pub const SceneBuf = extern struct {
    prims: [rc.max_prims]Prim3,
    materials: [rc.max_mats]Mat3,
    meta: [rc.max_levels]rc.CascadeMeta,
};

var layout_state: rc.Layout = undefined;
var scene_buf: SceneBuf = undefined;
var prim_count: u32 = 0;
var sun: [8]f32 = .{ 1.0, 0.93, 0.82, 1.25, 0.45, 0.85, 0.35, 0.0 };

const idx_cut: u32 = 4;
const idx_main: u32 = 3;
const idx_warm: u32 = 8;
const idx_cyan: u32 = 9;

pub fn print(comptime fmt: []const u8, args: anytype) !void {
    var writer = std.Io.Writer.fixed(&print_buffer);
    try writer.print(fmt, args);
    const written = writer.buffered();
    __js_print(written.ptr, written.len);
}

fn addPrim(kind: u32, mat: u32, cx: f32, cy: f32, cz: f32, p0: f32, p1: f32, p2: f32, p3: f32) void {
    scene_buf.prims[prim_count] = .{
        .kind = kind,
        .mat = mat,
        .pad0 = 0,
        .pad1 = 0,
        .center = .{ cx, cy, cz, 0.0 },
        .params = .{ p0, p1, p2, p3 },
    };
    prim_count += 1;
}

fn setMat(i: usize, albedo: [3]f32, emission: [3]f32) void {
    scene_buf.materials[i] = .{
        .albedo = .{ albedo[0], albedo[1], albedo[2], 0.0 },
        .emission = .{ emission[0], emission[1], emission[2], 0.0 },
    };
}

fn buildScene() void {
    prim_count = 0;

    setMat(0, .{ 0.64, 0.60, 0.54 }, .{ 0, 0, 0 }); // floor warm gray
    setMat(1, .{ 0.46, 0.50, 0.58 }, .{ 0, 0, 0 }); // back wall blue-gray
    setMat(2, .{ 0.58, 0.50, 0.62 }, .{ 0, 0, 0 }); // left wall mauve
    setMat(3, .{ 0.86, 0.24, 0.16 }, .{ 0, 0, 0 }); // red sphere
    setMat(4, .{ 0.12, 0.56, 0.62 }, .{ 0, 0, 0 }); // teal cut cavity
    setMat(5, .{ 0.44, 0.28, 0.72 }, .{ 0, 0, 0 }); // violet
    setMat(6, .{ 0.86, 0.70, 0.20 }, .{ 0, 0, 0 }); // yellow
    setMat(7, .{ 0.0, 0.0, 0.0 }, .{ 4.6, 2.2, 0.6 }); // warm emitter
    setMat(8, .{ 0.0, 0.0, 0.0 }, .{ 0.5, 2.3, 5.0 }); // cyan emitter
    setMat(9, .{ 0.20, 0.50, 0.48 }, .{ 0, 0, 0 }); // sage-teal box

    // Room: floor, back wall, left wall (open right/front for sun).
    addPrim(1, 0, 0.0, -0.25, 0.2, 5.0, 0.25, 5.0, 0.0);
    addPrim(1, 1, 0.0, 1.75, -3.0, 5.0, 1.75, 0.25, 0.0);
    addPrim(1, 2, -3.35, 1.75, 0.8, 0.25, 1.75, 4.2, 0.0);

    // Main sphere with an animated spherical cut on its surface.
    addPrim(0, 3, -0.35, 0.78, -0.15, 0.78, 0.0, 0.0, 0.0);
    addPrim(2, 4, 0.35, 0.78, 0.0, 0.32, 0.0, 0.0, 0.0);

    // Diffuse shapes resting on the floor.
    addPrim(1, 9, 1.55, 0.38, 0.15, 0.48, 0.38, 0.48, 0.06);
    addPrim(1, 6, -1.85, 0.26, 0.55, 0.42, 0.26, 0.42, 0.05);
    addPrim(0, 5, 0.55, 0.28, 1.15, 0.28, 0.0, 0.0, 0.0);

    // Moving emissive orbs.
    addPrim(0, 7, 1.05, 1.35, -1.26, 0.17, 0.0, 0.0, 0.0);
    addPrim(0, 8, 1.75, 1.47, -0.80, 0.15, 0.0, 0.0, 0.0);

    const sl = @sqrt(0.45 * 0.45 + 0.85 * 0.85 + 0.35 * 0.35);
    sun[4] = 0.45 / sl;
    sun[5] = 0.85 / sl;
    sun[6] = 0.35 / sl;
    sun[7] = 0.0;
}

fn updateScene(time: f32) void {
    const t = time;
    // Spherical cut orbits on the main sphere surface.
    const a = t * 0.9;
    var ox = @cos(a);
    var oy = 0.55 * @sin(a);
    var oz = 0.45 * @sin(a * 0.6 + 0.5);
    const ol = @sqrt(ox * ox + oy * oy + oz * oz);
    ox /= ol;
    oy /= ol;
    oz /= ol;
    const mc = scene_buf.prims[idx_main].center;
    scene_buf.prims[idx_cut].center = .{ mc[0] + ox * 0.72, mc[1] + oy * 0.72, mc[2] + oz * 0.72, 0.0 };

    // Warm and cyan orbs drift on non-overlapping paths.
    scene_buf.prims[idx_warm].center = .{
        0.30 + 0.85 * @cos(t * 0.55 + 0.5),
        1.35 + 0.25 * @sin(t * 0.8),
        -1.35 + 0.30 * @sin(t * 0.45 + 0.3),
        0.0,
    };
    scene_buf.prims[idx_cyan].center = .{
        1.90 + 0.35 * @cos(t * 0.5 + 2.0),
        1.35 + 0.30 * @sin(t * 0.7 + 0.4),
        -0.80 + 0.45 * @sin(t * 0.4),
        0.0,
    };
}

export fn shader_ptr() [*]const u8 {
    return shader_src.ptr;
}

export fn shader_len() usize {
    return shader_src.len;
}

export fn scene_ptr() [*]const u8 {
    return @ptrCast(&scene_buf);
}

export fn scene_bytes() usize {
    return @sizeOf(SceneBuf);
}

export fn meta_ptr() [*]const u8 {
    return @ptrCast(&scene_buf.meta);
}

export fn meta_bytes() usize {
    return @sizeOf(rc.CascadeMeta) * rc.max_levels;
}

export fn sun_ptr() [*]const u8 {
    return @ptrCast(&sun);
}

export fn sun_bytes() usize {
    return @sizeOf(@TypeOf(sun));
}

export fn prim_count_get() u32 {
    return prim_count;
}

export fn total_texels_get() u32 {
    return layout_state.total_texels;
}

export fn total_probes_get() u32 {
    return layout_state.total_probes;
}

export fn _init(w0: u32, h0: u32, az0: u32, pol0: u32, levels: u32, t0: f32) void {
    const cfg = rc.Config{
        .w0 = w0,
        .h0 = h0,
        .az0 = az0,
        .pol0 = pol0,
        .levels = levels,
        .t0 = t0,
    };
    layout_state = rc.layout(cfg);
    for (0..rc.max_levels) |i| {
        scene_buf.meta[i] = if (i < layout_state.count)
            layout_state.metas[i]
        else
            std.mem.zeroes(rc.CascadeMeta);
    }
    buildScene();
    updateScene(0.0);
    print("rc3d lab: {d} cascades, {d} texels, {d} probes, t0={d:.3} max_range={d:.2} scene_bytes={d}\n", .{
        layout_state.count,
        layout_state.total_texels,
        layout_state.total_probes,
        layout_state.metas[0].t1,
        rc.maxRange(&layout_state),
        @sizeOf(SceneBuf),
    }) catch {};
}

export fn _update(time: f32) void {
    updateScene(time);
}
