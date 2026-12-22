const std = @import("std");
const sdf = @import("sdf.zig");
const enc = @import("encode.zig");
const tiles = @import("tiles.zig");
const bricks = @import("bricks.zig");

const V3 = @Vector(3, f32);
const BRICK_STRIDE: usize = 1458;
const EMPTY: f32 = 1e9;
const EMPTY_U32: u32 = 0xffffffff;
const MIN_STEP: f32 = 0.035;

fn vsub(a: V3, b: V3) V3 {
    return a - b;
}
fn vdot(a: V3, b: V3) f32 {
    return @reduce(.Add, a * b);
}
fn vlen(a: V3) f32 {
    return @sqrt(vdot(a, a));
}
fn vnorm(a: V3) V3 {
    const l = vlen(a);
    if (l < 1e-8) return .{ 0, 1, 0 };
    return a / @as(V3, @splat(l));
}
fn vabs(a: V3) V3 {
    return @abs(a);
}
fn vmax(a: V3, b: V3) V3 {
    return @max(a, b);
}
fn vmin(a: V3, b: V3) V3 {
    return @min(a, b);
}
fn vsign(a: V3) V3 {
    const sx: f32 = if (a[0] > 0) 1 else if (a[0] < 0) -1 else 0;
    const sy: f32 = if (a[1] > 0) 1 else if (a[1] < 0) -1 else 0;
    const sz: f32 = if (a[2] > 0) 1 else if (a[2] < 0) -1 else 0;
    return .{ sx, sy, sz };
}
fn v3(a: [4]f32) V3 {
    return .{ a[0], a[1], a[2] };
}

fn sdEllipsoid(q: V3, r: V3) f32 {
    const k0 = vlen(q / r);
    const k1 = vlen(q / (r * r));
    return k0 * (k0 - 1.0) / k1;
}

fn sdOrthotope(q: V3, half: V3, round: f32) f32 {
    const d = vabs(q) - half;
    const mx = vmax(d, @as(V3, @splat(0)));
    return vlen(mx) + @min(@max(d[0], @max(d[1], d[2])), 0.0) - round;
}

fn sdOrthoplex(q: V3, r: f32) f32 {
    const s = vabs(q);
    return (s[0] + s[1] + s[2] - r) * 0.57735027;
}

fn sdSimplex(q: V3, r: f32) f32 {
    const s: f32 = 0.57735027;
    return @max(
        @max((q[0] + q[1] + q[2]) * s + r, (q[0] - q[1] - q[2]) * s + r),
        @max((-q[0] + q[1] - q[2]) * s + r, (-q[0] - q[1] + q[2]) * s + r),
    );
}

fn sdCappedCone(q: V3, h: f32, r1: f32, r2: f32) f32 {
    const wx = @sqrt(q[0] * q[0] + q[2] * q[2]);
    const wy = q[1];
    const k1x = r2;
    const k1y = h;
    const k2x = r2 - r1;
    const k2y = 2.0 * h;
    const cax = wx - @min(wx, if (wy < 0.0) r1 else r2);
    const cay = @abs(wy) - h;
    const t = std.math.clamp(((k1x - wx) * k2x + (k1y - wy) * k2y) / (k2x * k2x + k2y * k2y), 0.0, 1.0);
    const cbx = wx - k1x + k2x * t;
    const cby = wy - k1y + k2y * t;
    const s: f32 = if (cbx < 0.0 and cay < 0.0) -1.0 else 1.0;
    return s * @sqrt(@min(cax * cax + cay * cay, cbx * cbx + cby * cby));
}

fn sdCylinder(q: V3, half_axis: V3, ra: f32, rb: f32, round: f32) f32 {
    const h = vlen(half_axis);
    const axis = half_axis / @as(V3, @splat(h));
    const helper: V3 = if (@abs(axis[1]) > 0.99) .{ 1, 0, 0 } else .{ 0, 1, 0 };
    const bx = vnorm(.{
        axis[1] * helper[2] - axis[2] * helper[1],
        axis[2] * helper[0] - axis[0] * helper[2],
        axis[0] * helper[1] - axis[1] * helper[0],
    });
    const by = .{
        axis[1] * bx[2] - axis[2] * bx[1],
        axis[2] * bx[0] - axis[0] * bx[2],
        axis[0] * bx[1] - axis[1] * bx[0],
    };
    const local: V3 = .{ vdot(q, bx), vdot(q, axis), vdot(q, by) };
    return sdCappedCone(local, h, ra, rb) - round;
}

fn sdToroid(q: V3, major: f32, minor: f32) f32 {
    const wx = @sqrt(q[0] * q[0] + q[2] * q[2]) - major;
    const wy = q[1];
    return @sqrt(wx * wx + wy * wy) - minor;
}

