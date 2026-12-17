import Foundation

/// A workflow run as `gh run list --json` returns it.
struct CIRun: Decodable, Equatable, Identifiable {
    let databaseId: Int64
    let workflowName: String
    let headBranch: String
    let headSha: String
    let status: String
    let conclusion: String?
    let createdAt: Date
    let attempt: Int
    let url: String
    /// What started it: push, pull_request, workflow_run, workflow_dispatch, schedule.
    var event: String?
    /// GitLab's job `failure_reason` (script_failure, ci_quota_exceeded, …); GitHub doesn't give one.
    var failureReason: String?
    /// When it really began (a rerun starts again) and last changed — its end once completed.
    var startedAt: Date?
    var updatedAt: Date?
    var id: Int64 { databaseId }

    var isRunning: Bool { status != "completed" }
    var failed: Bool { status == "completed" && (conclusion == "failure" || conclusion == "timed_out") }
    var succeeded: Bool { status == "completed" && conclusion == "success" }
    /// Deploy-like workflows are never fixed automatically (SPEC module 9), only reported.
    var isDeploy: Bool {
        workflowName.range(of: #"(?i)deploy|release|publish|push|\bcd\b"#, options: .regularExpression) != nil
    }
    /// Started by the branch itself; a pull_request(_target) or schedule run only reports the branch it ran against.
    var isBranchRun: Bool { ["push", "workflow_run", "workflow_dispatch"].contains(event ?? "push") }
    var key: String { "\(workflowName)|\(headBranch)" }
    /// This attempt of this run: what's handled once (a rerun is a new attempt).
    var attemptKey: String { "\(databaseId)#\(attempt)" }
    /// Failed before running the code (no CI minutes, no runner…): rerunning or fixing code won't help.
    var isInfraFailure: Bool {
        failed && ["ci_quota_exceeded", "no_matching_runner", "runner_system_failure", "runner_unsupported",
                   "stuck_or_timeout_failure", "scheduler_failure", "api_failure", "builds_disabled", "user_blocked"]
            .contains(failureReason ?? "")
    }
}

/// CI behind an interface: GitHub Actions via `gh` first; GitLab CI etc. can implement the same (SPEC module 9).
protocol CIProvider: Sendable {
    func handles(_ project: Project) -> Bool
    func runs(in path: String) async -> [CIRun]
    func failedLog(_ run: CIRun, in path: String) async -> String
    func rerunFailed(_ run: CIRun, in path: String) async -> Bool
    /// How a fix session opens its review request: a PR on GitHub, a merge request on GitLab.
    var reviewRequest: String { get }
    /// The default branch's latest commit as a chain of steps; `runs` are this poll's `runs(in:)`.
    func pipeline(runs: [CIRun], in path: String) async -> Pipeline?
    /// Starts a manual step (deploy). Returns an error message, nil on success.
    func start(_ step: Pipeline.Step, of pipeline: Pipeline, in path: String) async -> String?
    /// The user can push to the repo: its CI is theirs. A clone of someone else's repo (an upstream tool) runs CI on
    /// every maintainer push and bot dispatch — not news for them.
    func canPush(in path: String) async -> Bool
}

extension CIProvider {
    func canPush(in path: String) async -> Bool { true }
}

/// One commit on the default branch going through CI → build → deploy (GitHub workflows or GitLab stages).
struct Pipeline: Equatable {
    struct Step: Equatable, Identifiable {
        enum State: Equatable { case passed, failed, running, pending, skipped, manual }
        let name: String
        let state: State
        var url: String?
        /// What `start` launches: a workflow file (GitHub) or a manual job id (GitLab); nil = can't be started.
        var trigger: String?
        var started: Date?
        /// Nil while it runs.
        var finished: Date?
        var id: String { name }

