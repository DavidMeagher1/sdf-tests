# Renderer milestones

Direction: smooth analytic SDF primary visibility, approximate tinted shadows,
game-style acceleration. References: `docs/bvh-research.md`, `AGENTS.md`.

## M1: Smooth primary with tile-culled analytic tracing

- Keep analytic `evalScene` for exact surfaces and gradient normals.
- Build per-frame screen-tile candidate lists on CPU from leaf AABBs and camera
  projection (conservative projected AABB overlap).
- Upload tile list to storage binding 4.
- Fragment primary marching and analytic normals trace only the tile's
  candidates. Shadows keep using the coarse baked volume (approx tinted).
- Accept: primary surfaces smooth at 720x480, tests pass, no console errors,
  measure app / stress n=3 / n=6.
- Status: done. Added `src/tiles.zig` (projected AABB -> tile candidate lists,
  binding 4), `mapTile`/`normalTile` in shader for primary marching/normals,
  shading still uses coarse volume for tinted shadows. Host tests 46/46 pass.
  Stress n=3 full res 720x480: ~84 fps, no console errors, smooth analytic
  surfaces. Shadow volumes still coarse/blocky and banded (M2).

## M2: Tinted soft shadow pass

- Extend volume bake with material absorption/tint (or per-brick RGB sigma).
- Cone-trace soft shadows at reduced resolution with bilinear upsample and
  temporal accumulation; no exact per-crossing transparent shadows.
- Accept: colored soft shadows visible, full-res target faster than M1.
- Status: done (full-res cone trace, no separate shadow buffer needed yet).
  `shadowTint` now cone-traces the coarse volume (`SHADOW_SOFTNESS` K=4,
  24/12 steps, early break outside volume) and mixes the closest-occluder
  material tint `(1-a)*mix(1,albedo,a)` with occlusion. Sphere-trace crossing
  shadow banding/blocky patches are gone. Host tests pass.
  Stress n=3 full res: ~118 fps. App full res: ~8 ms/frame (~120 fps cap).
  Half-res/temporal shadow pass deferred until scene scale needs it (M3).

## M3: Many SDFs / sparse bricks and LOD

Status: done (full quality at 720x480, scale 1; n=8 ~80 fps).

### M3a: Tile group table + embedded proxy bounds (done)

- Group table + tile lists of group ids; `mapTile` prunes by AABB before
  evaluating.
- Result: n=6 55 -> 67 fps, n=8 32 -> 44 fps at full res.

### M3b: Primary scaling / finer tiles (done)

- 8x8 tiles (TILE_SIZE 8, MAX_COLS 96, MAX_ROWS 64, CAP 16); 4x4 tiles gave
  no gain.
- Primary compute later stages the tile's 16 candidate groups in workgroup
  shared memory (one 8x8 workgroup == one tile), removing repeated tile/group
  storage loads during marching and normals.

### M3c: Object-only shadow volume (superseded by M3d)

- Tried excluding the floor from the shadow volume bounds; produced a floor
  AABB footprint artifact in the cone ratio, and adding a background field
  per step cost more than it saved. Reverted. `occluderBounds` /
  `backgroundRange` helpers remain in `encode.zig` with host tests.

### M3d: Sparse bricks + static/dynamic split (done)

- Brixelizer-style 8x8x8 shadow bricks: each brick stores a 9x9x9 shared-corner
  sample grid (f32 distance + material) in an atlas (volume binding 3); only
  cells overlapping geometry are allocated (`src/bricks.zig`, 49 host tests).
- Static cascade = largest leaf (floor/background), baked once and cached
  across frames; dynamic cascade = all other leaves, rebuilt every frame.
  Both cascades can share a cell; the shader takes min(static, dynamic).
- Brick cell maps and bake lists live in the tile buffer; ray traversal skips
  empty brick cells by jumping to the cell boundary along the ray instead of
  sampling dense empty space (uniform grid map + cell skip; no dense
  whole-scene volume bake).
- Stress n=8: 392 static bricks + 97 dynamic bricks (dense grid is 483 bricks
  equivalent); only the 97 dynamic bricks bake per frame. n=3: 392 + 32.
- Scene bounds/object counts grow by adding static/dynamic brick cells; the
  per-frame bake stays proportional to dynamic surface bricks (not scene
  bounds), with fixed atlas capacity 4096 bricks / 32768 cells.

### M3e: Half-res shadow pass / LOD (done)

