import Metal
import XCTest

@testable import Runner

/// The client's upscale is a step of Lambent Server's plan (LambentClientUpscale.swift), and its scaler follows the device's GPU.
final class LambentClientUpscaleTests: XCTestCase {
  private let enhanced = "http://192.168.1.20:47800/v1/enhanced/i_42/index.m3u8?tv=1&q=4&hdr=1&dv=0&blacks=0&maxh=1080&audio=0"

  // MARK: - The plan's step

  func testThePlanAsksWithCup() {
    XCTAssertEqual(LambentClientUpscale.planHeight(URL(string: enhanced + "&cup=2160&t=abc")), 2160)
    XCTAssertEqual(LambentClientUpscale.planHeight(URL(string: enhanced + "&CUP=1440")), 1440)
  }

  func testWithoutCupNothingUpscalesHere() {
    // Without Lambent Enhance or a trial the plan does not ask, whatever the stream is.
    XCTAssertNil(LambentClientUpscale.planHeight(URL(string: enhanced)))
    XCTAssertNil(LambentClientUpscale.planHeight(URL(string: enhanced + "&cmp=1")))
    XCTAssertNil(LambentClientUpscale.planHeight(nil))
  }

  func testACupThatIsNotALineCountDoesNotAsk() {
    XCTAssertNil(LambentClientUpscale.planHeight(URL(string: enhanced + "&cup=0")))
    XCTAssertNil(LambentClientUpscale.planHeight(URL(string: enhanced + "&cup=-2160")))
    XCTAssertNil(LambentClientUpscale.planHeight(URL(string: enhanced + "&cup=on")))
    XCTAssertNil(LambentClientUpscale.planHeight(URL(string: enhanced + "&cup=")))
  }

  func testOnlyLambentsEnhancedStreamCarriesThePlan() {
    // A direct play or Jellyfin's own transcode has no plan step, even with a `cup` in its query.
    XCTAssertNil(LambentClientUpscale.planHeight(URL(string: "http://192.168.1.20:47800/Items/i_42/Download?static=true&cup=2160")))
    XCTAssertNil(LambentClientUpscale.planHeight(URL(string: "file:///var/mobile/Downloads/film.mkv?cup=2160")))
  }

  func testRavuLiteIsFreeWithoutAPlanStep() {
    // A direct play with no step, and a file from any server.
    XCTAssertTrue(LambentClientUpscale.freeUpscale(URL(string: "http://192.168.1.20:47800/Videos/i_42/stream.mkv?static=true")))
    XCTAssertTrue(LambentClientUpscale.freeUpscale(URL(string: "https://plex.example/library/parts/1/file.mkv")))
    // The plan's step buys the whole ladder instead.
    XCTAssertFalse(LambentClientUpscale.freeUpscale(URL(string: "http://192.168.1.20:47800/Videos/i_42/stream.mkv?static=true&cup=2160")))
    // The PC's picture, a compare among them, stays as the plan has it.
    XCTAssertFalse(LambentClientUpscale.freeUpscale(URL(string: enhanced)))
    XCTAssertFalse(LambentClientUpscale.freeUpscale(URL(string: enhanced + "&cmp=1")))
    XCTAssertFalse(LambentClientUpscale.freeUpscale(nil))
  }

  func testTheFreeLadderHasNoNetwork() {
    XCTAssertEqual(LambentClientUpscale.freeLadder, [.prescaler("ravu-lite-ar-r3"), .catmullRom, .none])
  }

  func testThePlanGivesTheLiftWithChdr() {
    XCTAssertTrue(LambentClientUpscale.planLift(URL(string: enhanced + "&chdr=1")))
    XCTAssertTrue(LambentClientUpscale.planLift(URL(string: enhanced + "&CHDR=1&cup=2160")))
    XCTAssertFalse(LambentClientUpscale.planLift(URL(string: enhanced)))
    XCTAssertFalse(LambentClientUpscale.planLift(URL(string: enhanced + "&chdr=0")))
    XCTAssertFalse(LambentClientUpscale.planLift(URL(string: "http://192.168.1.20:47800/Items/i_42/Download?static=true&chdr=1")))
  }

  // MARK: - Only what is worth the iPad's power