const Item = struct {
    d: f32,
    mat: u32,
};

fn evalPrimitive(ins: enc.Instr, p: V3) f32 {
    const q = vsub(p, v3(ins.centroid));
    return switch (ins.kind) {
        .ellipsoid => sdEllipsoid(q, v3(ins.params0)),
        .orthotope => sdOrthotope(q, v3(ins.params0), ins.params0[3]),
        .orthoplex => sdOrthoplex(q, ins.params0[0]),
        .simplex => sdSimplex(q, ins.params0[0]),
        .cylinder => sdCylinder(q, v3(ins.params0), ins.params0[3], ins.params1[0], ins.params1[1]),
        .toroid => sdToroid(q, ins.params0[0], ins.params0[1]),
        else => EMPTY,
    };
}

fn applyOp(k: enc.kind, a: Item, b: Item) Item {
    return switch (k) {
        .op_union => if (a.d <= b.d) a else b,
        .op_intersection => if (a.d >= b.d) a else b,
        .op_difference => blk: {
            const cut = Item{ .d = -b.d, .mat = b.mat };
            if (a.d >= cut.d) break :blk a;
            break :blk cut;
        },
        else => a,
    };
}

fn evalRange(program: []const enc.Instr, p: V3, start: u32, count: u32) Item {
    var stack: [16]Item = undefined;
    var sp: usize = 0;
    const end = @min(@as(usize, start) + count, program.len);
    var i: usize = start;
    while (i < end) : (i += 1) {
        const ins = program[i];
        const k = @intFromEnum(ins.kind);
        if (k < 6) {
            if (sp >= 16) return .{ .d = EMPTY, .mat = 0 };
            stack[sp] = .{ .d = evalPrimitive(ins, p), .mat = ins.material };
            sp += 1;
        } else {
            if (sp < 2) return .{ .d = EMPTY, .mat = 0 };
            const b = stack[sp - 1];
            const a = stack[sp - 2];
            sp -= 1;
            stack[sp - 1] = applyOp(ins.kind, a, b);
        }
    }
    if (sp == 0) return .{ .d = EMPTY, .mat = 0 };
    return stack[0];
}

fn evalScene(program: []const enc.Instr, p: V3) Item {
    if (program.len == 0) return .{ .d = EMPTY, .mat = 0 };
    const hdr = program[0];
    if (hdr.kind != .header or hdr._pad[0] == 0) return .{ .d = EMPTY, .mat = 0 };
    const node_count = hdr._pad[0];
    var best = Item{ .d = EMPTY, .mat = 0 };
    for (program[1 .. 1 + node_count]) |node| {
        if (node.kind != .bvh_leaf) continue;
        const it = evalRange(program, p, node.material, node._pad[0]);
        if (it.d < best.d) best = it;
    }
    return best;
}

const TraceHit = struct {
    hit: bool = false,
    t: f32 = 0,
    p: V3 = .{ 0, 0, 0 },
    n: V3 = .{ 0, 1, 0 },
    mat: u32 = 0,
};

