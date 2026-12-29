# Brighten a backlit face in Metal while preserving the sky

In this portrait, the face falls in shadow while sunlight catches the ends of the subject's hair. Raising exposure across the whole photo brings out the eyes and washes out the clouds outside the window.

If two methods produce **almost the same brightness on the face**, how much of the background does each preserve?

| Original · zero intensity | Global exposure +0.96 EV | BLC · default settings |
| :---: | :---: | :---: |
| ![Portrait against a window, with a shaded face and the blue sky and sea in view][blc-zero] | ![Global exposure brightens the face but turns much of the sky white][blc-global] | ![Default BLC brightens the face while preserving the blue sky and clouds][blc-result] |

*Figure 1. Compare the eyes and cheeks in the middle and right images, then look at the sky just above and to the left of the subject's hair. The source was an AI-generated portrait, BacklitPortrait.png. Metal rendered both adjustments.*

The experiment measured the same two regions in all three outputs. The face rectangle was 280 × 270 pixels. The sky rectangle in the upper left was 170 × 290 pixels.

| Method | Mean linear luminance of face | Mean linear luminance of sky | Pure white pixels in sky region |
| :--- | ---: | ---: | ---: |
| Zero-intensity baseline | 0.05698 | 0.86276 | 0 / 49,300 |
| Global exposure +0.96 EV | 0.11082 | 1.00000 | 49,300 / 49,300 |
| Default BLC | 0.11063 | 0.86276 | 0 / 49,300 |

The mean face luminance differed by only about 0.0002 between the two adjustments. Global exposure clipped every sampled sky pixel to white. Default BLC increased face luminance to **1.94 times the baseline** while preserving every RGB value in the sky rectangle.

The sky rectangle lies entirely outside the compensation ellipse. Some of those pixels fall in the surrounding metering ring and help estimate background brightness. Sky inside the ellipse needs a separate safeguard. That distinction explains much of the algorithm.

> PrismFlow applies backlight compensation (BLC) to captured pixels at render time. Shutter speed, aperture, and ISO stay unchanged. The algorithm cannot recover clipped clouds or texture lost to solid black.

## 1. Three decisions behind a brighter face

A request to brighten a face raises three questions.

- **Where is the subject?** Position an elliptical region of interest (ROI) over the subject. The caller supplies its location. BLC has no face detector.
- **How strong is the backlight?** Compare the subject with its surroundings and measure how much of the background is bright. Faces in a dark room and in front of a window can be equally dim yet need different treatment.
- **Which pixels need more light?** Even on one face, a shadowed eye socket, a reflection on the nose, and strands of black hair need different gains.

Add a single `.blc()` step to a recipe. Internally, four compute dispatches handle metering, exposure selection, local illumination, and correction.

```text
Source ──> 1. meter ──> group statistics (partials) ──> 2. resolve ──> frame EV ──┐
   │           │                                                               │
   │           └──────> luminance and coverage (low) ──> 3. light ──> local L ───┤
   │                                                                           ↓
   └──────────────────────────────────────────────────────────────────────> 4. apply ──> Output
```

Steps 2 and 3 consume different outputs of step 1. Step 2 computes one exposure adjustment for the frame. Step 3 preserves spatial variations in illumination. Step 4 determines the actual gain of each full-resolution pixel.

**Why split metering and exposure into separate dispatches?** Many threadgroups process an image. A `threadgroup_barrier` synchronizes threads only within one group. Each group writes a partial result to a buffer. A later dispatch combines those results across the image without reading luminance back to the CPU.

## 2. Metering the face and the window separately

### 2.1 One ellipse, three weights

Work on the upright, cropped canvas with the origin at the top left. Divide x by width and y by height. The default center is `(0.5, 0.5)` and the horizontal and vertical radii are `0.25` and `0.35`. In the 1254 × 1254 portrait, the center is (627, 627) and the radii are about 314 and 439 pixels.

Divide each component of the displacement from the center by the corresponding radius. The length of the resulting vector is the normalized distance `r`.

```metal
float r = length((uv - roi.xy) / max(roi.zw, 0.00001f));
```

