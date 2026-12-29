# Performance, lifecycle, and troubleshooting

[Developer guide](README.md) · [Recipes](recipes.md) · [Video and sessions](video.md) · [Extensions](extensions.md)

## Prepare a plan and measure a real submission

`renderer.prepare` is synchronous. Use the actual frame, resources, and output specifications to check active inputs, the plan, and the budget. Preparation submits no GPU commands, so shader execution, CPU image construction, and encoder writes can still fail later. It uses the plan cache, which can give the next `render` call a cache hit.

```swift
import Foundation
import PrismFlow

func inspectAndRender(_ frame: MavImageFrame, renderer: MavRenderer) async throws -> MavFrameResult {
    let recipe = try MavRenderRecipe { input in
        let base = input.llie().blc()
        return base.hlc().blend(base.gaussianBlur(radius: 10), opacity: 0.3)
    }
    let requests: [String: MavOutputRequest] = [
        "preview": .init(.texture, size: .pixel(width: 1280, height: 720), processAtSourceSize: true),
        "movie": .init(.videoFrame, processAtSourceSize: true)
    ]
    let plan = try renderer.prepare(frame, recipe: recipe, outputs: requests)
    print("Working texture and buffer slots", plan.textureSlots, plan.bufferSlots)
    print("Compute dispatches and readbacks", plan.computeCount, plan.readbackCount)
    print("Estimated MiB", Double(plan.estimatedBytes) / 1_048_576)
    print(plan.snapshot)

    let result = try await renderer.render(frame, recipe: recipe, outputs: requests)
    let t = result.timings
    print("Frame", result.frameID, "Plan cache hit", result.plan.cacheHit)
    print("Queue ms", t.queueWait * 1000, "Encoding ms", t.encoding * 1000)
    if let gpu = t.gpu { print("GPU ms", gpu * 1000) }
    print("Elapsed ms", result.elapsedSeconds * 1000)
    for (delivery, product) in result.outputs {
        if case .failure(let error) = product { print(delivery, error.localizedDescription) }
    }
    return result
}
```

### Interpret MavRenderPlanInfo

| Field | Meaning | What to check |
| --- | --- | --- |
| `snapshot` | Human-readable plan with sequence, resources, inputs, and outputs | Print it when debugging to find missing steps or resources still needed by later reads. |
| `inputNames` | Named inputs required for this submission | If a rear-only export includes `front`, check for a request that still needs the composite output. |
| `operationCounts` | Expansion count by full instance path | Distinguish one shared step from two instances with identical parameters. Different processing specifications can create variants. |
| `passCount`, `computeCount` | Total planned passes and compute dispatches | A multistage filter can need several passes. Extra work such as displaying session results or uploading resources may fall outside these counts. |
| `readbackCount` | Independent readbacks for CGImage output | Expect zero for most video or texture requests. Snapshots using the same encoded texture can share a readback. |
| `textureSlots`, `bufferSlots` | Physical slots for working resources | Slot counts can differ from logical result counts. Shared results must stay intact until their last read. |
| `inputBytes`, `workingBytes` | Estimated active nonstatic input bytes and working slot bytes | Working slots already include delivered outputs and readback buffers for this frame. Avoid counting them twice. |
| `historyBytes`, `auxiliaryBytes` | Two generations of state, extra video copies, and history texture initialization | Delivering native textures and video together may require extra copies. |
| `estimatedBytes` | Sum of the four byte estimates above | Compare with the per-frame `workingBudgetBytes`. Driver alignment, static resources, app caches, and subsequent CPU copies may add memory. |
| `cacheHit` | Whether this submission reused a plan | Changing a nonzero exposure can reuse a plan if layout stays fixed. Dimensions, input formats, active outputs, bypasses, reuse settings, or custom parameters may trigger recompilation. |

The example creates two outputs from one enhanced image. Use `operationCounts` to check how many BLC instances ran. Each BLC instance uses four compute dispatches. DCP uses one clear and eleven compute dispatches. Upright inputs with matching dimensions can skip identity geometry transforms. Account for color decoding, geometry transforms, output encoding, and readback according to the source and destination specifications. The [candidate build notes](../render-recipe-release-candidate.md) include measurements for specific plans.

