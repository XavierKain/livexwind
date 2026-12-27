import SwiftUI
import MapKit

/// Onglet Carte : toutes les balises connues autour d'un point, toutes sources
/// confondues.
///
/// C'est le pendant de la recherche par nom : sur place, on ne sait pas quelle
/// source couvre le coin, on veut voir ce qui existe et choisir sur la carte.
struct StationsMapView: View {
    @ObservedObject var store: WindStore
    /// La carte ne se tient à jour que lorsqu'on la regarde.
    var isVisible: Bool
    var onAdded: () -> Void

    @StateObject private var location = LocationProvider()
    @State private var camera: MapCameraPosition = .automatic
    @State private var center = CLLocationCoordinate2D(latitude: 44.5761, longitude: -1.2247)
    @State private var stations: [MapStation] = []
    /// Balises relues à la source en les touchant : plus fraîches que le relevé
    /// d'ensemble, et il ne faut pas les perdre au rechargement suivant.
    @State private var consulted: [String: WindSnapshot] = [:]
    @State private var selected: MapStation?
    @State private var detail: MapStation?
    @State private var isLoading = false
    @State private var message: String?
    @State private var visibleSpan: Double = 0.5
    /// Masque par défaut les fiches qui republient un capteur déjà affiché :
    /// autour de Tarifa, quatre balises décrivent le même anémomètre.
    @State private var hideDuplicates = true
    /// Dernière zone effectivement chargée, pour ne pas tout redemander à chaque
    /// petit déplacement.
    @State private var lastFetch: (center: CLLocationCoordinate2D, radius: Double, at: Date)?
    @State private var loading: Task<Void, Never>?
    @State private var pendingReads = 0
    @State private var hasStarted = false
    /// Fait vieillir les pastilles : un « en direct » ne le reste pas tout seul.
    @State private var now = Date()

    /// Les relevés les plus frais qu'on ait, d'où qu'ils viennent : la carte ne
    /// doit jamais contredire la page de la balise.
    private var known: [MapStation] {
        stations.map { station in
            [store.snapshots[station.balise.key], consulted[station.balise.key]]
                .compactMap { $0 }
                .reduce(station) { $0.merging($1) }
        }
    }

    private var shownStations: [MapStation] {
        guard hideDuplicates else { return known }
        // On garde les balises suivies même si elles ne sont pas la
        // représentante de leur groupe : c'est ce spot-là que tu surveilles.
        return known.filter { $0.isPrimary || trackedKeys.contains($0.balise.key) }
    }

    private var trackedKeys: Set<String> { Set(store.catalog.balises.map(\.key)) }

    /// Au-delà d'environ 220 km de large, afficher des balises n'a pas de sens :
    /// elles se chevaucheraient, et il faudrait charger le monde entier.
    private static let maxSpanDegrees = 2.0

