#include <metal_stdlib>
using namespace metal;

// ============================================================================
//  Prism Tone Mapping v1.1.0 — Faithful Metal Shading Language Port
//  Ported 1:1 from prism_standalone.hlsl v1.1.0 (Copyright (c) 2026 OopyDoopy, MIT)
//  RenoDX helpers (Copyright (c) 2025-2026 Carlos Lopez Jr., MIT)
// ============================================================================

// Mode values match the Swift enums in PrismConfig.swift:
//   contrast function: 0 = anchored, 1 = pow
//   shoulder:          0 = C-infinity rolloff, 1 = C-infinity Reinhard
//   gamut target:      0 = off, 1 = BT.709, 2 = Display P3, 3 = BT.2020
//   input gamut:       0 = off, 1 = CIE locus, 2 = BT.709, 3 = Display P3, 4 = BT.2020
constant int CONTRAST_FUNCTION_POW = 1;
constant int SHOULDER_CINFINITY_REINHARD = 1;
constant int GAMUT_TARGET_OFF = 0;
constant int GAMUT_TARGET_BT709 = 1;
constant int GAMUT_TARGET_P3 = 2;
constant int GAMUT_TARGET_BT2020 = 3;
constant int INPUT_GAMUT_OFF = 0;
constant int INPUT_GAMUT_CIE_LOCUS = 1;
constant int INPUT_GAMUT_BT709 = 2;

// Helper to construct column-major Metal float3x3 from row-major HLSL entries
// so that `M * v` in MSL is mathematically identical to `mul(M, v)` in HLSL.
static inline float3x3 makeRowMajor3x3(
    float r0c0, float r0c1, float r0c2,
    float r1c0, float r1c1, float r1c2,
    float r2c0, float r2c1, float r2c2
) {
    return float3x3(
        float3(r0c0, r1c0, r2c0),
        float3(r0c1, r1c1, r2c1),
        float3(r0c2, r1c2, r2c2)
    );
}

// Uniform layout matching Swift `PrismUniforms` byte-for-byte.
struct PrismUniforms {
    float4 insetCol0;
    float4 insetCol1;
    float4 insetCol2;

    float4 outsetCol0;
    float4 outsetCol1;
    float4 outsetCol2;

    float4 yWeights;      // xyz = y_weights, w = exposureMultiplier
    float4 anchorAndPeak; // x = anchor_in, y = anchor_out, z = tone_map_peak, w = tone_map_white_clip
    float4 toneParams0;   // x = contrast, y = deep_shadow, z = highlight_definition, w = shadow_softness
    float4 toneParams1;   // x = highlight_intensity, y = shadow_brightness, z = compression_strength, w = attenuation (already resolved into inset, outset, and y_weights on the CPU)
    float4 chromaParams;  // x = saturation, y = highlight_saturation, z = splitPosition, w = displayHeadroom
    int4   modes;         // x = contrast_function, y = shoulder_mode, z = output_gamut_mode, w = input_gamut_mode
    int4   flags;         // x = gamut_expansion_guard, y = outputTransferMode (0=linear,1=gamma22,2=sRGB), z = gamutWarning, w = sdrPreviewClip

    float4 wbCol0;        // white balance trim (linear BT.709 -> linear BT.709), applied before exposure
    float4 wbCol1;
    float4 wbCol2;
};

// White balance trim followed by the exposure multiplier. Shared by export and preview.
static inline float3 applyWhiteBalanceAndExposure(float3 linear709, constant PrismUniforms& u) {
    const float3x3 wbMatrix = float3x3(u.wbCol0.xyz, u.wbCol1.xyz, u.wbCol2.xyz);
    return (wbMatrix * linear709) * u.yWeights.w;
}

struct PrismConfig {
    float tone_map_peak;
    float3 anchor_in;
    float3 anchor_out;
    float3x3 inset_matrix;
    float3x3 outset_matrix;
    float3 y_weights;
    float cinfinite_rolloff_compression_strength;
    int contrast_function;
    float highlight_intensity;
    float shadow_brightness;
    float contrast;
    float saturation;
    float highlight_saturation;
    float attenuation;
    float deep_shadow;
    float highlight_definition;
    float shadow_softness;
    int output_gamut_mode;
    float tone_map_white_clip;
    int shoulder_mode;
    bool gamut_expansion_guard;
    int input_gamut_mode;
};

