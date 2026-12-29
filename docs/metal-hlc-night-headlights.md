# Adaptive local highlight compression in Metal

**Why should a white pixel map to 0.86 in one neighborhood and 0.95 in another when both neighborhoods have exactly the same average luminance?**

Consider two white pixels. Each has 16 opaque neighbors distributed over two rings. All values below are linear luminance.

![Two neighborhoods with identical white centers. The left has 16 gray samples at 0.45. The right has an inner ring at 0.85 and an outer ring at 0.05.][hlc-rings]

*Figure 1. Both neighborhoods average 0.45. The circles show sample values. The output beneath each group uses the shader defaults.*

On the left, a bright point stands out against a gray background. On the right, the center belongs to a larger highlight. In both cases the center luminance `Y` is 1 and the local contrast `Y − L` is 0.55.

To retain detail inside broad highlights, we also need to know **how many neighboring samples are bright**.

PrismFlow's highlight compensation (HLC) kernel uses the mean to set the compression threshold and highlight coverage to choose the strength. We'll derive a curve with a continuous first derivative at the threshold, implement it in one Metal dispatch and compare its predictions with a night photograph.

## 1. Define the mapping for one pixel

Consider SDR input with linear luminance `Y(p) ∈ [0, 1]` at position `p`. The working space assigns 1 to reference white. We'll drop the position argument and use `B` for the base threshold. In RGB triples, B still denotes blue.

A local tone curve varies with position. Split the mapping into three controls.

```text
Yout = (1 − s) · Y + s · f(Y, T, k)
       original       compressed target

T    luminance where compression starts
s    effective strength at this position
k    curvature above the threshold
```

For a fixed neighborhood, the curve should meet four conditions.

| Constraint | Expression | Effect |
| --- | --- | --- |
| Preserve lower values | `Y ≤ T ⇒ f(Y) = Y` | Leaves shadows and ordinary midtones alone |
| Join smoothly | `f(T) = T, f′(T⁺) = 1` | Gradients cross the threshold with a continuous slope |
| Preserve ordering | `f′(Y) > 0` | Brighter points stay brighter on the same curve |
| Compress only the excess | `T ≤ f(Y) ≤ Y` for `Y > T` | Highlights stay at or above the knee |

The third condition holds for a single curve. Neighboring pixels may have different values of `T` and `s`, which can reverse a local contrast edge even when every individual curve increases strictly.

### 1.1 Measure luminance in linear light

The input is premultiplied linear sRGB in `RGBA16Float`. Read `(aR, aG, aB, a)`, divide RGB by alpha when `a > ε` and compute relative luminance.

```text
Y = max(0, 0.2126 R + 0.7152 G + 0.0722 B)
```

```metal
static inline float mav_hlc_luminance(float3 rgb) {
    constexpr float3 weights = float3(0.2126f, 0.7152f, 0.0722f);
    return max(dot(rgb, weights), 0.0f);
}
```

The default threshold of 0.65 in linear light corresponds to a neutral sRGB code of about 0.827, or 211 in eight bits. Testing encoded samples against the linear threshold would select a different range.

Saturated red `(1, 0, 0)` has luminance 0.2126, so it passes through by default. Use a separate test to detect clipping in individual channels.

### 1.2 Skip pixels below the base threshold

Because the local threshold always satisfies `T ≥ B`, pixels with `Y ≤ B` need no neighborhood reads. Check this at the start of the kernel.

```metal
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    float4 source = input.read(gid);
    float base = saturate(uniform.threshold);
    if (source.a <= 0.00001f ||
        base >= 1.0f ||
        uniform.intensity <= 0.0f ||
        uniform.compression <= 0.0f ||
        uniform.coverageEnd <= uniform.coverageStart) {
        output.write(source, gid);
        return;
    }
    float3 rgb = source.rgb / source.a;
    float y = mav_hlc_luminance(rgb);
    if (y <= base) {
        output.write(source, gid);
        return;
    }
```

Checking alpha before unpremultiplying prevents division by zero. This also bypasses invalid ranges. Each remaining candidate satisfies `Y > B ≥ 0`.

## 2. Estimate a distribution with 16 samples

### 2.1 Sample at two scales