        /// What a step does, in plain words, from its usual names; nil when the name says nothing known.
        static func purpose(of name: String) -> String? {
            let rules: [(String, String)] = [
                (#"(?i)deploy|release|publish|prod|\bcd\b"#, "puts it live"),
                (#"(?i)build|push|image|docker|package|bundle"#, "builds the app"),
                (#"(?i)\bci\b|test|check|lint|verify|spec"#, "checks the code: tests and linters"),
            ]
            return rules.first { name.range(of: $0.0, options: .regularExpression) != nil }?.1
        }
    }

    let branch: String
    let sha: String
    let steps: [Step]
    /// The commit's subject, from local git (people know commits by their message, not their hash).
    var title: String?

    /// `pipeline` with its commit's subject filled in; the hash stays when git doesn't have the commit.
    static func titled(_ pipeline: Pipeline?, in path: String) async -> Pipeline? {
        guard var pipeline else { return nil }
        let sha = pipeline.sha
        pipeline.title = await Task.detached { GitService.output(["log", "-1", "--format=%s", sha], in: path) }.value
        return pipeline
    }

    /// "feat: new icon" — or the short hash when the subject isn't known.
    var commitLabel: String { Self.commitLabel(title: title, sha: sha) }
    static func commitLabel(title: String?, sha: String) -> String { title.map { "“\($0)”" } ?? String(sha.prefix(7)) }
    /// For confirmations: "main · “feat: new icon” (d486833)".
    var commitDetail: String { "\(branch) · \(commitLabel) (\(sha.prefix(7)))" }
    /// The tooltip: "main @ d486833 — feat: new icon".
    var commitHelp: String { "\(branch) @ \(sha.prefix(7))" + (title.map { " — " + $0 } ?? "") }

    /// One sentence for "where is it now, and is it waiting for me?".
    var summary: (text: String, needsYou: Bool) {
        if let failed = steps.first(where: { $0.state == .failed }) {
            return ("\(failed.name) failed — see why, or let Claude fix it.", true)
        }
        if let running = steps.first(where: { $0.state == .running }) {
            let number = (steps.firstIndex(of: running) ?? 0) + 1
            return ("\(running.name) is running — step \(number) of \(steps.count).", false)
        }
        if let ready = steps.first(where: { $0.state == .manual && canStart($0) }) {
            return ("Ready: press Run when you want \(ready.name) for \(commitLabel).", true)
        }
        if let gate = steps.first(where: { $0.state == .manual && $0.trigger == nil }) {
            return ("\(gate.name) waits for someone's approval on the CI's site.", true)
        }
        if let pending = steps.first(where: { $0.state == .pending }) { return ("\(pending.name) is about to start.", false) }
        if steps.isEmpty { return ("No steps yet for \(commitLabel).", false) }
        return ("All steps done for \(commitLabel).", false)
    }

    /// A step is working right now (a stage queued behind a manual gate can wait for days, so it doesn't count).
    var isRunning: Bool { steps.contains { $0.state == .running } }

    /// A manual step may start once every step before it passed or was skipped.
    func canStart(_ step: Step) -> Bool {
        guard step.trigger != nil, let index = steps.firstIndex(of: step) else { return false }
        return steps[..<index].allSatisfy { $0.state == .passed || $0.state == .skipped }
    }
}

struct GitHubActions: CIProvider {
    /// `gh` from the user's login shell PATH (GUI apps don't see Homebrew's bin).
    let gh: String

    func handles(_ project: Project) -> Bool { project.remote?.contains("github.com") == true }

    var reviewRequest: String { "a PR into %@ with `gh pr create`" }

    /// Unknown (offline, no gh auth) counts as yes: CI isn't hidden on a hiccup.
    func canPush(in path: String) async -> Bool {
        let data = await CLI.run(gh, ["repo", "view", "--json", "viewerPermission", "--jq", ".viewerPermission"], in: path)
        return Self.canPush(permission: data.map { String(decoding: $0, as: UTF8.self) })
    }

    /// `viewerPermission`: ADMIN, MAINTAIN, WRITE push; TRIAGE, READ (a public repo) don't.
    static func canPush(permission: String?) -> Bool {
        guard let permission = permission?.trimmingCharacters(in: .whitespacesAndNewlines), !permission.isEmpty else { return true }
        return ["ADMIN", "MAINTAIN", "WRITE"].contains(permission)
    }

    static let runFields = "databaseId,workflowName,headBranch,headSha,status,conclusion,createdAt,startedAt,updatedAt,attempt,url,event"

    func runs(in path: String) async -> [CIRun] {
        guard let data = await CLI.run(gh, ["run", "list", "-L", "30", "--json", Self.runFields], in: path) else { return [] }
        return (try? Self.decoder.decode([CIRun].self, from: data)) ?? []
    }

    func failedLog(_ run: CIRun, in path: String) async -> String {
        guard let data = await CLI.run(gh, ["run", "view", String(run.databaseId), "--log-failed"], in: path) else { return "" }
        return CILog.trim(String(decoding: data, as: UTF8.self))
    }

    func rerunFailed(_ run: CIRun, in path: String) async -> Bool {
        await CLI.run(gh, ["run", "rerun", String(run.databaseId), "--failed"], in: path) != nil
    }

    func pipeline(runs: [CIRun], in path: String) async -> Pipeline? {
        guard let branchData = await CLI.run(gh, ["repo", "view", "--json", "defaultBranchRef", "-q", ".defaultBranchRef.name"], in: path),
              let workflowData = await CLI.run(gh, ["workflow", "list", "--json", "name,path,state"], in: path) else { return nil }
        let workflows = (try? JSONDecoder().decode([Workflow].self, from: workflowData)) ?? []
        let branch = String(decoding: branchData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.pipeline(runs: runs, workflows: workflows.filter { $0.state == "active" }, branch: branch)
    }

    func start(_ step: Pipeline.Step, of pipeline: Pipeline, in path: String) async -> String? {
        guard let workflow = step.trigger else { return "Nothing to start" }
        return await CLI.run(gh, ["workflow", "run", workflow, "--ref", pipeline.branch], in: path) == nil
            ? "gh workflow run \(workflow) failed" : nil
    }

    struct Workflow: Decodable { let name, path, state: String }

    /// Workflows on the branch's latest commit in start order (CI → Build → …), then deploy workflows
    /// not yet run on it as manual steps. Pull requests and schedules aren't part of the chain.
    static func pipeline(runs: [CIRun], workflows: [Workflow], branch: String) -> Pipeline? {
        let chain = runs.filter { $0.headBranch == branch && $0.isBranchRun }
        guard let head = (chain.filter { $0.event == "push" }.max { $0.createdAt < $1.createdAt }
                          ?? chain.max { $0.createdAt < $1.createdAt }) else { return nil }
        var latest: [String: CIRun] = [:]
        for run in chain where run.headSha == head.headSha && (latest[run.workflowName]?.createdAt ?? .distantPast) < run.createdAt {
            latest[run.workflowName] = run
        }
        let deploys = workflows.filter { $0.name.range(of: #"(?i)deploy|release|\bcd\b"#, options: .regularExpression) != nil }
        var steps = latest.values.sorted { $0.createdAt < $1.createdAt }.map { run in
            Pipeline.Step(name: run.workflowName, state: state(of: run), url: run.url,
                          trigger: deploys.first { $0.name == run.workflowName }?.path,
                          started: run.startedAt ?? run.createdAt, finished: run.isRunning ? nil : run.updatedAt)
        }
        for deploy in deploys where latest[deploy.name] == nil {
            steps.append(Pipeline.Step(name: deploy.name, state: .manual, trigger: deploy.path))
        }
        return Pipeline(branch: branch, sha: head.headSha, steps: steps)
    }

    private static func state(of run: CIRun) -> Pipeline.Step.State {
        if run.status == "waiting" { return .manual }            // an environment waiting for someone's approval
        if ["queued", "requested", "pending"].contains(run.status) { return .pending }
        if run.isRunning { return .running }
        if run.succeeded { return .passed }
        if run.conclusion == "skipped" || run.conclusion == "neutral" { return .skipped }
        return .failed
    }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// Runs a CLI (`gh`, `glab`) in the project folder; stdout on exit 0, nil otherwise.
enum CLI {
    static func run(_ executable: String, _ args: [String], in path: String) async -> Data? {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(filePath: executable)
            process.arguments = args
            process.currentDirectoryURL = URL(filePath: path)
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitForExit()
            return process.terminationStatus == 0 ? data : nil
        }.value
    }
}

/// GitLab CI via the user's `glab` (`glab auth login` once); `:fullpath` is the repo of the project folder.
struct GitLabCI: CIProvider {
    let glab: String

    func handles(_ project: Project) -> Bool { project.remote?.contains("gitlab") == true }

    var reviewRequest: String { "a merge request into %@ with `glab mr create --target-branch %@`" }

    func runs(in path: String) async -> [CIRun] {
        guard let data = await api(["projects/:fullpath/pipelines?per_page=30"], in: path),
              let pipelines = try? Self.decoder.decode([APIPipeline].self, from: data) else { return [] }
        var runs = pipelines.map(\.run)
        // Only the newest pipeline per branch is shown and acted on; ask why those failed.
        var seen: Set<String> = []
        for index in runs.indices where seen.insert(runs[index].headBranch).inserted && runs[index].failed {
            if let jobs = await api(["projects/:fullpath/pipelines/\(runs[index].databaseId)/jobs?scope[]=failed"], in: path),
               let failed = try? Self.decoder.decode([APIJob].self, from: jobs) {
                runs[index].failureReason = failed.lazy.compactMap(\.failure_reason).first
            }
        }
        return runs
    }

    func failedLog(_ run: CIRun, in path: String) async -> String {
        guard let data = await api(["projects/:fullpath/pipelines/\(run.databaseId)/jobs?scope[]=failed"], in: path),
              let jobs = try? Self.decoder.decode([APIJob].self, from: data) else { return "" }
        var log = ""
        for job in jobs {
            // Jobs that never ran (e.g. ci_quota_exceeded) have an empty trace; the reason is all there is.
            if let reason = job.failure_reason { log += "\(job.name)\tfailure_reason: \(reason)\n" }
            if let trace = await api(["projects/:fullpath/jobs/\(job.id)/trace"], in: path) {
                log += "\(job.name)\t" + String(decoding: trace, as: UTF8.self) + "\n"
            }
        }
        return CILog.trim(log)
    }

    func rerunFailed(_ run: CIRun, in path: String) async -> Bool {
        await api(["-X", "POST", "projects/:fullpath/pipelines/\(run.databaseId)/retry"], in: path) != nil
    }

    func pipeline(runs: [CIRun], in path: String) async -> Pipeline? {
        guard let projectData = await api(["projects/:fullpath"], in: path),
              let branch = (try? JSONDecoder().decode(APIProject.self, from: projectData))?.default_branch,
              let head = runs.filter({ $0.headBranch == branch }).max(by: { $0.createdAt < $1.createdAt }),
              let data = await api(["projects/:fullpath/pipelines/\(head.databaseId)/jobs?per_page=100"], in: path),
              let jobs = try? Self.decoder.decode([APIJob].self, from: data) else { return nil }
        return Pipeline(branch: branch, sha: head.headSha, steps: Self.steps(jobs, url: head.url))
    }

    func start(_ step: Pipeline.Step, of pipeline: Pipeline, in path: String) async -> String? {
        guard let job = step.trigger else { return "Nothing to start" }
        return await api(["-X", "POST", "projects/:fullpath/jobs/\(job)/play"], in: path) == nil ? "glab: couldn't start job \(job)" : nil
    }

    private func api(_ args: [String], in path: String) async -> Data? { await CLI.run(glab, ["api"] + args, in: path) }

    /// One step per stage, in pipeline order (earlier stages get lower job ids).
    /// A stage is failed if a job that must pass failed, busy while any job is, manual if it waits for a click.
    static func steps(_ jobs: [APIJob], url: String) -> [Pipeline.Step] {
        let stages = Dictionary(grouping: jobs, by: \.stage).sorted { $0.value.map(\.id).min()! < $1.value.map(\.id).min()! }
        return stages.map { stage, jobs in
            let statuses = Set(jobs.filter { !($0.allow_failure ?? false) || $0.status != "failed" }.map(\.status))
            let manual = jobs.first { $0.status == "manual" }
            let state: Pipeline.Step.State =
                !statuses.isDisjoint(with: ["failed", "canceled"]) ? .failed
                : !statuses.isDisjoint(with: ["running", "pending", "preparing", "waiting_for_resource"]) ? .running
                : !statuses.isDisjoint(with: ["created", "scheduled"]) ? .pending
                : manual != nil ? .manual
                : !statuses.isEmpty && statuses.subtracting(["skipped"]).isEmpty ? .skipped
                : .passed
            let ends = jobs.map(\.finished_at)
            return Pipeline.Step(name: stage, state: state, url: jobs.count == 1 ? jobs[0].web_url : url,
                                 trigger: manual.map { String($0.id) }, started: jobs.compactMap(\.started_at).min(),
                                 finished: ends.contains { $0 == nil } ? nil : ends.compactMap { $0 }.max())
        }
    }

    struct APIProject: Decodable { let default_branch: String? }

    struct APIJob: Decodable {
        let id: Int64
        let name: String
        let stage: String
        let status: String
        let web_url: String
        let allow_failure: Bool?
        var failure_reason: String?
        var started_at: Date?
        var finished_at: Date?
    }

    struct APIPipeline: Decodable {
        let id: Int64
        let sha: String
        let ref: String
        let status: String
        let source: String?
        let created_at: Date
        let web_url: String

        /// Pipeline as a CIRun, so notifications and autofix work the same as on GitHub.
        var run: CIRun {
            let done = ["success", "failed", "canceled", "skipped", "manual"].contains(status)
            let conclusion = ["success": "success", "failed": "failure", "canceled": "cancelled",
                              "skipped": "skipped", "manual": "action_required"][status]
            return CIRun(databaseId: id, workflowName: "Pipeline", headBranch: ref, headSha: sha,
                         status: done ? "completed" : status, conclusion: conclusion, createdAt: created_at,
                         attempt: 1, url: web_url, event: source)
        }
    }

    /// GitLab dates carry milliseconds ("2026-09-23T14:30:54.123Z"), which plain `.iso8601` rejects.
    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: text))
        }
        return decoder
    }()
}

/// Cuts a failed job log down to what explains the failure (SPEC §3: save tokens).
/// `gh --log-failed` returns the whole job (every step labelled "UNKNOWN STEP"): a real one was 686 KB.
enum CILog {
    static func trim(_ raw: String, limit: Int = 12_000) -> String {
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            String(line.split(separator: "\t", maxSplits: 2).last ?? "")
                .replacingOccurrences(of: #"^\d{4}-\d\d-\d\dT[\d:.]+Z "#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\x1B\[[0-9;]*m|\[\d+(;\d+)*m"#, with: "", options: .regularExpression)
        }
        // The failed step: the last "Run …" group before the first ##[error].
        guard let error = lines.firstIndex(where: { $0.contains("##[error]") }) else { return tail(lines, limit: limit) }
        let start = lines[..<error].lastIndex { $0.hasPrefix("##[group]Run ") } ?? 0
        let step = Array(lines[start...error])

        // Test runners' own failure markers (Django, pytest, Go, Jest, panics). A plain Traceback only counts
        // when none of these exist: logged-and-caught exceptions are noise.
        let strong = #"^(FAIL|ERROR): |^FAILED |^_{3,} .* _{3,}$|^E {2,}|--- FAIL|✕|panic:|short test summary info"#
        var marks = step.indices.filter { step[$0].range(of: strong, options: .regularExpression) != nil }
        if marks.isEmpty { marks = step.indices.filter { step[$0].contains("Traceback") || step[$0].contains("Error:") } }

        var keep = Set(0..<min(2, step.count))                     // which command failed
        keep.formUnion(max(0, step.count - 15)..<step.count)       // runner summary, exit code
        var seenBlocks = Set<String>()
        for mark in marks {
            // A failure block runs until the runner's next separator, at most 40 lines. Django puts a
            // separator right under "ERROR: test_x" before the traceback, so the first two lines don't end it.
            var end = mark + 1
            while end < step.count, end - mark < 40,
                  end - mark <= 2 || step[end].range(of: #"^(=|-|_){10,}$"#, options: .regularExpression) == nil { end += 1 }
            let block = step[mark..<end].joined(separator: "\n")
            if seenBlocks.insert(block).inserted { keep.formUnion(mark..<end) }
        }

        var out: [String] = []
        var previous = -2
        for index in keep.sorted() {
            if index != previous + 1 { out.append("…") }
            out.append(String(step[index].prefix(400)))
            previous = index
        }
        let text = out.joined(separator: "\n")
        return text.count <= limit ? text : String(text.prefix(limit)) + "\n… (trimmed)"
    }

    private static func tail(_ lines: [String], limit: Int) -> String {
        String(lines.suffix(80).joined(separator: "\n").suffix(limit))
    }
}

/// What the guard does about one run (SPEC module 9: rerun once, then fix, at most N attempts, deploys only notify).
enum CIAction: Equatable {
    case none, rerun, fix, giveUp, reportDeploy, reportInfra
}

enum CIGuard {
    static let maxFixAttempts = 3

