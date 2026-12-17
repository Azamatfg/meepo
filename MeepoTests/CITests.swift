import GRDB
import XCTest
@testable import Meepo

/// Shape of a real `gh run view --log-failed` (2026-09-23): "job<TAB>UNKNOWN STEP<TAB>timestamp line", whole job.
private func ghLog(_ lines: [String]) -> String {
    lines.map { "backend\tUNKNOWN STEP\t2026-09-23T06:06:47.4679532Z \($0)" }.joined(separator: "\n")
}

private let realisticLog = ghLog([
    "##[group]Run pip install -r requirements.txt",
    "Collecting django==5.2",
    "##[endgroup]",
    "##[group]Run python manage.py test --noinput",
    "\u{1B}[36;1mpython manage.py test --noinput\u{1B}[0m",
    "Traceback (most recent call last):",           // caught-and-logged noise, repeated
    "FileNotFoundError: firebase-admin-key.json",
    "Traceback (most recent call last):",
    "FileNotFoundError: firebase-admin-key.json",
    "======================================================================",
    "ERROR: test_sync_bulk_update (sapar.test_auto_sign.FlagWritersTests.test_sync_bulk_update)",
    "----------------------------------------------------------------------",
    "Traceback (most recent call last):",
    "  File \"sapar/test_auto_sign.py\", line 88, in test_sync_bulk_update",
    "KeyError: 'since'",
    "----------------------------------------------------------------------",
] + (1...200).map { "Сотрудник поддержки создан: #\($0)" } + [
    "Ran 2315 tests in 313.056s",
    "FAILED (errors=1)",
    "##[error]Process completed with exit code 1.",
    "Cleaning up orphan processes",
])

final class CILogTests: XCTestCase {
    func testKeepsTheFailingTestAndSummaryDropsNoise() {
        let trimmed = CILog.trim(realisticLog)
        XCTAssertTrue(trimmed.contains("##[group]Run python manage.py test --noinput"))
        XCTAssertTrue(trimmed.contains("ERROR: test_sync_bulk_update"))
        XCTAssertTrue(trimmed.contains("KeyError: 'since'"))
        XCTAssertTrue(trimmed.contains("FAILED (errors=1)"))
        XCTAssertFalse(trimmed.contains("pip install"))                 // earlier, passing step
        XCTAssertFalse(trimmed.contains("firebase-admin-key"))          // logged noise, not the failure
        XCTAssertFalse(trimmed.contains("UNKNOWN STEP") || trimmed.contains("2026-09-23T"))
        XCTAssertFalse(trimmed.contains("\u{1B}["))
        XCTAssertLessThan(trimmed.count, realisticLog.count / 5)
    }

    func testWithoutErrorMarkerFallsBackToTail() {
        let trimmed = CILog.trim(ghLog((1...500).map { "line \($0)" }))
        XCTAssertTrue(trimmed.hasSuffix("line 500"))
        XCTAssertFalse(trimmed.contains("line 100\n"))
    }
}

private func ciRun(_ id: Int64, workflow: String = "CI", branch: String = "feature", conclusion: String? = "failure",
                 attempt: Int = 1, minutesAgo: Double = 0, status: String = "completed") -> CIRun {
    let json = """
        {"databaseId":\(id),"workflowName":"\(workflow)","headBranch":"\(branch)","headSha":"abc123","status":"\(status)",
         "conclusion":\(conclusion.map { "\"\($0)\"" } ?? "null"),"createdAt":"\(ISO8601DateFormatter().string(from: .now.addingTimeInterval(-minutesAgo * 60)))",
         "attempt":\(attempt),"url":"https://github.com/o/r/actions/runs/\(id)"}
        """
    return try! GitHubActions.decoder.decode(CIRun.self, from: Data(json.utf8))
}

final class CIWaitTests: XCTestCase {
    /// What starts CI, and look-alikes that don't: a dry run, a stash, a push only quoted in text.
    func testStartsCI() {
        for command in ["git push", "git push origin main", "cd backend && git push -u origin feat", "git -C ../ocpi push",
                        "gh pr merge 12 --squash --delete-branch", "glab mr merge 7", "npm test; git push"] {
            XCTAssertTrue(CIWait.startsCI(command), command)
        }
        for command in ["git push --dry-run", "git stash push -m wip", "git status", "echo \"git push\"", "gh pr view 12",
                        "git pushx"] {
            XCTAssertFalse(CIWait.startsCI(command), command)
        }
    }

