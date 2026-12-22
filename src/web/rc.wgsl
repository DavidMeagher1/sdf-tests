// App radiance cascades passes (screen-space surface probes with world-space
// intervals traced against the baked sparse SDF brick atlas).
// References: Sannikov "Radiance Cascades" (screen-space probes with
// world-space radiance intervals); Freeman et al. Holographic Radiance
// Cascades (arXiv:2505.02041) and Split Radiance Cascades (arXiv:2607.20384)
// for interval merging; UE distance-field cone shadows + shadow lab source
// sizes for the bounce-hit light visibility.
//
// App simplifications (documented in docs/radiance-cascades-3d.md):
// - probes and indirect cover G-buffer layer 0 only;
// - RC transport treats the first brick-field hit as an opaque diffuse bounce
//   (alpha/thin-shell layering stays in the direct pass);
// - single-shot per frame, no temporal accumulation, no emitters yet;
// - bounce-hit direct light uses the same sparse-brick cone shadow test as the
//   direct pass, so shadowed regions do not receive unshadowed bounce light.

const PI: f32 = 3.14159265359;
const TAU: f32 = 6.28318530718;
const EMPTY: f32 = 1e9;
const MAX_HITS: u32 = 6u;
const BOUNCE_SHADOW_STEPS: u32 = 24u;
const SHADOW_SHARPNESS_MIN: f32 = 0.25;
const SHADOW_SHARPNESS_MAX: f32 = 128.0;
const MIN_LIGHT_WEIGHT: f32 = 0.01;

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
@group(0) @binding(3) var<storage, read> volume: array<u32>;
@group(0) @binding(4) var<storage, read> tile_lists: array<u32>;
@group(0) @binding(5) var<storage, read> gbuf: array<vec4f>;
@group(0) @binding(6) var<storage, read> hitCount: array<u32>;

// Cascades [0..total_texels), probe data (2 vec4/probe), probe irradiance
// (1 vec4/probe). The full-res indirect irradiance goes to rcInd.
@group(0) @binding(7) var<storage, read_write> rc_buf: array<vec4f>;

struct RcGlobals {
    dims: vec4u, // total_texels, total_probes, probe_data_offset, probe_irr_offset
    out: vec4u,  // unused, levels, active_cascade, unused
    aux: vec4u,
    refcfg: vec4u,
};

@group(0) @binding(8) var<uniform> RG: RcGlobals;

struct CascadeMeta3 {
    offset: u32,
    probe_offset: u32,
    w: u32,
    h: u32,
    az: u32,
    pol: u32,
    dirs: u32,
    double_az: u32,
    step_x: f32,
    step_y: f32,
    origin_x: f32,
    origin_y: f32,
    t0: f32,
    t1: f32,
    pad0: f32,
    pad1: f32,
};

@group(0) @binding(9) var<uniform> RC_META: array<CascadeMeta3, 8>;
@group(0) @binding(10) var<storage, read_write> rcInd: array<vec4f>;

const BRICK_MAP_STATIC: u32 = 317440u;
const BRICK_MAP_DYNAMIC: u32 = 350208u;
const BRICK_STRIDE: u32 = 1458u;
const K_HEADER: u32 = 11u;

const HIT_EPS_BRICK: f32 = 0.06;
const MIN_STEP_BRICK: f32 = 0.035;
const PROBE_OFFSET: f32 = 0.10;
const MAX_INTERVAL_ITERS: u32 = 128u;
const MAX_CELL_SKIPS: u32 = 128u;

fn sampleBrickGrad(slot: u32, l0: vec3u, l1: vec3u, f: vec3f) -> vec4f {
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
    let fx = f.x;
    let fy = f.y;
    let fz = f.z;
    let d00 = mix(c000, c100, fx);
    let d10 = mix(c010, c110, fx);
    let d01 = mix(c001, c101, fx);
    let d11 = mix(c011, c111, fx);
    let d = mix(mix(d00, d10, fy), mix(d01, d11, fy), fz);
    let gx0 = mix(c100 - c000, c110 - c010, fy);
    let gx1 = mix(c101 - c001, c111 - c011, fy);
    let gx = mix(gx0, gx1, fz);
    let gy0 = mix(c010 - c000, c110 - c100, fx);
    let gy1 = mix(c011 - c001, c111 - c101, fx);
    let gy = mix(gy0, gy1, fz);
    let gz0 = mix(c001 - c000, c101 - c100, fx);
    let gz1 = mix(c011 - c010, c111 - c110, fx);
    let gz = mix(gz0, gz1, fy);
    return vec4f(d, gx, gy, gz);
}