const BrickField = struct {
    gpa: std.mem.Allocator,
    vol_min: V3,
    vol_size: V3,
    dim: V3,
    bdim: [3]u32,
    info: bricks.Info,
    dist: []f32,
    mat: []u32,

    fn deinit(self: *BrickField) void {
        self.gpa.free(self.dist);
        self.gpa.free(self.mat);
    }

    fn cellSlot(cellIdx: u32) u32 {
        const map_s = tiles.region(tiles.BRICK_MAP_STATIC_OFFSET, tiles.BRICK_MAP_CELLS);
        const map_d = tiles.region(tiles.BRICK_MAP_DYNAMIC_OFFSET, tiles.BRICK_MAP_CELLS);
        const slotD = map_d[cellIdx];
        if (slotD != EMPTY_U32) return slotD;
        return map_s[cellIdx];
    }

    fn sample(self: *const BrickField, p: V3) Item {
        const invVox = self.dim / self.vol_size;
        const fp = (p - self.vol_min) * invVox - @as(V3, @splat(0.5));
        var idx0: [3]u32 = undefined;
        var f: [3]f32 = undefined;
        inline for (0..3) |a| {
            const dimf = self.dim[a];
            const i0f = std.math.clamp(@floor(fp[a]), 0.0, dimf - 1.0);
            idx0[a] = @intFromFloat(i0f);
            f[a] = std.math.clamp(fp[a] - i0f, 0.0, 1.0);
        }
        const cell3: [3]u32 = .{ idx0[0] >> 3, idx0[1] >> 3, idx0[2] >> 3 };
        const cellIdx: u32 = (cell3[2] * self.bdim[1] + cell3[1]) * self.bdim[0] + cell3[0];
        const slot = cellSlot(cellIdx);
        if (slot == EMPTY_U32) return .{ .d = EMPTY, .mat = 0 };
        const base = @as(usize, slot) * BRICK_STRIDE;
        var l0: [3]u32 = undefined;
        var l1: [3]u32 = undefined;
        inline for (0..3) |a| {
            l0[a] = idx0[a] - (cell3[a] << 3);
            l1[a] = @min(l0[a] + 1, 8);
        }
        const c000 = self.dist[base + ((@as(usize, l0[2]) * 81 + @as(usize, l0[1]) * 9 + l0[0]) * 2)];
        const c100 = self.dist[base + ((@as(usize, l0[2]) * 81 + @as(usize, l0[1]) * 9 + l1[0]) * 2)];
        const c010 = self.dist[base + ((@as(usize, l0[2]) * 81 + @as(usize, l1[1]) * 9 + l0[0]) * 2)];
        const c110 = self.dist[base + ((@as(usize, l0[2]) * 81 + @as(usize, l1[1]) * 9 + l1[0]) * 2)];
        const c001 = self.dist[base + ((@as(usize, l1[2]) * 81 + @as(usize, l0[1]) * 9 + l0[0]) * 2)];
        const c101 = self.dist[base + ((@as(usize, l1[2]) * 81 + @as(usize, l0[1]) * 9 + l1[0]) * 2)];
        const c011 = self.dist[base + ((@as(usize, l1[2]) * 81 + @as(usize, l1[1]) * 9 + l0[0]) * 2)];
        const c111 = self.dist[base + ((@as(usize, l1[2]) * 81 + @as(usize, l1[1]) * 9 + l1[0]) * 2)];
        const d00 = c000 + (c100 - c000) * f[0];
        const d10 = c010 + (c110 - c010) * f[0];
        const d01 = c001 + (c101 - c001) * f[0];
        const d11 = c011 + (c111 - c011) * f[0];
        const d0 = d00 + (d10 - d00) * f[1];
        const d1 = d01 + (d11 - d01) * f[1];
        const d = d0 + (d1 - d0) * f[2];
        // Material at nearest node.
        var li: [3]u32 = undefined;
        inline for (0..3) |a| {
            const c = std.math.clamp(@round(fp[a] - @as(f32, @floatFromInt(cell3[a] << 3))), 0.0, 8.0);
            li[a] = @intFromFloat(c);
        }
        const m = self.mat[base + ((@as(usize, li[2]) * 81 + @as(usize, li[1]) * 9 + li[0]) * 2) + 1];
        return .{ .d = d, .mat = m };
    }
};

fn bakeField(
    gpa: std.mem.Allocator,
    program: []const enc.Instr,
    vol: enc.Volume,
    info: bricks.Info,
) !BrickField {
    const slots = info.static_count + info.dynamic_count;
    const dist = try gpa.alloc(f32, @as(usize, slots) * BRICK_STRIDE);
    errdefer gpa.free(dist);
    const mat = try gpa.alloc(u32, @as(usize, slots) * BRICK_STRIDE);
    errdefer gpa.free(mat);
    const bd = info.bdim;
    const list_s = tiles.region(tiles.BRICK_LIST_STATIC_OFFSET, tiles.MAX_BRICKS);
    const list_d = tiles.region(tiles.BRICK_LIST_DYNAMIC_OFFSET, tiles.MAX_BRICKS);
    const starts = tiles.region(tiles.BRICK_DYN_START_OFFSET, tiles.MAX_BRICKS);
    const counts = tiles.region(tiles.BRICK_DYN_COUNT_OFFSET, tiles.MAX_BRICKS);
    const pool = tiles.region(tiles.BRICK_CAND_POOL_OFFSET, tiles.BRICK_CAND_POOL_WORDS);
    const dim = V3{ @floatFromInt(vol.dim[0]), @floatFromInt(vol.dim[1]), @floatFromInt(vol.dim[2]) };
    const v_min = V3{ vol.min[0], vol.min[1], vol.min[2] };
    const vsize = V3{ vol.size[0], vol.size[1], vol.size[2] };

    var slot: u32 = 0;
    while (slot < slots) : (slot += 1) {
        const use_static = slot < info.static_count;
        const cell: u32 = if (use_static) list_s[slot] else list_d[slot - info.static_count];
        const cx = cell % bd[0];
        const cy = (cell / bd[0]) % bd[1];
        const cz = cell / (bd[0] * bd[1]);
        const base = @as(usize, slot) * BRICK_STRIDE;
        var lz: u32 = 0;
        while (lz < 9) : (lz += 1) {
            var ly: u32 = 0;
            while (ly < 9) : (ly += 1) {
                var lx: u32 = 0;
                while (lx < 9) : (lx += 1) {
                    const di: V3 = .{
                        @floatFromInt(@min(cx * 8 + lx, vol.dim[0] - 1)),
                        @floatFromInt(@min(cy * 8 + ly, vol.dim[1] - 1)),
                        @floatFromInt(@min(cz * 8 + lz, vol.dim[2] - 1)),
                    };
                    const pos = v_min + (di + @as(V3, @splat(0.5))) / dim * vsize;
                    var item = Item{ .d = EMPTY, .mat = 0 };
                    if (use_static) {
                        item = evalRange(program, pos, info.static_start, info.static_len);
                    } else {
                        const idx = slot - info.static_count;
                        const cnt = counts[idx];
                        const st = starts[idx];
                        if (cnt != EMPTY_U32) {
                            var ci: u32 = 0;
                            while (ci < cnt) : (ci += 1) {
                                const leaf_ni = pool[st + ci];
                                const node = program[1 + leaf_ni];
                                const li = evalRange(program, pos, node.material, node._pad[0]);
                                if (li.d < item.d) item = li;
                            }
                        }
                    }
                    const o = base + (@as(usize, lz) * 81 + @as(usize, ly) * 9 + lx) * 2;
                    dist[o] = item.d;
                    mat[o + 1] = item.mat;
                    mat[o] = item.mat;
                }
            }
        }
    }
    return .{
        .gpa = gpa,
        .vol_min = v_min,
        .vol_size = vsize,
        .dim = dim,
        .bdim = bd,
        .info = info,
        .dist = dist,
        .mat = mat,
    };
}

