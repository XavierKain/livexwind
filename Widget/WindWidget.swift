import WidgetKit
import SwiftUI
import AppIntents

struct WindEntry: TimelineEntry {
    let date: Date
    let snapshot: WindSnapshot
    let unit: WindUnit
    let windowHours: Double
    /// Ce que vaut le relevé **à l'heure de cette entrée** : iOS ne redessine pas
    /// un widget entre deux rafraîchissements, c'est la timeline qui prévoit le
    /// vieillissement du chiffre.
    var freshness: Freshness { snapshot.freshness(at: date) }
}

struct WindProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> WindEntry {
        WindEntry(date: .now, snapshot: .sample, unit: .kmh, windowHours: 6)
    }

    func snapshot(for configuration: WindConfigurationIntent, in context: Context) async -> WindEntry {
        let balise = configuration.balise?.balise ?? SelectedSpot.last?.balise ?? .pyla
        let cached = SharedStore.shared.loadSnapshot(key: balise.key)
            ?? (context.isPreview ? .sample : .placeholder(balise: balise))
        return WindEntry(date: .now, snapshot: cached,
                         unit: configuration.unit.unit, windowHours: configuration.window.hours)
    }

    func timeline(for configuration: WindConfigurationIntent, in context: Context) async -> Timeline<WindEntry> {
        let balise: Balise
        if let chosen = configuration.balise?.balise {
            balise = chosen
        } else {
            // Rien de choisi : le spot affiché dans l'app, pas toujours le Pyla.
            balise = await SelectedSpot.fetch()?.balise ?? .pyla
        }
        let snapshot = await BaliseClient(balise: balise).loadSnapshot()
        let now = Date()

        // Le relevé, puis le même daté dès qu'il cesse d'être le vent du moment :
        // entre deux rafraîchissements, un widget affiche ce que la timeline a
        // prévu, et rien d'autre.
        let staleAt = snapshot.current.date.addingTimeInterval(snapshot.silenceLimit + 1)
        let entries = ([now] + [staleAt].filter { $0 > now }).map {
            WindEntry(date: $0, snapshot: snapshot, unit: configuration.unit.unit,
                      windowHours: configuration.window.hours)
        }

        // On vise le prochain relevé de cette balise, mais iOS ne rafraîchit un
        // widget que quelques dizaines de fois par jour : viser la minute serait
        // du gaspillage de budget, d'où le plancher de 5 min.
        var next = snapshot.nextExpectedUpdate
        if next.timeIntervalSinceNow < 300 {
            next = now.addingTimeInterval(300)
        }
        return Timeline(entries: entries, policy: .after(next))
    }
}

struct WindWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: AppConfig.widgetKind,
                               intent: WindConfigurationIntent.self,
                               provider: WindProvider()) { entry in
            WindWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(AppConfig.spotURL(key: entry.snapshot.baliseKey))
        }
        .configurationDisplayName("Vent balise")
        .description("Le vent d'un de tes spots, daté quand il n'est plus du moment.")
        .supportedFamilies([
            .systemSmall, .systemMedium, .systemLarge,
            .accessoryRectangular, .accessoryCircular, .accessoryInline
        ])
    }
}

