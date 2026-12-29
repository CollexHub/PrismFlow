# Camera enhancement shaders for PrismFlow

> **Design proposal for 8-bit SDR camera input on iOS.** The current [filter API](../PrismFlow/API/MavFilterStep.swift) exposes separate [LLIE](../PrismFlow/Shaders/MavLLIE.metal), [HLC](../PrismFlow/Shaders/MavHLC.metal), [BLC](../PrismFlow/Shaders/MavBLC.metal), and [DCP](../PrismFlow/Shaders/MavDCP.metal) operations. This document explores an optional combined path, shared statistics, and low-texture autofocus assistance (LTA). The combined settings, additional kernels, and autofocus interface below are proposals. The coefficients are starting points for calibration. Performance targets require device testing.

The first demonstration would use headlights on a dark road. LLIE lifts the road, HLC reduces bright headlights, and midtones stay stable. With BLC enabled, each pixel takes the larger of the subject and shadow lifts to prevent double exposure compensation. DCP can optionally recover contrast in haze. LTA supplies focus suggestions independently.

| Feature | Evidence | GPU result | Limits |
| --- | --- | --- | --- |
| LLIE · Low-light image enhancement | Global luminance distribution, local illumination, shadow noise | Bounded shadow lift | Leaves shutter speed and ISO unchanged |
| HLC · Highlight compensation | Local peaks, surrounding luminance, highlight coverage | Local highlight compression weight | Cannot restore clipped detail |
| BLC · Backlight compensation | Luminance difference between subject and surroundings | Spatially weighted subject lift | Requires reliable subject location |
| DCP · Dark channel prior dehazing | Ungraded RGB and local minima | Atmospheric light and transmission guidance coefficients | Off by default, with user-selected strength |
| LTA · Low-texture autofocus assistance | Original luma and user region of interest (ROI) | Candidate regions, texture scores, confidence | The camera layer decides whether to move the lens |

## 1. Processing a frame

```mermaid
flowchart TD
    F["Camera video frame · NV12 / BGRA"] --> V["Map input textures"]
    V --> L["LTA · Analyze a region at native resolution"]
    L --> R["Deliver candidates asynchronously after GPU completion"]
    R --> C["Host decision and camera focus"]
    V --> G["Decode linear RGB, orient, crop, and scale"]
    G --> S["Downsample, collect tile statistics, derive scene parameters"]
    S --> T["LLIE / HLC / BLC weights"]
    S --> D["Optional DCP · Atmospheric light and guidance coefficients"]
    G --> P["Full-resolution composition"]
    T --> P
    D --> P
    P --> E["Existing effects → layers → sRGB output"]
```

In the proposed [render pipeline](../PrismFlow/Pipeline/MavRenderPipeline.swift), the combined enhancement stage would run after `MavGeometryPass` and before `recipe.effects`. Statistics and dehazing would sample the same ungraded canvas, free of LUTs, stickers, and captions. Apply **haze recovery, combined shadow and subject lift, then highlight compression** in a single full-resolution write. Existing exposure, grading, and LUT operations retain the order selected by the user.

LTA can read source textures immediately after [input mapping](../PrismFlow/Pipeline/MavRenderPipeline.swift). Restrict it to camera streams. An analysis-only request could skip full-frame decoding, geometry, and output, even when preview has no drawable.

### Proposed integration points

