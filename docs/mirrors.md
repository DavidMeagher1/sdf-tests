# Mirror improvements

Status: `feature/mirror-improvements` off `main` (`157a4c3`), not merged yet.
`feature/window-mirror-test` stacks on top of this branch (it adds the
`?scene=mirrors` test room).

## Problem

The reflection pass (`src/web/refl.wgsl`) shaded reflected hits with the RC
bounce source: `opacity * (emission + diffuse * shadowed direct)`. In a mirror
that made objects look unlit:

- diffuse-only means `metallic = 1` surfaces (mirror sphere, gold, steel) had
  zero radiance except emission, so they appeared as black silhouettes;
- multiplying by thin-shell opacity dimmed translucent objects (alpha 0.3/0.22)
  against the bright backdrop;
- no specular term meant no reflected highlights or mirror-on-mirror image;
- there was no ambient term, so surfaces facing away from lights went black.

## Change (in `src/web/refl.wgsl`)

- **`shadeHitRadiance`**: reflected hits now use the same direct PBR model as
  the primary deferred shade (`shader.wgsl` `shadeDeferred`,
  `docs/materials.md`): Lambert diffuse on `base * (1 - metallic)`, GGX direct
  specular with Schlick/Fresnel and Smith-Schlick visibility, cone-shadowed and
  tinted direct lights (24 sparse-brick steps, per-light source sizes), emission,
  and the 0.12 diffuse ambient. Hit radiance is no longer opacity-scaled. Same
  geometry/technique references as `docs/reflections.md` (single ray through
  the sparse-brick tracer, Karis `envBRDFApprox`).
- **Bounded world-space bounce loop** (`cd640ef`): every reflection ray is
  treated like a fresh camera ray. The loop runs up to `MAX_SPEC_BOUNCES = 3`
  specular bounces (the primary camera-to-mirror reflection is bounce 1):
  each ray does the alpha thin-shell trace (up to 6 surfaces, translucent
  layers do not consume a bounce), shades every hit with the full direct PBR
  model (`shadeHitRadiance`), and tracks the strongest specular child along the
  ray (`child_tp = throughput * trans * alpha * envBRDFApprox(F0, roughness,
  NdotV)`). After the ray finishes, that child becomes the next ray if its
  weight is at least `MIN_BOUNCE_WEIGHT = 0.05`, otherwise tracing stops.
  This replaces the old special-cased "opaque metals only" single extra ray,
  so curved mirrors/glass/ceramic can recurse up to the bounce budget. RC
  indirect is still not sampled at secondary hits: the app RC probes are
  screen-space snapshots anchored to primary G-buffer surfaces, not a
  world-space probe grid; a world-space RC lookup would need a probe layout
  change (documented limitation).
- Trace result now returns hit position/normal/material; shading happens in
  `reflMain`. RC bounce source in `src/web/rc.wgsl` is unchanged (still
  opacity-scaled diffuse+emission).
- **Alpha-aware hits (thin-shell)**: reflection rays composite up to
  `MAX_HITS` (6) surfaces front-to-back along the primary reflection ray, each
  weighted `trans * alpha` and accumulating `trans *= (1 - alpha)`, with the
  miss/end radiance from `skyRadiance(R)`. This matches the primary
  thin-shell transparency model (`docs/materials.md`). After compositing a
  translucent shell, the next trace passes through that material using the SDF
  depth and a small epsilon (`t += abs(d) + ALPHA_SKIP`, `ALPHA_SKIP = 0.02`)
  across its nearest surface, so thick/closed translucent solids (floor,
  spheres, tori) are counted once, the surface behind them shows through, and
  the pass-through cannot tunnel through nearby geometry. Second specular
  bounce is limited to layer 0, opaque hits (`alpha >= 0.99`).
- **Reflection contact accuracy**: the sparse brick volume now bakes at
  0.10 m target voxel (`src/main.zig` `setupVolume`, was 0.20 m), the
  reflection tracer hit epsilon is `HIT_EPS_BRICK = 0.035` (was 0.06), and the
  reflection-hit cone shadow starts at `p + n * 0.08` instead of `0.02`. With
  0.20 m voxels the brick field smeared ~0.1 m contact gaps (cube-floor 0.10,
  torus-floor 0.08) and blurred bevel normals/highlights; that drove the
  mottled/jagged contact artifacts seen on the reflected torus and ceramic cube.

## Contact and second-bounce artifacts (diagnosis, no object raising)

The reflected purple torus in `?scene=mirrors` first showed a jagged dark
purple band across its lower half plus a purple halo on the reflected floor;
the white ceramic cube showed a similar jagged band and speckles on its lower
bevel. Raising the torus was only a diagnostic, not the fix:

- Disabling the cone-shadow tint kept dark occlusion blocks; forcing opaque
  reflection hits smoothed the torus body but left the purple halo (the tinted
  cone shadow cast by the translucent torus).
- Disabling the second bounce made the reflected ceramic cube smooth: the cube
  band/speckles came from the dielectric second-bounce ray traced through the
  coarse brick field near the cube-floor contact. Limiting the second bounce
  to opaque metals removes that artifact and trims cost.
