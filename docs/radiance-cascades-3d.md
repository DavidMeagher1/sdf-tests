# Radiance Cascades 3D: screenspace probes with world-space intervals

Date: 2026-12-22
Branch: `stress-tests` (`feature/radiance-cascades` merged)

Note: the RC labs and RC3D stress page are built on `stress-tests`; `main`
now includes the app indirect integration (`src/web/rc.wgsl`,
`src/web/comp.wgsl`, app wiring) documented in "App integration" below, not
the standalone labs.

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

Scene and base renderer are the same as the `stress-tests` page plus RC
emitters: `n x n` grid of SDF objects (`n = 1..32`, 32x32 = 1024 objects +
floor + cuts, 3772 instructions with the 3 orbs), 1 directional + 3 orbiting
point lights, animated bobbing/cuts, full analytic primary via tile candidate
lists, sparse static floor + dynamic object bricks (1458 + 1254 bricks at
n=32, volume 212x32x212), half-res tinted cone shadows. The app shader renders
the scene to an offscreen `rgba16float` texture; a composite pass adds RC
result terms.

### Emitters and source modes

- Three moving emissive spheres (warm, cyan, green; radius 0.46/0.40/0.36)
  orbit above the centre of the grid, visible in closeup and as bright dots
  in overview. Materials 10..12 are emitter albedos; `rc.wgsl` adds
  `EMIT_STRENGTH (1.5) * albedo` as emission on bounce hits, and `resolveMain`
  writes the layer-0 emission term for the composite so emitters glow in
  final/direct views without modifying the app shader.
- Optional `?emit=N` (0..64) deterministically turns N grid objects emissive
  (cycling warm/cyan/green) to stress transport with many emitters spread
  across the 1k grid.
- Source modes (`?src=both|emitters|lights`, key `X`): bounce-hit source
  radiance = lights + emission (both, default), emission only, or lights only.
  This isolates emitter-driven GI from the 4-light bounce.

### Scene presets: grid and dim gallery, fly camera

- Default `scene=grid` is the stress grid described below (unchanged
  behaviour, aside from display tonemap/gamma in the composite).
- `?scene=dim` builds a dimly lit gallery with the same `n x n` object count
  (default `n=10` = 100 objects, `?n=` up to 32): objects are lifted into
  layered 3D clusters (`y` offset wave 0..2.6) above a larger floor, direct
  lights are scaled by `?lights=` (default `0.06` vs 1.0 for grid), and 10
  emissive orbs (3 hero orbs + 7 drifting orbs scattered through the volume)
  provide most of the lighting via RC indirect. Default camera starts inside
  the object cloud edge looking across it. `emit=N` works here too.
- `rc3dstress` uses the shared camera controls in a new first-person **fly**
  mode (`src/web/camera_controls.js` option `{ fly: true }`): drag looks,
  `WASD` flies along the view direction, `Q/E` moves down/up, `Shift` is 2.5x
  speed, wheel moves forward/back, `R` resets to the preset camera. Existing
  app/stress pages still use the default orbit controls unchanged.
- Composite writes linear radiance directly to the canvas with no tone
  mapping (same as the original stress page; values clamp at 0-1). The dim
  gallery is therefore dark and saturated by default; use `?lights=` (e.g.
  `lights=0.15`) to raise the direct-light level. Validation compare still
  reads the raw linear buffers with its own exposure 1.6 display transform.
- Measured dim gallery at default `n=10` (100 objects, 450+363 bricks,
  volume 117x35x117): ~96-106 fps while flying, GPU ~6.5-7.5 ms (RC ~1.05-1.18
  ms: fill 0.33-0.39, merge 0.13, irr 0.13, resolve 0.46-0.52). Validation at
  frozen t=1.0, 256 spp indirect view: both-sources mean 3.21 / RMSE 6.84 /
  linear mean 0.0015; emitters-only mean 3.69 / RMSE 8.03 / linear mean 0.0013
  (counters 217,984 fill rays, 100,260 hits, 744 emitter hits, 2460 active
  probes). Emitters account for ~87% of the linear indirect energy there.