fn traceBrick(field: *const BrickField, ro: V3, dir: V3, t0: f32, t1: f32, hit_eps: f32, skip_mat: u32) TraceHit {
    const mn = field.vol_min;
    const mx = mn + field.vol_size;
    const inv = @select(f32, @abs(dir) < @as(V3, @splat(1e-6)), @as(V3, @splat(1e30)), @as(V3, @splat(1)) / dir);
    const ta = (mn - ro) * inv;
    const tb = (mx - ro) * inv;
    const tmin = @min(ta, tb);
    const tmax = @max(ta, tb);
    const t_enter = @max(@max(tmin[0], tmin[1]), tmin[2]);
    const t_exit = @min(@min(tmax[0], tmax[1]), tmax[2]);
    var t = @max(@max(t_enter, t0), 0.0);
    const t_end = @min(t_exit, t1);
    if (t_end <= t) return .{};
    var steps: u32 = 0;
    const invVox = field.dim / field.vol_size;
    const dimf = field.dim;
    const vox = field.vol_size / field.dim;
    const lpos = dir > @as(V3, @splat(0));
    const lmask = @abs(dir) >= @as(V3, @splat(1e-6));
    while (steps < 500 and t < t_end) : (steps += 1) {
        const p = ro + dir * @as(V3, @splat(t));
        const fp = (p - mn) * invVox - @as(V3, @splat(0.5));
        var i0f: V3 = undefined;
        inline for (0..3) |a| {
            i0f[a] = std.math.clamp(@floor(fp[a]), 0.0, dimf[a] - 1.0);
        }
        const idx0: [3]u32 = .{ @intFromFloat(i0f[0]), @intFromFloat(i0f[1]), @intFromFloat(i0f[2]) };
        const c3: [3]u32 = .{ idx0[0] >> 3, idx0[1] >> 3, idx0[2] >> 3 };
        const cellIdx: u32 = (c3[2] * field.bdim[1] + c3[1]) * field.bdim[0] + c3[0];
        if (BrickField.cellSlot(cellIdx) == EMPTY_U32) {
            const basef: V3 = .{
                @floatFromInt(c3[0] << 3),
                @floatFromInt(c3[1] << 3),
                @floatFromInt(c3[2] << 3),
            };
            const cmin = mn + (basef + @as(V3, @splat(0.5))) * vox;
            const cmax = vmin(mn + (basef + @as(V3, @splat(8.5))) * vox, mx);
            const tgt = @select(f32, lpos, cmax, cmin);
            const tfar = @select(f32, lmask, (tgt - p) * inv, @as(V3, @splat(1e30)));
            const texit = @min(tfar[0], @min(tfar[1], tfar[2]));
            t += @max(texit, 0.0) + 0.002;
            continue;
        }
        const it = field.sample(p);
        if (it.d <= hit_eps) {
            if (it.mat == skip_mat) {
                t += @abs(it.d) + 0.02;
                continue;
            }
            const e: f32 = 0.02;
            const px = field.sample(p + V3{ e, 0, 0 }).d - field.sample(p - V3{ e, 0, 0 }).d;
            const py = field.sample(p + V3{ 0, e, 0 }).d - field.sample(p - V3{ 0, e, 0 }).d;
            const pz = field.sample(p + V3{ 0, 0, e }).d - field.sample(p - V3{ 0, 0, e }).d;
            var n = vnorm(.{ px, py, pz });
            if (vdot(n, dir) > 0) n = -n;
            return .{ .hit = true, .t = t, .p = p, .n = n, .mat = it.mat };
        }
        t += @max(it.d, MIN_STEP);
    }
    return .{};
}

