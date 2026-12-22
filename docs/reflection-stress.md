# Reflection stress hall (`/reflstress/`)

Performance target (user note): **90 fps is the target for all stress tests;
60 fps is the minimum and near/below 60 is bad.** Aim is good enough and fast.
Never reach numbers by reducing stress scenes, lights, probes, bounces, shadow
steps, or settings; `?scale=` is diagnostic only.

Stress-only page on `stress-tests` / `feature/reflection-stress` (not on
`main`). It runs the app's real pipeline — `web/shader.wgsl`, `web/rc.wgsl`,
`web/refl.wgsl`, `web/comp.wgsl` — with the bounded world-space bounce loop
(`MAX_SPEC_BOUNCES = 3`, `MIN_BOUNCE_WEIGHT = 0.05`), alpha thin-shell
compositing, 0.10 m brick volume, hit epsilon 0.035 and reflection cone-shadow
start offset 0.08 from `feature/mirror-improvements`.

Files: `src/reflstress.zig`, `src/reflstress/index.html`, `index.js`,
`camera_controls.js`; build target `reflstress` in `build.zig`; included in
the default `zig build` install step.

## URL / controls

`/reflstress/?n=3` — `n` is 1..5 (default 3), grid density of contact and
floating objects and the number of glass-pane rows.
`?lights=0.9` (default 0.9, clamped 0..4), `?rc=0`, `?refl=0`, `?scale=`
(diagnostic only, default 1). Fly controls (drag look, WASD/QE, Shift, wheel,
R reset) work on top of the default camera.

The page shows a live top-left stats panel:
- fps, total GPU ms, bucket breakdown (bake, primary, shadow, refl, rc, scene,
  comp)
- refl/rc on/off, light count, light scale
- resolution + scale, node count, instruction count
- volume dimensions and brick counts (static + dynamic / 8192)

Console also logs `reflstress n=.. nodes=.. lights=.. vol=.. bricks=..+..`.

## Scene (full-screen mirror view)

Camera at `(0, 2.7, -4.15)` looking at `(0, 2.55, -5.15)` with FOV 1.2, about
2.7 m in front of the back mirror: the whole view is mirror surface, so the
reflection pass is the worst-case full-screen fill.

- Room: floor, back/side walls, emissive studio backdrop (materials 20/21),
  back mirror 13 × 6.6 m (material 19), side-wall mirrors.
- `n` rows of translucent panes (alternating material 18 glass alpha 0.22 and
  material 16 translucent blue metal alpha 0.45) with steel frames (13) placed
  behind the camera so reflection rays pass through up to `n` transparent
  layers.
- `n × n` contact objects resting 0.02–0.05 above the floor (ellipsoids,
  tori, rounded cubes, orthoplexes; materials cycle ceramics/metals/mirrors/
  translucent/emissive) to stress contact accuracy and alpha near contacts.
- `n × n` floating mixed objects animated with small vertical bob.
- 10 moving emissive orbs (materials 10/11/12/17).
- 6 lights: directional key + 3 moving point lights + stationary mirror key
  (material 22 at top of back mirror, intensity 70 × light_scale, range 16,
  radius 0.2) + warm fill point (material 8, intensity 16 × light_scale).

## Resolution comparison (user chosen: quarter)

