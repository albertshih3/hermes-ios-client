import SwiftUI

/// Original glossy dimensional organic mascot.
/// - pink/plum Hermes is the main and disconnected identity with the original
///   dewdrop silhouette and curled crest.
/// - mint/teal is a specialist leaf silhouette with a wink.
/// - citrus/burnt-orange is a specialist citrus silhouette with leaf lobes.
struct MascotView: View {
    let tone: AgentTone
    let width: CGFloat
    let height: CGFloat
    var animates: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bobbing = false

    private var theme: HermesTheme { .palette(for: colorScheme) }

    private var topColor: Color {
        theme.toneColors(for: tone).primary.color
    }

    private var bottomColor: Color {
        theme.toneColors(for: tone).secondary.color
    }

    private var glowColor: Color {
        switch tone {
        case .plum:
            return theme.plumPink.color.opacity(0.32)
        case .mintTeal:
            return theme.mint.color.opacity(0.22)
        case .citrusOrange:
            return theme.burntOrange.color.opacity(0.20)
        }
    }

    private var inkColor: Color {
        switch tone {
        case .plum:
            return Color(.sRGB, red: 0.25, green: 0.05, blue: 0.20, opacity: 0.94)
        case .mintTeal:
            return Color(.sRGB, red: 0.03, green: 0.20, blue: 0.19, opacity: 0.92)
        case .citrusOrange:
            return Color(.sRGB, red: 0.35, green: 0.13, blue: 0.04, opacity: 0.92)
        }
    }

    var body: some View {
        ZStack {
            Ellipse()
                .fill(glowColor)
                .frame(width: width * 1.25, height: height * 0.8)
                .blur(radius: width * 0.22)
                .offset(y: height * 0.16)

            MascotSilhouette(tone: tone)
                .fill(
                    LinearGradient(
                        colors: [topColor, bottomColor],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay {
                    MascotGloss(tone: tone)
                        .clipShape(MascotSilhouette(tone: tone))
                }
                .overlay {
                    MascotFace(tone: tone, ink: inkColor)
                }
                .overlay {
                    MascotSilhouette(tone: tone)
                        .stroke(
                            LinearGradient(
                                colors: [.white.opacity(0.55), .white.opacity(0.05)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: max(1.2, width * 0.02)
                        )
                }
                .shadow(color: theme.shadow.color.opacity(0.20), radius: width * 0.13, x: 0, y: width * 0.08)
        }
        .frame(width: width, height: height)
        .offset(y: bobbing ? -3 : 0)
        .accessibilityHidden(true)
        .onAppear {
            guard animates, !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 2.6).repeatForever(autoreverses: true)) {
                bobbing = true
            }
        }
        .onChange(of: reduceMotion) { _, newValue in
            if newValue {
                bobbing = false
            }
        }
    }
}

private struct MascotSilhouette: Shape {
    let tone: AgentTone

    func path(in rect: CGRect) -> Path {
        var path = Path()
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }

        switch tone {
        case .plum:
            // Original dewdrop body.
            path.move(to: pt(0.50, 0.06))
            path.addCurve(to: pt(0.86, 0.35), control1: pt(0.67, 0.05), control2: pt(0.86, 0.15))
            path.addCurve(to: pt(0.90, 0.68), control1: pt(0.86, 0.49), control2: pt(0.93, 0.57))
            path.addCurve(to: pt(0.52, 0.96), control1: pt(0.87, 0.86), control2: pt(0.74, 0.96))
            path.addCurve(to: pt(0.14, 0.68), control1: pt(0.30, 0.96), control2: pt(0.14, 0.86))
            path.addCurve(to: pt(0.26, 0.31), control1: pt(0.14, 0.52), control2: pt(0.16, 0.41))
            path.addCurve(to: pt(0.50, 0.06), control1: pt(0.34, 0.19), control2: pt(0.38, 0.08))
            path.closeSubpath()
            // Original curled crest on the top-right.
            path.move(to: pt(0.58, 0.12))
            path.addCurve(to: pt(0.94, 0.08), control1: pt(0.72, 0.00), control2: pt(0.88, 0.00))
            path.addCurve(to: pt(0.73, 0.25), control1: pt(0.96, 0.19), control2: pt(0.85, 0.25))
            path.closeSubpath()
        case .mintTeal:
            // Specialist leaf body with top-left sprout.
            path.move(to: pt(0.40, 0.06))
            path.addCurve(to: pt(0.88, 0.42), control1: pt(0.62, 0.04), control2: pt(0.88, 0.20))
            path.addCurve(to: pt(0.78, 0.90), control1: pt(0.88, 0.64), control2: pt(0.88, 0.84))
            path.addCurve(to: pt(0.24, 0.88), control1: pt(0.66, 0.98), control2: pt(0.38, 0.98))
            path.addCurve(to: pt(0.12, 0.50), control1: pt(0.10, 0.80), control2: pt(0.06, 0.66))
            path.addCurve(to: pt(0.26, 0.16), control1: pt(0.16, 0.36), control2: pt(0.18, 0.22))
            path.addCurve(to: pt(0.40, 0.06), control1: pt(0.32, 0.12), control2: pt(0.36, 0.08))
            path.closeSubpath()
            // Sprout leaf on the top-left.
            path.move(to: pt(0.30, 0.21))
            path.addCurve(to: pt(0.05, 0.03), control1: pt(0.18, 0.13), control2: pt(0.11, 0.05))
            path.addCurve(to: pt(0.25, 0.29), control1: pt(0.14, 0.13), control2: pt(0.20, 0.19))
            path.closeSubpath()
        case .citrusOrange:
            // Specialist citrus body.
            path.move(to: pt(0.50, 0.19))
            path.addCurve(to: pt(0.93, 0.56), control1: pt(0.77, 0.17), control2: pt(0.93, 0.31))
            path.addCurve(to: pt(0.52, 0.96), control1: pt(0.93, 0.79), control2: pt(0.77, 0.96))
            path.addCurve(to: pt(0.08, 0.56), control1: pt(0.25, 0.96), control2: pt(0.08, 0.80))
            path.addCurve(to: pt(0.50, 0.19), control1: pt(0.08, 0.32), control2: pt(0.24, 0.20))
            path.closeSubpath()
            // Two leaf lobes on the top-left.
            path.move(to: pt(0.21, 0.25))
            path.addCurve(to: pt(0.09, 0.03), control1: pt(0.12, 0.17), control2: pt(0.08, 0.09))
            path.addCurve(to: pt(0.35, 0.21), control1: pt(0.21, 0.07), control2: pt(0.29, 0.13))
            path.closeSubpath()
            path.move(to: pt(0.37, 0.20))
            path.addCurve(to: pt(0.43, 0.02), control1: pt(0.35, 0.13), control2: pt(0.37, 0.07))
            path.addCurve(to: pt(0.49, 0.20), control1: pt(0.49, 0.09), control2: pt(0.51, 0.15))
            path.closeSubpath()
        }
        return path
    }
}

private struct MascotGloss: View {
    let tone: AgentTone

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            ZStack {
                Ellipse()
                    .fill(.white.opacity(0.62))
                    .frame(width: width * 0.40, height: height * 0.24)
                    .rotationEffect(.degrees(-28))
                    .blur(radius: width * 0.045)
                    .position(x: width * 0.33, y: height * 0.26)
                Circle()
                    .fill(.white.opacity(0.82))
                    .frame(width: width * 0.10, height: width * 0.10)
                    .position(x: width * 0.60, y: height * 0.20)
                Ellipse()
                    .fill(.white.opacity(0.28))
                    .frame(width: width * 0.22, height: height * 0.10)
                    .rotationEffect(.degrees(22))
                    .blur(radius: width * 0.02)
                    .position(x: width * 0.70, y: height * 0.64)
                LinearGradient(
                    colors: [.clear, .black.opacity(0.16)],
                    startPoint: .center,
                    endPoint: .bottom
                )
                .blur(radius: width * 0.05)
            }
        }
    }
}

