# BVH / LBVH research notes

Date: 2026-12-21
Project: fudum (SDF modeller, Zig -> WASM, WebGPU raymarcher)

This document collects what we learned about using a bounding volume hierarchy
(BVH) to accelerate the SDF `map(p)` query, why the first implementation is
slower than the linear scan on small scenes, and what the literature says the
next steps should be.

---

## 1. TL;DR

- The LBVH builder is correct and fast on the CPU (0.04-0.1 ms per re-encode
  for grid sizes 3-6).
- The shader traversal prunes very well on paper: for the 3x3 stress scene it
  evaluates about **1.16 leaves and 6.8 nodes per `map()` call**, versus 10
  leaves for a linear scan.
- On the GPU it is still **2.5-5x slower** than the linear scan at the current
  scene sizes (2-10 leaves).
- Cause: GPU traversal overhead, not extra work. Linear scan has uniform
  (broadcast) buffer loads, no divergence, and no local stack. BVH traversal
  has per-lane scattered node loads, branch divergence, an 80-byte node record
  with unused fields, and a dynamically indexed local stack.
- Research agrees this is expected: GPU ray tracing literature spends most of
  its effort on divergence, compact nodes, and replacing full stacks with short
  or stackless traversal.
- BVH only pays off above a crossover size. For tiny scenes the right answer is
  a linear scan. 60 fps at 3x3 is a separate problem: the cost is the number of
  `map()` calls made by shadows and transparent multi-hit shading, not the
  layout of the geometry.
- Games almost never sphere-trace a large analytic SDF CSG tree per pixel.
  They bake SDFs to volumes (UE mesh/global distance fields, Claybook's
  mipmapped world SDF) or to hierarchical point clouds (Dreams' final renderer)
  and use LOD, half-resolution passes, temporal filtering, and cone tracing.
  Research on procedural SDF acceleration (2025) instead embeds proxies/LOD
  nodes inside the construction tree rather than adding an external BVH.

---

## 2. What we built

### 2.1 CPU side

`src/lbvh.zig`

- `Aabb`: min/max, `unite`, `intersect`, center, contains, surface area.
- `morton(ix, iy, iz)`: 10-bit-per-axis Morton interleave into 30 bits.
- `mortonKey(center, scene, tag)`: `(morton << 32) | tag` so equal Morton cells
  break ties deterministically and keys are unique.
- `mergeSort` on the 64-bit keys.
- `buildRange(lo, hi)`: Karras-style binary radix tree on the sorted keys
  (find highest differing bit, binary search the split, recurse). Returns
  `2N - 1` nodes with a single root index.
- `build(gpa, leaves)`: computes scene bounds, Morton keys, sorts, builds.

`src/encode.zig`

- New record kinds: `header = 11`, `bvh_internal = 12`, `bvh_leaf = 13`. The
  `Instr` struct stays 80 bytes.
- Header record (`program[0]`): `material = root node index`,
  `_pad[0] = node count`, `_pad[1] = light start index`.
- Internal node: `centroid.xyz = AABB min`, `params0.xyz = AABB max`,
  `material = left child`, `_pad[0] = right child`.
- Leaf node: same bounds, `material = first instruction index`,
  `_pad[0] = instruction count`.
- Leaf instruction blocks are emitted after the node array, ordered by Morton
  order. Lights follow at `light_start`.
- Groups: the leading root-level union chain (up to the first non-union root
  op) is one compound group; each later root-level sibling is its own group.
  Group bounds: union = union, intersection = intersection, difference = left
  operand only. Primitives have analytic conservative AABBs (ellipsoid radii,
  orthotope half+round, orthoplex radius, simplex radius*sqrt(3), cylinder
  conservative support bound, toroid `(R+r, r, R+r)`).
- Lights-only scenes still emit a header with node count 0.

`src/test.lbvh.zig`, `src/test.tree.zig`

- Morton values, key tie-breaking, tree size `2n-1`, parent bounds contain
  children, empty tree, encoded bounds contain shapes, exactness of BVH
  `map()` versus linear evaluation over 400 random points, grid tree depth and
  max pending stack (3x3: depth 6, pending 6; 6x6: depth 8, pending 6;
  8x8: depth 8, pending 8), and a grid traversal-cost sample.
- `zig build test` passes.

### 2.2 Shader side (`src/web/shader.wgsl`)

- `evalRange(p, start, count)` keeps the original postfix evaluator, now over a
  slice of the program.
- `map(p)` walks the tree with `var stack: array<u32, 16>`, checks
  `boxDistSq` (squared distance, no sqrt), visits the nearer child first, and
  prunes with the current best distance.
- `shade()` loops from `hdr._pad.y` to `programLength` so it never rescans
  geometry.
- A temporary `const USE_BVH: bool` switch and `mapLinear()` were added for
  A/B timing. It is currently set to `false` (linear path active).

### 2.3 Stress page

- `src/stress.zig` builds an `n x n` grid of mixed primitives, a translucent
  floor, one directional and three orbiting point lights, re-encodes every
  frame.
- `src/stress/index.js` has a one-shot GPU timer: after 1 s it renders 4 passes
  to an offscreen texture and reports `gpuMs` next to rAF fps. This replaced a
  100-pass burst benchmark that hung the GPU.

---

## 3. Local measurements

Caveats:

- Single visible tab, other heavy tabs closed. Multi-tab runs skewed results
  badly (GPU contention / scheduler).
- rAF fps and the 4-pass GPU timer both include environment noise; the linear
  vs BVH difference was consistent across runs.
- All timings are at the stress page's fixed 720x480.

| scene | map mode | result |
|---|---|---|
| stress n=1 (floor + 1 shape, 12 instr) | linear | ~43 fps (~23 ms rAF) |
| stress n=1 | BVH | ~17-18 fps (~55-60 ms rAF) |
| stress n=3 (10 groups, 40 instr) | linear | ~8-20 fps (varied, ~50-120 ms) |
| stress n=3 | BVH | ~3-4 fps |

So even with only two leaves the BVH traversal is about 2.5x slower.

### 3.1 Pruning is not the problem

Host simulation (same tree, same encoded program) at 3x3:

- average nodes visited per `map()`: **6.8**
- average leaves evaluated per `map()`: **1.16**
- primary ray marching averages 15.3 steps on the sample image

The traversal reaches the nearest leaf and skips almost all the rest. The
time is spent in fixed per-node/per-call overhead on the GPU.

### 3.2 The 60 fps gap is mostly not geometry

At n=3 linear is still only ~50-120 ms. The work per pixel is roughly:

- primary march: 15-40 `map()` calls
- normal: 4 `map()` calls per hit (tetrahedron gradient)
- up to 6 transparent/opaque hits per primary ray
- per hit, per light: `shadowTint()` marches up to 32 shadow steps, each step
  one `map()` call, with up to 4 translucent crossings
- 4 lights in the stress scene (3 point + 1 directional)

Worst case that is hundreds of `map()` calls per pixel. Geometry layout can
only change the cost per call; the number of calls is driven by shadows,
transparent multi-hit, and resolution.

---

## 4. Why the BVH is slower on the GPU

### 4.1 Uniform vs divergent memory access

Linear scan (`mapLinear`):

```
for (var i = 0u; i < node_count; i++) { ... program[1 + i] ... }
```

`i` is identical for every pixel in a wavefront. The storage-buffer load is
broadcast and cache-friendly; all lanes execute the same loop count and the
same branches.

BVH traversal:

- `program[1 + ni]` has a different `ni` per pixel: scattered loads across
  possibly different cache lines.
- Pixels take different branches (leaf/internal, near/far child, pruning).
- Different pixels run different loop counts.

Karras, *Thinking Parallel, Part II* (NVIDIA, 2012) shows this effect directly
on GPUs: replacing recursive traversal with an iterative loop made collision
traversal 4x faster (3.8 ms -> 0.91 ms) purely by reducing execution
divergence, and ordering queries along the tree order gave another 2x
(0.91 -> 0.43 ms). His conclusion: on GPUs, divergence often matters more than
total work done. Our linear scan is the zero-divergence extreme.

Per-pixel SDF queries cannot easily be reordered like coherent ray packets, so
divergence between neighbouring pixels' traversal states is inherent to the
approach.

### 4.2 Node layout

Each BVH node currently lives in an 80-byte `Instr`:

- bounds are split across `centroid.xyz` and `params0.xyz`
- `rotation`, `params1` are unused
- children / range live in `material` and `_pad[0]`
- a traversal step loads the node plus both child nodes to compute their box
  distances before deciding which to push.

The literature's GPU nodes are compact (commonly ~32 bytes: AABB + child or
escape index), and wide nodes (BVH4/BVH8) or parent-stored child bounds reduce
the number of dependent loads per level.

