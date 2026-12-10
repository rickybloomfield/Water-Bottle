import Foundation
import HidrateKit
import WidgetKit

/// Everything the app does for the widget, the complication and the watch: publish today's
/// numbers outward, and take delivery of drinks logged on those surfaces.
extension AppState {
    /// Today's state as the other surfaces see it.
    var snapshot: HydrationSnapshot {
        var snapshot = HydrationSnapshot()
        snapshot.day = Calendar.current.startOfDay(for: Date())
        snapshot.totalML = todayTotalML
        snapshot.goalML = dailyGoalML
        snapshot.unit = unit
        snapshot.lastDrinkDate = todayItems.first?.date
        snapshot.bottleFillFraction = model.displayFillFraction
        snapshot.isBottleConnected = model.isConnected
        snapshot.acknowledgedDrinkIDs = adoptedDrinkIDs
        snapshot.drinks = todayItems.map(\.shared)
        snapshot.windowStartMinutes = reminders.startMinutes
        snapshot.windowEndMinutes = reminders.endMinutes
        return snapshot
    }

    /// Write today's state where the widget can read it, and send it to the watch.
    ///
    /// Gated on the numbers actually changing. Widget reloads come out of a daily budget,
    /// and this used to fire on every Health re-read and every scene change, which spent
    /// the budget on nothing and left real changes to arrive late.
    func publishSnapshot(force: Bool = false) {
        let snapshot = snapshot
        let stored = HydrationStore.storedSnapshotIfAny()
        // The face — the widget, the complication — draws the numbers; the watch app
        // lists the drinks as well. A drink deleted and logged again changes the list and
        // not the face, and that earns the watch a context but the widget no reload.
        let faceChanged = stored.map { !snapshot.matchesDisplay(of: $0) } ?? true
        let changed = faceChanged || stored.map { !snapshot.matchesContent(of: $0) } ?? true
        guard force || changed else { return }
        HydrationStore.save(snapshot)
        // A forced publish — every launch — writes the store and tells the watch, but only
        // a change earns a widget reload. At launch the app is not yet in the foreground,
        // so that reload counts against the widget's daily budget, and on a day this app
        // is launched dozens of times the budget was gone by mid-afternoon: the widget
        // then sat on an old number while the provider was never run for the new one.
        if faceChanged { HydrationStore.reloadWidgets() }
        PhoneWatchLink.shared.publish(snapshot)
        Task { await rescheduleReminders() }
    }

    /// Everything that might have happened while the app wasn't looking, in one pass:
    /// drinks tapped on the widget, water logged elsewhere in Health. Used when the app
    /// comes forward, on a background refresh, and when the watch asks for the current
    /// numbers — that last one is what carries a widget tap through to the wrist.
    func catchUp() async {
        absorbGroupDiagnostics()
        adoptPendingDrinks()
        await flushHealthDeletions()
        await retryHealthWrites()
        await refreshHealthTotal()
        await refreshStreak()
        publishSnapshot()
    }

    /// Turns the drinks in the shared queue into real entries, which is what writes them to
    /// Apple Health and sends them to the watch. A tap on the widget runs in this app and
    /// comes straight here; before iOS 27 it waits in the queue until the app next runs.
    func adoptPendingDrinks() {
        let pending = HydrationStore.pendingDrinks()
        guard !pending.isEmpty else { return }
        HydrationStore.replacePending(with: [])
        for drink in pending { adopt(drink) }
    }

    /// An amount tapped on the widget, with the app launched in the background to take it.
    ///
    /// Through the queue even so: it picks up anything left there, and there is one way in
    /// for a widget drink whichever process the tap ran in. Adopting publishes, which is
    /// what redraws the watch face.
    ///
    /// The catch-up is held open rather than waited for. Until this returns the widget
    /// neither shows the new total nor takes another tap, and Health can take seconds.
    func logFromWidget(volumeML: Double) {
        sessionLog.write("widget tapped \(Int(volumeML))mL")
        HydrationStore.addPendingDrink(volumeML: volumeML, origin: .widget)
        adoptPendingDrinks()
        let hold = BackgroundHold("widget drink")
        Task {
            await catchUp()
            hold.release()
        }
    }

    /// Also the landing point for a drink arriving from the watch.
    func adopt(_ drink: PendingDrink) {
        rememberAdopted(drink.id)
        guard !entries.contains(where: { $0.id == drink.id }), !deletedDrinkIDs.contains(drink.id) else {
            // The watch resends until it sees its id acknowledged, so this is the normal
            // path for a duplicate. Publish anyway: the acknowledgement is what stops it.
            // Likewise a drink the watch has since asked to delete, if the deletion
            // overtook it on the way here: adopting it now would bring it back.
            publishSnapshot()
            return
        }
        sessionLog.write("adopted \(Int(drink.volumeML))mL from \(drink.origin.rawValue)")
        addManual(volumeML: drink.volumeML, at: drink.date, id: drink.id,
                  source: drink.origin == .watch ? .watch : .widget)
    }

