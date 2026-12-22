const { createCameraControls } = await import("./camera_controls.js?t=" + Date.now());
const imports = {
    env: {
        __js_print(ptr, len) {
            const bytes = new Uint8Array(instance.exports.memory.buffer, ptr, len);
            console.log(new TextDecoder("utf-8").decode(bytes));
        },
    },
};

const { instance } = await WebAssembly.instantiateStreaming(fetch(`shadowlab.wasm?t=${Date.now()}`), imports);
const canvas = document.querySelector("canvas");
const statsEl = document.getElementById("stats");

const params = new URLSearchParams(location.search);
const sceneParam = params.get("scene") === "stack" ? 1 : (params.get("scene") === "grid" ? 2 : 0);
const sceneName = ["contact", "stack", "grid"][sceneParam];
const nParam = parseInt(params.get("n") ?? "3", 10);
const gridN = Math.max(1, Math.min(32, Number.isFinite(nParam) && nParam > 0 ? nParam : 3));
const scale = Math.max(0.25, Math.min(1, parseFloat(params.get("scale") ?? "1") || 1));
const viewParam = params.get("view") ?? "final";
const closeup = viewParam === "close" || params.get("close") === "1";
const VIEW_NAMES = ["final", "ref", "diff", "split"];
let initialView = Math.max(0, VIEW_NAMES.indexOf(viewParam));
if (viewParam === "close") initialView = 0;

const VARIANTS = [
    { name: "baseline", flags: 0 },
    { name: "iq", flags: 1 },
    { name: "beer", flags: 2 },
    { name: "iq+beer", flags: 3 },
    { name: "source", flags: 4 },
    { name: "source+iq", flags: 5 },
    { name: "source+beer", flags: 6 },
    { name: "source+iq+beer", flags: 7 },
];
const variantParam = (params.get("variant") ?? "baseline").toLowerCase().replace(/ /g, "+");
let initialVariant = VARIANTS.findIndex((v) => v.name === variantParam);
if (initialVariant < 0) {
    const vi = parseInt(variantParam, 10);
    if (Number.isFinite(vi)) initialVariant = ((vi % VARIANTS.length) + VARIANTS.length) % VARIANTS.length;
}
if (initialVariant < 0) initialVariant = 0;

const sourceNames = ["angle", "r0", "r1", "r2"];
const sourceOverrides = sourceNames.map((k) => {
    const raw = params.get(k);
    if (raw === null) return null;
    const v = parseFloat(raw);
    return Number.isFinite(v) && v >= 0 ? v : null;
});

const initialRefMode = params.get("ref") === "1";
const initialPaused = params.get("paused") === "1" || initialRefMode || initialView !== 0;
const state = {
    sceneMode: sceneParam,
    sceneName,
    n: gridN,
    viewMode: initialView,
    variantIndex: initialVariant,
    paused: initialPaused,
    simTime: parseFloat(params.get("time") ?? "0") || 0,
    refMode: initialRefMode,
    refAvailable: true,
};

const MAX_REF_SAMPLES = 128;
const REF_SPP = 2;
const DIFF_GAIN = 4.0;
let refSamples = 0;
let lastRefSig = null;
let lastCompare = null;

instance.exports._set_closeup(closeup ? 1 : 0);
instance.exports._set_scene(sceneParam);
instance.exports._set_scale(scale);
// Build once before device setup so program/tile/camera dimensions are valid
// when buffers are created.
instance.exports._init(state.n);
applySourceOverrides();

function applySourceOverrides() {
    const a = sourceOverrides.map((v) => (v === null ? -1 : v));
    instance.exports._set_sources(a[0], a[1], a[2], a[3]);
}

function refAvailableFor() {
    return !(state.sceneMode === 2 && state.n > 4);
}

function enforceRefAvailability() {
    state.refAvailable = refAvailableFor();
    if (!state.refAvailable) {
        state.refMode = false;
        if (state.viewMode !== 0) state.viewMode = 0;
    }
}
enforceRefAvailability();

function fitCanvas() {
    const s = Math.min(innerWidth / canvas.width, innerHeight / canvas.height);
    canvas.style.width = Math.round(canvas.width * s) + "px";
    canvas.style.height = Math.round(canvas.height * s) + "px";
}
window.addEventListener("resize", fitCanvas);
fitCanvas();

