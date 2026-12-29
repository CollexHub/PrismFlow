# Video, camera preview, and render sessions

[Developer guide](README.md) · [Recipes](recipes.md) · [Extensions](extensions.md) · [Troubleshooting](diagnostics.md)

| Goal | Frame submission | Ordering and acceptance |
| --- | --- | --- |
| Camera viewfinder or editor preview | `MavPreviewView.submit(_:)` or a delegate supplying the next frame | A new frame replaces any pending frame to minimize latency. |
| Frame-by-frame export from a video file | Call `try await renderer.renderVideoFrame` for each frame, then wait for the encoder to consume it. | Finish each frame before reading the next. The app manages progress, audio, timing, and cancellation. |
| Shared preview, recording, and snapshots or synchronized inputs | `MavRenderSession.submit(_:to:frameID:)` | Primary frames trigger rendering. Auxiliary streams follow the matching policy. Each output has its own consumer queue. |
| Inputs already paired by the app | `submitGroup(_:namedInputs:frameID:)` or `renderer.render` | Complete groups skip the wait for auxiliary frames. Prefer an awaited call when offline export needs confirmation per frame. |

## Standalone preview

### Push or pull frames

Use `MavPreviewView` on the main thread. Its base type `MavPreviewPlatformView` maps to NSView on macOS and UIView on iOS and visionOS. Create a view and renderer with `try MavPreviewView(frame:device:)` or share existing resources with `MavPreviewView(frame:renderer:)`. The following controller works with an existing capture pipeline.

```swift
import PrismFlow

@MainActor
final class LivePreview: MavPreviewViewDelegate {
    let view: MavPreviewView
    var pullFrame: (() -> MavImageFrame?)?
    var onFrame: ((MavRenderedVideoFrame) -> Void)?

    init(renderer: MavRenderer) {
        view = MavPreviewView(renderer: renderer)
        view.recipe = MavRenderRecipe(effects: [.exposure(ev: 0.15)])
        view.mirrored = false
        view.isFrameOutputEnabled = false
        view.delegate = self
    }

    func nextFrame(in preview: MavPreviewView) -> MavImageFrame? {
        pullFrame?()
    }

    func preview(_ preview: MavPreviewView, didOutput frame: MavRenderedVideoFrame) {
        onFrame?(frame)
    }

    func preview(_ preview: MavPreviewView, didFail error: Error) {
        print("Preview failed", error)
    }

    func close() {
        view.stop()
        pullFrame = nil
        onFrame = nil
    }
}
```

1. Retain `LivePreview` strongly for the lifetime of the screen. Add `view` to a container with `addSubview` and layout constraints. The view holds a weak reference to its `delegate`.
2. To push frames, get and store a reference to `view` on the main thread, then call `view.submit(frame)` on the capture queue. To pull frames, set `pullFrame` to return a frame or `nil` immediately. Never block the main thread waiting for capture. A pending pushed frame takes priority.
3. Replace `view.recipe` on the main thread to change subsequent draws. `view.mirrored` and aspect-fill cropping affect only the displayed image. Set `isFrameOutputEnabled` to `true` to deliver processed BGRA frames to the delegate. Disabling it stops those callbacks while preserving frame requests and errors.
4. If no drawable is available, the view keeps the pending request until a newer pushed frame replaces it or display resumes. Refresh rate and view state affect preview. Use a session for recordings that require ordered frames.
5. Call `close()` when leaving the screen. `stop()` permanently stops the view. Create a new one when returning.

With an existing `MTKView`, retain a `MavMetalPreviewDriver(view:renderer:)` and call `driver.submit(frame, recipe: recipe)` from the capture queue. The driver sets the device, BGRA8 surface, and delegate. Configure `mirrored` and `onError` as needed and call `stop()` when finished. MetalKit invokes `draw(in:)` and `mtkView(_:drawableSizeWillChange:)`. Use only one driver per view.

### Wrap a captured sample with its timing

Use this helper in a capture callback that receives a `CMSampleBuffer`. It preserves the original time base. Verify camera orientation and color before providing fallback metadata. Handle missing attachments as an error if you have no reliable fallback.