fn sampleBrickMat(slot: u32, fp: vec3f, cell3: vec3u) -> u32 {
    let baseF = vec3f(cell3 << vec3u(3u));
    let li = vec3u(clamp(round(fp - baseF), vec3f(0.0), vec3f(8.0)));
    let local = (li.z * 9u + li.y) * 9u + li.x;
    return volume[slot * BRICK_STRIDE + local * 2u + 1u];
}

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

fn surfaceTint(mat: u32) -> vec3f {
    let matCount = arrayLength(&materials);
    let m = materials[min(mat, matCount - 1u)];
    let a = m.albedo.a;
    if (a < 0.99) {
        return (1.0 - a) * mix(vec3f(1.0), m.albedo.rgb, a);
    }
    return vec3f(0.0);
}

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

// Same sparse-brick cone shadow test as the direct pass (half-res / fallback):
// bounce-hit light visibility uses the same per-light source sharpness and
// accumulated occluder tint, so shadowed regions do not receive unshadowed bounce.
fn bounceConeTint(ro: vec3f, l: vec3f, max_t: f32, sharpness: f32) -> vec3f {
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
    for (var i = 0u; i < BOUNCE_SHADOW_STEPS; i++) {
        if (t > t_end) { break; }
        var got = false;
        var d = EMPTY;
        var slot = 0xffffffffu;
        var fp = vec3f(0.0);
        var cell3 = vec3u(0u);
        var p = ro + l * t;
        for (var skip = 0u; skip < MAX_CELL_SKIPS; skip++) {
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
            slot = select(slotS, slotD, slotD != 0xffffffffu);
            if (slot == 0xffffffffu) {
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
        let ratio = clamp(sharpness * d / max(t, 1e-4), 0.0, 1.0);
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

// Bounce source radiance: emissive radiance + shadowed direct diffuse light
// on base color * (1 - metallic). Shadowing uses the same sparse brick cone
// test and per-light source sizes as the direct pass.
fn sourceRadianceApp(p: vec3f, n: vec3f, mat: u32) -> vec3f {
    let matCount = arrayLength(&materials);
    let m = materials[min(mat, matCount - 1u)];
    let base = max(m.albedo.rgb, vec3f(0.0));
    let opacity = clamp(m.albedo.a, 0.0, 1.0);
    let diffuseColor = base * (1.0 - clamp(m.params.x, 0.0, 1.0));
    let emission = max(m.emission.rgb, vec3f(0.0)) * max(m.emission.a, 0.0);
    if (max(diffuseColor.r, max(diffuseColor.g, diffuseColor.b)) <= 1e-6) {
        return opacity * emission;
    }
    var lit = vec3f(0.0);
    let count = arrayLength(&program);
    if (count == 0u) { return opacity * emission; }
    let hdr = program[0];
    if (hdr.kind != K_HEADER) { return opacity * emission; }
    let lightStart = hdr._pad.y;
    if (lightStart > count) { return opacity * emission; }
    for (var i = lightStart; i < count; i++) {
        let ins = program[i];
        if (ins.kind < 9u) { continue; }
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
            let to = ins.centroid.xyz - p;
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
        let sharpness = coneSharpness(ins.kind, dist, ins.params0.w);
        let ro = p + n * 0.02;
        let tint = bounceConeTint(ro, l, max_t, sharpness);
        let color = materials[min(ins.material, matCount - 1u)].albedo.rgb;
        lit += color * weight * tint;
    }
    return opacity * (emission + diffuseColor * lit);
}

struct TraceRes {
    rgb: vec3f,
    alpha: f32,
    mat: u32,
    hit: bool,
};

// Traces radiance interval [t0, t1] from ro along dir through the sparse brick
// atlas: empty cells are skipped by cell-boundary jumps, occupied cells are
// sphere-traced with their trilinear brick SDF.
fn traceIntervalBricks(ro: vec3f, dir: vec3f, t0: f32, t1: f32) -> TraceRes {
    let dim = camera.vol_dim.xyz;
    let bd = camera.brick_dim.xyz;
    if (dim.x == 0u || dim.y == 0u || dim.z == 0u || bd.x == 0u || bd.y == 0u || bd.z == 0u) {
        return TraceRes(vec3f(0.0), 1.0, 0u, false);
    }
    let mn = camera.vol_min.xyz;
    let sz = camera.vol_size.xyz;
    let mx = mn + sz;
    let dimf = vec3f(dim);
    let vox = sz / dimf;
    let invVox = dimf / sz;
    let lpos = dir > vec3f(0.0);
    let lmask = abs(dir) >= vec3f(1e-6);
    let inv = select(1.0 / dir, vec3f(1e30), abs(dir) < vec3f(1e-6));
    let ta = (mn - ro) * inv;
    let tb = (mx - ro) * inv;
    let t_enter = max(max(min(ta.x, tb.x), min(ta.y, tb.y)), min(ta.z, tb.z));
    let t_exit = min(min(max(ta.x, tb.x), max(ta.y, tb.y)), max(ta.z, tb.z));
    let t_start = max(max(t_enter, t0), 0.0);
    let t_end = min(t_exit, t1);
    if (t_end <= t_start) {
        return TraceRes(vec3f(0.0), 1.0, 0u, false);
    }
    let invL = select(1.0 / dir, vec3f(0.0), abs(dir) < vec3f(1e-6));
    var t = t_start;
    var last_l0 = vec3u(0u);
    var last_l1 = vec3u(0u);
    var last_f = vec3f(0.0);

    for (var i = 0u; i < MAX_INTERVAL_ITERS; i++) {
        if (t > t_end) { break; }
        var got = false;
        var dist = EMPTY;
        var slot = 0xffffffffu;
        var fp = vec3f(0.0);
        var cell3 = vec3u(0u);
        var p = ro + dir * t;
        for (var skip = 0u; skip < MAX_CELL_SKIPS; skip++) {
            if (t > t_end) { break; }
            p = ro + dir * t;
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
            slot = select(slotS, slotD, slotD != 0xffffffffu);
            if (slot == 0xffffffffu) {
                let basef = vec3f(base3);
                let cmin = mn + (basef + vec3f(0.5)) * vox;
                let cmax = min(mn + (basef + vec3f(8.5)) * vox, mx);
                let tfar = select(vec3f(1e30), (select(cmin, cmax, lpos) - p) * invL, lmask);
                let texit = min(tfar.x, min(tfar.y, tfar.z));
                t += max(texit, 0.0) + 0.002;
                continue;
            }
            last_l0 = l0;
            last_l1 = l1;
            last_f = f;
            dist = sampleBrickField(slot, l0, l1, f);
            got = true;
            break;
        }
        if (!got) { break; }
        let d = dist;
        if (d <= HIT_EPS_BRICK) {
            let hp = ro + dir * t;
            let sgrad = sampleBrickGrad(slot, last_l0, last_l1, last_f);
            let g = vec3f(sgrad.y, sgrad.z, sgrad.w) * invVox;
            let gl = length(g);
            var n = -dir;
            if (gl > 1e-6) {
                n = g / gl;
                if (dot(n, dir) > 0.0) { n = -n; }
            }
            let mat = sampleBrickMat(slot, fp, cell3);
            return TraceRes(sourceRadianceApp(hp, n, mat), 0.0, mat, true);
        }
        let basef = vec3f(cell3 << vec3u(3u));
        let cmin = mn + (basef + vec3f(0.5)) * vox;
        let cmax = min(mn + (basef + vec3f(8.5)) * vox, mx);
        let tfar = select(vec3f(1e30), (select(cmin, cmax, lpos) - p) * invL, lmask);
        let texit = min(tfar.x, min(tfar.y, tfar.z));
        let step = max(d, MIN_STEP_BRICK);
        t += min(step, max(texit, 0.002) + 0.002);
    }
    return TraceRes(vec3f(0.0), 1.0, 0u, false);
}

fn simWeight(ppos: vec3f, pn: vec3f, cpos: vec4f, cn: vec4f, inv_tol2: f32) -> f32 {
    if (cpos.w < 0.5) { return 0.0; }
    let dv = cpos.xyz - ppos;
    let dd = dot(dv, dv);
    let dn = max(dot(pn, cn.xyz), 0.0);
    let dn2 = dn * dn;
    return exp(-dd * inv_tol2) * dn2 * dn2;
}

fn depthTol(step_px: f32, depth: f32, normal: vec3f, pos: vec3f, tanHalf: f32, fwd: vec3f) -> f32 {
    let world_per_px = 2.0 * tanHalf * max(depth, 0.1) / camera.res.y;
    let vdir = normalize(pos - camera.pos.xyz);
    let obl = clamp(abs(dot(vdir, normal)), 0.25, 1.0);
    return max(0.05, 1.25 * step_px * world_per_px / obl);
}

// Snap every cascade probe to its screen pixel and copy the primary G-buffer
// layer 0 surface (position/normal); background probes are invalid.
@compute @workgroup_size(64)
fn probePrepMain(@builtin(global_invocation_id) gid: vec3u) {
    let p = gid.x;
    if (p >= RG.dims.y) { return; }
    var ci = 0u;
    for (var k = 1u; k < RG.out.y; k = k + 1u) {
        if (p >= RC_META[k].probe_offset) { ci = k; }
    }
    let m = RC_META[ci];
    let local = p - m.probe_offset;
    let ix = local % m.w;
    let iy = local / m.w;
    let sx = m.origin_x + f32(ix) * m.step_x;
    let sy = m.origin_y + f32(iy) * m.step_y;
    let rw = i32(camera.res.x);
    let rh = i32(camera.res.y);
    let px = i32(floor(sx));
    let py = i32(floor(sy));
    let poff = RG.dims.z + p * 2u;
    if (px < 0 || py < 0 || px >= rw || py >= rh) {
        rc_buf[poff] = vec4f(0.0, 0.0, 0.0, 0.0);
        rc_buf[poff + 1u] = vec4f(0.0, 1.0, 0.0, 0.0);
        return;
    }
    let gidx = u32(px) + u32(py) * u32(camera.res.x);
    if (hitCount[gidx] == 0u) {
        rc_buf[poff] = vec4f(0.0, 0.0, 0.0, 0.0);
        rc_buf[poff + 1u] = vec4f(0.0, 1.0, 0.0, 0.0);
        return;
    }
    let base = gidx * MAX_HITS * 2u;
    let gp = gbuf[base];
    let gn = gbuf[base + 1u];
    rc_buf[poff] = vec4f(gp.xyz, 1.0);
    rc_buf[poff + 1u] = vec4f(gn.xyz, 0.0);
}

// Fill every cascade texel by tracing its world-space interval against the
// baked sparse SDF brick field from the probe's surface position.
@compute @workgroup_size(64)
fn fillMain(@builtin(global_invocation_id) gid: vec3u) {
    let idx = gid.x;
    if (idx >= RG.dims.x) { return; }
    var ci = 0u;
    for (var k = 1u; k < RG.out.y; k = k + 1u) {
        if (idx >= RC_META[k].offset) { ci = k; }
    }
    let m = RC_META[ci];
    let local = idx - m.offset;
    let d = local % m.dirs;
    let probe = local / m.dirs;
    let pidx = m.probe_offset + probe;
    let poff = RG.dims.z + pidx * 2u;
    let pp = rc_buf[poff];
    let pn = rc_buf[poff + 1u];
    if (pp.w < 0.5) {
        rc_buf[idx] = vec4f(0.0, 0.0, 0.0, 1.0);
        return;
    }
    let ia = d % m.az;
    let ip = d / m.az;
    let az = (f32(ia) + 0.5) / f32(m.az) * TAU;
    let th = (f32(ip) + 0.5) / f32(m.pol) * PI;
    let st = sin(th);
    let dir = vec3f(st * cos(az), cos(th), st * sin(az));
    // Diffuse probes only integrate the upper hemisphere around the probe
    // normal; below-horizon interval fill rays are unused by the irradiance
    // quadrature (except small normal-edge blending, accepted trade-off).
    if (dot(dir, pn.xyz) <= 0.0) {
        rc_buf[idx] = vec4f(0.0, 0.0, 0.0, 1.0);
        return;
    }
    let ro = pp.xyz + pn.xyz * PROBE_OFFSET;
    let res = traceIntervalBricks(ro, dir, m.t0, m.t1);
    rc_buf[idx] = vec4f(res.rgb, res.alpha);
}

// Merges cascade ci+1 into cascade ci in place. RG.out.z selects ci.
@compute @workgroup_size(64)
fn mergeMain(@builtin(global_invocation_id) gid: vec3u) {
    let ci = RG.out.z;
    let m = RC_META[ci];
    let nc = RC_META[ci + 1u];
    let idx = gid.x;
    if (idx >= m.w * m.h * m.dirs) { return; }
    let own_local = m.offset + idx;
    let own = rc_buf[own_local];
    if (own.a <= 0.0) { return; }
    let probe = idx / m.dirs;
    let d = idx % m.dirs;
    let pidx = m.probe_offset + probe;
    let poff = RG.dims.z + pidx * 2u;
    let pp = rc_buf[poff];
    let pn = rc_buf[poff + 1u];
    if (pp.w < 0.5) { return; }
    let ix = probe % m.w;
    let iy = probe / m.w;
    let ia = d % m.az;
    let ip = d / m.az;
    var cd0: u32;
    var cd1: u32;
    if (m.double_az == 1u) {
        cd0 = ip * nc.az + ia * 2u;
        cd1 = cd0 + 1u;
    } else {
        cd0 = (ip * 2u) * nc.az + ia;
        cd1 = cd0 + nc.az;
    }
    let fx = f32(ix) * 0.5;
    let fy = f32(iy) * 0.5;
    let x0f = floor(fx);
    let y0f = floor(fy);
    let tx = fx - x0f;
    let ty = fy - y0f;
    let x0 = u32(x0f);
    let y0 = u32(y0f);
    let x1 = min(x0 + 1u, nc.w - 1u);
    let y1 = min(y0 + 1u, nc.h - 1u);
    let fwd = normalize(camera.tar.xyz - camera.pos.xyz);
    let tanHalf = tan(clamp(camera.fov, 0.01, 3.0) * 0.5);
    let depth = max(dot(pp.xyz - camera.pos.xyz, fwd), 0.1);
    let tol = depthTol(m.step_y, depth, pn.xyz, pp.xyz, tanHalf, fwd);
    let inv_tol2 = 1.0 / (tol * tol);
    let xs = array<u32, 4>(x0, x1, x0, x1);
    let ys = array<u32, 4>(y0, y0, y1, y1);
    let bw = array<f32, 4>((1.0 - tx) * (1.0 - ty), tx * (1.0 - ty), (1.0 - tx) * ty, tx * ty);
    var wr = vec4f(0.0);
    var wsum = 0.0;
    for (var k = 0u; k < 4u; k = k + 1u) {
        let cp_ = ys[k] * nc.w + xs[k];
        let cp = nc.probe_offset + cp_;
        let cpoff = RG.dims.z + cp * 2u;
        let cpos = rc_buf[cpoff];
        if (cpos.w < 0.5) { continue; }
        let cn = rc_buf[cpoff + 1u];
        let w = bw[k] * simWeight(pp.xyz, pn.xyz, cpos, cn, inv_tol2);
        if (w > 0.0) {
            let base = nc.offset + cp_ * nc.dirs;
            let cv = (rc_buf[base + cd0] + rc_buf[base + cd1]) * 0.5;
            wr = wr + cv * w;
            wsum = wsum + w;
        }
    }
    if (wsum <= 1e-5) { return; }
    let child = wr / wsum;
    rc_buf[own_local] = vec4f(own.rgb + own.a * child.rgb, own.a * child.a);
}

fn wrapAz(x: i32, n: i32) -> u32 {
    let r = x % n;
    return u32(select(r + n, r, r >= 0));
}

fn angularSample0(probe: u32, m: CascadeMeta3, az: f32, th: f32) -> vec4f {
    let fa = az / TAU * f32(m.az) - 0.5;
    let fa0 = floor(fa);
    let ta = fa - fa0;
    let ia0 = wrapAz(i32(fa0), i32(m.az));
    let ia1 = wrapAz(i32(fa0) + 1, i32(m.az));
    let fp = th / PI * f32(m.pol) - 0.5;
    let fc = clamp(fp, 0.0, f32(m.pol - 1u));
    let ip0 = u32(floor(fc));
    let tp = fc - f32(ip0);
    let ip1 = min(ip0 + 1u, m.pol - 1u);
    let base = m.offset + probe * m.dirs;
    let c00 = rc_buf[base + ip0 * m.az + ia0];
    let c10 = rc_buf[base + ip0 * m.az + ia1];
    let c01 = rc_buf[base + ip1 * m.az + ia0];
    let c11 = rc_buf[base + ip1 * m.az + ia1];
    return mix(mix(c00, c10, ta), mix(c01, c11, ta), tp);
}

// Projects merged cascade 0 at each cascade-0 probe onto diffuse
// irradiance-ratio (1/pi) * integral L(w) max(cos(w - n), 0) dOmega.
@compute @workgroup_size(64)
fn probeIrrMain(@builtin(global_invocation_id) gid: vec3u) {
    let p = gid.x;
    let m = RC_META[0];
    if (p >= m.w * m.h) { return; }
    let poff = RG.dims.z + p * 2u;
    let pp = rc_buf[poff];
    let pn = rc_buf[poff + 1u];
    let ioff = RG.dims.w + p;
    if (pp.w < 0.5) {
        rc_buf[ioff] = vec4f(0.0, 0.0, 0.0, 0.0);
        return;
    }
    // Direct quadrature over the cascade-0 texel grid (m.dirs = az * pol):
    // one load per texel weighted by its solid angle and the probe normal.
    // Same integral as bilinear-resampling it on a 16x8 sub-grid, without the
    // 4-tap interpolation per subsample.
    let azf = f32(m.az);
    let polf = f32(m.pol);
    let base = m.offset + p * m.dirs;
    var sum = vec3f(0.0);
    for (var d = 0u; d < m.dirs; d = d + 1u) {
        let ia = d % m.az;
        let ip = d / m.az;
        let th_lo = f32(ip) / polf * PI;
        let th_hi = f32(ip + 1u) / polf * PI;
        let d_omega = (TAU / azf) * (cos(th_lo) - cos(th_hi));
        let th_c = (f32(ip) + 0.5) / polf * PI;
        let az_c = (f32(ia) + 0.5) / azf * TAU;
        let st = sin(th_c);
        let dir = vec3f(st * cos(az_c), cos(th_c), st * sin(az_c));
        let cosn = dot(dir, pn.xyz);
        if (cosn > 0.0) {
            let L = rc_buf[base + d].rgb;
            sum = sum + L * cosn * d_omega;
        }
    }
    rc_buf[ioff] = vec4f(sum / PI, 1.0);
}

// 4x4 Gaussian x depth/normal bilateral sample of cascade-0 probe irradiance
// at a full-res surface point.
fn sampleProbeIrr(pos: vec3f, n: vec3f, screen_pos: vec2f, depth: f32, tanHalf: f32, fwd: vec3f) -> vec3f {
    let m0 = RC_META[0];
    let u = vec2f(
        (screen_pos.x - m0.origin_x) / m0.step_x,
        (screen_pos.y - m0.origin_y) / m0.step_y,
    );
    let bx = i32(floor(u.x));
    let by = i32(floor(u.y));
    let tol = depthTol(m0.step_y, depth, n, pos, tanHalf, fwd);
    let inv_tol2 = 1.0 / (tol * tol);
    let inv_2s2 = 1.0 / (2.0 * 0.9 * 0.9);
    let ex = array<f32, 4>(
        exp(-(f32(bx - 1) - u.x) * (f32(bx - 1) - u.x) * inv_2s2),
        exp(-(f32(bx) - u.x) * (f32(bx) - u.x) * inv_2s2),
        exp(-(f32(bx + 1) - u.x) * (f32(bx + 1) - u.x) * inv_2s2),
        exp(-(f32(bx + 2) - u.x) * (f32(bx + 2) - u.x) * inv_2s2),
    );
    let ey = array<f32, 4>(
        exp(-(f32(by - 1) - u.y) * (f32(by - 1) - u.y) * inv_2s2),
        exp(-(f32(by) - u.y) * (f32(by) - u.y) * inv_2s2),
        exp(-(f32(by + 1) - u.y) * (f32(by + 1) - u.y) * inv_2s2),
        exp(-(f32(by + 2) - u.y) * (f32(by + 2) - u.y) * inv_2s2),
    );
    var acc = vec3f(0.0);
    var wsum = 0.0;
    var acc2 = vec3f(0.0);
    var wsum2 = 0.0;
    for (var oy = 0; oy < 4; oy = oy + 1) {
        let iy = by + oy - 1;
        if (iy < 0 || iy >= i32(m0.h)) { continue; }
        for (var ox = 0; ox < 4; ox = ox + 1) {
            let ix = bx + ox - 1;
            if (ix < 0 || ix >= i32(m0.w)) { continue; }
            let bw = ex[ox] * ey[oy];
            let pi = u32(iy) * m0.w + u32(ix);
            let cpoff = RG.dims.z + pi * 2u;
            let cpp = rc_buf[cpoff];
            if (cpp.w > 0.5) {
                let cpn = rc_buf[cpoff + 1u];
                let irr = rc_buf[RG.dims.w + pi].rgb;
                let w = bw * simWeight(pos, n, cpp, cpn, inv_tol2);
                acc = acc + irr * w;
                wsum = wsum + w;
                acc2 = acc2 + irr * bw;
                wsum2 = wsum2 + bw;
            }
        }
    }
    if (wsum > 1e-4) { return acc / wsum; }
    if (wsum2 > 1e-4) { return acc2 / wsum2; }
    return vec3f(0.0);
}

// Full-res RC indirect diffuse irradiance for G-buffer layer 0. The app
// composite multiplies this by layer-0 weight * albedo (docs/radiance-cascades-3d.md).
@compute @workgroup_size(8, 8)
fn resolveMain(@builtin(global_invocation_id) gid: vec3u) {
    let rw = u32(camera.res.x);
    let rh = u32(camera.res.y);
    if (gid.x >= rw || gid.y >= rh) { return; }
    let idx = gid.x + gid.y * rw;
    if (hitCount[idx] == 0u) {
        rcInd[idx] = vec4f(0.0, 0.0, 0.0, 1.0);
        return;
    }
    let base = idx * MAX_HITS * 2u;
    let gp = gbuf[base];
    let gn = gbuf[base + 1u];
    let pos = gp.xyz;
    let n = gn.xyz;
    let px = vec2f(f32(gid.x) + 0.5, f32(gid.y) + 0.5);
    let fwd = normalize(camera.tar.xyz - camera.pos.xyz);
    let tanHalf = tan(clamp(camera.fov, 0.01, 3.0) * 0.5);
    let depth = max(dot(pos - camera.pos.xyz, fwd), 0.1);
    let ind = sampleProbeIrr(pos, n, px, depth, tanHalf, fwd);
    rcInd[idx] = vec4f(max(ind, vec3f(0.0)), 1.0);
}