let device, context, canvasFormat;
let compBindGroupLayout, compBindGroup;
let appBindGroupLayout, appBindGroup;
let labBindGroupLayout, labBindGroup;
let staticBakePipeline, dynamicBakePipeline, primaryPipeline, halfPrepPipeline, compPipeline, refPipeline;
let labPipelines = [];
let uniformBuffer, programBuffer, materialsBuffer, volumeBuffer, tileBuffer, gbufBuffer, hitCountBuffer, halfHitBuffer, labBuf;
let lightInfoBuffer, refGlobalsBuffer, compGlobalsBuffer, sceneTex;
let resW = 720, resH = 480, shadowW = 360, shadowH = 240, lightCountMax = 4;
let shadowVec4 = 0, liveOff = 0, refOff = 0;
let shaderLog = "";
let cameraControls = null;
let statsStart = 0, statsFrames = 0, resLabel = "";
let lastFrameNow = 0;

let querySet = null, tsResolveBuf = null;
const tsRing = [];
let hasTimestamps = false;
let tsNext = 0;
let tsRecs = [];
let gpuMs = null;

const refGlobalsBytes = new ArrayBuffer(16);
const refGlobalsU32 = new Uint32Array(refGlobalsBytes);
const compGlobalsBytes = new ArrayBuffer(32);
const compGlobalsU32 = new Uint32Array(compGlobalsBytes);
const compGlobalsF32 = new Float32Array(compGlobalsBytes);
const decoder = new TextDecoder("utf-8");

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

    const appModule = device.createShaderModule({
        label: "Shadow Lab App Shader (bake/primary/halfPrep)",
        code: decoder.decode(new Uint8Array(instance.exports.memory.buffer, instance.exports.app_shader_ptr(), instance.exports.app_shader_len())),
    });
    for (const m of (await appModule.getCompilationInfo()).messages) {
        shaderLog += `APP WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}\n`;
    }
    const compModule = device.createShaderModule({
        label: "Shadow Lab Composite Shader",
        code: decoder.decode(new Uint8Array(instance.exports.memory.buffer, instance.exports.comp_shader_ptr(), instance.exports.comp_shader_len())),
    });
    for (const m of (await compModule.getCompilationInfo()).messages) {
        shaderLog += `COMP WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}\n`;
    }
    const labSource = decoder.decode(new Uint8Array(instance.exports.memory.buffer, instance.exports.lab_shader_ptr(), instance.exports.lab_shader_len()));
    const labModules = [];
    for (const v of VARIANTS) {
        const code = labSource.replace("const LAB_FLAGS: u32 = 0u; // @FLAGS@", `const LAB_FLAGS: u32 = ${v.flags}u; // @FLAGS@`);
        const mod = device.createShaderModule({ label: `Shadow Lab Shader (${v.name})`, code });
        for (const m of (await mod.getCompilationInfo()).messages) {
            shaderLog += `LAB[${v.name}] WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}\n`;
        }
        labModules.push(mod);
    }

    {
        const e = await device.popErrorScope();
        if (e) { shaderLog += `VALIDATION modules: ${e.message}\n`; console.error("Shadow lab validation (modules):", e.message); }
    }
    device.pushErrorScope("validation");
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

    const ro = { visibility: GPUShaderStage.FRAGMENT | GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } };
    const rw = { visibility: GPUShaderStage.FRAGMENT | GPUShaderStage.COMPUTE, buffer: { type: "storage" } };
    const uni = { visibility: GPUShaderStage.FRAGMENT | GPUShaderStage.COMPUTE, buffer: { type: "uniform" } };
    labBindGroupLayout = device.createBindGroupLayout({
        entries: [
            { binding: 0, ...uni },
            { binding: 1, ...ro },
            { binding: 2, ...ro },
            { binding: 3, ...ro },
            { binding: 4, ...ro },
            { binding: 5, ...ro },
            { binding: 6, ...ro },
            { binding: 7, ...ro },
            { binding: 8, ...rw },
            { binding: 9, ...uni },
            { binding: 10, ...uni },
        ],
    });
    const labPipelineLayout = device.createPipelineLayout({ bindGroupLayouts: [labBindGroupLayout] });

    compBindGroupLayout = device.createBindGroupLayout({
        entries: [
            { binding: 0, visibility: GPUShaderStage.FRAGMENT, texture: { sampleType: "float", viewDimension: "2d" } },
            { binding: 1, visibility: GPUShaderStage.FRAGMENT, buffer: { type: "read-only-storage" } },
            { binding: 2, visibility: GPUShaderStage.FRAGMENT, buffer: { type: "uniform", minBindingSize: 32 } },
        ],
    });
    const compPipelineLayout = device.createPipelineLayout({ bindGroupLayouts: [compBindGroupLayout] });

    const cp = (layout, module, entryPoint) => device.createComputePipeline({ layout, compute: { module, entryPoint } });
    staticBakePipeline = cp(appPipelineLayout, appModule, "bakeStaticMain");
    dynamicBakePipeline = cp(appPipelineLayout, appModule, "bakeDynamicMain");
    primaryPipeline = cp(appPipelineLayout, appModule, "primaryMain");
    halfPrepPipeline = cp(appPipelineLayout, appModule, "halfPrepMain");
    for (let i = 0; i < VARIANTS.length; i++) {
        labPipelines.push({
            shadow: cp(labPipelineLayout, labModules[i], "shadowFlatMain"),
            light: device.createRenderPipeline({
                layout: labPipelineLayout,
                vertex: { module: labModules[i], entryPoint: "vertexMain" },
                fragment: { module: labModules[i], entryPoint: "lightMain", targets: [{ format: "rgba16float" }] },
                primitive: { topology: "triangle-list" },
            }),
        });
    }
    refPipeline = cp(labPipelineLayout, labModules[0], "refMain");
    compPipeline = device.createRenderPipeline({
        layout: compPipelineLayout,
        vertex: { module: compModule, entryPoint: "vertexMain" },
        fragment: { module: compModule, entryPoint: "compMain", targets: [{ format: canvasFormat }] },
        primitive: { topology: "triangle-list" },
    });

    {
        const e = await device.popErrorScope();
        if (e) { shaderLog += `VALIDATION layouts/pipelines: ${e.message}\n`; console.error("Shadow lab validation (layouts/pipelines):", e.message); }
    }
    device.pushErrorScope("validation");
    const S = GPUBufferUsage;
    const camBytes0 = new Uint8Array(instance.exports.memory.buffer, instance.exports.camera_ptr(), instance.exports.camera_len());
    const camView0 = new DataView(camBytes0.buffer, camBytes0.byteOffset, camBytes0.byteLength);
    resW = Math.max(1, Math.round(camView0.getFloat32(0, true)));
    resH = Math.max(1, Math.round(camView0.getFloat32(4, true)));
    shadowW = Math.max(1, camView0.getUint32(96, true));
    shadowH = Math.max(1, camView0.getUint32(100, true));
    lightCountMax = Math.max(4, camView0.getUint32(104, true));

    uniformBuffer = device.createBuffer({ size: instance.exports.camera_len(), usage: S.UNIFORM | S.COPY_DST });
    programBuffer = device.createBuffer({ size: Math.max(instance.exports.program_bytes(), 4), usage: S.STORAGE | S.COPY_DST });
    materialsBuffer = device.createBuffer({ size: Math.max(instance.exports.materials_bytes(), 16), usage: S.STORAGE | S.COPY_DST });
    device.queue.writeBuffer(materialsBuffer, 0, new Uint8Array(instance.exports.memory.buffer, instance.exports.materials_ptr(), instance.exports.materials_bytes()));
    volumeBuffer = device.createBuffer({ size: 8192 * 1458 * 4, usage: S.STORAGE | S.COPY_DST });
    tileBuffer = device.createBuffer({ size: Math.max(instance.exports.tile_bytes(), 16), usage: S.STORAGE | S.COPY_DST });
    gbufBuffer = device.createBuffer({ size: Math.max(resW * resH * 6 * 2 * 16 + shadowW * shadowH * 6 * 16, 16), usage: S.STORAGE | S.COPY_DST });
    hitCountBuffer = device.createBuffer({ size: Math.max(resW * resH * 4, 4), usage: S.STORAGE | S.COPY_DST });
    halfHitBuffer = device.createBuffer({ size: Math.max(shadowW * shadowH * 6 * 16, 16), usage: S.STORAGE | S.COPY_DST });
    shadowVec4 = shadowW * shadowH * 6 * lightCountMax;
    liveOff = shadowVec4;
    refOff = liveOff + resW * resH;
    labBuf = device.createBuffer({ size: Math.max((shadowVec4 + resW * resH * 2) * 16, 16), usage: S.STORAGE | S.COPY_SRC | S.COPY_DST });
    lightInfoBuffer = device.createBuffer({ size: Math.max(instance.exports.light_info_bytes(), 128), usage: S.UNIFORM | S.COPY_DST });
    refGlobalsBuffer = device.createBuffer({ size: 16, usage: S.UNIFORM | S.COPY_DST });
    compGlobalsBuffer = device.createBuffer({ size: 32, usage: S.UNIFORM | S.COPY_DST });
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

    rebuildBindGroups();
    compBindGroup = device.createBindGroup({
        layout: compBindGroupLayout,
        entries: [
            { binding: 0, resource: sceneTex.createView() },
            { binding: 1, resource: { buffer: labBuf } },
            { binding: 2, resource: { buffer: compGlobalsBuffer } },
        ],
    });

    {
        const e = await device.popErrorScope();
        if (e) { shaderLog += `VALIDATION buffers/bind groups: ${e.message}\n`; console.error("Shadow lab validation (buffers/bind groups):", e.message); }
    }
    initScene(state.n);
    cameraControls = createCameraControls(instance, canvas);
    canvas.width = resW;
    canvas.height = resH;
    resLabel = `${resW}x${resH}`;
    fitCanvas();

    window.addEventListener("keydown", (e) => {
        if (e.ctrlKey || e.metaKey || e.altKey) return;
        if (e.code === "KeyV") {
            setVariant(state.variantIndex + 1);
        } else if (e.code === "KeyC") {
            setView(state.viewMode + 1);
        } else if (e.code === "Space") {
            setPause(!state.paused);
            e.preventDefault();
        } else if (e.code === "KeyB") {
            setRefMode(!state.refMode);
        } else if (e.code === "KeyM") {
            compare();
        }
    });

    window.__sl = {
        state,
        variants: VARIANTS,
        info: () => ({
            scene: state.sceneName,
            n: state.n,
            closeup,
            viewMode: state.viewMode,
            viewName: VIEW_NAMES[state.viewMode],
            variantIndex: state.variantIndex,
            variant: VARIANTS[state.variantIndex],
            paused: state.paused,
            simTime: state.simTime,
            refMode: state.refMode,
            refSamples,
            maxRefSamples: MAX_REF_SAMPLES,
            refAvailable: state.refAvailable,
            lastCompare,
            gpuMs,
            shaderLog,
            resW,
            resH,
            scale,
            sources: readSources(),
            camera: readCamera(),
        }),
        setVariant: (v) => setVariant(v),
        setView: (v) => setView(v),
        setPause: (p) => setPause(p),
        togglePause: () => setPause(!state.paused),
        setRefMode: (on) => setRefMode(on),
        setTime: (t) => { state.simTime = t; lastRefSig = null; lastCompare = null; },
        resetRef: () => { refSamples = 0; lastRefSig = null; lastCompare = null; },
        compare: () => compare(),
        setN: (n) => { if (state.sceneMode === 2) initScene(Math.max(1, Math.min(32, n | 0))); },
    };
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
            { binding: 8, resource: { buffer: labBuf } },
        ],
    });
    labBindGroup = device.createBindGroup({
        layout: labBindGroupLayout,
        entries: [
            { binding: 0, resource: { buffer: uniformBuffer } },
            { binding: 1, resource: { buffer: programBuffer } },
            { binding: 2, resource: { buffer: materialsBuffer } },
            { binding: 3, resource: { buffer: volumeBuffer } },
            { binding: 4, resource: { buffer: tileBuffer } },
            { binding: 5, resource: { buffer: gbufBuffer } },
            { binding: 6, resource: { buffer: hitCountBuffer } },
            { binding: 7, resource: { buffer: halfHitBuffer } },
            { binding: 8, resource: { buffer: labBuf } },
            { binding: 9, resource: { buffer: lightInfoBuffer } },
            { binding: 10, resource: { buffer: refGlobalsBuffer } },
        ],
    });
}