| Component | Change |
| --- | --- |
| [MavRenderRecipe](../PrismFlow/API/MavRenderRecipe.swift) | Add optional `enhancement: MavEnhancementSettings?` with `llie`, `hlc`, `blc`, and `dcp` strengths from 0 to 1. Missing, nil, or all-zero settings preserve existing behavior. Keep LTA out of image recipes. |
| [MavImageFrame](../PrismFlow/API/MavImageFrame.swift) and [preview driver](../PrismFlow/Preview/MavMetalPreviewDriver.swift) | Attach an optional immutable context to each frame with stream ID, capture generation, timestamp, subject ROI, focus ROI, and transform snapshot. Share it between preview and offscreen rendering. |
| [MavRenderPipeline](../PrismFlow/Pipeline/MavRenderPipeline.swift) | Separate `needsImageEnhancement` and `needsFocusAnalysis`. Include enhancement in `hasPasses`, budgeting, and texture swaps. Run analysis before any early return. A proposed `MavEnhancementPass` coordinates the kernels. |
| [MavRenderJob](../PrismFlow/Pipeline/MavRenderJob.swift) | Reuse `run` for per-pixel kernels with input at `texture(0)`, output at `texture(1)`, and auxiliary images starting at `texture(2)`. Use explicit grid sizes and buffer outputs for histograms, reductions, and LTA. |
| [MavTexturePool](../PrismFlow/Runtime/MavTexturePool.swift) | Validate `.r16Float` and `.rg16Float` support per device. Packing into `.rgba16Float` is an initial alternative. Return temporary textures when the frame completes. Retain temporal state separately. |

[MavCustomFilter](../PrismFlow/API/MavCustomFilter.swift) provides one compute pipeline and parameter bindings per step, with dispatch based on output dimensions. Use it to check fixed curves. Built-in passes can handle downsampling, reduction, and full-resolution composition without rebuilding custom-filter JSON each frame. The [color adjustment shader](../PrismFlow/Shaders/MavColorAdjustment.metal) remains responsible for manual controls.

## 2. Color and optional shared analysis

The [decoder](../PrismFlow/Shaders/MavColorConversion.metal) handles NV12 range, matrix, chroma siting, and transfer function. Working textures use linear sRGB with premultiplied alpha in RGBA16Float. All thresholds below use linear values except LTA's source luma. Unpremultiply to straight RGB and restore the original alpha at the end. Ignore nearly transparent samples and normalize boundary statistics by valid weight. Clamp the analysis copy to 0–1 while preserving the source color through intermediate processing.

Start by reducing each dimension to one quarter. A 1080p input yields 480 × 270 samples. Count valid pixels in incomplete 4 × 4 edge blocks. Use this reduced image for parameter estimation and the full-resolution source for final processing.

| Proposed kernel | Output and purpose |
| --- | --- |
| `mav_scene_downsample` | Compute linear luminance `Y = dot(rgb, (0.2126, 0.7152, 0.0722))`. Store mean luminance, peak RGB component, highlight fraction, and high-frequency residual in flat regions. With DCP enabled, also retain mean RGB and per-channel minima. |
| `mav_scene_tiles` | Accumulate local histograms, means, variances, and valid subject and background weights in each threadgroup. Use 64 logarithmic bins over approximately −12 to 0 EV. Count zeros and clipped samples separately. Write independent partial results. |
| `mav_scene_reduce` | Merge global, subject, and background distributions. Extract the linear median, highlight percentiles, and valid sample counts. Estimate noise robustly from flat-tile residuals and write a per-frame GPU parameter buffer. |
| `mav_local_weights` | Smooth reduced luminance while preserving edges to estimate illumination. Derive peak-to-surround contrast and soft subject weights. Use full-resolution luminance differences during upsampling to prevent color bleeding. |
| `mav_enhance_resolve` | Read source, parameters, and required auxiliary textures. Combine the operations below and write the `next` working texture. Skip all dehazing allocations and samples when DCP is disabled. |

