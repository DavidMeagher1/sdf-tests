// Composite RC indirect output over the stress scene render.
// info = (out_rc_offset, view_mode, 0, 0); view_mode 0 final, 1 indirect, 2 scene.

@group(0) @binding(0) var scene_tex: texture_2d<f32>;
@group(0) @binding(1) var<storage, read> rc_buf: array<vec4f>;

struct CompGlobals {
    info: vec4u,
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
    let indirect = rc_buf[CG.info.x + idx].rgb;
    let vmode = CG.info.y;
    var c = scene;
    if (vmode == 0u) {
        c = scene + indirect;
    } else if (vmode == 1u) {
        c = indirect;
    }
    return vec4f(max(c, vec3f(0.0)), 1.0);
}
