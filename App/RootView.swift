import SwiftUI

/// Trois onglets sur un même état : la balise affichée, la liste, la carte.
struct RootView: View {
    @StateObject private var store = WindStore()
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab = Demo.tab ?? .detail

    enum Tab { case detail, spots, map }

    var body: some View {
        TabView(selection: $tab) {
            ContentView(store: store)
                .tabItem { Label("Balise", systemImage: "wind") }
                .tag(Tab.detail)

            SpotsOverviewView(store: store) { tab = .detail }
                .tabItem { Label("Mes spots", systemImage: "list.bullet") }
                .tag(Tab.spots)

            StationsMapView(store: store, isVisible: tab == .map) { tab = .detail }
                .tabItem { Label("Carte", systemImage: "map") }
                .tag(Tab.map)
        }
        .task {
            // Le relevé d'abord : c'est ce qu'on regarde en ouvrant l'app. Le
            // reste (iCloud, poignée de main du serveur, seuils) suit.
            if scenePhase == .active { store.resume() }
            store.adoptCloudState()
            // Ensemble : aucun n'a besoin de l'autre, et un seul qui traîne
            // retardait toute la file.
            async let notifications: Void = store.refreshNotificationStatus()
            async let server: Void = store.checkServer()
            async let demo: Void = Demo.play(on: store)
            _ = await (notifications, server, demo)
        }
        .onChange(of: scenePhase) { _, phase in
            // Rien sur `.inactive` : tirer le centre de notifications ou recevoir
            // un appel n'est pas quitter l'app, et coupait les lectures en cours.
            switch phase {
            case .active: store.resume()
            case .background: store.pause()
            default: break
            }
        }
        .onChange(of: tab, initial: true) { _, tab in
            switch tab {
            case .detail: store.show(.detail)
            case .spots: store.show(.spots)
            case .map: store.show(.map)
            }
        }
        .onOpenURL { url in
            if store.open(url) { tab = .detail }
        }
    }
}
