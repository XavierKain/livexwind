#if os(iOS)
import AppIntents
import WidgetKit

/// Configuration du widget (appui long → « Modifier le widget ») :
/// permet de basculer l'affichage entre km/h et nœuds sans ouvrir l'app.
struct WindConfigurationIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "Vent balise"
    static var description = IntentDescription("Choisis l'unité et la fenêtre du graphe.")

    @Parameter(title: "Balise")
    var balise: BaliseEntity?

    @Parameter(title: "Unité", default: .kmh)
    var unit: WindUnitChoice

    @Parameter(title: "Fenêtre du graphe", default: .sixHours)
    var window: WindWindowChoice

    init() {}
}

enum WindUnitChoice: String, AppEnum {
    case kmh
    case knots

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Unité")
    static var caseDisplayRepresentations: [WindUnitChoice: DisplayRepresentation] = [
        .kmh: "km/h",
        .knots: "nœuds"
    ]

    var unit: WindUnit { self == .kmh ? .kmh : .knots }
}

enum WindWindowChoice: String, AppEnum {
    case threeHours
    case sixHours
    case twelveHours
    case day

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Fenêtre")
    static var caseDisplayRepresentations: [WindWindowChoice: DisplayRepresentation] = [
        .threeHours: "3 heures",
        .sixHours: "6 heures",
        .twelveHours: "12 heures",
        .day: "24 heures"
    ]

    var hours: Double {
        switch self {
        case .threeHours: return 3
        case .sixHours: return 6
        case .twelveHours: return 12
        case .day: return 24
        }
    }
}


/// Balise proposée dans la configuration du widget. La liste vient du serveur ou
/// de son miroir public : l'extension n'a pas accès aux réglages de l'app (pas
/// d'App Group).
struct BaliseEntity: AppEntity, Identifiable, Hashable, Codable {
    var id: Int
    var name: String
    var providerRaw: String
    /// Code chez la source. Le numéro n'en tient pas toujours lieu : chez KWind et
    /// meteo.cat il en est dérivé, et le widget y cherchait un flux inexistant.
    var code: String

    var balise: Balise {
        Balise(id: id, name: name, provider: BaliseProvider(rawValue: providerRaw) ?? .ffvl, code: code)
    }

    init(_ balise: Balise) {
        id = balise.id
        name = balise.name
        providerRaw = balise.provider.rawValue
        code = balise.code
    }

    init?(_ spot: SpotSummary) {
        guard let provider = spot.provider, let code = spot.code else { return nil }
        id = spot.id
        name = spot.name
        providerRaw = provider
        self.code = code
    }

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Balise")
    static var defaultQuery = BaliseQuery()

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)",
                              subtitle: "\((BaliseProvider(rawValue: providerRaw) ?? .ffvl).label)")
    }
}

struct BaliseQuery: EntityQuery {
    private static let storageKey = "wind.widget.spots"

    /// Spots suivis, gardés d'une fois sur l'autre. Hors réseau, le widget
    /// remplaçait la balise choisie par la balise FFVL du même numéro.
    private static func known() async -> [BaliseEntity] {
        let fresh = await SpotsOverview.load().compactMap { BaliseEntity($0) }
        guard fresh.isEmpty else {
            UserDefaults.standard.set(try? JSONEncoder().encode(fresh), forKey: storageKey)
            return fresh
        }
        return UserDefaults.standard.data(forKey: storageKey)
            .flatMap { try? JSONDecoder().decode([BaliseEntity].self, from: $0) } ?? []
    }

    func entities(for identifiers: [Int]) async throws -> [BaliseEntity] {
        let known = await Self.known()
        return identifiers.compactMap { id in known.first { $0.id == id } }
    }

    func suggestedEntities() async throws -> [BaliseEntity] {
        let known = await Self.known()
        return known.isEmpty ? [BaliseEntity(.pyla)] : known
    }

    /// Le spot affiché dans l'app.
    func defaultResult() async -> BaliseEntity? {
        BaliseEntity(await SelectedSpot.fetch()?.balise ?? .pyla)
    }
}

#endif
