# Radiance Cascades 3D: screenspace probes with world-space intervals

Date: 2026-12-22
Branch: `feature/radiance-cascades`

Standalone 3D lab that extends the 2D Flatland prototype to a real 3D scene:
screen-space surface probes storing world-space radiance intervals as
`(radiance.rgb, transparency)` over full-sphere latitude/longitude directions.
It is still separate from the app renderer (`src/web/shader.wgsl`,
`src/web/index.js`) and does not touch primary visibility, the G-buffer path,
or tinted shadows.

References:

- Alexander Sannikov, *Radiance Cascades*, section "Screen space probes with
  world space radiance intervals" (`Raikiri/RadianceCascadesPaper`): probes on
  the depth buffer with octahedral/directional radiance intervals, bilateral
  spatial interpolation, bilinear directional interpolation, world-space
  interval tracing, diffuse irradiance by merging cascades onto cascade 0.
- Rouli Freeman, Alexander Sannikov, Adrian Margel, *Holographic Radiance
  Cascades for 2D Global Illumination*, arXiv:2505.02041: combining short
  radiance intervals, cascade scaling `dp ~ 2^i`, `t_i ~ 2^i`.
- Rouli Freeman, Alexander Sannikov, James Pitt-Francis, *Split Radiance
  Cascades: Real-Time Global Illumination via Sparse Radiance Probes*,
  arXiv:2607.20384: 3D world-space probes / ray splitting / temporal reuse
  (future direction, not implemented here).

## What is implemented

Page: `zig-out/cascades3d/` (built from `src/cascades3d.zig`,
`src/cascades3d/shader.wgsl`, `src/cascades3d/index.js`,
`src/cascades3d/index.html`). Layout math is in `src/rc3d.zig`, covered by
`src/test.rc3d.zig`.

Scene (10 primitives, analytic SDF): room with floor, back wall and left wall
(open right/front for sun), a large red sphere with an animated teal spherical
cut on its surface, a sage-teal rounded box, a yellow rounded box, a violet
sphere, and two moving emissive orbs (warm and cyan). Directional sun with
SDF shadowing + emission form the direct source field; cascades supply one
diffuse bounce. Camera: fixed perspective, position `(0.2, 2.9, 5.4)`,
target `(0.0, 0.95, -0.4)`, 52 degree vertical FOV.

### Cascade layout

- Cascade `i` uses a screen-probe grid that halves in each screen axis per
  cascade (fixed lattice origin `0.5 * step0`, `+2` padding probes per axis so
  parent probes sample child probes at exact `(ix/2, iy/2)` coordinates).
- Angular grid is latitude/longitude `az x pol`; each cascade doubles one
  axis, alternating azimuth and polar (`double_az`), so directions double per
  cascade and total memory halves per cascade (bounded by ~2x cascade 0 like
  the 2D layout).
- Cascade 0 covers `[0, t0]`; cascade `i > 0` covers
  `[2^(i-1) t0, 2^i t0]`. Merge front-to-back:
  `L[a,c] = L[a,b] + beta[a,b] L[b,c]`, `beta[a,c] = beta[a,b] beta[b,c]`.

Default layout (`Config` in `src/rc3d.zig`, URL-overridable):

| parameter | value | notes |
|---|---|---|
| `w0 x h0` | 72 x 48 probes | 10 px probe spacing; 8 px at `w0=90&h0=60` |
| `az0 x pol0` | 8 x 8 | 64 full-sphere directions in cascade 0 |
| `levels` | 4 | intervals cover out to 8.0 world |
| `t0` | 1.0 | cascade 0 covers `[0, 1.0]` |
| texels / probes | 456,320 / 4,749 | vec4f cascades, ~7.3 MB |

### WebGPU passes

1. `primaryMain` (full-res 720x480, 8x8): analytic SDF raymarch along camera
   rays into a packed G-buffer (`pos.xyz + hit`, `normal.xyz + material`).
2. `probePrepMain`: snaps every probe of every cascade to its screen pixel and
   copies the G-buffer surface position/normal; background probes are marked
   invalid and stay transparent in the cascades.
3. `fillMain`: one thread per cascade texel. Traces the probe's world-space
   interval `[t0, t1]` against the full 3D SDF along its direction (ray
   starts `pos + normal * 0.004`), evaluating emission + shadowed sun source
   radiance on hit, transparent `(0, alpha 1)` on miss. Because probes are
   screen-space but interval rays are world-space, offscreen emitters and
   occluded geometry still contribute to visible probes.
4. `mergeMain` (one dispatch per cascade high to low): merges child cascade
   `i+1` into parent `i` in place. Child probes are sampled bilinearly at
   `(ix/2, iy/2)` with depth/normal similarity weights (tolerance scales with
   depth and view obliquity), and child directions are averaged in pairs
   (azimuth pair or polar pair, whichever axis doubled). Opaque parent texels
   skip the child lookup.
