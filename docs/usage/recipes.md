# Recipes, filter parameters, and resources

[Developer guide](README.md) · [Video and sessions](video.md) · [Extensions](extensions.md) · [Troubleshooting](diagnostics.md)

A recipe is an editable, serializable value that records operations, parameters, and references. On submission, the compiler traces dependencies backward from the selected results to find the inputs needed for this frame, then schedules GPU work in dependency order. Store recipe values on an undo stack and reuse them for preview and export. The runtime holds the actual images, textures, GPU pipelines, callbacks, and history.

## Choose a recipe structure

### Ordered filter chain

```swift
import PrismFlow

func nightRecipe() -> MavRenderRecipe {
    MavRenderRecipe(effects: [
        .llie(.init(gamma: 0.75, intensity: 0.55, maxGain: 2.5)),
        .hlc(.init(intensity: 0.5, threshold: 0.72)),
        .exposure(ev: 0.15)
    ])
}
```

Without explicit inputs, the first step reads the primary canvas and each subsequent step reads the previous result. Append, replace, or reorder `effects` with array operations such as `swapAt`. Each occurrence of a filter keeps its own parameters. Even an empty chain applies orientation, cropping, layers, and output formatting. Use the values above as starting points and inspect one step at a time.

### Share an enhancement across two branches

```swift
import PrismFlow

func splitRecipe() throws -> MavRenderRecipe {
    try MavRenderRecipe { source in
        let enhanced = source.llie().blc()
        let clear = enhanced.hlc()
        let soft = enhanced.gaussianBlur(radius: 10)
        return clear.blend(soft, mode: .normal, opacity: 0.3)
    }
}
```

Both branches reference the same `MavRecipeBuilder.Image` through `enhanced`, so they can share LLIE and BLC when their sampling specifications match. Calling `source.llie().blc()` twice creates separate instances with independent identities and histories. Each image reference belongs to the builder that created it. Keep it within that builder's closure.

```mermaid
flowchart LR
    S["Upright primary canvas"] --> L["LLIE"] --> B["BLC"]
    B --> H["HLC"]
    B --> G["Gaussian blur"]
    H -->|Background| M["Normal blend"]
    G -->|Foreground| M
    M --> O["Primary result and layers"]
```

### Primary and named outputs

```swift
import CoreGraphics
import PrismFlow

func pictureInPicture() throws -> MavRenderRecipe {
    try MavRenderRecipe.build { builder in
        let rear = builder.source.llie()
        let front = builder.input("front").exposure(ev: 0.2)
        let pip = rear.composite(
            front,
            rect: CGRect(x: 0.64, y: 0.05, width: 0.31, height: 0.31),
            opacity: 1
        )
        builder.primary(pip)
        builder.output(rear, id: "photo")
        builder.output(pip, id: "clean")
        builder.outputFinal(id: "movie")
    }
}

func renderRearAndMovie(rear: MavImageFrame, front: MavImageFrame,
                        renderer: MavRenderer) async throws -> MavFrameResult {
    let recipe = try pictureInPicture()
    return try await renderer.render(
        rear,
        namedInputs: ["front": front],
        recipe: recipe,
        outputs: [
            "writer": .init(.videoFrame, outputID: "movie"),
            "album": .init(.image, outputID: "photo")
        ]
    )
}

func rearOnly(_ rear: MavImageFrame, renderer: MavRenderer) async throws -> CGImage {
    var options = MavRenderOptions()
    options.outputID = "photo"
    return try await renderer.renderImage(rear, recipe: pictureInPicture(), options: options)
}
```

`rearOnly` requests only the rear camera result and omits the front frame. The rear camera uses `builder.source`. With `builder.input("back")` instead, offscreen rendering also requires `namedInputs["back"]`. A session can supply that named primary frame by setting `primaryInput` to `"back"`.

| API | Behavior |
| --- | --- |
| `MavRenderRecipe(effects:crop:layers:)` | Creates a simple chain. Add `primaryResult:outputs:` to specify dependencies and outputs manually. |
| `MavRenderRecipe(crop:layers:_:)` | Uses the image returned by the closure as `primaryResult`. |
| `MavRenderRecipe.build(crop:layers:_:)` | Passes a builder to the closure so you can register multiple outputs. Alternatively, create `MavRecipeBuilder(crop:layers:)` and call `try builder.build()`. |
| `builder.source`, `input(_:)` | Reference the primary canvas or a named input. `recipe.crop` applies to the primary canvas. The foreground uses its own orientation and sampling specifications. |
| `apply(_:to:)`, `image.applying(_:)` | Apply a single-input step without an explicit binding, preserving its ID and enabled state. |
| `primary(_:)` | Sets the result before `layers`. By default the final canvas uses the last step, or the primary canvas for an empty chain. |
| `output(_:id:)` | Names an image reference directly, equivalent to `MavRecipeOutput.value`. Final layers are omitted. |
| `outputFinal(id:)` | Names `MavRecipeOutput.final`, including the primary result and layers. With no layers in this example, `clean` and `movie` are identical. |

