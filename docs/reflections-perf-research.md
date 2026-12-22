# Reflection performance research

Scope: how to make fudum's reflection pass faster without hiding a quality cut
(no lower render scale, no fewer lights/shadow steps, no fewer bounces disguised
as optimization). Written before changing the renderer, after the stress page
showed 8-12 ms in `refl` on full-screen mirror views (`docs/reflection-stress.md`).

## 1. Where fudum spends the time now

Measured on 720x480, scale 1, one visible tab:

- Full-screen mirror / stress hall n=3: `refl` 8.5-12 ms, total GPU 20-24 ms;
  `rc` 5-7 ms, shadow 2.4-4 ms, primary 0.5-1.5 ms.
- Back of stress room (camera behind all pane rows): `refl` 10.9-12.1 ms (vs
  8.5-10 at the mirror); the bounce loop runs for every primary-hit pixel,
  including matte walls/floor and low-alpha glass.
- Earlier A/B during the contact work: disabling the reflection-hit cone
  shadow loop dropped `refl` from ~3.4 ms to ~1.4 ms at 4 lights / single
  bounce. Per-hit direct shading with 6 lights x 24 cone steps is the dominant
  cost inside the bounce loop.
- Inline analytic SDF refinement was tried and rejected: it fixed contact
  accuracy but cost 8+ ms extra in `refl` from register pressure (18-40 ms
  with gradient/fast-path variants).

Cost per reflection pixel today:
1. alpha thin-shell ray trace up to 6 layers (brick interval tracer, 0.10 m
   bricks);
2. per hit: `shadeHitRadiance` = full direct PBR + emission + ambient, with
   24-step brick cone shadow per light (6 lights in the stress hall);
3. up to `MAX_SPEC_BOUNCES = 3` specular bounces (strongest child only,
   weight cutoff 0.05);
4. primary roughness blend + `envBRDFApprox` weight.

There is no screen-space trace, no hit-lighting cache, no temporal history,
no reduced-rate shadow pass for reflection hits, and no receiver importance
gate. RC indirect is not sampled at hits because RC probes are screen-space
anchored.

## 2. What production engines and the literature do

### 2.1 Hit lighting is the expensive part; caches are used instead

- **Unreal Lumen** (Epic Lumen Technical Details): reflections trace screen
  first, then fall back to a merged **Global Distance Field** (software SDF,
  default global tracing; detail tracing only first 2 m per mesh), or hardware
  ray tracing. For reflection hits, lighting is normally read from the
  **Lumen Surface Cache** (precomputed multi-view radiance cards); full
  **Hit Lighting for Reflections** is an explicit quality/perf switch because
  it is much more expensive. Dedicated reflection rays are only traced for
  pixels below `Max Roughness To Trace`; Lumen also culls small meshes from
  Lumen Scene for performance and limits trace distance.
  Source: https://dev.epicgames.com/documentation/en-us/unreal-engine/lumen-technical-details-in-unreal-engine
- **fudum analogue**: our `shadeHitRadiance` evaluates all 6 lights + cone
  shadows analytically at every hit. A world-space hit-light / radiance cache
  (per-probe diffuse+specular lighting updated amortised across frames or
  per-frame at coarse resolution) would turn bounce-hit shading into lookups;
  this is the same idea as Lumen's Surface Cache and also enables RC indirect
  at secondary hits. It also fixes the current "RC probes are screen-space
  anchored" limitation if the probe layout becomes world-space.

### 2.2 Screen-space tracing is cheap but not a mirror solution

