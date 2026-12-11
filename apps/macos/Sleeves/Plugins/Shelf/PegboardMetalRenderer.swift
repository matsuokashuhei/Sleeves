//
//  PegboardMetalRenderer.swift
//  Sleeves
//
//  ペグボードプラグイン用の Apple Metal リニアHDR 4パスコンピュートパイプライン。
//  - Pass 1 (pegboardWallDimKernel): 壁面減光＋ボード浮き影マスク (.multiply 用)
//  - Pass 2 (pegboardSceneHDRKernel): C²滑らかな壁面ネオン散乱 + マット黒/白スチール板 +
//            O(1) 穿孔穴SDF + 取付スロット + リニアHDR発光 + ブルーム種
//  - Pass 3 (bloomDownsampleKernel / bloomUpsampleKernel): 5-mip Jim Jimenez 光学ブルーム
//  - Pass 4 (pegboardCompositeKernel): AgX Punchy Filmic Neon トーンマップ +
//            三角PDFディザリング (ゼロ輝度時の1-LSBノイズをガード)
//
//  MSLソースはSwift文字列として埋め込み、実行時に device.makeLibrary(source:options:) で
//  コンパイルする (.metalファイルをターゲットに含めないことでMetalToolchain非導入環境でもビルド可能)。
//

import CoreGraphics
import Foundation
import Metal
import os

// MARK: - ABI-Safe GPU Uniform Structs

/// Pass 1 / Pass 2 共通ユニフォーム。
/// Swift と MSL の両方で暗黙パディングが一切生じないレイアウト (計144バイト、16バイト整列)。
private struct MetalNeonParams {
    var canvasSize: SIMD2<Float>   // offset 0,   size 8  (points)
    var pixelSize: SIMD2<Float>    // offset 8,   size 8  (pixels)
    var boardMin: SIMD2<Float>     // offset 16,  size 8  (points)
    var boardSize: SIMD2<Float>    // offset 24,  size 8  (points)
    var firstHole: SIMD2<Float>    // offset 32,  size 8  (points)
    var scale: Float               // offset 40,  size 4  (effective pixels per point)
    var cornerRadius: Float        // offset 44,  size 4  (points)
    var holePitch: Float           // offset 48,  size 4  (points)
    var holeRadius: Float          // offset 52,  size 4  (points)
    var holeCols: Int32            // offset 56,  size 4
    var holeRows: Int32            // offset 60,  size 4
    var neonRGB1: SIMD4<Float>     // offset 64,  size 16 (.xyz: zone 1 linear HDR)
    var neonRGB2: SIMD4<Float>     // offset 80,  size 16 (.xyz: zone 2 linear HDR)
    var neonRGB3: SIMD4<Float>     // offset 96,  size 16 (.xyz: zone 3 linear HDR)
    var brightness: Float          // offset 112, size 4  (0..1)
    var spread: Float              // offset 116, size 4  (0..1)
    var wallIsDark: Float          // offset 120, size 4  (0 or 1)
    var boardIsWhite: Float        // offset 124, size 4  (0 or 1)
    var roomDim: Float             // offset 128, size 4  (0..1)
    var transparentWall: Float     // offset 132, size 4  (0 = Wall, 1 = Transparent)
    var colorPhase: Float          // offset 136, size 4  (0 = static, >0 = cyclic flow phase)
    var _pad2: Float               // offset 140, size 4  (-> 144B)
}

/// Pass 3 ブルーム用ユニフォーム (16バイト、8バイト整列)。
private struct BloomParams {
    var texelSize: SIMD2<Float>    // offset 0,  size 8
    var filterRadius: Float        // offset 8,  size 4
    var weight: Float              // offset 12, size 4
}

/// Pass 4 合成・トーンマップ用ユニフォーム (16バイト、4バイト整列)。
private struct CompositeParams {
    var bloomIntensity: Float      // offset 0,  size 4
    var transparentWall: Float     // offset 4,  size 4  (0 = Wall, 1 = Transparent)
    var scale: Float               // offset 8,  size 4  (effective pixels per point)
    var _pad0: Float = 0           // offset 12, size 4  (-> 16B)
}

// MARK: - Embedded Metal Shading Language Source

private let pegboardMSLSource = #"""
#include <metal_stdlib>
using namespace metal;

struct MetalNeonParams {
    float2 canvasSize;
    float2 pixelSize;
    float2 boardMin;
    float2 boardSize;
    float2 firstHole;
    float scale;
    float cornerRadius;
    float holePitch;
    float holeRadius;
    int holeCols;
    int holeRows;
    float4 neonRGB1;
    float4 neonRGB2;
    float4 neonRGB3;
    float brightness;
    float spread;
    float wallIsDark;
    float boardIsWhite;
    float roomDim;
    float transparentWall;
    float colorPhase;
    float _pad2;
};

struct BloomParams {
    float2 texelSize;
    float filterRadius;
    float weight;
};

struct CompositeParams {
    float bloomIntensity;
    float transparentWall;
    float scale;
    float _pad0;
};

// MARK: - Hash & Noise

static inline float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

static inline float valueNoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float a = hash21(i);
    float b = hash21(i + float2(1.0, 0.0));
    float c = hash21(i + float2(0.0, 1.0));
    float d = hash21(i + float2(1.0, 1.0));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

static inline float fbm3(float2 p) {
    float v = 0.0;
    float a = 0.5;
    for (int i = 0; i < 3; i++) {
        v += a * valueNoise(p);
        p = p * 2.03 + float2(17.1, 31.7);
        a *= 0.5;
    }
    return v;
}

// MARK: - Signed Distance Fields

