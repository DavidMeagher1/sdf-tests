// 2D (Flatland) Radiance Cascades lab shader.
// References: Sannikov, "Radiance Cascades" (Flatland section),
// Raikiri/RadianceCascadesPaper; Freeman et al., "Holographic Radiance
// Cascades for 2D Global Illumination" (arXiv:2505.02041).
//
// Cascades store radiance intervals [t0, t1] as (radiance.rgb, transparency):
// cascade 0 covers [0, t0_base], cascade i covers
// [2^(i-1) * t0_base, 2^i * t0_base], with probe spacing dp0 * 2^i and
// n0 * 2^i directions. Merging (front to back):
//   L[a,c] = L[a,b] + beta[a,b] * L[b,c],  beta[a,c] = beta[a,b] * beta[b,c]
// Chain merging samples cascade i+1 at cascade i probe positions (bilinear
// spatial) and averages the two child direction texels per parent direction.

const PI: f32 = 3.14159265359;
const TAU: f32 = 6.28318530718;

struct Globals {
    res: vec4f,      // res.x, res.y, time, exposure
    view: vec4f,     // half_w, half_h, origin_x, origin_y
    counts: vec4u,   // prim_count, levels, total_texels, unused
    flags: vec4u,    // view_mode, mode (0 rc / 1 ref), ref_samples, ref_spp
    sun: vec4f,      // sun_color.rgb, intensity
    sun_dir: vec4f,  // sun_dir.xy, unused, unused
    misc: vec4u,     // active_cascade (merge), ref_sample_base, unused, unused
};

@group(0) @binding(0) var<uniform> G: Globals;

struct Prim {
    kind: u32,       // 0 circle add, 1 rounded box add, 2 circle cut
    mat: u32,
    center: vec2f,
    params: vec4f,   // circle: x=radius; box: xy=half, z=round
};

struct Mat {
    albedo: vec4f,
    emission: vec4f,
};

struct CascadeMeta {
    offset: u32,
    w: u32,
    h: u32,
    dirs: u32,
    dp: f32,
    t0: f32,
    t1: f32,
    pad: f32,
};

@group(0) @binding(1) var<storage, read> prims: array<Prim>;
@group(0) @binding(2) var<storage, read> materials: array<Mat>;
@group(0) @binding(3) var<storage, read> cascade_meta: array<CascadeMeta>;
@group(0) @binding(4) var<storage, read_write> cascades: array<vec4f>;
@group(0) @binding(5) var<storage, read_write> outRc: array<vec4f>;
@group(0) @binding(6) var<storage, read_write> outRef: array<vec4f>;
@group(0) @binding(7) var<storage, read_write> refAcc: array<vec4f>;
@group(0) @binding(8) var<storage, read> outRcFrag: array<vec4f>;
@group(0) @binding(9) var<storage, read> outRefFrag: array<vec4f>;

const SURF_EPS: f32 = 0.0015;
const HIT_EPS: f32 = 0.002;
const MIN_STEP: f32 = 0.0015;
const INTERVAL_STEPS: u32 = 96u;
const SHADOW_STEPS: u32 = 40u;
const RAYCAST_STEPS: u32 = 96u;
const SHADOW_MAX_T: f32 = 12.0;

fn primDist(p: vec2f, pr: Prim) -> f32 {
    if (pr.kind == 0u || pr.kind == 2u) {
        return length(p - pr.center) - pr.params.x;
    }
    let q = abs(p - pr.center) - pr.params.xy + pr.params.z;
    return length(max(q, vec2f(0.0))) + min(max(q.x, q.y), 0.0) - pr.params.z;
}

// Returns (signed distance, nearest add material index).
fn mapInfo(p: vec2f) -> vec2f {
    var d = 1e9;
    var cut = 1e9;
    var mat = 0u;
    let n = G.counts.x;
    for (var i = 0u; i < n; i = i + 1u) {
        let pr = prims[i];
        let di = primDist(p, pr);
        if (pr.kind == 2u) {
            cut = min(cut, di);
        } else if (di < d) {
            d = di;
            mat = pr.mat;
        }
    }
    return vec2f(max(d, -cut), f32(mat));
}

fn map(p: vec2f) -> f32 {
    var d = 1e9;
    var cut = 1e9;
    let n = G.counts.x;
    for (var i = 0u; i < n; i = i + 1u) {
        let pr = prims[i];
        let di = primDist(p, pr);
        if (pr.kind == 2u) {
            cut = min(cut, di);
        } else {
            d = min(d, di);
        }
    }
    return max(d, -cut);
}

