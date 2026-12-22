// App composite: direct radiance from the offscreen lightMain target plus
// radiance-cascades indirect diffuse and specular reflections on G-buffer
// layer 0. Both are layer-0 only (probes and reflection rays read layer 0);
// deeper translucent layers keep direct shading only. Linear output, clamped
// to 0-1, no tone mapping.

const MAX_HITS: u32 = 6u;

struct CompGlobals {
    rcOn: u32,
    reflOn: u32,
    _pad1: u32,
    _pad2: u32,
};

struct Material {
    albedo: vec4f,
    params: vec4f,   // metallic, roughness, specular, ior
    emission: vec4f, // rgb, strength
};

@group(0) @binding(0) var sceneTex: texture_2d<f32>;
@group(0) @binding(1) var<storage, read> gbuf: array<vec4f>;
@group(0) @binding(2) var<storage, read> hitCount: array<u32>;
@group(0) @binding(3) var<storage, read> rcInd: array<vec4f>;
@group(0) @binding(4) var<storage, read> materials: array<Material>;
@group(0) @binding(5) var<uniform> G: CompGlobals;
@group(0) @binding(6) var<storage, read> reflBuf: array<vec4f>;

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
    var col = textureLoad(sceneTex, pix, 0).rgb;
    if (hitCount[pixel] > 0u) {
        let base = pixel * MAX_HITS * 2u;
        let a = gbuf[base];
        let b = gbuf[base + 1u];
        let weight = a.w;
        if (G.rcOn != 0u) {
            let mat = bitcast<u32>(b.w);
            let matCount = arrayLength(&materials);
            let m = materials[min(mat, matCount - 1u)];
            // Indirect diffuse only; metals (metallic=1) have no diffuse albedo.
            // Direct emission and direct specular are already in the scene texture.
            let diffuse = max(m.albedo.rgb, vec3f(0.0)) * (1.0 - clamp(m.params.x, 0.0, 1.0));
            col += weight * diffuse * rcInd[pixel].rgb;
        }
        if (G.reflOn != 0u) {
            col += weight * reflBuf[pixel].rgb;
        }
    }
    return vec4f(clamp(max(col, vec3f(0.0)), vec3f(0.0), vec3f(1.0)), 1.0);
}
