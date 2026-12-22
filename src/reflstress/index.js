const { createCameraControls } = await import("./camera_controls.js?t=" + Date.now());

const imports = {
    env: {
        __js_print(ptr, len) {
            const bytes = new Uint8Array(instance.exports.memory.buffer, ptr, len);
            console.log(new TextDecoder("utf-8").decode(bytes));
        },
    },
}

// Cache-bust the wasm so a rebuild is picked up on the next page load.
const { instance } = await WebAssembly.instantiateStreaming(fetch(`reflstress.wasm?t=${Date.now()}`), imports);
const canvas = document.querySelector("canvas");

function fitCanvas() {
    const s = Math.min(innerWidth / canvas.width, innerHeight / canvas.height);
    canvas.style.width = Math.round(canvas.width * s) + "px";
    canvas.style.height = Math.round(canvas.height * s) + "px";
}
window.addEventListener("resize", fitCanvas);
fitCanvas();

const params = new URLSearchParams(location.search);
const scale = Math.max(0.25, Math.min(1, parseFloat(params.get("scale") ?? "1") || 1));
const rcParams = {
    w0: Math.max(8, Math.min(180, parseInt(params.get("w0") ?? "72", 10) || 72)),
    h0: Math.max(6, Math.min(120, parseInt(params.get("h0") ?? "48", 10) || 48)),
    az0: Math.max(4, Math.min(32, parseInt(params.get("az0") ?? "8", 10) || 8)),
    pol0: Math.max(2, Math.min(16, parseInt(params.get("pol0") ?? "8", 10) || 8)),
    levels: Math.max(1, Math.min(8, parseInt(params.get("levels") ?? "4", 10) || 4)),
    t0: Math.max(0.05, Math.min(8.0, parseFloat(params.get("t0") ?? "1.0") || 1.0)),
};
const sceneMode = Math.max(1, Math.min(5, parseInt(params.get("n") ?? "3", 10) || 3));
const sceneName = `reflstress-${sceneMode}`;
const lightDefault = 0.9;
const lightRaw = parseFloat(params.get("lights") ?? String(lightDefault));
const lightScale = Number.isFinite(lightRaw) ? Math.max(0, Math.min(4, lightRaw)) : lightDefault;
const state = {
    rcEnabled: params.get("rc") !== "0",
    reflEnabled: params.get("refl") !== "0",
    rcParams,
    lightScale,
    sceneMode,
    sceneName,
};
instance.exports._set_scale(scale);
instance.exports._set_light_scale(lightScale);
instance.exports._set_scene(sceneMode);
instance.exports._set_rc(rcParams.w0, rcParams.h0, rcParams.az0, rcParams.pol0, rcParams.levels, rcParams.t0);
instance.exports._init();

if (navigator.gpu) {
    await initWebGPU();
} else {
    await initWebGl2();
}

