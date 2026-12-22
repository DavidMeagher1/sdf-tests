// Specular reflection pass for every primary G-buffer hit layer.
//
// Technique references:
// - GGX / Schlick-Fresnel environment BRDF approximation (Karis, UE4 mobile
//   environment BRDF) using the material params from docs/materials.md.
// - Sparse-brick radiance interval tracer from the RC3D work (Sannikov,
//   "Radiance Cascades"; Brixelizer-style 8^3 bricks): one mirror reflection
//   ray per pixel, hit source radiance = emission + shadowed direct diffuse
//   (same cone shadow test and per-light source sizes as direct shadows).
// - Roughness is a first-pass approximation: the traced radiance is blended
//   toward the sky/environment radiance in the reflection direction by
//   roughness^2; there is no multi-ray glossy lobe or temporal accumulation
//   yet. Misses return sky radiance. Secondary reflected/indirect radiance at
//   the hit is not included (single mirror bounce).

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

struct Instr {
    centroid: vec4f,
    rotation: vec4f,
    params0: vec4f,
    params1: vec4f,
    kind: u32,
    material: u32,
    _pad: vec2u,
};

struct Material {
    albedo: vec4f,
    params: vec4f,   // metallic, roughness, specular, ior
    emission: vec4f, // rgb, strength
};

struct VolParams {
    gridDim: vec4u,
    gridMin: vec4f,
    gridSize: vec4f,
    medium: vec4f,
    tint: vec4f,
    misc: vec4f,
};

@group(0) @binding(0) var<uniform> camera: Camera;
@group(0) @binding(1) var<storage, read> program: array<Instr>;
@group(0) @binding(2) var<storage, read> materials: array<Material>;
@group(0) @binding(3) var<storage, read> volume: array<u32>;
@group(0) @binding(4) var<storage, read> tile_lists: array<u32>;
@group(0) @binding(5) var<storage, read> gbuf: array<vec4f>;
@group(0) @binding(6) var<storage, read> hitCount: array<u32>;
@group(0) @binding(7) var<storage, read_write> reflBuf: array<vec4f>;
@group(0) @binding(8) var<storage, read> volGrid: array<vec4f>;
@group(0) @binding(9) var<uniform> VP: VolParams;

const BRICK_MAP_STATIC: u32 = 317440u;
const BRICK_MAP_DYNAMIC: u32 = 350208u;
const BRICK_STRIDE: u32 = 1458u;
const K_HEADER: u32 = 11u;

const HIT_EPS_BRICK: f32 = 0.035;
const MIN_STEP_BRICK: f32 = 0.035;
const REFL_OFFSET: f32 = 0.10;
const REFL_MAX_T: f32 = 24.0;
const MAX_INTERVAL_ITERS: u32 = 128u;
const MAX_CELL_SKIPS: u32 = 128u;
const MAX_SPEC_BOUNCES: u32 = 3u;
const MIN_BOUNCE_WEIGHT: f32 = 0.05;
// Receiver importance gate (docs/reflections-perf-research.md section 3A):
// skip the trace when the receiver's reflected contribution is negligible.
// Mirrors/glossy metals/smooth dielectrics (including transparent glass
// windows) are above this; matte walls, backdrop and very rough low-F0
// dielectrics fall below and return the sky-based environment term instead.
// Layer 0 (the front surface, e.g. a reflective window pane) traces on surface
// reflectivity alone and ignores its alpha weight so transparent panes still
// mirror the scene; deeper layers use weight * surface reflectivity so
// negligible residual shells keep the environment shortcut. HIT_SHADE_MIN
// skips full direct shading for nearly transparent residual layers (emission
// + ambient kept).
const REFL_IMPORTANCE_MIN: f32 = 0.012;
const REFL_LAYER_WEIGHT_MIN: f32 = 0.006;
const HIT_SHADE_MIN: f32 = 0.006;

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

fn fresnelSchlick(cosT: f32, f0: vec3f) -> vec3f {
    let x = clamp(1.0 - cosT, 0.0, 1.0);
    let x2 = x * x;
    return f0 + (vec3f(1.0) - f0) * (x2 * x2 * x);
}

