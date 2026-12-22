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
            // Resolve the quarter-resolution reflection buffer with a 4-tap
            // receiver-aware bilateral filter: bilinear weights times a
            // material/normal/position similarity gate against each
            // quarter-texel's layer-0 receiver, so reflections do not bleed
            // across primary surface edges.
            let rw2 = (dims.x + 3u) / 4u;
            let rh2 = (dims.y + 3u) / 4u;
            let ux = (f32(pix.x) + 0.5) * 0.25 - 0.5;
            let uy = (f32(pix.y) + 0.5) * 0.25 - 0.5;
            let x0 = i32(floor(ux));
            let y0 = i32(floor(uy));
            let fx = ux - f32(x0);
            let fy = uy - f32(y0);
            let curPos = a.xyz;
            let curN = normalize(b.xyz);
            let curMat = bitcast<u32>(b.w);
            var acc = vec3f(0.0);
            var wsum = 0.0;
            for (var j = 0u; j < 2u; j++) {
                for (var i = 0u; i < 2u; i++) {
                    let bx = f32(i);
                    let by = f32(j);
                    let bw = (bx * fx + (1.0 - bx) * (1.0 - fx)) * (by * fy + (1.0 - by) * (1.0 - fy));
                    let hx = min(max(u32(clamp(x0 + i32(i), 0, i32(rw2) - 1)), 0u), rw2 - 1u);
                    let hy = min(max(u32(clamp(y0 + i32(j), 0, i32(rh2) - 1)), 0u), rh2 - 1u);
                    let r = reflBuf[hx + hy * rw2].rgb;
                    let sprx = min(hx * 4u, dims.x - 1u);
                    let spry = min(hy * 4u, dims.y - 1u);
                    let sp = spry * dims.x + sprx;
                    var sim = 0.0;
                    if (hitCount[sp] > 0u) {
                        let sb = sp * MAX_HITS * 2u;
                        let sa = gbuf[sb];
                        let sn = gbuf[sb + 1u];
                        let smat = bitcast<u32>(sn.w);
                        if (smat == curMat && dot(normalize(sn.xyz), curN) > 0.85 && length(sa.xyz - curPos) < 0.75) {
                            sim = 1.0;
                        }
                    }
                    let w = bw * sim;
                    acc += r * w;
                    wsum += w;
                }
            }
            if (wsum > 1e-4) {
                col += weight * (acc / wsum);
            } else {
                let hx = min(u32(clamp(x0, 0, i32(rw2) - 1)), rw2 - 1u);
                let hy = min(u32(clamp(y0, 0, i32(rh2) - 1)), rh2 - 1u);
                col += weight * reflBuf[hx + hy * rw2].rgb;
            }
        }
    }
    return vec4f(clamp(max(col, vec3f(0.0)), vec3f(0.0), vec3f(1.0)), 1.0);
}