    var body: some View {
        let shown = shownStations
        let tracked = trackedKeys
        return NavigationStack {
            // Les pastilles ne captent pas le toucher : un bouton posé sur la
            // carte avalait le début d'un pincement dès qu'un doigt s'y trouvait,
            // et le zoom ne partait pas. C'est la carte qui reçoit le tap, et on
            // cherche ensuite la balise la plus proche du point touché.
            MapReader { proxy in
                Map(position: $camera) {
                    ForEach(shown) { station in
                        Annotation(station.balise.name, coordinate: station.coordinate) {
                            MapPin(station: station, freshness: station.freshness(at: now),
                                   unit: store.unit, isTracked: tracked.contains(station.balise.key))
                                .allowsHitTesting(false)
                        }
                        .annotationTitles(.hidden)
                    }
                }
                .onTapGesture { point in
                    guard let touched = proxy.convert(point, from: .local) else { return }
                    selected = nearestStation(to: touched)
                }
            }
            .mapControls { MapUserLocationButton(); MapCompass() }
            // `.onEnd` : rien ne se charge pendant le geste, seulement quand la
            // carte s'immobilise.
            .onMapCameraChange(frequency: .onEnd) { context in
                let region = context.region
                center = region.center
                visibleSpan = max(region.span.latitudeDelta, region.span.longitudeDelta)
                reloadIfNeeded(region: region)
            }
            .overlay(alignment: .top) { banner }
            .safeAreaInset(edge: .bottom) { legend(shown) }
            .navigationTitle("Carte")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await locateMe() }
                    } label: {
                        Label("Autour de moi", systemImage: "location")
                    }
                }
            }
            .sheet(item: $selected) { station in
                MapStationSheet(station: station, store: store, onRead: { snapshot in
                    consulted[snapshot.baliseKey] = snapshot
                }, onAdded: {
                    selected = nil
                    onAdded()
                }, onOpenDetail: {
                    // On referme la fiche avant d'ouvrir la page : empiler deux
                    // feuilles donnerait un écran écrasé dans une hauteur figée.
                    selected = nil
                    detail = station
                })
                .presentationDetents([.height(340)])
            }
            .sheet(item: $detail) { station in
                BalisePreviewView(balise: station.balise, store: store)
            }
            .task(id: isVisible) { await stayCurrent() }
        }
    }

    // MARK: Pièces

    /// Balise la plus proche du point touché, dans une tolérance qui suit le
    /// zoom : environ 4 % de la largeur visible.
    private func nearestStation(to coordinate: CLLocationCoordinate2D) -> MapStation? {
        let toleranceKm = max(0.5, visibleSpan * 111 * 0.04)
        return shownStations
            .map { ($0, distanceKm($0.coordinate, coordinate)) }
            .filter { $0.1 <= toleranceKm }
            .min { $0.1 < $1.1 }?.0
    }

    @ViewBuilder
    private var banner: some View {
        if visibleSpan > Self.maxSpanDegrees {
            Label("Zoome pour voir les balises", systemImage: "plus.magnifyingglass")
                .font(.caption)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 6)
        } else if (isLoading && stations.isEmpty) || message != nil {
            HStack(spacing: 6) {
                if isLoading { ProgressView().controlSize(.mini) }
                Text(message ?? "Recherche des balises…")
                    .font(.caption)
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(.regularMaterial, in: Capsule())
            .padding(.top, 6)
        }
    }

    /// Ce que veulent dire les pastilles, avec leur compte, et de quand date la carte.
    private func legend(_ shown: [MapStation]) -> some View {
        let states = shown.map { $0.freshness(at: now) }
        return VStack(spacing: 7) {
            HStack(spacing: 12) {
                ForEach([Freshness.live, .outdated, .offline, .unknown], id: \.self) { state in
                    HStack(spacing: 4) {
                        MapPin.sample(state)
                        Text("\(states.filter { $0 == state }.count) \(state.label.lowercased())")
                    }
                }
            }
            .font(.system(size: 10, weight: .medium))
            .lineLimit(1)
            .minimumScaleFactor(0.7)

            HStack(spacing: 10) {
                Button {
                    hideDuplicates.toggle()
                } label: {
                    let hidden = known.count - shown.count
                    Label(hideDuplicates ? (hidden > 0 ? "1 par capteur (\(hidden) masquées)" : "1 par capteur")
                          : "toutes les fiches",
                          systemImage: hideDuplicates ? "square.on.square.dashed" : "square.on.square")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)

                Spacer()

                Button { reload() } label: {
                    HStack(spacing: 5) {
                        if isLoading {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(lastFetch.map { "il y a \(Age.since($0.at, now: max(now, $0.at)))" } ?? "Actualiser")
                            .monospacedDigit()
                    }
                }
                .disabled(isLoading)
            }
            .font(.system(size: 11, weight: .semibold))
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.regularMaterial)
    }

    // MARK: Chargement

    /// Tant que l'onglet est à l'écran, la carte se relit toutes les minutes, et
    /// plus tôt quand le serveur annonce des lectures encore en route.
    private func stayCurrent() async {
        guard isVisible else { return }
        now = .now
        if !hasStarted {
            hasStarted = true
            start()
        } else {
            reload()
        }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            now = .now
            let wait: TimeInterval = pendingReads > 0 ? 8 : 60
            if !isLoading, let lastFetch, now.timeIntervalSince(lastFetch.at) >= wait { reload() }
        }
    }

    private func start() {
        if Demo.isOn { stations = Demo.stations }
        // On part de la balise affichée : c'est le contexte le plus probable.
        if let latitude = store.balise.latitude ?? store.snapshot.latitude,
           let longitude = store.balise.longitude ?? store.snapshot.longitude {
            center = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        }
        camera = .region(MKCoordinateRegion(center: center,
                                            span: MKCoordinateSpan(latitudeDelta: 0.5, longitudeDelta: 0.5)))
        reload(around: center, radiusKm: 40)
    }

    /// Un degré de latitude vaut environ 111 km ; on couvre la diagonale visible.
    private var visibleRadius: Double { min(150, max(10, visibleSpan * 111 * 0.7)) }

    /// Recharge seulement si la vue est assez resserrée, et si elle a assez
    /// bougé depuis la dernière fois.
    private func reloadIfNeeded(region: MKCoordinateRegion) {
        guard hasStarted else { return }
        guard visibleSpan <= Self.maxSpanDegrees else {
            loading?.cancel()
            isLoading = false
            stations = []
            message = nil
            lastFetch = nil
            return
        }
        let radius = visibleRadius
        if let last = lastFetch {
            let moved = distanceKm(last.center, region.center)
            let sameScale = abs(last.radius - radius) / last.radius < 0.4
            if sameScale && moved < last.radius * 0.35 { return }
        }
        reload(around: region.center, radiusKm: radius)
    }

    private func distanceKm(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude)) / 1000
    }

    private func locateMe() async {
        do {
            let here = try await location.current()
            center = here
            camera = .region(MKCoordinateRegion(center: here,
                                                span: MKCoordinateSpan(latitudeDelta: 0.4, longitudeDelta: 0.4)))
            reload(around: here, radiusKm: 35)
        } catch {
            message = error.localizedDescription
        }
    }

    private func reload() {
        guard visibleSpan <= Self.maxSpanDegrees else { return }
        reload(around: center, radiusKm: visibleRadius)
    }

    /// Une seule recherche à la fois : la réponse d'une zone quittée arrivait
    /// parfois après celle de la nouvelle, et la remplaçait.
    private func reload(around coordinate: CLLocationCoordinate2D, radiusKm: Double) {
        guard !Demo.isOn else { return }
        loading?.cancel()
        isLoading = true
        message = nil
        lastFetch = (coordinate, radiusKm, .now)
        loading = Task {
            await MapStation.around(coordinate, radiusKm: radiusKm, known: stations) { found, pending in
                guard !Task.isCancelled else { return }
                stations = found
                pendingReads = pending
            }
            guard !Task.isCancelled else { return }
            now = .now
            lastFetch = (coordinate, radiusKm, now)
            isLoading = false
            if stations.isEmpty {
                message = "Aucune balise connue dans un rayon de \(Int(radiusKm)) km"
            }
        }
    }
}