    /// The push's runs are those created since it (a little before, for clock skew), started by the branch.
    func testStartedRunsAreTheOnesSinceThePush() {
        let wait = CIWait(since: .now.addingTimeInterval(-120))
        var cron = ciRun(3, branch: "main", minutesAgo: 1)
        cron.event = "schedule"
        let runs = [ciRun(1, minutesAgo: 10), ciRun(2, minutesAgo: 1), ciRun(4, minutesAgo: 2.3), cron]
        XCTAssertEqual(wait.started(runs).map(\.id), [2, 4], "the earlier run and the cron aren't the push's")
    }

    /// Done only once nothing runs on two polls in a row: CI ending and a workflow_run deploy starting a poll later
    /// must not wake the session in between.
    func testDoneOnlyAfterTwoQuietPolls() {
        var wait = CIWait()
        XCTAssertFalse(wait.isDone([]), "no run yet")
        XCTAssertFalse(wait.isDone([ciRun(1, status: "in_progress")]))
        XCTAssertFalse(wait.isDone([ciRun(1, conclusion: "success")]), "CI just ended: the deploy may still come")
        XCTAssertFalse(wait.isDone([ciRun(1, conclusion: "success"), ciRun(2, workflow: "Deploy", status: "queued")]),
                       "the deploy came: waiting again")
        XCTAssertFalse(wait.isDone([ciRun(1, conclusion: "success"), ciRun(2, workflow: "Deploy", conclusion: "success")]))
        XCTAssertTrue(wait.isDone([ciRun(1, conclusion: "success"), ciRun(2, workflow: "Deploy", conclusion: "success")]))
    }

    func testExpiresWithoutCI() {
        XCTAssertFalse(CIWait(since: .now.addingTimeInterval(-44 * 60)).isExpired())
        XCTAssertTrue(CIWait(since: .now.addingTimeInterval(-46 * 60)).isExpired())
    }

    /// Passed: carry on with the plan. Failed: look into it, with the link — and no force-push or redeploy alone.
    func testWakeNote() {
        let passed = CIWait.wakeNote([(nil, ciRun(2, workflow: "Deploy", branch: "main", conclusion: "success", minutesAgo: 1)),
                                      (nil, ciRun(1, branch: "main", conclusion: "success", minutesAgo: 3))])
        XCTAssertEqual(passed, """
            [Meepo] CI of your push ended:
            - CI passed on main
            - Deploy passed on main

            Carry on with what you planned after CI; if nothing was planned, say in one line that it's done.
            """)
        let failed = CIWait.wakeNote([("ocpi", ciRun(5, branch: "main"))])
        XCTAssertTrue(failed.contains("- CI failed on ocpi main — https://github.com/o/r/actions/runs/5"), failed)
        XCTAssertTrue(failed.contains("never force-push"), failed)
        XCTAssertFalse(failed.contains("Carry on"), failed)
    }
}

final class CIGuardTests: XCTestCase {
    /// The session hears the outcome by the commit's message; a failure also says where to look.
    func testSessionNoteSaysHowTheRunEnded() {
        XCTAssertEqual(CIGuard.sessionNote(ciRun(1, branch: "main", conclusion: "success"), commit: "feat: new icon"),
                       "[Meepo] CI passed on main · “feat: new icon” — CI.")
        XCTAssertEqual(CIGuard.sessionNote(ciRun(2, workflow: "Deploy prod", branch: "main"), commit: nil),
                       "[Meepo] Deploy failed on main · abc123 — Deploy prod. See why: https://github.com/o/r/actions/runs/2")
        XCTAssertNil(CIGuard.sessionNote(ciRun(3, conclusion: "cancelled"), commit: "x"), "neither passed nor failed: nothing to say")
        XCTAssertEqual(CIGuard.sessionNote(ciRun(4, branch: "main", conclusion: "success"), commit: "fix: race", repo: "ocpi"),
                       "[Meepo] CI passed on ocpi main · “fix: race” — CI.", "a repo inside the project folder is named")
    }

    /// Someone else's PR or a cron runs against main's head commit: not news about the session's own code.
    func testSessionNoteSkipsRunsNotStartedByTheBranch() {
        for event in ["pull_request", "pull_request_target", "schedule"] {
            var run = ciRun(5, workflow: "PR triage", branch: "main", conclusion: "success")
            run.event = event
            XCTAssertNil(CIGuard.sessionNote(run, commit: "x"), event)
        }
        var deploy = ciRun(6, workflow: "Release Please", branch: "main", conclusion: "success")
        deploy.event = "push"
        XCTAssertNotNil(CIGuard.sessionNote(deploy, commit: "x"), "a push to the branch is still told")
    }

