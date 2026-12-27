import ActivityKit
import Foundation

/// L'activité en direct, attachée à **un** spot choisi à la main.
///
/// Elle ne suit pas la balise affichée : consulter un autre spot la laisse en
/// place. Seuls trois gestes la changent, l'épingler ailleurs, l'arrêter dans
/// l'app, ou la balayer sur l'écran verrouillé.
@MainActor
final class LiveActivityManager: ObservableObject {
    /// Partagé, et réveillé dès le lancement du processus : iOS démarre l'app en
    /// arrière-plan, sans aucun écran, pour lui remettre un jeton.
    static let shared = LiveActivityManager()

    private typealias WindActivity = Activity<WindActivityAttributes>

    /// Clé de la balise épinglée, conservée d'un lancement à l'autre.
    @Published private(set) var pinnedKey: String? = SharedStore.shared.activityBaliseKey {
        didSet { SharedStore.shared.activityBaliseKey = pinnedKey }
    }
    /// Le serveur a reçu le jeton : il tient l'activité à jour, app fermée.
    @Published private(set) var serverFollows = false
    @Published var lastError: String?

    var isActive: Bool { pinnedKey != nil }

    private var unit = SharedStore.shared.unit
    private var secondaries = SharedStore.shared.activitySecondaries
    private var followers: [String: Task<Void, Never>] = [:]
    private var watchers: [Task<Void, Never>] = []
    private var sentTokens: Set<String> = []

    // MARK: Contenu

    static func state(from snapshot: WindSnapshot, unit: WindUnit,
                      secondaries: [WindSnapshot] = []) -> WindActivityAttributes.ContentState {
        let trend = snapshot.history.suffix(18).compactMap(\.averageKmh)
        let r = snapshot.current
        let extras = secondaries.prefix(2).map { other in
            WindActivityAttributes.SecondaryWind(
                name: other.baliseName,
                averageKmh: other.current.averageKmh ?? 0,
                gustKmh: other.current.gustKmh ?? 0,
                directionDegrees: other.current.directionDegrees ?? 0,
                isOffline: other.freshness() == .offline
            )
        }
        return .init(
            averageKmh: r.averageKmh ?? 0,
            gustKmh: r.gustKmh ?? 0,
            minKmh: r.minKmh ?? 0,
            directionDegrees: r.directionDegrees ?? 0,
            directionLabel: r.compass,
            temperature: r.temperature,
            readingEpoch: r.date.timeIntervalSince1970,
            trendKmh: trend.isEmpty ? [r.averageKmh ?? 0] : trend,
            unitRaw: unit.rawValue,
            secondaries: extras.isEmpty ? nil : Array(extras)
        )
    }

    private static func content(_ snapshot: WindSnapshot, unit: WindUnit,
                                secondaries: [WindSnapshot]) -> ActivityContent<WindActivityAttributes.ContentState> {
        // Péremption alignée sur le silence mesuré de la balise, comme côté
        // serveur : passé ce délai, l'activité se grise d'elle-même.
        ActivityContent(state: state(from: snapshot, unit: unit, secondaries: secondaries),
                        staleDate: snapshot.current.date.addingTimeInterval(max(snapshot.silenceLimit, 300)))
    }

    /// Spot d'une activité. Celles d'avant la V2 ne portent que son numéro.
    private func key(of activity: WindActivity) -> String? {
        activity.attributes.baliseKey
            ?? SharedStore.shared.catalog.balises.first { $0.id == activity.attributes.baliseID }?.key
    }

    // MARK: Suivi

    /// À chaque retour au premier plan : se remettre d'accord avec ce qui
    /// s'affiche vraiment, et avec le serveur.
    func resume() {
        if watchers.isEmpty {
            // Une activité relancée par le serveur naît sans l'app. iOS nous
            // réveille pour récupérer son jeton : sans cette écoute, le serveur
            // ne le recevait jamais, la croyait morte et en relançait une autre,
            // toutes les heures.
            watchers.append(Task { [weak self] in
                for await activity in WindActivity.activityUpdates {
                    self?.settle(preferring: activity)
                }
            })
            watchers.append(Task { [weak self] in
                for await token in WindActivity.pushToStartTokenUpdates {
                    await self?.sendStartToken(token.hexString)
                }
            })
        }
        settle()
        Task {
            if let token = WindActivity.pushToStartToken { await sendStartToken(token.hexString) }
            for activity in WindActivity.activities {
                if let token = activity.pushToken { await sendToken(token.hexString, of: activity) }
            }
        }
    }

    private var running: [WindActivity] {
        WindActivity.activities.filter { $0.activityState != .ended && $0.activityState != .dismissed }
    }

