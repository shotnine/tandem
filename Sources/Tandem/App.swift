import SwiftUI
import TandemCore
import os

@main struct TandemApp: App {
    init() { SevenZip.memoryLimit = { UInt64(os_proc_available_memory()) / 10 * 7 } }
    @StateObject private var ws = Workspace.shared
    @AppStorage("theme") private var theme = 0
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            MainView().environmentObject(ws).environmentObject(ws.jobs).environmentObject(Places.shared)
                .preferredColorScheme(theme == 1 ? .light : theme == 2 ? .dark : nil)
                .onOpenURL { ws.arrive($0) }
                .task(id: phase) { if phase == .active { await ws.keepCurrent() } }
        }
    }
}
