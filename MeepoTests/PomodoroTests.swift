import AVFoundation
import GRDB
import XCTest
@testable import Meepo

final class PomodoroTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func after(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    func testAFocusThatRanOutCountsOnUntilTheWorkIsDone() {
        var pomodoro = Pomodoro()
        pomodoro.start(at: start)
        XCTAssertEqual(pomodoro.advance(to: after(24.9)), [], "not over yet")
        // Noticed a minute late: the overtime is counted from the end of the focus, not from when meepo looked.
        XCTAssertEqual(pomodoro.advance(to: after(26)), [Pomodoro.Finished(phase: .focus, startedAt: start, seconds: 1500)])
        XCTAssertEqual(pomodoro.phase, .focus)
        XCTAssertEqual(pomodoro.overtime(at: after(26)), 60)
        // Still at work forty minutes later: no break has run a second of itself, and the focus isn't counted twice.
        XCTAssertEqual(pomodoro.advance(to: after(65)), [])
        XCTAssertEqual(pomodoro.overtime(at: after(65)), 40 * 60)
        XCTAssertFalse(pomodoro.isIdle)
        XCTAssertEqual(pomodoro.focusesDone, 1)
        // Done: the whole break starts at that moment.
        pomodoro.finish(at: after(65))
        XCTAssertEqual(pomodoro.phase, .shortBreak)
        XCTAssertEqual(pomodoro.remaining(at: after(65)), 5 * 60)
        XCTAssertEqual(pomodoro.advance(to: after(69.9)), [])
        XCTAssertEqual(pomodoro.advance(to: after(70)), [Pomodoro.Finished(phase: .shortBreak, startedAt: after(65), seconds: 300)])
    }

    func testOvertimeIsNotAWayToABreakWithoutAFocus() {
        var pomodoro = Pomodoro()
        pomodoro.finish(at: start)
        XCTAssertTrue(pomodoro.isIdle)
        pomodoro.start(at: start)
        pomodoro.finish(at: after(10))
        XCTAssertEqual(pomodoro.phase, .focus)
        XCTAssertEqual(pomodoro.remaining(at: after(10)), 15 * 60)
        // Stopped in overtime: the focus stays counted, and no break follows.
        _ = pomodoro.advance(to: after(30))
        pomodoro.stop()
        XCTAssertTrue(pomodoro.isIdle)
        XCTAssertEqual([pomodoro.focusesDone, Int(pomodoro.overtime(at: after(40)))], [1, 0])
    }

    func testTheNextFocusWaitsForTheUser() {
        var pomodoro = Pomodoro()
        pomodoro.start(at: start)
        _ = pomodoro.advance(to: after(25))
        pomodoro.finish(at: after(25))
        // A lid closed for two hours during the break: no second focus ran by itself.
        XCTAssertEqual(pomodoro.advance(to: after(120)).map(\.phase), [.shortBreak])
        XCTAssertTrue(pomodoro.isIdle)
        XCTAssertEqual(pomodoro.phase, .focus)
        XCTAssertEqual(pomodoro.focusesDone, 1)
    }

    func testEveryFourthFocusEarnsTheLongBreak() {
        var pomodoro = Pomodoro()
        var now = start
        var breaks: [Pomodoro.Phase] = []
        for _ in 0..<8 {
            pomodoro.start(at: now)
            now = now.addingTimeInterval(25 * 60)
            _ = pomodoro.advance(to: now)
            pomodoro.finish(at: now)
            breaks.append(pomodoro.phase)
            pomodoro.stop()
        }
        XCTAssertEqual(breaks, [.shortBreak, .shortBreak, .shortBreak, .longBreak, .shortBreak, .shortBreak, .shortBreak, .longBreak])
    }

    func testAPauseKeepsWhatWasLeft() {
        var pomodoro = Pomodoro()
        pomodoro.start(at: start)
        pomodoro.pause(at: after(10))
        XCTAssertEqual(pomodoro.advance(to: after(300)), [], "a paused focus never ends")
        XCTAssertEqual(pomodoro.remaining(at: after(300)), 15 * 60)
        pomodoro.start(at: after(300))
        XCTAssertEqual(pomodoro.advance(to: after(314.9)), [])
        // The focus is filed with the time it started at, not the time it went on from.
        XCTAssertEqual(pomodoro.advance(to: after(315)).map(\.startedAt), [start])
    }

    func testAStoppedFocusIsNotCounted() {
        var pomodoro = Pomodoro()
        pomodoro.start(at: start)
        pomodoro.stop()
        XCTAssertEqual(pomodoro.advance(to: after(60)), [])
        XCTAssertEqual(pomodoro.focusesDone, 0)
        XCTAssertTrue(pomodoro.isIdle)
    }

    func testSkippingABreakStartsAFocus() {
        var pomodoro = Pomodoro()
        pomodoro.start(at: start)
        _ = pomodoro.advance(to: after(25))
        pomodoro.finish(at: after(25))
        pomodoro.skipBreak(at: after(26))
        XCTAssertEqual(pomodoro.phase, .focus)
        XCTAssertEqual(pomodoro.remaining(at: after(26)), 25 * 60)
        // Not a way to end a focus early.
        pomodoro.skipBreak(at: after(30))
        XCTAssertEqual(pomodoro.remaining(at: after(30)), 21 * 60)
    }

    // MARK: The timer in the app

    @MainActor
    private func makeTimer(_ db: DatabaseQueue, _ defaults: UserDefaults, now: Date) -> PomodoroTimer {
        PomodoroTimer(db: db, defaults: defaults, now: now)
    }

    @MainActor
    private func makeStorage() throws -> (DatabaseQueue, UserDefaults) {
        let db = try DatabaseQueue()
        try AppDatabase.migrator.migrate(db)
        return (db, UserDefaults(suiteName: "meepo-tests-\(UUID().uuidString)")!)
    }

    @MainActor
    func testAFinishedFocusIsFiledAndAnnouncedOnce() throws {
        let (db, defaults) = try makeStorage()
        let timer = makeTimer(db, defaults, now: start)
        var notices: [String] = []
        timer.onPhaseEnd = { title, _ in notices.append(title) }
        timer.start(at: start)
        timer.tick(at: after(24))
        XCTAssertEqual(timer.doneToday, 0)
        timer.tick(at: after(25))
        timer.tick(at: after(25.1))
        XCTAssertEqual(timer.doneToday, 1)
        XCTAssertEqual(notices, ["Focus done"])
        XCTAssertEqual(try db.read { try PomodoroRecord.fetchAll($0) }.map(\.seconds), [1500])
        timer.tick(at: after(40))
        XCTAssertEqual(notices, ["Focus done"], "no break while the work goes on")
        XCTAssertEqual([timer.remainingText, timer.remainingMinutesText], ["+15:00", "+15m"])
        timer.finish(at: after(40))
        XCTAssertEqual(timer.remainingText, "05:00")
        timer.tick(at: after(45))
        XCTAssertEqual(notices, ["Focus done", "Break over"])
        XCTAssertEqual(timer.doneToday, 1, "a break is not a pomodoro")
        timer.stop()
    }

    @MainActor
    func testARunningFocusOutlivesARestart() throws {
        let (db, defaults) = try makeStorage()
        let first = makeTimer(db, defaults, now: start)
        first.start(at: start)
        first.pause(at: after(1)) // stops its clock; the state on disk is what the next launch reads
        first.start(at: after(1))
        // Meepo comes back ten minutes in: the same focus, with the time that passed gone from it.
        let second = makeTimer(db, defaults, now: after(10))
        XCTAssertTrue(second.state.isRunning)
        XCTAssertEqual(second.remainingText, "15:00")
        XCTAssertEqual(second.remainingMinutesText, "15m")
        // A started minute is a minute left: "0m" would read as over while 40 seconds remain.
        second.tick(at: after(24.4))
        XCTAssertEqual([second.remainingText, second.remainingMinutesText], ["00:36", "1m"])
        second.tick(at: after(15.5))
        XCTAssertEqual(second.remainingMinutesText, "10m")
        second.stop()
        first.stop()
    }

    @MainActor
    func testAFocusThatEndedWhileMeepoWasClosedIsCountedQuietly() throws {
        let (db, defaults) = try makeStorage()
        let first = makeTimer(db, defaults, now: start)
        first.start(at: start)
        let second = makeTimer(db, defaults, now: after(26))
        XCTAssertEqual(second.doneToday, 1)
        XCTAssertEqual(second.remainingText, "+01:00", "and it counts on, as if meepo had been open")
        second.stop()
        first.stop()
    }

    @MainActor
    func testYesterdaysFocusesAreNotTodays() throws {
        let (db, defaults) = try makeStorage()
        let timer = makeTimer(db, defaults, now: start)
        timer.start(at: start)
        timer.tick(at: after(25))
        timer.stop()
        XCTAssertEqual(makeTimer(db, defaults, now: after(25)).doneToday, 1)
        XCTAssertEqual(makeTimer(db, defaults, now: after(25 + 24 * 60)).doneToday, 0)
    }

    // MARK: Sound

    private func samples(_ color: NoiseGenerator.Color, count: Int = 44_100) -> [Float] {
        var generator = NoiseGenerator(color)
        return (0..<count).map { _ in generator.next() }
    }

    private func loudness(_ samples: [Float]) -> Float {
        (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
    }

    func testNoiseIsHeardAndNeverClips() {
        for color in [NoiseGenerator.Color.white, .pink, .brown, .ticking] {
            let samples = samples(color, count: 441_000)
            XCTAssertLessThanOrEqual(samples.map(abs).max()!, 1, "\(color)")
            XCTAssertGreaterThan(loudness(samples), 0.01, "\(color) is silent")
        }
    }

    func testBrownIsLowerThanPinkAndPinkLowerThanWhite() {
        // How much a sample differs from the one before it, against how loud the noise is: the share of high
        // frequencies. The three would pass a "sounds like noise" test with their filters swapped or missing.
        func brightness(_ color: NoiseGenerator.Color) -> Float {
            let samples = samples(color, count: 441_000)
            return loudness(zip(samples.dropFirst(), samples).map { $0 - $1 }) / loudness(samples)
        }
        XCTAssertLessThan(brightness(.brown), brightness(.pink) * 0.5)
        XCTAssertLessThan(brightness(.pink), brightness(.white) * 0.7)
    }

    func testTickingClicksOnceASecondAndIsQuietBetween() {
        let samples = samples(.ticking, count: 3 * 44_100)
        for second in 0..<3 {
            let from = second * 44_100
            XCTAssertGreaterThan(samples[from..<from + 400].map(abs).max()!, 0.2)
            XCTAssertEqual(samples[from + 5_000..<from + 44_000].map(abs).max()!, 0)
        }
    }

    /// The audio thread is not the main one: a render block that believes it is on the main actor stops the app.
    func testTheNoiseNodeRendersOffTheMainThread() async throws {
        let rendered = try await Task.detached { () -> Float in
            let engine = AVAudioEngine()
            let format = FocusSound.noiseFormat!
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
            let node = FocusSound.noiseNode(.white)
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            try engine.start()
            let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096)!
            _ = try engine.renderOffline(4096, to: buffer)
            let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            return samples.map(abs).max() ?? 0
        }.value
        XCTAssertGreaterThan(rendered, 0.01)
    }

    func testEveryRecordingIsInTheBundle() {
        for kind in [FocusSound.Kind.rain, .stream, .cafe] {
            XCTAssertNotNil(kind.recording, "\(kind.rawValue).m4a is missing from the app")
        }
    }
}
