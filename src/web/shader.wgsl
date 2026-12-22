
const PI: f32 = 3.14159265;
const TAU: f32 = 6.2831853;

struct Camera {
    res: vec2f,
    time: f32,
    fov: f32,
    pos: vec4f,
    tar: vec4f,
    vol_min: vec4f,
    vol_size: vec4f,
    vol_dim: vec4u,
    shadow_dim: vec4u,
    brick_dim: vec4u,
    brick_extra: vec4u,
};

@group(0) @binding(0) var<uniform> camera: Camera;

struct Instr {
    centroid: vec4f,
    rotation: vec4f,
    params0: vec4f,
    params1: vec4f,
    kind: u32,
    material: u32,
    _pad: vec2u,
};

@group(0) @binding(1) var<storage, read> program: array<Instr>;

struct Material {
    albedo: vec4f,
    params: vec4f,   // metallic, roughness, specular, ior
    emission: vec4f, // rgb, strength
};

@group(0) @binding(2) var<storage, read> materials: array<Material>;

// Sparse shadow-brick atlas (Brixelizer): each allocated brick stores a 9^3
// shared-corner sample grid as [distance bits, material].
@group(0) @binding(3) var<storage, read_write> volume: array<u32>;

// Per-screen-tile group ids, EMPTY_ID padded; group table at offset 0 stores
// [min xyz, max xyz, instr_start, instr_count] per group (embedded proxy bounds).
@group(0) @binding(4) var<storage, read> tile_lists: array<u32>;

// Full-res primary G-buffer (Claybook/UE deferred path): per pixel up to
// MAX_HITS records, two vec4 per hit: (pos.xyz, weight), (normal.xyz, mat).
@group(0) @binding(5) var<storage, read_write> gbuf: array<vec4f>;
@group(0) @binding(6) var<storage, read_write> hitCount: array<u32>;

// Half-res shadow G-buffer and cone-trace result. halfHit stores
// (depth, normal.xyz) per half-res pixel/hit layer; shadowBuf stores tinted
// visibility (RGB) per half-res pixel/hit layer/light.
@group(0) @binding(7) var<storage, read_write> halfHit: array<vec4f>;
@group(0) @binding(8) var<storage, read_write> shadowBuf: array<vec4f>;

const EMPTY: f32 = 1e9;
const MAX_HITS: u32 = 6u;
const MAX_STEPS: u32 = 256u;
const SHADOW_HITS: u32 = 4u;
const SHADOW_STEPS_FIRST: u32 = 24u;
const SHADOW_STEPS_LATER: u32 = 12u;
const SHADOW_SHARPNESS_MIN: f32 = 0.25;
const SHADOW_SHARPNESS_MAX: f32 = 128.0;
const MIN_LIGHT_WEIGHT: f32 = 0.01;
const LINEAR_MAX_LEAVES: u32 = 100u;
const TILE_SIZE: u32 = 8u;
const TILE_CAP: u32 = 48u;
const EMPTY_ID: u32 = 0xffffffffu;
const GROUP_STRIDE: u32 = 8u;
const TILE_OFFSET_WORDS: u32 = 16384u;
const TILE_OVERFLOW: u32 = 311296u;
const HEADER: u32 = 0u;
const K_HEADER: u32 = 11u;
const K_INTERNAL: u32 = 12u;
const K_LEAF: u32 = 13u;

struct VertexOut {
    @builtin(position) pos: vec4f,
}

@vertex
fn vertexMain(@builtin(vertex_index) i: u32) -> VertexOut {
    // One triangle that covers the whole screen. No vertex buffer.
    var corners = array<vec2f, 3>(
        vec2f(-1.0, -1.0),
        vec2f( 3.0, -1.0),
        vec2f(-1.0,  3.0),
    );
    var out: VertexOut;
    out.pos = vec4f(corners[i], 0.0, 1.0);
    return out;
}


fn sdEllipsoid(q: vec3f, r: vec3f) -> f32 {
    let k0 = length(q / r);
    let k1 = length(q / (r * r));
    return k0 * (k0 - 1.0) / k1;
}

fn sdOrthotope(q: vec3f, half: vec3f, round: f32) -> f32 {
    let d = abs(q) - half;
    return length(max(d, vec3f(0.0))) + min(max(d.x, max(d.y, d.z)), 0.0) - round;
}

fn sdOrthoplex(q: vec3f, r: f32) -> f32 {
    let s = abs(q);
    return (s.x + s.y + s.z - r) * 0.57735027;
}

fn sdSimplex(q: vec3f, r: f32) -> f32 {
    let s = 0.57735027;
    return max(
        max(( q.x + q.y + q.z) * s + r, ( q.x - q.y - q.z) * s + r),
        max((-q.x + q.y - q.z) * s + r, (-q.x - q.y + q.z) * s + r),
    );
}

fn sdCappedCone(q: vec3f, h: f32, r1: f32, r2: f32) -> f32 {
    let w  = vec2f(length(q.xz), q.y);
    let k1 = vec2f(r2, h);
    let k2 = vec2f(r2 - r1, 2.0 * h);
    let ca = vec2f(w.x - min(w.x, select(r2, r1, w.y < 0.0)), abs(w.y) - h);
    let cb = w - k1 + k2 * clamp(dot(k1 - w, k2) / dot(k2, k2), 0.0, 1.0);
    let s  = select(1.0, -1.0, cb.x < 0.0 && ca.y < 0.0);
    return s * sqrt(min(dot(ca, ca), dot(cb, cb)));
}

fn sdCylinder(q: vec3f, half_axis: vec3f, ra: f32, rb: f32, round: f32) -> f32 {
    let h = length(half_axis);
    let axis = half_axis / h;
    let helper = select(vec3f(0.0, 1.0, 0.0), vec3f(1.0, 0.0, 0.0), abs(axis.y) > 0.99);
    let bx = normalize(cross(axis, helper));
    let by = cross(axis, bx);
    let local = vec3f(dot(q, bx), dot(q, axis), dot(q, by));
    return sdCappedCone(local, h, ra, rb) - round;
}

fn sdToroid(q: vec3f, major: f32, minor: f32) -> f32 {
    let w = vec2f(length(q.xz) - major, q.y);
    return length(w) - minor;
}