function readCamera() {
    const cv = new DataView(instance.exports.memory.buffer, instance.exports.camera_ptr(), instance.exports.camera_len());
    return {
        pos: [cv.getFloat32(16, true), cv.getFloat32(20, true), cv.getFloat32(24, true)],
        tar: [cv.getFloat32(32, true), cv.getFloat32(36, true), cv.getFloat32(40, true)],
        fov: cv.getFloat32(12, true),
    };
}

function readSources() {
    const lv = new DataView(instance.exports.memory.buffer, instance.exports.light_info_ptr(), instance.exports.light_info_bytes());
    return [0, 1, 2, 3].map((i) => lv.getFloat32(i * 16, true));
}

function writeLightInfo() {
    const bytes = new Uint8Array(instance.exports.memory.buffer, instance.exports.light_info_ptr(), instance.exports.light_info_bytes());
    device.queue.writeBuffer(lightInfoBuffer, 0, bytes);
}

function initScene(n) {
    state.n = n;
    instance.exports._init(n);
    applySourceOverrides();
    writeLightInfo();
    if (cameraControls) window.dispatchEvent(new KeyboardEvent("keydown", { key: "r" }));
    const programBytes = instance.exports.program_bytes();
    if (!programBuffer || programBuffer.size < Math.max(programBytes, 4)) {
        if (programBuffer) programBuffer.destroy();
        programBuffer = device.createBuffer({
            size: Math.max(programBytes, 4),
            usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
        });
        rebuildBindGroups();
    }
    enforceRefAvailability();
    refSamples = 0;
    lastRefSig = null;
    lastCompare = null;
}

