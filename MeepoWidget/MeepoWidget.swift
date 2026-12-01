import SwiftUI
import WidgetKit

@main
struct MeepoWidgets: WidgetBundle {
    var body: some Widget {
        MeepoWidget()
        PomodoroWidget()
    }
}

/// Desktop widget (SPEC module 13): tokens today, sessions running, sessions waiting for the user.
struct MeepoWidget: Widget {
    init() { Fonts.register() }

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "MeepoWidget", provider: Provider()) { entry in
            MeepoWidgetView(snapshot: entry.snapshot)
                .containerBackground(Tokens.grass, for: .widget)
        }
        .configurationDisplayName("Meepo")
        .description("Tokens today, running and waiting sessions.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct Entry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

/// Meepo reloads the timeline when the numbers change; the 15-minute refresh is only a fallback.
struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry {
        Entry(date: .now, snapshot: WidgetSnapshot(tokensToday: 1_240_000, activeSessions: 3, waitingSessions: 1))
    }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : Entry(date: .now, snapshot: WidgetSnapshot.read() ?? WidgetSnapshot()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        let entry = Entry(date: .now, snapshot: WidgetSnapshot.read() ?? WidgetSnapshot())
        var entries = [entry]
        // The phase's end is known ahead: the widget stops counting then, even if meepo was quit meanwhile.
        if let end = entry.snapshot.pomodoro?.endsAt, end > .now {
            var after = entry.snapshot
            after.pomodoro?.endsAt = nil
            after.pomodoro?.seconds = 0
            if after.pomodoro?.isBreak == false { after.pomodoro?.overtimeSince = end } // a focus counts on, as in meepo
            entries.append(Entry(date: end, snapshot: after))
        }
        completion(Timeline(entries: entries, policy: .after(.now.addingTimeInterval(15 * 60))))
    }
}

struct MeepoWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let snapshot: WidgetSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("meepo").font(Fonts.title(16)).foregroundStyle(Tokens.text)
            if family == .systemMedium {
                HStack(spacing: 16) { tokens; sessions }
            } else {
                tokens
                sessions
            }
            Spacer(minLength: 0)
            if snapshot.updatedAt < .now.addingTimeInterval(-3600) {
                Text("Meepo isn't running").font(.caption2).foregroundStyle(Tokens.textDim)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var tokens: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(TokenFormat.short(snapshot.tokensToday)).font(Fonts.mono(22)).foregroundStyle(Tokens.screen)
            Text("tokens today").font(.caption2).foregroundStyle(Tokens.textDim)
        }
    }

    private var sessions: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 0) {
                Text("\(snapshot.activeSessions)").font(Fonts.mono(18)).foregroundStyle(Tokens.selection)
                Text("running").font(.caption2).foregroundStyle(Tokens.textDim)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text("\(snapshot.waitingSessions)").font(Fonts.mono(18))
                    .foregroundStyle(snapshot.waitingSessions > 0 ? Tokens.alert : Tokens.textDim)
                Text("waiting").font(.caption2).foregroundStyle(Tokens.textDim)
            }
        }
    }
}

/// The pomodoro on the desktop: the time left, counted by the widget itself, and today's count.
struct PomodoroWidget: Widget {
    init() { Fonts.register() }

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "MeepoPomodoro", provider: Provider()) { entry in
            PomodoroWidgetView(focus: entry.snapshot.pomodoro, now: entry.date)
                .containerBackground(Tokens.grass, for: .widget)
        }
        .configurationDisplayName("Pomodoro")
        .description("The time left in your focus or break, and the focuses done today.")
        .supportedFamilies([.systemSmall])
    }
}

struct PomodoroWidgetView: View {
    let focus: WidgetSnapshot.Focus?
    let now: Date

    var body: some View {
        let color = focus?.overtimeSince != nil ? Tokens.work : focus?.endsAt == nil ? Tokens.text : focus?.isBreak == true ? Tokens.added : Tokens.work
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "timer").font(.system(size: 12, weight: .semibold))
                Text(focus?.title ?? "Pomodoro").font(Fonts.title(16))
            }
            .foregroundStyle(Tokens.text)
            Spacer(minLength: 0)
            Group {
                if let since = focus?.overtimeSince {
                    Text("+") + Text(since, style: .timer)
                } else if let end = focus?.endsAt, end > now {
                    Text(timerInterval: now...end, countsDown: true)
                } else {
                    let seconds = focus?.seconds ?? 0
                    Text(seconds > 0 ? String(format: "%02d:%02d", seconds / 60, seconds % 60) : "Done")
                }
            }
            .font(Fonts.mono(30))
            .monospacedDigit()
            .foregroundStyle(color)
            .minimumScaleFactor(0.6)
            .lineLimit(1)
            Text(focus?.overtimeSince != nil ? "overtime — finish it in meepo" : focus?.endsAt != nil ? "running" : focus?.isPaused == true ? "paused" : (focus?.seconds ?? 0) > 0 ? "ready — start it in meepo" : "open meepo for the next one")
                .font(.caption2).foregroundStyle(Tokens.textDim).lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            Text("\(focus?.doneToday ?? 0) done today").font(.caption).foregroundStyle(Tokens.textDim)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
