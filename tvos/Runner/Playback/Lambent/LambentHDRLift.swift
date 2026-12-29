import AVFoundation
import AVKit
import AetherEngine
import CoreMedia
import CoreVideo
import Metal
import QuartzCore
import os
#if canImport(UIKit)
    import UIKit
    typealias LiftHostView = UIView
#else
    import AppKit
    typealias LiftHostView = NSView
#endif

/// The picture's work on the device: Lambent Enhance's steps, the upscale and the HDR lift, each only when Lambent Server's plan asks,
/// and without them the free RAVU-lite (LambentClientUpscale.swift). There is no setting.
///
/// AetherEngine plays the title through AVPlayer as usual. Its frames are
/// taken from an `AVPlayerItemVideoOutput`, lifted on the GPU by Lambent Auto
/// HDR's bank of sixteen tables (LambentAutoHDR.swift, each picture its own
/// table; on an A19 up to 30 fps by salutu, LambentSpatialHDR.swift), and presented as BT.2020 PQ in an `AVSampleBufferDisplayLayer` laid
/// over the hidden `AVPlayerLayer`. The television is asked for Dolby Vision, or
/// HDR10 where it has none, at the film's rate (`LambentTVMode`).
///
/// `cup` in the enhanced stream's URL upscales (the AI upscaler on the Neural Engine, else a shader; LambentLiftProcessor.swift; the
/// picture keeps the PC's colours, SDR or HDR10, an HDR10 one through the shaders: the AI upscaler's network was trained on SDR),
/// `chdr=1` lifts an SDR picture to HDR10 (only with Auto HDR's weights in the bundle). The Apple TV does what the plan asks (`LambentClientUpscale.appleTVWork`); the iPad only
/// what is worth its power (`LambentClientUpscale.iPadWork`); else AVPlayer shows the picture itself. A Dolby Vision stream is left
/// to AVPlayer, which keeps its metadata. `cblk=1` deepens an SDR picture's raised blacks before both (LambentDeepenBlacks.swift).
/// `cblk` comes only with a direct play: the PC's own stream has had it done. In a compare (`cmp=1`, the PC's original on the left half) only the right half is done
/// here, over AVPlayer's own picture. Logs `[LambentHDR]` lines every 2 s.
@MainActor
final class LambentHDRLift {
    private weak var playerLayer: AVPlayerLayer?
    private weak var item: AVPlayerItem?
    private weak var host: LiftHostView?
    private var output: AVPlayerItemVideoOutput?
    private let liftView = LiftView()
    private var displayLayer: AVSampleBufferDisplayLayer { liftView.layer as! AVSampleBufferDisplayLayer }
    private var link: CADisplayLink?
    private let processor: LambentLiftProcessor
    /// Deepen blacks, on `packQueue`; made for the first title that asks.
    private lazy var deepenBlacks = LambentDeepenBlacks()
    /// The plan gives this device Deepen blacks (`cblk=1`); off for an HDR picture.
    private var deepens = false
    private let queue = DispatchQueue(label: "lambent.hdr-lift", qos: .userInteractive)
    /// The AI upscaler's first two stages, each a picture ahead of the next: the pack on the GPU, then the network on the Neural Engine;
    /// `queue` finishes on the GPU.
    private let packQueue = DispatchQueue(label: "lambent.hdr-lift.pack", qos: .userInteractive)
    private let neuralQueue = DispatchQueue(label: "lambent.hdr-lift.neural", qos: .userInteractive)
    /// Seconds from fetching a picture to handing it to the display layer, smoothed (`queue` writes it, the main thread reads it).
    private let latency = OSAllocatedUnfairLock(initialState: 0.0)
    private var frameRate: Double = 24
    private var lastReport = CACurrentMediaTime()
    private var started = false
    private var hdr = false
    /// The plan's most lines for the client's upscale (`cup`); nil: the plan does not ask.
    private var maxHeight: Int?
    /// The plan gives this device the HDR lift (`chdr=1`).
    private var liftAsked = false
    /// No plan's step: the free RAVU-lite.
    private var free = false
    /// A compare stream: the left half stays AVPlayer's.
    private var compare = false
    /// The first picture's size.
    private var pictureSize: (Int, Int)?
    /// What the player's chip and panel call the upscale running here (`LambentClientUpscale.label`), nil when none is; called on the
    /// main thread when it changes.
    var onUpscale: ((String?) -> Void)?
    /// The Auto HDR network that lifted the last pictures ("Salutu", "16 tables"), "" for none: the player's panel names it.
    private(set) var network = ""
    private var reportedLabel: String?
    /// How far ahead of the next vsync a picture is fetched and shown, so the processing time does not put the picture behind the
    /// sound (0 when a picture is ready by the next vsync).
    private var lead: CFTimeInterval = 0
    /// Pictures handed to the stages and not yet shown; a new one is dropped at 3 (the network's slots), so a slow picture never queues
    /// more behind it.
    private let inFlight = OSAllocatedUnfairLock(initialState: 0)