async function initWebGPU() {
    const adapter = await navigator.gpu.requestAdapter();
    if (!adapter) {
        initWebGl2();
        return;
    }
    const hasTimestamps = adapter.features.has("timestamp-query");
    const device = await adapter.requestDevice(hasTimestamps ? { requiredFeatures: ["timestamp-query"] } : {});
    device.addEventListener("uncapturederror", (e) => {
        console.error("WebGPU uncaptured error:", e.error ? e.error.message : e);
    });

    const context = canvas.getContext("webgpu");
    const canvasFormat = navigator.gpu.getPreferredCanvasFormat();
    context.configure({
        device: device,
        format: canvasFormat,
    });

    device.pushErrorScope("validation");
    const decoder = new TextDecoder("utf-8");
    let shaderLog = "";

    const module = device.createShaderModule({
        label: "App Shader Module",
        code: decoder.decode(new Uint8Array(instance.exports.memory.buffer, instance.exports.shader_ptr(), instance.exports.shader_len())),
    });
    for (const m of (await module.getCompilationInfo()).messages) {
        shaderLog += `APP WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}\n`;
        console.error(`APP WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}`);
    }
    const rcModule = device.createShaderModule({
        label: "App RC Shader Module",
        code: decoder.decode(new Uint8Array(instance.exports.memory.buffer, instance.exports.rc_shader_ptr(), instance.exports.rc_shader_len())),
    });
    for (const m of (await rcModule.getCompilationInfo()).messages) {
        shaderLog += `RC WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}\n`;
        console.error(`RC WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}`);
    }
    const compModule = device.createShaderModule({
        label: "App Composite Shader Module",
        code: decoder.decode(new Uint8Array(instance.exports.memory.buffer, instance.exports.comp_shader_ptr(), instance.exports.comp_shader_len())),
    });
    for (const m of (await compModule.getCompilationInfo()).messages) {
        shaderLog += `COMP WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}\n`;
        console.error(`COMP WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}`);
    }
    const reflModule = device.createShaderModule({
        label: "App Reflection Shader Module",
        code: decoder.decode(new Uint8Array(instance.exports.memory.buffer, instance.exports.refl_shader_ptr(), instance.exports.refl_shader_len())),
    });
    for (const m of (await reflModule.getCompilationInfo()).messages) {
        shaderLog += `REFL WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}\n`;
        console.error(`REFL WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}`);
    }

    const bindGroupLayout = device.createBindGroupLayout({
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
    const pipelineLayout = device.createPipelineLayout({ bindGroupLayouts: [bindGroupLayout] });

    const rcBindGroupLayout = device.createBindGroupLayout({
        entries: [
            { binding: 0, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform" } },
            { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 2, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 3, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 4, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 5, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 6, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 7, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
            { binding: 8, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform", hasDynamicOffset: true, minBindingSize: 64 } },
            { binding: 9, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform", minBindingSize: 512 } },
            { binding: 10, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
        ],
    });
    const rcPipelineLayout = device.createPipelineLayout({ bindGroupLayouts: [rcBindGroupLayout] });

    const reflBindGroupLayout = device.createBindGroupLayout({
        entries: [
            { binding: 0, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform" } },
            { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 2, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 3, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 4, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 5, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 6, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
            { binding: 7, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
        ],
    });
    const reflPipelineLayout = device.createPipelineLayout({ bindGroupLayouts: [reflBindGroupLayout] });

    const compBindGroupLayout = device.createBindGroupLayout({
        entries: [
            { binding: 0, visibility: GPUShaderStage.FRAGMENT, texture: { sampleType: "float", viewDimension: "2d" } },
            { binding: 1, visibility: GPUShaderStage.FRAGMENT, buffer: { type: "read-only-storage" } },
            { binding: 2, visibility: GPUShaderStage.FRAGMENT, buffer: { type: "read-only-storage" } },
            { binding: 3, visibility: GPUShaderStage.FRAGMENT, buffer: { type: "read-only-storage" } },
            { binding: 4, visibility: GPUShaderStage.FRAGMENT, buffer: { type: "read-only-storage" } },
            { binding: 5, visibility: GPUShaderStage.FRAGMENT, buffer: { type: "uniform", minBindingSize: 16 } },
            { binding: 6, visibility: GPUShaderStage.FRAGMENT, buffer: { type: "read-only-storage" } },
        ],
    });
    const compPipelineLayout = device.createPipelineLayout({ bindGroupLayouts: [compBindGroupLayout] });

    const pipeline = device.createRenderPipeline({
        layout: pipelineLayout,
        vertex: { module, entryPoint: "vertexMain" },
        fragment: { module, entryPoint: "lightMain", targets: [{ format: "rgba16float" }] },
        primitive: { topology: "triangle-list" },
    });
    const compPipeline = device.createRenderPipeline({
        layout: compPipelineLayout,
        vertex: { module: compModule, entryPoint: "vertexMain" },
        fragment: { module: compModule, entryPoint: "compMain", targets: [{ format: canvasFormat }] },
        primitive: { topology: "triangle-list" },
    });

    const cp = (layout, mod, entryPoint) => device.createComputePipeline({ layout, compute: { module: mod, entryPoint } });
    const staticBakePipeline = cp(pipelineLayout, module, "bakeStaticMain");
    const dynamicBakePipeline = cp(pipelineLayout, module, "bakeDynamicMain");
    const primaryPipeline = cp(pipelineLayout, module, "primaryMain");
    const halfPrepPipeline = cp(pipelineLayout, module, "halfPrepMain");
    const shadowPipeline = cp(pipelineLayout, module, "shadowFlatMain");
    const probePrepPipeline = cp(rcPipelineLayout, rcModule, "probePrepMain");
    const fillPipeline = cp(rcPipelineLayout, rcModule, "fillMain");
    const mergePipeline = cp(rcPipelineLayout, rcModule, "mergeMain");
    const irrPipeline = cp(rcPipelineLayout, rcModule, "probeIrrMain");
    const resolvePipeline = cp(rcPipelineLayout, rcModule, "resolveMain");
    const reflPipeline = cp(reflPipelineLayout, reflModule, "reflMain");

    const err = await device.popErrorScope();
    if (err) console.error("WebGPU validation error:", err.message ?? err);

    const S = GPUBufferUsage;
    const camView = new DataView(instance.exports.memory.buffer, instance.exports.camera_ptr(), instance.exports.camera_len());
    const volDim = [camView.getUint32(80, true), camView.getUint32(84, true), camView.getUint32(88, true)];
    const resW = Math.max(1, Math.round(camView.getFloat32(0, true)));
    const resH = Math.max(1, Math.round(camView.getFloat32(4, true)));
    const shadowW = Math.max(1, camView.getUint32(96, true));
    const shadowH = Math.max(1, camView.getUint32(100, true));
    const lightCount = Math.max(1, camView.getUint32(104, true));

    const uniformBuffer = device.createBuffer({ size: instance.exports.camera_len(), usage: S.UNIFORM | S.COPY_DST });

    const programBytes = instance.exports.program_bytes();
    const programBuffer = device.createBuffer({ size: Math.max(programBytes, 4), usage: S.STORAGE | S.COPY_DST });
    if (programBytes > 0) {
        device.queue.writeBuffer(programBuffer, 0, new Uint8Array(instance.exports.memory.buffer, instance.exports.program_ptr(), programBytes));
    }

    const materialsBytes = instance.exports.materials_bytes();
    const materialsBuffer = device.createBuffer({ size: Math.max(materialsBytes, 16), usage: S.STORAGE | S.COPY_DST });
    if (materialsBytes > 0) {
        device.queue.writeBuffer(materialsBuffer, 0, new Uint8Array(instance.exports.memory.buffer, instance.exports.materials_ptr(), materialsBytes));
    }

    // Baked sparse SDF brick atlas (Brixelizer): static bricks cached, dynamic
    // object bricks rebuilt each frame.
    const volumeBuffer = device.createBuffer({ size: 8192 * 1458 * 4, usage: S.STORAGE | S.COPY_DST });
    // Group table + tile lists + sparse brick maps/lists (see src/tiles.zig).
    const tileBuffer = device.createBuffer({ size: Math.max(instance.exports.tile_bytes(), 16), usage: S.STORAGE | S.COPY_DST });

    const gbufBuffer = device.createBuffer({
        size: Math.max(resW * resH * 6 * 2 * 16 + shadowW * shadowH * 6 * 16, 16),
        usage: S.STORAGE | S.COPY_DST,
    });
    const hitCountBuffer = device.createBuffer({ size: Math.max(resW * resH * 4, 4), usage: S.STORAGE | S.COPY_DST });
    const halfHitBuffer = device.createBuffer({ size: Math.max(shadowW * shadowH * 6 * 16, 16), usage: S.STORAGE | S.COPY_DST });
    const shadowBuffer = device.createBuffer({ size: Math.max(shadowW * shadowH * 6 * lightCount * 16, 16), usage: S.STORAGE | S.COPY_DST });

    // App RC: cascades + probe data + probe irradiance in rcBuf; full-res
    // indirect irradiance in rcInd; direct color rendered to an offscreen
    // rgba16float target and composited with RC indirect on layer 0.
    const totalTexels = instance.exports.rc_total_texels_get();
    const totalProbes = instance.exports.rc_total_probes_get();
    const levels = rcParams.levels;
    const rcMetaBytes = new Uint8Array(instance.exports.memory.buffer, instance.exports.rc_meta_ptr(), instance.exports.rc_meta_bytes());
    const rcMeta = [];
    {
        const mv = new DataView(rcMetaBytes.buffer, rcMetaBytes.byteOffset, rcMetaBytes.byteLength);
        for (let i = 0; i < levels; i++) {
            const o = i * 64;
            rcMeta.push({
                offset: mv.getUint32(o, true),
                probeOffset: mv.getUint32(o + 4, true),
                w: mv.getUint32(o + 8, true),
                h: mv.getUint32(o + 12, true),
                az: mv.getUint32(o + 16, true),
                pol: mv.getUint32(o + 20, true),
                dirs: mv.getUint32(o + 24, true),
            });
        }
    }
    const rcMetaBuffer = device.createBuffer({ size: Math.max(rcMetaBytes.byteLength, 16), usage: S.UNIFORM | S.COPY_DST });
    device.queue.writeBuffer(rcMetaBuffer, 0, rcMetaBytes);
    const rcBuf = device.createBuffer({
        size: Math.max((totalTexels + totalProbes * 3) * 16, 16),
        usage: S.STORAGE | S.COPY_DST,
    });
    const rcInd = device.createBuffer({
        size: Math.max(resW * resH * 16, 16),
        usage: S.STORAGE | S.COPY_DST,
    });
    const reflW = (resW + 1) >> 1;
    const reflH = (resH + 1) >> 1;
    const reflBuf = device.createBuffer({
        size: Math.max(reflW * reflH * 16, 16),
        usage: S.STORAGE | S.COPY_DST,
    });
    const rcGlobalsBuffer = device.createBuffer({ size: 256 * 8, usage: S.UNIFORM | S.COPY_DST });
    const compGlobalsBuffer = device.createBuffer({ size: 16, usage: S.UNIFORM | S.COPY_DST });
    const sceneTex = device.createTexture({
        size: [resW, resH],
        format: "rgba16float",
        usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.TEXTURE_BINDING,
    });

    const bindGroup = device.createBindGroup({
        layout: bindGroupLayout,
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
    const rcBindGroup = device.createBindGroup({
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
            { binding: 8, resource: { buffer: rcGlobalsBuffer, offset: 0, size: 64 } },
            { binding: 9, resource: { buffer: rcMetaBuffer, offset: 0, size: Math.max(rcMetaBytes.byteLength, 16) } },
            { binding: 10, resource: { buffer: rcInd } },
        ],
    });
    const reflBindGroup = device.createBindGroup({
        layout: reflBindGroupLayout,
        entries: [
            { binding: 0, resource: { buffer: uniformBuffer } },
            { binding: 1, resource: { buffer: programBuffer } },
            { binding: 2, resource: { buffer: materialsBuffer } },
            { binding: 3, resource: { buffer: volumeBuffer } },
            { binding: 4, resource: { buffer: tileBuffer } },
            { binding: 5, resource: { buffer: gbufBuffer } },
            { binding: 6, resource: { buffer: hitCountBuffer } },
            { binding: 7, resource: { buffer: reflBuf } },
        ],
    });
    const compBindGroup = device.createBindGroup({
        layout: compBindGroupLayout,
        entries: [
            { binding: 0, resource: sceneTex.createView() },
            { binding: 1, resource: { buffer: gbufBuffer } },
            { binding: 2, resource: { buffer: hitCountBuffer } },
            { binding: 3, resource: { buffer: rcInd } },
            { binding: 4, resource: { buffer: materialsBuffer } },
            { binding: 5, resource: { buffer: compGlobalsBuffer } },
            { binding: 6, resource: { buffer: reflBuf } },
        ],
    });

    const rcGlobalsBytes = new ArrayBuffer(256 * 8);
    const rcGlobalsU32 = new Uint32Array(rcGlobalsBytes);
    const compGlobalsBytes = new ArrayBuffer(16);
    const compGlobalsU32 = new Uint32Array(compGlobalsBytes);

    let querySet = null, tsResolveBuf = null;
    const tsRing = [];
    let tsNext = 0, tsRecs = [], gpuMs = null;
    if (hasTimestamps) {
        querySet = device.createQuerySet({ type: "timestamp", count: 32 });
        tsResolveBuf = device.createBuffer({ size: 32 * 8, usage: S.QUERY_RESOLVE | S.COPY_SRC });
        for (let i = 0; i < 3; i++) {
            tsRing.push({ buf: device.createBuffer({ size: 32 * 8, usage: S.COPY_DST | S.MAP_READ }), busy: false });
        }
    }

    const passOpts = (label) => {
        const o = { label };
        if (hasTimestamps && querySet && tsNext + 2 <= 32) {
            const i0 = tsNext;
            tsNext += 2;
            tsRecs.push([label, i0, i0 + 1]);
            o.timestampWrites = { querySet, beginningOfPassWriteIndex: i0, endOfPassWriteIndex: i0 + 1 };
        }
        return o;
    };

    const cameraControls = createCameraControls(instance, canvas, { fly: true });
    let fpsFrames = 0, fpsStart = 0, lastFps = 0, statsLast = 0;
    const statsEl = document.getElementById("stats");

    window.__fudum = {
        state,
        info: () => ({
            rcEnabled: state.rcEnabled,
            reflEnabled: state.reflEnabled,
            rcParams: state.rcParams,
            lightScale: instance.exports.light_scale_get(),
            sceneName: state.sceneName,
            sceneMode: state.sceneMode,
            totalTexels,
            totalProbes,
            levels,
            rcMeta,
            resW,
            resH,
            scale,
            fps: lastFps,
            gpuMs,
            shaderLog,
            camera: (() => {
                const cv = new DataView(instance.exports.memory.buffer, instance.exports.camera_ptr(), instance.exports.camera_len());
                return {
                    pos: [cv.getFloat32(16, true), cv.getFloat32(20, true), cv.getFloat32(24, true)],
                    target: [cv.getFloat32(32, true), cv.getFloat32(36, true), cv.getFloat32(40, true)],
                };
            })(),
        }),
        setRc: (on) => { state.rcEnabled = !!on; },
        setRefl: (on) => { state.reflEnabled = !!on; },
    };

    function frame(now) {
        cameraControls.update(now);
        instance.exports._update(now * 0.001); // update camera time in seconds

        const programSize = instance.exports.program_bytes();
        if (programSize > 0 && programSize <= programBuffer.size) {
            device.queue.writeBuffer(programBuffer, 0, new Uint8Array(instance.exports.memory.buffer, instance.exports.program_ptr(), programSize));
        }
        const tileSize = instance.exports.tile_bytes();
        if (tileSize > 0 && tileSize <= tileBuffer.size) {
            device.queue.writeBuffer(tileBuffer, 0, new Uint8Array(instance.exports.memory.buffer, instance.exports.tile_ptr(), tileSize));
        }
        const bytes = new Uint8Array(instance.exports.memory.buffer, instance.exports.camera_ptr(), instance.exports.camera_len());
        const res = new Float32Array(bytes.buffer, bytes.byteOffset, 2);
        const w = res[0] | 0;
        const h = res[1] | 0;
        if (canvas.width !== w || canvas.height !== h) {
            canvas.width = w;
            canvas.height = h;
            fitCanvas();
        }
        device.queue.writeBuffer(uniformBuffer, 0, bytes);

        // RC globals: slot 0 for probePrep/fill/irr/resolve, slots 1..levels-1
        // for the merge pass of cascade s-1 (dynamic uniform offset s*256).
        rcGlobalsU32.fill(0);
        rcGlobalsU32[0] = totalTexels;
        rcGlobalsU32[1] = totalProbes;
        rcGlobalsU32[2] = totalTexels;
        rcGlobalsU32[3] = totalTexels + totalProbes * 2;
        rcGlobalsU32[4] = 0;
        rcGlobalsU32[5] = levels;
        for (let s = 1; s < levels; s++) {
            rcGlobalsU32.copyWithin(s * 64, 0, 16);
            rcGlobalsU32[s * 64 + 6] = s - 1;
        }
        device.queue.writeBuffer(rcGlobalsBuffer, 0, rcGlobalsBytes);
        compGlobalsU32[0] = state.rcEnabled ? 1 : 0;
        compGlobalsU32[1] = state.reflEnabled ? 1 : 0;
        compGlobalsU32[2] = 0;
        compGlobalsU32[3] = 0;
        device.queue.writeBuffer(compGlobalsBuffer, 0, compGlobalsBytes);

        const encoder = device.createCommandEncoder();
        tsNext = 0;
        tsRecs = [];
        const dispatch = (label, pipe, gx, gy, gz, group, dynOff) => {
            const cpass = encoder.beginComputePass(passOpts(label));
            cpass.setPipeline(pipe);
            if (dynOff !== undefined) {
                cpass.setBindGroup(0, group, [dynOff]);
            } else {
                cpass.setBindGroup(0, group);
            }
            cpass.dispatchWorkgroups(gx, gy ?? 1, gz ?? 1);
            cpass.end();
        };

        const camNow = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
        const staticCount = camNow.getUint32(124, true);
        const dynamicCount = camNow.getUint32(108, true);
        const needStaticBake = instance.exports._take_static_dirty() !== 0;
        if (needStaticBake && staticCount > 0) {
            dispatch("bakeStatic", staticBakePipeline, staticCount, 1, 1, bindGroup);
        }
        if (dynamicCount > 0) {
            dispatch("bakeDynamic", dynamicBakePipeline, dynamicCount, 1, 1, bindGroup);
        }
        dispatch("primary", primaryPipeline, Math.ceil(resW / 8), Math.ceil(resH / 8), 1, bindGroup);

        if (state.reflEnabled) {
            dispatch("refl", reflPipeline, Math.ceil(reflW / 8), Math.ceil(reflH / 8), 1, reflBindGroup);
        }

        if (state.rcEnabled) {
            dispatch("rcPrep", probePrepPipeline, Math.ceil(totalProbes / 64), 1, 1, rcBindGroup, 0);
            dispatch("rcFill", fillPipeline, Math.ceil(totalTexels / 64), 1, 1, rcBindGroup, 0);
            {
                const cpass = encoder.beginComputePass(passOpts("rcMerge"));
                cpass.setPipeline(mergePipeline);
                for (let s = levels - 1; s >= 1; s--) {
                    const m = rcMeta[s - 1];
                    cpass.setBindGroup(0, rcBindGroup, [s * 256]);
                    cpass.dispatchWorkgroups(Math.ceil((m.w * m.h * m.dirs) / 64), 1, 1);
                }
                cpass.end();
            }
            const m0 = rcMeta[0];
            dispatch("rcIrr", irrPipeline, Math.ceil((m0.w * m0.h) / 64), 1, 1, rcBindGroup, 0);
            dispatch("rcResolve", resolvePipeline, Math.ceil(resW / 8), Math.ceil(resH / 8), 1, rcBindGroup, 0);
        }
        dispatch("halfPrep", halfPrepPipeline, Math.ceil(shadowW / 8), Math.ceil(shadowH / 8), 1, bindGroup);
        dispatch("shadow", shadowPipeline, Math.ceil(shadowW / 8), Math.ceil(shadowH / 8), 6, bindGroup);

        {
            const pass = encoder.beginRenderPass({
                ...passOpts("scene"),
                colorAttachments: [{
                    view: sceneTex.createView(),
                    loadOp: "clear",
                    clearValue: { r: 0.0, g: 0.0, b: 0.0, a: 1.0 },
                    storeOp: "store",
                }],
            });
            pass.setPipeline(pipeline);
            pass.setBindGroup(0, bindGroup);
            pass.draw(3);
            pass.end();
        }
        {
            const pass = encoder.beginRenderPass({
                ...passOpts("comp"),
                colorAttachments: [{
                    view: context.getCurrentTexture().createView(),
                    loadOp: "clear",
                    clearValue: { r: 0.0, g: 0.0, b: 0.0, a: 1.0 },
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
                const acc = { bake: 0, primary: 0, refl: 0, rc: 0, prep: 0, fill: 0, merge: 0, irr: 0, resolve: 0, shadow: 0, scene: 0, comp: 0, rcOn: state.rcEnabled, reflOn: state.reflEnabled };
                for (const [name, i0, i1] of recs) {
                    const ms = Number(t[i1] - t[i0]) / 1e6;
                    if (name === "bakeStatic" || name === "bakeDynamic") acc.bake += ms;
                    else if (name === "primary") acc.primary += ms;
                    else if (name === "refl") acc.refl += ms;
                    else if (name === "rcPrep") { acc.rc += ms; acc.prep += ms; }
                    else if (name === "rcFill") { acc.rc += ms; acc.fill += ms; }
                    else if (name === "rcMerge") { acc.rc += ms; acc.merge += ms; }
                    else if (name === "rcIrr") { acc.rc += ms; acc.irr += ms; }
                    else if (name === "rcResolve") { acc.rc += ms; acc.resolve += ms; }
                    else if (name === "halfPrep" || name === "shadow") acc.shadow += ms;
                    else if (name === "scene") acc.scene += ms;
                    else if (name === "comp") acc.comp += ms;
                }
                acc.total = acc.bake + acc.primary + acc.refl + acc.rc + acc.shadow + acc.scene + acc.comp;
                gpuMs = acc;
                slot.buf.unmap();
                slot.busy = false;
            }).catch(() => { slot.busy = false; });
        }

        fpsFrames++;
        if (fpsStart === 0) fpsStart = now;
        if (now - fpsStart >= 500) {
            lastFps = fpsFrames * 1000 / (now - fpsStart);
            fpsStart = now;
            fpsFrames = 0;
        }
        if (statsEl && now - statsLast >= 400) {
            statsLast = now;
            const g = gpuMs || {};
            const nodes = instance.exports._node_count();
            const instrs = instance.exports._instr_count();
            const lights = instance.exports._light_count();
            const cpv = new DataView(instance.exports.memory.buffer, instance.exports.camera_ptr(), instance.exports.camera_len());
            const cx = cpv.getFloat32(16, true), cy = cpv.getFloat32(20, true), cz = cpv.getFloat32(24, true);
            statsEl.textContent = [
                `REFL STRESS  ${state.sceneName}  grid ${state.sceneMode}x${state.sceneMode}  n=${state.sceneMode}`,
                `fps ${lastFps.toFixed(1)}   total GPU ${(g.total ?? 0).toFixed(2)} ms`,
                `bake ${(g.bake ?? 0).toFixed(2)}  primary ${(g.primary ?? 0).toFixed(2)}  shadow ${(g.shadow ?? 0).toFixed(2)}  refl ${(g.refl ?? 0).toFixed(2)}  rc ${(g.rc ?? 0).toFixed(2)}  scene ${(g.scene ?? 0).toFixed(2)}  comp ${(g.comp ?? 0).toFixed(2)}`,
                `refl ${state.reflEnabled ? "on" : "off"}  rc ${state.rcEnabled ? "on" : "off"}  lights ${lights}  lightScale ${instance.exports.light_scale_get().toFixed(2)}`,
                `cam ${cx.toFixed(2)} ${cy.toFixed(2)} ${cz.toFixed(2)}  (back of room / near mirror = slowest)`,
                `res ${resW}x${resH}  scale ${scale}  nodes ${nodes}  instrs ${instrs}`,
                `vol ${volDim.join("x")}  bricks ${staticCount}+${dynamicCount} (${staticCount + dynamicCount}/8192)`,
                `view: full-screen mirror  |  ?n=1..5  ?lights=  ?rc=0  ?refl=0  ?scale=(diagnostic)`,
            ].join("\n");
            if (shaderLog) statsEl.textContent += "\n" + shaderLog.slice(0, 400);
        }
        requestAnimationFrame(frame);
    }
    requestAnimationFrame(frame);
}

function initWebGl2() {
    throw new Error("WebGPU is not supported in this browser.");
}
