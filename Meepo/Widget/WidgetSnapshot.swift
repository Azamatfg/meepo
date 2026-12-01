import Foundation

/// What the desktop widget shows (SPEC module 13). Meepo writes it into the shared App Group container;
/// the sandboxed widget can't read ~/.meepo, only this file.
struct WidgetSnapshot: Codable, Equatable {
    var tokensToday = 0
    var activeSessions = 0
    var waitingSessions = 0
    var updatedAt = Date.distantPast
    /// nil in a file written before meepo had a pomodoro.
    var pomodoro: Focus?

    /// The pomodoro as the widget needs it: the widget counts down by itself from `endsAt`.
    struct Focus: Codable, Equatable {
        /// "Focus", "Break", "Long break".
        var title: String
        var isBreak: Bool
        /// Running: when the phase ends.
        var endsAt: Date?
        /// Not running: what is left of a paused phase, or the length of the one to start.
        var seconds: Int
        var isPaused: Bool
        var doneToday: Int
        /// The focus ran out and the work goes on: the widget counts up from here.
        var overtimeSince: Date?
    }

    static let appGroup = "ZKXQWVLBRG.com.azamatfg.meepo"

    static var fileURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?.appending(path: "widget.json")
    }

    static func read() -> WidgetSnapshot? {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(WidgetSnapshot.self, from: data)
    }

    func write() throws {
        guard let url = Self.fileURL else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}
