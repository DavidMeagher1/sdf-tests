// Volumetric lighting pass (world-space tinted light transmittance grid +
// quarter-res screen-space single-scattering ray march).
//
// Technique references:
// - Froxel / low-resolution volumetric integration and depth-aware upsample
//   (Unreal Engine volumetric fog; Frostbite volumetrics): integrate
//   single-scattering along view rays at reduced resolution, composite at
//   full resolution. Here the per-pixel integral is evaluated in volMain at
//   1/4 screen resolution and resolved by comp.wgsl.
// - Sparse-brick SDF ray marching for light transmittance (Claybook / UE
//   distance-field shadows, same tracer as refl.wgsl/rc.wgsl).
// - Per-occluder RGB tint through translucent shells follows the existing
//   thin-shell shadow contract: transmittance *= (1 - alpha) * mix(1, albedo,
//   alpha * tintGain), with tintGain = 1 matching surfaceTint() in
//   shader.wgsl/refl.wgsl; tintGain > 1 is the stronger tuning mode.
// - Henyey-Greenstein phase function for directional scattering.

const PI: f32 = 3.14159265359;
const EMPTY: f32 = 1e9;
const MAX_VOL_LIGHTS: u32 = 8u;
const MAX_VOL_EMITTERS: u32 = 24u;
const VOL_GRID_STRIDE: u32 = 9u;
const GRID_SCATTER_SLOT: u32 = 8u;
const INV_4PI: f32 = 0.07957747;
const VOL_STEPS: u32 = 20u;
const VOL_SHADOW_STEPS: u32 = 16u;
const MAX_CELL_SKIPS: u32 = 128u;
const SHADOW_SHARPNESS_MIN: f32 = 0.25;
const SHADOW_SHARPNESS_MAX: f32 = 128.0;
const MAX_HITS: u32 = 6u;

const BRICK_MAP_STATIC: u32 = 317440u;
const BRICK_MAP_DYNAMIC: u32 = 350208u;
const BRICK_STRIDE: u32 = 1458u;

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

struct Material {
    albedo: vec4f,
    params: vec4f,
    emission: vec4f,
};

struct VolLight {
    posDir: vec4f,
    color: vec4f,
    params: vec4f,
};

