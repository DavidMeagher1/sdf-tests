const std = @import("std");
const sdf = @import("sdf.zig");
const enc = @import("encode.zig");
const lbvh = @import("lbvh.zig");

const Item = struct { d: f32, mat: u32 };

fn evalPrim(p: @Vector(3, f32), ins: enc.Instr) f32 {
    const q = p - @Vector(3, f32){ ins.centroid[0], ins.centroid[1], ins.centroid[2] };
    return switch (ins.kind) {
        .ellipsoid => blk: {
            const r = @Vector(3, f32){ ins.params0[0], ins.params0[1], ins.params0[2] };
            const k0 = @sqrt(@reduce(.Add, (q / r) * (q / r)));
            const k1 = @sqrt(@reduce(.Add, (q / (r * r)) * (q / (r * r))));
            break :blk if (k1 == 0) -1e9 else k0 * (k0 - 1.0) / k1;
        },
        .orthotope => blk: {
            const h = @Vector(3, f32){ ins.params0[0], ins.params0[1], ins.params0[2] };
            const d = @abs(q) - h;
            const m = @max(d, @as(@Vector(3, f32), @splat(0)));
            break :blk @sqrt(@reduce(.Add, m * m)) + @min(@max(d[0], @max(d[1], d[2])), 0) - ins.params0[3];
        },
        .orthoplex => blk: {
            const s = @abs(q);
            break :blk (s[0] + s[1] + s[2] - ins.params0[0]) * 0.57735027;
        },
        .toroid => blk: {
            const w = @Vector(2, f32){ @sqrt(q[0] * q[0] + q[2] * q[2]) - ins.params0[0], q[1] };
            break :blk @sqrt(w[0] * w[0] + w[1] * w[1]) - ins.params0[1];
        },
        else => 1e9,
    };
}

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

const Counts = struct { nodes: u32, leaves: u32 };

fn mapCount(prog: []const enc.Instr, p: @Vector(3, f32), c: *Counts) Item {
    var best = Item{ .d = 1e9, .mat = 0 };
    var stack: [64]u32 = undefined;
    var sp: usize = 1;
    stack[0] = prog[0].material;
    while (sp > 0) {
        sp -= 1;
        const node = prog[1 + stack[sp]];
        c.nodes += 1;
        if (best.d > 0) {
            const mn = @Vector(3, f32){ node.centroid[0], node.centroid[1], node.centroid[2] };
            const mx = @Vector(3, f32){ node.params0[0], node.params0[1], node.params0[2] };
            const q = @max(@max(mn - p, p - mx), @as(@Vector(3, f32), @splat(0)));
            if (@reduce(.Add, q * q) >= best.d * best.d) continue;
        }
        if (node.kind == .bvh_leaf) {
            c.leaves += 1;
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
            const lmn = @Vector(3, f32){ ln.centroid[0], ln.centroid[1], ln.centroid[2] };
            const lmx = @Vector(3, f32){ ln.params0[0], ln.params0[1], ln.params0[2] };
            const rmn = @Vector(3, f32){ rn.centroid[0], rn.centroid[1], rn.centroid[2] };
            const rmx = @Vector(3, f32){ rn.params0[0], rn.params0[1], rn.params0[2] };
            const lq = @max(@max(lmn - p, p - lmx), @as(@Vector(3, f32), @splat(0)));
            const rq = @max(@max(rmn - p, p - rmx), @as(@Vector(3, f32), @splat(0)));
            const dl = @reduce(.Add, lq * lq);
            const dr = @reduce(.Add, rq * rq);
            const bd = best.d * best.d;
            var first = l;
            var second = r;
            var d1 = dl;
            var d2 = dr;
            if (dl > dr) {
                first = r;
                second = l;
                d1 = dr;
                d2 = dl;
            }
            if (best.d <= 0 or d2 < bd) { stack[sp] = second; sp += 1; }
            if (best.d <= 0 or d1 < bd) { stack[sp] = first; sp += 1; }
        }
    }
    return best;
}

