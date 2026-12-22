const std = @import("std");
const encode = @import("encode.zig");

pub const TILE_SIZE: u32 = 8;
pub const MAX_COLS: u32 = 96;
pub const MAX_ROWS: u32 = 64;
pub const CAP: u32 = 48;
pub const MAX_GROUPS: u32 = 2048;
pub const GROUP_STRIDE: u32 = 8;
pub const GROUP_WORDS: usize = MAX_GROUPS * GROUP_STRIDE;
pub const EMPTY: u32 = 0xffffffff;
pub const TILE_OFFSET_WORDS: usize = GROUP_WORDS;
pub const TILE_LIST_WORDS: usize = @as(usize, MAX_COLS) * MAX_ROWS * CAP;
pub const TILE_OVERFLOW_WORDS: usize = @as(usize, MAX_COLS) * MAX_ROWS;
pub const TILE_OVERFLOW_OFFSET: usize = TILE_OFFSET_WORDS + TILE_LIST_WORDS;
pub const BRICK_MAP_CELLS: usize = 32768;
pub const MAX_BRICKS: u32 = 8192;
pub const BRICK_CAND_POOL_WORDS: usize = 131072;
pub const BRICK_MAP_STATIC_OFFSET: usize = TILE_OVERFLOW_OFFSET + TILE_OVERFLOW_WORDS;
pub const BRICK_MAP_DYNAMIC_OFFSET: usize = BRICK_MAP_STATIC_OFFSET + BRICK_MAP_CELLS;
pub const BRICK_LIST_STATIC_OFFSET: usize = BRICK_MAP_DYNAMIC_OFFSET + BRICK_MAP_CELLS;
pub const BRICK_LIST_DYNAMIC_OFFSET: usize = BRICK_LIST_STATIC_OFFSET + MAX_BRICKS;
pub const BRICK_DYN_START_OFFSET: usize = BRICK_LIST_DYNAMIC_OFFSET + MAX_BRICKS;
pub const BRICK_DYN_COUNT_OFFSET: usize = BRICK_DYN_START_OFFSET + MAX_BRICKS;
pub const BRICK_CAND_POOL_OFFSET: usize = BRICK_DYN_COUNT_OFFSET + MAX_BRICKS;
pub const BUFFER_WORDS: usize = BRICK_CAND_POOL_OFFSET + BRICK_CAND_POOL_WORDS;
pub const BUFFER_BYTES: usize = BUFFER_WORDS * 4;

var buffer: [BUFFER_WORDS]u32 = undefined;
var used_bytes: usize = 0;
pub var overflow_tiles: u32 = 0;

pub fn ptr() [*]const u8 {
    return @ptrCast(&buffer);
}

pub fn bytes() usize {
    return used_bytes;
}

pub fn region(offset_words: usize, len: usize) []u32 {
    return buffer[offset_words .. offset_words + len];
}

const Vec3 = @Vector(3, f32);

fn normalize(v: Vec3) Vec3 {
    const len = @sqrt(@reduce(.Add, v * v));
    if (len < 1e-6) return .{ 0, 0, 1 };
    return v / @as(Vec3, @splat(len));
}

fn dot(a: Vec3, b: Vec3) f32 {
    return @reduce(.Add, a * b);
}

fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}

fn clampU32(v: i32, hi: u32) u32 {
    if (v < 0) return 0;
    const uv: u32 = @intCast(v);
    return @min(uv, hi - 1);
}

fn bitcastU32(v: f32) u32 {
    return @bitCast(v);
}