static inline PrismConfig unpackConfig(constant PrismUniforms& u) {
    PrismConfig cfg;
    cfg.tone_map_peak = u.anchorAndPeak.z;
    cfg.anchor_in = float3(u.anchorAndPeak.x);
    cfg.anchor_out = float3(u.anchorAndPeak.y);
    cfg.inset_matrix = float3x3(u.insetCol0.xyz, u.insetCol1.xyz, u.insetCol2.xyz);
    cfg.outset_matrix = float3x3(u.outsetCol0.xyz, u.outsetCol1.xyz, u.outsetCol2.xyz);
    cfg.y_weights = u.yWeights.xyz;
    cfg.cinfinite_rolloff_compression_strength = u.toneParams1.z;
    cfg.contrast_function = u.modes.x;
    cfg.highlight_intensity = u.toneParams1.x;
    cfg.shadow_brightness = u.toneParams1.y;
    cfg.contrast = u.toneParams0.x;
    cfg.saturation = u.chromaParams.x;
    cfg.highlight_saturation = u.chromaParams.y;
    cfg.attenuation = u.toneParams1.w;
    cfg.deep_shadow = u.toneParams0.y;
    cfg.highlight_definition = u.toneParams0.z;
    cfg.shadow_softness = u.toneParams0.w;
    cfg.output_gamut_mode = u.modes.z;
    cfg.tone_map_white_clip = u.anchorAndPeak.w;
    cfg.shoulder_mode = u.modes.y;
    cfg.gamut_expansion_guard = (u.flags.x != 0);
    cfg.input_gamut_mode = u.modes.w;
    return cfg;
}

// MARK: - RenoDX Helpers

static inline float zeroNaN1(float v) { return isnan(v) ? 0.0f : v; }

static inline float3 zeroNaN3(float3 v) {
    return float3(zeroNaN1(v.x), zeroNaN1(v.y), zeroNaN1(v.z));
}

static inline float neutwo(float x, float peak) {
    return (peak * x) * rsqrt(fma(x, x, peak * peak));
}

// MARK: - Gamut Matrices (exact prism_standalone.hlsl values)

static inline float3 bt709ToGamutTarget(float3 color, int mode) {
    if (mode == GAMUT_TARGET_P3) {
        const float3x3 m = makeRowMajor3x3(
            0.822462f, 0.177538f, 0.0f,
            0.033194f, 0.966806f, 0.0f,
            0.017083f, 0.072397f, 0.910520f
        );
        return m * color;
    }
    if (mode == GAMUT_TARGET_BT2020) {
        const float3x3 m = makeRowMajor3x3(
            0.627404f, 0.329283f, 0.043313f,
            0.069097f, 0.919540f, 0.011363f,
            0.016391f, 0.088013f, 0.895595f
        );
        return m * color;
    }
    return color;
}

static inline float3 gamutTargetToBT709(float3 color, int mode) {
    if (mode == GAMUT_TARGET_P3) {
        const float3x3 m = makeRowMajor3x3(
             1.224940f, -0.224940f, 0.0f,
            -0.042057f,  1.042057f, 0.0f,
            -0.019638f, -0.078636f, 1.098274f
        );
        return m * color;
    }
    if (mode == GAMUT_TARGET_BT2020) {
        const float3x3 m = makeRowMajor3x3(
             1.660491f, -0.587641f, -0.072850f,
            -0.124550f,  1.132900f, -0.008349f,
            -0.018151f, -0.100579f,  1.118730f
        );
        return m * color;
    }
    return color;
}

// MARK: - Prism Core Math

static inline float computeCInfinityTransition(float position) {
    position = saturate(position);
    if (position <= 0.0f) return 0.0f;
    if (position >= 1.0f) return 1.0f;
    return 1.0f / (1.0f + exp2((1.0f - 2.0f * position) / (position * (1.0f - position))));
}

static inline float xyzY(float3 color, thread const PrismConfig& config) {
    return dot(color, config.y_weights);
}

static inline float3 yNeutral(float y, thread const PrismConfig& config) {
    const float neutral = y / dot(config.y_weights, float3(1.0f));
    return float3(neutral);
}

static inline float3 applyYChromaScale(float3 color, float chroma_scale, thread const PrismConfig& config) {
    const float y = xyzY(color, config);
    const float3 neutral = yNeutral(y, config);
    const float3 direction = color - neutral;

    if (chroma_scale > 1.0f && all(neutral >= float3(0.0f))) {
        float boundary = 1e30f;
        for (int i = 0; i < 3; ++i) {
            if (direction[i] < 0.0f) {
                boundary = min(boundary, neutral[i] / -direction[i]);
            }
        }
        if (boundary < 1e29f) {
            const float headroom = max(boundary - 1.0f, 0.0f);
            chroma_scale = 1.0f + (headroom > 0.0f ? neutwo(chroma_scale - 1.0f, headroom) : 0.0f);
        }
    }

    if (chroma_scale > 1.0f && config.output_gamut_mode != GAMUT_TARGET_OFF) {
        const float peak = max(config.tone_map_peak, 1e-6f);
        const float3 origin = bt709ToGamutTarget(config.outset_matrix * neutral, config.output_gamut_mode);
        const float3 delta = bt709ToGamutTarget(config.outset_matrix * direction, config.output_gamut_mode);
        if (all(origin >= float3(0.0f))) {
            float boundary = 1e30f;
            for (int i = 0; i < 3; ++i) {
                if (delta[i] < 0.0f) {
                    boundary = min(boundary, origin[i] / -delta[i]);
                } else if (delta[i] > 0.0f) {
                    boundary = min(boundary, max(peak - origin[i], 0.0f) / delta[i]);
                }
            }
            chroma_scale = min(chroma_scale, max(1.0f, boundary));
        }
    }

    return fma(direction, float3(chroma_scale), neutral);
}

