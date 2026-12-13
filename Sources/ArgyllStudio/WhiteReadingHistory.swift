import ArgyllCore
import Foundation

/// The visible history is bounded. SessionReadingArchive independently keeps the full session.
struct WhiteReadingHistory {
    private static let limit = 100
    private(set) var rows: [WhiteReading]
    private var presenting = true

    init(restoring saved: [WhiteReading] = []) {
        var restored = saved
        GreyscaleReading.restoreHistory(&restored)
        rows = Array(restored.suffix(Self.limit))
    }

    var latest: WhiteReading? { presenting ? rows.last : nil }

    var whitePoint: WhiteReading? {
        guard let sequence = latest?.greyscaleSequenceID else { return latest }
        return rows.last { $0.greyscaleSequenceID == sequence && $0.greyscalePercent == 100 } ?? latest
    }

    var displayedGreyscale: [GreyscaleReading] {
        guard let sequence = latest?.greyscaleSequenceID else { return [] }
        return rows.compactMap { $0.greyscaleSequenceID == sequence ? GreyscaleReading(stored: $0) : nil }
    }

    mutating func clearPresentation() {
        presenting = false
    }

    mutating func append(_ reading: WhiteReading, greyscalePercent: Int?) -> WhiteReading {
        let row: WhiteReading
        if let level = greyscalePercent {
            let sequence = level == 100 ? nil : latest?.greyscaleSequenceID
            row = GreyscaleReading(percent: level, reading: reading, sequenceID: sequence).reading
        } else {
            row = reading
        }
        rows.append(row)
        if rows.count > Self.limit { rows.removeFirst(rows.count - Self.limit) }
        presenting = true
        return row
    }

    mutating func updateLatest(_ reading: WhiteReading) {
        // A late temperature can arrive after the user has deleted the reading.
        guard rows.last?.id == reading.id else { return }
        rows[rows.count - 1] = reading
    }

    mutating func remove(_ ids: Set<UUID>) {
        rows.removeAll { ids.contains($0.id) }
    }

    struct GreyscaleExport {
        let rows: [WhiteReading]
        var isComplete: Bool {
            rows.count == DirectPatchPlan.levels.count && rows.compactMap(\.greyscalePercent) == DirectPatchPlan.levels
        }
        var filename: String { isComplete ? "greyscale.csv" : "greyscale-partial.csv" }
    }

    // A partial run stays partial after deletion or rollover. Never borrow older levels.
    var greyscaleExport: GreyscaleExport? {
        guard let id = rows.last(where: { $0.greyscaleSequenceID != nil })?.greyscaleSequenceID else { return nil }
        return GreyscaleExport(rows: rows.filter { $0.greyscaleSequenceID == id })
    }
}