- Claybook/UE deferred split: full-res analytic primary compute writes a
  G-buffer (up to 6 hits: position/weight/normal/material), then a half-res
  compute pass cone-traces every contributing light for every hit layer with
  the full 24/12 steps, softness 4, all lights and all hits (no reduced
  shadow budget).
- Lighting pass samples the half-res shadow result with a depth- and
  normal-aware bilateral upsample (UE depth-aware upsample); silhouette
  pixels with no valid half-res neighbour fall back to the full-res cone
  trace, so shadow edges keep full resolution quality.
- Temporal accumulation is not enabled: the cone trace is deterministic (no
  stochastic noise) and the test scenes move lights and objects, so screen
  history without motion/light reprojection would ghost. Half-res depth-aware
  upsampling already stays within ~0.5/255 mean pixel difference of the
  previous full-res cone trace at fixed time. TAA can be added in M4 if needed.

### M3 verification (full 720x480, scale 1, one visible tab)

| scene | fps |
|---|---|
| stress n=3 (392+32 bricks) | 120 (cap) |
| stress n=6 | ~105-115 |
| stress n=8 (392+97 bricks) | ~80 (samples 76-94) |
| app | ~120 cap, no console errors |

- Host tests: 49/49 pass (`zig build test`).
- No browser console errors.
- Quality checks: shadow steps 24/12, all contributing lights cast shadows,
  MAX_HITS 6, softness 4, full 720x480 primary and lighting. Fixed-time
  screenshot difference vs the previous full-res cone trace: n=3 mean
  0.11/255; n=8 sparse+half-res mean 0.51/255 (edge/brick-boundary pixels).

## M4: Look and polish

- Low-poly-ish feel from authoring (chunky primitives, fog, palette),
  optional quantized/faceted material shading.
- Texture/UV support, static mesh bake path if needed.
- Status: pending.

## M5: 1k SDFs at 60 fps + closeup stress (done)

- The stress harness lives on the long-lived `stress-tests` branch, which is
  kept synced with `main`; `main` holds the app and renderer core.
- Stress grid extended to `n=1..32` (32x32 = 1024 objects + floor + cuts,
  3763 instructions); objects keep full detail, spacing 1.2 above n=8 so
  the 1k grid stays inside the 224-voxel shadow volume at target voxel 0.20.
  `?view=close` gives a closeup of the same 1024-object scene (large objects
  filling the screen, full analytic geometry, no low LOD).
- Tile culling: fixed near-plane AABB clipping in `src/tiles.zig` (previously
  any group with a corner behind the camera was added to every tile, which
  saturated closeup tiles at 300+ candidates); `MAX_GROUPS` raised to 2048 (the
  1025-leaf 32x32 grid no longer drops its last group); CAP raised to 48;
  candidates ordered along the tile-center ray; primary starts at the nearest
  tile ray-AABB entry. Overflow tiles (tested closeup/horizon views peak at 33
  candidates, 0 overflow with CAP 48) use a full-scene BVH fallback instead of
  dropping groups, so no blocky missing-geometry artifacts appear while moving
  the camera.
- Primary: `mapTileHit` fast paths for single-primitive and difference groups;
  `normalGroupFast` analytic primitive gradients (finite-difference fallback);
  workgroup-shared tile candidates retained. Full analytic 6-hit transparent
  primary stays smooth at full 720x480.
- Sparse bricks: corrected cell-range lower bound and compact per-dynamic-brick
  leaf candidate lists (`src/bricks.zig`), static floor cascade 1458 bricks
  cached, dynamic cascade 1249 bricks rebuilt per frame; bake ~0.9 ms at 1k.
- Shadows: `halfPrepMain` selects per-layer surfaces once, then
  `shadowFlatMain` runs one thread per (half pixel, hit layer) looping lights;
  inlined sparse sampling with precomputed voxel/inverse-ray data and cell-exit
  steps; all 24/12 steps, 4 lights, 6 hits, softness 4 unchanged. Lighting
  computes the depth/normal half-res upsample weights once per hit and reuses
  them for every light.

Measured at full 720x480, scale 1, one visible tab, animated stress:

| scene | fps |
|---|---|
| stress n=32 overview (1024 objects, 1458+1249 bricks) | ~102-116 |
| stress n=32 closeup (`?view=close`, large full-detail objects) | ~61-70 |
| stress n=8 | ~115-120 |
| app | 120 cap |

- Host tests: 50/50 pass (`zig build test`), including a 1024-object brick
  atlas/candidate-pool test.
