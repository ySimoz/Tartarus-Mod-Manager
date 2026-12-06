import SwiftUI

struct StartupAnimationStageView: View {
    let playID: UUID
    var reducedMotion: Bool = false
    var onComplete: @MainActor () -> Void

    @State private var startDate = Date()
    @State private var completedPlayID: UUID?

    private let embers = StartupAnimationMath.emberParticles(count: 30)

    private var effectiveDuration: Double {
        reducedMotion ? 0.45 : StartupAnimationMath.ignitionDuration
    }

    var body: some View {
        TimelineView(.animation) { timeline in
            let elapsed = max(0.0, timeline.date.timeIntervalSince(startDate))
            stageContent(elapsed: elapsed)
                .onChange(of: timeline.date) { _, newDate in
                    let current = newDate.timeIntervalSince(startDate)
                    if current >= effectiveDuration, completedPlayID != playID {
                        completedPlayID = playID
                        onComplete()
                    }
                }
        }
        .onAppear {
            startDate = Date()
            completedPlayID = nil
        }
        .onChange(of: playID) { _, _ in
            startDate = Date()
            completedPlayID = nil
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func stageContent(elapsed: Double) -> some View {
        if reducedMotion {
            reducedMotionStage(elapsed: elapsed)
        } else {
            emberIgnitionStage(elapsed: elapsed)
        }
    }

    private func backdropView(opacity: Double) -> some View {
        LinearGradient(
            colors: [StartupPalette.backdropTop, StartupPalette.backdropBottom],
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea()
        .opacity(opacity)
    }

    private func reducedMotionStage(elapsed: Double) -> some View {
        let fadeIn = StartupAnimationMath.easeOutCubic(StartupAnimationMath.progress(at: elapsed, start: 0.0, end: 0.14))
        let fadeOut = StartupAnimationMath.backdropOpacity(at: elapsed, duration: effectiveDuration)
        return ZStack {
            backdropView(opacity: fadeOut)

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
            .opacity(fadeIn * fadeOut)
        }
    }

    private func emberIgnitionStage(elapsed: Double) -> some View {
        let dur = StartupAnimationMath.ignitionDuration
        let drawProgress = StartupAnimationMath.easeOutQuint(
            StartupAnimationMath.progress(at: elapsed, start: 0.08, end: 0.86)
        )
        let fillReveal = StartupAnimationMath.easeOutCubic(
            StartupAnimationMath.progress(at: elapsed, start: 0.56, end: 0.98)
        )
        let ringProgress = StartupAnimationMath.easeOutCubic(
            StartupAnimationMath.progress(at: elapsed, start: 0.42, end: 1.08)
        )
        let exitProgress = StartupAnimationMath.easeInOutCubic(
            StartupAnimationMath.progress(at: elapsed, start: 1.18, end: dur)
        )
        let backdropAlpha = StartupAnimationMath.backdropOpacity(at: elapsed, duration: dur)
        let markAlpha = (1.0 - exitProgress) * StartupAnimationMath.easeOutCubic(
            StartupAnimationMath.progress(at: elapsed, start: 0.02, end: 0.14)
        )
        let markScale = 0.94 + 0.06 * fillReveal + 0.06 * exitProgress

        return ZStack {
            backdropView(opacity: backdropAlpha)

            RadialGradient(
                colors: [
                    StartupPalette.flameStroke.opacity(0.32 * fillReveal * (1.0 - exitProgress)),
                    StartupPalette.accentFill.opacity(0.14 * fillReveal * (1.0 - exitProgress)),
                    .clear,
                ],
                center: .center,
                startRadius: 4,
                endRadius: 170
            )
            .blendMode(.plusLighter)

            Canvas { context, size in
                let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
                let ringRadius = 18.0 + ringProgress * 88.0
                if ringProgress > 0.01 && ringProgress < 0.99 {
                    let ringRect = CGRect(
                        x: center.x - ringRadius,
                        y: center.y - ringRadius,
                        width: ringRadius * 2.0,
                        height: ringRadius * 2.0
                    )
                    context.stroke(
                        Path(ellipseIn: ringRect),
                        with: .color(StartupPalette.flameStroke.opacity((1.0 - ringProgress) * 0.55)),
                        lineWidth: max(0.8, 2.0 * (1.0 - ringProgress))
                    )
                }

                for ember in embers {
                    let localT = StartupAnimationMath.progress(
                        at: elapsed,
                        start: ember.delay,
                        end: ember.delay + ember.life
                    )
                    guard localT > 0.0 && localT < 1.0 else { continue }
                    let eased = StartupAnimationMath.easeOutCubic(localT)
                    let fade = sin(localT * .pi) * (1.0 - exitProgress * 0.85)
                    let swirlX = cos(ember.angle) * ember.startRadius * (1.0 - eased * 0.45)
                        + sin(localT * 6.0 + ember.wobblePhase) * 6.0
                    let baseY = sin(ember.angle) * (ember.startRadius * 0.6) + 26.0
                    let y = center.y + baseY - eased * ember.verticalDrift
                    let x = center.x + swirlX
                    let r = ember.radius * (1.0 - localT * 0.35)
                    let dotRect = CGRect(x: x - r, y: y - r, width: r * 2.0, height: r * 2.0)

                    context.fill(
                        Path(ellipseIn: dotRect),
                        with: .color(StartupPalette.emberCore.opacity(0.85 * fade))
                    )
                }

                if drawProgress > 0.02 && drawProgress < 0.99 {
                    let markRect = CGRect(x: center.x - 42, y: center.y - 42, width: 84, height: 84)
                    let subPath = TartarusFlameShape()
                        .path(in: markRect)
                        .trimmedPath(from: max(0.0, drawProgress - 0.015), to: drawProgress)
                    if let tip = subPath.currentPoint {
                        let haloRect = CGRect(x: tip.x - 9, y: tip.y - 9, width: 18, height: 18)
                        context.fill(
                            Path(ellipseIn: haloRect),
                            with: .color(StartupPalette.flameStroke.opacity(0.35))
                        )
                        let tipRect = CGRect(x: tip.x - 2.6, y: tip.y - 2.6, width: 5.2, height: 5.2)
                        context.fill(
                            Path(ellipseIn: tipRect),
                            with: .color(StartupPalette.emberCore)
                        )
                    }
                }
            }
            .blendMode(.plusLighter)

            ZStack {
                TartarusFlameShape()
                    .fill(StartupPalette.accentFill.opacity(0.28 * fillReveal))
                TartarusFlameShape()
                    .trim(from: 0, to: drawProgress)
                    .stroke(
                        StartupPalette.flameStroke,
                        style: StrokeStyle(lineWidth: 5.4, lineCap: .round, lineJoin: .round)
                    )
                    .shadow(color: StartupPalette.flameStroke.opacity(0.45 * fillReveal), radius: 14)
            }
            .frame(width: 84, height: 84)
            .scaleEffect(markScale)
            .opacity(markAlpha)
        }
    }
}
