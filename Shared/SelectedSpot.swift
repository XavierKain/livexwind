import Foundation

/// La balise affichée sur l'iPhone, telle que le serveur la publie.
///
/// La montre et le widget tournent dans d'autres processus, sans accès aux
/// réglages de l'app : c'est par ici qu'ils savent quel spot montrer, et dans
/// quelle unité.
enum SelectedSpot {
    struct Pointer: Decodable, Sendable {
        let id: Int
        let name: String?
        let provider: String?
        let code: String?
        let unit: String?

        /// On reprend le `code` publié par le serveur au lieu de le déduire de
        /// l'identifiant : chez meteo.cat les deux diffèrent (« WQ » contre
        /// 1178), et une clé reconstruite pointait vers un flux inexistant.
        var balise: Balise {
            Balise(id: id, name: name ?? "Balise \(id)",
                   provider: BaliseProvider(rawValue: provider ?? "") ?? .ffvl, code: code)
        }

        var windUnit: WindUnit { WindUnit(rawValue: unit ?? "") ?? .kmh }
    }

    private static let storageKey = "wind.selected.pointer"

    /// Dernier pointeur reçu, conservé : sans réseau, la montre retombait sur la
    /// balise par défaut et affichait le Pyla à la place du spot choisi.
    static var last: Pointer? {
        UserDefaults.standard.data(forKey: storageKey)
            .flatMap { try? JSONDecoder().decode(Pointer.self, from: $0) }
    }

    static func fetch() async -> Pointer? {
        var request = URLRequest(url: AppConfig.selectedPointerURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 10
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let pointer = try? JSONDecoder().decode(Pointer.self, from: data) else { return last }
        UserDefaults.standard.set(data, forKey: storageKey)
        return pointer
    }
}
