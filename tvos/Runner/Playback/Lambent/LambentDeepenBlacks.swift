import CoreVideo
import Foundation
import Metal
import os

/// Deepen blacks on the device, as Lambent Server does it for its own streams (live-enhancer-mac's DeepenBlacks.swift and the Windows
/// worker's upscaler.cpp, the same constants): the black floor of the picture's middle (each frame's 1st percentile of luma, followed
/// over 8 s so the picture never pumps between scenes) is bent down so it lands near black. Luma below half grey is bent, Y'CbCr scaled
/// with it so hue and saturation stay; a title with real blacks measures a floor near 0 and is left alone. It runs before the upscaler
/// and the HDR network, so both get the corrected picture: a floor lifted to HDR10 as it is reads as a grey veil.
///
/// 8- or 10-bit 4:2:0 in, 10-bit out (or the picture itself while there is nothing to bend). One queue uses it at a time.
final class LambentDeepenBlacks: @unchecked Sendable {
    private static let noShadows: Float = 0.15  // a frame whose 1st percentile is above this has no dark parts: the floor is held
    private static let floorSeconds = 8.0
    private static let floorMost: Float = 0.12, blackLands: Float = 0.016, knee: Float = 0.5
    private static let gridW = 256, gridH = 144, measuredPart = 0.6, bins = 256

