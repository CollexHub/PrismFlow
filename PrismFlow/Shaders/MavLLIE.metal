//
//  MavLLIE.metal
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/16.
//

#include <metal_stdlib>
using namespace metal;

// MARK: - LLIE (Low-Light Image Enhancement)

// This algorithm uses gamma correction to enhance low-light images.
//
// In night shots, dim interiors and underground parking garages,
// a nonlinear luminance curve reveals shadow detail while aiming to
// preserve the original colors, textures and highlight detail.
//
// Dark pixels receive a larger luminance gain
// than bright pixels.
//
//
// ============================================================
// 1. Gamma correction
// ============================================================
//
// Gamma correction maps input luminance to output luminance along a nonlinear curve.
//
// Transfer function
//
//     I_out = I_in ^ gamma
//
// Variables
//
//     I_in   is the input pixel's luminance, normalized to [0, 1].
//     I_out  is the output pixel's luminance.
//     gamma  is the exponent that determines the shape of the curve.
//
// Effect of gamma on brightness
//
//     0 < gamma < 1    brightens the image
//         gamma = 1    preserves the original brightness
//         gamma > 1    darkens the image
//
// LLIE generally uses gamma values in (0, 1].
//
// Example with gamma = 0.5
//
//     I_out = sqrt(I_in)
//
//     Input Y      Output Y     Gain
//     0.01         0.1000       10.00x
//     0.04         0.2000        5.00x
//     0.10         0.3162        3.16x
//     0.25         0.5000        2.00x
//     0.50         0.7071        1.41x
//     0.80         0.8944        1.12x
//     1.00         1.0000        1.00x
//
// Darker input pixels receive more relative gain.
// As input luminance increases, the gain approaches 1.
//
// Properties of the brightening curve
//
//     1. Pure black stays black.
//     2. Pure white stays white.
//     3. Shadows receive a strong boost.
//     4. Highlights change only slightly.
//     5. The mapping is continuous and monotonically increasing.
//
//
// ============================================================
// 2. Luminance gain
// ============================================================
//
// Gain is the ratio of output luminance to input luminance.
//
//     Gain = I_out / I_in
//
// Substitute the gamma correction formula.
//
//     Gain = (I_in ^ gamma) / I_in
//
// Simplify using the quotient rule for powers.
//
//     Gain = I_in ^ (gamma - 1)
//
// When 0 < gamma < 1, the exponent gamma - 1 is negative.
//
// Gain therefore increases as input luminance falls.
//
// This form gives the gain for each pixel directly
// and saves one explicit division.
//
// Clamp the base of the power function to a small positive minimum,
// epsilon, to avoid infinities or invalid values near zero.
//
//
// ============================================================
// 3. Luminance-based gamma correction
// ============================================================
//
// Applying gamma correction to each RGB channel independently gives the following equations.
//
//     R' = R ^ gamma
//     G' = G ^ gamma
//     B' = B ^ gamma
//
// The RGB components generally start at different values,
// so the nonlinear mapping gives them different gains.
//
// This changes the original channel ratios and can
// reduce saturation, alter skin tones or shift hues.
//
// LLIE applies gamma correction to luminance.
// It measures each pixel's luminance, computes a single gain
// and applies it to all three RGB channels.
//
//
// ------------------------------------------------------------
// 3.1 Pixel luminance
// ------------------------------------------------------------
//
// The input image uses linear sRGB.
//
// Compute relative luminance with the coefficients for the BT.709 / sRGB primaries.
//
//     Y = 0.2126 * R
//       + 0.7152 * G
//       + 0.0722 * B
//
// Variables
//
//     R is the red component.
//     G is the green component.
//     B is the blue component.
//     Y is the pixel's relative luminance.
//
// Green contributes the most to luminance, followed by red.
// Blue contributes the least.
//
//
// ------------------------------------------------------------
// 3.2 Gamma correction
// ------------------------------------------------------------
//
// Apply gamma correction to the pixel's luminance Y.
//
//     Y' = Y ^ gamma
//
// Variables
//
//     Y   is the original luminance.
//     Y'  is the target luminance after enhancement.
//
//
// ------------------------------------------------------------
// 3.3 Computing luminance gain
// ------------------------------------------------------------
//
// Compute the pixel's gain from its original and target luminance.
//
//     Gain = Y' / Y
//
// Set a lower bound on Y for numerical stability near zero.
//
//     epsilon = 0.00001
//     Y_safe  = max(Y, epsilon)
//
// Use the clamped luminance in the gain calculation.
//
//     Gain = (Y_safe ^ gamma) / Y_safe
//
// Equivalent expression
//
//     Gain = Y_safe ^ (gamma - 1)
//
//
// ------------------------------------------------------------
// 3.4 Color preservation
// ------------------------------------------------------------
//
// Apply the same luminance gain to all three RGB channels.
//
//     R' = R * Gain
//     G' = G * Gain
//     B' = B * Gain
//
// As long as no channel clips, the following relationship holds.
//
//     R' : G' : B' = R : G : B
//
// Preserving the original RGB ratios reduces color shifts
// as the image brightens.
//
//
// ============================================================
// 4. Maximum gain
// ============================================================
//
// As input luminance approaches zero, gamma correction can produce
// extremely high gain and amplify sensor noise in the shadows.
//
// Example with gamma = 0.5
//
//     Y = 0.0100    Gain = 10.00x
//     Y = 0.0010    Gain = 31.62x
//     Y = 0.0001    Gain = 100.0x
//
// Cap the luminance gain for each pixel.
//
//     Gain = clamp(Gain, 1.0, maxGain)
//
// Example
//
//     maxGain = 2.0    up to 1 EV
//     maxGain = 4.0    up to 2 EV
//     maxGain = 8.0    up to 3 EV
//
// Conversion between gain and exposure stops
//
//     Gain = 2 ^ EV
//     EV   = log2(Gain)
//
// The gain limit helps control noise amplification in shadows.
// It does not remove noise.
//
//
// ============================================================
// 5. Highlight protection
// ============================================================
//
// Gamma correction can brighten shadows, midtones and highlights alike.
//
// To limit changes to well-exposed areas and highlights,
// derive a shadow weight from the pixel's original luminance.
//
//     Weight = 1 - smoothstep(
//         highlightStart,
//         highlightEnd,
//         Y
//     )
//
// Variables
//
//     highlightStart  is the luminance at which enhancement starts to fade.
//     highlightEnd    is the luminance at which enhancement stops.
//
// For Y <= highlightStart
//
//     Weight = 1.0
//     Apply full enhancement.
//
// For highlightStart < Y < highlightEnd
//
//     0.0 < Weight < 1.0
//     Fade out the enhancement smoothly as luminance rises.
//
// For Y >= highlightEnd
//
//     Weight = 0.0
//     Keep the original luminance.
//
// Highlight protection limits how much LLIE brightens highlights.
// HLC handles highlight suppression separately.
//
//
// ============================================================
// 6. RGB channel protection
// ============================================================
//
// Luminance Y is a weighted sum of the RGB components.
// A saturated pixel can have low luminance
// even when one channel is near its maximum.
//
// Example
//
//     RGB = (0.90, 0.10, 0.05)
//
// Applying a gain of 2 gives the following result.
//
//     RGB' = (1.80, 0.20, 0.10)
//
// The red channel exceeds the SDR display range.
// Clipping it at output can distort the color.
//
// First, find the largest RGB component.
//
//     Peak = max(R, G, B)
//
// Compute the maximum gain that keeps the pixel in the SDR range.
//
//     ColorGain = 1.0 / max(Peak, epsilon)
//
// Use this limit to cap the actual gain.
//
//     Gain = min(Gain, max(1.0, ColorGain))
//
// RGB components that start in [0, 1] stay within
// the display range after enhancement.
//
//
// ============================================================
// 7. Enhancement intensity
// ============================================================
//
// The intensity parameter controls the overall strength of LLIE.
//
// The valid range is [0, 1].
//
//     intensity = 0.0    keep the original image
//     intensity = 0.5    apply half the enhancement
//     intensity = 1.0    apply the full enhancement
//
// Combine intensity with the highlight protection weight.
//
//     Strength = intensity * Weight
//
// Interpolate linearly to get the final luminance gain.
//
//     FinalGain = mix(1.0, Gain, Strength)
//
// Expanded form
//
//     FinalGain = 1.0 + (Gain - 1.0) * Strength
//
// Output color
//
//     RGB_out = RGB_in * FinalGain
//
//
// ============================================================
// 8. Premultiplied alpha
// ============================================================
//
// PrismFlow uses linear sRGB working textures
// with premultiplied alpha in RGBA16Float format.
//
// Premultiplication scales the RGB components by alpha.
//
//     RGB_premultiplied = RGB * Alpha
//
// Computing luminance from premultiplied RGB can
// misclassify translucent pixels as shadows.
//
// Recover the original color before measuring luminance.
//
//     RGB = RGB_premultiplied / Alpha
//
// Premultiply again after enhancement.
//
//     RGB_out = RGB_enhanced * Alpha
//
// Alpha stays unchanged throughout the process.
// Fully transparent pixels pass through unchanged.
//
//
// ============================================================
// 9. Processing pipeline
// ============================================================
//
//     Input Texture
//           |
//           v
//     Unpremultiply Alpha
//           |
//           v
//     Calculate Luminance
//           |
//           v
//     Gamma Correction
//           |
//           v
//     Calculate Gain
//           |
//           v
//     Maximum Gain Limitation
//           |
//           v
//     Highlight Protection
//           |
//           v
//     RGB Channel Protection
//           |
//           v
//     Intensity Adjustment
//           |
//           v
//     Premultiply Alpha
//           |
//           v
//     Output Texture
//
//
// ============================================================
// 10. Performance
// ============================================================
//
//     1. A single compute kernel handles the entire operation.
//     2. Each pixel requires one input texture read.
//     3. Each pixel requires one output texture write.
//     4. No intermediate textures are needed.
//     5. No neighboring pixels are sampled.
//     6. No luminance histogram is needed.
//     7. The kernel needs no frame history.
//     8. Pixels can be processed in parallel on the GPU.
//
// Time complexity is O(W * H).
// Each thread uses O(1) extra space.
//