// Per-channel scalar tonal grading (safe against fast-math 0/0 singularities)
static inline float applyAnchoredTonalGradingScalar(
    float x,
    float anchor_in,
    float anchor_out,
    float contrast,
    float deep_shadow,
    float highlight_definition,
    float shadow_softness,
    float highlight_intensity,
    float shadow_brightness,
    int contrast_function
) {
    if (contrast == 1.0f
        && deep_shadow == 0.0f
        && highlight_definition == 1.0f
        && shadow_softness == 1.0f
        && highlight_intensity == 1.0f
        && shadow_brightness == 1.0f
        && anchor_in == anchor_out) {
        return x;
    }

    const float ax = abs(x);
    if (ax == 0.0f) return 0.0f;

    const float E = 1e-9f;
    const float normalized = max(ax / max(anchor_in, 1e-6f), E);
    float contrasted = normalized;

    if (contrast_function == CONTRAST_FUNCTION_POW) {
        float exponent = max(contrast, 0.0f);
        if (deep_shadow > 0.0f) {
            float shadow_distance = saturate(1.0f - normalized);
            float flat_shadow_weight = (shadow_distance > 0.0f) ? exp2(-normalized / shadow_distance) : 0.0f;
            exponent *= fma(flat_shadow_weight, deep_shadow / (normalized + deep_shadow), 1.0f);
        }
        contrasted = pow(max(normalized, 1e-30f), exponent);
    } else {
        if (contrast != 1.0f || deep_shadow > 0.0f) {
            float exponent = contrast;
            if (deep_shadow > 0.0f) {
                float shadow_distance = saturate(1.0f - normalized);
                float flat_shadow_weight = (shadow_distance > 0.0f) ? exp2(-normalized / shadow_distance) : 0.0f;
                exponent *= fma(flat_shadow_weight, deep_shadow / (normalized + deep_shadow), 1.0f);
            }
            float input_stops = log2(normalized);
            float highlight_stops = max(input_stops, 0.0f);
            float output_highlight_stops = highlight_stops;
            if (contrast != 1.0f) {
                float disp = (contrast - 1.0f) * highlight_stops;
                float mag = abs(disp);
                if (mag > 0.0f) {
                    output_highlight_stops += disp / fma(mag, exp2(-1.0f / mag), 1.0f);
                }
            }
            contrasted = exp2(fma(exponent, min(input_stops, 0.0f), output_highlight_stops));
        }
    }

    if (highlight_definition != 1.0f) {
        float hd = max(contrasted - 1.0f, 0.0f);
        if (hd > 0.0f) {
            float hd2 = hd * hd;
            float flat_hd = (1.0f + hd2) * exp2(-1.0f / max(hd2, E));
            contrasted += hd * (pow(1.0f + flat_hd, 0.5f * (highlight_definition - 1.0f)) - 1.0f);
        }
    }

    if (shadow_softness != 1.0f) {
        float sd = saturate(1.0f - contrasted);
        if (sd > 0.0f) {
            float sd2 = sd * sd;
            float flat_sd = sd2 * sd * exp2(1.0f - 1.0f / max(sd2, E));
            contrasted *= pow(1.0f + flat_sd, shadow_softness - 1.0f);
        }
    }

    if (highlight_intensity != 1.0f || shadow_brightness != 1.0f) {
        float tonal_stops = log2(max(contrasted, E));
        float tonal_displacement = 0.0f;
        if (highlight_intensity != 1.0f) {
            float ha = highlight_intensity - 1.0f;
            float hd = ha * fma(1.5f, abs(ha), 0.5f);
            float hw = computeCInfinityTransition((tonal_stops - 1.0f) / 7.0f);
            tonal_displacement = fma(hd, hw, tonal_displacement);
        }
        if (shadow_brightness != 1.0f) {
            float sa = shadow_brightness - 1.0f;
            float sd = sa * fma(1.5f, abs(sa), 0.5f);
            float sw = computeCInfinityTransition((-1.0f - tonal_stops) / 7.0f);
            tonal_displacement = fma(sd, sw, tonal_displacement);
        }
        contrasted *= exp2(tonal_displacement);
    }

    return sign(x) * contrasted * anchor_out;
}

