const std = @import("std");
const rc = @import("rc.zig");

extern "env" fn __js_print(ptr: [*]const u8, len: usize) void;

const shader_src = @embedFile("cascades/shader.wgsl");
pub var print_buffer: [16 * 1024]u8 = undefined;

pub const Prim = extern struct {
    kind: u32,
    mat: u32,
    center: [2]f32,
    params: [4]f32,
};

pub const Mat = extern struct {
    albedo: [4]f32,
    emission: [4]f32,
};

var layout_state: rc.Layout = undefined;
var prims: [rc.max_prims]Prim = undefined;
var prim_count: u32 = 0;
var materials: [10]Mat = undefined;
var sun: [8]f32 = .{ 1.0, 0.93, 0.82, 1.2, 0.42, 0.91, 0.0, 0.0 };

const idx_cut: u32 = 4;
const idx_pillar: u32 = 3;
const idx_purple: u32 = 6;
const idx_warm: u32 = 10;
const idx_cyan: u32 = 11;
const idx_green: u32 = 12;

pub fn print(comptime fmt: []const u8, args: anytype) !void {
    var writer = std.Io.Writer.fixed(&print_buffer);
    try writer.print(fmt, args);
    const written = writer.buffered();
    __js_print(written.ptr, written.len);
}

fn addPrim(kind: u32, mat: u32, cx: f32, cy: f32, p0: f32, p1: f32, p2: f32) void {
    prims[prim_count] = .{
        .kind = kind,
        .mat = mat,
        .center = .{ cx, cy },
        .params = .{ p0, p1, p2, 0.0 },
    };
    prim_count += 1;
}

fn setMat(i: usize, albedo: [3]f32, emission: [3]f32) void {
    materials[i] = .{
        .albedo = .{ albedo[0], albedo[1], albedo[2], 0.0 },
        .emission = .{ emission[0], emission[1], emission[2], 0.0 },
    };
}

fn buildScene() void {
    prim_count = 0;

    setMat(0, .{ 0.66, 0.62, 0.56 }, .{ 0, 0, 0 }); // floor warm gray
    setMat(1, .{ 0.72, 0.70, 0.66 }, .{ 0, 0, 0 }); // left wall
    setMat(2, .{ 0.56, 0.46, 0.62 }, .{ 0, 0, 0 }); // right wall purple
    setMat(3, .{ 0.86, 0.22, 0.16 }, .{ 0, 0, 0 }); // red
    setMat(4, .{ 0.12, 0.58, 0.64 }, .{ 0, 0, 0 }); // teal
    setMat(5, .{ 0.44, 0.26, 0.74 }, .{ 0, 0, 0 }); // violet
    setMat(6, .{ 0.88, 0.72, 0.18 }, .{ 0, 0, 0 }); // yellow
    setMat(7, .{ 0.0, 0.0, 0.0 }, .{ 4.6, 2.2, 0.6 }); // warm emitter
    setMat(8, .{ 0.0, 0.0, 0.0 }, .{ 0.5, 2.3, 5.0 }); // cyan emitter
    setMat(9, .{ 0.0, 0.0, 0.0 }, .{ 0.7, 3.4, 0.7 }); // green emitter

    // Arena: floor + side walls, open top for the directional sun.
    addPrim(1, 0, 0.0, -2.06, 3.5, 0.24, 0.0);
    addPrim(1, 1, -2.98, 0.20, 0.30, 2.25, 0.0);
    addPrim(1, 2, 2.98, 0.20, 0.30, 2.25, 0.0);

    // Static / animated diffuse shapes.
    addPrim(0, 3, 0.0, -1.30, 0.50, 0.0, 0.0); // red pillar with cut
    addPrim(2, 0, 0.0, -1.30, 0.20, 0.0, 0.0); // cut circle inside pillar
    addPrim(1, 4, -1.55, -1.52, 0.42, 0.30, 0.06); // teal box on floor
    addPrim(0, 5, -2.00, 0.15, 0.38, 0.0, 0.0); // bobbing violet circle
    addPrim(1, 6, 1.45, -1.54, 0.40, 0.28, 0.05); // yellow box on floor
    addPrim(0, 4, 1.75, -0.15, 0.33, 0.0, 0.0); // teal circle
    addPrim(0, 3, 0.15, 1.55, 0.14, 0.0, 0.0); // small red circle

    // Moving emissive orbs.
    addPrim(0, 7, -0.75, 0.45, 0.16, 0.0, 0.0); // warm
    addPrim(0, 8, 0.95, 0.85, 0.14, 0.0, 0.0); // cyan
    addPrim(0, 9, -1.25, 1.50, 0.11, 0.0, 0.0); // green

    const sl = @sqrt(0.42 * 0.42 + 0.91 * 0.91);
    sun[4] = 0.42 / sl;
    sun[5] = 0.91 / sl;
}

fn updateScene(time: f32) void {
    const t = time;
    // Cut circle orbits inside the red pillar (keeps a moving hole).
    prims[idx_cut].center = .{
        prims[idx_pillar].center[0] + 0.24 * @cos(t * 1.1),
        prims[idx_pillar].center[1] + 0.24 * @sin(t * 1.1),
    };
    // Violet circle bobs gently.
    prims[idx_purple].center[1] = 0.15 + 0.15 * @sin(t * 0.9);
    // Warm / cyan / green emissive orbs drift on non-overlapping paths.
    prims[idx_warm].center = .{
        -0.75 + 0.55 * @cos(t * 0.8),
        0.45 + 0.65 * @sin(t * 0.6),
    };
    prims[idx_cyan].center = .{
        0.95 + 0.55 * @cos(t * 0.6 + 2.0),
        0.85 + 0.35 * @sin(t * 0.85 + 0.5),
    };
    prims[idx_green].center = .{
        -1.25 + 0.35 * @sin(t * 0.45 + 1.0),
        1.50 + 0.20 * @cos(t * 0.55),
    };
}

export fn shader_ptr() [*]const u8 {
    return shader_src.ptr;
}

export fn shader_len() usize {
    return shader_src.len;
}

export fn meta_ptr() [*]const u8 {
    return @ptrCast(&layout_state.metas);
}

export fn meta_bytes() usize {
    return @sizeOf(rc.CascadeMeta) * rc.max_levels;
}

export fn prims_ptr() [*]const u8 {
    return @ptrCast(&prims);
}

export fn prims_bytes() usize {
    return @sizeOf(Prim) * prim_count;
}

export fn materials_ptr() [*]const u8 {
    return @ptrCast(&materials);
}

export fn materials_bytes() usize {
    return @sizeOf(Mat) * materials.len;
}

export fn prim_count_get() u32 {
    return prim_count;
}

export fn sun_ptr() [*]const u8 {
    return @ptrCast(&sun);
}

export fn sun_bytes() usize {
    return @sizeOf(@TypeOf(sun));
}

export fn _init(w0: u32, h0: u32, n0: u32, levels: u32, t0_mul: f32) void {
    const cfg = rc.Config{
        .w0 = w0,
        .h0 = h0,
        .n0 = n0,
        .levels = levels,
        .t0_mul = t0_mul,
    };
    layout_state = rc.layout(cfg);
    buildScene();
    updateScene(0.0);
    print("rc lab: {d} cascades, {d} texels, t0={d:.4} dp0={d:.4} max_range={d:.2}\n", .{
        layout_state.count,
        layout_state.total_texels,
        layout_state.metas[0].t1,
        layout_state.dx0,
        rc.maxRange(&layout_state),
    }) catch {};
}

export fn _update(time: f32) void {
    updateScene(time);
}