/// Pastille du vent plutôt qu'une épingle : sur une carte, ce qu'on cherche c'est
/// « combien ça souffle là-bas », pas où est le capteur.
///
/// Sa forme dit ce que vaut le chiffre : pleine en direct, en contour avec une
/// horloge quand il a vieilli, sans chiffre quand la balise se tait.
///
/// Volontairement légère, sans matériau translucide : avec plusieurs dizaines
/// d'annotations, le flou en temps réel faisait saccader le zoom.
private struct MapPin: View {
    let station: MapStation
    let freshness: Freshness
    let unit: WindUnit
    let isTracked: Bool

    var body: some View {
        let wind = station.reading?.averageKmh
        switch freshness {
        case .live:
            HStack(spacing: 2) {
                if let direction = station.reading?.directionDegrees {
                    WindArrow(degrees: direction, color: .white).frame(width: 9, height: 9)
                }
                number(wind)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(WindPalette.fill(kmh: wind), in: Capsule())
            .overlay(Capsule().stroke(isTracked ? Color.yellow : .white, lineWidth: isTracked ? 2.5 : 1))
        case .outdated:
            HStack(spacing: 2) {
                Image(systemName: "clock").font(.system(size: 8, weight: .bold))
                number(wind)
            }
            .foregroundStyle(WindPalette.fill(kmh: wind))
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(.white, in: Capsule())
            .overlay(Capsule().stroke(isTracked ? Color.yellow : WindPalette.fill(kmh: wind),
                                      lineWidth: isTracked ? 2.5 : 1.5))
        case .offline:
            Image(systemName: Freshness.offline.symbol)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .padding(4)
                .background(Color(white: 0.45), in: Circle())
                .overlay(Circle().stroke(isTracked ? Color.yellow : .white.opacity(0.7),
                                         lineWidth: isTracked ? 2.5 : 1))
        case .unknown:
            Circle()
                .fill(.white)
                .frame(width: 9, height: 9)
                .overlay(Circle().stroke(isTracked ? Color.yellow : Color(white: 0.45), lineWidth: 2.5))
        }
    }

    private func number(_ kmh: Double?) -> some View {
        Text(unit.format(kmh: kmh))
            .font(.system(size: 13, weight: .heavy, design: .rounded))
            .monospacedDigit()
    }

    /// Le même signe, réduit, pour la légende.
    @ViewBuilder
    static func sample(_ freshness: Freshness) -> some View {
        switch freshness {
        case .live:
            Capsule().fill(WindPalette.fill(kmh: 20)).frame(width: 14, height: 9)
        case .outdated:
            Capsule().fill(.white).frame(width: 14, height: 9)
                .overlay(Capsule().stroke(WindPalette.fill(kmh: 20), lineWidth: 1.5))
        case .offline:
            Circle().fill(Color(white: 0.45)).frame(width: 10, height: 10)
        case .unknown:
            Circle().fill(.white).frame(width: 7, height: 7)
                .overlay(Circle().stroke(Color(white: 0.45), lineWidth: 2))
        }
    }
}

/// Une balise située, telle que la carte l'affiche.
struct MapStation: Identifiable, Hashable {
    let balise: Balise
    let distanceKm: Double?
    /// Dernier relevé connu, quand il y en a un.
    var reading: WindReading?
    /// Cadence mesurée par le serveur, quand il suit déjà cette balise.
    var periodSeconds: Double?
    /// Dernière fois que quelqu'un a regardé cette balise. Sans relevé en face,
    /// c'est qu'elle ne publie rien.
    var polledAt: Date?
    /// Silence mesuré au-delà duquel la balise est muette, distinct de sa cadence.
    var silenceSeconds: Double?
    /// Fiches partageant un capteur physique : plusieurs balises publient
    /// parfois la mesure d'un même anémomètre, à une correction près.
    var sensorGroup: String?
    var isPrimary: Bool = true
    var sensorCount: Int = 1
    /// Correction d'étalonnage, en nœuds, telle que la source la déclare.
    var offsetKnots: Double?