struct VolEmitter {
    posRadius: vec4f,
    color: vec4f,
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
@group(0) @binding(1) var<storage, read> volLights: array<VolLight>;
@group(0) @binding(2) var<storage, read> materials: array<Material>;
@group(0) @binding(3) var<storage, read> volume: array<u32>;
@group(0) @binding(4) var<storage, read> tile_lists: array<u32>;
@group(0) @binding(5) var<storage, read> gbuf: array<vec4f>;
@group(0) @binding(6) var<storage, read_write> volGrid: array<vec4f>;
@group(0) @binding(7) var<storage, read_write> volBuf: array<vec4f>;
@group(0) @binding(8) var<storage, read> volEmitters: array<VolEmitter>;
@group(0) @binding(9) var<uniform> VP: VolParams;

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

fn volTint(mat: u32, gain: f32) -> vec3f {
    let matCount = arrayLength(&materials);
    let m = materials[min(mat, matCount - 1u)];
    let a = clamp(m.albedo.a, 0.0, 1.0);
    if (a < 0.99) {
        let base = max(m.albedo.rgb, vec3f(0.0));
        let t = mix(vec3f(1.0), base, clamp(a * gain, 0.0, 1.0));
        return (1.0 - a) * t;
    }
    return vec3f(0.0);
}

fn coneSharpness(isDir: bool, dist: f32, sourceSize: f32) -> f32 {
    var k = SHADOW_SHARPNESS_MAX;
    if (isDir) {
        let angle = clamp(sourceSize, 0.002, 1.2);
        k = 1.0 / tan(angle);
    } else {
        k = dist / max(sourceSize, 0.002);
    }
    return clamp(k, SHADOW_SHARPNESS_MIN, SHADOW_SHARPNESS_MAX);
}

fn bounceConeTint(ro: vec3f, l: vec3f, max_t: f32, sharpness: f32, gain: f32) -> vec3f {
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
    for (var i = 0u; i < VOL_SHADOW_STEPS; i++) {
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
            acc = cur_base * mix(vec3f(1.0), volTint(mat, gain), clamp(cur_occ, 0.0, 1.0));
            if (max(acc.r, max(acc.g, acc.b)) <= 0.0) { break; }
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

fn hgPhase(cosTheta: f32, g: f32) -> f32 {
    let g2 = g * g;
    let denom = max(1.0 + g2 - 2.0 * g * cosTheta, 1e-4);
    return (1.0 - g2) / (4.0 * PI * denom * sqrt(denom));
}

fn sampleVolGrid(p: vec3f, slot: u32) -> vec3f {
    let dim = VP.gridDim.xyz;
    if (dim.x == 0u || dim.y == 0u || dim.z == 0u) { return vec3f(1.0); }
    let rel = (p - VP.gridMin.xyz) / max(VP.gridSize.xyz, vec3f(1e-4));
    if (any(rel < vec3f(0.0)) || any(rel > vec3f(1.0))) { return vec3f(1.0); }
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
    let c000 = volGrid[(iz0 + iy0 + i0.x) * VOL_GRID_STRIDE + slot].rgb;
    let c100 = volGrid[(iz0 + iy0 + i1.x) * VOL_GRID_STRIDE + slot].rgb;
    let c010 = volGrid[(iz0 + iy1 + i0.x) * VOL_GRID_STRIDE + slot].rgb;
    let c110 = volGrid[(iz0 + iy1 + i1.x) * VOL_GRID_STRIDE + slot].rgb;
    let c001 = volGrid[(iz1 + iy0 + i0.x) * VOL_GRID_STRIDE + slot].rgb;
    let c101 = volGrid[(iz1 + iy0 + i1.x) * VOL_GRID_STRIDE + slot].rgb;
    let c011 = volGrid[(iz1 + iy1 + i0.x) * VOL_GRID_STRIDE + slot].rgb;
    let c111 = volGrid[(iz1 + iy1 + i1.x) * VOL_GRID_STRIDE + slot].rgb;
    let d00 = mix(c000, c100, f.x);
    let d10 = mix(c010, c110, f.x);
    let d01 = mix(c001, c101, f.x);
    let d11 = mix(c011, c111, f.x);
    return mix(mix(d00, d10, f.y), mix(d01, d11, f.y), f.z);
}

// World-space light transmittance/tint grid: one RGB value per cell per light.
@compute @workgroup_size(64)
fn volGridMain(@builtin(global_invocation_id) gid: vec3u) {
    let dim = VP.gridDim.xyz;
    let cellCount = dim.x * dim.y * dim.z;
    let cell = gid.x;
    if (cell >= cellCount) { return; }
    let dimf = vec3f(dim);
    let cx = u32(cell) % dim.x;
    let cy = (u32(cell) / dim.x) % dim.y;
    let cz = u32(cell) / (dim.x * dim.y);
    let p = VP.gridMin.xyz + (vec3f(f32(cx), f32(cy), f32(cz)) + vec3f(0.5)) / dimf * VP.gridSize.xyz;
    let lightCount = min(VP.gridDim.w, MAX_VOL_LIGHTS);
    let gain = VP.tint.x;
    let slotBase = cell * VOL_GRID_STRIDE;
    var source = vec3f(0.0);
    for (var i = 0u; i < lightCount; i++) {
        let light = volLights[i];
        let isDir = light.posDir.w > 0.5;
        var l: vec3f;
        var max_t: f32;
        var dist: f32;
        var att = 1.0;
        var lightInRange = true;
        if (isDir) {
            l = normalize(light.posDir.xyz);
            max_t = light.params.x;
            dist = 1.0;
        } else {
            let to = light.posDir.xyz - p;
            dist = length(to);
            l = to / max(dist, 1e-4);
            max_t = min(dist, light.params.x);
            let w = clamp(1.0 - dist * light.color.w, 0.0, 1.0);
            att = w * w / max(dist * dist + 0.25, 0.01);
            if (att <= 0.0) { lightInRange = false; }
        }
        if (!lightInRange) {
            volGrid[slotBase + i] = vec4f(1.0, 0.0, 0.0, 0.0);
            continue;
        }
        let sharpness = coneSharpness(isDir, dist, light.params.y);
        let t = bounceConeTint(p, l, max_t, sharpness, gain);
        volGrid[slotBase + i] = vec4f(max(t, vec3f(0.0)), 1.0);
        // Direction-independent single-scatter source used by reflection
        // rays (mirror/metal reflections integrate the medium along the
        // reflected path without re-evaluating every light there).
        source += light.color.rgb * att * max(t, vec3f(0.0)) * INV_4PI;
    }
    let emitCount = min(u32(max(VP.gridSize.w, 0.0)), MAX_VOL_EMITTERS);
    let emitScale = max(VP.tint.y, 0.0);
    if (emitCount > 0u) {
        for (var e = 0u; e < emitCount; e++) {
            let em = volEmitters[e];
            let d = em.posRadius.xyz - p;
            let d2 = dot(d, d);
            let r = max(em.posRadius.w, 1e-3);
            let att = (r * r) / max(d2 + r * r, 1e-4);
            source += em.color.rgb * (emitScale * att * INV_4PI);
        }
    }
    volGrid[slotBase + GRID_SCATTER_SLOT] = vec4f(max(source, vec3f(0.0)), 0.0);
}

// Screen-space low-res volume: integrate single scattering along the camera ray
// to the first opaque/closed surface (or the medium range) and store
// (in-scattered radiance, view transmittance).
@compute @workgroup_size(8, 8, 1)
fn volMain(@builtin(global_invocation_id) gid: vec3u) {
    let fullW = u32(camera.res.x);
    let fullH = u32(camera.res.y);
    let vw = (fullW + 3u) / 4u;
    let vh = (fullH + 3u) / 4u;
    if (gid.x >= vw || gid.y >= vh) { return; }
    let idx = gid.x + gid.y * vw;
    let px = min(gid.x * 4u + 2u, fullW - 1u);
    let py = min(gid.y * 4u + 2u, fullH - 1u);
    let pix = px + py * fullW;

    let fragCoord = vec2f(f32(px) + 0.5, f32(py) + 0.5);
    let uv = (fragCoord / camera.res) * 2.0 - vec2f(1.0);
    let aspect = camera.res.x / camera.res.y;
    let screen = vec2f(uv.x * aspect, -uv.y);
    let ro = camera.pos.xyz;
    let forward = normalize(camera.tar.xyz - ro);
    let right = normalize(cross(forward, vec3f(0.0, 1.0, 0.0)));
    let up = cross(right, forward);
    let fov = clamp(camera.fov, 0.01, 3.0);
    let tanHalfFov = tan(fov * 0.5);
    let rd = normalize(forward + screen.x * tanHalfFov * right + screen.y * tanHalfFov * up);

    // Stop at the first opaque/closed hit in the primary layers; translucent
    // front surfaces do not truncate the medium, and background pixels march
    // the full medium range.
    var t_far = VP.gridMin.w;
    let base = pix * MAX_HITS * 2u;
    var sumW = 0.0;
    var viewTint = vec3f(1.0);
    let tintGain = VP.tint.x;
    for (var k = 0u; k < MAX_HITS; k++) {
        let a = gbuf[base + k * 2u];
        if (a.w <= 0.0) { break; }
        sumW += a.w;
        if (sumW >= 0.99) {
            t_far = min(t_far, max(length(a.xyz - ro), 0.05));
            break;
        }
        // Translucent layers along the view ray tint the light scattered
        // behind them (same per-material tint rule as the light path).
        let b = gbuf[base + k * 2u + 1u];
        viewTint *= volTint(bitcast<u32>(b.w), tintGain);
    }

    let near = max(VP.misc.z, 0.02);
    let dt = max(t_far - near, 0.0) / f32(VOL_STEPS);
    let density = max(VP.medium.a, 0.0);
    let sigmaS = density * VP.misc.y;
    let sigmaT = density * VP.misc.x;
    let albedo = max(VP.medium.rgb, vec3f(0.0));
    let g = clamp(VP.tint.z, -0.9, 0.9);
    let lightCount = min(VP.gridDim.w, MAX_VOL_LIGHTS);
    let emitCount = min(u32(max(VP.gridSize.w, 0.0)), MAX_VOL_EMITTERS);
    let emitScale = max(VP.tint.y, 0.0);

    var trans = 1.0;
    var scatter = vec3f(0.0);
    if (dt > 0.0 && density > 0.0) {
        for (var s = 0u; s < VOL_STEPS; s++) {
            let t = near + (f32(s) + 0.5) * dt;
            let p = ro + rd * t;
            var lit = vec3f(0.0);
            for (var i = 0u; i < lightCount; i++) {
                let light = volLights[i];
                let isDir = light.posDir.w > 0.5;
                var l: vec3f;
                var att = 1.0;
                if (isDir) {
                    l = normalize(light.posDir.xyz);
                } else {
                    let to = light.posDir.xyz - p;
                    let dist = length(to);
                    l = to / max(dist, 1e-4);
                    let w = clamp(1.0 - dist * light.color.w, 0.0, 1.0);
                    att = w * w / max(dist * dist + 0.25, 0.01);
                }
                let phase = hgPhase(dot(l, rd), g);
                let tr = sampleVolGrid(p, i);
                lit += light.color.rgb * att * tr * phase;
            }
            if (emitCount > 0u) {
                for (var e = 0u; e < emitCount; e++) {
                    let em = volEmitters[e];
                    let d = em.posRadius.xyz - p;
                    let d2 = dot(d, d);
                    let r = max(em.posRadius.w, 1e-3);
                    let att = (r * r) / max(d2 + r * r, 1e-4);
                    let l = d / max(sqrt(d2), 1e-4);
                    let phase = hgPhase(dot(l, rd), g);
                    lit += em.color.rgb * (emitScale * att * phase);
                }
            }
            scatter += trans * albedo * sigmaS * lit * dt;
            trans *= exp(-sigmaT * dt);
            if (trans < 0.01) { trans = 0.0; break; }
        }
    }
    scatter *= viewTint;
    volBuf[idx] = vec4f(max(scatter, vec3f(0.0)), clamp(trans, 0.0, 1.0));
}
