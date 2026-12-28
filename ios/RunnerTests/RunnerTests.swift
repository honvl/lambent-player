import AVFoundation
import AetherEngine
import Network
import UIKit
import QuartzCore
import XCTest
@testable import Runner

private func cue(_ text: String, start: Double = 1, end: Double = 3,
                 alignment: Int? = nil, position: CGPoint? = nil) -> SubtitleEvent {
    SubtitleEvent(startTime: start, endTime: end, text: text,
        bitmap: nil, bitmapWidth: 0, bitmapHeight: 0, alignment: alignment, position: position)
}

private func assertReloadEventOrder(_ restoresBeforeReady: Bool,
    readiness: (Bool) -> Bool, restoration: (Bool, Bool) -> Bool) {
    if restoresBeforeReady {
        XCTAssertFalse(restoration(true, false))
        XCTAssertTrue(readiness(true))
    } else {
        XCTAssertFalse(readiness(false))
        XCTAssertTrue(restoration(true, true))
    }
}

@MainActor
private extension SubtitleOverlay {
    var caption: UILabel { subviews.compactMap { $0 as? UILabel }.last! }
    var outline: UILabel { subviews.compactMap { $0 as? UILabel }.first! }
    var groups: [SubtitleOverlay] { subviews.compactMap { $0 as? SubtitleOverlay } }
    var images: [UIImageView] {
        subviews.compactMap { $0 as? UIImageView }.filter { !$0.isHidden && $0.image != nil }
    }
    func show(_ events: [SubtitleEvent], at time: Double = 2) {
        setEvents(events)
        update(currentTime: time)
    }
    func style(fontSize: Double? = nil, offset: Double? = nil) {
        applyStyle(textColor: nil, backgroundColor: nil, strokeColor: nil,
                   fontSize: fontSize, fontWeight: nil, verticalOffset: offset)
    }
    func look(strokeColor: Int? = nil, fontWeight: Int? = nil, strokeScale: Double? = nil,
              shadowColor: Int? = nil, fontPath: String? = nil, boldFontPath: String? = nil) {
        applyStyle(textColor: nil, backgroundColor: nil, strokeColor: strokeColor,
                   fontSize: nil, fontWeight: fontWeight, verticalOffset: nil,
                   strokeScale: strokeScale, shadowColor: shadowColor, shadowOffset: 0.08,
                   shadowBlur: 0.05, fontPath: fontPath, boldFontPath: boldFontPath)
    }
}