    static func action(for run: CIRun, fixAttempts: Int, autofix: Bool) -> CIAction {
        guard run.failed else { return .none }
        if run.isInfraFailure { return .reportInfra }
        if run.isDeploy { return .reportDeploy }
        guard autofix else { return .none }
        if run.attempt < 2 { return .rerun }                  // flaky? try once more first
        return fixAttempts < maxFixAttempts ? .fix : .giveUp
    }

    /// What a session on the run's branch hears when the run ends — Meepo's mod puts it in the conversation:
    /// "[Meepo] CI passed on main · “feat: x” — Build"; `repo` names one inside a project folder ("on ocpi main").
    /// Nil while it runs, when it ended otherwise (cancelled…), or when the branch didn't start it: someone's PR
    /// or a cron runs against the branch's head commit, again and again, with nothing new about the session's code.
    static func sessionNote(_ run: CIRun, commit: String?, repo: String? = nil) -> String? {
        guard run.isBranchRun, let outcome = run.succeeded ? "passed" : run.failed ? "failed" : nil else { return nil }
        let what = Pipeline.commitLabel(title: commit, sha: run.headSha)
        let why = run.failed ? " See why: \(run.url)" : ""
        let on = repo.map { "\($0) \(run.headBranch)" } ?? run.headBranch
        return "[Meepo] \(run.isDeploy ? "Deploy" : "CI") \(outcome) on \(on) · \(what) — \(run.workflowName).\(why)"
    }

