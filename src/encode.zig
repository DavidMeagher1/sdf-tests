const std = @import("std");
const sdf = @import("sdf.zig");
const lbvh = @import("lbvh.zig");

const Allocator = std.mem.Allocator;

pub const kind = enum(u32) {
    ellipsoid = 0,
    orthotope = 1,
    orthoplex = 2,
    simplex = 3,
    cylinder = 4,
    toroid = 5,
    op_union = 6,
    op_intersection = 7,
    op_difference = 8,
    light_point = 9,
    light_directional = 10,
    header = 11,
    bvh_internal = 12,
    bvh_leaf = 13,
};

// PBR-style material record shared with WGSL (48 bytes, three vec4s):
//   albedo:   base/diffuse color rgb, a = thin-shell opacity/alpha (existing)
//   params:   metallic, roughness, specular (dielectric F0 scale), ior
//   emission: emissive color rgb, a = strength (radiance = rgb * strength)
// Fields after albedo have defaults so existing material lists keep working.
pub const Material = extern struct {
    albedo: [4]f32,
    params: [4]f32 = .{ 0.0, 0.7, 0.5, 1.5 },
    emission: [4]f32 = .{ 1.0, 1.0, 1.0, 0.0 },
};

pub const Instr = extern struct {
    centroid: [4]f32,
    rotation: [4]f32,
    params0: [4]f32,
    params1: [4]f32,
    kind: kind,
    material: u32,
    _pad: [2]u32,
};

fn pad(comptime D: u8, v: @Vector(D, f32)) [4]f32 {
    if (D > 4) @compileError("encode: D must be <= 4");
    var out = [4]f32{ 0, 0, 0, 0 };
    inline for (0..D) |i| out[i] = v[i];
    return out;
}

fn pad3(comptime D: u8, v: @Vector(D, f32)) [3]f32 {
    if (D > 3) @compileError("encode: D must be <= 3");
    var out = [3]f32{ 0, 0, 0 };
    inline for (0..D) |i| out[i] = v[i];
    return out;
}

fn to4(v: [3]f32) [4]f32 {
    return .{ v[0], v[1], v[2], 0 };
}

fn kindOfOp(op: sdf.Op) kind {
    return switch (op) {
        .@"union" => .op_union,
        .intersection => .op_intersection,
        .difference => .op_difference,
    };
}

fn record(comptime D: u8, data: sdf.SDF(D)) Instr {
    var out: Instr = .{
        .centroid = pad(D, data.centroid),
        .rotation = .{ 0, 0, 0, 1 },
        .params0 = .{ 0, 0, 0, 0 },
        .params1 = .{ 0, 0, 0, 0 },
        .kind = undefined,
        .material = data.material,
        ._pad = .{ 0, 0 },
    };

    switch (data.shape) {
        .ellipsoid => |e| {
            out.kind = .ellipsoid;
            out.params0 = pad(D, e.radii);
        },
        .orthotope => |o| {
            out.kind = .orthotope;
            out.params0 = pad(D, o.half);
            out.params0[3] = o.round;
        },
        .orthoplex => |s| {
            out.kind = .orthoplex;
            out.params0[0] = s.radius;
        },
        .simplex => |s| {
            out.kind = .simplex;
            out.params0[0] = s.radius;
        },
        .cylinder => |cy| {
            out.kind = .cylinder;
            out.params0 = pad(D, cy.half_axis);
            out.params0[3] = cy.radius_a;
            out.params1[0] = cy.radius_b;
            out.params1[1] = cy.round;
        },
        .toroid => |t| {
            out.kind = .toroid;
            out.params0[0] = t.major_radius;
            out.params0[1] = t.minor_radius;
        },
        .light_point => |l| {
            out.kind = .light_point;
            out.params0[0] = l.intensity;
            out.params0[1] = 1.0 / l.range;
            out.params0[2] = l.range;
            out.params0[3] = l.radius;
        },
        .light_directional => |l| {
            out.kind = .light_directional;
            out.params0[0] = l.intensity;
            out.params0[3] = l.angle;
            out.params1[0] = l.direction[0];
            out.params1[1] = l.direction[1];
            out.params1[2] = l.direction[2];
        },
    }

    return out;
}