static inline float sdRoundedBox(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

static inline float sdCapsule(float2 p, float2 a, float2 b, float r) {
    float2 pa = p - a;
    float2 ba = b - a;
    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    return length(pa - ba * h) - r;
}

// MARK: - Multi-Zone LED Color Field (Monochrome or LIFX-Style Multi-Zone Gradient)

static inline float3 sampleNeonColor(float2 pt, constant MetalNeonParams& u) {
    float2 uv = clamp((pt - u.boardMin) / max(u.boardSize, float2(1.0)), -0.15, 1.15);
    float baseT = uv.x * 0.78 + uv.y * 0.22 + 0.04 * sin(uv.y * 4.0);
    if (u.colorPhase <= 0.0001) {
        float t = clamp(baseT, 0.0, 1.0);
        if (t < 0.5) {
            return mix(u.neonRGB1.xyz, u.neonRGB2.xyz, smoothstep(0.0, 0.5, t));
        } else {
            return mix(u.neonRGB2.xyz, u.neonRGB3.xyz, smoothstep(0.5, 1.0, t));
        }
    }

    float zoneDiff = length(u.neonRGB1.xyz - u.neonRGB2.xyz)
        + length(u.neonRGB2.xyz - u.neonRGB3.xyz);
    if (zoneDiff < 0.02) {
        float angle = (baseT + u.colorPhase) * 6.2831853;
        float wave = 0.88 + 0.18 * sin(angle);
        float harmonic = 0.055 * cos(angle);
        float3 base = u.neonRGB1.xyz;
        float3 shifted = clamp(base + float3(harmonic, -harmonic * 0.45, -harmonic), 0.005, 1.25);
        return shifted * wave;
    }

    float tc = fract(baseT + u.colorPhase);
    if (tc < (1.0 / 3.0)) {
        return mix(u.neonRGB1.xyz, u.neonRGB2.xyz, smoothstep(0.0, 1.0 / 3.0, tc));
    } else if (tc < (2.0 / 3.0)) {
        return mix(u.neonRGB2.xyz, u.neonRGB3.xyz, smoothstep(1.0 / 3.0, 2.0 / 3.0, tc));
    } else {
        return mix(u.neonRGB3.xyz, u.neonRGB1.xyz, smoothstep(2.0 / 3.0, 1.0, tc));
    }
}

// MARK: - Calibrated Filmic Neon Tone Mapping (AgX Punchy + Deep Saturation Retention)

static constant float3x3 agxMat = float3x3(
    float3(0.842479062253094,  0.0423282422610123, 0.0423756549057051),
    float3(0.0784335999999992, 0.878468636469772,  0.0784336),
    float3(0.0792237451477643, 0.0791661274605434, 0.879142973793104)
);

static constant float3x3 agxMatInv = float3x3(
    float3( 1.19687900512017,  -0.0528968517574562, -0.0529716355144438),
    float3(-0.0980208811401368, 1.15190312990417,   -0.0980434501171241),
    float3(-0.0990297440797205,-0.0989611768448433,  1.15107367264116)
);

static inline float3 agxDefaultContrastApprox(float3 x) {
    float3 x2 = x * x;
    float3 x4 = x2 * x2;
    return + 15.5     * x4 * x2
           - 40.14    * x4 * x
           + 31.96    * x4
           - 6.868    * x2 * x
           + 0.4298   * x2
           + 0.1191   * x
           - 0.00232;
}

static inline float3 neonFilmicTonemap(float3 linearRGB) {
    float peak = max(linearRGB.r, max(linearRGB.g, linearRGB.b));
    if (peak <= 1e-6) return float3(0.0);

    float3 val = agxMat * max(linearRGB, 0.0);
    const float minEv = -12.47393;
    const float maxEv = 4.026069;
    val = clamp(log2(max(val, 1e-10)), minEv, maxEv);
    val = (val - minEv) / (maxEv - minEv);
    val = agxDefaultContrastApprox(val);
    val = agxMatInv * val;
    val = clamp(val, 0.0, 1.0);

    float highlightMask = smoothstep(0.65, 0.98, max(val.r, max(val.g, val.b)));
    val = pow(max(val, float3(1e-6)), float3(mix(1.30, 1.0, highlightMask)));
    float luma = dot(val, float3(0.2126, 0.7152, 0.0722));
    float satBoost = mix(1.34, 1.04, highlightMask);
    val = clamp(mix(float3(luma), val, satBoost), 0.0, 1.0);

    float toe = smoothstep(0.0, 0.0018, peak);
    return val * toe;
}

// Dual vertical stamped mounting slots along left/right edges (guarded for tiny boards)
static inline float sdMountingSlots(float2 pt, constant MetalNeonParams& u) {
    if (u.boardSize.x < 50.0 || u.boardSize.y < 64.0) return 1e6;

    float d = 1e6;
    float2 bMin = u.boardMin;
    float2 bMax = u.boardMin + u.boardSize;
    float xInset = 6.2;
    float yInset = 18.0;
    float slotHalfH = 2.4;
    float slotR = 1.05;
    float pairGap = 4.0;

    float yPositions[3] = {
        bMin.y + yInset,
        (bMin.y + bMax.y) * 0.5,
        bMax.y - yInset
    };
    float xSides[2] = { bMin.x + xInset, bMax.x - xInset };

    for (int s = 0; s < 2; s++) {
        for (int yi = 0; yi < 3; yi++) {
            float cy = yPositions[yi];
            if (yi == 1 && u.boardSize.y < 140.0) continue;
            for (int pair = -1; pair <= 1; pair += 2) {
                float y0 = cy + float(pair) * pairGap;
                float sd = sdCapsule(pt, float2(xSides[s], y0 - slotHalfH), float2(xSides[s], y0 + slotHalfH), slotR);
                d = min(d, sd);
            }
        }
    }
    return d;
}

// Continuous backlit LED-strip radiance field on the wall behind the steel pegboard
static inline float backlitWallRadiance(float2 pt, constant MetalNeonParams& u) {
    float2 bCenter = u.boardMin + u.boardSize * 0.5;
    float2 bHalf = u.boardSize * 0.5;
    float2 stripHalf = max(bHalf - float2(26.0, 24.0), float2(8.0));
    float dStrip = abs(sdRoundedBox(pt - bCenter, stripHalf, 8.0));

    float stripGlow = 0.56 + 0.64 / (1.0 + pow(max(1e-5, dStrip / 48.0), 1.45));

    float2 n = (pt - bCenter) / max(bHalf, float2(1.0));
    float smoothFlow = 0.94 + 0.08 * sin(n.x * 1.9 + 0.35) * cos(n.y * 1.4 - 0.25);
    float edgeR = length(n * float2(0.85, 0.92));
    float cornerSoft = 1.0 - 0.14 * smoothstep(0.75, 1.35, edgeR);
    float diodeMicro = 0.96 + 0.05 * cos((pt.x + pt.y) * 0.14);

    return max(0.38, stripGlow * smoothFlow * cornerSoft * diodeMicro);
}

// MARK: - Pass 1: Wall Dimming & Physical Board Shadow Mask (.multiply over WallPlugin)

kernel void pegboardWallDimKernel(
    texture2d<half, access::write> dimOut [[texture(0)]],
    constant MetalNeonParams& u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= dimOut.get_width() || gid.y >= dimOut.get_height()) return;

    float2 pt = (float2(gid) + 0.5) / u.scale;
    float2 bCenter = u.boardMin + u.boardSize * 0.5;
    float2 bHalf = u.boardSize * 0.5;

    float2 shadowCenter = bCenter + float2(0.0, 3.5);
    float dShadow = sdRoundedBox(pt - shadowCenter, bHalf + float2(0.5, 0.5), u.cornerRadius + 1.5);
    float boardShadow = 1.0 - 0.68 * exp(-max(0.0, dShadow) / 6.0);

    if (u.transparentWall > 0.5) {
        float2 winHalf = u.canvasSize * 0.5;
        float2 pWin = pt - winHalf;
        float featherR = min(min(winHalf.x, winHalf.y) * 0.45, 28.0);
        float dInsideWin = -sdRoundedBox(pWin, winHalf, featherR);
        float edgeFeather = smoothstep(0.0, 10.0, max(0.0, dInsideWin));
        float shadowAlpha = clamp((1.0 - boardShadow) * edgeFeather, 0.0, 0.72);
        dimOut.write(half4(0.0h, 0.0h, 0.0h, half(shadowAlpha)), gid);
        return;
    }

    float dBoard = sdRoundedBox(pt - bCenter, bHalf, u.cornerRadius);

    float targetDim = mix(0.08, 0.22, u.wallIsDark);
    float outerFade = mix(0.42, 1.0, exp(-max(0.0, dBoard) / (22.0 + 30.0 * u.spread)));
    float darkFloor = clamp(targetDim * outerFade, 0.015, 1.0);
    float clampedRoomDim = clamp(u.roomDim, 0.0, 1.0);
    float roomDimMask = (clampedRoomDim <= 0.001)
        ? 1.0
        : mix(1.0, darkFloor, pow(clampedRoomDim, 1.15));

    float finalDim = clamp(roomDimMask * boardShadow, 0.015, 1.0);
    dimOut.write(half4(half3(finalDim), 1.0h), gid);
}