fn evalPrimitive(p: vec3f, ins: Instr) -> f32 {
    let q = p - ins.centroid.xyz;
    switch ins.kind {
        case 0u: { return sdEllipsoid(q, ins.params0.xyz); }
        case 1u: { return sdOrthotope(q, ins.params0.xyz, ins.params0.w); }
        case 2u: { return sdOrthoplex(q, ins.params0.x); }
        case 3u: { return sdSimplex(q, ins.params0.x); }
        case 4u: { return sdCylinder(q, ins.params0.xyz, ins.params0.w, ins.params1.x, ins.params1.y); }
        case 5u: { return sdToroid(q, ins.params0.x, ins.params0.y); }
        default: { return EMPTY; }
    }
}

struct Item {
    d: f32,
    mat: u32,
};

fn applyOp(k: u32, a: Item, b: Item) -> Item {
    switch k {
        case 6u: { if (a.d <= b.d) { return a; } return b; }
        case 7u: { if (a.d >= b.d) { return a; } return b; }
        case 8u: {
            let cut = Item(-b.d, b.mat);
            if (a.d >= cut.d) { return a; }
            return cut;
        }
        default: { return a; }
    }
}

fn evalRange(p: vec3f, start: u32, count: u32) -> Item {
    var stack: array<Item, 16>;
    var sp: u32 = 0u;
    let end = min(start + count, arrayLength(&program));

    for (var i = start; i < end; i++) {
        let ins = program[i];
        if (ins.kind < 6u) {
            if (sp >= 16u) { return Item(EMPTY, 0u); }
            stack[sp] = Item(evalPrimitive(p, ins), ins.material);
            sp += 1u;
        } else {
            if (sp < 2u) { return Item(EMPTY, 0u); }
            let b = stack[sp - 1u];
            let a = stack[sp - 2u];
            sp -= 1u;
            stack[sp - 1u] = applyOp(ins.kind, a, b);
        }
    }

    if (sp == 0u) { return Item(EMPTY, 0u); }
    return stack[0];
}

fn boxDistSq(p: vec3f, mn: vec3f, mx: vec3f) -> f32 {
    let q = max(max(mn - p, p - mx), vec3f(0.0));
    return dot(q, q);
}

fn mapLinear(p: vec3f, node_count: u32, light_start: u32) -> Item {
    let count = arrayLength(&program);
    var stack: array<Item, 104>;
    var sp: u32 = 0u;
    let end = min(light_start, count);
    for (var i = 1u + node_count; i < end; i++) {
        let ins = program[i];
        if (ins.kind < 6u) {
            if (sp >= 104u) { return Item(EMPTY, 0u); }
            stack[sp] = Item(evalPrimitive(p, ins), ins.material);
            sp += 1u;
        } else {
            if (sp < 2u) { return Item(EMPTY, 0u); }
            let b = stack[sp - 1u];
            let a = stack[sp - 2u];
            sp -= 1u;
            stack[sp - 1u] = applyOp(ins.kind, a, b);
        }
    }
    var best = Item(EMPTY, 0u);
    for (var j = 0u; j < sp; j++) {
        if (stack[j].d < best.d) { best = stack[j]; }
    }
    return best;
}

fn evalScene(p: vec3f) -> Item {
    let count = arrayLength(&program);
    if (count == 0u) { return Item(EMPTY, 0u); }
    let hdr = program[HEADER];
    if (hdr.kind != K_HEADER || hdr._pad.x == 0u) { return Item(EMPTY, 0u); }
    if ((hdr._pad.x + 1u) / 2u <= LINEAR_MAX_LEAVES) {
        return mapLinear(p, hdr._pad.x, hdr._pad.y);
    }

    var best = Item(EMPTY, 0u);
    var stack: array<u32, 16>;
    var sp: u32 = 1u;
    stack[0] = hdr.material;

    while (sp > 0u) {
        sp -= 1u;
        let ni = stack[sp];
        if (1u + ni >= count) { continue; }
        let node = program[1u + ni];
        if (best.d > 0.0 && boxDistSq(p, node.centroid.xyz, node.params0.xyz) >= best.d * best.d) { continue; }

        if (node.kind == K_LEAF) {
            let item = evalRange(p, node.material, node._pad.x);
            if (item.d < best.d) { best = item; }
        } else if (node.kind == K_INTERNAL) {
            let l = node.material;
            let r = node._pad.x;
            let ln = program[1u + l];
            let rn = program[1u + r];
            let dl = boxDistSq(p, ln.centroid.xyz, ln.params0.xyz);
            let dr = boxDistSq(p, rn.centroid.xyz, rn.params0.xyz);
            if (sp + 2u > 16u) { continue; }
            let bd = best.d * best.d;
            if (dl <= dr) {
                if (best.d <= 0.0 || dr < bd) { stack[sp] = r; sp += 1u; }
                if (best.d <= 0.0 || dl < bd) { stack[sp] = l; sp += 1u; }
            } else {
                if (best.d <= 0.0 || dl < bd) { stack[sp] = l; sp += 1u; }
                if (best.d <= 0.0 || dr < bd) { stack[sp] = r; sp += 1u; }
            }
        }
    }
    return best;
}

// Sparse shadow-field bricks (Brixelizer): 8^3 dense cells with a shared 9^3
// corner grid stored in the atlas, only for cells overlapping geometry. The
// tile_lists buffer carries the static/dynamic brick maps and bake lists after
// the tile data; the volume buffer is the brick atlas.
const BRICK_MAP_STATIC: u32 = 317440u;
const BRICK_MAP_DYNAMIC: u32 = 350208u;
const BRICK_LIST_STATIC: u32 = 382976u;
const BRICK_LIST_DYNAMIC: u32 = 391168u;
const BRICK_DYN_START: u32 = 399360u;
const BRICK_DYN_COUNT: u32 = 407552u;
const BRICK_CAND_POOL: u32 = 415744u;
const BRICK_STRIDE: u32 = 1458u;
const BRICK_SAMPLES: u32 = 729u;

fn sampleBrickField(slot: u32, l0: vec3u, l1: vec3u, f: vec3f) -> f32 {
    let base = slot * BRICK_STRIDE;
    let z0 = l0.z * 81u;
    let z1 = l1.z * 81u;
    let y0 = l0.y * 9u;
    let y1 = l1.y * 9u;
    let x0 = l0.x;
    let x1 = l1.x;
    let c000 = bitcast<f32>(volume[base + ((z0 + y0 + x0) * 2u)]);
    let c100 = bitcast<f32>(volume[base + ((z0 + y0 + x1) * 2u)]);
    let c010 = bitcast<f32>(volume[base + ((z0 + y1 + x0) * 2u)]);
    let c110 = bitcast<f32>(volume[base + ((z0 + y1 + x1) * 2u)]);
    let c001 = bitcast<f32>(volume[base + ((z1 + y0 + x0) * 2u)]);
    let c101 = bitcast<f32>(volume[base + ((z1 + y0 + x1) * 2u)]);
    let c011 = bitcast<f32>(volume[base + ((z1 + y1 + x0) * 2u)]);
    let c111 = bitcast<f32>(volume[base + ((z1 + y1 + x1) * 2u)]);
    let d00 = mix(c000, c100, f.x);
    let d10 = mix(c010, c110, f.x);
    let d01 = mix(c001, c101, f.x);
    let d11 = mix(c011, c111, f.x);
    return mix(mix(d00, d10, f.y), mix(d01, d11, f.y), f.z);
}