    init?() {
        guard let processor = LambentLiftProcessor() else { return nil }
        self.processor = processor
    }

    var isRunning: Bool { output != nil }

    /// This device can lift (Auto HDR's weights are in the bundle).
    var canLift: Bool { processor.canLift }

    /// Starts on the engine's AVPlayer once its item exists, when the plan asks (`planHeight`, its `cup`; `lift`, its `chdr=1`) or for
    /// the free upscale (`free`), and not for Dolby Vision; `compare`: the stream is a compare (`cmp=1`); `deepenBlacks`: its `cblk=1`.
    func start(engine: AetherEngine, in view: LiftHostView, planHeight: Int?, lift: Bool, compare: Bool, free: Bool = false, deepenBlacks: Bool = false)
        -> Bool
    {
        guard planHeight != nil || lift || free, engine.sourceVideoFormat != .dolbyVision else { return false }
        guard output == nil, let layer = engine.nativePlayerLayer, let item = layer.player?.currentItem
        else { return false }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            // What VideoToolbox decodes H.264 / 8-bit HEVC into: no conversion on the way out.
            kCVPixelBufferPixelFormatTypeKey as String: [
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            ],
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        // A compare keeps AVPlayer's picture under the lifted right half.
        output.suppressesPlayerRendering = !compare
        item.add(output)
        self.output = output
        self.item = item
        self.playerLayer = layer
        host = view
        frameRate = engine.sourceVideoFrameRate ?? 24
        hdr = false
        maxHeight = planHeight
        self.free = free
        // Without Auto HDR's tables in the bundle nothing is lifted here.
        liftAsked = lift && processor.canLift
        self.compare = compare
        liftView.rightHalfOnly = compare
        started = false
        lead = 0
        deepens = deepenBlacks
        if deepens, let blacks = self.deepenBlacks { packQueue.async { blacks.reset() } }
        processor.reset()
        processor.useLadder(free: free)
        processor.hdr = hdr
        processor.sourceBitrate = engine.sourceVideoBitrate
        processor.sourceCodec = engine.sourceVideoCodecName ?? ""
        processor.outputSize = nil
        processor.pipelined = true
        latency.withLock { $0 = 0 }

        displayLayer.videoGravity = layer.videoGravity
        liftView.frame = view.bounds
        #if canImport(UIKit)
            liftView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            liftView.isUserInteractionEnabled = false
            liftView.backgroundColor = .black
        #else
            liftView.autoresizingMask = [.width, .height]
            liftView.layer?.backgroundColor = NSColor.black.cgColor
        #endif
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(
            allocator: nil, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase)
        if let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1)
            displayLayer.controlTimebase = timebase
        }
        view.addSubview(liftView)
        layer.opacity = compare ? 1 : 0

        #if canImport(UIKit)
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        #else
            let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        #endif
        link.add(to: .main, forMode: .common)
        self.link = link
        NSLog("[LambentHDR] started fps %.3f bitrate %lld plan %@%@%@%@", frameRate, engine.sourceVideoBitrate,
            planHeight.map { "cup=\($0)" } ?? (free ? "free" : "none"), lift ? " chdr" : "", deepenBlacks ? " cblk" : "", compare ? " compare" : "")
        return true
    }

    func stop() {
        link?.invalidate()
        link = nil
        if let output, let item { item.remove(output) }
        output = nil
        item = nil
        playerLayer?.opacity = 1
        playerLayer = nil
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        liftView.removeFromSuperview()
        report(label: nil)
        started = false
        host = nil
    }

    /// Tells the player what upscales here, when that changes.
    private func report(label: String?, network: String = "") {
        guard label != reportedLabel || network != self.network else { return }
        reportedLabel = label
        self.network = network
        onUpscale?(label)
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let output else { return }
        let target = link.targetTimestamp + lead
        let itemTime = output.itemTime(forHostTime: target)
        if output.hasNewPixelBuffer(forItemTime: itemTime),
            let source = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil)
        {
            if !started {
                started = true
                // The first picture says what the stream really is (the probe can call it SDR). A lift needs the television in
                // Dolby Vision or HDR10.
                let transfer = CVBufferCopyAttachment(source, kCVImageBufferTransferFunctionKey, nil) as? String
                let alreadyHDR = transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
                    || transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
                let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
                guard let host, let screen = host.window?.screen else { stop(); return }
                #if os(tvOS)
                    // What the plan asks: the lift, the upscale (to the screen, in its own pixels: 3840 x 2160 on a 4K panel, up to the
                    // plan's lines), both, or neither (AVPlayer shows it).
                    let fitted = LambentClientUpscale.outputSize(
                        picture: (w, h), bounds: screen.nativeBounds.size, scale: 1, maxHeight: maxHeight)
                    let work = LambentClientUpscale.appleTVWork(
                        liftAsked: liftAsked, sourceHDR: alreadyHDR, upscaleAsked: maxHeight != nil || free, picture: (w, h), fitted: fitted)
                #elseif os(macOS)
                    // The window can grow to the whole screen and shrink again, so the upscale's size follows it (`followWindow`); what
                    // the lift and the upscale need is decided for the screen.
                    let scale = screen.backingScaleFactor
                    let fitted = LambentClientUpscale.outputSize(picture: (w, h), bounds: host.bounds.size, scale: scale, maxHeight: maxHeight)
                    let whole = LambentClientUpscale.outputSize(picture: (w, h), bounds: screen.frame.size, scale: scale, maxHeight: maxHeight)
                    let work = LambentClientUpscale.macWork(
                        liftAsked: liftAsked, sourceHDR: alreadyHDR, headroom: screen.maximumPotentialExtendedDynamicRangeColorComponentValue,
                        lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                        upscaleAsked: maxHeight != nil || (free && !ProcessInfo.processInfo.isLowPowerModeEnabled), picture: (w, h),
                        fitted: fitted, wholeScreen: whole)
                #else
                    // Only the work worth the iPad's power: the lift, the upscale (to the player's place on the screen, in pixels, up to
                    // the plan's lines), both, or neither (AVPlayer shows it).
                    let fitted = LambentClientUpscale.outputSize(
                        picture: (w, h), bounds: host.bounds.size, scale: screen.nativeScale, maxHeight: maxHeight)
                    let work = LambentClientUpscale.iPadWork(
                        liftAsked: liftAsked, sourceHDR: alreadyHDR, headroom: screen.potentialEDRHeadroom,
                        lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                        upscaleAsked: maxHeight != nil || (free && !ProcessInfo.processInfo.isLowPowerModeEnabled), picture: (w, h),
                        fitted: fitted)
                #endif
                guard let work else {
                    NSLog("[LambentHDR] %dx%d to %dx%d, %@: nothing to do here: AVPlayer shows it", w, h, fitted.0, fitted.1,
                        alreadyHDR ? "HDR" : "SDR")
                    stop()
                    report(label: LambentClientUpscale.notNeeded)
                    return
                }
                hdr = work.hdr
                processor.hdr = hdr
                processor.outputSize = work.size
                // The PC's HDR10 keeps its colours (upscaling only); the shaders take it.
                if alreadyHDR {
                    deepens = false
                    NSLog("[LambentHDR] the stream is HDR (%@): upscaling with the shaders", transfer ?? "")
                    processor.skipNeural()
                }
                processor.frameRate = frameRate
                #if !os(macOS)
                if !hdr && !processor.scales(w, h) {
                    NSLog("[LambentHDR] %dx%d: no lift and nothing to upscale: AVPlayer shows it", w, h)
                    stop()
                    report(label: LambentClientUpscale.notNeeded)
                    return
                }
                #endif
                pictureSize = (w, h)
                #if os(tvOS)
                    // Already asked while the title opened, when it was known to be SDR (AetherPlayerWrapper): then this does nothing.
                    if hdr, let window = host.window {
                        LambentTVMode.ask(
                            LambentClientUpscale.liftRange(takesDolbyVision: LambentTVMode.takesDolbyVision), rate: frameRate, in: window)
                    }
                #endif
                updateLead(link)
                NSLog("[LambentHDR] first picture %dx%d, %@ at %.3f Hz, shown at %@, scaler %@", w, h, hdr ? "HDR10" : "SDR", frameRate,
                    processor.outputSize.map { "\($0.0)x\($0.1)" } ?? "its own size", "\(processor.scaler)")
                report(label: LambentClientUpscale.label(hdr: hdr, scaler: processor.scales(w, h) ? processor.scaler : nil))
            }
            let renderer = displayLayer.sampleBufferRenderer
            let processor = processor
            let inFlight = inFlight
            let taken = inFlight.withLock { n -> Bool in
                guard n < LambentNeuralScaler.slotCount else { return false }
                n += 1
                return true
            }
            if taken {
                let fetched = CACurrentMediaTime()
                let queue = queue, latency = latency, neuralQueue = neuralQueue
                let blacks = deepens ? deepenBlacks : nil, time = itemTime.seconds
                packQueue.async {
                  let source = blacks?.process(source, at: time) ?? source
                  let packed = processor.pack(source)
                  neuralQueue.async {
                    let prepared = packed.flatMap { processor.infer($0) }
                    queue.async {
                        defer { inFlight.withLock { $0 -= 1 } }
                        guard let lifted = processor.process(source, deadline: target, prepared: prepared),
                            let sample = Self.sampleBuffer(lifted, at: target)
                        else { return }
                        renderer.enqueue(sample)
                        let took = CACurrentMediaTime() - fetched
                        latency.withLock { $0 = $0 == 0 ? took : $0 + (took - $0) * 0.05 }
                    }
                  }
                }
            }
        }
        #if os(macOS)
            followWindow()
        #endif
        let now = CACurrentMediaTime()
        if now - lastReport >= 2 {
            lastReport = now
            updateLead(link)
            #if canImport(UIKit)
                let headroom = host?.window?.screen.currentEDRHeadroom ?? 0
            #else
                let headroom = host?.window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 0
            #endif
            #if os(tvOS)
                let switching = host?.window?.avDisplayManager.isDisplayModeSwitchInProgress ?? false
            #else
                let switching = false
            #endif
            #if os(tvOS)
                logMissed()
            #endif
            let hdr = hdr
            let blacks = deepens ? deepenBlacks?.report : nil
            queue.async { [processor] in
                let r = processor.takeReport()
                // The ladder may have stepped down (or to none) since the last report.
                let label = r.frames > 0
                    ? LambentClientUpscale.label(
                        hdr: hdr, scaler: processor.outputSize != nil && r.format.contains("->") ? processor.scaler : nil) : nil
                let network = hdr && r.frames > 0 ? (r.lift == "salutu" ? "Salutu" : r.lift) : ""
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.output != nil else { return }
                    self.report(label: label, network: network)
                }
                NSLog(
                    "[LambentHDR] frames %d late %d gpu_ms mean %.3f p95 %.3f ane_ms %.3f edr_headroom %.2f switching %@ %@ %@%@%@",
                    r.frames, r.late, r.meanMs, r.p95Ms, r.engineMs, headroom, switching ? "yes" : "no", r.format, r.scaler,
                    hdr ? " auto_hdr \(r.lift)" : "", blacks.map { String(format: " black_floor %.3f lift %.3f", $0.floor, $0.lift) } ?? "")
            }
        }
    }

    #if os(tvOS)
        /// The display layer's own count: pictures it was given, and those that never reached the screen. A picture made in time can still
        /// be missed, which the report's `late` does not see.
        private func logMissed() {
            displayLayer.sampleBufferRenderer.loadVideoPerformanceMetrics { metrics in
                guard let metrics, metrics.numberOfDroppedFrames > 0 else { return }
                NSLog("[LambentHDR] missed the screen: %ld of %ld pictures", metrics.numberOfDroppedFrames, metrics.totalNumberOfFrames)
            }
        }
    #endif

    #if os(macOS)
        /// A Mac's window changes size while playing: the upscale follows it, in pixels.
        private func followWindow() {
            guard started, maxHeight != nil || free, let (w, h) = pictureSize, let host, let screen = host.window?.screen else { return }
            let fitted = LambentClientUpscale.outputSize(
                picture: (w, h), bounds: host.bounds.size, scale: screen.backingScaleFactor, maxHeight: maxHeight)
            let size = fitted.0 > w && fitted.1 > h ? fitted : nil
            guard size?.0 != processor.outputSize?.0 || size?.1 != processor.outputSize?.1 else { return }
            processor.outputSize = size
        }
    #endif

    /// How long before its time a picture is waiting for the Apple TV's compositor, on top of the time it takes to make: two vsyncs at
    /// 23.976 Hz.
    private static let compositorSlack = 0.0834

    /// As many vsyncs ahead as a picture takes from fetch to display layer, less the one the display link already gives (with 3 ms to
    /// spare). With the AI upscaler that is its three stages, a picture apart, so pictures are fetched two or three film frames ahead;
    /// the shaders fit in one. Before the first measurement, the AI upscaler counts as 60 ms. Changes only when that count of vsyncs does (one picture is skipped or repeated then).
    private func updateLead(_ link: CADisplayLink) {
        let d = max(link.duration, 1.0 / 120)
        var took = latency.withLock { $0 }
        if took == 0 { took = processor.scaler.isNeural ? 0.060 : 0 }
        var want = d * min(8, max(0, ceil((took + 0.003) / d) - 1))
        #if os(tvOS)
            // Every picture was ready in time and still one in eight missed the screen on an Apple TV with an A19 (the display layer's own
            // count, 2026-12-29): salutu's work holds up the system's compositor, which then needs pictures waiting for it. With 83 ms
            // more in hand none is missed; with 42 ms as many as with none. The sixteen tables missed none
            // on the same box without it, so 60 fps titles and older Apple TVs (not measured) stay as they were.
            if hdr, processor.usesSpatial {
                want += d * (Self.compositorSlack / d).rounded()
                // A mean on the edge of a vsync would go back and forth, skipping or repeating a picture each time.
                if want < lead, lead - want < 1.5 * d { return }
            }
        #endif
        if abs(want - lead) > 0.001 { lead = want }
    }

    private nonisolated static func sampleBuffer(_ buffer: CVPixelBuffer, at hostTime: CFTimeInterval) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: CMTime(seconds: hostTime, preferredTimescale: 1_000_000_000),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescription: format, sampleTiming: &timing,
            sampleBufferOut: &sample)
        return sample
    }
}