Vaidyanathan, Woop, Benthin, *Wide BVH Traversal with a Short Stack* (2019):
compressed wide BVHs improve incoherent traversal through a smaller inner-node
working set and higher cache hit rate.

Lousada, Costa, Pereira, *Bandwidth and Memory Efficiency in Real-Time Ray
Tracing* (2017): reducing BVH memory bandwidth and footprint gave significant
traversal-time improvements.

### 4.3 The local stack

`var stack: array<u32, 16>` with dynamic index likely lives in per-thread
scratch/local memory. GPU traversal papers exist specifically because this is
costly:

- Laine, *Restart Trail for Stackless BVH Traversal* (HPG 2010): a stack can
  be prohibitively expensive in storage or memory bandwidth; restart trail
  removes the stack or replaces it with a fixed-size buffer.
- Binder & Keller, *Efficient Stackless Hierarchy Traversal on GPUs with
  Backtracking in Constant Time* (HPG 2016): stackless traversal with constant
  time/state backtracking outperforms stack-based GPU algorithms and reduces
  memory accesses.
- Vaidyanathan et al. (2019): a short stack of five entries comes close to a
  full traversal stack for wide BVHs and fits in on-chip memory.

Our 16-entry stack is small, but it is still per-pixel scratch and was one of
the suspects. Shrinking it from 32 to 16 entries changed n=1 only from ~17 to
~18.6 fps, so it is a minor factor compared with the divergent loads and loop
divergence. It is still worth removing later.

### 4.4 LBVH tree quality

- PBRT 4th ed., section 7.3.2-7.3.3: HLBVH builds faster and parallelizes
  well, but "does not build trees that are as effective as SAH"; SAH is the
  default in PBRT.
- Morton-order LBVH groups by object center, so a very large object like the
  stress floor (20 x 2 x 20 box) shares ancestor bounds with everything near
  its center and inflates those bounds. Our tree has depth 6-8 but the upper
  bounds span the whole scene because of the floor.
- Chunking large surfaces (floor/terrain into tiles) is the usual fix and
  keeps bounds tighter.

### 4.5 Distance queries are not ray queries

Our `map()` is a point-to-nearest-surface distance query, not a ray-triangle
intersection. Ytterlid & Shellshear, *BVH Split Strategies for Fast Distance
Queries* (JCGT 4(1), 2015):

- unlike collision detection, distance queries must reach the leaf level
  because traversal cannot stop when bounds merely stop overlapping;
- tight-fitting bounding volumes are essential for distance queries;
- their split strategies improved distance queries up to 5x and collision
  queries up to 2x versus standard split methods.

SAH-style tight bounds matter for distance queries too, which is another reason
pure centroid-LBVH with a giant floor is not the ideal long-term tree.

### 4.6 Crossover size

At 2 leaves, linear evaluates 2 leaf blocks with uniform loads; BVH evaluates
1 leaf but adds node loads, two box-distance computations per internal node,
divergence and stack traffic. At 10 leaves linear still wins. With a compact
node layout and a short/stackless traversal, the crossover moves lower, but
the exact number is unknown until measured. It may be tens or hundreds of
leaves.

---

## 5. Alternatives and related approaches

### 5.1 SAH, LBVH, HLBVH

| builder | split rule | build cost | tree quality | best fit |
|---|---|---|---|---|
| LBVH | Morton order of group centers, radix tree | sort + linear build, parallel-friendly | loose, ignores primitive size; big floor hurts | fast rebuilds of many similar objects |
| top-down SAH | minimize `area(L)*count(L) + area(R)*count(R)` over binned centroid splits | sequential per node | tighter, adapts to surface area | static or few hundred groups |
| HLBVH | LBVH treelets + SAH for upper levels | mostly parallel, SAH only at top | close to SAH on upper pruning levels | large dynamic scenes |

- PBRT 4th ed. uses SAH as default and notes HLBVH is faster to build but
  produces less effective trees.
- SAH is derived for ray traversal, not point-distance queries, but
  Ytterlid & Shellshear show tight bounds matter for distance queries and that
  split quality changes distance-query performance substantially.
- At our current 2-100 groups, build cost is irrelevant (microseconds in WASM);
  traversal quality and GPU overhead are what matter.

### 5.2 Octrees / quadtrees / grids

- Object-partitioning (BVH) vs space-partitioning (grids, octrees, k-d trees):
  a BVH stores each group once, so memory is bounded (`2N-1` nodes) and the
  traversal order is deterministic.
- A plain octree or uniform grid gives no distance bound when `p` is in an
  empty cell; `map(p)` needs a valid step distance, so a BVH's AABB lower bound
  is a more natural fit for sphere tracing.
- 2D quadtrees would only matter for the 2D scene tree, not the 3D raymarcher.
- Wide BVHs (BVH4/BVH8) are the useful "wider tree" variant on GPUs: fewer
  levels, multiple child bounds fetched together. Compression and short stacks
  are the main wins documented in Vaidyanathan et al. (2019).

### 5.3 Shader specialization / baked data

- Generating unrolled WGSL per scene removes interpreter loop overhead but
  still evaluates every shape unless bounds exist. It also adds a compile step
  and more shader variants; not chosen.
- Baked distance volumes / voxel SDFs would turn `map()` into a texture fetch
  and make shadows cheap, at the cost of memory, resolution limits, and a bake
  step. Worth considering if the target becomes a static Ocarina-of-Time-scale
  level, but it changes the modeller's editable-SDF model.
- For mostly static levels, caching the encoded program / BVH on the CPU and
  only refitting bounds for moving objects is the standard game approach. The
  stress page currently re-encodes and rebuilds every frame, which is fine at
  this size (0.04-0.1 ms) but not needed for static geometry.

---

## 6. How games and production engines handle SDF rendering

Two main families exist:

1. **Analytic / procedural SDFs** evaluated per query from a construction tree
   (CSG primitives and operators). fudum is here. The SDF is exact,
   editable, and memory-free, but every query costs tree evaluation.
2. **Baked SDF data**: 3D volume textures (often mipmapped or sparse bricks)
   or SDF-derived point clouds. Query cost becomes sampling or rasterization.
   This is what most shipped games do for SDF lighting and rendering.

### 6.1 Claybook (Second Order, GDC 2018)

Talk: Sebastian Aaltonen, "GPU-based clay simulation and ray-tracing tech in
Claybook". World and characters are SDF based; physics and fluid simulation run
on GPU; no baked lighting, AO or shadows.

How the world SDF is stored and traced:

- World SDF: 1024 x 1024 x 512, 8-bit signed, 586 MB with 5 mip levels.
  Distances in `[-4, +4]` voxels (1/32-voxel precision with 256 values per
  8 voxels). Max step distance in world space doubles per mip level.
- Brushes (32^3 to 128^3) are small offline-baked volume textures; the world
  SDF is generated on the GPU by combining brushes with translation/rotation/
  scale and smooth add/cut operations. Runtime cost is independent of the
  brush count because the result is a fixed volume.
- The raytracer marches the mip pyramid: step size comes from the current mip,
  `D == 1.0` moves to a coarser mip (long empty distances), small `D` moves to
  a finer mip and subtracts a half voxel. Mip maps improve cache locality.
- AO rays use low SDF mips for better cache locality, less bandwidth and soft
  long-distance AO; UE4 SSAO is still used for small-scale near AO. Soft
  shadows use sphere tracing with jittered shadow rays (approximate soft
  penumbra from the SDF along the light ray, triangulating current and previous
  samples, with UE4 temporal accumulation to hide banding).