### RC wiring

- `rc.wgsl` reads the existing camera uniform, program, materials, volume
  brick atlas, tile/brick maps, packed G-buffer and hitCount as read-only
  inputs; one combined `rc_buf` holds cascades, probe data, probe irradiance,
  full-res indirect, layer-0 emission, reference indirect and reference
  accumulation (8 storage bindings total with the counters buffer).
- `probePrepMain` places cascade probes on the G-buffer layer 0 surface.
- `fillMain` traces each probe's world-space interval against the **sparse
  brick atlas**: empty cells are jumped by cell-boundary intersection, occupied
  cells are sphere-traced with their trilinear brick SDF; the analytic
  gradient comes from the same 8 corner values, and material from the nearest
  brick sample.
- Bounce-hit direct light is **unshadowed** for both RC and reference (the
  direct shadowed lighting remains full-quality in the existing app-shader
  primary/shadow pipeline). Both RC and reference use the same brick tracer
  and source model, so the comparison isolates cascade transport error from
  brick-field approximation; indirect is layer 0 only (translucent layers do
  not receive separate RC indirect).

### Validation: brick-space reference, compare, counters

- `refMain` accumulates a progressive brute-force reference for the indirect
  term: cosine-weighted hemisphere samples from each G-buffer layer-0 surface,
  traced against the same sparse brick atlas with the same source mode,
  accumulated in f32 up to 256 spp (4 spp/frame while paused). `refResolveMain`
  writes `albedo * reference_irradiance`, the same units as the RC indirect
  buffer.
- View modes (`V` / `?rview=`): `final` (scene + emission + RC indirect),
  `indirect`, `direct` (scene + emission), `ref final`, `ref indirect`,
  `diff` (`8 * |RC - ref|`). Entering reference views auto-pauses; `Space`
  toggles pause, `B` toggles reference accumulation, `M` runs `compare()`.
- `compare()` reads back the RC indirect and reference indirect buffers and
  reports display-referred mean abs diff / RMSE / max (exposure 1.6,
  `1 - exp(-c)`, gamma 2.2, 0-255) plus raw linear mean abs diff, with worst
  pixels. URL `?mode=ref&paused=1&time=...` starts directly in validation mode.
- Optional counters (`?counters=1`, automatically on in reference mode) count
  valid fill rays, surface hits, emitter hits and active probes via atomics in
  `fillMain`/`probePrepMain`; stats show them and GPU timestamps now report
  the RC pass breakdown (`prep`, `fill`, `merge`, `irr`, `resolve`) plus
  `ref` separately.

### Ramp-up safety

`?ramp=1` starts at `n=1` and steps
`[1, 2, 3, 4, 6, 8, 12, 16, 24, 32]` every `hold` ms (default 2500 ms),
rebuilding the scene between steps. It renders one frame per rAF (no burst
loop), logs each step's average fps, worst frame time and median GPU ms, and
halts + backs off to the previous safe `n` if a step falls below 16 fps, has a
frame slower than 250 ms, or has median GPU time above 45 ms. Reference mode
is paused, single-frame per rAF and only used on demand; it is never part of
the performance ramp.

### Performance measurements

720x480, scale 1, one visible tab, defaults (`w0=72,h0=48,az0=8,pol0=8,
levels=4,t0=1.0` -> 456,320 texels, 4,749 probes, ~7.3 MB cascade data +
16 MB output/reference sections), animated scene, emitters on.

Ramp overview (`?ramp=1&hold=1200`, one run per n):

| n | instr | bricks (static+dynamic) | avg fps | median GPU ms |
|---|---|---|---|---|
| 1 | 21 | 338+12 | 114.7 | 7.34 |
| 2 | 32 | 338+34 | 120.8 | 6.95 |
| 3 | 49 | 338+34 | 120.8 | 6.62 |
| 4 | 76 | 338+70 | 119.0 | 7.01 |
| 6 | 148 | 338+120 | 120.8 | 7.67 |
| 8 | 252 | 338+122 | 101.2 | 9.11 |
| 12 | 544 | 338+230 | 103.6 | 9.24 |
| 16 | 956 | 450+338 | 99.6 | 9.44 |
| 24 | 2128 | 882+722 | 101.8 | 9.31 |
| 32 | 3772 | 1458+1254 | 97.0 | 10.22 |

