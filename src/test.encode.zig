const std = @import("std");
const sdf = @import("sdf.zig");
const enc = @import("encode.zig");

const kind = enc.kind;
const Instr = enc.Instr;

fn expectVec4(expected: [4]f32, actual: [4]f32) !void {
    inline for (0..4) |i| try std.testing.expectEqual(expected[i], actual[i]);
}

fn find(prog: []const Instr, k: kind) Instr {
    for (prog) |i| if (i.kind == k) return i;
    unreachable;
}

fn geometryKinds(gpa: std.mem.Allocator, prog: []const Instr) ![]kind {
    var list: std.ArrayList(kind) = .empty;
    errdefer list.deinit(gpa);
    for (prog) |i| {
        if (@intFromEnum(i.kind) <= 8) try list.append(gpa, i.kind);
    }
    return list.toOwnedSlice(gpa);
}

fn geometryInstrs(gpa: std.mem.Allocator, prog: []const Instr) ![]Instr {
    var list: std.ArrayList(Instr) = .empty;
    errdefer list.deinit(gpa);
    for (prog) |i| {
        if (@intFromEnum(i.kind) <= 8) try list.append(gpa, i);
    }
    return list.toOwnedSlice(gpa);
}

fn lights(prog: []const Instr) []const Instr {
    for (prog, 0..) |i, n| {
        if (i.kind == .header) return prog[n + i._pad[1] ..];
    }
    unreachable;
}

fn ball(r: f32) sdf.SDF(3) {
    return .{ .shape = .{ .ellipsoid = .{ .radii = @splat(r) } } };
}

test "Instr layout matches WGSL" {
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(Instr));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Instr, "centroid"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(Instr, "rotation"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(Instr, "params0"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(Instr, "params1"));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(Instr, "kind"));
    try std.testing.expectEqual(@as(usize, 68), @offsetOf(Instr, "material"));
}

test "Instr layout matches WGSL for Material" {
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(enc.Material));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(enc.Material, "albedo"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(enc.Material, "params"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(enc.Material, "emission"));
}

test "material params and emission default and pack explicitly" {
    const default = enc.Material{ .albedo = .{ 0.8, 0.4, 0.2, 0.5 } };
    try expectVec4(.{ 0.8, 0.4, 0.2, 0.5 }, default.albedo);
    try expectVec4(.{ 0.0, 0.7, 0.5, 1.5 }, default.params);
    try expectVec4(.{ 1.0, 1.0, 1.0, 0.0 }, default.emission);

    const metal = enc.Material{
        .albedo = .{ 1.0, 0.72, 0.28, 1.0 },
        .params = .{ 1.0, 0.18, 0.5, 1.5 },
    };
    try expectVec4(.{ 1.0, 0.18, 0.5, 1.5 }, metal.params);
    try expectVec4(.{ 1.0, 1.0, 1.0, 0.0 }, metal.emission);

    const emitter = enc.Material{
        .albedo = .{ 1.0, 0.5, 0.16, 1.0 },
        .params = .{ 0.0, 1.0, 0.0, 1.5 },
        .emission = .{ 1.0, 0.5, 0.16, 1.5 },
    };
    try expectVec4(.{ 1.0, 0.5, 0.16, 1.5 }, emitter.emission);
}

test "material index passes through primitives and is zero on ops" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, .{ .material = 2, .shape = .{ .ellipsoid = .{ .radii = @splat(1) } } });
    try t.append(gpa, .{ .op = .difference, .material = 1, .shape = .{ .toroid = .{ .major_radius = 2, .minor_radius = 1 } } });

    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);
    const geo = try geometryInstrs(gpa, prog);
    defer gpa.free(geo);

    try std.testing.expectEqual(@as(u32, 2), geo[0].material);
    try std.testing.expectEqual(@as(u32, 1), geo[1].material);
    try std.testing.expectEqual(@as(u32, 0), geo[2].material);
    try std.testing.expectEqual(kind.op_difference, geo[2].kind);
}

test "empty root encodes only a header" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);

    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);

    try std.testing.expectEqual(@as(usize, 1), prog.len);
    try std.testing.expectEqual(kind.header, prog[0].kind);
    try std.testing.expectEqual(@as(u32, 0), prog[0]._pad[0]);
    try std.testing.expectEqual(@as(u32, 1), prog[0]._pad[1]);
}

test "one leaf encodes header, node, and record" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, .{ .shape = .{ .ellipsoid = .{ .radii = .{ 1, 2, 3 } } } });

    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);

    try std.testing.expectEqual(@as(usize, 3), prog.len);
    try std.testing.expectEqual(kind.header, prog[0].kind);
    try std.testing.expectEqual(@as(u32, 1), prog[0]._pad[0]);
    try std.testing.expectEqual(kind.bvh_leaf, prog[1].kind);
    try std.testing.expectEqual(@as(u32, 2), prog[1].material);
    try std.testing.expectEqual(@as(u32, 1), prog[1]._pad[0]);
    try std.testing.expectEqual(kind.ellipsoid, prog[2].kind);
    try expectVec4(.{ 1, 2, 3, 0 }, prog[2].params0);
    try expectVec4(.{ 0, 0, 0, 1 }, prog[2].rotation);
}

