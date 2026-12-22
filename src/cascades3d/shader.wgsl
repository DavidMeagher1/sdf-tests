// 3D screenspace Radiance Cascades lab shader.
// References: Sannikov, "Radiance Cascades" (screen-space probes with
// world-space radiance intervals; cascade scaling dp ~ 2^i, d_omega ~ 1/2^i,
// t_i ~ 2^i); Freeman et al., "Holographic Radiance Cascades for 2D Global
// Illumination" (arXiv:2505.02041); Freeman et al., "Split Radiance Cascades"
// (arXiv:2607.20384). Probes live on a screen grid anchored to the G-buffer
// surface, store world-space radiance intervals as (radiance.rgb,
// transparency) over full-sphere latitude/longitude directions, and combine
// short intervals instead of tracing long rays once per pixel. Indices are
// merged front-to-back down to cascade 0, projected to per-probe diffuse
// irradiance, and bilaterally upsampled to pixels.

const PI: f32 = 3.14159265359;
const TAU: f32 = 6.28318530718;

struct Globals {
    res: vec4f,       // res.x, res.y, time, exposure
    cam_pos: vec4f,   // pos.xyz, tan_half_fov
    cam_right: vec4f, // right.xyz, pad
    cam_up: vec4f,    // up.xyz, pad
    cam_fwd: vec4f,   // fwd.xyz, pad
    counts: vec4u,    // prim_count, levels, total_texels, total_probes
    flags: vec4u,     // view_mode, mode (0 rc / 1 ref), ref_samples, ref_spp
    sun: vec4f,       // sun color.rgb, intensity
    sun_dir: vec4f,   // direction toward sun xyz, pad
    misc: vec4u,      // active_cascade (merge), ref_sample_base, pad, pad
};

@group(0) @binding(0) var<uniform> G: Globals;

struct Prim3 {
    kind: u32,        // 0 sphere add, 1 rounded box add, 2 sphere cut
    mat: u32,
    pad0: u32,
    pad1: u32,
    center: vec4f,
    params: vec4f,    // sphere/cut: x=radius; box: xyz=half, w=round
};

struct Mat3 {
    albedo: vec4f,
    emission: vec4f,
};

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

struct SceneData {
    prims: array<Prim3, 16>,
    materials: array<Mat3, 10>,
    chains: array<CascadeMeta3, 8>,
};

@group(0) @binding(1) var<uniform> S: SceneData;
@group(0) @binding(2) var<storage, read_write> cascades: array<vec4f>;
@group(0) @binding(3) var<storage, read_write> probe_data: array<vec4f>;
@group(0) @binding(4) var<storage, read_write> probe_irr: array<vec4f>;
@group(0) @binding(5) var<storage, read_write> gbuf: array<vec4f>;
@group(0) @binding(6) var<storage, read_write> outRc: array<vec4f>;
@group(0) @binding(7) var<storage, read_write> outRef: array<vec4f>;
@group(0) @binding(8) var<storage, read_write> refAcc: array<vec4f>;
@group(0) @binding(9) var<storage, read> outRcFrag: array<vec4f>;
@group(0) @binding(10) var<storage, read> outRefFrag: array<vec4f>;

const HIT_EPS: f32 = 0.002;
const MIN_STEP: f32 = 0.002;
const INTERVAL_STEPS: u32 = 80u;
const SHADOW_STEPS: u32 = 32u;
const RAYCAST_STEPS: u32 = 128u;
const SHADOW_MAX_T: f32 = 14.0;
const SUN_BIAS: f32 = 0.012;
const PROBE_OFFSET: f32 = 0.004;

struct MapRes {
    d: f32,
    mat: u32,
};

fn primDist(p: vec3f, pr: Prim3) -> f32 {
    if (pr.kind == 0u || pr.kind == 2u) {
        return length(p - pr.center.xyz) - pr.params.x;
    }
    let q = abs(p - pr.center.xyz) - pr.params.xyz + pr.params.w;
    return length(max(q, vec3f(0.0))) + min(max(q.x, max(q.y, q.z)), 0.0) - pr.params.w;
}