@MainActor
private final class OverlayPair {
    let primary = SubtitleOverlay(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
    let secondary = SubtitleOverlay(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
    init(stacking: Bool = true) {
        primary.secondaryForStacking = secondary
        secondary.primaryForStacking = primary
        secondary.stackingEnabled = stacking
    }
    func tick(_ time: Double) {
        primary.update(currentTime: time)
        secondary.update(currentTime: time)
    }
    func layout() {
        primary.layoutIfNeeded()
        secondary.layoutIfNeeded()
    }
    func picture(_ rect: CGRect) {
        for overlay in [primary, secondary] {
            overlay.videoRectProvider = { rect }
            overlay.refreshVideoGeometry()
        }
        layout()
    }
}

final class RunnerTests: XCTestCase {
    @MainActor
    private func image() -> CGImage {
        UIGraphicsImageRenderer(size: CGSize(width: 100, height: 40)).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 100, height: 40))
        }.cgImage!
    }

    @MainActor
    func testAlignmentOnlyTextUsesTheSameTopAndBottomMarginInEveryColumn() {
        for alignment in 1...9 {
            let f = OverlayPair(stacking: false)
            f.primary.show([cue("Primary", alignment: alignment)])
            let original = f.primary.caption.frame
            for offset in [0.0, 0.36, 0.0] {
                f.primary.style(offset: offset)
                f.layout()
                let frame = f.primary.caption.frame
                let row = (alignment - 1) / 3
                let edge = row == 0 ? frame.maxY : row == 1 ? frame.midY : frame.minY
                let expected = row == 0 ? 400 * (1 - offset) : row == 1 ? 200 : 400 * offset
                XCTAssertEqual(edge, CGFloat(expected), accuracy: 0.1)
                XCTAssertEqual(frame.minX, original.minX, accuracy: 0.1)
            }
        }
    }

    @MainActor
    func testPositionedPrimaryStacksByScreenRegionAndResetsOnPrimaryOff() {
        for (alignment, position) in [(2, CGPoint(x: 0.5, y: 0.1)), (8, CGPoint(x: 0.5, y: 0.9)),
            (2, CGPoint(x: 0.5, y: 0.5)), (7, CGPoint(x: 0.1, y: 0.1)), (9, CGPoint(x: 0.9, y: 0.1))] {
            let f = OverlayPair()
            f.secondary.secondaryVerticalAdjustment = 0.04
            f.primary.show([cue("Primary", alignment: alignment, position: position)])
            f.secondary.show([cue("Secondary", end: 8)])
            let main = f.primary.caption.frame
            var stacked = f.secondary.caption.frame
            XCTAssertTrue(position.y < 1.0 / 3 ? stacked.minY > main.maxY : stacked.maxY < main.minY)
            if position.y == 0.5 {
                XCTAssertEqual((stacked.maxY + main.minY) / 2, 200, accuracy: 0.1)
            }
            func alignmentOfSecondary() -> NSTextAlignment? {
                (f.secondary.caption.attributedText?.attribute(.paragraphStyle, at: 0,
                    effectiveRange: nil) as? NSParagraphStyle)?.alignment
            }
            let expected: NSTextAlignment = alignment == 7 ? .left : alignment == 9 ? .right : .center
            XCTAssertEqual(alignmentOfSecondary(), expected)
            f.secondary.show([cue("One\nTwo\nThree", end: 8)])
            XCTAssertEqual(f.primary.caption.frame, main)
            let expanded = f.secondary.caption.frame
            XCTAssertEqual(position.y < 1.0 / 3 ? expanded.minY : expanded.maxY,
                           position.y < 1.0 / 3 ? stacked.minY : stacked.maxY, accuracy: 0.1)
            stacked = expanded
            f.tick(4)
            XCTAssertEqual(f.secondary.caption.frame, stacked)
            XCTAssertEqual(alignmentOfSecondary(), expected)
            f.primary.clear()
            XCTAssertEqual(f.secondary.caption.frame.maxY, 400, accuracy: 0.1)
            XCTAssertEqual(alignmentOfSecondary(), .center)
            XCTAssertEqual(f.secondary.activeText, "One\nTwo\nThree")
        }
    }

    @MainActor
    func testGapRemeasuresFontSpacingGeometryAndControlsWithoutRedrawingPrimary() {
        for change in ["font", "spacing", "geometry", "offset"] {
            let f = OverlayPair()
            let letterbox = CGRect(x: 0, y: 50, width: 800, height: 300)
            f.picture(letterbox)
            var event = cue("First line\nSecond line", alignment: change == "spacing" ? 5 : 2,
                            position: change == "geometry" ? CGPoint(x: 0.5, y: 0.85) : nil)
            event.styledRuns = [SubtitleStyledRun(text: event.text!, isBold: true, isItalic: true,
                                                isUnderlined: false, isStruckThrough: false)]
            f.primary.show([event])
            f.secondary.show([cue("Secondary", end: 8)])
            let original = f.secondary.caption.frame
            f.tick(4)
            switch change {
            case "font":
                f.primary.style(fontSize: 48)
                f.secondary.applySecondaryStyle(from: f.primary, fontSize: 24, textColor: nil)
                XCTAssertLessThan(f.secondary.caption.frame.maxY, original.maxY)
            case "spacing":
                f.secondary.secondaryVerticalAdjustment = 0.04
                f.layout()
                XCTAssertEqual(f.secondary.caption.frame.maxY, original.maxY - 8, accuracy: 0.1)
            case "geometry":
                f.picture(CGRect(x: 0, y: 0, width: 800, height: 400))
                XCTAssertGreaterThan(f.secondary.caption.frame.midY, original.midY)
            default:
                f.primary.style(offset: 0.12)
                f.secondary.applySecondaryStyle(from: f.primary, fontSize: nil, textColor: nil)
                f.layout()
                XCTAssertEqual(f.secondary.caption.frame.minY, original.minY - 36, accuracy: 0.1)
                for (position, lift) in [(70, 100.0), (93, 36.0), (70, 100.0)] {
                    f.primary.setSubtitlePosition(basePosition: position)
                    f.secondary.setSubtitlePosition(basePosition: position)
                    f.layout()
                    XCTAssertEqual(f.secondary.caption.frame.minY, original.minY - lift, accuracy: 0.1)
                }
            }
            let gap = f.secondary.caption.frame
            XCTAssertTrue(f.primary.caption.isHidden, change)
            XCTAssertEqual(f.primary.activeText, "", change)
            f.tick(2)
            XCTAssertEqual(f.secondary.caption.frame, gap, change)
            if change == "geometry" {
                XCTAssertEqual(f.primary.caption.text, event.text)
                f.tick(4)
                f.picture(letterbox)
                XCTAssertEqual(f.secondary.caption.frame, original)
            }
            if change == "offset" {
                f.primary.clear()
                for (position, bottom) in [(93, 364.0), (70, 300.0), (93, 364.0)] {
                    f.secondary.setSubtitlePosition(basePosition: position)
                    f.layout()
                    XCTAssertEqual(f.secondary.caption.frame.maxY, bottom, accuracy: 0.1)
                }
            }
        }
    }

    @MainActor
    func testSeekResetsPlacementWithoutDiscardingQueuedCues() {
        let f = OverlayPair()
        f.primary.setEvents([cue("Top left", alignment: 7), cue("Later", start: 10, end: 12)])
        f.secondary.setEvents([cue("Secondary", start: 0, end: 15)])
        for target in [6.0, 0.5] {
            f.tick(2)
            let previous = f.secondary.caption.frame
            f.primary.resetPlacement()
            f.tick(target)
            XCTAssertEqual(f.primary.activeText, "")
            XCTAssertEqual(f.secondary.activeText, "Secondary")
            XCTAssertGreaterThan(f.secondary.caption.frame.minY, 200)
            f.primary.resetPlacement()
            f.tick(2)
            XCTAssertEqual(f.primary.activeText, "Top left")
            XCTAssertEqual(f.secondary.caption.frame, previous)
        }
        f.tick(11)
        XCTAssertEqual(f.primary.activeText, "Later")
        XCTAssertEqual(f.secondary.activeText, "Secondary")
    }

    @MainActor
    func testBitmapRegionsStayVisibleAndReservePlacementThroughGapsAndResizes() {
        let f = OverlayPair()
        let bitmap = image()
        func event(_ y: CGFloat) -> SubtitleEvent {
            SubtitleEvent(startTime: 1, endTime: 3, text: nil, bitmap: bitmap,
                bitmapWidth: 100, bitmapHeight: 40,
                normalizedRect: CGRect(x: 0.25, y: y, width: 0.5, height: 0.1),
                canvasSize: CGSize(width: 800, height: 300))
        }
        f.picture(CGRect(x: 0, y: 50, width: 800, height: 300))
        f.secondary.show([cue("Secondary", end: 8)])
        f.primary.show([event(0.65), event(0.8)])
        XCTAssertEqual(f.primary.images.count, 2)
        XCTAssertLessThan(f.secondary.caption.frame.maxY, f.primary.images.map(\.frame.minY).min()!)
        f.primary.show([event(0.8)])
        XCTAssertEqual(f.primary.images.count, 1)
        let original = f.secondary.caption.frame
        XCTAssertLessThan(original.maxY, 290)
        XCTAssertEqual(original.midX, 400, accuracy: 0.1)
        f.tick(4)
        XCTAssertEqual(f.secondary.caption.frame, original)
        f.picture(CGRect(x: 100, y: 50, width: 600, height: 300))
        let resized = f.secondary.caption.frame
        XCTAssertEqual(resized.minY, original.minY - 22.5, accuracy: 0.1)
        f.tick(2)
        XCTAssertEqual(f.secondary.caption.frame, resized)
    }

    @MainActor
    func testAssPrimaryUsesStableTopFallbackAcrossRedraws() {
        let f = OverlayPair()
        f.primary.secondaryUsesTopFallback = true
        f.primary.style(offset: 0.04)
        f.secondary.secondaryVerticalAdjustment = 0.02
        f.secondary.show([cue("Secondary")])
        f.layout()

        let original = f.secondary.caption.frame
        XCTAssertEqual(original.minY, 24, accuracy: 0.1)
        XCTAssertEqual(original.midX, 400, accuracy: 0.1)

        let bitmap = image()
        f.primary.showAssImage(bitmap)
        f.layout()
        XCTAssertEqual(f.secondary.caption.frame, original)
        f.primary.showAssImage(nil)
        f.layout()
        XCTAssertEqual(f.secondary.caption.frame, original)
        f.primary.showAssImage(bitmap)
        f.layout()
        XCTAssertEqual(f.secondary.caption.frame, original)

        f.secondary.secondaryVerticalAdjustment = 0.06
        f.layout()
        XCTAssertEqual(f.secondary.caption.frame.minY, 40, accuracy: 0.1)

        // Fit/fill geometry can move the stable lane, but ASS redraws can't.
        f.picture(CGRect(x: 100, y: 50, width: 600, height: 300))
        let resized = f.secondary.caption.frame
        XCTAssertEqual(resized.minY, 80, accuracy: 0.1)
        XCTAssertEqual(resized.midX, 400, accuracy: 0.1)
        f.primary.showAssImage(bitmap)
        f.layout()
        XCTAssertEqual(f.secondary.caption.frame, resized)
    }

    @MainActor
    func testBothTracksPreserveEmphasisAndCanRestyleIdenticalCues() {
        let f = OverlayPair()
        f.secondary.applySecondaryStyle(from: f.primary, fontSize: 18, textColor: 0xFFFFFF00)
        var event = cue("Normal bold italic underlined")
        event.styledRuns = [
            SubtitleStyledRun(text: "Normal ", isBold: false, isItalic: false, isUnderlined: false, isStruckThrough: false),
            SubtitleStyledRun(text: "bold italic ", isBold: true, isItalic: true, isUnderlined: false, isStruckThrough: false),
            SubtitleStyledRun(text: "underlined", isBold: false, isItalic: false, isUnderlined: true, isStruckThrough: false)]
        for overlay in [f.primary, f.secondary] {
            overlay.show([event])
            let text = overlay.caption.attributedText!
            let font = text.attribute(.font, at: 7, effectiveRange: nil) as! UIFont
            XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains([.traitBold, .traitItalic]))
            XCTAssertEqual(text.attribute(.underlineStyle, at: 19, effectiveRange: nil) as? Int,
                           NSUnderlineStyle.single.rawValue)
            XCTAssertNil(text.attribute(.underlineStyle, at: 0, effectiveRange: nil))
        }
        XCTAssertEqual(f.secondary.caption.attributedText?.attribute(
            .foregroundColor, at: 0, effectiveRange: nil) as? UIColor, .yellow)
        event.styledRuns = nil
        f.primary.setEvents([event])
        let reset = f.primary.caption.attributedText!.attribute(.font, at: 7, effectiveRange: nil) as! UIFont
        XCTAssertFalse(reset.fontDescriptor.symbolicTraits.contains(.traitItalic))
    }

    private static func repoFont(_ name: String) -> String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../assets/fonts/\(name).ttf").standardized.path
    }
    private let robotoRegular = RunnerTests.repoFont("Roboto-Regular")
    private let robotoBold = RunnerTests.repoFont("Roboto-Bold")

    private func font(_ label: UILabel) -> UIFont {
        label.attributedText!.attribute(.font, at: 0, effectiveRange: nil) as! UIFont
    }

    private func shadow(_ label: UILabel) -> NSShadow? {
        label.attributedText!.attribute(.shadow, at: 0, effectiveRange: nil) as? NSShadow
    }

    private func strokeWidth(_ label: UILabel) -> CGFloat {
        label.attributedText!.attribute(.strokeWidth, at: 0, effectiveRange: nil) as! CGFloat
    }

    @MainActor
    func testDownloadedFontReplacesTheSystemFontUntilThePathIsCleared() {
        XCTAssertTrue(FileManager.default.fileExists(atPath: robotoRegular))
        let overlay = SubtitleOverlay(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        overlay.show([cue("Font")])
        let system = font(overlay.caption).familyName
        XCTAssertNotEqual(system, "Roboto")
        overlay.look(fontWeight: 400, fontPath: robotoRegular, boldFontPath: robotoBold)
        XCTAssertEqual(font(overlay.caption).familyName, "Roboto")
        XCTAssertEqual(font(overlay.outline).familyName, "Roboto")
        XCTAssertFalse(font(overlay.caption).fontName.contains("Bold"))
        overlay.look(fontWeight: 700)
        XCTAssertTrue(font(overlay.caption).fontName.contains("Bold"))
        overlay.look(fontPath: "", boldFontPath: "")
        XCTAssertEqual(font(overlay.caption).familyName, system)
    }

    @MainActor
    func testShadowRidesTheOutlineCopyWhenThereIsOneAndTheFillOtherwise() {
        let overlay = SubtitleOverlay(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        overlay.show([cue("Shadow")])
        XCTAssertNil(shadow(overlay.caption))
        XCTAssertNil(shadow(overlay.outline))
        overlay.look(shadowColor: 0xCC000000)
        let cast = shadow(overlay.outline)!
        XCTAssertNil(shadow(overlay.caption))
        let size = font(overlay.caption).pointSize
        XCTAssertEqual(cast.shadowOffset.width, 0.08 * size, accuracy: 0.01)
        XCTAssertEqual(cast.shadowOffset.height, 0.08 * size, accuracy: 0.01)
        XCTAssertEqual(cast.shadowBlurRadius, 0.05 * size, accuracy: 0.01)
        XCTAssertLessThan(strokeWidth(overlay.outline), 0)
        overlay.look(strokeColor: 0)
        XCTAssertNotNil(shadow(overlay.caption))
        XCTAssertNil(shadow(overlay.outline))
        overlay.look(strokeColor: 0xFF000000, shadowColor: 0)
        XCTAssertNil(shadow(overlay.caption))
        XCTAssertNil(shadow(overlay.outline))
    }

    @MainActor
    func testStrokeScaleWidensTheOutlineCopy() {
        let overlay = SubtitleOverlay(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        overlay.show([cue("Stroke")])
        let normal = strokeWidth(overlay.outline)
        XCTAssertGreaterThan(normal, 0)
        overlay.look(strokeScale: 2)
        XCTAssertEqual(strokeWidth(overlay.outline), normal * 2, accuracy: 0.001)
        overlay.look(strokeScale: 1)
        XCTAssertEqual(strokeWidth(overlay.outline), normal, accuracy: 0.001)
    }

    @MainActor
    func testSecondaryPicksUpThePrimaryShadowAndFont() {
        let f = OverlayPair()
        f.primary.look(shadowColor: 0xCC000000, fontPath: robotoRegular, boldFontPath: robotoBold)
        f.secondary.applySecondaryStyle(from: f.primary, fontSize: nil, textColor: nil)
        f.secondary.show([cue("Secondary")])
        XCTAssertEqual(font(f.secondary.caption).familyName, "Roboto")
        XCTAssertNotNil(shadow(f.secondary.outline))
    }

    @MainActor
    func testPrimaryGroupsKeepStyleAndAvoidCollisionsThroughControlsAndGaps() {
        for centered in [false, true] {
            let f = OverlayPair(stacking: false)
            if !centered { f.picture(CGRect(x: 0, y: 50, width: 800, height: 300)) }
            f.secondary.secondaryVerticalAdjustment = centered ? 0.06 : 0
            let top = cue("First speaker", alignment: centered ? 5 : 8,
                          position: CGPoint(x: 0.5, y: centered ? 0.5 : 0.1))
            var bottom = cue("Italic", start: 1.1, alignment: centered ? 8 : 2,
                             position: CGPoint(x: 0.5, y: centered ? 0.56 : 0.85))
            bottom.styledRuns = [SubtitleStyledRun(text: "Italic", isBold: false, isItalic: true,
                                                 isUnderlined: false, isStruckThrough: false)]
            f.primary.show([top, bottom])
            var extra = f.primary.groups.first!
            let topFrame = f.primary.caption.frame
            let bottomFrame = extra.caption.frame
            let font = extra.caption.attributedText!.attribute(.font, at: 0, effectiveRange: nil) as! UIFont
            XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.traitItalic))
            XCTAssertLessThan(topFrame.maxY, bottomFrame.minY)
            if !centered {
                f.primary.style(offset: 0.04) // Four percent of the picture height is 12pt.
                // Applying style rebuilds the positioned text groups.
                extra = f.primary.groups.first!
                let restyledFont = extra.caption.attributedText!.attribute(.font, at: 0, effectiveRange: nil) as! UIFont
                XCTAssertTrue(restyledFont.fontDescriptor.symbolicTraits.contains(.traitItalic))
                for (position, lift) in [(70, 100.0), (98, 12.0)] {
                    f.primary.setSubtitlePosition(basePosition: position)
                    f.layout()
                    XCTAssertEqual(f.primary.caption.frame.minY, topFrame.minY + 12, accuracy: 0.1)
                    XCTAssertEqual(extra.caption.frame.maxY, bottomFrame.maxY - lift, accuracy: 0.1)
                }
            }
            let main = f.primary.caption.frame
            let lower = extra.caption.frame
            f.secondary.stackingEnabled = true
            f.secondary.show([cue("Secondary", end: 8)])
            f.layout()
            let active = f.secondary.caption.frame
            XCTAssertFalse(active.intersects(main))
            XCTAssertFalse(active.intersects(lower))
            XCTAssertNil(f.secondary.caption.layer.mask)
            if centered {
                f.tick(4)
                XCTAssertEqual(f.primary.activeText, "")
                XCTAssertEqual(f.secondary.caption.frame, active)
                f.secondary.secondaryVerticalAdjustment = 0.04
                f.layout()
                let gap = f.secondary.caption.frame
                XCTAssertNotEqual(gap, active)
                f.tick(2)
                XCTAssertEqual(f.primary.caption.frame, main)
                XCTAssertEqual(f.primary.groups.first!.caption.frame, lower)
                XCTAssertEqual(f.secondary.caption.frame, gap)
                XCTAssertLessThan(gap.maxY, main.minY)
            }
            f.primary.clear()
            XCTAssertTrue(f.primary.groups.isEmpty)
            bottom.alignment = 2
            bottom.position = nil
            f.primary.show([cue("First speaker"), bottom])
            XCTAssertTrue(f.primary.groups.isEmpty)
            XCTAssertEqual(f.primary.caption.text, "First speaker\nItalic")
        }
    }

    @MainActor
    func testSecondarySpacingIncreasesFromDefaultThroughSixPercent() {
        var previousGap: CGFloat?
        for spacing in [0.0, 0.02, 0.04, 0.06] {
            let f = OverlayPair()
            f.primary.show([cue("Primary")])
            f.secondary.secondaryVerticalAdjustment = spacing
            f.secondary.show([cue("Secondary", end: 8)])
            f.layout()
            XCTAssertFalse(f.secondary.caption.frame.intersects(f.primary.caption.frame))
            let gap = f.primary.caption.frame.minY - f.secondary.caption.frame.maxY
            if let previousGap { XCTAssertGreaterThan(gap, previousGap) }
            previousGap = gap
        }
    }

    @MainActor
    func testControlsClearanceNeverLowersAThirtySixPercentUserOffset() {
        let f = OverlayPair(stacking: false)
        f.primary.show([cue("Primary")])

        f.primary.style(offset: 0.36)
        f.layout()
        let high = f.primary.caption.frame
        f.primary.setSubtitlePosition(basePosition: 70)
        f.layout()
        XCTAssertEqual(f.primary.caption.frame, high)

        f.primary.style(offset: 0.20)
        f.layout()
        let lower = f.primary.caption.frame
        f.primary.setSubtitlePosition(basePosition: 70)
        f.layout()
        XCTAssertLessThan(f.primary.caption.frame.maxY, lower.maxY)
    }

    @MainActor
    func testStackedSecondaryPrefersTheIntendedSideBeforeUsingTheNearestGap() {
        for below in [false, true] {
            let anchor = CGRect(x: 50, y: below ? 200 : 700, width: 900, height: 100)
            let obstacle = CGRect(x: 50, y: below ? 360 : 400, width: 900, height: 240)
            let result = SubtitleOverlay.stackedSecondaryTop(
                occupied: [anchor, obstacle], anchor: anchor, x: 100, width: 800,
                height: 100, gap: 15, preferBelow: below, minimumY: 0, maximumY: 1000)
            XCTAssertEqual(result.top, below ? 615 : 285, accuracy: 0.001)
            XCTAssertNil(result.clip)
        }
        let nearTop = CGRect(x: 50, y: 50, width: 900, height: 100)
        let fallback = SubtitleOverlay.stackedSecondaryTop(
            occupied: [nearTop], anchor: nearTop, x: 100, width: 800,
            height: 100, gap: 15, preferBelow: false, minimumY: 0, maximumY: 1000)
        XCTAssertEqual(fallback.top, 165, accuracy: 0.001)
        XCTAssertNil(fallback.clip)
    }

    @MainActor
    func testOversizedSecondaryIsMaskedAndRecoversOnPrimaryOff() {
        let f = OverlayPair()
        f.primary.show([cue("Primary")])
        f.secondary.show([cue(Array(repeating: "Long subtitle line", count: 40).joined(separator: "\n"))])
        let mask = f.secondary.caption.layer.mask as? CAShapeLayer
        XCTAssertNotNil(mask)
        XCTAssertLessThan(mask!.path!.boundingBox.height, f.secondary.caption.frame.height)
        f.primary.clear()
        XCTAssertNil(f.secondary.caption.layer.mask)
    }

    @MainActor
    func testSecondaryReloadRestoresLatestOffInsteadOfOldTrack() {
        var state = SubtitleReloadState<AetherPlayerWrapper.SecondarySubtitleSelection>()
        let old = AetherPlayerWrapper.SecondarySubtitleSelection(embeddedTrackId: nil,
            url: URL(string: "https://example.com/old.srt")!)
        let off = AetherPlayerWrapper.SecondarySubtitleSelection(embeddedTrackId: nil, url: nil)
        state.startSource(old)
        state.beginReload(previouslyActive: true)
        state.remember(off)
        // Readiness alone is too early: Aether restores its stale old track
        // afterward. Wait for that activity publication, then overwrite it.
        XCTAssertFalse(state.shouldReapplyAtReadiness(active: false))
        XCTAssertFalse(state.shouldReapplyAfterRestoration(active: false, ready: true))
        XCTAssertTrue(state.shouldReapplyAfterRestoration(active: true, ready: true))
        XCTAssertEqual(state.takeLatest(), off)
        XCTAssertFalse(state.needsReapply)
        XCTAssertNil(state.takeLatest())
    }

    @MainActor
    func testSecondaryReloadRestoresNewerBAndPreviouslyOffSelections() {
        var state = SubtitleReloadState<AetherPlayerWrapper.SecondarySubtitleSelection>()
        let a = AetherPlayerWrapper.SecondarySubtitleSelection(embeddedTrackId: 1, url: nil)
        let b = AetherPlayerWrapper.SecondarySubtitleSelection(embeddedTrackId: 2, url: nil)
        state.startSource(a)
        state.beginReload(previouslyActive: true)
        state.remember(b)
        XCTAssertFalse(state.shouldReapplyAtReadiness(active: false))
        XCTAssertEqual(state.takeLatest(force: true), b,
            "A foreground reload completion must use the latest B choice")

        // With the old source Off there is no late active-track publication.
        state.startSource(.init(embeddedTrackId: nil, url: nil))
        state.beginReload(previouslyActive: false)
        state.remember(b)
        XCTAssertTrue(state.shouldReapplyAtReadiness(active: false))
        XCTAssertEqual(state.takeLatest(), b)

        // A new source must invalidate any old reconstruction snapshot.
        state.startSource(a)
        XCTAssertFalse(state.needsReapply)
        XCTAssertNil(state.takeLatest())
        XCTAssertEqual(state.latestChoice, a)
    }

    @MainActor
    func testPrimaryOffWinsAetherReloadForEitherEventOrder() {
        for restoresBeforeReady in [false, true] {
            var state = SubtitleReloadState<PrimarySubtitleChoice>()
            state.remember(.text(1, nil))
            state.beginReload(previouslyActive: true)
            state.remember(.off)
            assertReloadEventOrder(restoresBeforeReady,
                readiness: { state.shouldReapplyAtReadiness(active: $0) },
                restoration: { state.shouldReapplyAfterRestoration(active: $0, ready: $1) })
            XCTAssertEqual(state.takeLatest(), .off)
            XCTAssertNil(state.takeLatest())
        }
    }

    @MainActor
    func testPrimaryReloadReplaysNewerTextCaptionAndPreviouslyOff() {
        var state = SubtitleReloadState<PrimarySubtitleChoice>()
        state.remember(.text(1, nil))
        state.beginReload(previouslyActive: true)
        state.remember(.text(2, "https://example.com/second.srt"))
        XCTAssertEqual(state.takeLatest(force: true),
            .text(2, "https://example.com/second.srt"))

        state.reset()
        state.remember(.off)
        state.beginReload(previouslyActive: false)
        state.remember(.caption(1))
        XCTAssertTrue(state.shouldReapplyAtReadiness(active: false))
        XCTAssertEqual(state.takeLatest(), .caption(1))
        state.reset()
        XCTAssertNil(state.latestChoice)
        XCTAssertFalse(state.needsReapply)
    }

    @MainActor
    func testSecondaryReloadReplaysForEitherRestorationEventOrder() {
        let a = AetherPlayerWrapper.SecondarySubtitleSelection(embeddedTrackId: 1, url: nil)
        let b = AetherPlayerWrapper.SecondarySubtitleSelection(embeddedTrackId: 2, url: nil)
        for restoresBeforeReady in [false, true] {
            var state = SubtitleReloadState<AetherPlayerWrapper.SecondarySubtitleSelection>()
            state.startSource(a)
            state.beginReload(previouslyActive: true)
            state.remember(b)
            assertReloadEventOrder(restoresBeforeReady,
                readiness: { state.shouldReapplyAtReadiness(active: $0) },
                restoration: { state.shouldReapplyAfterRestoration(active: $0, ready: $1) })
            XCTAssertEqual(state.takeLatest(), b)
            XCTAssertFalse(state.shouldReapplyAtReadiness(active: true))
            XCTAssertFalse(state.shouldReapplyAfterRestoration(active: true, ready: true))
        }
    }

    @MainActor
    func testPositionedGroupsFollowDelayChangesWhilePaused() {
        let f = OverlayPair()
        for time in [42.0, 0.0] {
            f.primary.update(currentTime: 42)
            f.primary.clear()
            // Use the publisher's presentation method without supplying a later clock tick.
            AetherPlayerWrapper.presentSubtitleEvents(
                [cue("New language", start: max(0, time - 1), end: time + 3)], in: f.primary, at: time)
            XCTAssertEqual(f.primary.activeText, "New language")
        }
        f.primary.setEvents([(8.0, 10.0, "Early"), (10.0, 14.0, "Late")].flatMap { start, end, name in
            [cue("\(name) top", start: start, end: end, alignment: 8, position: CGPoint(x: 0.5, y: 0.1)),
             cue("\(name) bottom", start: start, end: end, position: CGPoint(x: 0.5, y: 0.85))]
        })
        for (delay, name) in [(0.0, "Late"), (4.0, "Early"), (3.0, "Early")] {
            f.primary.delaySeconds = delay
            f.primary.update(currentTime: 12)
            let nested = f.primary.groups.first!
            XCTAssertEqual(Set([f.primary.caption.text, nested.caption.text]), Set(["\(name) top", "\(name) bottom"]))
            XCTAssertEqual(nested.delaySeconds, delay, accuracy: 0.001)
        }
    }
}

