import SwiftUI

struct HomeView: View {
    @Bindable var store: AppStore
    let arrivalPhase: HomeArrivalPhase
    let onArrivalOutlineFinished: @MainActor () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var arrivalStartDate = Date()
    @State private var didCompleteArrival = false

    var body: some View {
        ZStack {
            if reduceMotion || arrivalPhase == .completed {
                heroLockup(
                    tileMotion: .resting,
                    titleMotion: .resting,
                    primaryMotion: .resting,
                    secondaryMotion: .resting
                )
            } else if arrivalPhase == .waitingForSplash {
                heroLockup(
                    tileMotion: StartupAnimationMath.homeElementMotion(element: .tile, at: 0.0),
                    titleMotion: StartupAnimationMath.homeElementMotion(element: .title, at: 0.0),
                    primaryMotion: StartupAnimationMath.homeElementMotion(element: .primaryAction, at: 0.0),
                    secondaryMotion: StartupAnimationMath.homeElementMotion(element: .secondaryAction, at: 0.0)
                )
            } else {
                TimelineView(.animation) { timeline in
                    let elapsed = max(0.0, timeline.date.timeIntervalSince(arrivalStartDate))
                    let trace = StartupAnimationMath.outlineTraceTrim(at: elapsed)

                    ZStack {
                        HomeFlameOutlineOverlay(trace: trace)

                        heroLockup(
                            tileMotion: StartupAnimationMath.homeElementMotion(element: .tile, at: elapsed),
                            titleMotion: StartupAnimationMath.homeElementMotion(element: .title, at: elapsed),
                            primaryMotion: StartupAnimationMath.homeElementMotion(element: .primaryAction, at: elapsed),
                            secondaryMotion: StartupAnimationMath.homeElementMotion(element: .secondaryAction, at: elapsed)
                        )
                    }
                    .onChange(of: timeline.date) { _, newDate in
                        let current = newDate.timeIntervalSince(arrivalStartDate)
                        if current >= StartupAnimationMath.homeRevealTotalDuration, !didCompleteArrival {
                            didCompleteArrival = true
                            onArrivalOutlineFinished()
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if arrivalPhase == .animating {
                arrivalStartDate = Date()
                didCompleteArrival = false
            }
            if reduceMotion && arrivalPhase != .completed {
                onArrivalOutlineFinished()
            }
        }
        .onChange(of: arrivalPhase) { _, newPhase in
            if newPhase == .animating {
                arrivalStartDate = Date()
                didCompleteArrival = false
            }
            if reduceMotion && newPhase != .completed {
                onArrivalOutlineFinished()
            }
        }
    }

    private func heroLockup(
        tileMotion: HomeElementMotion,
        titleMotion: HomeElementMotion,
        primaryMotion: HomeElementMotion,
        secondaryMotion: HomeElementMotion
    ) -> some View {
        let launchDisabled = store.gameInstallation == nil
        let moddedDisabled = launchDisabled || store.loaderDylibURL == nil

        return VStack(spacing: 32) {
            VStack(spacing: 16) {
                applyMotion(homeFlameTile, motion: tileMotion)

                applyMotion(
                    Text("Tartarus Manager")
                        .font(.system(size: 28, weight: .medium))
                        .tracking(-0.5)
                        .foregroundStyle(.primary),
                    motion: titleMotion
                )
            }

            if store.isGameRunning {
                applyMotion(
                    Button {
                        Task { await store.stopGame() }
                    } label: {
                        Text("Stop game")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 176, height: 44)
                            .background(
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(TartarusTheme.accent)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain),
                    motion: primaryMotion
                )
            } else {
                HStack(spacing: 12) {
                    applyMotion(
                        Button {
                            Task { await store.launchGame(modded: false) }
                        } label: {
                            Label("Launch vanilla", systemImage: "play.fill")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.primary)
                                .frame(width: 176, height: 44)
                                .background(
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(TartarusTheme.controlFill)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(TartarusTheme.hairline, lineWidth: 1)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .opacity(launchDisabled ? 0.45 : 1)
                        .disabled(launchDisabled),
                        motion: primaryMotion
                    )

                    applyMotion(
                        Button {
                            Task { await store.launchGame(modded: true) }
                        } label: {
                            Label("Launch modded", systemImage: "play.fill")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.white)
                                .frame(width: 176, height: 44)
                                .background(
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(TartarusTheme.accent)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .opacity(moddedDisabled ? 0.45 : 1)
                        .disabled(moddedDisabled),
                        motion: secondaryMotion
                    )
                }
            }
        }
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func applyMotion<V: View>(_ view: V, motion: HomeElementMotion) -> some View {
        view
            .scaleEffect(motion.scale)
            .offset(y: motion.offsetY)
            .opacity(motion.opacity)
    }

    private var homeFlameTile: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 17, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [StartupPalette.backdropTop, StartupPalette.backdropBottom],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            RoundedRectangle(cornerRadius: 17, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)

            ZStack {
                TartarusFlameShape()
                    .fill(StartupPalette.accentFill.opacity(0.28))
                TartarusFlameShape()
                    .stroke(
                        StartupPalette.flameStroke,
                        style: StrokeStyle(lineWidth: 3.4, lineCap: .round, lineJoin: .round)
                    )
            }
            .frame(width: 46, height: 46)
        }
        .frame(width: 76, height: 76)
    }
}

private struct HomeFlameOutlineOverlay: View {
    let trace: StartupAnimationMath.OutlineTraceState

    var body: some View {
        GeometryReader { geo in
            let flameSize = min(max(380, min(geo.size.height * 0.90, geo.size.width * 0.72)), 620)
            let flameRect = CGRect(
                x: (geo.size.width - flameSize) * 0.5,
                y: (geo.size.height - flameSize) * 0.5 - 12,
                width: flameSize,
                height: flameSize
            )
            let leadStart = max(trace.start, trace.end - (trace.end - trace.start) * 0.28)

            ZStack {
                TartarusFlameShape()
                    .trim(from: trace.start, to: trace.end)
                    .stroke(
                        StartupPalette.flameStroke.opacity(0.68 * trace.opacity),
                        style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round)
                    )

                if trace.end > leadStart + 0.002 {
                    TartarusFlameShape()
                        .trim(from: leadStart, to: trace.end)
                        .stroke(
                            StartupPalette.emberCore.opacity(0.85 * trace.opacity),
                            style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
                        )
                        .shadow(color: StartupPalette.flameStroke.opacity(0.45 * trace.opacity), radius: 8)
                }
            }
            .frame(width: flameRect.width, height: flameRect.height)
            .position(x: flameRect.midX, y: flameRect.midY)
            .overlay {
                Canvas { context, _ in
                    guard trace.opacity > 0.01, trace.end > 0.01, trace.end < 0.995 else { return }
                    let tipSegment = TartarusFlameShape()
                        .path(in: flameRect)
                        .trimmedPath(from: max(trace.start, trace.end - 0.008), to: trace.end)
                    if let tip = tipSegment.currentPoint {
                        let haloRect = CGRect(x: tip.x - 5, y: tip.y - 5, width: 10, height: 10)
                        context.fill(
                            Path(ellipseIn: haloRect),
                            with: .color(StartupPalette.flameStroke.opacity(0.30 * trace.opacity))
                        )
                        let coreRect = CGRect(x: tip.x - 1.75, y: tip.y - 1.75, width: 3.5, height: 3.5)
                        context.fill(
                            Path(ellipseIn: coreRect),
                            with: .color(StartupPalette.emberCore.opacity(trace.opacity))
                        )
                    }
                }
                .blendMode(.plusLighter)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
