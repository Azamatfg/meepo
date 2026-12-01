import GRDB
import XCTest
@testable import Meepo

final class AgentTodoParsingTests: XCTestCase {
    func testTodosFromEditsInCodeFilesOnly() throws {
        let edit = #"{"session_id":"s","hook_event_name":"PostToolUse","tool_name":"Edit","tool_input":{"file_path":"/a/api.go","old_string":"x","new_string":"x := 1\n// TODO: handle timeout\nlog(\"TODOs are fine in strings\")"}}"#
        XCTAssertEqual(HookPayload(json: Data(edit.utf8))?.todoLines, ["// TODO: handle timeout"])

        let multi = #"{"session_id":"s","hook_event_name":"PostToolUse","tool_name":"MultiEdit","tool_input":{"file_path":"/a/b.swift","edits":[{"new_string":"// FIXME later"},{"new_string":"let x = 1 // HACK"}]}}"#
        XCTAssertEqual(HookPayload(json: Data(multi.utf8))?.todoLines, ["// FIXME later", "let x = 1 // HACK"])

        let docs = #"{"session_id":"s","hook_event_name":"PostToolUse","tool_name":"Write","tool_input":{"file_path":"/a/PLAN.md","content":"- [ ] TODO: write docs"}}"#
        XCTAssertEqual(HookPayload(json: Data(docs.utf8))?.todoLines, []) // task lists in docs aren't code debt
    }
}

@MainActor
final class MorningEveningTests: XCTestCase {
    private var db: DatabaseQueue!
    private var store: AppStore!
    private var app: Project!
    private var api: Project!

    override func setUp() async throws {
        db = try DatabaseQueue()
        try AppDatabase.migrator.migrate(db)
        store = makeIsolatedStore(db: db)
        for name in ["webapp", "billing-api"] {
            let repo = try makeTempRepo()
            let named = repo.deletingLastPathComponent().appending(path: name + "-" + UUID().uuidString.prefix(8))
            try FileManager.default.moveItem(at: repo, to: named)
            try git(["commit", "-q", "--allow-empty", "-m", "init \(name)"], in: named)
            try store.addProject(at: named)
        }
        app = store.projects.first { $0.name.hasPrefix("webapp") }
        api = store.projects.first { $0.name.hasPrefix("billing-api") }
    }

    func testPastedListBecomesTasksWithGuessedProjects() {
        XCTAssertEqual(AppStore.taskLines("- fix login\n2) add export\n\n• [ ] tidy up"), ["fix login", "add export", "tidy up"])
        // Project names in these tests carry a random suffix; a plain word matches only the exact name.
        let exact = store.projects.first { $0.id == app.id }!
        XCTAssertNil(store.guessProject(for: "fix the webapp login")) // "webapp" ≠ "webapp-1a2b"
        XCTAssertEqual(store.guessProject(for: "fix \(exact.name) login"), exact.id)
        XCTAssertNil(store.guessProject(for: "general cleanup"))
    }

    /// SPEC module 7 "done when": the evening list becomes launched sessions with one button the next morning.
    func testEveningListStartsTomorrowsSessions() throws {
        var login = try XCTUnwrap(store.addTask("Fix login redirect", projectId: app.id))
        login.note = "Happens only on Safari"
        login.attachments = ["/tmp/shot.png", "https://issue/42"]
        store.updateTask(login)
        let export = try XCTUnwrap(store.addTask("Add CSV export", projectId: app.id))
        let refunds = try XCTUnwrap(store.addTask("Refund webhook", projectId: api.id))
        var done = try XCTUnwrap(store.addTask("Already shipped", projectId: api.id))
        done.isDone = true
        store.updateTask(done)

        // Next morning: the open ones are what the Morning sheet preselects.
        let open = store.tasks.filter { !$0.isDone }.compactMap(\.id)
        XCTAssertEqual(Set(open), [login.id!, export.id!, refunds.id!])
        try store.launchMorning(open)

        XCTAssertEqual(store.sessions.count, 3)
        let appSessions = store.sessions.filter { $0.projectId == app.id }
        XCTAssertEqual(appSessions.filter { $0.worktreeName == nil }.count, 1)  // first task in the main checkout
        XCTAssertEqual(appSessions.filter { $0.worktreeName != nil }.count, 1)  // second one in its own worktree
        let prompt = store.initialPrompts[store.tasks.first { $0.id == login.id }!.sessionId!]!
        XCTAssertTrue(prompt.hasPrefix("Fix login redirect"))
        XCTAssertTrue(prompt.contains("Happens only on Safari"))
        XCTAssertTrue(prompt.contains("- /tmp/shot.png") && prompt.contains("- https://issue/42"))
    }