#if os(tvOS)
    /// The mode Lambent asks of the television in the engine's place: for the PC's Dolby Vision and for a picture lifted here. One for
    /// the app, as the engine and the window are.
    @MainActor
    enum LambentTVMode {
        private static var asked: (range: LambentClientUpscale.TVRange, rate: Double)?
        private static var lastTakesDolbyVision = false

        /// The television takes Dolby Vision. tvOS can name no mode at all for a moment as the app returns to the front: then the last
        /// answer stands.
        static var takesDolbyVision: Bool {
            let modes = AVPlayer.availableHDRModes
            if !modes.isEmpty { lastTakesDolbyVision = modes.contains(.dolbyVision) }
            return lastTakesDolbyVision
        }

        /// Asks for `range` at the film's rate. The format's codec picks the HDMI mode: dvh1 for Dolby Vision, hvc1 for the others. Asking
        /// again for the mode already asked for can start another switch, so that does nothing.
        static func ask(_ range: LambentClientUpscale.TVRange, rate: Double, in window: UIWindow) {
            let manager = window.avDisplayManager
            if let asked, asked.range == range, abs(asked.rate - rate) < 0.01, manager.preferredDisplayCriteria != nil { return }
            let extensions: [CFString: Any] = [
                kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
                kCMFormatDescriptionExtension_TransferFunction: range == .hlg
                    ? kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG : kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ,
                kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020,
            ]
            var description: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreate(
                allocator: nil, codecType: range == .dolbyVision ? kCMVideoCodecType_DolbyVisionHEVC : kCMVideoCodecType_HEVC,
                width: 3840, height: 2160, extensions: extensions as CFDictionary, formatDescriptionOut: &description)
            guard let description else { return }
            manager.preferredDisplayCriteria = AVDisplayCriteria(refreshRate: Float(rate), formatDescription: description)
            asked = (range, rate)
            NSLog("[LambentHDR] asked the television for %@ at %.3f Hz", "\(range)", rate)
        }

        /// Takes the request back; the television returns to the mode of its menus.
        static func release(_ window: UIWindow?) {
            guard asked != nil else { return }
            asked = nil
            window?.avDisplayManager.preferredDisplayCriteria = nil
        }
    }