    /// A clone of someone else's public repo gives READ: its CI isn't followed; an unknown answer keeps it.
    func testCanPushFromViewerPermission() {
        for p in ["ADMIN", "MAINTAIN", "WRITE\n"] { XCTAssertTrue(GitHubActions.canPush(permission: p), p) }
        for p in ["READ", "TRIAGE"] { XCTAssertFalse(GitHubActions.canPush(permission: p), p) }
        XCTAssertTrue(GitHubActions.canPush(permission: nil), "gh failed: don't hide CI")
        XCTAssertTrue(GitHubActions.canPush(permission: ""), "gh failed: don't hide CI")
    }

    func testRulesFromTheSpec() {
        XCTAssertEqual(CIGuard.action(for: ciRun(1, conclusion: "success"), fixAttempts: 0, autofix: true), .none)
        XCTAssertEqual(CIGuard.action(for: ciRun(1), fixAttempts: 0, autofix: false), .none)          // notify only
        XCTAssertEqual(CIGuard.action(for: ciRun(1), fixAttempts: 0, autofix: true), .rerun)          // flaky first
        XCTAssertEqual(CIGuard.action(for: ciRun(1, attempt: 2), fixAttempts: 0, autofix: true), .fix)
        XCTAssertEqual(CIGuard.action(for: ciRun(1, attempt: 2), fixAttempts: 3, autofix: true), .giveUp)
        XCTAssertEqual(CIGuard.action(for: ciRun(1, workflow: "Build & Push"), fixAttempts: 0, autofix: true), .reportDeploy)
        XCTAssertTrue(ciRun(1, workflow: "Deploy to prod").isDeploy)
        XCTAssertFalse(ciRun(1, workflow: "CI").isDeploy)
    }

    func testFixPromptCarriesContextAndGuardrails() {
        let run = ciRun(42, branch: "TransactionsService", attempt: 2)
        let prompt = CIGuard.fixPrompt(run, log: "KeyError: 'since'", reviewRequest: GitHubActions(gh: "").reviewRequest)
        XCTAssertTrue(prompt.contains("KeyError: 'since'"))
        XCTAssertTrue(prompt.contains("git checkout -B ci-fix/TransactionsService-42 origin/TransactionsService"))
        XCTAssertTrue(prompt.contains("a PR into TransactionsService with `gh pr create`"))
        XCTAssertTrue(prompt.contains("Never push to main, master"))
        XCTAssertTrue(prompt.contains("never force-push"))

        // GitLab has merge requests, not PRs: a gh command would fail there.
        let gitlab = CIGuard.fixPrompt(run, log: "", reviewRequest: GitLabCI(glab: "").reviewRequest)
        XCTAssertTrue(gitlab.contains("`glab mr create --target-branch TransactionsService`"))
        XCTAssertFalse(gitlab.contains("gh pr"))
    }
}

private final class FakeCI: CIProvider, @unchecked Sendable {
    var runs: [CIRun] = []
    var reruns: [Int64] = []
    var delay: Duration = .zero // how long gh takes per repo
    var calls = 0
    func handles(_ project: Project) -> Bool { true }
    func runs(in path: String) async -> [CIRun] { calls += 1; try? await Task.sleep(for: delay); return runs }
    func failedLog(_ run: CIRun, in path: String) async -> String { "KeyError: 'since'" }
    func rerunFailed(_ run: CIRun, in path: String) async -> Bool { reruns.append(run.id); return true }
    var reviewRequest: String { GitHubActions(gh: "").reviewRequest }
    func pipeline(runs: [CIRun], in path: String) async -> Pipeline? { nil }
    func start(_ step: Pipeline.Step, of pipeline: Pipeline, in path: String) async -> String? { nil }
}

@MainActor
final class CIWatcherTests: XCTestCase {
    private var store: AppStore!
    private var ci: FakeCI!
    private var notices: [String] = []

    override func setUp() async throws {
        let db = try DatabaseQueue()
        try AppDatabase.migrator.migrate(db)
        store = makeIsolatedStore(db: db)
        let repo = try makeTempRepo(remote: "git@github.com:me/app.git")
        try git(["commit", "-q", "--allow-empty", "-m", "init"], in: repo)
        try store.addProject(at: repo)
        ci = FakeCI()
        store.ciProviders = [ci]
        store.onCINotice = { [weak self] title, _ in self?.notices.append(title) }
        store.showsEverything = true // CI is watched only while its panels are shown
    }