Given the user's radius `r` and image dimensions `w` and `h`, compute the outer radius `R` in texture pixels. Take two samples in each of eight directions.

```text
R   = max(1, r · min(w, h) / 1080)
θⱼ  = j · π / 4                           j = 0, …, 7
uⱼ  = (cos θⱼ, sin θⱼ)
qᵢⱼ = p + ρᵢ · uⱼ                         ρᵢ ∈ { R/2, R }
```

Diagonal components use `1/√2 ≈ 0.707107`. A vector of `(1, 1)` would sample about 41% farther away on diagonals, turning each ring into a square.

Each ring contributes eight samples and, with opaque inputs away from borders, half of the weight. The outer ring has twice the circumference, so the estimate favors nearby pixels. Coverage describes these samples rather than the geometric area of a disk.

### 2.2 Track both the mean and the bright fraction

For each valid neighbor, unpremultiply, compute luminance `Yᵢ` and clamp it to [0, 1]. Denote alpha by `aᵢ` and total weight by `A = Σ aᵢ`.

```text
L = Σ(aᵢ · Yᵢ) / A
```

The mean loses the distribution in Figure 1. A simple supplement is the fraction of samples above the base threshold.

```text
C_hard = Σ(aᵢ · 1[Yᵢ > B]) / A
```

With 16 equal weights, a single sample crossing the threshold changes this estimate by 6.25 percentage points. That jump can produce flicker as a headlight moves across a video frame.

Replace the binary decision with a smooth cubic. After normalization to the unit interval, the unique cubic with endpoints 0 and 1 and zero slope at both ends is `3u² − 2u³`.

```text
S(a, b, x) = u²(3 − 2u)
u          = clamp((x − a) / (b − a), 0, 1)

E = min(B + 0.15, 1)
C = Σ[aᵢ · S(B, E, Yᵢ)] / A
```

At the default `B = 0.65`, samples of 0.65, 0.725 and 0.80 contribute 0, 0.5 and 1 respectively. The empirical transition width of 0.15 narrows as the threshold approaches white.

**Classify each sample before averaging.** Applying smoothstep to the mean would produce `S(0.65, 0.80, 0.45) = 0` in both neighborhoods, losing the distinction again.

Coverage also loses information. Uniform backgrounds of 0.05 and 0.60 both produce `C = 0` with the defaults, yet their means differ by 0.55.

### 2.3 Gather both statistics together in Metal

Each thread accumulates luminance, brightness membership and alpha in `sumY`, `sumBright` and `sumWeight`. Divide the first two by the third to obtain `localLuminance` and `coverage`.

```metal
struct MavHLCLocal {
    // Mean neighborhood luminance
    float localLuminance;
    // Local highlight coverage
    float coverage;
};
```

```metal
constant float2 mav_hlc_dirs[8] = {
    float2( 1.0f,       0.0f),
    float2( 0.707107f,  0.707107f),
    float2( 0.0f,       1.0f),
    float2(-0.707107f,  0.707107f),
    float2(-1.0f,       0.0f),
    float2(-0.707107f, -0.707107f),
    float2( 0.0f,      -1.0f),
    float2( 0.707107f, -0.707107f)
};

// MARK: - Local Statistics
// Gather mean luminance and highlight coverage together.
// The two statistics share the same samples.

static inline MavHLCLocal mav_hlc_local_statistics(texture2d<float, access::sample> input,
                                            uint2 gid, float radius, float threshold) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 size = float2(input.get_width(), input.get_height());
    float2 center = float2(gid) + 0.5f;
    float outer = max(1.0f, radius * min(size.x, size.y) / 1080.f);
    float brightEnd = min(threshold + 0.15f, 1.0f);
    float sumY = 0.0f;
    float sumBright = 0.0f;
    float sumWeight = 0.0f;
    for (uint ring = 0; ring < 2; ++ring) {
        float r = outer * (ring == 0 ? 0.5f : 1.0f);
        for (uint i = 0; i < 8; ++i) {
            float2 pos = mav_hlc_dirs[i] * r + center;
            if (any(pos < float2(0.5f)) ||
                any(pos > size - float2(0.5f))) {
                continue;
            }
            float2 uv = pos / size;
            float4 p = input.sample(s, uv, level(0));
            if (p.a <= 0.00001f) {
                continue;
            }
            float3 rgb = p.rgb / p.a;
            float y = saturate(mav_hlc_luminance(rgb));
            float bright = smoothstep(threshold, brightEnd, y);
            sumY += y * p.a;
            sumBright += bright * p.a;
            sumWeight += p.a;
        }
    }
    if (sumWeight <= 0.00001f) {
        return MavHLCLocal{1.0f, 1.0f};
    }
    float localLuminance = sumY / sumWeight;
    float coverage = sumBright / sumWeight;
    return MavHLCLocal{localLuminance, coverage};
}
```

