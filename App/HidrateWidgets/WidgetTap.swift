/// A tapped amount handled in the widget, which is where it runs before iOS 27. The widget
/// can't reach Health or the watch, so it parks the drink in the shared queue: it counts
/// toward the widget's total straight away, and the app adopts it next time it runs.
enum WidgetTap {
    static func log(volumeML: Double) async {
        HydrationStore.addPendingDrink(volumeML: volumeML, origin: .widget)
        HydrationStore.reloadWidgets()
    }
}
