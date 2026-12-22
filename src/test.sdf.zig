const std = @import("std");
const sdf = @import("sdf.zig");

const Allocator = std.mem.Allocator;
const Index = sdf.Index;
const Tree3 = sdf.Tree(3);
const SDF3 = sdf.SDF(3);

const ValidateError = error{
    Empty,
    BadIndex,
    RootNotRoot,
    BadParent,
    BadPrev,
    Cycle,
    Orphans,
};

/// Check every structural invariant of the tree:
/// - index 0 is the root and has no parent/siblings
/// - every link is in range and agrees in both directions
/// - every node is reachable from the root exactly once
fn validate(comptime D: u8, tree: *const sdf.Tree(D), gpa: Allocator) !void {
    const items = tree.items.items;
    if (items.len == 0) return error.Empty;

    const root = items[0];
    if (root.parent != null or root.prev != null or root.next != null) return error.RootNotRoot;

    const seen = try gpa.alloc(bool, items.len);
    defer gpa.free(seen);
    @memset(seen, false);

    var visited: usize = 0;
    try walk(D, tree, 0, null, null, seen, &visited);

    if (visited != items.len) return error.Orphans;
}

fn walk(
    comptime D: u8,
    tree: *const sdf.Tree(D),
    idx: Index,
    expected_parent: ?Index,
    expected_prev: ?Index,
    seen: []bool,
    visited: *usize,
) ValidateError!void {
    const items = tree.items.items;
    if (idx >= items.len) return error.BadIndex;
    if (seen[idx]) return error.Cycle;
    seen[idx] = true;
    visited.* += 1;

    const n = items[idx];
    if (n.parent != expected_parent) return error.BadParent;
    if (n.prev != expected_prev) return error.BadPrev;
    if (n.next) |nx| {
        if (nx >= items.len) return error.BadIndex;
        if (items[nx].prev != idx) return error.BadPrev;
    }

    var child = n.child;
    var prev: ?Index = null;
    while (child) |c| {
        try walk(D, tree, c, idx, prev, seen, visited);
        prev = c;
        child = items[c].next;
    }
}

// ---------------------------------------------------------------------------
// helpers

/// An ellipsoid whose x radius is the marker we use to identify it in tests.
fn ball(r: f32) SDF3 {
    return .{ .shape = .{ .ellipsoid = .{ .radii = @splat(r) } } };
}

fn marker(tree: *const Tree3, idx: Index) f32 {
    return switch (tree.items.items[idx].data.shape) {
        .ellipsoid => |e| e.radii[0],
        else => unreachable,
    };
}

/// Markers of the root's children, in sibling order.
fn rootOrder(tree: *const Tree3, out: []f32) []f32 {
    var n: usize = 0;
    var c = tree.items.items[0].child;
    while (c) |ci| : (c = tree.items.items[ci].next) {
        out[n] = marker(tree, ci);
        n += 1;
    }
    return out[0..n];
}

/// Markers of a node's direct children, in sibling order.
fn childOrder(tree: *const Tree3, parent: Index, out: []f32) []f32 {
    var n: usize = 0;
    var c = tree.items.items[parent].child;
    while (c) |ci| : (c = tree.items.items[ci].next) {
        out[n] = marker(tree, ci);
        n += 1;
    }
    return out[0..n];
}

// ---------------------------------------------------------------------------
// append

test "append keeps insertion order and links both ways" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);

    try t.append(gpa, ball(1));
    try t.append(gpa, ball(2));
    try t.append(gpa, ball(3));
    try validate(3, &t, gpa);

    var buf: [8]f32 = undefined;
    try std.testing.expectEqualSlices(f32, &.{ 1, 2, 3 }, rootOrder(&t, &buf));

    try std.testing.expectEqual(@as(?Index, null), t.items.items[1].prev);
    try std.testing.expectEqual(@as(?Index, 1), t.items.items[2].prev);
    try std.testing.expectEqual(@as(?Index, 2), t.items.items[3].prev);
    try std.testing.expectEqual(@as(?Index, 2), t.items.items[1].next);
    try std.testing.expectEqual(@as(?Index, null), t.items.items[3].next);
}