    var id: String { balise.key }

    /// Cadence inconnue (balise qu'on ne suit pas) : un seuil large de 20 min
    /// plutôt qu'une estimation par source, qui grisait des stations bien vivantes.
    private var silenceLimit: TimeInterval {
        silenceSeconds ?? periodSeconds.map { $0 * 2 + 60 } ?? 20 * 60
    }

    func freshness(at now: Date) -> Freshness {
        Freshness.judge(readingAt: reading?.date, observedAt: polledAt, limit: silenceLimit, now: now)
    }

    /// Complète avec un instantané, s'il est plus récent.
    func merging(_ snapshot: WindSnapshot) -> MapStation {
        guard snapshot.hasReading else { return self }
        var merged = self
        if snapshot.current.date >= reading?.date ?? .distantPast { merged.reading = snapshot.current }
        merged.polledAt = max(polledAt ?? .distantPast, snapshot.fetchedAt)
        merged.periodSeconds = snapshot.periodSeconds
        merged.silenceSeconds = snapshot.silenceSeconds ?? silenceSeconds
        return merged
    }

    /// Ce relevé sous la forme d'un instantané, pour la fiche.
    var snapshot: WindSnapshot? {
        reading.map {
            WindSnapshot(baliseID: balise.id, baliseKey: balise.key, baliseName: balise.name,
                         altitude: balise.altitude, latitude: balise.latitude, longitude: balise.longitude,
                         current: $0, history: [$0], fetchedAt: polledAt ?? $0.date,
                         periodSeconds: periodSeconds ?? 600, silenceSeconds: silenceLimit)
        }
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: balise.latitude ?? 0, longitude: balise.longitude ?? 0)
    }

