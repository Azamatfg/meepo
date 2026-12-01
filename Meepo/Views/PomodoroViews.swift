import SwiftUI

/// The pomodoro in the title bar: a timer to click while it waits, the time left while it runs. Its own view, so
/// the second ticking redraws these few letters and not the bar.
struct PomodoroChip: View {
    @Environment(AppStore.self) private var store
    @State private var isShown = false

    var body: some View {
        let pomodoro = store.pomodoro
        let state = pomodoro.state
        let isCounting = state.isRunning || state.isOvertime
        let color: Color = !isCounting ? Tokens.textDim : state.phase == .focus ? Tokens.work : Tokens.added
        let fill: Color = isCounting ? color.opacity(0.12) : Tokens.ghost
        Button { isShown.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: state.isPaused ? "pause.fill" : "timer").font(.system(size: 12, weight: .semibold))
                Text(state.isIdle ? "Pomodoro" : pomodoro.remainingText).font(Fonts.ui(13, weight: .semibold)).monospacedDigit()
            }
            .foregroundStyle(color)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(fill, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(state.isIdle ? "Pomodoro: \(state.lengths.focus) min of focus, then a break once you finish. \(pomodoro.doneToday) done today"
                           : "\(state.phase.title)\(state.isPaused ? ", paused" : state.isOvertime ? ", overtime — the break starts when you finish" : ""). \(pomodoro.doneToday) done today")
        .accessibilityLabel("Pomodoro")
        .popover(isPresented: $isShown, arrowEdge: .bottom) {
            PomodoroPanel().padding(14).frame(width: 260).paperSheet()
        }
    }
}

/// The time left, the buttons, the sound and the lengths — in the status bar's popover and in the menu bar.
struct PomodoroPanel: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var pomodoro = store.pomodoro
        let state = pomodoro.state
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(state.phase.title).font(Fonts.ui(13, weight: .bold))
                Spacer()
                Text("\(pomodoro.doneToday) today").font(Fonts.ui(12)).foregroundStyle(Tokens.textDim)
            }
            Text(pomodoro.remainingText)
                .font(Fonts.mono(34))
                .monospacedDigit()
                .foregroundStyle(state.isRunning || state.isOvertime ? (state.phase == .focus ? Tokens.work : Tokens.added) : Tokens.text)
            HStack(spacing: 8) {
                if state.isRunning {
                    if state.phase == .focus {
                        Button("Pause") { pomodoro.pause() }
                    } else {
                        Button("Skip break") { pomodoro.skipBreak() }
                    }
                } else if state.isOvertime {
                    Button("Take a break") { pomodoro.finish() }
                        .buttonStyle(PixelButtonStyle(isPrimary: true))
                        .help("The work is done: the break starts now")
                } else {
                    Button(state.isPaused ? "Resume" : "Start") { pomodoro.start() }
                        .buttonStyle(PixelButtonStyle(isPrimary: true))
                }
                if !state.isIdle { Button("Stop") { pomodoro.stop() } }
            }
            .buttonStyle(PixelButtonStyle())
            Divider()
            Picker("Sound", selection: $pomodoro.sound) {
                ForEach(FocusSound.Kind.allCases) { Text($0.title).tag($0) }
            }
            .help("Plays while a focus runs; a pause or a break is quiet")
            if pomodoro.sound != .off {
                Slider(value: $pomodoro.volume, in: 0...1) { Text("Volume") }
            }
            Divider()
            length("Focus", \.focus, 5...90, step: 5)
            length("Break", \.shortBreak, 1...30, step: 1)
            length("Long break", \.longBreak, 5...60, step: 5)
        }
        .font(Fonts.ui(13))
    }

    private func length(_ title: String, _ path: WritableKeyPath<Pomodoro.Lengths, Int>, _ range: ClosedRange<Int>, step: Int) -> some View {
        let pomodoro = store.pomodoro
        return Stepper(value: Binding(get: { pomodoro.state.lengths[keyPath: path] }, set: { minutes in
            var lengths = pomodoro.state.lengths
            lengths[keyPath: path] = minutes
            pomodoro.setLengths(lengths)
        }), in: range, step: step) {
            HStack {
                Text(title)
                Spacer()
                Text("\(pomodoro.state.lengths[keyPath: path]) min").foregroundStyle(Tokens.textDim)
            }
        }
        .help("Takes effect from the next \(title.lowercased())")
    }
}

/// The menu bar's mark: sessions waiting for the user, and the time left once a pomodoro has started.
/// One item for both: a second one of its own went under the screen's notch in a full menu bar and was never seen.
struct MenuBarLabel: View {
    let store: AppStore

    var body: some View {
        let (waiting, pomodoro) = (store.waitingCount, store.pomodoro)
        HStack {
            Image(nsImage: MenuBarIcon.mark)
            // One text: the menu bar shows the image and the first text only.
            let parts = [waiting > 0 ? "\(waiting)" : nil, pomodoro.state.isIdle ? nil : pomodoro.remainingMinutesText].compactMap { $0 }
            if !parts.isEmpty { Text(parts.joined(separator: " · ")).monospacedDigit() }
        }
    }
}