5. `probeIrrMain`: projects merged cascade 0 at every cascade-0 probe onto
   diffuse irradiance-ratio `(1/pi) * integral L(w) max(cos(w - n), 0) dOmega`
   using a 16x8 sub-grid with solid-angle weights (latitude/longitude bins are
   not equal solid angle) and bilinear angular reconstruction between the 64
   stored directions.
6. `resolveMain` (full-res): direct source radiance at the G-buffer surface +
   albedo x indirect. Indirect is a 4x4 probe-neighborhood sample with a
   Gaussian spatial kernel (sigma 0.9 probe cells) times depth/normal
   similarity, falling back to plain spatial weights when all similarity
   weights vanish. Views: final / indirect / direct.
7. `refMain` + `refResolveMain`: progressive brute-force reference for a
   frozen frame. Cosine-weighted hemisphere samples (R2 quasi-random sequence
   with per-pixel rotation), one SDF first-hit ray per sample, source radiance
   at hit, accumulated in f32 until 512 spp (4 spp/frame, ~1-2 s paused).
8. `pixelMain`: full-screen triangle, reads outRc or outRef, exposure 1.6,
   `1 - exp(-c)` tonemap, gamma 2.2.

Uniforms: dynamic-offset 256-byte slots for the 160-byte `Globals` (slot 0
globals, slots 1..levels-1 merge cascade ids). Scene data (16 primitives,
10 materials, 8 cascade metas, 1600 bytes) is one static uniform buffer.
Storage buffers stay at 7 for compute and 2 read-only for the fragment stage.
GPU timestamps (when `timestamp-query` is available) report primary / prep /
fill / merge / irr / resolve / reference / render ms.

### Controls and URL parameters

- Space: pause/resume; G: cascades/reference (entering reference auto-pauses
  to accumulate); V: final / indirect / direct; M: readback compare.
- URL: `mode=ref`, `view=final|indirect|direct`, `paused=1`, `time=<s>`,
  `w0`, `h0`, `az0`, `pol0`, `levels`, `t0`, `exposure`.
- `window.__rc` exposes `state`, `setMode`, `setView`, `setPause`, `setTime`,
  `compare()`, `info()` for browser automation.

## Measurements

Conditions: 720x480, scale 1, one visible tab, default config above,
reference 512 spp frozen frame, display-referred 0-255 (exposure 1.6,
tonemap, gamma 2.2).

At t = 1.0 s (cascades vs reference):

| view | mean abs diff | RMSE | max abs diff |
|---|---|---|---|
| direct (sanity check) | 0.000 | 0.000 | 0.0 |
| indirect only | 5.31 | 7.16 | 106.3 |
| final (direct + 1 bounce) | 1.72 | 2.93 | 106.3 |

At t = 3.5 s: final mean abs diff 1.73, RMSE 2.97, max 106.3. Largest errors
are at silhouettes and contact shadow boundaries.

Cost (playing, animated scene, 120 fps vsync cap):

- fps: ~118 fps.
- GPU timestamps (median of 16 samples, 4.33-7.93 ms range): total 5.83 ms =
  primary 1.11, prep ~0.0, fill 2.56, merge 0.26, irr 0.79, resolve 0.98,
  render 0.13. Timestamps are quantized and fluctuate with GPU state.
- Reference accumulation adds roughly 0.7-1.3 ms/frame while converging.

Host tests: 60/60 pass (`zig build test`), including 5 new 3D layout tests.
No browser console errors. App and stress pages unchanged (stress n=8 still
~114 fps, no console errors).

### Config exploration (indirect view mean / final mean in 0-255 units)

| config | texels | indirect mean | final mean | notes |
|---|---|---|---|---|
| levels=6, t0=0.25, w=90x60, az8 x pol4 | 394,624 | 7.93 | 2.69 | initial layout; blotchy probe irradiance |
| levels=4, t0=1.0, az8 x pol4 | 349,568 | 6.19 | 1.72 | fewer levels + larger base interval better and cheaper |
| levels=4, t0=1.0, az8 x pol8, w=72x48 | 456,320 | 5.31 | 1.71 | chosen default |
| levels=4, t0=1.0, az8 x pol8, w=90x60 | 699,136 | 4.51 | 1.41 | better quality, ~2 ms more fill |
| levels=4, t0=1.0, az8 x pol8, w=60x40 | 324,992 | 6.28 | 2.00 | cheapest usable; visibly softer |
| levels=4, t0=1.0, az16 x pol8, w=90x60 | 1,398,272 | 4.36 | - | diminishing returns at 2x cost |
| levels=7, t0=0.125, w=90x60, az8 x pol4 | 419,200 | 23.48 | 7.16 | too many cascades / base interval too short |

