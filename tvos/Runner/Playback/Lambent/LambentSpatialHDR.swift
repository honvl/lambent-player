import Accelerate
import CoreML
import CoreVideo
import Foundation
import Metal
import QuartzCore
import os

/// Lambent Auto HDR's better light network on the Apple TV: `salutu`, the spatial-aware tables + U-Net (Lambent's docs/HDR_FALLBACK.md,
/// companion/shaders/salutu; the Mac enhancer's Agcm.swift and the Windows one's agcm.cpp run the same weights). The owner's pick over the
/// bank of sixteen tables (LambentAutoHDR.swift) wherever it keeps up (2026-12-28): an A19, at up to `mostFrameRate`. An A15 (not tried)
/// and 60 fps titles keep the bank, and so does a title this falls behind on (`LambentLiftProcessor.checkBudget`).
///
/// Per picture, on the GPU (`prepare`): the thumbnail and the condition CNN the
/// bank starts with (`LambentCondition`); a small CNN over the thumbnail to six 30 x 16 maps of weights, the condition's own six added
/// to each; and the U-Net's input. The U-Net runs on the Neural Engine (`infer`), and its residual becomes a picture ahead of the lift
/// (`encodeResidual`). On the GPU, through Metal 4's tensor ops, it kept up with 30 fps on an Apple TV for two and a half minutes, until
/// the heat slowed the GPU. The lift takes, at each output pixel, BT.2408 plus six 33^3 tables' corrections at
/// its R'G'B', each times its map there, plus a quarter of the residual there (`lambentLiftSource`).
///
/// The networks were trained on 1080p pictures, and the U-Net does badly at another scale (a 540p picture's own scored 80 HDR VMAF v1
/// against 92 from the upscaled one), so the processor hands `prepare` a picture of about that size (`networkSize`): the title's own when it
/// is 1080p's class, else one made from it, after the upscaler for a smaller title.
///
/// The weights are in the bundle's `Shaders/salutu` (tvos/scripts/copy_autohdr_weights.sh); without them the bank lifts.
final class LambentSpatialHDR: @unchecked Sendable {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }

    /// The highest frame rate it is used at: at 60 the Neural Engine has no room for it beside the AI upscaler.
    static let mostFrameRate = 30.5
    /// The apps that use it: the Apple TV's. A test or a bench on a Mac sets it.
    nonisolated(unsafe) static var enabled: Bool = {
        #if os(tvOS)
            return true
        #else
            return false
        #endif
    }()

    private static let tableSize = 33, tableCount = 6
    /// The small CNN over the thumbnail.
    private static let layers: [(ci: Int, co: Int, halve: Bool, ks: Int)] = [
        (3, 16, true, 3), (16, 32, true, 3), (32, 32, true, 3), (32, 32, false, 3), (32, tableCount, false, 1),
    ]
    /// The U-Net's models in the bundle, by picture size, smallest first (tvos/scripts/build_salutu_unet.py).
    static let sizes = [(1920, 832), (1920, 1088)]
    static var directory: URL? { LambentPrescaler.bundleDirectory?.appendingPathComponent("salutu", isDirectory: true) }

    /// This device runs it: the weights are in the bundle and the chip is an A19 or later (or an M5).
    static func available(_ device: MTLDevice) -> Bool {
        guard enabled, device.supportsFamily(.apple10), let directory, LambentHDRWeights.exist(directory) else { return false }
        return sizes.allSatisfy { FileManager.default.fileExists(atPath: modelURL($0, directory).path) }
    }

    private static func modelURL(_ size: (Int, Int), _ directory: URL) -> URL {
        directory.appendingPathComponent("unet-\(size.0)x\(size.1).mlmodelc", isDirectory: true)
    }

    private enum State { case idle, loading, loaded(LambentSpatialHDR), failed }
    private static let state = OSAllocatedUnfairLock(initialState: State.idle)
    private static let loadQueue = DispatchQueue(label: "lambent.salutu-load", qos: .userInitiated)

    /// The network once it has loaded; until then nil, and loading starts in the background (the bank lifts meanwhile).
    static func shared(_ device: MTLDevice) -> LambentSpatialHDR? {
        let (made, start) = state.withLock { s -> (LambentSpatialHDR?, Bool) in
            switch s {
            case .loaded(let network): return (network, false)
            case .loading, .failed: return (nil, false)
            case .idle:
                guard available(device) else { return (nil, false) }
                s = .loading
                return (nil, true)
            }
        }
        if start {
            loadQueue.async {
                let started = CACurrentMediaTime()
                do {
                    let network = try LambentSpatialHDR(device: device)
                    state.withLock { $0 = .loaded(network) }
                    NSLog("[LambentHDR] Auto HDR: salutu loaded in %.0f ms", (CACurrentMediaTime() - started) * 1000)
                } catch {
                    state.withLock { $0 = .failed }
                    NSLog("[LambentHDR] Auto HDR: salutu did not load, the sixteen tables lift: %@", "\(error)")
                }
            }
        }
        return made
    }

    /// At the app's start, so its kernels and models (a second or two the first time) are ready before the first title.
    static func preload() {
        DispatchQueue.global(qos: .utility).async { if let device = MTLCreateSystemDefaultDevice() { _ = shared(device) } }
    }

    /// Blocks until it has loaded (a bench, a test).
    static func loadNow(_ device: MTLDevice) -> LambentSpatialHDR? {
        _ = shared(device)
        loadQueue.sync {}
        return shared(device)
    }

    /// The picture the network should see for a title's `picture`: nil, the title's own; else the size to make one at, about 1080p.
    /// `upscaled`: the picture is upscaled here, so a small title has a larger one to make it from.
    static func networkSize(picture: (Int, Int), upscaled: Bool) -> (Int, Int)? {
        let scale = max(Double(picture.0) / 1920, Double(picture.1) / 1080)
        guard picture.0 > 1920 || picture.1 > 1088 || (upscaled && scale < 0.8) else { return nil }
        return (Int((Double(picture.0) / scale / 2).rounded()) * 2, Int((Double(picture.1) / scale / 2).rounded()) * 2)
    }

    /// The U-Net at one of `sizes`: a smaller picture is edge-padded to it.
    fileprivate struct Net {
        let size: (Int, Int)
        let model: MLModel
    }

    /// One picture's maps, network input and output. The network's arrays lie in IOSurfaces, as the AI upscaler's do
    /// (`LambentNeuralScaler.Slot`): Core ML copies any other memory.
    final class Slot {
        fileprivate let model: MLModel
        fileprivate let w: Int, h: Int, gw: Int, gh: Int
        fileprivate let input, output: MTLBuffer
        fileprivate let maps0, maps1: MTLTexture
        fileprivate let features: MLFeatureProvider
        fileprivate let options = MLPredictionOptions()
        /// The preparation's wall and GPU milliseconds, and the network's.
        fileprivate(set) var packWallMs = 0.0, packMs = 0.0, engineMs = 0.0

        fileprivate init(_ device: MTLDevice, _ net: Net, _ w: Int, _ h: Int) throws {
            (model, self.w, self.h, gw, gh) = (net.model, w, h, net.size.0 / 2, net.size.1 / 2)
            let (input, inArray) = try LambentSpatialHDR.surface(device, channels: 24, gw, gh)
            let (output, outArray) = try LambentSpatialHDR.surface(device, channels: 12, gw, gh)
            let (mw, mh) = (LambentCondition.thumbW / 8, LambentCondition.thumbH / 8)
            guard let maps0 = LambentSpatialHDR.picture(device, mw, mh), let maps1 = LambentSpatialHDR.picture(device, mw, mh) else {
                throw Failure("no textures for the maps")
            }
            (self.input, self.output, self.maps0, self.maps1) = (input, output, maps0, maps1)
            features = try MLDictionaryFeatureProvider(dictionary: ["x": MLFeatureValue(multiArray: inArray)])
            options.outputBackings = ["residual": outArray]
        }
    }

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let nets: [Net]
    private let condition: LambentCondition
    private let layerPipeline, mixPipeline, packPipeline, residualPipeline: MTLComputePipelineState
    private let tables: MTLTexture
    private let maps, layerWeights: MTLBuffer
    private let layerOffsets: [UInt32]
    private var residual: MTLTexture?
    private let lock = NSLock()
    private var slots: [Slot] = [], single: Slot?, slotSize = (0, 0), next = 0

    private init(device: MTLDevice) throws {
        guard let directory = Self.directory, let file = LambentHDRWeights(directory, network: "salutu") else {
            throw Failure("no salutu weights in the bundle")
        }
        let n = Self.tableSize, k = Self.tableCount
        guard (file.arrays["tables"]?["shape"] as? [Int]) == [k, 3, n, n, n], (file.arrays["mix.weight"]?["shape"] as? [Int]) == [k, 32],
            let at = file.offsets["tables"]
        else { throw Failure("agcm.json is not salutu's six tables") }
        guard let queue = device.makeCommandQueue() else { throw Failure("no command queue") }
        self.device = device
        self.queue = queue
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        nets = try Self.sizes.map { Net(size: $0, model: try MLModel(contentsOf: Self.modelURL($0, directory), configuration: config)) }
        let library = try device.makeLibrary(
            source: file.defines + "#define SALUTU 1\n" + lambentConditionSource + "\n" + lambentLiftSource + "\n" + spatialSource, options: nil)
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw Failure("no kernel \(name)") }
            return try device.makeComputePipelineState(function: function)
        }
        layerPipeline = try pipeline("salutu_layer")
        mixPipeline = try pipeline("salutu_mix")
        packPipeline = try pipeline("salutu_pack")
        residualPipeline = try pipeline("salutu_residual")
        guard let condition = LambentCondition(device: device, library: library, file: file) else { throw Failure("no condition network") }
        self.condition = condition

        // The six tables (table, output, B', G', R') side by side along R' in one 3-D texture of half floats.
        var wide = [Float](repeating: 0, count: k * n * n * n * 4)
        file.blob.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let f = raw.bindMemory(to: Float.self)
            for t in 0..<k {
                for c in 0..<3 {
                    for z in 0..<n {
                        for y in 0..<n {
                            let from = Int(at) + (((t * 3 + c) * n + z) * n + y) * n, to = (z * n + y) * k * n + t * n
                            for x in 0..<n { wide[(to + x) * 4 + c] = f[from + x] }
                        }
                    }
                }
            }
        }
        let texels = Self.halves(wide)
        let td = MTLTextureDescriptor()
        td.textureType = .type3D
        td.pixelFormat = .rgba16Float
        (td.width, td.height, td.depth) = (k * n, n, n)
        td.usage = .shaderRead
        let (mw, mh) = (LambentCondition.thumbW / 8, LambentCondition.thumbH / 8)
        guard let tables = device.makeTexture(descriptor: td), let maps = device.makeBuffer(length: k * mw * mh * 4, options: .storageModePrivate)
        else { throw Failure("no textures for the tables") }
        tables.replace(
            region: MTLRegionMake3D(0, 0, 0, k * n, n, n), mipmapLevel: 0, slice: 0, withBytes: texels, bytesPerRow: k * n * 8,
            bytesPerImage: k * n * n * 8)
        (self.tables, self.maps) = (tables, maps)

        // The small CNN's weights as its kernel reads them (`salutu_layer`).
        var weights: [SIMD4<Float>] = [], offsets: [UInt32] = []
        try file.blob.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let f = raw.bindMemory(to: Float.self)
            for (i, layer) in Self.layers.enumerated() {
                let taps = layer.ks * layer.ks
                guard (file.arrays["spatial\(i).weight"]?["shape"] as? [Int])?.reduce(1, *) == layer.co * layer.ci * taps,
                    let w = file.offsets["spatial\(i).weight"].map(Int.init), let b = file.offsets["spatial\(i).bias"].map(Int.init)
                else { throw Failure("agcm.json is not salutu's small CNN") }
                offsets.append(UInt32(weights.count))
                for out in stride(from: 0, to: layer.co, by: 4) {
                    func column(_ value: (Int) -> Float) -> SIMD4<Float> {
                        SIMD4((0..<4).map { out + $0 < layer.co ? value(out + $0) : 0 })
                    }
                    weights.append(column { f[b + $0] })
                    for tap in 0..<taps {
                        for c in 0..<((layer.ci + 3) / 4 * 4) {
                            weights.append(c < layer.ci ? column { f[w + ($0 * layer.ci + c) * taps + tap] } : .zero)
                        }
                    }
                }
            }
        }
        guard let layerWeights = device.makeBuffer(bytes: weights, length: weights.count * 16, options: .storageModeShared) else {
            throw Failure("no buffer for the small CNN")
        }
        (self.layerWeights, layerOffsets) = (layerWeights, offsets)
    }

    /// The bits of the nearest half floats. Swift has no `Float16` on an Intel Mac, and the Mac app is built for both.
    static func halves(_ values: [Float]) -> [UInt16] {
        [UInt16](unsafeUninitializedCapacity: values.count) { out, count in
            values.withUnsafeBytes { from in
                var source = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: from.baseAddress), height: 1, width: vImagePixelCount(values.count),
                    rowBytes: from.count)
                var target = vImage_Buffer(
                    data: out.baseAddress, height: 1, width: vImagePixelCount(values.count), rowBytes: values.count * 2)
                let error = vImageConvert_PlanarFtoPlanar16F(&source, &target, vImage_Flags(kvImageNoFlags))
                precondition(error == kvImageNoError)
            }
            count = values.count
        }
    }

    private static func picture(_ device: MTLDevice, _ w: Int, _ h: Int) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        return device.makeTexture(descriptor: d)
    }

    /// Half floats [1, channels, gh, gw] in an IOSurface, for Core ML and for Metal.
    fileprivate static func surface(_ device: MTLDevice, channels: Int, _ gw: Int, _ gh: Int) throws -> (MTLBuffer, MLMultiArray) {
        var made: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        CVPixelBufferCreate(nil, gw, channels * gh, kCVPixelFormatType_OneComponent16Half, attrs as CFDictionary, &made)
        guard let buffer = made, let io = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue(), CVPixelBufferGetBytesPerRow(buffer) == gw * 2
        else { throw Failure("no \(channels)-channel surface") }
        let length = channels * gh * gw * 2
        guard let metal = device.makeBuffer(
            bytesNoCopy: IOSurfaceGetBaseAddress(io), length: (length + 16383) / 16384 * 16384, options: .storageModeShared,
            deallocator: { _, _ in _ = buffer })
        else { throw Failure("no Metal buffer over the \(channels)-channel surface") }
        return (metal, MLMultiArray(pixelBuffer: buffer, shape: [1, NSNumber(value: channels), NSNumber(value: gh), NSNumber(value: gw)]))
    }

    /// The next slot for a `w` x `h` picture. `alone`: the one kept for pictures prepared, run and lifted in one go.
    private func slot(_ w: Int, _ h: Int, alone: Bool) throws -> Slot {
        if slotSize != (w, h) {
            // The old ones live on with the pictures that still hold them.
            (slots, single, slotSize) = ([], nil, (w, h))
        }
        guard let net = nets.first(where: { $0.size.0 >= w && $0.size.1 >= h }) else { throw Failure("\(w)x\(h) does not fit") }
        if alone {
            if let single { return single }
            let made = try Slot(device, net, w, h)
            single = made
            return made
        }
        while slots.count < LambentNeuralScaler.slotCount { slots.append(try Slot(device, net, w, h)) }
        next = (next + 1) % slots.count
        return slots[next]
    }

    /// The first of a picture's three steps: its weight maps and the U-Net's input, on the GPU, waited for. `luma` and `chroma`: the
    /// picture's video-range planes (`codeScale` turns a sample into a 10-bit code), in `matrix`. Then `infer` with the slot, and
    /// `encodeResidual` ahead of the lift. The slots go round as the AI upscaler's do: at most three pictures between here and the end
    /// of their lift, or with `alone` one.
    func prepare(luma: MTLTexture, chroma: MTLTexture, codeScale: Float, matrix: LambentYCbCr, alone: Bool = false) -> Slot? {
        let started = CACurrentMediaTime()
        let w = luma.width & ~1, h = luma.height & ~1
        // The condition's buffers are shared: one picture at a time, whichever queue asks.
        lock.lock()
        defer { lock.unlock() }
        guard w >= 2, h >= 2, let slot = try? slot(w, h, alone: alone), let buffer = queue.makeCommandBuffer(),
            let encoder = buffer.makeComputeCommandEncoder()
        else { return nil }
        encoder.label = "Auto HDR salutu"
        let encoded = encodeInput(encoder, slot, luma: luma, chroma: chroma, codeScale: codeScale, matrix: matrix)
        encoder.endEncoding()
        guard encoded else { return nil }
        buffer.commit()
        buffer.waitUntilCompleted()
        guard buffer.error == nil else { return nil }
        slot.packMs = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
        slot.packWallMs = (CACurrentMediaTime() - started) * 1000
        return slot
    }

    /// The U-Net on the slot's input, on the Neural Engine, waited for.
    func infer(_ slot: Slot) throws {
        let started = CACurrentMediaTime()
        _ = try slot.model.prediction(from: slot.features, options: slot.options)
        slot.engineMs = (CACurrentMediaTime() - started) * 1000
    }

    /// The slot's residual as a picture, in `buffer`, and the lift for the passes after it there. One picture at a time: the next is
    /// encoded once this one's lift is done (`LambentLiftProcessor.process` waits for it).
    func encodeResidual(_ slot: Slot, _ buffer: MTLCommandBuffer) -> LambentLift? {
        if residual?.width != slot.w || residual?.height != slot.h { residual = Self.picture(device, slot.w, slot.h) }
        guard let residual, let encoder = buffer.makeComputeCommandEncoder() else { return nil }
        var p = LambentBankParams(w: slot.w, h: slot.h, matrix: .bt709, codeScale: 1)
        (p.lw, p.lh) = (UInt32(slot.gw), UInt32(slot.gh))
        encoder.setTexture(residual, index: 2)
        encoder.setBuffer(slot.output, offset: 0, index: 7)
        LambentCondition.grid(encoder, &p, residualPipeline, slot.w, slot.h, 1, MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        return .spatial(tables: tables, maps0: slot.maps0, maps1: slot.maps1, residual: residual)
    }

    private func encodeInput(
        _ encoder: MTLComputeCommandEncoder, _ slot: Slot, luma: MTLTexture, chroma: MTLTexture, codeScale: Float, matrix: LambentYCbCr
    ) -> Bool {
        var p = LambentBankParams(w: slot.w, h: slot.h, matrix: matrix, codeScale: codeScale)
        guard condition.encodeThumbnail(encoder, &p, luma: luma, chroma: chroma) else { return false }
        // The small CNN over the thumbnail, before the condition CNN writes over it.
        let (thumb, spare, scratch) = (condition.acts[0], condition.acts[1], condition.scratch)
        let buffers = [thumb, scratch, spare, scratch, spare, maps]
        encoder.setBuffer(layerWeights, offset: 0, index: 5)
        var (ih, iw) = (LambentCondition.thumbH, LambentCondition.thumbW)
        for (i, layer) in Self.layers.enumerated() {
            (p.ci, p.co, p.ih, p.iw) = (UInt32(layer.ci), UInt32(layer.co), UInt32(ih), UInt32(iw))
            if layer.halve { (ih, iw) = (ih / 2, iw / 2) }
            (p.oh, p.ow, p.pool, p.ks) = (UInt32(ih), UInt32(iw), layer.halve ? 1 : 0, UInt32(layer.ks))
            p.offW = layerOffsets[i]
            encoder.setBuffer(buffers[i], offset: 0, index: 1)
            encoder.setBuffer(buffers[i + 1], offset: 0, index: 2)
            LambentCondition.grid(encoder, &p, layerPipeline, iw, ih, (layer.co + 3) / 4)
        }
        condition.encodeBlocks(encoder, &p)
        (p.lw, p.lh) = (UInt32(iw), UInt32(ih))
        encoder.setBuffer(maps, offset: 0, index: 2)
        encoder.setTextures([slot.maps0, slot.maps1], range: 2..<4)
        encoder.setComputePipelineState(mixPipeline)
        encoder.setBytes(&p, length: MemoryLayout<LambentBankParams>.stride, index: 0)
        encoder.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        // The U-Net's input, from the picture and the tables' PQ.
        encoder.setTextures([tables, slot.maps0, slot.maps1], range: 4..<7)
        (p.lw, p.lh) = (UInt32(slot.gw), UInt32(slot.gh))
        encoder.setBuffer(slot.input, offset: 0, index: 7)
        LambentCondition.grid(encoder, &p, packPipeline, slot.gw, slot.gh)
        return true
    }
}