At the center, `r = 0`. At the edge, `r = 1`. Three weight curves control what happens as you move outward.

| Purpose | Full weight | Smooth transition | Zero weight |
| :--- | :--- | :--- | :--- |
| Subject metering `s` | `r ≤ 0.55` | Falls from 0.55 to 0.90 | `r ≥ 0.90` |
| Background metering `b` | `1.25 ≤ r ≤ 1.85` | Rises from 1.05 to 1.25, falls from 1.85 to 2.20 | `r ≤ 1.05` or `r ≥ 2.20` |
| Final correction `ms` with default feathering | `r ≤ 0.65` | Falls from 0.65 to 1.00 | `r ≥ 1.00` |

```metal
float s = 1.0f - smoothstep(0.55f, 0.90f, r);
float b = smoothstep(1.05f, 1.25f, r)
        * (1.0f - smoothstep(1.85f, 2.20f, r));
float ms = 1.0f - smoothstep(1.0f - feather, 1.0f, r);
```

`smoothstep(a, b, x)` normalizes the position as `t = clamp((x-a)/(b-a), 0, 1)`, then returns `t²(3-2t)`. The slope is zero at both ends, softening visible boundaries.

Consider a hairline pixel at `r = 0.95`. It contributes to neither meter, yet its spatial correction weight is about 5.54%. Metering avoids the mixed edge while the correction fades gradually. **Feathering changes only the final transition. Moving or resizing the ellipse also changes which pixels determine exposure.**

### 2.2 Measure luminance in linear light

The working texture uses linear sRGB with premultiplied alpha in `RGBA16Float`. A linear gray pixel `(0.4, 0.4, 0.4)` at alpha 0.5 is stored as `(0.2, 0.2, 0.2, 0.5)`. Metering the stored 0.2 directly would misclassify translucent edges as shadows.

Recover straight RGB first, then weight the observation by alpha.

```metal
float4 p = src.read(uint2(x, y));
if (p.a <= 0.00001f) {
    continue;
}
float3 rgb = p.rgb / p.a;
float Y = saturate(dot(rgb, float3(0.2126f, 0.7152f, 0.0722f)));
sum    += p.a * Y;
alpha  += p.a;
bright += p.a * smoothstep(0.30f, 0.50f, Y);
```

This accumulates luminance in `sum`, effective coverage in `alpha`, and highlight coverage in `bright`. The soft threshold contributes 0 at or below 0.30 luminance, 0.5 at 0.40, and 1 at or above 0.50, all weighted by alpha.

### 2.3 Count highlights before downsampling

Each `mav_blc_meter` thread reads up to 4 × 4 source pixels. Imagine a fully opaque block containing one white pixel and 15 black pixels.

- Averaging first gives `1/16 = 0.0625`, which contributes zero to a highlight test.
- Testing each pixel first preserves the white pixel's contribution of 1. At full background weight, highlights cover 6.25% of the block.

The shader uses the second method and writes two channels to the low-resolution texture `low`. Red stores `sum / max(alpha, ε)`. Green stores `alpha / 16`. Partial blocks at the image edges naturally have less coverage.

Metering weights use the **center of each block**. Each group of 256 threads reduces five values by addition and writes one `MavMeter`.

```metal
a.sb     = float4(sum * s, alpha * s, sum * b, alpha * b);
a.bright = bright * b;
```

Summing across all groups gives three measurements. Each sum covers every block in the image.

```text
Subject luminance S      = Σ(sum × s)    / Σ(alpha × s)
Background luminance B   = Σ(sum × b)    / Σ(alpha × b)
Background highlights Q  = Σ(bright × b) / Σ(alpha × b)
```

If either denominator falls below 128 effective weighted pixels, the shader writes a zero state and skips compensation for this frame. A tiny ellipse, a background ring outside the image, or large transparent areas can trigger this safeguard.

## 3. Choosing the number of stops

### 3.1 A dark face alone does not establish backlighting

Doubling linear luminance corresponds to one exposure stop (1 EV). Take the base-2 logarithm of the background-to-subject luminance ratio. Adding `0.0001` to both terms avoids division by zero and the logarithm of zero near black.