  private func work(
    lift: Bool = false, hdrSource: Bool = false, headroom: CGFloat = 2, lowPower: Bool = false, cup: Bool = true,
    picture: (Int, Int) = (1920, 1080), fitted: (Int, Int) = (2388, 1343)
  ) -> LambentClientUpscale.Work? {
    LambentClientUpscale.iPadWork(
      liftAsked: lift, sourceHDR: hdrSource, headroom: headroom, lowPower: lowPower, upscaleAsked: cup, picture: picture,
      fitted: fitted)
  }

  func testA1080pTitleFullScreenIsLeftToAVPlayer() {
    // 1.24x on an 11-inch iPad Pro: nothing worth the Metal path.
    XCTAssertNil(work())
    // A 720p title there is 1.86x: upscaled.
    XCTAssertEqual(work(picture: (1280, 720)), .init(hdr: false, size: (2388, 1343)))
  }

  func testTheLiftRunsWhenThePlanAsksAndTheScreenHasTheHeadroom() {
    // With the lift running anyway, its last pass scales too.
    XCTAssertEqual(work(lift: true), .init(hdr: true, size: (2388, 1343)))
    // Without `cup` the lifted picture keeps its size.
    XCTAssertEqual(work(lift: true, cup: false), .init(hdr: true, size: nil))
  }

  func testNoLiftWithoutHeadroomInLowPowerModeOrForAnHDRPicture() {
    XCTAssertNil(work(lift: true, headroom: 1, cup: false))
    XCTAssertNil(work(lift: true, lowPower: true, cup: false))
    XCTAssertNil(work(lift: true, hdrSource: true, cup: false))
    // The PC's HDR10 is still upscaled where that pays.
    XCTAssertEqual(work(lift: true, hdrSource: true, picture: (1280, 720)), .init(hdr: false, size: (2388, 1343)))
  }

  func testWorkLabels() {
    XCTAssertEqual(LambentClientUpscale.label(hdr: true, scaler: nil), "Auto HDR")
    XCTAssertEqual(LambentClientUpscale.label(hdr: true, scaler: .catmullRom), "Auto HDR · Shader upscale")
    XCTAssertEqual(LambentClientUpscale.label(hdr: false, scaler: .neural(fast: false)), "AI upscale")
    XCTAssertNil(LambentClientUpscale.label(hdr: false, scaler: LambentLiftProcessor.Scaler.none))
  }

  // MARK: - Device selection

  /// A GPU of Apple family `family` (7: A14, M1; 8: A15, A16, M2; 9: A17 Pro, M3, M4; 10: A19, M5).
  private func ladder(family: Int, models: Bool = true) -> [LambentLiftProcessor.Scaler] {
    LambentClientUpscale.ladder(
      supports: { $0.rawValue >= MTLGPUFamily.apple1.rawValue && $0.rawValue <= MTLGPUFamily.apple1.rawValue + family - 1 },
      neuralModels: { _ in models })
  }

  private let shaders: [LambentLiftProcessor.Scaler] = [.prescaler("ravu-lite-ar-r3"), .catmullRom, .none]

  func testAnA14OrM1IPadUpscalesWithTheShaders() {
    XCTAssertEqual(ladder(family: 7), shaders)
    XCTAssertEqual(ladder(family: 5), shaders)  // A12: iPad 8th generation, iPad mini 5
  }

  func testFromTheA15TheAIUpscalerLeads() {
    // A15 (iPad mini 6), A16 (iPad 11th generation), M2 (iPad Air, iPad Pro): the network, then its student for 50 / 60 fps.
    XCTAssertEqual(ladder(family: 8), [.neural(fast: false), .neural(fast: true)] + shaders)
    // A17 Pro (iPad mini 7), M3 (iPad Air), M4 (iPad Pro): the same; FSRCNNX still waits for an A19-class GPU.
    XCTAssertEqual(ladder(family: 9), [.neural(fast: false), .neural(fast: true)] + shaders)
  }

  func testAnA19OrM5AddsFSRCNNX() {
    XCTAssertEqual(
      ladder(family: 10), [.neural(fast: false), .neural(fast: true), .prescaler("FSRCNNX_x2_8-0-4-1")] + shaders)
  }