Accumulate the histogram within each group, then reduce across groups. A kernel with a barrier requires full threadgroups. Out-of-bounds lanes contribute zero and participate in synchronization. Ordinary per-pixel kernels can return early. Choose group sizes using the pipeline's execution width and thread limit. See [Apple's Metal grid sizing guide](https://developer.apple.com/documentation/metal/calculating-threadgroup-and-grid-sizes).

## 3. Combining LLIE, BLC, and HLC in one full-resolution pass

These reference curves use `sL`, `sB`, and `sH` for the three strengths and `ε` to avoid division by zero. Clamp weights to 0–1. Invalid statistics set the corresponding gain adjustment to zero.

### LLIE · Estimate underexposure and limit noise

1. Estimate the lift from global median luminance `P50` with `E_L = sL × clamp(log2(0.12 / max(P50, ε)), 0, 2)`. Sufficiently bright scenes receive no lift.
2. Use the illumination base `B` to compute the shadow weight `W_L = 1 − smoothstep(0.06, 0.45, B)`. Estimate noise σ from residuals in flat regions, excluding textured tiles. Limit gain near the noise floor using `W_N = smoothstep(σ, 4σ + ε, B)`.
3. For visible noise, consider a luminance-difference-weighted filter over the center and four neighbors in the same composition kernel. Prefer chroma smoothing in dark regions and weaken it near edges. Evaluate still quality and bandwidth before enabling it. Initially smooth control parameters only, without blending pixels across frames.

### BLC · Lift the subject where needed

Prefer a host-supplied subject mask or face box, followed by a user selection. For a single point, construct a feathered ellipse. A low-confidence center region is possible when no subject is available, but leaving automatic compensation off is a safer default. The subject and focus point may differ.

```text
S      = median luminance inside the subject
R      = P75 luminance in the surrounding ring, excluding the subject and isolated lights
Δ      = log2((R + ε) / (S + ε))
E_B    = sB × confidence × smoothstep(0.8, 2.0, Δ)
         × clamp(log2(0.18 / max(S, ε)), 0, 1.5)
E(x)   = W_N(x) × max(E_L × W_L(x), E_B × W_subject(x))
```

Set `confidence` to zero for a tiny subject, inadequate background samples, or stale tracking. Refine the soft mask with full-resolution luminance edges. BLC weakens when the entire scene is dark and subject-to-background contrast is small. If the two effects request +1.2 EV and +1.5 EV at the same pixel, the combined lift is at most +1.5 EV.

### HLC · Compress isolated peaks

Identify glare by comparing each block's peak with the mean of the surrounding ring. Reduce the weight of broad bright areas such as skies and white walls. A starting curve is `W_H = smoothstep(0.15, 0.45, peak − surround) × (1 − smoothstep(0.3, 0.8, brightCoverage))`. Estimate coverage with a soft threshold in a neighborhood larger than the light. The peak preserves small headlights and smooth weights soften edges. Compress only values above the knee.

### Tone mapping

This Metal-style pseudocode omits bindings, bounds checks, and auxiliary sampling. Input `c` is straight linear RGB after optional DCP recovery. A shared scale across all channels preserves hue. The shadow curve rejoins the original at 0.5. A single saturated channel can also limit the lift.

```metal
float3 applyTone(float3 c, float ev, float highlightWeight) {
    constexpr float knee = 0.65f;
    float y = max(0.0f, dot(c, float3(0.2126f, 0.7152f, 0.0722f)));
    float peak = max(max(c.r, c.g), c.b);
    float g = exp2(clamp(ev, 0.0f, 2.0f));
    float position = saturate(max(y / 0.50f, peak / knee));
    float lift = g / (1.0f + (g - 1.0f) * position);
    c *= lift;
    peak *= lift;
    if (peak > knee) {
        float u = (peak - knee) / (1.0f - knee);
        float shoulder = knee + (1.0f - knee) * u / (1.0f + u);
        c *= mix(1.0f, shoulder / peak, saturate(highlightWeight));
    }
    return c;
}
```

Under fixed local conditions with `ev = 1.5` and `highlightWeight = sH × W_H = 0.8`, a neutral road value of 0.04 rises to about 0.099, 0.50 stays unchanged, and a headlight at 0.98 falls to about 0.852. These are linear values. Fully clipped RGB permits only a reduction in displayed brightness.

## 4. DCP · Estimate at low resolution and recover at full resolution

Estimate atmospheric light and coarse transmission with [He, Sun, and Tang's dark channel prior](https://people.csail.mit.edu/kaiming/publications/pami10dehaze.pdf), then refine with the [Fast Guided Filter](https://arxiv.org/pdf/1505.00996). This proposal uses linear RGB, a reduced-resolution approximation, and temporal stabilization. Calibrate it against the camera image signal processor's output.

| Stage | Proposed shader behavior |
| --- | --- |
| 1 · Dark channel | `mav_dcp_min_h / min_v` applies horizontal and vertical minima to quarter-size per-channel block minima. Start with a 5 × 5 window on the reduced image. Keep all three local RGB minima `M`. Their smallest component gives the dark channel. |
| 2 · Atmospheric light A | `mav_dcp_candidates / reduce_airlight` uses the histogram to select approximately the brightest 0.1% of dark-channel locations, then ranks by corresponding RGB luminance. Approximate color with block means and discard isolated clipped lights. Bypass all-black input, insufficient candidates, or unreliable A. |
| 3 · Coarse transmission | `mav_dcp_transmission` normalizes by atmospheric light per channel before taking the color minimum. Start with `ω = 0.85`. Positive, spatially constant A allows reuse of the three minima from stage 1, avoiding a second spatial minimum filter in this design. |
| 4 · Edge-preserving refinement | `mav_guided_box_h / box_v` computes separable local means. Pack `(Y, p, Y², Yp)` first, solve for a and b, then average a and b. Compare half-precision textures against a reference. Start with float variance, covariance, and accumulation. |
| 5 · Recovery | In `mav_enhance_resolve`, bilinearly sample mean coefficients and derive t from full-resolution luminance. Blend by strength and confidence without another full-size recovery texture. |

```text
M_c(x) = min { I_c(z) | z is in the neighborhood of x }
p      = saturate(1 − ω × min_c(M_c / max(A_c, ε)))
a      = (mean(Yp) − mean(Y) × mean(p)) / (max(mean(Y²) − mean(Y)², 0) + εg)
b      = mean(p) − a × mean(Y)
t      = clamp(upsample(mean(a)) × Y_full + upsample(mean(b)), 0.25, 1)
J      = A + (I − A) / t
c      = mix(I, J, sD × confidenceD)
```

`Y` is the reduced guide aligned with p. The variance regularizer `εg` starts at 0.001. **Normalize each channel by its own atmospheric light component before taking the minimum.** Dividing a single dark channel by a scalar would change the result.

Lower local confidence in skies, snow, white walls, and deep shadows to limit color shifts, negative values, and noise amplification. If recovery produces negative channels, reduce blending until the result is in range. Smooth atmospheric light and dehazing strength while recomputing transmission each frame. Reset immediately on a lens switch. When combining DCP with LLIE, use the restored pixels for tone mapping and reduce the lift limit in strongly dehazed areas to control noise.

## 5. LTA · Focus evidence and camera control

LTA stands for low-texture autofocus assistance in this design. Score the unenhanced, unscaled source at its native resolution. Sharpening, denoising, DCP, and preview resizing all affect gradients.

1. **Align coordinates.** Normalize the view point, then undo aspect fill and display mirroring using the [presentation UV mapping](../PrismFlow/Pipeline/MavRenderPipeline.swift). The resulting canvas point serves BLC. Apply `crop.xy + q × crop.zw` and the [inverse orientation transform](../PrismFlow/Shaders/MavGeometry.metal) to find LTA source pixels. Map all four rectangle corners. Account for capture orientation and actual field of view before converting to normalized device coordinates. Return scores alone if the mapping is uncertain.
2. **Extract luma.** For NV12, read Y′ directly from `texture(0)`. Use normalized 420f as supplied. For 420v apply `saturate((255 × y − 16) / 219)`. For BGRA derive encoded luma from source RGB and calibrate per transfer function. Keep Y′ thresholds separate from the linear Y used in enhancement.
3. **Score local texture.** Start `mav_lta_tiles` near the tap. At 1080p, try a 96 × 96 source-pixel window split into a 3 × 3 grid. Score the center first, then expand by one ring if texture is insufficient. Measure Sobel gradients, dark and clipped fractions, valid edge coverage, and noise. Exclude isolated noise spikes.
4. **Reduce candidates.** In `mav_lta_reduce`, prefer stable edges near the tap and within the subject. Restrict distance without subject or depth constraints. Decline a point change if a background at a different depth cannot be ruled out. Read back only a small set of coordinates and scores.

```text
energy = max(Gx² + Gy² − noiseFloor, 0)
score  = mean(min(energy, cap)) × edgeCoverage × validRatio
         × subjectConfidence × distanceWeight
```

Use a normalized Sobel kernel. Calibrate `noiseFloor` on static flat regions at the same scale. One low score can reflect weak texture, defocus, motion blur, or underexposure. It cannot establish autofocus failure.

**Control policy.** Prioritize the user's tap and keep normal autofocus available. Recommend a single change only after sustained low center scores and a distinctly stronger, stable nearby candidate. Start with eight samples per second, three consistent observations, and a one-second cooldown. Cancel stale requests immediately on a new tap, zoom, or lens switch. A blank wall with no credible alternative should stop active retriggering. Avoid forcing focus lock or reporting success.

Pair AVFoundation's [focusPointOfInterest](https://developer.apple.com/documentation/avfoundation/avcapturedevice/focuspointofinterest) with a supported focus mode. A host adapter can prefer one-shot autofocus and fall back to continuous autofocus, reporting the point accepted by the device. Initially return suggestions only. Before automated control, atomically check `expectedGeneration` and running state on the camera session queue so late results cannot affect a different lens. Observing lens adjustment requires additional autofocus state tracking. Depth and manual lens control are optional.

## 6. Video state and camera integration

**Update history once per source frame.** Map the camera's pixel buffer, color description, orientation, PTS, and duration into `MavImageFrame`. Retain the sample asynchronously through GPU completion. Isolate state by session ID, device ID, generation, and local reset counter. Stills without a stream context run independently of preview. Fill missing color attachments from the known capture format and reject an unknown matrix or transfer function.

- **Same-frame data.** Encode dependent steps in order in one command buffer with separate encoders and normal resource tracking. Keep statistics on the GPU. Store only LTA and optional diagnostics in a separate shared buffer for each frame. On successful [GPU completion](../PrismFlow/Pipeline/MavRenderJob.swift), copy the small results and notify the host asynchronously. Keep the capture queue free of GPU waits. See [Apple's CPU/GPU synchronization guide](https://developer.apple.com/documentation/metal/synchronizing-cpu-and-gpu-work).
- **Scalar history.** Read the latest successful snapshot. Smooth gain, atmospheric light, and similar values on the GPU with `mix(prev, target, 1 − exp(−Δt / τ))` using source PTS differences for Δt. Start with an 80 ms attack for bright peaks and a 300 ms release. Initialize directly on the first frame or a scene cut. Immediately bypass disabled features, lost subjects, or invalid atmospheric light. With up to two jobs in flight in the [scheduler](../PrismFlow/Pipeline/MavRenderScheduler.swift), snapshots may skip a frame. Give each stream its own history buffers. Each job retains the old snapshot and writes a new buffer. Publish successful results in increasing PTS order. Reject cancelled, failed, and stale generations. For deterministic offline results, await each frame in PTS order.
- **Invalidation.** Reset affected history on reversed time, long gaps, restart, interruption recovery, orientation, crop or resolution changes, and abrupt histogram changes. Reset BLC and LTA separately on subject changes. Allow submitted frames to finish without publishing stale suggestions. Keep LLIE, HLC, and BLC independent of hardware autoexposure and EV controls to prevent feedback.

| Scenario | Host integration |
| --- | --- |
| Preview only | The [preview driver](../PrismFlow/Preview/MavMetalPreviewDriver.swift) keeps the latest frame. [Preview resolution](../PrismFlow/Pipeline/MavRenderPipeline.swift) may be smaller than the source. Enhance displayed frames. For independent LTA sampling, select a single driver, either capture or rendering. |
| Enhanced recording | A camera pipeline can send the original sample independently to a writer and a callback. System movie capture or a raw-sample writer will miss preview effects. Use a custom recording writer as the sole driver of [renderVideoFrame](../PrismFlow/API/MavRenderer.swift) during recording. Deliver fixed-size BGRA8 to both encoder and preview. Deduplicate handovers by generation and PTS. |
| Recording schedule | Preserve video PTS and the audio session clock. Bound the queue and deliver in order. Report backlog or degrade by explicit policy. Drain accepted writes before finalizing the file. Display only the latest completed frame without rerunning the recipe. Apply the difference between recording orientation and `previewAngle` only to display. Mirror the front camera only in preview. |
| Enhanced photos | Decode the actual photo separately. Apply a single-frame recipe and remap the subject to the photo field of view. Write upright orientation metadata after physically rotating pixels. Check texture and memory limits first. A tiled implementation would need overlapping boundaries and shared whole-image statistics and atmospheric light. |
| Flutter | Send settings, strengths, and normalized selections from Dart and return low-frequency suggestions. Keep buffers, Metal scheduling, and camera control native. |

## 7. Development and acceptance plan

| Milestone | Deliverable | Planned validation |
| --- | --- | --- |
| M0 · Shared analysis | Recipe compatibility, tile statistics, noise floor, debug images | All controls off must match the existing path. Compare CPU references for grayscale, color charts, 420f/420v, odd sizes, transparent input, black frames, and single-pixel lights. |
| M1 · LLIE and HLC | Combined full-resolution processing and stable control parameters | Move headlights through a night scene. Track shadow median, flat-region noise, highlight peak, surrounding luminance, and temporal variation. With fixed weights, verify a monotonic grayscale curve and identity when disabled. |
| M2 · BLC and recording | Soft subject mask, transforms, shared preview and recording | Move a subject against a window. Check gain, background changes, and halos. Validate front and rear camera positions, rotation, crop, recorded orientation, A/V timing, and the last frame. |
| M3 · DCP | Debug views of dark channel, atmospheric light, coarse and refined transmission | Synthesize haze with known A and t. Check recovery, per-channel minima, and guidance coefficients against CPU references. Observe haze, branches, skies, walls, and headlights for casts, halos, and flicker. |
| M4 · LTA | Validate scoring alongside M2 and M3, then consider automated control | Compare texture charts, blank walls, low light, motion, and depth boundaries with system autofocus. Count false moves and retriggers. Measure target sharpness and delay. No point change on blank scenes without candidates, stale results, or lens switches. |

### Performance protocol

Use the [1080p30 device target](../README.md#integration-and-verification-targets) in Release for ten minutes per case. Test an empty recipe, combined LLIE/HLC/BLC, added DCP, added LTA, and preview with recording. At 30 fps the frame interval is 33.3 ms. Record GPU time per stage, end-to-end p95, capture drops, replaced preview frames, encoder backlog, peak memory, and thermal state. Report sustained throughput separately from latency.

A full 1080p RGBA16Float read and write moves about 31.6 MiB of pixel data. Combining three independent passes into one could save about 63.3 MiB of main-image traffic per frame before auxiliary images, neighborhood sampling, and cache effects. Include reduced images, statistics buffers, DCP temporaries, history, and overlapping frames in the budget. Under load, reduce analysis resolution or LTA frequency, then simplify or disable optional DCP. Preserve recording dimensions and timestamps. Set actual thresholds from device measurements.