```swift
import CoreMedia
import CoreVideo
import ImageIO
import PrismFlow

func cameraFrame(_ sample: CMSampleBuffer,
                 orientation: CGImagePropertyOrientation,
                 fallback: MavFrameColor? = nil) -> MavImageFrame? {
    guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return nil }
    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
    let duration = CMSampleBufferGetDuration(sample)
    return MavImageFrame(
        pixelBuffer: pixels, fallback: fallback, orientation: orientation,
        timestamp: pts.isNumeric ? pts : nil,
        duration: duration.isNumeric ? duration : nil
    )
}
```

## Record a silent MOV

PrismFlow delivers BGRA video frames. Here the app uses AVFoundation to encode H.264. Choose a new file URL in a writable directory, keep the frame dimensions fixed, and supply valid, strictly increasing presentation timestamps. Each writer instance produces a single file with no audio track. Check codec support, file output, color, and performance on your target devices.

```swift
import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import PrismFlow

actor MovieSink: MavVideoFrameWriter {
    private let writer: AVAssetWriter
    private let receiver: AVAssetWriterInput.PixelBufferReceiver
    private let width: Int
    private let height: Int
    private var lastPTS: CMTime?
    private var failure: Error?
    private var closed = false

    init(url: URL, width: Int, height: Int) throws {
        guard width > 0, height > 0, width.isMultiple(of: 2), height.isMultiple(of: 2),
              !FileManager.default.fileExists(atPath: url.path) else {
            throw MavError.render("Use positive even dimensions and a new MOV file path")
        }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        guard writer.canApply(outputSettings: settings, forMediaType: .video),
              writer.canAdd(input) else { throw MavError.render("This device does not support the requested writer settings") }
        self.width = width
        self.height = height
        self.writer = writer
        self.receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
    }

    func append(_ frame: MavRenderedVideoFrame) async throws {
        if let failure { throw failure }
        guard !closed else { throw MavError.render("The writer is closed") }
        do {
            try Task.checkCancellation()
            guard let pts = frame.timestamp, pts.isNumeric,
                  CVPixelBufferGetWidth(frame.pixelBuffer) == width,
                  CVPixelBufferGetHeight(frame.pixelBuffer) == height else {
                throw MavError.render("Invalid video dimensions or timestamp")
            }
            if let previous = lastPTS {
                guard CMTimeCompare(pts, previous) > 0 else {
                    throw MavError.render("Presentation timestamps must increase")
                }
            } else {
                try writer.start()
                writer.startSession(atSourceTime: pts)
            }
            let pixels = CVReadOnlyPixelBuffer(unsafeBuffer: frame.pixelBuffer)
            try await receiver.append(pixels, with: pts)
            lastPTS = pts
        } catch {
            failure = error
            if writer.status == .writing { writer.cancelWriting() }
            throw error
        }
    }

    func finish() async throws {
        if let failure { throw failure }
        guard !closed else { return }
        closed = true
        guard lastPTS != nil else { throw MavError.render("No video frames were written") }
        receiver.finish()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? MavError.render("Could not finalize the MOV file")
        }
    }

    func abort() {
        closed = true
        if writer.status == .writing { writer.cancelWriting() }
    }
}
```

`MavVideoFrameWriter` requires `append(_:) async throws` and provides an empty default implementation of `finish()`. File writers must implement finalization. This example starts the session at the first PTS and uses subsequent timestamps for placement. It leaves the last frame duration unspecified. Keep the pixel buffer read-only while encoding. The host handles precise final-frame duration, audio synchronization, and file segmentation according to the container format. Never send concurrent writes from two outputs to one `MovieSink`.

### Export offline, one frame at a time

```swift
import Foundation
import PrismFlow

func exportFrames<Frames: AsyncSequence>(_ frames: Frames, to url: URL,
                                         renderer: MavRenderer) async throws
where Frames.Element == MavImageFrame {
    let writer = try MovieSink(url: url, width: 1920, height: 1080)
    let options = MavRenderOptions(size: .pixel(width: 1920, height: 1080))
    let recipe = MavRenderRecipe(effects: [.blc(), .hlc()])
    let history = MavBLCHistory()
    do {
        for try await source in frames {
            try Task.checkCancellation()
            var frame = source
            frame.blcHistory = history
            let output = try await renderer.renderVideoFrame(frame, recipe: recipe, options: options)
            try await writer.append(output)
        }
        try await writer.finish()
    } catch {
        await writer.abort()
        throw error
    }
}
```

