import SwiftUI

@main
struct TartarusManagerApp: App {
    @State private var store = AppStore()
    @State private var showStartupSplash = true
    @State private var homeArrivalPhase: HomeArrivalPhase = .waitingForSplash

    var body: some Scene {
        WindowGroup {
            ZStack {
                MainSplitView(
                    store: store,
                    isStartupSplashPresented: showStartupSplash,
                    homeArrivalPhase: homeArrivalPhase,
                    onHomeOutlineFinished: {
                        homeArrivalPhase = .completed
                    }
                )
                StartupAnimationOverlayView(isPresented: $showStartupSplash)
            }
            .onChange(of: showStartupSplash) { wasPresented, isPresented in
                if wasPresented, !isPresented, homeArrivalPhase == .waitingForSplash {
                    homeArrivalPhase = store.destination == .home ? .animating : .completed
                }
            }
            .task {
                await store.bootstrap()
            }
        }
        .windowStyle(.automatic)
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1120, height: 720)
    }
}
