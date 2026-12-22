# Project notes for agents

## Use the references

Before changing rendering or performance code, read
[docs/bvh-research.md](docs/bvh-research.md). It records the research behind
the renderer direction (GPU BVH traversal, SDF rendering in games, production
SDF acceleration).

Rules:

- Every performance or renderer change must name the reference or technique
  it follows, either in the code comment, commit/notes, or the doc.
- Do not use a lower render scale as the main performance solution. Keep full
  resolution as the target; a `?scale=` switch is only a diagnostic.
- Measure with one visible tab at a time and the intended resolution. Avoid
  burst benchmark loops that submit many full-screen passes; they can hang the
  GPU.
- Prefer the research direction for many SDFs: baked/mipmapped SDF volume
  (Claybook, Unreal mesh/global distance fields), sparse bricks / clustered
  point clouds + LOD (Dreams), embedded proxy/LOD nodes in the construction
  tree (Hubert-Brierre et al. 2025), distance-query bounds (Ytterlid &
  Shellshear 2015), cone-traced soft shadows + half-res/temporal filtering
  (Unreal), and compact GPU-friendly node layouts / short or stackless
  traversal if an analytic BVH is kept (Laine 2010; Vaidyanathan et al. 2019;
  Binder & Keller 2016).
- Keep host tests passing (`zig build test`) and verify in the browser with no
  console errors.

## Never falsify results or cut corners

- Never hit a performance or acceptance target by reducing the feature under
  test (shadow steps, shadow-casting lights, hits, resolution, accuracy, etc.)
  and then report the target as met. That is falsifying the benchmark.
- Optimize structure/architecture instead: culling, acceleration structures,
  compact layouts, passes at lower cost with full-quality upsample/temporal
  accumulation, caching/static-dynamic splits. If quality must change, treat it
  as an explicit product decision and say so, not as a hidden shortcut.
- Report measurements honestly: state what changed, what quality trade-offs
  were made (if any), and what remains below target. Mark milestones
  incomplete when they are incomplete.
- Keep measurement conditions clean: one visible tab, intended resolution, no
  burst benchmark loops.

## Code rules

- No comments in `sdf.zig`.
- Test files are named `test.<thing>.zig` and listed in `src/test.nat.zig`.
- Materials are RGBA albedo; alpha drives front-to-back multi-hit thin-shell
  transparency. No AO.
- Lights are root-level leaf tree nodes encoded after geometry; light color
  comes from `materials[..].albedo.rgb`.
- The stress test lives in separate files (`src/stress.zig`, `src/stress/*`)
  on the long-lived `stress-tests` branch, not in the app files or `main`.
