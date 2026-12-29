import CryptoKit
import UIKit

/// One title of the Top Shelf, drawn as a picture: its artwork with the logo, episode, facts and summary in the top left corner,
/// where the Apple TV app has its logos.
///
/// tvOS draws none of a carousel title's text (seen on 27.3, in both of the carousel's styles): on the home screen it shows the
/// picture alone, and in full screen the picture with Play and More Info. So whatever the shelf says has to be in the picture.
struct TopShelfCard: Sendable {
    let title: String
    let episode: String?
    let facts: [String]
    let badges: [String]
    let summary: String?
    let backdrop: URL
    let logo: URL?
    /// Pixels across: 3840 where the screen is 4K, else 1920.
    let width: Int

    init?(item: [String: Any], wide: Bool) {
        let address = (wide ? item["imageURL2x"] : nil) ?? item["imageURL"] ?? item["imageURL2x"]
        guard let title = item["headline"] as? String, let text = address as? String, let backdrop = URL(string: text) else {
            return nil
        }
        self.title = title
        self.backdrop = backdrop
        episode = item["episode"] as? String
        facts = item["facts"] as? [String] ?? []
        badges = item["badges"] as? [String] ?? []
        summary = item["summary"] as? String
        logo = (item["logoURL"] as? String).flatMap(URL.init(string:))
        width = wide ? 3840 : 1920
    }

    /// Named after everything on the card, so a changed title gets a new file and tvOS never shows an old picture for it.
    /// Raise the number when the drawing changes.
    var fileName: String {
        let parts = ["2", "\(width)", title, episode ?? "", facts.joined(separator: "\u{1}"), badges.joined(separator: "\u{1}"),
                     summary ?? "", backdrop.absoluteString, logo?.absoluteString ?? ""]
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\u{0}").utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined() + ".jpg"
    }

    /// The card as a JPEG, or nil when its artwork can't be had just now. A logo the server hasn't got is written as text.
    func jpeg() async throws -> Data? {
        guard let art = try await Self.image(at: backdrop) else { return nil }
        var mark: UIImage?
        if let logo { mark = try await Self.image(at: logo) }
        try Task.checkCancellation()
        return autoreleasepool { draw(art: art, logo: mark).jpegData(compressionQuality: 0.9) }
    }

    /// Throws when the server can't be reached; nil when it answers without a picture.
    private static func image(at url: URL) async throws -> UIImage? {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return UIImage(data: data)
    }

    // MARK: Drawing

    private static let canvas = CGSize(width: 1920, height: 1080)
    /// The corner tvOS leaves free: under it come the full-screen view's Back arrow (from 500) and the row of apps (from 780),
    /// and the clock is at the right.
    private static let corner = CGPoint(x: 90, y: 80)
    private static let textWidth: CGFloat = 760
    private static let factsWidth: CGFloat = 960