fn mapInfo3(p: vec3f) -> MapRes {
    var d = 1e9;
    var cut = 1e9;
    var mat = 0u;
    var cut_mat = 0u;
    let n = G.counts.x;
    for (var i = 0u; i < n; i = i + 1u) {
        let pr = S.prims[i];
        let di = primDist(p, pr);
        if (pr.kind == 2u) {
            if (di < cut) {
                cut = di;
                cut_mat = pr.mat;
            }
        } else if (di < d) {
            d = di;
            mat = pr.mat;
        }
    }
    let cut_d = -cut;
    if (cut_d > d) {
        return MapRes(cut_d, cut_mat);
    }
    return MapRes(d, mat);
}

fn map3(p: vec3f) -> f32 {
    var d = 1e9;
    var cut = 1e9;
    let n = G.counts.x;
    for (var i = 0u; i < n; i = i + 1u) {
        let pr = S.prims[i];
        let di = primDist(p, pr);
        if (pr.kind == 2u) {
            cut = min(cut, di);
        } else {
            d = min(d, di);
        }
    }
    return max(d, -cut);
}

fn normalAt3(p: vec3f) -> vec3f {
    let e = 0.002;
    let k0 = vec3f(1.0, -1.0, -1.0);
    let k1 = vec3f(-1.0, -1.0, 1.0);
    let k2 = vec3f(-1.0, 1.0, -1.0);
    let k3 = vec3f(1.0, 1.0, 1.0);
    let g = k0 * map3(p + k0 * e) + k1 * map3(p + k1 * e) + k2 * map3(p + k2 * e) + k3 * map3(p + k3 * e);
    let l = length(g);
    if (l < 1e-6) {
        return vec3f(0.0, 1.0, 0.0);
    }
    return g / l;
}

fn sunVisible3(p: vec3f, n: vec3f) -> f32 {
    let dir = G.sun_dir.xyz;
    let ro = p + n * SUN_BIAS;
    var t = 0.0;
    for (var i = 0u; i < SHADOW_STEPS; i = i + 1u) {
        let d = map3(ro + dir * t);
        if (d < 0.0015) {
            return 0.0;
        }
        t += max(d, 0.004);
        if (t > SHADOW_MAX_T) {
            break;
        }
    }
    return 1.0;
}

fn sourceRadiance3(p: vec3f, n: vec3f, mat: u32) -> vec3f {
    let m = S.materials[mat];
    var L = m.emission.rgb;
    let ndl = max(dot(n, G.sun_dir.xyz), 0.0);
    if (ndl > 0.0) {
        L = L + m.albedo.rgb * G.sun.rgb * G.sun.w * ndl * sunVisible3(p, n);
    }
    return L;
}

// Traces the world-space radiance interval [t0, t1] from ro along dir.
// Returns (radiance.rgb, transparency); opaque hit -> alpha 0.
fn traceInterval3(ro: vec3f, dir: vec3f, t0: f32, t1: f32) -> vec4f {
    var t = t0;
    var d = map3(ro + dir * t);
    for (var i = 0u; i < INTERVAL_STEPS; i = i + 1u) {
        if (d <= HIT_EPS) {
            let hp = ro + dir * t;
            let n = normalAt3(hp);
            let mr = mapInfo3(hp);
            let L = sourceRadiance3(hp, n, mr.mat);
            return vec4f(L, 0.0);
        }
        if (t + d >= t1) {
            break;
        }
        t += max(d, MIN_STEP);
        if (t >= t1) {
            break;
        }
        d = map3(ro + dir * t);
    }
    return vec4f(0.0, 0.0, 0.0, 1.0);
}