    private var projectId: Int64 { store.projects[0].id! }

    /// Hidden (Settings): no CI asked, nothing typed into sessions, no notices.
    func testHiddenCIIsNotWatched() async throws {
        store.showsEverything = false
        await store.refreshCI()
        XCTAssertEqual(ci.calls, 0)
        XCTAssertTrue(notices.isEmpty)
    }

    /// A pass asks every repo at once: one by one, ~4 s of gh each kept a project folder's CI empty for minutes.
    func testReposAreAskedSideBySide() async throws {
        for _ in 1...4 { try store.addProject(at: try makeTempRepo(remote: "git@github.com:me/app.git")) }
        ci.delay = .milliseconds(500)
        ci.runs = [ciRun(1, minutesAgo: 60)]
        let started = ContinuousClock.now
        await store.refreshCI()
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(1500)) // one by one: 5 × 0.5 s = 2.5 s
        XCTAssertEqual(store.projects.compactMap { store.ciRuns[$0.id!] }.count, 5)
    }

    /// SPEC module 9 "done when": a failed CI turns into a fix PR session without the user, or a clear notice why not.
    func testFailureIsRerunThenFixedThenGivenUp() async {
        ci.runs = [ciRun(1, minutesAgo: 60)]
        await store.refreshCI()                                          // launch: history is not acted on
        XCTAssertTrue(ci.reruns.isEmpty && notices.isEmpty && store.sessions.isEmpty)

        store.autofixProjectIds = [projectId]
        ci.runs = [ciRun(2, minutesAgo: 1)]
        await store.refreshCI()
        XCTAssertEqual(ci.reruns, [2])                                   // 1. flaky? rerun once
        await store.refreshCI()
        XCTAssertEqual(ci.reruns, [2])                                   // each failure is handled once

        ci.runs = [ciRun(2, attempt: 2)]
        await store.refreshCI()                                          // 2–3. still red → fix session
        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertEqual(store.sessions[0].worktreeName, "ci-fix-feature-2")
        XCTAssertTrue(store.initialPrompts[store.sessions[0].id!]!.contains("KeyError: 'since'"))

        for id in 3...4 { ci.runs = [ciRun(Int64(id), attempt: 2)]; await store.refreshCI() }
        XCTAssertEqual(store.sessions.count, 3)
        ci.runs = [ciRun(5, attempt: 2)]
        await store.refreshCI()                                          // 4. limit of 3 fixes
        XCTAssertEqual(store.sessions.count, 3)
        XCTAssertEqual(notices.last, "CI still failing — gave up")

        ci.runs = [ciRun(6, conclusion: "success")]
        await store.refreshCI()                                          // green again resets the limit
        ci.runs = [ciRun(7, attempt: 2)]
        await store.refreshCI()
        XCTAssertEqual(store.sessions.count, 4)
    }

    func testWithoutAutofixOnlyNotifiesAndDeploysAreNeverFixed() async {
        await store.refreshCI()
        ci.runs = [ciRun(10), ciRun(11, workflow: "Build & Push", branch: "main")]
        await store.refreshCI()
        XCTAssertTrue(ci.reruns.isEmpty && store.sessions.isEmpty)
        XCTAssertEqual(Set(notices), ["CI failed", "Deploy failed"])

        store.autofixProjectIds = [projectId]
        ci.runs = [ciRun(12, workflow: "Deploy prod", branch: "main", attempt: 2)]
        await store.refreshCI()
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertEqual(notices.last, "Deploy failed")
    }

    /// 2026-12-17: a session that pushed is woken when its CI ends — a failure is the session's to fix, so no rerun
    /// or fix session besides; it isn't also told quietly. Only in Autofix projects, only for `git push`-like commands.
    func testPushWaitsForItsCIAndWakesTheSession() async throws {
        await store.refreshCI()                                          // launch pass
        try store.createSession(projectId: projectId, model: nil, prompt: nil)
        let id = store.sessions[0].id!
        store.modSessionIds = [id]
        func run(_ command: String) {
            store.handleHookEvent(HookPayload(event: "PostToolUse", claudeSessionId: store.sessions[0].claudeSessionId,
                                              toolName: "Bash", toolTarget: command), sessionId: id)
        }
        func inbox() -> [String: [Any]] {
            let reply = store.modRequest("/inbox", sessionId: id, body: Data()) ?? "{}"
            return (try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: [Any]]) ?? [:]
        }

        run("git push")
        XCTAssertNil(store.ciWaits[id], "Autofix off: nothing waits")
        store.autofixProjectIds = [projectId]
        run("git status")
        XCTAssertNil(store.ciWaits[id])
        run("git push origin feature")
        XCTAssertNotNil(store.ciWaits[id])

        ci.runs = [ciRun(30, minutesAgo: 0, status: "in_progress")]
        await store.refreshCI()
        ci.runs = [ciRun(30, minutesAgo: 0)]                             // failed
        await store.refreshCI()
        XCTAssertTrue(ci.reruns.isEmpty && store.sessions.count == 1, "the waiting session fixes it: no rerun, no fix session")
        XCTAssertNotNil(store.ciWaits[id], "one quiet poll: a deploy may still follow")
        XCTAssertEqual(inbox()["notes"]?.count, 0, "not told quietly as well")

        await store.refreshCI()
        XCTAssertNil(store.ciWaits[id])
        let wake = inbox()["wake"] as? [String] ?? []
        XCTAssertEqual(wake.count, 1)
        XCTAssertTrue(wake.first?.contains("- CI failed on feature") == true, wake.first ?? "")
        XCTAssertEqual(inbox()["wake"]?.count, 0, "handed over once")
    }

    func testCardShowsWorstStateOnTheSessionBranch() async throws {
        try store.createSession(projectId: projectId, model: nil, prompt: nil)
        let branch = store.sessions[0].branch!
        ci.runs = [ciRun(20, workflow: "CI", branch: branch, conclusion: "success"),
                   ciRun(21, workflow: "Lint", branch: branch), ciRun(22, branch: "other", conclusion: "success")]
        await store.refreshCI()
        XCTAssertEqual(store.ciState(for: store.sessions[0])?.id, 21)
    }
}