`try recipe.selectedOutput(id:)` applies these rules in order.

1. An explicit ID must match an entry in `outputs` exactly. A missing key throws `outputNotFound`.
2. Without an ID, select `.final` if there is an explicit primary result or there are no named outputs.
3. Without an ID or a primary result, select the sole named output if there is exactly one.
4. Otherwise, multiple candidates remain and the call throws `ambiguousOutput`. `hasMultiOutputs` checks only whether there is more than one named output. A primary result can still resolve the ambiguity.

## Edit a recipe and wire dependencies explicitly

Use explicit dependencies when an editor needs stable IDs or parameter keyframes, or when a custom operation produces non-image outputs.

```swift
import PrismFlow

func editableRecipe() throws -> MavRenderRecipe {
    let gain = MavFilterStep.exposure(ev: 0.3).identified("gain")
    let soft = MavFilterStep.gaussianBlur(radius: 8)
        .identified("soft")
        .input(.image(stepID: "gain"))
    let blend = MavFilterStep.blend(opacity: 0.25).identified("mix", inputs: [
        "background": .image(stepID: "gain"),
        "foreground": .image(stepID: "soft")
    ])
    var recipe = MavRenderRecipe(
        effects: [gain, soft, blend],
        primaryResult: .image(stepID: "mix"),
        outputs: ["before": .value(.source), "after": .final]
    )
    try recipe.validateReferences()
    try recipe.setEnabled(false, for: "soft")
    try recipe.setInput(.source, for: "mix", port: "foreground")
    try recipe.removeEffect(id: "soft")
    if let index = recipe.index(of: "gain") {
        recipe.effects[index].kind = .exposure(0.45)
    }
    try recipe.validateReferences()
    return recipe
}
```

Reconnect `mix.foreground` from `soft` to the primary canvas before deleting `soft`. Disabling a step leaves references intact, so removing a step that is still referenced fails. To preserve the blur branch, call only `setEnabled`.

- `MavFilterStep(kind:isEnabled:)` creates an anonymous step. Use `init(id:kind:inputs:version:isEnabled:)` to specify an instance name, `MavFilterStep.MavKind`, ports, and operation version. Use `isEnabled` in new code. The older `isEnable` property and initializer argument remain available. `.exposure(ev:)` constructs a step. To change its `kind`, assign `.exposure(0.45)` directly.
- `identified(_:inputs:)`, `input(_:for:)`, and `enabled(_:)` return new steps. Keep their return values. `input(for:)` looks up an explicit binding and can return `nil` for an implicit previous-step input. `enabledEffectCount` counts enabled top-level steps. A step may involve several dispatches.
- `effect(id:)` returns the step value, `index(of:)` finds the index for writing it back, and `output(id:)` looks up a named result. The default port for `setInput(_:for:port:)` is `input`. The three editing methods above validate the candidate recipe and keep the original on failure. Call `validateReferences()` after modifying `effects` or `outputs` directly.
- Step IDs, input names, port names, and output names must be nonempty with no leading or trailing whitespace. The builder generates IDs such as `step_1`. Assign explicit IDs for long-lived UI references outside an archive. Some construction errors surface only at `build()`.

| `MavRecipeInput` source | Meaning and constraints |
| --- | --- |
| `.source`, `.previous` | Primary canvas or previous step. Only step inputs can use `.previous`. Recipe outputs cannot reference it directly. |
| `.input("front")`, `.resource("logo")` | Named image for this frame or a static texture registered on the renderer. The ID of a `.lut` step resolves its LUT. |
| `.image(stepID:port:)`, `.mask(stepID:port:)`, `.luminance(stepID:port:)` | Reference an upstream result of the same type. The default port is `output` for images and luminance, and `mask` for masks. |
| `.result(MavRecipeValue(stepID:port:type:))` | Specify a step, output port, and `MavRecipeValueType`. Choose `.image`, `.mask`, `.luminance`, `.buffer`, or `.analysis` to match the producer’s declaration. |

