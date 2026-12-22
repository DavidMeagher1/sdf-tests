const std = @import("std");
const sdf = @import("sdf.zig");
const enc = @import("encode.zig");
const lbvh = @import("lbvh.zig");

test "morton interleaves bits" {
    try std.testing.expectEqual(@as(u32, 0), lbvh.morton(0, 0, 0));
    try std.testing.expectEqual(@as(u32, 1), lbvh.morton(1, 0, 0));
    try std.testing.expectEqual(@as(u32, 2), lbvh.morton(0, 1, 0));
    try std.testing.expectEqual(@as(u32, 4), lbvh.morton(0, 0, 1));
    try std.testing.expectEqual(@as(u32, 7), lbvh.morton(1, 1, 1));
    try std.testing.expectEqual(@as(u32, 0x09249249), lbvh.morton(1023, 0, 0));
}

test "morton key ties break by tag" {
    const scene = lbvh.Aabb{ .min = .{ -1, -1, -1 }, .max = .{ 1, 1, 1 } };
    const a = lbvh.mortonKey(.{ 0, 0, 0 }, scene, 3);
    const b = lbvh.mortonKey(.{ 0, 0, 0 }, scene, 7);
    try std.testing.expect(a < b);
    try std.testing.expectEqual(@as(u64, 3), a & 0xffffffff);
    try std.testing.expectEqual(@as(u64, 7), b & 0xffffffff);
}

test "build produces 2n-1 nodes with valid bounds" {
    const gpa = std.testing.allocator;
    var leaves: [5]lbvh.Leaf = undefined;
    for (&leaves, 0..) |*leaf, i| {
        const x: f32 = @floatFromInt(i);
        leaf.* = .{
            .bound = .{ .min = .{ x, x, x }, .max = .{ x + 1, x + 1, x + 1 } },
            .tag = @intCast(i),
        };
    }

    var tree = try lbvh.build(gpa, &leaves);
    defer tree.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 9), tree.nodes.len);
    var leaf_count: usize = 0;
    for (tree.nodes) |node| {
        if (node.leaf) {
            leaf_count += 1;
            try std.testing.expectEqualSlices(f32, &leaves[node.tag].bound.min, &node.bound.min);
        } else {
            try std.testing.expect(node.bound.contains(tree.nodes[node.left].bound));
            try std.testing.expect(node.bound.contains(tree.nodes[node.right].bound));
        }
    }
    try std.testing.expectEqual(@as(usize, 5), leaf_count);
}

test "empty leaf list builds empty tree" {
    const gpa = std.testing.allocator;
    var tree = try lbvh.build(gpa, &.{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), tree.nodes.len);
}

fn sphere(r: f32) sdf.SDF(3) {
    return .{ .shape = .{ .ellipsoid = .{ .radii = @splat(r) } } };
}

test "encoded bounds contain shapes and nodes" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, .{ .centroid = .{ 0, 0, 0 }, .shape = .{ .ellipsoid = .{ .radii = .{ 1, 2, 3 } } } });
    try t.append(gpa, .{ .centroid = .{ 4, 0, 0 }, .shape = .{ .toroid = .{ .major_radius = 2, .minor_radius = 0.5 } } });
    try t.append(gpa, .{ .centroid = .{ -3, 1, 2 }, .shape = .{ .orthotope = .{ .half = .{ 1, 1, 1 }, .round = 0.25 } } });

    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);

    try std.testing.expectEqual(enc.kind.header, prog[0].kind);
    const node_count = prog[0]._pad[0];
    try std.testing.expectEqual(@as(u32, 5), node_count);

    const root = prog[1 + prog[0].material];
    const root_min = root.centroid;
    const root_max = root.params0;

    for (0..node_count) |i| {
        const node = prog[1 + i];
        if (node.kind == .bvh_internal) {
            for ([_]u32{ node.material, node._pad[0] }) |ci| {
                const child = prog[1 + ci];
                inline for (0..3) |k| {
                    try std.testing.expect(child.centroid[k] >= node.centroid[k]);
                    try std.testing.expect(child.params0[k] <= node.params0[k]);
                }
            }
        } else {
            for (0..3) |k| try std.testing.expect(node.params0[k] >= node.centroid[k]);
        }
    }

    // Toroid centered at (4,0,0) with major 2 and minor 0.5 spans x 1.5..6.5.
    try std.testing.expect(root_min[0] <= 1.5);
    try std.testing.expect(root_max[0] >= 6.5);
    try std.testing.expect(root_max[1] >= 2.25);
}

const Item = struct { d: f32, mat: u32 };

fn applyOp(k: enc.kind, a: Item, b: Item) Item {
    return switch (k) {
        .op_union => if (a.d <= b.d) a else b,
        .op_intersection => if (a.d >= b.d) a else b,
        .op_difference => blk: {
            const cut = Item{ .d = -b.d, .mat = b.mat };
            break :blk if (a.d >= cut.d) a else cut;
        },
        else => a,
    };
}

fn evalPrim(p: [3]f32, ins: enc.Instr) f32 {
    const q = [3]f32{ p[0] - ins.centroid[0], p[1] - ins.centroid[1], p[2] - ins.centroid[2] };
    return switch (ins.kind) {
        .ellipsoid => blk: {
            const r = ins.params0;
            const k0 = @sqrt((q[0] / r[0]) * (q[0] / r[0]) + (q[1] / r[1]) * (q[1] / r[1]) + (q[2] / r[2]) * (q[2] / r[2]));
            const k1 = @sqrt((q[0] / (r[0] * r[0])) * (q[0] / (r[0] * r[0])) + (q[1] / (r[1] * r[1])) * (q[1] / (r[1] * r[1])) + (q[2] / (r[2] * r[2])) * (q[2] / (r[2] * r[2])));
            if (k1 == 0) break :blk @as(f32, -1e9);
            break :blk k0 * (k0 - 1.0) / k1;
        },
        .orthotope => blk: {
            const h = ins.params0;
            const d = [3]f32{ @abs(q[0]) - h[0], @abs(q[1]) - h[1], @abs(q[2]) - h[2] };
            const out = @sqrt(@max(d[0], 0) * @max(d[0], 0) + @max(d[1], 0) * @max(d[1], 0) + @max(d[2], 0) * @max(d[2], 0));
            break :blk out + @min(@max(d[0], @max(d[1], d[2])), 0) - h[3];
        },
        else => 1e9,
    };
}

