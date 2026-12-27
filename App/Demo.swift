import Foundation

/// Jeu de démonstration, pour les captures d'écran de la CI.
///
/// `-demo detail|offline|spots|map|activity` remplit l'app de spots figés dans
/// chacun des quatre états, sans réseau. Absent des versions publiées.
enum Demo {
    #if DEBUG
    private static let screen: String? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "-demo"), flag + 1 < arguments.count else { return nil }
        return arguments[flag + 1]
    }()

    static var isOn: Bool { screen != nil }

    static var tab: RootView.Tab? {
        switch screen {
        case "spots", "activity": return .spots
        case "map": return .map
        default: return nil
        }
    }

    private struct Spot {
        let balise: Balise
        let average: Double?
        let direction: Int
        /// Âge du relevé, et depuis quand on a regardé la balise.
        let age: TimeInterval
        let seen: TimeInterval
    }

    private static let spots: [Spot] = [
        Spot(balise: Balise(id: 2667, name: "Tarifa, Campo de Futbol", altitude: 10, latitude: 36.0143,
                            longitude: -5.6044, provider: .windguru), average: 41, direction: 95, age: 40, seen: 10),
        Spot(balise: Balise(id: 73091265, name: "Isthme", latitude: 47.55, longitude: -3.13,
                            provider: .windMorbihan), average: 26, direction: 280, age: 130, seen: 20),
        Spot(balise: Balise(id: 269, name: "Tarifa Spin Out, Playa de Valdevaqueros", latitude: 36.0690,
                            longitude: -5.6830, provider: .windguru), average: 31, direction: 90, age: 2400, seen: 2300),
        Spot(balise: Balise(id: 64, name: "Pyla Pilat", altitude: 55, latitude: 44.5761, longitude: -1.2247),
             average: 12, direction: 250, age: 220, seen: 30),
        Spot(balise: Balise(id: 3275, name: "Zahara de los Atunes", latitude: 36.1360, longitude: -5.8450,
                            provider: .windguru), average: 18, direction: 100, age: 3 * 3600, seen: 60),
        Spot(balise: Balise(id: 4181, name: "Vejer de la Frontera", latitude: 36.2520, longitude: -5.9640,
                            provider: .windguru), average: nil, direction: 0, age: 0, seen: 60),
    ]

    static var catalog: BaliseCatalog {
        BaliseCatalog(balises: spots.map(\.balise), selectedID: screen == "offline" ? 3275 : 2667)
    }

    static func snapshot(for balise: Balise) -> WindSnapshot? {
        guard let spot = spots.first(where: { $0.balise.key == balise.key }),
              let average = spot.average else { return nil }
        func reading(_ age: TimeInterval) -> WindReading {
            let wave = sin(age / 2100) * 5 + sin(age / 700) * 2
            let value = max(2, average + (age == spot.age ? 0 : wave))
            return WindReading(date: Date().addingTimeInterval(-age), directionDegrees: spot.direction,
                               averageKmh: value, gustKmh: value * 1.3, minKmh: value * 0.7, temperature: 19)
        }
        let history = stride(from: spot.age, to: 24 * 3600, by: 600).map(reading).reversed()
        return WindSnapshot(baliseID: balise.id, baliseKey: balise.key, baliseName: balise.name,
                            altitude: balise.altitude, latitude: balise.latitude, longitude: balise.longitude,
                            current: reading(spot.age), history: Array(history),
                            fetchedAt: Date().addingTimeInterval(-spot.seen),
                            periodSeconds: 300, silenceSeconds: 700)
    }

    static var stations: [MapStation] {
        spots.map { spot in
            MapStation(balise: spot.balise, distanceKm: 5,
                       reading: snapshot(for: spot.balise)?.current,
                       polledAt: Date().addingTimeInterval(-spot.seen))
        } + [MapStation(balise: Balise(id: 999, name: "Jamais lue", latitude: 36.09, longitude: -5.62,
                                       provider: .windguru), distanceKm: 9)]
    }

    /// Rejoue le défaut signalé : une activité épinglée, puis un autre spot consulté.
    @MainActor
    static func play(on store: WindStore) async {
        guard screen == "activity" else { return }
        await store.toggleActivity(for: spots[0].balise)
        try? await Task.sleep(for: .seconds(1))
        store.select(baliseID: spots[1].balise.id)
    }
    #else
    static let isOn = false
    static let tab: RootView.Tab? = nil
    static let catalog = BaliseCatalog.default
    static func snapshot(for balise: Balise) -> WindSnapshot? { nil }
    static let stations: [MapStation] = []
    @MainActor static func play(on store: WindStore) async {}
    #endif
}