- Raising the brick resolution from 0.20 m to 0.10 m (plus the tighter hit
  epsilon and larger shadow start offset) fixed the torus contact mottle with
  the torus back at its original `y=0.32` above the floor, and cleaned up cube
  silhouettes and bevels. Host diagnostics (`src/test.reflect.zig`, below) show
  both the 0.10 m cube-floor and torus-floor contact midpoints stay at positive
  SDF (0.039 / 0.040 vs exact 0.050 / 0.040), coarse reflection hits average
  ~0.063 m positional error / ~3.1 deg normal error, and brick-vs-analytic cone
  shadow error on lit contact probes is 0.000 at both offsets.
- The 0.10 m voxel costs noticeable GPU time on the full-screen mirror view:
  mirrors refl/rc 4.65-5.44 / 7.47-8.72 ms vs 3.2-3.5 / 5.8-6.9 ms at 0.20 m
  (fps 50.9-57.5 vs 64-68); gallery refl 4.85-5.77 ms vs 4.39-5.18 ms with the
  old second bounce.

## Host test diagnostics (`src/test.reflect.zig`)

`zig build test` (59/59 on this branch, includes the new file in
`src/test.nat.zig`) prints `REFLECT ...` lines for a compact floor + ceramic
cube + translucent torus + point-light scene:

- `REFLECT voxel=... contact: cube(mid exact=.. brick=..) torus(mid ...) hits=...
  pos_err mean=.. max=.. normal_err_deg mean=.. max=.. mat_bad=.. miss_bad=..`
  - CPU model of the sparse-brick field (baked from the per-brick leaf lists),
    coarse reflection trace vs analytic scene SDF trace over 80x60 rays, at
    0.20 and 0.10 voxels.
- `REFLECT shadow voxel=.. offset=.. lit_probes=.. vis_brick_vs_analytic:
  mean_err=.. max_err=.. bad(>0.25)=..`
  - brick-field cone shadow vs analytic-SDF cone shadow on surface/contact
    probes, for shadow start offsets 0.02 and 0.08.
- `REFLECT alpha torus_rays=.. first_layer_torus=.. layers_composited=..
  comp_err_vs_expected mean=.. max=..`
  - alpha continuation over rays whose exact first hit is the translucent
    torus: verifies one shell layer (0.45 torus) followed by floor (0.55) and
    matches the expected composite weight/radiance.

The CPU test file also carries all primitive/op SDF evaluation and the brick
trilinear sampler so it can be extended for future reflection work (glossy
lobes, contact refinement, more lights).

## Measured (720x480, scale 1, one visible tab)

Final state (0.10 m voxels, `HIT_EPS_BRICK = 0.035`, shadow start 0.08,
second bounce opaque metals only, alpha-aware thin-shell rays):

- Default gallery `/web/` (`?lights=0.15`, RC on, reflections on), 5 samples
  800 ms apart: 66.6-76.0 fps, total GPU 12.91-15.40 ms, refl 4.85-5.77 ms,
  rc 1.70-2.23 ms. Before alpha-aware (hit PBR + 2nd bounce only):
  81.5-95.1 fps, total GPU 9.83-11.60 ms, refl 2.23-2.75 ms. The translucent
  floor and many translucent shells in the gallery add roughly 2 ms to `refl`.
- Mirrors test scene at the console-captured camera
  `pos=(0, 2.69983, -3.52107)`, `target=(0, 2.66115, -4.52032)` (whole view
  is the mirror surface), 4 samples: 50.9-57.5 fps, total GPU 17.24-20.19 ms,
  refl 4.65-5.44 ms, rc 7.47-8.72 ms. Before alpha-aware: 71-74 fps, refl
  1.90-2.42 ms. With 0.20 m voxels and the old second bounce (torus lifted
  only as a diagnostic) the mirrors scene ran 64-68 fps, refl 3.2-3.5 ms,
  rc 5.8-6.9 ms; the 0.10 m volume adds roughly 1.5 ms to `refl` and
  1.5-2 ms to RC on this full-screen-mirror view.
  Reflected translucent objects (orange sphere, glass sphere, window panes,
  torus) blend with what is behind them; the ceramic cube and gold/mirror
  spheres are smooth and lit with the torus back at `y=0.32`.
- A naive alpha version without the interior pass-through (and second bounce
  for every layer) rendered translucent shells nearly opaque from repeated
  interior hits and cost more: gallery refl 4.85-6.42 ms (61.3-75.6 fps).
- Host tests: `zig build test` passes (59/59 including the three new
  `test.reflect.zig` tests).
- Browser console: no errors; `shaderLog` empty.

### Bounce loop (`cd640ef`)

- Mirrors close camera (whole view mirror), 4 samples: 43.5-52.1 fps, total
  GPU 20.32-22.61 ms, refl 7.08-8.45 ms, rc 7.14-8.32 ms. Single-bounce
  baseline was 50.9-57.5 fps, total 17.24-20.19 ms, refl 4.65-5.44 ms.
