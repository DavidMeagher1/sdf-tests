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
const {instance} = await WebAssembly.instantiateStreaming(fetch(`fudum.wasm?t=${Date.now()}`), imports);
const canvas = document.querySelector("canvas");

function fitCanvas() {
    const s = Math.min(innerWidth / canvas.width, innerHeight / canvas.height);
    canvas.style.width  = Math.round(canvas.width  * s) + "px";
    canvas.style.height = Math.round(canvas.height * s) + "px";
}
window.addEventListener("resize", fitCanvas);
fitCanvas();


const params = new URLSearchParams(location.search);
const scale = Math.max(0.25, Math.min(1, parseFloat(params.get("scale") ?? "1") || 1));
instance.exports._set_scale(scale);
instance.exports._init();

if (navigator.gpu){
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
    const device = await adapter.requestDevice();
    device.addEventListener("uncapturederror", (e) => {
        console.error("WebGPU uncaptured error:", e);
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
    for(const m of (await module.getCompilationInfo()).messages) {
        console.error(`WGSL ${m.type} ${m.lineNum}:${m.linePos} ${m.message}`);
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

    // Baked sparse SDF brick atlas (Brixelizer): static bricks cached,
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

    function frame(now){
        cameraControls.update(now);
        instance.exports._update(now * 0.001); // update camera time in seconds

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
        requestAnimationFrame(frame);
    }
    requestAnimationFrame(frame);
}

function initWebGl2() {
    throw new Error("WebGPU is not supported in this browser.");
}