@MainActor
final class DisplayCadenceTests: XCTestCase {
    private func fits(_ fps: Double, _ hz: Double) -> Bool {
        AetherPlayerWrapper.cadenceFits(contentFps: fps, panelHz: hz)
    }

    private func slows(_ fps: Double, _ hz: Double) -> Bool {
        AetherPlayerWrapper.cadenceSlowdownApplies(contentFps: fps, panelHz: hz)
    }

    func testRatesThatPlayEvenlyAreLeftAlone() {
        XCTAssertTrue(fits(24000.0 / 1001, 60000.0 / 1001))
        XCTAssertTrue(fits(30000.0 / 1001, 60000.0 / 1001))
        XCTAssertTrue(fits(24, 24))
        XCTAssertTrue(fits(24, 60))
        XCTAssertTrue(fits(25, 50))
        XCTAssertFalse(slows(24000.0 / 1001, 60000.0 / 1001))
    }

    // The reporter's Apple TV read 59.941 Hz for a 24.000 fps title.
    func testRatesJustAboveAFitAreSlowedToIt() {
        XCTAssertFalse(fits(24, 59.941))
        XCTAssertTrue(slows(24, 59.941))
        XCTAssertTrue(slows(30, 60000.0 / 1001))
        XCTAssertTrue(slows(60, 60000.0 / 1001))
    }