fn traceAnalytic(program: []const enc.Instr, ro: V3, dir: V3, t_min: f32, t_max: f32) TraceHit {
    var t = t_min;
    var steps: u32 = 0;
    while (steps < 600 and t < t_max) : (steps += 1) {
        const p = ro + dir * @as(V3, @splat(t));
        const it = evalScene(program, p);
        if (@abs(it.d) < 0.0008 * @max(1.0, t)) {
            const e: f32 = 0.002;
            const g: V3 = .{
                evalScene(program, p + V3{ e, 0, 0 }).d - evalScene(program, p - V3{ e, 0, 0 }).d,
                evalScene(program, p + V3{ 0, e, 0 }).d - evalScene(program, p - V3{ 0, e, 0 }).d,
                evalScene(program, p + V3{ 0, 0, e }).d - evalScene(program, p - V3{ 0, 0, e }).d,
            };
            var n = vnorm(g);
            if (vdot(n, dir) > 0) n = -n;
            return .{ .hit = true, .t = t, .p = p, .n = n, .mat = it.mat };
        }
        t += @max(@abs(it.d), 0.002);
    }
    return .{};
}

const ConeResult = struct {
    vis: f32,
    mat: u32,
};

fn coneTrace(use_analytic: bool, program: []const enc.Instr, field: ?*const BrickField, ro: V3, l: V3, max_t: f32, sharpness: f32) ConeResult {
    var t: f32 = 0.03;
    var vis: f32 = 1.0;
    var best_mat: u32 = 0;
    var i: u32 = 0;
    while (i < 24 and t < max_t) : (i += 1) {
        const p = ro + l * @as(V3, @splat(t));
        const it = if (use_analytic) evalScene(program, p) else field.?.sample(p);
        const ratio = sharpness * it.d / @max(t, 1e-4);
        if (ratio < vis) {
            vis = ratio;
            best_mat = it.mat;
        }
        if (vis <= 0) break;
        const step = @max(it.d, 0.02 + 0.05 * t);
        t += step;
    }
    return .{ .vis = std.math.clamp(vis, 0.0, 1.0), .mat = best_mat };
}

fn buildScene(gpa: std.mem.Allocator) !sdf.Tree(3) {
    var t = try sdf.Tree(3).init(gpa);
    errdefer t.deinit(gpa);
    // Floor, top at y=0 (material 20 matte room).
    try t.append(gpa, .{
        .material = 20,
        .centroid = .{ 0.0, -1.0, 0.0 },
        .shape = .{ .orthotope = .{ .half = .{ 5.0, 1.0, 5.0 } } },
    });
    // Glossy ceramic cube (material 15), bottom 0.22 above floor.
    try t.append(gpa, .{
        .material = 15,
        .centroid = .{ 1.0, 0.72, 0.0 },
        .shape = .{ .orthotope = .{ .half = .{ 0.5, 0.5, 0.5 }, .round = 0.12 } },
    });
    // Purple translucent torus (material 5), bottom 0.08 above floor.
    try t.append(gpa, .{
        .material = 5,
        .centroid = .{ -1.0, 0.32, 0.0 },
        .shape = .{ .toroid = .{ .major_radius = 0.58, .minor_radius = 0.24 } },
    });
    // Vanity-style point light above/in front (for contact shadow probes).
    try t.append(gpa, .{
        .material = 6,
        .centroid = .{ 0.0, 5.0, -3.0 },
        .shape = .{ .light_point = .{ .intensity = 42.0, .range = 14.0, .radius = 0.2 } },
    });
    return t;
}

