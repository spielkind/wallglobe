import Foundation

nonisolated enum Retention: String, CaseIterable, Identifiable, Sendable {
    case always, year, quarter, month, current
    var id: String { rawValue }

    var label: LocalizedStringResource {
        switch self {
        case .always: "Always"
        case .year: "1 year"
        case .quarter: "3 months"
        case .month: "1 month"
        case .current: "Only current images"
        }
    }

    /// Compare calendar days, not file timestamps (copies and newly made variants have today's timestamp).
    func cutoff(at date: Date, timeZone: TimeZone = .current) -> String? {
        let months: Int
        switch self {
        case .always, .current: return nil
        case .month: months = 1
        case .quarter: months = 3
        case .year: months = 12
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let day = calendar.date(byAdding: .month, value: -months, to: date) else { return nil }
        let components = calendar.dateComponents([.year, .month, .day], from: day)
        guard let year = components.year, let month = components.month, let day = components.day else { return nil }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    func permits(_ name: String, before cutoff: String?) -> Bool {
        switch self {
        case .always: return false
        case .current: return true
        case .month, .quarter, .year:
            guard let cutoff else { return false }
            let day = String(name.prefix(10))
            return Wallpaper.isValidDay(day) && day < cutoff
        }
    }
}

struct StoragePreview: Equatable, Sendable {
    let policy: Retention
    let count: Int
    let bytes: Int64
    let candidates: [String: String]
    var removableCount: Int { candidates.count }
    let removableBytes: Int64
    let canEvaluate: Bool
}