// MARK: - LLIE uniforms
struct MavLLIEUniform {
    // Gamma exponent from 0.1 to 1.0. Defaults to 0.65.
    float gamma;
    // Overall enhancement intensity, 0.0 to 1.0
    float intensity;
    // Maximum luminance gain, at least 1.0
    float maxGain;
    // Luminance at which highlight protection begins
    float highlightStart;
    // Luminance at which highlight protection reaches full strength
    float highlightEnd;
};

// MARK: - Luminance calculation
// Compute relative luminance in linear sRGB.
// Y = 0.2126R + 0.7152G + 0.0722B
static inline float mav_llie_luminance(float3 rgb) {
    constexpr float3 weights = float3(0.2126f, 0.7152f, 0.0722f);
    return max(dot(rgb, weights), 0.0f);
}

// MARK: - Gamma gain
// Compute gain from the pixel's luminance and the gamma exponent.
// Gain = Y ^ (gamma - 1)
// Cap the gain in deep shadows to limit noise amplification.
static inline float mav_llie_gamma_gain(float luminance, float gamma, float maxGain) {
    constexpr float epslion = 0.00001f;
    float safeY = max(luminance, epslion);
    float exponent = clamp(gamma, 0.1f, 1.0f);
    float gain = pow(safeY, exponent - 1.0f);
    return clamp(gain, 1.0f, max(maxGain, 1.0f));
}