```metal
float d = log2((b + 1e-4f) / (s + 1e-4f));
float c = smoothstep(0.8f, 2.5f, d)
        * smoothstep(0.15f, 0.45f, b)
        * smoothstep(0.05f, 0.25f, q);
```

`c` is a confidence weight from 0 to 1. Its three factors test exposure difference, absolute background luminance, and highlight coverage.

| Factor | Zero weight | Full weight | False positive it prevents |
| :--- | :--- | :--- | :--- |
| Exposure difference `D` | ≤ 0.8 EV | ≥ 2.5 EV | Subject and background have similar brightness |
| Background luminance `B` | ≤ 0.15 | ≥ 0.45 | A large ratio between two dark regions |
| Highlight coverage `Q` | ≤ 0.05 | ≥ 0.25 | A few isolated lights against a dark background |

These thresholds are empirical. Multiplying the three weights means any zero factor prevents brightening in a still image. For example, at `S = 0.01` and `B = 0.06` the background is six times as bright as the subject, but its absolute luminance weight is zero.

A CPU calculation on the 8-bit baseline image using the same blocks and weights illustrates the decision.

| Input and ellipse position | Subject S | Background B | Highlights Q | Difference D | Weight C |
| :--- | ---: | ---: | ---: | ---: | ---: |
| Window portrait, default center | 0.04853 | 0.52198 | 63.64% | +3.42 EV | 1 |
| Same portrait, center moved to (0.12, 0.25) | 0.79371 | 0.17095 | 17.44% | −2.21 EV | 0 |
| LowLightPortrait.png, default center | 0.01161 | 0.00678 | 0% | −0.77 EV | 0 |

In the last two cases, the GPU outputs matched their respective baselines pixel for pixel. The second case meters the bright sky as the subject. In the third, the face is darker still, but the surroundings are even darker. Try low-light image enhancement (LLIE) in that situation.

**The weighted ellipse gives 0.04853, while the face rectangle averages 0.05698.** The ellipse includes dark areas such as hair and drives the correction. The rectangle is only for comparing renders. CPU estimates of S, B, and Q may differ slightly from GPU values because of half-precision texture storage and summation order.

### 3.2 Why dividing 0.18 by S misses the target

Imagine a gray subject at the center of the ellipse with all local weights set to 1. To raise luminance `S` to `T`, a straightforward gain would be `T/S`. Applying that fixed multiplier to the face would quickly push reflections toward white.

BLC reduces gain as source luminance increases. Let `H = 0.50` be the grayscale protection threshold and `G` the candidate shadow gain. For gray pixels where `0 ≤ Y < H`, the output follows this curve.

```text
                  Y × G
Y′ = ─────────────────────────────
       1 + (G − 1) × Y / H
```

For very small Y, gain approaches G. At H, gain returns to exactly 1. Brighter pixels keep their original values.

Substitute `Y = S` and `Y′ = T` and solve for the candidate gain.

```text
T = S × G / (1 + (G − 1) × S / H)
T × (H + G × S − S) = H × S × G
T × (H − S) = G × S × (H − T)

G = T × (H − S) / (S × (H − T))
```

For the window portrait, `S ≈ 0.04853` and the default `T = 0.18`. Direct division gives a gain of 3.71, which produces only about 0.1425 through this curve. Solving for `G ≈ 5.23` reaches 0.18 in the ideal grayscale model.

```metal
float t = clamp(uniform.tone.y, 0.01f, 0.45f);
float g = t * max(0.50f - s, 0.0f)
        / (max(s, 1e-4f) * (0.50f - t));
float cap = clamp(uniform.tone.z, 0.0f, 2.0f);
float e = c * min(log2(max(g, 1.0f)), cap);
```

The implementation also bounds the denominator, prevents negative compensation, and caps the number of stops before multiplying by confidence. Here is the calculation with default settings.

```text
Ideal gain G                 ≈ 5.23
Ideal stops log₂(G)          ≈ 2.39 EV
Cap at maxExposureEV         → 1.50 EV
Multiply by confidence C = 1 → 1.50 EV stored in state.x
Apply intensity = 0.8        → 1.20 EV before local weights
Candidate gain 2^1.20        ≈ 2.30×
```