function setVariant(v) {
    let idx = typeof v === "string" ? VARIANTS.findIndex((x) => x.name === v.toLowerCase()) : (v | 0);
    if (!Number.isFinite(idx) || idx < 0) idx = ((v | 0) % VARIANTS.length + VARIANTS.length) % VARIANTS.length;
    state.variantIndex = idx % VARIANTS.length;
    lastCompare = null;
}

function setView(v) {
    const idx = ((v % VIEW_NAMES.length) + VIEW_NAMES.length) % VIEW_NAMES.length;
    if (idx !== 0 && !state.refAvailable) {
        console.warn("shadow lab: reference views are disabled for grid n > 4");
        return;
    }
    state.viewMode = idx;
    if (idx !== 0) state.paused = true;
    lastCompare = null;
}

function setPause(p) {
    state.paused = !!p;
    lastCompare = null;
}

function setRefMode(on) {
    if (on && !state.refAvailable) {
        console.warn("shadow lab: reference is disabled for grid n > 4");
        return;
    }
    state.refMode = !!on;
    if (state.refMode) state.paused = true;
    lastCompare = null;
}

async function compare() {
    if (!device) return null;
    if (!state.refAvailable) {
        lastCompare = { error: "reference disabled for grid n > 4" };
        return lastCompare;
    }
    if (refSamples === 0) {
        lastCompare = { error: "no reference samples: pause (Space) and enable reference (B or view=ref)" };
        return lastCompare;
    }
    const samples = refSamples;
    const bytes = resW * resH * 16;
    const S = GPUBufferUsage;
    const a = device.createBuffer({ size: bytes, usage: S.COPY_DST | S.MAP_READ });
    const b = device.createBuffer({ size: bytes, usage: S.COPY_DST | S.MAP_READ });
    const enc = device.createCommandEncoder();
    enc.copyBufferToBuffer(labBuf, liveOff * 16, a, 0, bytes);
    enc.copyBufferToBuffer(labBuf, refOff * 16, b, 0, bytes);
    device.queue.submit([enc.finish()]);
    await a.mapAsync(GPUMapMode.READ);
    await b.mapAsync(GPUMapMode.READ);
    const fa = new Float32Array(a.getMappedRange());
    const fb = new Float32Array(b.getMappedRange());
    let sumAbs = 0, sumSq = 0, maxAbs = 0, sumLin = 0;
    const count = resW * resH * 3;
    const worst = [];
    for (let i = 0; i < resW * resH; i++) {
        let pd = 0;
        const invS = 1 / samples;
        for (let c = 0; c < 3; c++) {
            const ca = Math.max(fa[i * 4 + c], 0);
            const cb = Math.max(fb[i * 4 + c] * invS, 0);
            const va = Math.min(ca, 1) * 255;
            const vb = Math.min(cb, 1) * 255;
            const d = Math.abs(va - vb);
            sumAbs += d;
            sumSq += d * d;
            sumLin += Math.abs(ca - cb);
            pd += d;
            if (d > maxAbs) maxAbs = d;
        }
        pd /= 3;
        if (worst.length < 6 || pd > worst[worst.length - 1].d) {
            worst.push({
                x: i % resW,
                y: (i / resW) | 0,
                d: +pd.toFixed(1),
                live: Array.from(fa.subarray(i * 4, i * 4 + 3)).map((v) => +v.toFixed(4)),
                ref: Array.from(fb.subarray(i * 4, i * 4 + 3)).map((v) => +(v * invS).toFixed(4)),
            });
            worst.sort((p, q) => q.d - p.d);
            if (worst.length > 6) worst.pop();
        }
    }
    a.unmap(); b.unmap(); a.destroy(); b.destroy();
    const v = VARIANTS[state.variantIndex];
    lastCompare = {
        meanAbs: sumAbs / count,
        rmse: Math.sqrt(sumSq / count),
        maxAbs,
        linearMeanAbs: sumLin / count,
        refSamples: samples,
        variant: v.name,
        flags: v.flags,
        scene: state.sceneName,
        n: state.n,
        viewMode: state.viewMode,
        worst,
    };
    console.log("shadow lab compare (layer0 direct)", JSON.stringify(lastCompare));
    return lastCompare;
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
    const dt = lastFrameNow === 0 ? 0 : now - lastFrameNow;
    lastFrameNow = now;
    cameraControls.update(now);
    if (!state.paused) state.simTime += dt * 0.001;
    instance.exports._update(state.simTime);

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

    const wantRef = state.refAvailable && (state.refMode || state.viewMode !== 0);
    const refSig = [camNow.getFloat32(16, true), camNow.getFloat32(20, true), camNow.getFloat32(24, true),
        camNow.getFloat32(32, true), camNow.getFloat32(36, true), camNow.getFloat32(40, true), state.simTime].join(",");
    let doRef = false;
    let refBase = 0;
    let clearRef = false;
    if (wantRef) {
        if (state.paused) {
            if (refSig !== lastRefSig) {
                clearRef = true;
                lastRefSig = refSig;
                refSamples = 0;
                lastCompare = null;
            }
            if (refSamples < MAX_REF_SAMPLES) {
                doRef = true;
                refBase = refSamples;
                refSamples = Math.min(MAX_REF_SAMPLES, refSamples + REF_SPP);
            }
        } else {
            lastRefSig = null;
            refSamples = 0;
        }
    } else {
        lastRefSig = null;
        refSamples = 0;
    }

    refGlobalsU32[0] = doRef ? refBase : 0;
    refGlobalsU32[1] = REF_SPP;
    refGlobalsU32[2] = 0;
    refGlobalsU32[3] = 0;
    device.queue.writeBuffer(refGlobalsBuffer, 0, refGlobalsBytes);

    compGlobalsU32[0] = state.viewMode;
    compGlobalsU32[1] = refSamples;
    compGlobalsF32[2] = DIFF_GAIN;
    compGlobalsU32[3] = 0;
    compGlobalsU32[4] = liveOff;
    compGlobalsU32[5] = refOff;
    compGlobalsU32[6] = 0;
    compGlobalsU32[7] = 0;
    device.queue.writeBuffer(compGlobalsBuffer, 0, compGlobalsBytes);

    const encoder = device.createCommandEncoder();
    tsNext = 0;
    tsRecs = [];
    if (clearRef) encoder.clearBuffer(labBuf, refOff * 16, resW * resH * 16);
    const dispatch = (label, pipeline, groupsX, groupsY, groupsZ, group) => {
        const pass = encoder.beginComputePass(passOpts(label));
        pass.setPipeline(pipeline);
        pass.setBindGroup(0, group);
        pass.dispatchWorkgroups(groupsX, groupsY ?? 1, groupsZ ?? 1);
        pass.end();
    };

    const needStaticBake = instance.exports._take_static_dirty() !== 0;
    if (needStaticBake && staticCount > 0) {
        dispatch("bakeStatic", staticBakePipeline, staticCount, 1, 1, appBindGroup);
    }
    if (dynamicCount > 0) {
        dispatch("bakeDynamic", dynamicBakePipeline, dynamicCount, 1, 1, appBindGroup);
    }
    dispatch("primary", primaryPipeline, Math.ceil(resW / 8), Math.ceil(resH / 8), 1, appBindGroup);
    dispatch("halfPrep", halfPrepPipeline, Math.ceil(shadowW / 8), Math.ceil(shadowH / 8), 1, appBindGroup);
    const labP = labPipelines[state.variantIndex];
    dispatch("shadow", labP.shadow, Math.ceil(shadowW / 8), Math.ceil(shadowH / 8), 6, labBindGroup);
    if (doRef) {
        dispatch("ref", refPipeline, Math.ceil(resW / 8), Math.ceil(resH / 8), 1, labBindGroup);
    }
    {
        const pass = encoder.beginRenderPass({
            label: "sceneRender",
            ...passOpts("sceneRender"),
            colorAttachments: [{
                view: sceneTex.createView(),
                loadOp: "clear",
                clearValue: { r: 0, g: 0, b: 0, a: 1 },
                storeOp: "store",
            }],
        });
        pass.setPipeline(labP.light);
        pass.setBindGroup(0, labBindGroup);
        pass.draw(3);
        pass.end();
    }
    {
        const pass = encoder.beginRenderPass({
            label: "comp",
            ...passOpts("comp"),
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
            const acc = { bake: 0, primary: 0, halfPrep: 0, shadow: 0, scene: 0, comp: 0, ref: 0 };
            for (const [name, i0, i1] of recs) {
                const ms = Number(t[i1] - t[i0]) / 1e6;
                if (name === "bakeStatic" || name === "bakeDynamic") acc.bake += ms;
                else if (name === "primary") acc.primary += ms;
                else if (name === "halfPrep") acc.halfPrep += ms;
                else if (name === "shadow") acc.shadow += ms;
                else if (name === "sceneRender") acc.scene += ms;
                else if (name === "comp") acc.comp += ms;
                else if (name === "ref") acc.ref += ms;
            }
            acc.shadowAll = acc.halfPrep + acc.shadow;
            acc.total = acc.bake + acc.primary + acc.shadowAll + acc.scene + acc.comp + acc.ref;
            gpuMs = acc;
            slot.buf.unmap();
            slot.busy = false;
        }).catch(() => { slot.busy = false; });
    }

    statsFrames++;
    if (statsStart === 0) statsStart = now;
    if (now - statsStart >= 500) {
        const fps = (statsFrames * 1000 / (now - statsStart)).toFixed(1);
        const instrCount = instance.exports.program_bytes() / 80;
        const v = VARIANTS[state.variantIndex];
        const srcs = readSources();
        let txt = `${shaderLog}${fps} fps  ${resLabel} scale ${scale}  scene=${sceneName}${state.sceneMode === 2 ? ` ${state.n}x${state.n}${closeup ? " closeup" : ""}` : ""}  ${instrCount} instr  ${staticCount}+${dynamicCount} bricks  volume ${volDim.join("x")}\n`;
        txt += `variant=${v.name} (flags ${v.flags})  view=${VIEW_NAMES[state.viewMode]}  ${state.paused ? "paused" : "playing"} t=${state.simTime.toFixed(2)}  lights=${lightCountNow}  sources: angle=${srcs[0].toFixed(3)} r=${srcs[1].toFixed(2)},${srcs[2].toFixed(2)},${srcs[3].toFixed(2)}\n`;
        if (gpuMs) {
            txt += `GPU ${gpuMs.total.toFixed(2)} ms: bake ${gpuMs.bake.toFixed(2)}, primary ${gpuMs.primary.toFixed(2)}, shadow ${gpuMs.shadowAll.toFixed(2)} [prep ${gpuMs.halfPrep.toFixed(2)} trace ${gpuMs.shadow.toFixed(2)}], scene ${gpuMs.scene.toFixed(2)}, comp ${gpuMs.comp.toFixed(2)}`;
            if (gpuMs.ref > 0) txt += `, ref ${gpuMs.ref.toFixed(2)}`;
            txt += "\n";
        }
        if (state.refAvailable) {
            if (wantRef || state.refMode) {
                txt += `ref(L0 direct) ${refSamples}/${MAX_REF_SAMPLES} spp${state.paused ? "" : " (pause with Space to accumulate)"}`;
                if (lastCompare) {
                    if (lastCompare.error) txt += `  compare: ${lastCompare.error}`;
                    else {
                        const c = lastCompare;
                        txt += `  compare: mean|d| ${c.meanAbs.toFixed(2)}/255  rmse ${c.rmse.toFixed(2)}  max ${c.maxAbs.toFixed(1)}  linear ${c.linearMeanAbs.toFixed(4)}  (${c.variant} vs ref, ${c.refSamples} spp)`;
                    }
                }
                txt += "\n";
            }
        } else {
            txt += "ref: disabled for grid n > 4 (analytic brute-force reference is too slow)\n";
        }
        statsEl.textContent = txt;
        statsStart = now;
        statsFrames = 0;
    }
    requestAnimationFrame(frame);
}
