//
//  ModularRackMetalRenderer.swift
//  Sleeves
//
//  モジュラーラックプラグイン用の Apple Metal PBR スタジオクローム＆キュービーレンダラ。
//  - modularBackdropKernel: 2.5D パースのマット粉体塗装スチール製キュービー内壁
//    (天井オーバーハング落ち影・3DボックスAO・微細粉体グレイン・棚ダボ穴・
//    占有レコードの背面/床面ソフトシャドウ・Open Back 透過モード対応)
//  - modularHardwareKernel: 2×2 回転グリッド4x MSAA付き PBR スタジオ環境マップ描画
//    (水平・垂直クロームチューブ・球形ボールジョイント・ソケットAO・
//    鏡面クローム脚・3Dベベルグライドカラー・チャコールラバーパッド・接地影)
//
//  MSLソースは Swift 文字列として埋め込み、実行時に device.makeLibrary(source:options:) で
//  コンパイルする(.metal ファイルをターゲットに含めないことで Metal Toolchain 非導入環境でもビルド可能)。
//

import CoreGraphics
import Foundation
import Metal
import os

// MARK: - ABI-Safe GPU Uniform Struct

/// Backdrop / Hardware 共通ユニフォーム。
/// Swift と MSL の両方で暗黙パディングが生じない厳密レイアウト (80バイト、16バイト整列)。
private struct ModularRackUniforms {
    var canvasSize: SIMD2<Float>    // offset 0,  size 8  (points)
    var pixelSize: SIMD2<Float>     // offset 8,  size 8  (pixels)
    var panelBaseRGB: SIMD4<Float>  // offset 16, size 16 (.xyz: linear RGB, .w: isDark 0/1)
    var scale: Float                // offset 32, size 4  (effective pixels per point)
    var pipeRadius: Float           // offset 36, size 4  (points)
    var ballRadius: Float           // offset 40, size 4  (points)
    var footHeight: Float           // offset 44, size 4  (points)
    var depth: Float                // offset 48, size 4  (0...1)
    var finishMode: Int32           // offset 52, size 4  (0=chrome, 1=blackChrome, 2=brass)
    var isOpenBack: Int32           // offset 56, size 4  (0=enclosed, 1=open)
    var cols: Int32                 // offset 60, size 4
    var rows: Int32                 // offset 64, size 4
    var occupiedCount: Int32        // offset 68, size 4
    var isGraphite: Int32           // offset 72, size 4
    var cellSize: Float             // offset 76, size 4  (-> 80 bytes, 16-byte aligned)
}

// MARK: - Embedded Metal Shading Language Source

private let modularRackMSLSource = #"""
#include <metal_stdlib>
using namespace metal;

struct ModularRackUniforms {
    float2 canvasSize;
    float2 pixelSize;
    float4 panelBaseRGB;
    float scale;
    float pipeRadius;
    float ballRadius;
    float footHeight;
    float depth;
    int finishMode;
    int isOpenBack;
    int cols;
    int rows;
    int occupiedCount;
    int isGraphite;
    float cellSize;
};

// MARK: - Math Safety Helpers & Hash, Micro-Grain & Tone Mapping (Architectural Neutral AgX)

static inline float sq(float x) { return x * x; }
static inline float safePow(float x, float y) { return (x <= 0.0) ? 0.0 : pow(x, y); }
static inline float3 safePow(float3 v, float y) {
    return float3(safePow(v.x, y), safePow(v.y, y), safePow(v.z, y));
}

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

static inline float fbm2(float2 p) {
    return 0.65 * valueNoise(p) + 0.35 * valueNoise(p * 2.07 + float2(13.1, 29.7));
}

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

/// 建築・製品写真向けのニュートラル AgX Filmic トーンマップ (リニアHDR -> sRGB [0,1])。
/// ハイライトの白飛びを滑らかにロールオフしつつ、クロームの深い黒帯と純白ソフトボックスを両立する。
static inline float3 architecturalAgX(float3 linearRGB) {
    float3 v = max(linearRGB, float3(0.0));
    float peak = max(v.r, max(v.g, v.b));
    if (peak <= 1e-6) return float3(0.0);

    float3 val = agxMat * v;
    const float minEv = -12.47393;
    const float maxEv = 4.026069;
    val = clamp(log2(max(val, float3(1e-10))), minEv, maxEv);
    val = (val - minEv) / (maxEv - minEv);
    val = agxDefaultContrastApprox(val);
    val = agxMatInv * val;
    val = clamp(val, 0.0, 1.0);

    float toe = smoothstep(0.0, 0.0010, peak);
    return val * toe;
}

/// マット粉体塗装パネル用の色忠実 sRGB 変換 (高輝度のみソフトロールオフし色相・明度を厳密保持)
static inline float3 linearToArchitecturalSRGB(float3 linearRGB) {
    float3 v = max(linearRGB, float3(0.0));
    // 1.0 超の微細なハイライトだけ緩やかにロールオフ
    float3 soft = v / (1.0 + max(v - 0.92, float3(0.0)) * 0.45);
    return safePow(clamp(soft, 0.0, 1.0), 1.0 / 2.2);
}

// MARK: - 3D Spherical Architectural Studio Environment Map
//
// 座標系: +X = 右, +Y = 下, +Z = カメラ方向 (手前)。
// USM Haller 製品写真に忠実な高コントラスト・スタジオ環境:
// - 明確な純白ソフトボックス帯 (上側オーバーヘッド + 左側ウィンドウ)
// - 鋭く深い近黒のネガティブフィル暗帯 (カメラ正面・赤道付近)
// - 温かみあるオフホワイトの床・右壁バウンス
// - 背面(-Z: 最外縁)は明るいクールシルバーに保ち、アニメ的な黒輪郭を完全に排除する。

static inline float3 sampleStudioEnv(float3 R, float roughness, float3 longMod) {
    float3 d = normalize(R);
    // ラフネスに応じて環境反射の境界を物理的にブラーする
    float rBlur = clamp(roughness * 1.4, 0.02, 0.55);

    // 1. 基準となるスタジオ・サイクロラマ (中明度シルバー〜暖色アイボリー)
    //    明るすぎない基礎輝度に抑えることで、純白ソフトボックスと深い黒帯の対比を際立たせる
    float upFactor = clamp(-d.y * 0.5 + 0.5, 0.0, 1.0);
    float3 env = mix(
        float3(0.42, 0.40, 0.37),   // 下側: 落ち着いた暖色床の陰影
        float3(0.68, 0.70, 0.74),   // 上側: ニュートラルクールな天井拡散
        smoothstep(0.18, 0.82, upFactor)
    );

    // 2. 右側＆下側の暖色オフホワイト・スタジオバウンス帯 (暗帯の向こう側に明るい銀反射を作る)
    float lowerBounce = exp(-sq((d.y - 0.66) / (0.17 + rBlur * 0.28))) * smoothstep(-0.35, 0.45, d.z);
    float rightBounce = exp(-sq((d.x - 0.66) / (0.17 + rBlur * 0.28))) * smoothstep(-0.35, 0.45, d.z);
    env += float3(1.18, 1.13, 1.04) * lowerBounce * mix(1.0, 0.45, roughness);
    env += float3(1.08, 1.04, 0.97) * rightBounce * mix(1.0, 0.45, roughness);

    // 3. 背面 (-Z: チューブ・球体の最外縁) の精密金属リム反射
    //    上・左外縁は明るく清潔なシルバー、下・右外縁は締まったミディアムスチール (黒輪郭にはしない)
    float backMask = (1.0 - smoothstep(-0.70, 0.15, d.z));
    float3 backSilver = mix(
        float3(0.30, 0.31, 0.34),
        float3(0.86, 0.87, 0.90),
        (1.0 - smoothstep(-0.55, 0.35, d.y * 0.65 + d.x * 0.35))
    );
    env = mix(env, backSilver, backMask * 0.78);

    // 4. 鋭いダーク・ネガティブフィル帯 (高コントラスト鏡面クロームの心臓部)
    //    カメラ正面 (d.z > 0.20) に水平ホライズン暗帯と垂直カメラ暗帯を配置し、
    //    水平チューブ・垂直チューブ・脚・球体のすべてに一貫した「漆黒の鏡面暗帯」を刻む
    float frontHemisphere = smoothstep(0.02 - rBlur * 0.25, 0.48 + rBlur * 0.20, d.z);

    // 4a. 水平チューブ＆球体赤道の暗帯 (d.y ∈ [-0.08, +0.34] にくっきりとした暗帯)
    float hDark = 1.0 - smoothstep(0.13 - rBlur * 0.06, 0.24 + rBlur * 0.32, abs(d.y - 0.13));
    // 4b. 垂直チューブ＆脚の暗帯 (d.x ∈ [-0.08, +0.34] にくっきりとした暗帯)
    float vDark = 1.0 - smoothstep(0.13 - rBlur * 0.06, 0.24 + rBlur * 0.32, abs(d.x - 0.13));

    // 水平・垂直それぞれの主方向に応じて暗帯をくっきり適用 (ソフトボックス領域は確実に逃がす)
    float horizAxis = smoothstep(0.30, 0.72, abs(d.y)) + (1.0 - smoothstep(0.18, 0.55, abs(d.x)));
    float vertAxis  = smoothstep(0.30, 0.72, abs(d.x)) + (1.0 - smoothstep(0.18, 0.55, abs(d.y)));
    float darkFlag = max(
        hDark * clamp(horizAxis, 0.0, 1.0),
        vDark * clamp(vertAxis, 0.0, 1.0)
    ) * frontHemisphere;

    // 球体の上左ソフトボックス窓だけは暗帯から完全に保護する
    float topLeftWindow = (1.0 - smoothstep(-0.48, -0.14, d.y)) * (1.0 - smoothstep(-0.25, 0.18, d.x));
    darkFlag *= (1.0 - 0.95 * topLeftWindow);

    float3 deepNegativeFill = float3(0.010, 0.011, 0.014);
    env = mix(env, deepNegativeFill, clamp(darkFlag * mix(0.98, 0.58, roughness), 0.0, 0.98));

    // 5. 二次的な細いスチール暗反射線 (下縁・右縁の手前に本物の多層映り込みを添える)
    float secDarkH = exp(-sq((d.y - 0.87) / (0.055 + rBlur * 0.14))) * (1.0 - smoothstep(-0.35, 0.45, d.z));
    float secDarkV = exp(-sq((d.x - 0.87) / (0.055 + rBlur * 0.14))) * (1.0 - smoothstep(-0.35, 0.45, d.z));
    float secDark = max(secDarkH, secDarkV) * mix(0.84, 0.22, roughness);
    env = mix(env, float3(0.032, 0.035, 0.042), secDark);

    // 6. 大型オーバーヘッド・ソフトボックス (d.y < -0.28 に限定し暗帯へ一切滲ませない)
    float overheadBand = exp(-sq((d.y + 0.56) / (0.14 + rBlur * 0.28)))
        * smoothstep(-0.18, 0.42, d.z);
    float overheadRazor = exp(-sq((d.y + 0.52) / (0.065 + rBlur * 0.18)))
        * smoothstep(0.05, 0.55, d.z);
    env += float3(3.6, 3.7, 3.9) * overheadBand * mix(1.0, 0.32, roughness);
    env += float3(6.8, 6.9, 7.2) * overheadRazor * mix(1.0, 0.18, roughness);

    // 7. 左側スタジオ・ウィンドウソフトボックス (d.x < -0.28 に限定し垂直チューブ左側に鋭い純白帯を生む)
    float leftBand = exp(-sq((d.x + 0.56) / (0.14 + rBlur * 0.28)))
        * smoothstep(-0.18, 0.42, d.z);
    float leftRazor = exp(-sq((d.x + 0.52) / (0.065 + rBlur * 0.18)))
        * smoothstep(0.05, 0.55, d.z);
    env += float3(3.2, 3.3, 3.5) * leftBand * mix(1.0, 0.30, roughness);
    env += float3(5.8, 5.9, 6.2) * leftRazor * mix(1.0, 0.18, roughness);

    // 8. 球体左上の精密ソフトボックス・キャッチライト (ボールジョイントの魚眼反射を宝石のように締める)
    float3 keyBoxDir = normalize(float3(-0.46, -0.54, 0.70));
    float keyDot = max(dot(d, keyBoxDir), 0.0);
    float keyWindow = smoothstep(0.92 - rBlur * 0.18, 0.975, keyDot);
    env += float3(5.5, 5.6, 5.9) * keyWindow * mix(1.0, 0.25, roughness);

    // 9. 最外縁の繊細なシルバーリムキャッチライト (輪郭が背景から美しく分離する)
    float outerRim = (1.0 - smoothstep(-0.88, -0.45, d.z));
    env += float3(0.32, 0.33, 0.36) * outerRim * mix(1.0, 0.35, roughness);

    // 10. チューブ長手方向や球面位置ごとの微細な空間変調
    env *= longMod;

    return max(env, float3(0.004));
}

