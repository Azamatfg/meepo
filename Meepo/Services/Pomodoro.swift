import Foundation
import GRDB
import Observation

/// The pomodoro plan and where it stands: focus, a short break, and a long one after every fourth focus.
/// A break never starts by itself: the focus counts on past its end until the user says the work is done.
/// It has no clock of its own — every change takes the time it happens at — and keeps the moment a phase ends,
/// not a count of seconds, so a sleeping Mac or a restarted meepo doesn't stretch it.
struct Pomodoro: Codable, Equatable {
    enum Phase: String, Codable {
        case focus, shortBreak, longBreak

        var title: String {
            switch self {
            case .focus: "Focus"
            case .shortBreak: "Break"
            case .longBreak: "Long break"
            }
        }
    }

    /// Minutes.
    struct Lengths: Codable, Equatable {
        var focus = 25
        var shortBreak = 5
        var longBreak = 15

        func seconds(of phase: Phase) -> TimeInterval {
            switch phase {
            case .focus: TimeInterval(focus * 60)
            case .shortBreak: TimeInterval(shortBreak * 60)
            case .longBreak: TimeInterval(longBreak * 60)
            }
        }
    }

    /// A phase that ran to its end; focus ones go to history.
    struct Finished: Equatable {
        var phase: Phase
        var startedAt: Date
        var seconds: Int
    }

    static let focusesPerLongBreak = 4

    var lengths = Lengths()
    private(set) var phase = Phase.focus
    /// Running: when the phase ends.
    private(set) var endsAt: Date?
    /// Paused: what was left.
    private(set) var pausedWith: TimeInterval?
    private(set) var startedAt: Date?
    /// Focuses that ran to the end, to know when the long break comes.
    private(set) var focusesDone = 0

    /// The focus ran out and the work went on: when it ran out. The time since is shown, counting up.
    private(set) var overtimeSince: Date?

    var isRunning: Bool { endsAt != nil }
    var isPaused: Bool { pausedWith != nil }
    var isOvertime: Bool { overtimeSince != nil }
    var isIdle: Bool { !isRunning && !isPaused && !isOvertime }
    /// The break the focus just done has earned.
    var nextBreak: Phase { focusesDone > 0 && focusesDone % Self.focusesPerLongBreak == 0 ? .longBreak : .shortBreak }

    func overtime(at now: Date) -> TimeInterval {
        overtimeSince.map { max(0, now.timeIntervalSince($0)) } ?? 0
    }

    func remaining(at now: Date) -> TimeInterval {
        endsAt.map { max(0, $0.timeIntervalSince(now)) } ?? pausedWith ?? lengths.seconds(of: phase)
    }

    /// Starts the phase, or goes on from a pause.
    mutating func start(at now: Date) {
        guard !isRunning, !isOvertime else { return }
        if pausedWith == nil { startedAt = now }
        endsAt = now.addingTimeInterval(pausedWith ?? lengths.seconds(of: phase))
        pausedWith = nil
    }

    mutating func pause(at now: Date) {
        guard let endsAt else { return }
        pausedWith = max(0, endsAt.timeIntervalSince(now))
        self.endsAt = nil
    }

    /// Back to a focus not started; a focus cut short isn't counted.
    mutating func stop() {
        (phase, endsAt, pausedWith, startedAt, overtimeSince) = (.focus, nil, nil, nil, nil)
    }

    /// The work that outlasted its focus is over: the break starts now.
    mutating func finish(at now: Date) {
        guard isOvertime else { return }
        (phase, overtimeSince, startedAt) = (nextBreak, nil, now)
        endsAt = now.addingTimeInterval(lengths.seconds(of: phase))
    }

    /// The break ends now and the next focus starts.
    mutating func skipBreak(at now: Date) {
        guard phase != .focus else { return }
        stop()
        start(at: now)
    }

    /// Ends the phase if it is over by `now`. A focus that ran out rarely ends the work: it is counted and goes
    /// on as overtime until the user finishes, and only then the break starts. The next focus waits for them too.
    mutating func advance(to now: Date) -> [Finished] {
        guard let end = endsAt, end <= now else { return [] }
        let seconds = lengths.seconds(of: phase)
        let finished = Finished(phase: phase, startedAt: startedAt ?? end.addingTimeInterval(-seconds), seconds: Int(seconds))
        if phase == .focus {
            focusesDone += 1
            (endsAt, overtimeSince) = (nil, end)
        } else {
            stop()
        }
        return [finished]
    }
}

/// A focus that ran to its end.
struct PomodoroRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "pomodoro"

    var startedAt: Date
    var seconds: Int
}

/// The pomodoro as the app runs it: the clock, the sound, the history, and its state kept across launches.
@MainActor
@Observable
final class PomodoroTimer {
    private static let stateKey = "pomodoro"
    private static let soundKey = "pomodoroSound"
    private static let volumeKey = "pomodoroVolume"

