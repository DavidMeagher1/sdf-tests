# Reflections

Status: implemented on `feature/reflections` (off `main` `3cd10f8`, which
already contains `feature/materials`), merged to `main` at `0afbfcc`, and
synced into `stress-tests` (merge `539395c`, GGX optimization follow-up
`39a02a1` / stress sync `342bf14`).

## Technique

`src/web/refl.wgsl` is a compute pass that writes layer-0 specular reflection
radiance into `reflBuf` (`vec4` per full-res pixel). `src/web/comp.wgsl` adds
`weight * reflBuf[pixel].rgb` to the direct/RC composite.

Per surface pixel (`hitCount > 0`, G-buffer layer 0):

1. Read material (48-byte record, `docs/materials.md`): base color,
   `metallic`, `roughness`, `specular`, `ior` (reserved), emission.
2. `F0 = mix(vec3(0.16 * specular^2), baseColor, metallic)`; view vector V,
   normal N, reflection direction `R = reflect(-V, N)`.
3. Bounded world-space bounce loop (`cd640ef`): up to `MAX_SPEC_BOUNCES = 3`
   reflection rays per pixel (the primary reflection ray is bounce 1). Each
   ray starts at the previous hit `+ N * 0.10` along the reflected direction,
   range 24, through the sparse-brick radiance interval tracer (Sannikov
   screen-space RC tracer; Brixelizer-style 8^3 bricks; empty-cell jumps,
   trilinear field, hit epsilon 0.035 with the volume baked at 0.10 m target
   voxel, see `docs/mirrors.md` and `src/test.reflect.zig`).
   - Hit: direct PBR shading of the hit surface using the same model as
     `shadeDeferred` (`docs/materials.md`): Lambert diffuse on `base * (1 -
     metallic)`, GGX direct specular with Schlick/Fresnel, cone-shadowed and
     tinted direct lights (24 sparse-brick steps, per-light source sizes,
     closest-occluder tint), emission, and the 0.12 diffuse ambient. Hit
     radiance is not opacity-scaled.
   - Alpha-aware thin-shell compositing: up to `MAX_HITS` (6) surfaces along
     each ray are composited front-to-back, each weighted `trans * alpha` with
     `trans *= (1 - alpha)` (same thin-shell model as primary visibility in
     `docs/materials.md`). After a translucent hit the next trace passes
     through that material using the SDF depth plus a small epsilon
     (`abs(d) + 0.02`) across its nearest surface so thick solids are not
     re-hit and nearby geometry cannot be tunnelled; the remaining
     transmittance ends in `skyRadiance(ray_d)`. Translucent layers do not
     count as specular bounces.
   - Specular child: for every hit the loop computes
     `child_tp = throughput * trans * alpha * envBRDFApprox(F0, roughness,
     NdotV)` and remembers the strongest child (`max` channel) along the ray.
     When the ray finishes, that child becomes the next ray if its weight is
     at least `MIN_BOUNCE_WEIGHT = 0.05`, otherwise tracing stops. WGSL has no
     recursion, so this is an iterative single-path loop (not a full BSDF
     branch): one child per bounce, direct-shaded at each hit.
   - Miss: sky radiance in the reflection direction (same dark gradient family
     as the direct sky).
4. Roughness approximation: blend the traced radiance toward the sky radiance
   in the reflection direction by `clamp(roughness^2 * 0.85, 0, 0.85)`.
5. Weight by Karis/UE4 mobile environment BRDF
   `envBRDFApprox(F0, roughness, NdotV)`.

No multi-ray glossy lobe, no prefiltered environment map, and no temporal
accumulation. This is an alpha-aware thin-shell, bounded world-space bounce
trace (up to 3 specular bounces, 6 translucent layers per ray, direct PBR +
emission + diffuse ambient at every hit) plus a cheap rough-lobe fallback.
RC indirect is not sampled at secondary hits: the app RC probes are
screen-space anchored to primary G-buffer surfaces, not a world-space probe
grid, so sampling them at arbitrary reflected hit points would read invalid
probes (world-space RC probes are a separate future change). Reflection-hit
cone shadows start at `p + n * 0.08`. `src/test.reflect.zig` prints CPU
diagnostics (contact field values, hit/normal error, cone-shadow error, alpha
compositing) during `zig build test`.

### Receiver importance gate + quarter-resolution reflection (`4b8c293`, `17c7e60`, `6641adb`)