Ramp closeup (`?ramp=1&view=close&hold=1200`): n=1 117 fps / 6.4 ms,
n=3 121 / 6.6, n=8 100 / 9.1, n=12 90 / 10.6, n=16 83 / 12.1,
n=24 72 / 15.0, n=32 56.7 fps / 18.2 ms (worst frame 42 ms; no halt).

Fixed-spot checks at n=32 (defaults, animation playing):

| view | fps | GPU total | bake | primary | RC | shadow | scene | comp |
|---|---|---|---|---|---|---|---|---|
| overview | 96.5 | 9.83 ms | 0.72 | 2.23 | 1.25 | 4.00 | 1.44 | 0.20 |
| closeup | 63.7 | 17.10 ms | 0.72 | 6.49 | 1.70 | 5.57 | 2.42 | 0.20 |
| overview `emit=32` | 93.4 | 9.83 ms | 0.72 | 2.29 | 1.18 | 4.00 | 1.44 | 0.20 |

RC breakdown at overview n=32: prep 0.07, fill 0.46, merge 0.13, irr 0.13,
resolve 0.46 ms. At closeup: prep ~0.0, fill 0.52, merge 0.13, irr 0.39,
resolve 0.66 ms. RC transport still scales with RC texel count, not object
count: at 1024 SDFs + 3 moving emitters it adds ~1.3-1.7 ms of GPU work.
Adding emitters raised closeup total cost (primary +1.5 ms, scene +0.3 ms)
versus the pre-emitter harness; the closeup ramp average is 56.7 fps with
worst frame 42 ms, so closeup with RC is around 55-65 fps rather than the
60-70 fps of the 3D-lab-free stress page.

### Validation measurements

Frozen frame t=1.0, reference 256 spp, display-referred 0-255 (exposure 1.6,
tonemap, gamma 2.2), `rview=indirect`. Lower is better; linear mean abs diff
is on raw radiance.

| scene | view | src | emit= | mean | RMSE | max | linear mean | fill rays / hits / emitter hits / probes |
|---|---|---|---|---|---|---|---|---|
| n=8 | overview | both | 0 | 6.16 | 10.42 | 164.9 | 0.0066 | 285696 / 155148 / 1641 / 3193 |
| n=32 | overview | both | 0 | 7.36 | 15.49 | 158.3 | 0.0081 | 185088 / 105588 / 67 / 2070 |
| n=32 | closeup | both | 0 | 9.01 | 14.29 | 149.2 | 0.0130 | 344128 / 196906 / 1616 / 3836 |
| n=32 | overview | emitters | 0 | 0.93 | 4.11 | 199.6 | 0.0002 | 185088 / 105588 / 67 / 2070 |
| n=32 | closeup | emitters | 0 | 7.59 | 11.87 | 191.0 | 0.0022 | 344128 / 196906 / 1616 / 3836 |
| n=32 | overview | emitters | 16 | 1.28 | 5.49 | 244.2 | 0.0003 | 185088 / 105588 / 111 / 2070 |
| n=32 | closeup | emitters | 16 | 7.84 | 12.35 | 244.2 | 0.0024 | 344128 / 196906 / 1776 / 3836 |
| n=32 | overview | emitters | 32 | 1.36 | 6.00 | 244.2 | 0.0004 | 185088 / 105588 / 136 / 2070 |
| n=32 | closeup | emitters | 32 | 7.91 | 12.53 | 244.2 | 0.0024 | 344128 / 196906 / 1950 / 3836 |
| n=32 | overview | both | 0, az16xpol8 | 7.26 | 15.37 | 157.6 | 0.0080 | 370176 / 210949 / 129 / 2070 |
| n=32 | closeup | both | 0, az16xpol8 | 8.65 | 14.02 | 149.2 | 0.0125 | 688256 / 394029 / 3237 / 3836 |
| dim n=10 | overview | both | 0 | 3.21 | 6.84 | 214.7 | 0.0015 | 217984 / 100260 / 744 / 2460 |
| dim n=10 | overview | emitters | 0 | 3.69 | 8.03 | 239.7 | 0.0013 | 217984 / 100260 / 744 / 2460 |