- Browser console errors: none. Shadow/primary quality constants unchanged.
- Test camera controls on both pages (`src/web/camera_controls.js`): drag to
  orbit, right/shift-drag to pan, wheel to zoom, WASD/QE to move, R to reset.
  Camera override feeds `tiles.build` and `bricks.build` before each update,
  so culling/shadows follow the moved view.

## M6: Per-light shadow penumbra (source sizes, done)

- Shadow lab (`feature/shadow-lab`, `docs/shadow-lab.md`) measured the current
  cone shadow against a brute-force area-light analytic reference on contact
  and translucent-stack scenes. Per-light source size (directional half-angle
  for directional lights, radius for point lights) was the only variant that
  clearly beat the baseline: contact mean error 0.869 -> 0.350/255, RMSE
  5.024 -> 2.542; stack mean 0.998 -> 0.496, RMSE 6.131 -> 4.097. IQ closest-
  point penumbra broke on sparse brick jumps/capped steps; Beer-Lambert
  accumulation did not improve the scenes. Neither was integrated.
- `sdf.zig` light shapes gained `light_point.radius` and
  `light_directional.angle`; `encode.zig` stores them in the existing
  `params0.w` slot (80-byte `Instr` unchanged). `src/web/shader.wgsl` replaces
  global `SHADOW_SOFTNESS=4` with `coneSharpness(kind, dist, size)`:
  directional `1/tan(clamp(angle, 0.002, 1.2))`, point
  `dist / max(radius, 0.002)`, clamped `[0.25, 128]`. Half-res
  `shadowFlatMain` and full-res `shadowTint` fallback share it; 24/12 steps,
  4 lights, 6 hits, half-res upsample and full 720x480 resolution unchanged.
- Scene source sizes: app directional 0.07 rad, point radius 0.18; stress
  directional 0.07 rad, point radii 0.12/0.30/0.06 * `grid_scale`.
- Measured after integration (720x480, scale 1, one visible tab): app
  119.8 fps avg over 2.5 s (worst 9.2 ms), no console errors; stress n=32
  overview 113.7-119.9 fps, closeup 66.4-77.7 fps, no console errors; host
  tests 50/50 pass. Lab grid A/B remains within GPU noise (~11-12 ms closeup).
- Open: a few edge/silhouette pixels still have high reference error
  (max ~104-167/255), shared by all lab variants; not fixed yet.

## M7: App radiance cascades indirect integration (done, feature branch)

- `feature/rc-integration` off `main` (`f035a81`): `src/web/rc.wgsl` ports the
  3D screen-space probe RC passes to app bindings and app lights; `probePrep ->
  fill -> merge -> probeIrr -> resolve` writes full-res layer-0 indirect
  irradiance. `src/web/comp.wgsl` composites it onto the direct offscreen
  `rgba16float` target: `weight * albedo * rcInd` for layer 0 only; linear
  clamp, no tone mapping. `lightMain` and its bind-group layout (0..8) are
  unchanged, so stress/lab pages are unaffected; the composite path avoids a
  9th storage binding (WebGPU default limit is 8 per stage).
- `src/main.zig` adds RC config/layout (`src/rc3d.zig`), `_set_rc`, meta and
  totals exports; `src/test.rc3d.zig` is in the host suite. `src/web/index.js`
  adds RC buffers/pipelines, `?rc=0` A/B, RC URL overrides
  (`w0,h0,az0,pol0,levels,t0`), timestamp queries and `window.__fudum.info()`.
- Bounce-hit source radiance is shadowed with the same sparse-brick cone test
  and per-light source sizes as the direct pass (24 steps), so shadowed
  regions do not receive unshadowed bounce light. Simplifications: layer-0
  probes/indirect only, first brick hit treated as opaque diffuse bounce
  (albedo-only; alpha layering stays direct), single bounce, no temporal, no
  emitters.
- Measured app 720x480 scale 1, one visible tab: 120 fps cap with RC on and
  off; GPU total 6.62-7.08 ms with RC (rc 1.57-1.84 ms, fill 0.72-0.92 ms,
  composite 0.52-0.59 ms) vs 4.52-6.09 ms off (composite ~0.07 ms). Host tests
  55/55 pass; no console errors at default, `?rc=0`, custom RC params and
  `?scale=0.5`. Shadowed bounce source not yet validated against an
  independent brute-force reference; contact-edge residual accepted as a
  documented minor limitation (`docs/shadow-lab.md`).

## M8: Dim gallery main scene with fly controls (done, feature branch)