fn isLight(data: anytype) bool {
    return switch (data.shape) {
        .light_point, .light_directional => true,
        else => false,
    };
}

fn firstGeometryChild(comptime D: u8, tree: *const sdf.Tree(D)) ?sdf.Index {
    var c = tree.items.items[0].child;
    while (c) |idx| {
        if (!isLight(tree.items.items[idx].data)) return idx;
        c = tree.items.items[idx].next;
    }
    return null;
}

fn nextGeometry(comptime D: u8, tree: *const sdf.Tree(D), idx: sdf.Index) ?sdf.Index {
    var nx = tree.items.items[idx].next;
    while (nx) |n| {
        if (!isLight(tree.items.items[n].data)) return n;
        nx = tree.items.items[n].next;
    }
    return null;
}

fn opInstr(op: sdf.Op) Instr {
    return .{
        .centroid = .{ 0, 0, 0, 0 },
        .rotation = .{ 0, 0, 0, 0 },
        .params0 = .{ 0, 0, 0, 0 },
        .params1 = .{ 0, 0, 0, 0 },
        .kind = kindOfOp(op),
        .material = 0,
        ._pad = .{ 0, 0 },
    };
}

fn headerInstr(root: u32, node_count: u32, light_start: u32) Instr {
    return .{
        .centroid = .{ 0, 0, 0, 0 },
        .rotation = .{ 0, 0, 0, 0 },
        .params0 = .{ 0, 0, 0, 0 },
        .params1 = .{ 0, 0, 0, 0 },
        .kind = .header,
        .material = root,
        ._pad = .{ node_count, light_start },
    };
}

fn internalNodeInstr(bound: lbvh.Aabb, left: u32, right: u32) Instr {
    return .{
        .centroid = to4(bound.min),
        .rotation = .{ 0, 0, 0, 0 },
        .params0 = to4(bound.max),
        .params1 = .{ 0, 0, 0, 0 },
        .kind = .bvh_internal,
        .material = left,
        ._pad = .{ right, 0 },
    };
}

fn leafNodeInstr(bound: lbvh.Aabb, first: u32, count: u32) Instr {
    return .{
        .centroid = to4(bound.min),
        .rotation = .{ 0, 0, 0, 0 },
        .params0 = to4(bound.max),
        .params1 = .{ 0, 0, 0, 0 },
        .kind = .bvh_leaf,
        .material = first,
        ._pad = .{ count, 0 },
    };
}

fn shapeBound(comptime D: u8, data: sdf.SDF(D)) lbvh.Aabb {
    const c = pad3(D, data.centroid);
    var ext: [3]f32 = .{ 0, 0, 0 };

    switch (data.shape) {
        .ellipsoid => |e| {
            const r = pad3(D, e.radii);
            inline for (0..3) |i| ext[i] = @abs(r[i]);
        },
        .orthotope => |o| {
            const h = pad3(D, o.half);
            const round = @abs(o.round);
            inline for (0..3) |i| ext[i] = @abs(h[i]) + round;
        },
        .orthoplex => |s| {
            const r = @abs(s.radius);
            inline for (0..3) |i| ext[i] = if (i < D) r else 0;
        },
        .simplex => |s| {
            const r = @abs(s.radius) * @sqrt(3.0);
            inline for (0..3) |i| ext[i] = if (i < D) r else 0;
        },
        .cylinder => |cy| {
            const hv = pad3(D, cy.half_axis);
            const h = @sqrt(hv[0] * hv[0] + hv[1] * hv[1] + hv[2] * hv[2]);
            var axis = [3]f32{ 0, 0, 0 };
            if (h > 0) inline for (0..3) |i| {
                axis[i] = hv[i] / h;
            };
            const maxr = @max(@abs(cy.radius_a), @abs(cy.radius_b));
            const round = @abs(cy.round);
            inline for (0..3) |i| {
                const a = @abs(axis[i]);
                const radial = if (h > 0) @sqrt(@max(0.0, 1.0 - a * a)) else 1.0;
                ext[i] = h * a + maxr * radial + round;
            }
        },
        .toroid => |t| {
            const major = @abs(t.major_radius);
            const minor = @abs(t.minor_radius);
            ext = .{ major + minor, minor, major + minor };
        },
        .light_point, .light_directional => {
            ext = .{ 0, 0, 0 };
        },
    }

    return .{
        .min = .{ c[0] - ext[0], c[1] - ext[1], c[2] - ext[2] },
        .max = .{ c[0] + ext[0], c[1] + ext[1], c[2] + ext[2] },
    };
}