**Interpolate premultiplied color first, then unpremultiply and weight.** Halfway between opaque white and transparent black, bilinear sampling returns `(0.5, 0.5, 0.5, 0.5)`. The sample is white with weight 0.5. Using 0.5 as its luminance would turn transparent edges gray.

Adding 0.5 to `gid` locates the pixel center. Divide by the texture size to normalize. Discard out-of-bounds samples and renormalize to avoid counting edge pixels repeatedly. With no valid samples, `(L, C) = (1, 1)` preserves the source.

Each candidate needs one center read and at most 16 bilinear samples in one dispatch. Caching, sampler implementation and the hardware determine the actual memory traffic.

## 3. Derive the adaptive threshold

### 3.1 Require both brightness and contrast

A candidate must exceed the absolute brightness threshold and stand out from its neighborhood by more than `δ`.

```text
Y > B                  absolute luminance
Y − L > δ              local contrast

Combining the tests gives
Y > max(B, L + δ)
T = max(B, L + δ)
```

The excess luminance `d` available to the compression curve is the smaller of the two margins, clamped at zero.

```text
d = max(0, Y − T)
  = max(0, min(Y − B, Y − L − δ))
```

For the default `B = 0.65` and `δ = 0.20`, the two margins are equal at `L = 0.45`.

- Below or at 0.45, the knee stays at 0.65 even as the background gets darker.
- Above 0.45, every 0.01 rise in the background raises the knee by 0.01.
- At or above 0.80, the knee reaches or exceeds reference white. No SDR pixel can pass the test.

```metal
static inline float mav_hlc_adaptive_threshold(float threshold, float localLuminance, float localContrast) {
    return max(threshold, localLuminance + localContrast);
}
```

```metal
    MavHLCLocal stats = mav_hlc_local_statistics(input, gid, uniform.radius, base);
    float t = mav_hlc_adaptive_threshold(base, stats.localLuminance, uniform.localContrast);
    if (y <= t || t >= 1.0f) {
        output.write(source, gid);
        return;
    }
```

Pass `stats.localLuminance` as the second argument. Passing center luminance `y` instead compiles but yields `T ≥ Y + δ ≥ Y`, bypassing every candidate. Test with a white point on a dark background. It should map to 0.86.

`localContrast` is a linear luminance difference. An exposure gain `g` scales the difference to `g(Y − L)` while `δ` stays fixed. Changing exposure can move a point across the boundary, so the order of exposure correction and HLC matters.

### 3.2 Convert coverage to a protection weight

The first smoothstep scores individual samples. A second smoothstep converts the combined coverage into the remaining fraction of compression strength.

```text
W(C) = 1 − S(C₀, C₁, C)
s    = I · W(C)
```

`I` is global intensity. The protection interval must satisfy `0 ≤ C₀ < C₁ ≤ 1`. A weight of 1 permits full strength and a weight of 0 fully protects the pixel.

```metal
static inline float mav_hlc_area_weight(float coverage, float start, float end) {
    return 1.0f - smoothstep(start, end, coverage);
}
```

The default interval is [0.20, 0.70]. Eight bright and eight dark samples on the right of Figure 1 give `C = 0.5`, so `u = (0.5 − 0.2) / 0.5 = 0.6`.

```text
W = 1 − 0.6² × (3 − 2 × 0.6) = 0.352
s = 0.8 × 0.352                = 0.2816
```

On the left, `C = 0` and strength stays at 0.8. **The two centers have the same knee but different effective strengths.**