static inline float3 applyTonalGradingRaw(float3 color, thread const PrismConfig& config) {
    return float3(
        applyAnchoredTonalGradingScalar(color.x, config.anchor_in.x, config.anchor_out.x, config.contrast, config.deep_shadow, config.highlight_definition, config.shadow_softness, config.highlight_intensity, config.shadow_brightness, config.contrast_function),
        applyAnchoredTonalGradingScalar(color.y, config.anchor_in.y, config.anchor_out.y, config.contrast, config.deep_shadow, config.highlight_definition, config.shadow_softness, config.highlight_intensity, config.shadow_brightness, config.contrast_function),
        applyAnchoredTonalGradingScalar(color.z, config.anchor_in.z, config.anchor_out.z, config.contrast, config.deep_shadow, config.highlight_definition, config.shadow_softness, config.highlight_intensity, config.shadow_brightness, config.contrast_function)
    );
}

static inline float applyAnchoredCInfinityShoulder(float color, float peak, float anchor, float compression_strength, float white_clip) {
    const float magnitude = abs(color);
    peak = max(peak, anchor + 1e-6f);
    const float clip = max(white_clip, peak + max(peak * 1e-6f, 1e-6f));
    if (magnitude <= anchor) return color;
    if (magnitude >= clip) return sign(color) * peak;
    const float shoulder_range = peak - anchor;
    const float clip_range = clip - anchor;
    const float distance = magnitude - anchor;
    const float inverse_position = shoulder_range * (clip_range - distance) / ((clip - peak) * distance);
    const float weight = exp2(-inverse_position / max(compression_strength, 1.0f));
    const float denominator = weight + inverse_position;
    const float transition = denominator > 0.0f ? (distance / clip_range) * (weight / denominator) : 1.0f;
    return sign(color) * fma(peak - clip, transition, magnitude);
}

static inline float applyReinhardCInfinityShoulder(float color, float peak, float anchor, float white_clip) {
    const float magnitude = abs(color);
    peak = max(peak, anchor + 1e-6f);
    const float clip = max(white_clip, peak + max(peak * 1e-6f, 1e-6f));
    if (magnitude <= anchor) return color;
    if (magnitude >= clip) return sign(color) * peak;
    const float range = peak - anchor;
    const float length = clip - anchor;
    const float distance = magnitude - anchor;
    const float t = distance / length;
    const float q = log(2.0f) * (2.0f * t - 1.0f) / (t * (1.0f - t));
    const float log_warp = log(distance / range) + max(q, 0.0f) + log(1.0f + exp(-abs(q)));
    const float log_base = max(log_warp, 0.0f) + log(1.0f + exp(-abs(log_warp)));
    const float reinhard = range * (1.0f - exp(-log_base));
    const float start_position = distance / min(range / 16.0f, length * 0.25f);
    const float start = start_position >= 1.0f ? 1.0f : computeCInfinityTransition(start_position);
    return sign(color) * (anchor + mix(distance, reinhard, start));
}

static inline float3 applyShoulder(float3 color, thread const PrismConfig& config) {
    if (config.shoulder_mode == SHOULDER_CINFINITY_REINHARD) {
        return float3(
            applyReinhardCInfinityShoulder(color.x, config.tone_map_peak, config.anchor_out.x, config.tone_map_white_clip),
            applyReinhardCInfinityShoulder(color.y, config.tone_map_peak, config.anchor_out.y, config.tone_map_white_clip),
            applyReinhardCInfinityShoulder(color.z, config.tone_map_peak, config.anchor_out.z, config.tone_map_white_clip)
        );
    }
    return float3(
        applyAnchoredCInfinityShoulder(color.x, config.tone_map_peak, config.anchor_out.x, config.cinfinite_rolloff_compression_strength, config.tone_map_white_clip),
        applyAnchoredCInfinityShoulder(color.y, config.tone_map_peak, config.anchor_out.y, config.cinfinite_rolloff_compression_strength, config.tone_map_white_clip),
        applyAnchoredCInfinityShoulder(color.z, config.tone_map_peak, config.anchor_out.z, config.cinfinite_rolloff_compression_strength, config.tone_map_white_clip)
    );
}

static inline float computePrismYHighlightRolloff(float3 color, thread const PrismConfig& config) {
    const float onset_offset = 0.75f;
    const float luminance = max(0.0f, xyzY(color, config));
    const float anchor_luminance = max(xyzY(config.anchor_in, config), 0.000001f);
    const float relative_luminance = max(luminance / anchor_luminance, exp2(-onset_offset));
    const float position = saturate((log2(relative_luminance) + onset_offset) / (2.75f * log2(10.0f) + onset_offset));
    return position * position * position * fma(position, fma(6.0f, position, -15.0f), 10.0f);
}

static inline float computeHighlightSaturationScale(float highlight_rolloff, thread const PrismConfig& config) {
    const float highlight_weight = highlight_rolloff * highlight_rolloff * fma(0.5f, highlight_rolloff, 0.5f);
    return fma(config.highlight_saturation - 1.0f, highlight_weight * (2.0f / 3.0f), 1.0f);
}

