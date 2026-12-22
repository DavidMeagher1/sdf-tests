# Volumetric lighting and tinted translucent light

Status: implemented on `feature/volumetric-lighting` (off `main` `3fc83eb`,
after layer-aware reflections). App-side feature; the interactive window test
scene lives on `stress-tests` (`/reflstress/?scene=window`).

## Technique

References followed:

- Unreal Engine volumetric fog / froxel-style low-resolution volumetric
  integration with full-resolution depth-aware upsample; single-scattering
  ray march with a shadowed light-transmittance lookup.
- Frostbite-style volumetrics (low-resolution lit volume, temporal/spatial
  filtering as the quality knob, not render-scale reduction).
- Claybook / UE distance-field shadows: sparse 8^3 SDF bricks from the
  existing brick atlas, cone-style transmittance march with a per-light
  source-size sharpness.
- Henyey-Greenstein phase function for forward scattering.
- Same thin-shell alpha contract as `docs/materials.md` / `docs/reflections.md`.

Passes (`src/web/vol.wgsl`, `src/web/reflfog.wgsl`, `src/web/comp.wgsl`):

1. **`volGridMain`** (`vol.wgsl`): builds a coarse world-space light
   transmittance/tint grid over the scene volume (`24 x 16 x 24` cells,
   stride 9: up to 8 lights + one scatter-source slot per cell). For every
   cell and root light, it marches the existing sparse-brick SDF field toward
   the light (`VOL_SHADOW_STEPS = 16`, same cone ratio and softness as the
   shadow/refl cone tint) and accumulates RGB transmittance through
   translucent shells; opaque occluders zero it. Cell slot 8 stores a
   direction-independent single-scatter source (light color x attenuation x
   tinted transmittance / 4pi, plus optional emissive orbs) for reflection
   rays. Cells outside a point light's range skip the march. The march exits
   early once transmittance reaches zero.
2. **`volMain`** (`vol.wgsl`): quarter-resolution (4x4 pixel blocks) camera-ray
   single-scattering integral, `VOL_STEPS = 20` samples to the first
   opaque/closed primary hit (or the medium range when only translucent/sky
   layers are visible). Each sample accumulates the lights' tinted in-scatter
   with HG phase at the sample and point-light falloff, optionally plus
   emissive-orb inverse-square glow, then integrates with homogeneous medium
   extinction. Translucent G-buffer layers along the view ray multiply a view
   tint (same per-material rule) on the scattering behind them. Outputs
   `(scatter.rgb, view transmittance)`.
3. **`comp.wgsl`**: bilinear upsample of the quarter-res volume buffer, then
   `col = col * transmittance + scatter` after RC/reflections, before the
   final clamp. Direct geometry/RC/shadow/reflection buffers stay full res.
4. **`reflFogMain`** (`reflfog.wgsl`, separate compute pass): integrates the
   same medium along each primary reflection ray (4 samples over the smooth
   scatter-source grid) and updates the quarter-res reflection record.
   `refl.wgsl` stays lean and only stores the primary reflection path length
   in its receiver record (the receiver position/normal/material records are
   unchanged for `comp.wgsl`). Kept separate because inlining the fog into
   `refl.wgsl` caused heavy register pressure/no-fog slowdowns (~3x on the
   stress back view) even when the medium was disabled.

### Tint contract

Per translucent material (`alpha = albedo.a`):

```
tint = (1 - alpha) * mix(vec3(1), max(albedo.rgb, 0), clamp(alpha * tintGain, 0, 1))
```

- `tintGain = 1` (`?voltint=shadow`) is exactly the existing shadow/refl
  `surfaceTint` rule.
- `tintGain = 2.5` (`?voltint=strong`, default for the test build) saturates
  the glass color at low alpha so colored panes/orbs visibly tint shafts.
- `tintGain = 0` is neutral attenuation only; any numeric value 0..8 works.
- Opaque materials (`alpha >= 0.99`) return zero transmittance.
- Tint applies on the light path (grid transmittance), the camera path through
  translucent G-buffer layers (view tint on scattering), and reflection paths
  (scatter-source grid + comp reflection resolve). Multiple translucent layers
  multiply their tints.

### Emissive orbs

`?volemit=1` scans program leaf instructions for small ellipsoid primitives
with emissive materials (`max radius <= 1.5 m`, excluding an orb within 0.6 m
of the camera - the camera-body orb) and feeds them to the volume as soft
inverse-square glow sources, both in the direct march and in the grid scatter
source used by reflection rays. Large emissive walls/backdrops are not point
emitters. They are not shadow-occluded by geometry and have no phase
directivity beyond the shared HG term.

## Controls / defaults

URL params (also `window.__fudum.setVol(bool)`, `setVolTint(shadow|strong|gain)`,
`setVolEmissive(bool)`, `setVolDensity(v)`):

- `vol=0` disables the whole feature (skips volGrid/volMain/reflFog, zeroes
  medium density so reflection fog is also off).
