import Foundation
import GRDB

enum AppDatabase {
    /// Opens `~/.meepo/meepo.sqlite`, creating it and applying migrations.
    static func openShared() throws -> DatabaseQueue {
        let dir = MeepoHome.url
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try DatabaseQueue(path: dir.appending(path: "meepo.sqlite").path)
        try migrator.migrate(db)
        return db
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1") { db in
            try db.create(table: "project") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull()
                t.column("path", .text).notNull().unique()
                t.column("remote", .text)
                t.column("color", .text)
            }
            try db.create(table: "session") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("project", onDelete: .cascade).notNull()
                t.column("claudeSessionId", .text).notNull().unique()
                t.column("model", .text)
                t.column("branch", .text)
                t.column("status", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("lastActiveAt", .datetime).notNull()
            }
        }

        migrator.registerMigration("v2") { db in
            try db.create(table: "hookEvent") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("session", onDelete: .cascade).notNull()
                t.column("name", .text).notNull()
                t.column("summary", .text)
                t.column("isFailure", .boolean).notNull()
                t.column("createdAt", .datetime).notNull().indexed()
            }
        }

        migrator.registerMigration("v3") { db in
            try db.create(table: "usageRecord") { t in
                t.primaryKey("messageId", .text)
                t.column("claudeSessionId", .text).notNull().indexed()
                t.column("cwd", .text).notNull()
                t.column("model", .text).notNull()
                t.column("createdAt", .datetime).notNull().indexed()
                t.column("isSidechain", .boolean).notNull()
                t.column("inputTokens", .integer).notNull()
                t.column("outputTokens", .integer).notNull()
                t.column("cacheCreationTokens", .integer).notNull()
                t.column("cacheReadTokens", .integer).notNull()
            }
            try db.create(table: "scanState") { t in
                t.primaryKey("path", .text)
                t.column("offset", .integer).notNull()
            }
        }

        // v3 kept the first streamed line of a response (undercounted output); rescan with max-per-field.
        migrator.registerMigration("v4-rescan-usage") { db in
            try db.execute(sql: "DELETE FROM usageRecord; DELETE FROM scanState")
        }

        migrator.registerMigration("v5-stages") { db in
            try db.alter(table: "session") { t in
                t.add(column: "effort", .text)
                t.add(column: "stage", .text)
            }
        }

        migrator.registerMigration("v6-worktrees-ports") { db in
            try db.alter(table: "session") { t in
                t.add(column: "worktreeName", .text)
                t.add(column: "worktreeBase", .text)
                t.add(column: "portBase", .integer)
            }
        }

        migrator.registerMigration("v7-tasks") { db in
            try db.create(table: "task") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("project", onDelete: .setNull)
                t.column("text", .text).notNull()
                t.column("note", .text).notNull().defaults(to: "")
                t.column("attachments", .jsonText).notNull().defaults(to: "[]")
                t.column("isDone", .boolean).notNull().defaults(to: false)
                t.column("createdAt", .datetime).notNull()
                t.column("doneAt", .datetime)
                t.belongsTo("session", onDelete: .setNull)
            }
            try db.create(table: "agentTodo") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("project", onDelete: .cascade).notNull()
                t.column("file", .text).notNull()
                t.column("line", .text).notNull()
                t.column("createdAt", .datetime).notNull().indexed()
            }
        }

        migrator.registerMigration("v8-release-notes") { db in
            try db.create(table: "releaseNote") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("project", onDelete: .cascade).notNull()
                t.column("sha", .text).notNull()
                t.column("text", .text).notNull()
                t.column("createdAt", .datetime).notNull()
            }
        }

        migrator.registerMigration("v9-run-summaries") { db in
            try db.create(table: "runSummary") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("session", onDelete: .cascade).notNull()
                t.column("startedAt", .datetime).notNull()
                t.column("json", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.uniqueKey(["sessionId", "startedAt"])
            }
        }

        migrator.registerMigration("v10-session-names") { db in
            try db.alter(table: "session") { t in t.add(column: "name", .text) }
        }

        migrator.registerMigration("v11-extra-dirs") { db in
            try db.alter(table: "session") { t in t.add(column: "extraDirs", .text) }
        }

        // Explain for users per unit of work (a push, a commit, what isn't sent yet) of a folder.
        migrator.registerMigration("v12-work-summaries") { db in
            try db.create(table: "workSummary") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("folder", .text).notNull()
                t.column("unit", .text).notNull()
                t.column("json", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.uniqueKey(["folder", "unit"])
            }
        }

        // Sessions from outside meepo: a background agent opened here, a subfolder claude was started in.
        migrator.registerMigration("v13-agents") { db in
            try db.alter(table: "session") { t in
                t.add(column: "agentId", .text)
                t.add(column: "folder", .text)
            }
        }

        // Servers a project runs on and where their logs are (SPEC module 10); no keys, ssh logs in.
        migrator.registerMigration("v14-servers") { db in
            try db.create(table: "server") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("project", onDelete: .cascade).notNull()
                t.column("host", .text).notNull()
                t.column("label", .text).notNull().defaults(to: "")
                t.column("sources", .jsonText).notNull().defaults(to: "[]")
            }
        }

        // A tab can be a shell on one of the project's servers instead of claude.
        migrator.registerMigration("v15-server-shells") { db in
            try db.alter(table: "session") { t in t.add(column: "sshHost", .text) }
        }

        // How often each part of meepo is used, per day: names and counts only, never sent anywhere (UsageCounts).
        migrator.registerMigration("v16-usage-counts") { db in
            try db.create(table: "usageCount") { t in
                t.column("day", .text).notNull()
                t.column("name", .text).notNull()
                t.column("count", .integer).notNull()
                t.primaryKey(["day", "name"])
            }
        }

        // A project's Postgres for Claude, read only: the read-only role's address (Postgres, Tools → DATABASES).
        migrator.registerMigration("v17-databases") { db in
            try db.create(table: "projectDatabase") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("project", onDelete: .cascade).notNull()
                t.column("label", .text).notNull()
                t.column("url", .text).notNull()
            }
        }

        // A database on a server, reached through an ssh tunnel meepo keeps open (SSHTunnel).
        migrator.registerMigration("v18-database-tunnels") { db in
            try db.alter(table: "projectDatabase") { t in
                t.add(column: "serverId", .integer)
                t.add(column: "remoteHost", .text)
                t.add(column: "remotePort", .integer)
                t.add(column: "localPort", .integer)
            }
        }

        // Which .mcp.json server a database is, and whether each of Claude's queries asks first (production).
        migrator.registerMigration("v19-database-asks") { db in
            try db.alter(table: "projectDatabase") { t in
                t.add(column: "mcpName", .text)
                t.add(column: "asksEachQuery", .boolean).notNull().defaults(to: false)
            }
            try db.execute(sql: "UPDATE projectDatabase SET mcpName = 'postgres-main' WHERE serverId IS NOT NULL AND label LIKE '% on main'")
        }

        // An important project: its sessions ask before any server or database command.
        migrator.registerMigration("v20-important-projects") { db in
            try db.alter(table: "project") { t in t.add(column: "isImportant", .boolean).notNull().defaults(to: false) }
        }

        // Meepo's method: the project's check, run before a turn that changed files may end.
        migrator.registerMigration("v21-project-check") { db in
            try db.alter(table: "project") { t in t.add(column: "checkCommand", .text) }
        }

        // Replay: past commits redone by Claude on other setups, graded by the tests they added.
        migrator.registerMigration("v22-replay") { db in
            try db.create(table: "replayTask") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("project", onDelete: .cascade).notNull()
                t.column("sha", .text).notNull()
                t.column("subject", .text).notNull()
                t.column("instruction", .text).notNull()
                t.column("checkCommand", .text).notNull()
                t.column("tests", .text).notNull()
                t.column("isValid", .boolean)
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(table: "replayRun") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("task", inTable: "replayTask", onDelete: .cascade).notNull()
                t.column("model", .text).notNull()
                t.column("effort", .text).notNull()
                t.column("passed", .boolean)
                t.column("costUsd", .double).notNull()
                t.column("seconds", .double).notNull()
                t.column("turns", .integer).notNull()
                t.column("error", .text)
                t.column("createdAt", .datetime).notNull()
            }
        }

        migrator.registerMigration("v23-replay-base-url") { db in
            try db.alter(table: "replayRun") { t in t.add(column: "baseURL", .text).notNull().defaults(to: "") }
        }

        // Pomodoro: the focuses that ran to their end.
        migrator.registerMigration("v24-pomodoro") { db in
            try db.create(table: "pomodoro") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("startedAt", .datetime).notNull().indexed()
                t.column("seconds", .integer).notNull()
            }
        }

        // Inbox for what agents find: Meepo writes `active`, an agent's sqlite3 INSERT that names no status gets `inbox`.
        migrator.registerMigration("v25-task-status") { db in
            try db.alter(table: "task") { t in t.add(column: "status", .text).notNull().defaults(to: TaskStatus.inbox.rawValue) }
            try db.execute(sql: "UPDATE task SET status = ?", arguments: [TaskStatus.active]) // the list stays as it was
        }

        // The selected session's feed (newest 200) on every hook event: off this index it reads 200 rows instead of
        // sorting the session's week (lag.log, 2026-11-28: the main thread's top stall in Meepo's own code).
        migrator.registerMigration("v26-hook-event-feed-index") { db in
            try db.create(index: "hookEvent_on_sessionId_createdAt", on: "hookEvent", columns: ["sessionId", "createdAt", "id"])
        }

        // Workspaces: projects grouped by where the work is (personal, a job, a client); nil = in none.
        migrator.registerMigration("v27-project-workspace") { db in
            try db.alter(table: "project") { t in t.add(column: "workspace", .text) }
        }

        // A task's own workspace, for one with no project or moved out of its project's (nil = its project's).
        migrator.registerMigration("v28-task-workspace") { db in
            try db.alter(table: "task") { t in t.add(column: "workspace", .text) }
        }

        // Production AI agents on the project's servers, checked read-only (ProdAgents).
        migrator.registerMigration("v29-prod-agents") { db in
            try db.create(table: "prodAgent") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("projectId", .integer).notNull().indexed().references("project", onDelete: .cascade)
                t.column("serverId", .integer).notNull().references("server", onDelete: .cascade)
                t.column("name", .text).notNull()
                t.column("container", .text).notNull()
                t.column("folder", .text)
            }
        }

        // The day's numbers: a script run inside the agent's container, only as the user approved it (ProdAgents).
        migrator.registerMigration("v30-prod-agent-stats") { db in
            try db.alter(table: "prodAgent") { t in
                t.add(column: "statsRunner", .text)
                t.add(column: "statsScript", .text)
                t.add(column: "statsApproved", .text)
            }
        }

        // An agent whose backend reports its day over https (a BI endpoint); its token lives in Keychain.
        migrator.registerMigration("v31-prod-agent-bi") { db in
            try db.alter(table: "prodAgent") { t in t.add(column: "biURL", .text) }
        }

        // Linked projects (a backend and its app) and the contract files one depends on in the other.
        migrator.registerMigration("v32-project-links") { db in
            try db.alter(table: "project") { t in
                t.add(column: "contractPaths", .text)
                t.add(column: "linkedProjectIds", .text)
            }
        }

        // MCP calls from the transcripts: which servers a project actually uses (Context → MCP SERVERS).
        migrator.registerMigration("v33-mcp-calls") { db in
            try db.create(table: "mcpCall") { t in
                t.primaryKey("toolUseId", .text)
                t.column("server", .text).notNull()
                t.column("cwd", .text).notNull()
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(index: "mcpCall_server", on: "mcpCall", columns: ["server", "createdAt"])
            // Read every transcript once more for the calls already scanned past; usage and blocks don't double.
            try db.execute(sql: "DELETE FROM scanState")
        }

        // A session for a whole workspace: which one, so projects added to it later can join it.
        migrator.registerMigration("v34-session-workspace") { db in
            try db.alter(table: "session") { t in t.add(column: "workspace", .text) }
        }

        return migrator
    }
}