The host decoder supplies `frames` in presentation order. The example targets 16:9. Choose a crop policy first for other aspect ratios. Await each frame to keep pace with the encoder. On `CancellationError`, stop reading from the decoder and clean up unfinished files as appropriate for your app.

## Render sessions

### Two inputs, preview, recording, and snapshots

This example uses landscape 16:9 frames with `back` as the primary input and `front` as the auxiliary input. Preview and recording combine the enhanced rear camera image with the front camera. Snapshots use only the rear camera. Reuse `MovieSink` from this page.

```swift
import Foundation
import CoreGraphics
import PrismFlow

func dualRecipe() throws -> MavRenderRecipe {
    try MavRenderRecipe.build { b in
        let rear = b.source.llie().blc()
        let front = b.input("front").exposure(ev: 0.15)
        let pip = rear.composite(front, rect: CGRect(x: 0.65, y: 0.05, width: 0.3, height: 0.3))
        b.output(pip, id: "mixed")
        b.output(rear, id: "rearOnly")
    }
}

@MainActor
func startCameraSession(view: MavPreviewView, writer: MovieSink) async throws -> MavRenderSession {
    let timing = MavFrameSyncOptions(
        tolerance: 0.022, maximumAge: 0.08, maximumWait: 0.03,
        capacity: 6, missing: .useLatest
    )
    let session = try view.renderer.makeSession(
        recipe: dualRecipe(), primaryInput: "back", synchronization: timing
    )
    session.onEvent = { event in
        switch event {
        case .failed(let id, let error): print("Frame failed", id, error)
        case .consumerFailed(let name, let id, let error): print("Consumer failed", name, id, error)
        case .updateFailed(let error): print("Reverted recipe", error)
        case .dropped(let id, let reason): print("Timed out", id, reason)
        case .cancelled(let id): print("Cancelled", id)
        case .rendered(let id, let matches, let elapsed):
            print("Rendered", id, matches, elapsed)
        @unknown default: break
        }
    }
    try session.bindPreview("screen", to: view, size: .pixel(width: 1280, height: 720),
                            outputID: "mixed")
    try session.bindVideo("record", to: writer, size: .pixel(width: 1920, height: 1080),
                          capacity: 4, outputID: "mixed")
    try await session.prepare()
    try session.start()
    return session
}

func feedCamera(_ frame: MavImageFrame, cameraID: String, session: MavRenderSession) {
    switch session.submit(frame, to: cameraID) {
    case .accepted(let id, let skipped):
        if !skipped.isEmpty { print("Skipped outputs for frame", id, skipped) }
    case .dropped(let reason): print("Dropped frame", cameraID, reason)
    case .rejected(let reason): print("Submission rejected", cameraID, reason)
    @unknown default: break
    }
}
```

**Start the session.** Create `let writer = try MovieSink(url: url, width: 1920, height: 1080)`, then call `let session = try await startCameraSession(view: view, writer: writer)`. Retain the view, session, and writer. Preview and session must share the same renderer instance. Inspect the binding with `session.renderer`, `session.primaryInput`, and `session.state`.

**Connect capture callbacks.** Wrap each camera sample with `cameraFrame`. Call `feedCamera(frame, cameraID: "front", session: session)` or pass `"back"`. The primary frame sets output timing and duration. `submit` returns acceptance status synchronously and can perform pairing and plan preparation. Call it on a capture or worker queue. `onEvent` runs on a separate serial queue, so switch to the main thread for UI updates. Sample logs as needed in production.

**Capture a snapshot or stop recording.** Run the shutter action in a separate asynchronous task while the capture queue continues supplying frames. Wire each button to its corresponding function below.

```swift
import CoreGraphics
import PrismFlow

func takePhoto(_ session: MavRenderSession) async throws -> CGImage {
    try await session.capture("shutter", size: .source, outputID: "rearOnly")
}

func stopRecording(_ session: MavRenderSession) async throws {
    try await session.finishOutput("record")
}

@MainActor
func closeCamera(_ session: MavRenderSession, view: MavPreviewView) async throws {
    defer { view.stop() }
    try await session.finish()
}

func abortCamera(_ session: MavRenderSession, writer: MovieSink) async {
    session.cancel()
    await writer.abort()
}
```