- **Gate** (`docs/reflections-perf-research.md` §3A): before tracing, compute
  `gate = max(fenv0) * (1 - blur0) * layer0_weight`. If
  `gate < REFL_IMPORTANCE_MIN = 0.012`, skip the trace and return the cheap
  environment term `fenv0 * skyRadiance(R)` (matte walls/floor/backdrop/rough
  low-F0 dielectrics). Per hit, `max(throughput * trans * alpha) <
  HIT_SHADE_MIN = 0.006` keeps only emission + 0.12 diffuse ambient instead of
  `shadeHitRadiance`.
- **Quarter-resolution pass** (`6641adb`, accepted quality trade-off after
  comparing half/quarter/eighth): `reflMain` traces one ray per 4x4 full-res
  pixel block using the top-left primary receiver (16x fewer rays and per-hit
  cone shadows than full-res) into a `ceil(w/4) x ceil(h/4)` `reflBuf`.
  `comp.wgsl` resolves to full res with a 4-tap bilinear filter gated by
  receiver material equality, normal `dot > 0.85` and position `< 0.75 m`
  against each quarter-texel's source receiver, renormalised, with nearest
  fallback. Geometry/primary/shadow/RC/composite remain full res and render
  scale stays 1. Quarter was chosen over half (softer mirror detail but
  acceptable) and over 1/8 (blurry, little extra fps).
- Measured quarter-res (stress-tests, 720x480 scale 1 one tab): gallery
  `/web/` 76.3-98.2 fps, total 9.5-11.0 ms, refl 1.4-1.7 ms; stress n=3
  default mirror 64.2-84.5 fps, total 11.5-15.8 ms, refl 1.7-2.3 ms; back of
  room 63.9-78.7 fps, total 12.5-13.7 ms, refl 1.4-1.6 ms. Half-res baseline
  was gallery 73.5-77.2 / 11.7-12.9 / refl 3.4-3.9; stress default 63.9-76.9 /
  12.5-15.0 / refl 3.1-3.3; back 67.4-70.0 / 13.8-14.0 / refl 2.8-2.9.
  1/8-res experiment (unmerged) reached gallery 90.7-95.8 fps / refl ~1.0 but
  mirror objects/panes are visibly blurred/blocky.

## Files

- `src/web/refl.wgsl`: new reflection compute pass (bindings 0..7: camera,
  program, materials, volume, tile_lists, gbuf, hitCount, reflBuf; 7 storage
  buffers in compute, under the 8/stage limit). Copies the brick tracer,
  cone-shadow and source-radiance helpers from `rc.wgsl`.
- `src/web/comp.wgsl`: `CompGlobals` gains `reflOn` (slot 1); binding 6
  `reflBuf` read-only storage; when `reflOn != 0` adds
  `weight * reflBuf[pixel].rgb` for layer 0. RC indirect stays diffuse-only
  `albedo * (1 - metallic) * rcInd`.
- `src/web/index.js`: refl shader module/layout/pipeline/bind group, `reflBuf`
  (res*res vec4), `?refl=0` toggle, `window.__fudum.setRefl(bool)`, `refl`
  timestamp bucket and `reflEnabled`/`gpuMs.refl` info fields; dispatch after
  `primary` and before RC/shadows.
- `src/main.zig`: embeds `web/refl.wgsl` (`refl_shader_ptr/len`), and places
  metallic materials 13 (steel) / 14 (gold) in the gallery:
  `grid_mats = { 0, 1, 5, 6, 7, 15, 13, 14 }` (defined in the materials branch
  but intentionally unplaced until reflections existed).

## Appearance

- Metallic cubes/ellipsoids/boxes now shade with base-color reflections of the
  gallery (emissive orbs, other objects, floor) instead of diffuse-black.
- Emissive orbs appear as bright colored highlights in nearby metals; steel
  and gold are distinguishable by their base-color F0.
- Glossy ceramic (15) and the floor receive subtle dielectric reflections
  (F0 0.04 / 0.16*specular²), roughness blends them toward sky.

## Measured

720x480, scale 1, one visible tab, default scene (`?lights=0.15`, 10 emissive
orbs, metallic 13/14 placed), 5 samples 700 ms apart after settle:

