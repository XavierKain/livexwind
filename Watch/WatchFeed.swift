import Foundation

/// Lecture du flux depuis l'Apple Watch.
///
/// La montre n'est pas sur Tailscale et ne sait pas scraper : elle lit le miroir
/// HTTPS public, écrit par le serveur à chaque relevé. Elle commence par demander
/// quelle balise l'iPhone affiche, pour rester d'accord avec lui sans appairage.
enum WatchFeed {
    /// Ce que la montre affiche : le relevé et l'unité choisie sur l'iPhone.
    struct Reading {
        var snapshot: WindSnapshot
        var unit: WindUnit
    }

    /// Tous les spots suivis, en une seule requête.
    static func spots() async -> [SpotSummary] {
        (try? await SpotsOverview.fromMirror()) ?? []
    }

    /// Attend que le serveur ait pris en compte le changement de spot demandé.
    /// L'iPhone doit d'abord recevoir le message, l'appliquer, puis le serveur
    /// republie le pointeur : quelques secondes, pas un délai fixe deviné.
    static func waitForSelection(id: Int, timeout: TimeInterval = 8) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let pointer = await SelectedSpot.fetch(), pointer.id == id { return true }
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        return false
    }

    /// Ce qu'on sait déjà, sans réseau : de quoi afficher quelque chose, daté,
    /// dès l'ouverture.
    static func cached() -> Reading {
        let pointer = SelectedSpot.last
        let balise = pointer?.balise ?? SharedStore.shared.catalog.selected
        return Reading(snapshot: SharedStore.shared.loadSnapshot(key: balise.key) ?? .placeholder(balise: balise),
                       unit: pointer?.windUnit ?? SharedStore.shared.unit)
    }

    /// Balise affichée sur l'iPhone, son relevé et son unité. Retombe sur le
    /// cache local quand la montre n'a pas de réseau.
    ///
    /// L'unité vient du serveur et non des réglages locaux : la complication
    /// tourne dans un autre processus que l'app Watch, elle ne verrait sinon
    /// jamais le choix fait sur le téléphone.
    static func load() async -> Reading {
        guard let pointer = await SelectedSpot.fetch() else { return cached() }
        let balise = pointer.balise
        let known = SharedStore.shared.loadSnapshot(key: balise.key)
        var assembly = SnapshotAssembly(balise: balise, cached: known)
        if let feed = try? await BaliseClient(balise: balise).fetchPublicFeed() { assembly.absorb(feed: feed) }

        guard let snapshot = assembly.snapshot() else {
            return Reading(snapshot: .placeholder(balise: balise), unit: pointer.windUnit)
        }
        SharedStore.shared.save(snapshot: snapshot)
        return Reading(snapshot: snapshot, unit: pointer.windUnit)
    }
}
