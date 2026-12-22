# Shadow lab

Status: lab verified; the winning `source` variant (per-light source sizes) is
now integrated into the app shadow path (`src/web/shader.wgsl`, light encoding
in `sdf.zig`/`encode.zig`). The lab page and its source live on the
`stress-tests` branch; `main` carries the integrated result and this research
record, not the lab page.

Goal: measure shadow quality honestly against a brute-force reference before
changing the production shadow path. The lab reuses the app's sparse brick
atlas, primary G-buffer and half-res shadow layout, but swaps in test shadow
variants plus an independent analytic reference.

## Run (on `stress-tests`)

```
zig build
python -m http.server 8165 --bind 127.0.0.1 --directory zig-out
# open http://127.0.0.1:8165/shadowlab/
```

Source on `stress-tests`: `src/shadowlab.zig`,
`src/shadowlab/{lab.wgsl,comp.wgsl,index.js,index.html}`. Build target in
`build.zig` installs to `zig-out/shadowlab`.

Keys:

- `V` cycles variants: `baseline`, `iq`, `beer`, `iq+beer`, `source`,
  `source+iq`, `source+beer`, `source+iq+beer`.
- `C` cycles views: `final`, `ref`, `diff` (`|live - ref| * 4`), `split`.
- `Space` pause, `B` toggle reference accumulation, `M` compare, `R` reset
  camera. Camera controls are the shared orbit controls.
- URL: `?scene=contact|stack|grid`, `?variant=<name>`, `?view=final|ref|diff|split`,
  `?n=1..32` (grid), `?view=close` or `?close=1` (grid closeup), `?ref=1`,
  `?paused=1`, `?time=`, `?angle=&r0=&r1=&r2=` (override per-light source
  sizes), `?scale=` (diagnostic only).
- `window.__sl` exposes `state`, `variants`, `info()`, `setVariant()`,
  `setView()`, `setPause()`, `setRefMode()`, `setTime()`, `resetRef()`,
  `compare()`, and `setN()` for the grid scene.

## Scenes

- `contact` (default): opaque floor/back wall; resting red sphere, yellow
  rounded box, purple cylinder, orange torus, near-wall blue sphere, brown
  box, and three offset glass panels crossed in sequence by one directional
  light ray. Four lights: one directional plus three point lights with
  different source sizes.
- `stack`: closer view with an opaque sphere, a translucent glass sphere,
  a near-opaque box, and the three overlapping glass panels (orange .3,
  purple .45, green .75) for multi-occluder tint checks.
- `grid`: the 1k-SDF stress grid from `src/stress.zig` with the same animated
  movers and four lights; default `n=3`, up to `n=32` for performance.

The three lab scenes use these light source defaults (directional half-angle
in radians, point radius; shown in the stats line):

| scene | directional angle | point radii (3 slots) |
|---|---|---|
| contact | 0.06 | 0.18, 0.40, 0.07 |
| stack | 0.05 | 0.22, 0.50, 0.06 |
| grid | 0.07 | 0.12, 0.30, 0.06 times grid scale |

## Variants (compile-time flags in `lab.wgsl`)

`LAB_FLAGS` is replaced per pipeline so each variant compiles specialized.

