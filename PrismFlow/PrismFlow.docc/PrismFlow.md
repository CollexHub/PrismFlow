# ``PrismFlow``

Use one rendering recipe for photos, decoded video frames, and live camera feeds.

## Overview

Each ``MavRenderer`` owns the pipelines, operation registry, and resource pools for one Metal device. Register LUTs, external textures, and custom filter types on every renderer that uses them. Keep submitted frames read-only until the GPU finishes.

```swift
let renderer = try MavRenderer()
let recipe = try MavRenderRecipe { source in
    let base = source.llie().blc()
    return base.hlc().blend(base.gaussianBlur(radius: 10), opacity: 0.3)
}
let image = try await renderer.renderImage(frame, recipe: recipe)
```

Call `prepare` to inspect the execution plan, active inputs, dispatches, readbacks, and estimated memory use without submitting GPU work. For multiple results, the dictionary key names a delivery and `outputID` selects a recipe output. Choose an output explicitly when a recipe has multiple outputs and no primary result. Each delivery returns its own data or error.

For continuous input, call `makeSession`, bind outputs, then call `prepare()`, `start()`, and `submit(_:to:frameID:)` in order. A snapshot waits for the next accepted primary frame. Call `resetStream()` when seeking or switching sources. Use `finishOutput(_:)` to stop recording or `finish()` to drain all outputs. Consumers control when to release delivered pixel buffers and textures.

## Topics

### Building and saving recipes

- ``MavRenderRecipe``
- ``MavFilterStep``
- ``MavRecipeBuilder``
- ``MavRecipeValue``
- ``MavRecipeInput``
- ``MavRecipeOutput``

### Offscreen rendering and diagnostics

- ``MavRenderer``
- ``MavImageFrame``
- ``MavRenderOptions``
- ``MavOutputRequest``
- ``MavRenderPlanInfo``
- ``MavFrameResult``
- ``MavFrameTimings``
- ``MavError``

### Continuous rendering

- ``MavRenderSession``
- ``MavFrameSyncOptions``
- ``MavSessionEvent``
- ``MavSubmissionStatus``
- ``MavSessionDelivery``
- ``MavDeliveryPolicy``
- ``MavVideoFrameWriter``
- ``MavPreviewView``
- ``MavBLCHistory``

### Custom operations

- ``MavCustomFilter``
- ``MavCustomOperation``
- ``MavOperationLayout``
- ``MavComputePass``
- ``MavResourceDescriptor``
- ``MavHistoryRequirement``