    // MARK: Recherche

    private enum Answer: Sendable {
        case server([MapStation], pending: Int)
        case catalog([MapStation])
    }

    /// Interroge le serveur, qui connaît toutes les sources. S'il tarde ou s'il
    /// est hors de portée, les catalogues publics placent déjà les balises :
    /// hors VPN, la carte restait vide douze secondes à chaque déplacement.
    @MainActor
    static func around(_ coordinate: CLLocationCoordinate2D, radiusKm: Double, known: [MapStation],
                       show: @MainActor ([MapStation], Int) -> Void) async {
        await withTaskGroup(of: Answer.self) { group in
            group.addTask { await fromServer(coordinate, radiusKm: radiusKm) }
            group.addTask {
                if await ServerReach.shared.isWorthTrying() {
                    try? await Task.sleep(for: .seconds(1.5))
                    guard !Task.isCancelled else { return .catalog([]) }
                }
                return .catalog(await fromCatalogs(coordinate, radiusKm: radiusKm))
            }
            for await answer in group {
                switch answer {
                case .server(let found, let pending) where !found.isEmpty:
                    show(found, pending)
                    group.cancelAll()
                    return
                case .catalog(let found) where !Task.isCancelled:
                    // Il sert d'attente : il n'efface pas des relevés déjà affichés.
                    let read = Dictionary(known.filter { $0.polledAt != nil }.map { ($0.id, $0) },
                                          uniquingKeysWith: { first, _ in first })
                    show(found.map { $0.polledAt == nil ? read[$0.id] ?? $0 : $0 }, 0)
                default:
                    break
                }
            }
        }
    }

    private static func fromServer(_ coordinate: CLLocationCoordinate2D, radiusKm: Double) async -> Answer {
        guard await ServerReach.shared.isWorthTrying() else { return .server([], pending: 0) }
        do {
            let answer = try await ServerClient.shared.mapStations(
                near: (latitude: coordinate.latitude, longitude: coordinate.longitude), radiusKm: radiusKm)
            await ServerReach.shared.noteReachable()
            return .server(answer.stations.compactMap(MapStation.init(hit:)), pending: answer.pending ?? 0)
        } catch {
            await ServerReach.shared.note(failure: error)
            return .server([], pending: 0)
        }
    }

    private static func fromCatalogs(_ coordinate: CLLocationCoordinate2D, radiusKm: Double) async -> [MapStation] {
        // Un seul fichier donne le vent de tout le Morbihan.
        async let morbihan = (try? await WindMorbihanClient.shared.latestAll()) ?? [:]
        var found: [MapStation] = []
        for provider in BaliseProvider.allCases {
            let hits = await StationCatalog.nearby(latitude: coordinate.latitude,
                                                   longitude: coordinate.longitude,
                                                   provider: provider, radiusKm: radiusKm)
            found += hits.map { MapStation(balise: $0.balise, distanceKm: $0.km) }
        }
        let winds = await morbihan
        for index in found.indices where found[index].balise.provider == .windMorbihan {
            found[index].reading = winds[found[index].balise.id]
            found[index].polledAt = winds.isEmpty ? nil : .now
        }
        return found.sorted { ($0.distanceKm ?? 0) < ($1.distanceKm ?? 0) }
    }
}

private extension MapStation {
    init?(hit: ServerClient.MapHit) {
        guard let provider = BaliseProvider(rawValue: hit.provider),
              let lat = hit.lat, let lon = hit.lon else { return nil }
        self.init(balise: Balise(code: hit.code, name: hit.name ?? hit.code,
                                 altitude: hit.altitude.map { Int($0) }, latitude: lat, longitude: lon,
                                 provider: provider),
                  distanceKm: hit.km,
                  reading: hit.current?.reading,
                  periodSeconds: hit.period,
                  polledAt: FeedPayload.stamp(hit.polled),
                  silenceSeconds: hit.silence,
                  sensorGroup: hit.sensorGroup,
                  isPrimary: hit.isPrimary ?? true,
                  sensorCount: hit.sensorCount ?? 1,
                  offsetKnots: hit.offset)
    }
}

