import SwiftUI
import WidgetKit

@main
struct LiveXWindWatchApp: App {
    var body: some Scene {
        WindowGroup {
            WatchWindView()
        }
    }
}

@MainActor
final class WatchWindStore: ObservableObject {
    @Published private(set) var snapshot: WindSnapshot
    /// Suit l'iPhone : l'unité se règle là-bas, la montre s'aligne.
    @Published private(set) var unit: WindUnit
    @Published private(set) var isLoading = false

    init() {
        let cached = WatchFeed.cached()
        snapshot = cached.snapshot
        unit = cached.unit
        WatchLink.shared.activate()
    }

    func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        let known = snapshot
        let reading = await WatchFeed.load()
        guard !Task.isCancelled else { return }
        snapshot = reading.snapshot
        unit = reading.unit
        if known.baliseKey != snapshot.baliseKey || known.current.date != snapshot.current.date {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    /// Relit tant que l'app est à l'écran : elle ne se rafraîchissait qu'à
    /// l'ouverture, et le chiffre restait figé tant qu'on la regardait.
    func stayCurrent() async {
        while !Task.isCancelled {
            await refresh()
            let next = RefreshPolicy.nextLook(readingAt: snapshot.hasReading ? snapshot.current.date : nil,
                                              period: snapshot.periodSeconds,
                                              freshness: snapshot.freshness(),
                                              lastLook: .now, now: .now)
            try? await Task.sleep(for: .seconds(min(60, max(10, next.timeIntervalSinceNow))))
        }
    }
}

/// Écran principal + liste des spots, en deux pages qu'on feuillette
/// horizontalement : pas de défilement vertical à faire pour changer de spot.
struct WatchWindView: View {
    @StateObject private var store = WatchWindStore()
    @Environment(\.scenePhase) private var scenePhase
    @State private var page = 0

    var body: some View {
        TabView(selection: $page) {
            WatchMainView(store: store)
                .tag(0)
            NavigationStack {
                WatchSpotsView(store: store, page: $page)
            }
            .tag(1)
        }
        .tabViewStyle(.page(indexDisplayMode: .always))
        // Rejouée à chaque retour au premier plan, arrêtée quand on baisse le poignet.
        .task(id: scenePhase) {
            if scenePhase == .active { await store.stayCurrent() }
        }
    }
}

/// Page 1 : le relevé du spot sélectionné, sans rien à faire défiler.
struct WatchMainView: View {
    @ObservedObject var store: WatchWindStore

    private var reading: WindReading { store.snapshot.current }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            content(store.snapshot.freshness(at: context.date), now: context.date)
        }
    }

    private func content(_ freshness: Freshness, now: Date) -> some View {
        let color = freshness.windColor(kmh: reading.averageKmh)
        let isSilent = freshness == .offline || freshness == .unknown
        return VStack(spacing: 4) {
            HStack(spacing: 4) {
                Text(store.snapshot.baliseName)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if store.isLoading && !freshness.isLive {
                    ProgressView().controlSize(.mini)
                }
            }

            Spacer(minLength: 0)

            HStack(alignment: .center, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(isSilent ? "—" : store.unit.format(kmh: reading.averageKmh))
                        .font(.system(size: 44, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(color)
                    Text(store.unit.shortSymbol)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                WindArrow(degrees: isSilent ? nil : reading.directionDegrees, color: color)
                    .frame(width: 34, height: 34)
            }

            if !isSilent {
                Text("\(reading.directionText) · raf. \(store.unit.format(kmh: reading.gustKmh))")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(freshness.isLive ? Color.primary : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            Spacer(minLength: 0)

            HStack(spacing: 4) {
                Image(systemName: freshness.symbol)
                Text(store.snapshot.statusText(at: now))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(freshness.tint)
        }
        .padding(.horizontal, 6)
        .padding(.top, 2)
    }
}
