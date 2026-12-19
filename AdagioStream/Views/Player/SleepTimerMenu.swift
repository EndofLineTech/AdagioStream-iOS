import SwiftUI

/// The sleep timer's pill and menu on Now Playing (docs/design/sleep-timer.md §7, §9).
struct SleepTimerMenu: View {
    @EnvironmentObject var audioPlayer: AudioPlayerService
    @ObservedObject var runner: SleepTimerRunner

    var body: some View {
        Menu {
            Section("Sleep timer") {
                row("Off", .off, isSelected: runner.shown == .off)
                ForEach(SleepTimer.minuteOptions, id: \.self) { minutes in
                    row("\(minutes) minutes", .minutes(minutes), isSelected: chosenMinutes == minutes)
                }
                if let option = audioPlayer.endOfItemSleepOption {
                    if let timer = option.timer {
                        row(option.label, timer, isSelected: runner.shown.isEndOfItem)
                    } else {
                        Button {} label: {
                            Text(option.label)
                            Text("Not available here")
                        }
                        .disabled(true)
                    }
                }
            }
        } label: {
            Label(runner.shown.label, systemImage: "moon.zzz")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 20).fill(Color(.secondarySystemBackground)))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(runner.shown.spokenLabel)
    }

    private var chosenMinutes: Int? {
        if case .countdown(_, let minutes) = runner.shown { return minutes }
        return nil
    }

    /// A toggle, for the system's check mark and selected state. Choosing the
    /// active option again starts it over.
    private func row(_ title: String, _ option: SleepTimer, isSelected: Bool) -> some View {
        Toggle(title, isOn: Binding(get: { isSelected }, set: { _ in runner.choose(option) }))
    }
}

/// The mini player's sign that a timer is set. VoiceOver reads it as the end of
/// the mini player's description.
struct SleepTimerGlyph: View {
    @ObservedObject var runner: SleepTimerRunner

    var body: some View {
        if runner.shown != .off {
            Image(systemName: "moon.zzz")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Sleep timer on")
        }
    }
}