Notes on the numbers:

- Fill rays are fewer than total texels because probes over background
  pixels are invalid and skipped (456,320 texels -> 185,088 valid overview
  rays, 344,128 closeup). Surface-hit counts (105k overview / 197k closeup)
  confirm the cascades are tracing into the 1k-object scene.
- Emitter hits are much higher in closeup (1616 with 3 orbs, 1776-1950 with
  16-32 grid emitters) than in overview (67-136): the small orbs subtend a
  small solid angle from overview probes and 64 directions per probe rarely
  land on them. This is a real under-sampling limit of the current angular
  resolution, visible as emitters contributing almost nothing in overview
  indirect-only validation (linear mean 0.0002-0.0004).
- Error is dominated by spatial blur from the 72x48 probe grid plus the 4x4
  probe-irradiance filter at object/edge frequencies, not by range truncation
  or angular resolution: raising levels to 5/6 left n=32 overview both-source
  error at ~7.4/255 (16-32 range), and doubling azimuth resolution (az16xpol8)
  only moved it 7.36 -> 7.26 (overview) and 9.01 -> 8.65 (closeup) at 2x RC
  texels/cost. Worst pixels are emissive/high-contrast edges; raw linear mean
  error is small (~0.008-0.013).
- The reference shares the sparse-brick tracer and unshadowed bounce source
  with RC, so these numbers isolate cascade transport (interval fill/merge,
  probe projection, spatial upsample) from brick-field coarseness.

No browser console errors at any ramp step or validation run for overview or
closeup. Host tests remain 60/60 (`zig build test`).

## App integration (merged to `main`; dim gallery main scene)

The app renderer runs the 3D screen-space probe RC as an indirect/ambient
addition on the dim gallery main scene. Existing primary visibility, 6-hit
G-buffer and tinted direct shadows are unchanged.

Files:

- `src/web/rc.wgsl`: app RC passes ported from `src/rc3dstress/rc.wgsl`:
  `probePrepMain` (layer-0 G-buffer probes) -> `fillMain` (sparse-brick interval
  tracing) -> `mergeMain` (cascade merge with dynamic uniform offsets) ->
  `probeIrrMain` (diffuse irradiance projection) -> `resolveMain` (full-res
  `rcInd` irradiance). Counters, stress source modes, emitters and the
  brute-force reference are removed from the app shader.
- `src/web/comp.wgsl`: full-screen composite. `lightMain` renders direct color
  to an offscreen `rgba16float` scene texture; the composite adds RC indirect
  for G-buffer layer 0 only: `weight * albedo * rcInd[pixel]`, then clamps
  linear output 0-1 (no tone mapping). Deeper translucent layers keep direct
  shading only.
- `src/web/index.js`: RC buffers/pipelines, composite pass, `?rc=0` A/B
  switch, `?lights=` direct light scale (default 0.25), RC config URL
  overrides (`w0,h0,az0,pol0,levels,t0`), optional timestamp queries, and
  `window.__fudum.info()` (fps, GPU pass timings, RC totals/meta). App
  bind-group layout 0..8 is unchanged; the offscreen composite path was chosen
  over adding a 9th storage binding to `lightMain` (WebGPU default limit is 8
  storage buffers per stage) and over touching shared stress shader layouts.