  func testWithoutTheModelsTheShadersLead() {
    XCTAssertEqual(ladder(family: 9, models: false), shaders)
  }

  func testThisDevicesLadderEndsAtNone() {
    guard let device = MTLCreateSystemDefaultDevice() else { return }
    let mine = LambentClientUpscale.ladder(
      supports: { device.supportsFamily($0) }, neuralModels: { LambentNeuralScaler.available(student: $0) })
    XCTAssertEqual(mine.last, LambentLiftProcessor.Scaler.none)
  }

  /// A direct play carries the steps a paid screen was given; one without them, or another server's file, has none.
  func testADirectPlayCarriesThePaidSteps() {
    let paid = URL(string: "http://pc:47800/Videos/abc/stream?MediaSourceId=abc&Static=true&cup=2160&chdr=1")
    XCTAssertEqual(LambentClientUpscale.planHeight(paid), 2160)
    XCTAssertTrue(LambentClientUpscale.planLift(paid))
    let unpaid = URL(string: "http://pc:47800/Videos/abc/stream?MediaSourceId=abc&Static=true")
    XCTAssertNil(LambentClientUpscale.planHeight(unpaid))
    XCTAssertFalse(LambentClientUpscale.planLift(unpaid))
    XCTAssertEqual(LambentClientUpscale.planHeight(URL(string: "http://pc:47800/Videos/abc/stream.mkv?cup=1080")), 1080)
    let other = URL(string: "http://pc:47800/Items/abc/Download?cup=2160&chdr=1")
    XCTAssertNil(LambentClientUpscale.planHeight(other))
    XCTAssertFalse(LambentClientUpscale.planLift(other))
    // Deepen blacks: its own member; an enhanced stream's `blacks` is the PC's work, done already.
    XCTAssertTrue(LambentClientUpscale.planDeepenBlacks(paid.flatMap { URL(string: $0.absoluteString + "&cblk=1") }))
    XCTAssertFalse(LambentClientUpscale.planDeepenBlacks(paid))
    XCTAssertFalse(LambentClientUpscale.planDeepenBlacks(URL(string: enhanced.replacingOccurrences(of: "blacks=0", with: "blacks=1") + "&chdr=1")))
  }

  /// The Apple TV has no power rule: it does what the plan asks, and nothing the plan does not.
  func testDolbyVisionNeedsTheServersWordAndBothSwitches() {
    let master = "http://127.0.0.1:52000/v1/enhanced/plex-1/master.m3u8?tv=1&q=4&hdr=1&dv=1&maxh=2160&cup=2160"
    XCTAssertTrue(LambentClientUpscale.declaresDolbyVision(URL(string: master + "&dvhls=1&start=60.000&t=abc")))
    // An older server's master doesn't name it, so AVPlayer plays HDR10 whatever the television is asked for.
    XCTAssertFalse(LambentClientUpscale.declaresDolbyVision(URL(string: master)))
    // The player's own switches.
    let offered = master + "&dvhls=1"
    XCTAssertFalse(LambentClientUpscale.declaresDolbyVision(URL(string: offered.replacingOccurrences(of: "&dv=1", with: "&dv=0"))))
    XCTAssertFalse(LambentClientUpscale.declaresDolbyVision(URL(string: offered.replacingOccurrences(of: "&hdr=1", with: "&hdr=0"))))
    XCTAssertFalse(LambentClientUpscale.declaresDolbyVision(URL(string: "http://192.168.1.20/Videos/1/stream.mkv?hdr=1&dv=1&dvhls=1")))
    XCTAssertFalse(LambentClientUpscale.declaresDolbyVision(nil))
  }

  /// A picture lifted here keeps a Dolby Vision television in Dolby Vision.
  func testALiftedPictureKeepsTheTelevisionInDolbyVision() {
    XCTAssertEqual(LambentClientUpscale.liftRange(takesDolbyVision: true), .dolbyVision)
    XCTAssertEqual(LambentClientUpscale.liftRange(takesDolbyVision: false), .hdr10)
  }

