# Window and mirror test scene

Status: `feature/window-mirror-test`, stacked on `feature/mirror-improvements`
(which is off `main` `157a4c3`); not merged yet.

URL: `/web/?scene=mirrors` (default app scene remains the dim gallery).
Default light scale for this scene is **0.7** (`?lights=` overrides; the room
is meant to be well lit, not dim); `?rc=0`, `?refl=0`, `?scale=` still work.

## What it contains

`src/main.zig` `buildMirrorRoom()` builds an opaque room (`material 20`
matte wall/floor) with:

- **Windows**: two double-pane glass windows near the camera, left and right
  at `x ≈ ±4.0/±5.75, y=2.7, z=4.6`, each pane `1.64 x 3.10 x 0.08` with steel
  mullions/sills (material 13). Glass uses material 18:
  `albedo=(.55,.78,.90,.22)`, `params={0,.04,.90,1.45}` — 22% opaque, low
  roughness, high specular, so RC/reflection/direct all see a thin tinted
  window with reflections.
- **Mirrors** (material 19: `albedo=(.93,.95,.98,1)`, `params={1,.02,.50,1.5}`,
  near-sharp metal):
  - large back-wall mirror panel at `(0,3.4,-6.12)`, half `4.6 x 2.8`;
  - two side-wall mirror panels at `x=±8.92, y=3.2, z=0.6`;
  - a mirror sphere at `(0,2.35,-1.8)`, radius 0.85.
- **Studio backdrop behind the camera** at `z=10.75`, material 21:
  `albedo=(.82,.84,.88,1)`, `params={0,.9,.25,1.5}`, emission
  `(1,.98,.95) × .55`. It gives mirrors and glass a bright lit surface to
  reflect (instead of the dark sky) and feeds RC bounce light.
- **Objects in front of the back mirror** so it has something to reflect:
  orange translucent sphere, gold sphere, glossy ceramic cube, purple torus
  (`y=0.32`, bottom 0.08 above the floor — original placement kept; contact
  artifacts are fixed in the reflection pass via 0.10 m voxels and the
  second-bounce restriction, see `docs/mirrors.md`), a window-glass sphere
  (material 18) and three moving emissive hero orbs (materials 10/11/12,
  reflecting in the mirror and glass).
- Five direct lights: directional + three moving points (same as the gallery)
  plus a stationary vanity-style point light (material 22, intensity
  `60 * light_scale`, range 14, radius 0.20) mounted at the top of the back
  mirror `(0, 5.65, -5.72)`. It lights the mirror-facing side of objects in
  front of the mirror (the side shown in the mirror) and appears as a bright
  bulb reflected in the mirror. Default light scale **0.7**; the room is open
  at the top so the directional key is not blocked, and the backdrop wall at
  `z=10.75` sits behind the camera.

Camera default: `pos=(0, 2.6998293, -3.5210733)`,
`target=(0, 2.6611485, -4.5203247)`, FOV 1.2 — captured from the console via
`window.__fudum.info().camera`, close in front of the back mirror. Fly controls
(drag look, WASD/QE, Shift, wheel, R reset) work as in the gallery.

## What it exercises

- Primary multi-hit transparency through glass panes (glass alpha 0.22 plus
  background/objects behind); ghost-like double images come from real layer
  hits, not blending fakes.