/// Fiche d'une balise touchée sur la carte : ses informations, son vent du
/// moment, son appartenance à tes spots, et un accès à sa page.
///
/// Toucher une balise la relit toujours à la source, et la carte en profite.
struct MapStationSheet: View {
    let station: MapStation
    @ObservedObject var store: WindStore
    var onRead: (WindSnapshot) -> Void
    var onAdded: () -> Void
    var onOpenDetail: () -> Void

    @State private var snapshot: WindSnapshot?
    @State private var isReading = true

    private var alreadyTracked: Bool {
        store.catalog.balises.contains { $0.key == station.balise.key }
    }

    /// « Même capteur que 3 autres fiches · corrigé de +1,5 nd ».
    private var partageText: String {
        let others = station.sensorCount - 1
        var text = others == 1 ? "Même capteur qu'une autre fiche"
                               : "Même capteur que \(others) autres fiches"
        if let offset = station.offsetKnots, abs(offset) > 0.01 {
            text += String(format: " · corrigé de %+.1f nd", offset)
        } else if station.isPrimary {
            text += " · mesure brute"
        }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            entete
            TimelineView(.periodic(from: .now, by: 2)) { context in
                releve(now: context.date)
            }
            Spacer(minLength: 0)
            actions
        }
        .padding(18)
        .padding(.top, 8)
        .presentationDragIndicator(.visible)
        .task {
            snapshot = station.snapshot
            guard !Demo.isOn else { isReading = false; return }
            let fresh = await BaliseClient(balise: station.balise).loadSnapshot { partial in
                await MainActor.run { adopt(partial) }
            }
            adopt(fresh)
            isReading = false
        }
    }

    private func adopt(_ incoming: WindSnapshot) {
        guard incoming.hasReading,
              incoming.current.date >= snapshot?.current.date ?? .distantPast else { return }
        snapshot = incoming
        onRead(incoming)
    }

    private var entete: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(station.balise.name).font(.headline).lineLimit(2)
                if alreadyTracked {
                    Label("Dans mes spots", systemImage: "star.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.yellow)
                        .labelStyle(.titleAndIcon)
                        .fixedSize()
                }
            }
            HStack(spacing: 6) {
                Text(station.balise.provider.label)
                if let km = station.distanceKm { Text("· \(Int(km)) km") }
                if let altitude = station.balise.altitude { Text("· \(altitude) m") }
            }
            .font(.caption).foregroundStyle(.secondary)

            if station.sensorCount > 1 {
                // Plusieurs fiches pour un seul anémomètre : le dire, pour qu'on
                // ne prenne pas deux affichages voisins pour deux mesures.
                Label(partageText, systemImage: "square.on.square.dashed")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func releve(now: Date) -> some View {
        let freshness = snapshot?.freshness(at: now) ?? .unknown
        return HStack(spacing: 14) {
            WindTile(reading: snapshot?.current, unit: store.unit, freshness: freshness)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if isReading && freshness != .live {
                        ProgressView().controlSize(.mini)
                        Text("Lecture à la source…")
                    } else {
                        Image(systemName: freshness.symbol)
                        Text(snapshot?.statusText(at: now) ?? "Aucun relevé publié")
                    }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(freshness == .live ? Color.primary : freshness.tint)
                if let reading = snapshot?.current {
                    Text(freshness == .offline
                         ? "Dernier relevé : \(store.unit.format(kmh: reading.averageKmh)) \(store.unit.symbol)"
                         : "\(reading.directionText) · \(store.unit.symbol)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var actions: some View {
        VStack(spacing: 8) {
            Button {
                store.addBalise(station.balise)
                onAdded()
            } label: {
                Label(alreadyTracked ? "Déjà dans mes spots" : "Ajouter à mes spots",
                      systemImage: alreadyTracked ? "checkmark.circle.fill" : "plus.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(alreadyTracked)

            // La page complète dans l'app : cadran, chiffres, courbe, position,
            // sans avoir à ajouter la balise à ses spots pour la consulter.
            Button {
                onOpenDetail()
            } label: {
                Label("Voir la page de la balise", systemImage: "chart.xyaxis.line")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
    }
}