static inline float3 applyChromaGrading(float3 color, float highlight_rolloff, thread const PrismConfig& config) {
    const float amount = config.saturation * computeHighlightSaturationScale(highlight_rolloff, config);
    if (abs(amount - 1.0f) <= 1e-5f) return color;
    return applyYChromaScale(color, amount, config);
}

static inline float gamutSmoothUnitLimit(float demand) {
    const float sharpness = 16.0f;
    // Cancellation-free equivalent of (1 - log2(1 + exp2(sharpness)) / sharpness)
    const float zero_offset = -log2(1.0f + exp2(-sharpness)) / sharpness;
    float near_zero = 0.0f;
    if (!(demand >= 1e-3f)) {
        const float origin_slope = 1.0f / (1.0f + exp2(-sharpness));
        near_zero = demand * origin_slope
            * (1.0f - 0.5f * sharpness * log(2.0f) * (1.0f - origin_slope) * demand)
            / (1.0f - zero_offset);
        if (demand <= 1e-4f) return near_zero;
    }
    const float limited = 1.0f - log2(1.0f + exp2(sharpness * (1.0f - demand))) / sharpness;
    const float mapped_demand = (limited - zero_offset) / (1.0f - zero_offset);
    if (demand >= 1e-3f) return mapped_demand;
    const float transition_position = (demand - 1e-4f) / 9e-4f;
    const float transition = 1.0f / (1.0f + exp2((1.0f - 2.0f * transition_position) / (transition_position * (1.0f - transition_position))));
    return mix(near_zero, mapped_demand, transition);
}

static inline float3 applyGamutExpansionGuard(float3 target_rgb, float3 reference_lum, thread const PrismConfig& config) {
    if (!config.gamut_expansion_guard) return target_rgb;
    const float3 origin = bt709ToGamutTarget(config.outset_matrix * reference_lum, config.output_gamut_mode);
    const float3 delta = bt709ToGamutTarget(config.outset_matrix * (target_rgb - reference_lum), config.output_gamut_mode);
    const float floor_eps = max(max(origin.x, max(origin.y, origin.z)), 1e-6f) * 1e-5f;
    float demand = 0.0f;
    for (int i = 0; i < 3; ++i) {
        if (delta[i] < 0.0f) {
            demand = max(demand, -delta[i] / (max(origin[i], 0.0f) + floor_eps));
        }
    }
    if (demand <= 0.0f) return target_rgb;
    return mix(reference_lum, target_rgb, gamutSmoothUnitLimit(demand) / demand);
}

static inline float3 applyWithShoulder(float3 color, thread const PrismConfig& config) {
    const float highlight_rolloff = computePrismYHighlightRolloff(color, config);
    const float3 shouldered_rgb = applyShoulder(applyTonalGradingRaw(color, config), config);
    float3 guarded = shouldered_rgb;
    if (config.gamut_expansion_guard) {
        const float y = xyzY(color, config);
        if (y > 1e-9f) {
            const float3 graded_lum = color * (applyTonalGradingRaw(float3(y), config).x / y);
            guarded = applyGamutExpansionGuard(shouldered_rgb, applyShoulder(graded_lum, config), config);
        }
    }
    return applyChromaGrading(guarded, highlight_rolloff, config);
}

constant float3 kCieLocusNormals[25] = {
    float3( 1.07748291f,  0.00981379f, -0.03114051f),
    float3( 1.09810637f,  0.07527688f, -0.10924910f),
    float3( 1.03502796f,  0.18294270f, -0.15305999f),
    float3( 0.91046561f,  0.30881498f, -0.15992946f),
    float3( 0.79799822f,  0.40449214f, -0.14962868f),
    float3( 0.67213360f,  0.50864204f, -0.13541560f),
    float3( 0.56187122f,  0.59593166f, -0.11933756f),
    float3( 0.56148962f,  0.59622233f, -0.11927142f),
    float3( 0.40781343f,  0.70961735f, -0.08927537f),
    float3( 0.06267833f,  0.96111680f, -0.01899789f),
    float3(-0.33196076f,  1.24711291f,  0.06280766f),
    float3(-0.49225580f,  1.36321273f,  0.09609657f),
    float3( 0.00000000f,  0.00000000f,  0.91822495f),
    float3( 0.00121746f, -0.00295193f,  0.91987297f),
    float3( 0.00124048f, -0.00298315f,  0.91988155f),
    float3( 0.00759785f, -0.00807105f,  0.91900510f),
    float3( 0.02801644f, -0.02024436f,  0.91236298f),
    float3( 0.08454220f, -0.04463241f,  0.88542483f),
    float3( 0.18201353f, -0.07304266f,  0.82644545f),
    float3( 0.26849517f, -0.08896964f,  0.76559467f),
    float3( 0.31617891f, -0.09642303f,  0.73082342f),
    float3( 0.47086232f, -0.10889139f,  0.60727496f),
    float3( 0.70881399f, -0.10701674f,  0.39788549f),
    float3( 0.90426687f, -0.08060544f,  0.20305594f),
    float3( 1.02142474f, -0.03845388f,  0.06210386f)
};

