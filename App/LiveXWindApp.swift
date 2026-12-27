import SwiftUI
import BackgroundTasks
import WidgetKit

@main
struct LiveXWindApp: App {
    @UIApplicationDelegateAdaptor(PushDelegate.self) private var pushDelegate
    @Environment(\.scenePhase) private var scenePhase

    init() {
        BackgroundRefresh.register()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { BackgroundRefresh.schedule() }
        }
    }
}

/// Réveil périodique en arrière-plan : rafraîchit le cache partagé, les widgets
/// et l'activité en direct même quand l'app est fermée (cadence décidée par iOS).
enum BackgroundRefresh {
    static let identifier = "com.xavierkain.livexwind.refresh"

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let task = task as? BGAppRefreshTask else { return }
            handle(task)
        }
    }

    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date().addingTimeInterval(10 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    private static func handle(_ task: BGAppRefreshTask) {
        schedule()
        let work = Task { @MainActor in
            let store = SharedStore.shared
            let catalog = store.catalog
            let activity = LiveActivityManager.shared
            // La balise affichée, et celle de l'activité en direct : ce ne sont
            // pas forcément les mêmes, et chacune garde son propre relevé.
            let wanted = catalog.balises.filter {
                $0.key == catalog.selectedKey || $0.key == activity.pinnedKey
            }
            for balise in wanted {
                let snapshot = await BaliseClient(balise: balise).loadSnapshot()
                guard snapshot.hasReading, !Task.isCancelled else { continue }
                if balise.key == activity.pinnedKey {
                    await activity.update(
                        with: snapshot, unit: store.unit,
                        secondaries: store.activitySecondaries
                            .filter { $0 != balise.key }
                            .compactMap { store.loadSnapshot(key: $0) })
                }
                if !store.serverHandlesAlerts || snapshot.alertsAreBlind {
                    await NotificationManager.evaluateAndNotify(snapshot: snapshot, unit: store.unit)
                }
            }
            WidgetCenter.shared.reloadAllTimelines()
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = { work.cancel() }
    }
}