    /// Une seule activité, celle du spot épinglé. Les versions précédentes en
    /// laissaient s'empiler : on garde la plus récente et on ferme les autres.
    ///
    /// `newcomer` est celle qui vient d'apparaître. À relevé égal avec celle
    /// qu'elle relaie, c'est elle qui reste.
    private func settle(preferring newcomer: WindActivity? = nil) {
        let running = running
        guard !running.isEmpty else {
            if pinnedKey != nil { confirmClosed() }
            return
        }
        let mine = running.filter { key(of: $0) == pinnedKey }
        let candidates = mine.isEmpty ? running : mine
        guard let kept = candidates.first(where: { $0.id == newcomer?.id })
            ?? candidates.max(by: { $0.content.state.readingEpoch < $1.content.state.readingEpoch })
        else { return }

        pinnedKey = key(of: kept)
        follow(kept)
        for extra in running where extra.id != kept.id { close(extra) }
    }

    /// Plus rien à l'écran : fermée à la main, sans doute. On laisse deux
    /// secondes à une relance du serveur pour prendre le relais avant de conclure.
    private func confirmClosed() {
        Task {
            try? await Task.sleep(for: .seconds(2))
            guard running.isEmpty, pinnedKey != nil else { return }
            pinnedKey = nil
            serverFollows = false
            try? await ServerClient.shared.stopActivity()
        }
    }

    private func close(_ activity: WindActivity) {
        followers.removeValue(forKey: activity.id)?.cancel()
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }

    private func follow(_ activity: WindActivity) {
        guard followers[activity.id] == nil else { return }
        followers[activity.id] = Task { [self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await token in activity.pushTokenUpdates {
                        await self.sendToken(token.hexString, of: activity)
                    }
                }
                group.addTask {
                    for await state in activity.activityStateUpdates
                    where state == .ended || state == .dismissed {
                        await self.ended(activity)
                        return
                    }
                }
            }
        }
    }

    private func ended(_ activity: WindActivity) {
        followers.removeValue(forKey: activity.id)?.cancel()
        settle()
    }

    // MARK: Jetons

    private func sendToken(_ token: String, of activity: WindActivity, again: Bool = false) async {
        guard let key = key(of: activity), key == pinnedKey,
              again || !sentTokens.contains(token) else { return }
        do {
            try await ServerClient.shared.registerActivityToken(
                token, kind: "update", unit: unit, balise: key, activityID: activity.id,
                secondaries: secondaries.filter { $0 != key })
            sentTokens.insert(token)
            serverFollows = true
        } catch {
            serverFollows = false
        }
    }

    private func sendStartToken(_ token: String) async {
        guard !sentTokens.contains(token) else { return }
        do {
            try await ServerClient.shared.registerActivityToken(token, kind: "start", unit: unit)
            sentTokens.insert(token)
        } catch {
            // Hors VPN : on réessaiera au prochain retour au premier plan.
        }
    }

    // MARK: Gestes

    /// Épingle ce spot. S'il y en avait un autre, il cède la place.
    func start(snapshot: WindSnapshot, unit: WindUnit, secondaries: [WindSnapshot]) async {
        lastError = nil
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            lastError = "Activités en direct désactivées dans Réglages > LiveXWind"
            return
        }
        self.unit = unit
        self.secondaries = secondaries.map(\.baliseKey)

        let previous = running
        do {
            let attributes = WindActivityAttributes(baliseName: snapshot.baliseName,
                                                    baliseID: snapshot.baliseID,
                                                    baliseKey: snapshot.baliseKey)
            // `pushType: .token` : le serveur prend le relais dès que l'app est fermée.
            let activity = try WindActivity.request(
                attributes: attributes,
                content: Self.content(snapshot, unit: unit, secondaries: secondaries),
                pushType: Demo.isOn ? nil : .token)
            pinnedKey = snapshot.baliseKey
            serverFollows = false
            follow(activity)
            // L'ancienne ne part qu'une fois la nouvelle en place.
            for old in previous { close(old) }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func stop() async {
        for activity in WindActivity.activities {
            followers.removeValue(forKey: activity.id)?.cancel()
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        pinnedKey = nil
        serverFollows = false
        try? await ServerClient.shared.stopActivity()
    }

    /// Met à jour l'activité depuis l'app. Un relevé d'un autre spot ne touche à rien.
    func update(with snapshot: WindSnapshot, unit: WindUnit, secondaries: [WindSnapshot]) async {
        let keys = secondaries.map(\.baliseKey)
        let changed = unit != self.unit || keys != self.secondaries
        self.unit = unit
        self.secondaries = keys

        let content = Self.content(snapshot, unit: unit, secondaries: secondaries)
        for activity in running where key(of: activity) == snapshot.baliseKey {
            if activity.content.state != content.state { await activity.update(content) }
            // Le serveur construit ses push avec ces réglages : il doit les connaître.
            if changed, let token = activity.pushToken {
                await sendToken(token.hexString, of: activity, again: true)
            }
        }
    }
}

extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