const Stats = struct {
    hits: u32 = 0,
    pos_err_sum: f32 = 0,
    pos_err_max: f32 = 0,
    n_err_sum: f32 = 0,
    n_err_max: f32 = 0,
    mat_bad: u32 = 0,
    miss_bad: u32 = 0,
    verbose: u32 = 99,

    fn add(self: *Stats, ref: TraceHit, got: TraceHit) void {
        if (ref.hit != got.hit) {
            self.miss_bad += 1;
            return;
        }
        if (!ref.hit) return;
        self.hits += 1;
        const pe = vlen(ref.p - got.p);
        self.pos_err_sum += pe;
        self.pos_err_max = @max(self.pos_err_max, pe);
        const nd = std.math.clamp(vdot(ref.n, got.n), -1.0, 1.0);
        const ang = std.math.acos(nd) * 180.0 / std.math.pi;
        self.n_err_sum += ang;
        self.n_err_max = @max(self.n_err_max, ang);
        if (ang > 20.0 and self.verbose > 0) {
            self.verbose -= 1;
        }
        if (ref.mat != got.mat) self.mat_bad += 1;
    }

    fn meanPos(self: Stats) f32 {
        return if (self.hits == 0) 0 else self.pos_err_sum / @as(f32, @floatFromInt(self.hits));
    }
    fn meanAng(self: Stats) f32 {
        return if (self.hits == 0) 0 else self.n_err_sum / @as(f32, @floatFromInt(self.hits));
    }
};

test "reflection brick field contact and hit accuracy output" {
    const gpa = std.testing.allocator;
    var t = try buildScene(gpa);
    defer t.deinit(gpa);
    const program = try enc.encode(3, gpa, &t);
    defer gpa.free(program);
    const bounds = enc.sceneBounds(program).?;

    // Camera-ish rays that see the cube, torus and floor (the mirror view at
    // 720x480 has similar angular coverage).
    const cam: V3 = .{ 1.5, 2.4, -5.0 };
    const target: V3 = .{ 0.0, 0.6, 0.0 };
    const fwd = vnorm(target - cam);
    const right = vnorm(.{ fwd[2], 0.0, -fwd[0] });
    const up: V3 = .{
        right[1] * fwd[2] - right[2] * fwd[1],
        right[2] * fwd[0] - right[0] * fwd[2],
        right[0] * fwd[1] - right[1] * fwd[0],
    };
    const fov: f32 = 1.0;
    const th = @tan(fov * 0.5);

    for ([_]f32{ 0.20, 0.10 }) |voxel| {
        const vol = enc.volumeFor(bounds, 0.5, voxel, 224);
        _ = bricks.build(program, vol.min, vol.size, vol.dim);
        _ = bricks.takeStaticDirty();
        const info = bricks.build(program, vol.min, vol.size, vol.dim);
        var field = try bakeField(gpa, program, vol, info);
        defer field.deinit();

        // Contact midpoints: exact SDF vs brick field trilinear value.
        const cube_mid: V3 = .{ 1.0, 0.05, 0.0 };
        const torus_mid: V3 = .{ -1.0, 0.04, 0.0 };
        const cube_exact = evalScene(program, cube_mid);
        const cube_brick = field.sample(cube_mid);
        const torus_exact = evalScene(program, torus_mid);
        const torus_brick = field.sample(torus_mid);

        var stats = Stats{};
        const rays_x: u32 = 80;
        const rays_y: u32 = 60;
        var iy: u32 = 0;
        while (iy < rays_y) : (iy += 1) {
            var ix: u32 = 0;
            while (ix < rays_x) : (ix += 1) {
                const fx = (@as(f32, @floatFromInt(ix)) + 0.5) / @as(f32, @floatFromInt(rays_x)) * 2.0 - 1.0;
                const fy = (@as(f32, @floatFromInt(iy)) + 0.5) / @as(f32, @floatFromInt(rays_y)) * 2.0 - 1.0;
                const dir = vnorm(fwd + right * @as(V3, @splat(fx * th)) + up * @as(V3, @splat(fy * th)));
                const ref = traceAnalytic(program, cam, dir, 0.05, 20.0);
                const got = traceBrick(&field, cam, dir, 0.05, 20.0, 0.035, EMPTY_U32);
                stats.add(ref, got);
            }
        }
        std.debug.print(
            "REFLECT voxel={d:.2} dim={d}x{d}x{d} bricks={d}+{d} contact: cube(mid exact={d:.3} brick={d:.3}) torus(mid exact={d:.3} brick={d:.3}) hits={d} pos_err mean={d:.4} max={d:.4} normal_err_deg mean={d:.2} max={d:.2} mat_bad={d} miss_bad={d}\n",
            .{
                voxel,             vol.dim[0],           vol.dim[1],         vol.dim[2],
                info.static_count, info.dynamic_count,   cube_exact.d,       cube_brick.d,
                torus_exact.d,     torus_brick.d,        stats.hits,         stats.meanPos(),
                stats.pos_err_max, stats.meanAng(),      stats.n_err_max,    stats.mat_bad,
                stats.miss_bad,
            },
        );
        // The raw brick field keeps both contact gaps positive at 0.10 m voxels;
        // coarse hits stay within the brick epsilon plus trilinear error.
        if (voxel <= 0.10) {
            try std.testing.expect(cube_brick.d > 0.0);
            try std.testing.expect(torus_brick.d > 0.0);
            try std.testing.expect(stats.meanPos() < 0.08);
            try std.testing.expect(stats.meanAng() < 5.0);
            try std.testing.expect(stats.mat_bad < stats.hits / 50);
            try std.testing.expect(stats.miss_bad < stats.hits / 50);
        }
    }
}