- Ray-tracing timings from the talk, at 720p on base Xbox One: primary & AO
  rays 0.2 ms, cone-trace pre-pass 1.5 ms, shadow rays 1.7 ms, material &
  G-buffer 0.8 ms. On AMD Vega at 4K: 0.2 / 1.6 / 1.9 / 1.0 ms. They report a
  60 fps target on all consoles. The SDF world resolution was 1024x1024x512
  with 5 mips; ray-traced primaries, AO and shadows are composited with UE4's
  G-buffer and shadow cascades when integrated into UE4.

Takeaway for fudum: once a scene is static enough, converting the analytic
tree into a coarse mipmapped SDF volume makes `map()` a trilinear texture
lookup and long rays cheap. The cost is memory, a bake step, and resolution
limits (rounded corners, noise in distant mips).

### 6.2 Dreams (Media Molecule, SIGGRAPH 2015)

Official abstract (Alex Evans, "Learning from Failure", Advances in Real-Time
Rendering 2015): Dreams runs almost entirely on the PS4's compute unit (no
triangles); scenes are described through Operationally Transformed CSG trees
that are evaluated on the fly to high resolution signed distance fields, from
which the engine generates dense multi-resolution point clouds.

From the talk slides:

- A model is a list of simple SDF primitives ("edits", with add, subtract, or
  color-only), from 1 up to 100,000 edits. An early prototype stored compound
  SDF values in 83^3 fp16 volume blocks and meshed them with marching cubes.
- Later the evaluator hierarchically refined lists of primitives to sparse SDF
  output (the slides mention 3000+ instruction shaders for the sparse SDF
  output and a "Bricker" pipeline producing bricks and a filtered brick tree).
- The "brick engine" took the Gigavoxels brick tree, chose a cut through the
  tree of 8x8x8 bricks based on view distance for LOD, rasterized each brick
  cube, and then marched a short ray from the cube boundary to the surface.
  Bricks were stored in an atlas with no virtual-texturing indirection in the
  inner loop.
- The final renderer went further: the SDF became an intermediate
  representation. The evaluator produces a dense surface point cloud (roughly
  2 million surface voxels from up to ~900^3 voxel grids). Points are sorted in
  Hilbert order and split into clusters of ~256 points with tight bounding
  boxes and normal bounds. Each LOD/mip of the filtered SDF gets its own point
  cloud, clusters, and BVH. Compute shaders hierarchically cull and refine
  clusters (256 points down to 64, then next LOD), and each point becomes an
  instanced splat/brush stroke.

For fudum: even Dreams, with a full-time team and a console GPU, did not end
up sphere-tracing one huge analytic CSG tree per pixel for the final image.
It evaluated SDFs into hierarchical spatial data (bricks, then clustered point
clouds with per-LOD BVHs) and rendered that. The GPU BVH works there because
it indexes compact clusters/splats and is traversed in bulk compute waves, not
because it accelerates arbitrary SDF evaluation.

Note: details of the shipping PS4 renderer above are from the published talk
slides; a community reverse-engineering project (`rfurlan/dreams`) reports a
recovered pipeline of Bricker2 bricks/hull cubes, trilinear SDF-volume
raymarch, Hilbert-ordered Fleck surface samples, GBuffer A-D, deferred
shading and LPV GI. Treat that repo as unofficial.

### 6.3 Unreal Engine mesh and global distance fields (Epic)

Sources: Daniel Wright (Epic), "Dynamic Occlusion with Signed Distance
Fields", SIGGRAPH 2015 Advances in Real-Time Rendering; current UE
documentation for Mesh Distance Fields and Distance Field Soft Shadows.

- **Mesh Distance Fields**: per-mesh SDF volume texture generated offline by
  brute-force triangle ray tracing. Stores positive distance outside, negative
  inside. Default max 256 voxels per axis; resolution set per asset; corners
  are rounded by resolution; uniform scale/mirroring only; cannot be generated
  at runtime. Used for DFAO, Distance Field Shadows, Lumen software ray
  tracing, GPU particle collision, and material flow maps.
- **Global Distance Field**: composites per-object SDFs into camera-centered
  clipmaps (2015 talk: 4 clipmaps of 128^3 each, scrolled with movement,
  distant clipmaps updated less often). Near sample = accurate object SDF; far
  sample = low-res global SDF.
- **Cone tracing**: tracking the closest distance along a ray approximates a
  cone intersection at almost no extra cost, giving soft area shadows and sky
  occlusion with few cones. The 2015 talk used 9 cones as the lowest count
  that still gave good sky occlusion quality. Distance Field Shadows trace
  from the shaded point toward each light; cone from light vs object bounds is
  also used for culling. Object SDF redraw of instance bounds is GPU-driven
  (2 million tree instances in the Kite demo, 50k on screen at ~0.1 ms on
  PS4).
- **Performance / resolution**: at 1080p on a Radeon 7870, the 2015 talk
  reports DistanceFieldLighting 3.44 ms total (ConeTraceObjects 1.68 ms,
  ConeTraceGlobal 0.29 ms, other passes the rest); PS4 ~3.7 ms. Shadows are
  computed at half resolution with a depth-aware upsample, and TAA hides
  flicker. Grazing rays take many more steps (visible as white in the debug
  visualization).

Takeaway for fudum: production SDF lighting is baked volumes + clipmaps +
cone/AO-style approximate visibility at half resolution, with temporal
filtering. The shadow model is soft cone occlusion from the minimum distance,
not exact per-hit colored transparent crossings.

### 6.4 Recent research on accelerating procedural SDF trees

- **Embedded optimization nodes.** Pierre Hubert-Brierre, Eric Guerin, Adrien
  Peytavie, Eric Galin, "Accelerating Signed Distance Functions", Computer
  Graphics Forum 2025 (DOI 10.1111/cgf.70258). They insert proxy nodes and
  continuous LOD nodes directly into the SDF construction tree, avoiding an
  external octree or BVH. Proxy nodes replace a subtree with a cheap
  conservative bound when the query point is sufficiently far away; LOD nodes
  simplify geometry and use normal warping to restore detail. Lipschitz or
  conservative properties are preserved. Their 3889-node castle scene is up to
  ~400x faster for SDF evaluation, and the method plugs into sphere tracing
  and polygonization. It explicitly argues against external structures like
  octrees/BVHs for procedural SDFs.
- **Sphere Carving.** Hugo Schott, Theo Thonat, Thibaud Lambert, Eric Guerin,
  Eric Galin, Axel Paris, "Sphere Carving: Bounding Volumes for Signed
  Distance Fields", ACM Transactions on Graphics 2025 (DOI
  10.1145/3730845). Automatically computes tight bounding volumes for a
  procedural implicit surface using only conservative SDF queries (empty
  spheres shrunk iteratively toward the surface). Representation-agnostic,
  works for exact/Lipschitz SDFs, BlobTrees and neural models, and accelerates
  sphere tracing and polygonization.
- **RTSDF.** Yu Wei Tan, Nicholas Chua, Clarence Koh, Anand Bhojan, "RTSDF:
  Real-time Signed Distance Fields for Soft Shadow Approximation in Games",
  VISIGRAPP 2022 (DOI 10.5220/0010996200003124). Uses jump flooding plus ray
  tracing to generate approximate SDFs at runtime for soft shadows; motivated
  by the usual game situation where high-resolution SDFs are baked offline and
  represent rigid meshes only.

### 6.5 What this suggests for fudum

- fudum is in the analytic-CSG niche that Claybook/Dreams start from and then
  bake. For Ocarina-of-Time-scale static levels, a baked sparse SDF volume
  (bricks or mipmapped volume) with analytic SDF fallback near the edit point
  is the game-proven route for primary visibility and shadows.
- For the current analytic renderer, embedded per-group proxy bounds / LOD
  nodes (Hubert-Brierre et al.) are the SDF-specific alternative to the LBVH:
  they keep the tree self-contained, cost one cheap conservative distance
  evaluation per skipped subtree, and preserve sphere-tracing safety. The
  same idea as the BVH bounds, but without an external node array to fetch.
- For shadows at game frame rates, cone-trace soft shadows at half resolution
  with temporal reuse (UE approach) are far cheaper than exact per-crossing
  colored shadow rays. If colored transparent shadows must stay exact, budget
  the crossings per light and keep lights/resolution small.
