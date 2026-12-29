# PrismFlow

PrismFlow is a Swift and Metal SDK for iOS, macOS, and visionOS. Use one `MavRenderRecipe` for live camera previews, still photos, and frame-by-frame video export. It supports orientation, cropping, exposure, low-light enhancement (LLIE), highlight compensation (HLC), backlight compensation (BLC), dark channel prior dehazing (DCP), Gaussian blur, normal blending, 14 color controls, 3D LUTs, custom filters, and external texture layers (`outerTexture`).

**[Usage guide](docs/usage/README.md)** · [Recipes and filters](docs/usage/recipes.md) · [Preview and recording](docs/usage/video.md) · [Custom operations and Flutter](docs/usage/extensions.md) · [Performance and troubleshooting](docs/usage/diagnostics.md)

[Swift example](Examples/Swift/RecipeWorkflow.swift) · [Dart recipe](Examples/Flutter/recipe.dart) · [Migration and sessions](docs/render-recipe-migration.md) · [Release candidate checks](docs/render-recipe-release-candidate.md)

[Backlit portraits](docs/metal-blc-backlit-portrait.md) · [Night headlights](docs/metal-hlc-night-headlights.md) · [Camera enhancement proposal](docs/camera-enhancement-shaders.md) · [Render graph design](docs/render-graph-architecture.md)

## Quick start

**Build the framework.** Open `PrismFlow.xcodeproj` in Xcode, select the `PrismFlow` scheme and a destination, then press ⌘B. The deployment target is 27.0 on all three platforms.

**Add it to your app.** Add `PrismFlow.xcodeproj` to your project or workspace. In the app target's **Frameworks, Libraries, and Embedded Content**, add `PrismFlow.framework` and select **Embed & Sign**. Alternatively, add the following lines inside the app target in your Podfile. For a local checkout, replace the Git dependency with `pod 'PrismFlow', :path => '../PrismFlow'` and adjust the relative path. Run `pod install` and open the app's `.xcworkspace`. See the [Xcode project](PrismFlow.xcodeproj/project.pbxproj) and [podspec](PrismFlow.podspec).

```ruby
use_frameworks! :linkage => :dynamic
pod 'PrismFlow', :git => 'https://github.com/CollexHub/PrismFlow.git', :branch => 'main'
```

Xcode compiles the SDK's `.metal` files into `default.metallib`. If Xcode reports `missing Metal Toolchain`, run `xcodebuild -downloadComponent MetalToolchain`. By default, `MavRenderer` loads the library from its framework bundle. For custom packaging, pass the bundle containing the library to `MavRenderer(shaderBundle:)`.

**Distribute an XCFramework.** To build a binary package instead, run this command from the repository root.

```sh
./scripts/build-xcframework.sh
```

The script builds `build/PrismFlow.xcframework` with five Release slices covering iOS devices and simulators, macOS, and visionOS devices and simulators. Each slice includes `default.metallib`. Use a new output directory if the XCFramework already exists, for example `./scripts/build-xcframework.sh build/release`. Add the XCFramework to the app target and select **Embed & Sign**.

Filter the Xcode console by `PrismFlow` for SDK messages or `[MavRenderPipeline]` for pipeline logs. In Console on macOS, filter by subsystem `io.github.collexhub.PrismFlow`.

**Render a photo.** Copy `MavPhotoEditor` into your app. Create `let editor = try MavPhotoEditor()` once per screen or media session. When the user selects a photo, call `let result = try await editor.brighten(photo, orientation: orientation)` from an asynchronous context. Supply an SDR `CGImage` tagged with an RGB color space and the source photo's EXIF orientation.

```swift
import CoreGraphics
import ImageIO
import PrismFlow

final class MavPhotoEditor {
    let renderer: MavRenderer

    init() throws {
        renderer = try MavRenderer()
    }

    func brighten(
        _ photo: CGImage,
        orientation: CGImagePropertyOrientation = .up
    ) async throws -> CGImage {
        let frame = MavImageFrame(cgImage: photo, orientation: orientation)
        let recipe = MavRenderRecipe(effects: [.exposure(ev: 0.5)])
        return try await renderer.renderImage(frame, recipe: recipe, size: .source)
    }
}
```

`ev: 0.5` adds half a stop of exposure. Try `MavRenderRecipe()` to check input orientation and color without effects. `.source` keeps the upright, cropped pixel dimensions. `.pixel(width:height:)` scales to a specific size. Save the returned image with orientation `.up` because the pixels are already upright. Use `MavRenderer(device:)` to reuse an existing Metal device.

### Choose an output

| Task | API | Result |
| --- | --- | --- |
| Save a photo or use Core Graphics | `renderImage(_:recipe:size:colorSpace:mirrored:)` | An sRGB `CGImage` read back after GPU completion |
| Run another Metal pass | `renderTexture(_:recipe:options:)` | An independently owned `.bgra8Unorm` texture with sRGB encoding and premultiplied alpha |
| Pass a frame to Core Video | `renderPixelBuffer(_:recipe:options:)` | A BGRA8 `CVPixelBuffer` with color attachments |
| Preserve timing for video encoding | `renderVideoFrame(_:recipe:options:)` | A `MavRenderedVideoFrame` containing the `pixelBuffer` and original `timestamp` and `duration` |
| Show a viewfinder and receive processed frames | `MavPreviewView`, `MavPreviewViewDelegate` | A live preview plus timed BGRA frames via `preview(_:didOutput:)` |

All four offscreen methods are `async throws`. Keep submitted frames and referenced textures read-only until processing completes. Catch `MavError` for failures such as missing resource IDs or textures from another device. Task cancellation throws `CancellationError`.

### Use 14 color controls in preview and export

`MavColorAdjustmentPass` is a built-in single compute pass. Register it once per renderer to load `mav_color_adjustment` from the class bundle's `default.metallib`. Replace the adjustment step as sliders change. Here, `preview` is a `MavPreviewView` created with the same `renderer`.

