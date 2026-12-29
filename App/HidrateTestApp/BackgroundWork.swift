import BackgroundTasks
import HidrateKit
import UIKit

/// Keeps the app useful while it isn't on screen.
///
/// Four things wake it: CoreBluetooth restoring the bottle connection, WatchConnectivity
/// delivering a drink from the wrist, a tap on the widget, and HealthKit reporting water
/// logged by another app. All four need `AppState` to exist before the UI does, which is
/// what this delegate is for. On top of them, a periodic refresh catches whatever slipped
/// through, such as a bottle whose connection went stale.
final class AppDelegate: NSObject, UIApplicationDelegate {
    static let refreshTaskIdentifier = "com.rickybloomfield.HidrateTestApp.refresh"

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Building it here rather than waiting for the first view means a background
        // launch still re-creates the central manager and activates the watch session.
        let app = AppState.shared
        // Who launched us matters when reading the log later: a launch in the background
        // is the system's — CoreBluetooth bringing the bottle back, most likely — and one
        // in the foreground is a tap on the icon. The Bluetooth key alone never showed up
        // in sixteen launches, so the state is written beside it.
        let inBackground = application.applicationState == .background
        let keys = launchOptions?.keys.map(\.rawValue).sorted().joined(separator: ", ") ?? "none"
        app.sessionLog.write("launched in the \(inBackground ? "background" : "foreground"), options: \(keys)")
        if launchOptions?[.bluetoothCentrals] != nil {
            app.sessionLog.write("relaunched by CoreBluetooth")
        }

        // Registration has to happen before this method returns. On the main queue because
        // this closure belongs to the main actor, and Swift checks: with no queue named,
        // iOS calls it on one of its own and every refresh is a crash.
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshTaskIdentifier, using: .main) { task in
            Self.handle(task)
        }
        return true
    }

    private static func handle(_ task: BGTask) {
        // Ask for the next one first: if this pass is cut short, the chain still continues.
        scheduleRefresh()
        let turn = RefreshTurn(task)
        let work = Task { @MainActor in
            await AppState.shared.backgroundRefresh()
            turn.end(success: true)
        }
        // Called on whichever queue iOS likes, so it hops to end the turn.
        task.expirationHandler = { @Sendable in
            work.cancel()
            Task { @MainActor in turn.end(success: false) }
        }
    }

    /// Ask for a pass in about fifteen minutes. iOS decides when it actually runs, based
    /// on how the app is used; asking more often than this does not make it any sooner.
    static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // A refresh that does run writes "background refresh" at the start of a line;
            // the same words inside a watchlog line are the watch's own.
            let reason = "\(error)"
            Task { @MainActor in AppState.shared.sessionLog.write("background refresh not scheduled: \(reason)") }
        }
    }
}

/// One background refresh, ended once: by the work finishing, or by iOS calling time on it.
/// The work can be left waiting on Health for longer than the turn lasts, and iOS kills an
/// app that lets a turn run out without ending it.
@MainActor
private final class RefreshTurn {
    private var task: BGTask?

    init(_ task: BGTask) { self.task = task }

    func end(success: Bool) {
        task?.setTaskCompleted(success: success)
        task = nil
    }
}

/// Keeps the app from being suspended until it is released, or until iOS says time is up,
/// for work that outlives whatever woke the app.
@MainActor
final class BackgroundHold {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init(_ name: String) {
        // Not weak: iOS kills an app whose time runs out with the task still open, so
        // whoever made this being gone must not stop it being ended.
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { self.release() }
    }

    func release() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