fn normalAt(p: vec2f) -> vec2f {
    let e = 0.002;
    let g = vec2f(
        map(p + vec2f(e, 0.0)) - map(p - vec2f(e, 0.0)),
        map(p + vec2f(0.0, e)) - map(p - vec2f(0.0, e)),
    );
    let l = length(g);
    if (l < 1e-6) {
        return vec2f(0.0, 1.0);
    }
    return g / l;
}

fn sunVisible(p: vec2f, n: vec2f) -> f32 {
    let dir = G.sun_dir.xy;
    let ro = p + n * 0.012;
    var t = 0.0;
    for (var i = 0u; i < SHADOW_STEPS; i = i + 1u) {
        let d = map(ro + dir * t);
        if (d < 0.001) {
            return 0.0;
        }
        t += max(d, 0.004);
        if (t > SHADOW_MAX_T) {
            break;
        }
    }
    return 1.0;
}

// Direct source radiance leaving a surface (emission + sun direct), i.e. the
// input field of the radiance cascades for a single diffuse bounce.
fn sourceRadiance(p: vec2f, n: vec2f, mat: u32) -> vec3f {
    let m = materials[mat];
    var L = m.emission.rgb;
    let ndl = max(dot(n, G.sun_dir.xy), 0.0);
    if (ndl > 0.0) {
        L = L + m.albedo.rgb * G.sun.rgb * G.sun.w * ndl * sunVisible(p, n);
    }
    return L;
}

// Traces the radiance interval [t0, t1] from ro along dir.
// Returns (radiance.rgb, transparency). Opaque hit -> alpha 0.
fn traceInterval(ro: vec2f, dir: vec2f, t0: f32, t1: f32) -> vec4f {
    var t = t0;
    let p0 = ro + dir * t;
    var d = map(p0);
    for (var i = 0u; i < INTERVAL_STEPS; i = i + 1u) {
        if (d <= HIT_EPS) {
            let hp = ro + dir * t;
            let n = normalAt(hp);
            let info = mapInfo(hp);
            // Probes start inside solids too; project those to the nearest
            // surface so the sun shadow ray does not self-occlude.
            let ps = hp - n * min(d, 0.0);
            let L = sourceRadiance(ps, n, u32(info.y));
            return vec4f(L, 0.0);
        }
        if (t + d >= t1) {
            break;
        }
        t += max(d, MIN_STEP);
        if (t >= t1) {
            break;
        }
        d = map(ro + dir * t);
    }
    return vec4f(0.0, 0.0, 0.0, 1.0);
}

// First-hit raycast for the brute-force reference integrator.
// Returns (pos.xy, t, hit) with hit 0 on miss.
fn raycast(ro: vec2f, rd: vec2f, tmax: f32) -> vec4f {
    var t = 0.0;
    var d = map(ro);
    for (var i = 0u; i < RAYCAST_STEPS; i = i + 1u) {
        if (d <= SURF_EPS) {
            return vec4f(ro + rd * t, t, 1.0);
        }
        t += max(d, MIN_STEP);
        if (t >= tmax) {
            break;
        }
        d = map(ro + rd * t);
    }
    return vec4f(0.0, 0.0, 0.0, 0.0);
}

// Projects a point onto the nearest surface by iterated SDF steps.
// Returns (surface.xy, normal.xy). A single p - n * d projection overshoots
// near medial axes / CSG ridges where the gradient jumps; iterating lands on
// the actual boundary so interior pixels share one consistent shading point
// in both the cascade and reference paths.
fn projectSurface(p0: vec2f) -> vec4f {
    var q = p0;
    for (var i = 0u; i < 6u; i = i + 1u) {
        let d = map(q);
        if (abs(d) < 0.0005) {
            break;
        }
        let n = normalAt(q);
        q = q - n * d;
    }
    let n = normalAt(q);
    return vec4f(q, n);
}

fn pixelToWorld(px: vec2f) -> vec2f {
    let uv = px / G.res.xy;
    return vec2f(
        -G.view.x + uv.x * 2.0 * G.view.x,
        G.view.y - uv.y * 2.0 * G.view.y,
    );
}

fn bgColor(p: vec2f) -> vec3f {
    let t = clamp((p.y + G.view.y) / (2.0 * G.view.y), 0.0, 1.0);
    return mix(vec3f(0.010, 0.014, 0.028), vec3f(0.022, 0.030, 0.058), t);
}

