import SwiftUI

@main
struct TartarusManagerApp: App {
    @State private var store = AppStore()

    var body: some Scene {
        WindowGroup {
            MainSplitView(store: store)
                .task {
                    await store.bootstrap()
                }
        }
        .windowStyle(.automatic)
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1120, height: 720)
    }
}