- `src/main.zig`: main scene replaced with the dim gallery preset (10x10 grid,
  spacing 1.8, 100 floating objects with layered lift, cuts, bobbing; 4 moving
  direct lights; floor). Non-emissive materials 5/6/7 (purple/green/yellow)
  and point-light colors 8/9 added; emissive materials and orbs are omitted
  (materials feature branch later). Volume target 0.20 to match the dim preset.
- Default direct light scale `0.25` (old dim stress used 0.06), URL
  `?lights=` override and `_set_light_scale` export. Without emitters the
  gallery is darker than the RC3D dim stress preset; `?lights=` lifts direct
  and RC input together.
- App uses the dim gallery fly controls (`createCameraControls(..., {fly:true})`):
  drag look, WASD/QE fly, Shift fast, wheel forward/back, R reset; help text
  updated. Default camera starts inside the cloud at `(0, 2.35, 10.7)` looking
  at `(0, 1.15, 0)`.
- Measured (720x480, scale 1, one tab, default `?lights=0.25`, RC on):
  110.9-114.1 fps, total GPU 8.00-8.45 ms (bake 0.07-0.13, primary 1.84-2.23,
  rc 1.90-2.23 [fill 1.11-1.57], shadow 2.75-2.88, scene 0.85-0.98, comp
  0.39-0.46). RC off (`?rc=0`): ~120 fps, ~6.03 ms. Host tests 55/55; no
  console errors; fly W movement and R reset verified. Edge-pixel work
  deferred to a separate feature branch.

## M9: Materials (PBR params + emission, feature branch)

- `encode.Material` grows from 16 to 48 bytes: `albedo` (unchanged),
  `params = { metallic, roughness, specular, ior }`, `emission = { rgb,
  strength }`; fields after albedo have defaults. WGSL `Material` structs in
  the app shaders match. Layout/default tests updated (56/56 pass).
- `src/web/shader.wgsl`: `shadeDeferred` now computes diffuse
  `base*(1-metallic)`, GGX direct specular with Schlick-GGX geometry and
  Schlick/Fresnel F0 (`0.16*specular^2` dielectric, base color metallic),
  tinted shadow visibility on both, plus `emission.rgb*emission.a`; ambient
  0.12 stays diffuse-only.
- `src/web/rc.wgsl`: bounce source is `emission + diffuse*(shadowed direct)`;
  emitters feed RC indirect. `src/web/comp.wgsl`: indirect uses diffuse
  `albedo*(1-metallic)`; emission/direct specular come from the direct target.
- `src/main.zig`: materials 10-12 emissive, 13/14 metallic examples defined
  but not placed yet (would be diffuse-black without reflections), 15 glossy
  ceramic placed; 10 emissive orbs restored from the dim preset; light scale
  default 0.15. `grid_mats = {0,1,5,6,7,15}`.
- Measured default (720x480, scale 1, one tab, `?lights=0.15`): RC on
  114.8-120 fps, total GPU 7.34-7.93 ms (primary 1.90-2.16, rc 1.51-1.97,
  shadow 2.49-2.69, scene 0.72-0.79, comp 0.39-0.46); `?rc=0` 120 fps,
  5.44 ms. No console errors; emission visible with RC off.
- Docs `docs/materials.md`; reflections branch `feature/reflections` created
  off `main` (same base, no commits yet) to consume material params next.

## M10: Reflections (done, merged to main)

- `feature/reflections` off `main` `3cd10f8` (materials included):
  `src/web/refl.wgsl` compute pass traces one full-res mirror reflection ray
  per layer-0 pixel through the sparse brick tracer, shades hits with the
  same emission + shadowed direct diffuse source as RC (4 lights, 24-step
  cone shadows, per-light source sizes), falls back to sky radiance, blends
  rough lobes toward sky by `roughness^2 * 0.85`, and weights by
  `envBRDFApprox(F0, roughness, NdotV)` (Karis/UE4 mobile). `?refl=0` /
  `__fudum.setRefl` toggle.
- `src/web/comp.wgsl`: `reflOn` flag + binding 6 `reflBuf`; adds
  `weight * reflBuf` on layer 0 (RC indirect remains diffuse-only).
  `src/main.zig` embeds refl shader and places metallic 13/14 in
  `grid_mats = {0,1,5,6,7,15,13,14}`.