**This portrait already reaches the 1.5 EV cap. Increasing Target Y alone is unlikely to change the result.** Check the cap first. `targetLuminance` is an ideal grayscale target used to solve for gain. Skin color, spatial weights, and highlight protection all affect the actual mean face luminance.

## 4. Why 1.2 EV affects cheeks and hair differently

### 4.1 Estimate local illumination at low resolution

Individual pixels respond to pores, fine hair, and noise. An ordinary neighborhood average lets the bright window influence the estimate across the subject's outline.

`mav_blc_light` uses a bilateral filter over a 5 × 5 neighborhood in `low`. Let `Y₀` be the center luminance, `Yᵢ` the neighbor luminance, `dx, dy` its offsets, and `Aᵢ` its effective coverage.

```text
spatial = (dx² + dy²) / 1.5²
range   = ((Yᵢ − Y₀) / 0.10)²
wᵢ      = Aᵢ × exp(−0.5 × (spatial + range))
L       = Σ(wᵢ × Yᵢ) / Σwᵢ
```

At equal distance and coverage, a neighbor 0.30 brighter than the center receives only `exp(−4.5) ≈ 1.11%` of the weight of a matching neighbor. This limits the influence of the window on dark hair. Fine strands can still share a low-resolution cell with the background because each cell covers up to 16 pixels.

```metal
float2 t = low.read(uint2(p)).rg;
float d = (t.x - center) / 0.10f;
float ds = float(x * x + y * y);
float w = t.y * exp(-0.5f * (ds / 2.25f + d * d));
sum += t.x * w;
weights += w;
```

The kernel skips out-of-bounds neighbors and falls back to the center luminance if total weight is too small. It writes L to the single-channel `light` texture. The `apply` kernel samples at pixel centers using `coord::pixel` and bilinear filtering, so its sample position is `(p + 0.5) × 0.25`.

### 4.2 Combine spatial, shadow, and near-black weights

```metal
float ms = 1.0f - smoothstep(1.0f - f, 1.0f, r);
float sd = 1.0f - smoothstep(0.18f, 0.46f, l);
float ns = smoothstep(0.002f, 0.015f, l);
float g = exp2(e * ms * sd * ns);
```

At this point `e` includes `intensity`. Each remaining weight ranges from 0 to 1.

| Position or local luminance | Effect |
| :--- | :--- |
| Outside the ellipse | `ms = 0` preserves the original pixel |
| `L ≤ 0.002` | `ns = 0` avoids amplifying noise near black |
| `0.002 < L < 0.015` | Near-black protection gradually fades |
| `0.015 ≤ L ≤ 0.18` | Both luminance weights are 1, allowing full local compensation |
| `0.18 < L < 0.46` | `sd` gradually decreases |
| `L ≥ 0.46` | `sd = 0` because the surroundings are already bright |

The weights scale EV. With 2 EV available and a combined weight of 0.5, the result is 1 EV or 2× gain. Linear interpolation between gains of 1× and 4× would give 2.5× and a visibly different result.

### 4.3 Protect bright pixels and strong color channels

A dark neighborhood can contain a tiny reflection. At full resolution, the final kernel recovers straight RGB and computes the pixel's luminance Y and largest channel value P.

```metal
float peak = max(rgb.r, max(rgb.g, rgb.b));
float z = saturate(max(mav_blc_luminance(rgb) / 0.50f, peak / 0.65f));
float gain = g / (1.0f + (g - 1.0f) * z);
output.write(float4(c.rgb * gain, c.a), p);
```

When either threshold is reached, `z` becomes 1 and the implementation writes back the original pixel. A red fabric with linear RGB `(0.70, 0.02, 0.02)` has a luminance of only about 0.165, but its strong red channel activates the `peak / 0.65` safeguard.

All three channels receive the same gain. Alpha stays unchanged. Multiplying premultiplied RGB directly is equivalent to scaling straight RGB and premultiplying again. This preserves channel ratios in floating-point arithmetic, although quantization may introduce small differences.