- **SSSR / Hi-Z**: hierarchical depth-buffer traversal (AMD FidelityFX
  Stochastic SSR: https://gpuopen.com/fidelityfx-sssr/ ; McGuire & Mara 2014
  "Efficient GPU Screen-Space Ray Tracing", JCGT 3(4); Uludag 2014 "Hi-Z
  Screen-Space Cone-Traced Reflections"). SSSR uses the already rendered
  depth image, jitters rays for roughness, denoises over multiple frames, and
  reduces ray count with roughness. GPUOpen also has a Hybrid Stochastic
  Reflections sample combining SSSR and hardware RT.
- **For fudum**: a mirror in the back wall reflects the scene *behind the
  camera*, which is not in the camera depth buffer. Pure screen-space tracing
  would miss exactly our mirror-room use case (and the stress hall's default
  view). SSR is at best an optional early-out for on-screen reflections of
  visible objects, not the main path.
- **Hardware RT**: WebGPU has no standard ray-tracing pipelines; fudum stays
  on SDF/brick tracing.

### 2.3 Tracing structures: sparse SDF bricks / mips / coherence

- **Claybook (Second Order, GDC 2018)**: mipmapped world SDF volume
  (1024x1024x512, 5 mip levels); AO/shadow/cone rays use coarser mips for
  locality/bandwidth; half-res shadows with temporal accumulation. Already
  recorded in `docs/bvh-research.md` §6.1.
- **AMD Brixelizer (Kramer, GDC 2023)**: sparse 8^3 bricks, 8-bit normalized
  Brixel distances, shared border values, camera-centered cascades, GPU-driven
  brick allocation/compaction (`docs/bvh-research.md` §6.6). Our 0.10 m brick
  grid already follows the sparse 8^3 brick model, but stores f32 distances
  and has no coarse mip level; cone shadow tracing always steps the finest
  brick.
- **GPU BVH/traversal coherence** (Aila & Laine 2009, "Understanding the
  Efficiency of Ray Traversal on GPUs", HPG; Laine 2010, "Restart Trail for
  Stackless BVH Traversal", HPG): single-ray divergence wastes SIMD lanes;
  compact wide nodes/traversal order matter more than raw triangle count.
  Relevant lesson: per-pixel varying bounce/alpha-layer counts in a compute
  shader cause warp divergence; uniform early-outs and lower-variance paths
  help more than micro-optimizing a single ray step.
- **Sphere tracing / SDF acceleration** (Hart 1996, "Sphere Tracing";
  Keinert et al. 2014, "Enhanced Sphere Tracing", STAG; Hubert-Brierre et al.
  2025 embedded proxy/LOD nodes): over-relaxed sphere tracing, proxy bounds
  and hierarchical empty-space skipping. Our current volume tracer already
  does empty-brick skipping; a coarser brick mip for far shadow-cone samples
  is the SDF-volume analogue of Claybook's lower mips for cone/AO rays.

### 2.4 Stochastic sampling + spatiotemporal denoising (and its cost)

- **NVIDIA NRD** (NVIDIA-RTX/NRD): spatio-temporal denoiser for 1 path/pixel
  radiance using G-buffer guides (normal, roughness, viewZ, motion vectors);
  supports diffuse/specular radiance, material demodulation, blue-noise
  sampling; includes **Primary Surface Replacement (PSR)** for pure-mirror
  bounce chains; allows checkerboard / half / quarter tracing with
  application-side resolve. Documents tracing vs denoising resolution as
  separate performance levers, and notes glossy/rough surfaces need multiple
  samples or denoising rather than one mirror ray.
  Source: https://github.com/NVIDIAGameWorks/RayTracingDenoiser
- **FidelityFX SSSR**: same pattern — jittered glossy rays + denoiser, fewer
  rays as roughness grows.
- **For fudum**: temporal accumulation would require motion vectors, history
  reprojection, and handling animated emissive orbs/lights without ghosting;
  it conflicts with the current deterministic single-frame design. It is a
  larger architectural project, not the first optimization. Deterministic
  lower-rate *sampling* with high-quality reconstruction (half-rate shadow
  guide etc.) can be considered separately, but any quality change must be
  measured as a product decision, not hidden as a perf win.

### 2.5 Roughness / importance budgeting

- Lumen traces dedicated reflection rays only below `Max Roughness To Trace`
  and otherwise relies on the Surface Cache / lower-quality reflection path.
- FidelityFX SSSR reduces ray count as roughness increases.
- fudum already does `radiance = mix(traced, sky, clamp(roughness^2 * 0.85,
  0, 0.85))` and weights by `envBRDFApprox(F0, roughness, NdotV)`. For matte
  walls/floor (F0 ~0.01-0.02, roughness ~0.85), most of the traced radiance is
  replaced by sky and the receiver weight is tiny, yet the full bounce trace
  and 6-light cone shadows still run. That is a large avoidable cost with a
  mathematically boundable error if gated carefully.

## 3. Optimization options for fudum (ranked by cost/benefit)

### A. Receiver importance gate + per-hit weight early-outs (low risk, quick)

- Compute an upper bound on the pixel's reflection contribution from receiver
  material: layer-0 weight, `max(fenv)` (or luminance), and the non-sky
  fraction `1 - blur` where `blur = clamp(roughness^2 * 0.85, 0, 0.85)`, times
  a scene radiance bound. If the bound is below a visual threshold (e.g.,
  < 0.5/255 linear), skip `reflMain`'s trace for that pixel and write zero
  (or pure sky*bound term without tracing).
- Mirror pixels (metal, low roughness) are untouched. Matte walls/floor and
  very rough dielectrics drop out; back-of-room view should benefit most.
- Add an alpha-chain / bounce early-out: do not call `shadeHitRadiance` for a
  layer whose contribution `throughput * trans * alpha * max(envBRDF or
  diffuse)` is below the threshold (keep sky/behind terms weighted).
- Validate with `test.reflect.zig` and an image diff metric in the stress page
  (max/mean channel error), not just fps.

### B. Half-rate reflection-hit lighting/shadow pass + full-res resolve (medium)

- The dominant inside-loop cost is per-hit direct lighting (6 lights x 24
  cone steps). The direct pass already uses a half-res shadow pass with
  depth-aware upsample (`docs/bvh-research.md` §11, Claybook/UE approach).
- Do the same for reflection hits: trace full-res hits (geometry/silhouette
  stays full-res), but compute their cone-shadow/direct visibility on a
  half-res hit buffer and upsample with normal/depth-aware filtering
  (bilateral/edge-stop). Or shade reflection hits in a separate half-res
  pass keyed by reflection-hit position/normal.
- Expected: cone shadow work drops ~4x, the largest single cut available.
  Risk: soft shadow edges / contact regions on mirror images; must be
  validated against analytic references (`shadowlab`, `test.reflect.zig`) and
  documented if any quality trade-off remains (it is not render-scale
  reduction; geometry and resolve stay full-res).
- Related: precompute per-light data, reject lights with
  `ndl*attenuation*intensity < MIN_LIGHT_WEIGHT` before any cone trace (already
  done), and avoid tracing lights for hits whose contribution is below the
  visibility cutoff.

### C. World-space hit lighting / radiance cache (Lumen Surface Cache analogue; bigger)

- Build a sparse world-space probe / surface-cache grid over the scene (or
  per-brick coarse probes): store direct+indirect diffuse/specular lighting
  updated per frame or amortised across frames. Reflection hits look up
  cached lighting (and RC indirect) instead of running 6-light cone shadows.
- Gives
  - cheap hit shading for all bounces,
  - RC indirect at secondary hits (removes the screen-space-probe limitation),
  - a path to cheap glossy/rough reflections from prefiltered probes.
- Costs: a probe shading pass (can reuse the same cone shadow code at coarse
  resolution), memory, and invalidation for moving objects/lights. With 6
  moving/dynamic lights in the stress hall, amortised updates need care.
- Existing local infrastructure: `src/rc3d.zig`, `src/rc.zig`, `rc.wgsl` have
  cascade/probe machinery, but current app probes are screen-space anchored to
  primary G-buffer surfaces; world-space probe sampling is the new part.

### D. Better bounce/layer budgeting (low-medium)

- Current loop: `MAX_SPEC_BOUNCES = 3`, `MIN_BOUNCE_WEIGHT = 0.05`, strongest
  child only. Add per-layer/per-bounce contribution thresholds so hits with
  negligible weighted radiance skip `shadeHitRadiance` entirely (still advance
  the ray/alpha chain for correct transmission).
- Consider weighting bounce budget by receiver importance (mirrors get full
  budget, glossy ceramic/glass fewer bounces) while keeping mirrors exact.
- Russian-roulette / stochastic child selection could reduce rays per pixel
  but adds noise; only worthwhile with denoising, so defer.

### E. Brick volume / cone-step improvements (medium, incremental)

- Brixelizer-style 8-bit normalized distances + shared borders would cut
  volume bandwidth ~4x; verify precision with `test.reflect.zig`.
- Add a coarse mip/cascade level of the brick field for far cone-shadow
  samples and long rays (Claybook uses coarse mips for AO/shadows), stepping
  down to the 0.10 m level near the hit/surface — fewer steps at similar
  penumbra accuracy.
- Use tighter adaptive step for cone marching (start farther along the light
  ray, stop when penumbra is converged); keep the same 24-step budget but
  cover more distance per step where the field is large.
- Compile-time/register pressure: avoid adding analytic SDF evaluation to
  `refl.wgsl` (measured 8-40 ms); if refinement/analytic shadows are needed,
  put them in a separate pass.

### F. Flat-mirror / planar fast path or hybrid SSR (case-dependent)

- Planar reflections render the scene from the mirrored camera using the real
  primary/shadow/RC pipeline and sample it for flat mirror planes. Exact for
  flat mirrors, but a full extra scene render (primary+shadow+RC) for the
  mirror view is likely comparable to or more expensive than the current
  reflection pass, and does not handle curved mirrors/multi-bounce mixing
  directly. Lumen's approach is hybrid: cheap screen trace first, fallback to
  world trace.
- For fudum, SSR early-out can only help reflections of on-screen content;
  the stress hall's default mirror view looks behind the camera, so SSR would
  miss most rays. Low priority for the mirror use case.

### G. Stochastic rays + temporal denoise (NRD/SSSR-style; large, later)

- Could reduce rays per pixel and support real glossy multi-sample
  reflections, but needs motion vectors/history, temporal reprojection,
  disocclusion handling, and ghosting control for animated orbs/lights, plus
  changes to the deterministic single-frame contract. Defer until A-E are
  measured.

## 4. Recommended next steps

1. Implement **A + D** (receiver importance gate + weighted hit early-outs)
   on a feature branch; measure on `/reflstress/?n=3` at mirror, mid-room and
   back-of-room cameras plus `/web/`; prove error bound/image diff.
2. Then tackle the dominant per-hit cone shadow cost with **B** (half-rate
   reflection-hit shadow/direct pass + full-res edge-aware resolve) or **C**
   (world-space probe lighting cache) depending on how much quality risk the
   half-rate resolve shows in test.reflect/shadowlab and the mirrors close-up.
3. Fold in **E** (coarse brick mip / 8-bit bricks) where measurements show
   `refl` or `bake`/`rc` bandwidth bound.
4. Keep `/reflstress/` stats (cam pos, buckets, bricks), `test.reflect.zig`
   CPU diagnostics and one-tab full-res measurement discipline for every
   change.

## 5. Half-resolution reflection re-test and camera-distance LOD note (2026-12-22)

After the shadow and RC optimizations freed ~1-2 ms of GPU time, half-res
reflections were re-tested to see whether the sharper mirror image could fit
the 90 fps stress target, and whether camera-distance LOD could choose between
resolution levels.

Experiment branches (both reverted from the working branches; kept only for
reference, not merged): `experiment/refl-half-res-current` (`304395e`, off
`stress-tests`) and `experiment/refl-half-res-mirrors` (`2bc0ab9`, off
`feature/window-mirror-test`). Both restore 2x2 full-res pixel blocks for the
reflection pass and the matching half-texel bilateral resolve. Quarter-res is
still what `stress-tests`, `feature/window-mirror-test` and
`feature/mirror-improvements` use.

Measured (720x480, scale 1, one visible tab, 3 samples):

| view | quarter-res (kept) | half-res test |
|---|---|---|
| Gallery `/web/` | 109-120 fps, total 7.47-8.32 ms | 73-83 fps, total 9.04-11.99 ms, refl 3.01-3.93 ms |
| Stress n=3 default | 111-120 fps, total 7.27-7.67 ms, refl 1.70-1.77 | 85-107 fps, total 9.04-9.57 ms, refl 2.49-2.75 ms |
| Stress n=3 back | 101-106 fps, total 9.18-9.76 ms, refl 1.31-1.44 | 87-95 fps, total 10.03-11.01 ms, refl 2.49-2.95 ms |
| Stress n=4 back | 95-98 fps, total 9.83-9.96 ms | 80-81 fps, total 11.34-11.86 ms, refl 3.21-3.41 ms |
| Stress n=5 default | 110-119 fps, total 8.13-8.19 ms | 75-94 fps, total 8.45-11.08 ms, refl 2.62-3.87 ms |
| Stress n=5 back | 91-93 fps, total 9.90-10.88 ms, refl 1.64-1.97 | 76-80 fps, total 11.86-12.26 ms, refl 3.47 ms |
| Mirrors room close-up | 120 fps, total 6.75-7.27 ms, refl 1.11-1.18 | 109-120 fps, total 7.93-8.39 ms, refl 2.23 ms |
| Mirrors room back | 120 fps, total 6.88-7.21 ms, refl 0.66-0.79 | 116-120 fps, total 7.27-8.52 ms, refl 1.38-1.64 ms |

Half-res is visibly sharper in the mirror close-up, but roughly doubles
reflection cost and breaks the 90 fps target on the stress hall and gallery
(76-83 fps on the heavy views). Decision: keep quarter-res reflections.

**Camera-distance / LOD idea (future research):**

- A global "near mirror = half-res" switch is a poor fit: it would also
  trigger on the stress-hall default full-screen mirror camera (the receiver
  is close), where half-res is borderline/slow, and on the gallery, while a
  small far mirror does not need half-res. Distance alone does not capture
  screen footprint or how visible the quarter-res blockiness is.
- Better direction: per-screen-tile receiver LOD: trace 2x2 blocks only for
  tiles whose layer-0 receiver is a close, high-F0/glossy surface, keep 4x4
  elsewhere, and write a replicated/coarser result for non-LOD tiles into the
  half-res buffer. Needs a max-sized half-res buffer, per-frame scale/grid
  info in uniforms, dynamic stride handling in `comp.wgsl`, and hysteresis if
  the scale is chosen per frame. The stress default mirror still selects
  half-res nearly everywhere because it is full-screen mirror, so it also
  needs either a strict screen-coverage budget or a cheaper reflection pass
  before it can meet 90 fps there.
- Another option is dynamic global scale with hysteresis tied to coverage x
  distance, but switching causes visible popping and would mainly help the
  mirrors room, not the stress views that set the performance target.
- No LOD code was implemented; this note records the measurements and the
  trade-off for later.

### 5.1 Layer-aware transparent reflections (2026-12-22)

`feature/reflections-transparent` (`3fc83eb`) extends the quarter-res
receiver-aware reflection pipeline from layer 0 to all `MAX_HITS = 6`
primary layers: one quarter-res slot per layer, `z = 6` workgroup dispatch so
layer traces run in parallel, layer representative selection (layer 0 keeps
top-left; deeper layers use centered 2x2 / nearest depth), and a composite
pass that resolves/composites every hit layer. Layer 0 traces on surface
reflectivity alone so transparent window panes still show scene/self
reflections; deeper layers keep a weighted gate (`surfImp * layer_weight`,
weight floor 0.006) so mirrors/objects behind glass trace while negligible
residual shells fall back to the environment term. Receiver records are stored
contiguously (three vec4 per layer/texel) so the full-res resolve avoids
scattered G-buffer reads; tap coordinates/weights are shared across layers and
the four taps are unrolled. RC indirect remains layer-0 only.

Measured results and the same-session baseline A/B (gallery 95.3-99.3 fps vs
105.9-112.5 baseline; default stress n=1..5 110-120 fps; n=5 back-of-room
81.5-90.1 fps vs 83.1-93.2 baseline under load, borderline at the 90 fps
target) are recorded in `docs/reflection-stress.md`. The extra cost is the
per-layer reflection trace and composite resolve; no stress settings, lights,
bounces, shadow steps, resolution, or scene content were reduced.

### 5.2 Volumetric lighting performance note (2026-12-22)

`feature/volumetric-lighting` (`87d2760`) adds a world-space 24x16x24 light
transmittance/tint + scatter-source grid (`volGridMain`, 16-step sparse-brick
cone march per cell/light), a quarter-res 20-step screen ray march
(`volMain`), and a separate 4-step `reflFogMain` pass for reflection paths.
App cost is ~0.6-0.7 ms (`vol` + `reflFog`) at 720x480; gallery defaults
measured 77-87 fps under load vs 93-96 fps with `?vol=0` in the same session;
mirrors ~94-112 fps; `/reflstress/?n=1..5` default 93-101 fps. The stress
back-of-room n=5 view is ~61 fps, dominated by layer-aware reflection tracing
(5-6 primary pane layers, ~6 ms) rather than volumetrics (~1.2 ms); see
`docs/reflection-stress.md` for the table and the action item. Grid resolution
was reduced from 40x24x40 to 24x16x24 after screenshot comparison (soft fog
tints unchanged at normal scale); `reflFogMain` was split out of `refl.wgsl`
because inlining it caused ~3x reflection-pass slowdown from register pressure
even with the medium disabled.

## 6. References

- Epic Games, *Lumen Technical Details* (UE5 docs): screen traces, software
  Global Distance Field / hardware RT, Surface Cache hit lighting, Hit
  Lighting for Reflections, Max Roughness To Trace.
  https://dev.epicgames.com/documentation/en-us/unreal-engine/lumen-technical-details-in-unreal-engine
- AMD GPUOpen, *FidelityFX Stochastic Screen Space Reflections (SSSR)*:
  hierarchical depth traversal, jittered glossy rays, denoiser, ray count vs
  roughness. https://gpuopen.com/fidelityfx-sssr/ and
  https://github.com/GPUOpen-Effects/FidelityFX-SSSR
- AMD GPUOpen, *FidelityFX Hybrid Stochastic Reflections* sample (SSSR + RT).
- NVIDIA, *Real-Time Denoisers (NRD)*: spatio-temporal G-buffer-guided
  denoising, material demodulation, PSR for mirror chains, checkerboard/half/
  quarter tracing. https://github.com/NVIDIAGameWorks/RayTracingDenoiser
- T. Aila, S. Laine, *Understanding the Efficiency of Ray Traversal on GPUs*
  (HPG 2009).
- S. Laine, *Restart Trail for Stackless BVH Traversal* (HPG 2010).
- J. C. Hart, *Sphere Tracing: A Geometric Method for the Antialiased Ray
  Tracing of Implicit Surfaces* (The Visual Computer, 1996).
- J. Keinert et al., *Enhanced Sphere Tracing* (STAG 2014).
- H. Andersson (Second Order), *Claybook: Advanced Techniques in SDF-Based
  Rendering* (GDC 2018): mipmapped world SDF, lower-mip cone/AO traces,
  half-res shadows + temporal accumulation.
- AMD, *Brixelizer* (Kramer, GDC 2023): sparse 8^3 SDF bricks, 8-bit Brixels,
  cascades, dynamic brick management (`docs/bvh-research.md` §6.6).
- M. McGuire, M. Mara, *Efficient GPU Screen-Space Ray Tracing* (JCGT 3(4),
  2014); Y. Uludag, *Hi-Z Screen-Space Cone-Traced Reflections* (GPU Pro 5,
  2014).
- B. Karis, *Real Shading in Unreal Engine 4* (SIGGRAPH 2013): split-sum
  environment BRDF / `envBRDFApprox` already used by `refl.wgsl`.
- S. Lagarde, C. de Rousiers, *Moving Frostbite to Physically Based
  Rendering 3.0* (SIGGRAPH 2014): prefiltered probes, half-res/upsample
  strategies.
- Sannikov, *Radiance Cascades*; Hubert-Brierre et al. 2025 embedded
  proxy/LOD SDF nodes; Ytterlid & Shellshear 2015 distance bounds;
  Vaidyanathan et al. 2019 reduced-precision traversal; Binder & Keller 2016
  as listed in `docs/bvh-research.md`.
