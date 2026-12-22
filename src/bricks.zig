const std = @import("std");
const encode = @import("encode.zig");
const tiles = @import("tiles.zig");

pub const Info = struct {
    bdim: [3]u32 = .{ 0, 0, 0 },
    static_count: u32 = 0,
    dynamic_count: u32 = 0,
    static_start: u32 = 0,
    static_len: u32 = 0,
};

const FloorKey = struct {
    min: [3]f32,
    max: [3]f32,
    start: u32,
    len: u32,
    vmin: [3]f32,
    vsize: [3]f32,
    dim: [3]u32,
};

var prev_key: ?FloorKey = null;
var static_dirty: bool = true;
var scratch_counts: [tiles.MAX_BRICKS]u32 = undefined;
var scratch_fill: [tiles.MAX_BRICKS]u32 = undefined;

pub fn takeStaticDirty() bool {
    const d = static_dirty;
    static_dirty = false;
    return d;
}

fn keyEql(a: FloorKey, b: FloorKey) bool {
    inline for (0..3) |i| {
        if (a.min[i] != b.min[i] or a.max[i] != b.max[i]) return false;
        if (a.vmin[i] != b.vmin[i] or a.vsize[i] != b.vsize[i]) return false;
        if (a.dim[i] != b.dim[i]) return false;
    }
    return a.start == b.start and a.len == b.len;
}

fn computeCellRange(
    mn: [3]f32,
    mx: [3]f32,
    vol_min: [3]f32,
    vox: [3]f32,
    bdim: [3]u32,
    expand: [3]f32,
    lo: *[3]u32,
    hi: *[3]u32,
) bool {
    inline for (0..3) |i| {
        const last: f32 = @floatFromInt(bdim[i] - 1);
        const s_min = (mn[i] - expand[i] - vol_min[i]) / vox[i];
        const s_max = (mx[i] + expand[i] - vol_min[i]) / vox[i];
        const cmin_f = @floor((s_min - 8.5) / 8.0) + 1.0;
        const cmax_f = @floor((s_max - 0.5) / 8.0);
        if (cmax_f < 0.0 or cmin_f > last) return false;
        const lo_f = @min(@max(cmin_f, 0.0), last);
        const hi_f = @min(@max(cmax_f, 0.0), last);
        lo[i] = @intFromFloat(lo_f);
        hi[i] = @intFromFloat(hi_f);
        if (lo[i] > hi[i]) return false;
    }
    return true;
}

fn isFloorNode(node: encode.Instr, floor: encode.Instr) bool {
    return node.material == floor.material and node._pad[0] == floor._pad[0] and
        node.centroid[0] == floor.centroid[0] and node.centroid[1] == floor.centroid[1] and
        node.centroid[2] == floor.centroid[2] and node.params0[0] == floor.params0[0] and
        node.params0[1] == floor.params0[1] and node.params0[2] == floor.params0[2];
}