## 5. Following a pixel on the bridge of the nose

Use zero-based coordinates from the top left of the source in Figure 1. At `(600, 600)`, the zero-intensity output is 8-bit sRGB `(89, 70, 60)` with alpha 255. We can calculate the expected result on the CPU and compare it with the GPU output.

**Step 1. Find the frame-wide correction.** The subject meters at about 0.04853, the background at 0.52198, and highlights cover 63.64% of the background. Confidence is 1. The cap reduces the adjustment to 1.5 EV, then intensity 0.8 reduces it to 1.2 EV.

**Step 2. Locate the pixel in both textures.** The original pixel center `(600.5, 600.5)` gives `r ≈ 0.104`, inside the full-weight region. The low-resolution sample position is `(150.125, 150.125)`. Texel centers in pixel coordinates lie at half-integers, so the sample falls between the centers of texels 149 and 150 on both axes.

| Low-resolution coordinates | Bilaterally filtered luminance | Bilinear weight |
| :--- | ---: | ---: |
| (149, 149) | 0.06833 | 0.375 × 0.375 |
| (150, 149) | 0.06585 | 0.625 × 0.375 |
| (149, 150) | 0.06117 | 0.375 × 0.625 |
| (150, 150) | 0.05831 | 0.625 × 0.625 |

Summing the four weighted values gives `L ≈ 0.06216`. It falls between 0.015 and 0.18, so the shadow and near-black weights are both 1.

**Step 3. Calculate the actual gain.** Decoding sRGB gives approximate linear RGB values of `(0.09990, 0.06125, 0.04519)`, luminance `Y ≈ 0.06830`, and peak channel `P ≈ 0.09990`.

```text
g    = 2^(1.2 × 1 × 1 × 1)               ≈ 2.29740
z    = max(0.06830 / 0.50, 0.09990 / 0.65) ≈ 0.15369
gain = 2.29740 / (1 + 1.29740 × 0.15369)  ≈ 1.91546

RGB′ = (0.09990, 0.06125, 0.04519) × 1.91546
     ≈ (0.19135, 0.11731, 0.08655)
```

**Step 4. Encode back to sRGB.** The 8-bit result is `(121, 96, 83)`. Metal produced exactly **(121, 96, 83)**. Global exposure of +0.96 EV produced (122, 97, 84). The two approaches are almost indistinguishable at this pixel. Look back at the window to see the difference.

## 6. Calling BLC from Swift and dispatching Metal kernels

### 6.1 Still images

Link PrismFlow and create `let renderer = try MavRenderer()` once to process multiple images. This example assumes an upright sRGB `CGImage`.

```swift
import CoreGraphics
import PrismFlow

func compensatePortrait(_ image: CGImage, renderer: MavRenderer) async throws -> CGImage {
    let settings = MavBLCUniform(
        intensity: 0.8,
        targetLuminance: 0.18,
        maxExposureEV: 1.5,
        feather: 0.35,
        center: SIMD2<Float>(0.5, 0.5),
        radius: SIMD2<Float>(0.25, 0.35)
    )
    let recipe = MavRenderRecipe(effects: [.blc(settings)])
    return try await renderer.renderImage(MavImageFrame(cgImage: image), recipe: recipe)
}
```

For defaults, use `MavRenderRecipe(effects: [.blc()])`. If the photo relies on EXIF orientation, apply it through ImageIO or pass `orientation` to `MavImageFrame`. Apply it only once.

### 6.2 Swift parameters and GPU memory layout

`MavBLCUniform` is the public Swift recipe type. `MavBLCPass.encode` packs the values into three `SIMD4<Float>` vectors and sends them to `buffer(0)` with `setBytes`. Copying the public struct directly would omit the history flag and time delta required by the shader.

| Metal member | x | y | z | w |
| :--- | :--- | :--- | :--- | :--- |
| `roi` | center.x | center.y | radius.x | radius.y |
| `tone` | intensity | targetLuminance | maxExposureEV | feather |
| `time` | Δt in seconds | attackTime | releaseTime | 1 for valid history |