fn distributionGGX(ndh: f32, a2: f32) -> f32 {
    let d = ndh * ndh * (a2 - 1.0) + 1.0;
    return a2 / max(PI * d * d, 1e-6);
}

// Reflected hit radiance: direct PBR shading of the hit surface using the same
// model as the primary deferred shade (docs/materials.md, shader.wgsl
// shadeDeferred): Lambert diffuse on base * (1 - metallic), GGX direct
// specular with Schlick/Fresnel, shadowed/tinted direct lights via the cone
// trace, plus emission and the 0.12 diffuse ambient. Unlike the RC bounce
// source, this is not opacity-scaled: the mirror shows the lit surface (thin
// shell transmission through the hit is not continued; single mirror bounce).
fn shadeHitRadiance(p: vec3f, n: vec3f, mat: u32, V: vec3f) -> vec3f {
    let matCount = arrayLength(&materials);
    let m = materials[min(mat, matCount - 1u)];
    let base = max(m.albedo.rgb, vec3f(0.0));
    let metallic = clamp(m.params.x, 0.0, 1.0);
    let roughness = clamp(m.params.y, 0.04, 1.0);
    let specular = clamp(m.params.z, 0.0, 1.0);
    let diffuseColor = base * (1.0 - metallic);
    let f0 = mix(vec3f(0.16 * specular * specular), base, metallic);
    let emission = max(m.emission.rgb, vec3f(0.0)) * max(m.emission.a, 0.0);
    let alpha = roughness * roughness;
    let a2 = alpha * alpha;
    let rk = roughness + 1.0;
    let k = (rk * rk) / 8.0;
    let ndv = max(dot(n, V), 1e-4);
    var lit = vec3f(0.12);
    var spec = vec3f(0.0);
    let count = arrayLength(&program);
    if (count == 0u) { return diffuseColor * lit + emission; }
    let hdr = program[0];
    if (hdr.kind != K_HEADER) { return diffuseColor * lit + emission; }
    let lightStart = hdr._pad.y;
    if (lightStart > count) { return diffuseColor * lit + emission; }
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
        let ro = p + n * 0.08;
        let tint = bounceConeTint(ro, l, max_t, sharpness);
        if (max(tint.r, max(tint.g, tint.b)) <= 0.0) { continue; }
        let color = materials[min(ins.material, matCount - 1u)].albedo.rgb;
        lit += color * weight * tint;
        let H = normalize(V + l);
        let ndh = max(dot(n, H), 0.0);
        let vdh = max(dot(V, H), 0.0);
        let D = distributionGGX(ndh, a2);
        let F = fresnelSchlick(vdh, f0);
        let vis = 0.25 / max((ndv * (1.0 - k) + k) * (ndl * (1.0 - k) + k), 1e-6);
        spec += color * weight * (D * F * vis) * tint;
    }
    return diffuseColor * lit + spec + emission;
}

struct TraceRes {
    mat: u32,
    hit: bool,
    p: vec3f,
    n: vec3f,
    t: f32,
};

const ALPHA_SKIP: f32 = 0.02;