- Dreams' clustered point cloud + BVH confirms BVH usefulness when the
  payload is compact and traversed coherently, not when each leaf runs a
  variable-size postfix SDF block per pixel.

### 6.6 AMD Brixelizer: real-time sparse distance fields (GDC 2023)

Talk: Lou Kramer (AMD), "Real-Time Sparse Distance Fields for Games", GDC
2023. Brixelizer is a library that generates sparse SDFs for games in real
time. This is the closest production match for fudum's goal: many SDFs,
dynamic updates, real-time traversal.

- Distance fields are dense in principle, but most space is empty. Sparse
  structures only store distance near surfaces and encode empty space
  differently.
- Output is a set of local distance fields called **Bricks**, placed only in
  grid cells that intersect a surface. Empty cells do not point to a brick.
  - Brick resolution: **8x8x8** (512 Brixels), encoding a 7x7x7 region.
  - Each Brixel is **8 bits** (`R8_UNORM`), distance normalized to the linear
    brick size, **512 bytes per brick**, stored in a 3D brick atlas.
- Bricks are generated in a GPU voxelization pipeline: voxelize triangle
  references, emit SDFs into bricks for non-empty voxels, fill empty Brixels
  with Eikonal / jump flooding, then build a bottom-up **3-level AABB tree**
  over brick bounds for ray traversal.
- Neighbouring bricks share border Brixel values and triangle-vs-brick AABB is
  expanded by `1/7 * brick_size`, giving C0 continuity across bricks.
- Brixelizer uses camera-centered **cascades**; each cascade has its own
  3-level AABB tree and allocates bricks in the same atlas. Static geometry is
  skipped when a voxel already has a brick (with a pre-pass to mark voxels
  touched by added/removed geometry); dynamic geometry has a separate cascade
  that is cleared and rebuilt and merged by `min` before the fill stage.
  Partial cascade updates use toroidal addressing and time slicing.
- Work balancing: one thread per triangle/voxel reference, thread-group shared
  memory redistribution, sub-voxel splitting for bricks with many triangles,
  and point approximations for triangles smaller than a voxel.
- There are explicit upper limits on references per frame and bricks per bake
  (fixed atlas size); cascade size/resolution must fit the scene.

Implications for fudum: this is the model for scaling a baked SDF to lots of
SDFs without a dense uniform grid. 8-bit Brixels + sparse 8^3 bricks are about
8x smaller per voxel than our current 8-byte dense grid and only pay for
surface bricks. An AABB tree over bricks replaces per-pixel analytic/BVH
evaluation and supports many more objects, while separate static/dynamic
cascades avoid re-baking the whole world for one moving object. The 8-bit
normalized brick distance is also a precision trade-off (rounded corners,
quantization), which the brick/cascade resolution must control.

### 6.7 Ray tracing SDF grids: intersection and continuous normals (JCGT 2022)

Paper: Herman Hansson Soderlund, Alex Evans, Tomas Akenine-Moller, "Ray
Tracing of Signed Distance Function Grids", Journal of Computer Graphics
Techniques 11(3), 2022 (NVIDIA). Directly about the rendering quality and
performance problems we just hit with the baked volume.

- SDF grids sample primitives/operators to a 3D grid; corners store signed
  distances. Sphere tracing has a weakness: steps get smaller near the
  surface, at silhouettes, and for secondary rays (shadows) shot from a hit
  point.
- A trilinear cell is not flat: the interpolated surface inside a voxel is a
  third-order polynomial. They compute the exact ray/voxel intersection
  analytically (cubic solver or repeated linear interpolation), which removes
  sphere-tracing convergence and silhouette issues and enables better shadow
  ray tests (e.g., terminate at first hit for opaque geometry).
- Normals from the analytic gradient are continuous inside a voxel (C2), but
  not across voxel borders. They present a continuous-normal method that
  evaluates the analytic normal in each neighbouring voxel and blends them.
- For acceleration, the fastest tested method on an RTX 3090 traces against a
  BVH built over all **non-empty voxels**, then applies the analytic cubic
  solver or repeated linear interpolation for intersection. They also give a
  shadow-ray optimization.

Implications for fudum: our current volume sphere tracer's noisy/shifted
surface hits, shadow banding and blocky silhouettes are expected from sphere
tracing a coarse trilinear grid. The direct fixes are: analytic or
repeated-linear voxel intersection, continuous blended normals across voxels,
and a compact acceleration structure over non-empty bricks/voxels.

### 6.8 Adaptive piecewise interpolation and tricubic reconstruction

Papers: Eduard Pujol and Antoni Chica, "Adaptive approximation of signed
distance fields through piecewise continuous interpolation", Computers &
Graphics 2023; "Rendering piecewise approximations of SDFs through analytic
intersections", Computers & Graphics 2024.

- 2023: an adaptive spatial structure stores trilinear or tricubic
  interpolants (values and derivatives) with an error threshold that decides
  when to subdivide a node. They minimize the number of field evaluations,
  guarantee C0 continuity for both variants, and preserve C1 between nodes of
  different levels for the tricubic version.
- 2024: ray/surface intersections are computed analytically in a narrow band
  around the surface instead of iterative sphere marching, with variable error
  depending on distance to the surface and skipping of empty/irrelevant
  regions.

Implications for fudum: higher-order reconstruction reduces faceting and
blocky normals, but only where the grid actually sampled the shape. An
adaptive grid (fine near surface/curvature, coarse in empty space) combines
much better with tricubic/filtered reconstruction than a uniform grid at fixed
resolution.

### 6.9 Sparse hierarchy context: GigaVoxels and ESVO

- Cyril Crassin et al., "GigaVoxels: Ray-Guided Streaming for Efficient and
  Detailed Voxel Rendering" (I3D 2009): adaptive hierarchical brick
  representation, ray-guided streaming and view-dependent refinement/LOD,
  prefiltered voxel data; the ancestor of Dreams' brick engine.
- Samuli Laine and Tero Karras, "Efficient Sparse Voxel Octrees" (I3D 2010):
  compact hierarchical voxel storage with contour data on a GPU. The paper
  analyzes storage vs detail trade-offs and is the reference for sparse
  hierarchical voxel layouts.

Implications for fudum: the progression from our dense grid to Brixelizer
sparse bricks or GigaVoxels-style ray-guided hierarchy is well documented;
the key is avoiding storage/iteration over empty space and choosing brick
resolution per cascade/LOD.

### 6.10 Concrete plan for the blocky baked volume in fudum

Based on 6.6-6.9, the blockiness comes from three separate choices, each with
a known fix:

1. **Dense uniform grid over the whole scene.** The 21x4x21 bounding box is
   dominated by the floor; replacing it with 8^3 bricks only where geometry
   exists (Brixelizer) and/or tight per-object volumes plus a coarse global
   volume for distant surfaces (UE) raises effective resolution for the same
   memory by orders of magnitude.
2. **Sphere tracing a trilinear grid instead of intersecting it.** Use
   analytic cubic voxel intersection or repeated linear interpolation
   (Soderlund et al. 2022) to get exact surface hits and silhouettes; blend
   analytic normals across voxel borders for smooth shading.
3. **Nearest-neighbour material and coarse distance.** Keep material regions
   from the analytic field at hit refinement or store sub-voxel surface data
   in the brick (Brixelizer contour/Brixel data), and use finer/adaptive cells
   near the surface or tricubic interpolation (Pujol & Chica) where needed.

Order of implementation for fudum:

1. Keep the analytic floor/background outside the volume (or use a separate
   coarse cascade) and tightly bound the baked object volume -> immediate ~3x
   finer voxels at the same voxel count.
2. Move from dense grid to sparse 8^3 bricks + AABB tree/atlas with static
   and dynamic brick sets (Brixelizer), using 8-bit distances and shared
   borders.
3. Replace sphere marching of the grid with analytic/repeated-linear voxel
   intersection + continuous normals (Soderlund et al.).
4. Only then consider tricubic/adaptive reconstruction (Pujol & Chica) or
   ray-guided streaming (GigaVoxels).

---