A disabled single-input step passes its input through. Disabled `composite` and `blend` steps pass through `background`. For a multi-input custom step without a suitable `input`, reconnect downstream consumers first. Unselected branches can omit runtime resources, but the archive structure, IDs, references, and dependency graph must still be valid and free of duplicates and cycles.

### Reuse a subrecipe

```swift
import PrismFlow

func twoLooks() throws -> MavRenderRecipe {
    let look = MavRenderRecipe(effects: [
        .exposure(ev: 0.2).identified("ev"),
        .hlc().identified("high")
    ])
    return try MavRenderRecipe { source in
        let mild = source.applying(look, definitionID: "portrait", instanceID: "mild",
                                   parameters: ["ev": .exposure(0.1)])
        let strong = source.applying(look, definitionID: "portrait", instanceID: "strong",
                                     parameters: ["ev": .exposure(0.6)])
        return mild.blend(strong, opacity: 0.3)
    }
}
```

`definitionID` names a reusable definition. `instanceID` distinguishes calls, each with its own parameters. List only additional named inputs in `inputs`. The caller's image automatically supplies the primary input.

Use `parameters` to override a subrecipe step by its internal ID. The replacement must have the same `MavKind` and, for a custom operation, the same custom ID. `output` selects the returned image and defaults to the primary output rules. For a manually constructed `.subrecipe(definitionID:body:output:)`, use `input` and `named.<name>` bindings. Recursion is unsupported. The enclosing recipe can use the returned image but cannot reference internal step IDs.

## Built-in filter parameters

The working image is linear sRGB with premultiplied alpha in RGBA16Float. The defaults below come from the initializers. Supply finite floating-point values.

`.exposure(ev:)` multiplies RGB by `2^EV` in the working space and preserves alpha. Both EV and the computed gain must be finite. Zero EV bypasses the step. An increase of one stop doubles linear luminance. Each operation changes the image measured by subsequent steps.

### Low-light image enhancement (LLIE)

`.llie()` uses `MavLLIEUniform`. If shadows look noisy, limit gain before adjusting gamma.

| Parameter | Default | Range and purpose |
| --- | ---: | --- |
| `gamma` | 0.65 | 0.1…1. Lower values lift shadows more. |
| `intensity` | 0.8 | 0…1. Overall blend strength. |
| `maxGain` | 4 | ≥ 1. Caps local amplification. |
| `highlightStart` | 0.10 | 0…0.999. Threshold where highlight protection begins. |
| `highlightEnd` | 0.65 | At least `highlightStart + 0.001` and at most 1. Threshold for full protection. |

The step is bypassed when `intensity == 0`, `gamma == 1`, or `maxGain == 1`.

### Highlight compensation (HLC)

`.hlc()` uses `MavHLCUniform` to suppress localized highlights such as headlights at night. If large white areas darken, check bright-area coverage and the local contrast threshold.

| Parameter | Default | Range and purpose |
| --- | ---: | --- |
| `intensity` | 0.8 | 0…1. Overall strength. |
| `threshold` | 0.65 | 0…1. Start of highlight compression. |
| `compression` | 1 | ≥ 0. Amount of compression. |
| `localContrast` | 0.20 | 0…1. Local luminance difference threshold. |
| `radius` | 32 | Positive radius in pixels for a 1080-pixel short edge. The outer radius is `max(1, radius × shortEdge / 1080)`. |
| `coverageStart`, `coverageEnd` | 0.20, 0.70 | `0 ≤ start < end ≤ 1`. Controls the transition to protection for large bright regions. |

The step is bypassed when `intensity == 0`, `threshold == 1`, or `compression == 0`. For tiled processing, include a sampling margin and adjust the radius for the shorter tile edge. See [tiledHLC](../../Examples/Swift/RecipeWorkflow.swift).

### Backlight compensation (BLC)

`.blc()` uses `MavBLCUniform`. Position the metering ellipse over the subject on the upright, cropped canvas. Normalize the center and radii along each axis using the canvas width and height.

| Parameter | Default | Range and purpose |
| --- | ---: | --- |
| `center` | (0.5, 0.5) | 0…1 on each axis. Subject center. |
| `radius` | (0.25, 0.35) | Greater than 0 and at most 1 on each axis. Ellipse radii. |
| `feather` | 0.35 | 0.01…1. Fraction of the edge to feather. |
| `targetLuminance` | 0.18 | 0.01…0.45. Target linear luminance. |
| `maxExposureEV` | 1.5 | 0…2. Maximum compensation in stops. |
| `intensity` | 0.8 | 0…1. Overall strength. |
| `attackTime`, `releaseTime` | 0.15, 0.30 | Positive times in seconds controlling how quickly compensation rises and falls. |

