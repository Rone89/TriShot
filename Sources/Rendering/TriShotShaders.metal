#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

struct SlotUniforms {
    float4 windowRect;         // normalized (x, y, w, h) in [0, 1] top-left space
    float4 colorBalance;       // xyz = cross-lens RGB white-balance alignment toward Wide, w = 1.0
    float2 rawSize;            // (rawWidth, rawHeight)
    float2 cropOffset;         // per-slot normalized upright UV offset (clamped strictly inside [0, 1])
    float zoomFactor;          // base zoom >= 1.0
    float extraZoom;           // post-capture user micro-zoom in [1.0, 2.0]
    float exposureGain;        // smooth luminance consistency gain
    float iso;                 // per-lens ISO for shadow chroma denoise strength
    uint isBT601;              // 1 = BT.601 full-range, 0 = BT.709 full-range
    uint rawIsLandscape;       // 1 = raw camera buffer is landscape (rotate 90 CW to portrait)
    uint enableChromaDenoise;  // 1 = run shadow edge-preserving chroma bilateral denoise
    uint mirrorX;              // 1 = horizontal mirror (front selfie fallback)
};

struct UprightCopyUniforms {
    uint rawIsLandscape;       // 1 = rotate 90 CW from raw sensor landscape to upright portrait
    uint _pad0;
    uint _pad1;
    uint _pad2;
};

struct TriShotUniforms {
    SlotUniforms slots[3];     // 0 = tele (or front selfie), 1 = wide, 2 = ultraWide (240 bytes)
    float2 canvasSize;         // e.g. (1800, 3725), (3600, 1760), (2160, 2880)
    float grainSeed;           // subtle animated/capture seed
    uint filmPreset;           // 0=Portra400, 1=Superia, 2=800T, 3=Gold200, 4=HP5, 5=Original
    uint filmFrameEnabled;     // 1 = composite procedural border/stamp overlay
    uint hasFilmFrameTex;      // 1 = filmFrameTex is ready
    float filterIntensity;     // 0.0 .. 1.0 blend between raw aligned image and graded film stock
    float blackMistStrength;   // 0.0 .. 1.0 Black Pro-Mist highlight diffusion strength
    uint lightLeakEnabled;     // 1 = warm amber analog film edge light leak enabled
    float lightLeakSeed;       // subtle per-shot variation seed
    uint useCustomLUT;         // 1 = sample custom 3D .cube LUT texture instead of built-in preset
    float lutSize;             // dimension N of active 3D LUT (2 .. 65)
    float4 lutDomainMin;       // xyz = DOMAIN_MIN, w = 0.0
    float4 lutDomainMax;       // xyz = DOMAIN_MAX, w = 0.0 (320 bytes total, 16-byte aligned)
};

struct TemporalFuseUniforms {
    float2 rawSize;            // raw Y-plane dimensions (width, height)
    float iso;                 // lens ISO controlling anti-ghosting sigma
    uint frameCount;           // 1..4 active frames
    uint isBT601Mask;          // bit k = 1 if frame k uses BT.601 full-range
    uint _pad0;
    float2 _pad1;
};

vertex VertexOut trishotVertex(uint vid [[vertex_id]]) {
    constexpr float2 positions[4] = {
        float2(-1.0,  1.0), // Top-Left
        float2( 1.0,  1.0), // Top-Right
        float2(-1.0, -1.0), // Bottom-Left
        float2( 1.0, -1.0)  // Bottom-Right
    };
    constexpr float2 uvs[4] = {
        float2(0.0, 0.0),
        float2(1.0, 0.0),
        float2(0.0, 1.0),
        float2(1.0, 1.0)
    };

    VertexOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.uv = uvs[vid];
    return out;
}

// MARK: - YCbCr Full-Range to RGB Conversion

static inline float3 ycbcrToRGB(float y, float2 cbcr, uint isBT601) {
    float cb = cbcr.x - 0.5;
    float cr = cbcr.y - 0.5;

    float3 rgb;
    if (isBT601 != 0u) {
        // ITU-R BT.601 Full Range
        rgb.r = y + 1.4020 * cr;
        rgb.g = y - 0.344136 * cb - 0.714136 * cr;
        rgb.b = y + 1.7720 * cb;
    } else {
        // ITU-R BT.709 Full Range
        rgb.r = y + 1.5748 * cr;
        rgb.g = y - 0.187324 * cb - 0.468124 * cr;
        rgb.b = y + 1.8556 * cb;
    }
    return clamp(rgb, 0.0, 1.0);
}

static inline float3 sampleYUVFrame(
    float2 uv,
    texture2d<float> lumaTex,
    texture2d<float> chromaTex,
    sampler linearSampler,
    uint isBT601
) {
    float y = lumaTex.sample(linearSampler, uv).r;
    float2 cbcr = chromaTex.sample(linearSampler, uv).rg;
    return ycbcrToRGB(y, cbcr, isBT601);
}

static inline float3 sampleYUVMean3x3(
    float2 uv,
    float2 texel,
    texture2d<float> lumaTex,
    texture2d<float> chromaTex,
    sampler linearSampler,
    uint isBT601,
    thread float3& outCenter
) {
    float3 sum = float3(0.0);
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            float2 sampleUV = clamp(uv + float2(float(dx), float(dy)) * texel, float2(0.0005), float2(0.9995));
            float3 c = sampleYUVFrame(sampleUV, lumaTex, chromaTex, linearSampler, isBT601);
            if (dx == 0 && dy == 0) {
                outCenter = c;
            }
            sum += c;
        }
    }
    return sum * (1.0 / 9.0);
}

// MARK: - Multi-Frame Anti-Ghosting Temporal Denoise Pass (Per-Lens)

static inline float temporalGhostWeight(float3 center0, float3 mean0, float3 centerK, float3 meanK, float invTwoSigmaSq) {
    float3 dMean = meanK - mean0;
    float3 dCenter = centerK - center0;
    // Perceptual luminance/chroma difference metric
    float3 wMean = dMean * float3(1.15, 1.35, 1.05);
    float diffMeanSq = dot(wMean, wMean);
    float diffCenterSq = dot(dCenter, dCenter);
    float diffSq = max(diffMeanSq, diffCenterSq * 0.42);
    float w = exp(-diffSq * invTwoSigmaSq);
    // Cleanly taper faint moving-edge tails to suppress any residual ghosting
    return w * smoothstep(0.04, 0.16, w);
}

