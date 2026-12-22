const std = @import("std");
const mem = std.mem;
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;

pub const Index = u32;

pub const Error = error{
    InvalidIndex,
    InvalidParentIndex,
};

pub const Shape = enum {
    ellipsoid,
    orthotope,
    orthoplex,
    simplex,
    cylinder,
    toroid,
    light_point,
    light_directional,
};

pub const Op = enum {
    @"union",
    intersection,
    difference,
};

pub fn SDF(comptime D: u8) type {
    return struct {
        const Self = @This();
        op: Op = .@"union",
        material: u32 = 0,
        centroid: @Vector(D, f32) = @splat(0),
        // TODO: rotation
        shape: union(Shape) {
            ellipsoid: struct {
                radii: @Vector(D, f32),
            },
            orthotope: struct {
                half: @Vector(D, f32),
                round: f32 = 0,
            },
            orthoplex: struct {
                radius: f32,
            },
            simplex: struct {
                radius: f32,
            },
            cylinder: struct {
                half_axis: @Vector(D, f32),
                radius_a: f32,
                radius_b: f32,
                round: f32 = 0,
            },
            toroid: struct {
                major_radius: f32,
                minor_radius: f32,
            },
            light_point: struct {
                intensity: f32 = 1,
                range: f32 = 10,
                radius: f32 = 0.18,
            },
            light_directional: struct {
                direction: @Vector(3, f32),
                intensity: f32 = 1,
                angle: f32 = 0.07,
            },
        },
    };
}

pub fn Node(comptime D: u8) type {
    return struct {
        parent: ?Index = null,
        child: ?Index = null,
        next: ?Index = null,
        prev: ?Index = null,
        data: SDF(D),
    };
}

pub fn Tree(comptime D: u8) type {
    return struct {
        const Self = @This();
        items: ArrayList(Node(D)),

        pub const empty = .{
            .items = .empty,
        };

        pub fn init(gpa: Allocator) !Self {
            var items: ArrayList(Node(D)) = .empty;
            try items.append(gpa, .{ .data = .{ .shape = .{ .ellipsoid = .{ .radii = @splat(0) } } } });
            return .{
                .items = items,
            };
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.items.deinit(gpa);
        }
        pub fn appendTo(self: *Self, gpa: Allocator, parent_idx: Index, item: SDF(D)) !void {
            if (parent_idx >= self.items.items.len) return error.InvalidParentIndex;
            const child_idx: Index = @intCast(self.items.items.len);
            try self.items.append(gpa, .{ .data = item });
            const parent = &self.items.items[parent_idx];
            const child = &self.items.items[child_idx];
            child.parent = parent_idx;
            if (parent.child != null) {
                var sibling_idx = parent.child;
                while (sibling_idx) |idx| {
                    const sibling = &self.items.items[idx];
                    if (sibling.next) |next_idx| {
                        sibling_idx = next_idx;
                    } else {
                        sibling.next = child_idx;
                        child.prev = idx;
                        break;
                    }
                }
            } else {
                parent.child = child_idx;
            }
        }

        pub fn append(self: *Self, gpa: Allocator, item: SDF(D)) !void {
            try self.appendTo(gpa, 0, item);
        }

        pub fn getLastSibling(self: *Self, idx: ?Index) ?Index {
            var cur = idx orelse return null;
            if (cur >= self.items.items.len) return null;
            while (self.items.items[cur].next) |next_idx| cur = next_idx;
            return cur;
        }

        fn reparentChildren(self: *Self, from: Index, to: Index) Error!void {
            if (from >= self.items.items.len or from == 0) return error.InvalidIndex;
            if (to >= self.items.items.len) return error.InvalidParentIndex;
            const node = &self.items.items[from];
            var child_idx = node.child;
            while (child_idx) |c| {
                const child = &self.items.items[c];
                child.parent = to;
                child_idx = child.next;
            }
        }

        fn removeChildren(self: *Self, parent_idx: Index) Error!Index {
            var i = parent_idx;
            while (true) {
                const first = self.items.items[i].child orelse break;
                var last = first;
                while (self.items.items[last].next) |nx| last = nx;

                const parent_is_last = i == self.items.items.len - 1;
                try self.remove(last);
                if (parent_is_last) i = last; // swapRemove moved the parent into `last`'s slot
            }
            return i;
        }

        pub fn remove(self: *Self, idx: Index) Error!void {
            if (idx >= self.items.items.len or idx == 0) return error.InvalidIndex;
            var i = idx;
            i = try self.removeChildren(i);
            const node = &self.items.items[i];

            // unlink i from its parent and siblings
            if (node.next) |next_idx| self.items.items[next_idx].prev = node.prev;
            if (node.prev) |prev_idx| self.items.items[prev_idx].next = node.next;
            if (node.parent) |p| {
                if (self.items.items[p].child == i) self.items.items[p].child = node.next;
            }

            const last_idx: Index = @intCast(self.items.items.len - 1);
            if (i != last_idx) {
                const last = &self.items.items[last_idx];
                if (last.prev) |prev_idx| self.items.items[prev_idx].next = i;
                if (last.next) |next_idx| self.items.items[next_idx].prev = i;
                if (last.parent) |p| {
                    if (self.items.items[p].child == last_idx) self.items.items[p].child = i;
                }
                try self.reparentChildren(last_idx, i);
                _ = self.items.swapRemove(i);
            } else {
                _ = self.items.pop();
            }
        }
    };
}

pub const Scene = struct {
    tree_3d: Tree(3),
    tree_2d: Tree(2),

    pub const empty = .{
        .tree_3d = .empty,
        .tree_2d = .empty,
    };
};