The three `float4` vectors take 48 bytes. Watch the stride of `MavMeter` as well. One `float4` and a `float` contribute 20 bytes of payload. With 16-byte alignment, each array element occupies **32 bytes**.

| Kernel | Texture bindings | Buffer bindings | Dispatch |
| :--- | :--- | :--- | :--- |
| `mav_blc_meter` | 0 input, 1 low | 0 parameters, 1 partials | 1D groups of 256 threads, rounded up |
| `mav_blc_resolve` | None | 0 parameters, 1 partials, 2 group count, 3 current state, 4 previous state | One group of 256 threads |
| `mav_blc_light` | 0 low, 1 light | None | 2D grid at reduced resolution |
| `mav_blc_apply` | 0 input, 1 output, 2 light | 0 parameters, 3 current state | 2D grid at source resolution |

Rounding up the 1254 × 1254 image gives 314 × 314 blocks, or 98,596 in total. Metering needs 386 groups. Only 36 threads in the last group have valid data. The remaining 220 contribute zeros and still reach the barrier. **Returning early would prevent all threads in the group from synchronizing consistently.**

```metal
for (uint step = 128; step > 0; step >>= 1) {
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (i < step) {
        m[i].sb += m[i + step].sb;
        m[i].bright += m[i + step].bright;
    }
}
```

The first iteration reduces 256 partial results to 128. Subsequent iterations produce 64, 32, 16, 8, 4, 2, and finally 1. `resolve` uses one threadgroup. For 386 partial results, each thread first sums its assigned entries at a stride of 256, then runs the same reduction.

To estimate extra working memory, count 6 bytes per low-resolution cell for `low` (RG16Float) and `light` (R16Float) together. Add 32 bytes per threadgroup for statistics and 16 bytes each for the current and previous frame states.

```text
314 × 314 × 6 + 386 × 32 + 2 × 16 = 603,960 bytes ≈ 590 KiB
```

This matches the BLC-specific estimate in `Layout.workingBytes`. Budget separately for full-resolution input and output, pipeline working textures, device alignment overhead, and other frames in flight.

### 6.3 Tuning the controls

| Parameter | Default | Valid range | What to watch |
| :--- | :--- | :--- | :--- |
| `center` | (0.5, 0.5) | 0–1 on both axes | Center the ellipse on the subject to meter |
| `radius` | (0.25, 0.35) | Greater than 0 and at most 1 on each axis | Watch the cheeks and hairline as you shrink it, and the window as you enlarge it |
| `feather` | 0.35 | 0.01–1 | Look for a halo along the cheek |
| `intensity` | 0.8 | 0–1 | Scales the correction in stops. Zero bypasses BLC |
| `targetLuminance` | 0.18 | 0.01–0.45 | Sets the ideal gray target. Check whether the EV cap already applies |
| `maxExposureEV` | 1.5 | 0–2 | Limits the strongest correction. Zero bypasses BLC |
| `attackTime` | 0.15 s | Finite and positive | How quickly the correction rises as backlighting increases |
| `releaseTime` | 0.30 s | Finite and positive | How quickly the correction recedes as lighting returns to normal |

Start with the same photo and default `MavBLCUniform` in the host app. Change the settings in sequence.

1. Move `center` into the sky, then back to the face. Observe where the correction disappears and returns. Both metering and compensation regions move together.
2. Keep the center fixed and raise `intensity` from 0.8 to 1. In the test portrait, mean face luminance increased from 0.11063 to 0.12818.
3. Leave `intensity` at 1. Set `targetLuminance` to 0.30 and `maxExposureEV` to 2. Mean face luminance reached 0.16070. Compare the eye sockets, hair, and neck to judge which combination looks most natural.

To obtain an uncompensated baseline for comparisons, use the same source with `intensity` set to 0.

## 7. Smoothing exposure changes in video

As a person walks from a room to a window, the background ring may alternate between the window frame and the sky. Applying each frame's full adjustment immediately can make the face flicker.

Only one scalar needs temporal smoothing. The GPU stores `(EV, S, B, Q)` for the current frame. The next frame reads only EV. Let `Eold` be the previous valid exposure and `Enew` the current target.

