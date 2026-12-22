const std = @import("std");
const sdf = @import("sdf.zig");
const enc = @import("encode.zig");
const tiles = @import("tiles.zig");
const bricks = @import("bricks.zig");

test "sparse bricks split floor static and object dynamic and cache static" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, .{
        .material = 2,
        .centroid = .{ 0.0, -1.5, 0.0 },
        .shape = .{ .orthotope = .{ .half = .{ 10.0, 1.0, 10.0 } } },
    });
    try t.append(gpa, .{
        .material = 0,
        .centroid = .{ 1.0, 0.2, 0.0 },
        .shape = .{ .ellipsoid = .{ .radii = @splat(0.5) } },
    });

    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);
    const bounds = enc.sceneBounds(prog).?;
    const vol = enc.volumeFor(bounds, 0.5, 0.20, 224);

    _ = bricks.build(prog, vol.min, vol.size, vol.dim);
    _ = bricks.takeStaticDirty();
    const info = bricks.build(prog, vol.min, vol.size, vol.dim);
    try std.testing.expect(info.bdim[0] > 0 and info.bdim[1] > 0 and info.bdim[2] > 0);
    try std.testing.expect(info.static_count > 0);
    try std.testing.expect(info.dynamic_count > 0);
    try std.testing.expect(info.static_count + info.dynamic_count <= tiles.MAX_BRICKS);
    try std.testing.expect(!bricks.takeStaticDirty());

    const map_s = tiles.region(tiles.BRICK_MAP_STATIC_OFFSET, tiles.BRICK_MAP_CELLS);
    const map_d = tiles.region(tiles.BRICK_MAP_DYNAMIC_OFFSET, tiles.BRICK_MAP_CELLS);
    const list_s = tiles.region(tiles.BRICK_LIST_STATIC_OFFSET, tiles.MAX_BRICKS);
    const list_d = tiles.region(tiles.BRICK_LIST_DYNAMIC_OFFSET, tiles.MAX_BRICKS);

    var seen_s: u32 = 0;
    var seen_d: u32 = 0;
    for (map_s, 0..) |slot, cell| {
        if (slot == tiles.EMPTY) continue;
        seen_s += 1;
        try std.testing.expect(slot < info.static_count);
        try std.testing.expectEqual(@as(u32, @intCast(cell)), list_s[slot]);
    }
    for (map_d, 0..) |slot, cell| {
        if (slot == tiles.EMPTY) continue;
        seen_d += 1;
        try std.testing.expect(slot >= info.static_count);
        try std.testing.expect(slot < info.static_count + info.dynamic_count);
        try std.testing.expectEqual(@as(u32, @intCast(cell)), list_d[slot - info.static_count]);
    }
    try std.testing.expectEqual(info.static_count, seen_s);
    try std.testing.expectEqual(info.dynamic_count, seen_d);
    try std.testing.expect(info.static_len > 0);

    // Moving the floor makes the static cascade dirty; moving only the object
    // keeps the cached floor bricks valid.
    t.items.items[1].data.centroid[1] = -1.4;
    const prog2 = try enc.encode(3, gpa, &t);
    defer gpa.free(prog2);
    _ = bricks.build(prog2, vol.min, vol.size, vol.dim);
    try std.testing.expect(bricks.takeStaticDirty());

    t.items.items[2].data.centroid[0] = 1.4;
    const prog3 = try enc.encode(3, gpa, &t);
    defer gpa.free(prog3);
    _ = bricks.build(prog3, vol.min, vol.size, vol.dim);
    try std.testing.expect(!bricks.takeStaticDirty());
}

test "32x32 grid fits sparse brick atlas and candidate pool" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, .{
        .material = 2,
        .centroid = .{ 0.0, -1.5, 0.0 },
        .shape = .{ .orthotope = .{ .half = .{ 20.6, 1.0, 20.6 } } },
    });
    const n: u32 = 32;
    const nf: f32 = @floatFromInt(n);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        var j: u32 = 0;
        while (j < n) : (j += 1) {
            const fi: f32 = @floatFromInt(i);
            const fj: f32 = @floatFromInt(j);
            try t.append(gpa, .{
                .material = 0,
                .centroid = .{
                    (fi - (nf - 1.0) * 0.5) * 1.2,
                    0.0,
                    (fj - (nf - 1.0) * 0.5) * 1.2,
                },
                .shape = .{ .ellipsoid = .{ .radii = @splat(0.45) } },
            });
        }
    }
    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);
    const bounds = enc.sceneBounds(prog).?;
    const vol = enc.volumeFor(bounds, 0.5, 0.20, 224);
    _ = bricks.build(prog, vol.min, vol.size, vol.dim);
    _ = bricks.takeStaticDirty();
    const info = bricks.build(prog, vol.min, vol.size, vol.dim);
    try std.testing.expect(info.static_count > 0);
    try std.testing.expect(info.dynamic_count > 0);
    try std.testing.expect(info.static_count + info.dynamic_count <= tiles.MAX_BRICKS);

    const starts = tiles.region(tiles.BRICK_DYN_START_OFFSET, tiles.MAX_BRICKS);
    const counts = tiles.region(tiles.BRICK_DYN_COUNT_OFFSET, tiles.MAX_BRICKS);
    const pool = tiles.region(tiles.BRICK_CAND_POOL_OFFSET, tiles.BRICK_CAND_POOL_WORDS);
    var total: u32 = 0;
    var k: u32 = 0;
    while (k < info.dynamic_count) : (k += 1) {
        try std.testing.expect(counts[k] != tiles.EMPTY);
        try std.testing.expect(counts[k] > 0);
        try std.testing.expect(starts[k] + counts[k] <= tiles.BRICK_CAND_POOL_WORDS);
        try std.testing.expect(pool[starts[k]] < prog[0]._pad[0]);
        total += counts[k];
    }
    try std.testing.expect(total <= tiles.BRICK_CAND_POOL_WORDS);
    try std.testing.expect(!bricks.takeStaticDirty());
}
