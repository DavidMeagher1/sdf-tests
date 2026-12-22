# Materials

Status: implemented on `feature/materials` (off `main` `16983c9`), with the
upcoming `feature/reflections` branch in mind. Emissive materials are part of
this branch.

## Material record

`encode.Material` is a 48-byte `extern struct` (three `vec4f`s) shared with
WGSL (`struct Material` in `src/web/shader.wgsl`, `src/web/rc.wgsl`,
`src/web/comp.wgsl`):

| offset | field | meaning |
|---:|---|---|
| 0 | `albedo: [4]f32` | base/diffuse color RGB; alpha = existing thin-shell opacity/alpha (primary weights, shadow `tintFor` unchanged) |
| 16 | `params: [4]f32` | `x` metallic (0..1), `y` roughness (0.04..1, perceptual), `z` specular (dielectric F0 scale, default 0.5 → F0 0.04), `w` ior (reserved for dielectric Fresnel/refraction in reflections) |
| 32 | `emission: [4]f32` | emissive color RGB; alpha = strength. Radiance = `emission.rgb * emission.a` |

Defaults for fields after `albedo` (so existing material lists keep working):

- `params = { 0.0, 0.7, 0.5, 1.5 }` (dielectric, medium-rough, 4% F0, IOR 1.5)
- `emission = { 1.0, 1.0, 1.0, 0.0 }` (black / 0 strength)

`src/test.encode.zig` checks size 48, offsets 0/16/32, defaults and explicit
params/emission packing.

## Shading now

`src/web/shader.wgsl` (`shadeDeferred`):

- `diffuseColor = base * (1 - metallic)`
- `F0 = mix(vec3(0.16 * specular^2), base, metallic)`
- Lambert diffuse term kept on the existing convention (`albedo * lit`, no
  1/pi rescale; ambient 0.12 stays diffuse-only)
- direct GGX specular per light: GGX NDF (`alpha = roughness^2`),
  Schlick-GGX geometry, Schlick/Fresnel `F(V·H)`, scaled by the same light
  weight and tinted shadow visibility (`tint`) as the diffuse term
- emissive radiance `emission.rgb * emission.a` added directly to the shaded
  material result (so it is present with RC on or `?rc=0`)

`src/web/rc.wgsl` bounce source:

- `emission + diffuseColor * shadowedDirect` (same sparse-brick cone test and
  per-light source sizes as direct shadows); emitters now feed RC indirect

`src/web/comp.wgsl` indirect:

- adds `weight * diffuseColor * rcInd[pixel]`; metals get no diffuse indirect
  (their reflected radiance is the reflections branch job); emission and direct
  specular are already in the offscreen direct target

Unchanged: primary G-buffer (`gbuf` still stores position/weight/normal +
material id), shadow buffer layout, bind group
layouts 0..8, RC pass layout, 24/12 shadow steps, 6 hits, half-res shadows,
full resolution, `?rc=0` toggle, fly controls.

## App scene materials (`src/main.zig`)

| id | use | albedo (rgba) | params (metallic, roughness, specular, ior) | emission |
|---:|---|---|---|---|
| 0 | orange translucent | .90,.45,.25,.30 | 0, .65, .50, 1.5 | — |
| 1 | teal cut | .20,.65,.75,.30 | 0, .55, .50, 1.5 | — |
| 2 | floor translucent | .35,.35,.38,.60 | 0, .42, .50, 1.5 | — |
| 3 | directional light | 1,.95,.85,1 | light | — |
| 4 | cool point light | .55,.65,1,1 | light | — |
| 5 | purple translucent | .75,.35,.85,.45 | 0, .45, .55, 1.5 | — |
| 6 | green translucent | .35,.80,.40,.75 | 0, .70, .50, 1.5 | — |
| 7 | yellow near opaque | .95,.85,.30,.90 | 0, .30, .60, 1.5 | — |
| 8 | warm point light | 1,.50,.35,1 | light | — |
| 9 | mint point light | .40,1,.75,1 | light | — |
| 10 | emissive warm orb | 1,.50,.16,1 | 0, 1, 0, 1.5 | 1,.50,.16 × 1.5 |
| 11 | emissive cyan orb | .16,.62,1,1 | 0, 1, 0, 1.5 | .16,.62,1 × 1.5 |
| 12 | emissive green orb | .25,.95,.22,1 | 0, 1, 0, 1.5 | .25,.95,.22 × 1.5 |
| 13 | brushed steel (metallic) | .72,.75,.80,1 | 1, .28, .50, 1.5 | — |
| 14 | gold (metallic) | 1,.72,.28,1 | 1, .18, .50, 1.5 | — |
| 15 | glossy ceramic | .88,.88,.92,1 | 0, .12, .80, 1.5 | — |

