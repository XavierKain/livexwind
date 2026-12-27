import ActivityKit
import WidgetKit
import SwiftUI

struct WindLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WindActivityAttributes.self) { context in
            LiveActivityContent(context: context)
                // Sur le Mac, ce panneau s'ouvre par-dessus une fenêtre claire :
                // à 0,55 le blanc traversait et le texte devenait illisible.
                .activityBackgroundTint(Color.black.opacity(0.95))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(context.attributes.baliseKey.flatMap(AppConfig.spotURL))
        } dynamicIsland: { context in
            let state = context.state
            let unit = state.unit
            // iOS redessine l'activité à l'heure de péremption. Sans en tenir
            // compte, une balise tue depuis deux heures gardait son chiffre en
            // couleur, comme si le vent venait d'être mesuré.
            let isStale = context.isStale
            let color = isStale ? Color.gray : WindPalette.color(kmh: state.averageKmh)
            let gustColor = isStale ? Color.gray : Color.orange

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    // Les coins de l'île dynamique sont arrondis : collé au bord,
                    // le libellé passe sous la courbe et le « m » de « moyen »
                    // disparaît. Quelques points de marge l'en écartent.
                    VStack(alignment: .leading, spacing: 1) {
                        Text("moyen")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text(unit.format(kmh: state.averageKmh))
                                .font(.system(size: 30, weight: .bold, design: .rounded))
                                .foregroundStyle(color)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                            Text(unit.shortSymbol)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.leading, 6)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("rafales")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text("\(unit.format(kmh: state.gustKmh)) \(unit.shortSymbol)")
                            .font(.system(size: 20, weight: .semibold, design: .rounded))
                            .foregroundStyle(gustColor)
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                    }
                    .padding(.trailing, 6)
                }
                DynamicIslandExpandedRegion(.center) {
                    HStack(spacing: 4) {
                        WindArrow(degrees: state.directionDegrees, color: color)
                            .frame(width: 13, height: 13)
                        Text("\(state.directionLabel) \(state.directionDegrees)°")
                            .font(.caption.weight(.bold))
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    // Le nom du spot ne tient pas dans la pastille compacte sans
                    // rapetisser les chiffres. Il est ici, sur toute la largeur,
                    // où la vue dépliée lui laisse la place : c'est ce que le Mac
                    // ouvre quand on clique la pastille.
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Label(context.attributes.baliseName, systemImage: "wind")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                            Spacer(minLength: 4)
                            ReadingTime(date: state.readingDate, isStale: isStale)
                                .font(.system(size: 10))
                                .fixedSize()
                        }
                        WindSparkline(values: state.trendKmh, color: color)
                            .frame(height: 20)
                    }
                }
            } compactLeading: {
                // Plus étroit que l'île dynamique quand macOS relaie l'activité
                // dans la barre des menus : sans ces garde-fous, SwiftUI rogne
                // le chiffre plutôt que la flèche, et « 12 » devient « 1… ».
                HStack(spacing: 1) {
                    if isStale {
                        Image(systemName: "clock").font(.system(size: 9, weight: .bold)).foregroundStyle(color)
                    } else {
                        WindArrow(degrees: state.directionDegrees, color: color)
                            .frame(width: 9, height: 9)
                    }
                    Text(unit.format(kmh: state.averageKmh))
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(isStale ? Color.gray : Color.primary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .layoutPriority(1)
                }
            } compactTrailing: {
                Text(unit.format(kmh: state.gustKmh))
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(gustColor)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            } minimal: {
                // Emplacement partagé avec une autre activité : il n'y tient que
                // deux éléments. On garde la force et la direction : la rafale
                // ne rentre pas, et un chiffre sans direction ne dit rien.
                HStack(spacing: 1) {
                    Text(unit.format(kmh: state.averageKmh))
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(color)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .layoutPriority(1)
                    WindArrow(degrees: state.directionDegrees, color: color)
                        .frame(width: 9, height: 9)
                }
            }
            .keylineTint(color)
            .widgetURL(context.attributes.baliseKey.flatMap(AppConfig.spotURL))
        }
        // Sans ça, l'Apple Watch se rabat sur la vue compacte de l'île dynamique
        // et n'affiche presque rien dans la pile intelligente.
        .supplementalActivityFamilies([.small])
    }
}

/// L'heure du relevé, et ce qu'elle vaut : en orange avec une horloge dès que ce
/// n'est plus le vent du moment.
private struct ReadingTime: View {
    let date: Date
    let isStale: Bool

