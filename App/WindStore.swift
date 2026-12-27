import Combine
import Foundation
import SwiftUI
import WidgetKit

/// L'état de l'app : un instantané par balise suivie, et un seul.
///
/// L'écran de détail, la liste des spots et la carte lisent tous ici. Ils avaient
/// chacun leur copie, relue à leur rythme, d'où une balise « hors ligne » dans un
/// onglet et bien vivante dans l'autre.
@MainActor
final class WindStore: ObservableObject {
    /// Ce qu'on a sous les yeux, donc ce qu'il faut tenir à jour de près.
    enum Scope { case detail, spots, map }

    @Published private(set) var snapshots: [String: WindSnapshot] = [:]
    /// Balises en cours de relecture.
    @Published private(set) var refreshing: Set<String> = []
    @Published private(set) var catalog: BaliseCatalog

    @Published var unit: WindUnit {
        didSet {
            guard unit != oldValue else { return }
            SharedStore.shared.unit = unit
            Task {
                // Le serveur construit ses push dans cette unité : il doit la connaître
                // tout de suite, sinon activité et alertes restent dans l'ancienne.
                await syncAlerts(for: catalog.balises)
                await updateActivity()
            }
        }
    }

    /// Seuils de la balise affichée, chaque spot a les siens.
    @Published var alerts: AlertSettings {
        didSet {
            guard alerts != oldValue, !isSwitchingSpot else { return }
            SharedStore.shared.setAlertSettings(alerts, for: catalog.selectedKey)
            scheduleAlertSync(for: catalog.selected)
        }
    }

    @Published var serverURL: String {
        didSet {
            guard serverURL != oldValue else { return }
            SharedStore.shared.serverURL = serverURL
            Task { await checkServer() }
        }
    }
    @Published private(set) var serverReachable: Bool?
    @Published private(set) var serverDetail: String?

    /// Balises affichées sous la principale dans l'activité en direct.
    @Published private(set) var activitySecondaries: [String] {
        didSet {
            guard activitySecondaries != oldValue else { return }
            SharedStore.shared.activitySecondaries = activitySecondaries
        }
    }
    @Published private(set) var notificationsAuthorized = false

    let liveActivity = LiveActivityManager.shared

    private struct Job {
        let id = UUID()
        var task: Task<Void, Never>?
    }

    private static let maxJobs = 4
    private static let summaryEvery: TimeInterval = 45

    private var scope = Scope.detail
    private var engine: Task<Void, Never>?
    private var jobs: [String: Job] = [:]
    private var attempts: [String: Date] = [:]
    private var summaryTask: Task<Void, Never>?
    private var nextSummary = Date.distantPast
    /// Faux tant que le résumé du serveur n'a pas répondu : inutile de relire dix
    /// balises à la source s'il s'apprête à toutes les donner.
    private var summarySettled = false
    private var isSwitchingSpot = false
    private var alertsToSync: Set<String> = []
    private var alertsTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init() {
        let stored = Demo.isOn ? Demo.catalog : SharedStore.shared.catalog
        catalog = stored
        unit = Demo.isOn ? .knots : SharedStore.shared.unit
        alerts = SharedStore.shared.alertSettings(for: stored.selectedKey)
        serverURL = SharedStore.shared.serverURL
        activitySecondaries = SharedStore.shared.activitySecondaries
        for balise in stored.balises {
            snapshots[balise.key] = Demo.isOn ? Demo.snapshot(for: balise)
                : SharedStore.shared.loadSnapshot(key: balise.key)
        }

        // LiveActivityManager est un ObservableObject imbriqué : sans ce relais,
        // la vue ne se redessine pas quand son état change (bouton figé).
        liveActivity.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // L'Apple Watch ne peut pas écrire côté serveur : elle nous demande le
        // changement de spot, et c'est nous qui l'appliquons et le propageons.
        NotificationCenter.default.publisher(for: WatchLink.selectionRequested)
            .compactMap { $0.userInfo?["id"] as? Int }
            .sink { [weak self] id in
                Task { @MainActor in self?.select(baliseID: id) }
            }
            .store(in: &cancellables)
    }

    // MARK: Lecture

    var balise: Balise { catalog.selected }
    var snapshot: WindSnapshot { snapshots[catalog.selectedKey] ?? .placeholder(balise: balise) }
    var isLoading: Bool { refreshing.contains(catalog.selectedKey) }

    func isRefreshing(_ balise: Balise) -> Bool { refreshing.contains(balise.key) }

    func hasAlerts(_ balise: Balise) -> Bool {
        SharedStore.shared.alertSettings(for: balise.key).enabled
    }

    // MARK: Actualisation

