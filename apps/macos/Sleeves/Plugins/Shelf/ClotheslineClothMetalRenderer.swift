//
//  ClotheslineClothMetalRenderer.swift
//  Sleeves
//
//  ブリーズ・クローズライン用の Apple Metal 3D クロス（布波打ち）メッシュレンダラ。
//  28x28 分割メッシュの頂点シェーダで、2個の洗濯バサミ支点 (u=0.22, v=0) / (u=0.78, v=0) を
//  厳密固定しつつ、多高調波の進行波・布の非伸縮エッジカール・裾うねり・有限差分法線を計算し、
//  フラグメントシェーダで柔らかな布ヒダ陰影を乗せてオフスクリーン 4x MSAA 描画する。
//
//  MSL ソースは Swift 文字列として埋め込み、実行時に device.makeLibrary(source:options:) で
//  コンパイルする（.metal ファイルをターゲットに含めないことで Metal Toolchain 非導入環境でもビルド可能）。
//

import CoreGraphics
import Foundation
import Metal
import os

// MARK: - ABI-Safe GPU Uniform Struct

/// 頂点・フラグメント共通ユニフォーム（計48バイト、4バイト整列。ストライドは16バイトの倍数・暗黙パディングなし）。
private struct ClothWaveUniforms {
    var time: Float           // offset 0,  size 4 (スロット別速度・単調増加ワープ済み時刻)
    var amplitude: Float      // offset 4,  size 4 (局所風で変調された波振幅)
    var phase: Float          // offset 8,  size 4 (独立した主位相)
    var gust: Float           // offset 12, size 4 (突風の張り・鮮鋭さ係数)
    var overscanRatio: Float  // offset 16, size 4
    var tiltPitchRad: Float   // offset 20, size 4 (突風による前後煽り角)
    var tiltRollRad: Float    // offset 24, size 4 (風向きによる左右ロール角)
    var windDirX: Float       // offset 28, size 4 (-1.0...+1.0 の緩やかに漂う水平風向き)
    var freqScale: Float      // offset 32, size 4 (スロット別の空間波長スケール 0.80...1.24)
    var phase2: Float         // offset 36, size 4 (独立した副位相)
    var flutterAmt: Float     // offset 40, size 4 (突風時のみ活性化する裾高周波フラッター量)
    var reserved: Float = 0   // offset 44, size 4 (48バイトストライド維持用の予約パディング)
}

// MARK: - Embedded Metal Shading Language Source

private let clotheslineClothMSLSource = #"""
#include <metal_stdlib>
using namespace metal;

struct ClothWaveUniforms {
    float time;
    float amplitude;
    float phase;
    float gust;
    float overscanRatio;
    float tiltPitchRad;
    float tiltRollRad;
    float windDirX;
    float freqScale;
    float phase2;
    float flutterAmt;
    float reserved; // 48B ストライド維持用の予約パディング
};

struct ClothVertexOut {
    float4 position [[position]];
    float2 uv;
    float3 normal;
};