    func draw(art: UIImage, logo: UIImage?) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = CGFloat(width) / Self.canvas.width
        format.opaque = true
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: Self.canvas, format: format).image { context in
            let fill = max(Self.canvas.width / max(art.size.width, 1), Self.canvas.height / max(art.size.height, 1))
            let size = CGSize(width: art.size.width * fill, height: art.size.height * fill)
            let frame = CGRect(x: (Self.canvas.width - size.width) / 2, y: (Self.canvas.height - size.height) / 2,
                               width: size.width, height: size.height)
            art.draw(in: frame)

            let blocks = blocks(logo: logo.flatMap(Mark.init))
            let height = blocks.reduce(0) { $0 + $1.gap + $1.height }
            shade(context.cgContext, art: art, frame: frame, height: height)
            context.cgContext.setShadow(offset: CGSize(width: 0, height: 1), blur: 14, color: UIColor(white: 0, alpha: 0.4).cgColor)
            var y = Self.corner.y
            for block in blocks {
                y += block.gap
                block.draw(CGPoint(x: Self.corner.x, y: y))
                y += block.height
            }
        }
    }

    /// The corner under the text, darkened in the artwork's own colour and only as much as that corner needs: a night sky hardly
    /// at all, snow a lot. The rest of the picture stays as it is.
    private func shade(_ context: CGContext, art: UIImage, frame: CGRect, height: CGFloat) {
        let under = CGRect(x: 0, y: 0, width: Self.corner.x + Self.textWidth, height: Self.corner.y + height)
        guard let pixels = Pixels(size: CGSize(width: 48, height: 27), draw: { size in
            let scale = CGSize(width: size.width / under.width, height: size.height / under.height)
            art.draw(in: CGRect(x: frame.minX * scale.width, y: frame.minY * scale.height, width: frame.width * scale.width,
                                height: frame.height * scale.height))
        }) else { return }
        let bright = pixels.light.sorted()[pixels.light.count * 4 / 5]
        let strength = 0.3 + 0.52 * min(max((bright - 0.12) / 0.5, 0), 1)
        let mean = pixels.mean
        let gray = (mean.red + mean.green + mean.blue) / 3
        let strong = [mean.red, mean.green, mean.blue].map { max(gray + ($0 - gray) * 2.2, 0) }
        let dim = 0.13 / max(strong.max() ?? 0, 0.13)

        context.saveGState()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        let color = { (alpha: CGFloat) in
            UIColor(red: strong[0] * dim, green: strong[1] * dim, blue: strong[2] * dim, alpha: alpha).cgColor
        }
        fade(context, from: 560, to: 1640, across: true) { color(strength * $0) }
        context.setBlendMode(.destinationIn)
        fade(context, from: under.maxY - 80, to: under.maxY + 420, across: false) { UIColor(white: 0, alpha: $0).cgColor }
        context.endTransparencyLayer()
        context.restoreGState()
    }

    /// Fills the picture, full up to `from` and gone at `to`, easing at both ends so that no edge shows.
    private func fade(_ context: CGContext, from: CGFloat, to: CGFloat, across: Bool, color: (CGFloat) -> CGColor) {
        let steps = (0...16).map { CGFloat($0) / 16 }
        let colors = steps.map { color(1 - $0 * $0 * (3 - 2 * $0)) } as CFArray
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: steps) else { return }
        context.drawLinearGradient(gradient, start: across ? CGPoint(x: from, y: 0) : CGPoint(x: 0, y: from),
                                   end: across ? CGPoint(x: to, y: 0) : CGPoint(x: 0, y: to),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    private struct Block {
        let gap: CGFloat
        let height: CGFloat
        let draw: (CGPoint) -> Void
    }

    private func blocks(logo: Mark?) -> [Block] {
        var blocks: [Block] = []
        if let logo {
            blocks.append(Block(gap: 0, height: logo.size.height, draw: logo.draw(at:)))
        } else {
            blocks.append(text(title, .systemFont(ofSize: 60, weight: .bold), alpha: 1, lines: 2, gap: 0))
        }
        if let episode { blocks.append(text(episode, .systemFont(ofSize: 32, weight: .semibold), alpha: 1, lines: 1, gap: 26)) }
        if !facts.isEmpty || !badges.isEmpty { blocks.append(factsRow(gap: episode == nil ? 24 : 10)) }
        if let summary { blocks.append(text(summary, .systemFont(ofSize: 27, weight: .regular), alpha: 0.82, lines: 3, gap: 16)) }
        return blocks
    }

    private func text(_ string: String, _ font: UIFont, alpha: CGFloat, lines: Int, gap: CGFloat) -> Block {
        let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let most = ceil(font.lineHeight * CGFloat(lines)) + 1
        let styled = { (string: String) in
            NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: UIColor(white: 1, alpha: alpha)])
        }
        let height = { (string: NSAttributedString) in
            ceil(string.boundingRect(with: CGSize(width: Self.textWidth, height: .greatestFiniteMagnitude), options: options,
                                     context: nil).height)
        }
        // Cut after a whole word; tvOS's own truncation stops in the middle of one.
        var drawn = styled(string)
        if height(drawn) > most {
            let words = string.split(separator: " ")
            var fits = 0, over = words.count
            while over - fits > 1 {
                let middle = (fits + over) / 2
                if height(styled(Self.cut(words, to: middle))) <= most { fits = middle } else { over = middle }
            }
            drawn = styled(Self.cut(words, to: max(fits, 1)))
        }
        let tall = min(height(drawn), most)
        return Block(gap: gap, height: tall) {
            drawn.draw(with: CGRect(origin: $0, size: CGSize(width: Self.textWidth, height: tall)), options: options, context: nil)
        }
    }

    private static func cut(_ words: [Substring], to count: Int) -> String {
        words.prefix(count).joined(separator: " ").trimmingCharacters(in: .whitespaces.union(.punctuationCharacters)) + "\u{2026}"
    }

    /// Year, length, score and genres, then the badges in outlines on the same line. What doesn't fit goes, genres first.
    private func factsRow(gap: CGFloat) -> Block {
        let labels = badges.map {
            NSAttributedString(string: $0, attributes: [
                .font: UIFont.systemFont(ofSize: 20, weight: .semibold), .foregroundColor: UIColor(white: 1, alpha: 0.9),
            ])
        }
        let boxes = labels.map { ceil($0.size().width) + 20 }
        let boxesWidth = boxes.reduce(0) { $0 + $1 + 10 }
        let line = { (facts: ArraySlice<String>) in
            NSAttributedString(string: facts.joined(separator: "  \u{00B7}  "), attributes: [
                .font: UIFont.systemFont(ofSize: 27, weight: .medium), .foregroundColor: UIColor(white: 1, alpha: 0.9),
            ])
        }
        var shown = facts[...]
        while shown.count > 1, line(shown).size().width + 18 + boxesWidth > Self.factsWidth { shown.removeLast() }
        let words = line(shown), size = words.size()
        let height: CGFloat = 34
        return Block(gap: gap, height: height) { origin in
            words.draw(at: CGPoint(x: origin.x, y: origin.y + (height - size.height) / 2))
            var x = origin.x + (shown.isEmpty ? 0 : ceil(size.width) + 18)
            for (label, width) in zip(labels, boxes) {
                let box = CGRect(x: x, y: origin.y + 1, width: width, height: height - 2)
                let outline = UIBezierPath(roundedRect: box.insetBy(dx: 1, dy: 1), cornerRadius: 7)
                outline.lineWidth = 2
                UIColor(white: 1, alpha: 0.5).setStroke()
                outline.stroke()
                label.draw(at: CGPoint(x: box.minX + 10, y: box.midY - label.size().height / 2))
                x = box.maxX + 10
            }
        }
    }
}

