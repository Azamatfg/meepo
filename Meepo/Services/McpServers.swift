import Foundation
import GRDB

/// How often a project calls each MCP server, and turning one off there as `/mcp` does: Claude Code keeps
/// the project's off servers in `~/.claude.json` → projects[folder].disabledMcpServers (2.1.332), read at session start.
enum McpServers {
    /// Without a call for this long a server is suggested off (panels wait UsageCounts.quietDays, 14).
    static let quietDays = 30

    struct Stat: Equatable {
        /// Calls in the last `quietDays`, in the folder and folders under it (worktrees).
        var recent = 0
        var last: Date?
    }

    struct Snapshot: Equatable {
        var stats: [String: Stat]
        /// Transcripts read back far enough to call a server unused: the oldest response is older than `quietDays`.
        var isLongEnough: Bool
        /// Names as tool names have them (`claude_ai_Gmail`) of the servers off in the folder.
        var off: Set<String>
        /// The name `/mcp` writes for each server in tool names, where it's known.
        var configNames: [String: String]

        func isQuiet(_ server: String) -> Bool { isLongEnough && (stats[server]?.recent ?? 0) == 0 }
    }

    /// `computer-use` is built in and off unless named in enabledMcpServers.
    static let builtIn = "computer-use"

    static func snapshot(folder: String, config: URL, in db: DatabaseQueue, now: Date = .now) -> Snapshot {
        let since = now.addingTimeInterval(-Double(quietDays) * 86400)
        let (rows, oldest) = (try? db.read { db -> ([Row], Date?) in
            let rows = try Row.fetchAll(db, sql: """
                SELECT server, SUM(createdAt >= ?) AS recent, MAX(createdAt) AS last FROM mcpCall
                WHERE cwd = ? OR substr(cwd, 1, ?) = ? GROUP BY server
                """, arguments: [since, folder, folder.count + 1, folder + "/"])
            return (rows, try Date.fetchOne(db, sql: "SELECT MIN(createdAt) FROM usageRecord"))
        }) ?? ([], nil)
        let stats = Dictionary(uniqueKeysWithValues: rows.map { ($0["server"] as String, Stat(recent: $0["recent"], last: $0["last"])) })
        let json = (try? Data(contentsOf: config)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let project = (json["projects"] as? [String: Any])?[folder] as? [String: Any] ?? [:]
        var known = (json["claudeAiMcpEverConnected"] as? [String] ?? [])
            + Array((json["mcpServers"] as? [String: Any] ?? [:]).keys) + Array((project["mcpServers"] as? [String: Any] ?? [:]).keys)
        known += (project["disabledMcpServers"] as? [String] ?? [])
        var off = Set((project["disabledMcpServers"] as? [String] ?? []).map(normalized))
        if !(project["enabledMcpServers"] as? [String] ?? []).contains(builtIn) { off.insert(builtIn) }
        return Snapshot(stats: stats, isLongEnough: oldest.map { $0 <= since } ?? false, off: off,
                        configNames: Dictionary(known.map { (normalized($0), $0) }) { first, _ in first })
    }

    /// Claude Code's name for tool names: `claude.ai Google Drive` → `claude_ai_Google_Drive`.
    static func normalized(_ name: String) -> String {
        var result = name.replacing(/[^a-zA-Z0-9_-]/, with: "_")
        if name.hasPrefix("claude.ai ") {
            result = result.replacing(/_+/, with: "_").trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        }
        return result
    }

    /// The name `/mcp` keeps for a server in tool names; nil when it can't be told for sure.
    static func configName(of server: String, in snapshot: Snapshot) -> String? {
        if let known = snapshot.configNames[server] { return known }
        if server.hasPrefix("claude_ai_") { return "claude.ai " + server.dropFirst(10).replacingOccurrences(of: "_", with: " ") }
        let plugin = server.split(separator: "_")
        if plugin.first == "plugin", plugin.count == 3 { return "plugin:\(plugin[1]):\(plugin[2])" } // plugin:<plugin>:<server>
        return server.contains("_") ? nil : server
    }

    /// Off in the folder from its next session on; sessions already running keep the server.
    static func turnOff(_ name: String, in folder: String, config: URL) throws {
        let data = try Data(contentsOf: config)
        guard var json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
        var projects = json["projects"] as? [String: Any] ?? [:]
        var project = projects[folder] as? [String: Any] ?? [:]
        if name == builtIn {
            project["enabledMcpServers"] = (project["enabledMcpServers"] as? [String] ?? []).filter { $0 != name }
        } else {
            let off = project["disabledMcpServers"] as? [String] ?? []
            if !off.contains(name) { project["disabledMcpServers"] = off + [name] }
        }
        projects[folder] = project
        json["projects"] = projects
        try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .withoutEscapingSlashes]).write(to: config, options: .atomic)
    }
}
