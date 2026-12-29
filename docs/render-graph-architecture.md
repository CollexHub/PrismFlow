# PrismFlow render graph design

> **Design proposal.** This document explores an explicit graph API for Metal rendering. `PFFilterGraph`, `PFGraphSession`, the `-->` operator, graph node types, and their Swift examples are design sketches. They have no compilation or runtime guarantees. The performance figures below are test targets.
>
> **For integration today**, start with the [SDK guide](../README.md), [PFRenderRecipe](../PrismFlow/API/PFRenderRecipe.swift), [PFRenderSession](../PrismFlow/API/PFRenderSession.swift), and the [Swift workflow](../Examples/Swift/RecipeWorkflow.swift). The current implementation expresses dependencies through recipe inputs. See the [implementation roadmap](render-recipe-implementation-schedule.md) and [release candidate report](render-recipe-release-candidate.md) for scope and open checks.

A camera app could run low-light enhancement (LLIE), highlight compensation (HLC), and a lookup table (LUT) once per frame and share the result across preview, recording, and still capture. A focus algorithm could read the original luma at the same time. The app would describe these dependencies, leaving GPU scheduling to PrismFlow.

| Entry point | Intended audience | Use |
| --- | --- | --- |
| Recipe | Photo editors, presets, batch processors, existing apps | Crop, ordered effects, layers, and a primary output. Current recipes also support explicit dependencies and named outputs. |
| Proposed graph | Cameras, streaming, multitrack video, interactive editors | Branches, joins, multiple inputs and outputs, groups, temporal state |
| Custom operations | SDK and algorithm authors | Typed ports, multiple stages, scratch textures, statistics buffers, history |

All three paths would share one compiler and executor. The design draws on GPUImage3's [sources, consumers, and connections](https://github.com/BradLarson/GPUImage3/blob/84466fc344e1220238c1c07e94e91207caaabe51/Sources/GPUImage/Pipeline.swift#L5-L67) and [OperationGroup](https://github.com/BradLarson/GPUImage3/blob/84466fc344e1220238c1c07e94e91207caaabe51/Sources/GPUImage/OperationGroup.swift). PrismFlow would retain central scheduling, resource snapshots, a linear floating-point working format, and texture pooling. GPUImage3 is not a dependency.

## Contents

