import WidgetKit
import SwiftUI

@main
struct LiveXWindWatchWidgetBundle: WidgetBundle {
    var body: some Widget {
        WatchWindComplication()
    }
}

struct WatchEntry: TimelineEntry {
    let date: Date
    let snapshot: WindSnapshot
    let unit: WindUnit
    /// Ce que vaut le relevé **à l'heure de cette entrée**.
    ///
    /// Une complication ne se redessine pas toute seule entre deux
    /// rafraîchissements, et watchOS les rationne : c'est la timeline qui porte
    /// le vieillissement, sinon un chiffre d'il y a une heure passait pour frais
    /// jusqu'à ce qu'on la touche.
    var freshness: Freshness { snapshot.freshness(at: date) }
}

struct WatchProvider: TimelineProvider {
    func placeholder(in context: Context) -> WatchEntry {
        WatchEntry(date: .now, snapshot: .sample, unit: .kmh)
    }

    func getSnapshot(in context: Context, completion: @escaping (WatchEntry) -> Void) {
        let cached = WatchFeed.cached()
        let snapshot = cached.snapshot.hasReading || !context.isPreview ? cached.snapshot : .sample
        completion(WatchEntry(date: .now, snapshot: snapshot, unit: cached.unit))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<WatchEntry>) -> Void) {
        Task {
            // L'unité vient du serveur avec le relevé : c'est le seul moyen pour
            // cette extension de connaître le choix fait sur l'iPhone.
            let reading = await WatchFeed.load()
            let snapshot = reading.snapshot
            let now = Date()

            // Une entrée par étape : le vent tant qu'il vaut, puis le même avec
            // une horloge quand il a vieilli, puis un tiret quand il est trop
            // vieux pour renseigner qui que ce soit.
            let staleAt = snapshot.current.date.addingTimeInterval(snapshot.silenceLimit + 1)
            let deadAt = snapshot.current.date.addingTimeInterval(
                max(snapshot.silenceLimit, ComplicationView.usefulAge) + 1)
            let entries = ([now] + [staleAt, deadAt].filter { $0 > now }).map {
                WatchEntry(date: $0, snapshot: snapshot, unit: reading.unit)
            }

            // watchOS rationne les rafraîchissements de complication comme iOS ceux
            // des widgets : viser la minute ne ferait que griller le budget plus
            // vite pour le même résultat. On demande le prochain relevé, plancher
            // à 10 min, et l'ouverture de l'app rafraîchit immédiatement.
            var next = snapshot.nextExpectedUpdate
            if next.timeIntervalSinceNow < 600 {
                next = now.addingTimeInterval(600)
            }
            completion(Timeline(entries: entries, policy: .after(next)))
        }
    }
}

struct WatchWindComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "LiveXWindComplication", provider: WatchProvider()) { entry in
            ComplicationView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Vent")
        .description("Le vent de la balise affichée sur l'iPhone.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner,
                            .accessoryRectangular, .accessoryInline])
    }
}

struct ComplicationView: View {
    @Environment(\.widgetFamily) private var family
    let entry: WatchEntry

    private var reading: WindReading { entry.snapshot.current }
    /// Au-delà, un chiffre au poignet serait pris pour le vent du moment : on
    /// n'affiche plus qu'un tiret.
    static let usefulAge: TimeInterval = 30 * 60

    private var isLive: Bool { entry.freshness == .live }
    /// Plus rien d'utile à dire : balise muette, ou relevé trop vieux.
    private var isBlank: Bool {
        switch entry.freshness {
        case .live: return false
        case .outdated: return entry.date.timeIntervalSince(reading.date) > Self.usefulAge
        case .offline, .unknown: return true
        }
    }
    private var color: Color {
        isBlank ? .secondary : entry.freshness.windColor(kmh: reading.averageKmh)
    }
    private var speed: String {
        isBlank ? "—" : entry.unit.format(kmh: reading.averageKmh)
    }
    private var gust: String {
        isBlank ? "—" : entry.unit.format(kmh: reading.gustKmh)
    }
    /// L'heure du relevé remplace le secteur dès qu'il a vieilli : « 14:32 » dit
    /// mieux qu'un gris que ce n'est pas le vent de maintenant.
    private var caption: String {
        isLive ? reading.compass : reading.date.formatted(date: .omitted, time: .shortened)
    }

    var body: some View {
        switch family {
        case .accessoryRectangular: rectangular
        case .accessoryCorner: corner
        case .accessoryInline:
            Text("\(caption) \(speed)/\(gust) \(entry.unit.shortSymbol)")
        default: circular
        }
    }

    private var circular: some View {
        Gauge(value: isBlank ? 0 : min(reading.averageKmh ?? 0, 60), in: 0...60) {
            WindArrow(degrees: isBlank ? nil : reading.directionDegrees).frame(width: 7, height: 7)
        } currentValueLabel: {
            VStack(spacing: -2) {
                Text(speed)
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .minimumScaleFactor(0.7)
                Text(caption)
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .gaugeStyle(.accessoryCircular)
        .tint(color)
    }

    /// Coin de cadran.
    ///
    /// Le coin prend tout l'espace disponible pour le vent et sa flèche ; l'arc
    /// ne porte que le secteur et la rafale. L'unité en est retirée : elle se
    /// règle sur l'iPhone et ne change pas d'un coup d'œil à l'autre, alors
    /// qu'elle faisait tronquer le reste de la ligne.
    private var corner: some View {
        // Chiffre puis flèche, comme dans l'île dynamique : on lit la force,
        // puis d'où vient le vent.
        HStack(spacing: 2) {
            Text(speed)
                .font(.system(size: 30, weight: .bold, design: .rounded))
                .minimumScaleFactor(0.5)
                .lineLimit(1)
            WindArrow(degrees: isBlank ? nil : reading.directionDegrees, color: color)
                .frame(width: 19, height: 19)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .widgetLabel {
            // Le vent est répété ici : le coin est au bord de l'écran, l'arc se
            // lit plus facilement d'un coup d'œil.
            Text("\(speed) \(caption) · R \(gust)")
        }
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 3) {
                if isLive {
                    WindArrow(degrees: reading.directionDegrees)
                        .frame(width: 9, height: 9)
                } else {
                    Image(systemName: entry.freshness.symbol).font(.system(size: 9))
                }
                Text(entry.snapshot.baliseName)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                if !isLive, entry.snapshot.hasReading {
                    Text(caption).font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(speed)
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                Text(entry.unit.shortSymbol).font(.system(size: 9))
                Text("raf \(gust)").font(.system(size: 11))
            }
            WindSparkline(values: entry.snapshot.window(hours: 3).compactMap(\.averageKmh),
                          color: .primary)
                .frame(height: 10)
        }
    }
}