```text
If Enew > Eold, τ = attackTime
Otherwise,      τ = releaseTime

k = 1 − exp(−Δt / τ)
E = Eold + k × (Enew − Eold)
```

At 30 fps, frames are about 1/30 second apart. The default attack constant of 0.15 seconds closes about 19.9% of the gap on the first frame. Starting at 0 with a target of 1.5 EV gives about 0.30 EV. The release constant of 0.30 seconds closes about 10.5% of the remaining gap each frame. Source timestamps provide the interval. No previous-frame pixels enter the blend.

Assume upright `CVPixelBuffer` inputs with supported color tags. Create `let history = MavBLCHistory()` once per stream outside the processing loop and pass the same instance to subsequent frames on that stream.

```swift
import CoreMedia
import CoreVideo
import PrismFlow

func compensateFrame(
    _ buffer: CVPixelBuffer,
    timestamp: CMTime,
    duration: CMTime,
    renderer: MavRenderer,
    history: MavBLCHistory
) async throws -> MavRenderedVideoFrame {
    var frame = MavImageFrame(
        pixelBuffer: buffer,
        timestamp: timestamp,
        duration: duration
    )
    frame.blcHistory = history
    let settings = MavBLCUniform(attackTime: 0.15, releaseTime: 0.30)
    let recipe = MavRenderRecipe(effects: [.blc(settings)])
    return try await renderer.renderVideoFrame(frame, recipe: recipe)
}
```

Keep these details in mind when debugging.

- For reproducible results, `await` frames in timestamp order. History uses the latest successful snapshot available at encoding time. The previous frame may still be on the GPU.
- Processing falls back to single-frame metering without a valid timestamp or history, with a `CGImage` input, or when exporting a still image.
- Step index, parameters, dimensions, crop, orientation, and device must match, and the time difference must satisfy `0 < Δt ≤ 1 s`. Updating the ROI every frame changes the parameters, which matters for tracking.
- Reset or replace the history when switching sources or seeking. Effective metering coverage below 128 writes a zero state directly and skips the normal release curve.

### Why independent tiles cause seams in large exports

Splitting an image into four tiles with the default `center = (0.5, 0.5)` creates four apparent subjects. Even with correctly mapped coordinates, each tile sees a different background and may compute a different EV, producing seams.

BLC needs full-image metering. For large exports, use a separate offscreen renderer with an appropriate working memory budget, subject to device memory and texture limits. A tiled implementation would first compute the shared statistics and low-resolution illumination in full-image coordinates. Each tile could then reuse the same `state` and `light` and apply the final correction in full-image coordinates.

## 8. Repeating the comparison

The original still-image experiment used an Apple M2 with Metal API Validation enabled, the sample app's `ImageProcessor`, and a Release build of the framework. The 1254 × 1254 `BacklitPortrait.png` input was rendered at full size. The experiment measured neither video response nor iPhone frame rates.

1. Load the photo once. Render a baseline with BLC `intensity` set to 0, then render again with the defaults.
2. Measure mean linear luminance in the face rectangle `x = 490..<770, y = 455..<725`. The origin is the top left. The right and bottom bounds are exclusive.
3. Match the face brightness with global exposure using `log₂(0.110629 / 0.056976) ≈ 0.9573`. Round to 0.96 EV and apply only `.exposure(ev: 0.96)` to the same input. Measure the face again to verify the match. Recalibrate if the face itself clips.
4. In the sky rectangle `x = 65..<235, y = 110..<400`, measure linear luminance and count pixels with all three channels at 255. An additional comparison found no differences between the baseline and BLC across all 1,140,145 pixels outside the default ellipse.

**Why decode 8-bit RGB before calculating EV?** Image output is sRGB-encoded. Divide each channel by 255, decode it using the formula below, compute weighted luminance, then average over the region. Averaging encoded values directly would change the result.

```text
linear = v / 12.92                      if v ≤ 0.04045
       = ((v + 0.055) / 1.055)^2.4     otherwise
```