```swift
import PrismFlow

// Register once. Lift shadows and tone down highlights.
try renderer.register(MavColorAdjustmentPass.self)
var color = MavColorAdjustmentPass.MavParameters()
color.shadows = 0.30
color.highlights = -0.35
color.vibrance = 0.20
var recipe = MavRenderRecipe(effects: [
    try .custom(MavColorAdjustmentPass.self, parameters: color)
])

// Update the existing step without moving the other filters.
color.warmth = 0.12
recipe.effects[0] = try .custom(MavColorAdjustmentPass.self, parameters: color)

// Update on the main thread for the next draw. Reuse the recipe with renderImage.
preview.recipe = recipe
```

| Parameter | Range | Default | Effect |
| --- | --- | --- | --- |
| `exposureEV` | −4…4 EV | 0 | Each additional stop doubles linear RGB |
| `brightness`, `contrast` | −1…1, 0…2 | 0, 1 | Adjust overall brightness and contrast around 18% middle gray |
| `blacks`, `shadows`, `highlights`, `whites` | −1…1 each | 0 each | Positive values brighten the corresponding tone range |
| `gamma` | 0.5…2 | 1 | Values above 1 brighten midtones and values below 1 darken them |
| `saturation`, `vibrance` | 0…2, −1…1 | 1, 0 | Zero saturation gives grayscale. Vibrance favors less saturated colors |
| `warmth`, `tint` | −1…1 each | 0 each | Positive values shift toward warm tones and magenta respectively, negative toward cool tones and green |
| `hueDegrees` | −180°…180° | 0° | Rotate hue around the luminance axis |
| `intensity` | 0…1 | 1 | Blend the input and adjusted image. Set to 0 for a comparison while leaving other filters and layers active |

Adjustments operate in linear sRGB and preserve alpha. `effects` run in array order before `outerTexture` layers. Both `.exposure(ev:)` and `exposureEV` apply if present. Older four-parameter recipes use the same filter ID and decode missing parameters with defaults. See [Swift parameters and registration](PrismFlow/Operations/MavColorAdjustmentPass.swift) and the [Metal implementation](PrismFlow/Shaders/MavColorAdjustment.metal).

### Add a LUT, crop, and external texture

Register resources on the renderer that will use them and put their IDs in the recipe. Call this function once when loading a `.cube` file and an app-created layer texture. Use the result for photos, video frames, or preview.

```swift
import CoreGraphics
import Foundation
import Metal
import PrismFlow

func makeRecipe(
    renderer: MavRenderer,
    cubeURL: URL,
    outerTexture: MTLTexture
) throws -> MavRenderRecipe {
    let cube = try String(contentsOf: cubeURL, encoding: .utf8)
    try renderer.setLUT(id: "grade", cube: cube)
    try renderer.setOuterTexture(id: "overlay", texture: outerTexture)

    return MavRenderRecipe(
        effects: [.exposure(ev: 0.5), .lut(id: "grade", intensity: 0.75)],
        crop: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8),
        layers: [MavLayer(textureID: "overlay",
                          rect: CGRect(x: 0.70, y: 0.05, width: 0.25, height: 0.20),
                          opacity: 0.8)]
    )
}
```

This recipe crops to the central 80% of each upright dimension, applies exposure and the LUT in order, then draws the overlay. `crop` refers to the upright input and `rect` to the cropped canvas. Both use a top-left origin. Set a step's `isEnabled` to `false` to bypass it temporarily.

- **LUTs.** `setLUT(id:cube:)` uploads 3D `.cube` text as `.rgba16Float`. For existing 3D textures, `setLUT(id:texture:domainMin:domainMax:)` accepts `.rgba8Unorm`, `.bgra8Unorm`, `.rgba16Unorm`, `.rgba16Float`, and `.rgba32Float` on devices with 32-bit float linear filtering. Intensity ranges from 0 to 1.
- **Layers and masks.** Use a shader-readable 2D `.rgba16Float` texture on the same device, in linear sRGB with premultiplied alpha. Register masks with `setOuterTexture` and pass the ID as `maskID` to `MavLayer`. A 2D `.r8Unorm` or `.rgba16Float` mask uses red values from 0 (hidden) to 1 (visible).
- **Resource lifetime.** Reuse an ID to replace a resource. Call `removeLUT(id:)` or `removeOuterTexture(id:)` when future recipes no longer need it. Submitted frames retain their own resource snapshots.

### Display an iOS camera preview

Add `MavPreviewView` to the screen. When ready to draw, the view requests a frame through `nextFrame(in:)`, applies its current `recipe`, and displays the result. After GPU completion, `preview(_:didOutput:)` delivers the processed frame. Keep a strong reference to `MavCameraPreview` because the view holds its delegate weakly.

```swift
import PrismFlow
import UIKit

@MainActor
final class MavCameraPreview: MavPreviewViewDelegate {
    let view: MavPreviewView
    var pendingFrame: MavImageFrame?
    private(set) var latestOutput: MavRenderedVideoFrame?
    private(set) var lastError: (any Error)?

    init(in container: UIView) throws {
        view = try MavPreviewView()
        view.delegate = self
        view.recipe = MavRenderRecipe(effects: [.exposure(ev: 0.5)])
        view.frame = container.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(view)
    }

    func nextFrame(in preview: MavPreviewView) -> MavImageFrame? {
        defer { pendingFrame = nil }
        return pendingFrame
    }

    func preview(_ preview: MavPreviewView, didOutput frame: MavRenderedVideoFrame) {
        latestOutput = frame  // Use frame.pixelBuffer, timestamp, and duration downstream.
    }

    func preview(_ preview: MavPreviewView, didFail error: any Error) {
        lastError = error
    }
}
```

Set `pendingFrame` on the main thread. Returning `nil` skips a draw. A capture queue can instead call `preview.submit(frame)` directly on the view. The latest pushed frame takes priority and can replace a pending one. Omit `nextFrame(in:)` for push-only input. All delegate callbacks run on the main thread.

The output preserves the input `timestamp` and `duration`. Its `pixelBuffer` includes orientation correction, recipe crop, filters, and layers. Large inputs scale proportionally to the drawable's processing resolution. The view samples the same buffer to fill the viewfinder. `preview.mirrored` and aspect-fill cropping affect only display. Use `renderVideoFrame` to save every frame or specify exact dimensions.