- [1. Host integration](#1-host-integration) · [2. Architecture](#2-architecture)
- [3. Nodes](#3-nodes) · [4. Ports](#4-ports) · [5. Connections and updates](#5-connections-and-updates) · [6. Compilation](#6-compilation)
- [7. GPU passes](#7-gpu-passes) · [8. Backlight compensation](#8-backlight-compensation) · [9. Resource reuse](#9-resource-reuse) · [10. Frame history](#10-frame-history)
- [11. Synchronization and outputs](#11-synchronization-and-outputs) · [12. Execution](#12-execution)
- [13. Custom algorithms](#13-custom-algorithms) · [14. Recipe compatibility](#14-recipe-compatibility) · [15. Session lifecycle](#15-session-lifecycle) · [16. Color and coordinates](#16-color-and-coordinates)
- [17. Proposed layout](#17-proposed-layout) · [18. Integration points](#18-integration-points) · [19. Diagnostics](#19-diagnostics) · [20. Implementation order](#20-implementation-order) · [21. Acceptance tests](#21-acceptance-tests) · [22. Module boundaries](#22-module-boundaries)

## 1. Host integration

### 1.1 A filter chain and camera preview

The proposed API separates graph construction, startup, and frame submission. The host owns camera capture, creates the view when the camera screen opens, and retains the session.

```swift
// Create and bind the view on MainActor during setup.
let renderer = try PFRenderer()
let previewView = PFPreviewView(renderer: renderer)
let graph = PFFilterGraph()

let input = graph.frameInput(id: "camera")
let exposure = graph.add(PFExposureFilter(ev: 0.5), id: "exposure")
let contrast = graph.add(PFContrastFilter(contrast: 1.2), id: "contrast")
let saturation = graph.add(PFSaturationFilter(saturation: 1.1), id: "saturation")
let preview = graph.previewOutput(id: "preview")

input --> exposure --> contrast --> saturation --> preview

let descriptor = try graph.build()
let session = try renderer.makeSession(
    graph: descriptor,
    mode: .realtime(primary: input.id)
)
try session.bind(preview, to: previewView)
try await session.prepare()
try session.start()
```

Add `previewView` to the screen. Submit from the capture queue without spawning an unbounded series of asynchronous tasks.

```swift
// The host camera adapter supplies the pixel buffer, timing, and color metadata.
let frame = PFImageFrame(
    pixelBuffer: pixelBuffer,
    fallback: knownColor,
    timestamp: timestamp,
    duration: duration
)

switch session.submit(frame, to: input) {
case .accepted(let frameID):
    trackSubmission(frameID)
case .dropped(let reason):
    countDrop(reason)
case .rejected(let error):
    handleSubmissionError(error)
}
```

The host implements the tracking and error handlers. Once the session accepts a frame, keep the underlying resources read-only until completion or release. If the camera lends memory only during a callback, copy or retain the frame before returning.

### 1.2 One input for preview, recording, and snapshots

```swift
let graph = PFFilterGraph()
let input = graph.frameInput(id: "camera")
let llie = graph.add(PFLLIEFilter(), id: "lowLight")
let hlc = graph.add(PFHLCFilter(), id: "headlights")
let lut = graph.add(PFLUTFilter(id: "film"), id: "look")

let preview = graph.previewOutput(id: "view")
let video = graph.videoOutput(id: "record", size: .source)
let snapshot = graph.imageOutput(id: "shot", delivery: .onDemand)

input --> llie --> hlc --> lut
lut --> preview
lut --> video
lut --> snapshot

// The host loads .cube text into filmCube and provides the video frame writer.
try renderer.setLUT(id: "film", cube: filmCube)
let session = try renderer.makeSession(
    graph: graph.build(),
    mode: .realtime(primary: input.id)
)
try session.bind(preview, to: previewView)
try session.bind(video, to: writer)
try await session.prepare()
try session.start()
```

```mermaid
flowchart TD
    I["Camera frame"] --> C["Decode color and normalize orientation"]
    C --> L["LLIE"] --> H["HLC"] --> T["3D LUT"]
    T --> P["Preview scaling and mirroring"] --> V["MTKView"]
    T --> E["Video format conversion"] --> W["Timestamped CVPixelBuffer"]
    T --> S["Read back on request"] --> G["CGImage"]
```

For a given frame and processing specification, LLIE, HLC, and LUT each run once. Output conversions then operate independently. Resizing the preview leaves the recording resolution unchanged.

| Output | Size | Mirroring | Delivery |
| --- | --- | --- | --- |
| Preview | View size | Optional for front camera | Latest result only |
| Recording | Source or 3840 × 2160 | Off | Bounded queue in timestamp order |
| Snapshot | Current video canvas | Independent | One result from the next eligible frame |
| Live stream | 1920 × 1080 | Independent | Separate rate limit, low latency |
| Thumbnail | 320 × 180 | Off | Sample at a fixed rate |

```swift
// On a snapshot request, await the next eligible accepted frame.
let image = try await session.capture(snapshot)

// On exit, drain the session before the host finalizes the recording.
try await session.finish()
```

To stop recording alone, call `try await session.finishOutput(video)`. Disable that branch from the next frame, drain accepted frames, detach the writer, and let the host finalize the file. Other outputs continue.

Snapshots only contain pixels available in the input. For a full-resolution photo, supply a still from the camera and reuse the descriptor in a single-frame session. Select the photo output and recompute dimensions, field of view, and region of interest (ROI) from that input.

### 1.3 Independent analysis of the source

```swift
let histogram = graph.add(PFHistogramOperation(), id: "histogram")
let focus = graph.add(PFLTAOperation(), id: "focus")
let histogramResult = graph.analysisOutput(id: "distribution")
let focusResult = graph.analysisOutput(id: "suggestion")

input --> llie --> hlc --> preview
graph.connect(input.sourceLuma, to: histogram.source)
graph.connect(input.sourceLuma, to: focus.source)
graph.connect(histogram.distribution, to: histogramResult.input)
graph.connect(focus.suggestion, to: focusResult.input)
```

This separate example reuses the declarations above. With NV12, histogram and low-texture autofocus (LTA) read `sourceLuma` before enhancement. If only LTA is active, skip RGB decoding and display. Source luma Y′ and linear RGB luminance Y have distinct meanings. BGRA requires a compatible analysis operation or extraction step. Return a frame ID, timestamp, coordinate transform, and confidence with each suggestion. The host decides whether to move the lens.

### 1.4 Dual-camera picture in picture

```swift
let backCamera = graph.frameInput(id: "backCamera")
let frontCamera = graph.frameInput(id: "frontCamera")
let beauty = graph.add(PFBeautyFilter(), id: "portrait")
let composite = graph.add(PFCompositeFilter(), id: "pip")

frontCamera --> beauty
graph.connect(backCamera.output, to: composite.background)
graph.connect(beauty.output, to: composite.foreground)
composite --> preview
composite --> video
```

Use the rear camera as the clock and match front frames by timestamp. On a miss, show the background or skip the frame according to policy. The compositor positions the foreground, sets its opacity, and optionally applies a mask. The same wiring supports overlays, background replacement, chroma keying, multitrack blending, and before/after comparison. Actual simultaneous capture depends on the device and host.

### 1.5 A compound filter

```swift
let blur = graph.add(PFBackgroundBlurFilter(radius: 15), id: "portraitBlur")
input --> blur --> preview
```

```mermaid
flowchart LR
    I["Input"] --> B["Gaussian blur"]
    I --> M["Portrait mask"]
    I --> F["MaskBlend foreground"]
    B --> F
    M --> F
    F --> O["Blurred background"]
```

A mask value of 1 preserves the sharp foreground. An internal subgraph or an external vision module can supply the mask. An external mask must match the source frame and coordinate system. If it is missing, follow the group's declared bypass or error policy.

## 2. Architecture

| Layer | Proposed types | Responsibility |
| --- | --- | --- |
| Public API | `PFRenderer`, `PFGraphSession`, `PFRenderRecipe`, `PFFilterGraph`, `PFPreviewView` | Device selection, configuration, bindings, submission, delivery |
| Model | Nodes, ports, edges, groups, descriptors | Connections, parameters, references, composition |
| Compiler | `PFGraphCompiler`, `PFResourcePlanner`, `PFRenderPlan` | Validation, expansion, ordering, format inference, resource slots |
| Execution | `PFGraphExecutor`, `PFRenderJob`, `PFRenderScheduler` | Frame matching, snapshots, scheduling, encoding, delivery |
| Algorithms | Operations, passes, plug-ins | Inputs, outputs, GPU steps, per-frame parameter bindings |
| Metal runtime | `PFMetalContext`, pipeline cache, texture and buffer pools, resource store | Device resources, encoding dependencies, reclamation |

```mermaid
flowchart TD
    R["PFRenderRecipe"] --> A["PFRecipeGraphBuilder"]
    A --> D["Immutable PFGraphDescriptor"]
    G["PFFilterGraph"] --> D
    J["Saved JSON"] --> D
    D --> C["PFGraphCompiler"]
    O["Built-in and external algorithms"] --> C
    C --> P["PFRenderPlan"]
    P --> X["PFGraphExecutor"]
    S["PFGraphSession"] --> X
    X --> B["PFRenderJob"]
    T["Metal device, caches, and pools"] --> B
    B --> Y["GPU completion and delivery"]
```

Descriptors are portable. Plans depend on a device and concrete input and output specifications. A session owns one running stream. A job retains resources for one submission. These lifetimes are independent.

## 3. Nodes

### 3.1 Roles

| Proposed type | Responsibility |
| --- | --- |
| `PFGraphNode` | Identity, parameters, ports, and lifecycle |
| `PFSourceNode` | External frames or static resources |
| `PFConsumerNode` | Accepted upstream data |
| `PFOperationNode` | Consume and produce data in one or more passes |
| `PFFilterNode` | Image input and output |
| `PFBlendNode` | Named background, foreground, mask, and blend policy |
| `PFFilterGroup` | Stable external ports around an expandable subgraph |
| `PFAnalysisNode` | Statistics, candidate regions, and confidence |
| `PFOutputNode` | Target specification, delivery policy, and consumer binding |
| `PFHistoryNode` | Temporal read, write, and reset rules |

Compose roles with protocols. The builder holds lightweight handles and records edges by ID. Nodes need neither strong references to each other nor recursive calls to downstream renderers.

### 3.2 Identity, parameters, and bypass

Each node has a stable `id: PFNodeID` for updates, diagnostics, and history isolation. A registry key such as `io.github.collexhub.PrismFlow.filter.exposure.v1` identifies its `typeID`. The descriptor also stores `name`, schema `version`, directed `inputs` and `outputs`, validated serializable `parameters`, `isEnabled`, `bypass`, and a `statePolicy` with invalidation conditions.

In `input → exposure_001(+1 EV) → LUT → exposure_002(−0.5 EV)`, the two exposure instances may share a pipeline state. Their identity, parameters, and history remain separate. Matching types alone never justify merging operations.

A disabled single-input filter may forward a compatible input. A compositor may fall back to its background. Analysis may stop emitting results. Reject an edit that leaves a required downstream port without a valid bypass, and identify that port.

## 4. Ports

One output can feed several consumers. A normal input has one producer. Aggregation requires a repeatable input with explicit ordering.

| Semantic type | Representation | Use |
| --- | --- | --- |
| `image` | 2D texture | Working color image |
| `mask` | Single channel or a named texture channel | Subject, region, opacity |
| `sourceLuma` / `luminance` | Native plane / linear luminance texture | Focus, histogram, metering, with range and transfer function |
| `meterGuide` | Two-channel texture | BLC local luminance and coverage |
| `depth` | Depth texture | Defocus and occlusion |
| `lut3D` | 3D texture and domain | Color mapping |
| `buffer` | `MTLBuffer` with element layout and length | Reductions, statistics, features |
| `scalar` | GPU buffer or known parameter | Exposure, average brightness |
| `metadata` | Named, versioned structure | ROI, landmarks, analysis results |

Describe each port's name, direction, semantics, format, size relationship, color, alpha, required status, cardinality, and access. Buffers also specify layout, stride, and alignment. Graphs connect by name. Passes assign Metal binding indices.

| Node | Inputs | Outputs |
| --- | --- | --- |
| Exposure | `input: image` | `output: image` |
| MaskBlend | `background: image`, `foreground: image`, `mask: mask` | `output: image` |
| BLC Meter | `source: image`, ROI | `low: meterGuide`, `partials: buffer` |
| LTA | Source luma, ROI | `suggestion: metadata` |

Typed Swift ports such as `PFInputPort<Value>` and `PFOutputPort<Value>` distinguish `PFImageValue`, `PFMaskValue`, and `PFBufferValue`. Validate every restored JSON connection even if Swift generics catch mistakes at build time.

## 5. Connections and updates

The left-associative `-->` operator records a default image edge and returns the downstream handle. Use named ports when the default is ambiguous, when connecting other types, or to avoid an operator conflict in the host.

```swift
input --> exposure --> contrast --> preview

// These three explicit connections are equivalent. Use either form.
graph.connect(input.output, to: exposure.input)
graph.connect(exposure.output, to: contrast.input)
graph.connect(contrast.output, to: preview.input)
```

| Builder method | Contract |
| --- | --- |
| `add(_:id:)`, `node(id:)` | Add or look up a node. Persist generated IDs. |
| `remove(_:)` | Remove a node and its edges. Validate remaining inputs at build time. |
| `connect(_:to:)`, `disconnect(_:from:)` | Add or remove a directed edge. |
| `disconnectAll(_:)` | Remove all edges for the node. |
| `insert(_:between:and:)` | Split a single edge and preserve other branches. |
| `replace(_:with:)` | Map named ports and diagnose incompatibilities. |
| `validate()`, `build()` | Check structure and produce an immutable, serializable descriptor. |

Keep a builder in a single editing context. Collect diagnostics for duplicate or cross-graph connections and report them on validation or build. Editing a builder leaves the running session unchanged.

```swift
try session.update(exposure, parameters: .init(ev: 1.5))
try session.setEnabled(hlc, enabled: false)

// Compile the replacement and switch at the next frame boundary if successful.
let next = try graph.build()
try await session.replaceGraph(next)
```

Version every update. Related parameters can share a single snapshot. Validate a replacement graph and its output bindings before switching. On failure, retain the old graph. Handles survive if their IDs and port types remain compatible. Reject stale handles. Retain old graph resources through the last frame that uses them.

## 6. Compilation

### 6.1 Object lifetimes and serialization

| Type | Created | Contents |
| --- | --- | --- |
| `PFFilterGraph` | During editing | Mutable reference-type builder with handles and connections |
| `PFGraphDescriptor` | On `build()` | Immutable `Codable` and `Sendable` graph definition |
| `PFRenderPlan` | During preparation or after a specification change | Reusable device-specific plan |
| `PFRenderJob` | Once per frame or synchronized frame set | Command buffer, snapshots, temporary resources, delivery context |

This minimal exposure graph illustrates the proposed JSON archive. Registered types and versions define port schemas. Custom groups also save their external ports and internal mappings.

```json
{
  "schemaVersion": 1,
  "inputs": ["camera"],
  "outputs": ["view"],
  "nodes": [
    {
      "id": "camera",
      "typeID": "io.github.collexhub.PrismFlow.input.frame",
      "version": 1,
      "isEnabled": true,
      "parameters": {}
    },
    {
      "id": "brighten",
      "typeID": "io.github.collexhub.PrismFlow.filter.exposure.v1",
      "version": 1,
      "isEnabled": true,
      "parameters": { "ev": 0.5 }
    },
    {
      "id": "view",
      "typeID": "io.github.collexhub.PrismFlow.output.preview",
      "version": 1,
      "isEnabled": true,
      "parameters": {}
    }
  ],
  "edges": [
    {
      "sourceNodeID": "camera",
      "sourcePort": "output",
      "targetNodeID": "brighten",
      "targetPort": "input"
    },
    {
      "sourceNodeID": "brighten",
      "sourcePort": "output",
      "targetNodeID": "view",
      "targetPort": "input"
    }
  ],
  "resourceReferences": []
}
```

Persist reconstructible data and resource IDs only. Recreate devices, textures, buffers, views, encoders, callbacks, and history locally. Validate the graph version before migrating parameters by registered type. If an implementation, resource, or migration is missing, identify the node and preserve the original descriptor.

### 6.2 Compiler stages

1. Validate IDs, registry types, parameter schemas, graph ownership, ports, duplicate inputs, types, and reachability. Apply bypasses before resolving resources.
2. Expand groups, map ports and parameters, scope local IDs by group path, reject recursion, and retain diagnostic paths.
3. Trace active outputs, analysis, and state writes upstream. Skip unrequested readback. Share only compatible instances.
4. Separate temporal edges and apply a stable topological sort. Report the cycle path on failure. Start with serial encoding and parallelize only where measurements justify it.
5. Infer format, orientation, and canvas forward from inputs and resolution backward from outputs. Insert explicit decode, resampling, or encode passes. Reject ambiguous color, mask, or framing semantics.
6. Expand each node into GPU passes. Validate bindings, threadgroups, dependencies, and device support. For unknown inputs, specialize a template on the first matching frame.
7. Determine producers, last reads, physical slots, and memory costs. Require GPU ordering before reuse.
8. Emit immutable ordered passes, resource descriptors, texture and buffer slots, history requirements, I/O bindings, estimates, and diagnostic mappings. Keep mutable stream state in the session.

For `A → B → D` and `A → C → D` with `D → E`, one valid order is `A, B, C, D, E`. A runs once. D waits for B and C.

### 6.3 Resolution and caching

A 4K NV12 camera feeding 1080p preview and 4K recording would keep a shared 4K canvas through orientation correction, LLIE, and HLC. Downsample only for preview. If preview runs alone, an earlier resize may be appropriate.

Blur, sharpening, and local statistics depend on sample scale. Branch before a scale-sensitive operation when targets require different sampling. Even at equal sizes, compare crop, orientation, color, time, and parameter semantics.

Bound the cache by capacity. Key plans by device and library, topology, node versions, layout parameters, input specifications, active outputs, and target specifications. Reuse a matching plan on capture, preview rotation, or recording changes. Eviction leaves in-flight references intact.

| Change | Action |
| --- | --- |
| EV, HLC strength, LLIE gamma, blend opacity | Validate and update the parameter snapshot. |
| ROI without sampling layout changes | Update parameters and invalidate affected history if needed. |
| Same-format LUT replacement | Freeze the new resource for future frames. Existing jobs retain the previous LUT. |
| Enable or bypass | Recheck active paths and reuse or rebuild a plan. |
| Resolution, output format, or algorithm depth | Select or generate a matching plan. |
| Nodes, edges, or incompatible implementation | Recompile and switch after success. |

Keep timestamps, slider values, and actual textures out of the structural key. Cache decoded external bindings by instance and parameter version.

## 7. GPU passes

### 7.1 Nodes, groups, and passes

A node describes a feature, a group encapsulates an expandable graph, and a pass specifies one GPU operation. Exposure typically needs one compute pass. A separable Gaussian blur needs horizontal and vertical passes or a validated MPS implementation. Backlight compensation (BLC) needs metering, reduction, exposure estimation, smoothing, and compensation. A background blur group adds mask acquisition, alignment, and blending.

Retain the [PFRenderJob](../PrismFlow/Pipeline/PFRenderJob.swift) convenience path for image filters with multiple inputs, an output at `texture(1)`, and dispatch based on output dimensions. More general work requires explicit descriptors.

### 7.2 Resource declarations

| Proposed pass | Purpose |
| --- | --- |
| `PFComputePass` | Custom kernels with textures and buffers |
| `PFRenderPass` | Vertex and fragment stages, attachments, blending |
| `PFBlitPass` | Copies, fills, initialization |
| `PFMPSPass` | Metal Performance Shaders encoded into the assigned command buffer |
| `PFReductionPass` | One-dimensional or multilevel reductions |
| `PFReadbackPass` | On-demand CPU image or metadata access after completion |
| `PFPresentPass` | Draw to and present a drawable |

A `PFPassDescriptor` records name, node path, kind, pipeline, resources, binding indices, parameter layout, dispatch, and extra allocations. Read/write declarations must cover actual textures, buffers, attachments, and history. Give each output one producer and a distinct destination by default. In-place operations require explicit constraints and validation.

A `PFPassContext` lives for one encoding phase. The executor supplies resources and controls encoders, dependencies, and submission. Algorithms must release borrowed encoders and working textures before the next frame.

### 7.3 Dispatch policies

| `PFDispatchPolicy` | Purpose |
| --- | --- |
| `image2D` | Per-pixel exposure, LLIE, HLC |
| `grid1D` | Sequences and buffers |
| `grid2D` | Work areas different from the output texture |
| `grid3D` | Volumes and 3D LUT generation |
| `threadgroups` | Explicit group counts and group sizes for reductions |
| `singleThread` | Small parameter sets from final statistics |

Validate `maxTotalThreadsPerThreadgroup`, threadgroup memory, and device limits for every pipeline. Nonuniform grids may suit pixel operations. Reductions requiring full participation need complete groups. Use a validated fallback or report a clear error if a device cannot run the required size. See [Apple's threadgroup and grid sizing guide](https://developer.apple.com/documentation/metal/calculating-threadgroup-and-grid-sizes).

## 8. Backlight compensation

BLC illustrates a multi-stage operation. This conceptual decomposition separates exposure and smoothing. The repository's [BLC pass](../PrismFlow/Operations/PFBLCPass.swift) and [shader](../PrismFlow/Shaders/PFBLC.metal) use four stages, including a separate illumination stage. The diagram describes data flow, rather than a required dispatch count.

```mermaid
flowchart TD
    A["Source image and ROI"] --> M["Meter · Downsample and measure regions"]
    M --> L["Low-resolution guide"]
    M --> P["Per-group statistics"]
    P --> R["Reduction · Combine partial results"]
    R --> E["Exposure · Target EV"]
    E --> T["Temporal · Smooth over time"]
    H["Last valid EV"] --> T
    T --> N["Candidate EV history"]
    T --> C["Compensation · Adjust subject"]
    A --> C
    L -.-> C
    C --> O["Enhanced image"]
```

| Stage | Reads | Writes | Dispatch |
| --- | --- | --- | --- |
| Meter | Source, ROI, metering parameters | `low` texture, `partials` buffer | Full groups over the downsampled grid |
| Reduction | Partial statistics | Progressively smaller buffers until one entry remains | Multilevel 1D |
| Exposure | Subject and background luminance and weights, highlight ratio | Target EV and validity | Single thread or small grid |
| Temporal | Target EV, previous valid EV, elapsed time | Smoothed EV and candidate history | Single thread or small grid |
| Compensation | Source, smoothed EV, ROI, optional guide | Full-resolution working texture | 2D per pixel |

With 4 × 4 downsampling, 1280 × 720 becomes 320 × 180. Round each dimension up and sample only valid pixels in boundary blocks. Use `.rg16Float` for weighted mean luminance in `low.r` and coverage in `low.g`.

At 256 threads per group, 57,600 pixels produce 225 partial results. One final group reduces these to a single result. Its 31 unused lanes contribute zero and participate in every barrier. At every level schedule `ceil(N / 256)` groups. Never return early from a lane before a required barrier. Match Metal field layout, alignment, and stride when allocating `PFMeter` buffers.

Keep statistics on the GPU. If either region lacks samples, signal invalidity and fall back smoothly. Initialize history from the first valid measurement and isolate still photos from camera history. An optimized meter can omit the guide write when no downstream pass uses it, after validating bindings.

LLIE, HLC, and BLC remain independent. A combined filter should define how gains interact to avoid lifting the same shadows twice. See the [camera enhancement shader design](camera-enhancement-shaders.md) for algorithms and LTA coordinates.

## 9. Resource reuse

### 9.1 Last reads and physical slots

A [linear pipeline](../PrismFlow/Pipeline/PFRenderPipeline.swift) can alternate between two working textures. Branches require tracking the last read of each result.

```mermaid
flowchart LR
    A["1 · Produce A"] --> B["2 · Produce B from A"]
    A --> C["3 · Produce C from A"]
    B --> D["4 · Blend B and C into D"]
    C --> D
    D --> O["Output"]
```

| Value | Produced | Last read | Slot |
| --- | --- | --- | --- |
| A | Pass 1 | Pass 3 | T0 |
| B | Pass 2 | Pass 4 | T1 |
| C | Pass 3 | Pass 4 | T2 |
| D | Pass 4 | Output conversion | T0 |

A must remain available to C after pass 2. D may reuse T0 after pass 3 if resource specifications and ordering permit it. Four logical values then fit into three slots. A snapshot branch reading A could extend its lifetime. Account separately for resources delivered directly to consumers.

### 9.2 Ownership

| Lifetime | Owner | Reuse condition |
| --- | --- | --- |
| Within one job | `PFResourcePlanner` | Last read complete, compatible specification, ordered GPU access |
| Across jobs | [PFTexturePool](../PrismFlow/Runtime/PFTexturePool.swift), `PFBufferPool` | GPU work complete and resource eligible |
| Session history | `PFHistoryStore` | State invalidated and last reader or writer finished |
| Host output or independent display | Output pool, standalone allocation, or lease | GPU, consumer, and display references released |

The plan assigns slots within a frame. Keep pooled objects alive until command-buffer completion. Reuse across command buffers requires a completion signal or explicit synchronization. CPU encoding order alone cannot establish safety.

### 9.3 Pools and budgets

- **Textures.** Match device, dimensions, texture type, format, usage, storage, and sample count. Fully overwrite or clear temporary outputs on first use.
- **Buffers.** Match device, capacity, alignment, storage, and access. Clear accumulators before use and isolate in-flight parameters. Typical uses include histograms, reductions, exposure statistics, and landmarks.
- **Output buffers.** Use bounded, specification-specific [Core Video pools](../PrismFlow/IO/PFCVPixelBufferAdapter.swift) with allocation thresholds and idle eviction. Reset color attachments on reuse. Compatible consumers may share a read-only result.
- **Accounting.** Track mappings, uploads, slots, history, in-flight work, pending deliveries, and idle caches. Count shared allocations once and report estimates separately from measurements.

One 3840 × 2160 RGBA16Float texture costs about 63.3 MiB in pixel data. Three slots cost about 189.8 MiB before inputs, outputs, alignment, and overlapping frames. Evict idle resources first, then reduce concurrency or optional preview quality according to policy. Preserve orientation and crop sampling density during [large-image upload](../PrismFlow/Pipeline/PFRenderPipeline.swift). Fail explicitly if an exact export size exceeds the budget.

## 10. Frame history

Each frame forms a directed acyclic graph. Reject `A → B → C → A` within a frame. Across frames, `HistoryRead` accesses the last committed state and `HistoryWrite` creates a candidate.

```mermaid
flowchart LR
    A["History committed for frame n−1"] --> B["HistoryRead"]
    B --> C["Temporal processing for frame n"]
    I["Input and elapsed time"] --> C
    C --> O["Current output"]
    C --> W["HistoryWrite candidate"]
    W --> S["Publish on GPU success and valid generation"]
```

History may be a scalar for smoothed EV or white balance, a buffer for histograms or motion features, a texture for denoising, or a bounded ring for fusion and motion estimation. Key entries by session, stream, instance path, history key, and generation. Camera, export, and photo sessions sharing one renderer still need independent state.

1. Initialize according to the algorithm on the first frame, after a reset, or on invalid history. Stills start fresh by default.
2. Derive elapsed time from valid presentation timestamps (PTS), including after drops. Strict temporal dependencies wait for the preceding state. Independent streams may overlap.
3. Keep candidate and committed states separate. Publish after GPU success only if generation and graph still match and the frame may update history. Failed and cancelled work must leave newer state intact.
4. Invalidate affected nodes after a source change, seek, time reversal, long gap, canvas or orientation change, abrupt ROI movement, algorithm restart, GPU failure, or explicit reset. Stale completions only reclaim resources.
5. Optimize with ordered GPU dependencies and separate history slots once failure propagation and version isolation have regression coverage.

With a previous exposure of 1.2 EV, a target of 1.8 EV, and a smoothing weight of one third, the next value is 1.4 EV. It becomes the reference only after successful completion. The algorithm derives the weight from elapsed time and its time constant.

## 11. Synchronization and outputs

### 11.1 Proposed modes

| Mode | Use | Scheduling |
| --- | --- | --- |
| `realtime(primary:)` | Camera or streaming | Primary frame drives bounded admission with immediate status |
| `offline` | Video export or batches | Ordered complete frame sets, waiting for capacity when necessary |
| `singleFrame` | Still or full-resolution photo | One result, no inherited history by default |

Start with the [scheduler](../PrismFlow/Pipeline/PFRenderScheduler.swift) limit of two frames per renderer between encoding and GPU completion. Preserve offscreen admission errors. Fair, bounded session queues must allow both export and preview to progress.

### 11.2 Matching inputs

Use `PFFrameSynchronizer` for independent sources after mapping them to a common clock. Branches of one frame already share dependency ordering.

| Policy | Rule |
| --- | --- |
| `sameFrame` | Match source, generation, and frame ID, as for a portrait mask. |
| `latest` | Choose the newest secondary frame at or before the primary timestamp within the age limit. |
| `nearestTimestamp` | Choose the smallest time difference within tolerance. Break ties toward the earlier frame and bound any wait for future frames. |
| `exactTimestamp` | Compare actual times on the same clock. |
| `staticResource` | Reuse a snapshotted image, layer, mask, or LUT. |
| `explicit` | Let the host submit a complete frame set for export or replay. |

For a 30 fps primary frame at 100 ms and 24 fps secondary frames at 83 ms and 125 ms, `latest` may use 83 ms with a 40 ms age limit. A 10 ms limit triggers the missing-frame policy.

Specify capacity, maximum wait, reuse, and fallback per secondary input. Options include waiting to a deadline, dropping the primary, bypassing explicitly, or reporting failure. Invalid timestamps require an error or explicit pairing. Seek and source changes clear queues, advance generations, and invalidate affected history.

For offline export, the media layer chooses frames. In this example the descriptor declares two camera inputs and one video output. The host has already paired both images to one output time.

```swift
let export = try renderer.makeSession(graph: descriptor, mode: .offline)
try await export.prepare()
try export.start()

for try await pair in timeline {
    let frames = PFFrameSet(
        primary: backCamera.id,
        frames: [
            backCamera.id: pair.background,
            frontCamera.id: pair.foreground
        ]
    )
    let result = try await export.render(frames, outputs: [video.id])
    let renderedFrame = try result.videoFrame(for: video)
    try await writer.append(renderedFrame)
}

try await export.finish()
```

The host supplies `timeline` and `writer`. This pull-based example consumes returned frames directly. A second push binding would duplicate delivery.

### 11.3 Independent preview and recording

The [preview driver](../PrismFlow/Preview/PFMetalPreviewDriver.swift) needs a drawable and retains the latest request. The [preview pipeline](../PrismFlow/Pipeline/PFRenderPipeline.swift) may reduce working dimensions to match the view. Recording must follow input timing and its own target dimensions.

```mermaid
flowchart TD
    I["Camera input"] --> S["Graph session · Match accepted frames asynchronously"]
    S --> X["Shared processing"]
    X --> V["Latest preview frame"]
    V --> D["MTKView.draw · Present when drawable is available"]
    X --> R["Ordered, bounded recording queue"]
    R --> W["Host encoder"]
    X --> T["Snapshot, streaming, and thumbnail consumers"]
```

- Preview displays the latest completed frame and skips draws without a drawable. Hiding, closing, or mirroring the view leaves recording active. Retain the image until display commands finish.
- Recording preserves primary timestamps, duration, and order. Reserve required capacity before accepting work. Report backpressure and drop reasons. Every accepted frame receives success or failure.
- Offline export waits for consumers. Define explicit treatment of repeated or decreasing timestamps and avoid silent frame loss.
- Streaming uses a separate low-latency queue, rate limit, and drop policy.
- Snapshots activate only on demand. Define eligibility, timeout, cancellation, and shutdown behavior.
- Analysis samples at a configured rate. Include source time and generation. Discard expired focus suggestions before hardware control.

Isolate delivery failures by output. Detach failed optional preview consumers. Report required recording failures and stop accepting work if policy demands it. A failed shared command buffer invalidates every dependent result.

## 12. Execution

A proposed `PFGraphExecutor` would take a frozen request and matching plan, assuming the coordination duties of [PFRenderPipeline](../PrismFlow/Pipeline/PFRenderPipeline.swift).

| Steps | Action | Invariant |
| --- | --- | --- |
| 1–3 | Reserve capacity, freeze a snapshot, match inputs asynchronously | Immediately return an accepted frame ID. Freeze stream generation, graph and parameter versions, PTS, and resources. Report pairing timeouts and restore capacity. |
| 4–6 | Select outputs and plan, create the job, obtain temporary resources | Check cancellation, budget, device, specifications, and history. |
| 7–9 | Map or upload inputs, bind history, encode in topological order | Keep inputs read-only. Retain original frames and Core Video mappings. Run compatible shared nodes once. |
| 10–11 | Encode output branches and submit commands | Nodes encode their own work. The executor handles submission, synchronization, and errors. |
| 12–13 | Check completion and commit valid history | Reject stale, failed, and cancelled updates. |
| 14–15 | Deliver results in order and reclaim temporary resources | Preserve externally held outputs. Release capacity and report one terminal outcome per job. |

Prefer a single main command buffer per video frame, using separate encoders as needed.

```text
PFRenderJob
└── Main command buffer
    ├── Decode
    ├── Geometry
    ├── LLIE
    ├── BLC Meter
    ├── BLC Reduction × N
    ├── BLC Exposure
    ├── BLC Temporal
    ├── BLC Compensation
    ├── HLC
    ├── LUT
    ├── Encode Video
    └── Prepare Preview
```

The actual order depends on active paths. For original-scene metering, explicitly connect the meter before LLIE. Display, specialized uploads, and external queues can require additional submissions. External textures must be ready or carry a synchronization dependency the executor can wait on.

### Failure and cancellation

| Stage | Required behavior |
| --- | --- |
| Before admission | Return the reason immediately. The host retains ownership. |
| Queued | Remove the job, release frame references and reservations, report cancellation. |
| Encoding before commit | Abort and return borrowed resources explicitly. An uncommitted buffer has no completion callback to rely on. |
| Submitted | Retain resources through GPU completion. Suppress stale delivery and history updates while reporting a terminal outcome. |
| GPU or output failure | Include the underlying cause, frame, and node. Restore queue capacity. Follow consumer contracts for external side effects. |

## 13. Custom algorithms

### 13.1 Existing single-pass filters

Use the [PFCustomFilter protocol](../PrismFlow/API/PFCustomFilter.swift) for a threshold, grayscale, inversion, simple sharpening, or single-stage grading.

```swift
// Existing API. Register once with the renderer that will use the filter.
try renderer.register(PFColorAdjustmentPass.self)

let adjustment = try PFFilterStep.custom(
    PFColorAdjustmentPass.self,
    parameters: .init(saturation: 1.1, contrast: 1.2)
)
let recipe = PFRenderRecipe(effects: [adjustment])
```

A graph adapter would translate the prepared pipeline and parameter-binding closure into one pass. Retain the input at `texture(0)`, output at `texture(1)`, and auxiliary textures starting at `texture(2)`. Decode each instance's parameters independently.

### 13.2 Multi-stage operations

The current [PFCustomOperation](../PrismFlow/API/PFCustomOperation.swift) protocol declares static inputs and outputs, `layout(inputs:parameters:)`, and `passes(parameters:)`. The following names describe the earlier graph proposal. They are illustrative roles, not method requirements for the current SDK.

| Proposed hook | Algorithm author's responsibility |
| --- | --- |
| `init(device:)` | Create pipelines and read-only resources on the supplied device. |
| `describePorts()` | Declare named inputs, outputs, and constraints. |
| `validate(parameters:)` | Check types, version, ranges, and relationships. |
| `inferOutputs()` | Derive size, format, and layout. |
| `makePasses()` | Declare access sets, temporaries, dispatch, and dependencies. |
| `historyRequirements()` | Describe temporal data, initialization, and invalidation. |
| `bind()` | Bind parameters, textures, and buffers for this frame and pass. |

Register stable type IDs explicitly. Run initialization, decoding, and callbacks outside registry locks. Check device ownership. Partition cache entries by library, function, specialization constants, and render configuration. Never overwrite parameters in use by another frame.

### 13.3 Compound filters

```swift
let group = PFFilterGroup(id: "io.github.collexhub.PrismFlow.night.v1")
let llie = group.add(PFLLIEFilter(), id: "light")
let hlc = group.add(PFHLCFilter(), id: "highlights")
let lut = group.add(PFLUTFilter(id: "night"), id: "look")

group.input --> llie --> hlc --> lut --> group.output

let night = graph.add(group, id: "nightScene")
input --> night --> preview
```

Groups support nesting, named ports, group bypass, parameter mapping, and serialization. Scope children by paths such as `nightScene/highlights`. Reused groups have independent parameters and history. Register resources such as the `night` LUT on the renderer.

## 14. Recipe compatibility

Keep [PFRenderRecipe](../PrismFlow/API/PFRenderRecipe.swift) as a convenient entry point. Under this proposal, `PFRecipeGraphBuilder` would convert a recipe to a descriptor. Save complex graphs directly when a linear array cannot express them faithfully.

```swift
// Existing recipe API. This call should remain source compatible.
let recipe = PFRenderRecipe(
    effects: [
        .llie(),
        .hlc(),
        .exposure(ev: 0.3)
    ]
)

let image = try await renderer.renderImage(frame, recipe: recipe)
```

```mermaid
flowchart LR
    F["Input"] --> D["Decode"]
    D --> G["Orientation, crop, and size"]
    G --> A["LLIE"] --> B["HLC"] --> E["Exposure"]
    E --> L["Composite layers in order"]
    L --> C["Output color and mirror"]
    C --> O["CGImage"]
```

### Compatibility rules

- Preserve published `PFRenderRecipe`, `PFLayer`, and `PFFilterStep` archives. The [step codec](../PrismFlow/API/PFFilterStep.swift) writes `isEnable` and accepts both `isEnable` and `isEnabled`.
- Derive identities for legacy steps from original positions. Retain the index mapping and separate repeated parameters. Disabled steps skip LUT loading, external lookup, and binding. Empty chains still perform required geometry, compositing, and output.
- Normalize orientation, crop and scale, run enabled effects, composite layers in order, then apply output mirroring. Crop in upright coordinates and place layers relative to the cropped canvas.
- Preserve resource and custom filter registration. Errors for unknown types, parameter decoding, or binding retain the ID and `nodeIndex`.
- Keep `renderImage`, `renderTexture`, `renderPixelBuffer`, `renderVideoFrame`, offscreen admission limits, and cancellation semantics. Preserve `timestamp` and `duration` in video output.
- Preserve `PFPreviewView.recipe`, `submit(_:)`, delegate input, and `isFrameOutputEnabled`. A bound session should supply finished frames. Keep direct and session-driven modes mutually exclusive to prevent double filtering.

Compare pixels, diagnostics, and lifetimes on fixed inputs before switching existing entry points to a shared executor.

## 15. Session lifecycle

### 15.1 Ownership

| Object | Owns | Lifetime |
| --- | --- | --- |
| `PFRenderer` | Device context, caches, registries, pools, compiler, scheduler | Long-lived on one device |
| `PFGraphSession` | Versions, plans, synchronizer, parameters, history, bindings | One stream, photo operation, or export |
| `PFRenderJob` | Frames, plan reference, Core Video mappings, working resources, completion context | Admission through GPU completion and handoff |
| Host consumer | Delivered images, textures, pixel buffers, or analysis | As long as needed |

Sessions may share one renderer without creating retain cycles. Bind views on the main thread and deliver UI callbacks on MainActor. Keep submission short and thread-safe. Serialize topology and version updates within the session. Deliver video on a dedicated ordered queue outside scheduler locks.

### 15.2 Proposed session API

| Method | Purpose |
| --- | --- |
| `renderer.makeSession(graph:mode:)` | Associate a descriptor and mode with independent state. |
| `prepare()` | Validate and prewarm known plans and pipelines. |
| `start()` | Begin admission after required bindings are ready. |
| `submit(_:to:)` | Immediately report acceptance, drop, or rejection. |
| `render(_:outputs:)` | Await selected outputs for a complete frame set. |
| `bind(_:to:)`, `unbind(_:)` | Change consumers and increment binding generations to avoid stale delivery. |
| `update(_:parameters:)`, `setEnabled(_:enabled:)` | Update a parameter snapshot or bypass. |
| `replaceGraph(_:)` | Prepare a graph and switch atomically at a frame boundary. |
| `capture(_:)` | Request the next eligible frame. |
| `finishOutput(_:)` | Stop admission to one output, drain, and detach it. |
| `pause()`, `resume()` | Suspend or resume admission and reset affected history after long gaps. |
| `flush()` | Await previously accepted work and agreed deliveries while keeping the session reusable. |
| `resetHistory()` | Advance the history generation and clear state. |
| `finish()` | Stop admission, drain, and unbind. |
| `cancel()` | Remove pending work, suppress stale output, and retire submitted work safely. |
| `statistics()` | Report throughput, latency, drops, cache use, and memory. |

### 15.3 Proposed states

```text
Created → Preparing → Ready → Running ⇄ Paused
                                 │        │
                                 └───┬────┘
                                     ▼
                                 Finishing → Finished

Any nonterminal state ── Cancel ──────────► Cancelled
Any nonterminal state ── Fatal error ─────► Failed
```

Recoverable parameter or replacement failures leave the previous session running. Terminal sessions cannot restart. Repeated cleanup must never redeliver results. Stop new input before resolving pending snapshots, frame queues, history, and bindings. After recording drains, the host still needs to finalize its encoder and muxer.

## 16. Color and coordinates

Use [frame color metadata](../PrismFlow/API/PFImageFrame.swift) and [color conversion shaders](../PrismFlow/Shaders/PFColorConversion.metal) at explicit boundaries. Every operation that changes color domains must declare both sides of the transition.

| Data | Working or target format |
| --- | --- |
| Color image | Linear sRGB, premultiplied alpha, `.rgba16Float` |
| Luminance and metering | `.r16Float` luminance, `.rg16Float` BLC guide, native Y′ with range metadata |
| Standard and high-precision masks | `.r8Unorm` and `.r16Float`, with support for the legacy RGBA16Float red channel |
| Depth | `.r16Float` or `.r32Float` with units and valid interval |
| Motion or position | `.rg16Float` or `.rg32Float` with coordinate units |
| Statistics | `MTLBuffer` with explicit element layout |
| SDR video and preview | sRGB-encoded BGRA8 and matching video attachments |

1. Accept CGImage, readable same-device 2D textures, BGRA8, and 8-bit bi-planar NV12. Decode NV12 with its true range, BT.601 or BT.709 matrix, transfer function, and chroma siting. Require explicit host fallbacks for missing metadata or return an error.
2. Normalize EXIF orientation. Use a top-left origin with explicit normalized coordinates for crop, layers, and ROI. Separate preview mirroring and aspect fill from export mirroring.
3. Respect each operation's alpha and color domain. Handle zero alpha before unpremultiplication and premultiply again afterward. Sample `.cube` LUTs in their declared encoded domain. Perform sRGB conversion once, in hardware or in a shader.
4. Map touches back through display fill, mirror, crop, and orientation in reverse order. Include source coordinates and frame versions in analysis. Hardware focus needs a known relationship between camera views and timestamps.
5. Treat delivery as SDR. Display P3, 10-bit, PQ, HLG, and HDR need additional input, metadata, range, target, display, and encoder validation. Floating-point intermediates alone establish no HDR capability.

## 17. Proposed layout

This proposed directory tree groups responsibilities in a single PrismFlow framework. Several files may be combined. For today's implementation, use the [actual source tree](../PrismFlow/). Keep file moves separate from behavior changes so pixel regressions remain traceable.

```text
PrismFlow/
├── API/
│   ├── PFRenderer.swift
│   ├── PFImageFrame.swift
│   ├── PFRenderOptions.swift
│   ├── PFRenderRecipe.swift
│   ├── PFFilterStep.swift
│   ├── PFCustomFilter.swift
│   ├── PFCustomOperation.swift
│   ├── PFFilterGraph.swift
│   ├── PFFilterGroup.swift
│   ├── PFGraphSession.swift
│   └── PFGraphConfiguration.swift
├── Base/
│   ├── PFError.swift
│   ├── PFGraphError.swift
│   ├── PFLog.swift
│   ├── PFNodeID.swift
│   ├── PFResourceID.swift
│   └── PFFrameID.swift
├── Graph/
│   ├── PFGraphNode.swift
│   ├── PFGraphPort.swift
│   ├── PFGraphEdge.swift
│   ├── PFGraphValue.swift
│   ├── PFGraphDescriptor.swift
│   ├── PFNodeDescriptor.swift
│   ├── PFPortDescriptor.swift
│   ├── PFGraphConnection.swift
│   ├── PFGraphOperators.swift
│   ├── PFSourceNode.swift
│   ├── PFConsumerNode.swift
│   ├── PFOperationNode.swift
│   ├── PFFilterNode.swift
│   ├── PFBlendNode.swift
│   ├── PFAnalysisNode.swift
│   ├── PFOutputNode.swift
│   └── PFHistoryNode.swift
├── Compiler/
│   ├── PFGraphCompiler.swift
│   ├── PFGraphValidator.swift
│   ├── PFGraphSorter.swift
│   ├── PFGraphExpander.swift
│   ├── PFFormatResolver.swift
│   ├── PFResourcePlanner.swift
│   ├── PFRenderPlan.swift
│   ├── PFRenderPlanCache.swift
│   └── PFRecipeGraphBuilder.swift
├── Pipeline/
│   ├── PFRenderPipeline.swift
│   ├── PFRenderJob.swift
│   ├── PFRenderScheduler.swift
│   ├── PFGraphExecutor.swift
│   ├── PFFrameContext.swift
│   ├── PFFrameSynchronizer.swift
│   ├── PFFrameSet.swift
│   ├── PFFrameSnapshot.swift
│   ├── PFOutputDispatcher.swift
│   └── PFParameterStore.swift
├── Passes/
│   ├── PFPassDescriptor.swift
│   ├── PFPassContext.swift
│   ├── PFDispatchPolicy.swift
│   ├── PFComputePass.swift
│   ├── PFRenderPass.swift
│   ├── PFBlitPass.swift
│   ├── PFMPSPass.swift
│   ├── PFReductionPass.swift
│   ├── PFReadbackPass.swift
│   └── PFPresentPass.swift
├── Runtime/
│   ├── PFMetalContext.swift
│   ├── PFPipelineStateCache.swift
│   ├── PFTexturePool.swift
│   ├── PFBufferPool.swift
│   ├── PFHistoryStore.swift
│   ├── PFMemoryBudget.swift
│   ├── PFRenderResourceStore.swift
│   ├── PFFilterRegistry.swift
│   └── PFOperationRegistry.swift
├── Inputs/
│   ├── PFFrameInput.swift
│   ├── PFImageInput.swift
│   ├── PFTextureInput.swift
│   ├── PFPixelBufferInput.swift
│   └── PFStaticInput.swift
├── Outputs/
│   ├── PFPreviewOutput.swift
│   ├── PFImageOutput.swift
│   ├── PFTextureOutput.swift
│   ├── PFPixelBufferOutput.swift
│   ├── PFVideoOutput.swift
│   └── PFAnalysisOutput.swift
├── Operations/
│   ├── Color/
│   │   ├── PFColorConversionPass.swift
│   │   ├── PFColorAdjustmentPass.swift
│   │   ├── PFExposurePass.swift
│   │   ├── PFExposureFilter.swift
│   │   ├── PFLUTPass.swift
│   │   └── PFLUTFilter.swift
│   ├── Geometry/
│   │   ├── PFGeometryPass.swift
│   │   └── PFGeometryFilter.swift
│   ├── Blend/
│   │   ├── PFCompositePass.swift
│   │   └── PFCompositeFilter.swift
│   ├── Enhancement/
│   │   ├── PFLLIEPass.swift
│   │   ├── PFLLIEFilter.swift
│   │   ├── PFHLCPass.swift
│   │   ├── PFHLCFilter.swift
│   │   └── PFBLCFilter.swift
│   ├── PFCustomFilterAdapter.swift
│   ├── Blur/
│   ├── Sharpen/
│   ├── Beauty/
│   ├── Distortion/
│   ├── Stylize/
│   ├── Temporal/
│   ├── Analysis/
│   └── Groups/
├── IO/
│   ├── PFCGImageAdapter.swift
│   ├── PFCVPixelBufferAdapter.swift
│   └── PFCubeLUTLoader.swift
├── Preview/
│   ├── PFPreviewView.swift
│   ├── PFMetalPreviewDriver.swift
│   └── PFPreviewPresenter.swift
├── Diagnostics/
│   ├── PFGraphDebugger.swift
│   ├── PFRenderStatistics.swift
│   └── PFPerformanceMonitor.swift
└── Shaders/
    ├── Common/
    ├── Color/
    ├── Geometry/
    ├── Blend/
    ├── Blur/
    ├── Enhancement/
    ├── Beauty/
    ├── Analysis/
    └── Temporal/
```

Filters describe features and parameters. Operation-specific passes adapt those features to GPU commands. Shared primitives belong in `Passes`.

## 18. Integration points

These links refer to current source files. The changes in the right column describe the proposed migration.

| Existing code | Preserve or extend |
| --- | --- |
| [Renderer](../PrismFlow/API/PFRenderer.swift), [options](../PrismFlow/API/PFRenderOptions.swift) | Retain device, registration, resources, and four render methods. Add graph preparation, session creation, and per-output size, color, and mirror settings. |
| [Recipe](../PrismFlow/API/PFRenderRecipe.swift), [filter step](../PrismFlow/API/PFFilterStep.swift), [custom filter](../PrismFlow/API/PFCustomFilter.swift) | Retain value semantics, crop, effects, layers, encoding, and custom bytes. Version operation references. Adapt legacy filters into one pass. |
| [Image frame](../PrismFlow/API/PFImageFrame.swift) | Preserve ownership, orientation, color, timestamp, and duration. Carry source and frame IDs in a surrounding context. |
| [Pipeline](../PrismFlow/Pipeline/PFRenderPipeline.swift), [job](../PrismFlow/Pipeline/PFRenderJob.swift), [scheduler](../PrismFlow/Pipeline/PFRenderScheduler.swift) | Replace fixed loops and `lastEffects` with instance snapshots after equivalence testing. Extend dispatch, resources, multiple results, fairness, temporal dependencies, and backpressure. Preserve cancellation and capacity limits. |
| [Metal context](../PrismFlow/Runtime/PFMetalContext.swift), [texture pool](../PrismFlow/Runtime/PFTexturePool.swift), [pipeline cache](../PrismFlow/Runtime/PFPipelineStateCache.swift) | Own device, queue, library, and pipeline creation. Reuse physical slots across jobs and isolate library-specific pipeline keys. |
| [Filter registry](../PrismFlow/Runtime/PFFilterRegistry.swift), [resource store](../PrismFlow/Runtime/PFRenderResourceStore.swift) | Preserve device checks, replacement, snapshots, and error wrapping. Resolve active resources and add factories and migration for operations. |
| [Pixel buffers](../PrismFlow/IO/PFCVPixelBufferAdapter.swift), [CGImage](../PrismFlow/IO/PFCGImageAdapter.swift), [LUT loader](../PrismFlow/IO/PFCubeLUTLoader.swift) | Bound pools by output specification. Budget uploads and explicit readbacks. Share 3D LUTs with their domains. |
| [Preview view](../PrismFlow/Preview/PFPreviewView.swift), [driver](../PrismFlow/Preview/PFMetalPreviewDriver.swift) | Keep direct preview and callbacks. Separate presentation of completed results from direct rendering. |
| [Operations](../PrismFlow/Operations), [shaders](../PrismFlow/Shaders) | Adapt exposure, grading, LLIE, HLC, LUT, geometry, and compositing. Preserve texture semantics when adding reductions and multiple outputs. |

## 19. Diagnostics

### 19.1 Actionable errors

Attach graph version, session, frame, node path, port or pass, expected and actual specifications, and underlying cause to `PFGraphError` as appropriate. Map legacy failures back to [PFError](../PrismFlow/Base/PFError.swift).

| Diagnostic | Include |
| --- | --- |
| `duplicateNodeID`, `unknownNodeType` | Instance ID or missing type and version |
| `missingInput`, `invalidConnection` | Required port or invalid endpoints |
| `portTypeMismatch`, `unsupportedFormat` | Type, dimensions, color, or device constraints |
| `cycleDetected` | Exact same-frame node and port path |
| `invalidParameters` | Path, field, allowed range, actual value |
| `resourceBudgetExceeded` | Peak estimate, budget, largest allocations |
| `dispatchUnsupported` | Required group shape and pipeline limit |
| `synchronizationFailed` | Missing frame, invalid time, age, or timeout |
| `outputBackpressure` | Output ID, capacity, retry policy |
| `nodeExecutionFailed` | Node, pass, and underlying cause |

### 19.2 Logs, visualization, and metrics

Illustrative logs using the [PFLog](../PrismFlow/Base/PFLog.swift) style follow.

```text
[PrismFlow][PFGraphCompiler] Graph compiled, nodes=12 passes=18
[PrismFlow][PFResourcePlanner] Texture slots=5
[PrismFlow][PFGraphExecutor] Frame=120 graphVersion=3
[PrismFlow][PFBLCFilter] Meter pass failed, node=night/blc
```

- `PFGraphDebugger` exports topology, expanded passes, formats, lifetimes, and slots. Debug readback extends lifetime like any other consumer.
- `PFRenderStatistics` counts accepted, completed, replaced, and dropped frames per input and output. Track reasons, queue peaks, waits, end-to-end latency, cache hits, and in-flight memory.
- `PFPerformanceMonitor` separates CPU encoding, GPU time, and display latency. Report pass timings only when counters are available.
- Keep user pixels and full parameters out of default logs. Enable frame traces, intermediate captures, and detailed counters on demand.

## 20. Implementation order

This is the dependency order of the **graph proposal**. The [recipe roadmap](render-recipe-implementation-schedule.md) tracks the implementation actually pursued. The two task numbering schemes are independent.

### Phase 1 · Data model

```text
01  PFNodeID.swift
02  PFResourceID.swift
03  PFFrameID.swift
04  PFGraphValue.swift
05  PFPortDescriptor.swift
06  PFGraphPort.swift
07  PFNodeDescriptor.swift
08  PFGraphEdge.swift
09  PFGraphDescriptor.swift
10  PFGraphNode.swift
```

Add schema versions and `PFGraphError`. Test stable IDs, repeated instances, ports, JSON round trips, unknown versions, and missing fields.

### Phase 2 · Nodes and connections

```text
11  PFSourceNode.swift
12  PFConsumerNode.swift
13  PFOperationNode.swift
14  PFFilterNode.swift
15  PFOutputNode.swift
16  PFFilterGroup.swift
17  PFGraphConnection.swift
18  PFFilterGraph.swift
19  PFGraphOperators.swift
```

Add blend, analysis, and history roles. Test chains, fan-out, joins, nested groups, graph ownership, deletion, and rewiring in Swift.

### Phase 3 · Pass primitives

```text
20  PFDispatchPolicy.swift
21  PFPassDescriptor.swift
22  PFPassContext.swift
23  PFComputePass.swift
24  PFRenderPass.swift
25  PFBlitPass.swift
26  PFMPSPass.swift
27  PFReductionPass.swift
28  PFCustomOperation.swift
29  Extend PFRenderJob.swift
```

Include readback and presentation. Compare exposure via both encoders. Exercise buffers, multiple outputs, uneven groups, failed bindings, and cancellation.

### Phase 4 · Resources

```text
30  PFBufferPool.swift
31  PFHistoryStore.swift
32  PFMemoryBudget.swift
33  PFResourcePlanner.swift
34  Extend PFTexturePool.swift
35  Extend PFRenderResourceStore.swift
36  Extend PFCVPixelBufferAdapter.swift
```

Use synthetic passes to verify lifetimes, reuse, reclamation, budget errors, and isolated history. Include delayed consumers and precommit failure.

### Phase 5 · Compiler

```text
37  PFGraphValidator.swift
38  PFGraphExpander.swift
39  PFGraphSorter.swift
40  PFFormatResolver.swift
41  PFRenderPlan.swift
42  PFGraphCompiler.swift
43  PFRenderPlanCache.swift
```

Compile test operations for known formats. Verify cycle paths, expansion, pruning, ordering, inference, and cache invalidation.

### Phase 6 · Adapters

```text
44  PFOperationRegistry.swift
45  PFExposureFilter.swift
46  PFLLIEFilter.swift
47  PFHLCFilter.swift
48  PFLUTFilter.swift
49  PFGeometryFilter.swift
50  PFCompositeFilter.swift
51  PFCustomFilterAdapter.swift
52  PFRecipeGraphBuilder.swift
```

Include color conversion, 14 grading controls, and external bindings. Compare empty, repeated, and disabled effects, layer order, LUT replacement, and error indices.

### Phase 7 · Execution and sessions

```text
53  PFFrameContext.swift
54  PFFrameSnapshot.swift
55  PFParameterStore.swift
56  PFFrameSynchronizer.swift
57  PFOutputDispatcher.swift
58  PFGraphExecutor.swift
59  Extend PFRenderScheduler.swift
60  PFGraphSession.swift
61  Extend PFRenderer.swift
```

Add `PFFrameSet`, `PFGraphConfiguration`, and result types. Start with one frame, then test concurrent sessions, offline and real-time scheduling, reset, cancellation, and replacement.

### Phase 8 · Inputs, outputs, and preview

Implement adapters, `PFPreviewPresenter`, and view binding. Test different output sizes, dual-camera composition, snapshots during recording, continuous parameter changes, recording after view dismissal, and both preview modes without duplicate processing.

### Phase 9 · Advanced algorithms and distribution

Exercise `GaussianBlur → MaskBlend → Histogram → BLC → DCP → LTA → Temporal Denoise` to cover separable passes, joins, reductions, temporal smoothing, guides, analysis, and history. Complete diagnostics, examples, public API review, and independent host linkage checks.

## 21. Acceptance tests

These are planned checks. Record device, input, configuration, expected outcome, and actual result for each run.

| Area | Pass criteria |
| --- | --- |
| Ordering and compatibility | Empty, repeated, and disabled steps match legacy behavior. Linear gray 0.375 through +1 EV, threshold 0.5, and −1 EV gives 0.5. Moving the threshold first gives 0. Compare old recipes, filters, and all four offscreen methods within predefined tolerances. |
| Branching and groups | A compatible shared instance runs once per frame. Compare original-plus-blur compositing with an independent reference. Nested groups retain paths and instance isolation. JSON preserves topology, ports, resources, and output. |
| Validation | Locate cycles, missing ports, cross-graph edges, duplicate IDs, incompatible types, missing implementations, and invalid bypasses. |
| Passes and history | Compare mixed dimensions, multiple textures, buffer-only work, statistics, and 255/256/257-element reductions to CPU references. Keep streams isolated across drops, pauses, failures, cancellation, and resets. |
| Updates | Sliding EV avoids structural recompilation. Failed replacements preserve the running graph. Accepted frames keep their parameters and resources. |
| Color and geometry | Test both NV12 ranges, BT.601/709, color patches, odd sizes, corner markers, translucent edges, mirrors, crops, and masks. |
| Timing and outputs | Trace secondary selection at 30/24 fps, misses, timeouts, missing clocks, duplicate PTS, seeks, and switches. Recording retains size and timing without a drawable, after resize, or after detachment. Idle snapshots cause no readback. Slow consumers report pressure. |
| Resources and lifecycle | Inspect slots during large uploads, specification changes, delayed releases, and long runs. Prevent early reuse and unbounded queues. Report one terminal outcome after cancellation, encoding or GPU failure, delivery failure, draining, or repeated cleanup. |
| Distribution | Build iOS, macOS, and visionOS targets. Inspect device and simulator slices, Swift interfaces, and bundled metallib. Verify linking and execution in an independent host. |

### Performance protocol

Run Release builds on physical devices at 1080p30, 1080p60, and 4K30. Begin with exposure and LUT. Add LLIE with HLC, BLC reduction, dual-input composition, and preview with recording. Fix input, device, OS, dimensions, frame rate, and build. Warm up and run for at least ten minutes per case, noting thermal state changes.

Record CPU encoding, GPU, queue, and end-to-end p50/p95/p99 latency. Count incoming, presented, and delivered frames, drops, maximum gaps, and ordering. Measure peak and steady memory, pool hits, pending deliveries, and command submissions. Compare color, alpha, edges, and algorithm error against CPU or legacy references. Inspect orientation, encoded playback, and the final frame.

Frame intervals are about 33.3 ms at 30 fps and 16.7 ms at 60 fps. Judge sustainability from continuous output. Report build, simulator, and sustained hardware evidence separately.

## 22. Module boundaries

```mermaid
flowchart TD
    C["Camera capture and hardware control"] --> I["Input adapter"]
    M["Media decoding and timeline"] --> I
    P["Photo or native texture"] --> I
    I --> G["PrismFlow · Render Graph"]
    V["Vision · Masks, landmarks, and ROI"] --> G
    E["Effects · Custom operation or group"] --> G
    G --> A["Analysis results for the host"]
    G --> D["Preview and image outputs"]
    G --> W["Media adapter · Encode and mux"]
    G --> L["Streaming adapter · Encode and publish"]
    G --> F["Flutter plug-in · Publish processed textures"]
```

| Integration | Responsibility |
| --- | --- |
| Camera | Supply retainable frames, timing, and orientation. Check freshness and confidence before driving focus or exposure. |
| PrismFlow | Process frames, compile dependencies, schedule GPU work, enhance, composite, analyze, manage resources, and deliver results. |
| Media | Choose timeline frames, demux, decode, encode, maintain A/V sync, and mux files. |
| Streaming | Integrate the encoder, publish frames, and manage network policy. |
| Vision | Supply aligned masks, face and body landmarks, ROI, and timing. |
| Effects | Register custom operations, groups, or resources. |
| Host or Flutter plug-in | Own renderer and sessions, bind views and consumers, save descriptors, present status, and handle errors. |

Keep cross-SDK dependencies in adapters. Flutter sends descriptors, parameters, and resource IDs. The Swift plug-in registers local algorithms and manages output lifetimes. A media adapter must account for row stride and obtain ownership of callback-scoped data before asynchronous GPU use.

Start by validating one input, two branches, a join, and two outputs in pure Swift. Check pixel order with exposure, LLIE, HLC, and compositing. Exercise multi-stage dispatch and temporal state with BLC. Finally, verify that preview and independent recording share upstream work.