fn traceIntervalBricks(ro: vec3f, dir: vec3f, t0: f32, t1: f32, skip_mat: u32) -> TraceRes {
    let dim = camera.vol_dim.xyz;
    let bd = camera.brick_dim.xyz;
    if (dim.x == 0u || dim.y == 0u || dim.z == 0u || bd.x == 0u || bd.y == 0u || bd.z == 0u) {
        return TraceRes(0u, false, vec3f(0.0), vec3f(0.0, 1.0, 0.0), 0.0);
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
        return TraceRes(0u, false, vec3f(0.0), vec3f(0.0, 1.0, 0.0), 0.0);
    }
    let invL = select(1.0 / dir, vec3f(0.0), abs(dir) < vec3f(1e-6));
    var t = t_start;

    for (var i = 0u; i < MAX_INTERVAL_ITERS; i++) {
        if (t > t_end) { break; }
        var got = false;
        var sgrad = vec4f(EMPTY, 0.0, 0.0, 0.0);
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
            let slotS = tile_lists[BRICK_MAP_STATIC + cellIdx];
            let slotD = tile_lists[BRICK_MAP_DYNAMIC + cellIdx];
            slot = select(slotS, slotD, slotD != 0xffffffffu);
            if (slot == 0xffffffffu) {
                let basef = vec3f(cell3 << vec3u(3u));
                let cmin = mn + (basef + vec3f(0.5)) * vox;
                let cmax = min(mn + (basef + vec3f(8.5)) * vox, mx);
                let tfar = select(vec3f(1e30), (select(cmin, cmax, lpos) - p) * invL, lmask);
                let texit = min(tfar.x, min(tfar.y, tfar.z));
                t += max(texit, 0.0) + 0.002;
                continue;
            }
            let base3 = cell3 << vec3u(3u);
            let l0 = i0 - base3;
            let l1 = min(l0 + vec3u(1u), vec3u(8u));
            sgrad = sampleBrickGrad(slot, l0, l1, f);
            got = true;
            break;
        }
        if (!got) { break; }
        let d = sgrad.x;
        if (d <= HIT_EPS_BRICK) {
            let mat = sampleBrickMat(slot, fp, cell3);
            if (mat == skip_mat) {
                // Pass through the thin shell already composited without
                // tunnelling: move just across its nearest surface by a small
                // epsilon (|d| is the interior depth; d when outside).
                t += abs(d) + ALPHA_SKIP;
                continue;
            }
            let hp = ro + dir * t;
            let g = vec3f(sgrad.y, sgrad.z, sgrad.w) * invVox;
            let gl = length(g);
            var n = -dir;
            if (gl > 1e-6) {
                n = g / gl;
                if (dot(n, dir) > 0.0) { n = -n; }
            }
            return TraceRes(mat, true, hp, n, t);
        }
        let basef = vec3f(cell3 << vec3u(3u));
        let cmin = mn + (basef + vec3f(0.5)) * vox;
        let cmax = min(mn + (basef + vec3f(8.5)) * vox, mx);
        let tfar = select(vec3f(1e30), (select(cmin, cmax, lpos) - p) * invL, lmask);
        let texit = min(tfar.x, min(tfar.y, tfar.z));
        let step = max(d, MIN_STEP_BRICK);
        t += min(step, max(texit, 0.002) + 0.002);
    }
    return TraceRes(0u, false, vec3f(0.0), vec3f(0.0, 1.0, 0.0), 0.0);
}

fn skyRadiance(dir: vec3f) -> vec3f {
    return vec3f(0.05, 0.07, 0.10) * clamp(0.5 + 0.5 * dir.y, 0.0, 1.0);
}

fn sampleReflScatter(p: vec3f) -> vec3f {
    let dim = VP.gridDim.xyz;
    if (dim.x == 0u || dim.y == 0u || dim.z == 0u) { return vec3f(0.0); }
    let rel = (p - VP.gridMin.xyz) / max(VP.gridSize.xyz, vec3f(1e-4));
    if (any(rel < vec3f(0.0)) || any(rel > vec3f(1.0))) { return vec3f(0.0); }
    let dimf = vec3f(dim);
    let fp = clamp(rel * dimf - vec3f(0.5), vec3f(0.0), dimf - vec3f(1.0));
    let i0f = floor(fp);
    let i0 = vec3u(i0f);
    let i1 = min(i0 + vec3u(1u), dim - vec3u(1u));
    let f = clamp(fp - i0f, vec3f(0.0), vec3f(1.0));
    let iz0 = i0.z * dim.x * dim.y;
    let iz1 = i1.z * dim.x * dim.y;
    let iy0 = i0.y * dim.x;
    let iy1 = i1.y * dim.x;
    let c000 = volGrid[(iz0 + iy0 + i0.x) * 9u + 8u].rgb;
    let c100 = volGrid[(iz0 + iy0 + i1.x) * 9u + 8u].rgb;
    let c010 = volGrid[(iz0 + iy1 + i0.x) * 9u + 8u].rgb;
    let c110 = volGrid[(iz0 + iy1 + i1.x) * 9u + 8u].rgb;
    let c001 = volGrid[(iz1 + iy0 + i0.x) * 9u + 8u].rgb;
    let c101 = volGrid[(iz1 + iy0 + i1.x) * 9u + 8u].rgb;
    let c011 = volGrid[(iz1 + iy1 + i0.x) * 9u + 8u].rgb;
    let c111 = volGrid[(iz1 + iy1 + i1.x) * 9u + 8u].rgb;
    let d00 = mix(c000, c100, f.x);
    let d10 = mix(c010, c110, f.x);
    let d01 = mix(c001, c101, f.x);
    let d11 = mix(c011, c111, f.x);
    return mix(mix(d00, d10, f.y), mix(d01, d11, f.y), f.z);
}

