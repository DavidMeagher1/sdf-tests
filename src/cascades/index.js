const imports = {
    env: {
        __js_print(ptr, len) {
            const bytes = new Uint8Array(instance.exports.memory.buffer, ptr, len);
            console.log(new TextDecoder("utf-8").decode(bytes));
        },
    },
};

const wasm = await WebAssembly.instantiateStreaming(fetch(`cascades.wasm?t=${Date.now()}`), imports);
const instance = wasm.instance;
const canvas = document.querySelector("canvas");
const statsEl = document.getElementById("stats");

const params = new URLSearchParams(location.search);
const cfg = {
    w0: Math.max(9, Math.min(361, parseInt(params.get("w0") ?? "181", 10) || 181)),
    h0: Math.max(7, Math.min(241, parseInt(params.get("h0") ?? "121", 10) || 121)),
    n0: Math.max(4, Math.min(64, parseInt(params.get("n0") ?? "8", 10) || 8)),
    levels: Math.max(1, Math.min(8, parseInt(params.get("levels") ?? "7", 10) || 7)),
    t0: Math.max(0.25, Math.min(8, parseFloat(params.get("t0") ?? "6") || 6)),
    exposure: Math.max(0.05, Math.min(16, parseFloat(params.get("exposure") ?? "1.6") || 1.6)),
    halfW: 3.0,
    halfH: 2.0,
};

const RES_W = 720;
const RES_H = 480;
const REF_SPP = 4;
const MAX_REF_SAMPLES = 512;

const viewNames = ["final", "indirect", "direct", "c0dir"];
const state = {
    mode: params.get("mode") === "ref" ? 1 : 0,
    viewMode: Math.max(0, Math.min(3, parseInt(params.get("view") ?? "0", 10) || 0)),
    paused: params.get("paused") === "1" || params.get("mode") === "ref",
    simTime: parseFloat(params.get("time") ?? "0") || 0,
    exposure: cfg.exposure,
};
if (params.get("view") === "indirect") state.viewMode = 1;
if (params.get("view") === "direct") state.viewMode = 2;

instance.exports._init(cfg.w0, cfg.h0, cfg.n0, cfg.levels, cfg.t0);

const mem = () => instance.exports.memory.buffer;
const metaBytes = new Uint8Array(mem(), instance.exports.meta_ptr(), instance.exports.meta_bytes());
const metaView = new DataView(metaBytes.buffer, metaBytes.byteOffset, metaBytes.byteLength);
const meta = [];
let totalTexels = 0;
for (let i = 0; i < cfg.levels; i++) {
    const o = i * 32;
    const m = {
        offset: metaView.getUint32(o, true),
        w: metaView.getUint32(o + 4, true),
        h: metaView.getUint32(o + 8, true),
        dirs: metaView.getUint32(o + 12, true),
        dp: metaView.getFloat32(o + 16, true),
        t0: metaView.getFloat32(o + 20, true),
        t1: metaView.getFloat32(o + 24, true),
    };
    meta.push(m);
    totalTexels = m.offset + m.w * m.h * m.dirs;
}
const primCount = instance.exports.prim_count_get();
const sun = new Float32Array(new Float32Array(mem(), instance.exports.sun_ptr(), instance.exports.sun_bytes() / 4));

let device, context, canvasFormat, module, bindGroupLayout, bindGroup, fragBindGroup, uniformBuffer, primsBuffer;
let fillPipeline, mergePipeline, resolvePipeline, refPipeline, refResolvePipeline, renderPipeline;
let cascadeBuffer, outRcBuf, outRefBuf, refAccBuf;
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