@compute @workgroup_size(64)
fn fillMain(@builtin(global_invocation_id) gid: vec3u) {
    let idx = gid.x;
    if (idx >= G.counts.z) {
        return;
    }
    var ci = 0u;
    for (var k = 1u; k < G.counts.y; k = k + 1u) {
        if (idx >= cascade_meta[k].offset) {
            ci = k;
        }
    }
    let m = cascade_meta[ci];
    let local = idx - m.offset;
    let d = local % m.dirs;
    let probe = local / m.dirs;
    let ix = probe % m.w;
    let iy = probe / m.w;
    var pos = G.view.zw + vec2f(f32(ix), f32(iy)) * m.dp;
    // Probes that land inside or within the hit epsilon of a solid are
    // projected to the nearest surface plus a small outward offset before
    // tracing, so they store the radiance seen from that surface instead of
    // being treated as an immediate surface hit in every direction. Without
    // this, probes touching a surface snap to its local (possibly unlit)
    // source radiance as opaque black, which bilinear lookups smear into dark
    // wedges across solid interiors.
    let pinfo = mapInfo(pos);
    if (pinfo.x < 0.0) {
        let sn = projectSurface(pos);
        pos = sn.xy + sn.zw * 0.004;
    } else if (pinfo.x < 0.004) {
        // Outside probes keep their position; just step slightly further
        // into free space so they are outside the hit epsilon.
        pos = pos + normalAt(pos) * (0.004 - pinfo.x);
    }
    let ang = (f32(d) + 0.5) / f32(m.dirs) * TAU;
    let dir = vec2f(cos(ang), sin(ang));
    cascades[idx] = traceInterval(pos, dir, m.t0, m.t1);
}

fn sampleChild(nx: CascadeMeta, x: u32, y: u32, parent_dir: u32) -> vec4f {
    let d0 = parent_dir * 2u;
    let base = nx.offset + (y * nx.w + x) * nx.dirs + d0;
    return (cascades[base] + cascades[base + 1u]) * 0.5;
}

// Merges cascade ci+1 into cascade ci in place. G.misc.x selects ci.
@compute @workgroup_size(64)
fn mergeMain(@builtin(global_invocation_id) gid: vec3u) {
    let ci = G.misc.x;
    let m = cascade_meta[ci];
    let nx = cascade_meta[ci + 1u];
    let idx = gid.x;
    let total = m.w * m.h * m.dirs;
    if (idx >= total) {
        return;
    }
    let d = idx % m.dirs;
    let probe = idx / m.dirs;
    let ix = probe % m.w;
    let iy = probe / m.w;

    let fx = f32(ix) * 0.5;
    let fy = f32(iy) * 0.5;
    let x0 = u32(floor(fx));
    let y0 = u32(floor(fy));
    let tx = fx - f32(x0);
    let ty = fy - f32(y0);
    let x1 = min(x0 + 1u, nx.w - 1u);
    let y1 = min(y0 + 1u, nx.h - 1u);

    let c00 = sampleChild(nx, x0, y0, d);
    let c10 = sampleChild(nx, x1, y0, d);
    let c01 = sampleChild(nx, x0, y1, d);
    let c11 = sampleChild(nx, x1, y1, d);
    let child = mix(mix(c00, c10, tx), mix(c01, c11, tx), ty);

    let local = m.offset + idx;
    let own = cascades[local];
    cascades[local] = vec4f(own.rgb + own.a * child.rgb, own.a * child.a);
}

// Bilinear spatial sample of merged cascade 0 at world position p, for
// direction index d.
fn cascadeSample0(p: vec2f, d: u32) -> vec4f {
    let m0 = cascade_meta[0];
    let u = (p - G.view.zw) / m0.dp;
    let maxu = vec2f(f32(m0.w) - 1.001, f32(m0.h) - 1.001);
    let uc = clamp(u, vec2f(0.0), maxu);
    let x0 = u32(floor(uc.x));
    let y0 = u32(floor(uc.y));
    let tx = uc.x - f32(x0);
    let ty = uc.y - f32(y0);
    let x1 = min(x0 + 1u, m0.w - 1u);
    let y1 = min(y0 + 1u, m0.h - 1u);
    let stride = m0.dirs;
    let base = m0.offset + d;
    let c00 = cascades[base + (y0 * m0.w + x0) * stride];
    let c10 = cascades[base + (y0 * m0.w + x1) * stride];
    let c01 = cascades[base + (y1 * m0.w + x0) * stride];
    let c11 = cascades[base + (y1 * m0.w + x1) * stride];
    return mix(mix(c00, c10, tx), mix(c01, c11, tx), ty);
}