The default weight curve has maximum absolute slope 3. One equally weighted sample moving across the entire transition changes the weight by at most `3/16 = 0.1875`.

## 4. Derive a soft knee

### 4.1 Design the curve on a unit interval

Keep the neighborhood fixed. For `T < Y ≤ 1`, define the excess `d = Y − T` and headroom `h = 1 − T`. Their ratio `x = d/h` normalizes the highlight interval to [0, 1].

Start with a rational function whose initial slope is 1 and whose slope decreases thereafter. Normalize the constant in the denominator to 1.

```text
φ(x) = (a·x + b) / (1 + k·x)

φ(0)  = 0  ⇒  b = 0
φ′(0) = 1  ⇒  a = 1
```

This gives `φ(x) = x / (1 + kx)` for `k ≥ 0`. Other curves also meet the constraints. This family needs one division and is easy to differentiate and invert.

Convert back to the original luminance range for the Metal implementation.

```text
f(Y, T, k) = T + h · φ(d/h)
           = T + h · (d/h) / (1 + k·d/h)
           = T + d·h / (h + k·d)
```

```metal
static inline float mav_hlc_compress(float y, float threshold, float compression) {
    if (y <= threshold || threshold >= 1.0f || compression <= 0.0f) {
        return y;
    }
    float d = y - threshold;
    float h = 1.0f - threshold;
    return threshold + (d * h) / (h + d * compression);
}
```

Below or at the knee, return the input. Above it, `h > 0`, `d > 0` and `k ≥ 0`, so `0 < h/(h + kd) ≤ 1`. Therefore `T ≤ f(Y) ≤ Y`. Setting `k = 0` gives the identity mapping.

### 4.2 Compute the luminance loss

Substitute this curve into the strength blend from Section 1. Write `F(Y) = Yout`. For `Y > T` the result simplifies to a subtraction.

```text
ΔY = Y − F(Y)
   = s · (Y − f(Y))
   = s · (d − d·h / (h + k·d))
   = s · k·d² / (h + k·d)

F(Y) = Y − s · k·d² / (h + k·d)
```

For `k·d ≪ h`, the loss is approximately `(s·k/h) d²`. The first-order gradient survives and compression begins at second order. Hard clipping at `T` would immediately lose `d` and force the right-hand slope to zero.

### 4.3 Equal white points can preserve different detail

Differentiate with `T` and `s` fixed. The slope tells us how much of a small input difference survives when two samples share a neighborhood.

```text
F′(Y)  = 1 − s + s / (1 + k·x)²
F″(Y) = −2s·k / [h · (1 + k·x)³]
```

For `0 ≤ s ≤ 1` and finite `k`, the slope stays in (0, 1]. It starts at 1 and decreases as luminance rises because the second derivative is nonpositive.

![Output luminance and slope at a fixed knee of 0.65. Two curves reach 0.86 at white with slopes of 0.40 and 0.52.][hlc-curve]

*Figure 2. All three curves start at T = 0.65. The blue and green curves meet at white, yet their slopes differ. The orange curve applies stronger compression.*

At white, `Y = 1` and `x = 1`.

```text
F(1)  = 1 − s · (1 − T) · k/(1 + k)
F′(1) = 1 − s + s/(1 + k)²
```

| T | k | s | White output F(1) | White slope F′(1) |
| ---: | ---: | ---: | ---: | ---: |
| 0.65 | 1 | 0.80 | 0.8600 | 0.4000 |
| 0.65 | 4 | 0.50 | 0.8600 | 0.5200 |
| 0.65 | 3 | 1.00 | 0.7375 | 0.0625 |

The first two settings both map white to 0.86. Near white, an input difference of 0.01 retains roughly 0.004 or 0.0052 respectively.

### 4.4 Solve for compression from a target white point

Let `P` be the desired white point and `q` the fraction of highlight headroom to remove.

```text
q = (1 − P) / (1 − T)
q = s · k / (1 + k)
k = q / (s − q)           for 0 ≤ q < s and T < 1
```

