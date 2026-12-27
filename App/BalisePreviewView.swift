import SwiftUI
import CoreLocation

/// Page d'une balise qu'on ne suit pas (encore).
///
/// Même contenu que l'écran d'une balise suivie (cadran, chiffres, courbe,
/// position), tenu à jour tant qu'elle est ouverte, mais sans alertes ni activité
/// en direct, qui n'ont de sens que sur une balise suivie.
struct BalisePreviewView: View {
    let balise: Balise
    @ObservedObject var store: WindStore

    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: WindSnapshot?
    @State private var isLoading = true

    private var alreadyTracked: Bool {
        store.catalog.balises.contains { $0.key == balise.key }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    if let snapshot {
                        TimelineView(.periodic(from: .now, by: 2)) { context in
                            let freshness = snapshot.freshness(at: context.date)
                            VStack(spacing: 20) {
                                VStack(spacing: 6) {
                                    FreshnessBadge(freshness: freshness,
                                                   text: snapshot.statusText(at: context.date),
                                                   isRefreshing: isLoading && freshness != .live)
                                    Text("\(balise.provider.label) · publie \(snapshot.cadenceText)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(.top, 6)
                                CompassDial(reading: snapshot.current, unit: store.unit, freshness: freshness)
                                WindMetricsRow(reading: snapshot.current, unit: store.unit, freshness: freshness)
                            }
                        }
                        if snapshot.history.count > 1 {
                            WindChartCard(snapshot: snapshot, unit: store.unit)
                        }
                        if let coordinate = coordinate(snapshot) {
                            BaliseMapCard(balise: balise, coordinate: coordinate)
                        }
                    } else if isLoading {
                        ProgressView("Relevé en cours…")
                            .padding(.vertical, 60)
                    } else {
                        Label("\(balise.provider.label) ne publie rien pour cette balise",
                              systemImage: Freshness.unknown.symbol)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 60)
                    }
                    ajout
                    VStack(spacing: 3) {
                        Text(balise.subtitle)
                        Text("Données \(balise.pageURL.host() ?? balise.provider.label)")
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 30)
            }
            .navigationTitle(balise.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Fermer") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Link(destination: balise.pageURL) {
                        Image(systemName: "safari")
                    }
                }
            }
            .refreshable { await load() }
        }
        .task {
            snapshot = store.snapshots[balise.key] ?? SharedStore.shared.loadSnapshot(key: balise.key)
            // Une page ouverte se tient à jour, comme celle d'un spot suivi.
            while !Task.isCancelled {
                await load()
                let next = RefreshPolicy.nextLook(readingAt: snapshot?.current.date,
                                                  period: snapshot?.periodSeconds ?? 600,
                                                  freshness: snapshot?.freshness() ?? .unknown,
                                                  lastLook: .now, now: .now)
                try? await Task.sleep(for: .seconds(max(10, next.timeIntervalSinceNow)))
            }
        }
    }

    private var ajout: some View {
        Button {
            store.addBalise(balise)
            dismiss()
        } label: {
            Label(alreadyTracked ? "Déjà dans mes spots" : "Ajouter à mes spots",
                  systemImage: alreadyTracked ? "checkmark.circle.fill" : "plus.circle.fill")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        }
        .buttonStyle(.borderedProminent)
        .disabled(alreadyTracked)
    }

    private func coordinate(_ snapshot: WindSnapshot) -> CLLocationCoordinate2D? {
        guard let latitude = balise.latitude ?? snapshot.latitude,
              let longitude = balise.longitude ?? snapshot.longitude,
              !(latitude == 0 && longitude == 0) else { return nil }
        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    private func load() async {
        isLoading = true
        let loaded = await BaliseClient(balise: balise).loadSnapshot { partial in
            await MainActor.run { snapshot = partial }
        }
        if loaded.hasReading { snapshot = loaded }
        isLoading = false
    }
}
