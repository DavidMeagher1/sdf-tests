# Radiance Cascades: 2D lab notes

Date: 2026-12-22
Branch: `stress-tests` (`feature/radiance-cascades` merged)

Note: on `main` this document is a research record only. The 2D RC lab page is
built on `stress-tests`, not on `main`.

This is the first prototype on the Radiance Cascades track. It is a standalone
2D (Flatland) lab page, separate from the app renderer and the stress page, used
to validate the interval/merge math against a brute-force reference and to
measure single-shot cost before considering any 3D/screenspace integration.

References used:

- Alexander Sannikov, *Radiance Cascades: A Novel Approach to Calculating
  Global Illumination [WIP]*, `Raikiri/RadianceCascadesPaper` (Flatland
  scaling, radiance intervals, merge/shift/extend equations, cascade merging
  for diffuse irradiance).
- Rouli Freeman, Alexander Sannikov, Adrian Margel, *Holographic Radiance
  Cascades for 2D Global Illumination*, arXiv:2505.02041 (single-shot 2D RC
  cost/quality reference; interval combination instead of long ray marches).
- Rouli Freeman, Alexander Sannikov, James Pitt-Francis, *Split Radiance
  Cascades: Real-Time Global Illumination via Sparse Radiance Probes*,
  arXiv:2607.20384 (3D world-space probes, temporal accumulation; future work,
  not implemented here).
- Earlier SDF/lighting references in `docs/bvh-research.md`.

## What is implemented

Page: `zig-out/cascades/` (built from `src/cascades.zig`,
`src/cascades/shader.wgsl`, `src/cascades/index.js`, `src/cascades/index.html`).
Layout math lives in `src/rc.zig` and is covered by `src/test.rc.zig`.

Scene: a 2D SDF room (enclosed floor + side walls, open top for a directional
sun) with diffuse circles, rounded boxes, a red pillar with a moving circular
cut, and three moving emissive orbs (warm, cyan, green). Materials are albedo
plus emission. Direct source radiance is emission + shadowed Lambertian sun;
the cascades supply one diffuse bounce from that source field.

### Cascade data structure

Flatland radiance intervals from Sannikov:

- A cascade interval stores `(radiance.rgb, transparency)` for the ray segment
  `[t0, t1]` around a probe direction.
- Merge front-to-back:
  `L[a,c] = L[a,b] + beta[a,b] * L[b,c]`, `beta[a,c] = beta[a,b] * beta[b,c]`.
- Cascade `i` uses probe spacing `dp0 * 2^i`, direction count `n0 * 2^i` and
  covers `[0, t0_base]` for `i = 0` and `[2^(i-1) t0_base, 2^i t0_base]` for
  `i > 0`. Total memory stays under `2 * M0` apart from +1 padding probes per
  axis on coarse levels.
- Directions are stored at bin centers `(d + 0.5) / dirs * TAU`; the two child
  direction bins `2d, 2d+1` are averaged to merge direction `d` into the parent.
- Child probe grids are padded by one probe so every parent probe samples its
  child at exact coordinates `(ix / 2, iy / 2)` with bilinear weights.

Default layout (`Config` in `src/rc.zig`, URL-overridable):

| parameter | value | notes |
|---|---|---|
| `w0 x h0` | 181 x 121 | probe spacing `dp0 = 6 / 180 = 0.0333` world (~4 px) |
| `n0` | 8 | directions in cascade 0 |
| `levels` | 7 | intervals cover out to 12.8 world (view diagonal 7.21) |
| `t0` | 6 * dp0 | cascade 0 covers `[0, 0.2]` |
| total texels | 382,248 | vec4<f32>, ~6.1 MB; cascade 0 = 175,208 |

### WebGPU passes (all in `src/cascades/shader.wgsl`)

1. `fillMain`: one dispatch over all cascade texels. Each texel decodes its
   cascade from the meta buffer, traces its interval `[t0, t1]` with SDF sphere
   tracing, evaluates surface source radiance (emission + shadowed sun) on hit,
   and writes `(radiance.rgb, alpha)` where `alpha = 1` means transparent.
   Probes that fall inside a solid (or within the hit epsilon of a surface) are
   first projected to the nearest boundary + 0.004 outward; probes just outside
   within the hit epsilon are nudged into free space. Without this, probes
   sitting on an unlit surface snap to opaque black and bilinear lookups smear
   dark wedges across shapes.
2. `mergeMain` (one dispatch per cascade, high to low): merges cascade `i+1`
   into cascade `i` in place. Spatial bilinear sample at `(ix/2, iy/2)`,
   angular average of child directions `2d, 2d+1`, front-to-back merge.
   Merge passes use a dynamic uniform offset slot to pass the active cascade.
3. `resolveMain`: full-res 720x480, 8x8 workgroups. Each interior pixel is
   projected to the nearest surface by iterated SDF steps (6 max) so interior
   pixels share one consistent shading point/normal with the reference.
   Diffuse indirect from merged cascade 0:
   `(pi / M) * sum L_m * max(cos(theta_m - normal), 0)` with `M = 4 * N`
   angles. Each stored direction is sampled spatially once (4 probe loads);
   the piecewise-linear angular interpolation between stored directions is
   then integrated at 4 sub-angles per segment. This removed the visible
   8-lobe banding of raw N-direction quadrature and the cost of a per-pixel
   local array.