test "reflection cone shadow contact error output" {
    const gpa = std.testing.allocator;
    var t = try buildScene(gpa);
    defer t.deinit(gpa);
    const program = try enc.encode(3, gpa, &t);
    defer gpa.free(program);
    const light = program[program.len - 1];
    const lpos = v3(light.centroid);
    const light_radius = light.params0[3];

    // Probe points on the cube lower bevel / face near the floor, torus lower
    // surface, and floor near each contact. Normals are analytic.
    const probes = [_]V3{
        .{ 1.0, 0.16, -0.62 },  // cube front face just above the floor gap
        .{ 0.38, 0.16, 0.0 },   // cube side low
        .{ 1.0, 0.11, -0.55 },  // cube lower rounded bevel
        .{ -1.0, 0.16, -0.22 }, // torus lower front
        .{ -1.55, 0.16, 0.0 },  // torus outer low
        .{ 1.2, 0.0, 0.9 },     // floor in the cube shadow (light at z=-3)
        .{ -1.1, 0.0, 0.8 },    // floor in the torus shadow
        .{ 0.9, 0.0, -0.75 },   // floor at the cube front contact
    };

    for ([_]f32{ 0.20, 0.10 }) |voxel| {
        const vol = enc.volumeFor(enc.sceneBounds(program).?, 0.5, voxel, 224);
        _ = bricks.build(program, vol.min, vol.size, vol.dim);
        _ = bricks.takeStaticDirty();
        const info = bricks.build(program, vol.min, vol.size, vol.dim);
        var field = try bakeField(gpa, program, vol, info);
        defer field.deinit();

        for ([_]f32{ 0.02, 0.08 }) |offset| {
            var vis_err_sum: f32 = 0;
            var vis_err_max: f32 = 0;
            var bad: u32 = 0;
            var tested: u32 = 0;
            for (probes) |pp| {
                // Snap the probe onto the exact surface along its gradient.
                var p = pp;
                var k: u32 = 0;
                while (k < 8) : (k += 1) {
                    const it = evalScene(program, p);
                    if (it.d < 0.001) break;
                    const e: f32 = 0.002;
                    const g: V3 = .{
                        evalScene(program, p + V3{ e, 0, 0 }).d - evalScene(program, p - V3{ e, 0, 0 }).d,
                        evalScene(program, p + V3{ 0, e, 0 }).d - evalScene(program, p - V3{ 0, e, 0 }).d,
                        evalScene(program, p + V3{ 0, 0, e }).d - evalScene(program, p - V3{ 0, 0, e }).d,
                    };
                    const gn = vnorm(g);
                    p = p - gn * @as(V3, @splat(it.d));
                }
                const e: f32 = 0.002;
                const g: V3 = .{
                    evalScene(program, p + V3{ e, 0, 0 }).d - evalScene(program, p - V3{ e, 0, 0 }).d,
                    evalScene(program, p + V3{ 0, e, 0 }).d - evalScene(program, p - V3{ 0, e, 0 }).d,
                    evalScene(program, p + V3{ 0, 0, e }).d - evalScene(program, p - V3{ 0, 0, e }).d,
                };
                const n = vnorm(g);
                const ndl = vdot(n, vnorm(lpos - p));
                if (ndl <= 0.05) continue;
                const to = lpos - p;
                const dist = vlen(to);
                const l = to / @as(V3, @splat(dist));
                const sharp = std.math.clamp(dist / light_radius, 0.25, 128.0);
                const ro = p + n * @as(V3, @splat(offset));
                const ref = coneTrace(true, program, null, ro, l, dist, sharp);
                const got = coneTrace(false, program, &field, ro, l, dist, sharp);
                tested += 1;
                const er = @abs(ref.vis - got.vis);
                vis_err_sum += er;
                if (er > vis_err_max) {
                    vis_err_max = er;
                }
                if (er > 0.25) bad += 1;
            }
            std.debug.print(
                "REFLECT shadow voxel={d:.2} offset={d:.2} lit_probes={d}/{d} vis_brick_vs_analytic: mean_err={d:.3} max_err={d:.3} bad(>0.25)={d}\n",
                .{ voxel, offset, tested, probes.len, vis_err_sum / @as(f32, @floatFromInt(@max(tested, 1))), vis_err_max, bad },
            );
            if (voxel <= 0.10 and offset > 0.05) {
                try std.testing.expect(tested > 0);
                try std.testing.expect(vis_err_max < 0.1);
            }
        }
    }
}