The original PNG and sample app are not bundled. The following Swift example uses ImageIO and the public PrismFlow API directly. In a macOS app, call `try await comparePortrait(url)` with an upright, opaque sRGB image. The two rectangles match the original portrait. Adjust them in `probe` for other images and choose a face region with nonzero luminance. Exact pixel comparisons require the original lossless input.

```swift
import CoreGraphics
import Foundation
import ImageIO
import PrismFlow

struct Reading {
    let mean: Double
    let whiteCount: Int
}

func measure(_ image: CGImage, x: Range<Int>, y: Range<Int>) -> Reading {
    let w = image.width, h = image.height
    precondition(x.lowerBound >= 0 && y.lowerBound >= 0 && x.upperBound <= w && y.upperBound <= h)
    let context = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
    let lut = (0..<256).map { code -> Double in
        let v = Double(code) / 255.0
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }
    var sum = 0.0
    var white = 0
    for row in y {
        for col in x {
            let i = 4 * (row * w + col)
            let r = Int(bytes[i]), g = Int(bytes[i + 1]), b = Int(bytes[i + 2])
            sum += 0.2126 * lut[r] + 0.7152 * lut[g] + 0.0722 * lut[b]
            if r == 255 && g == 255 && b == 255 { white += 1 }
        }
    }
    return Reading(mean: sum / Double(x.count * y.count), whiteCount: white)
}

func probe(_ image: CGImage) -> (face: Reading, sky: Reading) {
    let face = measure(image, x: 490..<770, y: 455..<725)
    let sky = measure(image, x: 65..<235, y: 110..<400)
    return (face, sky)
}

func comparePortrait(_ url: URL) async throws {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        throw CocoaError(.fileReadCorruptFile)
    }
    let renderer = try MavRenderer()
    let frame = MavImageFrame(cgImage: image)
    func render(_ effect: MavFilterStep) async throws -> CGImage {
        try await renderer.renderImage(frame, recipe: MavRenderRecipe(effects: [effect]))
    }

    let base = try await render(.blc(.init(intensity: 0)))
    let blc = try await render(.blc())
    let baseline = probe(base).face.mean
    guard baseline > 0 else { throw MavError.render("The baseline face region has zero luminance.") }
    let ratio = probe(blc).face.mean / baseline
    let ev = Float((log2(ratio) * 100).rounded() / 100)
    let global = try await render(.exposure(ev: ev))

    for (name, image) in [("Zero", base), ("Global", global), ("BLC", blc)] {
        let stats = probe(image)
        print(name, stats.face.mean, stats.sky.mean, stats.sky.whiteCount)
    }
}
```

The three JPEGs in Figure 1 are for visual comparison. All measurements were taken before JPEG encoding. Use the original PNG and lossless renders for pixel checks, because JPEG compression changes values.

## 9. What to look for at the window

Examine the boundary between the face and the window. The upper-left sky helps establish that the subject is backlit. Shadows inside the ellipse receive compensation. Pixel luminance and the strongest color channel protect facial reflections. Near-black protection limits the gain on dark hair.

If a backlit portrait still looks too dark, check three things.

1. **Is the ellipse in the right place?** Check whether the subject region includes sky and whether the outer ring samples the bright background.
2. **How many stops remain available?** Check background luminance, highlight coverage, and Max EV. Raising Target Y has little effect once the cap applies.
3. **Does the area still contain recoverable detail?** Near-black protection deliberately limits gain. When the source has lost all tonal variation, raising the exposure may reveal only noise.

**Match face luminance first, then compare the regions that were already well exposed.** In this portrait, the clouds outside the window reveal what each method costs in highlight detail.

---

## Appendix · Complete Metal implementation

[MavBLC.metal](../PrismFlow/Shaders/MavBLC.metal) contains all four compute kernels and their helper functions. If you integrate them into your own pipeline, check the parameter layout, binding indices, and threadgroup sizes in section 6 against [MavBLCPass.swift](../PrismFlow/Operations/MavBLCPass.swift). The thresholds here reflect this implementation. Recalibrate them for other input color spaces and lighting conditions.

[blc-zero]: figures/blc-zero.jpg

[blc-global]: figures/blc-global.jpg

[blc-result]: figures/blc-result.jpg