fn combineBound(op: sdf.Op, a: lbvh.Aabb, b: lbvh.Aabb) lbvh.Aabb {
    return switch (op) {
        .@"union" => lbvh.Aabb.unite(a, b),
        .intersection => lbvh.Aabb.intersect(a, b),
        .difference => a,
    };
}

fn emitValue(
    comptime D: u8,
    gpa: Allocator,
    tree: *const sdf.Tree(D),
    out: *std.ArrayList(Instr),
    idx: sdf.Index,
) !lbvh.Aabb {
    const node = tree.items.items[idx];
    try out.append(gpa, record(D, node.data));
    var bound = shapeBound(D, node.data);

    var child = node.child;
    while (child) |ci| {
        const child_node = tree.items.items[ci];
        const child_bound = try emitValue(D, gpa, tree, out, ci);
        try out.append(gpa, opInstr(child_node.data.op));
        bound = combineBound(child_node.data.op, bound, child_bound);
        child = child_node.next;
    }
    return bound;
}

fn emitForest(
    comptime D: u8,
    gpa: Allocator,
    tree: *const sdf.Tree(D),
    out: *std.ArrayList(Instr),
    roots: []const sdf.Index,
) !lbvh.Aabb {
    var bound = try emitValue(D, gpa, tree, out, roots[0]);
    for (roots[1..]) |ri| {
        const rb = try emitValue(D, gpa, tree, out, ri);
        const rop = tree.items.items[ri].data.op;
        try out.append(gpa, opInstr(rop));
        bound = combineBound(rop, bound, rb);
    }
    return bound;
}

const Group = struct {
    start: u32,
    len: u32,
    bound: lbvh.Aabb,
};

fn appendGroup(
    comptime D: u8,
    gpa: Allocator,
    tree: *const sdf.Tree(D),
    blocks: *std.ArrayList(Instr),
    groups: *std.ArrayList(Group),
    roots: []const sdf.Index,
) !void {
    const start = blocks.items.len;
    const bound = try emitForest(D, gpa, tree, blocks, roots);
    try groups.append(gpa, .{
        .start = @intCast(start),
        .len = @intCast(blocks.items.len - start),
        .bound = bound,
    });
}

pub const Bounds = struct {
    min: [3]f32,
    max: [3]f32,
};

pub const Volume = struct {
    min: [3]f32,
    size: [3]f32,
    dim: [3]u32,
};

pub fn sceneBounds(program: []const Instr) ?Bounds {
    if (program.len == 0) return null;
    const hdr = program[0];
    if (hdr.kind != .header or hdr._pad[0] == 0) return null;
    const root_idx = hdr.material;
    if (1 + root_idx >= program.len) return null;
    const root = program[1 + root_idx];
    return .{
        .min = .{ root.centroid[0], root.centroid[1], root.centroid[2] },
        .max = .{ root.params0[0], root.params0[1], root.params0[2] },
    };
}

