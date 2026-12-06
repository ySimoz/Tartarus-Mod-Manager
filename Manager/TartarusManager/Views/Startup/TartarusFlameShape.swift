import SwiftUI

/// Exact Lucide flame vector geometry from `docs/logo.svg` normalized to a 24x24 grid.
struct TartarusFlameShape: Shape, Sendable {
    func path(in rect: CGRect) -> Path {
        let size = min(rect.width, rect.height)
        guard size > 0 else { return Path() }

        let scale = size / 24.0
        let xOffset = rect.minX + (rect.width - size) * 0.5
        let yOffset = rect.minY + (rect.height - size) * 0.5

        @inline(__always)
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: xOffset + x * scale, y: yOffset + y * scale)
        }

        var path = Path()
        path.move(to: pt(12, 3))
        path.addQuadCurve(to: pt(16, 9.5), control: pt(13, 7))
        path.addQuadCurve(to: pt(19, 15), control: pt(19, 12))

        // a 1 1 0 0 1 -14 0 -> bottom semicircle descending to y=22
        path.addArc(
            center: pt(12, 15),
            radius: 7 * scale,
            startAngle: .radians(0),
            endAngle: .radians(.pi),
            clockwise: false
        )

        // a 5 5 0 0 1 1 -3 -> left outer curve around center (10, 15)
        path.addArc(
            center: pt(10, 15),
            radius: 5 * scale,
            startAngle: .radians(.pi),
            endAngle: .radians(atan2(-3.0, -4.0)),
            clockwise: false
        )

        // a 1 1 0 0 0 5 0 -> inner U-trough descending to y=14.5
        path.addArc(
            center: pt(8.5, 12),
            radius: 2.5 * scale,
            startAngle: .radians(.pi),
            endAngle: .radians(0),
            clockwise: true
        )

        // c 0 -2 -1.5 -3 -1.5 -5
        path.addCurve(to: pt(9.5, 7), control1: pt(11, 10), control2: pt(9.5, 9))
        // q 0 -2 2.5 -4
        path.addQuadCurve(to: pt(12, 3), control: pt(9.5, 5))
        path.closeSubpath()
        return path
    }
}

enum StartupPalette {
    static let backdropTop = Color(red: 0.110, green: 0.125, blue: 0.118)      // #1C201E
    static let backdropBottom = Color(red: 0.075, green: 0.086, blue: 0.082)   // #131615
    static let accentFill = Color(red: 0.090, green: 0.510, blue: 0.380)       // #178261
    static let flameStroke = Color(red: 0.141, green: 0.678, blue: 0.510)      // #24AD82
    static let emberCore = Color(red: 0.424, green: 0.898, blue: 0.722)        // #6CE5B8
}

struct StartupEmberParticle: Sendable {
    let angle: Double
    let startRadius: Double
    let verticalDrift: Double
    let radius: Double
    let delay: Double
    let life: Double
    let wobblePhase: Double
}

enum HomeArrivalPhase: Equatable, Sendable {
    case waitingForSplash
    case animating
    case completed
}

struct HomeElementMotion: Equatable, Sendable {
    let opacity: Double
    let scale: CGFloat
    let offsetY: CGFloat

    static let resting = HomeElementMotion(opacity: 1.0, scale: 1.0, offsetY: 0.0)
}

enum HomeRevealElement: Int, CaseIterable, Sendable {
    case tile = 0
    case title = 1
    case primaryAction = 2
    case secondaryAction = 3
}

enum StartupAnimationMath: Sendable {
    static let ignitionDuration: Double = 1.65
    static let homeOutlineDuration: Double = 1.38
    static let homeRevealStart: Double = 0.86
    static let homeRevealTotalDuration: Double = 1.52

    struct OutlineTraceState: Sendable {
        let start: Double
        let end: Double
        let opacity: Double
    }

    static func clamp01(_ value: Double) -> Double {
        min(max(value, 0.0), 1.0)
    }

    static func progress(at elapsed: Double, start: Double, end: Double) -> Double {
        guard end > start else { return elapsed >= end ? 1.0 : 0.0 }
        return clamp01((elapsed - start) / (end - start))
    }