  func testTheAppleTVDoesWhatThePlanAsks() {
    let hd = (1920, 1080), uhd = (3840, 2160)
    func work(lift: Bool, hdr: Bool = false, upscale: Bool, picture: (Int, Int) = (1920, 1080), fitted: (Int, Int) = (3840, 2160))
      -> LambentClientUpscale.Work?
    {
      LambentClientUpscale.appleTVWork(liftAsked: lift, sourceHDR: hdr, upscaleAsked: upscale, picture: picture, fitted: fitted)
    }
    // No plan step: nothing runs, whatever the picture.
    XCTAssertNil(work(lift: false, upscale: false))
    // Each step alone, and both.
    XCTAssertEqual(work(lift: false, upscale: true), .init(hdr: false, size: uhd))
    XCTAssertEqual(work(lift: true, upscale: false), .init(hdr: true, size: nil))
    XCTAssertEqual(work(lift: true, upscale: true), .init(hdr: true, size: uhd))
    // The PC's HDR10 is never lifted again; it is still upscaled.
    XCTAssertNil(work(lift: true, hdr: true, upscale: false))
    XCTAssertEqual(work(lift: true, hdr: true, upscale: true), .init(hdr: false, size: uhd))
    // A picture already at the screen's size has nothing to upscale.
    XCTAssertNil(work(lift: false, upscale: true, picture: uhd))
    XCTAssertEqual(work(lift: true, upscale: true, picture: hd, fitted: hd), .init(hdr: true, size: nil))
  }

  func testTheAIUpscalerRunsFrom1_4x() {
    // A 1080p title full screen: 11-inch iPad Pro 1.24x, iPad mini 1.18x: the shaders.
    XCTAssertFalse(LambentClientUpscale.neuralPays(picture: (1920, 1080), output: (2388, 1343)))
    XCTAssertFalse(LambentClientUpscale.neuralPays(picture: (1920, 1080), output: (2266, 1274)))
    // 13-inch iPad Pro 1.43x, a 720p title on the 11-inch 1.86x, a 1080p title on a 4K TV 2x: the network.
    XCTAssertTrue(LambentClientUpscale.neuralPays(picture: (1920, 1080), output: (2752, 1548)))
    XCTAssertTrue(LambentClientUpscale.neuralPays(picture: (1280, 720), output: (2388, 1343)))
    XCTAssertTrue(LambentClientUpscale.neuralPays(picture: (1920, 1080), output: (3840, 2160)))
    // The smaller of the two scales decides (a wide title fit to the width).
    XCTAssertFalse(LambentClientUpscale.neuralPays(picture: (1920, 800), output: (3840, 1100)))
  }

  // MARK: - Where it is shown

  func testAnIPadPro11ShowsA1080pTitleAtItsWidth() {
    // 1210 x 834 points at 2 pixels a point: the picture fits the width, 2420 pixels.
    let size = LambentClientUpscale.outputSize(
      picture: (1920, 1080), bounds: CGSize(width: 1210, height: 834), scale: 2, maxHeight: 2160)
    XCTAssertEqual(size.0, 2420)
    XCTAssertEqual(size.1, 1361)
  }

  func testThePlansLinesCapTheUpscale() {
    let size = LambentClientUpscale.outputSize(
      picture: (1280, 720), bounds: CGSize(width: 1366, height: 1024), scale: 2, maxHeight: 1080)
    XCTAssertEqual(size.0, 1920)
    XCTAssertEqual(size.1, 1080)
  }

  func testAPictureBiggerThanItsPlaceIsNeverShrunkHere() {
    let size = LambentClientUpscale.outputSize(
      picture: (3840, 2160), bounds: CGSize(width: 1210, height: 834), scale: 2, maxHeight: 2160)
    XCTAssertEqual(size.0, 3840)
    XCTAssertEqual(size.1, 2160)
  }

  func testLabels() {
    XCTAssertEqual(LambentClientUpscale.label(.neural(fast: true)), "AI upscale")
    XCTAssertEqual(LambentClientUpscale.label(.prescaler("ravu-lite-ar-r3")), "Shader upscale")
    XCTAssertEqual(LambentClientUpscale.label(.catmullRom), "Shader upscale")
    XCTAssertNil(LambentClientUpscale.label(.none))
  }
}