// Occluder bounds for the shadow volume: exclude the largest leaf (typically
// a floor/background box) so the volume only covers geometry that casts
// shadows. Shadow rays test against the volume AABB, so receivers outside it
// still work.
pub fn occluderBounds(program: []const Instr) ?Bounds {
    if (program.len == 0) return null;
    const hdr = program[0];
    if (hdr.kind != .header or hdr._pad[0] == 0) return null;
    const node_count = hdr._pad[0];
    if (1 + node_count > program.len) return null;

    var best_extent: f32 = -1.0;
    var best_min: [3]f32 = .{ 0, 0, 0 };
    var best_max: [3]f32 = .{ 0, 0, 0 };
    var have = false;
    var acc_min: [3]f32 = .{ 1e9, 1e9, 1e9 };
    var acc_max: [3]f32 = .{ -1e9, -1e9, -1e9 };
    var second = false;

    for (program[1 .. 1 + node_count]) |node| {
        if (node.kind != .bvh_leaf) continue;
        const mn: [3]f32 = .{ node.centroid[0], node.centroid[1], node.centroid[2] };
        const mx: [3]f32 = .{ node.params0[0], node.params0[1], node.params0[2] };
        var ext: f32 = 0;
        inline for (0..3) |i| ext = @max(ext, mx[i] - mn[i]);
        if (!have or ext > best_extent) {
            if (have) second = true;
            have = true;
            best_extent = ext;
            best_min = mn;
            best_max = mx;
        } else {
            second = true;
        }
    }
    if (!have) return null;
    if (!second) return .{ .min = best_min, .max = best_max };

    var skipped = false;
    for (program[1 .. 1 + node_count]) |node| {
        if (node.kind != .bvh_leaf) continue;
        const mn: [3]f32 = .{ node.centroid[0], node.centroid[1], node.centroid[2] };
        const mx: [3]f32 = .{ node.params0[0], node.params0[1], node.params0[2] };
        if (!skipped and mn[0] == best_min[0] and mn[1] == best_min[1] and mn[2] == best_min[2] and
            mx[0] == best_max[0] and mx[1] == best_max[1] and mx[2] == best_max[2])
        {
            // Skip one instance of the largest leaf.
            skipped = true;
            continue;
        }
        inline for (0..3) |i| {
            acc_min[i] = @min(acc_min[i], mn[i]);
            acc_max[i] = @max(acc_max[i], mx[i]);
        }
    }
    if (acc_min[0] > acc_max[0]) return .{ .min = best_min, .max = best_max };
    return .{ .min = acc_min, .max = acc_max };
}

pub fn backgroundRange(program: []const Instr) ?[2]u32 {
    if (program.len == 0) return null;
    const hdr = program[0];
    if (hdr.kind != .header or hdr._pad[0] == 0) return null;
    const node_count = hdr._pad[0];
    if (1 + node_count > program.len) return null;
    var best_extent: f32 = -1.0;
    var best: ?[2]u32 = null;
    var leaves: u32 = 0;
    for (program[1 .. 1 + node_count]) |node| {
        if (node.kind != .bvh_leaf) continue;
        const mn: [3]f32 = .{ node.centroid[0], node.centroid[1], node.centroid[2] };
        const mx: [3]f32 = .{ node.params0[0], node.params0[1], node.params0[2] };
        var ext: f32 = 0;
        inline for (0..3) |i| ext = @max(ext, mx[i] - mn[i]);
        leaves += 1;
        if (best == null or ext > best_extent) {
            best_extent = ext;
            best = .{ node.material, node._pad[0] };
        }
    }
    if (leaves < 2) return null;
    return best;
}