fn sampleBrickMat(slot: u32, fp: vec3f, cell3: vec3u) -> u32 {
    let baseF = vec3f(cell3 << vec3u(3u));
    let li = vec3u(clamp(round(fp - baseF), vec3f(0.0), vec3f(8.0)));
    let local = (li.z * 9u + li.y) * 9u + li.x;
    return volume[slot * BRICK_STRIDE + local * 2u + 1u];
}

fn bakeBrickCell(cell: u32, slot: u32, tid: u32, use_static: bool, dyn_idx: u32) {
    let bd = camera.brick_dim.xyz;
    let cx = cell % bd.x;
    let cy = (cell / bd.x) % bd.y;
    let cz = cell / (bd.x * bd.y);
    let base = vec3u(cx, cy, cz) * 8u;
    let dim = camera.vol_dim.xyz;
    let df = vec3f(dim);
    let atlas = slot * BRICK_STRIDE;
    let cand_count = select(0u, tile_lists[BRICK_DYN_COUNT + dyn_idx], !use_static);
    let cand_start = select(0u, tile_lists[BRICK_DYN_START + dyn_idx], !use_static);
    for (var idx = tid; idx < BRICK_SAMPLES; idx += 64u) {
        let lx = idx % 9u;
        let ly = (idx / 9u) % 9u;
        let lz = idx / 81u;
        let di = min(base + vec3u(lx, ly, lz), dim - vec3u(1u));
        let pos = camera.vol_min.xyz + (vec3f(di) + vec3f(0.5)) / df * camera.vol_size.xyz;
        var item: Item;
        if (use_static) {
            item = evalRange(pos, camera.brick_extra.x, camera.brick_extra.y);
        } else if (cand_count == EMPTY_ID) {
            item = evalScene(pos);
        } else {
            item = Item(EMPTY, 0u);
            for (var ci = 0u; ci < cand_count; ci++) {
                let leaf_ni = tile_lists[BRICK_CAND_POOL + cand_start + ci];
                let node = program[1u + leaf_ni];
                let li = evalRange(pos, node.material, node._pad.x);
                if (li.d < item.d) { item = li; }
            }
        }
        let o = atlas + idx * 2u;
        volume[o] = bitcast<u32>(item.d);
        volume[o + 1u] = item.mat;
    }
}

@compute @workgroup_size(8, 8, 1)
fn bakeStaticMain(@builtin(workgroup_id) wg: vec3u, @builtin(local_invocation_index) tid: u32) {
    let count = camera.brick_dim.w;
    if (wg.x >= count) { return; }
    let cell = tile_lists[BRICK_LIST_STATIC + wg.x];
    bakeBrickCell(cell, wg.x, tid, true, 0u);
}

@compute @workgroup_size(8, 8, 1)
fn bakeDynamicMain(@builtin(workgroup_id) wg: vec3u, @builtin(local_invocation_index) tid: u32) {
    let count = camera.shadow_dim.w;
    if (wg.x >= count) { return; }
    let cell = tile_lists[BRICK_LIST_DYNAMIC + wg.x];
    bakeBrickCell(cell, camera.brick_dim.w + wg.x, tid, false, wg.x);
}

fn gradOrthotope(q: vec3f, half: vec3f) -> vec3f {
    let d = abs(q) - half;
    let m = max(d, vec3f(0.0));
    if (length(m) > 1e-5) {
        return sign(q) * m;
    }
    if (d.x >= d.y && d.x >= d.z) {
        return vec3f(sign(q.x), 0.0, 0.0);
    }
    if (d.y >= d.z) {
        return vec3f(0.0, sign(q.y), 0.0);
    }
    return vec3f(0.0, 0.0, sign(q.z));
}

fn gradHandleZero(g: vec3f, fallback: vec3f) -> vec3f {
    if (dot(g, g) < 1e-12) { return fallback; }
    return g;
}

// Per-tile candidate groups staged in workgroup shared memory by the primary
// pass (one 8x8 workgroup == one tile), so marching/normal queries do not
// re-read the tile/group tables from storage on every step.
var<workgroup> sh_gids: array<u32, 48>;
var<workgroup> sh_tile: array<u32, 384>;
var<workgroup> sh_overflow: u32;

struct TileHit {
    d: f32,
    mat: u32,
    slot: u32,
};

fn mapTileHit(p: vec3f) -> TileHit {
    var best = TileHit(EMPTY, 0u, 0xffffffffu);
    for (var k = 0u; k < TILE_CAP; k++) {
        let gb = k * GROUP_STRIDE;
        let count = sh_tile[gb + 7u];
        if (count == 0u) { break; }
        let mn = vec3f(bitcast<f32>(sh_tile[gb]), bitcast<f32>(sh_tile[gb + 1u]), bitcast<f32>(sh_tile[gb + 2u]));
        let mx = vec3f(bitcast<f32>(sh_tile[gb + 3u]), bitcast<f32>(sh_tile[gb + 4u]), bitcast<f32>(sh_tile[gb + 5u]));
        if (best.d > 0.0) {
            let q = max(max(mn - p, p - mx), vec3f(0.0));
            if (dot(q, q) >= best.d * best.d) { continue; }
        }
        let start = sh_tile[gb + 6u];
        var item: Item;
        if (count == 1u) {
            let ins = program[start];
            if (ins.kind < 6u) {
                item = Item(evalPrimitive(p, ins), ins.material);
            } else {
                item = evalRange(p, start, count);
            }
        } else if (count == 3u) {
            let ia = program[start];
            let ib = program[start + 1u];
            let iop = program[start + 2u];
            if (ia.kind < 6u && ib.kind < 6u && iop.kind == 8u) {
                let a = Item(evalPrimitive(p, ia), ia.material);
                let b = Item(evalPrimitive(p, ib), ib.material);
                let cut = Item(-b.d, b.mat);
                if (a.d >= cut.d) { item = a; } else { item = cut; }
            } else {
                item = evalRange(p, start, count);
            }
        } else {
            item = evalRange(p, start, count);
        }
        if (item.d < best.d) { best = TileHit(item.d, item.mat, k); }
    }
    return best;
}