/// What a pass that lifts reads (`lambentLiftSource`): the bank's table for the picture, or salutu's tables, weight maps and residual.
enum LambentLift {
    case table(MTLTexture)
    case spatial(tables: MTLTexture, maps0: MTLTexture, maps1: MTLTexture, residual: MTLTexture)

    var isSpatial: Bool { if case .spatial = self { return true } else { return false } }

    func bind(_ encoder: MTLComputeCommandEncoder) {
        switch self {
        case .table(let table): encoder.setTexture(table, index: 4)
        case .spatial(let tables, let maps0, let maps1, let residual):
            encoder.setTextures([tables, maps0, maps1, residual], range: 4..<8)
        }
    }
}

/// The lift itself, for every kernel that writes HDR: `LIFT_TEXTURES` are a kernel's arguments for it, `LIFTED(colour, uv)` an output pixel's
/// BT.2020 PQ from its R'G'B' and its place in the picture (0-1, pixel centres). Built with SALUTU for `LambentLift.spatial`.
let lambentLiftSource = """
    #include <metal_stdlib>
    using namespace metal;

    constexpr sampler liftSampler(coord::normalized, filter::linear, address::clamp_to_edge);

    #ifdef SALUTU
    // SDR R'G'B' as an HDR TV shows it: BT.1886 light, BT.709 in BT.2020, white at 203 nits, PQ.
    inline float3 lift_bt2408(float3 rgb) {
        const float3x3 to2020 = float3x3(float3(0.6274, 0.0691, 0.0164), float3(0.3293, 0.9195, 0.0880), float3(0.0433, 0.0114, 0.8956));
        float3 l = pow(clamp(to2020 * pow(rgb, 2.4) * 203.0 / 10000.0, 0.0, 1.0), 0.1593017578125);
        return pow((0.8359375 + 18.8515625 * l) / (1.0 + 18.6875 * l), 78.84375);
    }

    // BT.2408 plus the six tables' corrections, each times its weight at `uv`. The tables lie side by side along R' in one 198 x 33 x 33
    // texture; a grid point is read at its centre, so a lookup never reaches into the next table.
    inline float3 lift_tables(float3 rgb, float2 uv, texture3d<float> tables, texture2d<float> maps0, texture2d<float> maps1) {
        float4 a = maps0.sample(liftSampler, uv), b = maps1.sample(liftSampler, uv);
        float w[6] = {a.x, a.y, a.z, a.w, b.x, b.y};
        float3 c = rgb * 32.0 + 0.5, sum = 0;
        for (uint k = 0; k < 6; k++)
            sum += w[k] * tables.sample(liftSampler, float3((c.x + 33.0 * float(k)) / 198.0, c.y / 33.0, c.z / 33.0)).rgb;
        return lift_bt2408(rgb) + sum;
    }

    #define LIFT_TEXTURES texture3d<float> tables [[texture(4)]], texture2d<float> maps0 [[texture(5)]], \\
        texture2d<float> maps1 [[texture(6)]], texture2d<float> residual [[texture(7)]]
    #define LIFTED(colour, uv) clamp(lift_tables(colour, uv, tables, maps0, maps1) + 0.25 * residual.sample(liftSampler, uv).rgb, 0.0, 1.0)
    #else
    #define LIFT_TEXTURES texture3d<float> lut [[texture(4)]]
    #define LIFTED(colour, uv) lut.sample(liftSampler, (colour) * (64.0 / 65.0) + 0.5 / 65.0).rgb
    #endif
    """

