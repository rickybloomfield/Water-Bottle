import HidrateKit
import SwiftUI

/// One drink in a list, whether it is the app's own or one read from Apple Health, and
/// wherever the list is — Today or a past day. The screen around it decides what opening
/// and deleting mean; the row only says what it looks like.
///
/// No swipe to delete: the Today tab pages between days with a sideways drag, and a
/// paged container claims those before a row can. Deleting is in the drink itself, and
/// on the long-press menu.
struct DrinkItemRow: View {
    @Environment(AppState.self) private var app
    @Environment(\.editMode) private var editMode

    var item: AppState.TodayItem
    var onOpen: () -> Void
    var onDelete: (IntakeEntry) -> Void

    /// Whether Health took the drink, each time the menu was used to ask.
    @State private var saveOutcomes: [Bool] = []

    private var selecting: Bool { editMode?.wrappedValue.isEditing ?? false }

    var body: some View {
        Group {
            switch item {
            case .entry(let entry): entryRow(entry)
            case .health(let sample): healthRow(sample)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        // While drinks are being picked a tap is the list's, to toggle the row; the
        // gesture above would otherwise take it and open the drink instead.
        .allowsHitTesting(!selecting)
        .sensoryFeedback(trigger: saveOutcomes) { _, outcomes in
            outcomes.last.map { $0 ? .success : .error }
        }
    }

    /// Filled once Health has the drink, and turning while it is on its way there.
    @ViewBuilder
    private func healthMark(_ health: AppState.HealthState) -> some View {
        let saved = health == .saved
        ZStack {
            // Kept under the spinner, so the row doesn't shift as one takes over.
            Image(systemName: saved ? "heart.fill" : "heart")
                .foregroundStyle(saved ? Color.pink : Color.secondary)
                .font(.subheadline)
                .contentTransition(.symbolEffect(.replace))
                .opacity(health == .saving ? 0 : 1)
            if health == .saving { ProgressView().controlSize(.small) }
        }
        .animation(.snappy, value: health)
        .accessibilityElement()
        .accessibilityLabel(saved ? "Saved to Health" : health == .saving ? "Saving to Health" : "Not saved to Health")
    }

    private func entryRow(_ entry: IntakeEntry) -> some View {
        let health = app.healthState(of: entry)
        return HStack(spacing: 14) {
            Image(systemName: entry.source.symbolName)
                .foregroundStyle(.blue)
                .frame(width: 28, height: 28)
                .background(Color.blue.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(app.volume(entry.volumeML)).font(.body.weight(.semibold))
                    if entry.approximate { Text("≈").foregroundStyle(.orange) }
                }
                Text("\(entry.source.rowLabel) · \(entry.date.formatted(date: .omitted, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
                if case .failed = health {
                    Text("Couldn't save to Health").font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            healthMark(health)
            chevron
        }
        .accessibilityHint(entry.source.isHandLogged ? "Double tap to edit" : "Double tap for details")
        .contextMenu {
            if entry.source.isHandLogged {
                Button("Edit", systemImage: "pencil", action: onOpen)
            } else {
                Button("Details", systemImage: "info.circle", action: onOpen)
            }
            if health != .saved, health != .saving {
                Button("Save to Health", systemImage: "heart") {
                    Task { saveOutcomes.append(await app.saveToHealth(entry)) }
                }
            }
            // The destructive role reddens the title but leaves the symbol on the app's
            // accent, and a foreground style on the label doesn't reach how a menu draws
            // it. The tint does, so the tint is what's set.
            Button(role: .destructive) {
                onDelete(entry)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .tint(.red)
        }
    }

    /// Water another app wrote to Health. Read-only here; it counts toward the goal.
    private func healthRow(_ sample: WaterSample) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "heart.fill")
                .foregroundStyle(.pink)
                .frame(width: 28, height: 28)
                .background(Color.pink.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(app.volume(sample.milliliters)).font(.body.weight(.semibold))
                Text("\(sample.sourceName) · \(sample.date.formatted(date: .omitted, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text("Health").font(.caption2.weight(.semibold))
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(Color.pink.opacity(0.12), in: Capsule())
                .foregroundStyle(.pink)
            chevron
        }
        .accessibilityHint("Double tap for details")
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.tertiary)
    }
}