### Interpret MavFrameTimings

All times are in seconds. `preparation` measures frame preparation up to scheduling. `queueWait` measures time waiting for encoding. `encoding` measures CPU command encoding. `gpu` reports GPU execution time, or `nil` when the device supplies no valid timing. `delivery` includes post-GPU result preparation, readback, and image construction.

`elapsedSeconds` spans the start of frame preparation through result construction. It excludes time waiting for a front-camera match before preparation and downstream encoding, file writes, network sends, and actual display. The individual stages may not sum to this total. To measure camera-to-screen latency, also record capture, acceptance, presentation, and consumer return times in your app. Correlate them with `frameID`, timestamps, and `matches`.

## Memory and queues

| Signal | What it measures | What to do |
| --- | --- | --- |
| `renderer.workload` | `active` counts jobs running, `queued` counts jobs awaiting scheduling, `estimatedBytes` sums active plan budgets, and `peakBytes` records the peak. | Limit submissions upstream if the queue keeps growing. `maxOutstandingOffscreenFrames` limits offscreen acceptance only. |
| `session.workload` | `outstanding` counts unfinished primary requests, `waiting` counts pending matches, `historyBytes` measures retained state, and `outputs` reports `count` and `bytes` per output. | Distinguish waiting for input from waiting for consumers. Counts include reservations. Byte estimates cover only products in each delivery pipeline. Consumers may share resources. |
| Video output pools | The cache keeps the four most recent sizes. Each pool has an allocation threshold of eight buffers. | Check for old frames retained by writers, network queues, Flutter texture caches, or the UI. Frequent size changes can also increase allocations. |
| `renderer.clearCaches()` | Clears plans and idle textures and buffers. Flushes idle video buffers and mapping caches. | Use under memory pressure or when changing large workflows. Jobs, registered LUTs, BLC history, and app-retained results remain intact. |

A tightly packed 3840 × 2160 RGBA16Float image uses about 63.3 MiB. BGRA8 at the same size uses about 31.6 MiB. Account separately for branches, two history generations, concurrent frames, and downstream buffers. Summing consumer byte counts can double-count shared resources and does not measure actual GPU memory.

### Reduce memory use for large images

1. Disable unused outputs. For preview alone, prefer a texture to creating a CGImage every frame.
2. Specify a smaller preview size. If processing at lower resolution is acceptable, set `processAtSourceSize` to `false`. When recording at full resolution too, compare both plans. Different sampling grids can cause an algorithm to run twice.
3. With a primary CGImage and a request that allows lower-resolution processing, the SDK may downsample the upload based on orientation, crop, and target pixels. Do not assume this optimization applies to full-size requests, extra named inputs, or other input types.
4. Reduce concurrency, release older results, and use `.latest` or separate rate limits. Raise the budget only if necessary and supported by the target device. Keep whole-image statistics intact when considering tiling for BLC or DCP.
5. To diagnose overwritten resources, pass `reuseEnabled: false` to `prepare` or multi-output `render`. For a single result, set `options.reuseEnabled = false`. Compare identical inputs, recipes, and targets. Disabling reuse increases estimated costs and can affect budget checks.

### Cancel obsolete slider requests

```swift
import CoreGraphics
import PrismFlow

@MainActor
final class PhotoSlider {
    private let renderer: MavRenderer
    private var pending: Task<Void, Never>?
    private var revision: UInt64 = 0
    var show: ((CGImage) -> Void)?
    var report: ((Error) -> Void)?

    init(renderer: MavRenderer) { self.renderer = renderer }

    func update(_ frame: MavImageFrame, ev: Float) {
        cancel()
        let current = revision
        let renderer = self.renderer
        pending = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(40))
                let recipe = MavRenderRecipe(effects: [.exposure(ev: ev)])
                let image = try await renderer.renderImage(frame, recipe: recipe)
                try Task.checkCancellation()
                guard let self, self.revision == current else { return }
                self.show?(image)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.revision == current else { return }
                self.report?(error)
            }
        }
    }

    func cancel() {
        revision &+= 1
        pending?.cancel()
        pending = nil
    }
}
```

