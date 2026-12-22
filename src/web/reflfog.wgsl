// Reflection volumetric fog pass: integrate medium single scattering along
// each primary reflection ray using the precomputed world-space scatter-source
// grid. Kept separate from refl.wgsl so the reflection raytracer stays lean
// and does not carry the volumetric bindings / register pressure.
//
// Technique references: same as vol.wgsl (world-space light transmittance/tint
// grid, sparse-brick SDF shadows, thin-shell alpha tint contract, Homogeneous
// medium single scattering).

const MAX_HITS: u32 = 6u;
const REFL_OFFSET: f32 = 0.10;
const REFL_MAX_T: f32 = 24.0;
const VOL_GRID_STRIDE: u32 = 9u;
const GRID_SCATTER_SLOT: u32 = 8u;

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

struct VolParams {
    gridDim: vec4u,
    gridMin: vec4f,
    gridSize: vec4f,
    medium: vec4f,
    tint: vec4f,
    misc: vec4f,
};

@group(0) @binding(0) var<uniform> camera: Camera;
@group(0) @binding(1) var<uniform> VP: VolParams;
@group(0) @binding(2) var<storage, read> volGrid: array<vec4f>;
@group(0) @binding(3) var<storage, read_write> reflBuf: array<vec4f>;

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
    let c000 = volGrid[(iz0 + iy0 + i0.x) * VOL_GRID_STRIDE + GRID_SCATTER_SLOT].rgb;
    let c100 = volGrid[(iz0 + iy0 + i1.x) * VOL_GRID_STRIDE + GRID_SCATTER_SLOT].rgb;
    let c010 = volGrid[(iz0 + iy1 + i0.x) * VOL_GRID_STRIDE + GRID_SCATTER_SLOT].rgb;
    let c110 = volGrid[(iz0 + iy1 + i1.x) * VOL_GRID_STRIDE + GRID_SCATTER_SLOT].rgb;
    let c001 = volGrid[(iz1 + iy0 + i0.x) * VOL_GRID_STRIDE + GRID_SCATTER_SLOT].rgb;
    let c101 = volGrid[(iz1 + iy0 + i1.x) * VOL_GRID_STRIDE + GRID_SCATTER_SLOT].rgb;
    let c011 = volGrid[(iz1 + iy1 + i0.x) * VOL_GRID_STRIDE + GRID_SCATTER_SLOT].rgb;
    let c111 = volGrid[(iz1 + iy1 + i1.x) * VOL_GRID_STRIDE + GRID_SCATTER_SLOT].rgb;
    let d00 = mix(c000, c100, f.x);
    let d10 = mix(c010, c110, f.x);
    let d01 = mix(c001, c101, f.x);
    let d11 = mix(c011, c111, f.x);
    return mix(mix(d00, d10, f.y), mix(d01, d11, f.y), f.z);
}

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

@compute @workgroup_size(8, 8, 1)
fn reflFogMain(@builtin(global_invocation_id) gid: vec3u) {
    let fullW = u32(camera.res.x);
    let fullH = u32(camera.res.y);
    let rw = (fullW + 3u) / 4u;
    let rh = (fullH + 3u) / 4u;
    if (gid.x >= rw || gid.y >= rh || gid.z >= MAX_HITS) { return; }
    let layerSize = rw * rh;
    let idx = gid.x + gid.y * rw;
    let rb = (gid.z * layerSize + idx) * 3u;
    let r0 = reflBuf[rb];
    if (r0.w <= 0.5) { return; }
    let recv = reflBuf[rb + 1u];
    if (recv.w <= 0.0) { return; }
    let rn = reflBuf[rb + 2u].xyz;
    let pos = recv.xyz;
    let n = normalize(rn);
    let V = normalize(camera.pos.xyz - pos);
    let R = reflect(-V, n);
    let ro = pos + n * REFL_OFFSET;
    let fog = reflVolumetric(ro, R, min(recv.w, REFL_MAX_T));
    reflBuf[rb] = vec4f(max(r0.rgb * fog.a + fog.rgb, vec3f(0.0)), r0.w);
}
