# PrismFlow declarative recipe roadmap

**Status.** The recipe executor reached the release candidate stage. The original execution loop and `lastEffects` remain available for comparison. Removing them at D78 depends on verified equivalence. The [release candidate report](render-recipe-release-candidate.md) distinguishes implementation and build evidence from outstanding pixel checks, runtime tests, and hardware measurements. See the [migration guide](render-recipe-migration.md) for integration.

This document preserves the original effort estimates and acceptance criteria. Week, day, and task IDs are planning references. They do not certify that a test ran. The [declarative recipe design](../README.md#declarative-recipes) keeps `MavRenderRecipe.effects` as the single editable list of operations and derives dependencies from input references. The [explicit graph proposal](render-graph-architecture.md) explores a separate interface.

## Milestones and dependencies

The estimate assumes one full-time Swift and Metal developer working five days per week. The 61 tasks span 85 working days, followed by up to five days of contingency. D01 means the first working day. The original plan placed branch and session demonstrations at weeks 12 and 15 and candidate review at week 17.

| Milestone | Weeks | Days | Effort in days | Acceptance goal |
| --- | --- | --- | ---: | --- |
| [R0 · Baseline](#r0-baseline) | W01 | D01–D05 | 5 | Reproducible legacy pixels, errors, and timing |
| [R1 · Recipes](#r1-recipes) | W02–W03 | D06–D15 | 10 | CPU-only editing, branches, subrecipes, archive compatibility |
| [R2 · Compilation](#r2-compilation) | W04–W05 | D16–D25 | 10 | Deterministic order, required inputs, and resources for each output |
| [R3 · Resources](#r3-resources) | W06–W07 | D26–D35 | 10 | GPU execution, reuse, reduction, and cancellation |
| [R4 · Algorithms](#r4-algorithms) | W08–W10 | D36–D50 | 15 | Legacy parity, external filters, BLC history, DCP dehazing |
| [R5 · Execution](#r5-execution) | W11–W12 | D51–D60 | 10 | Shared input, two branches, blend, and LUT through public APIs |
| [R6 · Sessions](#r6-sessions) | W13–W15 | D61–D75 | 15 | Frame matching, independent preview, recording, and snapshots |
| [R7 · Release](#r7-release) | W16–W17 | D76–D85 | 10 | Independent host, old and new recipes, device report |
| [W18 · Retesting](#w18-retesting) | W18 | D86–D90 | 5 | Fix blockers and retest affected configurations |

Each milestone depends on the preceding acceptance evidence. Prepare fixtures and documentation in parallel while resolving defects. Reassess remaining work at W03, W07, W12, and W15. Scope includes SDK code, tests, an independent host, Swift and Dart examples, migration documentation, an XCFramework, and reports. The host supplies capture, encoding, and streaming.

See also [implementation milestones](../README.md#implementation-milestones-and-acceptance-tests), [source index](#source-index), [acceptance tests](#acceptance-tests), and [risks](#risks).

## R0 Baseline

**W01 · T01–T03.** Start with the [renderer](../PrismFlow/API/MavRenderer.swift), [pipeline](../PrismFlow/Pipeline/MavRenderPipeline.swift), and [Xcode project](../PrismFlow.xcodeproj/project.pbxproj). The test target and fixtures below are planned deliverables. Arrange physical devices, independent host access, and dual input early.

- **D01.** Set up `PrismFlowTests`, a shared scheme, and fixtures. Separate CPU tests from Metal tests. Record the Xcode, Metal toolchain, SDK, signing environment, device list, repeatable command, and report.
- **D02.** Archive empty chains, repeated exposure, disabled steps, independent custom parameters, LUT, crop, layers, and masks. Read both `isEnabled` and `isEnable`. Verify legacy output writes `isEnable`.
- **D03.** Generate grayscale ramps, red and blue patches, corner markers, translucent edges, 1 × 1 and 257 × 129 images, BGRA, both NV12 ranges, and timestamped video. Save CPU reference values for exposure, thresholding, and premultiplied compositing.
- **D04.** Compare low light, headlights, backlighting, and haze with default and Gentle settings where available. Exercise LLIE, HLC, BLC, DCP, four offscreen methods, preview, custom binding failure, and cancellation. Record size, format, attachments, timing, and error location.
- **D05.** Run the [archive script](../scripts/build-xcframework.sh), load the package in a separate iOS app, and render exposure plus LUT. Freeze inputs, expected values, comparison domains, tolerances, and build details. Record hardware gaps separately.

**M0 passes** when a second run in the same environment automatically compares pixels, metadata, and errors. Preserve the original references for all later comparisons.

## R1 Recipes

### W02 · Values, inputs, and step identity

**D06–D10 · T04–T07.** Define typed [result references](../PrismFlow/API/MavRecipeValue.swift), [input sources](../PrismFlow/API/MavRecipeInput.swift), and [named outputs](../PrismFlow/API/MavRecipeOutput.swift). A result identifies an instance, port, and value type. Distinguish images, masks, luminance, buffers, and analysis. Inputs may reference the main canvas, previous step, named input, specific result, or static resource. Bind `background`, `foreground`, and `mask` by name.

Preserve [MavFilterStep](../PrismFlow/API/MavFilterStep.swift) initializers, factories, `isEnable`, and custom data. Optional IDs, bindings, and operation versions must preserve legacy equality. Avoid random IDs on legacy steps. In [MavRenderRecipe](../PrismFlow/API/MavRenderRecipe.swift), `source` means the canvas after geometry. Apply layers in order to the primary result. Named outputs can select intermediate or final results.

Check empty chains, append, replacement, `swapAt`, explicit references across moves, disabled passthrough, background fallback, deletion of referenced steps, and multiple outputs without a default. After editing `effects` directly, call `validateReferences()`. The safe editors `removeEffect(id:)`, `setInput(_:for:port:)`, and `setEnabled(_:for:)` preserve the original recipe on validation failure.

### W03 · Builder, subrecipes, and archives

**D11–D15 · T08–T10.** Exercise [MavRecipeBuilder](../PrismFlow/API/MavRecipeBuilder.swift) through `source`, `input(_:)`, `apply(_:to:)`, `output(_:id:)`, and `build()`. Persist generated IDs and reject references from another builder. Build a diamond with chained image references and closures. Both branches must share one upstream result, and the finished recipe retains serializable values only.

Test subrecipe input mapping, parameter overrides, returned values, instance isolation, and recursion. Compare dependency tables before and after expansion. Round-trip unversioned legacy archives and versioned `schemaVersion` archives through Swift → Dart → Swift. Verify custom data bytes, reject unknown versions and operations, and preserve error type, array index, instance path, and port. An older executor must reject explicit branches it cannot represent.

**M1 passes** when linear, branched, nested, and multi-output recipes can be created, edited, and restored without a GPU. Share valid and invalid archive fixtures with the compiler and Dart integration.

## R2 Compilation

### W04 · Logical plans

**D16–D20 · T11–T15.** In [Compiler](../PrismFlow/Compiler/), describe texture dimensions, format, access, storage, color, alpha, buffer length, and alignment. Reject invalid dimensions, overflow, and incompatible formats. Exercise compute, render, blit copy and fill, binding indices, parameter layouts, 2D grids, complete 1D groups, a single thread, buffer-only output, and two texture outputs.

An operation describes ports, validation, bypass, format inference, passes, and history. Test one input, two inputs, and multiple results. Keep the plan immutable and traceable to the original recipe paths. Include logical resources, slot mappings, I/O, history, and byte estimates. Frame images belong to jobs. Normalize empty and legacy chains, crops, and layers into the same representation.

### W05 · Dependencies and output selection

**D21–D25 · T16–T17.** Expand subrecipes, index instances and ports, and diagnose duplicate IDs, missing inputs, invalid references, and type errors. Apply a stable topological sort to same-frame dependencies and store temporal edges separately. Report full cycles. Keep two independent exposures distinct.

Apply legal bypasses and trace requested outputs and state writes upstream. A rear-only snapshot must skip front input, unused LUTs, and external implementations while still validating structure. Infer orientation, dimensions, crop, coordinates, color, and alpha. Keep native Y′ distinct from linear RGB luminance. Share identical instances and specifications. Branch before sampling semantics diverge.

**M2 passes** when repeated compilation produces stable plans for a chain, diamond, rear-only snapshot, and preview plus recording. Count shared operations, verify that idle snapshots produce no CPU readback, and retain logical access traces for R3.

## R3 Resources

### W06 · Slots and frame ownership

**D26–D30 · T18–T21.** Measure first writes, final reads, and holders, including outputs, readback, and history. Assign compatible physical slots by format, dimensions, usage, and access ordering. Reject undeclared in-place aliasing. Compare pixels and peak memory with reuse on and off. The reference chain uses two primary working textures and the diamond uses three.

Use [texture leases](../PrismFlow/Runtime/MavTexturePool.swift) and buffer pools keyed by device, capacity, alignment, and storage. Exercise precommit exits, GPU errors, normal completion, and delayed consumers. Clear statistics even when reusing nonzero buffers. Keep history separate from scratch storage. Bind frame ID, plan, inputs, parameters, LUTs, textures, and buffers in the frame context. Retain Core Video mappings through completion and compare two frames with different snapshots.

### W07 · Encoding and budgets

**D31–D35 · T22–T23.** Preserve device and library boundaries in [MavMetalContext](../PrismFlow/Runtime/MavMetalContext.swift) and [MavPipelineStateCache](../PrismFlow/Runtime/MavPipelineStateCache.swift). Exercise [MavRenderJob](../PrismFlow/Pipeline/MavRenderJob.swift) with indexed textures, buffers, constants, DCP dual outputs, full-group reductions, single threads, blit fill and copy, and presentation. Validate hardware limits and 255/256/257-element reductions against CPU results. Tail lanes must reach every barrier.

Trace submissions, multi-result completion, and GPU failures. Account separately for working slots, overlapping jobs, history, and undelivered output. Preserve orientation and crop sampling density on large uploads. Reject exact-size exports over budget with a breakdown. Inject allocation, binding, precommit cancellation, and GPU failures. Verify admission counters, leases, and budgets return to baseline.

**M3 passes** when reuse preserves pixels, releases occur exactly once, and allocation stops at the budget. Use a branched image with orientation and translucent edges for the resource trace.

### Reference slot assignment

This table counts only equal-sized primary textures. BLC guides, illumination, statistics, input conversion, and final outputs have separate costs.

| Step | Reads | Writes | Result released after this step |
| --- | --- | --- | --- |
| LLIE | A | B | Original canvas |
| BLC | B | A | LLIE |
| HLC | A | B | None. Horizontal blur still needs BLC. |
| Horizontal blur | A | C | BLC |
| Vertical blur | C | A | Horizontal blur |
| Blend | B, A | C | HLC and vertical blur |
| LUT | C | A | Blend. Retain the LUT result for output consumers. |

## R4 Algorithms

### W08 · Color, geometry, and single-stage filters

**D36–D40 · T24–T31.** Compare each migrated operation with its original implementation before changing the public entry points.

- Decode BGRA and NV12, orient, crop, resize, and encode once. Test translucent edges and output-specific mirroring.
- Verify exposure bindings at `texture(0/1)` and `buffer(0)`. Compare linear RGB gain `2^EV` and alpha across +1 EV, −1 EV, and intermediate values above 1.
- Check LLIE and HLC validation and uniform layout independently. HLC radius follows the shorter canvas dimension.
- Resolve active LUTs, textures, and masks before admission. Freeze LUT domains. Replacing one ID between frames must leave the earlier frame unchanged.
- Composite upstream results, static layers, and named inputs. Verify rect, opacity, red-channel masks, premultiplication, layer order, partial coverage, and unequal foreground sizes.

### W09 · External operations and history

**D41–D45 · T32–T35.** Verify registry lookup by type and version, device validation, duplicate registration, decoding outside locks, original `nodeIndex` values, and same-name kernels from different libraries. Test two instances of the 14-control grading filter. Inject unknown IDs, parameter failures, and binding errors.

Use [MavCustomOperation](../PrismFlow/API/MavCustomOperation.swift) and `registerOperation` for a host operation that produces an image and a mask for downstream compositing. Keep internal compiler state and command-buffer submission inside PrismFlow. Locate invalid bindings and resource failures at the external step. Isolate history by session, stream, instance path, and generation. Check `blcHistory`, frame timing, seeks, switches, stale completions, and consistent reads within a frame.

### W10 · Multi-stage BLC and DCP

**D46–D50 · T36–T37.**

- [BLC](../PrismFlow/Operations/MavBLCPass.swift) uses meter, resolve, light, and apply. Track the quarter-width and quarter-height RG16F guide with dimensions rounded up, R16F illumination, partial statistics, exposure state, and original input. Test 1020 × 4, 1024 × 4, and 1028 × 4 images for 255, 256, and 257 reduced elements. Cover zero strength or maximum exposure, invalid or decreasing time, gaps over one second, and parameter or canvas changes. Publish history only after successful, uncancelled frames with increasing timestamps.
- [DCP](../PrismFlow/Operations/MavDCPPass.swift) clears statistics and runs two dark-channel passes with independent `config.z` snapshots. Check threshold and atmospheric light estimation, transmission, statistics, coefficient solving, averaging, and recovery. Verify that `statsx` writes `texture(1)` and `texture(3)`. Track two R32F textures, two RGBA32F textures, and an 8,224-byte buffer. Expect one clear blit and 11 algorithm compute dispatches. Compare default and Gentle settings, transparency, odd dimensions, and repeated instances. Verify bypass at zero strength, zero omega, or `tMin` of 1.

**M4 passes** when migrated operations and custom filters match the R0 tolerances, BLC streams remain independent, and DCP never reads stale statistics.

## R5 Execution

### W11 · Plan caching and public methods

**D51–D55 · T38–T41.** Bound the cache and key it by device, library, operation version, dependencies, layout parameters, input specifications, and active targets. Record hits and rebuild reasons. Changing EV should update a snapshot only.

The [render pipeline](../PrismFlow/Pipeline/MavRenderPipeline.swift) selects active dependencies and outputs, obtains the plan, then freezes parameters and resources before admission. A missing inactive LUT must leave a snapshot usable. Report missing active resources. In-flight frames retain their original versions. A failed one-shot compile returns an error. An ongoing session should report a failed update and retain its last valid plan.

Exercise the four offscreen methods, preparation, named inputs, output selection, independent result ownership, missing defaults, and timestamps. Test the two-frame per-renderer in-flight limit separately from configurable offscreen admission. Cancel queued, encoding, and submitted work and verify exactly one terminal notification and capacity release per submission.

### W12 · Preview and branches

**D56–D60 · T42–T47.** Regress direct submission, delegate input, latest-frame replacement, missing drawables, mirroring, and `isFrameOutputEnabled`. Compare horizontal and vertical Gaussian blur against CPU impulse, constant, edge, and transparent fixtures. Test `.normal` blending at opacity 0, 0.3, and 1 with translucent foregrounds. Additional blend modes require separate implementations and tests.

Run the [branch example](../README.md#build-a-recipe) against independently generated branches at equal linear precision. Check one LLIE and BLC result, one pass per blur direction, and no premature overwrite. Trace cache decisions, peak memory, and latency while adjusting parameters, replacing LUTs, bypassing, and resizing. Prepare timestamped 30/24 fps inputs, a controllable clock, and a slow writer.

**M5 dispatch target.** For one input and output, matching specifications, no layers, all operations enabled, and no fusion, the full path has 13 compute dispatches. Count decode, geometry, LLIE, four BLC stages, HLC, two blur passes, blend, LUT, and output encoding. Identity geometry can reduce this to 12. Count upload, readback blits, and presentation separately. The [candidate report](render-recipe-release-candidate.md) records CPU plan counts independently of runtime measurements.

## R6 Sessions

### W13 · Session state, clocks, and dispatch

**D61–D65 · T48–T50.** Exercise [MavRenderSession](../PrismFlow/API/MavRenderSession.swift) from `MavRenderer.makeSession` through binding, preparation, start, submission, recipe updates, captures, draining, failure, and cancellation. Check acceptance, drops, rejection, submission before start, repeated stop, and replacement while running. Compare `flush`, `finishOutput`, `finish`, and `cancel` on accepted frames.

Join branches from one source by frame identity. Match independent sources to the primary clock. Log frame IDs, PTS, differences, and selection reasons. For offline work the host can submit complete groups. Use a fixed clock to test tolerance, age, deadlines, missing and reordered frames, duplicate or decreasing timestamps, and loss of a secondary stream. Bound queues and reuse static snapshots. Dispatch by output ID with separate ownership and capacity. Preview takes the latest frame, recording stays ordered, streaming has its own rate limit, and capture is on demand.

### W14 · Backpressure, readback, and display

**D66–D70 · T50–T53.** Inject slow and failing consumers. Report full recording queues and include source time and coordinate transforms with analysis. Check single-output failures, independent drains, and cancellation for exactly one terminal outcome.

- Alternate 4K and 1080p [pixel buffers](../PrismFlow/IO/MavCVPixelBufferAdapter.swift). Check pool limits, idle eviction, color attachment reset, retained `CVMetalTexture` mappings, and delayed release. Never overwrite held frames.
- Request [CGImage readback](../PrismFlow/IO/MavCGImageAdapter.swift) only for active snapshots. Check GPU status and retain staging resources through image construction. A snapshot construction failure should leave video delivery intact.
- Use the [preview driver](../PrismFlow/Preview/MavMetalPreviewDriver.swift) to present completed frames directly. Acquire drawables on the main thread, retain results through display completion, and skip only presentation when no drawable is available. Count filter executions to rule out a second pass.

### W15 · Device integration and stability

**D71–D75 · T54–T55.** Test [view](../PrismFlow/Preview/MavPreviewView.swift) binding, hiding, resuming, detachment, and closure. Keep fill and display mirroring local to preview. Replay a 30 fps rear and 24 fps front camera. Verify each pair, primary time, and duration in offline and real-time runs. A rear-only snapshot must complete without front frames or composition.

In an iOS host, downsample 4K processing to 1080p preview, hide the view while recording, then stop recording while preview continues. Stress background transitions, source changes, seeks, recipe replacement, backlog cancellation, slow consumers, and late callbacks. Track history, output ordering, releases, and peak queues. Run a Release preflight and retain state traces, per-frame logs, preliminary timing, and open issues.

**M6 passes** when every paired source is traceable, branches operate independently, and snapshots neither duplicate shared work nor reset BLC history. Report replay and physical dual-camera capture separately. Mark hardware tests unverified when devices are unavailable.

## R7 Release

### W16 · Comparison, migration, and examples

**D76–D80 · T56–T59.** Use the same device, assets, and settings on both paths. Compare four offscreen targets, preview, custom operations, BLC history, DCP, errors, and cancellation. Save difference images, maximum and mean error, failing steps, cache behavior, and memory usage.

**D78 remains deferred.** Keep the legacy loop and `lastEffects` until D76–D77 establish equivalent behavior. Investigate tolerance failures, crashes, archive misreads, premature reuse, and duplicate delivery. Document a reproducible fallback. Once validated, remove the old loop in an isolated, reversible change and repeat all regressions. Preserve public methods, archive fields, error locations, and fixtures.

Verify [Swift workflows](../Examples/Swift/RecipeWorkflow.swift), [export](../Examples/Swift/Export.swift), [custom masks](../Examples/Swift/HighlightMask.swift), and the [Dart recipe](../Examples/Flutter/recipe.dart) in independent hosts. Include single steps, preview, branches, archive round trips, and execution statistics. BLC and DCP require whole-image statistics. Tiled HLC requires overlap and radius correction. Register resources on each export renderer. Round-trip legacy, current, unknown-version, and custom-data fixtures through Dart and Swift. Document frame ownership. A complete Flutter plug-in is a separate deliverable.

### W17 · Candidate package and physical-device testing

**D81–D85 · T60–T61.**

1. Align the [README](../README.md), [DocC](../PrismFlow/PrismFlow.docc/PrismFlow.md), examples, and migration guide on versions, primary output, history, errors, cancellation, ownership, and legacy equivalents.
2. Build a Release XCFramework in a fresh output directory. Inspect each Swift interface and `default.metallib`. Link an independent host only against the packaged framework. Run legacy JSON, a new branch, an external filter, and preview. Check [podspec](../PrismFlow.podspec) source coverage.
3. **D83.** Measure an empty recipe, exposure plus LUT, LLIE plus HLC, and BLC at 1080p30, 1080p60, and 4K30 for ten minutes per configuration. Record thermal state, latency, drops, and memory.
4. **D84.** Repeat for DCP, branching with blend, dual-input composition, and simultaneous preview and recording. Document budget rejection, sustained throttling, missed frame rates, longest queues, and history memory.
5. **D85.** Record candidate identity, build settings, checksums, independent-host results, measured configurations, and limitations. Rebuild after fixes and rerun affected cases. Decide whether the evidence supports release, a restricted scope, or deferral.

**M7 passes** when an independent app loads the actual candidate and runs old and new recipes. Document build, simulator, physical device, real dual cameras, and cross-language archive evidence separately. Candidate review does not imply a public release.

## W18 Retesting

Use D86–D87 for blocking compatibility, resource, timing, or hardware issues with reproducible before-and-after cases. Rebuild and retest affected targets, hosts, and workloads on D88–D89. On D90 reconcile package and report versions, identify unresolved limits, and schedule any further verification. Reserve these five days for defects and retesting.

## Source index

The original estimate called for 19 new Swift files, two new Metal files, and changes to 25 Swift files. This index groups related tasks by responsibility. The [source tree](../PrismFlow/) is authoritative for the current file inventory.

| Directory | Main tasks | Components |
| --- | --- | --- |
| [API](../PrismFlow/API/) | T04–T08, T33–T35, T40, T48 | Values, inputs, outputs, builder, recipe, steps, frames, filters, custom operations, renderer, options, sessions |
| [Base](../PrismFlow/Base/) | T10, T47 | Errors and logging |
| [Compiler](../PrismFlow/Compiler/) | T11–T18, T38 | Resource, pass, and operation descriptors, compiler, plan, planner, and cache |
| [Pipeline](../PrismFlow/Pipeline/) | T21–T22, T39, T41, T49–T50 | Frame context, job, pipeline, scheduler, synchronizer, output dispatcher |
| [Runtime](../PrismFlow/Runtime/) | T19–T20, T22, T30, T32, T35 | Texture and buffer pools, context, pipeline cache, resource store, filter registry, history |
| [Operations](../PrismFlow/Operations/) | T24–T29, T31, T33, T36–T37, T43, T45 | Conversion, geometry, exposure, LLIE, HLC, LUT, compositing, grading, BLC, DCP, blur, blend |
| [IO](../PrismFlow/IO/) | T29, T51–T52 | LUT loader, Core Video and CGImage adapters |
| [Preview](../PrismFlow/Preview/) | T42, T53–T54 | Driver and view |
| [Shaders](../PrismFlow/Shaders/) | T24–T37, T42, T44, T46, T56 | Gaussian blur, blend, regression coverage for the existing 11 Metal sources including presentation |

## Acceptance tests

### Three recurring cases

| Case | Inputs and assertions | Planned checkpoints |
| --- | --- | --- |
| A · Restore a legacy project | An oriented image with translucent edges, custom threshold, exposure, LUT, layers, and mask. Before LUT and layers, linear gray 0.375 through +1 EV, threshold 0.5, and −1 EV gives 0.5. Moving the threshold first gives 0. Compare the final image separately. | D04, D15, D42, D54, D76, D82 |
| B · Share a branch | Split LLIE → BLC into HLC and Gaussian blur, blend at 0.3, then apply LUT. Verify one shared BLC result, no early overwrite, independent reference pixels, dispatch count, and primary slots. | Synthetic D25, D27. Real operations D59, D76, D82. |
| C · Dual-source session | Rear 30 fps and front 24 fps. Preview and recording use the composite. Snapshot uses rear only. Trace matching, drops, latency, and terminal outcomes. Hiding preview and stopping recording are independent. | Dependency D25, timing D64, runtime D72–D75 and D84. |

### Evaluation criteria

- **Correctness.** Use the comparison domain and tolerances set on D05. Verify dimensions, orientation, ports, IDs, timestamps, delivery counts, and error locations. Record maximum error, mean error, and out-of-tolerance pixel counts. Preserve reference images.
- **Resources.** Compare memory and pixels with reuse enabled and disabled. Test 255/256/257-element reductions, repeated cancellation, delayed releases, and idle cache clearing. Report per-frame and whole-session budgets separately.
- **Performance.** Eight workloads × three configurations × ten minutes require 240 minutes per physical device before setup, cooling, and retests. Frame intervals are about 33.3 ms at 30 fps and 16.7 ms at 60 fps. Record sustained throughput, end-to-end p95, and drops alongside GPU time.
- **Compatibility.** Record build, loading, rendering, and sustained behavior separately for iOS, iOS Simulator, macOS, visionOS, and visionOS Simulator. Mark unavailable hardware unverified.
- **Migration blockers.** Archive misreads, excess image error, wrong frames, history contamination, premature reuse, duplicate delivery, and host loading failures block removal of the original loop. Continue independent documentation and example work while investigating.

### Reporting templates

Link evidence for each run and keep the original estimate alongside updated forecasts.

| Week | Tasks | Evidence | Blocker and owner | Contingency days used | Forecast |
| --- | --- | --- | --- | ---: | --- |
| W__ | T__ | Report or trace | — | 0 | — |

| Candidate, device, OS | Workload and size | Duration and thermal state | FPS, drops, reasons | CPU, GPU, end-to-end p95 | Peak memory and plan hit rate | Outcome and evidence |
| --- | --- | --- | --- | --- | --- | --- |
| — | — | — | — | — | — | Unverified |

## Risks

| Checkpoint | Signal | Response |
| --- | --- | --- |
| D05 | Missing host, signing, toolchain, or OS | Proceed with CPU-only R1–R2 work. Arrange Metal testing by D35. |
| D15 | Old clients silently execute new dependencies in order | Fix version negotiation and rejection cases before compiler integration. |
| D35 | Branch overwrite, budget failure, or leaked resources | Disable suspect reuse and inspect last reads and external owners before optimizing. |
| D50 | Unexpected DCP memory or BLC state growth | Check budgets, statistic clearing, and generations. Report exact-size limits explicitly. |
| D60 | Slider changes recompile plans or update in-flight frames | Separate layout and frame parameters. Trace cache decisions and IDs and retest replacement before load tests. |
| D75 | Missing dual cameras, recording backlog, or rising thermal state | Preserve replay and slow-consumer tests. Schedule hardware runs separately and budget a full round for every extra device. |
| D85 | Candidate mismatch or unresolved blocker | Rearchive during W18 and rerun affected hosts and configurations. Revise the forecast if work exceeds five days. |