fn gradPrimitive(p: vec3f, ins: Instr) -> vec3f {
    let q = p - ins.centroid.xyz;
    switch ins.kind {
        case 0u: {
            let r = ins.params0.xyz;
            return gradHandleZero(q / (r * r), vec3f(0.0, 1.0, 0.0));
        }
        case 1u: {
            return gradHandleZero(gradOrthotope(q, ins.params0.xyz), vec3f(0.0, 1.0, 0.0));
        }
        case 2u: {
            return vec3f(
                select(1.0, sign(q.x), q.x != 0.0),
                select(1.0, sign(q.y), q.y != 0.0),
                select(1.0, sign(q.z), q.z != 0.0),
            );
        }
        case 3u: {
            let sc = 0.57735027;
            let r = ins.params0.x;
            let v0 = ( q.x + q.y + q.z) * sc + r;
            let v1 = ( q.x - q.y - q.z) * sc + r;
            let v2 = (-q.x + q.y - q.z) * sc + r;
            let v3 = (-q.x - q.y + q.z) * sc + r;
            var m = v0;
            var g = vec3f(1.0, 1.0, 1.0);
            if (v1 > m) { m = v1; g = vec3f(1.0, -1.0, -1.0); }
            if (v2 > m) { m = v2; g = vec3f(-1.0, 1.0, -1.0); }
            if (v3 > m) { m = v3; g = vec3f(-1.0, -1.0, 1.0); }
            return g;
        }
        case 4u: {
            let half_axis = ins.params0.xyz;
            let ra = ins.params0.w;
            let rb = ins.params1.x;
            let h = length(half_axis);
            let axis = half_axis / h;
            let helper = select(vec3f(0.0, 1.0, 0.0), vec3f(1.0, 0.0, 0.0), abs(axis.y) > 0.99);
            let bx = normalize(cross(axis, helper));
            let by = cross(axis, bx);
            let local = vec3f(dot(q, bx), dot(q, axis), dot(q, by));
            let e = 0.001;
            let lg = vec3f(
                sdCappedCone(local + vec3f(e, 0.0, 0.0), h, ra, rb) - sdCappedCone(local + vec3f(-e, 0.0, 0.0), h, ra, rb),
                sdCappedCone(local + vec3f(0.0, e, 0.0), h, ra, rb) - sdCappedCone(local + vec3f(0.0, -e, 0.0), h, ra, rb),
                sdCappedCone(local + vec3f(0.0, 0.0, e), h, ra, rb) - sdCappedCone(local + vec3f(0.0, 0.0, -e), h, ra, rb),
            );
            return bx * lg.x + axis * lg.y + by * lg.z;
        }
        case 5u: {
            let major = ins.params0.x;
            let rad = sqrt(q.x * q.x + q.z * q.z);
            if (rad > 1e-5) {
                let k = (rad - major) / rad;
                return vec3f(k * q.x, q.y, k * q.z);
            }
            return vec3f(0.0, 1.0, 0.0);
        }
        default: {
            return vec3f(0.0, 1.0, 0.0);
        }
    }
}

fn normalGroupFast(p: vec3f, slot: u32) -> vec3f {
    let gb = slot * GROUP_STRIDE;
    let count = sh_tile[gb + 7u];
    let start = sh_tile[gb + 6u];
    if (count == 1u) {
        let ins = program[start];
        if (ins.kind < 6u) {
            return normalize(gradPrimitive(p, ins));
        }
    }
    if (count == 3u) {
        let a = program[start];
        let b = program[start + 1u];
        let op = program[start + 2u];
        if (a.kind < 6u && b.kind < 6u && op.kind == 8u) {
            let da = evalPrimitive(p, a);
            let db = evalPrimitive(p, b);
            if (da >= -db) {
                return normalize(gradPrimitive(p, a));
            }
            let gb2 = gradPrimitive(p, b);
            if (dot(gb2, gb2) < 1e-12) { return normalGroup(p, slot); }
            return normalize(-gb2);
        }
    }
    return normalGroup(p, slot);
}


fn normalGroup(p: vec3f, slot: u32) -> vec3f {
    let e = 0.001;
    let gb = slot * GROUP_STRIDE;
    let count = sh_tile[gb + 7u];
    let start = sh_tile[gb + 6u];
    let a = evalRange(p + vec3f( e, -e, -e), start, count).d;
    let b = evalRange(p + vec3f(-e, -e,  e), start, count).d;
    let c = evalRange(p + vec3f(-e,  e, -e), start, count).d;
    let d = evalRange(p + vec3f( e,  e,  e), start, count).d;
    return normalize(
        vec3f( e, -e, -e) * a +
        vec3f(-e, -e,  e) * b +
        vec3f(-e,  e, -e) * c +
        vec3f( e,  e,  e) * d,
    );
}


// Approximate tinted soft shadow: cone-trace the coarse SDF volume toward the
// light, then tint by the occluder's material (not exact per-shell transparency).
// Cone-traced tinted visibility (UE half-res shadows): returns
// (occlusion 0..1, closest-occluder material id). Shared by the half-res
// shadow pass and the full-res edge fallback.
// Per-light penumbra sharpness (shadow lab `source` variant, docs/shadow-lab.md):
// directional lights use their half-angle, point lights use radius and distance.
fn coneSharpness(lightKind: u32, dist: f32, sourceSize: f32) -> f32 {
    var k = SHADOW_SHARPNESS_MAX;
    if (lightKind == 10u) {
        let angle = clamp(sourceSize, 0.002, 1.2);
        k = 1.0 / tan(angle);
    } else {
        k = dist / max(sourceSize, 0.002);
    }
    return clamp(k, SHADOW_SHARPNESS_MIN, SHADOW_SHARPNESS_MAX);
}

fn surfaceTint(mat: u32) -> vec3f {
    let matCount = arrayLength(&materials);
    let m = materials[min(mat, matCount - 1u)];
    let a = m.albedo.a;
    if (a < 0.99) {
        return (1.0 - a) * mix(vec3f(1.0), m.albedo.rgb, a);
    }
    return vec3f(0.0);
}