struct WindWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: WindEntry

    private var reading: WindReading { entry.snapshot.current }
    private var freshness: Freshness { entry.freshness }
    private var isLive: Bool { freshness == .live }
    private var isSilent: Bool { freshness == .offline || freshness == .unknown }
    private var color: Color { freshness.windColor(kmh: reading.averageKmh) }
    /// Une balise muette n'a plus de vent à montrer.
    private var speed: String { isSilent ? "—" : entry.unit.format(kmh: reading.averageKmh) }
    private var gust: String { isSilent ? "—" : entry.unit.format(kmh: reading.gustKmh) }
    private var arrow: Int? { isSilent ? nil : reading.directionDegrees }
    private var numberStyle: Color { isLive ? .primary : .secondary }

    /// La direction tant que le vent est du moment ; ensuite, l'état et l'âge.
    @ViewBuilder
    private func status(_ direction: String) -> some View {
        switch freshness {
        case .live:
            Text(direction).foregroundStyle(color)
        case .outdated:
            HStack(spacing: 3) {
                Image(systemName: freshness.symbol)
                Text(reading.date, style: .relative)
            }
            .foregroundStyle(freshness.tint)
        case .offline, .unknown:
            Label(freshness.label, systemImage: freshness.symbol)
                .labelStyle(.titleAndIcon)
                .foregroundStyle(.secondary)
        }
    }

    var body: some View {
        switch family {
        case .systemSmall: small
        case .systemMedium: medium
        case .systemLarge: large
        case .accessoryRectangular: rectangular
        case .accessoryCircular: circular
        default: inline
        }
    }

    // MARK: Écran d'accueil

    private var small: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                if isLive {
                    WindArrow(degrees: arrow, color: color).frame(width: 13, height: 13)
                }
                status(reading.compass)
                    .font(.caption2.weight(.bold)).lineLimit(1).minimumScaleFactor(0.7)
                Spacer(minLength: 2)
                Text(reading.date, style: .time)
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(speed)
                    .font(.system(size: 42, weight: .bold, design: .rounded))
                    .foregroundStyle(numberStyle)
                    .minimumScaleFactor(0.6)
                Text(entry.unit.shortSymbol).font(.caption2).foregroundStyle(.secondary)
            }
            Text("raf. \(gust) · mini \(isSilent ? "—" : entry.unit.format(kmh: reading.minKmh))")
                .font(.system(size: 10)).foregroundStyle(.secondary)
            WindSparkline(values: sparkValues, color: color)
                .frame(height: 26)
            Text(entry.snapshot.baliseName)
                .font(.system(size: 9)).foregroundStyle(.tertiary).lineLimit(1)
        }
    }

    private var medium: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    if isLive {
                        WindArrow(degrees: arrow, color: color).frame(width: 14, height: 14)
                    }
                    status(reading.directionText)
                        .font(.caption.weight(.bold)).lineLimit(1).minimumScaleFactor(0.7)
                }
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(speed)
                        .font(.system(size: 44, weight: .bold, design: .rounded))
                        .foregroundStyle(numberStyle)
                        .minimumScaleFactor(0.6)
                    Text(entry.unit.shortSymbol).font(.caption2).foregroundStyle(.secondary)
                }
                Text("raf. \(gust)")
                    .font(.caption2).foregroundStyle(isLive ? Color.orange : Color.secondary)
                Spacer(minLength: 0)
                Text(reading.date, style: .time)
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            .frame(width: 112, alignment: .leading)

            VStack(alignment: .trailing, spacing: 2) {
                WindChart(readings: entry.snapshot.window(hours: entry.windowHours),
                          unit: entry.unit, periodSeconds: entry.snapshot.periodSeconds,
                          compact: true)
                Text(entry.snapshot.baliseName)
                    .font(.system(size: 9)).foregroundStyle(.tertiary)
            }
        }
    }

    private var large: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.snapshot.baliseName).font(.headline)
                    HStack(spacing: 4) {
                        if isLive {
                            WindArrow(degrees: arrow, color: color).frame(width: 13, height: 13)
                        }
                        status(reading.directionText).font(.caption.weight(.semibold)).lineLimit(1)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(speed)
                            .font(.system(size: 46, weight: .bold, design: .rounded))
                            .foregroundStyle(numberStyle)
                        Text(entry.unit.shortSymbol).font(.caption).foregroundStyle(.secondary)
                    }
                    Text("raf. \(gust) · mini \(isSilent ? "—" : entry.unit.format(kmh: reading.minKmh))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            WindChart(readings: entry.snapshot.window(hours: entry.windowHours), unit: entry.unit,
                      periodSeconds: entry.snapshot.periodSeconds)
            HStack {
                Text(reading.date, style: .time)
                Text("· relevé \(entry.snapshot.cadenceText)")
                Spacer()
                if let temp = reading.temperature { Text("\(Int(temp))°") }
            }
            .font(.caption2).foregroundStyle(.tertiary)
        }
    }

    // MARK: Écran verrouillé

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 3) {
                if isLive {
                    WindArrow(degrees: arrow).frame(width: 10, height: 10)
                    Text(reading.compass).font(.caption2.weight(.bold))
                } else {
                    Image(systemName: freshness.symbol).font(.system(size: 10, weight: .bold))
                    Text(freshness.label).font(.caption2.weight(.bold)).lineLimit(1).minimumScaleFactor(0.8)
                }
                Text(reading.date, style: .time)
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(speed)
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                Text(entry.unit.shortSymbol).font(.system(size: 10))
                Text("raf \(gust)").font(.system(size: 11))
            }
            WindSparkline(values: sparkValues, color: .primary)
                .frame(height: 12)
        }
    }

    private var circular: some View {
        Gauge(value: isSilent ? 0 : min(reading.averageKmh ?? 0, 60), in: 0...60) {
            if isLive {
                WindArrow(degrees: arrow).frame(width: 8, height: 8)
            } else {
                Image(systemName: freshness.symbol).font(.system(size: 8, weight: .bold))
            }
        } currentValueLabel: {
            Text(speed)
                .font(.system(size: 16, weight: .bold, design: .rounded))
        }
        .gaugeStyle(.accessoryCircular)
    }

    private var inline: some View {
        Text("\(isLive ? reading.compass : reading.date.formatted(date: .omitted, time: .shortened)) \(speed)/\(gust) \(entry.unit.shortSymbol)")
    }

    private var sparkValues: [Double] {
        let values = entry.snapshot.window(hours: 3).compactMap(\.averageKmh)
        return values.count > 1 ? values : [0, reading.averageKmh ?? 0]
    }
}