Use a frame sized for interactive preview and process the original image on final export. The app chooses the 40 ms coalescing window here. Call `cancel()` when the screen disappears. Queued work can be withdrawn. Already submitted GPU work holds resources until completion. A new request may briefly hit the capacity limit even after you cancel an older request. Never block the main thread waiting for capacity.

## Identify where a failure occurred

1. Recipe construction, decoding, and `validateReferences` report structural, version, and reference problems. Malformed JSON can also throw `DecodingError` directly.
2. `renderer.prepare` additionally checks active inputs, custom implementations, target dimensions, and estimated memory. A session’s `prepare()` has no actual frame to inspect, so its checks are narrower.
3. An asynchronous render throws for whole-frame failures. For multiple outputs, also inspect each `Result` in `outputs`. Catch `CancellationError` separately.
4. For sessions, inspect the immediate `accepted`, `dropped`, or `rejected` result from `submit`. Each accepted primary frame receives one `MavSessionEvent` of type `rendered`, `failed`, `dropped`, or `cancelled`. Consumer and update failures arrive separately. Wait for the writer to finish even after `rendered`.

```swift
import Foundation
import PrismFlow

func describeFailure(_ error: Error) -> String {
    if error is CancellationError { return "Request cancelled" }
    guard let sdk = error as? MavError else { return error.localizedDescription }
    switch sdk {
    case let .recipe(code, message, nodeIndex, stepID, port):
        let index = nodeIndex.map { String($0) } ?? "-"
        return "[\(code.rawValue)] step=\(stepID ?? "-") index=\(index) port=\(port ?? "-") \(message)"
    case let .offscreenCapacityExceeded(limit):
        return "The offscreen limit is \(limit). Wait for pending requests to finish."
    case let .renderResourceNotFound(kind, id):
        return "Register the \(kind) resource \(id) on this renderer."
    case let .filterBindingFailed(id, index, cause):
        return "Custom filter \(id) failed to bind at effects[\(index)]. \(cause.localizedDescription)"
    default:
        return sdk.localizedDescription
    }
}
```

### Recipe errors

Use `MavError.MavRecipeErrorCode` from `MavError.recipe` to choose a recovery path. Inspect `message`, `stepID`, `nodeIndex`, and `port` when available. `nodeIndex` refers to the original effects array or a compiler-generated position. GPU execution order can differ. A subrecipe’s step path can include its enclosing instance name.

| Error code | What to check |
| --- | --- |
| `invalidName`, `duplicateStepID`, `duplicateOutput` | Blank IDs, duplicate step names, repeated output bindings, or a snapshot name that conflicts with a continuous output. |
| `stepNotFound`, `inputNotFound`, `outputNotFound` | Check for removed upstream steps, unmapped subrecipe inputs, or a delivery ID used in place of an output ID. |
| `missingInput`, `invalidPort`, `typeMismatch` | Supply named frames, bind both `background` and `foreground`, and declare masks with the correct type. |
| `crossBuilderReference`, `cyclicDependency`, `recursiveSubrecipe` | Keep image references within a single builder. Remove cycles and repeated definitions on the same nested path. |
| `invalidBypass` | The disabled step has no input to pass through. Reconnect downstream consumers first. |
| `invalidParameters`, `invalidOperation` | Check parameter ranges, sizes, versions, custom pass names, indices, and undeclared or unwritten resources. |
| `unsupportedVersion`, `unsupportedOperationVersion`, `invalidArchive` | Verify the root JSON version, check for legacy fields mixed with `payload`, and register the correct operation version. |
| `ambiguousOutput` | Set `outputID` on a single-result request or declare a primary result in the recipe. |
| `compilerRequired` | Explicit dependencies reached the legacy linear executor. Check `usesLegacyPipeline`. |

### Device, resource, filter, and GPU errors