    static func easeOutCubic(_ x: Double) -> Double {
        let t = clamp01(x)
        let inv = 1.0 - t
        return 1.0 - inv * inv * inv
    }

    static func easeOutQuint(_ x: Double) -> Double {
        let t = clamp01(x)
        let inv = 1.0 - t
        return 1.0 - inv * inv * inv * inv * inv
    }

    static func easeInOutCubic(_ x: Double) -> Double {
        let t = clamp01(x)
        return t < 0.5 ? 4.0 * t * t * t : 1.0 - pow(-2.0 * t + 2.0, 3.0) / 2.0
    }

    static func backdropOpacity(at elapsed: Double, duration: Double = ignitionDuration) -> Double {
        let fadeWindow = min(0.42, duration * 0.28)
        let fadeStart = max(0.0, duration - fadeWindow)
        let fadeProgress = easeInOutCubic(progress(at: elapsed, start: fadeStart, end: duration))
        return clamp01(1.0 - fadeProgress)
    }

    /// Deterministic SplitMix64 generator so 120Hz Canvas embers stay stable without mutable state.
    private static func seededUnit(_ index: Int, salt: UInt64) -> Double {
        var z = UInt64(bitPattern: Int64(index &+ 1)) &* 0x9E37_79B9_7F4A_7C15 ^ salt
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z = z ^ (z >> 31)
        return Double(z >> 11) / Double(1 << 53)
    }

    static func emberParticles(count: Int = 30) -> [StartupEmberParticle] {
        (0..<max(0, count)).map { i in
            StartupEmberParticle(
                angle: seededUnit(i, salt: 0x11) * .pi * 2.0,
                startRadius: 12.0 + seededUnit(i, salt: 0x22) * 34.0,
                verticalDrift: 54.0 + seededUnit(i, salt: 0x33) * 86.0,
                radius: 1.4 + seededUnit(i, salt: 0x44) * 2.6,
                delay: seededUnit(i, salt: 0x55) * 0.62,
                life: 0.65 + seededUnit(i, salt: 0x66) * 0.45,
                wobblePhase: seededUnit(i, salt: 0x77) * .pi * 2.0
            )
        }
    }

    /// Computes normalized chase-trim (`start` chasing `end`) for the one-shot arrival outline.
    static func outlineTraceTrim(at elapsed: Double, duration: Double = homeOutlineDuration) -> OutlineTraceState {
        let head = easeInOutCubic(progress(at: elapsed, start: 0.0, end: duration * 0.72))
        let tail = easeInOutCubic(progress(at: elapsed, start: duration * 0.24, end: duration))
        let fadeIn = easeOutCubic(progress(at: elapsed, start: 0.0, end: 0.12))
        let fadeOut = 1.0 - easeInOutCubic(progress(at: elapsed, start: duration * 0.86, end: duration))
        let start = min(tail, head)
        let end = head
        let opacity = (end - start) > 0.001 ? clamp01(fadeIn * fadeOut) : 0.0
        return OutlineTraceState(start: start, end: end, opacity: opacity)
    }

    static func homeElementMotion(element: HomeRevealElement, at elapsed: Double) -> HomeElementMotion {
        if elapsed >= homeRevealTotalDuration {
            return .resting
        }

        let startOffset = element == .tile ? 8.0 : 14.0
        if elapsed < homeRevealStart {
            return HomeElementMotion(
                opacity: 0.0,
                scale: element == .tile ? 0.94 : 1.0,
                offsetY: CGFloat(startOffset)
            )
        }

        let elemStart: Double = switch element {
        case .tile: homeRevealStart
        case .title: 0.94
        case .primaryAction: 1.01
        case .secondaryAction: 1.07
        }

        let p = progress(at: elapsed, start: elemStart, end: elemStart + 0.35)
        let e = easeOutQuint(p)
        let scale = element == .tile ? CGFloat(0.94 + 0.06 * e) : 1.0
        return HomeElementMotion(
            opacity: easeOutCubic(p),
            scale: scale,
            offsetY: CGFloat(startOffset * (1.0 - e))
        )
    }
}