    /// A drink swiped away on the watch. Acknowledged whatever happens, by the request's
    /// own id, so the watch stops hiding the drink and shows whatever this app lists
    /// next: nothing, normally, or the drink again if Health wouldn't let it go. And the
    /// drink's id is remembered, so a copy of it still on its way here is not adopted
    /// after the deletion has been carried out.
    func remove(_ deletion: DrinkDeletion) async {
        rememberAdopted(deletion.id)
        rememberDeleted(deletion.drinkID)
        guard let entry = entries.first(where: { $0.id == deletion.drinkID }) else {
            sessionLog.write("watch asked to delete a drink this app doesn't hold: \(deletion.drinkID)")
            publishSnapshot()
            return
        }
        sessionLog.write("deleting \(Int(entry.volumeML))mL at the watch's request")
        await delete(entry)
    }

    private func rememberAdopted(_ id: UUID) {
        guard !adoptedDrinkIDs.contains(id) else { return }
        adoptedDrinkIDs.append(id)
        // The watch only needs the recent ones; anything older it has long since dropped.
        if adoptedDrinkIDs.count > 50 { adoptedDrinkIDs.removeFirst(adoptedDrinkIDs.count - 50) }
    }

    private func rememberDeleted(_ id: UUID) {
        guard !deletedDrinkIDs.contains(id) else { return }
        deletedDrinkIDs.append(id)
        if deletedDrinkIDs.count > 50 { deletedDrinkIDs.removeFirst(deletedDrinkIDs.count - 50) }
    }
}

/// What a tap on the widget means in this process; the widget has its own.
enum WidgetTap {
    @MainActor
    static func log(volumeML: Double) async {
        AppState.shared.logFromWidget(volumeML: volumeML)
    }
}

extension AppState.TodayItem {
    /// The drink as the watch sees it.
    var shared: HydrationSnapshot.Drink {
        switch self {
        case .entry(let entry):
            HydrationSnapshot.Drink(id: entry.id, date: entry.date, volumeML: entry.volumeML,
                                    origin: entry.source.shared, approximate: entry.approximate)
        case .health(let sample):
            HydrationSnapshot.Drink(id: sample.id, date: sample.date, volumeML: sample.milliliters,
                                    origin: .health, sourceName: sample.sourceName)
        }
    }
}

extension IntakeEntry.Source {
    var shared: HydrationSnapshot.Drink.Origin {
        switch self {
        case .weight, .sipFrame: .bottle
        case .manual: .manual
        case .widget: .widget
        case .watch: .watch
        case .emptied: .emptied
        }
    }
}

// MARK: - Diagnostics

extension AppState {
    /// The widget can only write to the group container; move what it wrote into the
    /// session log, where it can be read.
    func absorbGroupDiagnostics() {
        guard let text = DiagnosticLog.drain() else { return }
        for line in text.split(separator: "\n") { sessionLog.write("grouplog \(line)") }
    }

    /// Write down what every source says a day holds, so a row and the day it opens
    /// disagreeing can be read off the log rather than guessed at.
    func logDayBreakdown(_ day: Date, listedTotalML: Double?, calendar: Calendar = .current) async {
        let start = calendar.startOfDay(for: day)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? day
        let daysBack = max((calendar.dateComponents([.day], from: start, to: calendar.startOfDay(for: Date())).day ?? 0) + 1, 1)
        func ml(_ value: Double?) -> String { value.map { "\(Int($0.rounded()))mL" } ?? "none" }

        sessionLog.write("---- day \(start.formatted(.iso8601.year().month().day())) ----")
        if let listedTotalML {
            sessionLog.write("  row showed: \(ml(listedTotalML))")
        }

        let mine = entries(on: day)
        sessionLog.write("  app entries: \(mine.count) totalling \(ml(mine.reduce(0) { $0 + $1.volumeML }))")
        for entry in mine {
            sessionLog.write("    \(ml(entry.volumeML)) \(entry.source.rawValue) inHealth=\(entry.healthKitUUID != nil) at \(Format.time.string(from: entry.date))")
        }

        if HealthKitWaterLogger.isAvailable, healthAuthorized {
            let samples = (try? await health.samples(from: start, to: end)) ?? []
            sessionLog.write("  health samples: \(samples.count) totalling \(ml(samples.reduce(0) { $0 + $1.milliliters }))")
            for sample in samples {
                sessionLog.write("    \(ml(sample.milliliters)) \(sample.sourceName)\(sample.isFromThisApp ? " [ours]" : "") at \(Format.time.string(from: sample.date))")
            }
            let buckets = (try? await health.dailyTotalsML(days: daysBack)) ?? [:]
            sessionLog.write("  health daily bucket: \(ml(buckets[start]))")
            let nearby = buckets.keys.filter { abs($0.timeIntervalSince(start)) < 86_400 * 1.5 && $0 != start }
            for key in nearby.sorted() {
                // A bucket landing beside the day rather than on it is the shape of a
                // clock-change problem, so say where it actually fell.
                sessionLog.write("    nearby bucket \(Format.dateTime.string(from: key)) = \(ml(buckets[key]))")
            }
        } else {
            sessionLog.write("  health: \(HealthKitWaterLogger.isAvailable ? "not authorised" : "unavailable")")
        }

        sessionLog.write("  days-list total: \(ml(await dailyTotals(days: daysBack)[start]))")
        sessionLog.write("  day-view total: \(ml(await items(on: day).reduce(0) { $0 + $1.volumeML }))")
    }
}
