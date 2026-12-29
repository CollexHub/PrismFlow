# Migrating from a linear filter chain to a branching recipe

New to PrismFlow? Start with the [developer guide](usage/README.md). If your app already uses a linear filter chain, you can migrate one feature at a time.

## Keep existing calls working

PrismFlow targets iOS, macOS, and visionOS 27.0. Start with your existing `MavRenderRecipe(effects:crop:layers:)`. Verify that saved recipes still load, resources resolve, and color descriptions match the input. Register custom types, LUTs, and external textures separately on each `MavRenderer`.

| Current workflow | When you need more flexibility |
| --- | --- |
| `renderImage`, `renderTexture`, `renderPixelBuffer`, or `renderVideoFrame` | Keep the same method. Set `MavRenderOptions.outputID` to select an output and use `namedInputs` to supply additional frames. |
| Append to `effects` in order | Keep using `effects` for linear chains. Use `MavRenderRecipe { source in … }` for branches with a single primary result or `build` for named outputs. |
| Render the same input repeatedly | Submit once with `renderer.render(_:namedInputs:recipe:outputs:reuseEnabled:)`. Request different sizes or formats for the same recipe result. |
| `register` and `MavCustomFilter` | The single-step interface stays the same. For multiple ports, use `registerOperation`, `MavCustomOperation`, and `MavFilterStep.operation`. |
| Push frames or pull them through a preview delegate | Keep the existing API for standalone preview. Call `makeSession` to share processing across preview, recording, and snapshots. |
| Manage `frame.blcHistory` per video stream | Continue supplying history for offscreen rendering. Sessions manage their own history. Call `resetStream()` after switching sources or seeking. |

For comparison while debugging, set `renderer.usesLegacyPipeline = true` on the original linear offscreen or direct preview path. That path cannot run explicit step dependencies, named outputs, or new operations. Multi-output renders and sessions always use an execution plan.

## Choose outputs

Use `.source` for the primary canvas, `.input("front")` for a second video stream, and `.resource` for a registered texture. The `.final` result includes the final layers. Use `.value` to refer to an intermediate result before compositing.

When you omit `outputID`, the renderer selects the primary result if one exists. Otherwise it selects the sole declared output or throws `ambiguousOutput` if there are several.

```swift
let recipe = try RecipeWorkflow.dualCamera()
let targets: [String: MavOutputRequest] = [
    "view": .init(.texture, outputID: "preview",
                  size: .pixel(width: 1920, height: 1080), processAtSourceSize: true),
    "movie": .init(.videoFrame, outputID: "recording", processAtSourceSize: true)
]
let result = try await renderer.render(backFrame, namedInputs: ["back": backFrame, "front": frontFrame],
                                       recipe: recipe, outputs: targets)
let video = try result.output("movie")
print(result.plan.computeCount, result.plan.cacheHit, result.timings)
```

The dual-camera recipe comes from [RecipeWorkflow.swift](../Examples/Swift/RecipeWorkflow.swift). The keys `view` and `movie` identify the requested deliveries. The IDs `preview` and `recording` select recipe ports. With `processAtSourceSize`, the renderer processes the cropped image at its original resolution before downscaling the preview. To export just the rear camera snapshot, call `rearPhoto` with only the rear frame and the renderer.

Static LUTs and layers use the objects the renderer acquired at submission. To replace a resource, register a new object and leave the old pixel data untouched.

## Session lifecycle and threads

For existing recipes without named outputs, `bindPreview`, `bindVideo`, and `capture` default to the primary result. With named outputs, they default to the port matching the delivery ID. Set `outputID` to select a different port.

Retain the session until `finish()` or `cancel()`. Bind views on the main thread. Submit primary and auxiliary frames on a capture or worker queue because `submit` performs frame matching and plan preparation synchronously. Output consumers run as independent asynchronous callbacks. Dispatch UI updates to the main thread. Never await an output's own `finishOutput`, `flush`, or `finish` from its callback. Those calls wait for the callback to return.

| State | Action | Result |
| --- | --- | --- |
| idle | Bind outputs and call `prepare()` | Enters prepared after validating the recipe, ports, and active static resources. The session infers dimensions when frames arrive. |
| prepared | `start()` | Enters running and accepts submissions. |
| running | `update(recipe:)` | If structural validation fails, the old recipe stays active. If a new configuration fails during submission, the session reports an error and restores the last compilable recipe for later requests. |
| running | `capture("snapshot")` | Adds a readback to the next accepted primary frame. Only one snapshot can be pending. Cancelling the wait leaves recording of that frame intact. |
| running | `flush()` | Pauses acceptance, immediately applies the missing-frame policy to waiting frames, drains in-flight work and consumer queues, then resumes running. |
| running | `finishOutput("recording")` | Removes the binding and waits for accepted frames and the writer to finish. Other outputs continue. |
| running | `resetStream()` | Clears synchronization state, history, and pending results. Callbacks already running may complete. |
| idle, prepared, running | `finish()` | Enters finishing while accepted frames drain and outputs close. Ends in finished on success or failed on a close error. Cancels a snapshot that has no assigned primary frame. |
| Any active state | `cancel()` | Enters cancelled, removes pending work and undelivered results, and signals cancellation to running asynchronous consumers. The session retains GPU resources until submitted work completes. |