    var body: some View {
        HStack(spacing: 3) {
            if isStale {
                Image(systemName: "clock")
                Text("relevé de")
            }
            Text(date, style: .time)
        }
        .foregroundStyle(isStale ? Color.orange : Color.secondary)
        .lineLimit(1)
    }
}

/// Contenu de l'activité en direct, décliné selon l'endroit où il s'affiche :
/// pleine largeur sur l'écran verrouillé de l'iPhone, plus resserré dans la pile
/// intelligente de l'Apple Watch, avec les mêmes informations.
struct LiveActivityContent: View {
    @Environment(\.activityFamily) private var family
    let context: ActivityViewContext<WindActivityAttributes>

    private var state: WindActivityAttributes.ContentState { context.state }
    private var unit: WindUnit { state.unit }
    private var color: Color {
        context.isStale ? .gray : WindPalette.color(kmh: state.averageKmh)
    }

    var body: some View {
        switch family {
        case .small: watch
        default: lockScreen
        }
    }

    private var entete: some View {
        HStack {
            if state.secondaries?.isEmpty == false {
                Text("1")
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .frame(width: 12)
            }
            Label(context.attributes.baliseName, systemImage: "wind")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
            Spacer()
            ReadingTime(date: state.readingDate, isStale: context.isStale)
                .font(.caption2)
        }
    }

    private var chiffres: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(unit.format(kmh: state.averageKmh))
                    .font(.system(size: 38, weight: .bold, design: .rounded))
                    .foregroundStyle(color)
                Text(unit.symbol).font(.caption).foregroundStyle(.secondary)
            }
            Text("rafales \(unit.format(kmh: state.gustKmh)) · mini \(unit.format(kmh: state.minKmh))")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var boussole: some View {
        VStack(spacing: 0) {
            WindArrow(degrees: state.directionDegrees, color: color)
                .frame(width: 26, height: 26)
            Text(state.directionLabel)
                .font(.caption2.weight(.bold)).foregroundStyle(color)
        }
    }

    private var lockScreen: some View {
        VStack(spacing: 6) {
            entete
            HStack(alignment: .center, spacing: 14) {
                boussole
                chiffres
                Spacer()
                WindSparkline(values: state.trendKmh, color: color)
                    .frame(width: 74, height: 34)
            }
            secondaires
        }
        .padding(14)
    }

    /// Les balises d'appoint, sous la principale : voir qu'il y a 15 nœuds ici
    /// et 25 dix kilomètres plus loin se lit d'un coup d'œil.
    @ViewBuilder
    private var secondaires: some View {
        if let others = state.secondaries, !others.isEmpty {
            VStack(spacing: 3) {
                Divider().opacity(0.35)
                ForEach(Array(others.enumerated()), id: \.offset) { index, other in
                    ligneSecondaire(index: index + 2, other: other)
                }
            }
        }
    }

    private func ligneSecondaire(index: Int, other: WindActivityAttributes.SecondaryWind) -> some View {
        let teinte: Color = other.isOffline ? .secondary
            : context.isStale ? .gray : WindPalette.color(kmh: other.averageKmh)
        return HStack(spacing: 6) {
            Text("\(index)")
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(width: 12)
            WindArrow(degrees: other.isOffline ? nil : other.directionDegrees, color: teinte)
                .frame(width: 11, height: 11)
            Text(other.name)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 4)
            if other.isOffline {
                Text("hors ligne")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(unit.format(kmh: other.averageKmh))
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(teinte)
                    Text("/ \(unit.format(kmh: other.gustKmh))")
                        .font(.system(size: 10))
                        .foregroundStyle(context.isStale ? Color.gray : Color.orange)
                }
            }
        }
    }

    /// Pile intelligente de la montre.
    ///
    /// Pas de mini-courbe ici : la carte est trop basse, il n'en restait qu'un
    /// filet illisible. La place gagnée profite aux chiffres, qui sont ce qu'on
    /// vient lire au poignet.
    private var watch: some View {
        VStack(alignment: .leading, spacing: 5) {
            entete
            HStack(alignment: .center, spacing: 12) {
                boussole
                chiffres
                Spacer(minLength: 0)
            }
            if let others = state.secondaries, !others.isEmpty {
                // Une seule ligne, très condensée : la carte de la pile
                // intelligente est basse.
                Text(others.map { "\($0.name.prefix(9)) \($0.isOffline ? "—" : unit.format(kmh: $0.averageKmh))" }
                        .joined(separator: " · "))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }
}