// Diffuse indirect irradiance-ratio from merged cascade 0:
//   (1/2) * integral L_in(w) * max(cos(w - n), 0) dw  ~  (pi / M) * sum L_m * cos_m
// For constant L this yields L (Lambertian outgoing factor in 2D).
// Cascade 0 is linearly interpolatable in direction. Each stored direction is
// spatially sampled once (4 probe loads); the angular integral then samples
// the piecewise-linear radiance between stored directions at M = 4*N evenly
// spaced angles, avoiding the banding of raw N-direction quadrature without
// re-reading probes per quadrature direction.
fn rcIndirect(p: vec2f, n: vec2f) -> vec3f {
    let N = cascade_meta[0].dirs;
    let phi = atan2(n.y, n.x);
    let inv_n = 1.0 / f32(N);
    var prev = cascadeSample0(p, N - 1u).rgb;
    var sum = vec3f(0.0);
    for (var d = 0u; d < N; d = d + 1u) {
        let cur = cascadeSample0(p, d).rgb;
        for (var s = 1u; s <= 4u; s = s + 1u) {
            let u = f32(s) * 0.25;
            let L = mix(prev, cur, u);
            let th = (f32(d) - 0.5 + u) * inv_n * TAU;
            sum = sum + L * max(cos(th - phi), 0.0);
        }
        prev = cur;
    }
    return sum * (PI / f32(4u * N));
}

@compute @workgroup_size(8, 8)
fn resolveMain(@builtin(global_invocation_id) gid: vec3u) {
    let rw = u32(G.res.x);
    let rh = u32(G.res.y);
    if (gid.x >= rw || gid.y >= rh) {
        return;
    }
    let idx = gid.x + gid.y * rw;
    let p = pixelToWorld(vec2f(f32(gid.x) + 0.5, f32(gid.y) + 0.5));
    let info = mapInfo(p);
    if (info.x > 0.0005) {
        outRc[idx] = vec4f(bgColor(p), 1.0);
        return;
    }
    let sn = projectSurface(p);
    let ps = sn.xy;
    let n = sn.zw;
    let mat = u32(info.y);
    let m = materials[mat];
    let src = sourceRadiance(ps, n, mat);
    let vmode = G.flags.x;
    var c = vec3f(0.0);
    if (vmode == 2u) {
        c = src;
    } else {
        let ind = rcIndirect(ps, n);
        if (vmode == 0u) {
            c = src + m.albedo.rgb * ind;
        } else if (vmode == 1u) {
            c = m.albedo.rgb * ind;
        } else {
            c = cascadeSample0(ps, 4u).rgb;
        }
    }
    outRc[idx] = vec4f(max(c, vec3f(0.0)), 1.0);
}

// Brute-force reference: cosine-weighted 1-bounce estimates of incoming
// source radiance, accumulated into refAcc. flags.w = samples per thread,
// misc.y = global sample base.
@compute @workgroup_size(8, 8)
fn refMain(@builtin(global_invocation_id) gid: vec3u) {
    let rw = u32(G.res.x);
    let rh = u32(G.res.y);
    if (gid.x >= rw || gid.y >= rh) {
        return;
    }
    let p = pixelToWorld(vec2f(f32(gid.x) + 0.5, f32(gid.y) + 0.5));
    let info = mapInfo(p);
    if (info.x > 0.0005) {
        return;
    }
    let sn = projectSurface(p);
    let ps = sn.xy;
    let n = sn.zw;
    let phi = atan2(n.y, n.x);
    let spp = G.flags.w;
    let base = G.misc.y;
    let rot = fract(0.5 + f32(gid.x) * 0.56984029 + f32(gid.y) * 0.75487767);
    var sum = vec3f(0.0);
    let ro = ps + n * 0.004;
    for (var s = 0u; s < spp; s = s + 1u) {
        let k = f32(base + s);
        let u = fract(rot + k * 0.61803398875);
        let theta = asin(clamp(2.0 * u - 1.0, -1.0, 1.0));
        let ang = phi + theta;
        let dir = vec2f(cos(ang), sin(ang));
        let hit = raycast(ro, dir, 14.0);
        if (hit.w > 0.5) {
            let hp = hit.xy;
            let hn = normalAt(hp);
            let hinfo = mapInfo(hp);
            sum = sum + sourceRadiance(hp, hn, u32(hinfo.y));
        }
    }
    let idx = gid.x + gid.y * rw;
    let prev = refAcc[idx];
    refAcc[idx] = vec4f(prev.rgb + sum, prev.a + f32(spp));
}

// Reference resolve: source + albedo * accumulated reference indirect.
@compute @workgroup_size(8, 8)
fn refResolveMain(@builtin(global_invocation_id) gid: vec3u) {
    let rw = u32(G.res.x);
    let rh = u32(G.res.y);
    if (gid.x >= rw || gid.y >= rh) {
        return;
    }
    let idx = gid.x + gid.y * rw;
    let p = pixelToWorld(vec2f(f32(gid.x) + 0.5, f32(gid.y) + 0.5));
    let info = mapInfo(p);
    if (info.x > 0.0005) {
        outRef[idx] = vec4f(bgColor(p), 1.0);
        return;
    }
    let sn = projectSurface(p);
    let ps = sn.xy;
    let n = sn.zw;
    let mat = u32(info.y);
    let m = materials[mat];
    let src = sourceRadiance(ps, n, mat);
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