## 7. What the research suggests

1. **Use the linear scan below a threshold.** It is the faster GPU algorithm
   for small group counts and has zero divergence. Put a flag or compare leaf
   count in the header. Start threshold around 24-32 leaves.
2. **Compact GPU BVH nodes.** A dedicated node buffer (32 bytes per node:
   AABB min/max in half or f32 + child/escape index) instead of 80-byte
   `Instr` records. This may need a small JS change (extra storage binding or
   a separate node buffer); the program buffer stays for geometry/lights.
3. **Store both children's AABBs in the parent** (or use wide nodes) so one
   load tests both children and there are no dependent child loads before a
   pruning decision.
4. **Avoid a full local stack.** Short stack (a few entries in registers) with
   restart-from-root, or stackless traversal with parent/escape data. This is
   the main algorithmic direction in GPU BVH literature.
5. **Keep bounds tight for distance queries.** Chunk big surfaces or follow
   the distance-query split guidance; pure LBVH quality is a known trade-off.
6. **Test at the crossover.** Measure compact BVH versus linear at n=6 and
   n=8 once the small scene is fast; only lower the threshold when the BVH
   actually wins there.

---

## 8. What stands in the way of 60 fps on small scenes

Nothing to do with BVH: it is the number of `map()` calls.

Levers, in order of impact:

1. **Shadow budget.** `SHADOW_STEPS` is 32 and `SHADOW_HITS` is 4. Shadow rays
   run for every shaded hit. Lowering steps (16 or 12) and crossings (2-3)
   cuts a large fraction of map calls.
2. **Number of shaded hits.** Transparent floor plus up to 6 hits multiplies
   shading cost. Lower `MAX_HITS` or skip shading after a transmittance
   threshold (already stops at 0.01).
3. **Resolution.** Rendering at half resolution (360x240, 4x fewer fragments,
   upscaled pixelated) is the most reliable way to reach 60 fps on integrated
   hardware. Add a `scale` option to the stress page.
4. **Cheaper normals/shadows** are secondary; `normalAt` is 4 map calls per
   hit, shadow rays are far more.

Suggested experiments (one at a time, single tab):

- toggle shadow steps 32 -> 16 -> 12
- toggle shadow hits 4 -> 2
- toggle render scale 1.0 -> 0.5
- check n=1 and n=3 reach ~16 ms/frame before touching n=6/8

---

## 10. Applied: baked SDF volume (Claybook / UE distance fields)

Implemented after the research notes:

- `encode.zig`: `sceneBounds(program)` reads the root node AABB;
  `volumeFor(bounds, pad, target_voxel, max_dim)` builds a 3D grid covering
  the scene (padding 0.5, target voxel 0.10, max dim 224). Tested in
  `test.encode.zig`.
- `main.zig` / `stress.zig`: `Camera` gains `vol_min`, `vol_size`, `vol_dim`;
  `setupVolume()` fills them once after the first encode.
- `shader.wgsl`:
  - `evalScene(p)` is the analytic evaluator (linear leaf scan below 24
    leaves, LBVH above).
  - `@compute @workgroup_size(4,4,4) bakeMain` evaluates `evalScene` at each
    voxel center and writes `[distance bits, material]` into a storage buffer.
  - `map(p)` now does trilinear sampling of the volume, returning distance to
    the volume box outside it (Claybook mipmapped world SDF / UE mesh distance
    field approach; mips not implemented yet).
  - The fragment shader, normals, and shadow marching all use the baked
    volume. Full-quality settings restored (6 primary hits, 32 shadow steps,
    4 shadow crossings, light weight cutoff 0.01).
- `web/index.js` and `stress/index.js`: explicit bind group layout with a
  compute-visible storage buffer at binding 3; a compute pass dispatches the
  bake every frame before the render pass.

Measured (single tab, full 720x480, no resolution scaling):

- app scene: ~8 ms/frame, ~120 fps vsync cap, no console errors.
- stress n=3 (9 shapes + floor, 4 lights): ~94 fps, volume 211x42x211.
- stress n=6 (36 shapes + floor): ~39 fps, volume 211x42x211.

Known gaps / next steps from the references:

- Volume resolution is uniform and limited (211x42x211): small cutters and
  thin shells suffer; sparse bricks + mips (Claybook sparse mip masks, Dreams
  brick tree) are needed for larger worlds and fine detail.
- Some grazing floor/shadow banding and noisy cut surfaces remain; likely
  improved by higher/sample-aware resolution, shadow bias, and mip-aware
  marching.
- Dynamic scenes currently re-bake the whole volume every frame; static
  geometry should bake once and update only dirty bricks/regions (UE global
  distance field clipmaps, Dreams Bricker).
- Cone-traced soft shadows / half-res shadow pass / temporal accumulation
  from UE are still not implemented.

---

## 11. Applied for M3: half-res shadows + sparse bricks

References applied in the M3 pass:

- **UE distance-field shadows** (Epic 2015; UE Distance Field Soft Shadows):
  shadows at half resolution with depth-aware upsample and full-resolution
  fallback at silhouettes; cone visibility from minimum distance.
- **Claybook / Dreams deferred SDF rendering**: primary visibility separated
  from shading with a G-buffer (up to 6 transparent hits), rather than
  evaluating lighting/shadow cones inside a monolithic fragment loop.
- **AMD Brixelizer (Kramer, GDC 2023)**: 8x8x8 sparse surface bricks, separate
  static/dynamic updates, empty-space skipping. Our bricks store a 9x9x9
  shared-corner sample grid in an atlas (`src/bricks.zig`, skips empty cells
  by ray/cell boundary jumps) instead of an AABB tree; the floor/background
  leaf is the cached static cascade and all other leaves are the dynamic
  cascade rebuilt each frame.

Implementation (`src/web/shader.wgsl`, `src/bricks.zig`, `src/tiles.zig`):

- `primaryMain` compute: full-res analytic tile raymarch (8x8 workgroup ==
  8x8 tile, candidate groups staged in workgroup shared memory), normals, up
  to 6 hits, writes G-buffer `(position, weight, normal, material)`.
- `shadowMain` compute: half-res; for every half-res pixel and hit layer,
  traces all contributing lights with the same 24/12 cone steps and softness 4
  (`shadowBuf` tint + occluder material), writing `halfHit` depth/normal and
  `shadowBuf` tinted visibility per (hit, light).
- `lightMain` fragment: full-res deferred shading; samples half-res shadows
  with depth/normal-aware bilateral upsample, falls back to full-res cone
  trace for silhouette pixels with no valid halfres neighbour.
- `bakeStaticMain` / `bakeDynamicMain`: one workgroup per brick; static floor
  bricks bake once (`_take_static_dirty`), dynamic object bricks bake every
  frame. Atlas capacity 4096 bricks, 32768 cells; stress n=8 uses 392 static
  + 97 dynamic bricks.

Measured (single tab, full 720x480, scale 1, animated scenes):

- stress n=3: 120 fps cap; n=6: ~105-115 fps; n=8: ~80 fps (samples 76-94).
- app: ~120 fps cap, no console errors.
- Host tests 49/49 (`test.bricks.zig` covers static/dynamic split and cache).
- Fixed-time screenshot diff vs previous full-res shadows: n=3 mean 0.11/255;
  n=8 mean 0.51/255. Shadow quality constants unchanged (24/12 steps, all
  lights, 6 hits, softness 4).
- Temporal accumulation is not enabled: deterministic cone trace plus moving
  lights/objects would ghost without motion/light reprojection; half-res
  depth-aware upsample already matches full-res trace closely.

---

## 12. Applied for M5: 1k SDFs at 60 fps and closeup stress

Goal: 1024 SDF objects at 60+ fps at full 720x480 with full-quality shadows
(24/12 cone steps, all 4 lights, 6 primary hits, softness 4), including a
closeup view where objects are large and full-detail (no LOD / no analytic
fallback cut).

What changed, with references:

- **Tile proxy bounds / embedded proxies** (Hubert-Brierre et al. 2025;
  existing tile group table): near-plane clipping of projected AABBs. The old
  conservative "behind camera -> every tile" path made closeup 8x8 tiles
  contain ~324 candidate groups; clipping to the near plane reduced closeup
  candidates to avg ~3.7, max ~16 at the default view. Moving the camera low
  near the horizon raises candidates; max ~33 observed, so CAP is 48 (shared
  workgroup staging 48 groups) and `MAX_GROUPS` is 2048 to hold all 1025
  leaves of the 32x32 grid. Any tile that still exceeds CAP sets an overflow
  flag and falls back to full-scene BVH evaluation (correct, slower) rather
  than truncating its group list, which was the source of the blocky band
  artifacts in low-angle closeup views. Tile candidates are sorted along the
  tile-center ray and the primary ray starts at the nearest candidate AABB
  entry.
- **Primary evaluation**: workgroup-shared tile candidates (one 8x8 workgroup
  == one tile); fast paths for single-primitive and difference leaf groups in
  `mapTileHit`; analytic gradient normals for primitives and differences
  (`normalGroupFast`) with finite-difference fallback. Transparent 6-hit
  marching and analytic surfaces are unchanged.
- **Sparse 8^3 bricks** (Brixelizer, Kramer GDC 2023): local per-brick leaf
  candidate lists built in O(leaf x covered cells), compact candidate pool on
  the tile/accel buffer, floor leaf always included in dynamic bricks so
  static bricks are only needed in cells without dynamic bricks. Cell-range
  lower bound fixed; n=32 dynamic bricks dropped from 2027 to 1249, bake from
  ~3.0 ms to ~0.9 ms.
- **Layer-flattened half-res shadows**: `halfPrepMain` picks the surface for
  each half-res pixel/hit layer once (`halfHit` depth/normal + gbuf half-pos),
  `shadowFlatMain` dispatches one workgroup layer per hit layer (z=6) and
  loops lights per thread. This removed 4x inactive workgroups from the
  earlier flat-(layer,light) version and cut shadow pass time ~2x. Cone
  sampling inlines sparse map/trilinear lookup, precomputes voxel size,
  inverse ray direction and cell-exit data.
- **Lighting**: depth/normal-aware half-res upsample weights are computed once
  per hit (`computeHalfTap`) and reused across all contributing lights.
- **Stress scene**: `n` up to 32 (1024 objects, 3763 instructions), floor and
  camera scale with grid extent for n>8 so the full 1k grid fits the 224-voxel
  shadow volume at target 0.20 voxels; point light intensity/range scale by
  grid scale. `?view=close` tests the same 1024-object scene with a closeup
  camera (objects large, analytic geometry at full detail).

GPU timestamp breakdown at n=32 closeup (before cleanup, one tab):

- dynamic bake ~0.9 ms, primary ~5.6 ms, half-res shadow ~2.5 ms, lighting
  ~2.5 ms; total GPU ~13.9 ms.
- App: 120 fps cap, no console errors.

Measured (full 720x480, scale 1, animated stress, one tab):

| scene | fps |
|---|---|
| n=32 overview (1024 objects, 1458 static + 1249 dynamic bricks) | ~102-116 |
| n=32 closeup (`?view=close`) | ~61-70 |
| n=8 | ~115-120 |
| app | 120 cap |

Host tests: 50/50 pass, including 1024-object sparse brick atlas / candidate
pool test (`src/test.bricks.zig`). No browser console errors.

---

## 13. Sources

- Tero Karras, "Thinking Parallel, Part II: Tree Traversal on the GPU", NVIDIA
  Technical Blog, 2012. https://developer.nvidia.com/blog/thinking-parallel-part-ii-tree-traversal-gpu/
  - iterative vs recursive traversal, divergence, query ordering.
- Tero Karras, "Thinking Parallel, Part III: Tree Construction on the GPU",
  NVIDIA Technical Blog, 2012. https://developer.nvidia.com/blog/thinking-parallel-part-iii-tree-construction-gpu/
  - LBVH/radix tree construction and Morton ordering on GPUs.
- Matt Pharr, Wenzel Jakob, Greg Humphreys, *Physically Based Rendering*,
  4th ed., section 7.3 "Bounding Volume Hierarchies".
  https://www.pbr-book.org/4ed/Primitives_and_Intersection_Acceleration/Bounding_Volume_Hierarchies
  - SAH, HLBVH, tree quality comparison.
- "Bounding volume hierarchy", Wikipedia.
  https://en.wikipedia.org/wiki/Bounding_volume_hierarchy
  - compact linear BVH layout, iterative stack traversal, design goals.
- Robin Ytterlid, Evan Shellshear, "BVH Split Strategies for Fast Distance
  Queries", Journal of Computer Graphics Techniques 4(1), 2015.
  https://jcgt.org/published/0004/01/01/paper.pdf
  - distance queries must traverse to leaves; tight bounds; up to 5x improvement.
- Samuli Laine, "Restart Trail for Stackless BVH Traversal", HPG 2010.
  https://doi.org/10.2312/eggh/hpg10/107-111
  - stack cost and stackless/fixed-buffer traversal.
- Karthik Vaidyanathan, Sven Woop, Carsten Benthin, "Wide BVH Traversal with a
  Short Stack", HPG 2019. https://doi.org/10.2312/hpg.20191190
  - compressed wide BVHs, cache working set, 5-entry short stack.
- Nikolaus Binder, Alexander Keller, "Efficient Stackless Hierarchy Traversal
  on GPUs with Backtracking in Constant Time", HPG 2016.
  https://doi.org/10.2312/hpg.20161191
  - constant-time stackless traversal, reduced memory access.
- Daniel Meister, Jakub Bokšanský, Michael Guthe, Jiří Bittner, "On Ray
  Reordering Techniques for Faster GPU Ray Tracing", I3D 2020.
  https://doi.org/10.1145/3384382.3384534
  - coherence/ordering yields 1.3-2x trace speedups on recent GPUs.
- Pedro Lousada, Vasco S. Costa, João Madeiras Pereira, "Bandwidth and Memory
  Efficiency in Real-Time Ray Tracing", 2017.
  http://hdl.handle.net/11025/26279
  - BVH compression/memory bandwidth impact on traversal.

Game / SDF production sources:

- Sebastian Aaltonen (Second Order), "GPU-based clay simulation and ray-tracing
  tech in Claybook", GDC 2018.
  https://media.gdcvault.com/gdc2018/presentations/Aaltonen_Sebastian_GPU_Based_Clay.pdf
  - mipmapped 1024x1024x512 world SDF, baked brush volumes, mip-pyramid
    raymarching, AO/shadow costs.
- Alex Evans (Media Molecule), "Learning from Failure: a Survey of Promising,
  Unconventional and Mostly Abandoned Renderers for 'Dreams PS4', a Geometrically
  Dense, Painterly UGC Game", Advances in Real-Time Rendering, SIGGRAPH 2015.
  https://advances.realtimerendering.com/s2015/
  - abstract, slides: CSG edits, sparse SDF bricks, brick engine, final point
    cloud clusters + per-LOD BVH.
- Daniel Wright (Epic Games), "Dynamic Occlusion with Signed Distance Fields",
  Advances in Real-Time Rendering, SIGGRAPH 2015.
  https://advances.realtimerendering.com/s2015/DynamicOcclusionWithSignedDistanceFields.pdf
  - mesh distance fields, global distance field clipmaps, cone tracing, 9 cones,
    half-res, 1080p cost breakdown, grazing-step cost.
- Epic Games, "Mesh Distance Fields in Unreal Engine".
  https://dev.epicgames.com/documentation/unreal-engine/mesh-distance-fields-in-unreal-engine?lang=en-US
  - offline per-mesh volume textures, global distance field clipmaps, Lumen
    software ray tracing, resolution/limits.
- Epic Games, "Distance Field Soft Shadows in Unreal Engine".
  https://dev.epicgames.com/documentation/en-us/unreal-engine/distance-field-soft-shadows-in-unreal-engine
  - cone approximation from closest distance, half-resolution shadows with
    depth-aware upsample, TAA.