final class PipelineTests: XCTestCase {
    private func run(_ id: Int64, _ workflow: String, event: String, sha: String, branch: String = "master",
                     conclusion: String? = "success", status: String = "completed", minute: Int) -> CIRun {
        CIRun(databaseId: id, workflowName: workflow, headBranch: branch, headSha: sha, status: status, conclusion: conclusion,
              createdAt: Date(timeIntervalSince1970: Double(minute) * 60), attempt: 1, url: "u\(id)", event: event)
    }

    private let workflows = [GitHubActions.Workflow(name: "CI", path: ".github/workflows/ci.yml", state: "active"),
                             GitHubActions.Workflow(name: "Build & Push", path: ".github/workflows/build.yml", state: "active"),
                             GitHubActions.Workflow(name: "Deploy", path: ".github/workflows/deploy.yml", state: "active")]

    /// taxinet, 2026-09-23: CI (push) → Build & Push (workflow_run) on the same sha; Deploy is dispatch-only.
    func testGitHubChainIsTheLatestPushedCommitThenDeploy() throws {
        let runs = [run(1, "CI", event: "push", sha: "old", minute: 0),
                    run(2, "Build & Push", event: "workflow_run", sha: "old", minute: 5),
                    run(3, "CI", event: "push", sha: "new", minute: 10),
                    run(4, "Build & Push", event: "workflow_run", sha: "new", conclusion: nil, status: "in_progress", minute: 15),
                    run(5, "CI", event: "pull_request", sha: "pr", branch: "feat/x", conclusion: "failure", minute: 20)]
        let pipeline = try XCTUnwrap(GitHubActions.pipeline(runs: runs, workflows: workflows, branch: "master"))
        XCTAssertEqual(pipeline.sha, "new")
        XCTAssertEqual(pipeline.steps.map(\.name), ["CI", "Build & Push", "Deploy"])
        XCTAssertEqual(pipeline.steps.map(\.state), [.passed, .running, .manual])
        XCTAssertEqual(pipeline.steps[2].trigger, ".github/workflows/deploy.yml")
        XCTAssertNil(pipeline.steps[1].trigger)                       // "Push" in the name isn't a deploy button
        XCTAssertFalse(pipeline.canStart(pipeline.steps[2]))          // build still running
    }