- `src/main.zig`: dim gallery main scene (10x10 floating grid, 100 objects +
  floor, moving cuts, 4 moving direct lights, default light scale 0.25,
  `_set_light_scale` export, fly camera start inside the cloud), RC
  config/layout (`src/rc3d.zig`), `_set_rc`, RC meta and totals exports,
  `buildRcLayout()` in `_init`. `src/test.rc3d.zig` added to
  `src/test.nat.zig`. `src/web/camera_controls.js` supplies `{fly:true}`
  controls; the app uses fly mode (drag look, WASD/QE fly, Shift fast, wheel
  forward/back, R reset).

Quality decisions:

- **Shadowed bounce source:** bounce-hit direct light uses the same sparse
  brick cone shadow test as the direct pass (`bounceConeTint`, 24 steps,
  per-light source-size sharpness, closest-occluder tint), so directly
  shadowed regions do not receive unshadowed bounce light. This differs from
  the stress/lab reference, whose bounce source is unshadowed; the lab
  validation numbers isolate RC transport, not this visibility term.
- **Layer-0 only:** probes read G-buffer layer 0; indirect is added to the
  first hit only.
- **Transport simplification:** RC treats the first brick-field hit as an
  opaque diffuse bounce with `diffuse * shadowed direct` plus emission; alpha/
  thin-shell layering remains in the direct pass. Emissive materials/orbs are
  present after the materials branch (10 orbs, materials 10-12); metallic
  diffuse is excluded and emission is added in direct shading. No
  multi-bounce, no temporal accumulation, no indirect specular yet.

Measured on the dim gallery app scene after the materials branch (n=10, 100
objects + floor + 10 emissive orbs, `?lights=0.15`, 720x480, scale 1, one
visible tab, GPU timestamps):

| state | fps | total GPU ms | rc ms | shadow ms | composite ms |
|---|---:|---:|---:|---:|---:|
| RC on (default) | 114.8-120 | 7.34-7.93 | 1.51-1.97 | 2.49-2.69 | 0.39-0.46 |
| RC off (`?rc=0`) | 120 | 5.44 | 0 | 2.42 | 0.07 |

Before emissive materials (dim gallery, `?lights=0.25`, no orbs): 110.9-114.1
fps, total GPU 8.00-8.45 ms; earlier single-sphere app scene: 120 fps cap,
6.62-7.08 ms. Direct material shading details: `docs/materials.md`.

Other checks: host tests 55/55 pass; no browser console errors at default,
`?lights=0.15/0.25/0.35`, `?rc=0`, non-default RC params
(`?w0=36&h0=24&levels=2&t0=0.5`) and `?scale=0.5`; fly movement (W) and reset
(R) verified in browser. Without emissive orbs the scene is darker and more
moody than the RC3D dim stress gallery (which got ~87% of its indirect from
emissive orbs); direct `?lights=` lifts the whole scene including RC input.
The RC3D stress harness and labs remain on `stress-tests` and are unaffected
because `lightMain` and its bind group layout are unchanged.

## Not done / next steps

- Emissive materials and material emission were added on the materials branch
  (`docs/materials.md`): the dim gallery now has the 10 emissive orbs again,
  emission is shaded directly and feeds RC bounce source, and materials carry
  metallic/roughness/specular/ior for the reflections branch. Metallic
  examples 13/14 are defined but not placed until reflections exist.
- Edge-pixel residual from the shadow lab (max ~104-167/255) is deferred to a
  separate feature branch.
- Indirect is layer-0 only and single bounce; multi-layer translucent indirect
  needs shell-aware transport (current RC bounce is albedo-only).
- Shadowed bounce source is implemented in the app shader but not yet
  validated against an independent brute-force shadowed source reference.
- Single diffuse bounce; no multi-bounce, no specular, no temporal
  reprojection (Split RC style) and no probe relocation / checkerboard
  classification.
- Cost in the app dim gallery is ~1.9-2.2 ms for RC at 456k texels plus
  ~0.4-0.5 ms composite, ~8.0-8.45 ms total GPU (111-114 fps); further levers:
  in-cascade interval extension, caching static probes, temporal reuse, and
  cheaper bounce-hit shadowing (currently 24-step cone per hit ray for 4
  lights).
