import SwiftUI

/// Liste des spots sur la montre.
///
/// La liste et les relevés viennent du miroir public en un seul fichier ; le
/// changement de spot passe par l'iPhone, qui reste seul à écrire côté serveur.
struct WatchSpotsView: View {
    @ObservedObject var store: WatchWindStore
    /// Revient sur l'écran principal une fois le nouveau spot confirmé : les deux
    /// écrans sont deux pages d'un même `TabView`.
    @Binding var page: Int

    @State private var spots: [SpotSummary] = []
    @State private var isLoading = true
    @State private var pending: Int?
    @State private var message: String?

    var body: some View {
        List {
            if isLoading && spots.isEmpty {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Chargement…").foregroundStyle(.secondary)
                }
            }

            ForEach(spots, id: \.key) { spot in
                Button {
                    select(spot)
                } label: {
                    row(spot)
                }
            }

            if let message {
                Text(message)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Spots")
        .task(id: page) {
            while page == 1 && !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(45))
            }
        }
        .refreshable { await load() }
    }

    private func row(_ spot: SpotSummary) -> some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            row(spot, freshness: spot.freshness(at: context.date), now: context.date)
        }
    }

    private func row(_ spot: SpotSummary, freshness: Freshness, now: Date) -> some View {
        let reading = spot.reading
        let color = freshness.windColor(kmh: reading?.averageKmh)
        let hasWind = freshness == .live || freshness == .outdated
        return HStack(spacing: 8) {
            Group {
                if hasWind {
                    WindArrow(degrees: reading?.directionDegrees, color: color)
                } else {
                    Image(systemName: freshness.symbol).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 14, height: 14)

            VStack(alignment: .leading, spacing: 1) {
                Text(spot.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Group {
                    if freshness == .live {
                        Text("raf. \(store.unit.format(kmh: reading?.gustKmh))").foregroundStyle(.orange)
                    } else if let date = reading?.date {
                        Text("\(freshness.label.lowercased()) · \(Age.since(date, now: now))")
                            .foregroundStyle(freshness.tint)
                    } else {
                        Text(freshness.label.lowercased()).foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 10))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            }

            Spacer(minLength: 2)

            if pending == spot.id {
                ProgressView().controlSize(.mini)
            } else {
                Text(hasWind ? store.unit.format(kmh: reading?.averageKmh) : "—")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(color)
            }
        }
    }

    private func load() async {
        isLoading = true
        let found = await WatchFeed.spots()
        // Une requête ratée ne vide pas la liste : elle la laisse vieillir.
        if !found.isEmpty { spots = found }
        isLoading = false
    }

    private func select(_ spot: SpotSummary) {
        pending = spot.id
        message = nil
        Task {
            let delivered = await WatchLink.shared.requestSelection(baliseID: spot.id)
            if delivered {
                // On attend que le pointeur publié désigne bien ce spot, sinon
                // on rechargerait l'ancien et la montre afficherait le mauvais.
                if await WatchFeed.waitForSelection(id: spot.id) {
                    await store.refresh()
                    withAnimation { page = 0 }
                } else {
                    message = "L'iPhone n'a pas encore appliqué le changement."
                }
            } else {
                message = "iPhone hors de portée. Le changement sera appliqué dès qu'il revient."
            }
            pending = nil
        }
    }
}
