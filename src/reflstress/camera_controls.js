// Orbit / fly test camera controls driven through the wasm camera override.
// Default mode is orbit (drag orbit, right/shift-drag pan, wheel zoom,
// WASD/QE move target). Pass { fly: true } for first-person fly controls:
// drag looks around, WASD/QE moves along the view/world up, Shift boosts,
// wheel moves forward/back.
export function createCameraControls(instance, canvas, options = {}) {
    const fly = !!options.fly;
    let camActive = false;
    let lastFrameTime = 0;
    const keys = new Set();
    const orbit = { yaw: 0.785, pitch: 0.65, dist: 6, target: [0, 0, 0] };
    const flyState = { yaw: 0, pitch: 0, pos: [0, 0, 0] };
    const clamp = (v, lo, hi) => Math.max(lo, Math.min(hi, v));

    function readCamera() {
        const v = new DataView(instance.exports.memory.buffer, instance.exports.camera_ptr(), instance.exports.camera_len());
        return {
            px: v.getFloat32(16, true), py: v.getFloat32(20, true), pz: v.getFloat32(24, true),
            tx: v.getFloat32(32, true), ty: v.getFloat32(36, true), tz: v.getFloat32(40, true),
        };
    }

    function initOrbitFromCamera() {
        const c = readCamera();
        const dx = c.px - c.tx, dy = c.py - c.ty, dz = c.pz - c.tz;
        orbit.dist = Math.max(0.05, Math.hypot(dx, dy, dz));
        orbit.pitch = Math.asin(clamp(dy / orbit.dist, -1, 1));
        orbit.yaw = Math.atan2(dx, dz);
        orbit.target = [c.tx, c.ty, c.tz];
        let fx = c.tx - c.px, fy = c.ty - c.py, fz = c.tz - c.pz;
        const fl = Math.hypot(fx, fy, fz) || 1;
        fx /= fl; fy /= fl; fz /= fl;
        flyState.pos = [c.px, c.py, c.pz];
        flyState.yaw = Math.atan2(-fx, -fz);
        flyState.pitch = Math.asin(clamp(-fy, -1, 1));
        camActive = true;
    }

    function orbitDrag(dx, dy) {
        orbit.yaw -= dx * 0.005;
        orbit.pitch = clamp(orbit.pitch + dy * 0.005, -1.45, 1.45);
    }

    function flyLook(dx, dy) {
        flyState.yaw -= dx * 0.004;
        flyState.pitch = clamp(flyState.pitch + dy * 0.004, -1.45, 1.45);
    }

    function panOrbit(dx, dy) {
        const cp = Math.cos(orbit.pitch), sp = Math.sin(orbit.pitch);
        const fx = -Math.sin(orbit.yaw) * cp;
        const fy = -sp;
        const fz = -Math.cos(orbit.yaw) * cp;
        let rx = -fz, rz = fx;
        const rl = Math.hypot(rx, rz) || 1;
        rx /= rl; rz /= rl;
        const ux = -rz * fy;
        const uy = rz * fx - rx * fz;
        const uz = rx * fy;
        const scale = orbit.dist * 0.0015;
        orbit.target[0] += -rx * dx * scale + ux * dy * scale;
        orbit.target[1] += uy * dy * scale;
        orbit.target[2] += -rz * dx * scale + uz * dy * scale;
    }

    function flyForward() {
        const cp = Math.cos(flyState.pitch), sp = Math.sin(flyState.pitch);
        return [-Math.sin(flyState.yaw) * cp, -sp, -Math.cos(flyState.yaw) * cp];
    }

    let drag = null;
    canvas.addEventListener("contextmenu", (e) => e.preventDefault());
    canvas.addEventListener("pointerdown", (e) => {
        if (!camActive) initOrbitFromCamera();
        try { canvas.setPointerCapture(e.pointerId); } catch {}
        drag = {
            id: e.pointerId,
            x: e.clientX,
            y: e.clientY,
            pan: e.button === 1 || e.button === 2 || e.shiftKey,
        };
        e.preventDefault();
    });
    canvas.addEventListener("pointermove", (e) => {
        if (!drag || drag.id !== e.pointerId) return;
        const dx = e.clientX - drag.x;
        const dy = e.clientY - drag.y;
        drag.x = e.clientX;
        drag.y = e.clientY;
        if (fly) {
            flyLook(dx, dy);
        } else if (drag.pan) {
            panOrbit(dx, dy);
        } else {
            orbitDrag(dx, dy);
        }
    });
    const endDrag = (e) => {
        if (drag && drag.id === e.pointerId) drag = null;
    };
    canvas.addEventListener("pointerup", endDrag);
    canvas.addEventListener("pointercancel", endDrag);

    canvas.addEventListener("wheel", (e) => {
        if (!camActive) initOrbitFromCamera();
        if (fly) {
            const f = flyForward();
            const step = -e.deltaY * 0.010;
            flyState.pos[0] += f[0] * step;
            flyState.pos[1] += f[1] * step;
            flyState.pos[2] += f[2] * step;
        } else {
            orbit.dist = clamp(orbit.dist * Math.exp(e.deltaY * 0.001), 0.15, 120);
        }
        e.preventDefault();
    }, { passive: false });

    window.addEventListener("keydown", (e) => {
        if (e.ctrlKey || e.metaKey || e.altKey) return;
        const k = e.key.toLowerCase();
        if (k === "r") {
            camActive = false;
            keys.clear();
            instance.exports._set_camera_override(0, 0, 0, 0, 0, 0, 0);
            return;
        }
        if ("wasdqe".includes(k) || k === "shift") {
            if (!camActive) initOrbitFromCamera();
            keys.add(k);
            if (k !== "shift") e.preventDefault();
        }
    });
    window.addEventListener("keyup", (e) => keys.delete(e.key.toLowerCase()));
    window.addEventListener("blur", () => keys.clear());

    function update(now) {
        const dt = lastFrameTime ? Math.min((now - lastFrameTime) / 1000, 0.1) : 0;
        lastFrameTime = now;
        if (!camActive) {
            instance.exports._set_camera_override(0, 0, 0, 0, 0, 0, 0);
            return;
        }
        if (fly) {
            const f = flyForward();
            const cp = Math.cos(flyState.yaw), sp = Math.sin(flyState.yaw);
            const rgt = [cp, 0, -sp];
            const mv = [0, 0, 0];
            if (keys.has("w")) { mv[0] += f[0]; mv[1] += f[1]; mv[2] += f[2]; }
            if (keys.has("s")) { mv[0] -= f[0]; mv[1] -= f[1]; mv[2] -= f[2]; }
            if (keys.has("d")) { mv[0] += rgt[0]; mv[2] += rgt[2]; }
            if (keys.has("a")) { mv[0] -= rgt[0]; mv[2] -= rgt[2]; }
            if (keys.has("e")) mv[1] += 1;
            if (keys.has("q")) mv[1] -= 1;
            const ml = Math.hypot(mv[0], mv[1], mv[2]);
            if (ml > 0) {
                const speed = 4.5 * (keys.has("shift") ? 2.5 : 1.0) * dt / ml;
                flyState.pos[0] += mv[0] * speed;
                flyState.pos[1] += mv[1] * speed;
                flyState.pos[2] += mv[2] * speed;
            }
            instance.exports._set_camera_override(
                1, flyState.pos[0], flyState.pos[1], flyState.pos[2],
                flyState.pos[0] + f[0], flyState.pos[1] + f[1], flyState.pos[2] + f[2],
            );
            return;
        }
        const sy = Math.sin(orbit.yaw), cy = Math.cos(orbit.yaw);
        const fwd = [-sy, 0, -cy];
        const rgt = [cy, 0, -sy];
        const mv = [0, 0, 0];
        if (keys.has("w")) { mv[0] += fwd[0]; mv[2] += fwd[2]; }
        if (keys.has("s")) { mv[0] -= fwd[0]; mv[2] -= fwd[2]; }
        if (keys.has("d")) { mv[0] += rgt[0]; mv[2] += rgt[2]; }
        if (keys.has("a")) { mv[0] -= rgt[0]; mv[2] -= rgt[2]; }
        if (keys.has("e")) mv[1] += 1;
        if (keys.has("q")) mv[1] -= 1;
        const ml = Math.hypot(mv[0], mv[1], mv[2]);
        if (ml > 0) {
            const speed = orbit.dist * 1.4 * dt / ml;
            orbit.target[0] += mv[0] * speed;
            orbit.target[1] += mv[1] * speed;
            orbit.target[2] += mv[2] * speed;
        }
        const cp = Math.cos(orbit.pitch), sp = Math.sin(orbit.pitch);
        const px = orbit.target[0] + orbit.dist * sy * cp;
        const py = orbit.target[1] + orbit.dist * sp;
        const pz = orbit.target[2] + orbit.dist * cy * cp;
        instance.exports._set_camera_override(
            1, px, py, pz,
            orbit.target[0], orbit.target[1], orbit.target[2],
        );
    }

    return { update };
}

