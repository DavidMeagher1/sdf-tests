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
- **Second bounce**: when the first hit is reflective (`metallic > 0.5` or
  `roughness <= 0.15`), one more ray is traced from the hit along its specular
  reflection (same brick tracer, 24-unit range) and weighted by
  `envBRDFApprox`. Secondary hits use direct shading only (no recursion). This
  lets a mirror sphere, gold sphere or glass sphere seen in a wall mirror show
  a lit room reflection instead of a black ball.
- Trace result now returns hit position/normal/material; shading happens in
  `reflMain`. RC bounce source in `src/web/rc.wgsl` is unchanged (still
  opacity-scaled diffuse+emission).

## Measured (720x480, scale 1, one visible tab)

- Default gallery `/web/` (`?lights=0.15`, RC on, reflections on), 5 samples
  700 ms apart: 81.5-95.1 fps, total GPU 9.83-11.60 ms, refl 2.23-2.75 ms,
  rc 1.44-1.97 ms (pre-branch baseline was ~82-99.5 fps, refl 1.5-1.9 ms).
  Gallery metallic/glossy objects take the extra trace, adding roughly
  0.5-0.9 ms to the reflection pass.
- Mirrors test scene at the console-captured camera
  `pos=(0, 2.69983, -3.52107)`, `target=(0, 2.66115, -4.52032)` (see
  `docs/window-mirror-test.md`): shortly after load 71-74 fps, total GPU
  12.78-13.37 ms, refl 1.90-2.42 ms; screenshot shows mirrored orange sphere,
  torus, cube, windows and mirror sphere as lit/reflective instead of black.
- Host tests: `zig build test` passed (56/56, cached).
- Browser console: no errors; `shaderLog` empty.

## Limitations

- At most two mirror bounces; the second hit has no further reflection and no
  RC indirect.
- Secondary specular uses `shadeHitRadiance` with cone shadows (no shadow map)
  and the same GGX model as primary; very low roughness highlights can still
  alias/firefly like the primary pass.
- RK: test branches remain unmerged on request.