// First-hit raycast: returns (pos.xyz, t) with w = -1 on miss.
fn raycast3(ro: vec3f, rd: vec3f, tmax: f32) -> vec4f {
    var t = 0.0;
    var d = map3(ro);
    for (var i = 0u; i < RAYCAST_STEPS; i = i + 1u) {
        if (d <= HIT_EPS) {
            return vec4f(ro + rd * t, t);
        }
        t += max(d, MIN_STEP);
        if (t >= tmax) {
            break;
        }
        d = map3(ro + rd * t);
    }
    return vec4f(0.0, 0.0, 0.0, -1.0);
}

fn cameraRay(px: vec2f) -> vec3f {
    let aspect = G.res.x / G.res.y;
    let ndc = vec2f(px.x / G.res.x * 2.0 - 1.0, 1.0 - px.y / G.res.y * 2.0);
    return normalize(
        G.cam_fwd.xyz
        + G.cam_right.xyz * (ndc.x * aspect * G.cam_pos.w)
        + G.cam_up.xyz * (ndc.y * G.cam_pos.w)
    );
}

fn bgColor(rd: vec3f) -> vec3f {
    let t = clamp(rd.y * 0.5 + 0.5, 0.0, 1.0);
    return mix(vec3f(0.012, 0.016, 0.032), vec3f(0.060, 0.080, 0.150), t);
}

fn simWeight(ppos: vec3f, pn: vec3f, cpos: vec4f, cn: vec4f, tol: f32) -> f32 {
    if (cpos.w < 0.5) {
        return 0.0;
    }
    let dv = cpos.xyz - ppos;
    let dd = dot(dv, dv);
    let dn = max(dot(pn, cn.xyz), 0.0);
    let dn2 = dn * dn;
    return exp(-dd / (tol * tol)) * dn2 * dn2;
}

// World-space tolerance for "same surface" between neighboring screen probes.
// Scales with depth and view obliquity: at grazing angles neighboring pixels
// are much farther apart on the surface than the depth-only pixel footprint.
fn depthTol(step_px: f32, depth: f32, normal: vec3f, pos: vec3f) -> f32 {
    let world_per_px = 2.0 * G.cam_pos.w * max(depth, 0.1) / G.res.y;
    let vdir = normalize(pos - G.cam_pos.xyz);
    let obl = clamp(abs(dot(vdir, normal)), 0.25, 1.0);
    return max(0.03, 1.25 * step_px * world_per_px / obl);
}

// Primary visibility: full-res analytic raymarch into the G-buffer.
@compute @workgroup_size(8, 8)
fn primaryMain(@builtin(global_invocation_id) gid: vec3u) {
    let rw = u32(G.res.x);
    let rh = u32(G.res.y);
    if (gid.x >= rw || gid.y >= rh) {
        return;
    }
    let idx = gid.x + gid.y * rw;
    let rd = cameraRay(vec2f(f32(gid.x) + 0.5, f32(gid.y) + 0.5));
    let hit = raycast3(G.cam_pos.xyz, rd, 40.0);
    if (hit.w < 0.0) {
        gbuf[2u * idx] = vec4f(0.0, 0.0, 0.0, 0.0);
        gbuf[2u * idx + 1u] = vec4f(0.0, 1.0, 0.0, 0.0);
        return;
    }
    let n = normalAt3(hit.xyz);
    let mr = mapInfo3(hit.xyz);
    gbuf[2u * idx] = vec4f(hit.xyz, 1.0);
    gbuf[2u * idx + 1u] = vec4f(n, f32(mr.mat));
}

