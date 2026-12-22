// App composite: direct radiance from the offscreen lightMain target plus
// radiance-cascades indirect diffuse on G-buffer layer 0 and specular
// reflections on every primary hit layer. Reflections use a quarter-resolution
// receiver-aware resolve per layer (so surfaces seen through transparent
// objects keep their reflections); probes and RC indirect remain layer-0 only.
// Volumetric lighting is a quarter-res raymarched buffer (in-scatter rgb,
// view transmittance a) applied last. Linear output, clamped to 0-1, no tone
// mapping.

const MAX_HITS: u32 = 6u;

struct CompGlobals {
    rcOn: u32,
    reflOn: u32,
    volOn: u32,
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
@group(0) @binding(7) var<storage, read> volBuf: array<vec4f>;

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

// Resolve the quarter-resolution reflection buffer for one G-buffer layer with
// a 4-tap receiver-aware bilateral filter: bilinear weights times a
// material/normal/position similarity gate against the receiver stored with
// each quarter-texel (three vec4 records: radiance + active flag, receiver
// pos, receiver normal + material), so reflections do not bleed across primary
// surface edges or layers.
fn tapRefl(layerBase: u32, q: u32, curPos: vec3f, curN: vec3f, curMat: u32) -> vec4f {
    let rb = (layerBase + q) * 3u;
    let r0 = reflBuf[rb];
    if (r0.w <= 0.5) {
        return vec4f(0.0);
    }
    let rp = reflBuf[rb + 1u].xyz;
    let rn = reflBuf[rb + 2u];
    let dp = rp - curPos;
    if (bitcast<u32>(rn.w) == curMat && dot(rn.xyz, curN) > 0.85 && dot(dp, dp) < 0.5625) {
        return vec4f(r0.rgb, 1.0);
    }
    return vec4f(0.0);
}

fn resolveReflection(layer: u32, layerSize: u32, curPos: vec3f, curN: vec3f, curMat: u32, tapQ: vec4u, tapW: vec4f) -> vec3f {    let layerBase = layer * layerSize;
    let t0 = tapRefl(layerBase, tapQ.x, curPos, curN, curMat);
    let t1 = tapRefl(layerBase, tapQ.y, curPos, curN, curMat);
    let t2 = tapRefl(layerBase, tapQ.z, curPos, curN, curMat);
    let t3 = tapRefl(layerBase, tapQ.w, curPos, curN, curMat);
    let w0 = tapW.x * t0.w;
    let w1 = tapW.y * t1.w;
    let w2 = tapW.z * t2.w;
    let w3 = tapW.w * t3.w;
    let wsum = w0 + w1 + w2 + w3;
    let acc = t0.rgb * w0 + t1.rgb * w1 + t2.rgb * w2 + t3.rgb * w3;
    if (wsum > 1e-4) {
        return acc / wsum;
    }
    let r0 = reflBuf[(layerBase + tapQ.x) * 3u];
    if (r0.w < 0.5) {
        return vec3f(0.0);
    }
    return r0.rgb;
}

fn sampleVolBuf(pix: vec2i, dims: vec2u) -> vec4f {
    let vw = (dims.x + 3u) / 4u;
    let vh = (dims.y + 3u) / 4u;
    let ux = (f32(pix.x) + 0.5) * 0.25 - 0.5;
    let uy = (f32(pix.y) + 0.5) * 0.25 - 0.5;
    let x0 = i32(floor(ux));
    let y0 = i32(floor(uy));
    let fx = ux - f32(x0);
    let fy = uy - f32(y0);
    let hx0 = min(max(u32(clamp(x0, 0, i32(vw) - 1)), 0u), vw - 1u);
    let hx1 = min(max(u32(clamp(x0 + 1, 0, i32(vw) - 1)), 0u), vw - 1u);
    let hy0 = min(max(u32(clamp(y0, 0, i32(vh) - 1)), 0u), vh - 1u);
    let hy1 = min(max(u32(clamp(y0 + 1, 0, i32(vh) - 1)), 0u), vh - 1u);
    let c00 = volBuf[hx0 + hy0 * vw];
    let c10 = volBuf[hx1 + hy0 * vw];
    let c01 = volBuf[hx0 + hy1 * vw];
    let c11 = volBuf[hx1 + hy1 * vw];
    let top = mix(c00, c10, fx);
    let bot = mix(c01, c11, fx);
    return mix(top, bot, fy);
}

@fragment
fn compMain(@builtin(position) fragCoord: vec4f) -> @location(0) vec4f {
    let dims = textureDimensions(sceneTex);
    let pix = min(vec2i(fragCoord.xy), vec2i(dims) - vec2i(1));
    let pixel = u32(pix.y) * dims.x + u32(pix.x);
    let count = min(hitCount[pixel], MAX_HITS);
    var col = textureLoad(sceneTex, pix, 0).rgb;
    if (count > 0u) {
        let base = pixel * MAX_HITS * 2u;
        if (G.rcOn != 0u) {
            let a = gbuf[base];
            let b = gbuf[base + 1u];
            let weight = a.w;
            let mat = bitcast<u32>(b.w);
            let matCount = arrayLength(&materials);
            let m = materials[min(mat, matCount - 1u)];
            // Indirect diffuse only, G-buffer layer 0; metals (metallic=1) have
            // no diffuse albedo. Direct emission and direct specular are already
            // in the scene texture. Probes are layer-0 anchored (rc.wgsl).
            let diffuse = max(m.albedo.rgb, vec3f(0.0)) * (1.0 - clamp(m.params.x, 0.0, 1.0));
            col += weight * diffuse * rcInd[pixel].rgb;
        }
        if (G.reflOn != 0u) {
            let rw2 = (dims.x + 3u) / 4u;
            let rh2 = (dims.y + 3u) / 4u;
            let layerSize = rw2 * rh2;
            // Tap coordinates and bilinear weights are the same for every
            // layer at this pixel; compute them once and reuse across layers.
            let ux = (f32(pix.x) + 0.5) * 0.25 - 0.5;
            let uy = (f32(pix.y) + 0.5) * 0.25 - 0.5;
            let x0 = i32(floor(ux));
            let y0 = i32(floor(uy));
            let fx = ux - f32(x0);
            let fy = uy - f32(y0);
            let hx0 = min(max(u32(clamp(x0, 0, i32(rw2) - 1)), 0u), rw2 - 1u);
            let hx1 = min(max(u32(clamp(x0 + 1, 0, i32(rw2) - 1)), 0u), rw2 - 1u);
            let hy0 = min(max(u32(clamp(y0, 0, i32(rh2) - 1)), 0u), rh2 - 1u);
            let hy1 = min(max(u32(clamp(y0 + 1, 0, i32(rh2) - 1)), 0u), rh2 - 1u);
            let tapQ = vec4u(hx0 + hy0 * rw2, hx1 + hy0 * rw2, hx0 + hy1 * rw2, hx1 + hy1 * rw2);
            let wx0 = 1.0 - fx;
            let wy0 = 1.0 - fy;
            let tapW = vec4f(wx0 * wy0, fx * wy0, wx0 * fy, fx * fy);
            for (var layer = 0u; layer < count; layer++) {
                let lbase = base + layer * 2u;
                let a = gbuf[lbase];
                let b = gbuf[lbase + 1u];
                let r = resolveReflection(layer, layerSize, a.xyz, b.xyz, bitcast<u32>(b.w), tapQ, tapW);
                col += a.w * r;
            }
        }
    }
    if (G.volOn != 0u) {
        let v = sampleVolBuf(pix, dims);
        col = col * clamp(v.a, 0.0, 1.0) + max(v.rgb, vec3f(0.0));
    }
    return vec4f(clamp(max(col, vec3f(0.0)), vec3f(0.0), vec3f(1.0)), 1.0);
}