pub fn volumeFor(bounds: Bounds, padding: f32, target_voxel: f32, max_dim: u32) Volume {
    var min: [3]f32 = undefined;
    var size: [3]f32 = undefined;
    var ext_max: f32 = 0.0;
    inline for (0..3) |i| {
        min[i] = bounds.min[i] - padding;
        size[i] = @max(bounds.max[i] - bounds.min[i] + 2.0 * padding, 0.01);
        ext_max = @max(ext_max, size[i]);
    }
    var voxel = @max(target_voxel, 0.01);
    if (ext_max / voxel > @as(f32, @floatFromInt(max_dim - 1))) {
        voxel = ext_max / @as(f32, @floatFromInt(max_dim - 1));
    }
    var dim: [3]u32 = undefined;
    inline for (0..3) |i| {
        const n: u32 = @intFromFloat(@ceil(size[i] / voxel) + 1.0);
        dim[i] = std.math.clamp(n, 2, max_dim);
    }
    return .{ .min = min, .size = size, .dim = dim };
}

pub fn encode(comptime D: u8, gpa: Allocator, tree: *const sdf.Tree(D)) ![]Instr {
    const items = tree.items.items;

    for (items[1..]) |node| {
        if (isLight(node.data) and (node.parent != 0 or node.child != null)) return error.InvalidLightPlacement;
    }

    var lights: std.ArrayList(Instr) = .empty;
    defer lights.deinit(gpa);
    for (items[1..]) |node| {
        if (isLight(node.data)) try lights.append(gpa, record(D, node.data));
    }

    var roots: std.ArrayList(sdf.Index) = .empty;
    defer roots.deinit(gpa);
    var first = firstGeometryChild(D, tree);
    while (first) |idx| {
        try roots.append(gpa, idx);
        first = nextGeometry(D, tree, idx);
    }

    if (roots.items.len == 0) {
        const out = try gpa.alloc(Instr, 1 + lights.items.len);
        out[0] = headerInstr(0, 0, 1);
        @memcpy(out[1..], lights.items);
        return out;
    }

    var compound_end: usize = 0;
    for (roots.items[1..], 1..) |ri, pos| {
        if (tree.items.items[ri].data.op != .@"union") compound_end = pos;
    }

    var blocks: std.ArrayList(Instr) = .empty;
    defer blocks.deinit(gpa);
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(gpa);

    try appendGroup(D, gpa, tree, &blocks, &groups, roots.items[0 .. compound_end + 1]);
    var k = compound_end + 1;
    while (k < roots.items.len) : (k += 1) {
        try appendGroup(D, gpa, tree, &blocks, &groups, roots.items[k .. k + 1]);
    }

    const leaves = try gpa.alloc(lbvh.Leaf, groups.items.len);
    defer gpa.free(leaves);
    for (groups.items, 0..) |g, i| {
        leaves[i] = .{ .bound = g.bound, .tag = @intCast(i) };
    }

    var built = try lbvh.build(gpa, leaves);
    defer built.deinit(gpa);

    const node_count: u32 = @intCast(built.nodes.len);
    const leaf_base: u32 = 1 + node_count;
    const light_start: u32 = leaf_base + @as(u32, @intCast(blocks.items.len));
    const out = try gpa.alloc(Instr, @as(usize, light_start) + lights.items.len);
    errdefer gpa.free(out);

    const group_start = try gpa.alloc(u32, groups.items.len);
    defer gpa.free(group_start);
    var order: std.ArrayList(u32) = .empty;
    defer order.deinit(gpa);

    var cursor = leaf_base;
    for (built.nodes) |node| {
        if (node.leaf) {
            try order.append(gpa, node.tag);
            group_start[node.tag] = cursor;
            cursor += groups.items[node.tag].len;
        }
    }

    out[0] = headerInstr(built.root, node_count, light_start);
    for (built.nodes, 0..) |node, i| {
        if (node.leaf) {
            const tag = node.tag;
            out[1 + i] = leafNodeInstr(node.bound, group_start[tag], groups.items[tag].len);
        } else {
            out[1 + i] = internalNodeInstr(node.bound, node.left, node.right);
        }
    }
    for (order.items) |tag| {
        const g = groups.items[tag];
        @memcpy(out[group_start[tag] .. group_start[tag] + g.len], blocks.items[g.start .. g.start + g.len]);
    }
    @memcpy(out[light_start..], lights.items);
    return out;
}