#endif

/// The lifted picture's view: its layer is the sample-buffer layer.
#if canImport(UIKit)
    private final class LiftView: UIView {
        override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

        /// A compare: only the right half shows, the original (AVPlayer's own picture) shows through on the left.
        var rightHalfOnly = false {
            didSet {
                layer.mask = rightHalfOnly ? CALayer() : nil
                layer.mask?.backgroundColor = UIColor.black.cgColor
                setNeedsLayout()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            layer.mask?.frame = CGRect(x: bounds.midX, y: 0, width: bounds.width - bounds.midX, height: bounds.height)
        }
    }
#else
    private final class LiftView: NSView {
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
        }

        required init?(coder: NSCoder) { fatalError("This view is only created in code") }

        override func makeBackingLayer() -> CALayer { AVSampleBufferDisplayLayer() }

        // Every click reaches the Flutter OSD.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        /// A compare: only the right half shows, the original (AVPlayer's own picture) shows through on the left.
        var rightHalfOnly = false {
            didSet {
                layer?.mask = rightHalfOnly ? CALayer() : nil
                layer?.mask?.backgroundColor = NSColor.black.cgColor
                needsLayout = true
            }
        }

        override func layout() {
            super.layout()
            layer?.mask?.frame = CGRect(x: bounds.midX, y: 0, width: bounds.width - bounds.midX, height: bounds.height)
        }
    }
#endif