fn linearMap(prog: []const enc.Instr, p: [3]f32) Item {
    var best = Item{ .d = 1e9, .mat = 0 };
    const node_count = prog[0]._pad[0];
    for (0..node_count) |ni| {
        const node = prog[1 + ni];
        if (node.kind != .bvh_leaf) continue;
        var stack: [16]Item = undefined;
        var sp: usize = 0;
        const start = node.material;
        const end = start + node._pad[0];
        for (prog[start..end]) |ins| {
            if (@intFromEnum(ins.kind) < 6) {
                stack[sp] = .{ .d = evalPrim(p, ins), .mat = ins.material };
                sp += 1;
            } else {
                const b = stack[sp - 1];
                const a = stack[sp - 2];
                sp -= 1;
                stack[sp - 1] = applyOp(ins.kind, a, b);
            }
        }
        if (sp > 0 and stack[0].d < best.d) best = stack[0];
    }
    return best;
}

fn boxDist(p: [3]f32, mn: [3]f32, mx: [3]f32) f32 {
    var sum: f32 = 0;
    inline for (0..3) |k| {
        const v = @max(@max(mn[k] - p[k], p[k] - mx[k]), 0);
        sum += v * v;
    }
    return @sqrt(sum);
}

fn bvhMap(prog: []const enc.Instr, p: [3]f32) Item {
    var best = Item{ .d = 1e9, .mat = 0 };
    const node_count = prog[0]._pad[0];
    if (node_count == 0) return best;
    var stack: [64]u32 = undefined;
    var sp: usize = 1;
    stack[0] = prog[0].material;
    while (sp > 0) {
        sp -= 1;
        const node = prog[1 + stack[sp]];
        if (boxDist(p, node.centroid[0..3].*, node.params0[0..3].*) >= best.d) continue;
        if (node.kind == .bvh_leaf) {
            var istack: [16]Item = undefined;
            var isp: usize = 0;
            for (prog[node.material .. node.material + node._pad[0]]) |ins| {
                if (@intFromEnum(ins.kind) < 6) {
                    istack[isp] = .{ .d = evalPrim(p, ins), .mat = ins.material };
                    isp += 1;
                } else {
                    const b = istack[isp - 1];
                    const a = istack[isp - 2];
                    isp -= 1;
                    istack[isp - 1] = applyOp(ins.kind, a, b);
                }
            }
            if (isp > 0 and istack[0].d < best.d) best = istack[0];
        } else {
            const l = node.material;
            const r = node._pad[0];
            const ln = prog[1 + l];
            const rn = prog[1 + r];
            const dl = boxDist(p, ln.centroid[0..3].*, ln.params0[0..3].*);
            const dr = boxDist(p, rn.centroid[0..3].*, rn.params0[0..3].*);
            var first = l;
            var second = r;
            if (dl > dr) {
                first = r;
                second = l;
            }
            if (boxDist(p, prog[1 + second].centroid[0..3].*, prog[1 + second].params0[0..3].*) < best.d) {
                stack[sp] = second;
                sp += 1;
            }
            if (boxDist(p, prog[1 + first].centroid[0..3].*, prog[1 + first].params0[0..3].*) < best.d) {
                stack[sp] = first;
                sp += 1;
            }
        }
    }
    return best;
}

test "bvh map matches linear evaluation" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);

    try t.append(gpa, .{ .material = 0, .centroid = .{ 0, 0, 0 }, .shape = .{ .ellipsoid = .{ .radii = @splat(1) } } });
    try t.append(gpa, .{
        .op = .difference,
        .material = 1,
        .centroid = .{ 1, 0, 0 },
        .shape = .{ .ellipsoid = .{ .radii = @splat(0.6) } },
    });
    try t.append(gpa, .{ .material = 2, .centroid = .{ 3, 0, 0 }, .shape = .{ .orthotope = .{ .half = .{ 0.5, 0.5, 0.5 }, .round = 0.1 } } });
    try t.append(gpa, .{ .material = 3, .centroid = .{ -3, 1, 0 }, .shape = .{ .ellipsoid = .{ .radii = @splat(0.6) } } });
    try t.append(gpa, .{ .shape = .{ .light_point = .{} } });

    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);

    var seed: u32 = 12345;
    var n: usize = 0;
    while (n < 400) : (n += 1) {
        seed = seed *% 1664525 +% 1013904223;
        const x = (@as(f32, @floatFromInt(seed & 0xffff)) / 65535.0 - 0.5) * 12.0;
        seed = seed *% 1664525 +% 1013904223;
        const y = (@as(f32, @floatFromInt(seed & 0xffff)) / 65535.0 - 0.5) * 8.0;
        seed = seed *% 1664525 +% 1013904223;
        const z = (@as(f32, @floatFromInt(seed & 0xffff)) / 65535.0 - 0.5) * 8.0;
        const p = [3]f32{ x, y, z };

        const a = linearMap(prog, p);
        const b = bvhMap(prog, p);
        try std.testing.expectApproxEqRel(a.d, b.d, 1e-6);
        try std.testing.expectEqual(a.mat, b.mat);
    }
}