    /// App au premier plan : on relit tout de suite, puis chaque balise à son heure.
    func resume() {
        guard !Demo.isOn else { return }
        liveActivity.resume()
        guard engine == nil else { return }
        nextSummary = .distantPast
        summarySettled = false
        refresh(balise)
        engine = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// App en arrière-plan. Les lectures en cours sont abandonnées **et oubliées** :
    /// au retour elles doivent repartir aussitôt. Leur trace faisait croire qu'on
    /// venait de lire, et l'écran gardait ses vieux chiffres vingt secondes de plus.
    func pause() {
        engine?.cancel()
        engine = nil
        summaryTask?.cancel()
        summaryTask = nil
        for (key, job) in jobs {
            job.task?.cancel()
            attempts[key] = nil
        }
        jobs = [:]
        refreshing = []
    }

    func show(_ scope: Scope) {
        self.scope = scope
        if engine != nil { tick() }
    }

    private func tick() {
        let now = Date()
        if now >= nextSummary, summaryTask == nil { loadSummary() }
        for balise in watched {
            guard jobs.count < Self.maxJobs else { return }
            if balise.key != catalog.selectedKey && !summarySettled { continue }
            if isDue(balise, now: now) { refresh(balise) }
        }
    }

    /// La balise affichée d'abord, puis celles de l'activité, puis le reste quand
    /// la liste ou la carte est à l'écran.
    private var watched: [Balise] {
        let activity = Set([liveActivity.pinnedKey].compactMap { $0 }
            + (liveActivity.isActive ? activitySecondaries : []))
        let others = catalog.balises.filter {
            $0.key != catalog.selectedKey && (scope != .detail || activity.contains($0.key))
        }
        return [catalog.selected] + others
    }

    private func isDue(_ balise: Balise, now: Date) -> Bool {
        guard jobs[balise.key] == nil else { return false }
        let known = snapshots[balise.key]
        let lastLook = [attempts[balise.key], known?.fetchedAt].compactMap { $0 }.max()
        return RefreshPolicy.nextLook(readingAt: known?.current.date,
                                      period: known?.periodSeconds ?? 600,
                                      freshness: known?.freshness(at: now) ?? .unknown,
                                      lastLook: lastLook, now: now) <= now
    }

    /// Relit une balise. Deux demandes simultanées n'en font qu'une.
    @discardableResult
    private func refresh(_ balise: Balise) -> Task<Void, Never>? {
        guard !Demo.isOn else { return nil }
        let key = balise.key
        if let job = jobs[key] { return job.task }

        var job = Job()
        let id = job.id
        attempts[key] = .now
        refreshing.insert(key)
        job.task = Task { [weak self] in
            let fresh = await BaliseClient(balise: balise).loadSnapshot { [weak self] partial in
                await self?.receive(partial, job: id)
            }
            await self?.finish(fresh, key: key, job: id)
        }
        jobs[key] = job
        return job.task
    }

    /// Un progrès de la lecture en cours. Une lecture abandonnée entre-temps ne
    /// compte plus : c'est ce qui affichait le vent d'un spot sous le nom d'un autre.
    private func receive(_ snapshot: WindSnapshot, job id: UUID) {
        guard jobs[snapshot.baliseKey]?.id == id else { return }
        adopt([snapshot])
    }

    private func finish(_ snapshot: WindSnapshot, key: String, job id: UUID) {
        guard jobs[key]?.id == id else { return }
        jobs[key] = nil
        refreshing.remove(key)
        adopt([snapshot])
    }

    /// Résumé du serveur : tous les spots en une requête.
    private func loadSummary() {
        nextSummary = Date().addingTimeInterval(Self.summaryEvery)
        summaryTask = Task { [weak self] in
            let spots = await SpotsOverview.load()
            guard !Task.isCancelled, let self else { return }
            self.apply(spots)
            self.summaryTask = nil
            self.summarySettled = true
            if spots.isEmpty { self.nextSummary = Date().addingTimeInterval(20) }
        }
    }

    private func apply(_ spots: [SpotSummary]) {
        adopt(spots.compactMap { spot in
            guard let balise = catalog.balises.first(where: { $0.key == spot.key }),
                  let light = spot.snapshot(for: balise) else { return nil }
            var assembly = SnapshotAssembly(balise: balise, cached: snapshots[balise.key])
            return assembly.absorb(feed: light) ? assembly.snapshot() : nil
        })
    }

    /// Seule porte d'entrée des relevés dans l'app.
    private func adopt(_ incoming: [WindSnapshot]) {
        var updated = snapshots
        var news: [WindSnapshot] = []
        for snapshot in incoming where snapshot.hasReading {
            let known = updated[snapshot.baliseKey]
            // Jamais en arrière : une source lente peut répondre après une rapide.
            if let known, known.hasReading, known.current.date > snapshot.current.date { continue }
            updated[snapshot.baliseKey] = snapshot
            if known?.current.date != snapshot.current.date { news.append(snapshot) }
        }
        snapshots = updated
        guard !news.isEmpty else { return }

        for snapshot in news { SharedStore.shared.save(snapshot: snapshot) }
        if news.contains(where: { $0.baliseKey == catalog.selectedKey }) {
            WidgetCenter.shared.reloadAllTimelines()
        }
        let activityKeys = Set([liveActivity.pinnedKey].compactMap { $0 } + activitySecondaries)
        let touchesActivity = news.contains { activityKeys.contains($0.baliseKey) }
        Task {
            if touchesActivity { await updateActivity() }
            for snapshot in news { await notifyIfNeeded(snapshot) }
        }
    }

    /// Le serveur envoie les alertes dès qu'il est joignable. On ne s'en charge que
    /// s'il ne l'est pas, ou s'il ne reçoit plus cette balise-là.
    private func notifyIfNeeded(_ snapshot: WindSnapshot) async {
        guard !SharedStore.shared.serverHandlesAlerts || snapshot.alertsAreBlind else { return }
        await NotificationManager.evaluateAndNotify(snapshot: snapshot, unit: unit)
    }

    /// Tirer pour actualiser, sur la balise affichée.
    func refreshNow() async {
        await refresh(balise)?.value
    }

    /// Tirer pour actualiser, sur la liste : toutes les balises, quatre à la fois.
    func refreshAll() async {
        nextSummary = .distantPast
        var queue = catalog.balises[...]
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<Self.maxJobs {
                if let next = queue.popFirst() { group.addTask { await self.refresh(next)?.value } }
            }
            while await group.next() != nil {
                if let next = queue.popFirst() { group.addTask { await self.refresh(next)?.value } }
            }
        }
    }