- Mirror panel/sphere reflections via `refl.wgsl` brick ray, with hit shading
  from `feature/mirror-improvements` (`docs/mirrors.md`): direct PBR shading
  of hits, alpha-aware thin-shell compositing (up to 6 translucent hits along
  the reflection ray, skipping the same material's interior), a bounded
  world-space bounce loop (up to 3 specular bounces, child weight cutoff 0.05,
  `envBRDFApprox` at each bounce), receiver importance gating, and a
  quarter-resolution reflection pass resolved at full res by a receiver-aware
  4-tap bilateral filter in `comp.wgsl` (explicit quality/perf trade-off:
  geometry/base/RC/shadow stay full res, reflection edges slightly softer).
  The volume bakes at 0.10 m voxels, hit epsilon 0.035 and reflection shadow
  start offset 0.08 (`src/test.reflect.zig` prints CPU accuracy diagnostics in
  `zig build test`). At the close mirror camera the whole view is the mirror
  surface; reflected orange sphere, torus, glass sphere and window panes blend
  with what is behind them, while opaque objects and the mirror sphere stay
  lit/reflective with nested reflections.
- Reflection/RC bounce source opacity scaling (`opacity * (emission +
  diffuse * shadowed direct)`) remains in RC (`rc.wgsl`); reflection rays now
  handle alpha per hit instead of scaling the hit radiance by opacity.
- Direct PBR highlights on the mullions/glass and glass sphere; RC indirect
  from the emissive hero orbs/lights in the room, the vanity light, and the
  emissive backdrop.

## Measured (720x480, scale 1, one visible tab)

Default `/web/?scene=mirrors` (`?lights=0.7`, RC on, reflections on) at the
console-captured camera:

- Bounce loop (`a1e27a9`, up to 3 specular bounces, child weight cutoff 0.05):
  43.5-52.1 fps, total GPU 20.32-22.61 ms, refl 7.08-8.45 ms, rc 7.14-8.32 ms;
  screenshot shows reflected cube/torus smooth and mirror/gold spheres with
  nested reflections. Single-bounce baseline (opaque metals only) was
  50.9-57.5 fps, total 17.24-20.19 ms, refl 4.65-5.44 ms, rc 7.47-8.72 ms.
- With importance gate + quarter-res reflection resolve (`6641adb`, accepted)
  and quarter-res shadows (`9ec86d0`, accepted; shadow quality still needs
  research — see `docs/shadow-lab.md` known issue): 60+ fps on clean samples;
  mirror close-up is visibly softer/blurrier than half-res (accepted
  trade-off). Shadow bucket dropped ~2.4-3.4 → ~1.3-2.3 ms; RC is now the
  dominant bucket on this view.
- Red herring / real fix for the purple torus and white cube artifacts:
  raising the torus to `y=0.62` masked the torus band but the ceramic cube
  still showed the same jagged contact/bevel speckles at its base. Diagnosis
  with `src/test.reflect.zig` and browser A/B tests: the cube artifacts came
  from the dielectric second-bounce ray traced through the coarse brick field
  near the cube-floor contact, and the 0.20 m brick field smeared the ~0.1 m
  contact gaps/bevel normals. Fix: 0.10 m voxels, `HIT_EPS_BRICK = 0.035`,
  reflection shadow start offset 0.08, and second bounce limited to opaque
  metals. Torus returned to `y=0.32`; reflected torus is smooth translucent
  purple and the ceramic cube is smooth/lit (details in `docs/mirrors.md`).
- No browser console errors; `shaderLog` empty.
- Screenshot checked: the mirror image is lit (objects colored and shaded,
  mirrored metal/glass show highlights and a reflected room), translucent
  reflected objects show what is behind them (orange sphere/glass sphere/
  torus/windows), vanity light bulb reflected, three emissive orbs bright.
- Earlier far-camera run before the mirror hit-shading fix: 98.7 fps, total
  GPU ~9.24 ms. Camera moved to the console-captured close mirror position on
  request.

Default gallery `/web/` is unchanged (still dim gallery, default lights 0.15);
its reflection pass now costs 3.2-3.7 ms (69.5-84.1 fps, total 11.2-12.4 ms)
with the 0.10 m voxel, alpha-aware hits, bounce loop, gate and quarter-res
resolve (half-res baseline was 4.85-5.77 ms, 66.6-76.0 fps).

## Shadow hatching fix + RC optimization (accepted)

The broken dotted/zigzag shadows on the floor and in mirror reflections were
traced to `coneShadow` keeping only the tint of the minimum-ratio sample's
material: thin steel mullions/sills overlap the transparent window panes, so
rays near both flipped between glass tint and opaque steel black. `coneShadow`,
`refl.wgsl` and `rc.wgsl` now accumulate per-occluder tint along the ray (same
steps/lights/sources/resolution); the back-of-room view and mirror close-up
show continuous soft pane/frame shadows without hatching.

RC optimization (`68fc615` equivalents ported here): metallic=1 bounce hits
skip light shadowing (diffuse exactly zero), interval marching computes the
gradient only on hit, resolve/merge reuse tolerances and separable Gaussian
weights, and below-horizon RC fill rays are skipped (approved small quality
trade-off; fixed-time screenshot diff mean abs 0.048-0.093/255, 0.02-0.03% of
pixels >8/255).

Latest mirrors room results (720x480 scale 1, one visible tab, 3 samples):
- mirror close-up: 119.9-120 fps, total 6.75-7.27 ms, refl 1.11-1.18 ms,
  rc 2.16-2.36 ms (fill 1.05-1.18 ms).
- back-of-room view: 120 fps, total 6.88-7.21 ms, rc 1.97-2.03 ms (fill
  0.92-1.05 ms).
No console errors; `shaderLog` empty. Stress hall results live in
`docs/reflection-stress.md` / `docs/radiance-cascades-3d.md` on
`stress-tests`.

## Limitations

- Mirrors use the reflection pass from `feature/mirror-improvements` (bounded
  world-space bounce loop: up to 3 specular bounces, strongest child only,
  alpha thin-shell chain up to 6 layers per ray; no refractions/`ior`;
  roughness blending is the existing sky approximation; no RC indirect at
  secondary hits because RC probes are screen-space anchored). Without that
  branch merged, reflected objects look unlit and opaque.
- Glass uses the thin-shell opacity model; RC treats first hit as a single
  diffuse bounce (no continuation through the glass); reflection rays
  continue through translucent shells but pass through the just-composited
  material's interior.
- Brick voxels are 0.10 m; sub-0.1 m contacts are near the resolve limit.
- Host diagnostics live in `src/test.reflect.zig` (printed by
  `zig build test`, 59/59); this file documents the visual room.