User accepted quarter-res reflections ("1/4th is fine, 1/8th is way too blurry
and doesnt add much to the fps"). Merged to `stress-tests` (`0308da7`) and
`feature/mirror-improvements` (`6641adb`); 1/8 branch `experiment/refl-eighth-res`
(`101d4aa`) rejected/unmerged.

| view | half-res | quarter-res (accepted) | 1/8-res (rejected) |
|---|---|---|---|
| Gallery `/web/` | 73.5-77.2 fps, 11.7-12.9 ms, refl 3.4-3.9 | 76.3-98.2 fps, 9.5-11.0 ms, refl 1.4-1.7 | 90.7-95.8 fps, 9.2-10.5 ms, refl 0.98-1.05 |
| Stress n=3 default mirror | 63.9-76.9 fps, 12.5-15.0 ms, refl 3.1-3.3 | 64.2-84.5 fps, 11.5-15.8 ms, refl 1.7-2.3 | 75.5-86.5 fps, 10.9-12.9 ms, refl 1.51-1.64 |
| Stress n=3 back of room | 67.4-70.0 fps, 13.8-14.0 ms, refl 2.8-2.9 | 63.9-78.7 fps, 12.5-13.7 ms, refl 1.4-1.6 | 76.2-79.7 fps, 12.0-12.3 ms, refl 1.11-1.25 |

Quarter-res reflections are visibly softer than half-res; 1/8 is blurry/blocky
and stress mirror views remain limited by RC/shadow rather than reflections.
App mirrors close-up at quarter-res: 59.9-80.3 fps, total 11.6-15.6 ms, refl
1.25-1.38 ms, rc 5.7-8.7 ms (softer mirror close-up, accepted).

## Optimization update: importance gate + half-resolution reflection

After `docs/reflections-perf-research.md`, two reflection-pass changes landed
on `feature/mirror-improvements`:

- Receiver importance gate (`REFL_IMPORTANCE_MIN = 0.012`): matte walls/floor
  (material 20), backdrop (21), rough low-F0 receivers skip the trace and use
  `fenv * skyRadiance(R)`; per-hit weight below 0.006 keeps only emission +
  ambient. Back-of-room view dropped `refl` from 10.9-12.1 to 7.5-8.3 ms
  before the half-res change.
- Half-resolution reflection pass (`17c7e60`): `reflMain` traces one ray per
  2x2 full-res block (top-left receiver) into a half-size `reflBuf`;
  `comp.wgsl` resolves at full res with a receiver-aware 4-tap bilateral
  filter (material equality, normal dot > 0.85, receiver position < 0.75 m).
  Geometry/primary/shadow/RC/composite stay full res; reflection edges are
  slightly softer (screenshot visually unchanged at normal scale).

Stress hall n=3 (720x480, scale 1, one tab, 4 samples each; drift with load):

| view | before half-res | after gate + half-res |
|---|---|---|
| default full mirror `(0,2.7,-4.15)` | 41.4-48.1 fps, total 19.9-22.7 ms, refl 8.5-10.0 | 52.3-69.0 fps, total 13.8-19.1 ms, refl 2.9-3.8, rc 5.1-8.1, shadow 2.4-3.0 |
| back of room `(0,4.85,10.2)` | 39.8-44.2 fps, total 22.3-25.6 ms, refl 10.9-12.1 | 64.5-67.6 fps, total 14.1-15.0 ms, refl 2.8-3.1, rc 3.7-4.0, shadow 3.3-3.4 |
| gallery `/web/` (app) | 51.2-58.7 fps, refl 8.4-9.2 | 69.5-84.1 fps, total 11.2-12.4, refl 3.2-3.7 |

Reflection pass is no longer the dominant bucket on full-screen mirror views;
RC (~5-8 ms on mirrors/stress) and the half-res shadow pass (~2-3 ms) now set
the ceiling. Gallery is 70-84 fps, stress default ~65-69 on clean samples
(dips under GPU load), back-of-room 65-68.

## Camera position sensitivity (back of room worst case)

Moving the fly camera changes fps noticeably; reproduced at n=3 (4 samples
each, wheel-forward/back along the view):

| camera | view | fps | total GPU ms | refl ms | primary ms | shadow ms | rc ms |
|---|---|---:|---:|---:|---:|---:|---:|
| `(0, 2.7, -4.15)` default | full-screen back mirror | 41.4–48.1 | 19.9–22.7 | 8.5–10.0 | 0.46–0.52 | 2.4–2.6 | 5.4–6.7 |
| `(0, 4.2, 5.7)` mid-room | room + glass stack + mirror | 46.9–52.8 | 18.0–20.1 | 5.2–6.2 | 2.1–2.2 | 3.7–3.9 | 3.9–4.5 |
| `(0, 4.85, 10.2)` back of room | whole room through panes | 39.8–42.8 | 22.3–25.6 | 10.9–12.1 | 1.4–1.5 | 3.4–4.3 | 3.7–4.4 |
| `(0, 2.4, -6.13)` near mirror | full-screen mirror, max layers | 37.9–45.6 | 21.2–22.5 | 9.8–10.9 | — | — | 5.9–6.1 |

Why back-of-room is slow: the camera sits behind all three rows of
translucent panes, so most screen pixels' primary surface is glass/translucent
metal (materials 18/16) plus many floating/contact objects and the far mirror.
The primary G-buffer fills multiple alpha layers (primary 1.4-1.5 ms, shadow
3.4-4.3 ms vs 0.5 / 2.5 on the mirror view), and `reflMain` runs the bounce
loop for every visible surface pixel, so glass/object pixels across the whole
view pay per-hit direct shading + 6-light cone shadows and alpha chains through
the pane stack (`refl` 10.9-12.1 ms). Near-mirror is slow for the opposite
reason: reflection rays funnel through the central pane/object stack (more
alpha layers and reflective hits per ray). Mid-room is the cheapest of the
three because reflection rays spread across walls/backdrop with one hit and
fewer layers.

The stats panel shows `cam x y z` in the overlay so camera-dependent numbers
can be compared directly. This is a real finding for optimization work:
`reflMain` currently runs for every primary hit pixel even when the surface's
specular contribution is tiny (matte walls/floor, low-alpha glass), and each
hit shades 6 lights with 24-step cone shadows.

## Measured (720x480, scale 1, one visible tab, GPU timestamps)

Default light scale 0.9, RC + reflections on. Four samples ~700 ms apart after
~7.5 s settle per `n`; values drift with GPU load.

| n | nodes | bricks (static+dynamic) | fps | total GPU ms | refl ms | rc ms | shadow ms | bake ms |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 49 | 756+4612 (5368) | 49.8–59.0 | 16.25–21.95 | 5.70–7.41 | 5.05–8.00 | 2.36–2.62 | 0.85–1.05 |
| 2 | 71 | 756+4674 (5430) | 49.5–53.7 | 17.83–20.25 | 7.34–8.06 | 5.05–6.42 | 2.36–2.56 | 0.85–0.92 |
| 3 | 101 | 756+4753 (5509) | 45.0–55.1 | 20.51–21.50 | 9.11–9.57 | 5.44–6.49 | 2.49–2.62 | 0.98–1.05 |
| 4 | 139 | 756+4834 (5590) | 42.8–49.8 | 20.05–21.82 | 9.31–10.03 | 5.05–6.36 | 2.23–2.42 | 0.92–0.98 |
| 5 | 185 | 756+4912 (5668) | 37.9–46.8 | 20.84–23.59 | 10.09–11.08 | 4.98–6.42 | 2.49–3.08 | 0.92–1.05 |

- Brick budget: 5368–5668 of 8192 slots; no overflow for n=1..5.
- Browser console: 0 errors at every n; `shaderLog` empty.
- Perf notes: full-screen mirror costs ~10 ms in `refl` at n=3–5 (3-bounce
  loop, 6 lights × 24-step cone shadows per hit, alpha chains); `rc` is
  5–6.5 ms, shadow ~2.5 ms, bake ~1 ms. Compare app `/web/?scene=mirrors`
  close mirror view: 43.5–52.1 fps, refl 7.08–8.45 ms at 4 lights; the stress
  hall adds 6 lights, translucent pane stack and denser object grid.
- Host tests: `zig build test` passes on `stress-tests` (includes
  `test.reflect.zig` diagnostics).
- Known limits: the reflection loop still does not sample RC indirect at
  secondary hits (RC probes are screen-space anchored); single strongest
  specular child per bounce; bounce budget 3; brick voxel 0.10 m.

## RC fill/resolve optimization + shadow fix (2026-12-22, `stress-tests`)

After the shadow hatching fix (`fd35944`) and RC fill/resolve optimization
(`68fc615`, details in `docs/radiance-cascades-3d.md`), the stress hall now
meets the 90 fps target on the measured worst views (720x480, scale 1, one tab,
3 samples, RC + reflections on, lights 0.9):

| view | fps | total GPU ms | fill ms | rc ms | refl ms | shadow ms |
|---|---:|---:|---:|---:|---:|---:|
| n=3 default mirror | 111-120 | 7.27-7.67 | 0.92-1.05 | 2.03-2.10 | 1.70-1.77 | 0.52-0.92 |
| n=3 back of room | 101-106 | 9.18-9.76 | 1.25-1.31 | 2.10-2.36 | 1.31-1.44 | 1.31-1.51 |
| n=4 back of room | 95-98 | 9.83-9.96 | 1.18 | 2.03-2.10 | 1.64-1.84 | 1.31-1.38 |
| n=5 default mirror | 110-119 | 8.13-8.19 | 0.98-1.05 | 1.97-2.10 | 1.84-1.97 | 0.92-1.05 |
| n=5 back of room | 91-93 | 9.90-10.88 | 1.05-1.25 | 1.97-2.16 | 1.64-1.97 | 1.31-1.44 |

Gallery `/web/`: 109-120 fps, total 7.47-8.32 ms (RC 1.31-1.57, fill
0.66-0.79). Mirrors room on `feature/window-mirror-test`: close-up 119.9-120
fps / total 6.75-7.27 ms / rc 2.16-2.36 ms; back view 120 fps / 6.88-7.21 ms.
The older per-n table above predates these fixes and is kept as baseline
history. Below-horizon RC fill skip was approved as a small quality trade-off;
fixed-time screenshot diff vs pre-optimization baseline was mean abs 0.048-0.093
out of 255 (0.02-0.03% of pixels >8/255).

## Layer-aware transparent reflections (2026-12-22, `stress-tests`)

`feature/reflections-transparent` (`3fc83eb`, merged to `main`; synced here via
`8e901d7`). Details in `docs/reflections.md`.

- Quarter-resolution `reflBuf` now holds one slot per primary G-buffer layer
  (`MAX_HITS = 6`), three vec4 records per layer/quarter-texel: `(radiance.rgb,
  active)`, `(receiver pos, 0)`, `(receiver normal.xyz, material bits)`.
  `reflMain` dispatches `z = 6` workgroups per 4x4 block, one per receiver
  layer, so layers trace in parallel. Layer 0 keeps the block's top-left
  receiver; deeper layers use a block representative (centered 2x2 preferred,
  nearest depth, same rule as `halfPrepMain`).
- Gate: layer 0 traces on `surfImp = max(fenv0) * (1 - blur0)` without the
  alpha weight (transparent reflective panes still trace the scene/self
  reflection); deeper layers use `surfImp * layer_weight`, with
  `REFL_LAYER_WEIGHT_MIN = 0.006` for the environment fallback. Opaque matte
  surfaces keep the original environment shortcut.
- `comp.wgsl` resolves and composites reflections for every hit layer
  (hoisted tap coordinates/weights shared across layers, four taps unrolled).
  RC indirect remains layer-0 only.
- Measured (720x480, scale 1, one visible tab, GPU timestamps; samples drifted
  with GPU load, so same-session baseline A/B is shown):

| view | baseline (same session) | layer-aware transparent reflections |
|---|---|---|
| Gallery `/web/` | 105.9-112.5 fps, total 8.19-9.18 ms, refl 1.84-2.16, comp 0.52-0.59 | 95.3-99.3 fps, total 9.37-9.96 ms, refl 3.08-3.41, comp 0.72 (loaded samples 86.9-94.7 fps / 9.83-10.75 ms) |
| `/reflstress/?n=1..5` default mirror | quarter-res layer 0 unchanged | 110-120 fps, total 7.4-8.6 ms, refl 0.79-2.03, comp 1.38-1.57 |
| `/reflstress/?n=3` back of room | 101-106 fps (earlier clean run) | 91.1-106.1 fps, total 9.04-10.22 ms, refl 1.31-1.44, comp 0.92-1.31 |
| `/reflstress/?n=5` back of room | 83.1-93.2 fps, total 10.09-11.14 ms, refl 1.64-2.03, comp 0.72-0.79 | 81.5-90.1 fps, total 10.49-12.19 ms, refl 1.77-1.97, comp 1.05-1.25 |

- n=5 back-of-room remains borderline against the 90 fps stress target under
  current GPU load; the same-session baseline also measured below 90. The
  feature adds roughly 0.3 ms there (mostly multi-layer composite/reflection
  resolve), not from a quality or settings reduction.
- Mirrors room `/web/?scene=mirrors` default: ~120 fps, total ~7.5 ms, refl
  1.18 ms. Browser console: 0 errors, `shaderLog` empty; `?refl=0` /
  `setRefl(false)` still zero out refl. Host tests pass on `main` (59/59) and
  `stress-tests` (64/64).
- Known limits: RC indirect stays layer-0 only (probes anchored to layer-0
  surfaces). Quarter-res mirror resolution can soften/remove thin reflected
  features at distance (e.g. slim window mullions in a mirror) while direct
  view shows them; this is the accepted quarter-res trade-off, not a ray miss.

## Volumetric lighting + window lab (2026-12-22, `stress-tests`)

`feature/volumetric-lighting` merged to `main` (`87d2760`), synced here with
`5504f89`. Design/controls/quality notes: `docs/volumetric-lighting.md`.

- New lab scene: `/reflstress/?scene=window` (static dark room, stained-glass
  window with red/neutral/green/blue panes + steel mullions, strong
  directional key outside, colored volumetric shafts, ceramic/mirror spheres,
  translucent orange sphere, gold cube, weak fill). Controls: `?voltint=shadow|
  strong|<gain>`, `?voldensity=`, `?volstrength=`, `?volext=`, `?volg=`,
  `?volrange=`, `?volemit=1`, `?volemitscale=`, `?vol=0`, `?cam=x,y,z,tx,ty,tz`.
  Defaults for the window scene: density 0.08, strength 11, `voltint=strong`.
- Passes: `volGridMain` (24x16x24 world grid, 16-step cone tint, up to 8
  lights + scatter-source slot), `volMain` (quarter-res, 20 steps,
  HG phase), `reflFogMain` (separate pass, 4 steps along reflection rays).
  `vol` and `reflFog` have their own timestamp buckets.
- Measured (720x480, scale 1, one visible tab; GPU load drifted, ranges are
  samples):
  - Window lab: 120 fps, total 6.5-7.6 ms, vol 0.33-0.46 ms, reflFog 0.13 ms.
  - Gallery `/web/`: vol 0.59-0.66 ms (grid ~0.46), reflFog 0.07-0.13 ms,
    total 10.88-11.60 ms / 77-87 fps under load; `?vol=0` 9.83-11.21 ms /
    93-96 fps. Mirrors `/web/?scene=mirrors`: vol 0.72 ms, reflFog 0.13 ms,
    total 9.24 ms / 112 fps (93.7-108.6 fps other samples).
  - Stress hall defaults (6 lights): `?n=1..5` default mirror view 93-101 fps,
    total 9.37-10.88 ms, vol 0.85-1.05 ms, reflFog 0.07-0.13 ms.
  - Back-of-room camera `(0,4.85,10.2)`: n=3 ~83 fps / 11.67 ms; n=5 ~61 fps /
    17.89 ms, refl 6.03 ms, vol ~1.05 ms, reflFog 0.13 ms. **Below the 90 fps
    stress target**; with `vol=0` n=5 back was ~69.5 fps in the same loaded
    session, so the dominant cost is the layer-aware reflection pass tracing
    5-6 primary pane layers (the earlier layer-aware table above was measured
    with the stress page still dispatching one reflection layer; the lab now
    dispatches all `REFL_LAYERS = 6` correctly). This is a follow-up for the
    reflection-layer performance work, not claimed as complete here.
- Host tests pass on `stress-tests` (64/64); browser console: 0 errors,
  `shaderLog` empty; `?vol=0` disables direct + reflection fog exactly.
