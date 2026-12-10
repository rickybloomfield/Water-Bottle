import AppIntents

/// The widget's one-tap amounts. Compiled into the app as well as the widget, because from
/// iOS 27 it runs in the app: only the app can write to Apple Health and reach the watch,
/// and a tap handled in the widget had to wait for something else to launch the app before
/// it did either. Each target says what logging means there, in `WidgetTap`.
struct LogDrinkIntent: AppIntent {
    static let title: LocalizedStringResource = "Log Water"
    static let description = IntentDescription("Adds an amount of water to today's total.")
    /// Only ever invoked from a widget button, with an amount already chosen.
    static let isDiscoverable = false

    /// In the app, launched in the background if it isn't running. Before iOS 27 there is no
    /// asking, and a widget's button runs in the widget.
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @Parameter(title: "Millilitres")
    var milliliters: Double

    init() {}

    init(milliliters: Double) {
        self.milliliters = milliliters
    }

    func perform() async throws -> some IntentResult {
        await WidgetTap.log(volumeML: milliliters)
        return .result()
    }
}