Rows marked with `w=60x40`, `az16 x pol8` and the `levels=7` row were measured
before the 4x4 probe filter was added; the filter improved the other rows by
0.3-0.5 units, so the relative comparison stands.

## Findings and trade-offs

- **Angular aliasing dominates, not spatial resolution.** With 32 full-sphere
  directions (8x4) each probe's hemisphere estimate varies visibly between
  neighbors, producing 8-10 px blotches on walls. Raising polar resolution to
  8 and then azimuth to 16 reduced the error much more than doubling probe
  density (`w0=180` at az8 x pol4 did not help: indirect 6.31 vs 6.19 at
  half the resolution). The chosen default uses 64 directions at 10 px probe
  spacing. A 4x4 spatial-depth/normal bilateral probe filter (previously a
  2x2 bilinear tap) reduced blotchiness and clipped error by ~0.3-0.5 units.
- **Larger base interval + fewer cascades wins here.** `t0=1.0` with 4
  cascades beat `t0=0.25` with 6 cascades in both error and cost. Pushing the
  other way (`t0=0.125`, 7 cascades) got much worse (indirect 23.5): coarse
  cascades at small intervals are spatially undersampled (penumbra condition).
- **Latitude/longitude direction bins are not equal solid angle.** Irradiance
  integration uses per-bin solid-angle weights on a 16x8 sub-grid and clamps
  the polar interpolation at the poles. An octahedral or cube-sphere
  parametrization would sample more uniformly and is the natural next
  improvement.
- **Stability fixes found while building this:** WGSL reserves `meta` (field
  renamed `chains`); bilateral probe tolerances must scale with view
  obliquity (`1 / |dot(view, normal)|`) or valid probes on grazing walls get
  rejected; a fixed lattice origin across cascades is required for exact
  `(ix/2, iy/2)` child sampling (locked by a host test).
- **Remaining visible artifact:** the indirect-only debug view still shows
  lumpy colored glow patches on walls around the small emissive orbs, because
  each probe only samples 64 discrete directions and small emitters fall
  between direction bins. In the final view (direct sun dominates) the result
  reads as soft colored bounce and is close to the reference (mean ~1.7/255,
  RMSE ~2.9), but it is an approximation, not converged GI.

## Stress harness (1k SDFs)

Page: `zig-out/rc3dstress/`, built from `src/rc3dstress.zig` and
`src/rc3dstress/` (`rc.wgsl`, `composite.wgsl`, `index.js`, `index.html`).
It reuses the existing stress scene/acceleration modules (`src/sdf.zig`,
`src/encode.zig`, `src/tiles.zig`, `src/bricks.zig`), the unchanged app shader
`src/web/shader.wgsl`, shared `src/web/camera_controls.js`, and the RC layout
from `src/rc3d.zig`. The original stress files are untouched.

Scene and base renderer are the same as the `stress-tests` page: `n x n`
grid of SDF objects (`n = 1..32`, 32x32 = 1024 objects + floor + cuts, 3763
instructions at n=32), 1 directional + 3 orbiting point lights, animated
bobbing/cuts, full analytic primary via tile candidate lists, sparse static
floor + dynamic object bricks (1458 + 1249 bricks at n=32, volume 212x22x212),
half-res tinted cone shadows. The app shader renders the scene to an offscreen
`rgba16float` texture; a composite pass adds the RC indirect buffer
(`final = scene + indirect`, plus `indirect` and `scene` debug views).

### RC wiring

- `rc.wgsl` reads the existing camera uniform, program, materials, volume
  brick atlas, tile/brick maps, packed G-buffer and hitCount as read-only
  inputs; one combined `rc_buf` holds cascades, probe data, probe irradiance
  and full-res indirect output (7 storage buffers total for compute).
- `probePrepMain` places cascade probes on the G-buffer layer 0 surface.
- `fillMain` traces each probe's world-space interval against the **sparse
  brick atlas**: empty cells are jumped by cell-boundary intersection, occupied
  cells are sphere-traced with their trilinear brick SDF; the analytic
  gradient comes from the same 8 corner values, and material from the nearest
  brick sample.
- Bounce-hit source radiance is albedo x directional/point light sum with
  range attenuation, **without per-hit shadow occlusion**; shadowed direct
  lighting remains full-quality in the existing app-shader primary/shadow
  pipeline. This isolates RC transport cost on the 1k-SDF scene; indirect
  therefore is not a quality reference and can leak into directly shadowed
  areas.
- Indirect is resolved on G-buffer layer 0 (translucent layers do not receive
  separate RC indirect) and added on top of the existing composed scene.