- `voltint=shadow|strong|<gain>` default `strong` (2.5).
- `voldensity` default `0.03` (medium scattering density).
- `volstrength` default `5.0` (scattering multiplier). Effective scattering
  coefficient `sigmaS = density * strength`; view extinction
  `sigmaT = density * volext`.
- `volext` default `0.12`; `volg` default `0.45` (HG anisotropy);
  `volrange` default `28` m max march distance.
- `volemit=1` optional emissive volumetric glow; `volemitscale` default `6.0`.
- `time=<sec>` freezes simulation time and `cam=px,py,pz,tx,ty,tz` holds a
  fixed camera for reproducible screenshots.

Appendix defaults: medium albedo color `(0.90, 0.92, 0.96)`, near plane `0.05`.

## Quality choices (explicit)

- Grid resolution was reduced from `40 x 24 x 40` (initial prototype) to
  `32 x 20 x 32`, then `24 x 16 x 24` after comparing screenshots on the
  gallery, mirror room and window lab: the soft shafts/tints remained visually
  equivalent at normal view while grid cost dropped ~45% in the app and ~50%
  in the window scene. The coarse grid softens fine spatial tint detail (small
  transparent objects are blurred over ~0.5-1 m cells).
- `volMain` is quarter-res with 20 deterministic steps, bilinear-resolved at
  full res; `reflFogMain` uses 4 steps over the smooth scatter grid (8 steps
  made no visible difference in the mirror room). `VOL_SHADOW_STEPS` stays 16
  (the app's shadow pass 24/12 steps are unchanged).
- No temporal accumulation, spatial jitter, or render-scale change. The
  medium is homogeneous; there is no height falloff or absorption color yet.
- Reflection-fog phase uses the isotropic `/4pi` scatter source instead of
  per-light HG; direct camera rays use per-light HG. RC indirect is not
  integrated at fog samples; volumetric shadows/tints see only the SDF bricks.

## Measured (720x480, scale 1, one visible tab, GPU timestamps)

GPU load drifted during runs; ranges show samples. App defaults except where
noted.

- Gallery `/web/` (vol on): `vol` 0.59-0.66 ms (`volGrid` 0.46, `volMarch`
  0.13), `reflFog` 0.07-0.13 ms; total 10.88-11.60 ms, 77.3-86.8 fps under
  the same-session load (vol off: total 9.83-11.21 ms, 92.8-95.6 fps). App
  reflection pass returns to ~3.3-3.5 ms after moving fog to `reflFogMain`.
- Mirrors `/web/?scene=mirrors`: `vol` 0.72 ms, `reflFog` 0.13 ms, total
  9.24 ms, 111.6 fps; earlier samples 93.7-108.6 fps / 8.78-10.16 ms.
- Window lab `/reflstress/?scene=window` (default density 0.08, strength 11):
  `vol` 0.33-0.46 ms, total ~6.5-6.8 ms, 120 fps, no console errors.
- Reflection stress hall `/reflstress/` defaults (6 lights): n=1..5 default
  mirror view 93.2-100.6 fps, total 9.37-10.88 ms, `vol` 0.85-1.05 ms,
  `reflFog` 0.07-0.13 ms. Back-of-room camera `(0,4.85,10.2)` is **below the
  90 fps stress target**: n=3 ~83 fps / 11.67 ms, n=5 ~61 fps / 17.89 ms
  (`refl` 6.03 ms). This is dominated by the layer-aware reflection pass
  (5-6 primary G-buffer layers through the pane stack, visible since the
  stress lab now dispatches all reflection layers correctly), not volumetric
  cost: with `vol=0` n=5 back was ~69.5 fps in the same loaded session.
  Tracked as a follow-up for the reflection-layer performance work; do not
  report the N=5 back view as meeting 90 fps yet.
- Host tests pass on `main` (59/59) and `stress-tests` (64/64); browser
  console has no errors, `shaderLog` empty; `?vol=0`/`setVol(false)` and
  `?rc=0`/`?refl=0` toggles work.

## Files

- `src/web/vol.wgsl` - light transmittance/tint + scatter-source grid
  (`volGridMain`) and quarter-res screen-space scattering (`volMain`).
- `src/web/reflfog.wgsl` - reflection-ray volumetric fog pass.
- `src/web/comp.wgsl` - volumetric upsample/composite (`volBuf`) and
  `CompGlobals.volOn`.
- `src/web/refl.wgsl` - stores reflection path length in receiver record `.w`
  for `reflfog.wgsl`; no volumetric bindings.
- `src/web/index.js` - vol/reflection-fog modules, layouts, pipelines, buffers,
  compact root-light/emitter extraction, grid/tint controls and `vol`/
  `reflFog` timestamp buckets.
- `src/main.zig` - embeds `web/vol.wgsl` and `web/reflfog.wgsl` and exports
  pointers/lengths.

Lab on `stress-tests`: `src/reflstress.zig` gains `?scene=window` (stained
glass panes, strong directional key through the window, beam objects, mirror
sphere) and `src/reflstress/index.js` wires the volumetric/reflection-fog
passes and same controls plus `?cam=`; it is not part of `main`.