// MARK: - PBR Metallic Surface Evaluation (Chrome / Matte Black / Brushed Brass)

static inline float3 fresnelSchlick(float cosTheta, float3 F0) {
    float t = clamp(1.0 - cosTheta, 0.0, 1.0);
    float t2 = t * t;
    return F0 + (1.0 - F0) * (t2 * t2 * t);
}

static inline float3 fresnelSchlickRoughness(float cosTheta, float3 F0, float roughness) {
    float t = clamp(1.0 - cosTheta, 0.0, 1.0);
    float t2 = t * t;
    return F0 + (max(float3(1.0 - roughness), F0) - F0) * (t2 * t2 * t);
}

static inline float distributionGGX(float NdotH, float roughness) {
    float a = roughness * roughness;
    float a2 = a * a;
    float d = (NdotH * NdotH) * (a2 - 1.0) + 1.0;
    return a2 / max(3.14159265 * d * d, 1e-5);
}

static inline float3 shadeMetalSurface(
    float3 N,
    int finishMode,
    float ao,
    float3 longMod,
    float brushedNoise
) {
    float3 V = float3(0.0, 0.0, 1.0);
    float NdotV = max(dot(N, V), 0.001);
    float3 R = reflect(-V, N);

    float metallic;
    float roughness;
    float3 baseAlbedo;
    float3 F0;

    if (finishMode == 0) {
        // Polished Chrome: 鏡面クローム鋼 (高コントラスト・超低ラフネス)
        metallic = 1.0;
        roughness = 0.055;
        baseAlbedo = float3(0.96, 0.965, 0.98);
        F0 = baseAlbedo;
    } else if (finishMode == 1) {
        // Matte Black: 深い建築用マット・サテンブラック粉体塗装スチール
        metallic = 0.12;
        roughness = 0.36;
        baseAlbedo = float3(0.007, 0.0075, 0.009);
        F0 = float3(0.042, 0.044, 0.048);
    } else {
        // Brushed Brass: 温かみと深みのある建築ヘアライン真鍮
        metallic = 1.0;
        roughness = clamp(0.16 + brushedNoise * 0.032, 0.11, 0.24);
        baseAlbedo = float3(0.95, 0.56, 0.13);
        F0 = baseAlbedo;
    }

    float3 F = (finishMode == 1)
        ? fresnelSchlickRoughness(NdotV, F0, roughness)
        : fresnelSchlick(NdotV, F0);
    float3 envSpec = sampleStudioEnv(R, roughness, longMod);

    // 鏡面 IBL 反射項 (マットブラックはラフネス減衰を掛けて白飛びを防ぐ)
    float envGain = (finishMode == 1) ? 0.38 : ((finishMode == 2) ? 0.82 : 1.0);
    float3 specular = envSpec * F * envGain;

    // 2灯のスタジオエリアライトによる GGX スペキュラ
    float3 L1 = normalize(float3(-0.34, -0.58, 0.74)); // 主ソフトボックス (左上)
    float3 L2 = normalize(float3( 0.42,  0.48, 0.77)); // 下右バウンスフィル
    float3 H1 = normalize(L1 + V);
    float3 H2 = normalize(L2 + V);
    float NdotL1 = max(dot(N, L1), 0.0);
    float NdotL2 = max(dot(N, L2), 0.0);
    float D1 = distributionGGX(max(dot(N, H1), 0.0), max(roughness, 0.08));
    float D2 = distributionGGX(max(dot(N, H2), 0.0), max(roughness * 1.4, 0.18));

    float specScale = (finishMode == 1) ? 0.32 : 0.14;
    specular += F * (D1 * NdotL1 * specScale) * float3(1.02, 1.02, 1.05);
    specular += F * (D2 * NdotL2 * specScale * 0.25) * float3(1.05, 1.00, 0.92);

    // 拡散反射項 (クローム・真鍮は 0、マットブラックのみサテン建築塗装の柔らかい拡散)
    float3 kD = (1.0 - F) * (1.0 - metallic);
    float hemi = clamp(-N.y * 0.5 + 0.5, 0.0, 1.0);
    float3 diffuseIrradiance = mix(float3(0.45, 0.44, 0.43), float3(1.35, 1.38, 1.42), hemi)
        + float3(0.85) * NdotL1;
    float3 diffuse = kD * baseAlbedo * diffuseIrradiance;

    // 物理 AO (ソケット接合部の凹みでは鏡面反射も自然に減衰させる)
    float specAO = mix(1.0, ao, 0.90);
    float3 color = diffuse * ao + specular * specAO;

    // ブラシド真鍮の微細なヘアライン輝度揺らぎ
    if (finishMode == 2) {
        color *= (1.0 + brushedNoise * 0.085);
    }

    return max(color, float3(0.0));
}

// MARK: - Kernel 1: Photorealistic Architectural Cubby Backdrop

