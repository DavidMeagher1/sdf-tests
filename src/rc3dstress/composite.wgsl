// Composite RC results over the stress scene render.
// info = (out_ind_offset, view_mode, out_emi_offset, out_ref_offset)
// flags = (add_emission (RC on), tone_mode: 0 linear / 1 gamma / 2 reinhard+gamma / 3 ACES+gamma, exposure bits, unused)
// view modes: 0 final, 1 indirect, 2 direct, 3 ref final, 4 ref indirect, 5 diff.

@group(0) @binding(0) var scene_tex: texture_2d<f32>;
@group(0) @binding(1) var<storage, read> rc_buf: array<vec4f>;

struct CompGlobals {
    info: vec4u,
    flags: vec4u,
};

@group(0) @binding(2) var<uniform> CG: CompGlobals;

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
fn compMain(@builtin(position) pos: vec4f) -> @location(0) vec4f {
    let dims = vec2u(textureDimensions(scene_tex));
    let px = min(u32(pos.x), dims.x - 1u);
    let py = min(u32(pos.y), dims.y - 1u);
    let idx = px + py * dims.x;
    let scene = textureLoad(scene_tex, vec2i(i32(px), i32(py)), 0).rgb;
    let ind = rc_buf[CG.info.x + idx].rgb;
    let emi = select(vec3f(0.0), rc_buf[CG.info.z + idx].rgb, CG.flags.x != 0u);
    let refInd = rc_buf[CG.info.w + idx].rgb;
    let vmode = CG.info.y;
    var c = scene;
    if (vmode == 0u) {
        c = scene + emi + ind;
    } else if (vmode == 1u) {
        c = ind;
    } else if (vmode == 2u) {
        c = scene + emi;
    } else if (vmode == 3u) {
        c = scene + emi + refInd;
    } else if (vmode == 4u) {
        c = refInd;
    } else if (vmode == 5u) {
        c = abs(ind - refInd) * 8.0;
    }
    var outc = max(c, vec3f(0.0)) * bitcast<f32>(CG.flags.z);
    let tone = CG.flags.y;
    if (tone == 1u) {
        outc = pow(clamp(outc, vec3f(0.0), vec3f(1.0)), vec3f(1.0 / 2.2));
    } else if (tone == 2u) {
        outc = outc / (vec3f(1.0) + outc);
        outc = pow(outc, vec3f(1.0 / 2.2));
    } else if (tone == 3u) {
        let a = 2.51;
        let b = 0.03;
        let cc = 2.43;
        let d = 0.59;
        let e = 0.14;
        outc = clamp((outc * (a * outc + b)) / (outc * (cc * outc + d) + e), vec3f(0.0), vec3f(1.0));
        outc = pow(outc, vec3f(1.0 / 2.2));
    } else {
        outc = clamp(outc, vec3f(0.0), vec3f(1.0));
    }
    return vec4f(outc, 1.0);
}
