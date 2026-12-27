import Foundation

/// Quand relire une balise, app ouverte.
///
/// Un relevé attendu se demande à son heure. En retard, on repasse vite, et de
/// moins en moins souvent si la balise s'avère muette : sans cette retenue, une
/// station éteinte depuis des mois était redemandée toutes les vingt secondes.
enum RefreshPolicy {
    /// Laisse à la source le temps de publier.
    static let margin: TimeInterval = 8
    static let lateRetry: TimeInterval = 30
    static let offlineRetry: TimeInterval = 180
    static let unknownRetry: TimeInterval = 90

    /// - Parameter lastLook: dernière fois qu'on a interrogé la balise, nous ou le
    ///   serveur. `nil` si jamais.
    static func nextLook(readingAt: Date?, period: TimeInterval, freshness: Freshness,
                         lastLook: Date?, now: Date) -> Date {
        guard let lastLook else { return now }
        guard let readingAt else { return lastLook.addingTimeInterval(unknownRetry) }

        let expected = readingAt.addingTimeInterval(max(period, 55) + margin)
        if expected > lastLook { return expected }
        return lastLook.addingTimeInterval(freshness == .offline ? offlineRetry : lateRetry)
    }
}