// Snap every cascade probe to its screen position and copy the G-buffer
// surface position / normal there. Background probes are marked invalid.
@compute @workgroup_size(64)
fn probePrepMain(@builtin(global_invocation_id) gid: vec3u) {
    let p = gid.x;
    if (p >= G.counts.w) {
        return;
    }
    var ci = 0u;
    for (var k = 1u; k < G.counts.y; k = k + 1u) {
        if (p >= S.chains[k].probe_offset) {
            ci = k;
        }
    }
    let m = S.chains[ci];
    let local = p - m.probe_offset;
    let ix = local % m.w;
    let iy = local / m.w;
    let sx = m.origin_x + f32(ix) * m.step_x;
    let sy = m.origin_y + f32(iy) * m.step_y;
    let rw = i32(G.res.x);
    let rh = i32(G.res.y);
    let px = i32(floor(sx));
    let py = i32(floor(sy));
    if (px < 0 || py < 0 || px >= rw || py >= rh) {
        probe_data[2u * p] = vec4f(0.0, 0.0, 0.0, 0.0);
        probe_data[2u * p + 1u] = vec4f(0.0, 1.0, 0.0, 0.0);
        return;
    }
    let gidx = u32(px) + u32(py) * u32(G.res.x);
    let gp = gbuf[2u * gidx];
    let gn = gbuf[2u * gidx + 1u];
    if (gp.w > 0.5) {
        probe_data[2u * p] = vec4f(gp.xyz, 1.0);
        probe_data[2u * p + 1u] = vec4f(gn.xyz, 0.0);
    } else {
        probe_data[2u * p] = vec4f(0.0, 0.0, 0.0, 0.0);
        probe_data[2u * p + 1u] = vec4f(0.0, 1.0, 0.0, 0.0);
    }
}

// Fill every cascade texel by tracing its radiance interval against the
// world-space SDF from the probe's surface position.
@compute @workgroup_size(64)
fn fillMain(@builtin(global_invocation_id) gid: vec3u) {
    let idx = gid.x;
    if (idx >= G.counts.z) {
        return;
    }
    var ci = 0u;
    for (var k = 1u; k < G.counts.y; k = k + 1u) {
        if (idx >= S.chains[k].offset) {
            ci = k;
        }
    }
    let m = S.chains[ci];
    let local = idx - m.offset;
    let d = local % m.dirs;
    let probe = local / m.dirs;
    let pidx = m.probe_offset + probe;
    let pp = probe_data[2u * pidx];
    let pn = probe_data[2u * pidx + 1u];
    if (pp.w < 0.5) {
        cascades[idx] = vec4f(0.0, 0.0, 0.0, 1.0);
        return;
    }
    let ia = d % m.az;
    let ip = d / m.az;
    let az = (f32(ia) + 0.5) / f32(m.az) * TAU;
    let th = (f32(ip) + 0.5) / f32(m.pol) * PI;
    let st = sin(th);
    let dir = vec3f(st * cos(az), cos(th), st * sin(az));
    let ro = pp.xyz + pn.xyz * PROBE_OFFSET;
    cascades[idx] = traceInterval3(ro, dir, m.t0, m.t1);
}

// Merges cascade ci+1 into cascade ci in place. G.misc.x selects ci.
// Spatial child sample is bilinear on the nested screen grid with
// depth/normal similarity weights; angular child sample averages the two
// child directions (azimuth or polar doubled) that straddle the parent bin.
@compute @workgroup_size(64)
fn mergeMain(@builtin(global_invocation_id) gid: vec3u) {
    let ci = G.misc.x;
    let m = S.chains[ci];
    let nc = S.chains[ci + 1u];
    let idx = gid.x;
    if (idx >= m.w * m.h * m.dirs) {
        return;
    }
    let own_local = m.offset + idx;
    let own = cascades[own_local];
    if (own.a <= 0.0) {
        return;
    }
    let probe = idx / m.dirs;
    let d = idx % m.dirs;
    let pidx = m.probe_offset + probe;
    let pp = probe_data[2u * pidx];
    let pn = probe_data[2u * pidx + 1u];
    if (pp.w < 0.5) {
        return;
    }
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
    let depth = max(dot(pp.xyz - G.cam_pos.xyz, G.cam_fwd.xyz), 0.1);
    let tol = depthTol(m.step_y, depth, pn.xyz, pp.xyz);
    let xs = array<u32, 4>(x0, x1, x0, x1);
    let ys = array<u32, 4>(y0, y0, y1, y1);
    let bw = array<f32, 4>((1.0 - tx) * (1.0 - ty), tx * (1.0 - ty), (1.0 - tx) * ty, tx * ty);
    var wr = vec4f(0.0);
    var wsum = 0.0;
    for (var k = 0u; k < 4u; k = k + 1u) {
        let cp = nc.probe_offset + ys[k] * nc.w + xs[k];
        let cpos = probe_data[2u * cp];
        let cn = probe_data[2u * cp + 1u];
        let w = bw[k] * simWeight(pp.xyz, pn.xyz, cpos, cn, tol);
        if (w > 0.0) {
            let base = nc.offset + (ys[k] * nc.w + xs[k]) * nc.dirs;
            let cv = (cascades[base + cd0] + cascades[base + cd1]) * 0.5;
            wr = wr + cv * w;
            wsum = wsum + w;
        }
    }
    if (wsum <= 1e-5) {
        return;
    }
    let child = wr / wsum;
    cascades[own_local] = vec4f(own.rgb + own.a * child.rgb, own.a * child.a);
}