test "postfix order with nested children" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);

    try t.append(gpa, ball(1)); // 1: A
    try t.append(gpa, .{ .shape = .{ .toroid = .{ .major_radius = 2, .minor_radius = 1 } } }); // 2: B
    try t.appendTo(gpa, 1, .{ .shape = .{ .orthoplex = .{ .radius = 1 } } }); // 3: child of A
    try t.appendTo(gpa, 1, .{
        .op = .intersection,
        .shape = .{ .cylinder = .{ .half_axis = .{ 0, 0, 1 }, .radius_a = 1, .radius_b = 1 } },
    }); // 4: child of A

    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);

    const expected_a = [_]kind{
        .ellipsoid,
        .orthoplex,
        .op_union,
        .cylinder,
        .op_intersection,
    };
    const expected_b = [_]kind{.toroid};

    const kinds = try geometryKinds(gpa, prog);
    defer gpa.free(kinds);

    try std.testing.expectEqual(expected_a.len + expected_b.len, kinds.len);
    for (kinds, 0..) |k, i| {
        if (k == .toroid) {
            const rest = if (i == 0) kinds[1..] else if (i == kinds.len - 1) kinds[0 .. kinds.len - 1] else return error.ToroidInMiddle;
            try std.testing.expectEqualSlices(kind, &expected_a, rest);
        }
    }
}

test "shape params pack into params0 and params1" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);

    try t.append(gpa, .{ .shape = .{ .orthotope = .{ .half = .{ 1, 2, 3 }, .round = 0.5 } } });
    try t.append(gpa, .{
        .shape = .{ .cylinder = .{ .half_axis = .{ 0, 0, 2 }, .radius_a = 1, .radius_b = 0.5, .round = 0.25 } },
    });
    try t.append(gpa, .{ .shape = .{ .toroid = .{ .major_radius = 3, .minor_radius = 1 } } });

    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);

    const o = find(prog, .orthotope);
    try expectVec4(.{ 1, 2, 3, 0.5 }, o.params0);
    try expectVec4(.{ 0, 0, 0, 0 }, o.params1);

    const c = find(prog, .cylinder);
    try expectVec4(.{ 0, 0, 2, 1 }, c.params0);
    try expectVec4(.{ 0.5, 0.25, 0, 0 }, c.params1);

    const r = find(prog, .toroid);
    try expectVec4(.{ 3, 1, 0, 0 }, r.params0);
}

test "re-encoding reflects node changes" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, ball(1));
    try t.append(gpa, .{
        .op = .difference,
        .centroid = .{ 0, 0.7, 0 },
        .shape = .{ .ellipsoid = .{ .radii = @splat(0.6) } },
    });

    const first = try enc.encode(3, gpa, &t);
    defer gpa.free(first);

    t.items.items[2].data.centroid = .{ 1, 2, 3 };
    const second = try enc.encode(3, gpa, &t);
    defer gpa.free(second);
    const first_geo = try geometryInstrs(gpa, first);
    defer gpa.free(first_geo);
    const second_geo = try geometryInstrs(gpa, second);
    defer gpa.free(second_geo);

    try expectVec4(.{ 0, 0.7, 0, 0 }, first_geo[1].centroid);
    try expectVec4(.{ 1, 2, 3, 0 }, second_geo[1].centroid);
}

test "2D shapes pad with zeros" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(2).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, .{
        .centroid = .{ 4, 5 },
        .shape = .{ .ellipsoid = .{ .radii = .{ 1, 2 } } },
    });

    const prog = try enc.encode(2, gpa, &t);
    defer gpa.free(prog);
    const geo = try geometryInstrs(gpa, prog);
    defer gpa.free(geo);

    try std.testing.expectEqual(@as(usize, 1), geo.len);
    try expectVec4(.{ 4, 5, 0, 0 }, geo[0].centroid);
    try expectVec4(.{ 1, 2, 0, 0 }, geo[0].params0);
}

test "point light encodes position, material, intensity and range" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, ball(1));
    try t.append(gpa, .{
        .material = 3,
        .centroid = .{ 1, 2, 3 },
        .shape = .{ .light_point = .{ .intensity = 2.0, .range = 4.0, .radius = 0.35 } },
    });

    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);

    try std.testing.expectEqual(@as(usize, 4), prog.len);
    try std.testing.expectEqual(kind.header, prog[0].kind);
    try std.testing.expectEqual(kind.bvh_leaf, prog[1].kind);
    try std.testing.expectEqual(kind.ellipsoid, prog[2].kind);
    const l = prog[3];
    try std.testing.expectEqual(kind.light_point, l.kind);
    try std.testing.expectEqual(@as(u32, 3), l.material);
    try expectVec4(.{ 1, 2, 3, 0 }, l.centroid);
    try expectVec4(.{ 2.0, 0.25, 4.0, 0.35 }, l.params0);
    try expectVec4(.{ 0, 0, 0, 0 }, l.params1);
}

