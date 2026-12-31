import Accessibility
import Foundation
import HidrateKit
import UIKit
import Observation
import UserNotifications

/// One logged drink, with its HealthKit link when written.
struct IntakeEntry: Identifiable, Codable, Hashable {
    enum Source: String, Codable {
        case weight
        case sipFrame
        case manual
        case widget
        case watch
        /// What the app believed was left in the bottle when it was marked empty, logged
        /// at the person's say-so.
        case emptied

        var title: String {
            switch self {
            case .weight: "Weight"
            case .sipFrame: "Bottle sip"
            case .manual: "Manual"
            case .widget: "Widget"
            case .watch: "Apple Watch"
            case .emptied: "Marked empty"
            }
        }

        /// True for anything the user tapped rather than the bottle measuring.
        var isHandLogged: Bool { self == .manual || self == .widget || self == .watch || self == .emptied }

        var symbolName: String {
            switch self {
            case .weight, .sipFrame: "waterbottle.fill"
            case .manual: "hand.tap.fill"
            case .widget: "square.grid.2x2.fill"
            case .watch: "applewatch"
            case .emptied: "waterbottle"
            }
        }

        /// How the drink describes itself in the Today list.
        var rowLabel: String {
            switch self {
            case .weight, .sipFrame: "Bottle"
            case .manual: "Logged by hand"
            case .widget: "Widget"
            case .watch: "Apple Watch"
            case .emptied: "Left in the bottle"
            }
        }
    }

    let id: UUID
    var date: Date
    var volumeML: Double
    var source: Source
    var healthKitUUID: UUID?
    var rawBefore: Int?
    var rawAfter: Int?
    var healthError: String?
    var approximate: Bool = false
    /// Whether this drink belongs in Apple Health, settled when it is logged. That is what
    /// says a drink Health never took is owed to it, whatever became of the write: one cut
    /// off by the app closing leaves no error behind to go by. Nil for a drink logged
    /// before this was kept.
    var meantForHealth: Bool?
}

/// A Health sample this app wrote for a drink since deleted, which Health hasn't yet let
/// go of. Health is sealed while the phone is locked — which is where the phone is when a
/// deletion arrives from the watch — so the drink leaves the list at once and the sample
/// follows when the store next opens. Carries the sample's day and amount so the totals
/// can leave it out in the meantime.
struct PendingHealthDeletion: Codable, Hashable {
    var uuid: UUID
    var date: Date
    var volumeML: Double
}

enum IntakeSource: String, CaseIterable, Identifiable {
    case weight
    case bottleSips

    var id: String { rawValue }

    var title: String {
        switch self {
        case .weight: "Calibrated weight"
        case .bottleSips: "Bottle sip records"
        }
    }
}

@MainActor
@Observable
final class AppState {
    /// The system can launch this app into the background — Bluetooth restoration, a
    /// drink sent from the watch, water logged in Health by another app, a scheduled
    /// refresh — and each of those needs the same live state, built once at launch.
    static let shared = AppState()

    let model: HidrateBottleModel
    let health = HealthKitWaterLogger()
    let sessionLog = SessionLog()
    /// Dev only: launch with `-demoFill 0.6` to show the bottle at a fixed level without a
    /// connected bottle (used to check the fluid rendering in the Simulator).
    let demoFillOverride: Double? = {
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-demoFill"), i + 1 < args.count { return Double(args[i + 1]) }
        return nil
    }()

    private(set) var entries: [IntakeEntry] = [] {
        didSet {
            entriesRevision &+= 1
            saveEntries()
            publishSnapshot()
            // Not just today's: correcting a day last week can join two runs together.
            refreshStreakSoon()
        }
    }
    /// Bumped on every change to `entries`. Screens that hold a snapshot of a day watch
    /// this rather than the count, which doesn't move when a drink is only corrected.
    private(set) var entriesRevision = 0
    /// Samples of deleted drinks still to be taken out of Health. Persisted beside the
    /// entries: a deletion can arrive with the phone locked and the app about to be
    /// suspended, and the sample has to be remembered past both.
    private(set) var pendingHealthDeletions: [PendingHealthDeletion] = [] {
        didSet {
            guard pendingHealthDeletions != oldValue else { return }
            savePendingHealthDeletions()
            // Only the totals change — the day's list stopped showing the drink when the
            // entry went — but that is enough to move a ring.
            entriesRevision &+= 1
        }
    }
    var autoLogToHealth: Bool { didSet { defaults.set(autoLogToHealth, forKey: Keys.autoLog) } }
    var intakeSource: IntakeSource { didSet { defaults.set(intakeSource.rawValue, forKey: Keys.source) } }
    var minimumLogML: Double { didSet { defaults.set(minimumLogML, forKey: Keys.minimumLog) } }

    /// The bottles you own, and which one is in use.
    private(set) var roster: BottleRoster { didSet { BottleRosterStore.save(roster) } }
    /// Off after a deliberate disconnect, so the app doesn't quietly connect again behind
    /// your back. Tapping Connect on any bottle turns it back on.
    var autoConnect: Bool { didSet { defaults.set(autoConnect, forKey: Keys.autoConnect) } }
    private var selector = ProximitySelector()
    /// The freshest sighting already handed to the selector, so a list entry that hasn't
    /// been updated isn't mistaken for having been heard again.
    private var lastFedSighting: [String: Date] = [:]
    private var proximityTask: Task<Void, Never>?

    /// How much the bottle being calibrated holds. Per bottle: a 21 oz and a 32 oz on the
    /// same list have nothing to say about each other.
    var capacityML: Double {
        get {
            roster.active?.calibrationCapacityML
                ?? roster.active?.capacityML.map(Double.init)
                ?? storedCapacityML
        }
        set {
            storedCapacityML = newValue
            guard var bottle = roster.active else { return }
            bottle.calibrationCapacityML = newValue
            roster[bottle.id] = bottle
        }
    }
    private var storedCapacityML: Double { didSet { defaults.set(storedCapacityML, forKey: Keys.capacity) } }
    var exploreAllCharacteristics: Bool {
        didSet {
            defaults.set(exploreAllCharacteristics, forKey: Keys.exploreAll)
            var options = model.client.options
            options.subscribeToAllNotifying = exploreAllCharacteristics
            model.client.options = options
        }
    }

    var readUnknownOnConnect: Bool {
        didSet {
            defaults.set(readUnknownOnConnect, forKey: Keys.readUnknown)
            var options = model.client.options
            options.readUnknownCharacteristicsOnConnect = readUnknownOnConnect
            model.client.options = options
        }
    }

    var unit: VolumeUnit {
        didSet {
            defaults.set(unit.rawValue, forKey: Keys.unit)
            publishSnapshot()
            // The unit decides how close counts as reached, which can change a streak.
            refreshStreakSoon()
            Task { await rescheduleReminders() }
        }
    }
    var dailyGoalML: Double {
        didSet {
            defaults.set(dailyGoalML, forKey: Keys.goal)
            publishSnapshot()
            // Which days count as reached moves with the goal, so the streak does too.
            refreshStreakSoon()
            Task { await rescheduleReminders() }
        }
    }
    var reminders: ReminderSettings {
        didSet {
            if let data = try? JSONEncoder().encode(reminders) { defaults.set(data, forKey: Keys.reminders) }
            // The window is what the pace marker on every ring is drawn from.
            publishSnapshot()
            Task { await rescheduleReminders() }
        }
    }
    private(set) var notificationsAuthorized = false
    /// Shown by the Today tab when the goal is first reached each day.
    var showCelebration = false
    private var lastCelebratedDay: String? {
        get { defaults.string(forKey: Keys.celebratedDay) }
        set { defaults.set(newValue, forKey: Keys.celebratedDay) }
    }

