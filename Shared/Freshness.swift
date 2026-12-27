import Foundation

/// Ce que vaut un relevé au moment où on le regarde.
///
/// Une seule règle pour toute l'app, le widget et la montre (le serveur applique
/// la même, `feed/freshness.py`). Elle sépare deux choses que l'affichage
/// confondait : une balise qui s'est tue, et une copie que personne n'a relue.
/// La première est une panne chez la source. La seconde ne dit rien de la balise,
/// et l'annoncer « hors ligne » était faux.
enum Freshness: String, Codable, Sendable, CaseIterable {
    /// Le vent du moment.
    case live
    /// Notre copie a vieilli, la balise n'a pas encore été relue.
    case outdated
    /// On vient de regarder : elle ne publie plus.
    case offline
    /// Aucun relevé connu.
    case unknown

    /// Un verdict « hors ligne » ne vaut qu'un quart d'heure. Une balise éteinte
    /// hier soir émet peut-être ce matin : il faut retourner voir avant de le dire.
    static let verdictLifetime: TimeInterval = 15 * 60

    /// - Parameters:
    ///   - readingAt: heure du relevé.
    ///   - observedAt: dernière lecture réussie de la source, même sans rien de neuf.
    ///   - limit: silence que la balise s'autorise en temps normal.
    static func judge(readingAt: Date?, observedAt: Date?,
                      limit: TimeInterval, now: Date) -> Freshness {
        guard let readingAt else { return .unknown }
        if now.timeIntervalSince(readingAt) <= limit { return .live }
        guard let observedAt,
              now.timeIntervalSince(observedAt) <= max(limit, verdictLifetime) else { return .outdated }
        return observedAt.timeIntervalSince(readingAt) > limit ? .offline : .outdated
    }

    var isLive: Bool { self == .live }

    var label: String {
        switch self {
        case .live: return "En direct"
        case .outdated: return "Pas actualisé"
        case .offline: return "Hors ligne"
        case .unknown: return "Aucun relevé"
        }
    }

    var symbol: String {
        switch self {
        case .live: return "dot.radiowaves.left.and.right"
        case .outdated: return "clock.arrow.circlepath"
        case .offline: return "wifi.slash"
        case .unknown: return "questionmark"
        }
    }
}

/// Une durée comme on la dit : « 40 s », « 12 min », « 3 h », « 5 j ».
enum Age {
    static func text(_ seconds: TimeInterval) -> String {
        let value = max(0, Int(seconds))
        if value < 60 { return "\(value) s" }
        if value < 3600 { return "\(value / 60) min" }
        if value < 48 * 3600 { return "\(value / 3600) h" }
        return "\(value / 86400) j"
    }

    static func since(_ date: Date, now: Date) -> String {
        text(now.timeIntervalSince(date))
    }
}