| flags | name | penumbra / tint / softness |
|---|---|---|
| 0 | `baseline` | pre-integration app cone trace: global `SHADOW_SOFTNESS=4`, per-occluder tint accumulation |
| 1 | `iq` | IQ improved soft shadows: `y = h^2/(2 ph)`, `d = sqrt(h^2-y^2)`, `res = k d / max(t-y, eps)` (https://iquilezles.org/articles/rmshadows/) |
| 2 | `beer` | incremental Beer-Lambert multi-occluder tint: `T *= T_mat^delta` for each visibility reduction |
| 4 | `source` | per-light source size sets `k`: directional `1/tan(angle)`, point `distance / radius`; same per-occluder tint accumulation as baseline |
| 3,5,6,7 | combinations | bits are independent; names use `+` (URL `?variant=source+beer`; `%2B` works too) |

All variants keep the existing shadow step counts (24 first layer / 12 later
layers), all 4 lights, 6 primary hit layers, half-res trace + depth/normal-aware
upsample + full-res silhouette fallback, and full 720x480 resolution. `beer`
initially mixed `1 -> T_mat` linearly per step, which under-occludes because
the deltas multiply; the corrected variant uses the exponential form.

Selected for integration: `source` (flags 4) is the only tested change that beat
the baseline clearly on both scenes. The other variants stay lab-only. The app
now carries per-light source sizes directly in the light encoding; the lab
keeps its own `lightInfo` uniform so existing lab URLs/overrides are unchanged
and the analytic reference can use the same sizes.

## Reference

`refMain` computes layer-0 direct light per full-res pixel by Monte Carlo
sampling the light source (2 samples per pixel per pass, up to 128 samples
while paused; reset when scene, time, or camera changes):

- directional light: uniform disk in the cone of the configured half-angle;
- point light: uniform disk of the configured radius around the light center;
- each sample traces a shadow ray against the analytic SDF (`evalScene`), not
  the brick field. At each shell entry the transmittance is multiplied by the
  same single-shell tint as `tintFor(1, mat)` = `(1-a) * mix(1, albedo.rgb, a)`;
  opaque shells stop the ray. Up to 256 sphere-trace/inside steps with epsilon
  `0.0015 * max(1, t)`.

`compare()` reads the lab's live layer-0 direct buffer and the reference
accumulation buffer and reports display-referred error using the actual linear
output (clamp to 0-1, x255, no tone mapping): mean absolute error, RMSE, max,
and raw linear mean absolute error. `diff` view shows the same difference
amplified 4x. Reference views are disabled for `grid` with `n > 4` because the
analytic Monte Carlo reference is deliberately independent of the brick
acceleration and too slow at 1k objects.

Reference cost in the two hand-authored scenes is ~340-460 ms per 2-spp pass
(one tab, full res), so accumulating 128 spp takes ~20-30 s. This is expected
for a brute-force oracle and is excluded from variant timings (final view,
reference off).

## Validation results

720x480, scale 1, one visible tab, 128 reference samples (layer-0 direct).
Mean abs and RMSE are display-referred units out of 255; linear is raw linear
RGB mean abs. Max is a single-pixel worst case.

### contact scene

| variant | mean abs | RMSE | max | linear |
|---|---:|---:|---:|---:|
| baseline | 0.869 | 5.024 | 163.7 | 0.00341 |
| iq | 1.005 | 5.675 | 166.7 | 0.00406 |
| beer | 1.217 | 7.457 | 163.7 | 0.00478 |
| iq+beer | 1.350 | 7.908 | 166.7 | 0.00541 |
| **source** | **0.350** | **2.542** | 166.6 | **0.00137** |
| source+iq | 0.467 | 3.404 | 166.7 | 0.00194 |
| source+beer | 0.427 | 3.091 | 166.4 | 0.00167 |
| source+iq+beer | 0.552 | 3.894 | 166.7 | 0.00228 |

### stack scene

| variant | mean abs | RMSE | max | linear |
|---|---:|---:|---:|---:|
| baseline | 0.998 | 6.131 | 104.2 | 0.00397 |
| iq | 1.203 | 6.928 | 112.5 | 0.00501 |
| beer | 1.362 | 8.547 | 204.8 | 0.00541 |
| iq+beer | 1.575 | 9.225 | 204.8 | 0.00648 |
| **source** | **0.496** | **4.097** | 104.2 | **0.00196** |
| source+iq | 0.636 | 4.793 | 112.5 | 0.00274 |
| source+beer | 0.518 | 4.249 | 110.7 | 0.00205 |
| source+iq+beer | 0.666 | 4.987 | 115.2 | 0.00286 |

Readings:

- The existing baseline is already close to the area-light reference:
  mean error under 1/255 on these scenes. Its diff view is mostly dark except
  at contact/silhouette boundaries.
- **Per-light source size is the clear win**: mean error drops 0.869 -> 0.350
  (contact) and 0.998 -> 0.496 (stack); RMSE drops 5.02 -> 2.54 and
  6.13 -> 4.10. Shadows get tighter around small point lights and wider around
  the large one / directional cone, matching the reference.
- **IQ penumbra does not help on this brick tracer as-is.** IQ's formula
  assumes a continuous sphere trace. With sparse bricks, empty-cell jumps and
  brick-exit-capped steps break the previous-sample spacing; without resets it
  produced severe blocky dark artifacts, and with resets (history cleared on
  jumps/caps) it is merely slightly worse than baseline and still shows a few
  small artifacts near the sphere top and brick boundaries. Not adopted.
- **Beer-Lambert multi-occluder tint does not beat baseline or source here.**
  The corrected exponential form still over/under-shoots partial translucent
  coverage compared with the reference's linear thin-shell expectation, and
  stack max error rises. The lab can keep it for future work on shells, but it
  is not a candidate for the app yet.
- **Accepted limitation: contact-edge residual (max 104-167/255)** shared by
  all variants. The worst pixels are a 1-2 px band along the yellow rounded
  box / floor contact line (contact x≈428-532, y≈341-347; stack x=498,
  y=313). Overall error stays small (mean < 0.9/255, RMSE ~5/255). A later
  diagnostic branch (scrapped) found:
  - forcing full-res cone trace was worse (mean 0.956, RMSE 5.89, max 175),
    so half-res upsample is not the main cause;
  - a later reference ray start (0.06) only nudged mean 0.869 -> 0.867 and
    left the contact cluster;
  - a later live cone start (0.06) improved mean to 0.848 / RMSE 4.89 but the
    same contact pixels remained;
  - a finer shadow-lab voxel target (0.08 vs 0.12) improved mean to 0.833 /
    RMSE 4.83 but max stayed ~168.
  The residual is a sub-epsilon contact ambiguity between the analytic
  reference (treats near-surface starts as opaque shell hits) and the
  cone/brick trace (treats some as leaving/unshadowed), plus small corner
  soft-shadow differences. It is not a broad shadow leak and not
  variant-specific, so it was accepted as a documented limitation rather than
  changing shadow quality constants or masking pixels.

Per-pixel artifacts visible on `iq`/`iq+beer`: dark streaks on the red sphere
top and a few floor dots in `contact`, blocky penumbra remnants in `stack`.
`source` shows no such artifacts in the screenshots.

## Performance (variants, final view, reference off)

720x480, scale 1, one visible tab; lab adds an offscreen scene target +
composite pass and reference buffers, so absolute numbers are not directly the
app's. 4 samples per variant after a 1.2 s settle, 650 ms apart; values are
medians/ranges from that run.

Grid n=32 (1024 SDFs, 3763 instructions, 1458 static + 1249 dynamic bricks):

| scene | variant | fps | total GPU ms | shadow pass ms (prep + trace) |
|---|---|---:|---:|---:|
| overview | baseline | 120 (three 120, one 114) | 6.75-6.95 | 3.21-3.28 |
| overview | source | 120 | 7.21-7.86 | 3.28-3.47 |
| overview | source+iq | 120 | 6.68-7.34 | 3.08-3.34 |
| overview | source+beer | ~120 | 6.95-7.93 | 3.28-3.74 |
| closeup | baseline | 72.8-92.6 | 11.08-12.45 | 4.46-4.98 |
| closeup | source | 85.3-88.0 | 10.88-11.60 | 4.26-4.52 |
| closeup | source+iq | 84.7-87.3 | 11.14-11.47 | 4.39-4.65 |
| closeup | source+beer | 84.5-86.9 | 10.81-11.60 | 4.39-4.52 |

All variants are within run-to-run GPU noise at this resolution; per-light
softness adds no measurable pass cost over baseline (same sampling loop, one
extra uniform read/multiply). The closeup first sample was slower (72.8 fps
baseline) before settling; the lab's 93 fps n=32 overview after `setN(32)` is
consistent with the table.

## App/stress integration (source variant)

Implemented after the lab results above:

- `src/sdf.zig`: light shapes gained `light_point.radius` (world-space source
  radius, default 0.18) and `light_directional.angle` (radians half-angle,
  default 0.07). No comments were added to `sdf.zig`.
- `src/encode.zig`: the existing unused `params0.w` slot now stores the source
  size for both light kinds (point radius or directional angle). `Instr` stays
  80 bytes; no new buffer, binding, or JS binding-layout change. Tests updated
  in `src/test.encode.zig` (including explicit radius/angle values).
- `src/web/shader.wgsl`: removed the global `SHADOW_SOFTNESS=4`. New
  `coneSharpness(lightKind, dist, sourceSize)` derives the cone sharpness:
  directional `1/tan(clamp(angle, 0.002, 1.2))`, point
  `dist / max(radius, 0.002)`, clamped to `[0.25, 128]`. Both the half-res
  `shadowFlatMain` and the full-res `shadowTint`/`shadeDeferred` fallback use
  the same function. Step counts (24/12), all lights, 6 hits, half-res trace,
  depth/normal-aware upsample and full resolution are unchanged. The shadow
  buffer layout and `coneShadow` tint formula are unchanged.
- Scene source sizes:
  - app (`src/main.zig`): directional angle 0.07 rad, point radius 0.18;
  - stress (`src/stress.zig`): directional angle 0.07 rad, point radii
    0.12 / 0.30 / 0.06 times `grid_scale` (same values as the lab `grid`
    scene);
  - shadow lab (`src/shadowlab.zig`): still uses its own `lightInfo` uniform
    and URL overrides; unchanged behavior.

Verification after integration (720x480, scale 1, one visible tab):

- `zig build test`: host tests pass (50/50).
- App `/web/`: 119.8 fps average over a 2.5 s rAF window, worst frame 9.2 ms;
  no browser console errors; transparent shell/hole screenshot unchanged in
  structure.
- Stress `/stress/?n=32`: overview 113.7-119.9 fps; closeup
  (`?view=close`) 66.4-77.7 fps across six 650 ms windows (previous closeup
  range on this branch was ~61-70 fps); no console errors.
- Lab grid A/B (same page, 4 samples per variant): n=32 overview all variants
  hit the 120 fps cap; closeup source/baseline GPU totals within ~11-12 ms
  noise (tables above). The app and stress pages do not expose timestamp
  queries, so the controlled per-pass comparison remains the lab run; fps
  checks are the app/stress end-to-end confirmation.

## Next steps

The contact-edge residual is accepted/documented (see Validation results);
`feature/shadow-edge-residual` was scrapped without merging. Remaining ideas:

1. Revisit multi-occluder tint with an actual shell-crossing tracer over the
   analytic/BVH surface list instead of incremental cone deltas; the current
   per-sample material lookup in `coneShadow` is only a nearest-sample guess.
2. Keep temporal accumulation out until the deterministic variants are settled;
   every current variant is single-frame and ghost-free.
3. Consider cleaning up the lab to read source sizes from the encoded lights
   instead of a duplicate `lightInfo` uniform, if the URL override convenience
   is no longer needed.
4. If contact-edge accuracy ever becomes important, fix it with a
   contact-aware reference/live bias (not by cutting steps, lights, hits or
   resolution) and revisit the diagnostic findings above.

## Shadow gaps / hatching fixed (pending visual acceptance)

User report after `d6d23cc`: "there are still large gaps in shadows where
they shouldnt be" and "the gaps seem to involve transparent objects", "test
the mirrors since that is where i saw the most gaps".

Root cause found on `fix/shadow-gaps-mirror` (`/web/?scene=mirrors`, back-of-room
camera and mirror close-up): the dotted/zigzag dark lines on the floor (and
their reflection) were cone-shadow shadows of the thin opaque steel
mullions/sills that overlap the transparent window panes. `coneShadow`
returned a single occluder tint from the material of the minimum-ratio sample
(`tintFor(occ, best_mat)`); where a glass pane and a steel bar were both close
along the shadow ray, tiny sample differences flipped `best_mat` between glass
(pale tint) and opaque steel (black), breaking the shadow into dots/hatches.
The same logic existed in `refl.wgsl` and `rc.wgsl` `bounceConeTint`.

Fix (quality branch `fix/shadow-gaps` off `stress-tests`, and mirrored on
`fix/shadow-gaps-mirror` off `feature/window-mirror-test`; not merged):

- `shader.wgsl` `coneShadow`, `refl.wgsl`/`rc.wgsl` `bounceConeTint` now
  accumulate transmittance across occluders along the ray instead of keeping
  only one material. Each visibility drop (`vis - new_ratio`) applies
  `mix(1, surfaceTint(mat), occ)` for that surface; consecutive drops with the
  same material are linearized via `cur_occ` so a single occluder gives the
  same result as the old `tintFor(occ, mat)`. Distinct occluders multiply
  their transmittances (e.g. steel frame over glass pane becomes dark where
  the opaque frame blocks and tinted around it) with no material flicker.
- Shadow steps (24/12), lights, source sizes, hits, resolution, and the
  quarter-res shadow buffer layout are unchanged.
- `shadowlab.zig` / `lab.wgsl` were aligned with the quarter-res shadow pass
  (`c4a2790`; the lab still declared half-res `shadow_dim` while
  `halfPrepMain` sampled 4x4 blocks, which broke the lab with large missing
  shadow texels). Lab baseline/`source` `coneShadowTint` use the same new
  tint accumulation.

Verification (`fix/shadow-gaps`, 720x480, scale 1, one visible tab, 3 samples;
`fix/shadow-gaps-mirror` checked visually on `/web/?scene=mirrors` back view
and mirror close-up; no console errors, `shaderLog` empty):

| view | fps | total GPU | shadow | refl | rc |
|---|---:|---:|---:|---:|---:|
| Gallery `/web/` | 102.2-107.1 | 8.52-8.91 ms | 0.79-0.85 | 1.51-1.70 | 2.10-2.42 |
| Stress n=3 default mirror | 92.7-99.6 | 9.70-10.55 ms | 0.85-0.98 | 1.84-1.97 | 3.93-4.19 |
| Stress n=3 back of room | 89.4-91.5 | 10.22-10.88 ms | 1.31-1.44 | 1.31-1.38 | 3.60-3.93 |

Mirrors room (back-of-room view): before the fix the floor showed broken
dotted/diagonal black shadows and reflected floor shadows were mottled; after
the fix direct floor shadows and the mirror close-up reflection show
continuous soft glass/pane shadows plus the frame shadows, with no hatching
or gaps.

Reference check (`shadowlab` contact/stack, 128 spp, `source` variant + new
accumulation): contact mean abs 0.423 / RMSE 2.941 / max 167.8 / linear
0.00166 (previous single-occluder `source`: 0.350 / 2.542 / 166.6 / 0.00137);
stack 0.572 / 4.572 / 104.2 / 0.00226 (previous: 0.496 / 4.097 / 104.2 /
0.00196). Max error is unchanged; mean/RMSE rise slightly from multiplying
distinct occluder tints, traded for removing the material-switch hatching.
Still valid to treat the quarter-res shadow pass as having softer/coarser
contact edges (known quality debt below).

## Known issue: quarter-resolution shadow pass (accepted; softness debt remains)

The shadow pass was lowered from half resolution to quarter resolution
(4x4 full-res pixel blocks per shadow texel, same 24/12 cone steps/lights/
source sizes; `camera.shadow_dim = (res+3)/4`) and accepted for performance
(gallery 90-102 fps, stress default 83-98, back 79-89; shadow bucket
2.4-3.4 ms → 1.3-2.3 ms). The hatching/gap failure (single-material tint
flicker with overlapping glass/steel) is fixed above; remaining softer
contact/edge residual at the 4x4 footprint is still quality debt:

- contact-edge residual / depth-normal bilateral resolve at 4x4 texel
  footprint (tolerance scaling, wider taps, nearest-depth/layer selection);
- abrupt full-res silhouette fallback thresholds;
- quarter-res shadow texel selection for thin/translucent layers;
- re-check against shadowlab references and gallery/mirror/stress screenshots.
- No work here should cut shadow steps, lights, source sizes, or hits.