    // MARK: Activité en direct

    var pinnedBalise: Balise? {
        catalog.balises.first { $0.key == liveActivity.pinnedKey }
    }

    func isPinned(_ balise: Balise) -> Bool { liveActivity.pinnedKey == balise.key }

    /// Appoints dans l'ordre choisi, sans la principale.
    private var secondarySnapshots: [WindSnapshot] {
        activitySecondaries.filter { $0 != liveActivity.pinnedKey }.compactMap { snapshots[$0] }
    }

    /// Épingle ce spot en activité en direct, ou l'arrête s'il l'est déjà.
    func toggleActivity(for balise: Balise) async {
        if isPinned(balise) {
            await liveActivity.stop()
            return
        }
        if snapshots[balise.key]?.hasReading != true { await refresh(balise)?.value }
        guard let snapshot = snapshots[balise.key], snapshot.hasReading else {
            liveActivity.lastError = "\(balise.name) n'a aucun relevé à afficher"
            return
        }
        activitySecondaries.removeAll { $0 == balise.key }
        await liveActivity.start(snapshot: snapshot, unit: unit,
                                 secondaries: activitySecondaries.compactMap { snapshots[$0] })
    }

    /// Toujours avec le relevé du spot épinglé, jamais celui de la balise affichée.
    private func updateActivity() async {
        guard let key = liveActivity.pinnedKey, let snapshot = snapshots[key], snapshot.hasReading else { return }
        await liveActivity.update(with: snapshot, unit: unit, secondaries: secondarySnapshots)
    }

    /// Balises proposables en appoint : toutes sauf celle de l'activité.
    var secondaryCandidates: [Balise] {
        catalog.balises.filter { $0.key != liveActivity.pinnedKey }
    }

    func toggleSecondary(_ balise: Balise) {
        if let index = activitySecondaries.firstIndex(of: balise.key) {
            activitySecondaries.remove(at: index)
        } else if activitySecondaries.count < 2 {
            activitySecondaries.append(balise.key)
        }
        Task { await updateActivity() }
    }

    // MARK: Balises

    /// Affiche une balise. Ne touche pas à l'activité en direct.
    func select(baliseID: Int) {
        guard catalog.selectedID != baliseID,
              catalog.balises.contains(where: { $0.id == baliseID }) else { return }
        catalog.selectedID = baliseID
        selectionChanged()
    }

    /// Lien posé sur l'activité en direct et le widget : `livexwind://spot/wg-2667`.
    func open(_ url: URL) -> Bool {
        guard url.scheme == "livexwind", url.host() == "spot",
              let balise = catalog.balises.first(where: { $0.key == url.lastPathComponent }) else { return false }
        select(baliseID: balise.id)
        return true
    }

    private func selectionChanged() {
        isSwitchingSpot = true
        alerts = SharedStore.shared.alertSettings(for: catalog.selectedKey)
        isSwitchingSpot = false
        persistCatalog()
        refresh(catalog.selected)
    }

