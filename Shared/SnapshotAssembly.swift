import Foundation

/// Réunit ce que disent les différentes sources d'une même balise.
///
/// La lecture directe, le serveur, le miroir public et la copie locale répondent
/// chacun à leur rythme. On les fond au fur et à mesure : le relevé le plus récent
/// l'emporte, les historiques se complètent, et l'heure retenue est celle de la
/// dernière lecture réussie, jamais celle de l'affichage.
struct SnapshotAssembly {
    let balise: Balise
    private(set) var current: WindReading?
    private(set) var history: [WindReading]
    private(set) var observedAt: Date?
    private var period: Double?
    private var silence: Double?
    private var serverSeenAt: Date?
    private var altitude: Int?
    private var latitude: Double?
    private var longitude: Double?

    static let keptHours: Double = 48

    init(balise: Balise, cached: WindSnapshot?) {
        self.balise = balise
        history = []
        altitude = balise.altitude
        latitude = balise.latitude
        longitude = balise.longitude
        if let cached { absorb(feed: cached) }
    }

    /// Relevé pris à la source, à l'instant `now`. Renvoie vrai s'il apprend quelque chose.
    @discardableResult
    mutating func absorb(live reading: WindReading, at now: Date) -> Bool {
        observedAt = max(observedAt ?? .distantPast, now)
        // À moins d'une minute d'écart, c'est le même relevé daté autrement.
        history.removeAll { abs($0.date.timeIntervalSince(reading.date)) < 50 }
        history = Self.merge(history, [reading])
        return adopt(reading)
    }

    /// Instantané venu du serveur, du miroir ou de la copie locale.
    @discardableResult
    mutating func absorb(feed: WindSnapshot) -> Bool {
        guard feed.hasReading else { return false }
        let newlySeen = feed.fetchedAt > (observedAt ?? .distantPast)
        if newlySeen { observedAt = feed.fetchedAt }
        // La mesure la plus fraîche de la cadence est celle du dernier flux lu.
        if newlySeen || period == nil { period = feed.periodSeconds }
        if newlySeen || silence == nil { silence = feed.silenceSeconds ?? silence }
        if let seen = feed.serverSeenAt { serverSeenAt = max(serverSeenAt ?? .distantPast, seen) }
        altitude = altitude ?? feed.altitude
        latitude = latitude ?? feed.latitude
        longitude = longitude ?? feed.longitude

        let grew = history.count
        history = Self.merge(history, feed.history)
        let adopted = adopt(feed.current)
        return adopted || newlySeen || history.count > grew
    }

    mutating func absorb(history more: [WindReading]) {
        history = Self.merge(history, more)
    }

    private mutating func adopt(_ reading: WindReading) -> Bool {
        if let current, current.date > reading.date { return false }
        let isNew = current?.date != reading.date
        current = reading
        return isNew
    }

    func snapshot(now: Date = .now) -> WindSnapshot? {
        guard let current else { return nil }
        let cutoff = now.addingTimeInterval(-Self.keptHours * 3600)
        return WindSnapshot(
            baliseID: balise.id,
            baliseKey: balise.key,
            baliseName: balise.name,
            altitude: altitude,
            latitude: latitude,
            longitude: longitude,
            current: current,
            history: history.filter { $0.date >= cutoff },
            fetchedAt: observedAt ?? now,
            periodSeconds: period ?? 600,
            silenceSeconds: silence,
            serverSeenAt: serverSeenAt
        )
    }

    /// Deux historiques en un, sans doublon, dans l'ordre.
    static func merge(_ first: [WindReading], _ second: [WindReading]) -> [WindReading] {
        guard !second.isEmpty else { return first }
        var byDate: [Date: WindReading] = [:]
        for reading in first { byDate[reading.date] = reading }
        for reading in second { byDate[reading.date] = reading }
        return byDate.values.sorted { $0.date < $1.date }
    }
}