- Measured default scene (720x480, scale 1, one tab, `?lights=0.15`):
  reflections on 106.6-120 fps, total GPU 7.73-8.72 ms (refl 1.25-1.70 ms);
  `?refl=0` 120 fps, 6.49-6.82 ms; `?rc=0` + refl 120 fps, 6.95 ms. Host
  tests 56/56; no console errors. Metallic cubes/boxes/ellipsoids now show
  colored reflections of emissive orbs/scene instead of diffuse-black.
- Limitations (docs/reflections.md): single mirror ray, roughness is a sky
  blend (no multi-ray glossy/prefiltered env), hit source direct+emission
  only (no indirect/reflected reflections), layer-0 only, ior unused, sky
  gradient fallback, no temporal accumulation.
- Merged to `main` (`0afbfcc`) after user approval; synced into `stress-tests`
  (`539395c`). Stress testing then found a PBR direct-shading regression in the
  32x32 closeup (24 fps vs ~66-75); a math-equivalent optimization
  (`39a02a1`, folded Smith-Schlick visibility divide, precomputed
  alpha/a2/k, multiply-based Fresnel, simplified GGX) restored closeup to
  58-72 fps (first run 67.9-72.5). Stress results on `stress-tests`:
  `/stress/?n=32` 94.6-108.7 fps, closeup 58.2-72.5 fps, n=8 101.9-112.6;
  rc3dstress ramp to n=32 completed (avg 94.9 fps, worst 14.3 ms, GPU
  10.16 ms), rc3dstress closeup 53.9-62.2 fps, dim 114.7-118.1 fps; `/web/`
  final run 90.4-104.4 fps (GPU 8.52-10.03 ms, refl 1.51-1.77 ms; earlier
  feature run 106.6-120 fps). No console errors; 61/61 tests on `stress-tests`.

## M11: Material transparency with metallic/emission (feature branch)

- `feature/material-transparency` off `main` `94a8ae1`: alpha stays opacity
  for all materials; added materials 16 (translucent blue metal, alpha .45,
  metallic 1, roughness .16) and 17 (translucent warm emitter, alpha .45,
  emission ×1.4) plus two showcase spheres near the camera at `(-3.6, 2.7,
  7.1)` and `(3.6, 2.7, 7.1)` radius 0.62, and included 16/17 in
  `grid_mats = {0,1,5,6,7,15,13,14,16,17}`.
- Primary/direct shading already weighted diffuse/specular/emission and
  composite reflections/RC diffuse by `weight = trans*alpha`; fixed bounce
  sources in `src/web/rc.wgsl` and `src/web/refl.wgsl` to scale by opacity:
  `opacity * (emission + diffuse*(shadowed direct))`, so transparent
  emitters/metals do not over-feed indirect/reflected radiance. Single-hit
  bounce approximation stays (no continuation through the shell).
- Measured default scene after load (one visible tab): 88.5-99.5 fps, total
  GPU 9.04-10.94 ms (reflect 1.57-1.77, RC 1.51-1.77, primary 2.29-2.69,
  shadow 2.29-3.01, comp 0.46-0.59). Host tests 56/56; no console errors,
  `shaderLog` empty; screenshot shows the showcase translucent blue metal
  sphere (left) and translucent coral emitter sphere (right) with grid
  objects visible through them, plus 16/17 in the grid.
- Stress material diversity is handled on a separate `stress-tests` branch
  (`feature/stress-material-diversity`).

## M12: Stress material diversity (stress-tests branch)

- `src/stress.zig` and `src/rc3dstress.zig` use the full 18-material palette
  (translucent colors, steel/gold/metallic, glossy ceramic, emissive orbs,
  translucent metal 16, translucent emitter 17) and
  `grid_mats = {0,1,5,6,7,15,13,14,16,17}`.
- `src/rc3dstress/rc.wgsl`: emission from `material.emission`, diffuse
  `albedo*(1-metallic)`, opacity-scaled bounce source, diffuse+opacity
  weighted resolve/reference resolve, emission-based hit counters.
  `src/rc3dstress/composite.wgsl` no longer adds a duplicate emission term
  (direct scene already includes it).
- Measured: `/stress/?n=8` 120 fps; n=32 overview 103.1-120 fps, closeup
  72.9-77.5 fps; `/rc3dstress/?scene=dim` 120 fps / GPU 7.14 ms;
  `?n=32&view=close` 58.1-65.3 fps / GPU 15.01 ms; ramp to n=32 completed
  (avg 97.9 fps, worst 15.2 ms, GPU 9.96 ms). Host tests 61/61; no console
  errors.
