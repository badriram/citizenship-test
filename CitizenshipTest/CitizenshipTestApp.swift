import SwiftUI
import SwiftData

@main
struct CitizenshipTestApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var legislatorStore = LegislatorStore()

    var sharedModelContainer: ModelContainer = {
        let schema = Schema([
            QuestionProgress.self,
            UserSettings.self,
        ])
        let modelConfiguration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: false,
            cloudKitDatabase: .automatic
        )

        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }
    }()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(legislatorStore)
                .task {
                    await legislatorStore.refreshIfNeeded()
                }
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active else { return }
                    Task { await legislatorStore.refreshIfNeeded() }
                }
        }
        .modelContainer(sharedModelContainer)
    }
}