pub fn build(
    program: []const encode.Instr,
    res_x: f32,
    res_y: f32,
    fov: f32,
    pos: [3]f32,
    tar: [3]f32,
) void {
    used_bytes = BUFFER_BYTES;
    overflow_tiles = 0;
    if (program.len == 0) return;
    const hdr = program[0];
    if (hdr.kind != .header or hdr._pad[0] == 0) return;

    const cols: u32 = @min(MAX_COLS, @max(1, (@as(u32, @intFromFloat(@ceil(@max(res_x, 1.0)))) + TILE_SIZE - 1) / TILE_SIZE));
    const rows: u32 = @min(MAX_ROWS, @max(1, (@as(u32, @intFromFloat(@ceil(@max(res_y, 1.0)))) + TILE_SIZE - 1) / TILE_SIZE));
    const used_words: usize = TILE_OFFSET_WORDS + @as(usize, cols) * rows * CAP;
    @memset(buffer[0..used_words], EMPTY);
    @memset(buffer[TILE_OVERFLOW_OFFSET .. TILE_OVERFLOW_OFFSET + @as(usize, cols) * rows], 0);

    const ro: Vec3 = pos;
    const ta: Vec3 = tar;
    const forward = normalize(ta - ro);
    const world_up: Vec3 = .{ 0, 1, 0 };
    const right = normalize(cross(forward, world_up));
    const up = cross(right, forward);
    const tan_half = @tan(std.math.clamp(fov, 0.01, 3.0) * 0.5);
    const aspect = @max(res_x, 1.0) / @max(res_y, 1.0);

    const node_count = hdr._pad[0];
    if (1 + node_count > program.len) return;
    var gid: u32 = 0;
    for (program[1 .. 1 + node_count]) |node| {
        if (node.kind != .bvh_leaf) continue;
        if (gid >= MAX_GROUPS) break;
        const mn: Vec3 = .{ node.centroid[0], node.centroid[1], node.centroid[2] };
        const mx: Vec3 = .{ node.params0[0], node.params0[1], node.params0[2] };
        const gb: usize = @as(usize, gid) * GROUP_STRIDE;
        buffer[gb + 0] = bitcastU32(mn[0]);
        buffer[gb + 1] = bitcastU32(mn[1]);
        buffer[gb + 2] = bitcastU32(mn[2]);
        buffer[gb + 3] = bitcastU32(mx[0]);
        buffer[gb + 4] = bitcastU32(mx[1]);
        buffer[gb + 5] = bitcastU32(mx[2]);
        buffer[gb + 6] = node.material;
        buffer[gb + 7] = node._pad[0];

        const xs = [2]f32{ mn[0], mx[0] };
        const ys = [2]f32{ mn[1], mx[1] };
        const zs = [2]f32{ mn[2], mx[2] };
        var tx0: u32 = 0;
        var tx1: u32 = cols - 1;
        var ty0: u32 = 0;
        var ty1: u32 = rows - 1;
        var visible = true;
        const inside_cam = ro[0] >= mn[0] and ro[0] <= mx[0] and
            ro[1] >= mn[1] and ro[1] <= mx[1] and
            ro[2] >= mn[2] and ro[2] <= mx[2];
        if (!inside_cam) {
            var cam_pts: [8]Vec3 = undefined;
            var ci: usize = 0;
            for (xs) |cx| {
                for (ys) |cy| {
                    for (zs) |cz| {
                        const corner: Vec3 = .{ cx, cy, cz };
                        const v = corner - ro;
                        cam_pts[ci] = .{ dot(v, right), dot(v, up), dot(v, forward) };
                        ci += 1;
                    }
                }
            }
            const near: f32 = 0.01;
            var any = false;
            var pmin_x: f32 = 1e9;
            var pmax_x: f32 = -1e9;
            var pmin_y: f32 = 1e9;
            var pmax_y: f32 = -1e9;

            const Project = struct {
                fn add(pt: Vec3, tan_half_v: f32, aspect_v: f32, rx: f32, ry: f32,
                    minx: *f32, maxx: *f32, miny: *f32, maxy: *f32, got: *bool) void {
                    const ndc_x = pt[0] / (pt[2] * tan_half_v * aspect_v);
                    const ndc_y = pt[1] / (pt[2] * tan_half_v);
                    const px = (ndc_x * 0.5 + 0.5) * rx;
                    const py = (0.5 - ndc_y * 0.5) * ry;
                    minx.* = @min(minx.*, px);
                    maxx.* = @max(maxx.*, px);
                    miny.* = @min(miny.*, py);
                    maxy.* = @max(maxy.*, py);
                    got.* = true;
                }
            };

            for (cam_pts) |pt| {
                if (pt[2] > near) {
                    Project.add(pt, tan_half, aspect, res_x, res_y, &pmin_x, &pmax_x, &pmin_y, &pmax_y, &any);
                }
            }
            // Clip the 12 AABB edges against the camera near plane.
            const edges = [_][2]usize{
                .{ 0, 1 }, .{ 2, 3 }, .{ 4, 5 }, .{ 6, 7 },
                .{ 0, 2 }, .{ 1, 3 }, .{ 4, 6 }, .{ 5, 7 },
                .{ 0, 4 }, .{ 1, 5 }, .{ 2, 6 }, .{ 3, 7 },
            };
            for (edges) |e| {
                const a = cam_pts[e[0]];
                const b = cam_pts[e[1]];
                if ((a[2] > near) == (b[2] > near)) continue;
                const t = (near - a[2]) / (b[2] - a[2]);
                const pt: Vec3 = .{
                    a[0] + t * (b[0] - a[0]),
                    a[1] + t * (b[1] - a[1]),
                    near,
                };
                Project.add(pt, tan_half, aspect, res_x, res_y, &pmin_x, &pmax_x, &pmin_y, &pmax_y, &any);
            }
            if (!any) {
                visible = false;
            } else if (pmax_x < 0.0 or pmin_x > res_x or pmax_y < 0.0 or pmin_y > res_y) {
                visible = false;
            } else {
                tx0 = clampU32(@intFromFloat(@floor(@max(pmin_x, 0.0) / @as(f32, @floatFromInt(TILE_SIZE)))), cols);
                tx1 = clampU32(@intFromFloat(@floor(@min(@max(pmax_x, 0.0), res_x - 1.0) / @as(f32, @floatFromInt(TILE_SIZE)))), cols);
                ty0 = clampU32(@intFromFloat(@floor(@max(pmin_y, 0.0) / @as(f32, @floatFromInt(TILE_SIZE)))), rows);
                ty1 = clampU32(@intFromFloat(@floor(@min(@max(pmax_y, 0.0), res_y - 1.0) / @as(f32, @floatFromInt(TILE_SIZE)))), rows);
            }
        }

        if (visible) {
            var ty = ty0;
            while (ty <= ty1) : (ty += 1) {
                var tx = tx0;
                while (tx <= tx1) : (tx += 1) {
                    const tile_idx: usize = @as(usize, ty) * cols + tx;
                    const base: usize = TILE_OFFSET_WORDS + tile_idx * CAP;
                    var slot: u32 = 0;
                    var placed = false;
                    while (slot < CAP) : (slot += 1) {
                        const o = base + slot;
                        if (buffer[o] == EMPTY) {
                            buffer[o] = gid;
                            placed = true;
                            break;
                        }
                    }
                    if (!placed) {
                        const o = TILE_OVERFLOW_OFFSET + tile_idx;
                        if (buffer[o] == 0) {
                            buffer[o] = 1;
                            overflow_tiles += 1;
                        }
                    }
                }
            }
        }
        gid += 1;
    }


    // Order each tile's candidates nearest-first from the camera so mapTile
    // finds a tight distance quickly and prunes the rest by proxy bounds.
    var ty: u32 = 0;
    while (ty < rows) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < cols) : (tx += 1) {
            const tile_idx: usize = @as(usize, ty) * cols + tx;
            if (buffer[TILE_OVERFLOW_OFFSET + tile_idx] != 0) continue;
            const base: usize = TILE_OFFSET_WORDS + tile_idx * CAP;
            var c: u32 = 0;
            while (c < CAP) : (c += 1) {
                if (buffer[base + c] == EMPTY) break;
            }
            if (c <= 1) continue;
            var gids: [CAP]u32 = undefined;
            var keys: [CAP]f32 = undefined;
            const cpx = (@as(f32, @floatFromInt(tx)) + 0.5) * @as(f32, @floatFromInt(TILE_SIZE));
            const cpy = (@as(f32, @floatFromInt(ty)) + 0.5) * @as(f32, @floatFromInt(TILE_SIZE));
            const ndc_x = (cpx / res_x) * 2.0 - 1.0;
            const ndc_y = (cpy / res_y) * 2.0 - 1.0;
            const rd_tile = normalize(forward +
                right * @as(Vec3, @splat(ndc_x * tan_half * aspect)) -
                up * @as(Vec3, @splat(ndc_y * tan_half)));
            var i: u32 = 0;
            while (i < c) : (i += 1) {
                const g = buffer[base + i];
                gids[i] = g;
                const gb: usize = @as(usize, g) * GROUP_STRIDE;
                const cx: f32 = (@as(f32, @bitCast(buffer[gb + 0])) + @as(f32, @bitCast(buffer[gb + 3]))) * 0.5;
                const cy: f32 = (@as(f32, @bitCast(buffer[gb + 1])) + @as(f32, @bitCast(buffer[gb + 4]))) * 0.5;
                const cz: f32 = (@as(f32, @bitCast(buffer[gb + 2])) + @as(f32, @bitCast(buffer[gb + 5]))) * 0.5;
                const ctr: Vec3 = .{ cx, cy, cz };
                keys[i] = dot(ctr - ro, rd_tile);
            }
            var a: u32 = 1;
            while (a < c) : (a += 1) {
                const kg = gids[a];
                const kk = keys[a];
                var b: u32 = a;
                while (b > 0 and keys[b - 1] > kk) : (b -= 1) {
                    gids[b] = gids[b - 1];
                    keys[b] = keys[b - 1];
                }
                gids[b] = kg;
                keys[b] = kk;
            }
            i = 0;
            while (i < c) : (i += 1) {
                buffer[base + i] = gids[i];
            }
        }
    }
}