fn wrapAz(x: i32, n: i32) -> u32 {
    let r = x % n;
    return u32(select(r + n, r, r >= 0));
}

// Bilinear angular sample of a probe's own cascade-0 direction grid
// (latitude/longitude bin centers). Polar coordinate is clamped at the poles.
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
    let c00 = cascades[base + ip0 * m.az + ia0];
    let c10 = cascades[base + ip0 * m.az + ia1];
    let c01 = cascades[base + ip1 * m.az + ia0];
    let c11 = cascades[base + ip1 * m.az + ia1];
    return mix(mix(c00, c10, ta), mix(c01, c11, ta), tp);
}

// Projects merged cascade 0 at one probe onto diffuse irradiance-ratio
// (1/pi) * integral L(w) * max(cos(w - n), 0) d omega, using a finer
// 16x8 sub-grid with solid-angle weights (latitude/longitude bins are not
// equal solid angle).
@compute @workgroup_size(64)
fn probeIrrMain(@builtin(global_invocation_id) gid: vec3u) {
    let p = gid.x;
    let m = S.chains[0];
    if (p >= m.w * m.h) {
        return;
    }
    let pp = probe_data[2u * p];
    let pn = probe_data[2u * p + 1u];
    if (pp.w < 0.5) {
        probe_irr[p] = vec4f(0.0, 0.0, 0.0, 0.0);
        return;
    }
    let sub_az = 16u;
    let sub_pol = 8u;
    var sum = vec3f(0.0);
    for (var j = 0u; j < sub_pol; j = j + 1u) {
        let th_lo = f32(j) / f32(sub_pol) * PI;
        let th_hi = f32(j + 1u) / f32(sub_pol) * PI;
        let d_omega = (TAU / f32(sub_az)) * (cos(th_lo) - cos(th_hi));
        let th_c = (f32(j) + 0.5) / f32(sub_pol) * PI;
        let st = sin(th_c);
        for (var i = 0u; i < sub_az; i = i + 1u) {
            let az_c = (f32(i) + 0.5) / f32(sub_az) * TAU;
            let dir = vec3f(st * cos(az_c), cos(th_c), st * sin(az_c));
            let cosn = dot(dir, pn.xyz);
            if (cosn > 0.0) {
                let L = angularSample0(p, m, az_c, th_c).rgb;
                sum = sum + L * cosn * d_omega;
            }
        }
    }
    probe_irr[p] = vec4f(sum / PI, 1.0);
}

