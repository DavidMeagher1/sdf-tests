const { createCameraControls } = await import("./camera_controls.js?t=" + Date.now());
const imports = {
    env: {
        __js_print(ptr, len) {
            const bytes = new Uint8Array(instance.exports.memory.buffer, ptr, len);
            console.log(new TextDecoder("utf-8").decode(bytes));
        },
    },
};

const { instance } = await WebAssembly.instantiateStreaming(fetch(`rc3dstress.wasm?t=${Date.now()}`), imports);
const canvas = document.querySelector("canvas");
const statsEl = document.getElementById("stats");

const params = new URLSearchParams(location.search);
const rampMode = params.get("ramp") === "1";
const nParam = parseInt(params.get("n") ?? "", 10);
const nMax = Math.max(1, Math.min(32, Number.isFinite(nParam) && nParam > 0 ? nParam : (rampMode ? 32 : 3)));
const scale = Math.max(0.25, Math.min(1, parseFloat(params.get("scale") ?? "1") || 1));
const closeup = params.get("view") === "close";
const rcParams = {
    w0: Math.max(8, Math.min(180, parseInt(params.get("w0") ?? "72", 10) || 72)),
    h0: Math.max(6, Math.min(120, parseInt(params.get("h0") ?? "48", 10) || 48)),
    az0: Math.max(4, Math.min(32, parseInt(params.get("az0") ?? "8", 10) || 8)),
    pol0: Math.max(2, Math.min(16, parseInt(params.get("pol0") ?? "8", 10) || 8)),
    levels: Math.max(1, Math.min(8, parseInt(params.get("levels") ?? "4", 10) || 4)),
    t0: Math.max(0.05, Math.min(8.0, parseFloat(params.get("t0") ?? "1.0") || 1.0)),
};
const state = {
    n: rampMode ? 1 : nMax,
    rcEnabled: params.get("rc") !== "0",
    viewMode: params.get("rview") === "indirect" ? 1 : params.get("rview") === "direct" ? 2 : 0,
};
const RAMP_HOLD_MS = Math.max(1000, Math.min(6000, parseInt(params.get("hold") ?? "2500", 10) || 2500));
const RAMP_SEQ = [1, 2, 3, 4, 6, 8, 12, 16, 24, 32];
const ramp = {
    active: rampMode,
    steps: rampMode ? RAMP_SEQ.filter((v) => v <= nMax) : [],
    index: 0,
    stepStart: 0,
    lastNow: 0,
    frames: 0,
    worstMs: 0,
    gpuSamples: [],
    log: [],
    halted: false,
    done: false,
    haltAt: 0,
};
if (rampMode && ramp.steps.length === 0) ramp.steps = [1];
if (rampMode) state.n = ramp.steps[0];

instance.exports._set_closeup(closeup ? 1 : 0);
instance.exports._set_scale(scale);
instance.exports._set_rc(rcParams.w0, rcParams.h0, rcParams.az0, rcParams.pol0, rcParams.levels, rcParams.t0);
// Build once before device setup so tile_bytes()/camera dimensions are valid
// when buffers are created (same order as the current stress page).
instance.exports._init(state.n);

function fitCanvas() {
    const s = Math.min(innerWidth / canvas.width, innerHeight / canvas.height);
    canvas.style.width = Math.round(canvas.width * s) + "px";
    canvas.style.height = Math.round(canvas.height * s) + "px";
}
window.addEventListener("resize", fitCanvas);
fitCanvas();

let device, context, canvasFormat, contextFormat;
let appModule, rcModule, compModule;
let appBindGroupLayout, appBindGroup, rcBindGroupLayout, rcBindGroup, compBindGroupLayout, compBindGroup;
let staticBakePipeline, dynamicBakePipeline, primaryPipeline, halfPrepPipeline, shadowPipeline, lightPipeline, compPipeline;
let rcPipelines = {};
let uniformBuffer, programBuffer, materialsBuffer, volumeBuffer, tileBuffer, gbufBuffer, hitCountBuffer, halfHitBuffer, shadowBuffer;
let rcBuf, rcGlobalsBuffer, rcMetaBuffer, compGlobalsBuffer, sceneTex;
let resW = 720, resH = 480, shadowW = 360, shadowH = 240, lightCount = 4;
let totalTexels = 0, totalProbes = 0, rcMeta = [];
let shaderLog = "";