/// A title's logo without the empty margin around it, sized so that a wide one and a square one weigh the same.
private struct Mark {
    let size: CGSize
    private let image: UIImage
    /// What part of the image, from 0 to 1, has anything on it.
    private let part: CGRect

    init?(_ image: UIImage) {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let sample = CGSize(width: 240, height: max(1, (240 * image.size.height / image.size.width).rounded()))
        guard sample.height <= 960, let pixels = Pixels(size: sample, draw: { image.draw(in: CGRect(origin: .zero, size: $0)) }),
              let part = pixels.covered else { return nil }
        let shape = (part.width * image.size.width) / (part.height * image.size.height)
        let width = min((60_000 * shape).squareRoot(), 560, 160 * shape)
        self.part = part
        size = CGSize(width: width, height: width / shape)
        // A black logo is made for a white page; on the shelf it goes white.
        self.image = pixels.coveredLight < 0.16 ? image.withTintColor(.white, renderingMode: .alwaysOriginal) : image
    }

    func draw(at origin: CGPoint) {
        let full = CGSize(width: size.width / part.width, height: size.height / part.height)
        image.draw(in: CGRect(x: origin.x - part.minX * full.width, y: origin.y - part.minY * full.height, width: full.width,
                              height: full.height))
    }
}

/// A small copy of a picture, to measure.
private struct Pixels {
    private let width: Int
    private let height: Int
    /// Red, green, blue and alpha, with the colours already multiplied by alpha.
    private var bytes: [UInt8]

    init?(size: CGSize, draw: (CGSize) -> Void) {
        width = Int(size.width)
        height = Int(size.height)
        bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { [width, height] buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.interpolationQuality = .medium
            UIGraphicsPushContext(context)
            draw(size)
            UIGraphicsPopContext()
            return true
        }
        guard drawn, !bytes.isEmpty else { return nil }
    }

    private func light(at pixel: Int) -> CGFloat {
        (0.2126 * CGFloat(bytes[pixel * 4]) + 0.7152 * CGFloat(bytes[pixel * 4 + 1]) + 0.0722 * CGFloat(bytes[pixel * 4 + 2])) / 255
    }

    /// How bright each pixel is, from 0 to 1.
    var light: [CGFloat] { (0..<width * height).map(light(at:)) }

    var mean: (red: CGFloat, green: CGFloat, blue: CGFloat) {
        let sum = { (channel: Int) in stride(from: channel, to: bytes.count, by: 4).reduce(CGFloat(0)) { $0 + CGFloat(bytes[$1]) } }
        let all = CGFloat(width * height) * 255
        return (sum(0) / all, sum(1) / all, sum(2) / all)
    }

    /// The part that isn't see-through, from 0 to 1 both ways.
    var covered: CGRect? {
        var left = width, right = -1, top = height, bottom = -1
        for y in 0..<height {
            for x in 0..<width where bytes[(y * width + x) * 4 + 3] > 24 {
                left = min(left, x)
                right = max(right, x)
                top = min(top, y)
                bottom = max(bottom, y)
            }
        }
        guard right >= left, bottom >= top else { return nil }
        return CGRect(x: CGFloat(left) / CGFloat(width), y: CGFloat(top) / CGFloat(height),
                      width: CGFloat(right - left + 1) / CGFloat(width), height: CGFloat(bottom - top + 1) / CGFloat(height))
    }

    /// How bright the part that isn't see-through is.
    var coveredLight: CGFloat {
        let alpha = stride(from: 3, to: bytes.count, by: 4).reduce(CGFloat(0)) { $0 + CGFloat(bytes[$1]) } / 255
        return alpha > 0 ? light.reduce(0, +) / alpha : 0
    }
}