The step is bypassed when `intensity == 0` or `maxExposureEV == 0`. BLC meters the full working canvas, reduces the measurements, estimates illumination, and applies gain. Supply face locations from the host if needed. BLC has no built-in face detection. For stable exposure in video, configure [frame history](video.md#frame-history).

### Dark channel prior dehazing (DCP)

`.dcp()` uses `MavDCPUniform`. If skies or distant scenery look overprocessed, try `.dcp(.gentle)`. It sets the two radii to 6 and 16, `omega` to 0.72, and `tMin` to 0.5.

| Parameter | Default | Range and purpose |
| --- | ---: | --- |
| `darkRadius` | 7 | `UInt32`, 0…63. Dark channel radius. The default window is 15 × 15. |
| `guideRadius` | 20 | `UInt32`, 0…128. Guided filter radius. The default window is 41 × 41. |
| `omega` | 0.95 | 0…1. Higher values reduce estimated transmission. |
| `tMin` | 0.15 | 0.01…1. Caps the recovery gain at `1 / tMin`. |
| `epsilon` | 0.001 | ≥ 1e-7. Guided filter regularization. Higher values smooth more. |
| `strength` | 1 | 0…1. Blend weight for the recovered image. |

The step is bypassed when `strength == 0`, `omega == 0`, or `tMin == 1`. Radii are measured in working canvas pixels. DCP and BLC both use global statistics. Processing tiles independently can introduce visible seams.

### Blur, blend, and composite

- `.gaussianBlur(radius:)` accepts an integer radius of 0…128 pixels. Zero bypasses the filter. Other values use a horizontal and a vertical dispatch, repeating the nearest edge pixel at the boundary. Halving the working width doubles the relative area spanned horizontally by the same radius.
- `background.blend(foreground, mode: .normal, opacity: 0.3)` requires equal-sized working images. `.normal` is the only `MavBlendMode`. It scales premultiplied foreground color and alpha by opacity, then composites the foreground over the background. For translucent pixels this differs from averaging RGB by opacity alone.
- `background.composite(foreground, rect:opacity:maskID:)` can scale a different-sized foreground into a region of the background. `MavCompositeUniform` defaults to full coverage and full opacity. The canvas origin is at the top left. Give `rect` positive dimensions. Only the intersection with the canvas is visible. The mask samples the red channel in foreground coordinates, where 0 hides and 1 reveals.
- Both operations accept `opacity` from 0 to 1, defaulting to 1. Zero passes the background through. Manually defined steps require `background` and `foreground` bindings. `composite` also accepts `mask`. Only `blend` requires identical dimensions.

## Color controls

`MavColorAdjustmentPass` is a `MavCustomFilter` included with the SDK. Register it once per renderer, then serialize `MavColorAdjustmentPass.MavParameters` into a step. If you used `makePhotoRenderer` from the developer guide, reuse that renderer.

```swift
import PrismFlow

func adjustedRecipe() throws -> MavRenderRecipe {
    let p = MavColorAdjustmentPass.MavParameters(
        saturation: 1.05, contrast: 1.08, warmth: 0.1,
        exposureEV: 0.2, shadows: 0.12, highlights: -0.1, intensity: 0.8
    )
    let step = try MavFilterStep.custom(MavColorAdjustmentPass.self, parameters: p)
    return MavRenderRecipe(effects: [step.identified("grade")])
}
```

| Field | Default | Range | Control |
| --- | ---: | --- | --- |
| `saturation` | 1 | 0…2 | Saturation |
| `contrast` | 1 | 0…2 | Contrast |
| `brightness` | 0 | −1…1 | Brightness offset |
| `warmth` | 0 | −1…1 | Color temperature |
| `exposureEV` | 0 | −4…4 | Exposure in stops. This range applies to this adjustment pass. |
| `shadows` | 0 | −1…1 | Shadows |
| `highlights` | 0 | −1…1 | Highlights |
| `blacks` | 0 | −1…1 | Black point |
| `whites` | 0 | −1…1 | White point |
| `gamma` | 1 | 0.5…2 | Midtone curve |
| `vibrance` | 0 | −1…1 | Vibrance |
| `tint` | 0 | −1…1 | Green to magenta |
| `hueDegrees` | 0 | −180…180 | Hue rotation in degrees |
| `intensity` | 1 | 0…1 | Blend strength for the entire adjustment |

When a slider changes, construct new parameters and a new step, then write it back under the original ID with the same `inputs`. For continuous rendering, call `try session.update(recipe: next)`. Already accepted frames retain the previous parameters. Validation of color ranges occurs in `bind(_:to:)`, so `filterBindingFailed` can still occur after successful plan preparation.

## LUTs and watermarks

```swift
import Foundation
import Metal
import CoreGraphics
import PrismFlow

func brandedRecipe(renderer: MavRenderer, cubeURL: URL,
                   logo: MTLTexture, mask: MTLTexture) throws -> MavRenderRecipe {
    let cube = try String(contentsOf: cubeURL, encoding: .utf8)
    try renderer.setLUT(id: "film", cube: cube)
    try renderer.setOuterTexture(id: "logo", texture: logo)
    try renderer.setOuterTexture(id: "matte", texture: mask)
    let watermark = MavLayer(textureID: "logo", maskID: "matte",
                             rect: CGRect(x: 0.74, y: 0.85, width: 0.22, height: 0.1),
                             opacity: 0.8)
    return MavRenderRecipe(effects: [.lut(id: "film", intensity: 0.7)], layers: [watermark])
}
```

1. Pass the file contents to `setLUT(id:cube:)`. `LUT_3D_SIZE` must be 2…256. Supply one RGB row per cube entry, or N³ rows for edge length N. The parser accepts `TITLE`, `DOMAIN_MIN`, and `DOMAIN_MAX`. The input domain defaults to 0…1 per channel. Each minimum must be below the corresponding maximum.
2. For an existing cubic 3D texture, call `setLUT(id:texture:domainMin:domainMax:)`. The minimum edge length is 2. Supported formats are `rgba8Unorm`, `bgra8Unorm`, `rgba16Unorm`, and `rgba16Float`. `rgba32Float` requires device support for 32-bit float filtering. Choose a LUT designed for sRGB-encoded inputs. The kernel encodes linear colors to sRGB for lookup, then blends in linear space at a strength of 0…1.
3. `setOuterTexture(id:texture:)` accepts shader-readable textures on the same device. A layer requires a linear, premultiplied RGBA16Float 2D texture. A mask uses the red channel of R8Unorm or RGBA16Float. For an sRGB PNG logo, use `PhotoExport.load` from the developer guide, then request `.analysis` with an empty recipe to get a linear texture. The BGRA8 returned by `renderTexture` cannot be used directly as a layer.
4. `MavLayer` instances composite in `layers` array order. `maskID` is optional. Calculate normalized dimensions for the watermark if its aspect ratio differs from the canvas. To export both versions, use `.value` for the image without the watermark and `.final` for the watermarked image.
5. Register a new object under the same ID to replace a resource and keep the old object read-only. When finished, call `removeLUT(id:)` or `removeOuterTexture(id:)`. Subsequent requests that still need the removed resource will fail.

```swift
import Metal
import PrismFlow

func makeLinearLogo(_ logoFrame: MavImageFrame, renderer: MavRenderer) async throws -> MTLTexture {
    let frame = try await renderer.render(logoFrame, recipe: .init(), outputs: ["logo": .init(.analysis)])
    guard case .texture(let texture) = try frame.output("logo") else {
        throw MavError.render("Missing layer texture")
    }
    return texture
}
```

## Archives and versions

```swift
import Foundation
import PrismFlow

func archiveRecipe(_ recipe: MavRenderRecipe, to url: URL) throws {
    try recipe.validateReferences()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(recipe).write(to: url, options: .atomic)
}

func openRecipe(_ url: URL) throws -> MavRenderRecipe {
    let data = try Data(contentsOf: url)
    return try JSONDecoder().decode(MavRenderRecipe.self, from: data)
}
```

Legacy linear archives have no version field and retain `effects`, `crop`, and `layers`. The encoder writes the enabled flag as `isEnable`. The decoder also accepts `isEnabled`. Explicit dependencies, newer operations, or outputs use `schemaVersion` and `payload`. The current `MavRenderRecipe.currentSchemaVersion` is 2. The payload contains `effects`, `crop`, `layers`, `outputs`, and optionally `primaryResult`. Step `version` is independent of the archive version. Built-in operations use 1. Register each custom operation with its corresponding positive integer version.

Alongside the recipe, save source locations, mappings from static resource IDs to files, and custom implementation versions in your project data. To restore edits, load and register the resources, decode the recipe, run `prepare` with real inputs, and render. For an unknown schema, preserve the original data and error to avoid losing information in a partial legacy archive. See [Flutter integration](extensions.md#flutter-integration) to produce matching JSON across platforms.