    func testRatesNoSlowdownCanFixOnlyGetTheTip() {
        XCTAssertFalse(fits(25, 60000.0 / 1001))
        XCTAssertFalse(slows(25, 60000.0 / 1001))
        XCTAssertFalse(fits(50, 60))
        XCTAssertFalse(slows(50, 60))
    }
}

/// Which failed reloads on the way back to the foreground are a lost
/// connection, that the manager reconnects, and which are the stream's fault.
final class ForegroundReloadFailureTests: XCTestCase {
    private struct Unknown: Error {}

    private func kind(_ engineKind: String?, domain: String? = nil, error: Error = Unknown()) -> String? {
        AetherPlayerWrapper.lostConnectionKind(error, engineKind: engineKind, underlyingDomain: domain)
    }

    func testAnUnreachableServerIsALostConnection() {
        XCTAssertEqual(kind(nil, error: URLError(.cannotConnectToHost)), "network")
        XCTAssertEqual(kind("sourceOpenFailed", domain: NSURLErrorDomain), "network")
        XCTAssertEqual(kind("sourceOpenFailed"), "network")
        XCTAssertEqual(kind("sourceRateLimited"), "network")
    }

    func testARefusalIsALapsedCredential() {
        XCTAssertEqual(kind("sourceRefused"), "source_refused")
    }