test "appendTo nests children under the given parent" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);

    try t.append(gpa, ball(1)); // 1: A
    try t.append(gpa, ball(2)); // 2: B
    try t.appendTo(gpa, 1, ball(3)); // 3: child of A
    try t.appendTo(gpa, 1, ball(4)); // 4: child of A
    try validate(3, &t, gpa);

    var buf: [8]f32 = undefined;
    try std.testing.expectEqualSlices(f32, &.{ 1, 2 }, rootOrder(&t, &buf));
    try std.testing.expectEqualSlices(f32, &.{ 3, 4 }, childOrder(&t, 1, &buf));
}

// ---------------------------------------------------------------------------
// remove: sibling positions

test "remove first of [1,2,3,4]" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);

    for (1..5) |i| try t.append(gpa, ball(@floatFromInt(i)));
    try t.remove(1);
    try validate(3, &t, gpa);

    var buf: [8]f32 = undefined;
    try std.testing.expectEqualSlices(f32, &.{ 2, 3, 4 }, rootOrder(&t, &buf));
    try std.testing.expectEqual(@as(usize, 4), t.items.items.len);
}

test "remove middle of [1,2,3,4]" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);

    for (1..5) |i| try t.append(gpa, ball(@floatFromInt(i)));
    try t.remove(2);
    try validate(3, &t, gpa);

    var buf: [8]f32 = undefined;
    try std.testing.expectEqualSlices(f32, &.{ 1, 3, 4 }, rootOrder(&t, &buf));
    try std.testing.expectEqual(@as(usize, 4), t.items.items.len);
}

test "remove last of [1,2,3,4]" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);

    for (1..5) |i| try t.append(gpa, ball(@floatFromInt(i)));
    try t.remove(4);
    try validate(3, &t, gpa);

    var buf: [8]f32 = undefined;
    try std.testing.expectEqualSlices(f32, &.{ 1, 2, 3 }, rootOrder(&t, &buf));
    try std.testing.expectEqual(@as(usize, 4), t.items.items.len);
}

test "remove two leaves in a row" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);

    for (1..5) |i| try t.append(gpa, ball(@floatFromInt(i)));
    try t.remove(1);
    try validate(3, &t, gpa);
    try t.remove(2);
    try validate(3, &t, gpa);

    var buf: [8]f32 = undefined;
    try std.testing.expectEqualSlices(f32, &.{ 3, 4 }, rootOrder(&t, &buf));
}

// ---------------------------------------------------------------------------
// remove: children

test "remove a node with children removes the whole subtree" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);

    try t.append(gpa, ball(1)); // 1: A
    try t.append(gpa, ball(2)); // 2: B
    try t.appendTo(gpa, 1, ball(3)); // 3: child of A
    try t.appendTo(gpa, 1, ball(4)); // 4: child of A
    try validate(3, &t, gpa);

    try t.remove(1);
    try validate(3, &t, gpa);

    var buf: [8]f32 = undefined;
    try std.testing.expectEqualSlices(f32, &.{2}, rootOrder(&t, &buf));
    try std.testing.expectEqual(@as(usize, 2), t.items.items.len);
}

test "remove a node with grandchildren removes everything below it" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);

    try t.append(gpa, ball(1)); // 1: A
    try t.appendTo(gpa, 1, ball(2)); // 2: child of A
    try t.appendTo(gpa, 1, ball(3)); // 3: child of A
    try t.appendTo(gpa, 2, ball(4)); // 4: grandchild under A
    try validate(3, &t, gpa);

    try t.remove(1);
    try validate(3, &t, gpa);

    try std.testing.expectEqual(@as(usize, 1), t.items.items.len);
    try std.testing.expectEqual(@as(?Index, null), t.items.items[0].child);
}

test "remove the only child" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);

    try t.append(gpa, ball(1));
    try t.remove(1);
    try validate(3, &t, gpa);

    try std.testing.expectEqual(@as(usize, 1), t.items.items.len);
    try std.testing.expectEqual(@as(?Index, null), t.items.items[0].child);
}

test "remove a middle child that has its own child" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);

    try t.append(gpa, ball(1)); // 1: A
    try t.append(gpa, ball(2)); // 2: B
    try t.append(gpa, ball(3)); // 3: C
    try t.appendTo(gpa, 2, ball(10)); // 4: child of B
    try validate(3, &t, gpa);

    try t.remove(2);
    try validate(3, &t, gpa);

    var buf: [8]f32 = undefined;
    try std.testing.expectEqualSlices(f32, &.{ 1, 3 }, rootOrder(&t, &buf));
    try std.testing.expectEqual(@as(usize, 3), t.items.items.len);
}