| state | fps | total GPU ms | refl ms | rc ms | shadow ms | comp ms |
|---|---:|---:|---:|---:|---:|---:|
| reflections on (default) | 106.6-120 | 7.73-8.72 | 1.25-1.70 | 1.44-1.84 | 2.10-2.23 | 0.46-0.52 |
| reflections off (`?refl=0`) | 120 | 6.49-6.82 | 0 | 1.57-1.77 | 2.16-2.29 | 0.39-0.46 |

- RC off + reflections on (`?rc=0`): 120 fps, total 6.95 ms (refl 1.57 ms).
- First post-load sample was 119.4 fps / 8.06 ms with refl 1.31 ms.
- Host tests: 56/56 (`zig build test`; no new host tests needed — reflection
  is GPU-only).
- Browser console: no errors default, with `setRefl(false)`, or with
  `setRc(false)` + reflections on; `shaderLog` empty.

### Stress-test follow-up (after merge)

- First stress closeup run on `stress-tests` exposed a direct-shading
  regression: 32x32 closeup dropped from ~66-75 fps to ~24 fps after the PBR
  materials shader was merged. The fix (`39a02a1`, `docs/milestones.md` M9
  follow-up) folds Smith-Schlick geometry into one visibility divide,
  precomputes `alpha/a2/k` per material, replaces `pow(x,5)` Fresnel with
  multiplies and simplifies GGX distribution; the BRDF math is equivalent.
  Closeup recovered to 64-72 fps on the first run (later runs 58-66 fps under
  load), no quality constants changed.
- Stress measurements after merge (720x480, scale 1, one tab):
  - `/stress/?n=32` overview 94.6-108.7 fps (earlier run 111.9-117.9),
    `/stress/?n=32&view=close` 46.9 warmup then 58.2-66.4 fps (earlier
    67.9-72.5), `/stress/?n=8` 101.9-112.6 fps; no console errors.
  - `/rc3dstress/?ramp=1&hold=1200` completed all steps to n=32 without halt:
    n=32 avg 94.9 fps, worst 14.3 ms, GPU 10.16 ms; `/rc3dstress/?n=32&view=close`
    53.9-62.2 fps, GPU 17.63 ms; `?scene=dim` 114.7-118.1 fps, GPU 7.41 ms;
    no console errors.
  - `/web/` final merge run: 90.4-104.4 fps, total GPU 8.52-10.03 ms, refl
    1.51-1.77 ms, rc 1.57-1.90 ms; the earlier feature-branch run was
    106.6-120 fps / 7.73-8.72 ms. Values drift with GPU load/clocks; no
    console errors and `shaderLog` empty.
  - `/shadowlab/?scene=contact&variant=source` 120 fps, no console errors.
  - Host tests: 61/61 on `stress-tests`, 56/56 on `main`; all six pages build.

## Limitations / next steps

- Single mirror ray per pixel; rough reflections are approximated by a
  sky-radiance blend, not a multi-ray GGX lobe or prefiltered environment.
- Reflection buffer is quarter resolution (`ceil(w/4) x ceil(h/4)`, accepted
  trade-off in `6641adb` after half/quarter/eighth comparison; 1/8 too
  blurry), resolved at full res by `comp.wgsl` with a receiver-aware 4-tap
  bilateral filter. Geometry and base image stay full res; mirror detail is
  softer than half-res. Remaining speed limiters on mirror-filling views are
  RC (~3.5-5.5 ms) and the half-res shadow pass (~2.4-3.4 ms), not reflections
  (~1.1-2.3 ms after gating + quarter-res).
- At most 3 specular bounces, single-path iterative loop (no recursion); the
  strongest specular child per bounce is followed, not a full BSDF branch.
  Translucent chains are up to 6 surfaces per ray. No RC indirect at hits
  (screen-space-anchored RC probes), secondary hits have no shadow map (brick
  cone shadows only).
- Layer-0 only as the reflection receiver; rays are alpha-aware (thin-shell
  front-to-back compositing up to 6 hits) but skip same-material interiors
  rather than resolving every nested shell, and transmitted light is not
  refracted/tinted.
- `ior` is stored/reserved but unused; no refraction or dielectric
  transmission yet.
- Sky fallback is the simple dark gradient; no real environment/IBL or
  screen-space fallback for off-screen bright sources beyond emission/direct.
- Deterministic single frame (no temporal accumulation), 24-unit max ray
  distance, 0.10 surface offset; quality of glossy/rough metallic surfaces can
  be improved with multiple GGX samples, hit-point RC sampling, and/or
  prefiltered environment probes.
