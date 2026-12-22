const imports = {
    env: {
        __js_print(ptr, len) {
            const bytes = new Uint8Array(instance.exports.memory.buffer, ptr, len);
            console.log(new TextDecoder("utf-8").decode(bytes));
        },
    },
};

const wasm = await WebAssembly.instantiateStreaming(fetch(`cascades3d.wasm?t=${Date.now()}`), imports);
const instance = wasm.instance;
const canvas = document.querySelector("canvas");
const statsEl = document.getElementById("stats");

const params = new URLSearchParams(location.search);
const cfg = {
    w0: Math.max(8, Math.min(180, parseInt(params.get("w0") ?? "72", 10) || 72)),
    h0: Math.max(6, Math.min(120, parseInt(params.get("h0") ?? "48", 10) || 48)),
    az0: Math.max(4, Math.min(32, parseInt(params.get("az0") ?? "8", 10) || 8)),
    pol0: Math.max(2, Math.min(16, parseInt(params.get("pol0") ?? "8", 10) || 8)),
    levels: Math.max(1, Math.min(8, parseInt(params.get("levels") ?? "4", 10) || 4)),
    t0: Math.max(0.05, Math.min(4.0, parseFloat(params.get("t0") ?? "1.0") || 1.0)),
    exposure: Math.max(0.05, Math.min(16, parseFloat(params.get("exposure") ?? "1.6") || 1.6)),
};

const RES_W = 720;
const RES_H = 480;
const REF_SPP = 4;
const MAX_REF_SAMPLES = 512;
const VIEW_NAMES = ["final", "indirect", "direct"];

// Camera shared with the scene framing (JS builds the basis written to the
// uniform; the shader reconstructs rays from it).
const CAM_POS = [0.2, 2.9, 5.4];
const CAM_TARGET = [0.0, 0.95, -0.4];
const CAM_UP = [0.0, 1.0, 0.0];
const FOV_DEG = 52.0;

function vsub(a, b) { return [a[0] - b[0], a[1] - b[1], a[2] - b[2]]; }
function vcross(a, b) { return [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]]; }
function vnorm(a) { const l = Math.hypot(a[0], a[1], a[2]) || 1; return [a[0] / l, a[1] / l, a[2] / l]; }
const camFwd = vnorm(vsub(CAM_TARGET, CAM_POS));
const camRight = vnorm(vcross(camFwd, CAM_UP));
const camUp = vcross(camRight, camFwd);
const tanHalfFov = Math.tan(FOV_DEG * 0.5 * Math.PI / 180);

const state = {
    mode: params.get("mode") === "ref" ? 1 : 0,
    viewMode: params.get("view") === "indirect" ? 1 : params.get("view") === "direct" ? 2 : 0,
    paused: params.get("paused") === "1" || params.get("mode") === "ref",
    simTime: parseFloat(params.get("time") ?? "0") || 0,
    exposure: cfg.exposure,
};

instance.exports._init(cfg.w0, cfg.h0, cfg.az0, cfg.pol0, cfg.levels, cfg.t0);

const mem = () => instance.exports.memory.buffer;

// Read cascade metas (64 bytes each) from the scene uniform image.
const rawMetaBytes = new Uint8Array(mem(), instance.exports.meta_ptr(), instance.exports.meta_bytes());
const metaView = new DataView(rawMetaBytes.buffer, rawMetaBytes.byteOffset, rawMetaBytes.byteLength);
const meta = [];
for (let i = 0; i < cfg.levels; i++) {
    const o = i * 64;
    meta.push({
        offset: metaView.getUint32(o + 0, true),
        probeOffset: metaView.getUint32(o + 4, true),
        w: metaView.getUint32(o + 8, true),
        h: metaView.getUint32(o + 12, true),
        az: metaView.getUint32(o + 16, true),
        pol: metaView.getUint32(o + 20, true),
        dirs: metaView.getUint32(o + 24, true),
        doubleAz: metaView.getUint32(o + 28, true),
        stepX: metaView.getFloat32(o + 32, true),
        stepY: metaView.getFloat32(o + 36, true),
        originX: metaView.getFloat32(o + 40, true),
        originY: metaView.getFloat32(o + 44, true),
        t0: metaView.getFloat32(o + 48, true),
        t1: metaView.getFloat32(o + 52, true),
    });
}
const totalTexels = instance.exports.total_texels_get();
const totalProbes = instance.exports.total_probes_get();
const primCount = instance.exports.prim_count_get();
const sceneBytes = instance.exports.scene_bytes();
const sun = new Float32Array(new Float32Array(mem(), instance.exports.sun_ptr(), instance.exports.sun_bytes() / 4));

