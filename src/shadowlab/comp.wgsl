// Shadow lab presentation: final / reference / diff / split.
// Linear values are written straight to the canvas (no tone mapping), like
// the app and the RC3D stress page. Diff is |live - ref| * gain for visibility.
struct Globals {
    view: u32,
    samples: u32,
    diffGain: f32,
    _pad0: u32,
    liveOff: u32,
    refOff: u32,
    _pad1: u32,
    _pad2: u32,
};

@group(0) @binding(0) var sceneTex: texture_2d<f32>;
@group(0) @binding(1) var<storage, read> labBuf: array<vec4f>;
@group(0) @binding(2) var<uniform> G: Globals;

struct VertexOut {
    @builtin(position) pos: vec4f,
}

@vertex
fn vertexMain(@builtin(vertex_index) i: u32) -> VertexOut {
    var corners = array<vec2f, 3>(
        vec2f(-1.0, -1.0),
        vec2f( 3.0, -1.0),
        vec2f(-1.0,  3.0),
    );
    var out: VertexOut;
    out.pos = vec4f(corners[i], 0.0, 1.0);
    return out;
}

@fragment
fn compMain(@builtin(position) fragCoord: vec4f) -> @location(0) vec4f {
    let dims = textureDimensions(sceneTex);
    let pix = min(vec2i(fragCoord.xy), vec2i(dims) - vec2i(1));
    let pixel = u32(pix.y) * dims.x + u32(pix.x);
    let finalCol = textureLoad(sceneTex, pix, 0).rgb;
    let ns = max(G.samples, 1u);
    let refCol = labBuf[G.refOff + pixel].rgb / f32(ns);
    let liveCol = labBuf[G.liveOff + pixel].rgb;
    let w = f32(dims.x);

    var c = finalCol;
    if (G.view == 1u) {
        c = refCol;
    } else if (G.view == 2u) {
        c = abs(liveCol - refCol) * G.diffGain;
    } else if (G.view == 3u) {
        c = select(finalCol, refCol, f32(pix.x) >= floor(w * 0.5));
    }
    return vec4f(clamp(max(c, vec3f(0.0)), vec3f(0.0), vec3f(1.0)), 1.0);
}