    var flashLEDOnDrink: Bool { didSet { defaults.set(flashLEDOnDrink, forKey: Keys.flashLED) } }
    var flashLEDOnGoal: Bool { didSet { defaults.set(flashLEDOnGoal, forKey: Keys.flashGoalLED) } }
    /// Say hello with a green glow when the bottle connects. Off by default: the PRO 2
    /// reconnects about four times an hour, and a light on each of those is a light for
    /// nothing. Off means the handshake's own flash is put out instead.
    var glowOnConnect: Bool {
        didSet {
            defaults.set(glowOnConnect, forKey: Keys.glowOnConnect)
            var options = model.client.options
            options.ledOnConnect = glowOnConnect ? LEDPattern.greenGlow.rawValue : 0x00
            model.client.options = options
        }
    }
    /// Parts of the PRO 2 init left out on the next connect. The reminder schedule is
    /// out by default; the rest are for finding what the bottle flashes red about — see
    /// `PRO2InitPart`. Takes effect on the next connection.
    var pro2InitOmits: Set<PRO2InitPart> {
        didSet {
            defaults.set(pro2InitOmits.map(\.rawValue).sorted(), forKey: Keys.pro2InitOmits)
            var options = model.client.options
            options.pro2InitOmits = pro2InitOmits
            model.client.options = options
        }
    }
    /// Let the bottle glow on its own hourly schedule.
    var bottleGlowReminders: Bool {
        get { !pro2InitOmits.contains(.reminderSlots) }
        set { if newValue { pro2InitOmits.remove(.reminderSlots) } else { pro2InitOmits.insert(.reminderSlots) } }
    }
    var drinkLEDByte: Int { didSet { defaults.set(drinkLEDByte, forKey: Keys.ledByte) } }
    var ledStopEnabled: Bool { didSet { defaults.set(ledStopEnabled, forKey: Keys.ledStop) } }
    var ledStopByte: Int { didSet { defaults.set(ledStopByte, forKey: Keys.ledStopByte) } }
    var ledStopDelay: Double { didSet { defaults.set(ledStopDelay, forKey: Keys.ledStopDelay) } }

    var handshakeMode: BottleClientOptions.HandshakeMode {
        didSet {
            defaults.set(handshakeMode.rawValue, forKey: Keys.handshake)
            var options = model.client.options
            options.handshake = handshakeMode
            model.client.options = options
        }
    }

    /// Ids of widget and watch drinks already folded into `entries`, echoed back in the
    /// snapshot so the watch knows to stop counting them itself.
    var adoptedDrinkIDs: [UUID] = [] { didSet { defaults.set(adoptedDrinkIDs.map(\.uuidString), forKey: Keys.adopted) } }
    /// Ids of drinks the watch asked to delete, so a copy of one arriving late — the
    /// watch sends a drink twice, and a deletion can overtake the slower route — is not
    /// adopted after the deletion has been carried out.
    var deletedDrinkIDs: [UUID] = [] { didSet { defaults.set(deletedDrinkIDs.map(\.uuidString), forKey: Keys.deleted) } }

    /// The most recent time the zero moved, so the Bottle tab can say it happened.
    struct ZeroMove: Equatable {
        var shiftML: Double
        var date: Date
    }
    private(set) var lastZeroMove: ZeroMove?

    private(set) var healthTodayML: Double?
    /// Whether Health lets this app write water, as of the last time it said. Kept between
    /// launches, because asking can take as long as Health likes and the app has to be able
    /// to open without the answer.
    private(set) var healthAuthorized: Bool {
        didSet {
            guard healthAuthorized != oldValue else { return }
            defaults.set(healthAuthorized, forKey: Keys.healthAuthorized)
            // Days read without Health are missing what other apps logged.
            entriesRevision &+= 1
            refreshStreakSoon()
        }
    }
    /// Drinks on their way to Health.
    private(set) var healthWritesInFlight: Set<UUID> = []
    /// Today's water samples written by *other* apps (ours are already in `entries`).
    private(set) var externalTodaySamples: [WaterSample] = []
    var lastError: String?

    private let defaults = UserDefaults.standard
    private let entriesURL: URL
    private let pendingHealthDeletionsURL: URL

    private enum Keys {
        static let autoLog = "app.autoLogToHealth"
        static let healthAuthorized = "app.healthAuthorized"
        static let source = "app.intakeSource"
        static let minimumLog = "app.minimumLogML"
        static let capacity = "app.capacityML"
        static let handshake = "app.handshakeMode"
        static let exploreAll = "app.exploreAllCharacteristics"
        static let readUnknown = "app.readUnknownOnConnect"
        static let flashLED = "app.flashLEDOnDrink"
        static let flashGoalLED = "app.flashLEDOnGoal"
        static let glowOnConnect = "app.glowOnConnect"
        static let pro2InitOmits = "app.pro2InitOmits"
        static let autoConnect = "app.autoConnect"
        static let unit = "app.unit"
        static let goal = "app.dailyGoalML"
        static let reminders = "app.reminders"
        static let celebratedDay = "app.lastCelebratedDay"
        static let ledByte = "app.drinkLEDByte"
        static let ledStop = "app.ledStopEnabled"
        static let ledStopByte = "app.ledStopByte"
        static let ledStopDelay = "app.ledStopDelay"
        static let tracker = "app.trackerConfiguration"
        static let adopted = "app.adoptedDrinkIDs"
        static let deleted = "app.deletedDrinkIDs"
    }