Defaults (URL-overridable): `w0=72, h0=48, az0=8, pol0=8, levels=4, t0=1.0`
(456,320 texels, 4,749 probes, 4 cascades, ~7.3 MB RC buffer). Parameters:
`?n=1..32`, `?view=close`, `?scale=` (diagnostic), `?rc=0`, `?rview=indirect|direct`,
`?w0,h0,az0,pol0,levels,t0`, and `?ramp=1&hold=ms`. Keys: `G` RC on/off,
`V` final/indirect/direct, shared camera controls.

### Ramp-up safety

`?ramp=1` starts at `n=1` and steps
`[1, 2, 3, 4, 6, 8, 12, 16, 24, 32]` every `hold` ms (default 2500 ms),
rebuilding the scene between steps. It renders one frame per rAF (no burst
loop), logs each step's average fps, worst frame time and median GPU ms, and
halts + backs off to the previous safe `n` if a step falls below 16 fps, has a
frame slower than 250 ms, or has median GPU time above 45 ms. All stress runs
below used this ramp (or loaded an already-measured safe `?n=32`).

### Measurements

720x480, scale 1, one visible tab, defaults above, animated scene.

Ramp overview (`?ramp=1&hold=1300`, one run per n):

| n | instr | bricks (static+dynamic) | avg fps | median GPU ms |
|---|---|---|---|---|
| 1 | 12 | 338+2 | 112.1 | 7.08 |
| 2 | 23 | 338+17 | 120.8 | 6.16 |
| 3 | 40 | 338+16 | 120.8 | 6.42 |
| 4 | 67 | 338+49 | 120.8 | 6.82 |
| 6 | 139 | 338+97 | 120.8 | 8.00 |
| 8 | 243 | 338+97 | 98.7 | 9.90 |
| 12 | 535 | 338+211 | 104.2 | 8.85 |
| 16 | 947 | 450+337 | 113.6 | 8.19 |
| 24 | 2119 | 882+721 | 105.6 | 8.78 |
| 32 | 3763 | 1458+1249 | 96.3 | 10.09 |

Ramp closeup (`?ramp=1&view=close&hold=1200`): n=1 114 fps / 6.2 ms,
n=3 120 fps / 7.0 ms, n=8 107 fps / 8.7 ms, n=16 77 fps / 13.2 ms,
n=24 66 fps / 15.9 ms, n=32 60.0 fps / 17.1 ms (worst frame 36 ms; no halt).

Fixed-spot checks with defaults at n=32:

| view | fps | GPU total | bake | primary | RC | shadow | scene | comp |
|---|---|---|---|---|---|---|---|---|
| overview | 99.8 | 9.90 ms | 0.85 | 2.42 | 1.18 | 3.87 | 1.44 | 0.13 |
| closeup | 67.8 | 16.78 ms | 0.79 | 6.49 | 1.57 | 5.57 | 2.23 | 0.13 |

RC pass cost vs RC texels at n=32 overview: 106,560 texels
(`48x32, 8x4`) ~0.7-0.8 ms; 228,160 texels (`72x48, 8x4`) ~0.9-1.0 ms;
456,320 texels (`72x48, 8x8`, default) ~1.2 ms overview / ~1.6-1.7 ms
closeup. RC transport scales with RC texel count, not object count: even at
1024 SDFs it adds roughly 1-2 ms because fill rays traverse the sparse brick
atlas with empty-cell jumps and bounce-hit shading is a cheap unshadowed
4-light sum. Existing bake/primary/shadow/scene costs dominate total GPU time;
`scene + comp` adds about 1.6-2.4 ms versus the original direct-to-canvas
stress render because the app shader now renders to an offscreen texture.

No browser console errors at any ramp step for overview or closeup. Host
tests remain 60/60 (`zig build test`).

## Not done / next steps toward app integration

- Not wired into the app renderer or `lightMain`; primary visibility, the
  6-hit G-buffer and tinted direct shadows are untouched. This remains an
  indirect-GI/ambient addition direction.
- Single diffuse bounce from emission + sun source only; no multi-bounce, no
  specular, no temporal reprojection (Split RC style) and no probe relocation
  / checkerboard classification.
- Cost is acceptable for a lab (~5.8 ms GPU at default) but heavy relative to
  the app's current budget. Next cost levers: in-cascade interval extension
  (trace short then double via shift+merge), fewer/half-res fill rays or
  hierarchical fill against the existing sparse brick SDF instead of analytic
  scene evaluation, caching static probes, and temporal reuse.
- Direction parametrization and probe filtering (octahedral map, better
  hemisphere quadrature, per-pixel normal correction) are the main quality
  levers before considering a main-renderer integration.