kernel void modularBackdropKernel(
    texture2d<half, access::write> outTex [[texture(0)]],
    constant ModularRackUniforms& u [[buffer(0)]],
    device const float* nodeX [[buffer(1)]],
    device const float* nodeY [[buffer(2)]],
    device const float4* occupiedRects [[buffer(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;

    float2 pt = (float2(gid) + 0.5) / u.scale;
    float px = 1.0 / u.scale;

    // 対象ピクセルが属するキュービー (col, row) を検索
    int hitCol = -1;
    int hitRow = -1;
    for (int c = 0; c < u.cols; c++) {
        if (pt.x >= nodeX[c] && pt.x <= nodeX[c + 1]) {
            hitCol = c;
            break;
        }
    }
    for (int r = 0; r < u.rows; r++) {
        if (pt.y >= nodeY[r] && pt.y <= nodeY[r + 1]) {
            hitRow = r;
            break;
        }
    }

    if (hitCol < 0 || hitRow < 0) {
        outTex.write(half4(0.0h), gid);
        return;
    }

    // チューブ中心までわずかに潜り込ませ (pipeRadius * 0.65)、オーバーレイのチューブと
    // サブピクセル隙間を一切作らない。ただしキュービーパース基準は厳密に opening (pipeRadius) を使用
    float rPipe = max(u.pipeRadius, 1e-4);
    float ox0 = nodeX[hitCol] + rPipe;
    float ox1 = nodeX[hitCol + 1] - rPipe;
    float oy0 = nodeY[hitRow] + rPipe;
    float oy1 = nodeY[hitRow + 1] - rPipe;
    float ow = ox1 - ox0;
    float oh = oy1 - oy0;

    float padOverlap = rPipe * 0.55;
    if (pt.x < ox0 - padOverlap || pt.x > ox1 + padOverlap ||
        pt.y < oy0 - padOverlap || pt.y > oy1 + padOverlap ||
        ow <= 1.0 || oh <= 1.0) {
        outTex.write(half4(0.0h), gid);
        return;
    }

    // 2.5D パース背板矩形 (ModularGeometry.cubbyBackRect と完全一致)
    // 天井・側壁はレコード外側の余白内へ厳密に収め、床の奥行き recessBottom は
    // 必ず floorFrontGap より深くして背板/床シームがレコード下端の背後へ覗く配置にする
    float recessX = 0.0;
    float recessTop = 0.0;
    float recessBottom = 0.0;
    if (u.depth > 0.001 && ow > 2.0 && oh > 2.0) {
        float cellS = max(u.cellSize, 0.0);
        float sideRoom = max(0.0, (ow - cellS) * 0.5);
        float verticalRoom = max(0.0, oh - cellS);
        float frontGap = clamp(verticalRoom * 0.23, 7.0, 16.0);
        float topRoom = max(0.0, verticalRoom - frontGap);

        float desired = min(ow, oh) * (0.03 + u.depth * 0.075);
        float rawRecessTop = min(desired * 0.72, max(4.0, topRoom * 0.42));
        float rawRecessX = min(desired * 0.85, max(4.0, sideRoom * 0.72));
        float rawRecessBottom = min(oh * 0.24, frontGap + max(6.0, desired * 0.58));

        recessX = min(rawRecessX, ow * 0.35);
        recessTop = min(rawRecessTop, oh * 0.35);
        recessBottom = min(rawRecessBottom, oh * 0.35);
    }
    bool hasRecess = (recessX > 0.5 && recessTop > 0.5 && recessBottom > 0.5);
    float bx0 = ox0 + recessX;
    float bx1 = ox1 - recessX;
    float by0 = oy0 + recessTop;
    float by1 = oy1 - recessBottom;

    // 開口内でのクランプ座標
    float2 q = clamp(pt, float2(ox0, oy0), float2(ox1, oy1));

    // パネルリニアベース色
    float3 baseLinear = u.panelBaseRGB.xyz;
    bool isDark = (u.panelBaseRGB.w > 0.5);
    bool isGraphite = (u.isGraphite != 0);

    // 繊細なマット粉体塗装マイクログレイン (視認できないほど上品な質感)
    float grain = (hash21(floor(pt * u.scale)) - 0.5) * (isDark ? 0.004 : 0.012);
    float cloud = (fbm2(pt * 0.045) - 0.5) * (isDark ? 0.006 : 0.016);

    float dither = (hash21(float2(gid)) + hash21(float2(gid) + float2(13.7, 29.3)) - 1.0) / 255.0;

    // ------------------------------------------------------------------
    // Open Back モード: 背面透過・底面スチールトレイ＋極細サイドリップのみ
    // ------------------------------------------------------------------
    if (u.isOpenBack != 0) {
        float trayTopY = hasRecess ? by1 : max(oy0, oy1 - min(7.0, oh * 0.10));
        float trayH = max(oy1 - trayTopY, 0.5);

        // 底面台形の左右エッジ (depth > 0 のとき)
        float alpha = 0.0;
        float3 colLin = baseLinear;

        if (pt.y >= trayTopY - px && pt.y <= oy1 + padOverlap) {
            float tDepth = clamp((pt.y - trayTopY) / trayH, 0.0, 1.0); // 0=奥, 1=手前
            float leftEdge = hasRecess ? mix(bx0, ox0, tDepth) : ox0;
            float rightEdge = hasRecess ? mix(bx1, ox1, tDepth) : ox1;

            float dTop = trayTopY - pt.y;
            float dLeft = leftEdge - pt.x;
            float dRight = pt.x - rightEdge;
            float dTray = max(dTop, max(dLeft, dRight));
            float trayMask = 1.0 - smoothstep(-px * 0.7, px * 0.7, dTray);

            if (trayMask > 0.001) {
                float floorShade = mix(0.88, 1.08, smoothstep(0.0, 1.0, tDepth));
                // 手前縁の繊細な上方ハイライト
                float frontLip = exp(-sq((oy1 - 1.2 - pt.y) / 1.1)) * 0.08;
                // 奥縁の薄い鋼板エッジ
                float backEdgeShadow = exp(-max(0.0, pt.y - trayTopY) / 1.4) * 0.12;
                // 左右チャンネル近傍の軽いAO
                float sideDist = min(pt.x - leftEdge, rightEdge - pt.x);
                float sideAO = 1.0 - 0.14 * exp(-max(0.0, sideDist) / 7.0);

                colLin = baseLinear * (floorShade * sideAO * (1.0 - backEdgeShadow)) + float3(frontLip + grain);

                // 占有レコードの床面接地影 (トレイ内のみ: 締まった接地AO＋前方フェザー＋背面影)
                for (int i = 0; i < u.occupiedCount; i++) {
                    float4 r = occupiedRects[i];
                    if (r.z <= ox0 || r.x >= ox1 || r.w <= oy0 || r.y >= oy1) continue;
                    float midX = (r.x + r.z) * 0.5;
                    float rx0 = min(r.x + 1.0, midX);
                    float rx1 = max(r.z - 1.0, midX);
                    float dxTight = max(max(rx0 - pt.x, pt.x - rx1), 0.0);
                    float dxOuter = max(max(r.x - pt.x, pt.x - r.z), 0.0);
                    float dyContact = pt.y - r.w;

                    float horizContact = exp(-(dxTight * dxTight) / 6.0);
                    float contact = exp(-sq((dyContact - 0.6) / 1.3)) * horizContact * 0.34;
                    float fwdFeather = exp(-max(0.0, dyContact) / 4.2)
                        * smoothstep(-1.5, 0.8, dyContact)
                        * exp(-(dxOuter * dxOuter) / 52.0) * 0.12;
                    float rearShadow = exp(-max(0.0, -dyContact) / 4.2)
                        * (1.0 - smoothstep(-0.5, 1.8, dyContact))
                        * exp(-(dxOuter * dxOuter) / 36.0) * 0.20;
                    colLin *= clamp(1.0 - contact - fwdFeather - rearShadow, 0.28, 1.0);
                }

                // チューブチャンネルのリビール細溝
                float reveal = exp(-max(0.0, oy1 - pt.y) / 1.0) * 0.28;
                colLin *= (1.0 - reveal);
                alpha = trayMask;
            }
        }

        // 極細サイドチャンネルリップ (幅 1.8pt)
        if (alpha < 0.99 && pt.y >= oy0 - padOverlap && pt.y < trayTopY + px) {
            float lipW = 1.8;
            float dLipL = pt.x - (ox0 + lipW);
            float dLipR = (ox1 - lipW) - pt.x;
            float lipMask = max(
                1.0 - smoothstep(-px * 0.6, px * 0.6, max(ox0 - padOverlap - pt.x, dLipL)),
                1.0 - smoothstep(-px * 0.6, px * 0.6, max(dLipR, pt.x - (ox1 + padOverlap)))
            );
            if (lipMask > 0.001) {
                float3 lipCol = baseLinear * 0.88;
                colLin = mix(lipCol, colLin, alpha);
                alpha = max(alpha, lipMask * 0.68);
            }
        }

        if (alpha <= 0.001) {
            outTex.write(half4(0.0h), gid);
            return;
        }
        float3 srgb = clamp(linearToArchitecturalSRGB(colLin) + dither, 0.0, 1.0);
        outTex.write(half4(half3(srgb * alpha), half(alpha)), gid);
        return;
    }

    // ------------------------------------------------------------------
    // Enclosed モード: 5面キュービー (天井・床・左右側壁・背板)
    // ------------------------------------------------------------------
    // 0 = back, 1 = ceiling, 2 = floor, 3 = left wall, 4 = right wall
    int plane = 0;
    float wallDepthT = 1.0; // 0 = 手前開口縁, 1 = 背板接続縁
    float seamProximity = 0.0;

    if (hasRecess) {
        // 開口と背板を結ぶ4本の対角線から厳密に面を判定
        bool inBackX = (q.x >= bx0 && q.x <= bx1);
        bool inBackY = (q.y >= by0 && q.y <= by1);

        if (inBackX && inBackY) {
            plane = 0;
            wallDepthT = 1.0;
        } else {
            // 4象限のパース座標比 (0 = 手前縁, 1 = 背板縁)
            float tL = (q.x - ox0) / max(bx0 - ox0, 1e-4);
            float tR = (ox1 - q.x) / max(ox1 - bx1, 1e-4);
            float tT = (q.y - oy0) / max(by0 - oy0, 1e-4);
            float tB = (oy1 - q.y) / max(oy1 - by1, 1e-4);

            float minLR = min(tL, tR);
            float minTB = min(tT, tB);

            if (minTB <= minLR) {
                if (tT < tB) {
                    plane = 1; // Ceiling
                    wallDepthT = clamp(tT, 0.0, 1.0);
                } else {
                    plane = 2; // Floor
                    wallDepthT = clamp(tB, 0.0, 1.0);
                }
            } else {
                if (tL < tR) {
                    plane = 3; // Left side wall
                    wallDepthT = clamp(tL, 0.0, 1.0);
                } else {
                    plane = 4; // Right side wall
                    wallDepthT = clamp(tR, 0.0, 1.0);
                }
            }

            // コーナー接合部のごく微細でソフトな合わせ目 (黒アニメ線ではなく建築鋼板の陰影シーム)
            float seamScale = min(recessX, (tT < tB) ? recessTop : recessBottom);
            float diagGap = abs(minTB - minLR) * seamScale;
            seamProximity = exp(-sq(diagGap / 0.85)) * 0.055;
        }
    }

    // 背板内の正規化位置
    float bxW = max(bx1 - bx0, 1.0);
    float byH = max(by1 - by0, 1.0);
    float buX = clamp((q.x - bx0) / bxW, 0.0, 1.0);
    float buY = clamp((q.y - by0) / byH, 0.0, 1.0);

    float3 lit = baseLinear;

    // 建築スタジオ照明モデル (上方・やや左前方からの大型ディフューズソフトボックス)
    // Pure White 目標写真に合わせ、床が最も明るく、天井が明確に暗く、背板上部に広い落ち影が入る
    if (plane == 0) {
        // ---- 背板パネル (Back Panel) ----
        // 天井オーバーハングによる広く滑らかな落ち影 (上部 50% にかけて自然に明転)
        float overhangShadow = mix(isGraphite ? 0.52 : 0.64, 1.00, smoothstep(0.0, 0.54, buY));
        // 下方床バウンスからの柔らかい照り返し
        float floorBounce = 1.0 + (isDark ? 0.04 : 0.06) * smoothstep(0.55, 1.0, buY);
        // 緩やかな左→右のスタジオ光勾配
        float sideLight = mix(1.015, 0.980, buX);

        // 4辺からのスムーズな3Dボックス AO (ハードな線ではなく物理減衰)
        float dTop = max(0.0, q.y - by0);
        float dBot = max(0.0, by1 - q.y);
        float dLeft = max(0.0, q.x - bx0);
        float dRight = max(0.0, bx1 - q.x);

        float aoTop = 1.0 - (isDark ? 0.24 : 0.16) * exp(-dTop / max(10.0, byH * 0.14));
        float aoBot = 1.0 - (isDark ? 0.14 : 0.09) * exp(-dBot / max(7.0, byH * 0.09));
        float aoLeft = 1.0 - (isDark ? 0.18 : 0.12) * exp(-dLeft / max(9.0, bxW * 0.11));
        float aoRight = 1.0 - (isDark ? 0.20 : 0.13) * exp(-dRight / max(9.0, bxW * 0.11));
        float ao = aoTop * aoBot * aoLeft * aoRight;

        // 背板のわずかな寒色/暖色陰影シフト (影の中がごくわずかに落ち着いたストーン調になる)
        float3 tint = mix(float3(0.988, 0.988, 0.996), float3(1.008, 1.002, 0.992), smoothstep(0.0, 0.7, buY));
        lit = baseLinear * tint * (0.95 * overhangShadow * floorBounce * sideLight * ao);

    } else if (plane == 1) {
        // ---- 天井内壁 (Ceiling Underside — 明確に暗い影面) ----
        // 上方光が直接届かず、床と周囲からの間接光のみを受けるため最も暗い
        float nearShade = isGraphite ? 0.42 : (isDark ? 0.46 : 0.56);
        float farShade = isGraphite ? 0.22 : (isDark ? 0.28 : 0.36);
        float depthShade = mix(nearShade, farShade, safePow(wallDepthT, 0.85));

        // 側壁コーナー付近の柔らかな AO
        float cLeft = max(0.0, q.x - mix(ox0, bx0, wallDepthT));
        float cRight = max(0.0, mix(ox1, bx1, wallDepthT) - q.x);
        float cornerAO = (1.0 - 0.20 * exp(-cLeft / 10.0)) * (1.0 - 0.20 * exp(-cRight / 10.0));

        // 前面トップチューブ直後のシャープな内縁落ち影
        float frontPipeShadow = 1.0 - 0.28 * exp(-max(0.0, q.y - oy0) / 2.2);

        float3 coolShadowTint = float3(0.96, 0.965, 0.98);
        lit = baseLinear * coolShadowTint * (depthShade * cornerAO * frontPipeShadow);

    } else if (plane == 2) {
        // ---- 床パネル (Floor Shelf — 上方光を受ける最も明るい面) ----
        float nearShade = isGraphite ? 1.56 : (isDark ? 1.20 : 1.11);
        float farShade = isGraphite ? 0.94 : (isDark ? 0.86 : 0.89);
        float depthShade = mix(nearShade, farShade, safePow(wallDepthT, 0.92));

        // 左右側壁接合部のソフト AO
        float cLeft = max(0.0, q.x - mix(ox0, bx0, wallDepthT));
        float cRight = max(0.0, mix(ox1, bx1, wallDepthT) - q.x);
        float cornerAO = (1.0 - 0.15 * exp(-cLeft / 9.0)) * (1.0 - 0.15 * exp(-cRight / 9.0));
        // 背板下縁のソフト AO
        float backCornerAO = 1.0 - 0.11 * exp(-max(0.0, q.y - by1) / 3.2);

        lit = baseLinear * (depthShade * cornerAO * backCornerAO);

        // 手前鋼板エッジの繊細な上方ハイライト (チューブ溝の手前で光を拾う)
        float frontCatch = exp(-sq((oy1 - 1.35 - q.y) / 0.95));
        lit += float3(isDark ? 0.055 : 0.14) * frontCatch;

    } else {
        // ---- 左右側壁 (Left / Right Side Walls) ----
        // 手前が明るく奥に向かって滑らかに暗くなる + 天井直下にオーバーハング影
        bool isLeft = (plane == 3);
        float nearShade = isGraphite ? 0.88 : (isDark ? 0.92 : 0.97);
        float farShade = isGraphite ? 0.52 : (isDark ? 0.62 : 0.68);
        // 左側からの主ソフトボックスにより、右内壁が手前でわずかに明るい
        float dirBias = isLeft ? 0.975 : 1.015;
        float depthShade = mix(nearShade, farShade, safePow(wallDepthT, 0.88)) * dirBias;

        // 側壁上の垂直位置 (0 = 天井縁, 1 = 床縁)
        float topY = mix(oy0, by0, wallDepthT);
        float botY = mix(oy1, by1, wallDepthT);
        float vT = clamp((q.y - topY) / max(botY - topY, 1.0), 0.0, 1.0);
        // 天井オーバーハングからの落ち影 (上側 40% が滑らかに暗い)
        float topShadow = mix(0.66, 1.02, smoothstep(0.0, 0.44, vT));
        // 床近傍のわずかな照り返しと底隅AO
        float botAO = 1.0 - 0.10 * exp(-max(0.0, botY - q.y) / 6.0);

        lit = baseLinear * (depthShade * topShadow * botAO);

        // 側壁奥側のデリケートな USM 棚ダボ穴列 (depth >= 0.35 かつ recessX >= 6)
        if (u.depth >= 0.35 && recessX >= 6.0) {
            float insetFromBack = max(2.2, recessX * 0.22);
            float pinX = isLeft ? (bx0 - insetFromBack) : (bx1 + insetFromBack);
            float startY = by0 + 8.0;
            float endY = by1 - 8.0;
            if (q.y >= startY - 2.0 && q.y <= endY + 2.0 && abs(q.x - pinX) < 2.2) {
                float spacing = 7.5;
                float idx = round((q.y - startY) / spacing);
                float cy = clamp(startY + idx * spacing, startY, endY);
                float dPin = length(q - float2(pinX, cy)) - 0.52;
                float pinMask = 1.0 - smoothstep(-px * 0.6, px * 0.6, dPin);
                lit *= mix(1.0, isDark ? 0.55 : 0.68, pinMask * 0.80);
            }
        }
    }

    // 繊細な建築パネル合わせ目 (背板周囲＋対角シームはあくまで控えめな質感表現)
    if (hasRecess) {
        // 背板4辺の極細リセス (奥に組まれた USM 背面パネル＆内部コーナー構造の気配)
        float dBackEdgeX = min(abs(q.x - bx0), abs(q.x - bx1));
        float dBackEdgeY = min(abs(q.y - by0), abs(q.y - by1));
        bool nearBackBox = (q.x >= bx0 - 2.0 && q.x <= bx1 + 2.0 && q.y >= by0 - 2.0 && q.y <= by1 + 2.0);
        if (nearBackBox) {
            float dBackRect = min(
                (q.y >= by0 - 1.5 && q.y <= by1 + 1.5) ? dBackEdgeX : 100.0,
                (q.x >= bx0 - 1.5 && q.x <= bx1 + 1.5) ? dBackEdgeY : 100.0
            );
            float seamAmp = (abs(q.y - by1) < 1.5) ? (isDark ? 0.20 : 0.14) : (isDark ? 0.16 : 0.11);
            float backSeam = exp(-sq(dBackRect / 0.65)) * seamAmp;
            lit *= (1.0 - backSeam);

            // 奥の4隅にある控えめな構造コーナーボール/ジョイントの暗影 (空きキュービーに実物感を生む)
            float2 c0 = float2(bx0, by0);
            float2 c1 = float2(bx1, by0);
            float2 c2 = float2(bx0, by1);
            float2 c3 = float2(bx1, by1);
            float dCorner = min(min(length(q - c0), length(q - c1)), min(length(q - c2), length(q - c3)));
            float rearJoint = exp(-sq(dCorner / 2.2)) * (isDark ? 0.24 : 0.18);
            lit *= (1.0 - rearJoint);
        }

        // 対角シームはアニメ線にせず、ごくわずかな鋼板折り目陰影だけ残す
        lit *= (1.0 - seamProximity);
    }

    // 占有スロットの床面接地影＋背板ラップシャドウ
    for (int i = 0; i < u.occupiedCount; i++) {
        float4 r = occupiedRects[i];
        // このキュービー内のレコードのみ処理
        if (r.z <= ox0 || r.x >= ox1 || r.w <= oy0 || r.y >= oy1) continue;

        if (plane == 2 || !hasRecess) {
            // 床面: 1) レコード底面直下の締まった2.6pt接地AOライン
            //       2) 手前の白い床帯へ6-9pt柔らかく伸びる前方フェザー影
            //       3) 立てかけたスリーブ背後の床帯(r.w-6...r.w)の暗影
            float midX = (r.x + r.z) * 0.5;
            float rx0 = min(r.x + 1.0, midX);
            float rx1 = max(r.z - 1.0, midX);
            float dxTight = max(max(rx0 - q.x, q.x - rx1), 0.0);
            float dxOuter = max(max(r.x - q.x, q.x - r.z), 0.0);
            float dy = q.y - r.w;

            float horizContact = exp(-(dxTight * dxTight) / 6.0);
            float contactAO = exp(-sq((dy - 0.6) / 1.3)) * horizContact * (isDark ? 0.50 : 0.38);

            float horizFwd = exp(-(dxOuter * dxOuter) / 56.0);
            float fwdFeather = exp(-max(0.0, dy) / 4.2)
                * smoothstep(-1.5, 0.8, dy)
                * horizFwd * (isDark ? 0.20 : 0.13);

            float horizRear = exp(-(dxOuter * dxOuter) / 40.0);
            float rearShadow = exp(-max(0.0, -dy) / 4.2)
                * (1.0 - smoothstep(-0.5, 1.8, dy))
                * horizRear * (isDark ? 0.34 : 0.24);

            lit *= clamp(1.0 - contactAO - fwdFeather - rearShadow, 0.22, 1.0);
        } else {
            // 背板への柔らかなラップシャドウ (左右・上端から7-10pt周囲へ自然に広がる)
            float2 sCenter = float2((r.x + r.z) * 0.5 + 1.2, (r.y + r.w) * 0.5 + 2.0);
            float2 sHalf = float2((r.z - r.x) * 0.5, (r.w - r.y) * 0.5);
            float2 dBox = abs(q - sCenter) - sHalf;
            float sdf = length(max(dBox, float2(0.0))) + min(max(dBox.x, dBox.y), 0.0);
            float wrapShadow = exp(-max(0.0, sdf) / 7.8) * smoothstep(-3.0, 1.5, sdf);
            // ジャケット下側・右側がやや濃い自然な上方左光源シャドウ
            float dirWeight = mix(0.75, 1.15, smoothstep(r.y, max(r.w, r.y + 1e-4), q.y));
            lit *= (1.0 - wrapShadow * dirWeight * (isDark ? 0.24 : 0.15));
        }
    }

    // チューブ溝に鋼板が嵌まり込む USM 特有のリビール細溝 (外縁 1.0pt)
    float dOpenEdge = min(min(q.x - ox0, ox1 - q.x), min(q.y - oy0, oy1 - q.y));
    float revealGroove = exp(-max(0.0, dOpenEdge) / 0.90) * (isDark ? 0.42 : 0.26);
    lit *= (1.0 - revealGroove);

    // 微細マット粉体グレインを加算
    lit = max(lit + float3(grain + cloud), float3(0.002));

    float3 srgb = clamp(linearToArchitecturalSRGB(lit) + dither, 0.0, 1.0);
    outTex.write(half4(half3(srgb), 1.0h), gid);
}

// MARK: - Kernel 2: 4x Supersampled PBR Studio-Chrome Hardware (Tubes + Balls + Feet)

static inline void evalHardwareSample(
    float2 pt,
    constant ModularRackUniforms& u,
    device const float* nodeX,
    device const float* nodeY,
    thread float3& outColorLin,
    thread float& outAlpha
) {
    float rPipe = max(u.pipeRadius, 1e-4);
    float rBall = max(u.ballRadius, 1e-4);
    float rLeg = 3.2;
    float bottomNodeY = nodeY[u.rows];

    // ------------------------------------------------------------------
    // 1. チューブ内縁からのソフトな落ち影 (Enclosed モードのみ、最背面)
    // ------------------------------------------------------------------
    float shadowAlpha = 0.0;
    if (u.isOpenBack == 0) {
        for (int r = 0; r < u.rows; r++) {
            float topY = nodeY[r] + rPipe;
            float botY = nodeY[r + 1] - rPipe;
            if (pt.y < topY || pt.y > botY) continue;
            for (int c = 0; c < u.cols; c++) {
                float leftX = nodeX[c] + rPipe;
                float rightX = nodeX[c + 1] - rPipe;
                if (pt.x < leftX || pt.x > rightX) continue;

                float sTop = exp(-(pt.y - topY) / 1.8) * 0.20;
                float sLeft = exp(-(pt.x - leftX) / 1.3) * 0.11;
                float sRight = exp(-(rightX - pt.x) / 1.3) * 0.11;
                shadowAlpha = max(shadowAlpha, max(sTop, max(sLeft, sRight)));
            }
        }
    }

    // ------------------------------------------------------------------
    // 2. 水平・垂直チューブ / 脚 / グライド / ボールジョイントの最近接評価
    //    優先順位 (手前から奥):
    //    Ball Joint > Horizontal/Vertical Tubes > Chrome Leg > Glide Collar > Rubber Pad > Ground Shadow
    // ------------------------------------------------------------------

    // 最も近い格子ノード (col, row) を O(cols + rows) で特定
    int nearC = 0;
    float bestDx = 1e9;
    for (int c = 0; c <= u.cols; c++) {
        float dx = abs(pt.x - nodeX[c]);
        if (dx < bestDx) { bestDx = dx; nearC = c; }
    }
    int nearR = 0;
    float bestDy = 1e9;
    for (int r = 0; r <= u.rows; r++) {
        float dy = abs(pt.y - nodeY[r]);
        if (dy < bestDy) { bestDy = dy; nearR = r; }
    }

    float ncx = nodeX[nearC];
    float ncy = nodeY[nearR];
    float2 dBall = pt - float2(ncx, ncy);
    float distBall = length(dBall);

    // 2a. 球形ボールジョイント本体 (最前面)
    if (distBall <= rBall) {
        float2 bn = dBall / rBall;
        float r2 = dot(bn, bn);
        float nz = sqrt(max(1.0 - r2, 0.001));
        float3 N = normalize(float3(bn.x, bn.y, nz));

        // 接続ポート方向 (2/3/4方向 + 最下段の脚) の精密ソケット凹みAO
        bool hasLeft = (nearC > 0);
        bool hasRight = (nearC < u.cols);
        bool hasTop = (nearR > 0);
        bool hasBottom = (nearR < u.rows) || (u.footHeight > 0.5);

        float radialEdge = smoothstep(0.56, 0.98, sqrt(r2));
        float portAO = 1.0;
        if (hasLeft && bn.x < -0.25) {
            float align = exp(-sq(bn.y / 0.42)) * (1.0 - smoothstep(-0.92, -0.35, bn.x));
            portAO *= (1.0 - 0.58 * align * radialEdge);
        }
        if (hasRight && bn.x > 0.25) {
            float align = exp(-sq(bn.y / 0.42)) * smoothstep(0.35, 0.92, bn.x);
            portAO *= (1.0 - 0.58 * align * radialEdge);
        }
        if (hasTop && bn.y < -0.25) {
            float align = exp(-sq(bn.x / 0.42)) * (1.0 - smoothstep(-0.92, -0.35, bn.y));
            portAO *= (1.0 - 0.58 * align * radialEdge);
        }
        if (hasBottom && bn.y > 0.25) {
            float align = exp(-sq(bn.x / 0.42)) * smoothstep(0.35, 0.92, bn.y);
            portAO *= (1.0 - 0.58 * align * radialEdge);
        }

        // ノード位置によるごく微細なスタジオ空間変調
        float normX = clamp(ncx / max(u.canvasSize.x, 1.0), 0.0, 1.0);
        float normY = clamp(ncy / max(u.canvasSize.y, 1.0), 0.0, 1.0);
        float3 modTint = float3(1.0 + 0.04 * (0.5 - normX) - 0.03 * normY);
        float brushed = (hash21(floor(pt * u.scale * 0.8)) - 0.5);

        outColorLin = shadeMetalSurface(N, u.finishMode, portAO, modTint, brushed);
        outAlpha = 1.0;
        return;
    }

    // ボールジョイント直近の微細な接地ドロップシャドウ (チューブ上にも自然に乗る)
    float ballCastShadow = 0.0;
    {
        float2 dSh = pt - float2(ncx + 0.45, ncy + 0.75);
        float distSh = length(dSh);
        if (distSh < rBall + 2.2) {
            ballCastShadow = exp(-max(0.0, distSh - rBall * 0.92) / 1.15) * 0.26;
        }
    }

    // 2b. 水平チューブ (row = 0...rows, x ∈ [nodeX[0], nodeX[cols]])
    bool onHoriz = (bestDy <= rPipe) && (pt.x >= nodeX[0]) && (pt.x <= nodeX[u.cols]);
    // 2c. 垂直チューブ (col = 0...cols, y ∈ [nodeY[0], nodeY[rows]])
    bool onVert = (bestDx <= rPipe) && (pt.y >= nodeY[0]) && (pt.y <= nodeY[u.rows]);

    if (onHoriz || onVert) {
        // 交差近傍 (ボールのすぐ外) ではボール円周に近い方の軸を選択
        bool useHoriz = onHoriz && (!onVert || bestDy <= bestDx);
        float3 N;
        float ao = 1.0;
        float3 longMod = float3(1.0);
        float brushed = 0.0;

        if (useHoriz) {
            float ny = clamp((pt.y - ncy) / rPipe, -0.998, 0.998);
            float nz = sqrt(max(1.0 - ny * ny, 0.001));
            // 長手方向のわずかなスタジオ環境パース傾きで立体感を出す
            float normX = clamp(pt.x / max(u.canvasSize.x, 1.0), 0.0, 1.0);
            float tiltX = (normX - 0.5) * 0.055;
            N = normalize(float3(tiltX, ny, nz));

            // 隣接ボールジョイント接合部のソケット AO (両端から 4.8pt)
            float distFromBall = max(0.0, bestDx - rBall);
            float socketAO = 1.0 - 0.52 * exp(-distFromBall / 2.2);
            // セグメント中央にかけてごく緩やかに明るいスタジオ照明変調
            float wave = 0.95 + 0.09 * sin(normX * 3.14159265) + 0.035 * cos(pt.x * 0.032 + float(nearR) * 1.4);
            longMod = float3(wave);
            ao = socketAO * (1.0 - ballCastShadow * 0.55);
            // ブラシド真鍮の水平方向ヘアライン
            brushed = (valueNoise(float2(pt.x * 0.14, pt.y * 4.2)) - 0.5);
        } else {
            float nx = clamp((pt.x - ncx) / rPipe, -0.998, 0.998);
            float nz = sqrt(max(1.0 - nx * nx, 0.001));
            float normY = clamp(pt.y / max(u.canvasSize.y, 1.0), 0.0, 1.0);
            float tiltY = (normY - 0.5) * 0.055;
            N = normalize(float3(nx, tiltY, nz));

            float distFromBall = max(0.0, bestDy - rBall);
            float socketAO = 1.0 - 0.52 * exp(-distFromBall / 2.2);
            float wave = 0.95 + 0.09 * (1.0 - normY) + 0.035 * cos(pt.y * 0.032 + float(nearC) * 1.7);
            longMod = float3(wave);
            ao = socketAO * (1.0 - ballCastShadow * 0.55);
            brushed = (valueNoise(float2(pt.x * 4.2, pt.y * 0.14)) - 0.5);
        }

        outColorLin = shadeMetalSurface(N, u.finishMode, ao, longMod, brushed);
        outAlpha = 1.0;
        return;
    }

    // ------------------------------------------------------------------
    // 3. スリークな鏡面クローム脚 + 3D ベベルグライドカラー + チャコールラバーパッド
    //    (footHeight > 0 のとき最下段ボールジョイント直下に描く。
    //     外端ノード outerInset=7.0pt 内に完全に収め、左右端・下端クリップをゼロにする)
    // ------------------------------------------------------------------
    if (u.footHeight > 0.5 && pt.y > bottomNodeY + rBall * 0.45 && bestDx <= 7.0) {
        float footBottomY = u.canvasSize.y - 2.6;
        // 楕円パースのグライド足 (目標写真の USM Haller レベリンググライドに忠実)
        float rubberCenterY = footBottomY - 1.35;
        float rubberRx = 6.1;
        float rubberRy = 1.85;

        float collarCenterY = rubberCenterY - 1.5;
        float collarRx = 5.2;
        float collarRy = 1.65;

        float neckBottomY = collarCenterY - 0.55;
        float neckTopY = neckBottomY - 1.25;
        float neckRadius = 2.45;

        float shaftTopY = bottomNodeY + rBall * 0.72;
        float shaftBottomY = neckTopY + 0.3;

        float dx = pt.x - ncx;

        // 3a. 鏡面クローム脚シャフト (手前・滑らかな円筒、ノイジーな横縞なし)
        if (pt.y >= shaftTopY && pt.y <= shaftBottomY && abs(dx) <= rLeg) {
            float nx = clamp(dx / rLeg, -0.998, 0.998);
            float nz = sqrt(max(1.0 - nx * nx, 0.001));
            float3 N = normalize(float3(nx, 0.02, nz));

            // ボールジョイント直下の深いソケット落ち影 + 下端ネック手前の微細AO
            float topAO = 1.0 - 0.60 * exp(-max(0.0, pt.y - (bottomNodeY + rBall)) / 2.2);
            float botAO = 1.0 - 0.22 * exp(-max(0.0, shaftBottomY - pt.y) / 1.4);
            float tLeg = clamp((pt.y - shaftTopY) / max(shaftBottomY - shaftTopY, 1.0), 0.0, 1.0);
            float3 legMod = float3(mix(0.98, 1.05, tLeg));
            float brushed = (valueNoise(float2(pt.x * 4.5, pt.y * 0.16)) - 0.5);

            outColorLin = shadeMetalSurface(N, u.finishMode, topAO * botAO, legMod, brushed);
            outAlpha = 1.0;
            return;
        }

        // 3b. グライド上部のスリムな精密ネック溝
        if (pt.y >= neckTopY && pt.y <= neckBottomY && abs(dx) <= neckRadius) {
            float nx = clamp(dx / neckRadius, -0.998, 0.998);
            float nz = sqrt(max(1.0 - nx * nx, 0.001));
            float3 N = normalize(float3(nx, 0.08, nz));
            float neckAO = 0.52;
            outColorLin = shadeMetalSurface(N, u.finishMode, neckAO, float3(0.95), 0.0);
            outAlpha = 1.0;
            return;
        }

        // 3c. 3D ベベルクローム・グライドカラー (楕円錐台ディスク)
        float2 cRel = float2(dx / collarRx, (pt.y - collarCenterY) / collarRy);
        float cR2 = dot(cRel, cRel);
        if (cR2 <= 1.0) {
            // 上面斜めベベルの3D法線 (手前・上方へ傾いてスタジオ光を鋭く反射)
            float nx = clamp(cRel.x * 0.86, -0.96, 0.96);
            float ny = clamp(cRel.y * 0.55 - 0.42, -0.92, 0.72);
            float nz = sqrt(max(1.0 - min(0.98, nx * nx + ny * ny), 0.04));
            float3 N = normalize(float3(nx, ny, nz));

            // シャフト根元直下の小さな中央影
            float stemAO = 1.0 - 0.48 * exp(-sq(dx / (rLeg * 1.05))) * (1.0 - smoothstep(-0.45, 0.45, cRel.y));
            float brushed = (valueNoise(float2(pt.x * 3.0, pt.y * 3.0)) - 0.5);

            outColorLin = shadeMetalSurface(N, u.finishMode, stemAO, float3(1.02), brushed);
            outAlpha = 1.0;
            return;
        }

        // 3d. マットチャコールラバー製フットディスク
        float2 rRel = float2(dx / rubberRx, (pt.y - rubberCenterY) / rubberRy);
        float rR2 = dot(rRel, rRel);
        if (rR2 <= 1.0) {
            float nx = clamp(rRel.x * 0.85, -0.95, 0.95);
            float ny = clamp(rRel.y * 0.45 + 0.10, -0.75, 0.85);
            float nz = sqrt(max(1.0 - min(0.98, nx * nx + ny * ny), 0.06));
            float3 N = normalize(float3(nx, ny, nz));

            float3 L = normalize(float3(-0.35, -0.55, 0.75));
            float3 H = normalize(L + float3(0.0, 0.0, 1.0));
            float NdotL = max(dot(N, L), 0.0);
            float spec = safePow(max(dot(N, H), 0.0), 18.0) * 0.09;

            // カラー直下の影でラバーパッドが立体的に収まる
            float collarShadow = 1.0 - 0.45 * exp(-max(0.0, pt.y - (collarCenterY + collarRy * 0.4)) / 1.1);
            float3 rubberBase = float3(0.016, 0.017, 0.020);
            outColorLin = (rubberBase * (0.48 + 1.15 * NdotL) + float3(spec)) * collarShadow;
            outAlpha = 1.0;
            return;
        }

        // 3e. 接地ソフト楕円シャドウ (outerInset=7.0pt と下端余白内で完全に0へフェード)
        float2 gRel = float2(dx / 6.7, (pt.y - (footBottomY + 0.25)) / 2.1);
        float gR2 = dot(gRel, gRel);
        if (gR2 < 1.0) {
            float envFade = sq(1.0 - gR2);
            float groundSh = envFade * 0.34;
            shadowAlpha = max(shadowAlpha, groundSh);
        }
    }

    // ボールジョイントの微細ドロップシャドウ (背景が空の領域では濃くなりすぎないよう抑制)
    if (ballCastShadow > 0.001 && u.isOpenBack == 0) {
        shadowAlpha = max(shadowAlpha, ballCastShadow * 0.65);
    }

    outColorLin = float3(0.0);
    outAlpha = clamp(shadowAlpha, 0.0, 0.75);
}

kernel void modularHardwareKernel(
    texture2d<half, access::write> outTex [[texture(0)]],
    constant ModularRackUniforms& u [[buffer(0)]],
    device const float* nodeX [[buffer(1)]],
    device const float* nodeY [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;

    // 2×2 回転グリッドスーパーサンプリング (RGSS 4x MSAA) でチューブ・球・脚の輪郭を
    // シルクのように滑らかかつカミソリのように鮮明にアンチエイリアスする
    constexpr float2 rgss[4] = {
        float2(-0.375, -0.125),
        float2( 0.125, -0.375),
        float2( 0.375,  0.125),
        float2(-0.125,  0.375)
    };

    float3 accumPremulSRGB = float3(0.0);
    float accumAlpha = 0.0;

    for (int i = 0; i < 4; i++) {
        float2 pt = (float2(gid) + 0.5 + rgss[i]) / u.scale;
        float3 colLin = float3(0.0);
        float a = 0.0;
        evalHardwareSample(pt, u, nodeX, nodeY, colLin, a);

        if (a > 0.0005) {
            float3 srgb = architecturalAgX(colLin);
            accumPremulSRGB += srgb * a;
            accumAlpha += a;
        }
    }

    float finalAlpha = clamp(accumAlpha * 0.25, 0.0, 1.0);
    if (finalAlpha <= 0.0005) {
        outTex.write(half4(0.0h), gid);
        return;
    }

    float3 premul = accumPremulSRGB * 0.25;
    float dither = (hash21(float2(gid)) + hash21(float2(gid) + float2(13.7, 29.3)) - 1.0) / 255.0;
    // 影のみピクセル (premul == 0) にディザノイズを乗せないようガード
    float ditherMask = step(0.001, max(premul.r, max(premul.g, premul.b)));
    premul = clamp(premul + dither * ditherMask * finalAlpha, 0.0, finalAlpha);

    outTex.write(half4(half3(premul), half(finalAlpha)), gid);
}
"""#

// MARK: - ModularRackMetalRenderer

/// モジュラーラック用のスレッドセーフな Metal レンダラ＋独立2層 LRU キャッシュ。
/// Backdrop (キュービー内壁) と Hardware (クロームフレーム・ボール・脚) を別々にキャッシュし、
/// レコード移動時はハードウェア層を、フレーム仕上げ変更時は背景層を再利用する。
/// Metal 非対応環境やコンパイル失敗時はクラッシュせず nil を返す。
final class ModularRackMetalRenderer: @unchecked Sendable {

    static let shared = ModularRackMetalRenderer()

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves", category: "ModularRackMetal")

    private static let maxTextureDimension: CGFloat = 4096
    private static let maxCacheEntries = 12

    enum FinishMode: Int32, Hashable {
        case chrome = 0
        case blackChrome = 1
        case brass = 2
    }

    struct BackdropRequest {
        let canvasSize: CGSize
        let displayScale: CGFloat
        let nodeXs: [CGFloat]
        let nodeYs: [CGFloat]
        let pipeRadius: CGFloat
        let ballRadius: CGFloat
        let cellSize: CGFloat
        let depth: Double
        let panelBaseSRGB: SIMD3<Float>
        let isDarkPanel: Bool
        let isGraphite: Bool
        let isOpenBack: Bool
        let occupiedRects: [CGRect]
    }

    struct HardwareRequest {
        let canvasSize: CGSize
        let displayScale: CGFloat
        let nodeXs: [CGFloat]
        let nodeYs: [CGFloat]
        let pipeRadius: CGFloat
        let ballRadius: CGFloat
        let footHeight: CGFloat
        let finish: FinishMode
        let isOpenBack: Bool
    }

    struct RenderedImage: @unchecked Sendable {
        let image: CGImage
        let scale: CGFloat
    }

    private struct Pipeline {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let backdropPipe: MTLComputePipelineState
        let hardwarePipe: MTLComputePipelineState
    }

    private struct QuantizedRect: Hashable {
        let x: Int
        let y: Int
        let w: Int
        let h: Int
    }

    private struct BackdropCacheKey: Hashable {
        let canvasW: Int
        let canvasH: Int
        let scaleQ: Int
        let nodeXsQ: [Int]
        let nodeYsQ: [Int]
        let pipeRadiusQ: Int
        let cellSizeQ: Int
        let depthQ: Int
        let rQ: Int
        let gQ: Int
        let bQ: Int
        let isDark: Bool
        let isGraphite: Bool
        let isOpenBack: Bool
        let occupied: [QuantizedRect]
    }

    private struct HardwareCacheKey: Hashable {
        let canvasW: Int
        let canvasH: Int
        let scaleQ: Int
        let nodeXsQ: [Int]
        let nodeYsQ: [Int]
        let pipeRadiusQ: Int
        let ballRadiusQ: Int
        let footHeightQ: Int
        let finish: FinishMode
        let isOpenBack: Bool
    }

    private let pipeline: Pipeline?
    private let srgbColorSpace: CGColorSpace?

    private let lock = NSLock()
    private var backdropCache: [BackdropCacheKey: RenderedImage] = [:]
    private var backdropOrder: [BackdropCacheKey] = []
    private var hardwareCache: [HardwareCacheKey: RenderedImage] = [:]
    private var hardwareOrder: [HardwareCacheKey] = []
    private var didLogFirstBackdrop = false
    private var didLogFirstHardware = false

    private init() {
        self.srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        if srgbColorSpace == nil {
            Self.logger.error("modular-rack Metal init failed: unable to create sRGB CGColorSpace")
        }

        let initStart = CFAbsoluteTimeGetCurrent()
        guard let device = MTLCreateSystemDefaultDevice() else {
            Self.logger.error("modular-rack Metal init failed: MTLCreateSystemDefaultDevice returned nil")
            self.pipeline = nil
            return
        }
        guard let queue = device.makeCommandQueue() else {
            Self.logger.error("modular-rack Metal init failed: makeCommandQueue returned nil on \(device.name, privacy: .public)")
            self.pipeline = nil
            return
        }

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: modularRackMSLSource, options: nil)
        } catch {
            Self.logger.error("modular-rack Metal shader compile failed on \(device.name, privacy: .public): \(String(describing: error), privacy: .public)")
            self.pipeline = nil
            return
        }

        guard let backdropPipe = Self.makePipeline(device: device, library: library, name: "modularBackdropKernel"),
              let hardwarePipe = Self.makePipeline(device: device, library: library, name: "modularHardwareKernel")
        else {
            self.pipeline = nil
            return
        }

        self.pipeline = Pipeline(
            device: device,
            queue: queue,
            backdropPipe: backdropPipe,
            hardwarePipe: hardwarePipe
        )
        let compileMs = (CFAbsoluteTimeGetCurrent() - initStart) * 1000.0
        Self.logger.notice("modular-rack Metal initialized: device=\(device.name, privacy: .public) compileMs=\(String(format: "%.2f", compileMs), privacy: .public)")
    }

    private static func makePipeline(
        device: MTLDevice,
        library: MTLLibrary,
        name: String
    ) -> MTLComputePipelineState? {
        guard let fn = library.makeFunction(name: name) else {
            logger.error("modular-rack Metal kernel function missing: \(name, privacy: .public)")
            return nil
        }
        do {
            return try device.makeComputePipelineState(function: fn)
        } catch {
            logger.error("modular-rack Metal pipeline creation failed for \(name, privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    // MARK: - Public Render APIs

    func renderBackdrop(_ request: BackdropRequest) -> RenderedImage? {
        guard let pipeline, let colorSpace = srgbColorSpace else { return nil }
        guard request.canvasSize.width > 0, request.canvasSize.height > 0,
              request.pipeRadius > 0, request.ballRadius > 0,
              request.nodeXs.count >= 2, request.nodeYs.count >= 2 else { return nil }

        let (pixelW, pixelH, effectiveScale) = resolvedPixelDimensions(
            canvasSize: request.canvasSize,
            displayScale: request.displayScale
        )

        let key = BackdropCacheKey(
            canvasW: Int((request.canvasSize.width * 2).rounded()),
            canvasH: Int((request.canvasSize.height * 2).rounded()),
            scaleQ: Int((effectiveScale * 100).rounded()),
            nodeXsQ: request.nodeXs.map { Int(($0 * 4).rounded()) },
            nodeYsQ: request.nodeYs.map { Int(($0 * 4).rounded()) },
            pipeRadiusQ: Int((request.pipeRadius * 10).rounded()),
            cellSizeQ: Int((request.cellSize * 4).rounded()),
            depthQ: Int((request.depth * 1000).rounded()),
            rQ: Int((request.panelBaseSRGB.x * 1000).rounded()),
            gQ: Int((request.panelBaseSRGB.y * 1000).rounded()),
            bQ: Int((request.panelBaseSRGB.z * 1000).rounded()),
            isDark: request.isDarkPanel,
            isGraphite: request.isGraphite,
            isOpenBack: request.isOpenBack,
            occupied: request.occupiedRects.map {
                QuantizedRect(
                    x: Int(($0.minX * 2).rounded()),
                    y: Int(($0.minY * 2).rounded()),
                    w: Int(($0.width * 2).rounded()),
                    h: Int(($0.height * 2).rounded())
                )
            }
        )

        lock.lock()
        if let cached = backdropCache[key] {
            if let idx = backdropOrder.firstIndex(of: key) {
                backdropOrder.remove(at: idx)
                backdropOrder.append(key)
            }
            lock.unlock()
            return cached
        }
        lock.unlock()

        let t0 = CFAbsoluteTimeGetCurrent()
        let linearBase = SIMD3<Float>(
            powf(max(0, request.panelBaseSRGB.x), 2.2),
            powf(max(0, request.panelBaseSRGB.y), 2.2),
            powf(max(0, request.panelBaseSRGB.z), 2.2)
        )
        let uniforms = ModularRackUniforms(
            canvasSize: SIMD2<Float>(Float(request.canvasSize.width), Float(request.canvasSize.height)),
            pixelSize: SIMD2<Float>(Float(pixelW), Float(pixelH)),
            panelBaseRGB: SIMD4<Float>(linearBase.x, linearBase.y, linearBase.z, request.isDarkPanel ? 1.0 : 0.0),
            scale: Float(effectiveScale),
            pipeRadius: Float(request.pipeRadius),
            ballRadius: Float(request.ballRadius),
            footHeight: 0,
            depth: Float(request.depth),
            finishMode: 0,
            isOpenBack: request.isOpenBack ? 1 : 0,
            cols: Int32(request.nodeXs.count - 1),
            rows: Int32(request.nodeYs.count - 1),
            occupiedCount: Int32(request.occupiedRects.count),
            isGraphite: request.isGraphite ? 1 : 0,
            cellSize: Float(request.cellSize)
        )

        let nodeXFloats = request.nodeXs.map { Float($0) }
        let nodeYFloats = request.nodeYs.map { Float($0) }
        let occupiedFloats: [SIMD4<Float>] = request.occupiedRects.isEmpty
            ? [SIMD4<Float>(0, 0, 0, 0)]
            : request.occupiedRects.map {
                SIMD4<Float>(Float($0.minX), Float($0.minY), Float($0.maxX), Float($0.maxY))
            }

        guard let image = executeKernel(
            pipeline: pipeline,
            computeState: pipeline.backdropPipe,
            colorSpace: colorSpace,
            uniforms: uniforms,
            nodeX: nodeXFloats,
            nodeY: nodeYFloats,
            occupiedRects: occupiedFloats,
            pixelW: pixelW,
            pixelH: pixelH
        ) else {
            return nil
        }

        let result = RenderedImage(image: image, scale: effectiveScale)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        lock.lock()
        backdropCache[key] = result
        if let idx = backdropOrder.firstIndex(of: key) {
            backdropOrder.remove(at: idx)
        }
        backdropOrder.append(key)
        while backdropOrder.count > Self.maxCacheEntries {
            let oldest = backdropOrder.removeFirst()
            backdropCache.removeValue(forKey: oldest)
        }
        let isFirst = !didLogFirstBackdrop
        didLogFirstBackdrop = true
        lock.unlock()

        if isFirst {
            Self.logger.notice("modular-rack Metal first backdrop render: \(pixelW, privacy: .public)x\(pixelH, privacy: .public) scale=\(String(format: "%.2f", effectiveScale), privacy: .public) timeMs=\(String(format: "%.2f", elapsedMs), privacy: .public)")
        }

        return result
    }

    func renderHardware(_ request: HardwareRequest) -> RenderedImage? {
        guard let pipeline, let colorSpace = srgbColorSpace else { return nil }
        guard request.canvasSize.width > 0, request.canvasSize.height > 0,
              request.pipeRadius > 0, request.ballRadius > 0,
              request.nodeXs.count >= 2, request.nodeYs.count >= 2 else { return nil }

        let (pixelW, pixelH, effectiveScale) = resolvedPixelDimensions(
            canvasSize: request.canvasSize,
            displayScale: request.displayScale
        )

        let key = HardwareCacheKey(
            canvasW: Int((request.canvasSize.width * 2).rounded()),
            canvasH: Int((request.canvasSize.height * 2).rounded()),
            scaleQ: Int((effectiveScale * 100).rounded()),
            nodeXsQ: request.nodeXs.map { Int(($0 * 4).rounded()) },
            nodeYsQ: request.nodeYs.map { Int(($0 * 4).rounded()) },
            pipeRadiusQ: Int((request.pipeRadius * 10).rounded()),
            ballRadiusQ: Int((request.ballRadius * 10).rounded()),
            footHeightQ: Int((request.footHeight * 4).rounded()),
            finish: request.finish,
            isOpenBack: request.isOpenBack
        )

        lock.lock()
        if let cached = hardwareCache[key] {
            if let idx = hardwareOrder.firstIndex(of: key) {
                hardwareOrder.remove(at: idx)
                hardwareOrder.append(key)
            }
            lock.unlock()
            return cached
        }
        lock.unlock()

        let t0 = CFAbsoluteTimeGetCurrent()
        let uniforms = ModularRackUniforms(
            canvasSize: SIMD2<Float>(Float(request.canvasSize.width), Float(request.canvasSize.height)),
            pixelSize: SIMD2<Float>(Float(pixelW), Float(pixelH)),
            panelBaseRGB: SIMD4<Float>(0, 0, 0, 0),
            scale: Float(effectiveScale),
            pipeRadius: Float(request.pipeRadius),
            ballRadius: Float(request.ballRadius),
            footHeight: Float(request.footHeight),
            depth: 0,
            finishMode: request.finish.rawValue,
            isOpenBack: request.isOpenBack ? 1 : 0,
            cols: Int32(request.nodeXs.count - 1),
            rows: Int32(request.nodeYs.count - 1),
            occupiedCount: 0,
            isGraphite: 0,
            cellSize: 0
        )

        let nodeXFloats = request.nodeXs.map { Float($0) }
        let nodeYFloats = request.nodeYs.map { Float($0) }

        guard let image = executeKernel(
            pipeline: pipeline,
            computeState: pipeline.hardwarePipe,
            colorSpace: colorSpace,
            uniforms: uniforms,
            nodeX: nodeXFloats,
            nodeY: nodeYFloats,
            occupiedRects: nil,
            pixelW: pixelW,
            pixelH: pixelH
        ) else {
            return nil
        }

        let result = RenderedImage(image: image, scale: effectiveScale)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        lock.lock()
        hardwareCache[key] = result
        if let idx = hardwareOrder.firstIndex(of: key) {
            hardwareOrder.remove(at: idx)
        }
        hardwareOrder.append(key)
        while hardwareOrder.count > Self.maxCacheEntries {
            let oldest = hardwareOrder.removeFirst()
            hardwareCache.removeValue(forKey: oldest)
        }
        let isFirst = !didLogFirstHardware
        didLogFirstHardware = true
        lock.unlock()

        if isFirst {
            Self.logger.notice("modular-rack Metal first hardware render: \(pixelW, privacy: .public)x\(pixelH, privacy: .public) scale=\(String(format: "%.2f", effectiveScale), privacy: .public) finish=\(request.finish.rawValue, privacy: .public) timeMs=\(String(format: "%.2f", elapsedMs), privacy: .public)")
        }

        return result
    }

    // MARK: - Private GPU Execution

    private func resolvedPixelDimensions(
        canvasSize: CGSize,
        displayScale: CGFloat
    ) -> (pixelW: Int, pixelH: Int, effectiveScale: CGFloat) {
        let requestedScale = min(2.0, max(1.0, displayScale))
        let rawW = canvasSize.width * requestedScale
        let rawH = canvasSize.height * requestedScale
        let maxRaw = max(rawW, rawH)
        let effectiveScale: CGFloat = maxRaw > Self.maxTextureDimension
            ? max(0.25, requestedScale * (Self.maxTextureDimension / maxRaw))
            : requestedScale
        let pixelW = max(1, min(Int(Self.maxTextureDimension), Int((canvasSize.width * effectiveScale).rounded())))
        let pixelH = max(1, min(Int(Self.maxTextureDimension), Int((canvasSize.height * effectiveScale).rounded())))
        return (pixelW, pixelH, effectiveScale)
    }

    private func executeKernel(
        pipeline: Pipeline,
        computeState: MTLComputePipelineState,
        colorSpace: CGColorSpace,
        uniforms: ModularRackUniforms,
        nodeX: [Float],
        nodeY: [Float],
        occupiedRects: [SIMD4<Float>]?,
        pixelW: Int,
        pixelH: Int
    ) -> CGImage? {
        let storageMode: MTLStorageMode = pipeline.device.hasUnifiedMemory ? .shared : .managed
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: pixelW,
            height: pixelH,
            mipmapped: false
        )
        texDesc.usage = [.shaderWrite]
        texDesc.storageMode = storageMode

        guard let outTex = pipeline.device.makeTexture(descriptor: texDesc) else {
            Self.logger.error("modular-rack Metal texture allocation failed for \(pixelW, privacy: .public)x\(pixelH, privacy: .public)")
            return nil
        }

        guard let nodeXBuf = pipeline.device.makeBuffer(
                bytes: nodeX,
                length: nodeX.count * MemoryLayout<Float>.stride,
                options: .storageModeShared
              ),
              let nodeYBuf = pipeline.device.makeBuffer(
                bytes: nodeY,
                length: nodeY.count * MemoryLayout<Float>.stride,
                options: .storageModeShared
              )
        else {
            Self.logger.error("modular-rack Metal node buffer allocation failed")
            return nil
        }

        var occupiedBuf: MTLBuffer?
        if let occupiedRects {
            guard let buf = pipeline.device.makeBuffer(
                bytes: occupiedRects,
                length: occupiedRects.count * MemoryLayout<SIMD4<Float>>.stride,
                options: .storageModeShared
            ) else {
                Self.logger.error("modular-rack Metal occupiedRects buffer allocation failed")
                return nil
            }
            occupiedBuf = buf
        }

        guard let cmd = pipeline.queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder()
        else {
            Self.logger.error("modular-rack Metal failed to create command buffer or compute encoder")
            return nil
        }

        var u = uniforms
        enc.setComputePipelineState(computeState)
        enc.setTexture(outTex, index: 0)
        enc.setBytes(&u, length: MemoryLayout<ModularRackUniforms>.stride, index: 0)
        enc.setBuffer(nodeXBuf, offset: 0, index: 1)
        enc.setBuffer(nodeYBuf, offset: 0, index: 2)
        if let occupiedBuf {
            enc.setBuffer(occupiedBuf, offset: 0, index: 3)
        }

        let tgW = max(1, min(16, computeState.threadExecutionWidth))
        let tgH = max(1, min(16, computeState.maxTotalThreadsPerThreadgroup / tgW))
        let tgSize = MTLSize(width: tgW, height: tgH, depth: 1)
        let groups = MTLSize(
            width: (pixelW + tgW - 1) / tgW,
            height: (pixelH + tgH - 1) / tgH,
            depth: 1
        )
        enc.dispatchThreadgroups(groups, threadsPerThreadgroup: tgSize)
        enc.endEncoding()

        if !pipeline.device.hasUnifiedMemory {
            guard let blit = cmd.makeBlitCommandEncoder() else {
                Self.logger.error("modular-rack Metal failed to create blit encoder for managed texture sync")
                return nil
            }
            blit.synchronize(resource: outTex)
            blit.endEncoding()
        }

        cmd.commit()
        cmd.waitUntilCompleted()

        if cmd.status == .error {
            let errDesc = cmd.error.map { String(describing: $0) } ?? "unknown"
            Self.logger.error("modular-rack Metal command buffer failed: \(errDesc, privacy: .public)")
            return nil
        }

        return makeCGImage(from: outTex, colorSpace: colorSpace)
    }

    private func makeCGImage(from tex: MTLTexture, colorSpace: CGColorSpace) -> CGImage? {
        let w = tex.width
        let h = tex.height
        let bpr = w * 4
        var data = Data(count: bpr * h)
        let region = MTLRegionMake2D(0, 0, w, h)
        data.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress {
                tex.getBytes(base, bytesPerRow: bpr, from: region, mipmapLevel: 0)
            }
        }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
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