    func testAFaultInTheStreamIsNot() {
        XCTAssertNil(kind("dolbyVisionRequiresHardware"))
        XCTAssertNil(kind(nil))
    }
}

/// The player coming back from a suspension that closed the server it streams
/// from, which is what happens to Lambent's tunnel listener inside the app.
@MainActor
final class ForegroundReloadTests: XCTestCase {
    private var window: UIWindow!
    private var wrapper: AetherPlayerWrapper!
    private var server: RangeServer!
    private var errors: [[String: Any]] = []
    private var previousPrepare: (@MainActor () async -> Void)?

    override func setUp() async throws {
        previousPrepare = AetherPlayerWrapper.prepareForegroundReload
        AetherPlayerWrapper.prepareForegroundReload = nil
        errors = []
        server = try await RangeServer(serving: Self.makeVideo())
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        window = UIWindow(frame: view.frame)
        window.rootViewController = UIViewController()
        window.rootViewController!.view.addSubview(view)
        window.isHidden = false
        wrapper = AetherPlayerWrapper()
        wrapper.onPlayerError = { [weak self] in self?.errors.append($0) }
        wrapper.attachVideoView(view)
        try XCTUnwrap(AetherPlayerWrapper.sharedEngine()).backgroundTeardownGraceSeconds = 0
        await wrapper.play(url: server.url)
        try await waitUntil("playing") { self.wrapper.isPlaying && self.wrapper.currentTime > 0.3 }
    }