- Gallery default, 5 samples: 51.2-58.7 fps, total GPU 15.99-17.24 ms, refl
  8.39-9.24 ms, rc 1.70-1.97 ms. Before the bounce loop: 66.6-76.0 fps, refl
  4.85-5.77 ms. Dielectric glossy surfaces (F0 0.04-0.13) also spawn bounces
  above the 0.05 threshold, so most of the scene pays the extra ray/shading.
- Visual check with the bounce loop: reflected ceramic cube is smooth at the
  0.10 m voxel / hit epsilon 0.035 / shadow offset 0.08 settings (the old
  dielectric-bounce contact speckles do not return); mirror sphere and gold
  sphere now show nested reflected reflections.

### Importance gate + reflection resolution (`4b8c293`, `17c7e60`, `6641adb`)

Following `docs/reflections-perf-research.md` §3A/B, structure changes:

- Receiver importance gate (`REFL_IMPORTANCE_MIN = 0.012`) skips tracing for
  matte/low-F0 receivers and returns `fenv * skyRadiance(R)`; per-hit weight
  below `HIT_SHADE_MIN = 0.006` skips full direct shading.
- Reflection pass resolution: first half-res (`17c7e60`), then accepted
  quarter-res (`6641adb`, one ray per 4x4 block, top-left receiver) into a
  quarter-size `reflBuf`; `comp.wgsl` does a receiver-aware 4-tap bilateral
  resolve at full res. Explicit product trade-off ("good enough but fast",
  user chose quarter over half and 1/8; 1/8 too blurry with little gain).
  Geometry/primary/shadow/RC/composite stay full res; mirror detail is softer
  than half-res.

Measured (720x480, scale 1, one tab; stress-tests has RC probe-irradiance
quadrature `f0d0bc8` merged, quarter-res `0308da7`)

| scene | half-res (before RC quadrature) | quarter-res (`0308da7`) |
|---|---|---|
| gallery `/web/` | 73.5-77.2 fps, total 11.7-12.9 ms, refl 3.4-3.9 ms | 76.3-98.2 fps, total 9.5-11.0 ms, refl 1.4-1.7 ms |
| stress n=3 default mirror | 63.9-76.9 fps, total 12.5-15.0 ms, refl 3.1-3.3 ms | 64.2-84.5 fps, total 11.5-15.8 ms, refl 1.7-2.3 ms |
| stress n=3 back of room | 67.4-70.0 fps, total 13.8-14.0 ms, refl 2.8-2.9 ms | 63.9-78.7 fps, total 12.5-13.7 ms, refl 1.4-1.6 ms |

- Quarter-res trade-off: mirror reflections visibly softer than half-res, but
  acceptable; 1/8-res (experiment branch `101d4aa`, unmerged) reached gallery
  90.7-95.8 fps / refl ~1.0 ms but reflections are blurry/blocky and stress
  views still limited by RC/shadow.
- Separate unmerged quality-neutral branch `feature/cone-shadow-perf`
  (`10cce49`, brick-cell caching) measured gallery 79-88.7 fps / total
  10.5-11.8 ms / refl 2.6-3.0, stress default 61-78.7 fps, back 67.5-72.7.
- Visual check: gallery/stress screenshots at quarter-res acceptable; no
  console errors; `shaderLog` empty; 64/64 host tests pass.
- Next levers if 90 fps is required on stress mirror views: RC fill (2.6-5 ms)
  and shadow (~2.4-3.4 ms) restructuring; proposals need approval first.

## Limitations

- Up to 3 specular bounces per reflection pixel (`MAX_SPEC_BOUNCES = 3`,
  primary reflection included; child weight cutoff 0.05); translucent layers
  along a ray chain up to 6 surfaces deep and do not count as bounces. WGSL
  has no recursion, so the loop unrolls the path iteratively and follows only
  the strongest specular child per bounce (single-path, not a full BSDF
  branch).
- No RC indirect at secondary hits yet (RC probes are screen-space anchored).
  Direct shading + emission + 0.12 diffuse ambient are evaluated at every
  bounce with brick cone shadows.
- Brick resolution is still 0.10 m (limited by `BRICK_MAP_CELLS` / `MAX_DIM`):
  sub-0.1 m contacts (like the 0.08 m torus-floor gap) are close to the
  resolve limit; moving contacts or smaller objects need either finer bricks
  or analytic per-hit refinement (a brick-cell leaf SDF refinement prototype
  fixed contact exactly but cost 8+ ms in `refl` due to register pressure).
- Thin-shell continuation passes through all hits of the just-composited
  material along the continuation ray (so collinear same-material shells, e.g.
  two panes of the same glass material directly behind each other, are passed
  through as one). Alpha blend is front-to-back weight only; no
  refraction/tint of the transmitted ray.
- Reflection-hit direct lighting uses the brick cone shadow trace (24 steps)
  with thin-shell shadow tint; contact-region shadow tint is still soft/coarse
  compared with the primary screen-space shadow map.
- Secondary specular uses `shadeHitRadiance` with cone shadows (no shadow map)
  and the same GGX model as primary; very low roughness highlights can still
  alias/firefly like the primary pass.
- Feature branches remain unmerged on request (`feature/mirror-improvements`,
  with `feature/window-mirror-test` stacked on top); do not merge with `main`.