With `T = 0.65` and `s = 0.8`, targeting 0.86 yields `q = 0.4` and `k = 1`. Targeting 0.70 requires `q ≈ 0.857 > s`. Even as `k` approaches infinity, the lower limit is `1 − 0.8 × 0.35 = 0.72`.

When a light stays bright at maximum compression, check `T` and `W`. With `W = 0`, changing `k` has no effect. The original experiment also capped `k` at 4, narrowing the attainable range.

## 5. Apply the target luminance to RGB

Scaling all three channels by the same positive gain scales luminance by that factor.

```text
g = F(Y) / Y
  = [(1 − s)Y + s·f(Y)] / Y
  = (1 − s) + s·f(Y)/Y

(R′, G′, B′, a′) = (a·g·R, a·g·G, a·g·B, a)
```

```metal
    float areaWeight = mav_hlc_area_weight(stats.coverage, uniform.coverageStart, uniform.coverageEnd);
    float targetY = mav_hlc_compress(y, t, uniform.compression);
    float strength = uniform.intensity * areaWeight;
    float gain = mix(1.0f, targetY / y, strength);
    float3 compressed = rgb * gain;
    output.write(float4(compressed * source.a, source.a), gid);
```

The branch requires `Y > T ≥ 0`, so division is safe. The gain never exceeds 1. Applying it equally to all channels preserves their ratios before quantization and restores premultiplied output. Previously clipped channel ratios cannot be recovered.

Both centers in Figure 1 have `Y = 1` and `L = 0.45`. With `B = 0.65`, `δ = 0.20`, `k = 1` and `I = 0.8`, both have `T = 0.65` and a target of 0.825.

| Quantity | A · Uniform gray | B · Bright inner ring |
| --- | ---: | ---: |
| Highlight coverage C | 0 | 0.5 |
| Weight W | 1 | 0.352 |
| Effective strength s | 0.8 | 0.2816 |
| Luminance loss s × (1 − 0.825) | 0.14 | 0.04928 |
| **Output luminance** | **0.86000** | **0.95072** |

Forcing `W = 1` eliminates the 0.09072 difference. These two neighborhoods make a useful regression test for the coverage term.

## 6. Three effects to watch for in images

### 6.1 Larger highlights can be harder to suppress

Consider a solid white disk of radius `a` against a background of 0.05. Sample at the center with outer ring radius `R` and default parameters, ignoring interpolation exactly at the boundary.

| Disk size | Samples inside the disk | L | C | T | Center output |
| --- | --- | ---: | ---: | ---: | ---: |
| `a < R/2` | Neither ring | 0.050 | 0 | 0.650 | 0.86000 |
| `R/2 < a < R` | Inner ring | 0.525 | 0.5 | 0.725 | 0.96128 |
| `a > R` | Both rings | 1.000 | 1 | 1.200 | 1.00000 |

With both rings inside the disk, all 16 samples see white. They cannot distinguish a headlight from a white wall. Both rings clear the edge at the center only when `R > 2a`. Real lamps have irregular shapes and halos.

Near the edge, more samples hit dark surroundings. This can produce a dark rim even on a uniform disk. Hold luminance and intensity fixed and vary `R/a` to diagnose the effect before adjusting `k`.

### 6.2 Lowering the threshold can brighten the result

Set the center to 1, every neighbor to 0.62, `δ = 0.20`, `I = 0.8` and `k = 1`.

| Base B | Adaptive T | Brightness transition | C | W | Output |
| ---: | ---: | --- | ---: | ---: | ---: |
| 0.65 | 0.82 | 0.65–0.80 | 0 | 1 | 0.928 |
| 0.45 | 0.82 | 0.45–0.60 | 1 | 0 | 1.000 |

In both cases `L + δ` determines the knee. Lowering `B` makes every neighbor count as bright, triggering full protection.

The shader uses `threshold` for both center classification and neighborhood membership. If a product requires compression to increase monotonically as the base threshold decreases, give the neighborhood classifier an independent fixed threshold. The current kernel shares one value.

### 6.3 Increasing curves can still reverse a local edge

A white point on a dark background maps to 0.86. A center of 0.90 surrounded by samples at 0.80 sees `T = 1` and stays at 0.90. The brighter pixel ends up darker.