`preview.isFrameOutputEnabled` defaults to `true`. For display only, set it to `false` on the main thread to skip output pixel buffer allocation. The delegate can still supply frames and receive errors. After re-enabling, `didOutput` delivers only draws submitted from then on.

Use `MavPreviewView(frame: .zero, renderer: renderer)` to share registered filters and resources. Call `preview.stop()` on the main thread at the end of a session and create a new view next time. For an existing `MTKView`, retain a `MavMetalPreviewDriver(view:renderer:)`, call `driver.submit(frame, recipe: recipe)` on the capture queue, and finish with `driver.stop()`.

### Send processed video frames to an encoder

When a decoder supplies a `CVPixelBuffer` and timing, await each render in input order. The app provides `append` to hand the completed buffer and original timing to its encoder.

Each `MavRenderer` accepts two outstanding offscreen requests by default, including queued, encoding, and in-flight GPU work. Set `maxOutstandingOffscreenFrames` at initialization to change this. Excess requests immediately throw `MavError.offscreenCapacityExceeded(limit:)`. For ordered export, wait for the encoder to accept the current frame before reading and submitting the next.

```swift
import CoreMedia
import CoreVideo
import ImageIO
import PrismFlow

func processVideoFrame(
    _ buffer: CVPixelBuffer,
    timestamp: CMTime,
    duration: CMTime?,
    orientation: CGImagePropertyOrientation,
    knownColor: MavFrameColor?,
    renderer: MavRenderer,
    recipe: MavRenderRecipe,
    append: (CVPixelBuffer, CMTime, CMTime?) throws -> Void
) async throws {
    let frame = MavImageFrame(pixelBuffer: buffer, fallback: knownColor,
                              orientation: orientation, timestamp: timestamp, duration: duration)
    let result = try await renderer.renderVideoFrame(frame, recipe: recipe)
    try append(result.pixelBuffer, result.timestamp ?? timestamp, result.duration)
}
```

Inputs include Metal-compatible BGRA8 and 8-bit bi-planar NV12 in full or video range. Use `knownColor: nil` for complete attachments. Otherwise supply `MavFrameColor` from the capture or decoder configuration. For NV12 with BT.709 primaries, transfer function, and matrix, use `MavFrameColor(transfer: .bt709, alpha: .opaque, matrix: .bt709)`. The pixel format determines NV12 range. For a Metal texture, pass its actual color description to `MavImageFrame(texture:color:orientation:)`.

## SDK responsibilities

An offscreen request takes one primary frame, optional named inputs, and one or more output specifications. Continuous sessions advance on primary frames, pair auxiliary streams, and distribute results.

| Component | Responsibilities |
| --- | --- |
| Host app or camera SDK | Camera control, photo selection, UI, photo library, and preview or export requests |
| PrismFlow | Input mapping and upload, GPU geometry, color, compositing, and texture, pixel buffer, or image output |
| Media engine | Demuxing, decoding, encoding, audio, timelines, file I/O, and selecting frames for multitrack export |
| Optional adapter | Bridges frame formats, timing, ownership, and completion between the media engine and PrismFlow |

PrismFlow ships as one framework. Swift handles the API, recipes, frame metadata, scheduling, resources, and encoding Metal commands with `MTLCommandQueue` and `MTLCommandBuffer`. Metal Shading Language (MSL) handles sampling, color conversion, grading, and compositing. Core Video and MetalKit support I/O and preview. Dedicated FFmpeg and Flutter adapters are planned.

## How a frame moves through the pipeline

```mermaid
flowchart LR
    S["Photo, camera frame, or decoded video"] --> I["Input mapping and color conversion"]
    I --> G["Orientation, crop, and scale"]
    G --> F["Built-in and custom filters in dependency order"]
    X["Registered filters and Metal libraries"] -.-> F
    F --> C["Layer compositing"]
    L["External textures and masks"] --> C
    C --> O["Target color and pixel format"]
    O --> P["Viewfinder drawable"]
    O --> T["Texture or CVPixelBuffer"]
    O --> B["CGImage"]
```

A watermarked photo can use a 1080p preview and export at full cropped resolution. Normalize orientation first. Recipe coordinates run from 0 to 1 from the top left. Overlay bounds refer to the cropped canvas. Scale blur radii relative to the short edge when needed. Preview controls aspect-fill cropping and front camera mirroring. Set export crop and mirroring explicitly. If preview and photo differ in field of view or aspect ratio, the host must map the framing.

### Source layout

The framework sources live in `PrismFlow/`. The following map highlights the files involved in processing a frame.

