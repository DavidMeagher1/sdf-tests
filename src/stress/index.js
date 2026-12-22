const { createCameraControls } = await import("./camera_controls.js?t=" + Date.now());
const imports = {
    env: {
        __js_print(ptr, len){
            const bytes = new Uint8Array(instance.exports.memory.buffer, ptr, len);
            console.log(new TextDecoder("utf-8").decode(bytes));
        },
    },
}

// Cache-bust the wasm so a rebuild is picked up on the next page load.
const {instance} = await WebAssembly.instantiateStreaming(fetch(`stress.wasm?t=${Date.now()}`), imports);
const canvas = document.querySelector("canvas");
const statsEl = document.getElementById("stats");

const params = new URLSearchParams(location.search);
const grid = Math.max(1, Math.min(32, parseInt(params.get("n") ?? "3", 10) || 3));
const scale = Math.max(0.25, Math.min(1, parseFloat(params.get("scale") ?? "1") || 1));
const closeup = params.get("view") === "close";
instance.exports._set_closeup(closeup ? 1 : 0);

function fitCanvas() {
    const s = Math.min(innerWidth / canvas.width, innerHeight / canvas.height);
    canvas.style.width  = Math.round(canvas.width  * s) + "px";
    canvas.style.height = Math.round(canvas.height * s) + "px";
}
window.addEventListener("resize", fitCanvas);
fitCanvas();

instance.exports._set_scale(scale);
instance.exports._init(grid);

if (navigator.gpu){
    await initWebGPU();
} else {
    throw new Error("WebGPU is not supported in this browser.");
}