    /// Ajoute une balise depuis un lien collé (ou un numéro). La source est
    /// déduite du lien ; `fallback` tranche quand on n'a qu'un numéro.
    @discardableResult
    func addBalise(from input: String, fallback: BaliseProvider = .ffvl) async throws -> Balise {
        guard let parsed = Balise.parseLink(input, fallback: fallback) else {
            throw WindError.unknownBalise
        }
        let candidate = Balise(code: parsed.code, name: "Balise \(parsed.code)", provider: parsed.provider)
        return addBalise(try await BaliseClient(balise: candidate).fetchBalise())
    }

    /// Ajoute un capteur choisi dans la liste d'une source qui en publie une.
    @discardableResult
    func addBalise(_ balise: Balise) -> Balise {
        catalog.add(balise)
        snapshots[balise.key] = snapshots[balise.key] ?? SharedStore.shared.loadSnapshot(key: balise.key)
        selectionChanged()
        return balise
    }

    func removeBalise(id: Int) async {
        guard let removed = catalog.balises.first(where: { $0.id == id }) else { return }
        let wasSelected = catalog.selectedID == id
        catalog.remove(id: id)
        guard !catalog.balises.contains(removed) else { return }   // la dernière reste

        jobs.removeValue(forKey: removed.key)?.task?.cancel()
        refreshing.remove(removed.key)
        snapshots[removed.key] = nil
        activitySecondaries.removeAll { $0 == removed.key }
        if isPinned(removed) { await liveActivity.stop() }
        if wasSelected { selectionChanged() } else { persistCatalog() }
    }

    private func persistCatalog() {
        SharedStore.shared.catalog = catalog
        CloudSync.push(catalog: catalog, unit: unit)
        let catalog = catalog
        Task { try? await ServerClient.shared.syncBalises(catalog) }
    }

    /// Restaure spots et seuils depuis iCloud si un autre appareil (ou une
    /// réinstallation) a une version plus récente.
    func adoptCloudState() {
        guard !Demo.isOn, let restored = CloudSync.adoptIfNewer() else { return }
        catalog = restored
        for balise in restored.balises where snapshots[balise.key] == nil {
            snapshots[balise.key] = SharedStore.shared.loadSnapshot(key: balise.key)
        }
        isSwitchingSpot = true
        alerts = SharedStore.shared.alertSettings(for: restored.selectedKey)
        isSwitchingSpot = false
        unit = SharedStore.shared.unit
        refresh(restored.selected)
    }

    // MARK: Serveur et alertes

    func checkServer() async {
        guard !Demo.isOn else { return }
        do {
            let health = try await ServerClient.shared.health()
            serverReachable = health.ok
            serverDetail = health.apns_configured
                ? "Joignable. Il envoie les alertes et tient l'activité en direct à jour, app fermée."
                : "Joignable, mais sa clé de notification est absente."
            await ServerReach.shared.noteReachable()
            await syncAlerts(for: catalog.balises)
            try? await ServerClient.shared.syncBalises(catalog)
        } catch {
            serverReachable = false
            serverDetail = "Injoignable, sans doute hors Tailscale. Les relevés passent par le miroir public ; alertes et activité en direct attendent l'app."
        }
    }

    /// Un curseur de seuil émet une valeur par cran : on attend qu'il se pose.
    private func scheduleAlertSync(for balise: Balise) {
        alertsToSync.insert(balise.key)
        alertsTask?.cancel()
        alertsTask = Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            let changed = catalog.balises.filter { alertsToSync.contains($0.key) }
            alertsToSync = []
            CloudSync.push(catalog: catalog, unit: unit)
            await syncAlerts(for: changed)
        }
    }

    /// Le serveur garde les seuils de son côté pour pouvoir notifier app fermée.
    /// Les envois partent ensemble : en série, quinze spots prenaient leur temps.
    private func syncAlerts(for balises: [Balise]) async {
        let unit = unit
        let settings = balises.map { ($0, SharedStore.shared.alertSettings(for: $0.key)) }
        let delivered = await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            for (balise, alerts) in settings {
                group.addTask {
                    do {
                        try await ServerClient.shared.pushAlertSettings(alerts, for: balise, unit: unit)
                        return true
                    } catch {
                        return false
                    }
                }
            }
            var all = true
            for await pushed in group where !pushed { all = false }
            return all
        }
        SharedStore.shared.serverHandlesAlerts = delivered
        serverReachable = delivered
    }

    func refreshNotificationStatus() async {
        notificationsAuthorized = await NotificationManager.isAuthorized()
    }

    func enableAlerts() async {
        let granted = await NotificationManager.requestAuthorization()
        notificationsAuthorized = granted
        alerts.enabled = granted
    }
}