if (!navigator.gpu) {
    throw new Error("WebGPU is not supported in this browser.");
}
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
    module = device.createShaderModule({ label: "RC Lab Shader", code: shaderCode });
    for (const m of (await module.getCompilationInfo()).messages) {
        shaderLog += `WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}\n`;
    }

    bindGroupLayout = device.createBindGroupLayout({
        entries: [
            { binding: 0, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform", hasDynamicOffset: true, minBindingSize: 112 } },
            { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 2, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 3, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 4, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
            { binding: 5, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
            { binding: 6, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
            { binding: 7, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
        ],
    });
    // The fragment stage reads outRc/outRef through read-only bindings in a
    // separate layout so no pass binding sees the same buffer as both
    // read_write and read-only storage.
    const fragBindGroupLayout = device.createBindGroupLayout({
        entries: [
            { binding: 0, visibility: GPUShaderStage.FRAGMENT, buffer: { type: "uniform", hasDynamicOffset: true, minBindingSize: 112 } },
            { binding: 8, visibility: GPUShaderStage.FRAGMENT, buffer: { type: "read-only-storage" } },
            { binding: 9, visibility: GPUShaderStage.FRAGMENT, buffer: { type: "read-only-storage" } },
        ],
    });
    const pipelineLayout = device.createPipelineLayout({ bindGroupLayouts: [bindGroupLayout] });
    const fragPipelineLayout = device.createPipelineLayout({ bindGroupLayouts: [fragBindGroupLayout] });

    const cp = (entryPoint) => device.createComputePipeline({
        layout: pipelineLayout,
        compute: { module, entryPoint },
    });
    fillPipeline = cp("fillMain");
    mergePipeline = cp("mergeMain");
    resolvePipeline = cp("resolveMain");
    refPipeline = cp("refMain");
    refResolvePipeline = cp("refResolveMain");

    renderPipeline = device.createRenderPipeline({
        layout: fragPipelineLayout,
        vertex: { module, entryPoint: "vertexMain" },
        fragment: { module, entryPoint: "pixelMain", targets: [{ format: canvasFormat }] },
        primitive: { topology: "triangle-list" },
    });

    const err = await device.popErrorScope();
    if (err) console.error("WebGPU validation error:", err);

    const S = GPUBufferUsage;
    uniformBuffer = device.createBuffer({ size: 256 * cfg.levels, usage: S.UNIFORM | S.COPY_DST });
    primsBuffer = device.createBuffer({ size: Math.max(instance.exports.prims_bytes(), 32), usage: S.STORAGE | S.COPY_DST });
    const materialsBuffer = device.createBuffer({ size: Math.max(instance.exports.materials_bytes(), 32), usage: S.STORAGE | S.COPY_DST });
    device.queue.writeBuffer(materialsBuffer, 0, new Uint8Array(mem(), instance.exports.materials_ptr(), instance.exports.materials_bytes()));
    const metaBuffer = device.createBuffer({ size: metaBytes.byteLength, usage: S.STORAGE | S.COPY_DST });
    device.queue.writeBuffer(metaBuffer, 0, metaBytes);
    cascadeBuffer = device.createBuffer({ size: Math.max(totalTexels * 16, 16), usage: S.STORAGE | S.COPY_SRC });
    outRcBuf = device.createBuffer({ size: RES_W * RES_H * 16, usage: S.STORAGE | S.COPY_SRC });
    outRefBuf = device.createBuffer({ size: RES_W * RES_H * 16, usage: S.STORAGE | S.COPY_SRC });
    refAccBuf = device.createBuffer({ size: RES_W * RES_H * 16, usage: S.STORAGE | S.COPY_DST });

    bindGroup = device.createBindGroup({
        layout: bindGroupLayout,
        entries: [
            { binding: 0, resource: { buffer: uniformBuffer, offset: 0, size: 256 } },
            { binding: 1, resource: { buffer: primsBuffer } },
            { binding: 2, resource: { buffer: materialsBuffer } },
            { binding: 3, resource: { buffer: metaBuffer } },
            { binding: 4, resource: { buffer: cascadeBuffer } },
            { binding: 5, resource: { buffer: outRcBuf } },
            { binding: 6, resource: { buffer: outRefBuf } },
            { binding: 7, resource: { buffer: refAccBuf } },
        ],
    });
    fragBindGroup = device.createBindGroup({
        layout: fragBindGroupLayout,
        entries: [
            { binding: 0, resource: { buffer: uniformBuffer, offset: 0, size: 256 } },
            { binding: 8, resource: { buffer: outRcBuf } },
            { binding: 9, resource: { buffer: outRefBuf } },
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
            setView((state.viewMode + 1) % 4);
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
        readPixel,
        readTexel,
        exports: instance.exports,
        info: () => ({ meta, totalTexels, cfg, viewNames, gpuMs, refSamples, lastCompare, hasTimestamps, state: { ...state } }),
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
    state.viewMode = ((v % 4) + 4) % 4;
    lastCompare = null;
}

const uniformBytes = new ArrayBuffer(256 * cfg.levels);
const uf = new Float32Array(uniformBytes);
const uu = new Uint32Array(uniformBytes);

function fillUniforms(time, refBase, refSpp, doRef) {
    uf[0] = RES_W;
    uf[1] = RES_H;
    uf[2] = time;
    uf[3] = state.exposure;
    uf[4] = cfg.halfW;
    uf[5] = cfg.halfH;
    uf[6] = -cfg.halfW;
    uf[7] = -cfg.halfH;
    uu[8] = primCount;
    uu[9] = cfg.levels;
    uu[10] = totalTexels;
    uu[11] = 0;
    uu[12] = state.viewMode;
    uu[13] = state.mode;
    uu[14] = refSamples;
    uu[15] = REF_SPP;
    uf[16] = sun[0];
    uf[17] = sun[1];
    uf[18] = sun[2];
    uf[19] = sun[3];
    uf[20] = sun[4];
    uf[21] = sun[5];
    uf[22] = 0;
    uf[23] = 0;
    uu[24] = 0;
    uu[25] = refBase;
    uu[26] = 0;
    uu[27] = 0;
    // Merge slots: slot s (1..levels-1) merges cascade (s-1) with (s).
    for (let s = 1; s < cfg.levels; s++) {
        uu.copyWithin(s * 64, 0, 28);
        uu[s * 64 + 24] = s - 1;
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
    device.queue.writeBuffer(primsBuffer, 0, new Uint8Array(mem(), instance.exports.prims_ptr(), instance.exports.prims_bytes()));

    // Decide reference accumulation for this frame.
    const wantRef = state.mode === 1;
    let clearRef = false;
    let doRef = false;
    let refBase = 0;
    let refSpp = REF_SPP;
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
            refSpp = REF_SPP;
            refSamples = REF_SPP;
        }
    } else {
        lastRefTime = NaN;
        refSamples = 0;
    }

    fillUniforms(state.simTime, refBase, refSpp, doRef);
    device.queue.writeBuffer(uniformBuffer, 0, uniformBytes);

    const encoder = device.createCommandEncoder();
    tsNext = 0;
    tsRecs = [];

    {
        const pass = encoder.beginComputePass(passOpts("fill"));
        pass.setPipeline(fillPipeline);
        pass.setBindGroup(0, bindGroup, [0]);
        pass.dispatchWorkgroups(Math.ceil(totalTexels / 64));
        pass.end();
    }
    for (let s = cfg.levels - 1; s >= 1; s--) {
        const m = meta[s - 1];
        const pass = encoder.beginComputePass(passOpts("merge"));
        pass.setPipeline(mergePipeline);
        pass.setBindGroup(0, bindGroup, [s * 256]);
        pass.dispatchWorkgroups(Math.ceil((m.w * m.h * m.dirs) / 64));
        pass.end();
    }
    {
        const pass = encoder.beginComputePass(passOpts("resolve"));
        pass.setPipeline(resolvePipeline);
        pass.setBindGroup(0, bindGroup, [0]);
        pass.dispatchWorkgroups(Math.ceil(RES_W / 8), Math.ceil(RES_H / 8));
        pass.end();
    }
    if (wantRef) {
        if (clearRef) encoder.clearBuffer(refAccBuf);
        if (doRef) {
            const pass = encoder.beginComputePass(passOpts("ref"));
            pass.setPipeline(refPipeline);
            pass.setBindGroup(0, bindGroup, [0]);
            pass.dispatchWorkgroups(Math.ceil(RES_W / 8), Math.ceil(RES_H / 8));
            pass.end();
        }
        const pass = encoder.beginComputePass(passOpts("refResolve"));
        pass.setPipeline(refResolvePipeline);
        pass.setBindGroup(0, bindGroup, [0]);
        pass.dispatchWorkgroups(Math.ceil(RES_W / 8), Math.ceil(RES_H / 8));
        pass.end();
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
        pass.setPipeline(renderPipeline);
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
            const acc = { fill: 0, merge: 0, resolve: 0, ref: 0, refResolve: 0, render: 0 };
            for (const [name, i0, i1] of recs) {
                const ms = Number(t[i1] - t[i0]) / 1e6;
                if (name === "merge") acc.merge += ms;
                else if (name in acc) acc[name] += ms;
            }
            acc.total = acc.fill + acc.merge + acc.resolve + acc.ref + acc.refResolve + acc.render;
            gpuMs = acc;
            slot.buf.unmap();
            slot.busy = false;
        }).catch(() => { slot.busy = false; });
    }

    statsFrames++;
    if (statsStart === 0) statsStart = now;
    if (now - statsStart >= 500) {
        const fps = (statsFrames * 1000 / (now - statsStart)).toFixed(1);
        let txt = `${shaderLog}${fps} fps  ${RES_W}x${RES_H}  ${cfg.levels} cascades  ${totalTexels} texels\n`;
        txt += `${state.paused ? "paused" : "playing"} t=${state.simTime.toFixed(2)}  view=${viewNames[state.viewMode]}  mode=${wantRef ? "reference" : "cascades"}`;
        if (wantRef) txt += `  ref ${refSamples}/${MAX_REF_SAMPLES} spp`;
        txt += "\n";
        if (gpuMs) {
            txt += `GPU ${gpuMs.total.toFixed(2)} ms: fill ${gpuMs.fill.toFixed(2)}, merge ${gpuMs.merge.toFixed(2)}, resolve ${gpuMs.resolve.toFixed(2)}`;
            if (wantRef) txt += `, ref ${(gpuMs.ref + gpuMs.refResolve).toFixed(2)}`;
            txt += `, render ${gpuMs.render.toFixed(2)}\n`;
        }
        if (lastCompare) {
            const c = lastCompare;
            txt += `compare: mean|d| ${c.meanAbs.toFixed(2)}/255  rmse ${c.rmse.toFixed(2)}  max ${c.maxAbs.toFixed(1)}  (view=${viewNames[c.viewMode]}, ${c.spp} spp)\n`;
        }
        statsEl.textContent = txt;
        statsStart = now;
        statsFrames = 0;
    }
    requestAnimationFrame(frame);
}

async function readTexel(texelIndex) {
    const S = GPUBufferUsage;
    const st = device.createBuffer({ size: 16, usage: S.COPY_DST | S.MAP_READ });
    const enc = device.createCommandEncoder();
    enc.copyBufferToBuffer(cascadeBuffer, texelIndex * 16, st, 0, 16);
    device.queue.submit([enc.finish()]);
    await st.mapAsync(GPUMapMode.READ);
    const v = Array.from(new Float32Array(st.getMappedRange()));
    st.unmap();
    st.destroy();
    return v;
}

async function readPixel(which, x, y) {
    const buf = which === "acc" ? refAccBuf : which === "ref" ? outRefBuf : outRcBuf;
    const S = GPUBufferUsage;
    const st = device.createBuffer({ size: 16, usage: S.COPY_DST | S.MAP_READ });
    const enc = device.createCommandEncoder();
    enc.copyBufferToBuffer(buf, (x + y * RES_W) * 16, st, 0, 16);
    device.queue.submit([enc.finish()]);
    await st.mapAsync(GPUMapMode.READ);
    const v = Array.from(new Float32Array(st.getMappedRange()));
    st.unmap();
    st.destroy();
    return v;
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
    let exp = state.exposure;
    let worst = [];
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
            worst.sort((a, b) => b.d - a.d);
            if (worst.length > 6) worst.pop();
        }
    }
    a.unmap(); b.unmap(); a.destroy(); b.destroy();
    const meanAbs = sumAbs / count;
    const rmse = Math.sqrt(sumSq / count);
    lastCompare = {
        meanAbs,
        rmse,
        maxAbs,
        spp: refSamples,
        viewMode: state.viewMode,
        paused: state.paused,
        worst,
    };
    console.log("RC compare", lastCompare);
    return lastCompare;
}