// MARK: - Highlight protection
// Derive the shadow weight from the pixel's luminance.
// The result lies in [0, 1].
// 1.0 applies full enhancement.
// 0.0 preserves the original luminance.
static inline float mav_llie_shadow_weight(float luminance, float highlightStart, float highlightEnd) {
    float start = clamp(highlightStart, 0.0f, 0.999f);
    float end = clamp(highlightEnd, start + 0.001f, 1.0f);
    return 1 - smoothstep(start, end, luminance);
}

// MARK: - RGB channel protection
// Use the largest RGB component to bound the pixel's gain.
// This keeps the gain from pushing channels outside the SDR display range.
static inline float mav_llie_protect_color(float3 rgb, float gain) {
    constexpr float epslion = 0.00001f;
    float peak = max(rgb.r, max(rgb.g, rgb.b));
    float limit = 1.0f / max(peak, epslion);
    return min(gain, max(limit, 1.0f));
}

// MARK: - LLIE pixel processing
// Enhance low-light pixels using gamma correction.
// Input and output both use straight linear RGB.
static inline float3 mav_llie_enhance(float3 rgb, constant MavLLIEUniform &uniform) {
    float luminance = mav_llie_luminance(rgb);
    float gain = mav_llie_gamma_gain(luminance, uniform.gamma, uniform.maxGain);
    float weight = mav_llie_shadow_weight(luminance, uniform.highlightStart, uniform.highlightEnd);
    gain = mav_llie_protect_color(rgb, gain);
    float strength = saturate(uniform.intensity) * weight;
    float finalGain = mix(1.0f, gain, strength);
    return rgb * finalGain;
}

// MARK: - LLIE Compute Kernel
kernel void mav_llie(texture2d<float, access::read> input [[texture(0)]],
                     texture2d<float, access::write> output [[texture(1)]],
                     constant MavLLIEUniform &uniform [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    float4 source = input.read(gid);
    if (source.a <= 0.00001f || uniform.intensity <= 0.0f || uniform.gamma >= 1.0f || uniform.maxGain <= 1.0f) {
        output.write(source, gid);
        return;
    }
    float3 rgb = source.rgb / source.a;
    float3 enhanced = mav_llie_enhance(rgb, uniform);
    float4 result = float4(enhanced * source.a, source.a);
    output.write(result, gid);
}
