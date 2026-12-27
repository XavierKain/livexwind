import Foundation

// MARK: - Unités

enum WindUnit: String, CaseIterable, Codable, Sendable {
    case kmh
    case knots

    var symbol: String { self == .kmh ? "km/h" : "nds" }
    var shortSymbol: String { self == .kmh ? "km/h" : "kt" }
    var next: WindUnit { self == .kmh ? .knots : .kmh }

    /// Le site FFVL publie tout en km/h.
    func convert(fromKmh value: Double) -> Double {
        self == .kmh ? value : value / 1.852
    }

    /// Retour vers le km/h, pour les réglages saisis dans l'unité affichée.
    func toKmh(_ value: Double) -> Double {
        self == .kmh ? value : value * 1.852
    }

    /// Bornes du curseur de seuil, dans l'unité affichée.
    var thresholdRange: ClosedRange<Double> { self == .kmh ? 2...70 : 1...38 }

    func format(kmh value: Double?, decimals: Int = 0) -> String {
        guard let value else { return "—" }
        return String(format: "%.\(decimals)f", convert(fromKmh: value))
    }
}

// MARK: - Relevé

struct WindReading: Codable, Hashable, Sendable, Identifiable {
    var date: Date
    var directionDegrees: Int?
    var directionLabel: String?
    var averageKmh: Double?
    var gustKmh: Double?
    var gustDirectionDegrees: Int?
    var minKmh: Double?
    var temperature: Double?
    var luminosity: Double?

    var id: Date { date }

    /// Rose des vents française à 16 secteurs, recalculée si le site ne l'a pas fournie.
    var compass: String {
        if let label = directionLabel, !label.isEmpty { return label }
        guard let deg = directionDegrees else { return "—" }
        let sectors = ["N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE",
                       "S", "SSO", "SO", "OSO", "O", "ONO", "NO", "NNO"]
        let index = Int((Double(deg) / 22.5).rounded()) % 16
        return sectors[index]
    }

    var directionText: String {
        guard let deg = directionDegrees else { return "—" }
        return "\(compass) · \(deg)°"
    }
}

// MARK: - Instantané complet (relevé + historique)

struct WindSnapshot: Codable, Hashable, Sendable {
    var baliseID: Int
    /// "ffvl-64" / "wm-73091277" — deux sources peuvent partager un identifiant.
    var baliseKey: String = "ffvl-0"
    var baliseName: String
    var altitude: Int?
    var latitude: Double?
    var longitude: Double?
    var current: WindReading
    var history: [WindReading]
    var fetchedAt: Date
    /// Cadence de publication mesurée par le serveur : 60 s pour une station
    /// windguru, 10 min pour une balise FFVL. Elle varie d'une station à l'autre.
    var periodSeconds: Double = 600
    /// Silence au-delà duquel la balise ne publie plus, mesuré lui aussi par le
    /// serveur — mais sur son plus **grand** écart, là où la cadence retient le
    /// plus petit. Une balise qui alterne entre la minute et les cinq minutes
    /// était déclarée muette les deux tiers du temps quand un seul chiffre
    /// servait aux deux questions.
    var silenceSeconds: Double?
    /// Dernière fois que **le serveur** a obtenu un relevé de cette balise.
    /// Distinct de `fetchedAt`, qui dit quand *nous* avons regardé : c'est
    /// l'écart entre les deux qui révèle un serveur devenu aveugle.
    var serverSeenAt: Date?
    /// Jeu de démonstration : des chiffres plausibles affichés faute de mieux.
    ///
    /// Optionnel, et pas un simple `Bool`, pour qu'un instantané mis en cache
    /// avant l'existence de ce champ continue de se décoder.
    var isPlaceholder: Bool?

    /// Ce que montre un écran qui n'a encore rien, et la vignette de la galerie
    /// de widgets. **Jamais** un relevé : `hasReading` est là pour que personne
    /// ne les confonde — une balise muette affichait ces chiffres-là, pastille
    /// verte et heure du moment, comme s'ils venaient d'elle.
    static func placeholder(balise: Balise = .pyla) -> WindSnapshot {
        WindSnapshot(
            baliseID: balise.id,
            baliseKey: balise.key,
            baliseName: balise.name,
            altitude: balise.altitude,
            latitude: balise.latitude,
            longitude: balise.longitude,
            current: WindReading(date: .now, directionDegrees: 270, directionLabel: "O",
                                 averageKmh: 21, gustKmh: 28, gustDirectionDegrees: 292,
                                 minKmh: 16, temperature: 24, luminosity: 100),
            history: (0..<24).map { i in
                let base = 14.0 + Double((i * 7) % 13)
                return WindReading(date: Date().addingTimeInterval(Double(-600 * (23 - i))),
                                   directionDegrees: 250 + (i * 3) % 40,
                                   directionLabel: nil,
                                   averageKmh: base,
                                   gustKmh: base + 6,
                                   gustDirectionDegrees: nil,
                                   minKmh: max(0, base - 4),
                                   temperature: 23)
            },
            fetchedAt: .now,
            isPlaceholder: true
        )
    }