4. `refMain`: brute-force reference for a frozen frame. Cosine-weighted
   hemisphere samples (`theta = asin(2u - 1)`, golden-ratio sequence with
   per-pixel rotation), one SDF first-hit ray per sample, then source radiance
   at the hit. 4 samples/pixel/frame accumulated into `refAcc` in f32 until
   512 spp (~2 s paused), then displayed by `refResolveMain`.
5. `pixelMain`: full-screen triangle, reads the RC or reference resolve buffer
   (read-only storage in a separate bind group layout), applies exposure,
   `1 - exp(-c)` tonemap and gamma 2.2.

Uniforms are written once per frame into a 256-byte-stride dynamic-offset
buffer (slot 0 globals, slots 1..levels-1 merge cascade ids). GPU timestamps
are enabled when `timestamp-query` is available; stats show fill / merge /
resolve / reference / render ms.

### Controls and URL parameters

- Space: pause/resume; G: cascades/reference (entering reference auto-pauses
  to accumulate); V: final / indirect / direct / c0-dir4 debug view;
  M: read back both buffers and print mean abs diff, RMSE, max error.
- URL parameters: `mode=ref`, `view=final|indirect|direct`, `paused=1`,
  `time=<s>`, `w0`, `h0`, `n0`, `levels`, `t0`, `exposure`.
- `window.__rc` exposes `state`, `setMode`, `setView`, `setPause`, `setTime`,
  `compare()` and `info()` for browser automation.

## Measurements

Conditions: 720x480 canvas, scale 1, one visible tab, desktop Windows/WebGPU
browser, default config above. Reference = 512 spp frozen frame.

At t = 1.0 s (cascades vs reference, display-referred 0-255 after exposure
1.6, tonemap and gamma):

| view | mean abs diff | RMSE | max abs diff |
|---|---|---|---|
| direct (sanity check) | 0.000 | 0.000 | 0.0 |
| final (direct + 1 bounce) | 1.42 | 4.45 | 96.5 |
| indirect only | 1.81 | 5.54 | 96.5 |

At t = 3.5 s: final mean abs diff 1.40, RMSE 4.76, max 75.5. Residual error is
concentrated at silhouette/floor-contact pixels (e.g. the pixel row where box
bottoms meet the floor) and thin probe cells around curved cut boundaries.

Cost (GPU timestamps, playing, animated scene, 120 fps vsync cap):

- fps: 120.0 cap over repeated samples (paused and playing).
- GPU ms: total ~2.5-3.7 ms (fill ~2.0-3.4, merge ~0.2-0.5, resolve
  ~0.4-0.9, render ~0.1-0.5). Timestamps are quantized and vary frame to frame.
- Reference accumulation adds ~0.3-0.5 ms per frame while converging.

Host tests: 55/55 pass (`zig build test`), including 5 new cascade layout
tests. No browser console errors.

## Findings and trade-offs

- Raw N-direction diffuse quadrature with 8 directions produced strong
  angular banding on curved surfaces. Integrating the linearly interpolated
  radiance at 4 sub-angles per stored direction fixed it at almost no cost
  (resolve stayed ~0.4 ms).
- Probes inside solids cannot just be treated as opaque surface hits: probes
  that landed within the hit epsilon of an unlit surface stored opaque black
  in all directions and caused dark wedges inside shapes after bilinear
  lookup. Projecting inside/near probes to the nearest boundary (plus a small
  outward offset) fixed the wedges.
- Shading interior pixels directly made every sun shadow ray start inside the
  solid and self-occlude. Iterated projection to the nearest surface gives
  both RC and reference the same shading point and removes the black rims.
- Larger `t0` (e.g. 8 * dp0) lowered mean error (~1.1/255) on this scene but
  produced visible radial fan artifacts around the curved cut boundary in
  indirect view, caused by coarse cascade-0 intervals combined with
  boundary-projected probes. `t0 = 6 * dp0` is the chosen default; `t0 <= 4`
  was clean but less accurate (mean ~1.67-1.8). The 4x-angular-per-cascade
  variant used by Radiant2d (Sannikov paper) was not tried and may improve
  this trade-off at the same memory.
- The 2D shading model treats each solid as filled by nearest-boundary
  surface shading; faces touching the floor (box bottoms, floor-contacting
  caps) receive zero indirect from both RC and reference because their
  downward hemisphere starts inside the floor. This is a limitation of the
  lab's flatland visualization, not a cascade error.
- Cascade fill currently ray-marches each cascade's interval directly. The
  paper's in-cascade interval extension (trace a short interval, then
  shift + merge to double it until the cascade range is covered) is not
  implemented; it would reduce fill steps for the coarse cascades.

## Not done / next steps

- No 3D, screenspace, or main-app integration. RC is scoped as an indirect GI
  / ambient bounce addition; primary visibility and tinted direct shadows stay
  as they are.
- Single diffuse bounce only (reduced rendering equation with emission + sun
  direct as source). Multi-bounce or reuse of previous RC output is future
  work (Split RC uses temporal reprojection for 3D sparse probes).
- No temporal reuse, denoising, or specular cascade queries.
- Camera is a fixed orthographic view; camera pan/zoom, cascade debug atlas
  visualizations, and a formal error heatmap are not implemented.
- The reference integrator uses the same nearest-surface projection as the
  RC path, which isolates cascade error but does not model a true 2D
  boundary-only radiative transfer solution.