`grid_mats = { 0, 1, 5, 6, 7, 15 }`. Metallic materials 13/14 are defined and
encoded but intentionally **not placed in the gallery** because
without reflections they would render diffuse-black except for highlights; the
reflections branch (`docs/reflections.md`) places them (`grid_mats = { 0, 1,
5, 6, 7, 15, 13, 14 }`). Glossy ceramic 15 is placed and shows direct
highlights now.

Emissive orbs: the 10 dim-gallery orbs from `rc3dstress.zig` are restored
(3 moving hero orbs warm/cyan/green + 7 drifting extras) with material ids
10/11/12. Direct lights remain at the dim preset positions/ranges with
`light_scale` default **0.15** (`?lights=` override; 2.5× the old 0.06).

## Measured (720x480, scale 1, one visible tab, default `?lights=0.15`)

| state | fps | total GPU ms | primary | rc (fill) | shadow | scene | comp |
|---|---:|---:|---:|---:|---:|---:|---:|
| RC on | 114.8-120 | 7.34-7.93 | 1.90-2.16 | 1.51-1.97 | 2.49-2.69 | 0.72-0.79 | 0.39-0.46 |
| RC off (`?rc=0`) | 120 | 5.44 | 2.03 | 0 | 2.42 | 0.79 | 0.07 |

- Host tests: 56/56 pass (`zig build test`; added material layout/default test).
- No browser console errors at default or `?rc=0`; emission remains visible
  with RC off.
- Screenshot checked: emitters glow (green/cyan/warm), glossy ceramic shows
  direct highlights, gallery reads better than the no-emitter dim scene;
  metallic-black objects removed from the rotation until reflections exist.

## Reflections-facing contract

The reflections branch can rely on:

- material id per G-buffer hit and per brick sample (unchanged);
- `params.x metallic`, `params.y roughness`, `params.z specular`,
  `params.w ior` (reserved, not yet used in shading);
- `albedo.rgb` base color and `emission.rgb * emission.a` emissive radiance;
- direct specular already implemented, so reflections only need to add the
  reflected/environment radiance (and optionally use roughness for ray blur /
  mip level, metallic for reflection strength, ior/specular for F0, emission
  as a reflection source).

Open for later branches: environment/screen-space/ray-traced reflections,
indirect specular on RC/reflections, placing metallic materials 13/14 once
reflections exist, emission-aware reflections, and material authoring/UI.

## Stress material diversity (`feature/stress-material-diversity`)

The stress pages now use the full 18-material palette instead of default
dielectrics/translucents only:

- `src/stress.zig`: 18 material records matching the app (translucent
  colors, floor, lights, emissive 10-12, steel 13, gold 14, glossy ceramic
  15, translucent blue metal 16, translucent warm emitter 17);
  `grid_mats = { 0, 1, 5, 6, 7, 15, 13, 14, 16, 17 }`.
- `src/rc3dstress.zig`: same 18-material palette/rotation; emitters 10-12
  carry `emission = albedo * 1.5`, 17 carries its own translucent emission.
- `src/rc3dstress/rc.wgsl`: emission now reads `material.emission`, diffuse
  uses `albedo * (1 - metallic)`, and source radiance is scaled by opacity
  (`opacity * (emission + diffuse * unshadowed direct)`), matching app
  material semantics. `resolveMain`/`refResolveMain` weight indirect diffuse by
  diffuse color and opacity; emitter-hit counters detect nonzero emission.
- `src/rc3dstress/composite.wgsl`: no separate emission add — direct scene
  shading now includes material emission, avoiding double counting.

Measured after the change (720x480, scale 1, one visible tab):

- `/stress/?n=8`: 120 fps. `/stress/?n=32`: overview 103.1-120 fps, closeup
  72.9-77.5 fps; no console errors.
- `/rc3dstress/?scene=dim`: 120 fps, GPU 7.14 ms (one run); `?n=32&view=close`:
  58.1-65.3 fps, GPU 15.01 ms; no console errors.
- `/rc3dstress/?ramp=1&hold=1200`: completed all 10 steps to n=32 without halt;
  n=32 avg 97.9 fps, worst 15.2 ms, GPU 9.96 ms (bricks 1458+1254).
- Host tests 61/61 (`zig build test`).

## Notes for syncing `stress-tests`

`src/shadowlab/lab.wgsl`, `src/rc3dstress/rc.wgsl`, `src/rc3dstress/composite.wgsl`
and the 2D/3D standalone lab shaders that declare their own `Material` struct
must be updated to the 48-byte layout (three `vec4f`s) when `main` is merged
into `stress-tests`; otherwise their material indexing would stride by 16 bytes.