// Sparse 8^3 shadow bricks (Brixelizer): only cells overlapping surfaces are
// allocated in the atlas. The largest leaf (floor/background) is the static
// cascade and is cached across frames; all other leaves form the dynamic
// cascade rebuilt every frame. Dynamic bricks carry a compact per-brick leaf
// list so baking only evaluates nearby SDF groups, never the whole scene.
pub fn build(
    program: []const encode.Instr,
    vol_min: [3]f32,
    vol_size: [3]f32,
    vol_dim: [3]u32,
) Info {
    const map_s = tiles.region(tiles.BRICK_MAP_STATIC_OFFSET, tiles.BRICK_MAP_CELLS);
    const map_d = tiles.region(tiles.BRICK_MAP_DYNAMIC_OFFSET, tiles.BRICK_MAP_CELLS);
    const list_s = tiles.region(tiles.BRICK_LIST_STATIC_OFFSET, tiles.MAX_BRICKS);
    const list_d = tiles.region(tiles.BRICK_LIST_DYNAMIC_OFFSET, tiles.MAX_BRICKS);
    @memset(map_s, tiles.EMPTY);
    @memset(map_d, tiles.EMPTY);

    var info: Info = .{};
    if (program.len == 0) return info;
    const hdr = program[0];
    if (hdr.kind != .header or hdr._pad[0] == 0) return info;
    const node_count = hdr._pad[0];
    if (1 + node_count > program.len) return info;
    if (vol_dim[0] == 0 or vol_dim[1] == 0 or vol_dim[2] == 0) return info;

    var floor_idx: ?u32 = null;
    var floor_node: ?encode.Instr = null;
    var floor_ext: f32 = -1.0;
    for (program[1 .. 1 + node_count], 0..) |node, ni| {
        if (node.kind != .bvh_leaf) continue;
        var ext: f32 = 0;
        inline for (0..3) |i| ext = @max(ext, node.params0[i] - node.centroid[i]);
        if (ext > floor_ext) {
            floor_ext = ext;
            floor_node = node;
            floor_idx = @intCast(ni);
        }
    }
    const floor = floor_node orelse return info;

    const bdim: [3]u32 = .{
        (vol_dim[0] + 7) / 8,
        (vol_dim[1] + 7) / 8,
        (vol_dim[2] + 7) / 8,
    };
    const cell_total = bdim[0] * bdim[1] * bdim[2];
    if (cell_total > tiles.BRICK_MAP_CELLS) return info;
    info.bdim = bdim;
    info.static_start = floor.material;
    info.static_len = floor._pad[0];

    const key = FloorKey{
        .min = .{ floor.centroid[0], floor.centroid[1], floor.centroid[2] },
        .max = .{ floor.params0[0], floor.params0[1], floor.params0[2] },
        .start = floor.material,
        .len = floor._pad[0],
        .vmin = vol_min,
        .vsize = vol_size,
        .dim = vol_dim,
    };
    if (prev_key == null or !keyEql(prev_key.?, key)) {
        static_dirty = true;
        prev_key = key;
    }

    const vox: [3]f32 = .{
        vol_size[0] / @as(f32, @floatFromInt(vol_dim[0])),
        vol_size[1] / @as(f32, @floatFromInt(vol_dim[1])),
        vol_size[2] / @as(f32, @floatFromInt(vol_dim[2])),
    };
    const margin_map: [3]f32 = .{ vox[0] * 0.5, vox[1] * 0.5, vox[2] * 0.5 };
    const margin_cand: [3]f32 = .{ vox[0], vox[1], vox[2] };

    // Static cascade: cells overlapping the floor/background leaf only.
    var static_count: u32 = 0;
    {
        const mn: [3]f32 = .{ floor.centroid[0], floor.centroid[1], floor.centroid[2] };
        const mx: [3]f32 = .{ floor.params0[0], floor.params0[1], floor.params0[2] };
        var lo: [3]u32 = undefined;
        var hi: [3]u32 = undefined;
        if (computeCellRange(mn, mx, vol_min, vox, bdim, margin_map, &lo, &hi)) {
            var cz = lo[2];
            while (cz <= hi[2]) : (cz += 1) {
                var cy = lo[1];
                while (cy <= hi[1]) : (cy += 1) {
                    var cx = lo[0];
                    while (cx <= hi[0]) : (cx += 1) {
                        if (static_count >= tiles.MAX_BRICKS) break;
                        const cell: u32 = (cz * bdim[1] + cy) * bdim[0] + cx;
                        map_s[cell] = static_count;
                        list_s[static_count] = cell;
                        static_count += 1;
                    }
                }
            }
        }
    }
    info.static_count = static_count;

    // Dynamic cascade: cells overlapping any non-floor leaf.
    var dyn_count: u32 = 0;
    for (program[1 .. 1 + node_count], 0..) |node, ni| {
        if (node.kind != .bvh_leaf) continue;
        if (floor_idx.? == @as(u32, @intCast(ni))) continue;
        const mn: [3]f32 = .{ node.centroid[0], node.centroid[1], node.centroid[2] };
        const mx: [3]f32 = .{ node.params0[0], node.params0[1], node.params0[2] };
        var lo: [3]u32 = undefined;
        var hi: [3]u32 = undefined;
        if (!computeCellRange(mn, mx, vol_min, vox, bdim, margin_map, &lo, &hi)) continue;
        var cz = lo[2];
        while (cz <= hi[2]) : (cz += 1) {
            var cy = lo[1];
            while (cy <= hi[1]) : (cy += 1) {
                var cx = lo[0];
                while (cx <= hi[0]) : (cx += 1) {
                    if (static_count + dyn_count >= tiles.MAX_BRICKS) break;
                    const cell: u32 = (cz * bdim[1] + cy) * bdim[0] + cx;
                    if (map_d[cell] != tiles.EMPTY) continue;
                    map_d[cell] = static_count + dyn_count;
                    list_d[dyn_count] = cell;
                    dyn_count += 1;
                }
            }
        }
    }
    info.dynamic_count = dyn_count;

    if (dyn_count == 0) return info;

    const dyn_starts = tiles.region(tiles.BRICK_DYN_START_OFFSET, tiles.MAX_BRICKS);
    const dyn_counts = tiles.region(tiles.BRICK_DYN_COUNT_OFFSET, tiles.MAX_BRICKS);
    const pool = tiles.region(tiles.BRICK_CAND_POOL_OFFSET, tiles.BRICK_CAND_POOL_WORDS);
    // Every dynamic brick includes the static floor leaf so the dynamic field
    // already includes floor/background distance; static bricks are then only
    // needed in cells with no dynamic brick.
    @memset(scratch_counts[0..dyn_count], 1);

    // Count local leaf candidates per dynamic brick.
    for (program[1 .. 1 + node_count], 0..) |node, ni| {
        if (node.kind != .bvh_leaf) continue;
        if (floor_idx.? == @as(u32, @intCast(ni))) continue;
        const mn: [3]f32 = .{ node.centroid[0], node.centroid[1], node.centroid[2] };
        const mx: [3]f32 = .{ node.params0[0], node.params0[1], node.params0[2] };
        var lo: [3]u32 = undefined;
        var hi: [3]u32 = undefined;
        if (!computeCellRange(mn, mx, vol_min, vox, bdim, margin_cand, &lo, &hi)) continue;
        var cz = lo[2];
        while (cz <= hi[2]) : (cz += 1) {
            var cy = lo[1];
            while (cy <= hi[1]) : (cy += 1) {
                var cx = lo[0];
                while (cx <= hi[0]) : (cx += 1) {
                    const cell: u32 = (cz * bdim[1] + cy) * bdim[0] + cx;
                    const slot = map_d[cell];
                    if (slot == tiles.EMPTY) continue;
                    const idx = slot - static_count;
                    if (idx < dyn_count) scratch_counts[idx] += 1;
                }
            }
        }
    }

    var total: u32 = 0;
    var i: u32 = 0;
    while (i < dyn_count) : (i += 1) {
        const c = scratch_counts[i];
        if (c == 0 or total + c > tiles.BRICK_CAND_POOL_WORDS) {
            dyn_starts[i] = 0;
            dyn_counts[i] = tiles.EMPTY;
        } else {
            dyn_starts[i] = total;
            dyn_counts[i] = c;
            total += c;
        }
    }
    @memset(scratch_fill[0..dyn_count], 1);
    i = 0;
    while (i < dyn_count) : (i += 1) {
        if (dyn_counts[i] != tiles.EMPTY) {
            pool[dyn_starts[i]] = floor_idx.?;
        }
    }

    // Fill remaining candidate leaf node indices.
    for (program[1 .. 1 + node_count], 0..) |node, ni| {
        if (node.kind != .bvh_leaf) continue;
        if (floor_idx.? == @as(u32, @intCast(ni))) continue;
        const mn: [3]f32 = .{ node.centroid[0], node.centroid[1], node.centroid[2] };
        const mx: [3]f32 = .{ node.params0[0], node.params0[1], node.params0[2] };
        var lo: [3]u32 = undefined;
        var hi: [3]u32 = undefined;
        if (!computeCellRange(mn, mx, vol_min, vox, bdim, margin_cand, &lo, &hi)) continue;
        const leaf_ni: u32 = @intCast(ni);
        var cz = lo[2];
        while (cz <= hi[2]) : (cz += 1) {
            var cy = lo[1];
            while (cy <= hi[1]) : (cy += 1) {
                var cx = lo[0];
                while (cx <= hi[0]) : (cx += 1) {
                    const cell: u32 = (cz * bdim[1] + cy) * bdim[0] + cx;
                    const slot = map_d[cell];
                    if (slot == tiles.EMPTY) continue;
                    const idx = slot - static_count;
                    if (idx >= dyn_count) continue;
                    if (dyn_counts[idx] == tiles.EMPTY) continue;
                    const pos = dyn_starts[idx] + scratch_fill[idx];
                    if (pos < tiles.BRICK_CAND_POOL_WORDS) pool[pos] = leaf_ni;
                    scratch_fill[idx] += 1;
                }
            }
        }
    }

    return info;
}