Section 4 held `T` and `s` fixed. Across a scan line, luminance, knee and strength all vary. Where differentiable, the chain rule along spatial coordinate `z` gives

```text
dF/dz = (∂F/∂Y) · dY/dz + (∂F/∂T) · dT/dz + (∂F/∂s) · ds/dz

∂F/∂T = s·k·d · [2h + (k − 1)d] / (h + k·d)²  ≥ 0
∂F/∂s = −k·d² / (h + k·d)                       ≤ 0
```

The last two terms can cancel or reverse the first. Inspect the threshold map `T(p)`, weight map `W(p)` and gain map `g(p)` independently. Ringing in the gain on a uniform patch points to neighborhood statistics or protection weights.

## 7. Test the model on headlights in the rain

![Three Metal exports, from left to right, show HLC off, the defaults and stronger compression. The middle row magnifies the lamp and the bottom row shows reflections.][night-hlc]

*Figure 3. [Photograph by Dohyuk You on Unsplash](https://unsplash.com/photos/car-headlights-illuminate-a-wet-road-at-night-zQ6-i4awhZ4). All three exports used the same 3000 × 4500 photo. The last two rows show matching regions at native resolution.*

**Metal exports** are eight-bit sRGB PNGs from the original experiment. **CPU estimates** decode the zero-strength PNG to linear light and reproduce the two rings, bilinear interpolation and formulas. These estimates start with quantized pixels. They cannot directly measure floating-point GPU intermediates.

### 7.1 Walk through one real pixel

At position `(1099, 2254)` in the left headlight, measured from the top left, the baseline luminance is 0.91192. A radius setting of 32 gives outer and inner radii of 88.89 and 44.44 pixels on this photo.

The table follows `mav_hlc_dirs`. Samples are shown to four decimal places. The calculation uses unrounded values.

| Ring | Right | Lower right | Down | Lower left | Left | Upper left | Up | Upper right |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Inner | 0.9476 | 0.9258 | 0.9307 | 0.9295 | 0.2774 | 0.9383 | 0.1502 | 0.4869 |
| Outer | 0.0816 | 0.9821 | 0.2167 | 0.1869 | 0.0843 | 0.0830 | 0.0537 | 0.0587 |

Five inner samples and one outer sample exceed 0.80. All others fall below 0.65, so none land in the transition.

```text
Y = 0.91192
L = mean of 16 samples                  ≈ 0.45835
C = 6 / 16                              = 0.37500
T = max(0.65, 0.45835 + 0.20)           ≈ 0.65835
W = 1 − smoothstep(0.20, 0.70, 0.375)  = 0.71825
s = 0.80 × 0.71825                      = 0.57460
d = Y − T                               ≈ 0.25357
h = 1 − T                               ≈ 0.34165
f = T + d·h / (h + d)                   ≈ 0.80390
g = (1 − s) + s·f/Y                     ≈ 0.93193

F = g·Y                                 ≈ 0.84985
```

The actual default export gives `Yout ≈ 0.84632` at this position, an absolute difference of about 0.00353. Determining the source of this difference would require access to the working texture before quantization.

### 7.2 Vary only the radius

Use two baseline rectangles with horizontal ranges `[970, 1260)` and `[1740, 2020)` and the same vertical range `[2150, 2350)`. Keep the 13,013 locations with baseline luminance `Y ≥ 0.90`. Fixing these coordinates prevents successfully compressed highlights from disappearing from the measurements.

Sweep the radius from 1 to 96 with `B = 0.65`, `δ = 0.20`, `I = 0.80`, `k = 1`, `C₀ = 0.20` and `C₁ = 0.70`. Measure how many points have a raised threshold or a reduced weight, and the change in mean luminance.

![Mean luminance reduction at selected radii. At radius 32, 9.1 percent have a raised threshold and 68.7 percent receive coverage protection.][hlc-sweep]

*Figure 4. Selected CPU estimates from the zero-strength PNG. The two protected groups may overlap. Reduction is 1 − mean(Yout) / mean(Y).*

The reduction rises from 0.88% at radius 8 to 3.14% at 16 and 10.15% at 32. Increasing the radius from 32 to 96 adds only about **0.69 percentage points**.

The partial derivatives in Section 6 explain the plateau. For fixed input, raising `T` cannot lower the output and raising `s` cannot increase it. The strongest possible settings are `T = B` and `W = 1`. In this sample that limits the mean reduction to 10.84%. Once the rings reach dark surroundings, a wider radius adds little.

### 7.3 Isolate each local test

At radius 32, force `T = B` to disable the local threshold or `W = 1` to disable coverage protection. Compare four CPU estimates at the same coordinates.

| Local threshold | Coverage protection | Mean output | Reduction |
| --- | --- | ---: | ---: |
| Off | Off | 0.83147 | 10.84% |
| On | Off | 0.83205 | 10.78% |
| Off | On | 0.83754 | 10.19% |
| On | On | 0.83795 | 10.15% |

Only 1,186 locations have `T > B`, while 8,944 have `W < 1`. In isolation the threshold reduces attenuation by about 0.06 percentage points and coverage protection by about 0.65. The groups overlap, so their effects do not add directly.

Judging solely by darkness would reward disabling both protection mechanisms. Inspect detail within broad highlights and spatial variation around their edges as well.

### 7.4 Why strong compression flattens the center

The three actual Metal exports share `C₀ = 0.20` and `C₁ = 0.70`. Standard deviation measures the spread of luminance at the same 13,013 positions.

| Export | B | δ | Radius | k | I | Mean luminance | Std. deviation | Reduction |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Off | 0.65 | 0.20 | 32 | 1 | 0 | 0.93258 | 0.0180 | — |
| Default | 0.65 | 0.20 | 32 | 1 | 0.8 | 0.83730 | 0.0113 | 10.22% |
| Strong | 0.50 | 0.15 | 96 | 3 | 1 | 0.61968 | 0.0023 | 33.55% |

The strong setting changes five parameters. Its maximum estimated `L` is about 0.1935, so `L + 0.15 < 0.50`. Maximum coverage is about 0.1887, below the start of protection at 0.20. **Every selected point follows the same curve** with `T = 0.50`, `s = 1` and `k = 3`.

Evaluate the curve at two nearby luminances.

```text
F(0.90) = 0.50 + 0.40 × 0.50 / (0.50 + 3 × 0.40) ≈ 0.61765
F(0.95) = 0.50 + 0.45 × 0.50 / (0.50 + 3 × 0.45) ≈ 0.62162
```

A difference of 0.05 shrinks to about 0.00397. For neutral gray, the eight-bit sRGB codes before rounding are about 206.07 and 206.65, less than one code apart. These two values round to adjacent levels, but smaller differences may disappear. The lower deviation is consistent with the flat lamp core. Deviation alone cannot measure spatial detail.

Scattered light around a lamp is a separate problem. In a simple additive model, `Yobserved = Yscene + Gscatter`. This kernel estimates a local distribution without separating the scattered component. Halo pixels with `Y ≤ B` or `Y − L ≤ δ` remain unchanged for any `k`.

When tuning HLC, check **the available excess `d`, the permitted strength `s` and the local slope `F′`**. If the lamp is unchanged, check the first two. If it turns into a gray patch, check the slope. A single-frame luminance mapping cannot recover detail clipped by capture or encoding.

---

## Shader and bindings

See the [complete Metal implementation](../PrismFlow/Shaders/MavHLC.metal) and [Swift pass](../PrismFlow/Operations/MavHLCPass.swift). Bind separate equal-size textures at `texture(0)` for input and `texture(1)` for output so neighboring threads never sample overwritten pixels. Bind the seven 32-bit floating-point fields in structure order at `buffer(0)`.

| Uniform field | Symbol | Default |
| --- | --- | ---: |
| `intensity` | I | 0.80 |
| `threshold` | B | 0.65 |
| `compression` | k | 1.00 |
| `localContrast` | δ | 0.20 |
| `radius` | r | 32 |
| `coverageStart` | C₀ | 0.20 |
| `coverageEnd` | C₁ | 0.70 |

[hlc-rings]: figures/hlc-rings.svg
[hlc-curve]: figures/hlc-curve.svg
[hlc-sweep]: figures/hlc-sweep.svg
[night-hlc]: figures/night-hlc.svg
