import SwiftUI

struct StartupAnimationOverlayView: View {
    @Binding var isPresented: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var playID = UUID()

    var body: some View {
        if isPresented {
            StartupAnimationStageView(
                playID: playID,
                reducedMotion: reduceMotion
            ) {
                isPresented = false
            }
            .contentShape(Rectangle())
            .onTapGesture {
                dismissImmediately()
            }
            .onKeyPress(.escape) {
                dismissImmediately()
                return .handled
            }
            .allowsHitTesting(isPresented)
            .zIndex(999)
        }
    }

    private func dismissImmediately() {
        withAnimation(.easeOut(duration: 0.16)) {
            isPresented = false
        }
    }
}
