# Custom algorithms and Flutter integration

[Developer guide](README.md) · [Recipes](recipes.md) · [Video and sessions](video.md) · [Troubleshooting](diagnostics.md)

| Requirement | API |
| --- | --- |
| One input image, one output of the same size, one compute dispatch | `MavCustomFilter` and `renderer.register` |
| Multiple inputs, outputs, or compute stages, temporary images, or history | `MavCustomOperation` and `renderer.registerOperation` |
| Combine existing operations into a reusable look | [Subrecipes](recipes.md#reuse-a-subrecipe) |
| Supply a static texture or 3D LUT | [Resource registration](recipes.md#luts-and-watermarks) |

## Single-pass filters

This example implements a monochrome filter with adjustable strength. The kernel belongs to the **host app target**. If you package it in a separate framework, load the Metal library from that framework’s bundle.

### 1. Add a Metal file to the app

Save this code as `HostMono.metal` and include it in the app target’s Compile Sources build phase. Use linear RGB with premultiplied alpha throughout. Luminance is a linear combination of RGB, so you can compute it directly from the premultiplied values.

```metal
#include <metal_stdlib>
using namespace metal;

kernel void host_mono(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    constant float &amount [[buffer(0)]],
    uint2 p [[thread_position_in_grid]]
) {
    if (p.x >= dst.get_width() || p.y >= dst.get_height()) return;
    float4 c = src.read(p);
    float y = dot(c.rgb, float3(0.2126f, 0.7152f, 0.0722f));
    dst.write(float4(mix(c.rgb, float3(y), amount), c.a), p);
}
```

### 2. Create a compute pipeline and bind parameters

```swift
import Foundation
import Metal
import PrismFlow

final class HostMono: MavCustomFilter {
    struct MavParameters: Codable, Sendable {
        let amount: Float
    }

    static let id = "com.example.photo.mono.v1"
    let pipeline: MTLComputePipelineState

    init(device: MTLDevice) throws {
        let library = try device.makeDefaultLibrary(bundle: .main)
        guard let kernel = library.makeFunction(name: "host_mono") else {
            throw MavError.functionNotFound("host_mono")
        }
        pipeline = try device.makeComputePipelineState(function: kernel)
    }

    func bind(_ parameters: MavParameters, to encoder: MTLComputeCommandEncoder) throws {
        guard (0...1).contains(parameters.amount) else {
            throw MavError.render("Monochrome strength must be between 0 and 1")
        }
        var amount = parameters.amount
        encoder.setBytes(&amount, length: MemoryLayout<Float>.stride, index: 0)
    }
}
```

- `id` identifies the operation in an archive. It must be unique among filters and operations registered at version 1 on this renderer. Build the pipeline in `init(device:)` using the supplied device. The SDK checks which device owns the pipeline.
- `MavParameters` must conform to `Codable` and `Sendable`. Each step decodes its own parameters. Filter instances may be shared, so keep mutable per-frame parameters out of instance properties.
- The SDK binds the input at `texture(0)` and the output at `texture(1)`. Use `bind` synchronously to set parameters and auxiliary resources for this invocation. Start extra textures at `texture(2)`. The SDK dispatches the work, ends the encoder, and submits the command buffer.
- When passing a structure, compare Swift and Metal field layouts, vector alignment, and total byte counts. Incorrect vector, matrix, or padding layouts often show up as unexpected parameter values.

### 3. Register once and reuse the filter

```swift
import PrismFlow

func monoRenderer() throws -> MavRenderer {
    let renderer = try MavRenderer()
    try renderer.register(HostMono.self)
    return renderer
}

func monoRecipe(amount: Float) throws -> MavRenderRecipe {
    let step = try MavFilterStep.custom(HostMono.self, parameters: .init(amount: amount))
    return MavRenderRecipe(effects: [.exposure(ev: 0.1), step])
}

func monoBranch() throws -> MavRenderRecipe {
    try MavRenderRecipe { source in
        let gray = try source.custom(HostMono.self, parameters: .init(amount: 1))
        return source.blend(gray, opacity: 0.6)
    }
}
```

Call `let renderer = try monoRenderer()` once and switch between the two recipes as needed. The archive stores the custom filter ID and parameter data. Register the implementation again on a new renderer. For `filterParametersInvalid`, compare the archived fields with the current `Codable` definition. For `filterBindingFailed`, inspect the error thrown by `bind`.

## Operations with multiple outputs

Add [HighlightMask.swift](../../Examples/Swift/HighlightMask.swift) to your app target. This complete example includes its own Metal kernel. A single dispatch reads a working image and produces a darker image named `output` and an R8 mask named `mask`. The subsequent `composite` step uses the darker image only in highlight regions. Request both the photo and the mask as follows.

```swift
import CoreGraphics
import Metal
import PrismFlow

func renderHighlights(_ frame: MavImageFrame) async throws -> (CGImage, MTLTexture) {
    let renderer = try MavRenderer()
    try renderer.registerOperation(HighlightMask.self)
    let recipe = try HighlightMask.recipe()
    let outputs: [String: MavOutputRequest] = [
        "photo": .init(.image),
        "weights": .init(.analysis, outputID: "mask")
    ]
    let result = try await renderer.render(frame, recipe: recipe, outputs: outputs)
    guard case .image(let photo) = try result.output("photo"),
          case .texture(let weights) = try result.output("weights") else {
        throw MavError.render("Unexpected image or mask output type")
    }
    return (photo, weights)
}
```

This one-shot helper creates a renderer for each call. For batches, register the operation at initialization and reuse the renderer. Requesting only `mask` skips the downstream composite. The operation itself still produces both declared results in one kernel.

### Implement MavCustomOperation

| Member | When the SDK uses it | Implementation |
| --- | --- | --- |
| `Parameters` | Step creation and active operation preparation | Store enough information to reconstruct the parameters in a `Codable`, `Sendable` value type. |
| `id`, `version` | Registration, restoration, and lookup | The pair must match. The version defaults to 1 and must be a positive integer. You can register incompatible versions side by side. |
| `inputs`, `outputs` | Port validation | Map port names to `MavRecipeValueType` values. The upstream type must match, even when two types occupy the same number of bytes. |
| `init(device:)` | Registration on each renderer | Create compute pipelines for the supplied device. Keep objects without a system `Sendable` conformance read-only and safe for concurrent access. |
| `layout(inputs:parameters:)` | Inferring working dimensions and formats | Derive `MavOperationLayout(outputs:temporaries:history:)` from the input descriptors. Specify all outputs, temporary resources, and history requirements. |
| `passes(parameters:)` | Operation preparation | Return `MavComputePass` values in execution order with names unique within this operation. Use `.texture` to derive the dispatch grid from a texture at runtime. |

Keep ports, layout, and dispatch structure stable for the same parameters and inputs. The compiler can reuse cached plans, so avoid changing the resource structure through mutable external state. `MavFilterStep.operation(_:parameters:id:inputs:)` stores the operation version and parameters. Its `id` names a single instance. The implementation’s static `id` identifies its type. The example bindings are equivalent to the code below.

```swift
import PrismFlow

func highlightRecipe(threshold: Float) throws -> MavRenderRecipe {
    let highlight = try MavFilterStep.operation(
        HighlightMask.self, parameters: .init(threshold: threshold),
        id: "meter", inputs: ["input": .source]
    )
    let composite = MavFilterStep.composite().identified("finish", inputs: [
        "background": .source,
        "foreground": .image(stepID: "meter"),
        "mask": .mask(stepID: "meter")
    ])
    return MavRenderRecipe(
        effects: [highlight, composite],
        primaryResult: .image(stepID: "finish"),
        outputs: ["mask": .value(.mask(stepID: "meter"))]
    )
}
```

### Describe resources and dispatch

| Type | Configuration |
| --- | --- |
| `MavResourceDescriptor` | Choose `.texture` or `.buffer`. `estimatedBytes` gives the theoretical size and `valueType` the compatible port type. Internal `.data` and raw video planes cannot directly serve as image ports. |
| `MavTextureDescriptor` | Set positive integer `width` and `height`. Defaults are `.rgba16Float`, `[.shaderRead, .shaderWrite]`, `.private`, and linear premultiplied `.image`. Include every required read, write, and render target use in `usage`. |
| `MavTextureDescriptor.Content` | Choose `.image(transfer:alpha:)`, `.mask`, `.luminance`, `.lumaPlane`, `.chromaPlane`, or `.data`. Use R8Unorm or RGBA16Float for masks, R16Float or R32Float for luminance, and the format required by the algorithm for internal data. |
| `MavBufferDescriptor` | Set a positive byte `length`. `alignment` defaults to 1 and must be a power of two. `alignedLength` rounds the size up to the required alignment. Use the default `.private` for temporary GPU data and usually `.shared` for CPU-readable statistics. |
| `MavComputePass.Resource` | Use `.input("port")`, `.output("port")`, `.temporary("name")`, `.previous("history")`, or `.current("history")`. Declare temporary and history names in the corresponding layout dictionaries. |
| `MavComputePass.Binding` | Match `index` to the Metal signature. Custom bindings support indices 0…30. Set `MavResourceAccess` to `.read`, `.write`, or `.readWrite` on one binding. `offset` is in bytes and must be zero for textures. |
| `MavComputePass.Grid` | Use `.texture(.output("output"))` to take the destination dimensions or `.explicit` to supply a `MavDispatchDescriptor`. |
| `MavDispatchDescriptor` | Use `.image2D(width:height:)` for per-pixel work, `.threadgroups1D(groups:threadsPerGroup:)` for complete one-dimensional threadgroups, or `.singleThread` for one thread. During reductions, trailing threads must still participate in group synchronization. |
| `MavComputePass(name:pipeline:grid:bindings:constants:)` | `constants` maps buffer indices to blocks of `Data`, each 1…4096 bytes. Keep these indices separate from other buffers in the pass. Textures and buffers have independent index spaces. |

Write temporary resources before reading them. Never force an in-place overwrite by supplying separate read and write bindings for the same resource. Initialize counters in an earlier compute pass before accumulating statistics. Pooled buffers can contain old data. See [BLC](../../PrismFlow/Operations/MavBLCPass.swift) and [DCP](../../PrismFlow/Operations/MavDCPPass.swift) for multistage examples. Custom operations declare compute dispatches and the SDK manages the encoders.

### History and analysis results

`MavHistoryRequirement(descriptor:policy:maximumInterval:)` describes the previous and current generations of a state shared across frames. `.latestCompleted` uses the latest completed state when encoding starts. `.previousFrame` waits for the preceding frame. Set `maximumInterval` to a positive number of seconds or `nil` for no additional interval limit. Read only from `.previous` and write to `.current`. The kernel must handle zero-initialized history on the first frame. Use separate sessions for different video sources and call `resetStream()` before seeking.

Both `.buffer` and `.analysis` ports can use buffer descriptors. This example assumes a custom statistics operation exports `"stats"` as a shared buffer with a `Float` at offset zero. Substitute your own port and data layout. The earlier mask example produces a texture, so this buffer reader cannot consume it.

```swift
import Metal
import PrismFlow

func observeStatistics(_ session: MavRenderSession) throws {
    try session.bindAnalysis("meter", outputID: "stats") { item in
        guard case .buffer(let data) = item.value,
              data.storageMode == .shared,
              data.length >= MemoryLayout<Float>.size else {
            throw MavError.render("Expected a CPU-readable Float statistic")
        }
        let value = data.contents().load(as: Float.self)
        print(item.frameID, value, item.outputToSource)
    }
}
```

`bindAnalysis` uses the latest result. To receive statistics for every accepted frame, use `bindOutput` with `.init(.analysis, outputID: "stats")` and `.ordered(capacity:)`. The CPU cannot read private textures or buffers directly. Provide an output with CPU-readable storage.

## Flutter integration

The repository includes [recipe.dart](../../Examples/Flutter/recipe.dart) and the Swift SDK. This example implements an **image channel in a Flutter iOS host**. Embed PrismFlow in Runner, set the deployment target to 27.0, and copy the Dart file to `lib/recipe.dart`. Add `PhotoExport` from the [developer guide](README.md#export-a-photo-to-png) and the native bridge below to Runner. For video, use a registered texture to avoid sending individual images over a platform channel.

### Dart

```dart
import 'package:flutter/services.dart';
import 'recipe.dart';

class PhotoChannel {
  static const _channel = MethodChannel('example.prismflow/photo');

  static Future<Uint8List> render(Uint8List encodedPhoto) async {
    final version = await _channel.invokeMethod<int>('schemaVersion');
    if (version != 2) {
      throw UnsupportedError('Recipe schema $version');
    }
    final result = await _channel.invokeMethod<Uint8List>('renderPNG', {
      'photo': encodedPhoto,
      'recipe': MavArchive.branch(),
    });
    if (result == null) throw StateError('Empty PNG');
    return result;
  }
}
```

Pass JPEG or PNG bytes from the picker to `await PhotoChannel.render(bytes)` and display the returned data with `Image.memory`. Inspect `code` and `message` on `PlatformException`. If the channel is missing, check its name and the current Flutter engine. Each call transfers a complete image. For large photos, budget for concurrent copies in Dart, native decoding, and PNG encoding.

### Swift

```swift
#if os(iOS) && canImport(Flutter)
import Foundation
import Flutter
import ImageIO
import CoreGraphics
import PrismFlow

@MainActor
final class PhotoBridge {
    private let channel: FlutterMethodChannel
    private let renderer: MavRenderer

    init(messenger: FlutterBinaryMessenger) throws {
        renderer = try MavRenderer()
        channel = FlutterMethodChannel(name: "example.prismflow/photo", binaryMessenger: messenger)
        channel.setMethodCallHandler { [weak self] call, reply in
            guard let self else {
                reply(FlutterError(code: "closed", message: "The channel is closed", details: nil))
                return
            }
            if call.method == "schemaVersion" {
                reply(MavRenderRecipe.currentSchemaVersion)
                return
            }
            guard call.method == "renderPNG" else {
                reply(FlutterMethodNotImplemented)
                return
            }
            guard let args = call.arguments as? [String: Any],
                  let bytes = args["photo"] as? FlutterStandardTypedData,
                  let json = args["recipe"] as? String else {
                reply(FlutterError(code: "arguments", message: "Missing photo or recipe", details: nil))
                return
            }
            let renderer = self.renderer
            let payload = bytes.data
            Task { @MainActor in
                do {
                    let png = try await PhotoBridge.process(payload, json: json, renderer: renderer)
                    reply(FlutterStandardTypedData(bytes: png))
                } catch {
                    reply(FlutterError(code: "render", message: error.localizedDescription, details: nil))
                }
            }
        }
    }

    @concurrent
    private static func process(_ data: Data, json: String, renderer: MavRenderer) async throws -> Data {
        let recipe = try JSONDecoder().decode(MavRenderRecipe.self, from: Data(json.utf8))
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw MavError.render("Could not decode the image")
        }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let raw = (props?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1
        let input = MavImageFrame(cgImage: image, orientation: .init(rawValue: raw) ?? .up)
        let result = try await renderer.renderImage(input, recipe: recipe)
        return try PhotoExport.png(result)
    }

    func close() {
        channel.setMethodCallHandler(nil)
    }
}
#endif
```

Where the active `FlutterViewController` is available, create `let bridge = try PhotoBridge(messenger: controller.binaryMessenger)`. Retain the bridge strongly on the engine owner or screen. Call `close()` and wait for pending requests before tearing down the engine. Register a separate channel per engine. This example receives calls on the platform thread and explicitly marks the worker `@concurrent`. With default MainActor isolation, ensure `PhotoExport.png` can be called from a background task.

### Recipe archives and video

- `MavArchive.linear(0.25)` creates a legacy exposure recipe. `MavArchive.branch()` creates a version 2 recipe with explicit dependencies. `MavArchive.read` extracts document fields. Native code still needs to validate references and resources.
- `branch(addMaskOperation: true)` also sends custom operation parameters. First add `HighlightMask.swift` to Runner and call `try renderer.registerOperation(HighlightMask.self)` after initializing the renderer in `PhotoBridge`. Encode custom parameters as JSON, then UTF-8, then Base64. Keep types and versions consistent across platforms. Exclude memory addresses, pixels, textures, and callbacks from recipes.
- A video plugin can create a native session and use `bindOutput` to receive video frames. Under a lock, replace the strong reference to the latest pixel buffer. Then call `textureFrameAvailable` on the platform thread. In `FlutterTexture.copyPixelBuffer()`, return an independently retained reference to the engine. Dart keeps only the texture ID and displays it with `Texture(textureId: id)`.
- On shutdown, remove the session output and wait for it to drain. Then unregister the texture and release native caches and channels. Use a separate writer for recording so the Flutter refresh rate does not control recording speed. The repository provides integration examples only. A complete installable Flutter video plugin is outside its scope.