test "grid tree depth" {
    const gpa = std.testing.allocator;
    inline for (.{ 3, 6, 8 }) |n| {
        var t = try sdf.Tree(3).init(gpa);
        defer t.deinit(gpa);
        try t.append(gpa, .{ .centroid = .{ 0, -1.5, 0 }, .shape = .{ .orthotope = .{ .half = .{ 10, 1, 10 } } } });
        const nf: f32 = @floatFromInt(n);
        const spacing: f32 = @min(1.7, 8.0 / (nf - 1.0));
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            var j: u32 = 0;
            while (j < n) : (j += 1) {
                const fi: f32 = @floatFromInt(i);
                const fj: f32 = @floatFromInt(j);
                try t.append(gpa, .{
                    .centroid = .{ (fi - (nf - 1.0) * 0.5) * spacing, 0, (fj - (nf - 1.0) * 0.5) * spacing },
                    .shape = .{ .ellipsoid = .{ .radii = @splat(0.4) } },
                });
            }
        }
        const prog = try enc.encode(3, gpa, &t);
        defer gpa.free(prog);
        const nodes = prog[0]._pad[0];
        var max_depth: u32 = 0;
        var max_sp: u32 = 0;
        var stack: [64]struct { i: u32, d: u32 } = undefined;
        var sp: usize = 1;
        stack[0] = .{ .i = prog[0].material, .d = 1 };
        var seen = try gpa.alloc(bool, nodes);
        defer gpa.free(seen);
        @memset(seen, false);
        var leaves: u32 = 0;
        while (sp > 0) {
            sp -= 1;
            const cur = stack[sp];
            if (seen[cur.i]) @panic("cycle or shared node");
            seen[cur.i] = true;
            if (cur.d > max_depth) max_depth = cur.d;
            const node = prog[1 + cur.i];
            if (node.kind == .bvh_leaf) {
                leaves += 1;
            } else if (node.kind == .bvh_internal) {
                stack[sp] = .{ .i = node.material, .d = cur.d + 1 };
                sp += 1;
                stack[sp] = .{ .i = node._pad[0], .d = cur.d + 1 };
                sp += 1;
                if (sp > max_sp) max_sp = @intCast(sp);
            } else @panic("bad node kind");
        }
        std.debug.print("n={d} nodes={d} leaves={d} depth={d} max_pending={d}\n", .{ n, nodes, leaves, max_depth, max_sp });
        try std.testing.expectEqual(n * n + 1, leaves);
    }
}

test "grid traversal cost sample" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, .{ .material = 2, .centroid = .{ 0, -1.5, 0 }, .shape = .{ .orthotope = .{ .half = .{ 10, 1, 10 } } } });
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        var j: u32 = 0;
        while (j < 3) : (j += 1) {
            const fi: f32 = @floatFromInt(i);
            const fj: f32 = @floatFromInt(j);
            const base = [3]f32{ (fi - 1.0) * 1.7, 0.0, (fj - 1.0) * 1.7 };
            try t.append(gpa, .{ .material = 0, .centroid = base, .shape = .{ .ellipsoid = .{ .radii = @splat(0.45) } } });
            const idx: sdf.Index = @intCast(t.items.items.len - 1);
            if ((i * 2 + j) % 3 == 0) {
                try t.appendTo(gpa, idx, .{ .op = .difference, .material = 1, .centroid = base, .shape = .{ .ellipsoid = .{ .radii = @splat(0.22) } } });
            }
        }
    }
    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);
    const leaves = (prog[0]._pad[0] + 1) / 2;

    var counts = Counts{ .nodes = 0, .leaves = 0 };
    var maps: u32 = 0;
    var steps_total: u32 = 0;
    var hits: u32 = 0;
    const ro = @Vector(3, f32){ 0, 0, 4 };
    var py: u32 = 0;
    while (py < 48) : (py += 1) {
        var px: u32 = 0;
        while (px < 64) : (px += 1) {
            const sx = (@as(f32, @floatFromInt(px)) + 0.5) / 64.0 * 2.0 - 1.0;
            const sy = 1.0 - (@as(f32, @floatFromInt(py)) + 0.5) / 48.0 * 2.0;
            const rd = @Vector(3, f32){ sx * 1.333, sy + 0.3, -1.0 };
            const rdn = rd / @as(@Vector(3, f32), @splat(@sqrt(@reduce(.Add, rd * rd))));
            var tt: f32 = 0;
            var steps: u32 = 0;
            while (steps < 256 and tt < 30) : (steps += 1) {
                const item = mapCount(prog, ro + rdn * @as(@Vector(3, f32), @splat(tt)), &counts);
                maps += 1;
                if (item.d < 0.002) {
                    hits += 1;
                    var lt: f32 = 0.02;
                    var ss: u32 = 0;
                    while (ss < 32 and lt < 8) : (ss += 1) {
                        const lit = mapCount(prog, ro + rdn * @as(@Vector(3, f32), @splat(tt)) + @as(@Vector(3, f32), @splat(0.01)) + @as(@Vector(3, f32), @splat(0.577)) * @as(@Vector(3, f32), @splat(lt)), &counts);
                        maps += 1;
                        if (lit.d < 0.001 * @max(1.0, lt)) break;
                        lt += @abs(lit.d);
                    }
                    break;
                }
                tt += @abs(item.d);
            }
            steps_total += steps;
        }
    }
    std.debug.print("grid3 leaves={d} maps={d} avg nodes/map={d:.2} avg leaves/map={d:.2} hits={d} avg steps={d:.1}\n", .{
        leaves,
        maps,
        @as(f32, @floatFromInt(counts.nodes)) / @as(f32, @floatFromInt(maps)),
        @as(f32, @floatFromInt(counts.leaves)) / @as(f32, @floatFromInt(maps)),
        hits,
        @as(f32, @floatFromInt(steps_total)) / @as(f32, @floatFromInt(64 * 48)),
    });
}