```text
PrismFlow/                              Swift framework sources
├── Base/
│   ├── MavError.swift                  Metal resource, function, and pipeline errors
│   └── MavLog.swift                    Logging by source type
├── API/
│   ├── MavRenderer.swift               Offscreen API and device context
│   ├── MavImageFrame.swift             Pixels, orientation, color, and optional timing
│   ├── MavRenderRecipe.swift           Value-type recipe and ordered effects
│   ├── MavFilterStep.swift             Filter type, parameters, and enabled state
│   ├── MavCustomFilter.swift           Public protocol for single-pass filters
│   ├── MavRenderOptions.swift          Output size, color space, and related options
│   ├── MavRecipeBuilder.swift          Shared branches and named outputs
│   ├── MavRecipeInput.swift            Source, named input, resource, and result references
│   ├── MavRecipeValue.swift            Result types and ports
│   ├── MavRecipeOutput.swift           Final canvas or selected intermediate result
│   ├── MavCustomOperation.swift        Multi-port compute operations
│   └── MavRenderSession.swift          Stream synchronization, capture, and draining
├── Compiler/
│   ├── MavRecipeCompiler.swift         Active input selection and operation expansion
│   ├── MavOperationDescriptor.swift    Port types, specifications, and multi-pass expansion
│   ├── MavPassDescriptor.swift         Resource indices, access, and dispatch
│   ├── MavResourceDescriptor.swift     Texture and buffer specifications
│   ├── MavResourcePlanner.swift        Resource lifetimes and physical slots
│   ├── MavRenderPlan.swift             Immutable execution order
│   └── MavRenderPlanCache.swift        Plans keyed by layout and I/O specifications
├── Runtime/
│   ├── MavBufferPool.swift             Temporary buffer reuse
│   ├── MavHistoryStore.swift           History by stream and generation
│   ├── MavMetalContext.swift           Device, queue, library, and compute pipelines
│   ├── MavFilterRegistry.swift         Device-specific filter registration by ID
│   ├── MavPipelineStateCache.swift     Compute and render pipelines by function and configuration
│   ├── MavTexturePool.swift            Temporary textures and idle memory limits
│   └── MavRenderResourceStore.swift    LUTs and external textures by ID
├── Pipeline/
│   ├── MavFrameBindings.swift          Resources and parameters frozen before enqueueing
│   ├── MavFrameContext.swift           Physical resource bindings and GPU completion
│   ├── MavFrameSynchronizer.swift      Pairing by frame ID or primary clock
│   ├── MavOutputDispatcher.swift       Independent delivery limits per consumer
│   ├── MavRenderPipeline.swift         Encoding order, submission, and delivery
│   ├── MavRenderScheduler.swift        Offscreen capacity, scheduling, and cancellation
│   └── MavRenderJob.swift              In-flight snapshots, completion, and resource release
├── IO/
│   ├── MavCGImageAdapter.swift         Image upload, readback, and CGImage creation
│   ├── MavCVPixelBufferAdapter.swift   BGRA and NV12 mapping, metadata, and output pools
│   └── MavCubeLUTLoader.swift          Validation and 3D upload of .cube data
├── Operations/                         Built-in filters, BLC, DCP, two-pass Gaussian blur, and blending
├── Shaders/                            Metal kernels, color and geometry transforms, and presentation
└── Preview/
    ├── MavPreviewView.swift            Preview view, frame delegate, and output callbacks
    └── MavMetalPreviewDriver.swift     MTKView driver, latest pending frame, and in-flight limits
```

The framework uses an Xcode file system–synchronized group. The podspec recursively includes `.swift` and `.metal` files. See the [Xcode target](PrismFlow.xcodeproj/project.pbxproj) and [podspec](PrismFlow.podspec).

#### How the modules interact

- `MavRenderer` passes the frame, recipe, and output options to `MavRenderPipeline`. `MavPreviewView` wraps an `MTKView` and driver and uses the same pipeline for each draw.
- `MavRenderPipeline` prepares inputs and outputs through `IO`, then schedules color conversion, geometry, effects, compositing, and final format conversion. `Runtime` provides the device resources for each stage.
- Swift code in `Operations` binds input and output textures and parameters to an encoder for each pass. Kernels in `Shaders` use these bindings. Exposure uses texture indices 0 and 1 and buffer index 0. Use fixed-width types for new parameters and check structure and matrix size and alignment in both Swift and MSL.
- The pipeline normally encodes a frame in one command buffer, registers `addCompletedHandler`, then calls `commit()`. It checks completion status before delivering a result. Temporary textures return to the pool after GPU completion. Delivered outputs have independent lifetimes. Direct preview writes the drawable in the same command buffer and schedules `present(_:)` before committing. See Apple's guides to [CPU/GPU synchronization](https://developer.apple.com/documentation/metal/synchronizing-cpu-and-gpu-work) and [drawable presentation](https://developer.apple.com/documentation/metal/mtlcommandbuffer/present%28_%3A%29).