// Medium single scattering along a primary reflection ray, using the
// precomputed world-space scatter source grid (root lights + emissive orbs)
// and the same homogeneous medium/extinction parameters as the direct view.
fn reflVolumetric(ro: vec3f, rd: vec3f, t_end: f32) -> vec4f {
    let density = max(VP.medium.a, 0.0);
    if (density <= 0.0 || t_end <= 0.0) { return vec4f(0.0, 0.0, 0.0, 1.0); }
    let sigmaS = density * max(VP.misc.y, 0.0);
    let sigmaT = density * max(VP.misc.x, 0.0);
    let albedo = max(VP.medium.rgb, vec3f(0.0));
    let steps = 4u;
    let dt = t_end / f32(steps);
    var trans = 1.0;
    var scatter = vec3f(0.0);
    for (var s = 0u; s < steps; s++) {
        let t = (f32(s) + 0.5) * dt;
        let src = sampleReflScatter(ro + rd * t);
        scatter += trans * albedo * sigmaS * src * dt;
        trans *= exp(-sigmaT * dt);
    }
    return vec4f(max(scatter, vec3f(0.0)), clamp(trans, 0.0, 1.0));
}

// Karis UE4 mobile environment BRDF: specular scale for F0 and roughness.
fn envBRDFApprox(f0: vec3f, roughness: f32, nov: f32) -> vec3f {
    let c0 = vec4f(-1.0, -0.0275, -0.572, 0.022);
    let c1 = vec4f(1.0, 0.0425, 1.04, -0.04);
    let r = roughness * c0 + c1;
    let a004 = min(r.x * r.x, exp2(-9.28 * nov)) * r.x + r.y;
    let ab = vec2f(-1.04, 1.04) * a004 + r.zw;
    return f0 * ab.x + vec3f(ab.y);
}

fn selectLayerReceiver(fullW: u32, fullH: u32, x0: u32, y0: u32, layer: u32) -> u32 {
    if (layer == 0u) {
        let px = min(x0, fullW - 1u);
        let py = min(y0, fullH - 1u);
        let pidx = px + py * fullW;
        if (hitCount[pidx] > 0u) { return pidx; }
        return 0xffffffffu;
    }
    let ro = camera.pos.xyz;
    var best = 0xffffffffu;
    // Deeper translucent layers: prefer centered 2x2 pixels (minimise
    // foreground bleed at silhouettes), else any valid outer pixel, nearest
    // depth within the ring (same representative rule as halfPrepMain).
    for (var ring = 0u; ring < 2u && best == 0xffffffffu; ring++) {
        let lo = select(0u, 1u, ring == 0u);
        let hi = select(4u, 3u, ring == 0u);
        var bestHere = 1e9;
        for (var sy = lo; sy < hi; sy++) {
            for (var sx = lo; sx < hi; sx++) {
                let px = x0 + sx;
                let py = y0 + sy;
                if (px >= fullW || py >= fullH) { continue; }
                let pidx = px + py * fullW;
                if (layer >= hitCount[pidx]) { continue; }
                let pbase = pidx * MAX_HITS * 2u + layer * 2u;
                let depth = length(gbuf[pbase].xyz - ro);
                if (best == 0xffffffffu || depth < bestHere) {
                    best = pidx;
                    bestHere = depth;
                }
            }
        }
    }
    return best;
}