fn coneShadow(ro: vec3f, l: vec3f, max_t: f32, steps: u32, sharpness: f32) -> vec3f {
    let dim = camera.vol_dim.xyz;
    let bd = camera.brick_dim.xyz;
    if (dim.x == 0u || dim.y == 0u || dim.z == 0u || bd.x == 0u || bd.y == 0u || bd.z == 0u) {
        return vec3f(1.0);
    }
    let mn = camera.vol_min.xyz;
    let sz = camera.vol_size.xyz;
    let mx = mn + sz;
    let dimf = vec3f(dim);
    let vox = sz / dimf;
    let invVox = dimf / sz;
    let lpos = l > vec3f(0.0);
    let lmask = abs(l) >= vec3f(1e-6);

    let inv = select(1.0 / l, vec3f(1e30), abs(l) < vec3f(1e-6));
    let ta = (mn - ro) * inv;
    let tb = (mx - ro) * inv;
    let t_enter = max(max(min(ta.x, tb.x), min(ta.y, tb.y)), min(ta.z, tb.z));
    let t_exit = min(min(max(ta.x, tb.x), max(ta.y, tb.y)), max(ta.z, tb.z));
    let t_start = max(t_enter, 0.03);
    let t_end = min(t_exit, max_t);
    if (t_end <= t_start) { return vec3f(1.0); }

    let invL = select(1.0 / l, vec3f(0.0), abs(l) < vec3f(1e-6));
    var t = t_start;
    var vis = 1.0;
    var acc = vec3f(1.0);
    var cur_mat = 0xffffffffu;
    var cur_base = vec3f(1.0);
    var cur_occ = 0.0;

    for (var i = 0u; i < steps; i++) {
        if (t > t_end) { break; }
        var got = false;
        var d = EMPTY;
        var slot = EMPTY_ID;
        var fp = vec3f(0.0);
        var cell3 = vec3u(0u);
        var p = ro + l * t;
        for (var skip = 0u; skip < 128u; skip++) {
            if (t > t_end) { break; }
            p = ro + l * t;
            fp = (p - mn) * invVox - vec3f(0.5);
            let i0f = clamp(floor(fp), vec3f(0.0), dimf - vec3f(1.0));
            let i0 = vec3u(i0f);
            let f = clamp(fp - i0f, vec3f(0.0), vec3f(1.0));
            cell3 = i0 >> vec3u(3u);
            let cellIdx = (cell3.z * bd.y + cell3.y) * bd.x + cell3.x;
            let base3 = cell3 << vec3u(3u);
            let l0 = i0 - base3;
            let l1 = min(l0 + vec3u(1u), vec3u(8u));
            let slotS = tile_lists[BRICK_MAP_STATIC + cellIdx];
            let slotD = tile_lists[BRICK_MAP_DYNAMIC + cellIdx];
            slot = select(slotS, slotD, slotD != EMPTY_ID);
            if (slot == EMPTY_ID) {
                // Empty brick cell: jump to the cell boundary along the ray
                // (Brixelizer-style sparse traversal instead of dense sampling).
                let basef = vec3f(base3);
                let cmin = mn + (basef + vec3f(0.5)) * vox;
                let cmax = min(mn + (basef + vec3f(8.5)) * vox, mx);
                let tfar = select(vec3f(1e30), (select(cmin, cmax, lpos) - p) * invL, lmask);
                let texit = min(tfar.x, min(tfar.y, tfar.z));
                t += max(texit, 0.0) + 0.002;
                continue;
            }
            d = sampleBrickField(slot, l0, l1, f);
            got = true;
            break;
        }
        if (!got) { break; }
        let ratio = clamp(sharpness * d / t, 0.0, 1.0);
        if (ratio < vis) {
            let delta = vis - ratio;
            let mat = sampleBrickMat(slot, fp, cell3);
            if (mat == cur_mat) {
                cur_occ += delta;
            } else {
                cur_mat = mat;
                cur_base = acc;
                cur_occ = delta;
            }
            acc = cur_base * mix(vec3f(1.0), surfaceTint(mat), clamp(cur_occ, 0.0, 1.0));
            vis = ratio;
        }
        if (vis <= 0.0) { break; }
        // Never sphere-step across a brick boundary in one go: local brick
        // distance fields only cover their own cell (Brixelizer bricks).
        let basef = vec3f(cell3 << vec3u(3u));
        let cmin = mn + (basef + vec3f(0.5)) * vox;
        let cmax = min(mn + (basef + vec3f(8.5)) * vox, mx);
        let tfar = select(vec3f(1e30), (select(cmin, cmax, lpos) - p) * invL, lmask);
        let texit = min(tfar.x, min(tfar.y, tfar.z));
        let step = max(d, 0.02 + 0.05 * t);
        t += min(step, max(texit, 0.002) + 0.002);
    }

    return acc;
}

fn shadowTint(ro: vec3f, l: vec3f, max_t: f32, steps: u32, sharpness: f32) -> vec3f {
    return coneShadow(ro, l, max_t, steps, sharpness);
}

