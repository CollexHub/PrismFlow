# PrismFlow developer guide

This guide covers the D85 candidate API. The project uses Swift 5 language mode and targets **iOS 27.0, macOS 27.0, and visionOS 27.0**. For a single photo, create a `MavRenderer`, wrap the input in a `MavImageFrame`, and submit a `MavRenderRecipe`. To drive several consumers from a continuous stream of primary frames, add a `MavRenderSession`.

## Find a workflow

| Task | Guide |
| --- | --- |
| Integrate the SDK and render your first photo | [App setup](#app-setup) · [Export a photo to PNG](#export-a-photo-to-png) |
| Choose a CGImage, texture, or pixel buffer and diagnose color issues | [Input formats and orientation](#input-formats-and-orientation) · [Offscreen output types](#offscreen-output-types) |
| Adjust exposure, brighten shadows, suppress headlights, compensate for backlighting, remove haze, or use the 14 color controls | [Built-in filter parameters](recipes.md#built-in-filter-parameters) · [Color controls](recipes.md#color-controls) |
| Add watermarks, change LUTs, share branches, and save or restore edits | [Recipes and layers](recipes.md) · [Archives and versions](recipes.md#archives-and-versions) |
| Get several results from one recipe | [Request multiple outputs](#request-multiple-outputs) |
| Preview camera frames, synchronize two inputs, take snapshots, or write a MOV file | [Video and render sessions](video.md) |
| Write a Metal filter or output a mask or statistics | [Custom filters and operations](extensions.md) |
| Send recipes from Flutter, process images in Swift, and display video | [Flutter integration](extensions.md#flutter-integration) |
| Inspect plans, limit memory and frames in flight, or diagnose errors | [Performance and troubleshooting](diagnostics.md) |

[Swift examples](../../Examples/Swift/) · [Dart recipe](../../Examples/Flutter/recipe.dart) · [Migration guide](../render-recipe-migration.md) · [Release candidate build notes](../render-recipe-release-candidate.md)

**Using the examples**  Combine functions in the order shown on each page. If an example references a type from another section, include that code in the same app target. The original D85 checks combined the Swift examples with their dependencies and type-checked them for iOS, macOS, and visionOS. The native Flutter channel was checked only on iOS. Verify camera capture, recorded files, cross-platform messages, and visual results in your own app.

## App setup

### Choose a dependency

1. **XCFramework** — In the app target, add `PrismFlow.xcframework` under **General → Frameworks, Libraries, and Embedded Content**. Choose **Embed & Sign** for a dynamic framework. Keep all slices and resources when extracting the package. The build script writes to `build/PrismFlow.xcframework` by default. If you already have an older package, check that it exports `MavRenderSession` and `MavCustomOperation`.
2. **Xcode project** — Add `PrismFlow.xcodeproj` to your app project or workspace. Link `PrismFlow.framework` to the app target and verify the target dependencies and embedding settings. Build the framework with the app whenever you change Swift or Metal sources.
3. **Local CocoaPods dependency** — Add the following configuration to your Podfile, adjust the relative path, run `pod install`, and open the generated `.xcworkspace`. See the [podspec](../../PrismFlow.podspec) for versions and source file patterns.

```ruby
platform :ios, '27.0'
target 'PhotoApp' do
  use_frameworks! :linkage => :dynamic
  pod 'PrismFlow', :path => '../PrismFlow'
end
```

To build the XCFramework yourself, run the [build script](../../scripts/build-xcframework.sh) from the repository root. Choose a directory that does not already contain `PrismFlow.xcframework`. The script archives iOS, iOS Simulator, macOS, visionOS, and visionOS Simulator in order, checks each framework for `default.metallib`, and assembles the XCFramework.

```sh
bash scripts/build-xcframework.sh build/PhotoAppSDK
```

Link only one copy of the SDK per app target. By default, the renderer loads the Metal library from the framework bundle. If your resources live elsewhere, pass the bundle containing `default.metallib` as `shaderBundle`. Custom operations supply their own pipelines and load shaders from their own modules.

### Create and retain a renderer

```swift
import Foundation
import Metal
import PrismFlow

func makePhotoRenderer(device: MTLDevice? = nil, shaderBundle: Bundle? = nil) throws -> MavRenderer {
    let renderer = try MavRenderer(
        device: device,
        shaderBundle: shaderBundle,
        workingBudgetBytes: 512 * 1024 * 1024,
        maxOutstandingOffscreenFrames: 2
    )
    try renderer.register(MavColorAdjustmentPass.self)
    return renderer
}
```

- `MavRenderer()` uses the default Metal device. Keep an instance for the lifetime of a screen or processing pipeline so you can reuse pipelines and resources across frames. If you already use Metal, pass the same `device`. Create additional textures with `renderer.device`.
- `workingBudgetBytes` limits the estimated resources for each submission and defaults to 512 MiB. `maxOutstandingOffscreenFrames` defaults to 2 and counts both queued and submitted offscreen jobs. Both values must be positive. Raising the offscreen limit allows a longer queue. Each renderer still runs at most two jobs at once.
- Call `register` once per renderer and type for the SDK's 14-control color adjustment example or another single-pass custom filter. Built-in steps such as exposure, LLIE, BLC, and DCP work without registration. On a separate export renderer, register the required filters, custom operations, LUTs, and layers again.
- The host supplies images and video frames. Processing a file the app can already read and writing a PNG to its sandbox do not trigger camera or photo library permission prompts. For camera capture, set `NSCameraUsageDescription` and handle authorization in the app. For PhotoKit access, use `NSPhotoLibraryUsageDescription` for reading or `NSPhotoLibraryAddUsageDescription` for add-only access. Handle microphone permission separately when recording audio.

## Export a photo to PNG

This example uses only PrismFlow and system frameworks. The current process must have read access to the input URL. Create the output directory first and choose an unused filename. The example refuses to overwrite existing files. When using a `UIImage`, pass its corresponding EXIF orientation along with its `cgImage` because the orientation may be stored separately.

```swift
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PrismFlow

enum PhotoExport {
    static func load(_ url: URL) throws -> MavImageFrame {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw MavError.render("Could not read the first image")
        }
        let fields = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let raw = (fields?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1
        let orientation = CGImagePropertyOrientation(rawValue: raw) ?? .up
        return MavImageFrame(cgImage: image, orientation: orientation)
    }

    static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ) else { throw MavError.render("Could not initialize the PNG encoder") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw MavError.render("PNG encoding failed")
        }
        return data as Data
    }

    static func export(from input: URL, to output: URL, renderer: MavRenderer) async throws -> URL {
        let frame = try load(input)
        let recipe = MavRenderRecipe(effects: [
            .exposure(ev: 0.3),
            .hlc(.init(intensity: 0.4))
        ])
        let image = try await renderer.renderImage(frame, recipe: recipe, size: .source)
        let data = try png(image)
        try Task.checkCancellation()
        try data.write(to: output, options: .withoutOverwriting)
        return output
    }
}
```

Call this helper with the selected image URL from an asynchronous action. It returns a unique URL in the temporary directory for previewing or sharing. Use a persistent app directory for files you intend to keep. File reads and PNG encoding are synchronous, so move this work off the main thread for large images.

```swift
import Foundation
import PrismFlow

func exportSelection(_ input: URL) async throws -> URL {
    let renderer = try MavRenderer()
    let output = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
        .appendingPathExtension("png")
    return try await PhotoExport.export(from: input, to: output, renderer: renderer)
}
```

The output is an upright sRGB image. The example saves only pixels. To retain EXIF, location, depth, or other metadata, select the fields in your app and set the output orientation to `.up`. For a first troubleshooting step, use an empty `MavRenderRecipe()` and check orientation, color, and transparency.

### Run the sample export tool

After building the package on an Apple silicon Mac, run these commands from the repository root. Replace `input.png` with an SDR image that has an RGB color profile. Use a new output directory for each run.

```sh
FW="$PWD/build/PhotoAppSDK/PrismFlow.xcframework/macos-arm64"
xcrun --sdk macosx swiftc -parse-as-library -target arm64-apple-macosx27.0 \
  -F "$FW" -framework PrismFlow -Xlinker -rpath -Xlinker "$FW" \
  Examples/Swift/*.swift -o build/Export
build/Export input.png build/first-photo linear
build/Export input.png build/first-branch compare
```

[Export.swift](../../Examples/Swift/Export.swift) saves the recipe as `recipe.json` and writes `render.png`. The `compare` mode also produces `original.png` and `processed.png`. Other choices are `branch`, `mask`, `adjust`, `blc`, `dcp`, `hlc`, `hlc-tiles`, and a JSON file path for a single-output recipe. To enable the `film` LUT, add a `.cube` file path after `branch` or `compare`. See [RecipeWorkflow.swift](../../Examples/Swift/RecipeWorkflow.swift) for the complete workflow.

## Input formats and orientation

| Source | Initializer | Requirements |
| --- | --- | --- |
| Photo decoded by ImageIO or the photo library | `MavImageFrame(cgImage:orientation:timestamp:duration:)` | SDR with an explicit RGB color space. The upload converts pixels to sRGB. Preconvert images with a missing color space, DeviceRGB, HDR, or content headroom above 1. |
| Metal texture | `MavImageFrame(texture:color:orientation:timestamp:duration:)` | A readable 2D texture on the renderer's device using `.bgra8Unorm`, `.rgba8Unorm`, `.rgba16Float`, or `.rgba32Float`. The legacy path excludes `.rgba32Float`. Avoid hardware `_srgb` formats and set `videoRange` to `false`. |
| Camera or decoder pixel buffer | `MavImageFrame(pixelBuffer:fallback:orientation:timestamp:duration:)` | Progressive, Metal-compatible BGRA8 or bi-planar NV12 in full or video range. The SDK rejects 10-bit, interlaced, and other planar layouts. |

Keep the default `orientation` of `.up` for pixels that are already upright. Otherwise, supply the actual orientation of the sensor or photo. The optional `timestamp` and `duration` fields use `CMTime`. For video, provide both presentation timestamp (PTS) and frame duration when possible. You can set `blcHistory` after initialization. See [Frame history](video.md#frame-history).

### Color metadata

Use `MavFrameColor.sRGB` for full-range RGB textures with sRGB encoding and premultiplied alpha. These fields describe how to interpret the input pixels.

| Field | Default and alternatives | Purpose |
| --- | --- | --- |
| `transfer` · `MavFrameColor.MavTransfer` | `.sRGB`, `.linear`, `.bt709` | Transfer curve used for decoding. Set `.linear` explicitly for linear textures. |
| `alpha` · `MavFrameColor.MavAlpha` | `.premultiplied`, `.straight`, `.opaque` | How to reconstruct colors in BGRA and RGB textures. NV12 is opaque. |
| `matrix` · `MavFrameColor.MavMatrix` | `.bt709` or `.bt601` | Coefficients for NV12 Y′CbCr to RGB conversion. |
| `chromaSite` · `MavFrameColor.MavChromaSite` | `.center`, `.left`, `.topLeft`, `.top`, `.bottomLeft`, `.bottom` | Sample location on the NV12 chroma plane. |
| `videoRange` | `false` | Direct RGB textures require full range. The pixel buffer format determines the actual NV12 range. |

Core Video attachments take precedence over `fallback`. Supply fallback values only for known sources with missing metadata. Unsupported attachments, such as unsupported primaries or HDR transfer functions, still produce an error. BT.709 is the only supported explicit primaries attachment. When NV12 chroma location is missing, the adapter uses `fallback.chromaSite` if supplied and otherwise defaults to `.center`. The NV12 Y′ plane contains nonlinear luma.

```swift
import CoreMedia
import CoreVideo
import Metal
import PrismFlow

func wrapLinearTexture(_ texture: MTLTexture) -> MavImageFrame {
    MavImageFrame(texture: texture, color: .init(transfer: .linear, alpha: .premultiplied))
}

func wrapKnown709(_ buffer: CVPixelBuffer, pts: CMTime, duration: CMTime) -> MavImageFrame {
    let fallback = MavFrameColor(chromaSite: .left, transfer: .bt709, alpha: .opaque, matrix: .bt709)
    return MavImageFrame(pixelBuffer: buffer, fallback: fallback, timestamp: pts, duration: duration)
}
```

The SDK retains the submitted frame and related resources. Wait for the producer to finish writing before submitting, and keep the data read-only until all consumers finish. Rewriting a texture in use can corrupt the image. Allocate separate resources per frame or use buffers with independent lifetimes.

## Offscreen output types

When you need only one result per frame, choose the corresponding method. All four entry points are `async throws`.

| Method | Return type | When to use it |
| --- | --- | --- |
| `renderImage(_:recipe:size:colorSpace:mirrored:)` or `renderImage(_:recipe:options:)` | `CGImage` | Save, share, or build UI thumbnails. This requires GPU-to-CPU readback. |
| `renderTexture(_:recipe:options:)` | `MTLTexture` | Feed a custom Metal pass with an independent BGRA8Unorm texture containing sRGB-encoded color and premultiplied alpha. |
| `renderPixelBuffer(_:recipe:options:)` | `CVPixelBuffer` | Send BGRA buffers to a client that handles timing separately. |
| `renderVideoFrame(_:recipe:options:)` | `MavRenderedVideoFrame` | Get `pixelBuffer`, `timestamp`, and `duration` together for recording or frame-by-frame export. |

Initialize `MavRenderOptions` with `size`, `colorSpace`, and `mirrored`. The only supported `MavOutputColorSpace` is `.sRGB`. Set `outputID` to select a port, `namedInputs` to bind a second image, or `reuseEnabled` to diagnose resource slot reuse. Mirroring defaults to off and slot reuse to on.

- `MavRenderSize.source` uses the pixel dimensions after orientation and cropping. Orientations that exchange axes swap width and height before cropping.
- `.pixel(width:height:)` resamples to the specified positive integer dimensions. To preserve aspect ratio, calculate the target dimensions or crop first. For a centered square in an upright 4032 × 3024 photo, use `CGRect(x: 0.125, y: 0, width: 0.75, height: 1)`. This gives 3024 × 3024 pixels before scaling to 1080 × 1080.
- `mirrored` flips the final output horizontally, including overlaid layers. To mirror only the viewfinder, use `MavPreviewView.mirrored`.

```swift
import CoreGraphics
import Metal
import PrismFlow

func squareCover(_ frame: MavImageFrame, renderer: MavRenderer) async throws -> MTLTexture {
    let recipe = MavRenderRecipe(
        effects: [.exposure(ev: 0.2)],
        crop: CGRect(x: 0.125, y: 0, width: 0.75, height: 1)
    )
    let options = MavRenderOptions(size: .pixel(width: 1080, height: 1080))
    return try await renderer.renderTexture(frame, recipe: recipe, options: options)
}
```

## Request multiple outputs

A **recipe output ID** selects a step's result. A **delivery ID** is the dictionary key used to retrieve a product from this submission. These IDs can differ. This example requests a 4:3 thumbnail texture and a full-size `CGImage` for PNG export from the same enhanced image. It also requests a linear intermediate texture for a downstream Metal operation.

```swift
import Foundation
import Metal
import PrismFlow

func renderProducts(_ frame: MavImageFrame, renderer: MavRenderer) async throws -> MavFrameResult {
    let recipe = try MavRenderRecipe.build { builder in
        let base = builder.source.llie()
        let final = base.hlc()
        builder.output(base, id: "base")
        builder.output(final, id: "enhanced")
    }
    let requests: [String: MavOutputRequest] = [
        "tile": .init(.texture, outputID: "enhanced", size: .pixel(width: 640, height: 480),
                      processAtSourceSize: true),
        "save": .init(.image, outputID: "enhanced", processAtSourceSize: true),
        "linear": .init(.analysis, outputID: "base")
    ]
    let result = try await renderer.render(frame, recipe: recipe, outputs: requests)
    if case .texture(let tile) = try result.output("tile") {
        print(tile.width, tile.height)
    }
    if case .failure(let error) = result.outputs["save"] {
        print("Image rendering failed", error.localizedDescription)
    }
    return result
}
```

| `MavOutputRequest` field | Behavior |
| --- | --- |
| `format` | `.image` returns a CGImage, `.texture` returns encoded BGRA8, and `.videoFrame` returns a video frame. Depending on the selected port, `.analysis` returns a working-space texture, mask, luminance texture, or buffer. |
| `outputID` | If omitted, follows the [primary output rules](recipes.md#primary-and-named-outputs). Select a port explicitly when a recipe has multiple outputs and no primary result. |
| `size`, `mirrored` | Set the dimensions and final flip independently per output. Defaults to source size and no mirroring. |
| `processAtSourceSize` | By default, `false` runs filters on the target pixel grid. Set `true` to process the cropped source at full resolution before downsampling. This lets preview and export share work at the cost of a larger working canvas. |
| `crop` | Additional normalized crop relative to the recipe's primary canvas. Defaults to the entire area. The crop sets the sampling region before filtering and affects local statistics and which computations can be shared. |

Non-image analysis ports require the original dimensions, the full region, and no mirroring. `.analysis` only delivers results that an operation produces. To obtain a luminance texture, mask, or report, declare, populate, and export the corresponding port in the operation.

`MavFrameResult` includes `frameID`, the primary frame's `timestamp` and `duration`, `outputs`, `plan`, `timings`, and `elapsedSeconds`. Each dictionary entry holds a `Result<MavFrameOutput, Error>`. Calling `try result.output("save")` throws that output's error or reports an unknown key. Handle entries individually to keep successful outputs. Failures in whole-frame compilation or GPU execution propagate from `render` itself.

## Public type index

Follow the topic links for examples or the definition links for source code. Find nested types under the parent type.

| Topic | Public types | Definitions |
| --- | --- | --- |
| [Set up the renderer](#create-and-retain-a-renderer) | `MavRenderer` | [Renderer](../../PrismFlow/API/MavRenderer.swift) |
| [Inputs and color](#input-formats-and-orientation) | `MavImageFrame`, `MavFrameColor`, `MavFrameColor.MavTransfer`, `MavFrameColor.MavAlpha`, `MavFrameColor.MavMatrix`, `MavFrameColor.MavChromaSite` | [Frame](../../PrismFlow/API/MavImageFrame.swift) |
| [Sizes and results](#request-multiple-outputs) | `MavRenderSize`, `MavOutputColorSpace`, `MavRenderOptions`, `MavOutputRequest.Format`, `MavFrameResult`, `MavFrameOutput`, `MavRenderedVideoFrame` | [Options](../../PrismFlow/API/MavRenderOptions.swift) · [Result](../../PrismFlow/API/MavImageFrame.swift) |
| [Recipes and steps](recipes.md#choose-a-recipe-structure) | `MavRenderRecipe`, `MavRecipeBuilder.Image`, `MavFilterStep.MavKind`, `MavRecipeInput`, `MavRecipeOutput`, `MavRecipeValue`, `MavRecipeValueType` | [Recipe](../../PrismFlow/API/MavRenderRecipe.swift) · [Builder](../../PrismFlow/API/MavRecipeBuilder.swift) · [Step](../../PrismFlow/API/MavFilterStep.swift) |
| [Built-in filters](recipes.md#built-in-filter-parameters) | `MavLLIEUniform`, `MavHLCUniform`, `MavBLCUniform`, `MavDCPUniform`, `MavBlendMode`, `MavColorAdjustmentPass.MavParameters` | [Operations](../../PrismFlow/Operations/) |
| [Layers and watermarks](recipes.md#luts-and-watermarks) | `MavLayer`, `MavCompositeUniform` | [Layer](../../PrismFlow/API/MavRenderRecipe.swift) · [Composite](../../PrismFlow/API/MavFilterStep.swift) |
| [Live preview](video.md#standalone-preview) | `MavPreviewPlatformView`, `MavPreviewView`, `MavPreviewViewDelegate`, `MavMetalPreviewDriver` | [Preview](../../PrismFlow/Preview/) |
| [Render sessions](video.md#render-sessions) | `MavRenderSession.State`, `MavSubmissionStatus`, `MavSessionEvent`, `MavBLCHistory` | [Session](../../PrismFlow/API/MavRenderSession.swift) · [History](../../PrismFlow/Operations/MavBLCPass.swift) |
| [Timing and delivery](video.md#frame-matching) | `MavFrameSyncOptions.Missing`, `MavFrameMatch.Reason`, `MavVideoFrameWriter`, `MavSessionDelivery`, `MavDeliveryPolicy` | [Synchronizer](../../PrismFlow/Pipeline/MavFrameSynchronizer.swift) · [Dispatcher](../../PrismFlow/Pipeline/MavOutputDispatcher.swift) |
| [Custom algorithms](extensions.md) | `MavCustomFilter`, `MavCustomOperation`, `MavOperationLayout`, `MavComputePass.Resource`, `Grid`, `Binding` | [Filters](../../PrismFlow/API/MavCustomFilter.swift) · [Operations](../../PrismFlow/API/MavCustomOperation.swift) |
| [Resources and dispatch](extensions.md#describe-resources-and-dispatch) | `MavResourceDescriptor`, `MavTextureDescriptor.Content`, `MavBufferDescriptor`, `MavResourceAccess`, `MavDispatchDescriptor`, `MavHistoryRequirement.Policy` | [Resources](../../PrismFlow/Compiler/MavResourceDescriptor.swift) · [Dispatch](../../PrismFlow/Compiler/MavPassDescriptor.swift) · [History](../../PrismFlow/Compiler/MavOperationDescriptor.swift) |
| [Plans and errors](diagnostics.md) | `MavRenderPlanInfo`, `MavFrameTimings`, `MavError.MavRecipeErrorCode` | [Plan](../../PrismFlow/API/MavRenderOptions.swift) · [Errors](../../PrismFlow/Base/MavError.swift) |