test "directional light encodes direction, angle and material" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, ball(1));
    try t.append(gpa, .{
        .material = 4,
        .shape = .{ .light_directional = .{ .direction = .{ 0.5, 1.0, -0.25 }, .intensity = 1.5, .angle = 0.09 } },
    });

    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);

    try std.testing.expectEqual(@as(usize, 4), prog.len);
    const l = prog[3];
    try std.testing.expectEqual(kind.light_directional, l.kind);
    try std.testing.expectEqual(@as(u32, 4), l.material);
    try expectVec4(.{ 1.5, 0, 0, 0.09 }, l.params0);
    try expectVec4(.{ 0.5, 1.0, -0.25, 0 }, l.params1);
}

test "root lights trail geometry and emit no op instruction" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, ball(1));
    try t.append(gpa, .{ .shape = .{ .light_point = .{} } });
    try t.append(gpa, ball(2));
    try t.append(gpa, .{ .shape = .{ .light_directional = .{ .direction = .{ 0, 1, 0 } } } });

    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);

    const ls = lights(prog);
    try std.testing.expectEqual(@as(usize, 2), ls.len);
    try std.testing.expectEqual(kind.light_point, ls[0].kind);
    try std.testing.expectEqual(kind.light_directional, ls[1].kind);

    const kinds = try geometryKinds(gpa, prog);
    defer gpa.free(kinds);
    const expected = [_]kind{ .ellipsoid, .ellipsoid };
    try std.testing.expectEqualSlices(kind, &expected, kinds);
}

test "lights-only scene encodes just the light records" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, .{ .shape = .{ .light_directional = .{ .direction = .{ 0, 1, 0 } } } });

    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);

    try std.testing.expectEqual(@as(usize, 2), prog.len);
    try std.testing.expectEqual(kind.header, prog[0].kind);
    try std.testing.expectEqual(@as(u32, 0), prog[0]._pad[0]);
    try std.testing.expectEqual(kind.light_directional, prog[1].kind);
}

test "nested lights are rejected" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, ball(1));
    try t.appendTo(gpa, 1, .{ .shape = .{ .light_point = .{} } });

    try std.testing.expectError(error.InvalidLightPlacement, enc.encode(3, gpa, &t));
}

test "lights with children are rejected" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, .{ .shape = .{ .light_point = .{} } });
    try t.appendTo(gpa, 1, ball(1));

    try std.testing.expectError(error.InvalidLightPlacement, enc.encode(3, gpa, &t));
}

test "scene bounds and baked volume cover the root AABB" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, .{ .centroid = .{ 1, 2, 3 }, .shape = .{ .ellipsoid = .{ .radii = .{ 1, 2, 3 } } } });

    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);

    const b = enc.sceneBounds(prog).?;
    try std.testing.expectEqual(@as(f32, 0), b.min[0]);
    try std.testing.expectEqual(@as(f32, 0), b.min[1]);
    try std.testing.expectEqual(@as(f32, 0), b.min[2]);
    try std.testing.expectEqual(@as(f32, 2), b.max[0]);
    try std.testing.expectEqual(@as(f32, 4), b.max[1]);
    try std.testing.expectEqual(@as(f32, 6), b.max[2]);

    const vol = enc.volumeFor(b, 0.5, 0.1, 224);
    inline for (0..3) |i| {
        try std.testing.expect(vol.min[i] < b.min[i]);
        try std.testing.expect(vol.min[i] + vol.size[i] > b.max[i]);
        try std.testing.expect(vol.dim[i] >= 2 and vol.dim[i] <= 224);
    }
}

test "occluder bounds exclude the largest background leaf" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, .{ .centroid = .{ 0, -1.5, 0 }, .shape = .{ .orthotope = .{ .half = .{ 10, 1, 10 } } } });
    try t.append(gpa, .{ .centroid = .{ 1, 0, 0 }, .shape = .{ .ellipsoid = .{ .radii = @splat(0.5) } } });

    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);

    const ob = enc.occluderBounds(prog).?;
    try std.testing.expect(ob.min[0] >= 0.0 and ob.max[0] <= 2.0);
    try std.testing.expect(ob.min[2] > -1.0 and ob.max[2] < 1.0);
}

test "lights-only scene has no geometry bounds" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, .{ .shape = .{ .light_point = .{} } });

    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);
    try std.testing.expect(enc.sceneBounds(prog) == null);
}

test "re-encoding reflects light edits" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, ball(1));
    try t.append(gpa, .{
        .centroid = .{ 1, 1, 1 },
        .shape = .{ .light_point = .{ .intensity = 1.0, .range = 4.0 } },
    });

    const first = try enc.encode(3, gpa, &t);
    defer gpa.free(first);

    t.items.items[2].data.centroid = .{ 2, 3, 4 };
    t.items.items[2].data.shape.light_point.intensity = 5.0;
    const second = try enc.encode(3, gpa, &t);
    defer gpa.free(second);
    const first_l = lights(first);
    const second_l = lights(second);

    try expectVec4(.{ 1, 1, 1, 0 }, first_l[0].centroid);
    try expectVec4(.{ 2, 3, 4, 0 }, second_l[0].centroid);
    try std.testing.expectEqual(@as(f32, 5.0), second_l[0].params0[0]);
}