### Match frames and handle backpressure

- For streams from the same source, set `sameFrameInputs` and supply the same `frameID` on primary and auxiliary frames. For independent streams, the default match uses the nearest presentation timestamp (PTS) within tolerance. Auxiliary frames may arrive out of order and may be reused.
- At timeout, the default is to drop the frame. With `useLatest`, the sample must be no newer than the primary frame and within the age limit. For `fallback`, supply an alternate recipe with matching output names. Choose `fail` to report an error. For offline work, submit the entire group with `submitGroup`.
- Submit primary frames with strictly increasing PTS. After `accepted`, follow `onEvent` for rendering, failure, drops, or cancellation. Each `MavFrameMatch` records the source frame ID, PTS, time offset from the primary frame in seconds, and the reason for selection. Acceptance of an auxiliary frame only means it entered the synchronization queue.
- Matching, output queues, and offscreen rendering have independent limits. The `ordered` policy reserves capacity and rejects the primary frame when full. The `latest` policy coalesces pending results. The `dropWhenBusy` policy skips only that output and lists it in `skippedOutputs`. Consumer errors appear as `consumerFailed`.
- Analysis outputs receive a working texture or buffer. The `outputToSource` transform accounts for the primary canvas crop and mirroring. Supply any additional transforms from custom geometry operations.

### Manage preview and memory

- A session preview shows the latest processed texture. Recording continues when the view is hidden or lacks a drawable. To detach the view, await `finishOutput("preview")`, then call `unbindSession()` on the main thread. Calling `stop()` closes that view permanently. The `isFrameOutputEnabled` flag applies only to the direct preview delegate.
- Keep a strong reference to `MavRenderedVideoFrame` or its `pixelBuffer` until asynchronous encoding completes. Release buffers promptly. The renderer keeps pools for the four most recent sizes, each with an allocation threshold of eight frames. Holding buffers too long can exhaust a pool.
- If a video pool cannot allocate a buffer for a requested size, that output reports an error. Other outputs can continue from the working texture. The `clearCaches()` method clears idle resources and execution plans while leaving in-flight work intact.
- Inspect `renderer.workload` for the scheduling queue, active work, and peak budget estimates for running plans. Inspect `session.workload` for waiting frames, history, and pending deliveries per output. Shared outputs count once per consumer, so summing those estimates can overstate GPU memory use. The default per-frame budget is 512 MiB. A source-size request fails explicitly if it exceeds the budget.

## Host export and Flutter

Run these commands from the repository root on an Apple silicon Mac after building the XCFramework. The example uses the default build directory. Use new output directories and replace the sample image and optional LUT paths.

```sh
FW="$PWD/build/PrismFlow.xcframework/macos-arm64"
xcrun --sdk macosx swiftc -parse-as-library -target arm64-apple-macosx27.0 \
  -F "$FW" -framework PrismFlow -Xlinker -rpath -Xlinker "$FW" \
  Examples/Swift/*.swift -o build/Export
build/Export input.png build/branch-output compare film.cube
dart Examples/Flutter/recipe.dart custom > build/flutter-recipe.json
build/Export input.png build/custom-output build/flutter-recipe.json
```

[Export.swift](../Examples/Swift/Export.swift) accepts `linear`, `branch`, `compare`, `mask`, `adjust`, `blc`, `dcp`, `hlc`, `hlc-tiles`, or a JSON file containing a single-result recipe. It saves the recipe and PNG output. All modes except `hlc-tiles` also print the execution plan and statistics. Use `compare` for visual inspection of the original and processed images. It does not measure algorithmic error.

BLC and DCP need full-frame statistics. The tiling example supports only upright images with a single HLC step. It pads each tile by `ceil(max(1, radius)) + 1` pixels and scales the radius by the ratio of the full image's short side to the padded tile's short side.

[recipe.dart](../Examples/Flutter/recipe.dart) generates recipe archives. The example leaves the Flutter plugin to the host app.

1. Keep `effects`, `crop`, `layers`, and `isEnable` in legacy archives without a version field. Branching recipes wrap `payload` in an envelope with `schemaVersion: 2`. Operations declare their own versions.
2. Query the Swift host for `MavRenderRecipe.currentSchemaVersion` before sending a recipe. The host must track and expose the versions of custom operations it registers. The example channel exposes only the schema version. Preserve the original document and report an explicit error for unknown versions. Encode custom parameters as UTF-8 JSON bytes, then Base64 to match the Swift Codable representation of Data.
3. In the Swift plugin, decode `MavRenderRecipe` with `JSONDecoder` and register the same LUTs and custom operations as the editor. Keep the renderer, stream history, textures, and callbacks on the native side.
4. With `FlutterTexture`, synchronize access when swapping the latest buffer. Retain the new frame before notifying Flutter that the texture is available. Return an independently retained reference from `copyPixelBuffer`. At shutdown, stop accepting frames, unregister the texture, then release the native cache.
