// Règles de fraîcheur et d'assemblage, hors de toute interface.
//
//   swiftc Shared/{Freshness,RefreshPolicy,SnapshotAssembly,WindModels,Balise}.swift \
//          tests/swift/main.swift -o /tmp/regles && /tmp/regles

import Foundation

var failures = 0

func check(_ name: String, _ condition: Bool, line: Int = #line) {
    print(condition ? "ok    \(name)" : "ÉCHEC \(name) (ligne \(line))")
    if !condition { failures += 1 }
}

let now = Date(timeIntervalSince1970: 1_800_000_000)
func ago(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(-seconds) }
let hour: TimeInterval = 3600

func reading(_ secondsAgo: TimeInterval, _ kmh: Double = 20) -> WindReading {
    WindReading(date: ago(secondsAgo), averageKmh: kmh, gustKmh: kmh + 8)
}

let spot = Balise(id: 2667, name: "Campo", provider: .windguru)

func snapshot(reading r: WindReading, seen: TimeInterval, history: [WindReading] = [],
              period: Double = 60, silence: Double? = 240) -> WindSnapshot {
    WindSnapshot(baliseID: spot.id, baliseKey: spot.key, baliseName: spot.name,
                 current: r, history: history, fetchedAt: ago(seen),
                 periodSeconds: period, silenceSeconds: silence)
}

// MARK: Fraîcheur

check("relevé du moment", snapshot(reading: reading(60), seen: 5).freshness(at: now) == .live)
check("app rouverte après deux heures : pas actualisé, surtout pas hors ligne",
      snapshot(reading: reading(2 * hour), seen: 2 * hour - 30).freshness(at: now) == .outdated)
check("relue à l'instant, toujours rien : hors ligne",
      snapshot(reading: reading(2 * hour), seen: 5).freshness(at: now) == .offline)
check("un verdict de la veille ne tient plus",
      snapshot(reading: reading(14 * hour), seen: 10 * hour).freshness(at: now) == .outdated)
check("un chiffre inventé n'est jamais un relevé",
      WindSnapshot.placeholder(balise: spot).freshness() == .unknown)

// MARK: Assemblage des sources

do {
    var a = SnapshotAssembly(balise: spot, cached: snapshot(reading: reading(3 * hour, 10), seen: 3 * hour))
    check("la copie seule reste « pas actualisé »", a.snapshot(now: now)?.freshness(at: now) == .outdated)
    check("le miroir apporte du neuf", a.absorb(feed: snapshot(reading: reading(90, 15), seen: 80)))
    check("dès le miroir, l'écran est en direct", a.snapshot(now: now)?.freshness(at: now) == .live)
    check("la lecture directe l'emporte", a.absorb(live: reading(10, 18), at: now)
          && a.snapshot(now: now)?.current.averageKmh == 18)
    a.absorb(feed: snapshot(reading: reading(400, 12), seen: 300))
    check("un flux en retard ne fait pas reculer le relevé", a.snapshot(now: now)?.current.averageKmh == 18)
    check("ni l'heure de lecture", a.snapshot(now: now)?.fetchedAt == now)
}
do {
    let old = (1...30).map { reading(Double($0) * 600) }
    var a = SnapshotAssembly(balise: spot, cached: snapshot(reading: reading(600), seen: 600, history: old))
    a.absorb(feed: snapshot(reading: reading(60), seen: 50, history: [reading(60), reading(600)]))
    let result = a.snapshot(now: now)
    check("les historiques se complètent sans doublon", result?.history.count == 31)
    check("et restent dans l'ordre", result?.history.map(\.date) == result?.history.map(\.date).sorted())
    a.absorb(live: WindReading(date: ago(30), averageKmh: 21), at: now)
    check("un même relevé daté à la seconde près ne compte pas deux fois",
          a.snapshot(now: now)?.history.count == 31)
}
do {
    var a = SnapshotAssembly(balise: spot, cached: nil)
    check("sans rien, pas d'instantané", a.snapshot(now: now) == nil)
    check("une maquette n'apprend rien", !a.absorb(feed: .placeholder(balise: spot)))
    // Une station muette depuis la veille, que le serveur vient de relire.
    a.absorb(feed: snapshot(reading: reading(20 * hour), seen: 60))
    check("muette, vue par le serveur : hors ligne", a.snapshot(now: now)?.freshness(at: now) == .offline)
}

// MARK: Quand relire

func next(_ r: TimeInterval?, period: TimeInterval = 60, _ f: Freshness, look: TimeInterval?) -> TimeInterval {
    RefreshPolicy.nextLook(readingAt: r.map(ago), period: period, freshness: f,
                           lastLook: look.map(ago), now: now).timeIntervalSince(now)
}
check("jamais lue : tout de suite", next(nil, .unknown, look: nil) == 0)
check("relevé attendu : à son heure", next(20, .live, look: 15) == 48)
check("app rouverte : tout de suite", next(2 * hour, .outdated, look: 2 * hour - 30) <= 0)
check("en retard : on repasse vite", next(300, .outdated, look: 0) == RefreshPolicy.lateRetry)
check("muette : on n'insiste pas", next(99 * 24 * hour, .offline, look: 0) == RefreshPolicy.offlineRetry)
check("FFVL aux dix minutes : une seule lecture par relevé", next(100, period: 600, .live, look: 90) == 508)

check("âges", Age.text(42) == "42 s" && Age.text(600) == "10 min"
      && Age.text(3 * hour) == "3 h" && Age.text(99 * 24 * hour) == "99 j")

print(failures == 0 ? "\nTout est vert." : "\n\(failures) échec(s).")
exit(failures == 0 ? 0 : 1)
