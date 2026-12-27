import SwiftUI

// Un seul langage visuel, de la carte à la montre :
//   plein et coloré   le vent du moment
//   contour           un vrai relevé, mais pas actualisé
//   gris, sans valeur la balise ne publie plus, ou on ne sait rien
// Le chiffre n'apparaît en couleur pleine que s'il est vrai maintenant.

extension Freshness {
    var tint: Color {
        switch self {
        case .live: return .green
        case .outdated: return .orange
        case .offline, .unknown: return .gray
        }
    }

    /// Couleur d'un chiffre de vent selon ce qu'il vaut.
    func windColor(kmh: Double?) -> Color {
        switch self {
        case .live: return WindPalette.color(kmh: kmh)
        case .outdated: return WindPalette.color(kmh: kmh).opacity(0.6)
        case .offline, .unknown: return .secondary
        }
    }
}

extension WindSnapshot {
    /// « En direct · il y a 40 s », « Pas actualisé depuis 12 min », « Hors ligne depuis 3 h ».
    func statusText(at now: Date) -> String {
        let age = Age.since(current.date, now: now)
        switch freshness(at: now) {
        case .live: return "En direct · il y a \(age)"
        case .outdated: return "Pas actualisé depuis \(age)"
        case .offline: return "Hors ligne depuis \(age)"
        case .unknown: return "Aucun relevé"
        }
    }
}

/// Étiquette d'état, avec un rond d'activité pendant la relecture.
struct FreshnessBadge: View {
    var freshness: Freshness
    var text: String
    var isRefreshing = false

    var body: some View {
        HStack(spacing: 6) {
            if isRefreshing {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: freshness.symbol)
            }
            Text(text).lineLimit(1).minimumScaleFactor(0.8)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(freshness == .live ? Color.primary : freshness.tint)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(freshness.tint.opacity(0.18), in: Capsule())
    }
}

/// Le vent d'un spot dans un carreau : son aspect dit s'il est vrai maintenant
/// avant même qu'on lise le chiffre.
struct WindTile: View {
    var reading: WindReading?
    var unit: WindUnit
    var freshness: Freshness

    private let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

    var body: some View {
        VStack(spacing: 1) {
            switch freshness {
            case .live, .outdated:
                HStack(spacing: 4) {
                    WindArrow(degrees: reading?.directionDegrees, color: ink)
                        .frame(width: 13, height: 13)
                    Text(unit.format(kmh: reading?.averageKmh))
                        .font(.system(size: 27, weight: .heavy, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
                Text("raf. \(unit.format(kmh: reading?.gustKmh))")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .opacity(0.9)
            case .offline, .unknown:
                Image(systemName: freshness.symbol)
                    .font(.system(size: 20, weight: .semibold))
            }
        }
        .foregroundStyle(ink)
        .frame(width: 80, height: 60)
        .background { background }
    }

    private var ink: Color {
        switch freshness {
        case .live: return .white
        case .outdated: return WindPalette.color(kmh: reading?.averageKmh)
        case .offline, .unknown: return .secondary
        }
    }

    @ViewBuilder
    private var background: some View {
        switch freshness {
        case .live:
            shape.fill(WindPalette.fill(kmh: reading?.averageKmh))
        case .outdated:
            shape.strokeBorder(WindPalette.color(kmh: reading?.averageKmh).opacity(0.7),
                               style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
        case .offline, .unknown:
            shape.fill(Color.gray.opacity(0.16))
        }
    }
}