    /// The notification for a failure Meepo leaves to the user; nil for one it acts on (rerun, fix, give up) or
    /// a run that didn't fail. `serverLogs`: the project reads its servers' logs; `canFix`: it has a FIX button.
    static func notice(_ action: CIAction, for run: CIRun, label: String, serverLogs: Bool = false,
                       canFix: Bool = true) -> (title: String, body: String)? {
        switch action {
        case .reportInfra: ("CI didn't run", "\(label): \(run.failureReason ?? "") — not a code failure")
        case .reportDeploy: ("Deploy failed", "\(label): \(run.workflowName) — not fixed automatically"
                                + (serverLogs ? " — Get server logs in the CI tab" : ""))
        case .none: run.failed ? ("CI failed", "\(label): \(run.workflowName)" + (canFix ? " — FIX in the CI tab" : "")) : nil
        case .rerun, .fix, .giveUp: nil
        }
    }

    /// The fix session's first message: context in, guardrails on (never main/master, never force).
    static func fixPrompt(_ run: CIRun, log: String, reviewRequest: String) -> String {
        let branch = "ci-fix/\(run.headBranch)-\(run.databaseId)"
        return """
            CI failed and needs a fix.
            Workflow: \(run.workflowName)
            Branch: \(run.headBranch)
            Commit: \(run.headSha)
            Run: \(run.url)

            Log of the failed step (trimmed):
            ```
            \(log)
            ```

            Fix only what makes CI fail:
            1. git fetch origin \(run.headBranch) && git checkout -B \(branch) origin/\(run.headBranch)
            2. Reproduce locally if you can, fix, run the relevant tests.
            3. Commit, push \(branch), and open \(reviewRequest.replacingOccurrences(of: "%@", with: run.headBranch)).
            Never push to main, master or \(run.headBranch) directly, never force-push. If it isn't fixable from code \
            (secrets, infrastructure, flaky service), stop and explain why.
            """
    }
}

/// A session's push or merge waiting for the CI it started (2026-12-17): the session is woken when that ends, instead
/// of the person typing "ok, waiting for the deploy" and asking again later. On in Autofix projects.
struct CIWait: Equatable {
    /// When the push ran. Matched by time, not by commit: a merge starts CI on a commit the session never had.
    let since: Date
    /// Polls in a row with the push's runs all ended: a deploy started by `workflow_run` follows CI a moment later.
    private(set) var quietPolls = 0