    init() {
        var options = BottleClientOptions()
        options.restoreIdentifier = "com.rickybloomfield.HidrateTestApp.central"
        let storedHandshake = UserDefaults.standard.string(forKey: Keys.handshake)
            .flatMap(BottleClientOptions.HandshakeMode.init(rawValue:)) ?? .auto
        options.handshake = storedHandshake
        handshakeMode = storedHandshake
        let exploreAll = UserDefaults.standard.bool(forKey: Keys.exploreAll)
        options.subscribeToAllNotifying = exploreAll
        exploreAllCharacteristics = exploreAll
        let readUnknown = UserDefaults.standard.object(forKey: Keys.readUnknown) as? Bool ?? false
        options.readUnknownCharacteristicsOnConnect = readUnknown
        readUnknownOnConnect = readUnknown
        unit = defaults.string(forKey: Keys.unit).flatMap(VolumeUnit.init(rawValue:)) ?? .ounces
        dailyGoalML = defaults.object(forKey: Keys.goal) as? Double ?? (64 * VolumeUnit.mlPerOunce)
        reminders = (defaults.data(forKey: Keys.reminders)).flatMap { try? JSONDecoder().decode(ReminderSettings.self, from: $0) } ?? ReminderSettings()
        flashLEDOnDrink = defaults.object(forKey: Keys.flashLED) as? Bool ?? true
        flashLEDOnGoal = defaults.object(forKey: Keys.flashGoalLED) as? Bool ?? true
        let glow = defaults.object(forKey: Keys.glowOnConnect) as? Bool ?? false
        options.ledOnConnect = glow ? LEDPattern.greenGlow.rawValue : 0x00
        glowOnConnect = glow
        var omits = (defaults.stringArray(forKey: Keys.pro2InitOmits)).map { Set($0.compactMap(PRO2InitPart.init(rawValue:))) }
            ?? [.reminderSlots]
        // Dev only: launch with `-pro2Omits a,b,c` to leave those parts of the PRO 2 init
        // out for this run alone, without touching the setting — for bisecting what the
        // bottle reacts to, one relaunch per test.
        let args = ProcessInfo.processInfo.arguments
        var omitsSource = "setting"
        if let i = args.firstIndex(of: "-pro2Omits"), i + 1 < args.count {
            omits = Set(args[i + 1].split(separator: ",").compactMap { PRO2InitPart(rawValue: String($0)) })
            omitsSource = "launch argument"
        }
        // Or from a file dropped into Documents with `devicectl device copy to`, which
        // reaches the app however it was launched — CoreBluetooth relaunches it itself,
        // and a launch argument doesn't survive that.
        if let documents = try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false),
           let text = try? String(contentsOf: documents.appendingPathComponent("pro2-omits.txt"), encoding: .utf8),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            omits = Set(text.split(whereSeparator: { $0 == "," || $0.isWhitespace })
                .compactMap { PRO2InitPart(rawValue: String($0)) })
            omitsSource = "Documents/pro2-omits.txt"
        }
        options.pro2InitOmits = omits
        pro2InitOmits = omits
        let omitsNote = "pro2 init omits (\(omitsSource)): \(omits.map(\.rawValue).sorted().joined(separator: ","))"
        drinkLEDByte = defaults.object(forKey: Keys.ledByte) as? Int ?? Int(LEDPattern.drinkSuccess.rawValue)
        ledStopEnabled = defaults.object(forKey: Keys.ledStop) as? Bool ?? true
        ledStopByte = defaults.object(forKey: Keys.ledStopByte) as? Int ?? 0x00 // best guess for "off"
        ledStopDelay = defaults.object(forKey: Keys.ledStopDelay) as? Double ?? 2.0
        model = HidrateBottleModel(client: HidrateBottleClient(options: options))

        autoLogToHealth = defaults.object(forKey: Keys.autoLog) as? Bool ?? true
        healthAuthorized = defaults.bool(forKey: Keys.healthAuthorized)
        intakeSource = defaults.string(forKey: Keys.source).flatMap(IntakeSource.init(rawValue:)) ?? .weight
        minimumLogML = defaults.object(forKey: Keys.minimumLog) as? Double ?? 15
        storedCapacityML = defaults.object(forKey: Keys.capacity) as? Double ?? BottleCalibration.capacityML(ounces: 21)
        autoConnect = defaults.object(forKey: Keys.autoConnect) as? Bool ?? true
        roster = BottleRosterStore.load() ?? BottleRoster()
        // One-time: adopt the confirmed blue-glow drink colour (0xB0) for anyone who was
        // left on an exploratory byte before the LED map was known.
        if !defaults.bool(forKey: "app.migratedDrinkLED") {
            defaults.set(true, forKey: "app.migratedDrinkLED")
            drinkLEDByte = Int(LEDPattern.drinkSuccess.rawValue)
        }
        let support = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        entriesURL = support.appendingPathComponent("intake-entries.json")
        pendingHealthDeletionsURL = support.appendingPathComponent("pending-health-deletions.json")
        migrateSingleBottleIfNeeded()
        adoptABottleIfNoneIsInUse()
        // Before anything can arrive from the radio: a reading is only meaningful through
        // the calibration of the bottle it came from.
        if let active = roster.active { model.activate(store: active.store()) }
        adoptedDrinkIDs = (defaults.stringArray(forKey: Keys.adopted) ?? []).compactMap(UUID.init(uuidString:))
        deletedDrinkIDs = (defaults.stringArray(forKey: Keys.deleted) ?? []).compactMap(UUID.init(uuidString:))
        loadEntries()
        loadPendingHealthDeletions()
        sessionLog.write(omitsNote)

        if let data = defaults.data(forKey: Keys.tracker),
           let configuration = try? JSONDecoder().decode(LevelTracker.Configuration.self, from: data) {
            model.trackerConfiguration = configuration
        }

        PhoneWatchLink.shared.activate { [weak self] drink in
            self?.adopt(drink)
        } onDeletion: { [weak self] deletion in
            await self?.remove(deletion)
        } currentSnapshot: { [weak self] in
            guard let self else { return HydrationSnapshot() }
            await self.catchUp()
            return self.snapshot
        } log: { [weak self] line in
            self?.sessionLog.write(line)
        }
        model.onLevelChange = { [weak self] event in self?.handle(event) }
        model.onSettledReading = { [weak self] reading in
            if let line = reading.logLine { self?.sessionLog.write(line) }
        }
        model.onZeroMoved = { [weak self] shiftML in
            guard let self else { return }
            sessionLog.write(String(format: "zero moved by %.0f mL", shiftML))
            lastZeroMove = ZeroMove(shiftML: shiftML, date: Date())
            publishSnapshot()
        }
        model.onSip = { [weak self] record in self?.handle(record) }
        model.onEvent = { [weak self] event in
            self?.sessionLog.record(event)
            self?.absorb(event)
        }

        sessionLog.write("restored \(model.restoredStateDescription)")
        // The phone can be locked when CoreBluetooth relaunches this app, and a locked
        // phone's preferences read back empty. Pick them up the moment they can be read.
        NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            // Hop rather than assert: an isolation check that fails is a crash, and this
            // is not worth crashing over. (The watch app crashed on exactly that.)
            Task { @MainActor in
                self?.reloadPersistedBottleState()
                // Health opens with the phone, so this is the first chance to take out
                // the samples of drinks deleted while it was locked, and to write the
                // ones it refused.
                await self?.flushHealthDeletions()
                await self?.retryHealthWrites()
            }
        }
        if autoConnect, let active = roster.active {
            model.use(active)
        } else if autoConnect {
            model.reconnectLastBottle()
        }
        startListeningForTheClosestBottle()
        startHealthObserver()
        adoptPendingDrinks()
        // Always write once at launch, so a fresh install has a real snapshot to read
        // rather than whatever the defaults happen to be.
        publishSnapshot(force: true)
        absorbGroupDiagnostics()
        Task { await refreshHealthTotal() }
        refreshStreakSoon()
    }

    /// Re-read the calibration and level saved on disk if the launch came up without
    /// them. Without this the session runs uncalibrated and logs nothing it measures.
    func reloadPersistedBottleState() {
        // The bottle list is the first thing to recover: which bottle is in use decides
        // which calibration is the one to reload.
        if roster.bottles.isEmpty {
            // Only when there is something to pick up: assigning the empty roster back to
            // itself would save it, once per foreground, for nothing.
            if let stored = BottleRosterStore.load(), !stored.bottles.isEmpty { roster = stored }
            migrateSingleBottleIfNeeded()
            adoptABottleIfNoneIsInUse()
            if let active = roster.active {
                sessionLog.write("recovered the bottle list; using \(active.displayName)")
                model.activate(store: active.store())
                if autoConnect, !model.isConnected { model.use(active) }
                applyProximityListening()
            }
        }
        guard model.reloadPersistedStateIfNeeded() else { return }
        sessionLog.write("recovered state unreadable at launch: \(model.restoredStateDescription)")
        publishSnapshot()
    }

    // MARK: - Bottles

    var activeBottle: SavedBottle? { roster.active }

    func isActive(_ bottle: SavedBottle) -> Bool { roster.activeID == bottle.id }

    /// Signal strength for a bottle, as the selector currently hears it.
    func strength(of bottle: SavedBottle) -> Double? { selector.strength(of: bottle.id) }

    /// The app used to hold one bottle in one pair of defaults keys. Carry that bottle
    /// into the list under the keys it already has, so its calibration, its level and the
    /// day it is in the middle of all survive the move.
    private func migrateSingleBottleIfNeeded() {
        guard roster.bottles.isEmpty, let name = model.client.lastBottleName, !name.isEmpty else { return }
        var bottle = SavedBottle(
            name: name,
            peripheralID: model.client.lastBottleIdentifier,
            storeKeyPrefix: "HidrateKit"
        )
        bottle.calibrationCapacityML = storedCapacityML
        roster = BottleRoster(bottles: [bottle], activeID: bottle.id)
        sessionLog.write("carried \(name) into the bottle list")
    }

    /// A list with bottles on it and nothing in use has no way back on its own, since
    /// nothing is heard until something is connected to. Take the first one.
    private func adoptABottleIfNoneIsInUse() {
        guard roster.activeID == nil, let first = roster.bottles.first else { return }
        roster.activeID = first.id
    }

    /// Take on a bottle found by the scanner and start using it.
    @discardableResult
    func addBottle(_ discovered: DiscoveredBottle) -> SavedBottle {
        var bottle = roster[discovered.name] ?? SavedBottle(name: discovered.name)
        bottle.peripheralID = discovered.id
        roster[bottle.id] = bottle
        sessionLog.write("added bottle \(bottle.name)")
        use(bottle, byHand: true)
        return bottle
    }

    /// Make this the bottle in use. By hand means it was chosen rather than overheard, so
    /// it gets a full turn before the radio is allowed to change its mind.
    func use(_ bottle: SavedBottle, byHand: Bool) {
        if byHand {
            autoConnect = true
            selector.pin(bottle.id)
        }
        if roster.activeID != bottle.id { sessionLog.write("using \(bottle.displayName)") }
        roster.activeID = bottle.id
        model.use(bottle)
        applyProximityListening()
    }

    func rename(_ bottle: SavedBottle, to nickname: String) {
        guard var stored = roster[bottle.id] else { return }
        stored.nickname = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        roster[bottle.id] = stored
    }

    /// Stop connecting to the bottle in use until you ask again.
    func disconnectActive() {
        autoConnect = false
        model.disconnect()
        applyProximityListening()
        sessionLog.write("disconnected by hand")
    }

    /// Remove a bottle and everything saved about it, and move on to another if there is one.
    func forget(_ bottle: SavedBottle) {
        let wasInUse = roster.activeID == bottle.id
        if wasInUse { model.disconnect() }
        selector.forget(bottle.id)
        lastFedSighting[bottle.id] = nil
        roster.remove(id: bottle.id)
        sessionLog.write("forgot bottle \(bottle.name)")
        if wasInUse {
            model.activate(store: nil)
            model.client.forgetLastBottle()
            if let next = roster.bottles.first { use(next, byHand: true) }
        }
        applyProximityListening()
    }

    /// Listening for the other bottles is only worth the radio time when there is a
    /// choice to be made.
    private func applyProximityListening() {
        model.setProximityListening(autoConnect && roster.bottles.count > 1)
    }

    private func startListeningForTheClosestBottle() {
        applyProximityListening()
        proximityTask?.cancel()
        proximityTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard let self else { return }
                self.reconsiderTheClosestBottle()
            }
        }
    }

    /// Hand the radio's latest to the selector and act on what it says.
    func reconsiderTheClosestBottle() {
        guard autoConnect, roster.bottles.count > 1 else { return }
        let now = Date()
        for sighting in model.bottles {
            guard roster[sighting.name] != nil else { continue }
            // Only a sighting that is actually new: re-feeding a stale row would keep a
            // bottle sounding present long after it stopped advertising.
            guard lastFedSighting[sighting.name].map({ sighting.lastSeen > $0 }) ?? true else { continue }
            lastFedSighting[sighting.name] = sighting.lastSeen
            selector.heard(sighting.name, rssi: sighting.rssi, at: sighting.lastSeen)
        }
        // The connected bottle stops advertising, so it is asked for its own strength.
        if let name = roster.activeID, let rssi = model.connectedRSSI, let at = model.connectedRSSIAt,
           lastFedSighting[name].map({ at > $0 }) ?? true {
            lastFedSighting[name] = at
            selector.heard(name, rssi: rssi, at: at)
        }
        guard let chosen = selector.choose(from: roster.bottles.map(\.id), now: now),
              chosen != roster.activeID, let bottle = roster[chosen] else { return }
        sessionLog.write("\(bottle.displayName) is closer; switching to it")
        use(bottle, byHand: false)
    }

    /// Keep the saved record of the bottle in use current with what the link says.
    ///
    /// Read from the event rather than from the model: this runs before the model has
    /// taken the event in, so the model still holds the previous answer.
    private func absorb(_ event: BottleEvent) {
        guard var bottle = roster.active else { return }
        switch event {
        case .deviceInformation(let info):
            bottle.absorb(deviceInformation: info, capacityML: nil, batteryPercent: nil)
        case .battery(let level):
            bottle.batteryPercent = level
        case .bottleConfig(let config):
            bottle.capacityML = config.capacityML
        case .connection(let state):
            guard case .ready = state else { return }
            bottle.lastConnectedAt = Date()
            bottle.peripheralID = model.client.lastBottleIdentifier ?? bottle.peripheralID
        default:
            return
        }
        guard bottle != roster[bottle.id] else { return }
        roster[bottle.id] = bottle
    }

    // MARK: - Tracker configuration

    var trackerConfiguration: LevelTracker.Configuration {
        get { model.trackerConfiguration }
        set {
            model.trackerConfiguration = newValue
            if let data = try? JSONEncoder().encode(newValue) { defaults.set(data, forKey: Keys.tracker) }
        }
    }

    // MARK: - Intake

    var todayEntries: [IntakeEntry] {
        entries.filter { Calendar.current.isDateInToday($0.date) }
    }

    /// Everything you drank today: this app's drinks plus water logged in Health by other apps.
    var todayTotalML: Double {
        todayEntries.reduce(0) { $0 + $1.volumeML } + externalTodaySamples.reduce(0) { $0 + $1.milliliters }
    }

    enum TodayItem: Identifiable, Equatable {
        case entry(IntakeEntry)
        case health(WaterSample)

        var id: String {
            switch self {
            case .entry(let e): "e-\(e.id.uuidString)"
            case .health(let s): "h-\(s.id.uuidString)"
            }
        }
        var date: Date {
            switch self { case .entry(let e): e.date; case .health(let s): s.date }
        }
        var volumeML: Double {
            switch self { case .entry(let e): e.volumeML; case .health(let s): s.milliliters }
        }
        /// This app's own drinks can go; a sample another app wrote to Health is its to
        /// remove.
        var isDeletable: Bool {
            if case .entry = self { return true }
            return false
        }
    }

    /// Today's drinks from every source, newest first.
    var todayItems: [TodayItem] {
        (todayEntries.map(TodayItem.entry) + externalTodaySamples.map(TodayItem.health))
            .sorted { $0.date > $1.date }
    }

    /// Water per day for the last `days` days.
    ///
    /// Counted the same way a single day is on screen, which is the point: Apple Health
    /// for everything that reached it, plus this app's own drinks that did not. Reading
    /// Health alone left a day's row disagreeing with the day itself for any drink the
    /// app holds but Health never got — and no amount of reloading would settle it,
    /// because the two were adding up different things.
    func dailyTotals(days: Int, calendar: Calendar = .current) async -> [Date: Double] {
        // The window Health is asked for, so a caller paging back sees the app's own
        // entries bounded the same way.
        let cutoff = calendar.date(byAdding: .day, value: -(days - 1), to: calendar.startOfDay(for: Date()))
        func inWindow(_ entry: IntakeEntry) -> Bool { cutoff.map { entry.date >= $0 } ?? true }

        var totals: [Date: Double] = [:]
        var health: [Date: Double]?
        if HealthKitWaterLogger.isAvailable, healthAuthorized {
            health = try? await self.health.dailyTotalsML(days: days)
        }
        if let health, !health.isEmpty {
            for (day, ml) in health { totals[calendar.startOfDay(for: day), default: 0] += ml }
            // Health still reports the samples of drinks deleted while it was sealed;
            // they are gone from the list, so they come off the day's number too.
            for deletion in pendingHealthDeletions where cutoff.map({ deletion.date >= $0 }) ?? true {
                let day = calendar.startOfDay(for: deletion.date)
                totals[day] = max((totals[day] ?? 0) - deletion.volumeML, 0)
            }
        }
        for entry in entries where inWindow(entry) {
            // Health already counted the ones it has.
            guard health == nil || entry.healthKitUUID == nil else { continue }
            totals[calendar.startOfDay(for: entry.date), default: 0] += entry.volumeML
        }
        return totals
    }

    func entries(on day: Date, calendar: Calendar = .current) -> [IntakeEntry] {
        entries.filter { calendar.isDate($0.date, inSameDayAs: day) }
    }

    /// Everything drunk on a given day, the app's own and other apps' Health samples,
    /// newest first. Today's is held in memory; any other day is read from Health.
    func items(on day: Date, calendar: Calendar = .current) async -> [TodayItem] {
        if calendar.isDateInToday(day) { return todayItems }
        let mine = entries(on: day)
        var external: [WaterSample] = []
        if HealthKitWaterLogger.isAvailable, healthAuthorized {
            let start = calendar.startOfDay(for: day)
            let end = calendar.date(byAdding: .day, value: 1, to: start) ?? day
            let written = Set(mine.compactMap(\.healthKitUUID))
            external = ((try? await health.samples(from: start, to: end)) ?? [])
                .filter { !$0.isFromThisApp && !written.contains($0.id) }
        }
        return (mine.map(TodayItem.entry) + external.map(TodayItem.health))
            .sorted { $0.date > $1.date }
    }

    private func handle(_ event: LevelChangeEvent) {
        let across = event.acrossGapSeconds.map { " across \(Int(($0 / 60).rounded())) min" } ?? ""
        sessionLog.write("levelChange \(event.change) raw=\(event.stableRaw)\(across)")
        guard intakeSource == .weight, case .drink(let volume, let from, let to) = event.change else { return }
        // Measured across a gap, the amount is the drop less the drift the zero was
        // allowed, and the time is the middle of the gap: an estimate, and shown as one.
        let entry = IntakeEntry(
            id: event.id, date: event.date, volumeML: volume.rounded(), source: .weight,
            rawBefore: Int(from.rounded()), rawAfter: Int(to.rounded()),
            approximate: event.acrossGapSeconds != nil
        )
        add(entry)
    }

    private func handle(_ record: SipRecord) {
        guard intakeSource == .bottleSips, record.hasPayload, record.percentOfCapacity > 0 else { return }
        let calibration = model.calibration
        guard record.isPlausible(rawUnitsPerML: calibration?.rawUnitsPerML, capacityML: capacityML) else {
            lastError = "Ignored an implausible sip record (\(record.percentOfCapacity)%)."
            return
        }
        let entry = IntakeEntry(
            id: record.id, date: record.receivedAt, volumeML: record.volumeML(capacityML: capacityML).rounded(),
            source: .sipFrame, rawBefore: record.rawWeightBefore, rawAfter: record.rawWeightAfter
        )
        add(entry)
    }

    func addManual(volumeML: Double, at date: Date = Date(), id: UUID = UUID(), source: IntakeEntry.Source = .manual) {
        add(IntakeEntry(id: id, date: date, volumeML: volumeML, source: source))
    }

    private func add(_ drink: IntakeEntry) {
        var entry = drink
        let goesToHealth = autoLogToHealth && entry.volumeML >= minimumLogML
        entry.meantForHealth = goesToHealth
        sessionLog.write("intake \(Int(entry.volumeML))mL source=\(entry.source.rawValue) autoLog=\(goesToHealth)")
        if flashLEDOnDrink, !entry.source.isHandLogged, model.isConnected {
            flashDrinkLED()
        }
        entries.insert(entry, at: 0)
        if entries.count > 2000 { entries.removeLast(entries.count - 2000) }
        if goesToHealth {
            Task { await logToHealth(entry, firstTry: true) }
        }
        checkGoalReached()
    }

    // MARK: - Goal

    var goalProgress: Double { dailyGoalML > 0 ? min(todayTotalML / dailyGoalML, 1) : 0 }
    /// How far round a second lap of the ring, once the goal is beaten.
    var goalOverflow: Double { dailyGoalML > 0 ? min(max(todayTotalML / dailyGoalML - 1, 0), 1) : 0 }
    var remainingML: Double { max(dailyGoalML - todayTotalML, 0) }
    var goalReachedToday: Bool { unit.reachedGoal(todayTotalML, goalML: dailyGoalML) }

    // MARK: - Pace

    /// Where you'd have to be by now to finish the goal by the end of the day's drinking
    /// window (the reminder From/Until times).
    var paceTargetML: Double { dailyGoalML * reminders.paceFraction() }
    var isOnTrack: Bool { todayTotalML >= paceTargetML }

    /// Where the pace tick sits on the ring, or nil when there's nothing worth marking:
    /// before the window opens, after it closes, or once the goal is in.
    var paceMarker: Double? {
        guard !goalReachedToday else { return nil }
        let fraction = reminders.paceFraction()
        return fraction > 0 && fraction < 1 ? fraction : nil
    }

    /// Consecutive days at goal ending today. Reads the same daily totals Progress does,
    /// so the streak on Today and the streak on Progress are the same number.
    ///
    /// Cached rather than computed per screen: working it out means a long Health query,
    /// and the Today tab has a page per day, each of which would otherwise run its own.
    private(set) var streakDays = 0

    /// How far back a streak is looked for to begin with. A run that reaches the edge of
    /// the window is looked for again over twice the span, until it ends inside one: a
    /// fixed window reported every streak longer than itself as its own length, and the
    /// number then sat at 399 day after day.
    private static let streakLookbackDays = 400
    /// Where the widening stops: a Health history longer than this is nobody's.
    private static let streakLookbackLimitDays = 366 * 30
    private var streakTask: Task<Void, Never>?

    /// Ask for a new streak. Coalesced, because a burst of sips would otherwise each
    /// start their own long Health query.
    func refreshStreakSoon() {
        streakTask?.cancel()
        streakTask = Task { [weak self] in await self?.refreshStreak() }
    }

    func refreshStreak(calendar: Calendar = .current) async {
        var days = Self.streakLookbackDays
        while true {
            let totals = await dailyTotals(days: days, calendar: calendar)
            guard !Task.isCancelled else { return }
            let streak = TodayFacts.streak(in: totals, goalML: dailyGoalML,
                                           todayTotalML: todayTotalML, unit: unit,
                                           calendar: calendar)
            // The window holds today and `days - 1` days before it, and the run is counted
            // from today or from yesterday: one of `days - 1` or more has reached the
            // window's first day and may go on past it.
            if streak < days - 1 || days >= Self.streakLookbackLimitDays {
                streakDays = streak
                return
            }
            sessionLog.write("streak of \(streak) reaches the \(days)-day window's edge; looking further back")
            days = min(days * 2, Self.streakLookbackLimitDays)
        }
    }

    /// Everything either Today screen needs about today. `streak` is passed in because it
    /// costs a Health query, so the screen loads it once and keeps it.
    func todayFacts(streak: Int, items: [TodayItem]) -> TodayFacts {
        let entries = items.compactMap { item -> IntakeEntry? in
            if case .entry(let entry) = item { return entry }
            return nil
        }
        return TodayFacts(totalML: todayTotalML,
                          goalML: dailyGoalML,
                          unit: unit,
                          paceTargetML: paceTargetML,
                          paceFraction: reminders.paceFraction(),
                          windowStartMinutes: reminders.startMinutes,
                          windowEndMinutes: reminders.endMinutes,
                          streak: streak,
                          drinkCount: items.count,
                          // Drinks read back out of Health are already in it by
                          // definition; only the app's own can have failed to land.
                          allInHealth: healthAuthorized && entries.allSatisfy { $0.healthKitUUID != nil })
    }

    private static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f
    }()

    /// Celebrate the first time the goal is crossed each day: in-app confetti, a success
    /// haptic, and the bottle's own goal light.
    private func checkGoalReached() {
        guard goalReachedToday else { return }
        let today = Self.dayKeyFormatter.string(from: Date())
        guard lastCelebratedDay != today else { return }
        lastCelebratedDay = today
        showCelebration = true
        sessionLog.write("goal reached: \(Int(todayTotalML))mL of \(Int(dailyGoalML))mL")
        if flashLEDOnGoal, model.isConnected { model.client.setLED(.goalAchieved) }
    }

    // MARK: - Reminders

    func setRemindersEnabled(_ enabled: Bool) async {
        if enabled {
            notificationsAuthorized = await ReminderScheduler.requestAuthorization()
            reminders.enabled = notificationsAuthorized
        } else {
            reminders.enabled = false
        }
    }

    func rescheduleReminders() async {
        await ReminderScheduler.apply(reminders, goalML: dailyGoalML, totalML: todayTotalML)
    }

    func refreshNotificationStatus() async {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        notificationsAuthorized = status == .authorized || status == .provisional
    }

    // MARK: - Formatting

    func volume(_ ml: Double) -> String { unit.format(ml) }
    func volumeNumber(_ ml: Double) -> String { unit.number(ml) }

    /// How a drink stands with Apple Health.
    enum HealthState: Equatable {
        case saved, saving, notSaved
        case failed(String)
    }

    /// Looked up by id, so a screen holding a copy of the drink still hears how it went.
    func healthState(of entry: IntakeEntry) -> HealthState {
        let entry = entries.first { $0.id == entry.id } ?? entry
        if entry.healthKitUUID != nil { return .saved }
        if healthWritesInFlight.contains(entry.id) { return .saving }
        return entry.healthError.map(HealthState.failed) ?? .notSaved
    }

    /// Save to Health, tapped. Says whether Health took the drink, for whoever was tapped
    /// to show; the reason it didn't stays with the drink rather than going to the alert,
    /// which can't come up over the sheet the button is on.
    func saveToHealth(_ entry: IntakeEntry) async -> Bool {
        await logToHealth(entry, quietly: true)
        let saved = healthState(of: entry) == .saved
        AccessibilityNotification.Announcement(saved ? "Saved to Health" : "Couldn't save to Health").post()
        return saved
    }

    /// Write one drink to Health. `quietly` keeps a failure out of the alert: a retry
    /// nobody asked for shouldn't greet them with an error when the app next opens.
    ///
    /// Unless it is the drink's `firstTry`, Health is asked first whether it has it. An
    /// earlier write can have landed without the app living to hear of it, and writing
    /// again would count the drink twice.
    func logToHealth(_ entry: IntakeEntry, quietly: Bool = false, firstTry: Bool = false) async {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }), entries[index].healthKitUUID == nil else { return }
        sessionLog.write("healthkit write \(Int(entry.volumeML))mL for \(entry.id)")
        // Health can sit on a write for as long as it likes, and each catch-up meanwhile
        // would send the same drink again, all of them landing when it comes back.
        guard healthWritesInFlight.insert(entry.id).inserted else {
            return sessionLog.write("healthkit write of \(entry.id) is already waiting on Health")
        }
        // On disk before Health is asked for anything: if the app closes while it waits,
        // this is all that says the drink is still owed.
        if entries[index].meantForHealth != true { entries[index].meantForHealth = true }
        do {
            if !firstTry { try await claimEarlierWrite(of: entry.id) }
            // Read only now, since it can have been corrected or deleted while Health was
            // looking, or turned out to be there already.
            guard let written = entries.first(where: { $0.id == entry.id }), written.healthKitUUID == nil else {
                healthWritesInFlight.remove(entry.id)
                return await refreshHealthTotal()
            }
            var metadata: [String: String] = [
                HealthKitWaterLogger.MetadataKey.source: written.source.rawValue,
                HealthKitWaterLogger.MetadataKey.eventID: entry.id.uuidString,
            ]
            if let before = written.rawBefore { metadata[HealthKitWaterLogger.MetadataKey.rawBefore] = String(before) }
            if let after = written.rawAfter { metadata[HealthKitWaterLogger.MetadataKey.rawAfter] = String(after) }
            let device = WaterSourceDevice(deviceInformation: model.deviceInformation, localIdentifier: model.connectedBottleName)
            let uuid = try await health.logWater(milliliters: written.volumeML, at: written.date, device: device, metadata: metadata)
            healthWritesInFlight.remove(entry.id)
            if let index = entries.firstIndex(where: { $0.id == entry.id }), entries[index].volumeML == written.volumeML, entries[index].date == written.date {
                entries[index].healthKitUUID = uuid
                entries[index].healthError = nil
            } else {
                // Deleted or corrected while Health had it: what was written is not what
                // the app holds any more, so it comes out, and a correction goes in.
                pendingHealthDeletions.append(PendingHealthDeletion(uuid: uuid, date: written.date, volumeML: written.volumeML))
                await flushHealthDeletions()
                if let current = entries.first(where: { $0.id == entry.id }), autoLogToHealth, current.volumeML >= minimumLogML {
                    await logToHealth(current, quietly: quietly)
                }
            }
            await refreshHealthTotal()
        } catch {
            healthWritesInFlight.remove(entry.id)
            sessionLog.write("healthkit write of \(entry.id) failed: \(error.localizedDescription)")
            if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[index].healthError = error.localizedDescription
            }
            if !quietly { lastError = "HealthKit: \(error.localizedDescription)" }
        }
    }

    /// Take over a sample an earlier write of this drink left in Health. One that no longer
    /// matches, because the drink was corrected or deleted since, is taken out instead.
    private func claimEarlierWrite(of id: UUID) async throws {
        for sample in try await health.samples(eventID: id) {
            // Already on its way out, from a correction made earlier.
            guard !pendingHealthDeletions.contains(where: { $0.uuid == sample.id }) else { continue }
            if let index = entries.firstIndex(where: { $0.id == id }), entries[index].healthKitUUID == nil,
               abs(entries[index].volumeML - sample.milliliters) < 0.5,
               abs(entries[index].date.timeIntervalSince(sample.date)) < 1 {
                sessionLog.write("Health already had \(id)")
                entries[index].healthKitUUID = sample.id
                entries[index].healthError = nil
            } else {
                pendingHealthDeletions.append(PendingHealthDeletion(uuid: sample.id, date: sample.date, volumeML: sample.milliliters))
            }
        }
        await flushHealthDeletions()
    }

    /// Whether a drink that isn't in Health should be. Of those logged before that was
    /// kept, every one, as long as saving automatically has never been switched off.
    private func isOwedToHealth(_ entry: IntakeEntry) -> Bool {
        guard entry.healthKitUUID == nil, entry.volumeML >= minimumLogML else { return false }
        return entry.healthError != nil || entry.meantForHealth ?? (defaults.object(forKey: Keys.autoLog) == nil)
    }

    /// Whether the app will go on trying to save its unsaved drinks without being asked.
    var retriesHealthWrites: Bool { HealthKitWaterLogger.isAvailable && healthAuthorized && autoLogToHealth }

    /// Try again for every drink Health should have and doesn't. A drink arriving from the
    /// watch is written the moment it is adopted, which is often in the background with
    /// the phone locked, and Health's helper can refuse the call then. And a write Health
    /// never answers ends with the app: drinks added while Health was down, and the app
    /// closed soon after, sat in the app and never in Health, because only a write that
    /// had failed was tried again and these had not got as far as failing. One logged
    /// while auto-logging was off was never meant to go.
    ///
    /// Not while the phone is locked: Health can't be asked what it has then.
    func retryHealthWrites() async {
        guard HealthKitWaterLogger.isAvailable, autoLogToHealth else { return }
        let owed = entries.filter { isOwedToHealth($0) && !healthWritesInFlight.contains($0.id) }
        guard !owed.isEmpty else { return }
        guard UIApplication.shared.isProtectedDataAvailable else {
            return sessionLog.write("\(owed.count) Health write(s) waiting: the phone is locked")
        }
        // Asked rather than remembered: at launch the answer held is last time's, and leave
        // to write given since would go unused until the app was next opened.
        healthAuthorized = await health.canWrite
        guard healthAuthorized else { return }
        sessionLog.write("retrying \(owed.count) Health write(s)")
        for entry in owed { await logToHealth(entry, quietly: true) }
    }

    /// Correct a logged drink's amount or time.
    ///
    /// A Health sample can't be changed once written, so one that reached Health is
    /// removed and rewritten. The entry keeps its id either way, which is what stops a
    /// widget or watch drink being adopted a second time.
    func update(_ entry: IntakeEntry, volumeML: Double, at date: Date) async {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        if let uuid = entries[index].healthKitUUID {
            // Owed to Health rather than waited for: the old sample is gone from the app
            // either way, and a sealed store shouldn't stop a correction.
            pendingHealthDeletions.append(PendingHealthDeletion(uuid: uuid, date: entries[index].date, volumeML: entries[index].volumeML))
            entries[index].healthKitUUID = nil
        }
        entries[index].volumeML = volumeML.rounded()
        entries[index].date = date
        entries[index].healthError = nil
        sessionLog.write("edited \(Int(entries[index].volumeML))mL at \(Format.time.string(from: date))")
        await flushHealthDeletions()
        // Looked up again: the list can have changed while Health was being waited for.
        if let current = entries.first(where: { $0.id == entry.id }), autoLogToHealth, current.volumeML >= minimumLogML {
            await logToHealth(current)
        }
        await refreshHealthTotal()
    }

    /// Remove a drink, from the app and from Apple Health.
    func delete(_ entry: IntakeEntry) async {
        await delete([entry])
    }

    /// Remove drinks, from the app and from Apple Health.
    ///
    /// The rows go at once and Health catches up behind them. Deleting a sample can take
    /// seconds, and a row that sits there through them reads as a tap that didn't land —
    /// so it gets tapped again, and again, each one racing the last. Going first also
    /// makes the second tap harmless: there is no longer an entry with that id to find.
    ///
    /// Health may also refuse outright, and the drink still goes. Its store is sealed
    /// while the phone is locked, and a locked phone in a pocket is exactly where a
    /// deletion from the watch finds it; the sample is written down as owed instead and
    /// taken out when the store next opens. Putting the drink back, which is what used to
    /// happen, had it reappear on the wrist a moment after being swiped away.
    ///
    /// A drink the bottle measured came off the level the app carries for it, and a
    /// deleted one usually wasn't a drink at all, so its water goes back. A hand-logged
    /// drink never touched the bottle, so the model hears only about the bottle's own.
    func delete(_ toDelete: [IntakeEntry]) async {
        let ids = Set(toDelete.map(\.id))
        let removed = entries.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        for entry in removed {
            sessionLog.write("delete \(Int(entry.volumeML))mL at \(Format.time.string(from: entry.date))\(entry.healthKitUUID == nil ? "" : " (in Health)")")
        }
        entries.removeAll { ids.contains($0.id) }
        // One append rather than one per drink: each assignment saves the file and moves
        // the revision every screen is watching.
        pendingHealthDeletions += removed.compactMap { entry in
            entry.healthKitUUID.map { PendingHealthDeletion(uuid: $0, date: entry.date, volumeML: entry.volumeML) }
        }
        for entry in removed where entry.source == .weight {
            model.removeLevelChange(id: entry.id, volumeML: entry.volumeML, date: entry.date)
        }
        if removed.contains(where: { $0.source == .weight }), let level = model.believedLevelML {
            sessionLog.write("level after delete \(Int(level))mL")
        }
        await flushHealthDeletions()
        await refreshHealthTotal()
    }

    /// Take the samples of deleted drinks out of Health, as many as it will let go of.
    /// Whatever it keeps is tried again at the next catch-up and the moment the phone
    /// unlocks. Not tried at all while the phone is locked: the store is sealed then, and
    /// every attempt would fail the same way.
    func flushHealthDeletions() async {
        guard !pendingHealthDeletions.isEmpty, HealthKitWaterLogger.isAvailable else { return }
        guard UIApplication.shared.isProtectedDataAvailable else {
            return sessionLog.write("\(pendingHealthDeletions.count) Health deletion(s) waiting: the phone is locked")
        }
        for deletion in pendingHealthDeletions {
            do {
                try await health.deleteWater(uuid: deletion.uuid)
                pendingHealthDeletions.removeAll { $0.uuid == deletion.uuid }
                sessionLog.write("healthkit deleted \(Int(deletion.volumeML))mL sample \(deletion.uuid)")
            } catch {
                sessionLog.write("healthkit delete of \(deletion.uuid) kept for later: \(error.localizedDescription)")
            }
        }
    }

    /// Flash the bottle LED for a drink: show the colour byte, then send the "off" byte
    /// after a short delay so it does not keep looping.
    func flashDrinkLED() {
        model.client.setLED(rawByte: UInt8(drinkLEDByte & 0xFF))
        guard ledStopEnabled else { return }
        let stop = UInt8(ledStopByte & 0xFF)
        let delay = ledStopDelay
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            self?.model.client.setLED(rawByte: stop)
        }
    }

    // MARK: - HealthKit

    func requestHealthAccess() async {
        do {
            try await health.requestAuthorization()
            healthAuthorized = await health.canWrite
            if !healthAuthorized { lastError = "Health access was not granted for water intake." }
            startHealthObserver()
            await refreshHealthTotal()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func refreshHealthTotal() async {
        guard HealthKitWaterLogger.isAvailable else { return }
        healthAuthorized = await health.canWrite
        healthTodayML = try? await health.todayTotalML()
        if let samples = try? await health.todaySamples() {
            let mine = Set(entries.compactMap(\.healthKitUUID))
            externalTodaySamples = samples.filter { !$0.isFromThisApp && !mine.contains($0.id) }
        }
        checkGoalReached()
        publishSnapshot()
    }

    /// Watch Health so water logged in other apps appears without a manual refresh, and
    /// ask to be woken for it so the widget and the watch don't wait for the next launch.
    private func startHealthObserver() {
        guard HealthKitWaterLogger.isAvailable else { return }
        health.startObservingWater { [weak self] finished in
            Task { @MainActor in
                await self?.refreshHealthTotal()
                finished()
            }
        }
        Task { [health] in
            guard await health.canWrite else { return }
            try? await health.enableBackgroundDelivery()
        }
    }

    /// One pass of catching up, for a background refresh: take over anything logged on the
    /// widget or the watch, re-read Health, prod a stalled bottle connection, and push the
    /// result back out.
    func backgroundRefresh() async {
        sessionLog.write("background refresh")
        reloadPersistedBottleState()
        reconsiderTheClosestBottle()
        model.client.nudgeReconnect()
        await catchUp()
        // Reminders are laid down two days at a time and only for the slots you're behind
        // for, so they have to be re-laid even on a day when nothing else changed.
        await rescheduleReminders()
    }

    // MARK: - Calibration

    func saveCalibration(emptyRaw: Double, fullRaw: Double) {
        let calibration = BottleCalibration(emptyRaw: emptyRaw, fullRaw: fullRaw, capacityML: capacityML)
        sessionLog.write(String(format: "calibration saved empty=%.1f full=%.1f capacity=%.0f scale=%.3f raw/mL", emptyRaw, fullRaw, capacityML, calibration.rawUnitsPerML))
        model.calibration = calibration
        if model.isConnected { model.client.setLED(.greenGlow) }
    }

    /// What the app believes is still in the bottle, when that is enough to have been a
    /// drink. A bottle marked empty while the app thought otherwise usually means the
    /// drink that emptied it measured short, so Empty offers to log this.
    var remainingInBottleML: Double? {
        guard let level = model.believedLevelML, level >= model.trackerConfiguration.minDrinkML else { return nil }
        return level.rounded()
    }

    /// The bottle is empty: set the zero at the reading in hand, keeping the scale, and
    /// first log what the app thought was left if asked to. Returns how far the zero
    /// moved, or nil without a steady reading.
    @discardableResult
    func markEmpty(loggingRemainder: Bool) -> Double? {
        guard model.stableRaw != nil else {
            lastError = Self.noSteadyReading
            return nil
        }
        // Logged before the zero moves, so it is dated before the level was set outright
        // and deleting it later puts nothing back into a bottle declared empty.
        if loggingRemainder, let remaining = remainingInBottleML {
            sessionLog.write("marked empty with \(Int(remaining))mL believed left; logging it")
            add(IntakeEntry(id: UUID(), date: Date(), volumeML: remaining, source: .emptied))
        }
        return model.markEmpty()
    }

    /// The bottle is full: the level becomes its capacity and the zero moves to match the
    /// reading in hand. Returns how far the zero moved, or nil without a steady reading.
    @discardableResult
    func markFull() -> Double? {
        guard let shift = model.markFull() else {
            lastError = Self.noSteadyReading
            return nil
        }
        return shift
    }

    private static let noSteadyReading = "No steady reading yet. Set the bottle on a flat surface and wait a few seconds."

    func clearCalibration() {
        model.calibration = nil
    }

    // MARK: - Persistence

    private func loadEntries() {
        guard let data = try? Data(contentsOf: entriesURL),
              let decoded = try? JSONDecoder().decode([IntakeEntry].self, from: data) else { return }
        entries = decoded
    }

    private func saveEntries() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: entriesURL, options: .atomic)
    }

    private func loadPendingHealthDeletions() {
        guard let data = try? Data(contentsOf: pendingHealthDeletionsURL),
              let decoded = try? JSONDecoder().decode([PendingHealthDeletion].self, from: data) else { return }
        pendingHealthDeletions = decoded
    }

    private func savePendingHealthDeletions() {
        guard let data = try? JSONEncoder().encode(pendingHealthDeletions) else { return }
        try? data.write(to: pendingHealthDeletionsURL, options: .atomic)
    }
}

// MARK: - Formatting helpers

enum Format {
    static func ml(_ value: Double) -> String {
        "\(Int(value.rounded())) mL"
    }

    static func mlAndOz(_ value: Double) -> String {
        let oz = value / BottleCalibration.millilitersPerUSFluidOunce
        return "\(Int(value.rounded())) mL · \(String(format: "%.1f", oz)) oz"
    }

    static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .medium
        return f
    }()

    static let dateTime: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()
}