@compute @workgroup_size(8, 8, 1)
fn primaryMain(@builtin(global_invocation_id) gid: vec3u, @builtin(workgroup_id) wgid: vec3u, @builtin(local_invocation_index) tid: u32) {
    let res = vec2u(camera.res);
    let tileCols = (res.x + TILE_SIZE - 1u) / TILE_SIZE;
    let tileRows = (res.y + TILE_SIZE - 1u) / TILE_SIZE;
    let tile = min(wgid.xy, vec2u(tileCols - 1u, tileRows - 1u));
    let tile_idx = tile.y * tileCols + tile.x;
    let tile_base = TILE_OFFSET_WORDS + tile_idx * TILE_CAP;
    if (tid == 0u) {
        sh_overflow = tile_lists[TILE_OVERFLOW + tile_idx];
    }
    if (tid < TILE_CAP) {
        sh_gids[tid] = tile_lists[tile_base + tid];
    }
    workgroupBarrier();
    for (var i = tid; i < TILE_CAP * GROUP_STRIDE; i += 64u) {
        let slot = i / GROUP_STRIDE;
        let word = i % GROUP_STRIDE;
        let gidT = sh_gids[slot];
        var val = 0u;
        if (gidT != EMPTY_ID) {
            val = tile_lists[gidT * GROUP_STRIDE + word];
        }
        sh_tile[i] = val;
    }
    workgroupBarrier();

    if (gid.x >= res.x || gid.y >= res.y) { return; }
    let pixel = gid.y * res.x + gid.x;
    let matCount = arrayLength(&materials);
    if (matCount == 0u) {
        hitCount[pixel] = 0u;
        return;
    }

    let fragCoord = vec2f(gid.xy) + vec2f(0.5);
    let uv = (fragCoord / camera.res) * 2.0 - vec2f(1.0);
    let aspect = camera.res.x / camera.res.y;
    let screen = vec2f(uv.x * aspect, -uv.y);

    let ro = camera.pos.xyz;
    let forward = normalize(camera.tar.xyz - ro);
    let right   = normalize(cross(forward, vec3f(0.0, 1.0, 0.0)));
    let up      = cross(right, forward);
    let fov = clamp(camera.fov, 0.01, 3.0);
    let tanHalfFov = tan(fov * 0.5);
    let rd      = normalize(forward + screen.x * tanHalfFov * right + screen.y * tanHalfFov * up);

    let base = pixel * MAX_HITS * 2u;
    let overflowed = sh_overflow != 0u;
    var t = 0.0;
    if (!overflowed) {
        var min_entry = 1e30;
        let inv_rd = select(1.0 / rd, vec3f(1e30), abs(rd) < vec3f(1e-6));
        for (var k = 0u; k < TILE_CAP; k++) {
            let gb = k * GROUP_STRIDE;
            if (sh_tile[gb + 7u] == 0u) { break; }
            let mn = vec3f(bitcast<f32>(sh_tile[gb]), bitcast<f32>(sh_tile[gb + 1u]), bitcast<f32>(sh_tile[gb + 2u]));
            let mx = vec3f(bitcast<f32>(sh_tile[gb + 3u]), bitcast<f32>(sh_tile[gb + 4u]), bitcast<f32>(sh_tile[gb + 5u]));
            let ta = (mn - ro) * inv_rd;
            let tb = (mx - ro) * inv_rd;
            let tlo = max(max(min(ta.x, tb.x), min(ta.y, tb.y)), min(ta.z, tb.z));
            let thi = min(min(max(ta.x, tb.x), max(ta.y, tb.y)), max(ta.z, tb.z));
            if (thi >= max(tlo, 0.0)) {
                if (tlo <= 0.0) {
                    min_entry = 0.0;
                } else {
                    min_entry = min(min_entry, tlo);
                }
            }
        }
        if (min_entry < 1e29 && min_entry > 0.02) {
            t = min_entry - 0.02;
        }
    }
    var trans = 1.0;
    var hits: u32 = 0u;
    var steps: u32 = 0u;
    while (steps < MAX_STEPS && hits < MAX_HITS && t < 50.0 && trans > 0.01) {
        var item: TileHit;
        if (overflowed) {
            let gi = evalScene(ro + rd * t);
            item = TileHit(gi.d, gi.mat, 0xffffffffu);
        } else {
            item = mapTileHit(ro + rd * t);
        }
        let eps = 0.001 * max(1.0, t);
        if (abs(item.d) < eps) {
            let p = ro + rd * t;
            var n: vec3f;
            if (overflowed) {
                let e = 0.001;
                let a = evalScene(p + vec3f( e, -e, -e)).d;
                let b = evalScene(p + vec3f(-e, -e,  e)).d;
                let c = evalScene(p + vec3f(-e,  e, -e)).d;
                let d = evalScene(p + vec3f( e,  e,  e)).d;
                n = normalize(
                    vec3f( e, -e, -e) * a +
                    vec3f(-e, -e,  e) * b +
                    vec3f(-e,  e, -e) * c +
                    vec3f( e,  e,  e) * d,
                );
            } else {
                n = normalGroupFast(p, item.slot);
            }
            let nf = select(n, -n, dot(n, rd) > 0.0);
            let mat = min(item.mat, matCount - 1u);
            let m = materials[mat];
            gbuf[base + hits * 2u] = vec4f(p, trans * m.albedo.a);
            gbuf[base + hits * 2u + 1u] = vec4f(nf, bitcast<f32>(mat));
            trans *= 1.0 - m.albedo.a;
            hits += 1u;
            t += 3.0 * eps / max(abs(dot(n, rd)), 0.1);
        } else {
            t += abs(item.d);
        }
        steps += 1u;
    }
    if (hits < MAX_HITS) {
        gbuf[base + hits * 2u] = vec4f(0.0, 0.0, 0.0, 0.0);
    }
    hitCount[pixel] = hits;
}

// UE-style half-resolution shadow pass: cone-trace every contributing light
// for every hit layer at half res using the full-res G-buffer surfaces.
@compute @workgroup_size(8, 8, 1)
fn halfPrepMain(@builtin(global_invocation_id) gid: vec3u) {
    let halfW = camera.shadow_dim.x;
    let halfH = camera.shadow_dim.y;
    if (gid.x >= halfW || gid.y >= halfH) { return; }
    let res = vec2u(camera.res);
    let ro = camera.pos.xyz;
    let hp = gid.y * halfW + gid.x;
    let baseHalf = hp * MAX_HITS;
    let hitVecBase = res.x * res.y * MAX_HITS * 2u;
    let x0 = gid.x * 4u;
    let y0 = gid.y * 4u;

    for (var layer = 0u; layer < MAX_HITS; layer++) {
        var have = false;
        var bestPos = vec3f(0.0);
        var bestN = vec3f(0.0);
        var bestDepth = 1e9;
        // Quarter-res shadow texel representative: prefer the centered 2x2
        // pixels (minimise foreground bleed at silhouettes), else any valid
        // outer pixel for thin coverage.
        for (var ring = 0u; ring < 2u && !have; ring++) {
            let lo = select(0u, 1u, ring == 0u);
            let hi = select(4u, 3u, ring == 0u);
            var bestHere = 1e9;
            for (var sy = lo; sy < hi; sy++) {
                for (var sx = lo; sx < hi; sx++) {
                    let px = x0 + sx;
                    let py = y0 + sy;
                    if (px >= res.x || py >= res.y) { continue; }
                    let pidx = py * res.x + px;
                    if (layer >= hitCount[pidx]) { continue; }
                    let pbase = pidx * MAX_HITS * 2u + layer * 2u;
                    let a = gbuf[pbase];
                    let b = gbuf[pbase + 1u];
                    let depth = length(a.xyz - ro);
                    if (!have || depth < bestHere) {
                        have = true;
                        bestHere = depth;
                        bestPos = a.xyz;
                        bestN = b.xyz;
                        bestDepth = depth;
                    }
                }
            }
        }
        let hitIdx = baseHalf + layer;
        if (!have) {
            for (var rest = layer; rest < MAX_HITS; rest++) {
                halfHit[baseHalf + rest] = vec4f(1e9, 0.0, 0.0, 0.0);
            }
            break;
        }
        halfHit[hitIdx] = vec4f(bestDepth, bestN);
        gbuf[hitVecBase + hitIdx] = vec4f(bestPos, 0.0);
    }
}