test "reflection alpha thin-shell compositing output" {
    const gpa = std.testing.allocator;
    var t = try buildScene(gpa);
    defer t.deinit(gpa);
    const program = try enc.encode(3, gpa, &t);
    defer gpa.free(program);
    const vol = enc.volumeFor(enc.sceneBounds(program).?, 0.5, 0.10, 224);
    _ = bricks.build(program, vol.min, vol.size, vol.dim);
    _ = bricks.takeStaticDirty();
    const info = bricks.build(program, vol.min, vol.size, vol.dim);
    var field = try bakeField(gpa, program, vol, info);
    defer field.deinit();

    const alpha = struct {
        fn of(m: u32) f32 {
            return switch (m) {
                5 => 0.45, // translucent torus
                20 => 1.0, // matte floor
                15 => 1.0, // opaque ceramic cube
                else => 1.0,
            };
        }
        fn rad(m: u32) f32 {
            return 0.1 + 0.1 * @as(f32, @floatFromInt(m));
        }
    };

    const cam: V3 = .{ -0.6, 1.6, -3.2 };
    const target: V3 = .{ -1.0, 0.3, 0.0 };
    const fwd = vnorm(target - cam);
    const right = vnorm(.{ fwd[2], 0.0, -fwd[0] });
    const up: V3 = .{
        right[1] * fwd[2] - right[2] * fwd[1],
        right[2] * fwd[0] - right[0] * fwd[2],
        right[0] * fwd[1] - right[1] * fwd[0],
    };
    const th = @tan(0.35);
    var torus_rays: u32 = 0;
    var single_shell: u32 = 0;
    var comp_err_sum: f32 = 0;
    var comp_err_max: f32 = 0;
    var iy: u32 = 0;
    while (iy < 40) : (iy += 1) {
        var ix: u32 = 0;
        while (ix < 40) : (ix += 1) {
            const fx = (@as(f32, @floatFromInt(ix)) + 0.5) / 40.0 * 2.0 - 1.0;
            const fy = (@as(f32, @floatFromInt(iy)) + 0.5) / 40.0 * 2.0 - 1.0;
            const dir = vnorm(fwd + right * @as(V3, @splat(fx * th)) + up * @as(V3, @splat(fy * th)));
            const ref = traceAnalytic(program, cam, dir, 0.05, 20.0);
            if (!ref.hit or ref.mat != 5) continue;
            torus_rays += 1;

            // Brick reflection trace with alpha continuation, same scheme as
            // refl.wgsl: each layer weighted trans * alpha, pass the previous
            // material's interior with the SDF depth.
            var t0: f32 = 0.05;
            var trans: f32 = 1.0;
            var comp: f32 = 0.0;
            var layers: u32 = 0;
            var mats: [4]u32 = .{ 0, 0, 0, 0 };
            var skip: u32 = EMPTY_U32;
            var hit_count: u32 = 0;
            while (layers < 6 and trans > 0.01) : (layers += 1) {
                const h = traceBrick(&field, cam, dir, t0, 20.0, 0.035, skip);
                if (!h.hit) {
                    comp += trans * 0.05;
                    break;
                }
                if (h.mat == 5 or hit_count == 0) {
                    // first layered surface (front torus or floor behind)
                }
                const op = alpha.of(h.mat);
                comp += trans * op * alpha.rad(h.mat);
                if (hit_count < mats.len) mats[hit_count] = h.mat;
                hit_count += 1;
                trans *= 1.0 - op;
                t0 = h.t + 0.005;
                skip = h.mat;
            }
            const first_mat = mats[0];
            const expected_err = @abs(first_mat - 5);
            _ = expected_err;
            // Reference: front torus shell (0.45) then floor behind (0.55).
            if (first_mat == 5) {
                single_shell += 1;
                if (hit_count >= 2 and mats[1] == 20) {
                    const expect = 0.45 * alpha.rad(5) + 0.55 * alpha.rad(20);
                    const er = @abs(comp - expect);
                    comp_err_sum += er;
                    comp_err_max = @max(comp_err_max, er);
                }
            }
        }
    }
    std.debug.print(
        "REFLECT alpha torus_rays={d} first_layer_torus={d} layers_composited(1=torus+floor)={d} comp_err_vs_expected mean={d:.4} max={d:.4}\n",
        .{
            torus_rays,
            single_shell,
            single_shell,
            comp_err_sum / @as(f32, @floatFromInt(@max(single_shell, 1))),
            comp_err_max,
        },
    );
    try std.testing.expect(torus_rays > 50);
    try std.testing.expect(single_shell == torus_rays);
    try std.testing.expect(comp_err_max < 0.01);
}
