const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Aabb = struct {
    min: [3]f32,
    max: [3]f32,

    pub fn point(p: [3]f32) Aabb {
        return .{ .min = p, .max = p };
    }

    pub fn unite(a: Aabb, b: Aabb) Aabb {
        var out: Aabb = undefined;
        inline for (0..3) |i| {
            out.min[i] = @min(a.min[i], b.min[i]);
            out.max[i] = @max(a.max[i], b.max[i]);
        }
        return out;
    }

    pub fn intersect(a: Aabb, b: Aabb) Aabb {
        var out: Aabb = undefined;
        inline for (0..3) |i| {
            out.min[i] = @max(a.min[i], b.min[i]);
            out.max[i] = @max(out.min[i], @min(a.max[i], b.max[i]));
        }
        return out;
    }

    pub fn center(a: Aabb) [3]f32 {
        return .{
            (a.min[0] + a.max[0]) * 0.5,
            (a.min[1] + a.max[1]) * 0.5,
            (a.min[2] + a.max[2]) * 0.5,
        };
    }

    pub fn contains(outer: Aabb, inner: Aabb) bool {
        inline for (0..3) |i| {
            if (inner.min[i] < outer.min[i] or inner.max[i] > outer.max[i]) return false;
        }
        return true;
    }

    pub fn surfaceArea(a: Aabb) f32 {
        const dx = a.max[0] - a.min[0];
        const dy = a.max[1] - a.min[1];
        const dz = a.max[2] - a.min[2];
        return 2.0 * (dx * dy + dy * dz + dz * dx);
    }
};

pub const Leaf = struct {
    bound: Aabb,
    tag: u32,
};

pub const Node = struct {
    bound: Aabb,
    left: u32 = 0,
    right: u32 = 0,
    tag: u32 = 0,
    leaf: bool = false,
};

pub const Tree = struct {
    nodes: []Node,
    root: u32,

    pub fn deinit(self: *Tree, gpa: Allocator) void {
        if (self.nodes.len != 0) gpa.free(self.nodes);
        self.nodes = &.{};
    }
};

const Entry = struct {
    key: u64,
    bound: Aabb,
    tag: u32,
};

fn spread(v: u32) u32 {
    const x = v & 0x3ff;
    var out: u32 = 0;
    var bit: u5 = 0;
    while (bit < 10) : (bit += 1) {
        out |= ((x >> bit) & 1) << (@as(u5, bit) * 3);
    }
    return out;
}

pub fn morton(ix: u32, iy: u32, iz: u32) u32 {
    return spread(ix) | (spread(iy) << 1) | (spread(iz) << 2);
}

fn quantize(v: f32, lo: f32, hi: f32) u32 {
    const ext = hi - lo;
    if (!(ext > 0.0)) return 0;
    const t = std.math.clamp((v - lo) / ext, 0.0, 1.0);
    return @intFromFloat(@floor(t * 1023.0 + 0.5));
}

pub fn mortonKey(center: [3]f32, scene: Aabb, tag: u32) u64 {
    const ix = quantize(center[0], scene.min[0], scene.max[0]);
    const iy = quantize(center[1], scene.min[1], scene.max[1]);
    const iz = quantize(center[2], scene.min[2], scene.max[2]);
    return (@as(u64, morton(ix, iy, iz)) << 32) | @as(u64, tag);
}

fn mergeSort(items: []Entry, scratch: []Entry) void {
    const n = items.len;
    if (n <= 1) return;
    const mid = n / 2;
    mergeSort(items[0..mid], scratch[0..mid]);
    mergeSort(items[mid..], scratch[mid..]);

    var i: usize = 0;
    var j: usize = mid;
    var k: usize = 0;
    while (i < mid and j < n) : (k += 1) {
        if (items[j].key < items[i].key) {
            scratch[k] = items[j];
            j += 1;
        } else {
            scratch[k] = items[i];
            i += 1;
        }
    }
    while (i < mid) : (k += 1) {
        scratch[k] = items[i];
        i += 1;
    }
    while (j < n) : (k += 1) {
        scratch[k] = items[j];
        j += 1;
    }
    @memcpy(items, scratch[0..n]);
}

const Builder = struct {
    gpa: Allocator,
    entries: []Entry,
    nodes: std.ArrayList(Node) = .empty,

    fn buildRange(self: *Builder, lo: usize, hi: usize) !u32 {
        if (hi - lo == 1) {
            const idx: u32 = @intCast(self.nodes.items.len);
            try self.nodes.append(self.gpa, .{
                .bound = self.entries[lo].bound,
                .tag = self.entries[lo].tag,
                .leaf = true,
            });
            return idx;
        }

        const diff = self.entries[lo].key ^ self.entries[hi - 1].key;
        const bit: u6 = @intCast(63 - @as(u32, @clz(diff)));
        var a = lo + 1;
        var b = hi;
        while (a < b) {
            const mid = a + (b - a) / 2;
            if (((self.entries[mid].key >> bit) & 1) == 0) {
                a = mid + 1;
            } else {
                b = mid;
            }
        }

        const left = try self.buildRange(lo, a);
        const right = try self.buildRange(a, hi);
        const idx: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.gpa, .{
            .bound = Aabb.unite(self.nodes.items[left].bound, self.nodes.items[right].bound),
            .left = left,
            .right = right,
        });
        return idx;
    }
};

pub fn build(gpa: Allocator, leaves: []const Leaf) !Tree {
    if (leaves.len == 0) return .{ .nodes = &.{}, .root = 0 };

    const entries = try gpa.alloc(Entry, leaves.len);
    defer gpa.free(entries);
    const scratch = try gpa.alloc(Entry, leaves.len);
    defer gpa.free(scratch);

    var scene = leaves[0].bound;
    for (leaves[1..]) |leaf| scene = Aabb.unite(scene, leaf.bound);

    for (leaves, 0..) |leaf, i| {
        entries[i] = .{
            .key = mortonKey(Aabb.center(leaf.bound), scene, leaf.tag),
            .bound = leaf.bound,
            .tag = leaf.tag,
        };
    }
    mergeSort(entries, scratch);

    var builder = Builder{ .gpa = gpa, .entries = entries };
    errdefer builder.nodes.deinit(gpa);
    try builder.nodes.ensureTotalCapacity(gpa, leaves.len * 2 - 1);
    const root = try builder.buildRange(0, leaves.len);
    return .{ .nodes = try builder.nodes.toOwnedSlice(gpa), .root = root };
}