    /// The floor followed so far (Y' 0-1; negative: none yet) and the bend at black.
    private(set) var floor: Float = -1
    private(set) var lift: Float = 0
    private var floorTime = 0.0
    /// The two, for a report from another queue.
    private let shown = OSAllocatedUnfairLock<(floor: Float, lift: Float)>(initialState: (-1, 0))
    var report: (floor: Float, lift: Float) { shown.withLock { $0 } }

    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let cache: CVMetalTextureCache
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)

    init?() {
        var cache: CVMetalTextureCache?
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
            let function = try? device.makeLibrary(source: Self.source, options: nil).makeFunction(name: "deepen"),
            let pipeline = try? device.makeComputePipelineState(function: function),
            CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache
        else { return nil }
        (self.queue, self.pipeline, self.cache) = (queue, pipeline, cache)
    }

    /// Before a title's first picture.
    func reset() {
        (floor, lift, floorTime) = (-1, 0, 0)
        shown.withLock { $0 = (-1, 0) }
    }

    /// `picture`, at `time` in the title, with its shadows bent.
    func process(_ picture: CVPixelBuffer, at time: Double) -> CVPixelBuffer {
        measure(picture, at: time)
        shown.withLock { [floor, lift] in $0 = (floor, lift) }
        return apply(picture) ?? picture
    }

    private static func isTenBit(_ picture: CVPixelBuffer) -> Bool {
        CVPixelBufferGetPixelFormatType(picture) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    }

    /// One frame's 1st percentile (a 256 x 144 grid over the middle 60%) into the floor, at the frame's time.
    private func measure(_ picture: CVPixelBuffer, at time: Double) {
        guard CVPixelBufferLockBaseAddress(picture, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(picture, 0) else { return }
        let w = CVPixelBufferGetWidthOfPlane(picture, 0), h = CVPixelBufferGetHeightOfPlane(picture, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(picture, 0), tenBit = Self.isTenBit(picture)
        let x0 = Double(w) * (1 - Self.measuredPart) / 2, y0 = Double(h) * (1 - Self.measuredPart) / 2
        let dx = Double(w) * Self.measuredPart / Double(Self.gridW), dy = Double(h) * Self.measuredPart / Double(Self.gridH)
        var bins = [Int](repeating: 0, count: Self.bins)
        for j in 0..<Self.gridH {
            let row = base + min(Int(y0 + Double(j) * dy), h - 1) * stride
            for i in 0..<Self.gridW {
                let x = min(Int(x0 + Double(i) * dx), w - 1)
                // A 10-bit video-range code: P010 keeps it in the top bits, an 8-bit code is a quarter of it.
                let code = tenBit
                    ? Float(row.load(fromByteOffset: x * 2, as: UInt16.self) >> 6) : Float(row.load(fromByteOffset: x, as: UInt8.self)) * 4
                bins[min(Int(max((code - 64) / 876, 0) * 1024), Self.bins - 1)] += 1
            }
        }
        let want = (Self.gridW * Self.gridH + 99) / 100
        var sum = 0, bin = 0
        while bin < Self.bins - 1 {
            sum += bins[bin]
            if sum >= want { break }
            bin += 1
        }
        let p1 = (Float(bin) + 0.5) / 1024
        guard bin < Self.bins - 1, p1 < Self.noShadows else { return }
        if floor < 0 {
            floor = p1
        } else {
            floor += (p1 - floor) * Float(min(1, min(max(time - floorTime, 0), 1) / Self.floorSeconds))
        }
        floorTime = time
        // The floor (at most floorMost) lands at blackLands: lift (1 - floor / knee)^2 = floor - blackLands.
        let f = min(floor, Self.floorMost), t = 1 - f / Self.knee
        lift = f > Self.blackLands ? (f - Self.blackLands) / (t * t) : 0
    }

    /// The picture bent by the current lift; nil while there is none, or when it could not be made.
    private func apply(_ picture: CVPixelBuffer) -> CVPixelBuffer? {
        guard lift > 0 else { return nil }
        let w = CVPixelBufferGetWidth(picture), h = CVPixelBufferGetHeight(picture)
        if pool == nil || poolSize != (w, h) {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            poolSize = (w, h)
        }
        var made: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let out = made else { return nil }
        CVBufferPropagateAttachments(picture, out)
        let tenBit = Self.isTenBit(picture)
        guard let a = texture(picture, 0, tenBit ? .r16Unorm : .r8Unorm), let b = texture(picture, 1, tenBit ? .rg16Unorm : .rg8Unorm),
            let c = texture(out, 0, .r16Unorm), let d = texture(out, 1, .rg16Unorm),
            let inY = CVMetalTextureGetTexture(a), let inC = CVMetalTextureGetTexture(b),
            let outY = CVMetalTextureGetTexture(c), let outC = CVMetalTextureGetTexture(d),
            let buffer = queue.makeCommandBuffer(), let encoder = buffer.makeComputeCommandEncoder()
        else { return nil }
        encoder.setComputePipelineState(pipeline)
        encoder.setTextures([inY, inC, outY, outC], range: 0..<4)
        // The bend, its knee, and a normalised sample to a 10-bit code (as `LiftParams.codeScale`).
        var params = SIMD4<Float>(lift, Self.knee, tenBit ? 65535.0 / 64.0 : 1020.0, 0)
        encoder.setBytes(&params, length: MemoryLayout.size(ofValue: params), index: 0)
        encoder.dispatchThreads(
            MTLSize(width: outC.width, height: outC.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        withExtendedLifetime((a, b, c, d)) {}
        return buffer.error == nil ? out : nil
    }

    private func texture(_ buffer: CVPixelBuffer, _ plane: Int, _ format: MTLPixelFormat) -> CVMetalTexture? {
        var texture: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, buffer, nil, format, CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane), plane,
            &texture)
        return texture
    }

    // One thread a 2 x 2 block: each Y' bent (lift (1 - y / knee)^2 below the knee), the block's Cb, Cr scaled by the mean of the four
    // ratios (scaling Y'CbCr by k scales R'G'B' by k).
    private static let source = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void deepen(texture2d<float> inY [[texture(0)]], texture2d<float> inC [[texture(1)]],
                           texture2d<float, access::write> outY [[texture(2)]], texture2d<float, access::write> outC [[texture(3)]],
                           constant float4& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
            if (gid.x >= outC.get_width() || gid.y >= outC.get_height()) return;
            float k = 0;
            for (uint n = 0; n < 4; n++) {
                uint2 at = min(gid * 2 + uint2(n & 1, n >> 1), uint2(inY.get_width() - 1, inY.get_height() - 1));
                float y = (inY.read(at).r * p.z - 64.0) / 876.0;
                float t = saturate(1.0 - y / p.y);
                float r = y > 1e-4 ? saturate((y - p.x * t * t) / y) : 0.0;
                k += r;
                outY.write(float4((saturate(y * r) * 876.0 + 64.0) * 64.0 / 65535.0), at);
            }
            float2 c = (inC.read(gid).rg * p.z - 512.0) / 896.0;
            outC.write(float4((c * (k * 0.25) * 896.0 + 512.0) * 64.0 / 65535.0, 0, 0), gid);
        }
        """
}
