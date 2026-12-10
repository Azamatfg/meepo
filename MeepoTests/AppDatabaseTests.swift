import GRDB
import XCTest
@testable import Meepo

final class AppDatabaseTests: XCTestCase {
    private func makeDB() throws -> DatabaseQueue {
        let db = try DatabaseQueue()
        try AppDatabase.migrator.migrate(db)
        return db
    }

    private func insertProject(_ db: Database, path: String = "/tmp/a") throws -> Project {
        var project = Project(name: "a", path: path, remote: nil, color: nil)
        try project.insert(db)
        return project
    }

    private func makeSession(projectId: Int64, uuid: String = UUID().uuidString) -> Session {
        Session(projectId: projectId, claudeSessionId: uuid, model: "opus", branch: "main",
                status: .idle, createdAt: .now, lastActiveAt: .now)
    }

    func testATaskAnAgentGaveAnUnknownStatusStillLoads() throws {
        let db = try makeDB()
        let tasks = try db.write { db in
            // An agent's sqlite3 closing a task its own way (seen 2026-12-04): the whole list came back empty.
            try db.execute(sql: "INSERT INTO task (text, isDone, status, createdAt) VALUES ('ok', 0, 'active', '2026-12-01 10:00:00.000'), ('closed', 1, 'done', '2026-12-01 11:00:00.000')")
            return try TaskItem.fetchAll(db)
        }
        XCTAssertEqual(tasks.map(\.text), ["ok", "closed"])
        XCTAssertEqual(tasks.map(\.status), [.active, .active])
    }

    func testSessionRoundTripKeepsStatusRawValue() throws {
        let db = try makeDB()
        try db.write { db in
            let project = try insertProject(db)
            var session = makeSession(projectId: project.id!)
            session.status = .waitingPermission
            try session.insert(db)
        }
        let raw = try db.read { try String.fetchOne($0, sql: "SELECT status FROM session") }
        XCTAssertEqual(raw, "waiting_permission") // spec's snake_case, not Swift case name
        let fetched = try db.read { try Session.fetchOne($0) }
        XCTAssertEqual(fetched?.status, .waitingPermission)
    }

    func testDeletingProjectDeletesItsSessions() throws {
        let db = try makeDB()
        try db.write { db in
            let project = try insertProject(db)
            var session = makeSession(projectId: project.id!)
            try session.insert(db)
            _ = try project.delete(db)
        }
        XCTAssertEqual(try db.read { try Session.fetchCount($0) }, 0)
    }

    func testSameFolderCannotBeAddedTwice() throws {
        let db = try makeDB()
        try db.write { db in _ = try insertProject(db, path: "/tmp/x") }
        XCTAssertThrowsError(try db.write { db in _ = try insertProject(db, path: "/tmp/x") })
    }

    /// One explanation per unit of a folder: Explain again replaces it.
    func testOneWorkSummaryPerUnit() throws {
        let db = try makeDB()
        let insert = "INSERT OR REPLACE INTO workSummary (folder, unit, json, createdAt) VALUES (?, ?, ?, ?)"
        try db.write { db in
            try db.execute(sql: insert, arguments: ["/p", "sent:abc", "{}", Date.now])
            try db.execute(sql: insert, arguments: ["/p", "sent:abc", "{\"new\":1}", Date.now])
            try db.execute(sql: insert, arguments: ["/other", "sent:abc", "{}", Date.now])
        }
        XCTAssertEqual(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM workSummary") }, 2)
        XCTAssertEqual(try db.read { try String.fetchOne($0, sql: "SELECT json FROM workSummary WHERE folder = '/p'") }, "{\"new\":1}")
    }

    func testClaudeSessionIdIsUnique() throws {
        let db = try makeDB()
        let uuid = UUID().uuidString
        try db.write { db in
            let project = try insertProject(db)
            var s1 = makeSession(projectId: project.id!, uuid: uuid)
            try s1.insert(db)
        }
        XCTAssertThrowsError(try db.write { db in
            var s2 = makeSession(projectId: 1, uuid: uuid)
            try s2.insert(db)
        })
    }

    /// The feed of the selected session runs on the main thread on every hook event: it must read its 200 rows
    /// off the index, not sort a week of the session's events (lag.log, 2026-11-28: 141 s of stalls).
    func testSessionFeedReadsOffTheIndexWithoutSorting() throws {
        let db = try makeDB()
        let plan = try db.read {
            try String.fetchAll($0, sql: """
                EXPLAIN QUERY PLAN SELECT * FROM hookEvent WHERE sessionId = 1 ORDER BY createdAt DESC, id DESC LIMIT 200
                """, adapter: SuffixRowAdapter(fromIndex: 3))
        }.joined(separator: "\n")
        XCTAssertTrue(plan.contains("hookEvent_on_sessionId_createdAt"), plan)
        XCTAssertFalse(plan.contains("TEMP B-TREE"), plan)
    }
}