let querySet = null, tsResolveBuf = null;
const tsRing = [];
let hasTimestamps = false;
let tsNext = 0;
let tsRecs = [];
let gpuMs = null;

let statsStart = 0, statsFrames = 0;
let resLabel = "";
let cameraControls = null;
let lastFrameNow = 0;

const rcGlobalsBytes = new ArrayBuffer(256 * 8);
const rcGlobalsU32 = new Uint32Array(rcGlobalsBytes);
const compGlobalsBytes = new ArrayBuffer(16);
const compGlobalsU32 = new Uint32Array(compGlobalsBytes);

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
    contextFormat = canvasFormat;
    context.configure({ device, format: contextFormat });

    device.pushErrorScope("validation");

    const decoder = new TextDecoder("utf-8");
    appModule = device.createShaderModule({
        label: "Stress App Shader",
        code: decoder.decode(new Uint8Array(instance.exports.memory.buffer, instance.exports.app_shader_ptr(), instance.exports.app_shader_len())),
    });
    for (const m of (await appModule.getCompilationInfo()).messages) {
        shaderLog += `APP WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}\n`;
    }
    rcModule = device.createShaderModule({
        label: "RC3D Stress Shader",
        code: decoder.decode(new Uint8Array(instance.exports.memory.buffer, instance.exports.rc_shader_ptr(), instance.exports.rc_shader_len())),
    });
    for (const m of (await rcModule.getCompilationInfo()).messages) {
        shaderLog += `RC WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}\n`;
    }
    compModule = device.createShaderModule({
        label: "RC3D Composite Shader",
        code: decoder.decode(new Uint8Array(instance.exports.memory.buffer, instance.exports.comp_shader_ptr(), instance.exports.comp_shader_len())),
    });
    for (const m of (await compModule.getCompilationInfo()).messages) {
        shaderLog += `COMP WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}\n`;
    }

    const S = GPUBufferUsage;
    appBindGroupLayout = device.createBindGroupLayout({
        entries: [
            { binding: 0, visibility: GPUShaderStage.FRAGMENT | GPUShaderStage.COMPUTE, buffer: { type: "uniform" } },
            { binding: 1, visibility: GPUShaderStage.FRAGMENT | GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 2, visibility: GPUShaderStage.FRAGMENT | GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 3, visibility: GPUShaderStage.FRAGMENT | GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
            { binding: 4, visibility: GPUShaderStage.FRAGMENT | GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 5, visibility: GPUShaderStage.FRAGMENT | GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
            { binding: 6, visibility: GPUShaderStage.FRAGMENT | GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
            { binding: 7, visibility: GPUShaderStage.FRAGMENT | GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
            { binding: 8, visibility: GPUShaderStage.FRAGMENT | GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
        ],
    });
    const appPipelineLayout = device.createPipelineLayout({ bindGroupLayouts: [appBindGroupLayout] });

    rcBindGroupLayout = device.createBindGroupLayout({
        entries: [
            { binding: 0, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform" } },
            { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 2, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 3, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 4, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 5, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 6, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 7, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
            { binding: 8, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform", hasDynamicOffset: true, minBindingSize: 32 } },
            { binding: 9, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform", minBindingSize: 512 } },
        ],
    });
    const rcPipelineLayout = device.createPipelineLayout({ bindGroupLayouts: [rcBindGroupLayout] });

    compBindGroupLayout = device.createBindGroupLayout({
        entries: [
            { binding: 0, visibility: GPUShaderStage.FRAGMENT, texture: { sampleType: "float", viewDimension: "2d" } },
            { binding: 1, visibility: GPUShaderStage.FRAGMENT, buffer: { type: "read-only-storage" } },
            { binding: 2, visibility: GPUShaderStage.FRAGMENT, buffer: { type: "uniform", minBindingSize: 16 } },
        ],
    });
    const compPipelineLayout = device.createPipelineLayout({ bindGroupLayouts: [compBindGroupLayout] });

    const cp = (layout, module, entryPoint) => device.createComputePipeline({ layout, compute: { module, entryPoint } });
    staticBakePipeline = cp(appPipelineLayout, appModule, "bakeStaticMain");
    dynamicBakePipeline = cp(appPipelineLayout, appModule, "bakeDynamicMain");
    primaryPipeline = cp(appPipelineLayout, appModule, "primaryMain");
    halfPrepPipeline = cp(appPipelineLayout, appModule, "halfPrepMain");
    shadowPipeline = cp(appPipelineLayout, appModule, "shadowFlatMain");
    for (const name of ["probePrepMain", "fillMain", "mergeMain", "probeIrrMain", "resolveMain"]) {
        rcPipelines[name] = cp(rcPipelineLayout, rcModule, name);
    }

    lightPipeline = device.createRenderPipeline({
        layout: appPipelineLayout,
        vertex: { module: appModule, entryPoint: "vertexMain" },
        fragment: { module: appModule, entryPoint: "lightMain", targets: [{ format: "rgba16float" }] },
        primitive: { topology: "triangle-list" },
    });
    compPipeline = device.createRenderPipeline({
        layout: compPipelineLayout,
        vertex: { module: compModule, entryPoint: "vertexMain" },
        fragment: { module: compModule, entryPoint: "compMain", targets: [{ format: canvasFormat }] },
        primitive: { topology: "triangle-list" },
    });

    const err = await device.popErrorScope();
    if (err) console.error("WebGPU validation error:", err);

    // Initial camera-dependent dimensions come from the wasm camera struct
    // after _init(n) has encoded the first scene.
    const camBytes0 = new Uint8Array(instance.exports.memory.buffer, instance.exports.camera_ptr(), instance.exports.camera_len());
    const camView0 = new DataView(camBytes0.buffer, camBytes0.byteOffset, camBytes0.byteLength);
    resW = Math.max(1, Math.round(camView0.getFloat32(0, true)));
    resH = Math.max(1, Math.round(camView0.getFloat32(4, true)));
    shadowW = Math.max(1, camView0.getUint32(96, true));
    shadowH = Math.max(1, camView0.getUint32(100, true));

    uniformBuffer = device.createBuffer({ size: instance.exports.camera_len(), usage: S.UNIFORM | S.COPY_DST });
    materialsBuffer = device.createBuffer({ size: Math.max(instance.exports.materials_bytes(), 16), usage: S.STORAGE | S.COPY_DST });
    device.queue.writeBuffer(materialsBuffer, 0, new Uint8Array(instance.exports.memory.buffer, instance.exports.materials_ptr(), instance.exports.materials_bytes()));
    volumeBuffer = device.createBuffer({ size: 8192 * 1458 * 4, usage: S.STORAGE | S.COPY_DST });
    tileBuffer = device.createBuffer({ size: Math.max(instance.exports.tile_bytes(), 16), usage: S.STORAGE | S.COPY_DST });
    gbufBuffer = device.createBuffer({ size: Math.max(resW * resH * 6 * 2 * 16 + shadowW * shadowH * 6 * 16, 16), usage: S.STORAGE | S.COPY_DST });
    hitCountBuffer = device.createBuffer({ size: Math.max(resW * resH * 4, 4), usage: S.STORAGE | S.COPY_DST });
    halfHitBuffer = device.createBuffer({ size: Math.max(shadowW * shadowH * 6 * 16, 16), usage: S.STORAGE | S.COPY_DST });
    shadowBuffer = device.createBuffer({ size: Math.max(shadowW * shadowH * 6 * 4 * 16, 16), usage: S.STORAGE | S.COPY_DST });

    rcGlobalsBuffer = device.createBuffer({ size: 256 * 8, usage: S.UNIFORM | S.COPY_DST });
    rcMetaBuffer = device.createBuffer({ size: Math.max(instance.exports.rc_meta_bytes(), 16), usage: S.UNIFORM | S.COPY_DST });
    compGlobalsBuffer = device.createBuffer({ size: 16, usage: S.UNIFORM | S.COPY_DST });
    sceneTex = device.createTexture({
        size: [resW, resH],
        format: "rgba16float",
        usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.TEXTURE_BINDING,
    });

    if (hasTimestamps) {
        querySet = device.createQuerySet({ type: "timestamp", count: 32 });
        tsResolveBuf = device.createBuffer({ size: 32 * 8, usage: S.QUERY_RESOLVE | S.COPY_SRC });
        for (let i = 0; i < 3; i++) {
            tsRing.push({ buf: device.createBuffer({ size: 32 * 8, usage: S.COPY_DST | S.MAP_READ }), busy: false });
        }
    }

    // First scene init now that device resources exist.
    initScene(state.n);
    cameraControls = createCameraControls(instance, canvas);
    canvas.width = resW;
    canvas.height = resH;
    resLabel = `${resW}x${resH}`;
    fitCanvas();

    window.addEventListener("keydown", (e) => {
        if (e.code === "KeyG") {
            state.rcEnabled = !state.rcEnabled;
        } else if (e.code === "KeyV") {
            state.viewMode = (state.viewMode + 1) % 3;
        }
    });

    window.__rcs = {
        state,
        ramp,
        rcParams,
        info: () => ({
            n: state.n,
            rcEnabled: state.rcEnabled,
            viewMode: state.viewMode,
            rcParams,
            totalTexels,
            totalProbes,
            rcMeta,
            gpuMs,
            shaderLog,
            ramp: { active: ramp.active, halted: ramp.halted, done: ramp.done, log: ramp.log, index: ramp.index, steps: ramp.steps },
            resW,
            resH,
            scale,
            closeup,
        }),
        setN: (n) => { if (!ramp.active) initScene(Math.max(1, Math.min(32, n | 0))); },
        setView: (v) => { state.viewMode = ((v % 3) + 3) % 3; },
        setRc: (on) => { state.rcEnabled = !!on; },
    };
}

// Entry point for the RC3D stress page.

function initScene(n) {
    state.n = n;
    instance.exports._init(n);
    const programBytes = instance.exports.program_bytes();
    if (!programBuffer || programBuffer.size !== programBytes) {
        if (programBuffer) programBuffer.destroy();
        programBuffer = device.createBuffer({
            size: Math.max(programBytes, 4),
            usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
        });
        rebuildBindGroups();
    }
    // RC layout totals and meta (depends only on resolution/RC params, but read after init).
    totalTexels = instance.exports.rc_total_texels_get();
    totalProbes = instance.exports.rc_total_probes_get();
    const metaBytes = new Uint8Array(instance.exports.memory.buffer, instance.exports.rc_meta_ptr(), instance.exports.rc_meta_bytes());
    const mv = new DataView(metaBytes.buffer, metaBytes.byteOffset, metaBytes.byteLength);
    rcMeta = [];
    for (let i = 0; i < rcParams.levels; i++) {
        const o = i * 64;
        rcMeta.push({
            offset: mv.getUint32(o, true),
            probeOffset: mv.getUint32(o + 4, true),
            w: mv.getUint32(o + 8, true),
            h: mv.getUint32(o + 12, true),
            az: mv.getUint32(o + 16, true),
            pol: mv.getUint32(o + 20, true),
            dirs: mv.getUint32(o + 24, true),
            doubleAz: mv.getUint32(o + 28, true),
        });
    }
    device.queue.writeBuffer(rcMetaBuffer, 0, metaBytes);
    const probeDataOff = totalTexels;
    const probeIrrOff = probeDataOff + totalProbes * 2;
    const outOff = probeIrrOff + totalProbes;
    const totalVec4 = outOff + resW * resH;
    const needed = totalVec4 * 16;
    if (!rcBuf || rcBuf.size !== needed) {
        if (rcBuf) rcBuf.destroy();
        rcBuf = device.createBuffer({ size: needed, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC });
        rebuildBindGroups();
    }
    // Comp globals get outOff each frame; bind group references rcBuf.
    if (compBindGroup) compBindGroup = null;
    compBindGroup = device.createBindGroup({
        layout: compBindGroupLayout,
        entries: [
            { binding: 0, resource: sceneTex.createView() },
            { binding: 1, resource: { buffer: rcBuf } },
            { binding: 2, resource: { buffer: compGlobalsBuffer } },
        ],
    });
    // Reset ramp step timing when scene changes.
    ramp.stepStart = 0;
    ramp.lastNow = 0;
    ramp.frames = 0;
    ramp.worstMs = 0;
    ramp.gpuSamples = [];
}

function rebuildBindGroups() {
    appBindGroup = device.createBindGroup({
        layout: appBindGroupLayout,
        entries: [
            { binding: 0, resource: { buffer: uniformBuffer } },
            { binding: 1, resource: { buffer: programBuffer } },
            { binding: 2, resource: { buffer: materialsBuffer } },
            { binding: 3, resource: { buffer: volumeBuffer } },
            { binding: 4, resource: { buffer: tileBuffer } },
            { binding: 5, resource: { buffer: gbufBuffer } },
            { binding: 6, resource: { buffer: hitCountBuffer } },
            { binding: 7, resource: { buffer: halfHitBuffer } },
            { binding: 8, resource: { buffer: shadowBuffer } },
        ],
    });
    if (rcBuf) {
        rcBindGroup = device.createBindGroup({
            layout: rcBindGroupLayout,
            entries: [
                { binding: 0, resource: { buffer: uniformBuffer } },
                { binding: 1, resource: { buffer: programBuffer } },
                { binding: 2, resource: { buffer: materialsBuffer } },
                { binding: 3, resource: { buffer: volumeBuffer } },
                { binding: 4, resource: { buffer: tileBuffer } },
                { binding: 5, resource: { buffer: gbufBuffer } },
                { binding: 6, resource: { buffer: hitCountBuffer } },
                { binding: 7, resource: { buffer: rcBuf } },
                { binding: 8, resource: { buffer: rcGlobalsBuffer, offset: 0, size: 32 } },
                { binding: 9, resource: { buffer: rcMetaBuffer, offset: 0, size: Math.max(instance.exports.rc_meta_bytes(), 16) } },
            ],
        });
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
    const dt = now - lastFrameNow;
    lastFrameNow = now;
    if (ramp.active && !ramp.halted && !ramp.done && ramp.stepStart !== 0) {
        if (dt > 0 && dt < 2000) ramp.worstMs = Math.max(ramp.worstMs, dt);
    }

    cameraControls.update(now);
    instance.exports._update(now * 0.001);

    const programSize = instance.exports.program_bytes();
    if (programSize > 0 && programSize <= programBuffer.size) {
        device.queue.writeBuffer(programBuffer, 0, new Uint8Array(instance.exports.memory.buffer, instance.exports.program_ptr(), programSize));
    }
    const tileSize = instance.exports.tile_bytes();
    if (tileSize > 0 && tileSize <= tileBuffer.size) {
        device.queue.writeBuffer(tileBuffer, 0, new Uint8Array(instance.exports.memory.buffer, instance.exports.tile_ptr(), tileSize));
    }
    const camBytes = new Uint8Array(instance.exports.memory.buffer, instance.exports.camera_ptr(), instance.exports.camera_len());
    const cameraData = camBytes.slice();
    device.queue.writeBuffer(uniformBuffer, 0, cameraData);
    const camNow = new DataView(cameraData.buffer);
    const staticCount = camNow.getUint32(124, true);
    const dynamicCount = camNow.getUint32(108, true);
    const lightCountNow = Math.max(1, camNow.getUint32(104, true));
    const volDim = [camNow.getUint32(80, true), camNow.getUint32(84, true), camNow.getUint32(88, true)];

    // RC globals: slot 0 + merge slots.
    rcGlobalsU32.fill(0);
    rcGlobalsU32[0] = totalTexels;
    rcGlobalsU32[1] = totalProbes;
    rcGlobalsU32[2] = totalTexels;
    rcGlobalsU32[3] = totalTexels + totalProbes * 2;
    rcGlobalsU32[4] = totalTexels + totalProbes * 3;
    rcGlobalsU32[5] = rcParams.levels;
    for (let s = 1; s < rcParams.levels; s++) {
        rcGlobalsU32.copyWithin(s * 64, 0, 8);
        rcGlobalsU32[s * 64 + 6] = s - 1;
    }
    device.queue.writeBuffer(rcGlobalsBuffer, 0, rcGlobalsBytes);
    const outOff = totalTexels + totalProbes * 3;
    const effView = state.rcEnabled ? state.viewMode : 2;
    compGlobalsU32[0] = outOff;
    compGlobalsU32[1] = effView;
    compGlobalsU32[2] = 0;
    compGlobalsU32[3] = 0;
    device.queue.writeBuffer(compGlobalsBuffer, 0, compGlobalsBytes);

    const encoder = device.createCommandEncoder();
    tsNext = 0;
    tsRecs = [];
    const dispatch = (label, pipeline, groupsX, groupsY, groupsZ, dynOffset, group) => {
        const pass = encoder.beginComputePass(passOpts(label));
        pass.setPipeline(pipeline);
        pass.setBindGroup(0, group, dynOffset !== undefined ? [dynOffset] : []);
        pass.dispatchWorkgroups(groupsX, groupsY ?? 1, groupsZ ?? 1);
        pass.end();
    };

    const needStaticBake = instance.exports._take_static_dirty() !== 0;
    if (needStaticBake && staticCount > 0) {
        dispatch("bakeStatic", staticBakePipeline, staticCount, 1, 1, undefined, appBindGroup);
    }
    if (dynamicCount > 0) {
        dispatch("bakeDynamic", dynamicBakePipeline, dynamicCount, 1, 1, undefined, appBindGroup);
    }
    dispatch("primary", primaryPipeline, Math.ceil(resW / 8), Math.ceil(resH / 8), 1, undefined, appBindGroup);
    if (state.rcEnabled) {
        dispatch("probePrep", rcPipelines.probePrepMain, Math.ceil(totalProbes / 64), 1, 1, 0, rcBindGroup);
        dispatch("fill", rcPipelines.fillMain, Math.ceil(totalTexels / 64), 1, 1, 0, rcBindGroup);
        for (let s = rcParams.levels - 1; s >= 1; s--) {
            const m = rcMeta[s - 1];
            dispatch("merge", rcPipelines.mergeMain, Math.ceil((m.w * m.h * m.dirs) / 64), 1, 1, s * 256, rcBindGroup);
        }
        const m0 = rcMeta[0];
        dispatch("irr", rcPipelines.probeIrrMain, Math.ceil((m0.w * m0.h) / 64), 1, 1, 0, rcBindGroup);
        dispatch("resolve", rcPipelines.resolveMain, Math.ceil(resW / 8), Math.ceil(resH / 8), 1, 0, rcBindGroup);
    }
    dispatch("halfPrep", halfPrepPipeline, Math.ceil(shadowW / 8), Math.ceil(shadowH / 8), 1, undefined, appBindGroup);
    dispatch("shadow", shadowPipeline, Math.ceil(shadowW / 8), Math.ceil(shadowH / 8), 6, undefined, appBindGroup);

    {
        const desc = { label: "sceneRender", ...passOpts("sceneRender") };
        const pass = encoder.beginRenderPass({
            ...desc,
            colorAttachments: [{
                view: sceneTex.createView(),
                loadOp: "clear",
                clearValue: { r: 0, g: 0, b: 0, a: 1 },
                storeOp: "store",
            }],
        });
        pass.setPipeline(lightPipeline);
        pass.setBindGroup(0, appBindGroup);
        pass.draw(3);
        pass.end();
    }
    {
        const desc = { label: "composite", ...passOpts("composite") };
        const pass = encoder.beginRenderPass({
            ...desc,
            colorAttachments: [{
                view: context.getCurrentTexture().createView(),
                loadOp: "clear",
                clearValue: { r: 0, g: 0, b: 0, a: 1 },
                storeOp: "store",
            }],
        });
        pass.setPipeline(compPipeline);
        pass.setBindGroup(0, compBindGroup);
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
            const acc = { bake: 0, primary: 0, shadow: 0, rc: 0, scene: 0, comp: 0 };
            for (const [name, i0, i1] of recs) {
                const ms = Number(t[i1] - t[i0]) / 1e6;
                if (name === "bakeStatic" || name === "bakeDynamic") acc.bake += ms;
                else if (name === "primary") acc.primary += ms;
                else if (name === "halfPrep" || name === "shadow") acc.shadow += ms;
                else if (name === "probePrep" || name === "fill" || name === "merge" || name === "irr" || name === "resolve") acc.rc += ms;
                else if (name === "sceneRender") acc.scene += ms;
                else if (name === "composite") acc.comp += ms;
            }
            acc.total = acc.bake + acc.primary + acc.shadow + acc.rc + acc.scene + acc.comp;
            gpuMs = acc;
            if (ramp.active && !ramp.halted && !ramp.done) {
                ramp.gpuSamples.push(acc.total);
                if (ramp.gpuSamples.length > 64) ramp.gpuSamples.shift();
            }
            slot.buf.unmap();
            slot.busy = false;
        }).catch(() => { slot.busy = false; });
    }

    // Ramp-up controller: step grid size gradually; halt on slow frames.
    if (ramp.active && !ramp.halted && !ramp.done) {
        if (ramp.stepStart === 0) {
            ramp.stepStart = now;
            ramp.lastNow = now;
            ramp.gpuSamples = [];
        }
        ramp.frames++;
        if (now - ramp.stepStart >= RAMP_HOLD_MS) {
            const elapsed = now - ramp.stepStart;
            const avgFps = ramp.frames * 1000 / elapsed;
            const gs = ramp.gpuSamples.slice().sort((a, b) => a - b);
            const gpuMed = gs.length ? gs[Math.floor(gs.length / 2)] : null;
            const entry = { n: state.n, avgFps: +avgFps.toFixed(1), worstMs: +ramp.worstMs.toFixed(1), gpuMs: gpuMed !== null ? +gpuMed.toFixed(2) : null, instructions: instance.exports.program_bytes() / 80, bricks: `${staticCount}+${dynamicCount}` };
            ramp.log.push(entry);
            console.log("RC3D stress ramp", JSON.stringify(entry));
            const slow = avgFps < 16 || ramp.worstMs > 250 || (gpuMed !== null && gpuMed > 45);
            if (slow) {
                ramp.halted = true;
                ramp.haltAt = state.n;
                ramp.active = false;
                console.warn("RC3D stress ramp halted at n =", state.n, entry);
                // Back off to the last safe grid size.
                if (ramp.log.length >= 2) {
                    const safeN = ramp.log[ramp.log.length - 2].n;
                    initScene(safeN);
                }
            } else {
                ramp.index++;
                if (ramp.index < ramp.steps.length) {
                    initScene(ramp.steps[ramp.index]);
                } else {
                    ramp.done = true;
                    ramp.active = false;
                    console.log("RC3D stress ramp complete", JSON.stringify(ramp.log));
                }
            }
            ramp.stepStart = 0;
            ramp.lastNow = now;
        }
    }

    statsFrames++;
    if (statsStart === 0) statsStart = now;
    if (now - statsStart >= 500) {
        const fps = (statsFrames * 1000 / (now - statsStart)).toFixed(1);
        const instrCount = instance.exports.program_bytes() / 80;
        const viewName = ["final", "indirect", "direct"][effView];
        let txt = `${shaderLog}${fps} fps  ${resLabel} scale ${scale}  grid ${state.n}x${state.n}${closeup ? " closeup" : ""}  ${instrCount} instr  ${staticCount}+${dynamicCount} bricks  volume ${volDim.join("x")}\n`;
        txt += `RC ${state.rcEnabled ? "on" : "off"}  view=${viewName}  ${rcParams.levels} cascades  ${totalTexels} texels  ${totalProbes} probes  t0=${rcParams.t0}\n`;
        if (gpuMs) {
            txt += `GPU ${gpuMs.total.toFixed(2)} ms: bake ${gpuMs.bake.toFixed(2)}, primary ${gpuMs.primary.toFixed(2)}, rc ${gpuMs.rc.toFixed(2)}, shadow ${gpuMs.shadow.toFixed(2)}, scene ${gpuMs.scene.toFixed(2)}, comp ${gpuMs.comp.toFixed(2)}\n`;
        }
        if (ramp.active || ramp.log.length > 0) {
            const last = ramp.log[ramp.log.length - 1];
            const stepInfo = ramp.done ? `done (n=${state.n})` : ramp.halted ? `HALTED at n=${ramp.haltAt} (back at n=${state.n})` : `n=${state.n} step ${ramp.index + 1}/${ramp.steps.length}`;
            txt += `ramp ${stepInfo}`;
            if (last) txt += `  last: n=${last.n} ${last.avgFps} fps${last.gpuMs !== null ? " gpu " + last.gpuMs + " ms" : ""}`;
            txt += "\n";
        }
        statsEl.textContent = txt;
        statsStart = now;
        statsFrames = 0;
    }
    requestAnimationFrame(frame);
}