    func testDeployOpensWhenEverythingBeforePassedAndCanBeRepeated() throws {
        let runs = [run(1, "CI", event: "push", sha: "s", minute: 0),
                    run(2, "Build & Push", event: "workflow_run", sha: "s", minute: 5),
                    run(3, "Deploy", event: "workflow_dispatch", sha: "s", minute: 9)]
        let pipeline = try XCTUnwrap(GitHubActions.pipeline(runs: runs, workflows: workflows, branch: "master"))
        XCTAssertEqual(pipeline.steps.map(\.state), [.passed, .passed, .passed])
        XCTAssertTrue(pipeline.canStart(pipeline.steps[2]))

        let red = [run(1, "CI", event: "push", sha: "t", conclusion: "failure", minute: 20),
                   run(2, "Build & Push", event: "workflow_run", sha: "t", conclusion: "skipped", minute: 21)]
        let blocked = try XCTUnwrap(GitHubActions.pipeline(runs: red, workflows: workflows, branch: "master"))
        XCTAssertEqual(blocked.steps.map(\.state), [.failed, .skipped, .manual])
        XCTAssertFalse(blocked.canStart(blocked.steps[2]))
    }

    /// career-ops, 2026-10: every fork PR starts pull_request_target runs that GitHub reports as main @ main's sha.
    func testOnlyRunsTheBranchStartedAreBranchRuns() {
        for event in ["push", "workflow_run", "workflow_dispatch"] {
            XCTAssertTrue(run(1, "CI", event: event, sha: "s", minute: 0).isBranchRun, event)
        }
        var old = run(1, "CI", event: "push", sha: "s", minute: 0)
        old.event = nil
        XCTAssertTrue(old.isBranchRun)
        for event in ["pull_request_target", "pull_request", "schedule"] {
            XCTAssertFalse(run(1, "PR triage", event: event, sha: "s", minute: 0).isBranchRun, event)
        }
    }

    /// alva-backend's .gitlab-ci.yml: build → test (test + lint) → release → deploy (manual on master).
    func testGitLabStagesInOrderWithManualDeploy() {
        func job(_ id: Int64, _ name: String, _ stage: String, _ status: String, allowFailure: Bool = false) -> GitLabCI.APIJob {
            GitLabCI.APIJob(id: id, name: name, stage: stage, status: status, web_url: "j\(id)", allow_failure: allowFailure)
        }
        let jobs = [job(15, "deploy", "deploy", "manual"), job(14, "release", "release", "success"),
                    job(13, "lint", "test", "failed", allowFailure: true), job(12, "test", "test", "success"),
                    job(11, "build", "build", "success")]
        let steps = GitLabCI.steps(jobs, url: "p")
        XCTAssertEqual(steps.map(\.name), ["build", "test", "release", "deploy"])
        XCTAssertEqual(steps.map(\.state), [.passed, .passed, .passed, .manual])
        XCTAssertEqual(steps[3].trigger, "15")
        XCTAssertTrue(Pipeline(branch: "master", sha: "s", steps: steps).canStart(steps[3]))

        let running = GitLabCI.steps([job(22, "test", "test", "created"), job(21, "build", "build", "running")], url: "p")
        XCTAssertEqual(running.map(\.state), [.running, .pending])
    }

    /// alva-backend, 2026-09-23: every job failed with ci_quota_exceeded — nothing ran, so nothing to fix.
    func testOutOfCIMinutesIsReportedNeverRerunOrFixed() {
        var quota = CIRun(databaseId: 1, workflowName: "Pipeline", headBranch: "feature", headSha: "s", status: "completed",
                          conclusion: "failure", createdAt: .now, attempt: 2, url: "u", failureReason: "ci_quota_exceeded")
        XCTAssertEqual(CIGuard.action(for: quota, fixAttempts: 0, autofix: true), .reportInfra)
        quota.failureReason = "script_failure"
        XCTAssertEqual(CIGuard.action(for: quota, fixAttempts: 0, autofix: true), .fix)
    }

    func testGitLabPipelineDatesWithMilliseconds() throws {
        let json = #"[{"id":7,"sha":"abc","ref":"master","status":"manual","source":"push","created_at":"2026-09-23T14:30:54.123Z","web_url":"w"}]"#
        let run = try XCTUnwrap(GitLabCI.decoder.decode([GitLabCI.APIPipeline].self, from: Data(json.utf8)).first?.run)
        XCTAssertFalse(run.failed || run.isRunning)                    // waiting for a manual deploy isn't a failure
        XCTAssertEqual(run.headBranch, "master")
    }
}