fragment float4 trishotTemporalFuseFragment(
    VertexOut in [[stage_in]],
    constant TemporalFuseUniforms& u [[buffer(0)]],
    texture2d<float> y0 [[texture(0)]],
    texture2d<float> uv0 [[texture(1)]],
    texture2d<float> y1 [[texture(2)]],
    texture2d<float> uv1 [[texture(3)]],
    texture2d<float> y2 [[texture(4)]],
    texture2d<float> uv2 [[texture(5)]],
    texture2d<float> y3 [[texture(6)]],
    texture2d<float> uv3 [[texture(7)]]
) {
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);

    float2 uv = in.uv;
    float2 texel = 1.0 / max(u.rawSize, float2(1.0));
    uint bt0 = (u.isBT601Mask & 1u);

    if (u.frameCount <= 1u) {
        float3 c0 = sampleYUVFrame(uv, y0, uv0, linearSampler, bt0);
        return float4(c0, 1.0);
    }

    float3 center0 = float3(0.0);
    float3 mean0 = sampleYUVMean3x3(uv, texel, y0, uv0, linearSampler, bt0, center0);

    // ISO-adaptive sigma: ultra-gentle in daylight to protect crisp micro-detail,
    // stronger in night / high-ISO to melt temporal grain cleanly without ghosting.
    float isoNorm = clamp((u.iso - 80.0) / 1600.0, 0.0, 1.0);
    float sigma = mix(0.022, 0.088, sqrt(isoNorm));
    float invTwoSigmaSq = 1.0 / max(1e-5, 2.0 * sigma * sigma);

    float3 accum = center0;
    float weightSum = 1.0;

    if (u.frameCount >= 2u) {
        float3 c1 = float3(0.0);
        float3 m1 = sampleYUVMean3x3(uv, texel, y1, uv1, linearSampler, (u.isBT601Mask >> 1u) & 1u, c1);
        float w1 = temporalGhostWeight(center0, mean0, c1, m1, invTwoSigmaSq);
        accum += c1 * w1;
        weightSum += w1;
    }

    if (u.frameCount >= 3u) {
        float3 c2 = float3(0.0);
        float3 m2 = sampleYUVMean3x3(uv, texel, y2, uv2, linearSampler, (u.isBT601Mask >> 2u) & 1u, c2);
        float w2 = temporalGhostWeight(center0, mean0, c2, m2, invTwoSigmaSq);
        accum += c2 * w2;
        weightSum += w2;
    }

    if (u.frameCount >= 4u) {
        float3 c3 = float3(0.0);
        float3 m3 = sampleYUVMean3x3(uv, texel, y3, uv3, linearSampler, (u.isBT601Mask >> 3u) & 1u, c3);
        float w3 = temporalGhostWeight(center0, mean0, c3, m3, invTwoSigmaSq);
        accum += c3 * w3;
        weightSum += w3;
    }

    return float4(clamp(accum / max(weightSum, 1e-4), 0.0, 1.0), 1.0);
}

// MARK: - Lossless Upright Extraction Pass (Action Snap Post-Capture Source)

fragment float4 trishotUprightCopyFragment(
    VertexOut in [[stage_in]],
    constant UprightCopyUniforms& u [[buffer(0)]],
    texture2d<float> srcTex [[texture(0)]]
) {
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = in.uv;
    float2 sampleUV = (u.rawIsLandscape != 0u)
        ? float2(uv.y, 1.0 - uv.x)
        : uv;
    float3 rgb = clamp(srcTex.sample(linearSampler, sampleUV).rgb, 0.0, 1.0);
    return float4(rgb, 1.0);
}

// MARK: - Aspect-Fill UV Mapping with Per-Slot Offset/Zoom & Strict [0, 1] Clamping

static inline float2 computeCropScale(constant SlotUniforms& slot, float2 canvasSize) {
    float dstW = max(1.0, slot.windowRect.z * canvasSize.x);
    float dstH = max(1.0, slot.windowRect.w * canvasSize.y);
    float dstAspect = dstW / dstH;

    float rawW = max(1.0, slot.rawSize.x);
    float rawH = max(1.0, slot.rawSize.y);
    float srcAspect = (slot.rawIsLandscape != 0u) ? (rawH / rawW) : (rawW / rawH);

    float2 cropScale;
    if (dstAspect > srcAspect) {
        cropScale = float2(1.0, srcAspect / dstAspect);
    } else {
        cropScale = float2(dstAspect / srcAspect, 1.0);
    }
    float extraZoom = clamp(slot.extraZoom, 1.0, 2.0);
    return cropScale / (max(slot.zoomFactor, 1.0) * extraZoom);
}

static inline float2 cellUVToRawUV(
    float2 cellUV,
    float2 cropScale,
    float2 cropOffset,
    uint rawIsLandscape,
    uint mirrorX
) {
    float2 workingUV = (mirrorX != 0u) ? float2(1.0 - cellUV.x, cellUV.y) : cellUV;
    float2 maxOffset = max(float2(0.0), 0.5 - 0.5 * cropScale);
    float2 clampedOffset = clamp(cropOffset, -maxOffset, maxOffset);
    float2 uprightUV = 0.5 + clampedOffset + (workingUV - 0.5) * cropScale;
    uprightUV = clamp(uprightUV, float2(0.0005), float2(0.9995));
    return (rawIsLandscape != 0u)
        ? float2(uprightUV.y, 1.0 - uprightUV.x)
        : uprightUV;
}

static inline float3 applyCrossLensAlignment(float3 rgb, constant SlotUniforms& slot) {
    // 1. Cross-lens white-balance alignment toward Wide reference (before film grading)
    rgb *= slot.colorBalance.rgb;

    // 2. Smooth cross-lens exposure alignment with soft highlight shoulder protection
    float gain = slot.exposureGain;
    float3 gained = rgb * gain;
    if (gain > 1.0) {
        float3 softClip = gained / (1.0 + max(gained - 0.85, 0.0) * 0.75);
        rgb = mix(gained, softClip, smoothstep(0.75, 1.05, gained));
    } else {
        rgb = gained;
    }
    return clamp(rgb, 0.0, 1.0);
}

static inline float3 sampleAlignedSlotColor(
    float2 cellUV,
    float2 cropScale,
    constant SlotUniforms& slot,
    texture2d<float> lumaTex,
    texture2d<float> chromaTex,
    sampler linearSampler
) {
    float2 rawUV = cellUVToRawUV(cellUV, cropScale, slot.cropOffset, slot.rawIsLandscape, slot.mirrorX);

    float y = lumaTex.sample(linearSampler, rawUV).r;
    float2 cbcr = chromaTex.sample(linearSampler, rawUV).rg;
    float3 rgb = ycbcrToRGB(y, cbcr, slot.isBT601);

    return applyCrossLensAlignment(rgb, slot);
}