- Direction parametrization and probe filtering (octahedral map, better
  hemisphere quadrature, per-pixel normal correction) remain the main quality
  levers.

## RC fill/resolve optimization (accepted 2026-12-22)

RC fill (`fillMain`) was the dominant RC bucket (2.8-3.2 ms on the stress hall,
1.6-1.8 ms gallery). Profiling by bypassing `sourceRadianceApp` showed the
interval trace itself was only ~0.5-0.9 ms; ~80% of fill was bounce-hit direct
shadowing (up to 6 lights x 24-step cone traces per hit).

Changes (`stress-tests` at `68fc615`, ported to `feature/window-mirror-test`
`721c24b` and `feature/mirror-improvements` `698a4a4`; the previously accepted
RC probe-irradiance direct quadrature is also ported there):

- `sourceRadianceApp`: exact early-out when diffuse color is zero
  (`metallic = 1`) -> returns `opacity * emission` without tracing any light
  shadows. This was the largest single win (fill 3.0 -> ~1.3 ms on stress
  default, gallery 1.7 -> ~1.3 ms).
- `traceIntervalBricks`: march with `sampleBrickField` (distance only) and
  compute the brick gradient only at a hit, instead of every step.
- `mergeMain`/`sampleProbeIrr`/`resolveMain`: precompute `fwd`/`tanHalf` once,
  reuse inverse tolerance squared, factor the 4x4 Gaussian into separable
  axis weights, and skip loading child normal/probe data for invalid probes.
- `fillMain`: skip below-horizon interval rays (`dot(dir, probe_normal) <= 0`)
  for all cascades. Diffuse probe irradiance only integrates the upper
  hemisphere; below-horizon rays only leaked through normal-edge blending.
  This was approved as an explicit small quality trade-off.
- A cascade-0-only version of the below-horizon skip (`dad98ff`) was verified
  bitwise identical at fixed time; the approved full hemisphere skip is
  `68fc615`.

Validation (720x480, scale 1, one visible tab, 3 samples, GPU timestamps):

| view | fps | total GPU ms | fill ms | rc ms |
|---|---:|---:|---:|---:|
| Gallery `/web/` | 109-120 | 7.47-8.32 | 0.66-0.79 | 1.31-1.57 |
| Stress n=3 default mirror | 111-120 | 7.27-7.67 | 0.92-1.05 | 2.03-2.10 |
| Stress n=3 back of room | 101-106 | 9.18-9.76 | 1.25-1.31 | 2.10-2.36 |
| Stress n=4 back of room | 95-98 | 9.83-9.96 | 1.18 | 2.03-2.10 |
| Stress n=5 default mirror | 110-119 | 8.13-8.19 | 0.98-1.05 | 1.97-2.10 |
| Stress n=5 back of room | 91-93 | 9.90-10.88 | 1.05-1.25 | 1.97-2.16 |

Mirrors room (`feature/window-mirror-test`): close-up 119.9-120 fps / total
6.75-7.27 ms / rc 2.16-2.36 ms (was 78-93 fps / 9.6-12.1 ms before RC work);
back view 120 fps / 6.88-7.21 ms / rc 1.97-2.03 ms. No console errors,
`shaderLog` empty.

Quality check at fixed animation time vs pre-optimization baseline:
- Full hemisphere skip: gallery mean abs 0.093/255 (max 24; 0.03% pixels
  >8/255), stress back mean abs 0.048/255 (max 18; 0.02% >8/255).
- Cascade-0-only skip: zero differing pixels on gallery and stress back.
- `rc3dstress` dim n=10 lab indirect vs reference (old bilinear lab path, not
  synced with app direct quadrature): mean 2.667 -> 2.862/255, RMSE 6.48 ->
  6.92; max 220.7 -> 236.8. The app path uses direct quadrature where the
  cascade-0 skip is exact.

Also pending from the shadow branch: `feature/cone-shadow-perf` (brick-cell
caching across cone-shadow steps) remains unmerged; the RC changes above do not
depend on it.
