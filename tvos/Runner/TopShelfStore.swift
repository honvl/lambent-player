import TVServices
import UIKit

/// What the Top Shelf extension reads: the list of titles, and each title's drawn card, in the App Group both can open.
///
/// The cards are files because the pictures' own addresses are often dead when the home screen shows them: a joined PC is reached
/// through a tunnel inside this app, and tvOS shows black for a picture that doesn't load.
@MainActor
final class TopShelfStore {
    private static let appGroupIdentifier = "group.app.getlambent.viewer"
    private static let cacheFileName = "topshelf_cache.json"
    private static let cardFolderName = "topshelf_cards"

    private var drawing: Task<Void, Never>?

    private static var folder: URL? {
        guard
            let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: appGroupIdentifier)
        else { return nil }
        let dir = container.appendingPathComponent("Library/Caches", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Writes the list at once, so the shelf has the plain pictures, then draws the cards that aren't there yet.
    func write(sections: [[String: Any]]) {
        guard let folder = Self.folder else { return }
        drawing?.cancel()
        let wide = UIScreen.main.nativeBounds.width >= 3840
        var cards: [TopShelfCard] = []
        let listed = sections.map { section -> [String: Any] in
            var section = section
            section["items"] = (section["items"] as? [[String: Any]] ?? []).map { item -> [String: Any] in
                guard let card = TopShelfCard(item: item, wide: wide) else { return item }
                cards.append(card)
                var item = item
                item["cardFile"] = card.fileName
                return item
            }
            return section
        }
        let payload: [String: Any] = ["sections": listed]
        guard !listed.isEmpty, JSONSerialization.isValidJSONObject(payload),
            let data = try? JSONSerialization.data(withJSONObject: payload)
        else { return listed.isEmpty ? clear() : () }
        try? data.write(to: folder.appendingPathComponent(Self.cacheFileName), options: .atomic)
        TVTopShelfContentProvider.topShelfContentDidChange()

        let cardFolder = folder.appendingPathComponent(Self.cardFolderName, isDirectory: true)
        drawing = Task { [weak self] in
            // The person may go to the home screen right after opening the app, which is when the cards are wanted.
            let time = UIApplication.shared.beginBackgroundTask(withName: "Top Shelf cards") {
                MainActor.assumeIsolated { self?.drawing?.cancel() }
            }
            if await Self.draw(cards, in: cardFolder), !Task.isCancelled {
                TVTopShelfContentProvider.topShelfContentDidChange()
            }
            UIApplication.shared.endBackgroundTask(time)
        }
    }

    func clear() {
        drawing?.cancel()
        guard let folder = Self.folder else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(Self.cacheFileName))
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(Self.cardFolderName))
        TVTopShelfContentProvider.topShelfContentDidChange()
    }

    /// One at a time, as each holds a full screen's picture in memory. True when any card was added.
    private nonisolated static func draw(_ cards: [TopShelfCard], in folder: URL) async -> Bool {
        let files = FileManager.default
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        var added = false
        for card in cards {
            let file = folder.appendingPathComponent(card.fileName)
            if files.fileExists(atPath: file.path) { continue }
            guard let data = try? await card.jpeg(), !Task.isCancelled else {
                if Task.isCancelled { return added }
                continue
            }
            if (try? data.write(to: file, options: .atomic)) != nil { added = true }
        }
        guard !Task.isCancelled else { return added }
        let wanted = Set(cards.map(\.fileName))
        for name in (try? files.contentsOfDirectory(atPath: folder.path)) ?? [] where !wanted.contains(name) {
            try? files.removeItem(at: folder.appendingPathComponent(name))
        }
        return added
    }
}