// The Mac enhancer's salutu kernels (Agcm.swift), after `lambentConditionSource` and `lambentLiftSource`.
private let spatialSource = """
    // The small CNN's layers: a 3x3 (zero padding, then ReLU; ks 3) or 1x1 convolution at ih x iw, with `pool` a 2x2 average after it to
    // oh x ow (an odd last row or column dropped): a thread an output pixel and four channels. Channels lie four to a float4, slice after
    // slice; the first layer's input is the thumbnail's three planes and the last one's output the six maps' planes. `wts`: for each slice
    // of outputs, its bias, then for each slice of inputs and tap a matrix, a column an input channel.
    kernel void salutu_layer(device const float* src [[buffer(1)]], device float* dst [[buffer(2)]], device const float4* wts [[buffer(5)]],
                             constant Bank& p [[buffer(0)]], uint3 id [[thread_position_in_grid]]) {
        uint outs = (p.co + 3) / 4, ins = (p.ci + 3) / 4, taps = p.ks * p.ks;
        if (id.x >= p.ow || id.y >= p.oh || id.z >= outs) return;
        uint plane = p.ih * p.iw, n = p.pool != 0 ? 2 : 1;
        int r = int(p.ks / 2);
        device const float4* w = wts + p.off_w + id.z * (1 + ins * taps * 4);
        device const float4* s4 = (device const float4*)src;
        float4 out = 0;
        for (uint sy = 0; sy < n; sy++)
            for (uint sx = 0; sx < n; sx++) {
                int y = int(id.y * n + sy), x = int(id.x * n + sx);
                float4 acc = w[0];
                device const float4* m = w + 1;
                for (int yy = y - r; yy <= y + r; yy++)
                    for (int xx = x - r; xx <= x + r; xx++, m += 4 * ins) {
                        if (yy < 0 || xx < 0 || yy >= int(p.ih) || xx >= int(p.iw)) continue;
                        uint at = uint(yy) * p.iw + uint(xx);
                        for (uint c = 0; c < ins; c++) {
                            float4 v = p.ci == 3 ? float4(src[at], src[plane + at], src[2 * plane + at], 0) : s4[c * plane + at];
                            acc += m[c * 4] * v.x + m[c * 4 + 1] * v.y + m[c * 4 + 2] * v.z + m[c * 4 + 3] * v.w;
                        }
                    }
                out += p.ks == 3 ? max(acc, 0.0) : acc;
            }
        out /= float(n * n);
        uint o = p.oh * p.ow, here = id.y * p.ow + id.x;
        if (p.ks == 3) {
            ((device float4*)dst)[id.z * o + here] = out;
        } else {
            for (uint c = 0; c < 4 && id.z * 4 + c < p.co; c++) dst[(id.z * 4 + c) * o + here] = out[c];
        }
    }

    // The picture-wide weights (the condition CNN's last 1x1 to 32 numbers averaged over the last block's output, which is the 1x1 of its
    // channels' averages, then the 32 -> 6 linear layer) added to the six maps (6 planes of lw x lh), into two textures: tables 0-3, then 4 and 5.
    kernel void salutu_mix(device const float* src [[buffer(1)]], device const float* maps [[buffer(2)]], device const float* wts [[buffer(4)]],
                           texture2d<float, access::write> maps0 [[texture(2)]], texture2d<float, access::write> maps1 [[texture(3)]],
                           constant Bank& p [[buffer(0)]], uint t [[thread_position_in_threadgroup]]) {
        threadgroup float means[128], cond[32], mixed[6];
        uint n = p.oh * p.ow;
        if (t < 128) {
            float sum = 0;
            for (uint q = 0; q < n; q++) sum += src[t * n + q];
            means[t] = sum / float(n);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (t < 32) {
            float z = wts[OFF_cond5_bias + t];
            for (uint c = 0; c < 128; c++) z += wts[OFF_cond5_weight + t * 128 + c] * means[c];
            cond[t] = z;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (t < 6) {
            float a = wts[OFF_mix_bias + t];
            for (uint k = 0; k < 32; k++) a += wts[OFF_mix_weight + t * 32 + k] * cond[k];
            mixed[t] = a;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint cells = p.lw * p.lh;
        for (uint e = t; e < cells; e += 256) {
            float v[6];
            for (uint k = 0; k < 6; k++) v[k] = maps[k * cells + e] + mixed[k];
            uint2 at = uint2(e % p.lw, e / p.lw);
            maps0.write(float4(v[0], v[1], v[2], v[3]), at);
            maps1.write(float4(v[4], v[5], 0, 0), at);
        }
    }

    // The U-Net's input at its pixel gid (lw x lh, a plane a channel, half): for each of the 2 x 2 pixels it packs (the
    // picture's edge repeated), the picture and the tables' PQ, clamped, (v - 0.5) x 2, at channel ch * 4 + dy * 2 + dx.
    kernel void salutu_pack(texture2d<float> inY [[texture(0)]], texture2d<float> inC [[texture(1)]], texture3d<float> tables [[texture(4)]],
                            texture2d<float> maps0 [[texture(5)]], texture2d<float> maps1 [[texture(6)]], device half* x [[buffer(7)]],
                            constant Bank& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= p.lw || gid.y >= p.lh) return;
        uint plane = p.lw * p.lh;
        device half* o = x + gid.y * p.lw + gid.x;
        for (uint sub = 0; sub < 4; sub++) {
            uint2 at = uint2(min(gid.x * 2 + (sub & 1), p.w - 1), min(gid.y * 2 + (sub >> 1), p.h - 1));
            float3 rgb = to_rgb(inY.read(at).r, inC.read(at / 2).rg, p.kr, p.kb, p.codeScale);
            float3 e = lift_tables(rgb, (float2(at) + 0.5) / float2(p.w, p.h), tables, maps0, maps1);
            float3 a = (rgb - 0.5) * 2.0, b = (clamp(e, 0.0, 1.0) - 0.5) * 2.0;
            for (uint c = 0; c < 3; c++) {
                o[(c * 4 + sub) * plane] = half(a[c]);
                o[((c + 3) * 4 + sub) * plane] = half(b[c]);
            }
        }
    }

    // The U-Net's residual as a picture (its half-size output pixel-shuffled: channel c * 4 + dy * 2 + dx).
    kernel void salutu_residual(device const half* r [[buffer(7)]], texture2d<half, access::write> res [[texture(2)]],
                                constant Bank& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= p.w || gid.y >= p.h) return;
        uint sub = (gid.y & 1) * 2 + (gid.x & 1), plane = p.lw * p.lh;
        device const half* o = r + gid.y / 2 * p.lw + gid.x / 2;
        res.write(half4(o[sub * plane], o[(4 + sub) * plane], o[(8 + sub) * plane], 0), gid);
    }
    """
