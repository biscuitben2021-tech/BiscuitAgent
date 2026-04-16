import SwiftUI

// NOTE: `@main` is intentionally NOT here. The process entry point lives in
// `Sources/Biscuits/Evals/main.swift` so the same binary can also serve as
// the `biscuits-eval` CLI when launched with `--eval`. That file calls
// `BiscuitsApp.main()` (the App protocol default) for the normal app path.
struct BiscuitsApp: App {
    @StateObject private var coordinator = AppCoordinator()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(coordinator)
                .environmentObject(coordinator.setupVM)
                .environmentObject(coordinator.settingsStore)
                .environmentObject(coordinator.vmState)
                .environmentObject(coordinator.chatVM)
                .environmentObject(coordinator.filesApp)
                .environmentObject(coordinator.browserApp)
                .environmentObject(coordinator.notesApp)
                .environmentObject(coordinator.codeApp)
                .environmentObject(coordinator.terminalApp)
                .environmentObject(coordinator.linuxApp)
                .environmentObject(coordinator.historyApp)
                .environmentObject(coordinator.databaseApp)
                .environmentObject(coordinator.emailTool)
                .environmentObject(coordinator.packageManagerApp)
                .environmentObject(coordinator.vmToolRegistry)
                .frame(minWidth: 1100, minHeight: 700)
        }
        .windowStyle(.hiddenTitleBar)
    }
}