async function initWebGPU() {
    const adapter = await navigator.gpu.requestAdapter();
    if (!adapter) {
        throw new Error("WebGPU is not supported in this browser.");
    }
    const device = await adapter.requestDevice();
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

    const module = device.createShaderModule({
        label: "Shader Module",
        code: new TextDecoder("utf-8").decode(new Uint8Array(instance.exports.memory.buffer, instance.exports.shader_ptr(), instance.exports.shader_len())),
    });
    let shaderLog = "";
    for(const m of (await module.getCompilationInfo()).messages) {
        shaderLog += `WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}\n`;
    }
    if (shaderLog) statsEl.textContent = shaderLog;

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

    const pipeline = device.createRenderPipeline({
        layout: pipelineLayout,
        vertex: {
            module: module,
            entryPoint: "vertexMain",
        },
        fragment: {
            module: module,
            entryPoint: "lightMain",
            targets: [{
                format: canvasFormat,
            }],
        },
        primitive: {
            topology: "triangle-list",
        },
    });

    const staticBakePipeline = device.createComputePipeline({
        layout: pipelineLayout,
        compute: {
            module: module,
            entryPoint: "bakeStaticMain",
        },
    });
    const dynamicBakePipeline = device.createComputePipeline({
        layout: pipelineLayout,
        compute: {
            module: module,
            entryPoint: "bakeDynamicMain",
        },
    });
    const primaryPipeline = device.createComputePipeline({
        layout: pipelineLayout,
        compute: {
            module: module,
            entryPoint: "primaryMain",
        },
    });
    const halfPrepPipeline = device.createComputePipeline({
        layout: pipelineLayout,
        compute: {
            module: module,
            entryPoint: "halfPrepMain",
        },
    });
    const shadowPipeline = device.createComputePipeline({
        layout: pipelineLayout,
        compute: {
            module: module,
            entryPoint: "shadowFlatMain",
        },
    });

    const err = await device.popErrorScope();
    if (err) {
        console.error("WebGPU validation error:", err);
    }

    const uniformBuffer = device.createBuffer({
        size: instance.exports.camera_len(),
        usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST,
    });

    const programBytes = instance.exports.program_bytes();
    const instrCount = programBytes / 80;
    const programBuffer = device.createBuffer({
        // WebGPU rejects zero-size buffers; 4 bytes also makes arrayLength == 0.
        size: Math.max(programBytes, 4),
        usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
    });

    if (programBytes > 0) {
        const data = new Uint8Array(
            instance.exports.memory.buffer,
            instance.exports.program_ptr(),
            programBytes,
        );
        device.queue.writeBuffer(programBuffer, 0, data);
    }

    const materialsBytes = instance.exports.materials_bytes();
    const materialsBuffer = device.createBuffer({
        size: Math.max(materialsBytes, 16),
        usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
    });

    if (materialsBytes > 0) {
        const data = new Uint8Array(
            instance.exports.memory.buffer,
            instance.exports.materials_ptr(),
            materialsBytes,
        );
        device.queue.writeBuffer(materialsBuffer, 0, data);
    }

    // Baked sparse SDF brick atlas (Brixelizer): static floor bricks cached,
    // dynamic object bricks rebuilt each frame.
    const camView = new DataView(instance.exports.memory.buffer, instance.exports.camera_ptr(), instance.exports.camera_len());
    const volDim = [camView.getUint32(80, true), camView.getUint32(84, true), camView.getUint32(88, true)];
    const volumeBuffer = device.createBuffer({
        size: 8192 * 1458 * 4,
        usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
    });

    // Group table + tile lists + sparse brick maps/lists (see src/tiles.zig).
    const tileBuffer = device.createBuffer({
        size: Math.max(instance.exports.tile_bytes(), 16),
        usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
    });

    const resW = Math.max(1, Math.round(camView.getFloat32(0, true)));
    const resH = Math.max(1, Math.round(camView.getFloat32(4, true)));
    const shadowW = Math.max(1, camView.getUint32(96, true));
    const shadowH = Math.max(1, camView.getUint32(100, true));
    const lightCount = Math.max(1, camView.getUint32(104, true));

    const gbufBuffer = device.createBuffer({
        size: Math.max(resW * resH * 6 * 2 * 16 + shadowW * shadowH * 6 * 16, 16),
        usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
    });
    const hitCountBuffer = device.createBuffer({
        size: Math.max(resW * resH * 4, 4),
        usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
    });
    const halfHitBuffer = device.createBuffer({
        size: Math.max(shadowW * shadowH * 6 * 16, 16),
        usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
    });
    const shadowBuffer = device.createBuffer({
        size: Math.max(shadowW * shadowH * 6 * lightCount * 16, 16),
        usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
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

    const cameraControls = createCameraControls(instance, canvas);

    let statsStart = 0;
    let statsFrames = 0;
    let resLabel = "";

    function frame(now){
        cameraControls.update(now);
        instance.exports._update(now * 0.001);

        const programSize = instance.exports.program_bytes();
        if (programSize > 0 && programSize <= programBuffer.size) {
            const data = new Uint8Array(
                instance.exports.memory.buffer,
                instance.exports.program_ptr(),
                programSize,
            );
            device.queue.writeBuffer(programBuffer, 0, data);
        }

        const tileSize = instance.exports.tile_bytes();
        if (tileSize > 0 && tileSize <= tileBuffer.size) {
            const data = new Uint8Array(
                instance.exports.memory.buffer,
                instance.exports.tile_ptr(),
                tileSize,
            );
            device.queue.writeBuffer(tileBuffer, 0, data);
        }

        const bytes = new Uint8Array(instance.exports.memory.buffer, instance.exports.camera_ptr(), instance.exports.camera_len());
        const res = new Float32Array(bytes.buffer, bytes.byteOffset, 2);
        const w = res[0] | 0;
        const h = res[1] | 0;
        if (canvas.width !== w || canvas.height !== h) {
            canvas.width = w;
            canvas.height = h;
            resLabel = `${w}x${h}`;
            fitCanvas();
        }
        device.queue.writeBuffer(uniformBuffer, 0, bytes);
        const encoder = device.createCommandEncoder();
        const camNow = new DataView(instance.exports.memory.buffer, instance.exports.camera_ptr(), instance.exports.camera_len());
        const staticCount = camNow.getUint32(124, true);
        const dynamicCount = camNow.getUint32(108, true);
        const needStaticBake = instance.exports._take_static_dirty() !== 0;
        if (needStaticBake && staticCount > 0) {
            const cpass = encoder.beginComputePass();
            cpass.setPipeline(staticBakePipeline);
            cpass.setBindGroup(0, bindGroup);
            cpass.dispatchWorkgroups(staticCount, 1, 1);
            cpass.end();
        }
        if (dynamicCount > 0) {
            const cpass = encoder.beginComputePass();
            cpass.setPipeline(dynamicBakePipeline);
            cpass.setBindGroup(0, bindGroup);
            cpass.dispatchWorkgroups(dynamicCount, 1, 1);
            cpass.end();
        }
        {
            const cpass = encoder.beginComputePass();
            cpass.setPipeline(primaryPipeline);
            cpass.setBindGroup(0, bindGroup);
            cpass.dispatchWorkgroups(
                Math.ceil(resW / 8),
                Math.ceil(resH / 8),
                1,
            );
            cpass.end();
        }
        {
            const cpass = encoder.beginComputePass();
            cpass.setPipeline(halfPrepPipeline);
            cpass.setBindGroup(0, bindGroup);
            cpass.dispatchWorkgroups(
                Math.ceil(shadowW / 8),
                Math.ceil(shadowH / 8),
                1,
            );
            cpass.end();
        }
        {
            const cpass = encoder.beginComputePass();
            cpass.setPipeline(shadowPipeline);
            cpass.setBindGroup(0, bindGroup);
            cpass.dispatchWorkgroups(
                Math.ceil(shadowW / 8),
                Math.ceil(shadowH / 8),
                6,
            );
            cpass.end();
        }
        const pass = encoder.beginRenderPass({
            colorAttachments: [{
                view: context.getCurrentTexture().createView(),
                loadOp: "clear",
                clearValue: {r: 0.0, g: 0.0, b: 0.0, a: 1.0},
                storeOp: "store",
            }],
        });
        pass.setPipeline(pipeline);
        pass.setBindGroup(0, bindGroup);
        pass.draw(3);
        pass.end();
        device.queue.submit([encoder.finish()]);

        statsFrames++;
        if (statsStart === 0) statsStart = now;
        if (now - statsStart >= 500) {
            const fps = (statsFrames * 1000 / (now - statsStart)).toFixed(1);
            const ov = instance.exports._tile_overflow_count();
            statsEl.textContent = `${shaderLog}${fps} fps\n${instrCount} instructions\n${resLabel} (scale ${scale}), grid ${grid}x${grid}${closeup ? " closeup" : ""}, 4 lights, ${staticCount}+${dynamicCount} bricks, volume ${volDim.join("x")}`;
            statsStart = now;
            statsFrames = 0;
        }
        requestAnimationFrame(frame);
    }
    requestAnimationFrame(frame);
}