private struct MascotFace: View {
    let tone: AgentTone
    let ink: Color

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            ZStack {
                switch tone {
                case .plum:
                    glossyEye(width: width, height: height)
                        .position(x: width * 0.36, y: height * 0.48)
                    glossyEye(width: width, height: height)
                        .position(x: width * 0.64, y: height * 0.48)
                    SmileArc()
                        .stroke(ink, style: StrokeStyle(lineWidth: max(1.8, width * 0.032), lineCap: .round))
                        .frame(width: width * 0.22, height: height * 0.11)
                        .position(x: width * 0.50, y: height * 0.63)
                case .mintTeal:
                    glossyEye(width: width, height: height)
                        .position(x: width * 0.37, y: height * 0.49)
                    HappyArc()
                        .stroke(ink, style: StrokeStyle(lineWidth: max(1.8, width * 0.034), lineCap: .round))
                        .frame(width: width * 0.15, height: height * 0.07)
                        .position(x: width * 0.64, y: height * 0.49)
                    SmileArc()
                        .stroke(ink, style: StrokeStyle(lineWidth: max(1.8, width * 0.032), lineCap: .round))
                        .frame(width: width * 0.20, height: height * 0.10)
                        .position(x: width * 0.50, y: height * 0.63)
                case .citrusOrange:
                    HappyArc()
                        .stroke(ink, style: StrokeStyle(lineWidth: max(1.8, width * 0.034), lineCap: .round))
                        .frame(width: width * 0.15, height: height * 0.07)
                        .position(x: width * 0.36, y: height * 0.47)
                    HappyArc()
                        .stroke(ink, style: StrokeStyle(lineWidth: max(1.8, width * 0.034), lineCap: .round))
                        .frame(width: width * 0.15, height: height * 0.07)
                        .position(x: width * 0.64, y: height * 0.47)
                    Ellipse()
                        .fill(ink)
                        .frame(width: width * 0.11, height: height * 0.075)
                        .position(x: width * 0.50, y: height * 0.63)
                    Circle()
                        .fill(.white.opacity(0.42))
                        .frame(width: width * 0.07, height: width * 0.07)
                        .position(x: width * 0.25, y: height * 0.60)
                    Circle()
                        .fill(.white.opacity(0.42))
                        .frame(width: width * 0.07, height: width * 0.07)
                        .position(x: width * 0.75, y: height * 0.60)
                }
            }
        }
    }

    private func glossyEye(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            Ellipse()
                .fill(ink)
                .frame(width: width * 0.105, height: height * 0.14)
            Circle()
                .fill(.white.opacity(0.88))
                .frame(width: width * 0.035, height: width * 0.035)
                .offset(x: -width * 0.02, y: -height * 0.03)
        }
    }
}

private struct HappyArc: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.maxY),
            control: CGPoint(x: rect.midX, y: rect.minY - rect.height * 0.3)
        )
        return path
    }
}

private struct SmileArc: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY),
            control: CGPoint(x: rect.midX, y: rect.maxY * 1.5)
        )
        return path
    }
}