static inline float3 conditionInputGamut(float3 bt709, thread const PrismConfig& config) {
    if (config.input_gamut_mode == INPUT_GAMUT_OFF) return bt709;
    const float3 kBT709Y = float3(0.2126390059f, 0.7151686788f, 0.0721923154f);
    const float y = dot(bt709, kBT709Y);
    if (y <= 0.0f) return float3(0.0f);

    if (config.input_gamut_mode == INPUT_GAMUT_CIE_LOCUS) {
        const float3x3 kBT709ToXYZ = makeRowMajor3x3(
            0.4123907993f, 0.3575843394f, 0.1804807884f,
            0.2126390059f, 0.7151686788f, 0.0721923154f,
            0.0193308187f, 0.1191947798f, 0.9505321522f
        );
        const float3 xyz = kBT709ToXYZ * bt709;
        float t = 1.0f;
        for (int i = 0; i < 25; ++i) {
            const float d = dot(kCieLocusNormals[i], xyz);
            if (d < 0.0f) {
                t = min(t, y / (y - d));
            }
        }
        return mix(float3(y), bt709, t);
    }

    const int target_mode = config.input_gamut_mode - INPUT_GAMUT_BT709 + GAMUT_TARGET_BT709;
    const float3 clamped = gamutTargetToBT709(max(bt709ToGamutTarget(bt709, target_mode), float3(0.0f)), target_mode);
    const float y_clamped = dot(clamped, kBT709Y);
    return y_clamped > 0.0f ? clamped * (y / y_clamped) : float3(0.0f);
}

static inline float3 prismBT709(float3 bt709, thread const PrismConfig& config) {
    bt709 = conditionInputGamut(bt709, config);
    float3 color = config.inset_matrix * bt709;
    color = applyWithShoulder(color, config);
    const float3 bt709_output = config.outset_matrix * color;
    if (config.output_gamut_mode == GAMUT_TARGET_OFF) return zeroNaN3(bt709_output);
    const float3 target = bt709ToGamutTarget(bt709_output, config.output_gamut_mode);
    const float3 output709 = gamutTargetToBT709(clamp(target, float3(0.0f), float3(max(config.tone_map_peak, 1e-6f))), config.output_gamut_mode);
    return zeroNaN3(output709);
}

// MARK: - Transfer Functions

static inline float3 encodeGamma22(float3 c) {
    c = max(c, float3(0.0f));
    return pow(c, float3(1.0f / 2.2f));
}

static inline float3 encodeSRGB(float3 c) {
    c = max(c, float3(0.0f));
    float3 lo = 12.92f * c;
    float3 hi = 1.055f * pow(c, float3(1.0f / 2.4f)) - 0.055f;
    return select(hi, lo, c <= float3(0.0031308f));
}

static inline float3 decodeSRGB(float3 c) {
    float3 s = sign(c);
    float3 a = abs(c);
    float3 lo = a / 12.92f;
    float3 hi = pow((a + 0.055f) / 1.055f, float3(2.4f));
    return s * select(hi, lo, a <= float3(0.04045f));
}

// Inverse ITU-R BT.2100 HLG OETF (scene-referred linear, normalized so SDR diffuse white ≈ 1.0)
static inline float hlgInverseOETF(float e) {
    const float a = 0.17883277f;
    const float b = 1.0f - 4.0f * a;
    const float c = 0.5f - a * log(4.0f * a);
    e = max(e, 0.0f);
    if (e <= 0.5f) {
        return (e * e) / 3.0f;
    }
    return (exp((e - c) / a) + b) / 12.0f;
}

// MARK: - Compute Kernel: Full-Res Scene-Linear BT.709 -> Prism Output (Linear / Gamma 2.2 / sRGB)

kernel void prismTonemapCompute(
    texture2d<float, access::read>  inTexture  [[texture(0)]],
    texture2d<float, access::write> outTexture [[texture(1)]],
    constant PrismUniforms& uniforms [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTexture.get_width() || gid.y >= outTexture.get_height()) return;

    float4 src = inTexture.read(gid);
    float3 linear709 = applyWhiteBalanceAndExposure(src.rgb, uniforms);

    PrismConfig cfg = unpackConfig(uniforms);
    float3 mapped709 = prismBT709(linear709, cfg);

    // Optional transfer encoding:
    //   0 = linear BT.709 (for CIImage / Gamma 2.2 ICC / HDR)
    //   1 = direct pure Gamma 2.2
    //   2 = direct sRGB piecewise
    //   3 = pre-compensated linear BT.709 so sRGB/P3 piecewise encoding produces exact L^(1/2.2) bytes
    float3 result = mapped709;
    if (uniforms.flags.y == 1) {
        result = encodeGamma22(clamp(mapped709, 0.0f, 1.0f));
    } else if (uniforms.flags.y == 2) {
        result = encodeSRGB(clamp(mapped709, 0.0f, 1.0f));
    } else if (uniforms.flags.y == 3) {
        int gamut = (cfg.output_gamut_mode == GAMUT_TARGET_OFF) ? GAMUT_TARGET_BT709 : cfg.output_gamut_mode;
        float3 targetLin = clamp(bt709ToGamutTarget(mapped709, gamut), 0.0f, 1.0f);
        float3 targetG22 = encodeGamma22(targetLin);
        float3 precompLin = decodeSRGB(targetG22);
        result = gamutTargetToBT709(precompLin, gamut);
    }

    outTexture.write(float4(result, 1.0f), gid);
}