test "remove the parent when it is the last array element" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);

    try t.append(gpa, ball(1)); // 1: A
    try t.append(gpa, ball(2)); // 2: B
    try t.appendTo(gpa, 2, ball(3)); // 3: child of B
    try validate(3, &t, gpa);

    // Removing A moves the grandchild Y into A's slot, leaving B (with child Y)
    // at the end of the array.
    try t.remove(1);
    try validate(3, &t, gpa);

    // Find B; it should now be the last array element.
    const b_idx: Index = @intCast(t.items.items.len - 1);
    try std.testing.expectEqual(@as(f32, 2), marker(&t, b_idx));
    try std.testing.expect(t.items.items[b_idx].child != null);

    try t.remove(b_idx);
    try validate(3, &t, gpa);
    try std.testing.expectEqual(@as(usize, 1), t.items.items.len);
}

test "remove parent with several children when parent is last element" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);

    try t.append(gpa, ball(1)); // 1: A
    try t.append(gpa, ball(2)); // 2: D
    try t.append(gpa, ball(3)); // 3: B
    try t.appendTo(gpa, 3, ball(10)); // 4: c1
    try t.appendTo(gpa, 3, ball(11)); // 5: c2
    try t.appendTo(gpa, 3, ball(12)); // 6: c3
    try validate(3, &t, gpa);

    // Removing A and D swaps B's children down below B, so removing c1
    // afterwards leaves B as the last array element with two children.
    try t.remove(1);
    try validate(3, &t, gpa);
    try t.remove(2);
    try validate(3, &t, gpa);
    const c1_idx: Index = @intCast(t.items.items.len - 1);
    try std.testing.expectEqual(@as(f32, 10), marker(&t, c1_idx));
    try t.remove(c1_idx);
    try validate(3, &t, gpa);

    const b_idx: Index = @intCast(t.items.items.len - 1);
    try std.testing.expectEqual(@as(f32, 3), marker(&t, b_idx));
    try std.testing.expect(t.items.items[b_idx].child != null);

    try t.remove(b_idx);
    try validate(3, &t, gpa);
    try std.testing.expectEqual(@as(usize, 1), t.items.items.len);
}

// ---------------------------------------------------------------------------
// remove: errors and reuse

test "removing the root or an out-of-range index is an error" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);

    try t.append(gpa, ball(1));
    try std.testing.expectError(error.InvalidIndex, t.remove(0));
    try std.testing.expectError(error.InvalidIndex, t.remove(99));
    try validate(3, &t, gpa);
}

test "append after removals keeps the tree valid" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);

    try t.append(gpa, ball(1));
    try t.append(gpa, ball(2));
    try t.append(gpa, ball(3));
    try t.remove(2);
    try validate(3, &t, gpa);
    try t.append(gpa, ball(4));
    try validate(3, &t, gpa);

    var buf: [8]f32 = undefined;
    try std.testing.expectEqualSlices(f32, &.{ 1, 3, 4 }, rootOrder(&t, &buf));
}

// ---------------------------------------------------------------------------
// validate catches corruption

test "validate rejects an empty tree" {
    var t: Tree3 = .{ .items = .empty };
    try std.testing.expectError(error.Empty, validate(3, &t, std.testing.allocator));
}

test "validate rejects a root with a sibling or parent" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, ball(1));

    t.items.items[0].parent = 1;
    try std.testing.expectError(error.RootNotRoot, validate(3, &t, gpa));
}

test "validate rejects a broken prev link" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, ball(1));
    try t.append(gpa, ball(2));

    t.items.items[2].prev = null;
    try std.testing.expectError(error.BadPrev, validate(3, &t, gpa));
}

test "validate rejects an out-of-range next link" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, ball(1));
    try t.append(gpa, ball(2));

    t.items.items[1].next = 99;
    try std.testing.expectError(error.BadIndex, validate(3, &t, gpa));
}

test "validate rejects an orphaned node" {
    const gpa = std.testing.allocator;
    var t = try Tree3.init(gpa);
    defer t.deinit(gpa);
    try t.append(gpa, ball(1));
    try t.append(gpa, ball(2));

    // Cut the link to the second child; it is still in items but unreachable.
    t.items.items[1].next = null;
    try std.testing.expectError(error.Orphans, validate(3, &t, gpa));
}