    private(set) var state: Pomodoro
    /// Moves once a second while a phase runs, for the views that show the time left.
    private(set) var now = Date.now
    private(set) var doneToday = 0
    var sound: FocusSound.Kind {
        didSet {
            defaults.set(sound.rawValue, forKey: Self.soundKey)
            applySound()
        }
    }
    /// 0…1.
    var volume: Double {
        didSet {
            defaults.set(volume, forKey: Self.volumeKey)
            player?.volume = volume
        }
    }
    /// The speaker; nil in tests and the demo, which stay silent.
    @ObservationIgnored var player: FocusSound? {
        didSet { applySound() }
    }
    /// The phase, its end or today's count changed: the widget shows them.
    @ObservationIgnored var onChange: (() -> Void)?
    /// A phase ended while meepo was running: title and text for a notification.
    @ObservationIgnored var onPhaseEnd: ((String, String) -> Void)?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    private let db: DatabaseQueue
    private let defaults: UserDefaults

    init(db: DatabaseQueue, defaults: UserDefaults, now: Date = .now) {
        self.db = db
        self.defaults = defaults
        state = defaults.data(forKey: Self.stateKey).flatMap { try? JSONDecoder().decode(Pomodoro.self, from: $0) } ?? Pomodoro()
        sound = defaults.string(forKey: Self.soundKey).flatMap(FocusSound.Kind.init) ?? .off
        volume = defaults.object(forKey: Self.volumeKey) as? Double ?? 0.5
        // Phases that ended while meepo was closed: counted, but nobody is told about them now.
        tick(at: now, isQuiet: true)
        reloadToday(at: now)
        settle() // a focus still running goes on
    }

    var remaining: TimeInterval { state.remaining(at: now) }

    /// No seconds while it runs: they'd make every snapshot a new one, and the widget counts from `endsAt` anyway.
    var widget: WidgetSnapshot.Focus {
        WidgetSnapshot.Focus(title: state.phase.title, isBreak: state.phase != .focus, endsAt: state.endsAt,
                             seconds: state.isRunning ? 0 : Int(state.remaining(at: now).rounded(.up)), isPaused: state.isPaused, doneToday: doneToday,
                             overtimeSince: state.overtimeSince)
    }

    /// "24:05"; "+03:12" once the focus ran out and the work goes on.
    var remainingText: String {
        if state.isOvertime {
            let seconds = Int(state.overtime(at: now))
            return String(format: "+%02d:%02d", seconds / 60, seconds % 60)
        }
        let seconds = Int(remaining.rounded(.up))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    /// "8m", for the menu bar: seconds there made the item too wide for a full menu bar, and macOS hides an item
    /// that doesn't fit before the notch — the whole of it, mark and all. "+3m" in overtime.
    var remainingMinutesText: String {
        state.isOvertime ? "+\(Int(state.overtime(at: now) / 60))m" : "\(max(1, Int((remaining / 60).rounded(.up))))m"
    }

    func start(at now: Date = .now) { change(at: now) { $0.start(at: now) } }
    func finish(at now: Date = .now) { change(at: now) { $0.finish(at: now) } }
    func pause(at now: Date = .now) { change(at: now) { $0.pause(at: now) } }
    func stop(at now: Date = .now) { change(at: now) { $0.stop() } }
    func skipBreak(at now: Date = .now) { change(at: now) { $0.skipBreak(at: now) } }

    func setLengths(_ lengths: Pomodoro.Lengths) { change(at: now) { $0.lengths = lengths } }

    /// The clock moved: ends the phases that are over, files the focuses, tells the user about the last one.
    func tick(at now: Date = .now, isQuiet: Bool = false) {
        self.now = now
        let finished = state.advance(to: now)
        guard !finished.isEmpty else { return }
        let focuses = finished.filter { $0.phase == .focus }
        try? db.write { db in
            for focus in focuses { try PomodoroRecord(startedAt: focus.startedAt, seconds: focus.seconds).insert(db) }
        }
        settle()
        reloadToday(at: now)
        onChange?()
        guard !isQuiet, let last = finished.last else { return }
        if last.phase == .focus {
            onPhaseEnd?("Focus done", "Still at it? The timer counts on; the \(state.nextBreak.title.lowercased()) starts when you finish. \(doneToday) today.")
        } else {
            onPhaseEnd?("Break over", "Start the next focus when you're ready.")
        }
    }

    private func change(at now: Date, _ body: (inout Pomodoro) -> Void) {
        self.now = now
        body(&state)
        settle()
        onChange?()
    }

    /// After any change: keeps it for the next launch, runs the clock and the sound only while they're needed.
    private func settle() {
        defaults.set(try? JSONEncoder().encode(state), forKey: Self.stateKey)
        applySound()
        let isCounting = state.isRunning || state.isOvertime
        if isCounting, ticker == nil {
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, !Task.isCancelled else { return }
                    tick()
                }
            }
        } else if !isCounting {
            ticker?.cancel()
            ticker = nil
        }
    }

    /// Sound goes with the work only — a running focus and its overtime: a pause or a break is quiet.
    private func applySound() {
        guard let player else { return }
        if state.isRunning && state.phase == .focus || state.isOvertime, sound != .off {
            player.volume = volume
            player.play(sound)
        } else {
            player.stop()
        }
    }

    private func reloadToday(at now: Date) {
        let midnight = Calendar.current.startOfDay(for: now)
        doneToday = (try? db.read { try PomodoroRecord.filter(Column("startedAt") >= midnight).fetchCount($0) }) ?? 0
    }
}