// Depth/normal-aware spatial filter + upsample of cascade-0 probe
// irradiance at a full-res surface point. Samples a 4x4 probe neighborhood
// with a Gaussian spatial kernel (sigma ~0.9 probe cells) times depth/normal
// similarity. Spreading over a few cells suppresses single-shot angular
// sampling noise in the probe irradiance field while depth/normal weights
// still gate across silhouettes. Falls back to plain spatial weights when
// all similarity weights vanish.
fn sampleProbeIrr(pos: vec3f, n: vec3f, screen_pos: vec2f, depth: f32) -> vec3f {
    let m0 = S.chains[0];
    let u = vec2f(
        (screen_pos.x - m0.origin_x) / m0.step_x,
        (screen_pos.y - m0.origin_y) / m0.step_y,
    );
    let bx = i32(floor(u.x));
    let by = i32(floor(u.y));
    let tol = depthTol(m0.step_y, depth, n, pos);
    let inv_2s2 = 1.0 / (2.0 * 0.9 * 0.9);
    var acc = vec3f(0.0);
    var wsum = 0.0;
    var acc2 = vec3f(0.0);
    var wsum2 = 0.0;
    for (var oy = -1; oy <= 2; oy = oy + 1) {
        let iy = by + oy;
        if (iy < 0 || iy >= i32(m0.h)) {
            continue;
        }
        let dy = f32(iy) - u.y;
        for (var ox = -1; ox <= 2; ox = ox + 1) {
            let ix = bx + ox;
            if (ix < 0 || ix >= i32(m0.w)) {
                continue;
            }
            let dx = f32(ix) - u.x;
            let bw = exp(-(dx * dx + dy * dy) * inv_2s2);
            let pi = u32(iy) * m0.w + u32(ix);
            let cpp = probe_data[2u * pi];
            let cpn = probe_data[2u * pi + 1u];
            if (cpp.w > 0.5) {
                let irr = probe_irr[pi].rgb;
                let w = bw * simWeight(pos, n, cpp, cpn, tol);
                acc = acc + irr * w;
                wsum = wsum + w;
                acc2 = acc2 + irr * bw;
                wsum2 = wsum2 + bw;
            }
        }
    }
    if (wsum > 1e-4) {
        return acc / wsum;
    }
    if (wsum2 > 1e-4) {
        return acc2 / wsum2;
    }
    return vec3f(0.0);
}

@compute @workgroup_size(8, 8)
fn resolveMain(@builtin(global_invocation_id) gid: vec3u) {
    let rw = u32(G.res.x);
    let rh = u32(G.res.y);
    if (gid.x >= rw || gid.y >= rh) {
        return;
    }
    let idx = gid.x + gid.y * rw;
    let px = vec2f(f32(gid.x) + 0.5, f32(gid.y) + 0.5);
    let rd = cameraRay(px);
    let gp = gbuf[2u * idx];
    let gn = gbuf[2u * idx + 1u];
    if (gp.w < 0.5) {
        outRc[idx] = vec4f(bgColor(rd), 1.0);
        return;
    }
    let pos = gp.xyz;
    let n = gn.xyz;
    let mat = u32(gn.w + 0.5);
    let m = S.materials[mat];
    let src = sourceRadiance3(pos, n, mat);
    let vmode = G.flags.x;
    var c = src;
    if (vmode != 2u) {
        let depth = max(dot(pos - G.cam_pos.xyz, G.cam_fwd.xyz), 0.05);
        let ind = sampleProbeIrr(pos, n, px, depth);
        if (vmode == 0u) {
            c = src + m.albedo.rgb * ind;
        } else {
            c = m.albedo.rgb * ind;
        }
    }
    outRc[idx] = vec4f(max(c, vec3f(0.0)), 1.0);
}

fn hemisphereDir(n: vec3f, u1: f32, u2: f32) -> vec3f {
    let up = select(vec3f(0.0, 1.0, 0.0), vec3f(1.0, 0.0, 0.0), abs(n.y) > 0.99);
    let t = normalize(cross(up, n));
    let b = cross(n, t);
    let r = sqrt(clamp(u1, 0.0, 1.0));
    let phi = TAU * u2;
    let local = vec3f(r * cos(phi), r * sin(phi), sqrt(max(0.0, 1.0 - u1)));
    return normalize(t * local.x + b * local.y + n * local.z);
}