// MARK: - Pass 2: Linear HDR Scene & Calibrated Bloom Source

kernel void pegboardSceneHDRKernel(
    texture2d<half, access::write> wallHDROut [[texture(0)]],
    texture2d<half, access::write> boardHDROut [[texture(1)]],
    texture2d<half, access::write> bloomSrcOut [[texture(2)]],
    constant MetalNeonParams& u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= boardHDROut.get_width() || gid.y >= boardHDROut.get_height()) return;

    float2 pt = (float2(gid) + 0.5) / u.scale;
    float px = 1.0 / u.scale;
    float2 bCenter = u.boardMin + u.boardSize * 0.5;
    float2 bHalf = u.boardSize * 0.5;
    float dBoard = sdRoundedBox(pt - bCenter, bHalf, u.cornerRadius);
    float3 neonRGB = sampleNeonColor(pt, u);

    // A. C²-Smooth Analytical 2D Area-Light Wall Neon Scatter
    float3 wallHDR = float3(0.0);
    float3 edgeBloomHDR = float3(0.0);

    if (u.brightness > 0.001) {
        float dOut = max(0.0, dBoard);

        float2 nPos = (pt - bCenter) / max(bHalf, float2(1.0));
        float silkyWave = 0.94 + 0.08 * sin(nPos.x * 2.1 + 0.4) * cos(nPos.y * 1.6 - 0.3);

        float2 ex = max(abs(pt - bCenter) - bHalf, 0.0);
        float cornerSmooth = (ex.x * ex.y) / (ex.x * ex.x + ex.y * ex.y + 12.0);
        float cornerAtten = 1.0 - 0.28 * cornerSmooth;

        float rGap = 1.6 + 2.2 * u.spread;
        float rWall = 9.5 + 24.0 * u.spread;
        float2 relAbs = abs(pt - bCenter) / max(bHalf, float2(1.0));
        float perimCoord = (relAbs.x > relAbs.y) ? pt.y : pt.x;
        float diodeRhythm = 1.0 + 0.055 * cos(perimCoord * 0.42) * exp(-dOut / 6.5);
        float gapEscape = diodeRhythm / pow(max(1.0, 1.0 + dOut / rGap), 2.45);
        float wallFlood = 1.0 / pow(max(1.0, 1.0 + dOut / rWall), 2.05);

        float2 edgeProx = min(pt, u.canvasSize - pt);
        float windowEdge = min(edgeProx.x, edgeProx.y);
        float roomFalloff = 0.68 + 0.32 * smoothstep(0.0, 26.0, windowEdge);

        float wallGain = pow(u.brightness, 1.15) * silkyWave * cornerAtten * roomFalloff;
        float radiance = wallGain * (4.8 * gapEscape + 1.12 * wallFlood);
        wallHDR = neonRGB * radiance;

        if (u.transparentWall > 0.5) {
            float availMargin = max(
                2.0,
                min(
                    min(u.boardMin.x, u.canvasSize.x - (u.boardMin.x + u.boardSize.x)),
                    min(u.boardMin.y, u.canvasSize.y - (u.boardMin.y + u.boardSize.y))
                )
            );
            float normOut = clamp(1.0 - dOut / max(availMargin - 1.5, 1.0), 0.0, 1.0);
            float auraEnvelope = (normOut <= 0.0001) ? 0.0 : pow(normOut, 1.85);
            wallHDR *= auraEnvelope;
        }

        if (dBoard > -0.8 && dBoard < 7.0) {
            float gapMask = smoothstep(-0.6, 0.5, dBoard) * exp(-max(0.0, dBoard) / 2.2);
            edgeBloomHDR = neonRGB * (wallGain * 4.2 * gapMask);
        }
    }

    // B. Matte Powder-Coated Steel Pegboard (Black / White) + Razor-Sharp Backlit Holes
    float boardMask = 1.0 - smoothstep(-px * 0.7, px * 0.7, dBoard);
    float3 boardHDR = float3(0.0);
    float3 holeBloomHDR = float3(0.0);

    if (boardMask > 0.001) {
        // 1. Matte powder-coated board surface
        float2 uvBoard = (pt - u.boardMin) / max(u.boardSize, float2(1.0));
        float edgeDist = max(0.0, -dBoard);
        float topCatch = (pt.y < u.boardMin.y + 1.8) ? smoothstep(1.8, 0.0, pt.y - u.boardMin.y) : 0.0;

        if (u.boardIsWhite < 0.5) {
            // Jet-black matte powder-coated steel (unchanged)
            float microGrain = (hash21(floor(pt * u.scale)) - 0.5) * 0.0012;
            float powderCloud = (fbm3(pt * 0.06) - 0.5) * 0.0009;
            float satinDiag = (uvBoard.x * 0.72 + uvBoard.y * 0.58 - 0.45) / 0.26;
            float satin = 0.0014 * (1.0 - uvBoard.y)
                + 0.0012 * exp(-(satinDiag * satinDiag));
            float3 steelBase = float3(0.0020, 0.0022, 0.0032) + float3(satin + microGrain + powderCloud);
            steelBase = max(steelBase, float3(0.0010));

            float outerFresnel = exp(-edgeDist / 1.15);
            steelBase += float3(0.007, 0.008, 0.011) * topCatch;
            steelBase += neonRGB * (u.brightness * 0.36 * outerFresnel);

            boardHDR = steelBase;
        } else {
            // Matte powder-coated white architectural pegboard (IKEA SKADIS-style)
            float clampedRoomDim = clamp(u.roomDim, 0.0, 1.0);
            float dimFactor = mix(1.85, 1.18, clampedRoomDim);
            float2 centered = uvBoard - float2(0.5, 0.42);
            float dome = 1.0 + 0.12 * (1.0 - uvBoard.y) - 0.14 * dot(centered, centered);
            float satinDiag = (uvBoard.x * 0.72 + uvBoard.y * 0.58 - 0.45) / 0.28;
            float satin = 0.05 * exp(-(satinDiag * satinDiag));
            float microGrain = (hash21(floor(pt * u.scale)) - 0.5) * 0.050;
            float powderCloud = (fbm3(pt * 0.06) - 0.5) * 0.030;
            float3 whiteBase = float3(1.00, 0.995, 0.985) * (dimFactor * dome + satin)
                + float3(microGrain + powderCloud);
            whiteBase = max(whiteBase, float3(0.08));

            float outerFresnel = exp(-edgeDist / 1.4);
            float outerBounce = exp(-edgeDist / (20.0 + 16.0 * u.spread));
            whiteBase += float3(0.24) * topCatch * mix(1.0, 0.45, clampedRoomDim);
            whiteBase += neonRGB * (u.brightness * 0.85 * outerFresnel);
            whiteBase += neonRGB * (u.brightness * 0.24 * outerBounce);

            boardHDR = whiteBase;
        }

        // 2. O(1) Perforated Circular Hole Grid SDF (guarded against 0-hole boards)
        float dHole = 1e6;
        float2 holeCenter = pt;
        int col = 0;
        int row = 0;
        if (u.holeCols > 0 && u.holeRows > 0) {
            float2 relGrid = pt - u.firstHole;
            float2 cellF = round(relGrid / max(u.holePitch, 1.0));
            col = clamp(int(cellF.x), 0, u.holeCols - 1);
            row = clamp(int(cellF.y), 0, u.holeRows - 1);
            holeCenter = u.firstHole + float2(float(col), float(row)) * u.holePitch;
            dHole = length(pt - holeCenter) - u.holeRadius;
        }

        // Crisp dual vertical stamped mounting slots along left/right edges
        float dSlot = sdMountingSlots(pt, u);
        bool isSlot = (dSlot < dHole);
        float dAperture = min(dHole, dSlot);

        if (dAperture < 1e5) {
            float apertureMask = 1.0 - smoothstep(-px * 0.6, px * 0.6, dAperture);
            float rimDist = max(0.0, dAperture) / 0.75;
            float rimBevel = exp(-(rimDist * rimDist)) * (1.0 - apertureMask);

            if (u.boardIsWhite < 0.5) {
                if (u.brightness <= 0.001) {
                    float2 local = pt - holeCenter;
                    float bottomRim = isSlot
                        ? (0.35 * rimBevel)
                        : (smoothstep(0.0, max(u.holeRadius * 0.8, 0.1), local.y) * rimBevel);
                    boardHDR += float3(0.018, 0.020, 0.026) * bottomRim;
                    boardHDR = mix(boardHDR, float3(0.0005, 0.0006, 0.0009), apertureMask);
                } else {
                    float2 samplePt = isSlot ? pt : holeCenter;
                    float3 holeNeon = sampleNeonColor(samplePt, u);
                    float wallField = backlitWallRadiance(samplePt, u);
                    float holeJitter = isSlot
                        ? 0.95
                        : (0.88 + 0.22 * hash21(float2(float(col) * 1.37 + 3.1, float(row) * 2.19 + 7.7)));

                    float radialNorm = isSlot ? 0.30 : clamp(length(pt - holeCenter) / max(u.holeRadius, 0.1), 0.0, 1.0);
                    float bevelFalloff = 1.0 - 0.62 * pow(max(1e-5, radialNorm), 2.8);

                    float baseLum = pow(u.brightness, 1.05) * wallField * holeJitter;
                    float holeRadiance = baseLum * 14.5 * bevelFalloff * (isSlot ? 0.62 : 1.0);
                    float3 holeHDR = holeNeon * holeRadiance;

                    boardHDR += holeNeon * (baseLum * 0.55 * rimBevel);
                    boardHDR = mix(boardHDR, holeHDR, apertureMask);

                    float bloomGain = 0.18 + 0.14 * u.spread;
                    holeBloomHDR = holeHDR * (apertureMask * bloomGain);
                }
            } else {
                if (u.brightness <= 0.001) {
                    float2 local = pt - holeCenter;
                    float bottomRim = isSlot
                        ? (0.35 * rimBevel)
                        : (smoothstep(0.0, max(u.holeRadius * 0.8, 0.1), local.y) * rimBevel);
                    boardHDR += float3(0.32, 0.33, 0.36) * bottomRim;

                    float3 cavityColor = float3(0.032, 0.035, 0.042);
                    if (!isSlot) {
                        float topShadow = smoothstep(0.0, max(u.holeRadius * 0.85, 0.1), -local.y);
                        cavityColor *= mix(1.0, 0.42, topShadow);
                    } else {
                        cavityColor *= 0.80;
                    }
                    boardHDR = mix(boardHDR, cavityColor, apertureMask);
                } else {
                    float2 samplePt = isSlot ? pt : holeCenter;
                    float3 holeNeon = sampleNeonColor(samplePt, u);
                    float wallField = backlitWallRadiance(samplePt, u);
                    float holeJitter = isSlot
                        ? 0.95
                        : (0.88 + 0.22 * hash21(float2(float(col) * 1.37 + 3.1, float(row) * 2.19 + 7.7)));

                    float radialNorm = isSlot ? 0.30 : clamp(length(pt - holeCenter) / max(u.holeRadius, 0.1), 0.0, 1.0);
                    float wallOcclusion = isSlot ? 0.88 : (1.0 - 0.55 * smoothstep(0.68, 1.0, radialNorm));
                    float bevelFalloff = mix(0.32, 1.0, pow(max(1e-5, 1.0 - radialNorm), 1.35));

                    float baseLum = pow(u.brightness, 1.05) * wallField * holeJitter;
                    float holeRadiance = baseLum * 7.8 * bevelFalloff * wallOcclusion * (isSlot ? 0.72 : 1.0);
                    float3 holeHDR = holeNeon * holeRadiance;

                    float2 local = pt - holeCenter;
                    float topCutShadow = isSlot
                        ? 0.12
                        : (0.24 * smoothstep(-0.2, 0.9, -local.y / max(u.holeRadius, 0.1)));
                    boardHDR *= (1.0 - topCutShadow * rimBevel);
                    boardHDR += holeNeon * (baseLum * 0.95 * rimBevel);
                    boardHDR = mix(boardHDR, holeHDR, apertureMask);

                    float bloomGain = 0.16 + 0.12 * u.spread;
                    holeBloomHDR = holeHDR * (apertureMask * bloomGain);
                }
            }
        }
    }

    wallHDROut.write(half4(half3(wallHDR), 1.0h), gid);
    boardHDROut.write(half4(half3(boardHDR), half(boardMask)), gid);
    bloomSrcOut.write(half4(half3(holeBloomHDR + edgeBloomHDR), 1.0h), gid);
}

