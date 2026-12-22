# Reflection stress hall (`/reflstress/`)

Stress-only page on `stress-tests` / `feature/reflection-stress` (not on
`main`). It runs the app's real pipeline — `web/shader.wgsl`, `web/rc.wgsl`,
`web/refl.wgsl`, `web/comp.wgsl` — with the bounded world-space bounce loop
(`MAX_SPEC_BOUNCES = 3`, `MIN_BOUNCE_WEIGHT = 0.05`), alpha thin-shell
compositing, 0.10 m brick volume, hit epsilon 0.035 and reflection cone-shadow
start offset 0.08 from `feature/mirror-improvements`.

Files: `src/reflstress.zig`, `src/reflstress/index.html`, `index.js`,
`camera_controls.js`; build target `reflstress` in `build.zig`; included in
the default `zig build` install step.

## URL / controls

`/reflstress/?n=3` — `n` is 1..5 (default 3), grid density of contact and
floating objects and the number of glass-pane rows.
`?lights=0.9` (default 0.9, clamped 0..4), `?rc=0`, `?refl=0`, `?scale=`
(diagnostic only, default 1). Fly controls (drag look, WASD/QE, Shift, wheel,
R reset) work on top of the default camera.

The page shows a live top-left stats panel:
- fps, total GPU ms, bucket breakdown (bake, primary, shadow, refl, rc, scene,
  comp)
- refl/rc on/off, light count, light scale
- resolution + scale, node count, instruction count
- volume dimensions and brick counts (static + dynamic / 8192)

Console also logs `reflstress n=.. nodes=.. lights=.. vol=.. bricks=..+..`.

## Scene (full-screen mirror view)

Camera at `(0, 2.7, -4.15)` looking at `(0, 2.55, -5.15)` with FOV 1.2, about
2.7 m in front of the back mirror: the whole view is mirror surface, so the
reflection pass is the worst-case full-screen fill.

- Room: floor, back/side walls, emissive studio backdrop (materials 20/21),
  back mirror 13 × 6.6 m (material 19), side-wall mirrors.
- `n` rows of translucent panes (alternating material 18 glass alpha 0.22 and
  material 16 translucent blue metal alpha 0.45) with steel frames (13) placed
  behind the camera so reflection rays pass through up to `n` transparent
  layers.
- `n × n` contact objects resting 0.02–0.05 above the floor (ellipsoids,
  tori, rounded cubes, orthoplexes; materials cycle ceramics/metals/mirrors/
  translucent/emissive) to stress contact accuracy and alpha near contacts.
- `n × n` floating mixed objects animated with small vertical bob.
- 10 moving emissive orbs (materials 10/11/12/17).
- 6 lights: directional key + 3 moving point lights + stationary mirror key
  (material 22 at top of back mirror, intensity 70 × light_scale, range 16,
  radius 0.2) + warm fill point (material 8, intensity 16 × light_scale).

## Camera position sensitivity (back of room worst case)

Moving the fly camera changes fps noticeably; reproduced at n=3 (4 samples
each, wheel-forward/back along the view):

| camera | view | fps | total GPU ms | refl ms | primary ms | shadow ms | rc ms |
|---|---|---:|---:|---:|---:|---:|---:|
| `(0, 2.7, -4.15)` default | full-screen back mirror | 41.4–48.1 | 19.9–22.7 | 8.5–10.0 | 0.46–0.52 | 2.4–2.6 | 5.4–6.7 |
| `(0, 4.2, 5.7)` mid-room | room + glass stack + mirror | 46.9–52.8 | 18.0–20.1 | 5.2–6.2 | 2.1–2.2 | 3.7–3.9 | 3.9–4.5 |
| `(0, 4.85, 10.2)` back of room | whole room through panes | 39.8–42.8 | 22.3–25.6 | 10.9–12.1 | 1.4–1.5 | 3.4–4.3 | 3.7–4.4 |
| `(0, 2.4, -6.13)` near mirror | full-screen mirror, max layers | 37.9–45.6 | 21.2–22.5 | 9.8–10.9 | — | — | 5.9–6.1 |

Why back-of-room is slow: the camera sits behind all three rows of
translucent panes, so most screen pixels' primary surface is glass/translucent
metal (materials 18/16) plus many floating/contact objects and the far mirror.
The primary G-buffer fills multiple alpha layers (primary 1.4-1.5 ms, shadow
3.4-4.3 ms vs 0.5 / 2.5 on the mirror view), and `reflMain` runs the bounce
loop for every visible surface pixel, so glass/object pixels across the whole
view pay per-hit direct shading + 6-light cone shadows and alpha chains through
the pane stack (`refl` 10.9-12.1 ms). Near-mirror is slow for the opposite
reason: reflection rays funnel through the central pane/object stack (more
alpha layers and reflective hits per ray). Mid-room is the cheapest of the
three because reflection rays spread across walls/backdrop with one hit and
fewer layers.

The stats panel shows `cam x y z` in the overlay so camera-dependent numbers
can be compared directly. This is a real finding for optimization work:
`reflMain` currently runs for every primary hit pixel even when the surface's
specular contribution is tiny (matte walls/floor, low-alpha glass), and each
hit shades 6 lights with 24-step cone shadows.

## Measured (720x480, scale 1, one visible tab, GPU timestamps)

Default light scale 0.9, RC + reflections on. Four samples ~700 ms apart after
~7.5 s settle per `n`; values drift with GPU load.

| n | nodes | bricks (static+dynamic) | fps | total GPU ms | refl ms | rc ms | shadow ms | bake ms |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 49 | 756+4612 (5368) | 49.8–59.0 | 16.25–21.95 | 5.70–7.41 | 5.05–8.00 | 2.36–2.62 | 0.85–1.05 |
| 2 | 71 | 756+4674 (5430) | 49.5–53.7 | 17.83–20.25 | 7.34–8.06 | 5.05–6.42 | 2.36–2.56 | 0.85–0.92 |
| 3 | 101 | 756+4753 (5509) | 45.0–55.1 | 20.51–21.50 | 9.11–9.57 | 5.44–6.49 | 2.49–2.62 | 0.98–1.05 |
| 4 | 139 | 756+4834 (5590) | 42.8–49.8 | 20.05–21.82 | 9.31–10.03 | 5.05–6.36 | 2.23–2.42 | 0.92–0.98 |
| 5 | 185 | 756+4912 (5668) | 37.9–46.8 | 20.84–23.59 | 10.09–11.08 | 4.98–6.42 | 2.49–3.08 | 0.92–1.05 |

- Brick budget: 5368–5668 of 8192 slots; no overflow for n=1..5.
- Browser console: 0 errors at every n; `shaderLog` empty.
- Perf notes: full-screen mirror costs ~10 ms in `refl` at n=3–5 (3-bounce
  loop, 6 lights × 24-step cone shadows per hit, alpha chains); `rc` is
  5–6.5 ms, shadow ~2.5 ms, bake ~1 ms. Compare app `/web/?scene=mirrors`
  close mirror view: 43.5–52.1 fps, refl 7.08–8.45 ms at 4 lights; the stress
  hall adds 6 lights, translucent pane stack and denser object grid.
- Host tests: `zig build test` passes on `stress-tests` (includes
  `test.reflect.zig` diagnostics).
- Known limits: the reflection loop still does not sample RC indirect at
  secondary hits (RC probes are screen-space anchored); single strongest
  specular child per bounce; bounce budget 3; brick voxel 0.10 m.