- `capture` waits for the **next accepted primary frame**. Each session permits one pending snapshot. Choose a delivery ID that does not conflict with existing outputs. If frame delivery stops, the request keeps waiting for a new frame. Cancel the waiting task if needed. Ending or cancelling the session cancels any request still awaiting a primary frame.
- If `screen` or `record` selects `mixed`, the frame still requires the front camera. To capture only the rear camera when the front stream stops, drain the dependent outputs first or use a [single rear camera export](recipes.md#primary-and-named-outputs). Hiding a view leaves its output bound.
- Pass the delivery ID `record` to `finishOutput`. Its recipe port is `mixed`. The session stops reserving recording slots for new frames, waits for accepted results to be written, and calls the writer’s `finish()`. Preview continues. For the next recording, create a new writer and file and bind the output again.
- While `view.isSessionBound` is true, the view displays the latest completed result and suspends delegate frame requests and video output. Mirroring and aspect fill affect only the display. Hidden views and unavailable drawables skip that draw. To stop preview alone, call `try await session.finishOutput("screen")`, then `view.unbindSession()` on the main thread to resume standalone preview. Use `view.stop()` for permanent shutdown.
- Cancellation suppresses undelivered results. Resources used by submitted GPU work stay alive until completion. Host callbacks in progress must cooperate with cancellation. A file writer needs its own way to abort writing because `cancel()` does not guarantee a call to `finish()`.

### Frame matching

| `MavFrameSyncOptions` | Default | Rule |
| --- | --- | --- |
| `tolerance` | 0.022 s | Choose the buffered candidate with the smallest absolute timestamp difference within this tolerance. |
| `maximumAge` | 0.1 s | Reject candidates older than the primary frame by more than this limit. |
| `maximumWait` | 0.025 s | Wait 0…60 seconds for auxiliary input. Zero applies the missing-frame policy immediately. |
| `capacity` | 6 | Limit each auxiliary queue and the number of pending primary frames to 1…256, independent of writer and renderer limits. |
| `sameFrameInputs` | Empty set | Match these inputs by source frame ID. Supply the same explicit `frameID` for each one and the primary frame. |
| `missing` | `.drop` | Select a timeout policy as described below. |

Choose `.drop` to drop the frame, `.fail` to report a frame error, `.useLatest` to reuse the latest auxiliary frame at or before the primary timestamp within the age limit, or `.fallback(recipe)` to run another recipe. The fallback must expose the requested ports and have all its inputs available. If `.useLatest` finds no eligible frame, the session drops the frame. Matching by source ID always requires an exact ID match.

For a rear camera PTS of 1.000 s and front camera candidates at 0.986 s and 1.026 s, the default tolerance selects 0.986 s and reports `delta = -0.014`. If only 0.940 s is available, `.useLatest` checks its age after the timeout. Primary timestamps must increase. Independent auxiliary frames can arrive out of order. Duplicate or stale samples may be dropped. One auxiliary frame can match several primary frames.

`MavFrameMatch` records the source `frameID`, `timestamp`, time difference `delta` in seconds relative to the primary frame, and `reason`. Possible reasons are `.primary`, `.sameFrame`, `.nearest`, `.latest`, and `.explicit`. Track the job using the primary ID from `MavSubmissionStatus.accepted`. See `matches` for source IDs. For auxiliary inputs, acceptance means only that a frame entered the synchronization queue.

```swift
import PrismFlow

func submitPaired(back: MavImageFrame, front: MavImageFrame, sourceID: UInt64,
                  to session: MavRenderSession) -> MavSubmissionStatus {
    session.submitGroup(back, namedInputs: ["front": front], frameID: sourceID)
}
```

### Consumers and backpressure

For recipes without named outputs, `bindPreview`, `bindVideo`, `bindAnalysis`, and `capture` use the primary result by default. With named outputs, each method looks for a port matching the delivery ID. Pass `outputID` to use a different name. `bindOutput` uses the request’s `outputID` directly or applies the primary output rules if omitted.

```swift
import PrismFlow

func addLiveOutput(_ session: MavRenderSession,
                   send: @escaping @Sendable (MavRenderedVideoFrame) async throws -> Void) throws {
    let request = MavOutputRequest(.videoFrame, outputID: "mixed",
                                   size: .pixel(width: 960, height: 540),
                                   processAtSourceSize: true)
    try session.bindOutput("stream", request: request, policy: .dropWhenBusy(capacity: 2)) { item in
        guard case .videoFrame(let frame) = item.value else {
            throw MavError.render("The streaming output requires a video frame")
        }
        try await send(frame)
    }
}
```

| `MavDeliveryPolicy` | Behavior at capacity | When to use it |
| --- | --- | --- |
| `.ordered(capacity:)` | Reserves space before GPU work. A full queue rejects the entire primary frame. `bindVideo` defaults to 4. | Record in primary timestamp order. Track rejections upstream and decide whether to lower the frame rate, reduce work, or stop recording. |
| `.latest` | After the current callback returns, consume only the newest pending result. | Preview and `bindAnalysis` when skipping frames is acceptable. Avoid this for statistics that require every frame. |
| `.dropWhenBusy(capacity:)` | Skip this output for the current frame and let the others continue. Check `skippedOutputs`. | Live streaming or auxiliary consumers that allow subsampling. |

In `MavSessionDelivery`, `id` names the delivery, `frameID` identifies the primary job, and `value` holds a `MavFrameOutput`. The primary frame supplies `timestamp`, `duration`, and `sourceOrientation`. Use `matches` to trace the sources. `outputToSource` maps normalized output coordinates to the upright primary canvas, accounting for the recipe crop, request crop, and mirroring. Handle custom warps and coordinates inside picture-in-picture layers separately. Inspect `plan`, `timings`, and `elapsedSeconds` for diagnostics.

Callbacks run serially on each consumer’s own queue. Return only after consumption finishes. Returning immediately after starting a new task defeats the queue’s capacity limit. Never wait inside a callback for `finishOutput`, `flush`, or `finish` to drain that same callback. Retain delivered video frames until encoding completes. A `.rendered` event means the SDK produced results. A consumer may still report `.consumerFailed` afterward.

## Session state and recipe changes

| Action | State transition and behavior |
| --- | --- |
| Initialize | `makeSession` starts in `idle`. Bind outputs first. `prepare()` validates references and active static resources and enters `prepared`. The session checks actual frame dimensions, formats, and memory budget at submission. |
| Start | `start()` moves from `prepared` to `running`. The session rejects frames before startup and while draining. |
| Change parameters | `try session.update(recipe: next)` must keep bound ports valid. Immediate validation errors throw. If compilation fails for the first frame’s specifications, the session reports an error and restores the previous compilable recipe for later frames. Accepted frames keep their original snapshot. |
| Drain temporarily | Pause upstream submissions first. `try await session.flush()` enters `flushing`, applies the timeout policy immediately to requests waiting for auxiliary frames, drains GPU and consumer queues, and returns to `running`. |
| Change sources or seek | Call `resetStream()` while running to clear synchronization buffers and history and withdraw waiting frames and stale deliveries. Flush first to preserve old frames. If timestamps move backward, finish the old file and start a new one. |
| Finish normally | `finish()` enters `finishing`, then `finished` after all outputs close or `failed` on a closing error. Repeated calls share the same result. |
| Abandon | `cancel()` enters `cancelled`. Create a new session after finishing or cancelling. |

## Frame history

For offline frame-by-frame rendering, assign the same `MavBLCHistory` to `frame.blcHistory` for frames from one stream. Use textures or pixel buffers with valid timing and request video frames or textures. Still images and ordinary CGImage-only offscreen jobs meter independently. Call `history.reset()` when changing sources or seeking. Sessions manage history per instance and generation. Use `session.resetStream()` there.

BLC reads the last completed compatible frame’s state. It meters again if the PTS is invalid, the time difference is nonpositive or exceeds one second, or parameters or canvas dimensions are incompatible. Only successful, uncancelled GPU work can publish history. For strict dependence on the previous frame’s final state, await offline renders sequentially. Give each camera or independent video its own offscreen history.