// MARK: - Pass 3: Physically-Based 5-Mip Energy-Conserving Optical Bloom Pyramid

kernel void bloomDownsampleKernel(
    texture2d<half, access::sample> src [[texture(0)]],
    texture2d<half, access::write> dst [[texture(1)]],
    constant BloomParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    constexpr sampler s(filter::linear, address::clamp_to_edge);

    float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    float2 t = p.texelSize;

    float3 a = float3(src.sample(s, uv + float2(-2,  2) * t).rgb);
    float3 b = float3(src.sample(s, uv + float2( 0,  2) * t).rgb);
    float3 c = float3(src.sample(s, uv + float2( 2,  2) * t).rgb);
    float3 d = float3(src.sample(s, uv + float2(-2,  0) * t).rgb);
    float3 e = float3(src.sample(s, uv).rgb);
    float3 f = float3(src.sample(s, uv + float2( 2,  0) * t).rgb);
    float3 g = float3(src.sample(s, uv + float2(-2, -2) * t).rgb);
    float3 h = float3(src.sample(s, uv + float2( 0, -2) * t).rgb);
    float3 i = float3(src.sample(s, uv + float2( 2, -2) * t).rgb);

    float3 j = float3(src.sample(s, uv + float2(-1,  1) * t).rgb);
    float3 k = float3(src.sample(s, uv + float2( 1,  1) * t).rgb);
    float3 l = float3(src.sample(s, uv + float2(-1, -1) * t).rgb);
    float3 m = float3(src.sample(s, uv + float2( 1, -1) * t).rgb);

    float3 out = e * 0.125;
    out += (a + c + g + i) * 0.03125;
    out += (b + d + f + h) * 0.0625;
    out += (j + k + l + m) * 0.125;

    dst.write(half4(half3(max(out, 0.0)), 1.0h), gid);
}