// MARK: - Shadow Edge-Preserving Chroma Bilateral Denoise (5x5, Still Export Only)

static inline float3 sampleChromaDenoisedRGB(
    float2 rawUV,
    constant SlotUniforms& slot,
    texture2d<float> rgbTex,
    sampler linearSampler
) {
    float3 center = clamp(rgbTex.sample(linearSampler, rawUV).rgb, 0.0, 1.0);
    if (slot.enableChromaDenoise == 0u) {
        return center;
    }

    float centerY = dot(center, float3(0.2126, 0.7152, 0.0722));
    float isoStrength = clamp((slot.iso - 110.0) / 1400.0, 0.0, 1.0);
    float shadowMask = 1.0 - smoothstep(0.08, 0.56, centerY);
    float blend = clamp(isoStrength * (0.22 + 0.78 * shadowMask), 0.0, 0.90);

    if (blend < 0.025) {
        return center;
    }

    float2 centerChroma = float2(center.b - centerY, center.r - centerY);
    float2 texel = 1.0 / max(slot.rawSize, float2(1.0));
    // Step slightly wider at very high ISO to smooth larger night color blotches cleanly
    float stepScale = mix(1.0, 1.45, isoStrength);

    float sigmaLuma = 0.042 + 0.032 * isoStrength;
    float invTwoLumaSq = 1.0 / (2.0 * sigmaLuma * sigmaLuma);
    float sigmaChroma = 0.14 + 0.11 * isoStrength;
    float invTwoChromaSq = 1.0 / (2.0 * sigmaChroma * sigmaChroma);
    constexpr float invTwoSpatialSq = 1.0 / (2.0 * 1.65 * 1.65);

    float2 accumChroma = centerChroma;
    float weightSum = 1.0;

    for (int dy = -2; dy <= 2; ++dy) {
        for (int dx = -2; dx <= 2; ++dx) {
            if (dx == 0 && dy == 0) { continue; }
            float2 offset = float2(float(dx), float(dy)) * texel * stepScale;
            float2 tapUV = clamp(rawUV + offset, float2(0.001), float2(0.999));
            float3 tap = clamp(rgbTex.sample(linearSampler, tapUV).rgb, 0.0, 1.0);
            float tapY = dot(tap, float3(0.2126, 0.7152, 0.0722));
            float2 tapChroma = float2(tap.b - tapY, tap.r - tapY);

            float dSpatialSq = float(dx * dx + dy * dy);
            float dY = tapY - centerY;
            float2 dC = tapChroma - centerChroma;

            float w = exp(-dSpatialSq * invTwoSpatialSq
                          - (dY * dY) * invTwoLumaSq
                          - dot(dC, dC) * invTwoChromaSq);
            accumChroma += tapChroma * w;
            weightSum += w;
        }
    }

    float2 cleanChroma = accumChroma / max(weightSum, 1e-4);
    float r = centerY + cleanChroma.y;
    float b = centerY + cleanChroma.x;
    float g = (centerY - 0.2126 * r - 0.0722 * b) / 0.7152;
    float3 denoised = clamp(float3(r, g, b), 0.0, 1.0);

    return mix(center, denoised, blend);
}

static inline float3 sampleAlignedSlotColorRGBA(
    float2 cellUV,
    float2 cropScale,
    constant SlotUniforms& slot,
    texture2d<float> rgbTex,
    sampler linearSampler
) {
    float2 rawUV = cellUVToRawUV(cellUV, cropScale, slot.cropOffset, slot.rawIsLandscape, slot.mirrorX);
    float3 rgb = sampleChromaDenoisedRGB(rawUV, slot, rgbTex, linearSampler);
    return applyCrossLensAlignment(rgb, slot);
}

// MARK: - Film Grain & Optical Vignette Helpers

