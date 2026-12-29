# PrismFlow integration and release checks

The recipe executor is available for integration review. Keep the legacy path available while validating output equivalence and sustained performance on the target devices. The milestones below refer to the [implementation schedule](render-recipe-implementation-schedule.md).

## Implementation and remaining checks

| Milestone | In the source tree | Remaining validation |
| --- | --- | --- |
| D27–D35 | Resource lifetimes, physical slots, transient buffers and textures, pass bindings, compute, render, blit, budgets and cancellation | Pixel checks, allocation failures and GPU fault handling |
| D36–D50 | Color conversion, geometry, exposure, LLIE, HLC, LUTs, compositing, custom filters, multi-port compute, two generations of history, four-stage BLC and DCP | Reference images, statistics, frame ordering and parameter sweeps |
| D51–D60 | Plan caching by input and target properties, submission snapshots, four offscreen APIs, selected outputs, existing preview, separable blur and normal blending | CPU references, preview compatibility, memory and throughput on hardware |
| D61–D75 | Session lifecycle, primary clock, tolerance, timeout, per-consumer queues, capture, video pools, presentation and events | Mixed 30/24 fps playback, dual cameras, background transitions, source changes, slow clients and endurance |
| D76–D78 | Legacy loop and explicit comparison switch | Compare both paths before removing the legacy loop or `lastEffects` |
| D79–D82 | [Swift exporter](../Examples/Swift/Export.swift), [dual-camera workflow](../Examples/Swift/RecipeWorkflow.swift), [custom mask](../Examples/Swift/HighlightMask.swift), [Dart archive](../Examples/Flutter/recipe.dart), [migration guide](render-recipe-migration.md), DocC and packaging | Validate representative PNGs, live preview and host archive round trips |
| D83–D85 | Frame timing and capacity counters, distribution build and packaging checks | Eight scenarios at three resolutions or frame rates, ten minutes per run, including thermal behavior |

Reserve D86–D90 for retesting. The app supplies camera capture, compression, network transport and any Flutter plugin around the included recipe example.

## Reproduce the distribution build

The checked configuration used Apple silicon, macOS 27.0.1, Xcode 27.1 (27A9275) and Swift 5 language mode. The minimum deployment target is 27.0 on each platform. Pick a new output directory if the previous bundle still exists.

```sh
./scripts/build-xcframework.sh build
plutil -p build/PrismFlow.xcframework/Info.plist
find build/PrismFlow.xcframework -name default.metallib -exec shasum -a 256 {} +
```

The [build script](../scripts/build-xcframework.sh) archives Release frameworks with `BUILD_LIBRARY_FOR_DISTRIBUTION=YES` and `CODE_SIGNING_ALLOWED=NO`. These measurements describe a local build of the PF-prefixed sources at `64d5549`. Rebuild from source for your own distribution. No signed release or candidate ZIP ships in this repository.

| Slice | Architectures | Bytes in `default.metallib` | Public Swift interfaces |
| --- | --- | ---: | ---: |
| iOS | arm64 | 159,744 | 1 |
| iOS Simulator | arm64, x86_64 | 160,464 | 2 |
| macOS | arm64 | 159,984 | 1 |
| visionOS | arm64 | 159,824 | 1 |
| visionOS Simulator | arm64, x86_64 | 160,480 | 2 |

All five libraries contain the 26 entry-point names from the [shader sources](../PrismFlow/Shaders/). The [custom highlight mask](../Examples/Swift/HighlightMask.swift) compiles its own shader at runtime. Inspect an independent host with `otool -L` to verify framework linkage. Follow the [host export example](render-recipe-migration.md#host-export-and-flutter) for the macOS command.

The [podspec](../PrismFlow.podspec) includes 53 Swift files and 13 Metal sources. To validate the spec and the Dart archive generator independently, run

```sh
ruby -c PrismFlow.podspec
pod ipc spec PrismFlow.podspec
dart analyze Examples/Flutter/recipe.dart
```

These checks cover the spec and Dart source. Test installation and shader loading in an actual CocoaPods host before distribution.

## Reference plan estimates

The following CPU planning examples use a 1920 × 1080 BGRA8 input and a CGImage output. The working-byte estimate includes readback and excludes inputs, history, driver overhead and results retained by the host. Compare the plan snapshots with and without reuse using the [diagnostics guide](usage/diagnostics.md).

| Recipe | Bytes before reuse | Bytes after reuse | Compute dispatches | Blits |
| --- | ---: | ---: | ---: | --- |
| Exposure | 49,766,400 | 49,766,400 | 3 | 1 readback |
| LLIE → BLC → HLC with a blur branch → blend → LUT | 150,093,024 | 67,149,024 | 12 | 1 readback |
| Same branches, `upMirrored` input | 166,681,824 | 67,149,024 | 13 | 1 readback |
| Rear photo only from a dual-camera recipe | 66,355,200 | 49,766,400 | 4 | 1 readback |
| DCP | 190,779,424 | 132,718,624 | 13 | 1 clear, 1 readback |

An upright, same-size input skips identity geometry. Orientation correction adds a geometry dispatch. BLC uses four dispatches for metering, reduction, local illumination and application. The DCP total includes decoding and encoding. The rear-only request depends solely on `back`. In the original planner examples, a linear chain used two working textures instead of three and a diamond branch used three instead of four.

## Release criteria

1. Compare the four offscreen entry points and direct preview with `usesLegacyPipeline` toggled. Keep device, frame, recipe and output specification identical between runs.
2. Record pixel error, custom operation failures, memory, terminal cancellation events, dual-camera capture and video playback separately. Correlate frame numbers and inputs with `onEvent`. Use `PFFrameTimings` to separate preparation, queuing, encoding, GPU work and delivery. Preserve `nil` if GPU timing is unavailable.
3. Follow [D83–D85](render-recipe-implementation-schedule.md#r7-release) for 1080p30, 1080p60 and 4K30. Record measured throughput, latency, dropped frames, thermal state and visual differences on each target device. A successful build alone supplies none of these measurements.
