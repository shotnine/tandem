import SwiftUI
import TandemCore

@main struct TandemApp: App {
    @StateObject private var ws = Workspace.shared
    @AppStorage("theme") private var theme = 0
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            MainView().environmentObject(ws).environmentObject(ws.jobs).environmentObject(Places.shared)
                .preferredColorScheme(theme == 1 ? .light : theme == 2 ? .dark : nil)
                .onOpenURL { ws.arrive($0) }
                .onChange(of: phase) { _, p in if p == .active { ws.refresh() } }
        }
    }
}