    override func tearDown() async throws {
        wrapper.shutdown()
        window.isHidden = true
        server.stop()
        AetherPlayerWrapper.prepareForegroundReload = previousPrepare
    }

    func testTheReloadWaitsForTheTunnel() async throws {
        let position = try await goAway()
        server.stop()
        var asked = 0
        AetherPlayerWrapper.prepareForegroundReload = { [unowned self] in
            asked += 1
            try? await Task.sleep(nanoseconds: 700_000_000)
            try? await self.server.start()
        }
        comeBack()
        // Flutter resumes what was playing while nothing is loaded yet, and
        // the app can become active a second time.
        try await waitUntil("asked") { asked == 1 }
        wrapper.resume()
        comeBack()

        try await waitUntil("reloaded") { self.backend != .none && self.wrapper.state == .paused }
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(errors.isEmpty, "\(errors)")
        // The reload pauses once it is done, over any play sent during it.
        try await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertEqual(wrapper.state, .paused)
        XCTAssertEqual(wrapper.currentTime, position, accuracy: 1)
        wrapper.resume()
        try await waitUntil("playing on") { self.wrapper.currentTime > position + 0.3 }
    }

    func testAServerThatStaysAwayIsOneLostConnection() async throws {
        _ = try await goAway()
        server.stop()
        comeBack()
        try await waitUntil("failed", seconds: 90) { !self.errors.isEmpty }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(errors.map { $0["kind"] as? String }, ["network"])
        XCTAssertEqual(errors.first?["recoverable"] as? Bool, false)
    }