// MARK: - Compute Kernel: HDR Statistics Reduction (max peak & % of pixels above SDR 1.0)

struct HDRStatsResult {
    atomic_uint aboveSDRCount;
    atomic_uint totalCount;
    atomic_uint maxPeakFixed; // peak * 10000
};

kernel void computeHDRStatsKernel(
    texture2d<float, access::read> inTexture [[texture(0)]],
    device HDRStatsResult& stats [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    // Subsample every 4th pixel for speed
    uint2 coord = gid * 4;
    bool inBounds = coord.x < inTexture.get_width() && coord.y < inTexture.get_height();

    float3 rgb = inBounds ? inTexture.read(coord).rgb : float3(0.0f);
    float peak = max(rgb.r, max(rgb.g, rgb.b));
    uint fixedPeak = uint(clamp(peak, 0.0f, 64.0f) * 10000.0f);

    // Reduce across the SIMD group first, so each group issues one set of contended atomics instead of
    // one per pixel. Every lane must reach the reductions: never return early above them.
    uint validCount = simd_sum(inBounds ? 1u : 0u);
    uint aboveCount = simd_sum((inBounds && peak > 1.02f) ? 1u : 0u);
    uint groupPeak = simd_max(fixedPeak);
    if (simd_is_first()) {
        atomic_fetch_add_explicit(&stats.totalCount, validCount, memory_order_relaxed);
        atomic_fetch_add_explicit(&stats.aboveSDRCount, aboveCount, memory_order_relaxed);
        atomic_fetch_max_explicit(&stats.maxPeakFixed, groupPeak, memory_order_relaxed);
    }
}

// MARK: - Render Shaders: Live EDR Viewfinder & Full-Screen RAW Lab Preview

struct QuadVertexOut {
    float4 position [[position]];
    float2 uv;
};

struct PreviewTransformUniforms {
    float2 scale;       // aspect-fill or aspect-fit scale
    float2 offset;      // pan/crop offset
    int    rotation;    // 0 = 0, 1 = 90 CW, 2 = 180, 3 = 270 CW
    int    mirrorX;     // 1 for front camera
    int    inputType;   // 0 = linear RGBA texture, 1 = YCbCr 10-bit HLG (BT.2020), 2 = YCbCr 8-bit sRGB/P3, 3 = BGRA sRGB
    float  previewGain; // gain adjustment for live video preview matching
};

vertex QuadVertexOut fullscreenQuadVertex(uint vertexID [[vertex_id]]) {
    const float2 positions[4] = {
        float2(-1.0f, -1.0f),
        float2( 1.0f, -1.0f),
        float2(-1.0f,  1.0f),
        float2( 1.0f,  1.0f)
    };
    const float2 uvs[4] = {
        float2(0.0f, 1.0f),
        float2(1.0f, 1.0f),
        float2(0.0f, 0.0f),
        float2(1.0f, 0.0f)
    };

    QuadVertexOut out;
    out.position = float4(positions[vertexID], 0.0f, 1.0f);
    out.uv = uvs[vertexID];
    return out;
}

static inline float2 applyPreviewUV(float2 uv, constant PreviewTransformUniforms& xform) {
    // Center around (0.5, 0.5)
    float2 p = uv - 0.5f;
    p = p * xform.scale + xform.offset;
    if (xform.mirrorX != 0) {
        p.x = -p.x;
    }
    float2 r = p;
    if (xform.rotation == 1) {
        r = float2(p.y, -p.x);
    } else if (xform.rotation == 2) {
        r = float2(-p.x, -p.y);
    } else if (xform.rotation == 3) {
        r = float2(-p.y, p.x);
    }
    return r + 0.5f;
}

// Convert YCbCr (BT.2020 video range) -> linear BT.709 via HLG inverse OETF
static inline float3 sampleYCbCr10HLGToLinear709(
    texture2d<float> lumaTex,
    texture2d<float> chromaTex,
    sampler s,
    float2 uv,
    float gain
) {
    float y = lumaTex.sample(s, uv).r;
    float2 cbcr = chromaTex.sample(s, uv).rg;
    // Video range 10-bit normalized: Y in [64/1023, 940/1023], CbCr centered at 512/1023
    float Y = clamp((y - 0.062561f) / 0.856305f, 0.0f, 1.0f);
    float Cb = (cbcr.x - 0.500489f) / 0.875855f;
    float Cr = (cbcr.y - 0.500489f) / 0.875855f;

    // BT.2020 NCL YCbCr -> R'G'B'
    float3 rgbPrime = float3(
        Y + 1.4746f * Cr,
        Y - 0.1645531f * Cb - 0.5713531f * Cr,
        Y + 1.8814f * Cb
    );

    // HLG inverse OETF -> scene linear BT.2020 (scaled so diffuse white ≈ 1.0)
    // In HLG, signal 0.75 corresponds to diffuse white (hlgInverseOETF(0.75) ≈ 0.26496)
    float3 lin2020 = float3(
        hlgInverseOETF(rgbPrime.r),
        hlgInverseOETF(rgbPrime.g),
        hlgInverseOETF(rgbPrime.b)
    ) * (gain / 0.26496256f);

    return gamutTargetToBT709(lin2020, GAMUT_TARGET_BT2020);
}

// Convert 8-bit Display P3 / BT.709 YCbCr video range -> linear BT.709
static inline float3 sampleYCbCr8ToLinear709(
    texture2d<float> lumaTex,
    texture2d<float> chromaTex,
    sampler s,
    float2 uv,
    float gain
) {
    float y = lumaTex.sample(s, uv).r;
    float2 cbcr = chromaTex.sample(s, uv).rg;
    float Y = clamp((y - 16.0f / 255.0f) * (255.0f / 219.0f), 0.0f, 1.0f);
    float Cb = (cbcr.x - 128.0f / 255.0f) * (255.0f / 224.0f);
    float Cr = (cbcr.y - 128.0f / 255.0f) * (255.0f / 224.0f);

    float3 rgbPrime = float3(
        Y + 1.5748f * Cr,
        Y - 0.187324f * Cb - 0.468124f * Cr,
        Y + 1.8556f * Cb
    );
    return decodeSRGB(rgbPrime) * gain;
}

fragment float4 prismPreviewFragment(
    QuadVertexOut in [[stage_in]],
    texture2d<float> tex0 [[texture(0)]],
    texture2d<float> tex1 [[texture(1)]],
    constant PrismUniforms& uniforms [[buffer(0)]],
    constant PreviewTransformUniforms& xform [[buffer(1)]]
) {
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = applyPreviewUV(in.uv, xform);

    if (uv.x < 0.0f || uv.x > 1.0f || uv.y < 0.0f || uv.y > 1.0f) {
        return float4(0.0f, 0.0f, 0.0f, 1.0f);
    }

    float3 linear709;
    if (xform.inputType == 1) {
        linear709 = sampleYCbCr10HLGToLinear709(tex0, tex1, linearSampler, uv, xform.previewGain);
    } else if (xform.inputType == 2) {
        linear709 = sampleYCbCr8ToLinear709(tex0, tex1, linearSampler, uv, xform.previewGain);
    } else if (xform.inputType == 3) {
        linear709 = decodeSRGB(tex0.sample(linearSampler, uv).rgb) * xform.previewGain;
    } else {
        linear709 = tex0.sample(linearSampler, uv).rgb;
    }

    linear709 = applyWhiteBalanceAndExposure(linear709, uniforms);

    PrismConfig cfg = unpackConfig(uniforms);

    // Split slider support: left side = SDR Prism (peak=1.0) or raw; right side = HDR Prism
    float split = uniforms.chromaParams.z;
    float3 outLinear;
    if (split > 0.0f && in.uv.x < split) {
        PrismConfig sdrCfg = cfg;
        sdrCfg.tone_map_peak = 1.0f;
        outLinear = prismBT709(linear709, sdrCfg);
    } else {
        if (uniforms.flags.w != 0) {
            cfg.tone_map_peak = 1.0f;
        }
        outLinear = prismBT709(linear709, cfg);
    }

    // Optional HDR highlight visualization (gentle magenta tint on pixels exceeding 1.02 SDR white)
    if (uniforms.flags.z != 0) {
        float peak = max(outLinear.r, max(outLinear.g, outLinear.b));
        if (peak > 1.02f) {
            float t = saturate((peak - 1.02f) / max(cfg.tone_map_peak - 1.02f, 0.25f));
            outLinear = mix(outLinear, float3(1.0f, 0.15f, 0.55f) * peak, 0.45f * t + 0.15f);
        }
    }

    // Draw thin split divider line when active
    if (split > 0.005f && split < 0.995f && abs(in.uv.x - split) < 0.0025f) {
        return float4(1.0f, 0.85f, 0.2f, 1.0f);
    }

    // Clamp display output to current screen EDR headroom to avoid unintentional clipping artifacts
    float maxHeadroom = max(uniforms.chromaParams.w, 1.0f);
    outLinear = clamp(outLinear, float3(-0.5f), float3(maxHeadroom));

    return float4(outLinear, 1.0f);
}