// Half-res shadow work: one thread per (half pixel, hit layer), looping all
// lights inside the thread. Flattening layers removes the nested per-thread
// layer loop while avoiding inactive (missing layer, light) workgroups.
@compute @workgroup_size(8, 8, 1)
fn shadowFlatMain(@builtin(global_invocation_id) gid: vec3u, @builtin(workgroup_id) wg: vec3u) {
    let halfW = camera.shadow_dim.x;
    let halfH = camera.shadow_dim.y;
    let lightCount = camera.shadow_dim.z;
    if (gid.x >= halfW || gid.y >= halfH || lightCount == 0u) { return; }
    let layer = wg.z;
    if (layer >= MAX_HITS) { return; }
    let count = arrayLength(&program);
    if (count == 0u) { return; }
    let hdr = program[HEADER];
    if (hdr.kind != K_HEADER) { return; }
    let lightStart = hdr._pad.y;
    if (lightStart > count) { return; }

    let hp = gid.y * halfW + gid.x;
    let hitIdx = hp * MAX_HITS + layer;
    let rec = halfHit[hitIdx];
    if (rec.x >= 1e8) { return; }
    let res = vec2u(camera.res);
    let hitVecBase = res.x * res.y * MAX_HITS * 2u;
    let pos = gbuf[hitVecBase + hitIdx].xyz;
    let nf = rec.yzw;
    let pShadow = pos + nf * 0.01;
    let steps = select(SHADOW_STEPS_LATER, SHADOW_STEPS_FIRST, layer == 0u);
    let sbase = hitIdx * lightCount;
    for (var li = lightStart; li < count; li++) {
        let ins = program[li];
        let slot = li - lightStart;
        var tint = vec3f(1.0);
        var l = vec3f(0.0);
        var att = 1.0;
        var max_t = 30.0;
        var lightDist = 1.0;
        var valid = true;
        if (ins.kind == 10u) {
            let d = ins.params1.xyz;
            let dl = length(d);
            if (dl < 1e-4) {
                valid = false;
            } else {
                l = d / dl;
            }
        } else if (ins.kind == 9u) {
            let to = ins.centroid.xyz - pShadow;
            let dist = length(to);
            lightDist = dist;
            l = to / max(dist, 1e-4);
            let w = clamp(1.0 - dist * ins.params0.y, 0.0, 1.0);
            att = w * w / max(dist * dist, 0.01);
            max_t = min(dist, ins.params0.z);
        } else {
            valid = false;
        }
        if (valid) {
            let ndl = max(dot(nf, l), 0.0);
            if (ndl > 0.0) {
                let weight = ins.params0.x * att * ndl;
                if (weight >= MIN_LIGHT_WEIGHT) {
                    let sharpness = coneSharpness(ins.kind, lightDist, ins.params0.w);
                    tint = coneShadow(pShadow, l, max_t, steps, sharpness);
                }
            }
        }
        shadowBuf[sbase + slot] = vec4f(tint, 1.0);
    }
}

// Depth-aware upsample of the half-res cone-trace result (UE distance field
// shadows). Silhouette pixels with no valid half-res neighbour fall back to a
// full-res cone trace, so edges keep full shadow quality.
struct HalfTap {
    i0: u32,
    i1: u32,
    i2: u32,
    i3: u32,
    w0: f32,
    w1: f32,
    w2: f32,
    w3: f32,
    wsum: f32,
    ok: bool,
};

// Depth- and normal-aware half-res shadow upsample weights (UE DFS). Computed
// once per hit and reused for every contributing light.
fn computeHalfTap(pos: vec3f, n: vec3f, layer: u32, pixel: vec2u) -> HalfTap {
    var out = HalfTap(0u, 0u, 0u, 0u, 0.0, 0.0, 0.0, 0.0, 0.0, false);
    let halfW = camera.shadow_dim.x;
    let halfH = camera.shadow_dim.y;
    let lightCount = camera.shadow_dim.z;
    if (halfW == 0u || halfH == 0u || lightCount == 0u) { return out; }
    let depth = length(pos - camera.pos.xyz);
    // Shadow texels are 4x4 full-res pixel blocks (camera.shadow_dim = quarter res).
    let hcoord = (vec2f(pixel) + vec2f(0.5)) * 0.25;
    let f = hcoord - vec2f(0.5);
    let i0 = vec2i(floor(f));
    let fr = f - vec2f(i0);
    let maxI = vec2i(i32(halfW) - 1, i32(halfH) - 1);
    var idxs: array<u32, 4>;
    var ws: array<f32, 4>;
    var k = 0u;
    var wsum = 0.0;
    for (var j = 0u; j < 2u; j++) {
        for (var i = 0u; i < 2u; i++) {
            let bx = clamp(i0.x + i32(i), 0, maxI.x);
            let by = clamp(i0.y + i32(j), 0, maxI.y);
            let wx = select(1.0 - fr.x, fr.x, i == 1u);
            let wy = select(1.0 - fr.y, fr.y, j == 1u);
            let bw = wx * wy;
            var w = 0.0;
            var hidx = 0u;
            if (bw > 0.0) {
                let hp = u32(by) * halfW + u32(bx);
                hidx = hp * MAX_HITS + layer;
                let rec = halfHit[hidx];
                if (rec.x < 1e8) {
                    let dt = abs(depth - rec.x);
                    let tol = 0.015 + 0.012 * depth;
                    let dw = 1.0 - smoothstep(tol, tol * 2.0, dt);
                    let nw = smoothstep(0.5, 0.9, dot(n, rec.yzw));
                    w = bw * dw * nw;
                }
            }
            idxs[k] = hidx;
            ws[k] = w;
            wsum += w;
            k += 1u;
        }
    }
    out.i0 = idxs[0];
    out.i1 = idxs[1];
    out.i2 = idxs[2];
    out.i3 = idxs[3];
    out.w0 = ws[0];
    out.w1 = ws[1];
    out.w2 = ws[2];
    out.w3 = ws[3];
    out.wsum = wsum;
    out.ok = wsum > 1e-4;
    return out;
}