    /// Vignette de la galerie de widgets : là, et là seulement, des chiffres
    /// d'exemple sont à leur place.
    static var sample: WindSnapshot {
        var sample = placeholder()
        sample.isPlaceholder = nil
        return sample
    }

    /// Vrai quand ce qu'on affiche vient vraiment de la balise.
    var hasReading: Bool { isPlaceholder != true }

    /// Ce que vaut ce relevé : la question que pose chaque écran avant d'afficher
    /// un chiffre. `fetchedAt` est l'heure de la dernière lecture réussie.
    func freshness(at now: Date = .now) -> Freshness {
        Freshness.judge(readingAt: hasReading ? current.date : nil,
                        observedAt: fetchedAt, limit: silenceLimit, now: now)
    }

    /// Prochaine publication attendue, d'après la cadence propre à la balise.
    var nextExpectedUpdate: Date {
        let next = current.date.addingTimeInterval(periodSeconds + 10)
        return next > .now ? next : Date().addingTimeInterval(20)
    }

    /// « toutes les minutes », « toutes les 10 min »…
    var cadenceText: String {
        let minutes = Int((periodSeconds / 60).rounded())
        return minutes <= 1 ? "toutes les minutes" : "toutes les \(minutes) min"
    }

    /// Silence toléré avant de considérer que la balise ne publie plus.
    ///
    /// Le serveur le mesure sur son plus grand écart récent. À défaut — flux
    /// d'avant cette mesure — on retombe sur deux fois la cadence, ce qui reste
    /// juste pour une station régulière.
    var silenceLimit: TimeInterval { silenceSeconds ?? periodSeconds * 2 + 60 }

    /// On lit cette balise, le serveur non.
    ///
    /// Alertes de seuil et activité en direct partent de lui, app fermée : s'il
    /// ne reçoit plus la balise, elles ne partiront pas, même si l'écran montre
    /// du vent parfaitement frais. C'est le cas depuis que windguru refuse son
    /// IP — et rien ne le disait. Un seuil armé qui ne peut pas se déclencher
    /// doit l'annoncer, sinon on compte dessus pour rien.
    var alertsAreBlind: Bool {
        guard let serverSeenAt, freshness() == .live else { return false }
        return Date().timeIntervalSince(serverSeenAt) > max(silenceLimit * 3, 3600)
    }

    /// « le serveur ne la reçoit plus depuis 3 h », « …depuis 14 jours ».
    var blindText: String {
        guard let serverSeenAt else { return "le serveur ne la reçoit pas" }
        let hours = Int(Date().timeIntervalSince(serverSeenAt) / 3600)
        if hours < 48 { return "le serveur ne la reçoit plus depuis \(max(1, hours)) h" }
        return "le serveur ne la reçoit plus depuis \(hours / 24) jours"
    }

    /// Relevés de la fenêtre demandée. Sur une station lente, une fenêtre
    /// courte peut n'en contenir aucun : on repêche alors les deux derniers
    /// plutôt qu'un graphe vide — mais pas douze, ce qui contredirait
    /// l'étiquette de la fenêtre.
    ///
    /// Et seulement s'ils bordent vraiment la fenêtre. Sans cette borne, un
    /// historique arrêté la veille remontait quand même ses deux derniers
    /// points, et le graphe tirait un trait droit par-dessus une journée de
    /// silence : une courbe parfaitement lisible, entièrement fausse. Mieux
    /// vaut un graphe vide, qui se voit.
    func window(hours: Double) -> [WindReading] {
        let cutoff = Date().addingTimeInterval(-hours * 3600)
        let inWindow = history.filter { $0.date >= cutoff }
        guard inWindow.count < 2 else { return inWindow }

        let reach = cutoff.addingTimeInterval(-3 * periodSeconds)
        let lastTwo = history.suffix(2)
        return lastTwo.count == 2 && lastTwo.allSatisfy({ $0.date >= reach })
            ? Array(lastTwo) : inWindow
    }
}