// 3D クロス変位関数（u: 左0→右1, v: 上0→下1, +X:右, +Y:下, +Z:手前）
// 洗濯バサミの2点 (0.22, 0.0) と (0.78, 0.0) で freedom == 0 かつ変位 == (0,0,0) を厳密保証する。
static inline float3 evalClothPoint(float2 uv, constant ClothWaveUniforms& u) {
    float x = uv.x;
    float v = uv.y;
    float xc = x - 0.5;

    // 2点クランプ拘束: 両ピン位置で距離 0 → pinFreedom == 0
    float dL = length(float2((x - 0.22) * 1.15, v * 1.35));
    float dR = length(float2((x - 0.78) * 1.15, v * 1.35));
    float pinFreedom = smoothstep(0.0, 0.22, min(dL, dR));

    // 上辺外角やピン間にはわずかな遊びを許しつつ、下方向へ滑らかに自由度を広げる
    float freedom = pinFreedom * (0.14 + 0.86 * pow(max(v, 0.0), 1.05));

    // ピン間上辺のごく控えめなカテナリー垂れ下がり
    float topEdgeBetweenPins = smoothstep(0.22, 0.50, x) * smoothstep(0.78, 0.50, x);
    float effAmp = min(1.55, max(0.0, u.amplitude * u.gust));
    float drapeY = topEdgeBetweenPins * (1.0 - v) * 0.012 * pinFreedom * min(1.0, u.amplitude * 1.4);

    // 漂う風向き (windDirX) に沿って進行方向を滑らかに操舵し、
    // スロット固有の空間波長 (freqScale) と独立2位相 (phase / phase2) で非同期波を作る。
    // crossK は風向き反転中 (dirX ≈ 0) でも不連続なしで緩やかな斜めうねりを保つ。
    float t = u.time;
    float ph1 = u.phase;
    float ph2 = u.phase2;
    float dirX = clamp(u.windDirX, -1.0, 1.0);
    float fs = clamp(u.freqScale, 0.65, 1.45);
    float flutter = clamp(u.flutterAmt, 0.0, 1.5);
    float crossK = 2.6 * (1.0 - dirX * dirX);

    // 3種の非調和な進行波（風向き追従うねり + 交差S字リップル + 突風連動の裾フラッター）
    float w1 = sin((xc * (4.3 * dirX) + v * 3.1) * fs - t * 2.10 + ph1);
    float w2 = sin((xc * (6.4 * dirX + crossK) - v * 4.7) * fs - t * 3.05 + ph2) * 0.46;
    float w3 = sin((xc * (10.5 * dirX + crossK * 1.4) + v * 6.4) * fs - t * 4.85 + ph1 * 0.37 + ph2 * 1.13)
        * (0.26 * flutter) * v * v;
    float wave = w1 + w2 + w3;

    // 面外（手前/奥）へのふくらみ + 全体風の微傾き（両ピンは v==0 かつ pinFreedom==0 で不動）
    float waveZ = wave * (0.145 * effAmp) * freedom;
    float pitchZ = v * sin(u.tiltPitchRad) * pinFreedom;
    float dz = waveZ + pitchZ;

    // 布の非伸縮性による左右エッジカール & 中央方向へのわずかな引き込み + 全体ロール揺れ
    float edgeCurlX = (
        cos((xc * (3.6 * dirX) + v * 4.2) * fs - t * 2.10 + ph2 * 0.65 + ph1 * 0.35) * 0.66
        + cos((v * 7.2) * fs - t * 3.25 + ph2) * 0.34
    ) * (0.042 * effAmp) * freedom;
    float pullInX = -xc * min(0.28, dz * dz * 1.65) * freedom;
    float rollX = v * sin(u.tiltRollRad) * pinFreedom;
    float dx = edgeCurlX + pullInX + rollX;

    // 非伸縮性による垂直方向の短縮（引き上がり）+ 裾の優美な上下うねり
    float liftY = -min(0.14, dz * dz * 0.95) * freedom;
    float hemWaveY = (
        sin((xc * (4.8 * dirX + crossK * 0.8) + v * 2.5) * fs - t * 2.45 + ph1 * 0.60 + ph2 * 0.40) * 0.64
        + sin((xc * (9.2 * dirX + crossK)) * fs - t * 3.95 + ph2 * 1.30) * (0.36 * (0.25 + 0.75 * flutter))
    ) * (0.036 * effAmp) * freedom * (0.35 + 0.65 * v);
    float dy = drapeY + liftY + hemWaveY;

    return float3(xc + dx, (v - 0.5) + dy, dz);
}