`MavMetalContext` caches built-in pipeline states by function name on one device. Registered filters retain pipelines from their own libraries, so modules may use the same kernel name. Dynamic frameworks can call [makeDefaultLibrary(bundle:)](https://developer.apple.com/documentation/metal/mtldevice/makedefaultlibrary%28bundle%3A%29) with their own bundle. Check the packaged `metallib` path in a separate CocoaPods app before distribution. Static integration needs an explicit way to locate shader resources.

## Filter chains and custom filters

### Compose filters in the app

`MavRenderRecipe.effects` is an array of `MavFilterStep` values. Without explicit inputs, enabled steps run from left to right. Each receives the previous result. An empty or fully disabled chain goes straight to compositing and output. Repeat a filter with independent parameters and `isEnabled` flags. Insert, remove, reorder, or bypass steps to compare edits.

The following example places a custom filter between two exposure adjustments. Test the order with a threshold of 0.5 that outputs white at or above the threshold and black below it. An opaque linear gray of `0.375` becomes `0.75` after one stop of exposure, then `1` after thresholding, and finally `0.5` after subtracting a stop. Move the threshold to the beginning and the result is `0`. Decode exported sRGB pixels to linear values before comparing.

```swift
import PrismFlow

// Register once at session setup with the host's filter type and step parameters.
func makeCustomRecipe<MavFilter: MavCustomFilter>(
    renderer: MavRenderer,
    filter: MavFilter.Type,
    parameters: MavFilter.MavParameters
) throws -> MavRenderRecipe {
    try renderer.register(filter)
    let step = try MavFilterStep.custom(filter, parameters: parameters)
    return MavRenderRecipe(effects: [.exposure(ev: 1), step, .exposure(ev: -1)])
}
```

After registration, call `MavFilterStep.custom` repeatedly with different parameters. Try `recipe.effects.swapAt(0, 1)` and render again with the same renderer. Each submission freezes step order, enabled flags, parameters, and resources. Preview and offscreen work share an executor. Each step reads the previous GPU texture and writes another. In-flight jobs borrow their own textures, and the app retains delivered outputs independently.

### Implement a custom filter

Use `MavCustomFilter` for one input and one same-size output. For multiple ports or compute passes, register a `MavCustomOperation` with its pipelines and resource declarations. See the [image and mask example](Examples/Swift/HighlightMask.swift).

```swift
public protocol MavCustomFilter {
    associatedtype MavParameters: Codable & Sendable
    static var id: String { get }

    init(device: any MTLDevice) throws
    var pipeline: any MTLComputePipelineState { get }
    func bind(_ parameters: MavParameters, to encoder: any MTLComputeCommandEncoder) throws
}
```

| Stage | Filter author | PrismFlow |
| --- | --- | --- |
| Registration | Choose a stable, namespaced, versioned ID such as `com.example.threshold.v1`. In `init(device:)`, load your module's Metal library and retain the pipeline and read-only resources. | Each renderer passes its own device, checks pipeline ownership, and rejects duplicate IDs and preparation failures. |
| Recipe creation | Use value semantics for `MavParameters`, for example a struct containing `level: Float`. | `.custom` stores the ID and encoded parameters. Preparation resolves enabled nodes and decodes parameters for reuse across frames using the same snapshot. |
| Encoding | Bind parameters and auxiliary resources synchronously in `bind`. For example, copy `level` to `buffer(0)`. Start auxiliary textures at index 2. | Each step gets a separate encoder. PrismFlow binds the pipeline, input `texture(0)` and output `texture(1)`, calls `bind`, dispatches over the output dimensions, and ends encoding before submitting the frame. |

Read the input without modifying it and write every output pixel. Both textures use the same device and dimensions with `.rgba16Float`, linear sRGB, and premultiplied alpha. Convert to any other working space inside the step and restore the required format before returning. Use the encoder and working textures only during this call. Copy small parameters with `setBytes` and keep separate mutable buffers for each in-flight frame. The job retains the filter and resources until GPU completion.

Unknown IDs, incompatible parameters, or binding failures report the step position and filter ID. To restore a saved recipe on another renderer, register matching filter versions and all referenced resources there. Serialize scalars, enums, and resource IDs. The registered implementation supplies Metal objects locally.

## Input formats, color, and alpha

| Input | Requirements |
| --- | --- |
| Photos | Use a color-tagged `CGImage` and pass the original orientation. Output pixels are upright, so save them with normalized orientation metadata. |
| Metal textures | Use readable 2D `.bgra8Unorm`, `.rgba8Unorm`, or `.rgba16Float` textures from the same device. The default plan executor also accepts `.rgba32Float`. The legacy path supports only the first three formats. Describe the transfer function and alpha with `MavFrameColor`. Primaries are sRGB / BT.709. |
| Camera and video | BGRA8 and 8-bit bi-planar NV12 must map to Metal. NV12 maps to `.r8Unorm` and `.rg8Unorm`. The adapter reads the YCbCr matrix, primaries, and transfer function from the frame and the range from the pixel format. Output uses BGRA8 with BT.709 primaries, sRGB transfer, and premultiplied alpha. See [Core Video texture mapping](https://developer.apple.com/documentation/corevideo/cvmetaltexturecachecreatetexturefromimage%28_%3A_%3A_%3A_%3A_%3A_%3A_%3A_%3A_%3A%29). |

PrismFlow processes SDR in linear sRGB. Intermediate textures default to `.rgba16Float`. Exposure operates in linear light. A 3D `.cube` LUT expects sRGB-encoded values, with conversion around the lookup, interpolation within its domain, and intensity blending. Scaling and compositing use premultiplied alpha. Operations on straight RGB must unpremultiply first and handle zero alpha separately. Output conversion applies the target transfer function and alpha representation. Choose a pixel format that avoids applying sRGB conversion twice in hardware and shader code. See [Apple's color tagging guide](https://developer.apple.com/documentation/avfoundation/tagging-media-with-video-color-information).

Adapters prefer the frame's color metadata. Supply missing details through the fallback option. Unsupported formats and HDR transfer functions return errors. Test range with grayscale ramps, color with known swatches, alpha with translucent edges, and orientation with labeled corners.

## Live preview and offscreen export

| Aspect | Camera preview | Photo and video export |
| --- | --- | --- |
| Scheduling | Up to two frames in flight and one pending frame. Newer frames replace pending work when the GPU is busy. | Render photos at the requested size. Await each video render and write to preserve order and timing. |
| Delivery | Present a drawable. If enabled, deliver a processed frame after GPU completion. | Return textures or pixel buffers owned by the caller. Read back pixels only for CPU image requests. |
| Measurements | Record device model, resolution, per-frame time, wait time, and dropped frames. | Track peak memory for large photos. Check frame count, order, timestamps, and failure position for video. |

Command encoding is serial, with up to two frames per renderer between encoding and GPU completion. Manage `MTKView` on the main thread and request a drawable when drawing. A capture callback synchronously replaces the latest frame reference. Each job retains its input, `CVMetalTexture` mappings, parameters, and temporary textures until GPU completion. Completion checks command status and releases temporary textures. A size-matched `CVPixelBufferPool` supplies BGRA outputs, which remain usable while retained. Cancellation removes queued jobs immediately. Submitted jobs release resources after GPU completion. See [CPU/GPU synchronization](https://developer.apple.com/documentation/metal/synchronizing-cpu-and-gpu-work) and [Apple's camera frame drop guidance](https://developer.apple.com/library/archive/technotes/tn2445/_index.html).

The texture pool matches dimensions, format, usage, and storage mode, trimming idle resources first. One 3840 × 2160 `.rgba16Float` texture needs about 63 MiB of pixel storage. If a full-size `CGImage` exceeds texture limits or the frame budget, the renderer derives a smaller upload size from the target dimensions, orientation, and crop and downsamples on the CPU. It reports an error if the smaller upload still exceeds limits. Only CPU outputs such as `CGImage` require readback.

## Planned media and Flutter integrations

The following adapters are integration designs. A media engine such as MediaWeave can expose writable software frames through a synchronous `VideoFrameView` callback. Pixel pointers expire when the callback returns. Row strides may include padding or be negative.

1. **Software frames.** Request RGBA from the media session. Upload rows respecting stride and RGBA/BGRA order. Wait for GPU completion on a background transcoding thread and copy the result back before returning. Preserve dimensions, format, and timing. Measure upload, rendering, and readback separately.
2. **Hardware frames.** Have the media layer supply a retainable `CVPixelBuffer`, timing, and release rules. Map compatible planes and send completed results to the encoder. Measure copies for each decoder, pixel format, and encoder combination before claiming zero-copy operation.

An optional iOS Flutter plugin could own the renderer and registered filters in Swift. Dart would send serializable recipes using array order for chains and stable step IDs for branches. After rendering, publish a `CVPixelBuffer` and notify [FlutterTextureRegistry](https://api.flutter.dev/ios-embedder/protocol_flutter_texture_registry-p.html). Flutter reads the frame on the raster thread. The plugin must coordinate delivery and retain the buffer across threads. The [Dart example](Examples/Flutter/recipe.dart) illustrates recipe serialization.

## Integration and verification targets

| Stage | Scope | Acceptance criteria |
| --- | --- | --- |
| 1 · Offscreen images | 1A tests exposure on the GPU. 1B adds `CGImage` and ordered filters. | Compare empty chains, disabled steps, and repeated exposure with CPU references. Check orientation and alpha edges at source size. |
| 2 · Shared preview and photo recipes | Custom filters, BGRA and NV12, preview, cropping, and 3D LUTs | Register a threshold filter from a separate app's Metal library and check both gray values above. Test independent parameters for the same ID, error locations for unknown IDs, and in-flight results during rapid changes. Compare preview and export at equal size within a color tolerance. |
| 3 · Layer compositing | External textures, masks, opacity, and multiple layers | Check relative bounds in preview and full-size photos. Look for dark fringes around transparent edges. |
| 4 · Media integration and distribution | Test device and simulator XCFramework slices. A software-frame transcode example and Swift Package integration are roadmap items. | Verify decodability, frame count, and timing. Import the package in an independent app, load the bundled shaders, and render offscreen. |

These are validation targets. Use grayscale ramps, red and blue channels, odd sizes, labeled corners, and translucent edges. Compare key operations against CPU references with pixel tolerances. Test GPU failures, cancellation, resolution changes, and delayed consumer release. Enable Metal API and Shader Validation for correctness checks on hardware. For the initial 1080p30 target, run exposure and a LUT in Release for ten minutes and record end-to-end p95 latency, GPU time, drop rate, and peak memory. See [Metal developer tools](https://developer.apple.com/documentation/xcode/metal-developer-workflows).

## Declarative recipes

**Describe the work with `MavRenderRecipe`.** The app specifies which results feed each step and which outputs it needs. PrismFlow orders the operations, shares computations, allocates temporary resources, and submits Metal commands. The filter chain and four offscreen APIs also work for more complex recipes. Store recipe values to support undo, redo, and exchange between platforms.

> The compiler and resource planner are active by default. Use `renderer.usesLegacyPipeline = true` to compare the previous linear path. Multi-output APIs always use the new plan. Pixel, cancellation, custom filter, and physical-device comparisons remain prerequisites for retiring the legacy path.

### Build a recipe

**Linear chains.** A filter with one implicit input receives the previous result. Existing apps can load their saved recipes without retaining filter objects.

```swift
let recipe = MavRenderRecipe(effects: [
    .llie(),
    .blc(),
    .hlc(),
    .exposure(ev: 0.3)
])
let image = try await renderer.renderImage(frame, recipe: recipe)
```

**Branch and merge.** Reuse the result of low-light enhancement and backlight compensation for two branches. One suppresses highlights, the other blurs the image. Blend their results and apply a LUT. The closure records dependencies. `enhanced` refers to a result that PrismFlow computes when you submit a frame.

```swift
let recipe = try MavRenderRecipe { source in
    let enhanced = source.llie().blc()
    let highlights = enhanced.hlc()
    let blurred = enhanced.gaussianBlur(radius: 10)

    return highlights
        .blend(blurred, mode: .normal, opacity: 0.3)
        .lut(id: "film", intensity: 0.8)
}

// Register the film LUT on this renderer before rendering.
let image = try await renderer.renderImage(frame, recipe: recipe)
```

```mermaid
flowchart LR
    I["Source canvas"] --> L["LLIE"] --> B["BLC"]
    B --> H["HLC"]
    B --> G["GaussianBlur"]
    H --> M["Blend background and foreground"]
    G --> M
    M --> T["LUT"] --> O["Default output"]
```

For matching frame specifications, LLIE and BLC each run once. The shared `enhanced` image remains intact until the last branch reads it. Gaussian blur accepts a radius of 0–128 working pixels. Zero bypasses the blur. Normal blending uses premultiplied alpha and foreground opacity.

**Multiple inputs and outputs.** This dual-camera recipe overlays the front camera for preview and recording, while keeping a rear-camera-only output for snapshots.

```swift
let recipe = try MavRenderRecipe.build { builder in
    let back = builder.input("back").llie().hlc()
    let front = builder.input("front").exposure(ev: 0.2)
    let composite = back.composite(
        front,
        rect: CGRect(x: 0.65, y: 0.05, width: 0.3, height: 0.3)
    )

    builder.output(composite, id: "preview")
    builder.output(composite, id: "recording")
    builder.output(back, id: "snapshot")
}
```

The recipe stores `back`, `front`, and three logical output names. Bind frames, views, encoders, and output specifications at runtime. Requesting only `snapshot` lets the compiler skip the front camera and compositing. Preview and recording share compatible work before applying their respective dimensions, mirroring, and color settings.

### Recipe model and compatibility

**One editable representation.** [MavFilterStep](PrismFlow/API/MavFilterStep.swift) stores a step's instance ID and input references. The `effects` array holds the operations. Linear chains, named builders, and decoders produce the same value type. Input references define dependencies. Execution plans are cached only at runtime.

The table uses short IDs for the branching example. Changing the intensity of `H` leaves `G` connected to `B`.

| Instance ID | Operation | Stored input references |
| --- | --- | --- |
| L | LLIE | `source` |
| B | BLC | `L.output` |
| H | HLC | `B.output` |
| G | GaussianBlur | `B.output` |
| M | Blend | `background = H.output`, `foreground = G.output` |
| T | LUT | `M.output`, with `T.output` as the default result |

**Editing and serialization rules**

| Data | Behavior |
| --- | --- |
| Source canvas | Edit `crop` as a value. Orient and crop the primary frame to form `.source`. Named inputs such as `.input("front")` carry their own orientation and color metadata. |
| Step identity | Operation IDs identify an algorithm and version. Instance IDs distinguish repeated uses. Builders generate stable IDs. Nested recipe instances have separate paths. |
| Inputs | An omitted input means the previous step, or the source for the first step. Explicit branches store `.result` with a step ID and port. Named ports such as `background`, `foreground`, and optional `mask` keep their meaning regardless of order. |
| Types | Validate images, masks, luminance, buffers, and analysis results against required specifications. Source Y′ and linear RGB luminance have distinct meanings. Conversions require defined rules. |
| Outputs and layers | Legacy recipes apply `layers` in order to the last result or source. Explicit recipes may select a primary result first. Named outputs may reference intermediate results or the final layered canvas. Select an output explicitly for a single-result call if multiple outputs have no default. |
| Editing and disabling | In implicit chains, `append`, indexed assignment, and `swapAt` affect execution order. Explicit dependencies follow IDs. Reconnect references before removing a step. Disabled single-input filters pass through. A composite can fall back to its background. A step without a valid bypass reports an error. |
| Nested recipes and extensions | Nested recipes declare inputs, parameters, and results and expand at compile time. `MavCustomFilter` supports one pass. `MavCustomOperation` can declare several inputs, outputs, passes, temporary resources, and history requirements. |

Legacy JSON stores `effects`, `crop`, and `layers` at the top level without a version. Steps write `isEnable` and read either `isEnable` or `isEnabled`. Custom parameter data and original array positions (`nodeIndex`) remain compatible. Recipes using only legacy features still encode in that format. Explicit dependencies use `schemaVersion: 2` and a `payload` containing step IDs, references, operation versions, and logical outputs. Unsupported versions or unresolved operations produce errors with context. Check supported versions before distributing recipes to older clients.

Swift and Dart can exchange serialized recipes. Swift builder closures finish at construction time. Only parameters, IDs, and references belong in an archive. Frames, textures, views, callbacks, encoders, and history remain local to the runtime. Store value snapshots for undo and redo.

### From recipe to GPU execution plan

```mermaid
flowchart TD
    A["Ordered effects array"] --> R["MavRenderRecipe"]
    B["Swift builder"] --> R
    J["Decoded JSON"] --> R
    R --> C["MavRecipeCompiler resolves and validates dependencies"]
    C --> P["MavRenderPlan orders passes and resource slots"]
    P --> E["MavRenderPipeline"]
    F["Frame group, parameters, and resource snapshot"] --> E
    E --> W["MavRenderJob encodes and submits"]
    W --> O["Deliver requested outputs"]
```

1. **Resolve dependencies.** Combine implicit predecessors, named inputs, and result references into a directed acyclic graph for one frame. Expand nested recipes and detect duplicate IDs, cross-recipe references, missing or incompatible inputs, recursion, and cycles. Declare history reads and writes separately.
2. **Work backward from outputs.** Keep only requested results and required state updates. Resolve bypasses before looking up active LUTs, layers, and custom implementations. Skip snapshot readback when no snapshot is requested.
3. **Infer specifications and order.** Determine dimensions, color, alpha, and coordinates, then perform a stable topological sort. Share a result only for the same instance, frame, and processing specifications. Branch before operations affected by a different radius, crop, or resolution. Two exposure instances remain distinct even with matching values.
4. **Expand GPU passes.** Each algorithm declares access to resources, texture and buffer indices, parameter layout, and dispatch geometry. The compiler orders dependent passes. Standard filters dispatch over a 2D pixel grid. Reductions may require full 1D threadgroups.
5. **Plan and execute.** Assign resource slots by last read, check budgets, and create an immutable `MavRenderPlan`. [MavRenderPipeline](PrismFlow/Pipeline/MavRenderPipeline.swift) and [MavRenderJob](PrismFlow/Pipeline/MavRenderJob.swift) handle encoding, submission, and cleanup. The main path normally shares one command buffer. Separate display or upload submissions require explicit synchronization.

**Plan reuse.** Plans depend on device and library, operation versions, dependency structure, layout-sensitive parameters, input specifications, and active output requirements. Changing exposure, intensity, or a same-size LUT only updates the snapshot when execution and resource layout stay unchanged. Adding steps, enabling bypasses, changing dependencies, changing pass counts, or changing outputs can select or rebuild a plan. Session updates reject structural errors immediately. If the first frame fails to compile against the new specifications, the session reports the failure and reverts to the previous valid recipe for subsequent frames. Offscreen calls throw directly. In-flight jobs keep their snapshots.

#### Multi-pass example with BLC

[MavBLCPass](PrismFlow/Operations/MavBLCPass.swift) expands a single `.blc()` step into four GPU operations using the same algorithm and [Metal bindings](PrismFlow/Shaders/MavBLC.metal) as the linear path.

| Operation | Reads | Produces |
| --- | --- | --- |
| `mav_blc_meter` | Current image and region of interest | RG16F guide sampled in 4 × 4 blocks and a buffer of group statistics |
| `mav_blc_resolve` | Group statistics, previous valid exposure, and timing | Exposure state buffer for this frame |
| `mav_blc_light` | Guide | R16F local illumination map |
| `mav_blc_apply` | Source image, illumination, and exposure state | Compensated working image |

Both `resolve` and `light` depend on `meter`. `apply` waits for both. Metering and reduction use 256 threads per group. Even threads beyond the final valid element must participate in barriers. BLC declares its internal resources so callers need only one recipe step. DCP uses the same mechanism to clear its statistics and issue 11 compute dispatches.

#### Resource ownership and history

- **Within a frame**, slots are reusable after the last read if specifications and access order permit. Linear chains alternate between two textures. Branches preserve storage while any reader remains. [MavTexturePool](PrismFlow/Runtime/MavTexturePool.swift), `MavBufferPool`, and bounded output pools manage reuse.
- **In flight**, each job retains its resources. Frame budgets account for active inputs, working slots, two generations of history, and additional copies. Inspect `renderer.workload` and `session.workload` for estimated memory and pending deliveries. Large uploads may be downsampled. Offscreen capacity is limited and a full-size export fails explicitly when it exceeds the budget. Delivered results live until the last consumer releases them.
- **Across frames**, history is isolated by session, stream, step instance, and generation. You can also supply [MavImageFrame.blcHistory](PrismFlow/API/MavImageFrame.swift) per stream. BLC uses a consistent completed snapshot per frame and publishes successful, uncancelled updates in timestamp order. Missing or decreasing times, gaps over one second, or incompatible parameters or canvases trigger fresh metering. A source switch, seek, or reset invalidates stale callbacks. Algorithms that strictly require the previous frame must wait for its state.

### Continuous rendering with multiple inputs and outputs

`MavRenderer` owns the device, caches, resources, and scheduler. Keep using the offscreen methods for individual frames. `MavRenderSession` manages continuous input, clocks, history, output bindings, and backpressure. The recipe defines relationships between results. The session determines when each consumer needs a result and in what format.

```swift
// Reuse the dual-camera recipe above and a writer supplied by the app.
let session = try renderer.makeSession(recipe: recipe, primaryInput: "back")
try session.bindPreview("preview", to: previewView)
try session.bindVideo("recording", to: writer, size: .source)
try await session.prepare()
try session.start()

// Submit frames in their capture callbacks. Handle accepted, dropped, and rejected submissions.
let frontStatus = session.submit(frontFrame, to: "front")
let backStatus = session.submit(backFrame, to: "back")

// Keep submitting frames while awaiting a snapshot. Stop recording without ending preview.
let photo = try await session.capture("snapshot")
try await session.finishOutput("recording")
```

| Scenario | Behavior |
| --- | --- |
| Multiple inputs | Pair related branches by frame ID. Match independent streams to the primary clock with tolerance, maximum age, and wait limits. Missing inputs use the configured fallback, drop, or error policy. Reuse static resource snapshots. For offline export, provide complete frame groups explicitly. |
| Preview | The [preview driver](PrismFlow/Preview/MavMetalPreviewDriver.swift) remains available. In session mode, submit only to the session. The view displays the latest result and skips presentation when no drawable is available. Mirroring and aspect-fill cropping apply only to this branch. |
| Recording and streaming | Input drives processing. Recording delivers the requested size and original timestamps and durations in order. A full queue signals backpressure. Streaming consumers can use separate limits. For a 4K recording with a 1080p preview, downscale the preview after shared work. |
| Snapshots and analysis | Enable snapshots on demand. A branch requesting pre-enhancement luminance can run independently with source timing and coordinate mapping. The camera app decides how to use analysis results. |
| Updates and shutdown | Recipe changes switch snapshots atomically. `flush()` waits for previously accepted work, `finishOutput(_:)` drains one consumer, `finish()` drains and closes the session, and `cancel()` clears waiting work and suppresses stale delivery. Each accepted primary frame receives one terminal event. |

### Implementation milestones and acceptance tests

These milestones describe the original verification goals. Consult the [implementation schedule](docs/render-recipe-implementation-schedule.md) and [release candidate checks](docs/render-recipe-release-candidate.md) for status. Keep the old renderer available until pixel, error, and scheduling comparisons pass.

| Stage | Work in dependency order | Acceptance criteria |
| --- | --- | --- |
| R0 · Baseline | Collect legacy JSON, deterministic inputs, CPU references, and previous outputs for `MavRenderRecipe`, `MavFilterStep`, and `MavRenderer`. | Establish expected results for empty chains, repeated exposure, disabled steps, custom filters, LUTs, crops, masks, BLC, and four offscreen outputs. |
| R1 · Recipe representation | Define `MavRecipeValue` and `MavRecipeInput`, extend `MavFilterStep` and `MavRenderRecipe`, then add `MavRecipeBuilder`. | Test ordering, branching, merging, nested recipes, multiple inputs and outputs, legacy fields, and JSON round trips in Swift without a Metal device. |
| R2 · Compilation | Define `MavRenderPlan` and `MavPassDescriptor` before implementing reference resolution, validation, sorting, format inference, and pruning in `MavRecipeCompiler`. | Detect missing references, cycles, and incompatible inputs. A rear-only snapshot skips the front camera. Shared steps appear once. |
| R3 · Resources | Add `MavResourcePlanner` and `MavBufferPool`, then extend `MavTexturePool` and `MavRenderJob` for multiple bindings and dispatch. | Protect shared inputs until branches merge. Test reductions with 255, 256, and 257 elements, odd sizes, budget rejection, and cancellation before submission. |
| R4 · Algorithm migration | Adapt color, geometry, exposure, LLIE, HLC, LUTs, compositing, `MavCustomFilter`, BLC, and DCP. Extend `MavFilterRegistry` and add `MavCustomOperation`. | Compare pixels between paths. Check independent custom parameters, error locations, four BLC stages, zero-intensity bypasses, and history updates. |
| R5 · Execution | Use `MavRenderPlanCache` and snapshots in place of the fixed `MavRenderPipeline` loop and `lastEffects` cache. Connect `MavRenderer` and preview, then implement `MavGaussianBlurPass` and `MavBlendPass`. | Verify branch results, blur limits, opacity, and shared step counts. Check plan reuse, recipe and LUT changes in flight, the two-frame limit, offscreen capacity, and cancellation. |
| R6 · Sessions | Add `MavRenderSession`, `MavFrameSynchronizer`, and `MavOutputDispatcher`. Update `MavRenderScheduler`, `MavCVPixelBufferAdapter`, and the preview driver. | Trace matched frames at 30 and 24 fps. Test independent preview and recording lifetimes, slow consumers, source changes, snapshots, and isolated history. |
| R7 · Distribution | Retire the legacy loop only after comparisons pass. Preserve compatible public APIs. Provide Swift and Dart examples, migration notes, and package checks. | Load the correct XCFramework and shader library in a separate app and render legacy recipes. Record build, simulator, hardware, and cross-platform round-trip results separately. |

**First end-to-end test.** Use one image with orientation markers and translucent edges. Compare equivalent linear and builder recipes, then branch from one enhanced result and composite the branches. Compare against independently rendered and composited results. Count shared executions to distinguish recipe conversion errors, color errors, and premature storage reuse.

**Performance test plan.** Start with exposure and a LUT. Measure LLIE with HLC, BLC, multi-input compositing, and concurrent preview and recording separately. On physical devices, run Release builds for ten minutes each at 1080p30, 1080p60, and 4K30. Record device, thermal state, CPU command encoding time, GPU time, end-to-end p95 latency, drops by output and cause, peak memory, and plan cache hit rate. Report supported configurations using measured results.
