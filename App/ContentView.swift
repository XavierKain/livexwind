import SwiftUI
import Charts
import CoreLocation

struct ContentView: View {
    @ObservedObject var store: WindStore
    @State private var showAlerts = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    // Rien à montrer, donc on ne montre rien : l'instantané n'est
                    // alors qu'une maquette, et l'afficher inventait du vent.
                    if store.snapshot.hasReading {
                        // L'état change avec l'heure, pas seulement avec les
                        // relevés : un chiffre doit cesser de passer pour vrai
                        // même si plus rien n'arrive.
                        TimelineView(.periodic(from: .now, by: 2)) { context in
                            let freshness = store.snapshot.freshness(at: context.date)
                            VStack(spacing: 20) {
                                header(freshness, now: context.date)
                                CompassDial(reading: store.snapshot.current, unit: store.unit,
                                            freshness: freshness)
                                WindMetricsRow(reading: store.snapshot.current, unit: store.unit,
                                               freshness: freshness)
                            }
                        }
                        unitPicker
                        WindChartCard(snapshot: store.snapshot, unit: store.unit)
                    } else {
                        noReading
                    }
                    alertsCard
                    if let coordinate = baliseCoordinate {
                        BaliseMapCard(balise: store.balise, coordinate: coordinate)
                    }
                    liveActivityCard
                    serverCard
                    footer
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 30)
            }
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await store.refreshNow() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    let isPinned = store.isPinned(store.balise)
                    Button {
                        Task { await store.toggleActivity(for: store.balise) }
                    } label: {
                        Image(systemName: isPinned ? "pin.fill" : "pin")
                    }
                    .accessibilityLabel(isPinned ? "Arrêter l'activité en direct"
                                        : "Mettre ce spot en activité en direct")
                }
                ToolbarItem(placement: .principal) { titre }
                ToolbarItem(placement: .topBarTrailing) {
                    Link(destination: store.balise.pageURL) {
                        Image(systemName: "safari")
                    }
                }
            }
        }
        .sheet(isPresented: $showAlerts) { AlertSettingsView(store: store) }
    }

    /// Pour savoir quelle version on a sous les yeux en testant.
    private static let version: String = {
        let info = Bundle.main.infoDictionary
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(build))"
    }()

    private var titre: some View {
        VStack(spacing: 0) {
            Text(store.balise.name)
                .font(.headline)
                .lineLimit(1)
            Text(store.balise.provider.label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
    }

    /// La position n'est pas toujours publiée : le catalogue local peut être
    /// antérieur à son ajout, auquel cas le flux du serveur la fournit.
    private var baliseCoordinate: CLLocationCoordinate2D? {
        let latitude = store.balise.latitude ?? store.snapshot.latitude
        let longitude = store.balise.longitude ?? store.snapshot.longitude
        guard let latitude, let longitude,
              CLLocationCoordinate2DIsValid(CLLocationCoordinate2D(latitude: latitude, longitude: longitude)),
              !(latitude == 0 && longitude == 0) else { return nil }
        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    // MARK: Sections

    /// Écran d'une balise dont on n'a rien : ni lecture directe, ni flux
    /// serveur, ni cache. Le dire, plutôt que de meubler.
    private var noReading: some View {
        VStack(spacing: 10) {
            Image(systemName: store.isLoading ? "arrow.triangle.2.circlepath" : "wind")
                .font(.system(size: 38))
                .foregroundStyle(.secondary)
            Text(store.isLoading ? "Relevé en cours…" : "Aucun relevé")
                .font(.headline)
            Text(store.isLoading
                 ? "Première lecture de cette balise."
                 : "\(store.balise.provider.label) ne publie rien pour cette balise. Elle est muette à la source, pas seulement ici.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
    }

    private func header(_ freshness: Freshness, now: Date) -> some View {
        VStack(spacing: 6) {
            FreshnessBadge(freshness: freshness, text: store.snapshot.statusText(at: now),
                           isRefreshing: store.isLoading && freshness != .live)
            Text(headerDetail(freshness, now: now))
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 6)
    }

    private func headerDetail(_ freshness: Freshness, now: Date) -> String {
        let taken = store.snapshot.current.date.formatted(date: .omitted, time: .shortened)
        let looked = Age.since(store.snapshot.fetchedAt, now: now)
        switch freshness {
        case .live:
            return "Relevé de \(taken) · publie \(store.snapshot.cadenceText)"
        case .outdated:
            return store.isLoading ? "Relevé de \(taken) · nouvelle lecture en cours"
                : "Relevé de \(taken) · dernière lecture il y a \(looked)"
        case .offline:
            return "La balise ne publie plus · vérifié il y a \(looked)"
        case .unknown:
            return ""
        }
    }

    private var unitPicker: some View {
        Picker("Unité", selection: $store.unit) {
            Text("km/h").tag(WindUnit.kmh)
            Text("nœuds").tag(WindUnit.knots)
        }
        .pickerStyle(.segmented)
        .frame(maxWidth: 260)
    }

    private var alertsCard: some View {
        Button { showAlerts = true } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    Image(systemName: alertsAreBlind ? "bell.badge.slash.fill"
                          : store.alerts.enabled ? "bell.badge.fill" : "bell.slash")
                        .font(.title3)
                        .foregroundStyle(store.alerts.enabled ? Color.orange : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Alertes de seuil").font(.headline).foregroundStyle(.primary)
                        Text(alertsSummary).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
                // Sur sa propre ligne, pleine largeur. Coincé entre le résumé et
                // le chevron, cet avertissement imposait sa largeur idéale (une
                // seule ligne) à toute la carte, et l'écran se mettait à défiler
                // latéralement.
                if alertsAreBlind {
                    HStack(alignment: .top, spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text("Ne peut pas se déclencher : \(store.snapshot.blindText)")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
    }

    /// Seuils armés sur une balise que le serveur ne reçoit plus : ils ne
    /// partiront pas, app fermée.
    private var alertsAreBlind: Bool {
        store.alerts.enabled && store.snapshot.alertsAreBlind
    }

    private var alertsSummary: String {
        guard store.alerts.enabled else { return "Désactivées. Touche pour définir un seuil" }
        let source = store.alerts.useGusts ? "rafales" : "vent moyen"
        var parts: [String] = []
        if store.alerts.upperEnabled {
            parts.append("≥ \(store.unit.format(kmh: store.alerts.upperKmh))")
        }
        if store.alerts.lowerEnabled {
            parts.append("≤ \(store.unit.format(kmh: store.alerts.lowerKmh))")
        }
        if parts.isEmpty { return "Aucun seuil actif" }
        return "\(source) \(parts.joined(separator: " · ")) \(store.unit.symbol) · \(store.alerts.startHour)h-\(store.alerts.endHour)h"
    }

    private var serverCard: some View {
        HStack(spacing: 12) {
            Image(systemName: serverIcon)
                .font(.title3)
                .foregroundStyle(serverColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("Push serveur").font(.headline)
                Text(store.serverDetail ?? "Vérification…")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button {
                Task { await store.checkServer() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(14)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 18))
    }

    private var serverIcon: String {
        switch store.serverReachable {
        case .some(true): return "antenna.radiowaves.left.and.right"
        case .some(false): return "antenna.radiowaves.left.and.right.slash"
        case nil: return "antenna.radiowaves.left.and.right"
        }
    }

    private var serverColor: Color {
        switch store.serverReachable {
        case .some(true): return .green
        case .some(false): return .orange
        case nil: return .secondary
        }
    }

    /// L'activité en direct a son propre spot. Cet écran dit lequel, et n'en
    /// change que si on le demande.
    private var liveActivityCard: some View {
        let pinned = store.pinnedBalise
        let isHere = store.isPinned(store.balise)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Activité en direct").font(.headline)
                Spacer()
                if store.liveActivity.isActive {
                    Label("en cours", systemImage: "pin.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tint)
                }
            }

            Group {
                if isHere {
                    Text("**\(store.balise.name)** est sur l'écran verrouillé et l'île dynamique. Consulter un autre spot n'y change rien.")
                } else if let pinned {
                    Text("**\(pinned.name)** est sur l'écran verrouillé et y reste pendant que tu regardes \(store.balise.name).")
                } else {
                    Text("Garde le vent de **\(store.balise.name)** sur l'écran verrouillé et l'île dynamique, même en consultant d'autres spots.")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if store.liveActivity.isActive {
                Label(store.liveActivity.serverFollows
                      ? "Mise à jour par le serveur, app fermée comprise"
                      : "Serveur hors de portée : mise à jour seulement quand l'app tourne",
                      systemImage: store.liveActivity.serverFollows ? "checkmark.circle" : "exclamationmark.triangle")
                    .font(.caption2)
                    .foregroundStyle(store.liveActivity.serverFollows ? Color.green : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                if !isHere {
                    Button {
                        Task { await store.toggleActivity(for: store.balise) }
                    } label: {
                        Label(pinned == nil ? "Activer" : "Passer à ce spot", systemImage: "pin")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                if store.liveActivity.isActive {
                    Button {
                        Task { await store.liveActivity.stop() }
                    } label: {
                        Label("Arrêter", systemImage: "stop.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                }
            }
            if let error = store.liveActivity.lastError {
                Text(error).font(.caption2).foregroundStyle(.orange)
            }
            appointsPicker
        }
        .padding(14)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 18))
    }

    /// Deux balises d'appoint au plus, affichées sous la principale sur l'écran
    /// verrouillé, de quoi comparer le vent d'ici à celui d'à côté.
    @ViewBuilder
    private var appointsPicker: some View {
        if !store.secondaryCandidates.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Divider().opacity(0.4)
                Text("Aussi sur l'écran verrouillé (2 maximum)")
                    .font(.caption2).foregroundStyle(.secondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(store.secondaryCandidates) { balise in
                            let rank = store.activitySecondaries.firstIndex(of: balise.key)
                            Button {
                                store.toggleSecondary(balise)
                            } label: {
                                HStack(spacing: 3) {
                                    if let rank {
                                        Text("\(rank + 2)")
                                            .font(.system(size: 9, weight: .bold, design: .rounded))
                                    }
                                    Text(balise.name).lineLimit(1)
                                }
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 8).padding(.vertical, 5)
                                .background(rank != nil
                                            ? Color.accentColor.opacity(0.28)
                                            : Color.gray.opacity(0.14),
                                            in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(rank == nil && store.activitySecondaries.count >= 2)
                        }
                    }
                }
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 3) {
            Text(store.balise.subtitle)
            Text("Données \(store.balise.pageURL.host() ?? store.balise.provider.label)")
            Text("LiveXWind \(Self.version)")
        }
        .font(.caption2)
        .foregroundStyle(.tertiary)
    }}