vertex ClothVertexOut clothWaveVertex(
    const device float2* vertices [[buffer(0)]],
    constant ClothWaveUniforms& u [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    float2 uv = vertices[vid];
    float3 p = evalClothPoint(uv, u);

    // 中心有限差分による接線ベクトルと法線（境界でも [0,1] 内に留める）
    const float eps = 0.012;
    float2 uvU1 = float2(min(1.0, uv.x + eps), uv.y);
    float2 uvU0 = float2(max(0.0, uv.x - eps), uv.y);
    float2 uvV1 = float2(uv.x, min(1.0, uv.y + eps));
    float2 uvV0 = float2(uv.x, max(0.0, uv.y - eps));

    float3 tu = evalClothPoint(uvU1, u) - evalClothPoint(uvU0, u);
    float3 tv = evalClothPoint(uvV1, u) - evalClothPoint(uvV0, u);
    float3 rawN = cross(tu, tv);
    float nLen = length(rawN);
    float3 n = nLen > 1e-6 ? (rawN / nLen) : float3(0.0, 0.0, 1.0);
    if (n.z < 0.0) {
        n = -n;
    }

    // 透視投影: z == 0（両ピン位置を含む）で倍率 1.0 を厳密維持
    const float cameraDist = 3.2;
    float persp = cameraDist / max(0.5, cameraDist - p.z);
    float halfExtent = 0.5 + max(0.0, u.overscanRatio);

    // Metal NDC: x は左(-1)→右(+1)、y は上(+1)→下(-1)（Y反転でテクスチャ上下一致）
    float ndcX = (p.x * persp) / halfExtent;
    float ndcY = -(p.y * persp) / halfExtent;

    ClothVertexOut out;
    out.position = float4(ndcX, ndcY, 0.0, 1.0);
    out.uv = uv;
    out.normal = n;
    return out;
}

fragment float4 clothWaveFragment(
    ClothVertexOut in [[stage_in]],
    texture2d<float, access::sample> artworkTex [[texture(0)]]
) {
    constexpr sampler texSampler(filter::linear, mip_filter::none, address::clamp_to_edge);
    float4 texel = artworkTex.sample(texSampler, in.uv);
    if (texel.a <= 0.001) {
        return float4(0.0);
    }

    // Premultiplied RGBA を一度戻してから陰影計算し、再度 premultiply する
    float3 baseRGB = clamp(texel.rgb / max(texel.a, 1e-4), 0.0, 1.0);

    // 柔らかなスタジオ自然光（左上前方から照射: -X左, -Y上, +Z手前）
    float nLen = length(in.normal);
    float3 N = nLen > 1e-6 ? (in.normal / nLen) : float3(0.0, 0.0, 1.0);
    float3 L = normalize(float3(-0.32, -0.48, 0.82));
    float flatNdotL = L.z;
    float ndotl = clamp(dot(N, L), 0.0, 1.0);
    float delta = ndotl - flatNdotL;

    float crest = max(0.0, delta);
    float trough = max(0.0, -delta);

    // 波の山に +10〜15% の柔らかなハイライト、谷に -16〜24% の穏やかな布ヒダ陰影
    float3 foldTint = float3(1.0)
        + float3(1.08, 1.05, 0.98) * min(0.15, crest * 1.05)
        - float3(1.04, 1.00, 0.94) * min(0.24, trough * 1.25);

    // 暗いジャケットでも波稜線が触覚的に見える繊細なファブリックシマー
    float3 V = float3(0.0, 0.0, 1.0);
    float3 H = normalize(L + V);
    float specDelta = max(0.0, pow(max(0.0, dot(N, H)), 14.0) - pow(H.z, 14.0));
    float ridgeSheen = min(0.065, specDelta * 0.20);

    float3 shadedRGB = clamp(baseRGB * foldTint + float3(ridgeSheen), 0.0, 1.0);
    return float4(shadedRGB * texel.a, texel.a);
}
"""#

// MARK: - ClotheslineClothMetalRenderer

/// クローズライン用のスレッドセーフな Metal 3D クロスレンダラ。
/// 静的な 28x28 メッシュバッファ・サイズ別オフスクリーン MSAA プール・
/// LRU 入力テクスチャキャッシュ（上限128件）を持ち、30fps 描画時に
/// Metal テクスチャ再確保や再アップロードを発生させない。
final class ClotheslineClothMetalRenderer: @unchecked Sendable {

    static let shared = ClotheslineClothMetalRenderer()

    /// ジャケット四辺の外側へ確保する透過マージン比率（cellSize 比）。
    /// 波打つ側縁・下裾が描画矩形からクリップされないよう 18% を確保する。
    static let overscanRatio: CGFloat = 0.18

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves", category: "ClotheslineCloth")

    private static let gridSubdivisions = 28
    private static let maxTextureDimension = 2048
    private static let maxSourceTextureEntries = 128
    private static let maxRenderTargetPoolEntries = 6

    struct ClothFrameParams {
        let time: Float
        let amplitude: Float
        let phase: Float
        let gust: Float
        let tiltPitchRad: Float
        let tiltRollRad: Float
        let windDirX: Float
        let freqScale: Float
        let phase2: Float
        let flutterAmt: Float
    }

    private struct Pipeline {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let renderPipeline: MTLRenderPipelineState
        let sampleCount: Int
        let vertexBuffer: MTLBuffer
        let indexBuffer: MTLBuffer
        let indexCount: Int
    }

    private struct TargetSizeKey: Hashable {
        let width: Int
        let height: Int
    }

    private struct PooledRenderTarget {
        let msaaTexture: MTLTexture?
        let resolveTexture: MTLTexture
    }

    private let pipeline: Pipeline?
    private let srgbColorSpace: CGColorSpace?

    private let lock = NSLock()
    private var sourceTextureCache: [String: MTLTexture] = [:]
    private var sourceTextureOrder: [String] = []
    private var renderTargetPool: [TargetSizeKey: PooledRenderTarget] = [:]
    private var renderTargetOrder: [TargetSizeKey] = []
    private var didLogFirstRender = false

    private init() {
        self.srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        if srgbColorSpace == nil {
            Self.logger.error("clothesline cloth Metal init failed: unable to create sRGB CGColorSpace")
        }

        let initStart = CFAbsoluteTimeGetCurrent()
        guard let device = MTLCreateSystemDefaultDevice() else {
            Self.logger.error("clothesline cloth Metal init failed: MTLCreateSystemDefaultDevice returned nil")
            self.pipeline = nil
            return
        }
        guard let queue = device.makeCommandQueue() else {
            Self.logger.error("clothesline cloth Metal init failed: makeCommandQueue returned nil on \(device.name, privacy: .public)")
            self.pipeline = nil
            return
        }

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: clotheslineClothMSLSource, options: nil)
        } catch {
            Self.logger.error("clothesline cloth Metal shader compile failed on \(device.name, privacy: .public): \(String(describing: error), privacy: .public)")
            self.pipeline = nil
            return
        }

        guard let vertexFn = library.makeFunction(name: "clothWaveVertex"),
              let fragmentFn = library.makeFunction(name: "clothWaveFragment")
        else {
            Self.logger.error("clothesline cloth Metal shader functions missing")
            self.pipeline = nil
            return
        }

        let sampleCount = device.supportsTextureSampleCount(4) ? 4 : 1
        let pipeDesc = MTLRenderPipelineDescriptor()
        pipeDesc.vertexFunction = vertexFn
        pipeDesc.fragmentFunction = fragmentFn
        pipeDesc.rasterSampleCount = sampleCount
        pipeDesc.colorAttachments[0].pixelFormat = .rgba8Unorm
        pipeDesc.colorAttachments[0].isBlendingEnabled = false

        let renderPipeline: MTLRenderPipelineState
        do {
            renderPipeline = try device.makeRenderPipelineState(descriptor: pipeDesc)
        } catch {
            Self.logger.error("clothesline cloth Metal pipeline creation failed: \(String(describing: error), privacy: .public)")
            self.pipeline = nil
            return
        }

        guard let mesh = Self.buildStaticClothMesh(device: device, subdivisions: Self.gridSubdivisions) else {
            Self.logger.error("clothesline cloth Metal mesh buffer allocation failed")
            self.pipeline = nil
            return
        }

        self.pipeline = Pipeline(
            device: device,
            queue: queue,
            renderPipeline: renderPipeline,
            sampleCount: sampleCount,
            vertexBuffer: mesh.vertexBuffer,
            indexBuffer: mesh.indexBuffer,
            indexCount: mesh.indexCount
        )

        let compileMs = (CFAbsoluteTimeGetCurrent() - initStart) * 1000.0
        Self.logger.notice("clothesline cloth Metal initialized: device=\(device.name, privacy: .public) msaa=\(sampleCount, privacy: .public)x tris=\(mesh.indexCount / 3, privacy: .public) compileMs=\(String(format: "%.2f", compileMs), privacy: .public)")
    }

    var isAvailable: Bool {
        pipeline != nil && srgbColorSpace != nil
    }

    /// 指定キーの入力テクスチャがキャッシュ済みか確認する。
    func hasCachedSourceTexture(forKey key: String) -> Bool {
        lock.lock()
        let exists = sourceTextureCache[key] != nil
        lock.unlock()
        return exists
    }

    /// 事前ベイクしたジャケット表面の CGImage を Metal テクスチャへアップロードし LRU キャッシュへ格納する。
    @discardableResult
    func storeSourceTexture(_ cgImage: CGImage, forKey key: String) -> Bool {
        guard let pipeline, let colorSpace = srgbColorSpace else { return false }
        guard let tex = uploadTexture(cgImage: cgImage, device: pipeline.device, colorSpace: colorSpace) else {
            return false
        }

        lock.lock()
        sourceTextureCache[key] = tex
        if let idx = sourceTextureOrder.firstIndex(of: key) {
            sourceTextureOrder.remove(at: idx)
        }
        sourceTextureOrder.append(key)
        while sourceTextureOrder.count > Self.maxSourceTextureEntries {
            let oldest = sourceTextureOrder.removeFirst()
            sourceTextureCache.removeValue(forKey: oldest)
        }
        lock.unlock()
        return true
    }

    /// キャッシュ済み入力テクスチャを使って 1 フレーム分の波打ちクロス CGImage を描画する。
    /// テクスチャ未登録または Metal エラー時は nil を返す。
    func renderFrame(
        sourceKey: String,
        outputPointSize: CGFloat,
        displayScale: CGFloat,
        params: ClothFrameParams
    ) -> CGImage? {
        guard let pipeline, let colorSpace = srgbColorSpace else { return nil }
        guard outputPointSize > 0 else { return nil }

        lock.lock()
        defer { lock.unlock() }

        guard let srcTex = sourceTextureCache[sourceKey] else {
            return nil
        }
        if let idx = sourceTextureOrder.firstIndex(of: sourceKey) {
            sourceTextureOrder.remove(at: idx)
            sourceTextureOrder.append(sourceKey)
        }

        return renderLocked(
            pipeline: pipeline,
            colorSpace: colorSpace,
            sourceTexture: srcTex,
            outputPointSize: outputPointSize,
            displayScale: displayScale,
            params: params
        )
    }

    /// 共有スナップショット向けの単発クロス描画。ライブ用 LRU キャッシュを汚染しない。
    func renderSnapshot(
        sourceImage: CGImage,
        outputPointSize: CGFloat,
        displayScale: CGFloat,
        params: ClothFrameParams
    ) -> CGImage? {
        guard let pipeline, let colorSpace = srgbColorSpace else { return nil }
        guard outputPointSize > 0 else { return nil }
        guard let srcTex = uploadTexture(cgImage: sourceImage, device: pipeline.device, colorSpace: colorSpace) else {
            return nil
        }

        lock.lock()
        defer { lock.unlock() }

        return renderLocked(
            pipeline: pipeline,
            colorSpace: colorSpace,
            sourceTexture: srcTex,
            outputPointSize: outputPointSize,
            displayScale: displayScale,
            params: params
        )
    }

    // MARK: - Private Mesh & Texture Helpers

    private static func buildStaticClothMesh(
        device: MTLDevice,
        subdivisions n: Int
    ) -> (vertexBuffer: MTLBuffer, indexBuffer: MTLBuffer, indexCount: Int)? {
        let countPerSide = n + 1
        var vertices: [SIMD2<Float>] = []
        vertices.reserveCapacity(countPerSide * countPerSide)
        let invN = 1.0 / Float(n)
        for row in 0..<countPerSide {
            let v = Float(row) * invN
            for col in 0..<countPerSide {
                let u = Float(col) * invN
                vertices.append(SIMD2<Float>(u, v))
            }
        }

        var indices: [UInt16] = []
        indices.reserveCapacity(n * n * 6)
        for row in 0..<n {
            for col in 0..<n {
                let tl = UInt16(row * countPerSide + col)
                let tr = UInt16(row * countPerSide + col + 1)
                let bl = UInt16((row + 1) * countPerSide + col)
                let br = UInt16((row + 1) * countPerSide + col + 1)
                indices.append(tl)
                indices.append(bl)
                indices.append(tr)
                indices.append(tr)
                indices.append(bl)
                indices.append(br)
            }
        }

        guard let vBuf = device.makeBuffer(
            bytes: vertices,
            length: MemoryLayout<SIMD2<Float>>.stride * vertices.count,
            options: .storageModeShared
        ),
        let iBuf = device.makeBuffer(
            bytes: indices,
            length: MemoryLayout<UInt16>.stride * indices.count,
            options: .storageModeShared
        ) else {
            return nil
        }
        return (vBuf, iBuf, indices.count)
    }

    private func uploadTexture(
        cgImage: CGImage,
        device: MTLDevice,
        colorSpace: CGColorSpace
    ) -> MTLTexture? {
        let w = min(Self.maxTextureDimension, max(1, cgImage.width))
        let h = min(Self.maxTextureDimension, max(1, cgImage.height))
        let bpr = w * 4
        var bytes = [UInt8](repeating: 0, count: bpr * h)

        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let ctx = CGContext(
            data: &bytes,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bpr,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            Self.logger.error("clothesline cloth Metal CGContext creation failed for \(w, privacy: .public)x\(h, privacy: .public)")
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        guard let tex = device.makeTexture(descriptor: desc) else {
            Self.logger.error("clothesline cloth Metal source texture allocation failed for \(w, privacy: .public)x\(h, privacy: .public)")
            return nil
        }
        tex.replace(
            region: MTLRegionMake2D(0, 0, w, h),
            mipmapLevel: 0,
            withBytes: bytes,
            bytesPerRow: bpr
        )
        return tex
    }

    /// 呼び出し元が lock を保持していること。
    private func pooledTargetLocked(
        pipeline: Pipeline,
        width: Int,
        height: Int
    ) -> PooledRenderTarget? {
        let key = TargetSizeKey(width: width, height: height)
        if let existing = renderTargetPool[key] {
            if let idx = renderTargetOrder.firstIndex(of: key) {
                renderTargetOrder.remove(at: idx)
                renderTargetOrder.append(key)
            }
            return existing
        }

        let readbackStorageMode: MTLStorageMode = pipeline.device.hasUnifiedMemory ? .shared : .managed
        let resolveDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        resolveDesc.usage = [.renderTarget]
        resolveDesc.storageMode = readbackStorageMode
        guard let resolveTex = pipeline.device.makeTexture(descriptor: resolveDesc) else {
            Self.logger.error("clothesline cloth Metal resolve texture allocation failed for \(width, privacy: .public)x\(height, privacy: .public)")
            return nil
        }

        var msaaTex: MTLTexture?
        if pipeline.sampleCount > 1 {
            let msaaDesc = MTLTextureDescriptor()
            msaaDesc.textureType = .type2DMultisample
            msaaDesc.pixelFormat = .rgba8Unorm
            msaaDesc.width = width
            msaaDesc.height = height
            msaaDesc.sampleCount = pipeline.sampleCount
            msaaDesc.usage = [.renderTarget]
            msaaDesc.storageMode = .private
            guard let tex = pipeline.device.makeTexture(descriptor: msaaDesc) else {
                Self.logger.error("clothesline cloth Metal MSAA texture allocation failed for \(width, privacy: .public)x\(height, privacy: .public)")
                return nil
            }
            msaaTex = tex
        }

        let target = PooledRenderTarget(msaaTexture: msaaTex, resolveTexture: resolveTex)
        renderTargetPool[key] = target
        renderTargetOrder.append(key)
        while renderTargetOrder.count > Self.maxRenderTargetPoolEntries {
            let oldest = renderTargetOrder.removeFirst()
            renderTargetPool.removeValue(forKey: oldest)
        }
        return target
    }

    /// 呼び出し元が lock を保持していること。
    private func renderLocked(
        pipeline: Pipeline,
        colorSpace: CGColorSpace,
        sourceTexture: MTLTexture,
        outputPointSize: CGFloat,
        displayScale: CGFloat,
        params: ClothFrameParams
    ) -> CGImage? {
        let scale = max(1.0, displayScale)
        let pixelDim = max(1, min(Self.maxTextureDimension, Int((outputPointSize * scale).rounded())))
        guard let target = pooledTargetLocked(pipeline: pipeline, width: pixelDim, height: pixelDim) else {
            return nil
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        let passDesc = MTLRenderPassDescriptor()
        let colorAtt = passDesc.colorAttachments[0]
        colorAtt?.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        colorAtt?.loadAction = .clear
        if let msaaTex = target.msaaTexture {
            colorAtt?.texture = msaaTex
            colorAtt?.resolveTexture = target.resolveTexture
            colorAtt?.storeAction = .multisampleResolve
        } else {
            colorAtt?.texture = target.resolveTexture
            colorAtt?.storeAction = .store
        }

        guard let cmd = pipeline.queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: passDesc)
        else {
            Self.logger.error("clothesline cloth Metal failed to create command buffer or render encoder")
            return nil
        }

        var uniforms = ClothWaveUniforms(
            time: params.time,
            amplitude: params.amplitude,
            phase: params.phase,
            gust: params.gust,
            overscanRatio: Float(Self.overscanRatio),
            tiltPitchRad: params.tiltPitchRad,
            tiltRollRad: params.tiltRollRad,
            windDirX: params.windDirX,
            freqScale: params.freqScale,
            phase2: params.phase2,
            flutterAmt: params.flutterAmt
        )

        enc.setRenderPipelineState(pipeline.renderPipeline)
        enc.setCullMode(.none)
        enc.setVertexBuffer(pipeline.vertexBuffer, offset: 0, index: 0)
        enc.setVertexBytes(&uniforms, length: MemoryLayout<ClothWaveUniforms>.stride, index: 1)
        enc.setFragmentTexture(sourceTexture, index: 0)
        enc.drawIndexedPrimitives(
            type: .triangle,
            indexCount: pipeline.indexCount,
            indexType: .uint16,
            indexBuffer: pipeline.indexBuffer,
            indexBufferOffset: 0
        )
        enc.endEncoding()

        if !pipeline.device.hasUnifiedMemory {
            guard let blit = cmd.makeBlitCommandEncoder() else {
                Self.logger.error("clothesline cloth Metal failed to create blit encoder for managed texture sync")
                return nil
            }
            blit.synchronize(resource: target.resolveTexture)
            blit.endEncoding()
        }

        cmd.commit()
        cmd.waitUntilCompleted()

        if cmd.status == .error {
            let errDesc = cmd.error.map { String(describing: $0) } ?? "unknown"
            Self.logger.error("clothesline cloth Metal command buffer failed: \(errDesc, privacy: .public)")
            return nil
        }

        guard let image = makeCGImage(from: target.resolveTexture, colorSpace: colorSpace) else {
            Self.logger.error("clothesline cloth Metal CGImage readback failed for \(pixelDim, privacy: .public)x\(pixelDim, privacy: .public)")
            return nil
        }

        if !didLogFirstRender {
            didLogFirstRender = true
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            let msStr = String(format: "%.2f", elapsedMs)
            Self.logger.notice("clothesline cloth Metal first render: \(pixelDim, privacy: .public)x\(pixelDim, privacy: .public) msaa=\(pipeline.sampleCount, privacy: .public)x timeMs=\(msStr, privacy: .public)")
        }

        return image
    }

    private func makeCGImage(from tex: MTLTexture, colorSpace: CGColorSpace) -> CGImage? {
        let w = tex.width
        let h = tex.height
        let bpr = w * 4
        var data = Data(count: bpr * h)
        let copied = data.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            tex.getBytes(base, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            return true
        }
        guard copied else { return nil }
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