@compute @workgroup_size(8, 8, 1)
fn reflMain(@builtin(global_invocation_id) gid: vec3u) {
    // Quarter-resolution reflection pass, one dispatch layer per primary
    // G-buffer layer (accepted quality trade-off for fps): one ray per 4x4
    // block/layer, with gid.z selecting the receiver layer so layers run in
    // parallel instead of serialising inside one thread. Layer 0 keeps the
    // block's top-left primary receiver; deeper layers pick a block
    // representative so surfaces seen through transparent objects still
    // receive reflections. comp.wgsl resolves each layer with a receiver-aware
    // bilateral filter. Each layer quarter-texel writes three vec4 records:
    // (radiance.rgb, 1 = active / 0 = no receiver in block), (receiver pos, 0),
    // (receiver normal.xyz, material bits) so the full-res resolve reads
    // contiguous receiver data instead of random G-buffer pixels.
    let fullW = u32(camera.res.x);
    let fullH = u32(camera.res.y);
    let rw = (fullW + 3u) / 4u;
    let rh = (fullH + 3u) / 4u;
    if (gid.x >= rw || gid.y >= rh) { return; }
    let idx = gid.x + gid.y * rw;
    let layerSize = rw * rh;
    let x0 = gid.x * 4u;
    let y0 = gid.y * 4u;
    let matCount = arrayLength(&materials);
    let rl = gid.z;
    if (rl < MAX_HITS) {
        let outIdx = (rl * layerSize + idx) * 3u;
        let receiver = selectLayerReceiver(fullW, fullH, x0, y0, rl);
        if (receiver == 0xffffffffu) {
            reflBuf[outIdx] = vec4f(0.0, 0.0, 0.0, 0.0);
            return;
        }
        let base = receiver * MAX_HITS * 2u + rl * 2u;
        let gp = gbuf[base];
        let gn = gbuf[base + 1u];
        let pos = gp.xyz;
        let mat = bitcast<u32>(gn.w);
        let m = materials[min(mat, matCount - 1u)];
        let baseCol = max(m.albedo.rgb, vec3f(0.0));
        let metallic = clamp(m.params.x, 0.0, 1.0);
        let roughness = clamp(m.params.y, 0.04, 1.0);
        let specular = clamp(m.params.z, 0.0, 1.0);
        let f0 = mix(vec3f(0.16 * specular * specular), baseCol, metallic);
        let n = normalize(gn.xyz);
        reflBuf[outIdx + 1u] = vec4f(pos, 0.0);
        reflBuf[outIdx + 2u] = vec4f(n, bitcast<f32>(mat));
        let V = normalize(camera.pos.xyz - pos);
        let nov = clamp(dot(n, V), 0.001, 1.0);
        let R = reflect(-V, n);
        let ro = pos + n * REFL_OFFSET;
        let sky = skyRadiance(R);
        let blur0 = clamp(roughness * roughness * 0.85, 0.0, 0.85);
        let fenv0 = max(envBRDFApprox(f0, roughness, nov), vec3f(0.0));
        let surfImp = max(fenv0.r, max(fenv0.g, fenv0.b)) * (1.0 - blur0);
        let gate = select(surfImp * gp.w, surfImp, rl == 0u);
        if (gate < REFL_IMPORTANCE_MIN || gp.w < REFL_LAYER_WEIGHT_MIN) {
            // Cheap environment approximation for matte/low-F0 receivers and
            // nearly invisible residual layers; layer alpha is applied by
            // comp.wgsl. Transparent reflective panes still trace below.
            reflBuf[outIdx] = vec4f(fenv0 * sky, 1.0);
            return;
        }
        // World-space bounce loop (recursive camera-ray model, unrolled since WGSL
        // has no recursion): every reflection ray does the same job as the primary
        // ray - alpha thin-shell trace, direct PBR shading, emission and ambient -
        // and may spawn one specular child ray weighted by its env BRDF. Specular
        // bounces are capped at MAX_SPEC_BOUNCES (the primary reflection counts as
        // bounce 1) and cut off when the child throughput drops below
        // MIN_BOUNCE_WEIGHT. Translucent layers along a ray do not consume a
        // bounce. RC indirect is still not sampled at secondary hits (the app RC
        // probes are screen-space anchored to primary G-buffer surfaces).
        var radiance = vec3f(0.0);
        var ray_o = ro;
        var ray_d = R;
        var throughput = vec3f(1.0);
        var fogEndT = REFL_MAX_T;
        for (var bounce = 0u; bounce < MAX_SPEC_BOUNCES; bounce++) {
            var trans = 1.0;
            var t0 = 0.0;
            var skipMat = 0xffffffffu;
            var open = true;
            var child_weight = 0.0;
            var child_o = vec3f(0.0);
            var child_d = vec3f(0.0);
            var child_tp = vec3f(0.0);
            for (var layer = 0u; layer < MAX_HITS; layer++) {
                let hit = traceIntervalBricks(ray_o, ray_d, t0, REFL_MAX_T, skipMat);
                if (!hit.hit) {
                    radiance += throughput * trans * skyRadiance(ray_d);
                    if (bounce == 0u) { fogEndT = REFL_MAX_T; }
                    open = false;
                    break;
                }
                if (bounce == 0u) { fogEndT = hit.t; }
                let hm = materials[min(hit.mat, matCount - 1u)];
                let hop = clamp(hm.albedo.a, 0.0, 1.0);
                let wgt = throughput * trans * hop;
                let hbase = max(hm.albedo.rgb, vec3f(0.0));
                let hmetal = clamp(hm.params.x, 0.0, 1.0);
                let hem = max(hm.emission.rgb, vec3f(0.0)) * max(hm.emission.a, 0.0);
                let wmax = max(wgt.r, max(wgt.g, wgt.b));
                var surf = hem + hbase * (1.0 - hmetal) * 0.12;
                if (wmax >= HIT_SHADE_MIN) {
                    surf = shadeHitRadiance(hit.p, hit.n, hit.mat, -ray_d);
                }
                radiance += wgt * surf;

                let hrough = clamp(hm.params.y, 0.04, 1.0);
                let hspec = clamp(hm.params.z, 0.0, 1.0);
                let hf0 = mix(vec3f(0.16 * hspec * hspec), hbase, hmetal);
                let hnov = clamp(dot(hit.n, -ray_d), 0.001, 1.0);
                let fenv_h = max(envBRDFApprox(hf0, hrough, hnov), vec3f(0.0));
                let child_tp_h = wgt * fenv_h;
                let cw = max(child_tp_h.r, max(child_tp_h.g, child_tp_h.b));
                if (cw > child_weight) {
                    child_weight = cw;
                    child_o = hit.p + hit.n * REFL_OFFSET;
                    child_d = reflect(ray_d, hit.n);
                    child_tp = child_tp_h;
                }

                trans *= (1.0 - hop);
                if (trans < 0.01 || hop >= 0.99) {
                    open = false;
                    break;
                }
                t0 = hit.t + 0.005;
                skipMat = hit.mat;
            }
            if (open) {
                radiance += throughput * trans * skyRadiance(ray_d);
            }
            if (child_weight < MIN_BOUNCE_WEIGHT || bounce + 1u >= MAX_SPEC_BOUNCES) { break; }
            ray_o = child_o;
            ray_d = child_d;
            throughput = child_tp;
        }
        if (VP.medium.a > 0.0) {
            let fog = reflVolumetric(ro, R, min(fogEndT, REFL_MAX_T));
            radiance = radiance * fog.a + fog.rgb;
        }
        // Roughness approximation: blend the mirror trace toward sky radiance in
        // the reflection direction (no multi-ray glossy lobe yet).
        radiance = mix(radiance, sky, blur0);
        reflBuf[outIdx] = vec4f(max(fenv0 * radiance, vec3f(0.0)), 1.0);
    }
}
