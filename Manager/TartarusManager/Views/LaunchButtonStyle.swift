import AppKit
import SwiftUI

enum LaunchButtonRole: Sendable {
    case secondary
    case primary
}

struct LaunchButtonVisualMetrics: Equatable, Sendable {
    let scale: CGFloat
    let offsetY: CGFloat
    let shadowOpacity: Double
    let shadowRadius: CGFloat
    let shadowY: CGFloat
    let surfaceBrighten: Double
    let borderHighlight: Double

    static let neutral = LaunchButtonVisualMetrics(
        scale: 1.0,
        offsetY: 0.0,
        shadowOpacity: 0.0,
        shadowRadius: 0.0,
        shadowY: 0.0,
        surfaceBrighten: 0.0,
        borderHighlight: 0.0
    )

    static func resolve(
        role: LaunchButtonRole,
        isHovered: Bool,
        isPressed: Bool,
        isEnabled: Bool,
        reduceMotion: Bool
    ) -> LaunchButtonVisualMetrics {
        guard isEnabled else { return .neutral }

        let target: LaunchButtonVisualMetrics
        if isPressed {
            target = LaunchButtonVisualMetrics(
                scale: 0.975,
                offsetY: 0.5,
                shadowOpacity: 0.12,
                shadowRadius: 4.0,
                shadowY: 1.0,
                surfaceBrighten: -0.04,
                borderHighlight: 0.12
            )
        } else if isHovered {
            target = LaunchButtonVisualMetrics(
                scale: 1.018,
                offsetY: -1.5,
                shadowOpacity: role == .primary ? 0.28 : 0.18,
                shadowRadius: 9.0,
                shadowY: 3.0,
                surfaceBrighten: 0.05,
                borderHighlight: 0.20
            )
        } else {
            target = .neutral
        }

        if reduceMotion {
            return LaunchButtonVisualMetrics(
                scale: 1.0,
                offsetY: 0.0,
                shadowOpacity: 0.0,
                shadowRadius: 0.0,
                shadowY: 0.0,
                surfaceBrighten: target.surfaceBrighten,
                borderHighlight: target.borderHighlight
            )
        }

        return target
    }
}

struct TartarusLaunchButton: View {
    let title: String
    var systemImage: String? = "play.fill"
    let role: LaunchButtonRole
    var width: CGFloat = 176
    var height: CGFloat = 44
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            EmptyView()
        }
        .buttonStyle(
            TartarusLaunchButtonStyle(
                title: title,
                systemImage: systemImage,
                role: role,
                width: width,
                height: height
            )
        )
    }
}

private struct TartarusLaunchButtonStyle: ButtonStyle {
    let title: String
    let systemImage: String?
    let role: LaunchButtonRole
    let width: CGFloat
    let height: CGFloat

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var hasPushedCursor = false
    @State private var sheenProgress: CGFloat = -0.5

    func makeBody(configuration: Configuration) -> some View {
        let metrics = LaunchButtonVisualMetrics.resolve(
            role: role,
            isHovered: isHovered,
            isPressed: configuration.isPressed,
            isEnabled: isEnabled,
            reduceMotion: reduceMotion
        )
        let curve = configuration.isPressed ? Animation.easeOut(duration: 0.09) : Animation.easeOut(duration: 0.16)
        let shadowColor = role == .primary
            ? TartarusTheme.accent.opacity(metrics.shadowOpacity)
            : Color.black.opacity(metrics.shadowOpacity)

        HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .medium))
            }

            Text(title)
                .font(.system(size: 14, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(role == .primary ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary))
        .padding(.horizontal, 14)
        .frame(minWidth: width)
        .frame(height: height)
        .background(buttonBackground(metrics: metrics))
        .overlay(sheenOverlay)
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(borderColor(metrics: metrics), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .shadow(color: shadowColor, radius: metrics.shadowRadius, y: metrics.shadowY)
        .scaleEffect(metrics.scale)
        .offset(y: metrics.offsetY)
        .opacity(isEnabled ? 1.0 : 0.45)
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .animation(curve, value: isHovered)
        .animation(curve, value: configuration.isPressed)
        .onHover { hovering in
            isHovered = hovering
            updateCursor(hovering: hovering && isEnabled)
            if hovering && isEnabled && !reduceMotion {
                sheenProgress = -0.5
                withAnimation(.easeOut(duration: 0.36)) {
                    sheenProgress = 1.5
                }
            }
        }
        .onChange(of: isEnabled) { _, enabled in
            updateCursor(hovering: isHovered && enabled)
        }
        .onDisappear {
            updateCursor(hovering: false)
        }
    }

    @ViewBuilder
    private func buttonBackground(metrics: LaunchButtonVisualMetrics) -> some View {
        let baseFill = role == .primary ? TartarusTheme.accent : TartarusTheme.controlFill
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(baseFill)

            if metrics.surfaceBrighten > 0 {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(metrics.surfaceBrighten))
            } else if metrics.surfaceBrighten < 0 {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.black.opacity(-metrics.surfaceBrighten))
            }
        }
    }

    @ViewBuilder
    private var sheenOverlay: some View {
        if !reduceMotion && sheenProgress > -0.45 && sheenProgress < 1.45 {
            GeometryReader { geo in
                let bandWidth = max(44.0, geo.size.width * 0.42)
                LinearGradient(
                    colors: [.clear, Color.white.opacity(0.24), .clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: bandWidth, height: geo.size.height * 2.2)
                .rotationEffect(.degrees(22))
                .position(
                    x: -bandWidth * 0.5 + (geo.size.width + bandWidth) * sheenProgress,
                    y: geo.size.height * 0.5
                )
            }
            .allowsHitTesting(false)
        }
    }

    private func borderColor(metrics: LaunchButtonVisualMetrics) -> Color {
        if role == .primary {
            return Color.white.opacity(metrics.borderHighlight)
        }
        return Color.primary.opacity(0.08 + metrics.borderHighlight)
    }

    private func updateCursor(hovering: Bool) {
        if hovering && !hasPushedCursor {
            NSCursor.pointingHand.push()
            hasPushedCursor = true
        } else if !hovering && hasPushedCursor {
            NSCursor.pop()
            hasPushedCursor = false
        }
    }
}