    func testAStopDuringTheWaitLeavesNothingToReload() async throws {
        _ = try await goAway()
        var asked = false
        AetherPlayerWrapper.prepareForegroundReload = {
            asked = true
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        comeBack()
        try await waitUntil("asked") { asked }
        wrapper.stop()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(backend, PlaybackBackend.none)
        XCTAssertTrue(errors.isEmpty, "\(errors)")
    }

    private var backend: PlaybackBackend? { AetherPlayerWrapper.sharedEngine()?.playbackBackend }

    private func goAway() async throws -> TimeInterval {
        wrapper.pause()
        try await waitUntil("paused") { self.wrapper.state == .paused }
        let position = wrapper.currentTime
        NotificationCenter.default.post(
            name: UIApplication.didEnterBackgroundNotification, object: UIApplication.shared)
        try await waitUntil("torn down") { self.backend == PlaybackBackend.none }
        return position
    }

    private func comeBack() {
        NotificationCenter.default.post(
            name: UIApplication.didBecomeActiveNotification, object: UIApplication.shared)
    }

    private func waitUntil(
        _ what: String, seconds: TimeInterval = 20, _ condition: () -> Bool
    ) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < end else {
                XCTFail("Not \(what) in time: state=\(wrapper.state) backend=\(String(describing: backend)) errors=\(errors)")
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Ten seconds of grey H.264.
    private static func makeVideo() async throws -> Data {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180,
            AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: 24],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA, nil, &made)
        let buffer = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer)!, 128, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        for frame in 0..<240 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 24))
        }
        input.markAsFinished()
        await writer.finishWriting()
        return try Data(contentsOf: file)
    }
}

