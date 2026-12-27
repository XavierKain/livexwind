import SwiftUI

/// Tous les spots suivis, leur vent du moment, et celui qu'on porte en activité
/// en direct.
///
/// Deux gestes distincts, un par zone : toucher la ligne ouvre le spot, toucher
/// l'épingle le met sur l'écran verrouillé. Le premier ne change jamais le second.
struct SpotsOverviewView: View {
    @ObservedObject var store: WindStore
    var onOpen: () -> Void

    @State private var showBalises = false

    private func freshness(_ balise: Balise) -> Freshness {
        store.snapshots[balise.key]?.freshness() ?? .unknown
    }

    private var speaking: [Balise] {
        store.catalog.balises.filter { [.live, .outdated].contains(freshness($0)) }
    }

    private var silent: [Balise] {
        store.catalog.balises.filter { [.offline, .unknown].contains(freshness($0)) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section { summary }
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 8, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)

                if !speaking.isEmpty {
                    Section { ForEach(speaking, content: row) }
                }
                if !silent.isEmpty {
                    Section {
                        ForEach(silent, content: row)
                    } header: {
                        Text("Sans vent à montrer")
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Mes spots")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await store.refreshAll() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showBalises = true
                    } label: {
                        Label("Gérer", systemImage: "plus.circle")
                    }
                }
            }
            .sheet(isPresented: $showBalises) {
                BalisesView(store: store)
            }
        }
    }

    // MARK: Pièces

    private var summary: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Des piles et non des `Label` : dans une liste, ceux-ci réservent une
            // colonne à leur icône, et le texte n'avait plus la place de tenir.
            HStack(spacing: 12) {
                ForEach([Freshness.live, .outdated, .offline, .unknown], id: \.self) { state in
                    let count = store.catalog.balises.filter { freshness($0) == state }.count
                    if count > 0 {
                        HStack(spacing: 4) {
                            Circle().fill(state.tint).frame(width: 7, height: 7)
                            Text("\(count) \(state.label.lowercased())")
                        }
                        .foregroundStyle(state == .live ? Color.primary : state.tint)
                    }
                }
            }
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .minimumScaleFactor(0.75)

            if let pinned = store.pinnedBalise {
                HStack(spacing: 10) {
                    Image(systemName: "pin.fill")
                    VStack(alignment: .leading, spacing: 1) {
                        Text("En activité en direct").font(.caption2).foregroundStyle(.secondary)
                        Text(pinned.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Button("Arrêter") {
                        Task { await store.toggleActivity(for: pinned) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(.red)
                }
                .foregroundStyle(Color.accentColor)
                .padding(12)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "pin")
                    Text("Épingle un spot pour le garder sur l'écran verrouillé")
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            if let error = store.liveActivity.lastError {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "exclamationmark.triangle")
                    Text(error).fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption).foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ balise: Balise) -> some View {
        SpotCard(balise: balise,
                 snapshot: store.snapshots[balise.key],
                 unit: store.unit,
                 isPinned: store.isPinned(balise),
                 isShown: balise.id == store.catalog.selectedID,
                 hasAlerts: store.hasAlerts(balise),
                 isRefreshing: store.isRefreshing(balise),
                 onOpen: {
                     store.select(baliseID: balise.id)
                     onOpen()
                 },
                 onPin: { Task { await store.toggleActivity(for: balise) } })
            .listRowInsets(EdgeInsets(top: 4, leading: 14, bottom: 4, trailing: 14))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .swipeActions(edge: .trailing) {
                if store.catalog.balises.count > 1 {
                    Button(role: .destructive) {
                        Task { await store.removeBalise(id: balise.id) }
                    } label: {
                        Label("Retirer", systemImage: "trash")
                    }
                }
            }
    }
}

/// Une ligne : le vent dans son carreau, le nom, l'état en toutes lettres, la
/// tendance, et l'épingle.
private struct SpotCard: View {
    let balise: Balise
    let snapshot: WindSnapshot?
    let unit: WindUnit
    let isPinned: Bool
    let isShown: Bool
    let hasAlerts: Bool
    let isRefreshing: Bool
    let onOpen: () -> Void
    let onPin: () -> Void

    var body: some View {
        // L'âge avance même quand aucun relevé n'arrive : c'est justement là
        // qu'il compte.
        TimelineView(.periodic(from: .now, by: 5)) { context in
            content(now: context.date)
        }
    }

    private func content(now: Date) -> some View {
        let freshness = snapshot?.freshness(at: now) ?? .unknown
        return HStack(spacing: 12) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    WindTile(reading: snapshot?.current, unit: unit, freshness: freshness)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(balise.name)
                            .font(.headline)
                            .lineLimit(1)
                            .foregroundStyle(freshness == .live || freshness == .outdated
                                             ? Color.primary : Color.secondary)
                        status(freshness, now: now)
                        details(freshness)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onPin) {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(isPinned ? Color.white : Color.secondary)
                    .frame(width: 40, height: 40)
                    .background(isPinned ? Color.accentColor : Color.gray.opacity(0.16), in: Circle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isPinned ? "Arrêter l'activité en direct"
                                : "Mettre \(balise.name) en activité en direct")
        }
        .padding(10)
        .background(Color.gray.opacity(isShown ? 0.2 : 0.1),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            if isPinned {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1.5)
            }
        }
    }

    private func status(_ freshness: Freshness, now: Date) -> some View {
        HStack(spacing: 5) {
            if isRefreshing && freshness != .live {
                ProgressView().controlSize(.mini)
                Text("Lecture…")
            } else {
                Circle().fill(freshness.tint).frame(width: 7, height: 7)
                Text(snapshot?.statusText(at: now) ?? "Aucun relevé")
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(freshness == .live ? Color.primary : freshness.tint)
        .lineLimit(1)
        .minimumScaleFactor(0.85)
    }

    private func details(_ freshness: Freshness) -> some View {
        HStack(spacing: 6) {
            if hasAlerts {
                // Cloche barrée quand le serveur ne reçoit plus la balise : le
                // seuil est armé, mais il ne peut pas partir.
                let blind = snapshot?.alertsAreBlind == true
                Image(systemName: blind ? "bell.slash.fill" : "bell.fill")
                    .foregroundStyle(blind ? Color.secondary : Color.orange)
            }
            switch freshness {
            case .live, .outdated:
                Text(snapshot?.current.compass ?? "")
                    .fontWeight(.semibold)
                if let history = snapshot?.window(hours: 3), history.count > 2 {
                    WindSparkline(values: history.compactMap(\.averageKmh),
                                  color: freshness.windColor(kmh: snapshot?.current.averageKmh))
                        .frame(width: 70, height: 14)
                }
            case .offline:
                Text("dernier relevé \(unit.format(kmh: snapshot?.current.averageKmh)) \(unit.symbol)")
            case .unknown:
                Text(balise.provider.label)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}