kernel void bloomUpsampleKernel(
    texture2d<half, access::sample> lowRes [[texture(0)]],
    texture2d<half, access::read> highRes [[texture(1)]],
    texture2d<half, access::write> dst [[texture(2)]],
    constant BloomParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    constexpr sampler s(filter::linear, address::clamp_to_edge);

    float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    float2 r = p.texelSize * p.filterRadius;

    float3 sum = float3(0.0);
    sum += float3(lowRes.sample(s, uv + float2(-1,  1) * r).rgb) * 1.0;
    sum += float3(lowRes.sample(s, uv + float2( 0,  1) * r).rgb) * 2.0;
    sum += float3(lowRes.sample(s, uv + float2( 1,  1) * r).rgb) * 1.0;
    sum += float3(lowRes.sample(s, uv + float2(-1,  0) * r).rgb) * 2.0;
    sum += float3(lowRes.sample(s, uv).rgb)                      * 4.0;
    sum += float3(lowRes.sample(s, uv + float2( 1,  0) * r).rgb) * 2.0;
    sum += float3(lowRes.sample(s, uv + float2(-1, -1) * r).rgb) * 1.0;
    sum += float3(lowRes.sample(s, uv + float2( 0, -1) * r).rgb) * 2.0;
    sum += float3(lowRes.sample(s, uv + float2( 1, -1) * r).rgb) * 1.0;
    sum *= (1.0 / 16.0);

    float3 base = float3(highRes.read(gid).rgb);
    dst.write(half4(half3(base + sum * p.weight), 1.0h), gid);
}

// MARK: - Pass 4: Filmic Neon Tone Mapping + Guarded Triangular-PDF Dithering

