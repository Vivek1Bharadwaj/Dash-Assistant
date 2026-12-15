import SwiftUI

private struct KnotPoint3D {
    var x: Double
    var y: Double
    var z: Double
    var t: Double
}

struct KnotEngineView: View {
    let state: KnotVisualState
    let audioLevel: Float
    var size: CGFloat = 156
    var islandMode: Bool = false
    var paused: Bool = false

    @State private var isHovering = false

    private let samples = 64
    private let baseInk = Color(red: 13 / 255, green: 15 / 255, blue: 25 / 255)

    private var frameInterval: TimeInterval {
        switch state {
        case .idle:
            return 1.0 / 18.0
        case .error:
            return 1.0 / 24.0
        case .listening, .thinking, .speaking, .done:
            return 1.0 / 36.0
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: frameInterval, paused: paused)) { timeline in
            let now = timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, canvasSize in
                let center = CGPoint(x: canvasSize.width * 0.5, y: canvasSize.height * 0.5)
                let minDim = min(canvasSize.width, canvasSize.height)
                let scale = islandMode ? minDim * 0.24 : minDim * 0.23

                let amp = Double(min(1.0, max(0.0, audioLevel)))
                let speed: Double = switch state {
                case .idle: 0.55
                case .listening: 0.95 + amp * 1.4
                case .thinking: 2.35
                case .speaking: 1.45 + amp * 2.1
                case .done: 1.25
                case .error: 0.4
                }

                let phase = now * speed
                let rotY = phase * 0.72 + (isHovering ? 0.35 : 0.0)
                let rotX = sin(phase * 0.52) * 0.38 + (state == .listening ? -0.18 : 0.0)
                let shakeX = state == .error ? sin(now * 38.0) * 5.0 : 0.0
                let hopY = state == .done ? -abs(sin(now * 6.0)) * 7.0 : sin(now * 2.2) * 2.2

                // Ambient glow aura behind the 3D knot
                let glowRadius = minDim * (state == .idle ? 0.34 : 0.43 + amp * 0.08)
                let glowRect = CGRect(
                    x: center.x - glowRadius + shakeX,
                    y: center.y - glowRadius + hopY,
                    width: glowRadius * 2,
                    height: glowRadius * 2
                )
                context.fill(
                    Path(ellipseIn: glowRect),
                    with: .radialGradient(
                        Gradient(colors: [
                            state.accentColor.opacity(state == .idle ? 0.22 : 0.42),
                            state.accentColor.opacity(0.0),
                        ]),
                        center: CGPoint(x: center.x + shakeX, y: center.y + hopY),
                        startRadius: 2,
                        endRadius: glowRadius
                    )
                )

                // Generate 3D parametric trefoil curve
                var points: [KnotPoint3D] = []
                points.reserveCapacity(samples + 1)
                let pulse = 1.0 + (state == .speaking ? amp * 0.14 : (state == .thinking ? sin(phase * 3.0) * 0.06 : 0.0))
                let cosY = cos(rotY)
                let sinY = sin(rotY)
                let cosX = cos(rotX)
                let sinX = sin(rotX)

                for i in 0...samples {
                    let t = (Double(i) / Double(samples)) * Double.pi * 2.0
                    let ripple = state == .speaking ? sin(t * 6.0 + now * 10.0) * (0.04 + amp * 0.14) : 0.0
                    let r = scale * pulse * (1.0 + ripple)

                    // Parametric (2,3) trefoil knot
                    let px = (sin(t) + 2.0 * sin(2.0 * t)) * r * 0.36
                    let py = (cos(t) - 2.0 * cos(2.0 * t)) * r * 0.36
                    let pz = (-sin(3.0 * t)) * r * 0.38

                    // Rotate around Y then X
                    let x1 = px * cosY + pz * sinY
                    let z1 = -px * sinY + pz * cosY
                    let y2 = py * cosX - z1 * sinX
                    let z2 = py * sinX + z1 * cosX

                    let perspective = 260.0 / (260.0 - z2)
                    points.append(
                        KnotPoint3D(
                            x: center.x + shakeX + x1 * perspective,
                            y: center.y + hopY + y2 * perspective,
                            z: z2,
                            t: Double(i) / Double(samples)
                        )
                    )
                }

                // Sort segments back-to-front by average Z for genuine 3D overlap occlusion
                struct Segment {
                    let a: KnotPoint3D
                    let b: KnotPoint3D
                    let avgZ: Double
                }
                var segments: [Segment] = []
                segments.reserveCapacity(samples)
                for i in 0..<samples {
                    let a = points[i]
                    let b = points[i + 1]
                    segments.append(Segment(a: a, b: b, avgZ: (a.z + b.z) * 0.5))
                }
                segments.sort { $0.avgZ < $1.avgZ }

                let tubeWidth = max(6.5, scale * 0.24)
                for seg in segments {
                    var segPath = Path()
                    segPath.move(to: CGPoint(x: seg.a.x, y: seg.a.y))
                    segPath.addLine(to: CGPoint(x: seg.b.x, y: seg.b.y))

                    let depthNorm = min(1.0, max(0.0, (seg.avgZ / max(scale, 1.0) + 0.5) * 0.9))
                    let w = tubeWidth * (0.86 + depthNorm * 0.28)

                    // Outer dark ink border for crisp 3D depth separation at crossings
                    context.stroke(
                        segPath,
                        with: .color(baseInk.opacity(0.92)),
                        style: StrokeStyle(lineWidth: w + 4.4, lineCap: .round, lineJoin: .round)
                    )

                    // Primary glossy tube fill shaded by Z-depth
                    let shade = 0.55 + depthNorm * 0.45
                    context.stroke(
                        segPath,
                        with: .color(state.accentColor.opacity(shade)),
                        style: StrokeStyle(lineWidth: w, lineCap: .round, lineJoin: .round)
                    )

                    // Top specular highlight filament
                    context.stroke(
                        segPath,
                        with: .color(Color.white.opacity(0.18 + depthNorm * 0.34)),
                        style: StrokeStyle(lineWidth: max(1.8, w * 0.28), lineCap: .round)
                    )
                }

                // Expressive subtle eyes inside center core
                if !islandMode {
                    let blinkCycle = now.truncatingRemainder(dividingBy: 4.6)
                    let eyeScaleY: CGFloat = blinkCycle > 4.42 ? 0.15 : 1.0
                    let eyeOffsetX: CGFloat = CGFloat(sin(phase * 0.35)) * 2.5
                    let eyeY = center.y + hopY - 1.5
                    let leftEye = CGRect(x: center.x + shakeX + eyeOffsetX - 10, y: eyeY - 4 * eyeScaleY, width: 5.5, height: 8 * eyeScaleY)
                    let rightEye = CGRect(x: center.x + shakeX + eyeOffsetX + 4.5, y: eyeY - 4 * eyeScaleY, width: 5.5, height: 8 * eyeScaleY)
                    context.fill(Path(roundedRect: leftEye, cornerRadius: 3), with: .color(baseInk))
                    context.fill(Path(roundedRect: rightEye, cornerRadius: 3), with: .color(baseInk))
                    context.fill(Path(ellipseIn: leftEye.insetBy(dx: 1.5, dy: 1.5)), with: .color(.white.opacity(0.85)))
                    context.fill(Path(ellipseIn: rightEye.insetBy(dx: 1.5, dy: 1.5)), with: .color(.white.opacity(0.85)))
                }
            }
        }
        .frame(width: size, height: size)
        .scaleEffect(isHovering ? 1.05 : 1.0)
        .animation(.spring(response: 0.3, dampingFraction: 0.65), value: isHovering)
        .onHover { isHovering = $0 }
    }
}