| `MavError` | Suggested action |
| --- | --- |
| `deviceUnavailable`, `commandQueueCreationFailed`, `commandBufferCreationFailed` | Check the device, process resources, and initialization result. Stop submitting if initialization throws. |
| `libraryLoadingFailed`, `functionNotFound`, `expectedKernel`, `expectedVertex`, `expectedFragment` | Check framework embedding, `default.metallib`, the supplied bundle, function names, and shader stages. |
| `computePipelineCreationFailed`, `renderPipelineCreationFailed` | Log function names, pipeline configuration, and the underlying error. Verify the actual device and pixel formats. |
| `commandBufferDeviceMismatch`, `commandBufferAlreadyCommitted` | Check device ownership and submission boundaries. A custom filter must never commit the SDK’s command buffer. |
| `unsupportedInput`, `inputTextureDeviceMismatch` | Check attachments, pixel format, texture usage, and device against [input requirements](README.md#input-formats-and-orientation). |
| `invalidTextureSize`, `unsupportedTextureConfiguration`, `textureAllocationFailed` | Record dimensions, device limits, `usage`, `storageMode`, and pixel format. Check memory and concurrency. |
| `invalidRenderResource`, `renderResourceDeviceMismatch`, `renderResourceNotFound` | Register LUTs, layers, and masks under the expected IDs on this renderer. Check size, color domain, and read access. |
| `invalidFilterID`, `duplicateFilterID`, `filterNotRegistered` | Check registration timing and avoid registering again on every refresh. Distinguish operation type IDs from step instance IDs. |
| `filterInitializationFailed`, `filterPipelineDeviceMismatch` | Trace the underlying error from custom initialization. Create pipelines with the supplied device. |
| `filterParametersInvalid`, `filterBindingFailed` | Identify whether decoding or encoder binding failed. Then check the data version, parameter ranges, and resource indices. |
| `gpuExecutionFailed` | Record the underlying Metal error, device, input specifications, recipe, and plan snapshot. Discard failed frames and their history. |
| `offscreenCapacityExceeded` | Limit concurrency, coalesce interactive requests, and await each frame for offline export. |
| `render` | Inspect `errorDescription` or `localizedDescription` for budget, Core Video allocation, session state, or output pool errors. |

## Common symptoms

| Symptom | Check first |
| --- | --- |
| A photo rotates twice or a front-camera recording is reversed | Check whether upstream pixels are already upright. Distinguish input `orientation`, view `mirrored`, and output `mirrored`. |
| Washed-out or oversaturated colors, dark fringes on transparent edges | Check transfer, matrix, range, and alpha. Mislabeling a linear premultiplied texture as sRGB or premultiplying twice changes the result. |
| Preview works but the recording has no frames | Bind the writer separately. Check writer ID, `skippedOutputs`, `consumerFailed`, dimensions, and valid PTS. |
| A snapshot never arrives | Confirm primary frames are still arriving. Check for full ordered queues or continuous outputs that still depend on a stopped front camera. |
| Preview and export show different filter strengths | Compare sampling grids, HLC and blur radii, crop, LUT registration, and color attachments. Set `processAtSourceSize` to share full-resolution processing. |
| Exposure jumps after a seek | Keep separate history for each source. Reset the relevant history on seeks and discard stale results. |
| Edits make no visible difference | Confirm the requested output depends on the edited step. Check `isEnabled`, strength, and bypass conditions. Look for the instance name in `operationCounts`. |

Filter Console by `PrismFlow` or the subsystem `io.github.collexhub.PrismFlow`. Record the device and OS version, SDK package source, frame timing, orientation, input size and format, recipe JSON, delivery requests, resource IDs, plan `snapshot`, and error chain. Remove private media, sensitive paths, and custom parameters before sharing logs.

`renderer.usesLegacyPipeline` defaults to `false`. For migration diagnostics, enable it on legacy linear recipes using the original offscreen entry points or standalone preview. Multiple outputs and sessions continue to use compiled plans. See the [candidate build notes](../render-recipe-release-candidate.md) for the status of legacy loop removal, device thermal testing, dual-camera synchronization, and pixel comparisons.
