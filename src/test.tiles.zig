const std = @import("std");
const sdf = @import("sdf.zig");
const enc = @import("encode.zig");
const tiles = @import("tiles.zig");

test "tile lists contain visible groups and skip offscreen ones" {
    const gpa = std.testing.allocator;
    var t = try sdf.Tree(3).init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, .{ .shape = .{ .ellipsoid = .{ .radii = @splat(0.5) } } });
    try t.append(gpa, .{ .centroid = .{ 100, 0, 0 }, .shape = .{ .ellipsoid = .{ .radii = @splat(0.5) } } });

    const prog = try enc.encode(3, gpa, &t);
    defer gpa.free(prog);

    tiles.build(prog, 720, 480, 1.5708, .{ 0, 0, 4 }, .{ 0, 0, 0 });
    const words = @as([*]const u32, @ptrCast(@alignCast(tiles.ptr())))[0 .. tiles.bytes() / 4];

    try std.testing.expect(words.len > tiles.TILE_OFFSET_WORDS);
    // Group 0 is the visible ellipsoid at the origin; group 1 is far offscreen.
    const g0x: f32 = @bitCast(words[0]);
    const g0mx: f32 = @bitCast(words[3]);
    try std.testing.expect(g0x < 0.0 and g0mx > 0.0);
    const g1x: f32 = @bitCast(words[tiles.GROUP_STRIDE + 0]);
    try std.testing.expect(g1x > 50.0);
    const mn_y: f32 = @bitCast(words[1]);
    const mx_y: f32 = @bitCast(words[4]);
    try std.testing.expect(mn_y < -0.4 and mx_y > 0.4);

    // Center tile (8x8 tiles: 90 cols x 60 rows at 720x480) should contain
    // group 0 and never the offscreen group 1.
    const cx: usize = 45;
    const cy: usize = 30;
    const base = tiles.TILE_OFFSET_WORDS + (cy * 90 + cx) * tiles.CAP;
    var found0 = false;
    var found1 = false;
    for (words[base .. base + tiles.CAP]) |gid| {
        if (gid == 0) found0 = true;
        if (gid == 1) found1 = true;
    }
    try std.testing.expect(found0);
    try std.testing.expect(!found1);

    // A far corner tile should be empty.
    const corner = tiles.TILE_OFFSET_WORDS;
    try std.testing.expectEqual(tiles.EMPTY, words[corner]);
}