/// One file over HTTP with byte ranges, on a port it keeps across a stop.
private final class RangeServer: @unchecked Sendable {
    private let data: Data
    private let queue = DispatchQueue(label: "RangeServer")
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var port: NWEndpoint.Port = .any

    var url: URL { URL(string: "http://127.0.0.1:\(port.rawValue)/video.mp4")! }

    init(serving data: Data) async throws {
        self.data = data
        try await start()
    }

    func start() async throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: port)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connections.append(connection)
            connection.start(queue: self.queue)
            self.read(connection, Data())
        }
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    ready.resume()
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    ready.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        port = listener.port!
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            connections.forEach { $0.forceCancel() }
            connections = []
        }
    }

    private func read(_ connection: NWConnection, _ before: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, done, error in
            guard let self, let chunk, error == nil else { return connection.cancel() }
            let request = before + chunk
            guard let end = request.range(of: Data("\r\n\r\n".utf8)) else {
                return done ? connection.cancel() : self.read(connection, request)
            }
            let head = String(decoding: request[..<end.lowerBound], as: UTF8.self)
            connection.send(content: self.answer(head), completion: .contentProcessed { _ in
                self.read(connection, Data(request[end.upperBound...]))
            })
        }
    }

    private func answer(_ head: String) -> Data {
        var body = data.startIndex..<data.endIndex
        var status = "200 OK"
        var range = ""
        if let line = head.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("range: bytes=") }) {
            let ends = line.dropFirst("range: bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
            let from = Int(ends[0]) ?? 0
            let to = min(ends.count > 1 ? Int(ends[1]) ?? data.count - 1 : data.count - 1, data.count - 1)
            guard from <= to else {
                return Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(data.count)\r\nContent-Length: 0\r\n\r\n".utf8)
            }
            body = from..<(to + 1)
            status = "206 Partial Content"
            range = "Content-Range: bytes \(from)-\(to)/\(data.count)\r\n"
        }
        let header = "HTTP/1.1 \(status)\r\nContent-Type: video/mp4\r\nAccept-Ranges: bytes\r\n\(range)Content-Length: \(body.count)\r\n\r\n"
        return Data(header.utf8) + (head.hasPrefix("HEAD") ? Data() : data[body])
    }
}
