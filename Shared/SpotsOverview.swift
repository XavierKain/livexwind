import Foundation

/// Un spot suivi, tel que le serveur le résume : son vent, et de quoi juger s'il
/// vaut encore quelque chose.
struct SpotSummary: Decodable, Identifiable, Sendable {
    let key: String
    let id: Int
    let name: String
    let provider: String?
    let code: String?
    let current: FeedPayload.Sample?
    let period: Double?
    let silence: Double?
    let generatedAt: String?
    let checkedAt: String?

    var reading: WindReading? { current.flatMap(FeedPayload.reading(from:)) }

    /// Dernière lecture réussie de la source par le serveur.
    var observedAt: Date? {
        FeedPayload.stamp(checkedAt) ?? FeedPayload.stamp(generatedAt)
    }

    func freshness(at now: Date = .now) -> Freshness {
        Freshness.judge(readingAt: reading?.date, observedAt: observedAt,
                        limit: silence ?? (period ?? 600) * 2 + 60, now: now)
    }

    /// Instantané réduit à ce relevé, à fondre dans ce qu'on sait déjà.
    func snapshot(for balise: Balise) -> WindSnapshot? {
        guard let reading, let observedAt else { return nil }
        return WindSnapshot(baliseID: balise.id, baliseKey: balise.key, baliseName: balise.name,
                            altitude: balise.altitude, latitude: balise.latitude,
                            longitude: balise.longitude, current: reading, history: [reading],
                            fetchedAt: observedAt, periodSeconds: period ?? 600,
                            silenceSeconds: silence, serverSeenAt: FeedPayload.stamp(generatedAt))
    }
}

/// Tous les spots suivis en une seule requête.
///
/// La liste interrogeait chaque balise une par une, sur trois sources, avant
/// d'afficher quoi que ce soit. Le serveur a déjà tout : on lui demande la page
/// entière, et on ne relit à la source que ce qui a vieilli.
enum SpotsOverview {
    private struct Payload: Decodable { let spots: [SpotSummary] }

    /// Serveur et miroir public ensemble, le premier qui répond l'emporte :
    /// ils portent les mêmes données, et l'un des deux est toujours joignable.
    static func load() async -> [SpotSummary] {
        await withTaskGroup(of: [SpotSummary].self) { group in
            group.addTask { (try? await fromMirror()) ?? [] }
            group.addTask {
                guard await ServerReach.shared.isWorthTrying() else { return [] }
                do {
                    let spots = try await fromServer()
                    await ServerReach.shared.noteReachable()
                    return spots
                } catch {
                    await ServerReach.shared.note(failure: error)
                    return []
                }
            }
            for await spots in group where !spots.isEmpty {
                group.cancelAll()
                return spots
            }
            return []
        }
    }

    static func fromMirror() async throws -> [SpotSummary] {
        try await get(AppConfig.publicMirror.appendingPathComponent("overview.json"))
    }

    private static func fromServer() async throws -> [SpotSummary] {
        guard let base = ServerClient.shared.baseURL else { throw ServerError.notConfigured }
        return try await get(base.appendingPathComponent("api/overview"))
    }

    private static func get(_ url: URL) async throws -> [SpotSummary] {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 10
        let (data, _) = try await URLSession.shared.data(for: request)
        return try JSONDecoder().decode(Payload.self, from: data).spots
    }
}