kernel void pegboardCompositeKernel(
    texture2d<half, access::read> wallHDRTex [[texture(0)]],
    texture2d<half, access::read> boardHDRTex [[texture(1)]],
    texture2d<half, access::sample> bloomTex [[texture(2)]],
    texture2d<half, access::write> wallNeonOut [[texture(3)]],
    texture2d<half, access::write> boardFinalOut [[texture(4)]],
    constant CompositeParams& c [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= boardFinalOut.get_width() || gid.y >= boardFinalOut.get_height()) return;
    constexpr sampler s(filter::linear, address::clamp_to_edge);

    float2 uv = (float2(gid) + 0.5) / float2(boardFinalOut.get_width(), boardFinalOut.get_height());
    float3 bloomHDR = float3(bloomTex.sample(s, uv).rgb) * c.bloomIntensity;

    // Triangular-PDF dithering (+/- 0.5 LSB) eliminates 8-bit banding, guarded against pure black speckle
    float dither = (hash21(float2(gid)) + hash21(float2(gid) + float2(13.7, 29.3)) - 1.0) / 255.0;

    // 1. Wall neon light (hyper-saturated electric neon scatter + smooth optical edge bloom)
    float3 wallLinear = float3(wallHDRTex.read(gid).rgb) + bloomHDR * 0.40;
    float3 wallMapped = neonFilmicTonemap(wallLinear);
    float wallDitherMask = step(0.0005, max(wallMapped.r, max(wallMapped.g, wallMapped.b)));
    float3 wallTone = clamp(wallMapped + dither * wallDitherMask, 0.0, 1.0);
    if (c.transparentWall > 0.5) {
        float2 winSize = float2(float(wallNeonOut.get_width()), float(wallNeonOut.get_height()));
        float2 winHalf = winSize * 0.5;
        float2 pWin = (float2(gid) + 0.5) - winHalf;
        float scalePx = max(c.scale, 1.0);
        float featherR = min(min(winHalf.x, winHalf.y) * 0.45, 30.0 * scalePx);
        float dInsideWin = -sdRoundedBox(pWin, winHalf, featherR);
        float edgeFeather = smoothstep(0.0, 20.0 * scalePx, max(0.0, dInsideWin));
        edgeFeather = edgeFeather * edgeFeather;
        float3 featheredTone = wallTone * edgeFeather;
        float peak = max(featheredTone.r, max(featheredTone.g, featheredTone.b));
        float neonAlpha = (peak <= 0.0005) ? 0.0 : clamp(pow(peak, 0.88), 0.0, 1.0);
        float3 premulRGB = min(featheredTone, float3(neonAlpha));
        wallNeonOut.write(half4(half3(premulRGB), half(neonAlpha)), gid);
    } else {
        wallNeonOut.write(half4(half3(wallTone), 1.0h), gid);
    }

    // 2. Matte black/white steel pegboard + blazing HDR holes + crisp tight optical diffraction bloom
    half4 boardSample = boardHDRTex.read(gid);
    float alpha = float(boardSample.a);
    float3 boardLinear = float3(boardSample.rgb) + bloomHDR;
    float3 boardMapped = neonFilmicTonemap(boardLinear);
    float boardDitherMask = step(0.0005, max(boardMapped.r, max(boardMapped.g, boardMapped.b)));
    float3 boardTone = clamp(boardMapped + dither * boardDitherMask, 0.0, 1.0);
    boardFinalOut.write(half4(half3(boardTone * alpha), half(alpha)), gid);
}
"""#

// MARK: - PegboardMetalRenderer

/// ペグボード用のスレッドセーフな Metal レンダラ＋LRU キャッシュ。
/// Metal デバイス非対応やシェーダコンパイル失敗時はクラッシュせず nil を返す。
final class PegboardMetalRenderer: @unchecked Sendable {

    static let shared = PegboardMetalRenderer()

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves", category: "PegboardMetal")

    private static let maxTextureDimension: CGFloat = 4096
    private static let maxCacheEntries = 12

    struct RenderRequest {
        let canvasSize: CGSize
        let displayScale: CGFloat
        let boardRect: CGRect
        let cornerRadius: CGFloat
        let firstHole: CGPoint
        let holePitch: CGFloat
        let holeRadius: CGFloat
        let holeCols: Int
        let holeRows: Int
        let neonRGB1: SIMD3<Float>
        let neonRGB2: SIMD3<Float>
        let neonRGB3: SIMD3<Float>
        let brightness: Double
        let spread: Double
        let roomDim: Double
        let wallIsDark: Bool
        let boardIsWhite: Bool
        let transparentWall: Bool
        let colorPhase: Double

        init(
            canvasSize: CGSize,
            displayScale: CGFloat,
            boardRect: CGRect,
            cornerRadius: CGFloat,
            firstHole: CGPoint,
            holePitch: CGFloat,
            holeRadius: CGFloat,
            holeCols: Int,
            holeRows: Int,
            neonRGB1: SIMD3<Float>,
            neonRGB2: SIMD3<Float>,
            neonRGB3: SIMD3<Float>,
            brightness: Double,
            spread: Double,
            roomDim: Double,
            wallIsDark: Bool,
            boardIsWhite: Bool,
            transparentWall: Bool,
            colorPhase: Double = 0.0
        ) {
            self.canvasSize = canvasSize
            self.displayScale = displayScale
            self.boardRect = boardRect
            self.cornerRadius = cornerRadius
            self.firstHole = firstHole
            self.holePitch = holePitch
            self.holeRadius = holeRadius
            self.holeCols = holeCols
            self.holeRows = holeRows
            self.neonRGB1 = neonRGB1
            self.neonRGB2 = neonRGB2
            self.neonRGB3 = neonRGB3
            self.brightness = brightness
            self.spread = spread
            self.roomDim = roomDim
            self.wallIsDark = wallIsDark
            self.boardIsWhite = boardIsWhite
            self.transparentWall = transparentWall
            self.colorPhase = colorPhase
        }
    }

    struct RenderedLayers: @unchecked Sendable {
        let wallDim: CGImage
        let wallNeon: CGImage
        let boardFinal: CGImage
        let scale: CGFloat
        let isTransparentWall: Bool
    }

    private struct Pipeline {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let wallDimPipe: MTLComputePipelineState
        let sceneHDRPipe: MTLComputePipelineState
        let downsamplePipe: MTLComputePipelineState
        let upsamplePipe: MTLComputePipelineState
        let compositePipe: MTLComputePipelineState
    }

    private struct CacheKey: Hashable {
        let canvasW: Int
        let canvasH: Int
        let scaleQ: Int
        let boardMinX: Int
        let boardMinY: Int
        let boardW: Int
        let boardH: Int
        let cornerRadiusQ: Int
        let firstHoleX: Int
        let firstHoleY: Int
        let holePitchQ: Int
        let holeRadiusQ: Int
        let holeCols: Int
        let holeRows: Int
        let neon1R: Int, neon1G: Int, neon1B: Int
        let neon2R: Int, neon2G: Int, neon2B: Int
        let neon3R: Int, neon3G: Int, neon3B: Int
        let brightnessQ: Int
        let spreadQ: Int
        let roomDimQ: Int
        let wallIsDark: Bool
        let boardIsWhite: Bool
        let transparentWall: Bool
        let colorPhaseQ: Int
    }

    private let pipeline: Pipeline?
    private let srgbColorSpace: CGColorSpace?

    private let lock = NSLock()
    private var cache: [CacheKey: RenderedLayers] = [:]
    private var cacheOrder: [CacheKey] = []
    private var didLogFirstRender = false

    private init() {
        self.srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        if srgbColorSpace == nil {
            Self.logger.error("pegboard Metal init failed: unable to create sRGB CGColorSpace")
        }

        let initStart = CFAbsoluteTimeGetCurrent()
        guard let device = MTLCreateSystemDefaultDevice() else {
            Self.logger.error("pegboard Metal init failed: MTLCreateSystemDefaultDevice returned nil")
            self.pipeline = nil
            return
        }
        guard let queue = device.makeCommandQueue() else {
            Self.logger.error("pegboard Metal init failed: makeCommandQueue returned nil on \(device.name, privacy: .public)")
            self.pipeline = nil
            return
        }

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: pegboardMSLSource, options: nil)
        } catch {
            Self.logger.error("pegboard Metal shader compile failed on \(device.name, privacy: .public): \(String(describing: error), privacy: .public)")
            self.pipeline = nil
            return
        }

        guard let wallDimPipe = Self.makePipeline(device: device, library: library, name: "pegboardWallDimKernel"),
              let sceneHDRPipe = Self.makePipeline(device: device, library: library, name: "pegboardSceneHDRKernel"),
              let downsamplePipe = Self.makePipeline(device: device, library: library, name: "bloomDownsampleKernel"),
              let upsamplePipe = Self.makePipeline(device: device, library: library, name: "bloomUpsampleKernel"),
              let compositePipe = Self.makePipeline(device: device, library: library, name: "pegboardCompositeKernel")
        else {
            self.pipeline = nil
            return
        }

        self.pipeline = Pipeline(
            device: device,
            queue: queue,
            wallDimPipe: wallDimPipe,
            sceneHDRPipe: sceneHDRPipe,
            downsamplePipe: downsamplePipe,
            upsamplePipe: upsamplePipe,
            compositePipe: compositePipe
        )
        let compileMs = (CFAbsoluteTimeGetCurrent() - initStart) * 1000.0
        Self.logger.notice("pegboard Metal initialized: device=\(device.name, privacy: .public) compileMs=\(String(format: "%.2f", compileMs), privacy: .public)")
    }

    private static func makePipeline(
        device: MTLDevice,
        library: MTLLibrary,
        name: String
    ) -> MTLComputePipelineState? {
        guard let fn = library.makeFunction(name: name) else {
            logger.error("pegboard Metal kernel function missing: \(name, privacy: .public)")
            return nil
        }
        do {
            return try device.makeComputePipelineState(function: fn)
        } catch {
            logger.error("pegboard Metal pipeline creation failed for \(name, privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    func render(_ request: RenderRequest) -> RenderedLayers? {
        guard let pipeline, let colorSpace = srgbColorSpace else { return nil }
        guard request.canvasSize.width > 0, request.canvasSize.height > 0 else { return nil }

        let requestedScale = max(1.0, request.displayScale)
        let rawW = request.canvasSize.width * requestedScale
        let rawH = request.canvasSize.height * requestedScale
        let maxRaw = max(rawW, rawH)
        let effectiveScale: CGFloat = maxRaw > Self.maxTextureDimension
            ? max(0.25, requestedScale * (Self.maxTextureDimension / maxRaw))
            : requestedScale

        let pixelW = max(1, min(Int(Self.maxTextureDimension), Int((request.canvasSize.width * effectiveScale).rounded())))
        let pixelH = max(1, min(Int(Self.maxTextureDimension), Int((request.canvasSize.height * effectiveScale).rounded())))

        let clampedRoomDim = min(1.0, max(0.0, request.roomDim))
        let colorPhaseQ: Int
        let shaderColorPhase: Float
        if request.colorPhase <= 0.0001 {
            colorPhaseQ = 0
            shaderColorPhase = 0.0
        } else {
            let rem = request.colorPhase.truncatingRemainder(dividingBy: 1.0)
            let clampedPhase = rem < 0.0 ? rem + 1.0 : rem
            let step = Int((clampedPhase * 48.0).rounded()) % 48
            // 0 は静的モード専用に予約し、Flow モードの 48 巡回ステップは 1...48 へ割り当てる
            // (周回境界で静的モードへ1フレーム跳ねるのを防ぐ)
            colorPhaseQ = step == 0 ? 48 : step
            shaderColorPhase = step == 0 ? 0.0005 : Float(step) / 48.0
        }
        let key = CacheKey(
            canvasW: Int((request.canvasSize.width * 2).rounded()),
            canvasH: Int((request.canvasSize.height * 2).rounded()),
            scaleQ: Int((effectiveScale * 100).rounded()),
            boardMinX: Int((request.boardRect.minX * 2).rounded()),
            boardMinY: Int((request.boardRect.minY * 2).rounded()),
            boardW: Int((request.boardRect.width * 2).rounded()),
            boardH: Int((request.boardRect.height * 2).rounded()),
            cornerRadiusQ: Int((request.cornerRadius * 10).rounded()),
            firstHoleX: Int((request.firstHole.x * 2).rounded()),
            firstHoleY: Int((request.firstHole.y * 2).rounded()),
            holePitchQ: Int((request.holePitch * 10).rounded()),
            holeRadiusQ: Int((request.holeRadius * 20).rounded()),
            holeCols: request.holeCols,
            holeRows: request.holeRows,
            neon1R: Int((request.neonRGB1.x * 1000).rounded()),
            neon1G: Int((request.neonRGB1.y * 1000).rounded()),
            neon1B: Int((request.neonRGB1.z * 1000).rounded()),
            neon2R: Int((request.neonRGB2.x * 1000).rounded()),
            neon2G: Int((request.neonRGB2.y * 1000).rounded()),
            neon2B: Int((request.neonRGB2.z * 1000).rounded()),
            neon3R: Int((request.neonRGB3.x * 1000).rounded()),
            neon3G: Int((request.neonRGB3.y * 1000).rounded()),
            neon3B: Int((request.neonRGB3.z * 1000).rounded()),
            brightnessQ: Int((request.brightness * 1000).rounded()),
            spreadQ: Int((request.spread * 1000).rounded()),
            roomDimQ: Int((clampedRoomDim * 1000).rounded()),
            wallIsDark: request.wallIsDark,
            boardIsWhite: request.boardIsWhite,
            transparentWall: request.transparentWall,
            colorPhaseQ: colorPhaseQ
        )

        lock.lock()
        if let cached = cache[key] {
            if let idx = cacheOrder.firstIndex(of: key) {
                cacheOrder.remove(at: idx)
                cacheOrder.append(key)
            }
            lock.unlock()
            return cached
        }
        lock.unlock()

        let t0 = CFAbsoluteTimeGetCurrent()
        let params = MetalNeonParams(
            canvasSize: SIMD2<Float>(Float(request.canvasSize.width), Float(request.canvasSize.height)),
            pixelSize: SIMD2<Float>(Float(pixelW), Float(pixelH)),
            boardMin: SIMD2<Float>(Float(request.boardRect.minX), Float(request.boardRect.minY)),
            boardSize: SIMD2<Float>(Float(request.boardRect.width), Float(request.boardRect.height)),
            firstHole: SIMD2<Float>(Float(request.firstHole.x), Float(request.firstHole.y)),
            scale: Float(effectiveScale),
            cornerRadius: Float(request.cornerRadius),
            holePitch: Float(request.holePitch),
            holeRadius: Float(request.holeRadius),
            holeCols: Int32(max(0, request.holeCols)),
            holeRows: Int32(max(0, request.holeRows)),
            neonRGB1: SIMD4<Float>(request.neonRGB1.x, request.neonRGB1.y, request.neonRGB1.z, 0),
            neonRGB2: SIMD4<Float>(request.neonRGB2.x, request.neonRGB2.y, request.neonRGB2.z, 0),
            neonRGB3: SIMD4<Float>(request.neonRGB3.x, request.neonRGB3.y, request.neonRGB3.z, 0),
            brightness: Float(request.brightness),
            spread: Float(request.spread),
            wallIsDark: request.wallIsDark ? 1.0 : 0.0,
            boardIsWhite: request.boardIsWhite ? 1.0 : 0.0,
            roomDim: Float(clampedRoomDim),
            transparentWall: request.transparentWall ? 1.0 : 0.0,
            colorPhase: shaderColorPhase,
            _pad2: 0
        )

        guard let layers = executeGPU(
            pipeline: pipeline,
            colorSpace: colorSpace,
            params: params,
            pixelW: pixelW,
            pixelH: pixelH,
            effectiveScale: effectiveScale,
            transparentWall: request.transparentWall
        ) else {
            return nil
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        lock.lock()
        cache[key] = layers
        if let idx = cacheOrder.firstIndex(of: key) {
            cacheOrder.remove(at: idx)
        }
        cacheOrder.append(key)
        while cacheOrder.count > Self.maxCacheEntries {
            let oldest = cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
        let isFirst = !didLogFirstRender
        didLogFirstRender = true
        lock.unlock()

        let msStr = String(format: "%.2f", elapsedMs)
        let scaleStr = String(format: "%.2f", effectiveScale)
        let boardLabel = request.boardIsWhite ? "white" : "black"
        let bgLabel = request.transparentWall ? "transparent" : "wall"
        let roomDimStr = String(format: "%.2f", clampedRoomDim)
        if isFirst {
            Self.logger.notice("pegboard Metal first render: \(pixelW, privacy: .public)x\(pixelH, privacy: .public) scale=\(scaleStr, privacy: .public) board=\(boardLabel, privacy: .public) bg=\(bgLabel, privacy: .public) roomDim=\(roomDimStr, privacy: .public) timeMs=\(msStr, privacy: .public)")
        } else {
            Self.logger.debug("pegboard Metal render: \(pixelW, privacy: .public)x\(pixelH, privacy: .public) scale=\(scaleStr, privacy: .public) board=\(boardLabel, privacy: .public) bg=\(bgLabel, privacy: .public) roomDim=\(roomDimStr, privacy: .public) timeMs=\(msStr, privacy: .public)")
        }

        return layers
    }

    // MARK: - Private GPU Execution

    private func executeGPU(
        pipeline: Pipeline,
        colorSpace: CGColorSpace,
        params: MetalNeonParams,
        pixelW: Int,
        pixelH: Int,
        effectiveScale: CGFloat,
        transparentWall: Bool
    ) -> RenderedLayers? {
        let readbackStorageMode: MTLStorageMode = pipeline.device.hasUnifiedMemory ? .shared : .managed

        guard let wallDimTex = makeTexture(device: pipeline.device, w: pixelW, h: pixelH, format: .rgba8Unorm, usage: [.shaderWrite], storageMode: readbackStorageMode),
              let wallHDRTex = makeTexture(device: pipeline.device, w: pixelW, h: pixelH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private),
              let boardHDRTex = makeTexture(device: pipeline.device, w: pixelW, h: pixelH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private),
              let bloomSrcTex = makeTexture(device: pipeline.device, w: pixelW, h: pixelH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private),
              let wallNeonTex = makeTexture(device: pipeline.device, w: pixelW, h: pixelH, format: .rgba8Unorm, usage: [.shaderWrite], storageMode: readbackStorageMode),
              let boardFinalTex = makeTexture(device: pipeline.device, w: pixelW, h: pixelH, format: .rgba8Unorm, usage: [.shaderWrite], storageMode: readbackStorageMode)
        else {
            Self.logger.error("pegboard Metal texture allocation failed for \(pixelW, privacy: .public)x\(pixelH, privacy: .public)")
            return nil
        }

        let mipCount = 5
        var downMips: [MTLTexture] = []
        var upMips: [MTLTexture] = []
        downMips.reserveCapacity(mipCount)
        upMips.reserveCapacity(mipCount - 1)
        var mw = pixelW
        var mh = pixelH
        for i in 0..<mipCount {
            mw = max(1, mw / 2)
            mh = max(1, mh / 2)
            guard let down = makeTexture(device: pipeline.device, w: mw, h: mh, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private) else {
                Self.logger.error("pegboard Metal bloom downsample mip allocation failed at \(mw, privacy: .public)x\(mh, privacy: .public)")
                return nil
            }
            downMips.append(down)
            if i < mipCount - 1 {
                guard let up = makeTexture(device: pipeline.device, w: mw, h: mh, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storageMode: .private) else {
                    Self.logger.error("pegboard Metal bloom upsample mip allocation failed at \(mw, privacy: .public)x\(mh, privacy: .public)")
                    return nil
                }
                upMips.append(up)
            }
        }

        guard let cmd = pipeline.queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder()
        else {
            Self.logger.error("pegboard Metal failed to create command buffer or compute encoder")
            return nil
        }

        var u = params

        // Pass 1: Wall Dimming & Board Shadow
        enc.setTexture(wallDimTex, index: 0)
        enc.setBytes(&u, length: MemoryLayout<MetalNeonParams>.stride, index: 0)
        dispatch(enc, pipe: pipeline.wallDimPipe, w: pixelW, h: pixelH)

        // Pass 2: Linear HDR Scene & Bloom Source
        enc.setTexture(wallHDRTex, index: 0)
        enc.setTexture(boardHDRTex, index: 1)
        enc.setTexture(bloomSrcTex, index: 2)
        enc.setBytes(&u, length: MemoryLayout<MetalNeonParams>.stride, index: 0)
        dispatch(enc, pipe: pipeline.sceneHDRPipe, w: pixelW, h: pixelH)

        // Pass 3a: 5-Mip 13-Tap Downsample
        for i in 0..<mipCount {
            let src = (i == 0) ? bloomSrcTex : downMips[i - 1]
            let dst = downMips[i]
            var bp = BloomParams(
                texelSize: SIMD2<Float>(1.0 / Float(src.width), 1.0 / Float(src.height)),
                filterRadius: 1.0,
                weight: 1.0
            )
            enc.setTexture(src, index: 0)
            enc.setTexture(dst, index: 1)
            enc.setBytes(&bp, length: MemoryLayout<BloomParams>.stride, index: 0)
            dispatch(enc, pipe: pipeline.downsamplePipe, w: dst.width, h: dst.height)
        }

        // Pass 3b: 9-Tap Tent Upsample
        let mipWeights: [Float] = [0.40, 0.18, 0.08, 0.03]
        for i in stride(from: mipCount - 2, through: 0, by: -1) {
            let low = (i == mipCount - 2) ? downMips[i + 1] : upMips[i + 1]
            let high = downMips[i]
            let dst = upMips[i]
            var bp = BloomParams(
                texelSize: SIMD2<Float>(1.0 / Float(low.width), 1.0 / Float(low.height)),
                filterRadius: 0.95 + 0.45 * params.spread,
                weight: mipWeights[i]
            )
            enc.setTexture(low, index: 0)
            enc.setTexture(high, index: 1)
            enc.setTexture(dst, index: 2)
            enc.setBytes(&bp, length: MemoryLayout<BloomParams>.stride, index: 0)
            dispatch(enc, pipe: pipeline.upsamplePipe, w: dst.width, h: dst.height)
        }

        // Pass 4: AgX Punchy Filmic Tone Mapping + Guarded Dithering
        var cp = CompositeParams(
            bloomIntensity: 0.11 + 0.10 * params.spread,
            transparentWall: params.transparentWall,
            scale: params.scale
        )
        enc.setTexture(wallHDRTex, index: 0)
        enc.setTexture(boardHDRTex, index: 1)
        enc.setTexture(upMips[0], index: 2)
        enc.setTexture(wallNeonTex, index: 3)
        enc.setTexture(boardFinalTex, index: 4)
        enc.setBytes(&cp, length: MemoryLayout<CompositeParams>.stride, index: 0)
        dispatch(enc, pipe: pipeline.compositePipe, w: pixelW, h: pixelH)

        enc.endEncoding()

        if !pipeline.device.hasUnifiedMemory {
            guard let blit = cmd.makeBlitCommandEncoder() else {
                Self.logger.error("pegboard Metal failed to create blit command encoder for managed texture synchronization")
                return nil
            }
            blit.synchronize(resource: wallDimTex)
            blit.synchronize(resource: wallNeonTex)
            blit.synchronize(resource: boardFinalTex)
            blit.endEncoding()
        }

        cmd.commit()
        cmd.waitUntilCompleted()

        if cmd.status == .error {
            let errDesc = cmd.error.map { String(describing: $0) } ?? "unknown"
            Self.logger.error("pegboard Metal command buffer failed: \(errDesc, privacy: .public)")
            return nil
        }

        guard let wallDim = makeCGImage(from: wallDimTex, colorSpace: colorSpace, premultiplied: transparentWall),
              let wallNeon = makeCGImage(from: wallNeonTex, colorSpace: colorSpace, premultiplied: transparentWall),
              let boardFinal = makeCGImage(from: boardFinalTex, colorSpace: colorSpace, premultiplied: true)
        else {
            Self.logger.error("pegboard Metal CGImage conversion failed for \(pixelW, privacy: .public)x\(pixelH, privacy: .public)")
            return nil
        }

        return RenderedLayers(
            wallDim: wallDim,
            wallNeon: wallNeon,
            boardFinal: boardFinal,
            scale: effectiveScale,
            isTransparentWall: transparentWall
        )
    }

    private func makeTexture(
        device: MTLDevice,
        w: Int,
        h: Int,
        format: MTLPixelFormat,
        usage: MTLTextureUsage,
        storageMode: MTLStorageMode
    ) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format,
            width: max(1, w),
            height: max(1, h),
            mipmapped: false
        )
        desc.usage = usage
        desc.storageMode = storageMode
        return device.makeTexture(descriptor: desc)
    }

    private func dispatch(
        _ enc: MTLComputeCommandEncoder,
        pipe: MTLComputePipelineState,
        w: Int,
        h: Int
    ) {
        enc.setComputePipelineState(pipe)
        let tgW = max(1, min(16, pipe.threadExecutionWidth))
        let tgH = max(1, min(16, pipe.maxTotalThreadsPerThreadgroup / tgW))
        let tgSize = MTLSize(width: tgW, height: tgH, depth: 1)
        let groups = MTLSize(
            width: (w + tgW - 1) / tgW,
            height: (h + tgH - 1) / tgH,
            depth: 1
        )
        enc.dispatchThreadgroups(groups, threadsPerThreadgroup: tgSize)
    }

    private func makeCGImage(
        from tex: MTLTexture,
        colorSpace: CGColorSpace,
        premultiplied: Bool
    ) -> CGImage? {
        let w = tex.width
        let h = tex.height
        let bpr = w * 4
        var bytes = [UInt8](repeating: 0, count: bpr * h)
        tex.getBytes(&bytes, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let alphaInfo: CGImageAlphaInfo = premultiplied ? .premultipliedLast : .noneSkipLast
        let bitmapInfo = CGBitmapInfo(rawValue: alphaInfo.rawValue)
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bpr,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
