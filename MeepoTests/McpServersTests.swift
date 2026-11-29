import GRDB
import XCTest
@testable import Meepo

/// Context → MCP SERVERS: how often a folder calls each server, and turning one off there as /mcp does.
final class McpServersTests: XCTestCase {
    private func call(_ id: String, _ tool: String, cwd: String = "/p/app", at time: String = "2026-11-20T10:00:00.000Z") -> String {
        #"{"type":"assistant","sessionId":"s","cwd":"\#(cwd)","timestamp":"\#(time)","message":{"id":"m_\#(id)","content":[{"type":"text","text":"x"},{"type":"tool_use","id":"\#(id)","name":"\#(tool)","input":{}}]}}"#
    }

    func testOnlyClaudesToolCallsCountNotTheToolList() {
        let attachment = #"{"type":"attachment","cwd":"/p/app","timestamp":"2026-11-20T10:00:00.000Z","attachment":{"tools":[{"name":"mcp__claude_ai_Gmail__search"}]}}"#
        let lines = [attachment, call("t1", "mcp__claude_ai_Google_Drive__search_files"), call("t2", "mcp__claude-in-chrome__navigate"),
                     call("t3", "Bash")].joined(separator: "\n") + "\n"
        let calls = UsageScanner.parseMcpCalls(Data(lines.utf8))
        XCTAssertEqual(calls.map(\.server), ["claude_ai_Google_Drive", "claude-in-chrome"])
        XCTAssertEqual(calls.map(\.toolUseId), ["t1", "t2"])
    }

    func testCallsCountInTheFolderAndItsWorktreesOnce() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "projects-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "-p-app"), withIntermediateDirectories: true)
        let db = try DatabaseQueue()
        try AppDatabase.migrator.migrate(db)
        let now = try Date("2026-11-29T10:00:00Z", strategy: .iso8601)
        let lines = [
            call("a", "mcp__claude_ai_Gmail__search"),
            call("b", "mcp__claude_ai_Gmail__search", cwd: "/p/app/.claude/worktrees/x"),
            call("c", "mcp__claude_ai_Gmail__search", cwd: "/p/app2"), // a sibling folder, not under /p/app
            call("d", "mcp__claude_ai_Figma__get", at: "2026-09-01T10:00:00.000Z"),
            // A usage line makes the transcript reach back past 30 days.
            #"{"type":"assistant","sessionId":"s","cwd":"/p/app","timestamp":"2026-09-01T10:00:00.000Z","message":{"id":"u1","model":"m","content":[],"usage":{"input_tokens":1,"output_tokens":1}}}"#,
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: root.appending(path: "-p-app/s.jsonl"))
        try UsageScanner.scan(root: root, into: db)
        try db.write { try $0.execute(sql: "DELETE FROM scanState") }
        try UsageScanner.scan(root: root, into: db) // read again: a call is still one

        let snapshot = McpServers.snapshot(folder: "/p/app", config: root.appending(path: "none.json"), in: db, now: now)
        XCTAssertEqual(snapshot.stats["claude_ai_Gmail"]?.recent, 2)
        XCTAssertEqual(snapshot.stats["claude_ai_Figma"]?.recent, 0)
        XCTAssertTrue(snapshot.isQuiet("claude_ai_Figma"), "called only 3 months ago")
        XCTAssertTrue(snapshot.isQuiet("easel"), "never called, and transcripts reach back far enough")
        XCTAssertFalse(snapshot.isQuiet("claude_ai_Gmail"))
        XCTAssertFalse(McpServers.snapshot(folder: "/p/app", config: root, in: db, now: try Date("2026-09-15T10:00:00Z", strategy: .iso8601))
            .isQuiet("easel"), "two weeks of transcripts can't tell a server is unused")
    }

    func testTheNameOffServersAreKeptUnder() throws {
        XCTAssertEqual(McpServers.normalized("claude.ai Google Drive"), "claude_ai_Google_Drive")
        XCTAssertEqual(McpServers.normalized("claude-in-chrome"), "claude-in-chrome")
        let config = FileManager.default.temporaryDirectory.appending(path: "claude-\(UUID().uuidString).json")
        try Data(#"{"claudeAiMcpEverConnected":["claude.ai Higgsfield AI"],"mcpServers":{"easel":{}}}"#.utf8).write(to: config)
        let snapshot = McpServers.snapshot(folder: "/p/app", config: config, in: try DatabaseQueue(), now: .now)
        XCTAssertEqual(McpServers.configName(of: "claude_ai_Higgsfield_AI", in: snapshot), "claude.ai Higgsfield AI")
        XCTAssertEqual(McpServers.configName(of: "claude_ai_Clay", in: snapshot), "claude.ai Clay", "a connector never connected here")
        XCTAssertEqual(McpServers.configName(of: "plugin_vercel_vercel", in: snapshot), "plugin:vercel:vercel")
        XCTAssertEqual(McpServers.configName(of: "easel", in: snapshot), "easel")
        XCTAssertNil(McpServers.configName(of: "some_server", in: snapshot), "underscores could be anything: no guess")
    }

    func testTurningOffWritesWhatMcpWritesAndKeepsTheRest() throws {
        let config = FileManager.default.temporaryDirectory.appending(path: "claude-\(UUID().uuidString).json")
        try Data(#"{"numStartups":7,"projects":{"/p/app":{"allowedTools":["Bash"],"enabledMcpServers":["computer-use"]},"/p/other":{"x":1}}}"#.utf8)
            .write(to: config)
        try McpServers.turnOff("claude.ai Figma", in: "/p/app", config: config)
        try McpServers.turnOff("claude.ai Figma", in: "/p/app", config: config) // twice is once
        try McpServers.turnOff("computer-use", in: "/p/app", config: config) // built in: off = not in enabledMcpServers

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
        let projects = try XCTUnwrap(json["projects"] as? [String: Any])
        let app = try XCTUnwrap(projects["/p/app"] as? [String: Any])
        XCTAssertEqual(app["disabledMcpServers"] as? [String], ["claude.ai Figma"])
        XCTAssertEqual(app["enabledMcpServers"] as? [String], [])
        XCTAssertEqual(app["allowedTools"] as? [String], ["Bash"])
        XCTAssertEqual(json["numStartups"] as? Int, 7)
        XCTAssertNotNil(projects["/p/other"])

        let snapshot = McpServers.snapshot(folder: "/p/app", config: config, in: try DatabaseQueue(), now: .now)
        XCTAssertEqual(snapshot.off, ["claude_ai_Figma", "computer-use"])
    }
}