- `rfurlan/dreams` (unofficial reverse engineering of Dreams' renderer).
  https://github.com/rfurlan/dreams
  - recovered Bricker2/Hull/Fleck pipeline, SDF-volume raymarch port.
- Pierre Hubert-Brierre, Eric Guerin, Adrien Peytavie, Eric Galin,
  "Accelerating Signed Distance Functions", Computer Graphics Forum, 2025.
  https://doi.org/10.1111/cgf.70258 (PDF:
  https://perso.liris.cnrs.fr/eric.galin/Articles/2025-lod.pdf)
  - proxy and continuous LOD nodes embedded in SDF construction trees, no
    external octree/BVH, up to three orders of magnitude speedup.
- Hugo Schott, Theo Thonat, Thibaud Lambert, Eric Guerin, Eric Galin, Axel
  Paris, "Sphere Carving: Bounding Volumes for Signed Distance Fields", ACM
  Transactions on Graphics, 2025. https://doi.org/10.1145/3730845
  - automatic tight bounding volumes from conservative SDF queries.
- Yu Wei Tan, Nicholas Chua, Clarence Koh, Anand Bhojan, "RTSDF: Real-time
  Signed Distance Fields for Soft Shadow Approximation in Games", VISIGRAPP
  2022. https://doi.org/10.5220/0010996200003124
  - runtime SDF generation with jump flooding + ray tracing for soft shadows.
- Lou Kramer (AMD), "Real-Time Sparse Distance Fields for Games", GDC 2023.
  https://gpuopen.com/download/GDC-2023-Sparse-Distance-Fields-For-Games.pdf
  - Brixelizer: sparse 8x8x8 bricks, 8-bit Brixels in a 3D atlas, 3-level AABB
    trees, camera cascades, static/dynamic brick updates, partial updates.
- Herman Hansson Soderlund, Alex Evans, Tomas Akenine-Moller, "Ray Tracing of
  Signed Distance Function Grids", Journal of Computer Graphics Techniques
  11(3), 2022. https://jcgt.org/published/0011/03/06/
  - analytic trilinear cubic intersection, repeated linear interpolation,
    continuous blended normals, BVH over non-empty voxels, shadow ray tests.
- Eduard Pujol, Antoni Chica, "Adaptive approximation of signed distance fields
  through piecewise continuous interpolation", Computers & Graphics, 2023.
  https://doi.org/10.1016/j.cag.2023.06.020
  - error-driven adaptive trilinear/tricubic cells, C0/C1 continuity.
- Eduard Pujol, Antoni Chica, "Rendering piecewise approximations of SDFs
  through analytic intersections", Computers & Graphics, 2024.
  https://doi.org/10.1016/j.cag.2024.103981
  - analytic narrow-band intersections, variable error by distance.
- Cyril Crassin et al., "GigaVoxels: Ray-Guided Streaming for Efficient and
  Detailed Voxel Rendering", I3D 2009. https://doi.org/10.1145/1507149.1507152
  (PDF: https://maverick.inria.fr/Publications/2009/CNLE09/CNLE09.pdf)
  - hierarchical bricks, ray-guided streaming, LOD.
- Samuli Laine, Tero Karras, "Efficient Sparse Voxel Octrees", I3D 2010.
  https://doi.org/10.1145/1730804.1730814 (PDF:
  https://research.nvidia.com/sites/default/files/publications/laine2010i3d_paper.pdf)
  - compact sparse hierarchical voxel storage and contour data on GPUs.

Local files:

- `src/lbvh.zig`, `src/encode.zig`, `src/test.lbvh.zig`, `src/test.tree.zig`
- `src/web/shader.wgsl` (`map`, `mapLinear`, `evalRange`, `shadowTint`)
- `src/stress.zig`, `src/stress/index.js`
- `src/shadowlab.zig`, `src/shadowlab/*`, `docs/shadow-lab.md` (feature/shadow-lab)

---

## 14. Radiance Cascades lab (2D)

The Radiance Cascades prototype (Flatland 2D lab on branch
feature/radiance-cascades) is documented in docs/radiance-cascades.md. Sources:
Sannikov, *Radiance Cascades* (Raikiri/RadianceCascadesPaper, Flatland section);
Freeman, Sannikov, Margel, *Holographic Radiance Cascades for 2D Global
Illumination* (arXiv:2505.02041); Freeman et al., *Split Radiance Cascades*
(arXiv:2607.20384). It is a standalone page (zig-out/cascades/) and does not
change the app renderer or direct shadows.


### 14.1 3D screenspace probe lab

The follow-up 3D lab (screen-space probes with world-space radiance intervals,
Sannikov's screen-space probe section; Holographic/Split RC interval merging)
is documented in docs/radiance-cascades-3d.md. It lives in a separate page
(zig-out/cascades3d/) and is not wired into the app renderer or lightMain.
Default: 72x48 probes, 8x8 directions, 4 cascades, t0=1.0, 456k texels; final
view vs 512 spp reference mean 1.72/255; GPU ~5.8 ms median at 720x480.


### 14.2 RC3D stress harness (1k SDFs)

The RC3D stress page (zig-out/rc3dstress/, src/rc3dstress*) runs the 3D
radiance cascades passes on the existing 1k-SDF stress scene and sparse brick
pipeline; measurements, ramp-up safety and simplifications are recorded in
docs/radiance-cascades-3d.md. At n=32 (1024 objects) the RC passes add
~1.2 ms (overview, ~99 fps total) and ~1.6 ms (closeup, ~68 fps total) with
default 456k RC texels; atmosphere/bounce source is unshadowed direct.


### 14.3 RC3D stress validation (updated)

The RC3D stress page now includes 3 moving emissive orbs, optional emissive
grid objects (?emit=N), source modes (both/emitters/lights), a progressive
brick-space hemisphere reference with view modes and readback compare, and
fill-raymarch counters/per-pass timings. See docs/radiance-cascades-3d.md for
performance and validation tables (n=32 overview ~97 fps, RC ~1.3 ms; closeup
~57-64 fps, RC ~1.7-2 ms; indirect-view compare mean 7.4-9.0/255 at 256 spp).


### 14.4 Dim gallery + fly camera for RC3D

RC3D stress adds a ?scene=dim gallery preset (layered floating clusters of the
n x n SDF grid, dim direct lights, 10 emissive orbs) and first-person fly
controls in the shared camera helper (option {fly:true}; orbit default
unchanged). Dim default n=10: ~96-106 fps, GPU ~6.5-7.5 ms, RC ~1.1 ms;
validation at 256 spp indirect: mean 3.21/255 both, 3.69 emitters-only, with
emitters supplying ~87% of indirect linear energy. Details in
docs/radiance-cascades-3d.md.

## 15. Shadow lab (feature/shadow-lab, source variant integrated)

The shadow lab isolates shadow variants from the app so they can be measured
against a brute-force analytic area-light reference before changing
`src/web/shader.wgsl`. It keeps the baseline half-res cone trace + sparse
bricks (UE distance-field shadows, Brixelizer-style bricks) and compares:

- pre-integration baseline (`SHADOW_SOFTNESS=4`, closest-occluder `tintFor`);
- IQ closest-point penumbra triangulation (https://iquilezles.org/articles/rmshadows/);
- Beer-Lambert multi-occluder tint accumulation;
- per-light source sizes (directional half-angle, point radius) setting the
  cone sharpness.

Initial 128-spp layer-0 reference results on the `contact` and `stack` scenes:
per-light source size is the only variant that clearly beats the baseline
(contact mean 0.869 -> 0.350/255, RMSE 5.02 -> 2.54; stack mean 0.998 -> 0.496,
RMSE 6.13 -> 4.10). IQ triangulation needs continuous sphere-trace spacing and
breaks on brick jumps/capped steps; Beer accumulation does not improve these
scenes; a shared few-pixel edge residual (max ~104-167/255) remains. Details,
tables, perf and next steps: `docs/shadow-lab.md`.

Integration done: the `source` variant now runs in `src/web/shader.wgsl` for
the app and stress pages. `sdf.zig` light shapes store `light_point.radius` and
`light_directional.angle`; `encode.zig` packs them into `params0.w`
(`Instr` layout unchanged); `coneSharpness` derives per-light cone sharpness
(clamped `[0.25, 128]`) for both half-res shadows and the full-res fallback.
Steps (24/12), lights, hits, resolution and the tint formula are unchanged.
App: 119.8 fps average, no console errors. Stress n=32: overview
113.7-119.9 fps, closeup 66.4-77.7 fps, no console errors. `iq`/`beer` remain
lab-only; edge residual is an accepted/documented contact-line limitation
(`docs/shadow-lab.md`), not a blocker.

## 16. Applied: app radiance cascades indirect (`feature/rc-integration`)

Radiance Cascades are now an indirect/ambient addition in the app renderer on
`feature/rc-integration` (off `main`; docs `docs/radiance-cascades-3d.md`,
section "App integration"). References: Sannikov screen-space probes with
world-space intervals; Holographic/Split Radiance Cascades interval merging;
UE distance-field cone shadows + shadow lab source sizes for shadowed
bounce-hit light.

- `src/web/rc.wgsl` runs `probePrep -> fill -> merge -> probeIrr -> resolve`
  against app G-buffer layer 0 and the sparse brick atlas. Bounce-hit direct
  light is shadowed with the same sparse-brick cone test as the direct pass
  (`bounceConeTint`, 24 steps, per-light source sharpness), avoiding unshadowed
  indirect leaks.
- `src/web/comp.wgsl` renders direct `lightMain` to an offscreen
  `rgba16float` target and composites `weight * albedo * rcInd` for layer 0
  (linear clamp, no tone mapping). `lightMain` and its bind layout 0..8 are
  unchanged, so stress/lab pages are unaffected and the 8-storage-buffer
  default limit is respected.
- Simplifications: layer-0 only, first brick hit treated as an opaque diffuse
  bounce (albedo-only; alpha layering stays direct), single bounce, no
  temporal accumulation. After the materials branch (M9, `docs/materials.md`)
  the app has emissive materials (orbs 10-12) and emission-aware RC bounce
  source; metallic diffuse is suppressed and emission is shaded in the direct
  pass.
- Dim gallery main scene (`feature/dim-main-scene`): 10x10 floating object
  grid (100 objects + floor) with 4 moving direct lights and fly camera
  controls. Initially shipped without emissive materials (default
  `?lights=0.25`, no orbs; 110.9-114.1 fps, total GPU 8.00-8.45 ms, rc
  1.90-2.23 ms). The materials branch (`feature/materials`, M9) restored 10
  emissive orbs with emission-aware RC source, default `?lights=0.15`; measured
  114.8-120 fps, total GPU 7.34-7.93 ms (rc 1.51-1.97 ms), `?rc=0` 120 fps /
  5.44 ms. Host tests 56/56 on materials branch; no console errors; fly W and
  R verified. Shadowed bounce source is not yet validated against an
  independent brute-force reference; lab edge residual is accepted as a
  documented contact-line limitation (`docs/shadow-lab.md`).

## 17. Materials (`feature/materials`, PBR params + emission)

Design record: `docs/materials.md`. `encode.Material` is now 48 bytes
(`albedo`, `params = {metallic, roughness, specular, ior}`, `emission = {rgb,
strength}`) with defaults for the new fields; WGSL `Material` structs in app
shaders match. `shadeDeferred` does diffuse `base*(1-metallic)`, direct GGX
specular (Schlick-GGX geometry, Schlick/Fresnel F0, specular 0.5 -> 0.04) with
tinted shadow visibility, and emission radiance. `rc.wgsl` bounce source is
emission + shadowed direct diffuse; `comp.wgsl` indirect uses diffuse
`albedo*(1-metallic)` only. Materials 10-12 are emissive orbs (10 restored in
the gallery), 13/14 are metallic examples kept out of the scene until
reflections exist, 15 is glossy ceramic placed in the grid. `?lights=0.15`
default. Measured 114.8-120 fps / 7.34-7.93 ms with RC, `?rc=0` 120 fps /
5.44 ms; 56/56 host tests. `feature/reflections` was created off `main`
(`16983c9`) and fast-forwarded to `3cd10f8` to consume these material fields.

## 18. Reflections (`feature/reflections`, single-bounce brick ray)

Design record: `docs/reflections.md`. `src/web/refl.wgsl` traces one mirror
reflection ray per layer-0 pixel through the sparse-brick interval tracer
from the RC3D work; hits shade as `emission + shadowed direct diffuse`
(same 24-step cone shadow test and per-light source sizes as direct/RC),
misses return sky radiance. `envBRDFApprox` (Karis/UE4 mobile environment
BRDF) weights by `F0 = mix(0.16*specular^2, base, metallic)`; rough lobes
blend traced radiance toward sky by `roughness^2 * 0.85` (approximation, no
multi-ray glossy). `comp.wgsl` adds `weight * reflBuf` on layer 0
(`?refl=0` toggle); metallic 13/14 are now placed in the gallery
(`grid_mats = {0,1,5,6,7,15,13,14}`). Measured default scene: reflections on
106.6-120 fps / total GPU 7.73-8.72 ms (refl 1.25-1.70 ms); `?refl=0`
120 fps / 6.49-6.82 ms; `?rc=0` + refl 120 fps / 6.95 ms; host tests 56/56;
no console errors. Merged to `main` (`0afbfcc`) and synced into `stress-tests`
(`539395c`); a stress-test follow-up optimization (`39a02a1`: folded
Smith-Schlick visibility divide, precomputed alpha/a2/k, multiply Fresnel,
simplified GGX) restored 32x32 stress closeup from 24 fps to 58-72 fps.
Stress follow-up results: `/stress/?n=32` 94.6-108.7 fps, closeup 58.2-72.5,
n=8 101.9-112.6; rc3dstress ramp to n=32 done (avg 94.9 fps, worst 14.3 ms,
GPU 10.16 ms), closeup 53.9-62.2 fps, dim 114.7-118.1 fps; `/web/` 90.4-104.4
fps (GPU 8.52-10.03 ms); no console errors; 61/61 tests on `stress-tests`.
Limitations: single mirror bounce, direct+emission hit source only, rough =
sky blend, layer-0 only, ior reserved/unused, simple sky fallback, no
temporal accumulation; later materials branch adds alpha scaling to bounce
source.

## 19. Material transparency + metallic/emission (`feature/material-transparency`)

Design details: `docs/materials.md`. Alpha remains opacity (weight =
trans*alpha). Primary/direct already weighted all terms; `rc.wgsl` and
`refl.wgsl` bounce/reflection sources now multiply by opacity:
`opacity * (emission + diffuse * shadowedDirect)`, so transparent emitters
and metals match direct layer energy instead of feeding full-strength light
into RC/reflections. Added gallery materials 16 (translucent blue metal) and
17 (translucent warm emitter); showcase spheres at `(±3.6, 2.7, 7.1)` so the
combinations are clearly visible; `grid_mats = {0,1,5,6,7,15,13,14,16,17}`.
Single-hit bounce approximation still applies (no shell continuation).
Measured default app 88.5-99.5 fps after warmup (one tab), GPU 9.04-10.94 ms;
56/56 host tests; no console errors. Stress tests get a separate
diverse-material palette on `feature/stress-material-diversity` (stress-tests
branch).


## 20. Stress material diversity (`feature/stress-material-diversity`)

`src/stress.zig` and `src/rc3dstress.zig` now use the full 18-material palette
and `grid_mats = {0,1,5,6,7,15,13,14,16,17}`, so the grid mixes translucent
dielectrics, steel/gold/metallic, glossy ceramic, emissive orbs, translucent
metal and translucent emitter. `src/rc3dstress/rc.wgsl` reads
`material.emission`, uses diffuse `albedo*(1-metallic)` and opacity-scaled
bounce source radiance, weights resolve/reference-resolve by diffuse*opacity,
and detects emitter hits by nonzero emission; `composite.wgsl` drops the old
duplicate emission add since direct shading already includes it. Measured:
`/stress/?n=8` 120 fps, n=32 overview 103.1-120 fps, closeup 72.9-77.5 fps;
`/rc3dstress/?scene=dim` 120 fps / GPU 7.14 ms, closeup 58.1-65.3 fps / GPU
15.01 ms, ramp n=32 done avg 97.9 fps / worst 15.2 ms / GPU 9.96 ms; 61/61
tests, no console errors. Details in `docs/materials.md`.