    /// A folder that holds several repositories is not one itself: `claude -w` exits there with an error.
    /// The worktree goes into the repository the task names.
    func testATaskInAFolderOfRepositoriesGetsItsWorktreeInTheOneItNames() throws {
        let folder = try makeTempRepo().deletingLastPathComponent().appending(path: "plain-" + UUID().uuidString.prefix(8))
        for name in ["taxi-kolesa", "taxikolesa-mobile", "ops"] {
            let repo = folder.appending(path: name)
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            try git(["init", "-q", "-b", "trunk"], in: repo)
            try git(["commit", "-q", "--allow-empty", "-m", "init"], in: repo)
        }
        try store.addProject(at: folder)
        let plain = try XCTUnwrap(store.projects.first { $0.name.hasPrefix("plain-") })
        let ids = try ["First thing", "smart bridge taxi kolesa", "drops in fleety"].map { try XCTUnwrap(store.addTask($0, projectId: plain.id)).id! }
        try store.launchMorning(ids)
        func session(_ index: Int) throws -> Session {
            let id = store.tasks.first { $0.id == ids[index] }?.sessionId
            return try XCTUnwrap(store.sessions.first { $0.id == id })
        }
        let named = try session(1)
        XCTAssertEqual(named.worktreeName, "smart-bridge-taxi-kolesa")
        XCTAssertEqual(named.folder, plain.path + "/taxi-kolesa")
        XCTAssertEqual(store.workdir(of: named), plain.path + "/taxi-kolesa/.claude/worktrees/smart-bridge-taxi-kolesa")
        XCTAssertNotNil(named.worktreeBase, "the commit of that repository: the folder has none")
        XCTAssertEqual(named.extraDirs, [plain.path], "the rest of the folder stays in reach")
        // No repository named ("drops" is not "ops"): in the folder itself, without a worktree.
        for other in [try session(0), try session(2)] {
            XCTAssertEqual([other.worktreeName, other.folder], [nil, nil])
        }
    }

    func testARepositoryIsNamedByItsWholeWords() {
        let repos = ["taxi-kolesa", "taxikolesa-mobile", "taxi", "ops"].map { Repo(name: $0, path: "/x/\($0)") }
        func named(_ text: String) -> String? { Repos.named(in: text, among: repos)?.name }
        XCTAssertEqual(named("Smart bridge TAXI kolesa"), "taxi-kolesa", "the longer name wins over \"taxi\"")
        XCTAssertEqual(named("fix taxikolesa_mobile login"), "taxikolesa-mobile")
        XCTAssertEqual(named("taxi meter"), "taxi")
        XCTAssertNil(named("drops and kolesa"))
        XCTAssertNil(named("move ops into taxi"), "two repositories: not ours to choose")
    }

    /// §10: the user's own setup decides names; a sync stage bound to /wrap still yields the next steps.
    func testNextStepsFollowTheConfiguredSyncCommand() throws {
        let index = try XCTUnwrap(store.stages.firstIndex { $0.name == "sync" })
        store.stages[index].command = "wrap"
        try store.createSession(projectId: app.id!, model: nil, prompt: nil)
        let session = store.sessions[0]
        store.handleHookEvent(HookPayload(event: "UserPromptExpansion", claudeSessionId: session.claudeSessionId,
                                          prompt: "/wrap", commandName: "wrap"), sessionId: session.id!)
        store.handleHookEvent(HookPayload(event: "Stop", claudeSessionId: session.claudeSessionId,
                                          lastAssistantMessage: "Next: ship the export"), sessionId: session.id!)
        XCTAssertEqual(store.daySummary().first { $0.project.id == app.id }?.nextSteps, "Next: ship the export")
    }

    func testDaySummaryCollectsCommitsStagesTodosNextSteps() throws {
        try store.createSession(projectId: app.id!, model: nil, prompt: nil)
        let session = store.sessions[0]
        func send(_ payload: HookPayload) { store.handleHookEvent(payload, sessionId: session.id!) }
        send(HookPayload(event: "UserPromptExpansion", claudeSessionId: session.claudeSessionId, prompt: "/plan x", commandName: "plan"))
        send(try XCTUnwrap(HookPayload(json: Data(#"{"session_id":"s","hook_event_name":"PostToolUse","tool_name":"Edit","tool_input":{"file_path":"/w/a.ts","new_string":"// TODO: retry"}}"#.utf8))))
        send(HookPayload(event: "UserPromptExpansion", claudeSessionId: session.claudeSessionId, prompt: "/sync", commandName: "sync"))
        send(HookPayload(event: "Stop", claudeSessionId: session.claudeSessionId, lastAssistantMessage: "Next: wire the API"))
        store.addTask("Polish UI", projectId: app.id)

        let day = try XCTUnwrap(store.daySummary().first { $0.project.id == app.id })
        XCTAssertEqual(day.stages, ["plan", "sync"])
        XCTAssertEqual(day.todos.map(\.line), ["// TODO: retry"])
        XCTAssertEqual(day.nextSteps, "Next: wire the API")
        XCTAssertTrue(day.commits.contains { $0.hasSuffix("init \(app.name.prefix(6))") || $0.contains("init webapp") })
        XCTAssertEqual(day.openTasks, ["Polish UI"])
        let text = AppStore.dayText([day])
        XCTAssertTrue(text.contains("Stages: plan → sync"))
        XCTAssertTrue(text.contains("☐ Polish UI"))
    }
}

@MainActor
final class TaskAttachmentTests: XCTestCase {
    /// A shot taken for the task goes with it; a file the user attached is theirs and stays.
    func testDeletingATaskRemovesOnlyItsOwnScreenshots() throws {
        let db = try DatabaseQueue()
        try AppDatabase.migrator.migrate(db)
        let store = makeIsolatedStore(db: db)
        try FileManager.default.createDirectory(at: TaskItem.attachmentsDir, withIntermediateDirectories: true)
        let shot = TaskItem.attachmentsDir.appending(path: "test-\(UUID().uuidString).png")
        let userFile = FileManager.default.temporaryDirectory.appending(path: "mine-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: shot)
        try Data("x".utf8).write(to: userFile)

        var task = try XCTUnwrap(store.addTask("Fix the login screen", projectId: nil))
        task.attachments = [shot.path, userFile.path, "https://example.com"]
        store.updateTask(task)
        store.deleteTask(task.id!)

        XCTAssertFalse(FileManager.default.fileExists(atPath: shot.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: userFile.path))
    }
}