    init(since: Date = .now) { self.since = since }

    /// No run within this long: the repo has no CI for it, stop waiting.
    static let timeout: TimeInterval = 45 * 60
    /// A run created a little before the push ended is still its own (gh's and the Mac's clocks differ).
    static let skew: TimeInterval = 30

    /// A command that starts CI: `git push` (not `--dry-run`), `gh pr merge`, `glab mr merge`.
    static func startsCI(_ command: String) -> Bool {
        let starts = #"(^|[;&|(\s])(git(\s+-C\s+\S+)?\s+push|gh\s+pr\s+merge|glab\s+mr\s+merge)\b"#
        return command.range(of: starts, options: .regularExpression) != nil && !command.contains("--dry-run")
    }

    /// Of a repo's latest runs, the ones the push started: by the branch itself, created since.
    func started(_ runs: [CIRun]) -> [CIRun] {
        runs.filter { $0.isBranchRun && $0.createdAt >= since.addingTimeInterval(-Self.skew) }
    }

    /// One CI poll with the push's runs: true once they've all ended on two polls in a row.
    mutating func isDone(_ started: [CIRun]) -> Bool {
        guard !started.isEmpty, !started.contains(where: \.isRunning) else { quietPolls = 0; return false }
        quietPolls += 1
        return quietPolls >= 2
    }