let device, context, canvasFormat, module, bindGroupLayout, bindGroup, fragBindGroup;
let uniformBuffer, sceneBuffer, cascadesBuffer, probeDataBuffer, probeIrrBuffer, gbufBuffer;
let outRcBuf, outRefBuf, refAccBuf;
let pipelines = {};
let querySet = null, tsResolveBuf = null;
const tsRing = [];
let hasTimestamps = false;
let tsNext = 0;
let tsRecs = [];
let gpuMs = null;

let refSamples = 0;
let lastRefTime = NaN;
let lastCompare = null;
let lastTickNow = null;
let statsStart = 0;
let statsFrames = 0;
let shaderLog = "";

function fitCanvas() {
    const s = Math.min(innerWidth / canvas.width, innerHeight / canvas.height);
    canvas.style.width = Math.round(canvas.width * s) + "px";
    canvas.style.height = Math.round(canvas.height * s) + "px";
}
window.addEventListener("resize", fitCanvas);
fitCanvas();

if (!navigator.gpu) throw new Error("WebGPU is not supported in this browser.");
await initWebGPU();
requestAnimationFrame(frame);

async function initWebGPU() {
    const adapter = await navigator.gpu.requestAdapter();
    if (!adapter) throw new Error("WebGPU is not supported in this browser.");
    hasTimestamps = adapter.features.has("timestamp-query");
    device = await adapter.requestDevice(hasTimestamps ? { requiredFeatures: ["timestamp-query"] } : {});
    device.addEventListener("uncapturederror", (e) => {
        console.error("WebGPU uncaptured error:", e.error ? e.error.message : e);
    });

    context = canvas.getContext("webgpu");
    canvasFormat = navigator.gpu.getPreferredCanvasFormat();
    context.configure({ device, format: canvasFormat });

    device.pushErrorScope("validation");

    const shaderCode = new TextDecoder("utf-8").decode(new Uint8Array(mem(), instance.exports.shader_ptr(), instance.exports.shader_len()));
    module = device.createShaderModule({ label: "RC3D Lab Shader", code: shaderCode });
    for (const m of (await module.getCompilationInfo()).messages) {
        shaderLog += `WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}\n`;
    }

    bindGroupLayout = device.createBindGroupLayout({
        entries: [
            { binding: 0, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform", hasDynamicOffset: true, minBindingSize: 160 } },
            { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform", minBindingSize: sceneBytes } },
            { binding: 2, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
            { binding: 3, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
            { binding: 4, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
            { binding: 5, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
            { binding: 6, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
            { binding: 7, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
            { binding: 8, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
        ],
    });
    // Fragment stage reads outRc/outRef through read-only bindings in a
    // separate layout so no pass sees a buffer as both read_write and read.
    const fragBindGroupLayout = device.createBindGroupLayout({
        entries: [
            { binding: 0, visibility: GPUShaderStage.FRAGMENT, buffer: { type: "uniform", hasDynamicOffset: true, minBindingSize: 160 } },
            { binding: 9, visibility: GPUShaderStage.FRAGMENT, buffer: { type: "read-only-storage" } },
            { binding: 10, visibility: GPUShaderStage.FRAGMENT, buffer: { type: "read-only-storage" } },
        ],
    });
    const pipelineLayout = device.createPipelineLayout({ bindGroupLayouts: [bindGroupLayout] });
    const fragPipelineLayout = device.createPipelineLayout({ bindGroupLayouts: [fragBindGroupLayout] });

    const cp = (entryPoint) => device.createComputePipeline({
        layout: pipelineLayout,
        compute: { module, entryPoint },
    });
    for (const name of ["primaryMain", "probePrepMain", "fillMain", "mergeMain", "probeIrrMain", "resolveMain", "refMain", "refResolveMain"]) {
        pipelines[name] = cp(name);
    }
    const renderPipeline = device.createRenderPipeline({
        layout: fragPipelineLayout,
        vertex: { module, entryPoint: "vertexMain" },
        fragment: { module, entryPoint: "pixelMain", targets: [{ format: canvasFormat }] },
        primitive: { topology: "triangle-list" },
    });
    pipelines["render"] = renderPipeline;

    const err = await device.popErrorScope();
    if (err) console.error("WebGPU validation error:", err);

    const S = GPUBufferUsage;
    uniformBuffer = device.createBuffer({ size: 256 * cfg.levels, usage: S.UNIFORM | S.COPY_DST });
    sceneBuffer = device.createBuffer({ size: sceneBytes, usage: S.UNIFORM | S.COPY_DST });
    cascadesBuffer = device.createBuffer({ size: Math.max(totalTexels * 16, 16), usage: S.STORAGE | S.COPY_SRC });
    probeDataBuffer = device.createBuffer({ size: Math.max(totalProbes * 2 * 16, 16), usage: S.STORAGE });
    probeIrrBuffer = device.createBuffer({ size: Math.max(totalProbes * 16, 16), usage: S.STORAGE });
    gbufBuffer = device.createBuffer({ size: Math.max(RES_W * RES_H * 2 * 16, 16), usage: S.STORAGE });
    outRcBuf = device.createBuffer({ size: RES_W * RES_H * 16, usage: S.STORAGE | S.COPY_SRC });
    outRefBuf = device.createBuffer({ size: RES_W * RES_H * 16, usage: S.STORAGE | S.COPY_SRC });
    refAccBuf = device.createBuffer({ size: RES_W * RES_H * 16, usage: S.STORAGE | S.COPY_DST });

    bindGroup = device.createBindGroup({
        layout: bindGroupLayout,
        entries: [
            { binding: 0, resource: { buffer: uniformBuffer, offset: 0, size: 256 } },
            { binding: 1, resource: { buffer: sceneBuffer } },
            { binding: 2, resource: { buffer: cascadesBuffer } },
            { binding: 3, resource: { buffer: probeDataBuffer } },
            { binding: 4, resource: { buffer: probeIrrBuffer } },
            { binding: 5, resource: { buffer: gbufBuffer } },
            { binding: 6, resource: { buffer: outRcBuf } },
            { binding: 7, resource: { buffer: outRefBuf } },
            { binding: 8, resource: { buffer: refAccBuf } },
        ],
    });
    fragBindGroup = device.createBindGroup({
        layout: fragBindGroupLayout,
        entries: [
            { binding: 0, resource: { buffer: uniformBuffer, offset: 0, size: 256 } },
            { binding: 9, resource: { buffer: outRcBuf } },
            { binding: 10, resource: { buffer: outRefBuf } },
        ],
    });

    if (hasTimestamps) {
        querySet = device.createQuerySet({ type: "timestamp", count: 32 });
        tsResolveBuf = device.createBuffer({ size: 32 * 8, usage: S.QUERY_RESOLVE | S.COPY_SRC });
        for (let i = 0; i < 3; i++) {
            tsRing.push({ buf: device.createBuffer({ size: 32 * 8, usage: S.COPY_DST | S.MAP_READ }), busy: false });
        }
    }

    window.addEventListener("keydown", (e) => {
        if (e.code === "Space") {
            togglePause();
            e.preventDefault();
        } else if (e.code === "KeyG") {
            setMode(state.mode === 0 ? 1 : 0);
        } else if (e.code === "KeyV") {
            setView((state.viewMode + 1) % 3);
        } else if (e.code === "KeyM") {
            compare();
        }
    });

    window.__rc = {
        state,
        setMode,
        setView,
        setPause: (p) => { state.paused = p; lastRefTime = NaN; lastCompare = null; },
        setTime: (t) => { state.simTime = t; lastRefTime = NaN; lastCompare = null; },
        setExposure: (v) => { state.exposure = v; lastCompare = null; },
        compare,
        info: () => ({ meta, totalTexels, totalProbes, cfg, viewNames: VIEW_NAMES, gpuMs, refSamples, lastCompare, hasTimestamps, primCount, sceneBytes, state: { ...state } }),
    };
}

function togglePause() {
    state.paused = !state.paused;
    lastRefTime = NaN;
    lastCompare = null;
}
function setMode(m) {
    state.mode = m ? 1 : 0;
    if (state.mode === 1) state.paused = true;
    lastRefTime = NaN;
    lastCompare = null;
}
function setView(v) {
    state.viewMode = ((v % 3) + 3) % 3;
    lastCompare = null;
}

const uniformBytes = new ArrayBuffer(256 * cfg.levels);
const uf = new Float32Array(uniformBytes);
const uu = new Uint32Array(uniformBytes);

function fillUniforms(time, refBase, refSpp) {
    uf[0] = RES_W;
    uf[1] = RES_H;
    uf[2] = time;
    uf[3] = state.exposure;
    uf[4] = CAM_POS[0];
    uf[5] = CAM_POS[1];
    uf[6] = CAM_POS[2];
    uf[7] = tanHalfFov;
    uf[8] = camRight[0];
    uf[9] = camRight[1];
    uf[10] = camRight[2];
    uf[11] = 0;
    uf[12] = camUp[0];
    uf[13] = camUp[1];
    uf[14] = camUp[2];
    uf[15] = 0;
    uf[16] = camFwd[0];
    uf[17] = camFwd[1];
    uf[18] = camFwd[2];
    uf[19] = 0;
    uu[20] = primCount;
    uu[21] = cfg.levels;
    uu[22] = totalTexels;
    uu[23] = totalProbes;
    uu[24] = state.viewMode;
    uu[25] = state.mode;
    uu[26] = refSamples;
    uu[27] = refSpp;
    uf[28] = sun[0];
    uf[29] = sun[1];
    uf[30] = sun[2];
    uf[31] = sun[3];
    uf[32] = sun[4];
    uf[33] = sun[5];
    uf[34] = sun[6];
    uf[35] = 0;
    uu[36] = 0;
    uu[37] = refBase;
    uu[38] = 0;
    uu[39] = 0;
    for (let s = 1; s < cfg.levels; s++) {
        uu.copyWithin(s * 64, 0, 40);
        uu[s * 64 + 36] = s - 1;
    }
}

function passOpts(label) {
    const o = { label };
    if (hasTimestamps && tsNext + 2 <= 32) {
        const i0 = tsNext;
        tsNext += 2;
        tsRecs.push([label, i0, i0 + 1]);
        o.timestampWrites = { querySet, beginningOfPassWriteIndex: i0, endOfPassWriteIndex: i0 + 1 };
    }
    return o;
}

function frame(now) {
    if (lastTickNow === null) lastTickNow = now;
    if (!state.paused) state.simTime += (now - lastTickNow) * 0.001;
    lastTickNow = now;

    instance.exports._update(state.simTime);
    device.queue.writeBuffer(sceneBuffer, 0, new Uint8Array(mem(), instance.exports.scene_ptr(), sceneBytes));

    const wantRef = state.mode === 1;
    let clearRef = false;
    let doRef = false;
    let refBase = 0;
    if (wantRef) {
        if (state.paused) {
            if (state.simTime !== lastRefTime) {
                clearRef = true;
                lastRefTime = state.simTime;
                refSamples = 0;
            }
            if (refSamples < MAX_REF_SAMPLES) {
                doRef = true;
                refBase = refSamples;
                refSamples = Math.min(MAX_REF_SAMPLES, refSamples + REF_SPP);
            }
        } else {
            clearRef = true;
            lastRefTime = NaN;
            refBase = 0;
            doRef = true;
            refSamples = REF_SPP;
        }
    } else {
        lastRefTime = NaN;
        refSamples = 0;
    }

    fillUniforms(state.simTime, refBase, REF_SPP);
    device.queue.writeBuffer(uniformBuffer, 0, uniformBytes);

    const encoder = device.createCommandEncoder();
    tsNext = 0;
    tsRecs = [];

    const dispatch = (label, pipelineName, groupsX, groupsY, groupsZ, dynOffset) => {
        const pass = encoder.beginComputePass(passOpts(label));
        pass.setPipeline(pipelines[pipelineName]);
        pass.setBindGroup(0, bindGroup, [dynOffset ?? 0]);
        pass.dispatchWorkgroups(groupsX, groupsY ?? 1, groupsZ ?? 1);
        pass.end();
    };

    dispatch("primary", "primaryMain", Math.ceil(RES_W / 8), Math.ceil(RES_H / 8), 1, 0);
    dispatch("prep", "probePrepMain", Math.ceil(totalProbes / 64), 1, 1, 0);
    dispatch("fill", "fillMain", Math.ceil(totalTexels / 64), 1, 1, 0);
    for (let s = cfg.levels - 1; s >= 1; s--) {
        const m = meta[s - 1];
        dispatch("merge", "mergeMain", Math.ceil((m.w * m.h * m.dirs) / 64), 1, 1, s * 256);
    }
    const m0 = meta[0];
    dispatch("irr", "probeIrrMain", Math.ceil((m0.w * m0.h) / 64), 1, 1, 0);
    dispatch("resolve", "resolveMain", Math.ceil(RES_W / 8), Math.ceil(RES_H / 8), 1, 0);
    if (wantRef) {
        if (clearRef) encoder.clearBuffer(refAccBuf);
        if (doRef) dispatch("ref", "refMain", Math.ceil(RES_W / 8), Math.ceil(RES_H / 8), 1, 0);
        dispatch("refResolve", "refResolveMain", Math.ceil(RES_W / 8), Math.ceil(RES_H / 8), 1, 0);
    }
    {
        const desc = passOpts("render");
        desc.colorAttachments = [{
            view: context.getCurrentTexture().createView(),
            loadOp: "clear",
            clearValue: { r: 0, g: 0, b: 0, a: 1 },
            storeOp: "store",
        }];
        const pass = encoder.beginRenderPass(desc);
        pass.setPipeline(pipelines["render"]);
        pass.setBindGroup(0, fragBindGroup, [0]);
        pass.draw(3);
        pass.end();
    }

    let slot = null;
    if (hasTimestamps && querySet) {
        slot = tsRing.find((s) => !s.busy) ?? null;
        if (slot) {
            encoder.resolveQuerySet(querySet, 0, 32, tsResolveBuf, 0);
            encoder.copyBufferToBuffer(tsResolveBuf, 0, slot.buf, 0, 32 * 8);
        }
    }
    device.queue.submit([encoder.finish()]);

    if (slot) {
        slot.busy = true;
        const recs = tsRecs.slice();
        slot.buf.mapAsync(GPUMapMode.READ).then(() => {
            const t = new BigUint64Array(slot.buf.getMappedRange());
            const acc = { primary: 0, prep: 0, fill: 0, merge: 0, irr: 0, resolve: 0, ref: 0, refResolve: 0, render: 0 };
            for (const [name, i0, i1] of recs) {
                const ms = Number(t[i1] - t[i0]) / 1e6;
                if (name === "merge") acc.merge += ms;
                else if (name === "refResolve") acc.refResolve += ms;
                else if (name in acc) acc[name] += ms;
            }
            acc.total = acc.primary + acc.prep + acc.fill + acc.merge + acc.irr + acc.resolve + acc.ref + acc.refResolve + acc.render;
            gpuMs = acc;
            slot.buf.unmap();
            slot.busy = false;
        }).catch(() => { slot.busy = false; });
    }

    statsFrames++;
    if (statsStart === 0) statsStart = now;
    if (now - statsStart >= 500) {
        const fps = (statsFrames * 1000 / (now - statsStart)).toFixed(1);
        let txt = `${shaderLog}${fps} fps  ${RES_W}x${RES_H}  ${cfg.levels} cascades  ${totalTexels} texels  ${totalProbes} probes\n`;
        txt += `${state.paused ? "paused" : "playing"} t=${state.simTime.toFixed(2)}  view=${VIEW_NAMES[state.viewMode]}  mode=${wantRef ? "reference" : "cascades"}`;
        if (wantRef) txt += `  ref ${refSamples}/${MAX_REF_SAMPLES} spp`;
        txt += "\n";
        if (gpuMs) {
            txt += `GPU ${gpuMs.total.toFixed(2)} ms: primary ${gpuMs.primary.toFixed(2)}, prep ${gpuMs.prep.toFixed(2)}, fill ${gpuMs.fill.toFixed(2)}, merge ${gpuMs.merge.toFixed(2)}, irr ${gpuMs.irr.toFixed(2)}, resolve ${gpuMs.resolve.toFixed(2)}`;
            if (wantRef) txt += `, ref ${(gpuMs.ref + gpuMs.refResolve).toFixed(2)}`;
            txt += `, render ${gpuMs.render.toFixed(2)}\n`;
        }
        if (lastCompare) {
            const c = lastCompare;
            txt += `compare: mean|d| ${c.meanAbs.toFixed(2)}/255  rmse ${c.rmse.toFixed(2)}  max ${c.maxAbs.toFixed(1)}  (view=${VIEW_NAMES[c.viewMode]}, ${c.spp} spp)\n`;
        }
        statsEl.textContent = txt;
        statsStart = now;
        statsFrames = 0;
    }
    requestAnimationFrame(frame);
}

async function compare() {
    if (!device) return null;
    const n = RES_W * RES_H * 16;
    const S = GPUBufferUsage;
    const a = device.createBuffer({ size: n, usage: S.COPY_DST | S.MAP_READ });
    const b = device.createBuffer({ size: n, usage: S.COPY_DST | S.MAP_READ });
    const enc = device.createCommandEncoder();
    enc.copyBufferToBuffer(outRcBuf, 0, a, 0, n);
    enc.copyBufferToBuffer(outRefBuf, 0, b, 0, n);
    device.queue.submit([enc.finish()]);
    await a.mapAsync(GPUMapMode.READ);
    await b.mapAsync(GPUMapMode.READ);
    const fa = new Float32Array(a.getMappedRange());
    const fb = new Float32Array(b.getMappedRange());
    const exp = state.exposure;
    const worst = [];
    let sumAbs = 0, sumSq = 0, maxAbs = 0;
    const count = RES_W * RES_H * 3;
    for (let i = 0; i < RES_W * RES_H; i++) {
        let pd = 0;
        for (let c = 0; c < 3; c++) {
            const va = Math.pow(1 - Math.exp(-Math.max(fa[i * 4 + c], 0) * exp), 1 / 2.2) * 255;
            const vb = Math.pow(1 - Math.exp(-Math.max(fb[i * 4 + c], 0) * exp), 1 / 2.2) * 255;
            const d = Math.abs(va - vb);
            sumAbs += d;
            sumSq += d * d;
            pd += d;
            if (d > maxAbs) maxAbs = d;
        }
        pd /= 3;
        if (worst.length < 6 || pd > worst[worst.length - 1].d) {
            worst.push({ x: i % RES_W, y: (i / RES_W) | 0, d: pd, rc: Array.from(fa.subarray(i * 4, i * 4 + 3)), ref: Array.from(fb.subarray(i * 4, i * 4 + 3)) });
            worst.sort((p, q) => q.d - p.d);
            if (worst.length > 6) worst.pop();
        }
    }
    a.unmap(); b.unmap(); a.destroy(); b.destroy();
    const meanAbs = sumAbs / count;
    const rmse = Math.sqrt(sumSq / count);
    lastCompare = { meanAbs, rmse, maxAbs, spp: refSamples, viewMode: state.viewMode, paused: state.paused, worst };
    console.log("RC3D compare", lastCompare);
    return lastCompare;
}