// Brute-force reference: cosine-weighted hemisphere estimates of incoming
// source radiance, accumulated into refAcc. flags.w = samples per thread,
// misc.y = global sample base.
@compute @workgroup_size(8, 8)
fn refMain(@builtin(global_invocation_id) gid: vec3u) {
    let rw = u32(G.res.x);
    let rh = u32(G.res.y);
    if (gid.x >= rw || gid.y >= rh) {
        return;
    }
    let idx = gid.x + gid.y * rw;
    let gp = gbuf[2u * idx];
    let gn = gbuf[2u * idx + 1u];
    if (gp.w < 0.5) {
        return;
    }
    let pos = gp.xyz;
    let n = normalize(gn.xyz);
    let spp = G.flags.w;
    let base = G.misc.y;
    let rot1 = fract(0.5 + f32(gid.x) * 0.7548776662 + f32(gid.y) * 0.5698402910);
    let rot2 = fract(0.5 + f32(gid.x) * 0.5698402910 + f32(gid.y) * 0.4384471871);
    let ro = pos + n * PROBE_OFFSET;
    var sum = vec3f(0.0);
    for (var s = 0u; s < spp; s = s + 1u) {
        let k = f32(base + s);
        let u1 = fract(rot1 + k * 0.7548776662);
        let u2 = fract(rot2 + k * 0.5698402910);
        let dir = hemisphereDir(n, u1, u2);
        let hit = raycast3(ro, dir, 24.0);
        if (hit.w >= 0.0) {
            let hn = normalAt3(hit.xyz);
            let hm = mapInfo3(hit.xyz);
            sum = sum + sourceRadiance3(hit.xyz, hn, hm.mat);
        }
    }
    let prev = refAcc[idx];
    refAcc[idx] = vec4f(prev.rgb + sum, prev.a + f32(spp));
}

@compute @workgroup_size(8, 8)
fn refResolveMain(@builtin(global_invocation_id) gid: vec3u) {
    let rw = u32(G.res.x);
    let rh = u32(G.res.y);
    if (gid.x >= rw || gid.y >= rh) {
        return;
    }
    let idx = gid.x + gid.y * rw;
    let px = vec2f(f32(gid.x) + 0.5, f32(gid.y) + 0.5);
    let gp = gbuf[2u * idx];
    let gn = gbuf[2u * idx + 1u];
    if (gp.w < 0.5) {
        outRef[idx] = vec4f(bgColor(cameraRay(px)), 1.0);
        return;
    }
    let pos = gp.xyz;
    let n = gn.xyz;
    let mat = u32(gn.w + 0.5);
    let m = S.materials[mat];
    let src = sourceRadiance3(pos, n, mat);
    let acc = refAcc[idx];
    let ind = acc.rgb / max(acc.a, 1.0);
    let vmode = G.flags.x;
    var c = src;
    if (vmode == 0u) {
        c = src + m.albedo.rgb * ind;
    } else if (vmode == 1u) {
        c = m.albedo.rgb * ind;
    }
    outRef[idx] = vec4f(max(c, vec3f(0.0)), 1.0);
}

struct VsOut {
    @builtin(position) pos: vec4f,
};

@vertex
fn vertexMain(@builtin(vertex_index) i: u32) -> VsOut {
    var corners = array<vec2f, 3>(
        vec2f(-1.0, -1.0),
        vec2f(3.0, -1.0),
        vec2f(-1.0, 3.0),
    );
    var out: VsOut;
    out.pos = vec4f(corners[i], 0.0, 1.0);
    return out;
}

@fragment
fn pixelMain(@builtin(position) pos: vec4f) -> @location(0) vec4f {
    let rw = u32(G.res.x);
    let rh = u32(G.res.y);
    let px = min(u32(pos.x), rw - 1u);
    let py = min(u32(pos.y), rh - 1u);
    let idx = px + py * rw;
    var c = outRcFrag[idx].rgb;
    if (G.flags.y == 1u) {
        c = outRefFrag[idx].rgb;
    }
    c = c * G.res.w;
    c = vec3f(1.0) - exp(-c);
    c = pow(max(c, vec3f(0.0)), vec3f(1.0 / 2.2));
    return vec4f(c, 1.0);
}