    func isExpired(now: Date = .now) -> Bool { now.timeIntervalSince(since) > Self.timeout }

    /// The prompt that wakes the session: how each run ended, and what to do. `repo` names one inside a project
    /// folder. A failure is the session's to look into — it knows what it pushed — without force or redeploying alone.
    static func wakeNote(_ runs: [(repo: String?, run: CIRun)]) -> String {
        let lines = runs.sorted { $0.run.createdAt < $1.run.createdAt }.map { repo, run in
            let outcome = run.succeeded ? "passed" : run.isInfraFailure ? "didn't run (\(run.failureReason ?? ""))"
                : run.failed ? "failed" : run.conclusion ?? run.status
            let on = repo.map { "\($0) \(run.headBranch)" } ?? run.headBranch
            return "- \(run.workflowName) \(outcome) on \(on)" + (run.failed ? " — \(run.url)" : "")
        }
        let failed = runs.contains { $0.run.failed }
        return "[Meepo] CI of your push ended:\n" + lines.joined(separator: "\n") + "\n\n" + (failed
            ? "Find out why from the failed log (`gh run view <id> --log-failed` or the link) and fix it. If it never ran the code "
              + "(no runner, quota), only tell the person. Push the fix only if pushing this work was already asked of you, "
              + "never force-push, and ask before starting a deploy again."
            : "Carry on with what you planned after CI; if nothing was planned, say in one line that it's done.")
    }
}