static inline float hash12(float2 p) {
    float3 p3 = fract(float3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

static inline float computeOrganicGrain(float2 cellUV, float grainSeed, float coarseness) {
    float2 fineGrid = floor(cellUV * (float2(1080.0, 720.0) / coarseness));
    float2 coarseGrid = floor(fineGrid * 0.5);
    float n1 = hash12(fineGrid + float2(grainSeed * 17.3, grainSeed * 31.7));
    float n2 = hash12(coarseGrid + float2(grainSeed * 43.1, 19.4));
    return (n1 * 0.65 + n2 * 0.35) - 0.5;
}

static inline float computeFrameVignette(float2 cellUV, float strength) {
    float2 centered = (cellUV - 0.5) * float2(1.0, 0.92);
    float distSq = dot(centered, centered);
    return 1.0 - smoothstep(0.22, 0.72, distSq) * strength;
}

// MARK: - 1. Portra 400 (Warm Portrait Negative)

static inline float3 gradePortra400(float3 rgb, float2 cellUV, float grainSeed) {
    float3 c = clamp(rgb, 0.0, 1.0);
    float3 sCurve = c * c * (3.0 - 2.0 * c);
    c = mix(c, sCurve, 0.18);

    // Creamy highlight rolloff & gentle negative black lift
    c = c / (1.0 + max(c - 0.80, 0.0) * 0.24);
    c = c * 0.962 + float3(0.024, 0.022, 0.026);

    float luma = dot(c, float3(0.2126, 0.7152, 0.0722));
    float shadowMask = 1.0 - smoothstep(0.05, 0.45, luma);
    float midMask = sin(clamp(luma, 0.0, 1.0) * 3.14159265);
    float highlightMask = smoothstep(0.42, 0.96, luma);

    // Warm ivory highlights, skin-friendly midtone glow, cool-slate deep shadows
    c += float3(0.028, 0.015, -0.016) * highlightMask;
    c += float3(0.016, 0.007, -0.009) * midMask;
    c += float3(-0.006, 0.003, 0.012) * shadowMask;

    float3x3 filmMatrix = float3x3(
        float3(1.03, 0.02, -0.01),
        float3(0.01, 0.99,  0.01),
        float3(-0.02, 0.02, 0.95)
    );
    c = c * filmMatrix;

    float postLuma = dot(c, float3(0.2126, 0.7152, 0.0722));
    c = mix(float3(postLuma), c, 1.04);
    c *= computeFrameVignette(cellUV, 0.16);

    float grain = computeOrganicGrain(cellUV, grainSeed, 1.0);
    float grainWeight = 0.026 * (1.0 - abs(postLuma - 0.45) * 1.15);
    c += grain * max(0.008, grainWeight);

    return clamp(c, 0.0, 1.0);
}

// MARK: - 2. Superia 400 (Airy Japanese Cool-Cyan Negative)

static inline float3 gradeSuperia(float3 rgb, float2 cellUV, float grainSeed) {
    float3 c = clamp(rgb, 0.0, 1.0);

    // Airy open mid-highlights with clean natural contrast
    c = pow(max(c, float3(0.0001)), float3(0.965));
    float3 sCurve = c * c * (3.0 - 2.0 * c);
    c = mix(c, sCurve, 0.16);

    // Smooth translucent highlight rolloff & subtle cool-green shadow floor
    c = c / (1.0 + max(c - 0.84, 0.0) * 0.19);
    c = c * 0.966 + float3(0.014, 0.024, 0.026);

    float luma = dot(c, float3(0.2126, 0.7152, 0.0722));
    float shadowMask = 1.0 - smoothstep(0.04, 0.48, luma);
    float midMask = sin(clamp(luma, 0.0, 1.0) * 3.14159265);
    float highlightMask = smoothstep(0.45, 0.96, luma);

    // Clear teal-green shadows, translucent crisp midtones, clean airy highlights
    c += float3(-0.018, 0.016, 0.018) * shadowMask;
    c += float3(-0.005, 0.006, 0.009) * midMask;
    c += float3(0.006, 0.010, 0.013) * highlightMask;

    float3x3 superiaMatrix = float3x3(
        float3(0.99,  0.01, -0.01),
        float3(-0.01, 1.03,  0.01),
        float3(-0.01, 0.02,  1.02)
    );
    c = c * superiaMatrix;

    float postLuma = dot(c, float3(0.2126, 0.7152, 0.0722));
    c = mix(float3(postLuma), c, 1.03);
    c *= computeFrameVignette(cellUV, 0.13);

    float grain = computeOrganicGrain(cellUV, grainSeed, 0.95);
    float grainWeight = 0.022 * (1.0 - abs(postLuma - 0.48) * 1.10);
    c += grain * max(0.007, grainWeight);

    return clamp(c, 0.0, 1.0);
}

// MARK: - 3. 800T (Tungsten Cinema Night + Authentic Red-Orange Halation)

static inline float computeHalationGlowYUV(
    float2 cellUV,
    float2 cropScale,
    constant SlotUniforms& slot,
    texture2d<float> lumaTex,
    sampler linearSampler
) {
    constexpr float2 offsets[8] = {
        float2( 0.0055,  0.0082), float2(-0.0055,  0.0082),
        float2( 0.0055, -0.0082), float2(-0.0055, -0.0082),
        float2( 0.0125,  0.0000), float2(-0.0125,  0.0000),
        float2( 0.0000,  0.0188), float2( 0.0000, -0.0188)
    };
    constexpr float weights[8] = {
        0.16, 0.16, 0.16, 0.16,
        0.09, 0.09, 0.09, 0.09
    };

    float accum = 0.0;
    for (uint i = 0; i < 8; ++i) {
        float2 tapRawUV = cellUVToRawUV(cellUV + offsets[i], cropScale, slot.cropOffset, slot.rawIsLandscape, slot.mirrorX);
        float tapLuma = lumaTex.sample(linearSampler, tapRawUV).r * slot.exposureGain;
        float bright = smoothstep(0.75, 1.02, tapLuma);
        accum += bright * weights[i];
    }
    return accum;
}

static inline float computeHalationGlowRGBA(
    float2 cellUV,
    float2 cropScale,
    constant SlotUniforms& slot,
    texture2d<float> rgbTex,
    sampler linearSampler
) {
    constexpr float2 offsets[8] = {
        float2( 0.0055,  0.0082), float2(-0.0055,  0.0082),
        float2( 0.0055, -0.0082), float2(-0.0055, -0.0082),
        float2( 0.0125,  0.0000), float2(-0.0125,  0.0000),
        float2( 0.0000,  0.0188), float2( 0.0000, -0.0188)
    };
    constexpr float weights[8] = {
        0.16, 0.16, 0.16, 0.16,
        0.09, 0.09, 0.09, 0.09
    };

    float accum = 0.0;
    for (uint i = 0; i < 8; ++i) {
        float2 tapRawUV = cellUVToRawUV(cellUV + offsets[i], cropScale, slot.cropOffset, slot.rawIsLandscape, slot.mirrorX);
        float3 tapRGB = rgbTex.sample(linearSampler, tapRawUV).rgb;
        float tapLuma = dot(tapRGB, float3(0.2126, 0.7152, 0.0722)) * slot.exposureGain;
        float bright = smoothstep(0.75, 1.02, tapLuma);
        accum += bright * weights[i];
    }
    return accum;
}

static inline float3 grade800TWithHalo(
    float3 rgb,
    float2 cellUV,
    float neighborHalo,
    float grainSeed
) {
    float3 c = clamp(rgb, 0.0, 1.0);

    float localLuma = dot(c, float3(0.2126, 0.7152, 0.0722));
    float localBright = smoothstep(0.80, 1.00, localLuma);
    float halationAmount = max(neighborHalo * 0.62, localBright * 0.28);

    // Cinematic contrast & tungsten curve
    float3 sCurve = c * c * (3.0 - 2.0 * c);
    c = mix(c, sCurve, 0.26);
    c = c / (1.0 + max(c - 0.78, 0.0) * 0.28);
    c = c * 0.972 + float3(0.008, 0.018, 0.028);

    float luma = dot(c, float3(0.2126, 0.7152, 0.0722));
    float shadowMask = 1.0 - smoothstep(0.04, 0.50, luma);
    float midMask = sin(clamp(luma, 0.0, 1.0) * 3.14159265);
    float highlightMask = smoothstep(0.46, 0.95, luma);

    // Deep cyan-teal night shadows + warm tungsten golden highlights
    c += float3(-0.032, 0.010, 0.038) * shadowMask;
    c += float3(-0.008, 0.004, 0.012) * midMask;
    c += float3(0.042, 0.022, -0.028) * highlightMask;

    float3x3 cinemaMatrix = float3x3(
        float3(1.04,  0.01, -0.02),
        float3(-0.01, 1.00,  0.02),
        float3(-0.03, 0.02,  1.05)
    );
    c = c * cinemaMatrix;

    // Blend subtle red-orange halation spill over highlight rims without blowing out pure white cores
    float3 halationTint = float3(0.46, 0.11, 0.03);
    c += halationTint * halationAmount * (1.0 - c * 0.32);

    float postLuma = dot(c, float3(0.2126, 0.7152, 0.0722));
    c = mix(float3(postLuma), c, 1.08);
    c *= computeFrameVignette(cellUV, 0.22);

    float grain = computeOrganicGrain(cellUV, grainSeed, 1.12);
    float grainWeight = 0.034 * (1.0 - abs(postLuma - 0.40) * 1.05);
    c += grain * max(0.011, grainWeight);

    return clamp(c, 0.0, 1.0);
}

// MARK: - 4. Gold 200 (Sunny Vintage Warmth & Vibrant Retro Contrast)

static inline float3 gradeGold200(float3 rgb, float2 cellUV, float grainSeed) {
    float3 c = clamp(rgb, 0.0, 1.0);
    float3 sCurve = c * c * (3.0 - 2.0 * c);
    c = mix(c, sCurve, 0.28);

    // Crisp sunlit shoulder & subtle warm shadow base
    c = c / (1.0 + max(c - 0.82, 0.0) * 0.22);
    c = c * 0.968 + float3(0.020, 0.016, 0.010);

    float luma = dot(c, float3(0.2126, 0.7152, 0.0722));
    float shadowMask = 1.0 - smoothstep(0.04, 0.44, luma);
    float midMask = sin(clamp(luma, 0.0, 1.0) * 3.14159265);
    float highlightMask = smoothstep(0.40, 0.95, luma);

    // Bright golden sunshine highlights, warm amber mids, nostalgic warm shadows
    c += float3(0.044, 0.024, -0.032) * highlightMask;
    c += float3(0.026, 0.014, -0.020) * midMask;
    c += float3(0.010, 0.006, -0.008) * shadowMask;

    float3x3 goldMatrix = float3x3(
        float3(1.06,  0.03, -0.02),
        float3(0.01,  1.01, -0.01),
        float3(-0.03, 0.02,  0.93)
    );
    c = c * goldMatrix;

    float postLuma = dot(c, float3(0.2126, 0.7152, 0.0722));
    c = mix(float3(postLuma), c, 1.14);
    c *= computeFrameVignette(cellUV, 0.17);

    float grain = computeOrganicGrain(cellUV, grainSeed, 0.95);
    float grainWeight = 0.024 * (1.0 - abs(postLuma - 0.46) * 1.12);
    c += grain * max(0.008, grainWeight);

    return clamp(c, 0.0, 1.0);
}

// MARK: - 5. HP5 400 (Classic Silver-Halide Monochrome)

static inline float3 gradeHP5(float3 rgb, float2 cellUV, float grainSeed) {
    float3 c = clamp(rgb, 0.0, 1.0);

    // Panchromatic yellow-orange filter channel mix: lifts warm skin/reds & deepens blue skies
    float mono = dot(c, float3(0.42, 0.48, 0.10));
    float blueSkyExcess = max(0.0, c.b - max(c.r, c.g));
    float warmLift = max(0.0, c.r - c.b);
    mono = clamp(mono - blueSkyExcess * 0.16 + warmLift * 0.05, 0.0, 1.0);

    // Punchy classic silver-gelatin tonal curve with grounded blacks & creamy highlights
    float sCurve = mono * mono * (3.0 - 2.0 * mono);
    mono = mix(mono, sCurve, 0.34);
    mono = mono / (1.0 + max(mono - 0.82, 0.0) * 0.24);
    mono = mono * 0.965 + 0.014;

    mono *= computeFrameVignette(cellUV, 0.22);

    // Tactile dual-frequency 400-speed silver grain
    float fineGrain = computeOrganicGrain(cellUV, grainSeed, 1.08);
    float clumpGrain = computeOrganicGrain(cellUV, grainSeed + 7.13, 1.85);
    float silverGrain = fineGrain * 0.68 + clumpGrain * 0.32;
    float grainWeight = 0.046 * (1.0 - abs(mono - 0.44) * 1.05);
    mono += silverGrain * max(0.015, grainWeight);

    mono = clamp(mono, 0.0, 1.0);
    // Subtle neutral-warm silver paper tone
    return clamp(float3(mono * 1.005, mono, mono * 0.988), 0.0, 1.0);
}

// MARK: - Preset Dispatchers

static inline float3 applyFilmPresetYUV(
    float3 rgb,
    uint preset,
    float2 cellUV,
    float2 cropScale,
    constant SlotUniforms& slot,
    texture2d<float> lumaTex,
    sampler linearSampler,
    float grainSeed
) {
    switch (preset) {
        case 0u:
            return gradePortra400(rgb, cellUV, grainSeed);
        case 1u:
            return gradeSuperia(rgb, cellUV, grainSeed);
        case 2u: {
            float halo = computeHalationGlowYUV(cellUV, cropScale, slot, lumaTex, linearSampler);
            return grade800TWithHalo(rgb, cellUV, halo, grainSeed);
        }
        case 3u:
            return gradeGold200(rgb, cellUV, grainSeed);
        case 4u:
            return gradeHP5(rgb, cellUV, grainSeed);
        default:
            return rgb;
    }
}

static inline float3 applyFilmPresetRGBA(
    float3 rgb,
    uint preset,
    float2 cellUV,
    float2 cropScale,
    constant SlotUniforms& slot,
    texture2d<float> rgbTex,
    sampler linearSampler,
    float grainSeed
) {
    switch (preset) {
        case 0u:
            return gradePortra400(rgb, cellUV, grainSeed);
        case 1u:
            return gradeSuperia(rgb, cellUV, grainSeed);
        case 2u: {
            float halo = computeHalationGlowRGBA(cellUV, cropScale, slot, rgbTex, linearSampler);
            return grade800TWithHalo(rgb, cellUV, halo, grainSeed);
        }
        case 3u:
            return gradeGold200(rgb, cellUV, grainSeed);
        case 4u:
            return gradeHP5(rgb, cellUV, grainSeed);
        default:
            return rgb;
    }
}

// MARK: - Black Pro-Mist Highlight Diffusion & Organic Film Light Leak

static inline float3 computeBlackMistBloomYUV(
    float2 cellUV,
    float2 cropScale,
    float2 canvasSize,
    constant SlotUniforms& slot,
    texture2d<float> lumaTex,
    texture2d<float> chromaTex,
    sampler linearSampler
) {
    float dstW = max(1.0, slot.windowRect.z * canvasSize.x);
    float dstH = max(1.0, slot.windowRect.w * canvasSize.y);
    float aspect = dstW / dstH;
    float2 aspectScale = (aspect >= 1.0) ? float2(1.0 / aspect, 1.0) : float2(1.0, aspect);

    // 12-tap dual-ring circular Gaussian kernel in cellUV space
    constexpr float2 taps[12] = {
        float2( 0.010,  0.010), float2(-0.010,  0.010),
        float2( 0.010, -0.010), float2(-0.010, -0.010),
        float2( 0.024,  0.000), float2(-0.024,  0.000),
        float2( 0.000,  0.024), float2( 0.000, -0.024),
        float2( 0.032,  0.032), float2(-0.032,  0.032),
        float2( 0.032, -0.032), float2(-0.032, -0.032)
    };
    constexpr float weights[12] = {
        0.135, 0.135, 0.135, 0.135,
        0.075, 0.075, 0.075, 0.075,
        0.040, 0.040, 0.040, 0.040
    };

    float3 bloom = float3(0.0);
    for (uint i = 0; i < 12; ++i) {
        float2 sampleCellUV = cellUV + taps[i] * aspectScale;
        float2 tapRawUV = cellUVToRawUV(sampleCellUV, cropScale, slot.cropOffset, slot.rawIsLandscape, slot.mirrorX);
        float3 tapRGB = sampleYUVFrame(tapRawUV, lumaTex, chromaTex, linearSampler, slot.isBT601);
        tapRGB = applyCrossLensAlignment(tapRGB, slot);
        float luma = dot(tapRGB, float3(0.2126, 0.7152, 0.0722));
        float hi = smoothstep(0.66, 0.98, luma);
        bloom += tapRGB * (hi * hi * 0.45 + hi * 0.55) * weights[i];
    }
    return bloom;
}

static inline float3 computeBlackMistBloomRGBA(
    float2 cellUV,
    float2 cropScale,
    float2 canvasSize,
    constant SlotUniforms& slot,
    texture2d<float> rgbTex,
    sampler linearSampler
) {
    float dstW = max(1.0, slot.windowRect.z * canvasSize.x);
    float dstH = max(1.0, slot.windowRect.w * canvasSize.y);
    float aspect = dstW / dstH;
    float2 aspectScale = (aspect >= 1.0) ? float2(1.0 / aspect, 1.0) : float2(1.0, aspect);

    constexpr float2 taps[12] = {
        float2( 0.010,  0.010), float2(-0.010,  0.010),
        float2( 0.010, -0.010), float2(-0.010, -0.010),
        float2( 0.024,  0.000), float2(-0.024,  0.000),
        float2( 0.000,  0.024), float2( 0.000, -0.024),
        float2( 0.032,  0.032), float2(-0.032,  0.032),
        float2( 0.032, -0.032), float2(-0.032, -0.032)
    };
    constexpr float weights[12] = {
        0.135, 0.135, 0.135, 0.135,
        0.075, 0.075, 0.075, 0.075,
        0.040, 0.040, 0.040, 0.040
    };

    float3 bloom = float3(0.0);
    for (uint i = 0; i < 12; ++i) {
        float2 sampleCellUV = cellUV + taps[i] * aspectScale;
        float2 tapRawUV = cellUVToRawUV(sampleCellUV, cropScale, slot.cropOffset, slot.rawIsLandscape, slot.mirrorX);
        float3 tapRGB = clamp(rgbTex.sample(linearSampler, tapRawUV).rgb, 0.0, 1.0);
        tapRGB = applyCrossLensAlignment(tapRGB, slot);
        float luma = dot(tapRGB, float3(0.2126, 0.7152, 0.0722));
        float hi = smoothstep(0.66, 0.98, luma);
        bloom += tapRGB * (hi * hi * 0.45 + hi * 0.55) * weights[i];
    }
    return bloom;
}

static inline float3 blendBlackMist(float3 baseColor, float3 bloomRGB, float strength) {
    float s = clamp(strength, 0.0, 1.0);
    if (s <= 0.001) {
        return baseColor;
    }
    // Preserve deep shadows & crisp micro-contours while wrapping bright sources in a dreamy silk halo
    float baseLuma = dot(baseColor, float3(0.2126, 0.7152, 0.0722));
    float shadowProtect = mix(0.62, 1.0, smoothstep(0.06, 0.45, baseLuma));
    float3 warmSilk = mix(bloomRGB, bloomRGB * float3(1.04, 1.00, 0.94), 0.35);
    float3 veil = clamp(warmSilk * (0.82 * s * shadowProtect), 0.0, 0.78);
    return 1.0 - (1.0 - clamp(baseColor, 0.0, 1.0)) * (1.0 - veil);
}

static inline float3 applyFilmLightLeak(float3 color, float2 canvasUV, float2 cellUV, float seed) {
    // Organic restrained analog amber / burnt-orange light streak near frame edge
    float phase = fract(seed * 0.6180339 + 0.17);
    float flipSide = (phase >= 0.5) ? 1.0 : 0.0;
    float edgeX = mix(cellUV.x, 1.0 - cellUV.x, flipSide);

    // Subtle wavy vertical center driven by seed & canvas progression
    float waveCenter = 0.28 + 0.44 * fract(seed * 1.37 + 0.21);
    float slant = (cellUV.y - waveCenter) * (0.14 * sin(seed * 6.28318));
    float distEdge = max(0.0, edgeX + slant);

    // Primary soft warm amber light band hugging the film gate edge
    float bandWidth = 0.16 + 0.09 * fract(seed * 2.13);
    float primaryMask = exp(-(distEdge * distEdge) / max(0.005, bandWidth * bandWidth));
    float verticalMod = 0.52 + 0.48 * exp(-pow((canvasUV.y - (0.25 + 0.50 * phase)) / 0.42, 2.0));
    float primaryGlow = primaryMask * verticalMod * 0.44;

    // Secondary delicate ember corner bloom on opposite lower/upper edge
    float oppEdgeX = 1.0 - edgeX;
    float cornerDist = length(float2(oppEdgeX * 1.35, (cellUV.y - (1.0 - waveCenter)) * 0.95));
    float secondaryGlow = exp(-(cornerDist * cornerDist) / 0.11) * 0.24;

    // Subtle organic analog modulation
    float organic = 0.88 + 0.12 * sin(canvasUV.y * 19.0 + seed * 11.3) * cos(cellUV.x * 13.0 + seed * 7.1);

    float3 warmAmber = float3(1.00, 0.46, 0.14);
    float3 deepEmber = float3(0.94, 0.22, 0.07);
    float3 leakColor = (warmAmber * primaryGlow + deepEmber * secondaryGlow) * organic;
    leakColor = clamp(leakColor, 0.0, 0.56);

    // Soft screen blend keeps highlights luminous without muddying image detail
    return 1.0 - (1.0 - clamp(color, 0.0, 1.0)) * (1.0 - leakColor);
}

// MARK: - Custom .cube 3D LUT Hardware Trilinear Sampling

static inline float3 applyCustomLUT3D(
    float3 rgb,
    texture3d<float> lutTex,
    float lutSize,
    float3 domainMin,
    float3 domainMax,
    sampler lutSampler
) {
    float3 denom = max(domainMax - domainMin, float3(1e-5));
    float3 norm = clamp((rgb - domainMin) / denom, 0.0, 1.0);
    float safeSize = max(lutSize, 2.0);
    // Exact texel-center mapping so 0.0 hits center of index 0 and 1.0 hits center of index N-1
    float3 coord = (norm * (safeSize - 1.0) + 0.5) / safeSize;
    return clamp(lutTex.sample(lutSampler, coord).rgb, 0.0, 1.0);
}

// MARK: - Fast Zero-Copy YUV Composite Fragment Shader (Live Preview & Live Photo Video)

fragment float4 trishotFragment(
    VertexOut in [[stage_in]],
    constant TriShotUniforms& u [[buffer(0)]],
    texture2d<float> teleLuma [[texture(0)]],
    texture2d<float> teleChroma [[texture(1)]],
    texture2d<float> wideLuma [[texture(2)]],
    texture2d<float> wideChroma [[texture(3)]],
    texture2d<float> ultraLuma [[texture(4)]],
    texture2d<float> ultraChroma [[texture(5)]],
    texture2d<float> filmFrameTex [[texture(6)]],
    texture3d<float> customLUT3D [[texture(7)]]
) {
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);

    float2 uv = in.uv;
    float3 baseColor = float3(0.035, 0.035, 0.038);

    float4 r0 = u.slots[0].windowRect;
    float4 r1 = u.slots[1].windowRect;
    float4 r2 = u.slots[2].windowRect;

    bool in0 = (r0.z > 0.0001 && r0.w > 0.0001 && uv.x >= r0.x && uv.x <= r0.x + r0.z && uv.y >= r0.y && uv.y <= r0.y + r0.w);
    bool in1 = (r1.z > 0.0001 && r1.w > 0.0001 && uv.x >= r1.x && uv.x <= r1.x + r1.z && uv.y >= r1.y && uv.y <= r1.y + r1.w);
    bool in2 = (r2.z > 0.0001 && r2.w > 0.0001 && uv.x >= r2.x && uv.x <= r2.x + r2.z && uv.y >= r2.y && uv.y <= r2.y + r2.w);

    float intensity = clamp(u.filterIntensity, 0.0, 1.0);
    float mistStrength = clamp(u.blackMistStrength, 0.0, 1.0);

    if (in0) {
        float2 cellUV = (uv - r0.xy) / r0.zw;
        float2 cropScale = computeCropScale(u.slots[0], u.canvasSize);
        float3 rawColor = sampleAlignedSlotColor(cellUV, cropScale, u.slots[0], teleLuma, teleChroma, linearSampler);
        float3 graded = (u.useCustomLUT != 0u)
            ? applyCustomLUT3D(rawColor, customLUT3D, u.lutSize, u.lutDomainMin.xyz, u.lutDomainMax.xyz, linearSampler)
            : applyFilmPresetYUV(rawColor, u.filmPreset, cellUV, cropScale, u.slots[0], teleLuma, linearSampler, u.grainSeed + 0.13);
        baseColor = mix(rawColor, graded, intensity);
        if (mistStrength > 0.001) {
            float3 bloom = computeBlackMistBloomYUV(cellUV, cropScale, u.canvasSize, u.slots[0], teleLuma, teleChroma, linearSampler);
            baseColor = blendBlackMist(baseColor, bloom, mistStrength);
        }
        if (u.lightLeakEnabled != 0u) {
            baseColor = applyFilmLightLeak(baseColor, uv, cellUV, u.lightLeakSeed + 0.07);
        }
    } else if (in1) {
        float2 cellUV = (uv - r1.xy) / r1.zw;
        float2 cropScale = computeCropScale(u.slots[1], u.canvasSize);
        float3 rawColor = sampleAlignedSlotColor(cellUV, cropScale, u.slots[1], wideLuma, wideChroma, linearSampler);
        float3 graded = (u.useCustomLUT != 0u)
            ? applyCustomLUT3D(rawColor, customLUT3D, u.lutSize, u.lutDomainMin.xyz, u.lutDomainMax.xyz, linearSampler)
            : applyFilmPresetYUV(rawColor, u.filmPreset, cellUV, cropScale, u.slots[1], wideLuma, linearSampler, u.grainSeed + 0.47);
        baseColor = mix(rawColor, graded, intensity);
        if (mistStrength > 0.001) {
            float3 bloom = computeBlackMistBloomYUV(cellUV, cropScale, u.canvasSize, u.slots[1], wideLuma, wideChroma, linearSampler);
            baseColor = blendBlackMist(baseColor, bloom, mistStrength);
        }
        if (u.lightLeakEnabled != 0u) {
            baseColor = applyFilmLightLeak(baseColor, uv, cellUV, u.lightLeakSeed + 0.31);
        }
    } else if (in2) {
        float2 cellUV = (uv - r2.xy) / r2.zw;
        float2 cropScale = computeCropScale(u.slots[2], u.canvasSize);
        float3 rawColor = sampleAlignedSlotColor(cellUV, cropScale, u.slots[2], ultraLuma, ultraChroma, linearSampler);
        float3 graded = (u.useCustomLUT != 0u)
            ? applyCustomLUT3D(rawColor, customLUT3D, u.lutSize, u.lutDomainMin.xyz, u.lutDomainMax.xyz, linearSampler)
            : applyFilmPresetYUV(rawColor, u.filmPreset, cellUV, cropScale, u.slots[2], ultraLuma, linearSampler, u.grainSeed + 0.81);
        baseColor = mix(rawColor, graded, intensity);
        if (mistStrength > 0.001) {
            float3 bloom = computeBlackMistBloomYUV(cellUV, cropScale, u.canvasSize, u.slots[2], ultraLuma, ultraChroma, linearSampler);
            baseColor = blendBlackMist(baseColor, bloom, mistStrength);
        }
        if (u.lightLeakEnabled != 0u) {
            baseColor = applyFilmLightLeak(baseColor, uv, cellUV, u.lightLeakSeed + 0.59);
        }
    }

    if (u.filmFrameEnabled != 0u && u.hasFilmFrameTex != 0u) {
        float4 frameSample = filmFrameTex.sample(linearSampler, uv);
        baseColor = frameSample.rgb + baseColor * (1.0 - frameSample.a);
    }

    return float4(clamp(baseColor, 0.0, 1.0), 1.0);
}

// MARK: - Unified Still Export RGBA Composite Shader (Multi-Frame Denoise & High-Quality Photos)

fragment float4 trishotCompositeRGBAFragment(
    VertexOut in [[stage_in]],
    constant TriShotUniforms& u [[buffer(0)]],
    texture2d<float> teleRGBA [[texture(0)]],
    texture2d<float> wideRGBA [[texture(1)]],
    texture2d<float> ultraRGBA [[texture(2)]],
    texture2d<float> filmFrameTex [[texture(3)]],
    texture3d<float> customLUT3D [[texture(4)]]
) {
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);

    float2 uv = in.uv;
    float3 baseColor = float3(0.035, 0.035, 0.038);

    float4 r0 = u.slots[0].windowRect;
    float4 r1 = u.slots[1].windowRect;
    float4 r2 = u.slots[2].windowRect;

    bool in0 = (r0.z > 0.0001 && r0.w > 0.0001 && uv.x >= r0.x && uv.x <= r0.x + r0.z && uv.y >= r0.y && uv.y <= r0.y + r0.w);
    bool in1 = (r1.z > 0.0001 && r1.w > 0.0001 && uv.x >= r1.x && uv.x <= r1.x + r1.z && uv.y >= r1.y && uv.y <= r1.y + r1.w);
    bool in2 = (r2.z > 0.0001 && r2.w > 0.0001 && uv.x >= r2.x && uv.x <= r2.x + r2.z && uv.y >= r2.y && uv.y <= r2.y + r2.w);

    float intensity = clamp(u.filterIntensity, 0.0, 1.0);
    float mistStrength = clamp(u.blackMistStrength, 0.0, 1.0);

    if (in0) {
        float2 cellUV = (uv - r0.xy) / r0.zw;
        float2 cropScale = computeCropScale(u.slots[0], u.canvasSize);
        float3 rawColor = sampleAlignedSlotColorRGBA(cellUV, cropScale, u.slots[0], teleRGBA, linearSampler);
        float3 graded = (u.useCustomLUT != 0u)
            ? applyCustomLUT3D(rawColor, customLUT3D, u.lutSize, u.lutDomainMin.xyz, u.lutDomainMax.xyz, linearSampler)
            : applyFilmPresetRGBA(rawColor, u.filmPreset, cellUV, cropScale, u.slots[0], teleRGBA, linearSampler, u.grainSeed + 0.13);
        baseColor = mix(rawColor, graded, intensity);
        if (mistStrength > 0.001) {
            float3 bloom = computeBlackMistBloomRGBA(cellUV, cropScale, u.canvasSize, u.slots[0], teleRGBA, linearSampler);
            baseColor = blendBlackMist(baseColor, bloom, mistStrength);
        }
        if (u.lightLeakEnabled != 0u) {
            baseColor = applyFilmLightLeak(baseColor, uv, cellUV, u.lightLeakSeed + 0.07);
        }
    } else if (in1) {
        float2 cellUV = (uv - r1.xy) / r1.zw;
        float2 cropScale = computeCropScale(u.slots[1], u.canvasSize);
        float3 rawColor = sampleAlignedSlotColorRGBA(cellUV, cropScale, u.slots[1], wideRGBA, linearSampler);
        float3 graded = (u.useCustomLUT != 0u)
            ? applyCustomLUT3D(rawColor, customLUT3D, u.lutSize, u.lutDomainMin.xyz, u.lutDomainMax.xyz, linearSampler)
            : applyFilmPresetRGBA(rawColor, u.filmPreset, cellUV, cropScale, u.slots[1], wideRGBA, linearSampler, u.grainSeed + 0.47);
        baseColor = mix(rawColor, graded, intensity);
        if (mistStrength > 0.001) {
            float3 bloom = computeBlackMistBloomRGBA(cellUV, cropScale, u.canvasSize, u.slots[1], wideRGBA, linearSampler);
            baseColor = blendBlackMist(baseColor, bloom, mistStrength);
        }
        if (u.lightLeakEnabled != 0u) {
            baseColor = applyFilmLightLeak(baseColor, uv, cellUV, u.lightLeakSeed + 0.31);
        }
    } else if (in2) {
        float2 cellUV = (uv - r2.xy) / r2.zw;
        float2 cropScale = computeCropScale(u.slots[2], u.canvasSize);
        float3 rawColor = sampleAlignedSlotColorRGBA(cellUV, cropScale, u.slots[2], ultraRGBA, linearSampler);
        float3 graded = (u.useCustomLUT != 0u)
            ? applyCustomLUT3D(rawColor, customLUT3D, u.lutSize, u.lutDomainMin.xyz, u.lutDomainMax.xyz, linearSampler)
            : applyFilmPresetRGBA(rawColor, u.filmPreset, cellUV, cropScale, u.slots[2], ultraRGBA, linearSampler, u.grainSeed + 0.81);
        baseColor = mix(rawColor, graded, intensity);
        if (mistStrength > 0.001) {
            float3 bloom = computeBlackMistBloomRGBA(cellUV, cropScale, u.canvasSize, u.slots[2], ultraRGBA, linearSampler);
            baseColor = blendBlackMist(baseColor, bloom, mistStrength);
        }
        if (u.lightLeakEnabled != 0u) {
            baseColor = applyFilmLightLeak(baseColor, uv, cellUV, u.lightLeakSeed + 0.59);
        }
    }

    if (u.filmFrameEnabled != 0u && u.hasFilmFrameTex != 0u) {
        float4 frameSample = filmFrameTex.sample(linearSampler, uv);
        baseColor = frameSample.rgb + baseColor * (1.0 - frameSample.a);
    }

    return float4(clamp(baseColor, 0.0, 1.0), 1.0);
}