fn materialEmission(m: Material) -> vec3f {
    return max(m.emission.rgb, vec3f(0.0)) * max(m.emission.a, 0.0);
}

fn fresnelSchlick(cosT: f32, f0: vec3f) -> vec3f {
    let x = clamp(1.0 - cosT, 0.0, 1.0);
    let x2 = x * x;
    return f0 + (vec3f(1.0) - f0) * (x2 * x2 * x);
}

fn distributionGGX(ndh: f32, a2: f32) -> f32 {
    let d = ndh * ndh * (a2 - 1.0) + 1.0;
    return a2 / max(PI * d * d, 1e-6);
}

// Direct shading for a material (docs/materials.md): Lambert diffuse on
// base * (1 - metallic) plus GGX direct specular with Schlick/Fresnel F0
// (dielectric F0 = 0.16 * specular^2, metallic F0 = base color), then
// emissive radiance. Tinted shadow visibility applies to both diffuse and
// specular. Ambient 0.12 remains diffuse-only; reflections are a later branch.
fn shadeDeferred(n: vec3f, pos: vec3f, layer: u32, pixel: vec2u, ro: vec3f, m: Material, shadow_steps: u32) -> vec3f {
    let base = max(m.albedo.rgb, vec3f(0.0));
    let metallic = clamp(m.params.x, 0.0, 1.0);
    let roughness = clamp(m.params.y, 0.04, 1.0);
    let specular = clamp(m.params.z, 0.0, 1.0);
    let diffuseColor = base * (1.0 - metallic);
    let f0 = mix(vec3f(0.16 * specular * specular), base, metallic);
    let emission = materialEmission(m);
    let alpha = roughness * roughness;
    let a2 = alpha * alpha;
    let rk = roughness + 1.0;
    let k = (rk * rk) / 8.0;

    var lit = vec3f(0.12);
    var spec = vec3f(0.0);
    let matCount = arrayLength(&materials);
    let count = arrayLength(&program);
    if (count == 0u) { return diffuseColor * lit + emission; }
    let hdr = program[HEADER];
    if (hdr.kind != K_HEADER) { return diffuseColor * lit + emission; }
    let lightStart = hdr._pad.y;
    if (lightStart > count) { return diffuseColor * lit + emission; }
    let lightCount = camera.shadow_dim.z;
    let tap = computeHalfTap(pos, n, layer, pixel);
    let V = normalize(camera.pos.xyz - pos);
    let ndv = max(dot(n, V), 1e-4);

    for (var i = lightStart; i < count; i++) {
        let ins = program[i];
        if (ins.kind < 9u) { continue; }
        let slot = i - lightStart;

        var l: vec3f;
        var att = 1.0;
        var max_t = 30.0;
        var dist = 1.0;

        if (ins.kind == 10u) {
            let d = ins.params1.xyz;
            let dl = length(d);
            if (dl < 1e-4) { continue; }
            l = d / dl;
        } else {
            let to = ins.centroid.xyz - ro;
            dist = length(to);
            l = to / max(dist, 1e-4);
            let w = clamp(1.0 - dist * ins.params0.y, 0.0, 1.0);
            att = w * w / max(dist * dist, 0.01);
            max_t = min(dist, ins.params0.z);
        }

        let ndl = max(dot(n, l), 0.0);
        if (ndl <= 0.0) { continue; }

        let weight = ins.params0.x * att * ndl;
        if (weight < MIN_LIGHT_WEIGHT) { continue; }

        var tint = vec3f(1.0);
        if (tap.ok && slot < lightCount) {
            var acc = shadowBuf[tap.i0 * lightCount + slot].xyz * tap.w0;
            acc += shadowBuf[tap.i1 * lightCount + slot].xyz * tap.w1;
            acc += shadowBuf[tap.i2 * lightCount + slot].xyz * tap.w2;
            acc += shadowBuf[tap.i3 * lightCount + slot].xyz * tap.w3;
            tint = acc / tap.wsum;
        } else {
            let sharpness = coneSharpness(ins.kind, dist, ins.params0.w);
            tint = shadowTint(ro, l, max_t, shadow_steps, sharpness);
        }
        let color = materials[min(ins.material, matCount - 1u)].albedo.rgb;
        lit += color * weight * tint;

        let H = normalize(V + l);
        let ndh = max(dot(n, H), 0.0);
        let vdh = max(dot(V, H), 0.0);
        let D = distributionGGX(ndh, a2);
        let F = fresnelSchlick(vdh, f0);
        // Smith-Schlick visibility folded into one divide:
        // G1(ndv) G1(ndl) / (4 ndv ndl) = 0.25 / ((ndv(1-k)+k)(ndl(1-k)+k)).
        let vis = 0.25 / max((ndv * (1.0 - k) + k) * (ndl * (1.0 - k) + k), 1e-6);
        spec += color * weight * (D * F * vis) * tint;
    }

    return diffuseColor * lit + spec + emission;
}

@fragment
fn lightMain(@builtin(position) fragCoord: vec4f) -> @location(0) vec4f {
    let res = vec2u(camera.res);
    let pix = min(vec2u(fragCoord.xy), res - vec2u(1u));
    let pixel = pix.y * res.x + pix.x;

    let uv = (fragCoord.xy / camera.res) * 2.0 - vec2f(1.0);
    let screen = vec2f(uv.x * (camera.res.x / camera.res.y), -uv.y);
    let skyCol = vec3f(0.05, 0.07, 0.10) * (0.5 + 0.5 * screen.y);

    let matCount = arrayLength(&materials);
    if (matCount == 0u) { return vec4f(skyCol, 1.0); }

    let base = pixel * MAX_HITS * 2u;
    let count = min(hitCount[pixel], MAX_HITS);
    var col = vec3f(0.0);
    var sumW = 0.0;
    for (var k = 0u; k < count; k++) {
        let a = gbuf[base + k * 2u];
        let b = gbuf[base + k * 2u + 1u];
        let pos = a.xyz;
        let weight = a.w;
        let n = b.xyz;
        let mat = bitcast<u32>(b.w);
        let m = materials[min(mat, matCount - 1u)];
        let ro = pos + n * 0.01;
        let shadow_steps = select(SHADOW_STEPS_LATER, SHADOW_STEPS_FIRST, k == 0u);
        col += weight * shadeDeferred(n, pos, k, pix, ro, m, shadow_steps);
        sumW += weight;
    }
    let trans = clamp(1.0 - sumW, 0.0, 1.0);
    return vec4f(col + trans * skyCol, 1.0);
}
