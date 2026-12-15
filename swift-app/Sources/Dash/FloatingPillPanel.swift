import AppKit
import Combine
import CoreGraphics
import SwiftUI

enum PillMode: Equatable {
    case idle
    case hover
    case pushToTalk
    case handsFree
    case error
}

private enum PillTokens {
    static let surfaceSolid = Color(red: 10 / 255, green: 10 / 255, blue: 12 / 255)
    static let surfaceGlassIdle = Color(red: 24 / 255, green: 24 / 255, blue: 28 / 255, opacity: 0.58)
    static let surfaceGlassHover = Color(red: 20 / 255, green: 20 / 255, blue: 24 / 255, opacity: 0.82)
    static let surfaceGlassHoverBright = Color(red: 38 / 255, green: 38 / 255, blue: 44 / 255, opacity: 0.92)
    static let surfaceBtnSecondary = Color(red: 50 / 255, green: 50 / 255, blue: 54 / 255)
    static let surfaceBtnCancelHover = Color(red: 255 / 255, green: 69 / 255, blue: 58 / 255, opacity: 0.24)
    static let contentCancelHover = Color(red: 255 / 255, green: 69 / 255, blue: 58 / 255)
    static let surfaceBtnPrimary = Color.white
    static let surfaceBtnPrimaryHover = Color(red: 242 / 255, green: 242 / 255, blue: 247 / 255)
    static let borderHairline = Color.white.opacity(0.16)
    static let borderHold = Color.white.opacity(0.14)
    static let borderIdle = Color.white.opacity(0.24)
    static let borderError = Color(red: 255 / 255, green: 69 / 255, blue: 58 / 255, opacity: 0.5)
    static let contentPrimary = Color.white
    static let contentSecondary = Color(red: 158 / 255, green: 158 / 255, blue: 166 / 255)
    static let contentInverse = Color(red: 10 / 255, green: 10 / 255, blue: 12 / 255)
    static let badgeDot = Color(red: 212 / 255, green: 212 / 255, blue: 216 / 255)
    static let badgeDotMuted = Color(red: 113 / 255, green: 113 / 255, blue: 122 / 255)
}

@MainActor
final class PillViewModel: ObservableObject {
    @Published var mode: PillMode = .idle
    @Published var audioLevel: Float = 0.0
    @Published var animateRightOptionDictation: Bool = false
    @Published var alwaysAliveActive: Bool = true
    @Published var shakePhase: CGFloat = 0.0
    @Published var proactiveNudge: ProactiveDecision?

    var onStartHandsFreeDictation: (() -> Void)?
    var onCancelHandsFreeDictation: (() -> Void)?
    var onConfirmHandsFreeDictation: (() -> Void)?
    var onToggleAlwaysAlive: (() -> Void)?

    private var hoverLeaveWork: DispatchWorkItem?
    private var errorResetWork: DispatchWorkItem?
    private var nudgeDismissWork: DispatchWorkItem?

    func showProactiveNudge(_ decision: ProactiveDecision, duration: TimeInterval = 8.0) {
        nudgeDismissWork?.cancel()
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            proactiveNudge = decision
        }
        let work = DispatchWorkItem { [weak self] in
            self?.dismissProactiveNudge()
        }
        nudgeDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func dismissProactiveNudge() {
        nudgeDismissWork?.cancel()
        nudgeDismissWork = nil
        if proactiveNudge != nil {
            withAnimation(.easeOut(duration: 0.18)) {
                proactiveNudge = nil
            }
        }
    }

    func setHovering(_ hovering: Bool) {
        hoverLeaveWork?.cancel()
        hoverLeaveWork = nil
        if hovering {
            if mode == .idle {
                withAnimation(.spring(response: 0.22, dampingFraction: 0.84)) {
                    mode = .hover
                }
            }
        } else if mode == .hover {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.mode == .hover else { return }
                withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
                    self.mode = .idle
                }
            }
            hoverLeaveWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.11, execute: work)
        }
    }

    func triggerErrorFlash(duration: TimeInterval = 1.25) {
        errorResetWork?.cancel()
        mode = .error
        shakePhase = 0
        withAnimation(.linear(duration: 0.36)) {
            shakePhase = 1.0
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.mode == .error else { return }
            withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                self.mode = .idle
                self.shakePhase = 0
            }
        }
        errorResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func setIdleUnlessActive() {
        switch mode {
        case .pushToTalk, .handsFree, .error:
            return
        case .idle, .hover:
            animateRightOptionDictation = false
            audioLevel = 0.0
            if mode != .idle {
                withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                    mode = .idle
                }
            }
        }
    }

    func finishDictationToIdle() {
        animateRightOptionDictation = false
        audioLevel = 0.0
        guard mode != .error else { return }
        withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
            mode = .idle
        }
    }
}

private struct DarkGlassBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

// MARK: - Custom Vector Icons Matching Section 5 SVG Grid

private struct MicVectorIcon: View {
    var body: some View {
        Canvas { ctx, size in
            let sx = size.width / 24.0
            let sy = size.height / 24.0
            let capsule = Path(roundedRect: CGRect(x: 9 * sx, y: 2.5 * sy, width: 6 * sx, height: 11.5 * sy), cornerRadius: 3 * sx)
            ctx.fill(capsule, with: .color(PillTokens.contentPrimary))

            var arc = Path()
            arc.addArc(
                center: CGPoint(x: 12 * sx, y: 11.5 * sy),
                radius: 6.5 * sx,
                startAngle: .degrees(0),
                endAngle: .degrees(180),
                clockwise: false
            )
            ctx.stroke(arc, with: .color(PillTokens.contentPrimary), style: StrokeStyle(lineWidth: 2.1 * sx, lineCap: .round))

            var stand = Path()
            stand.move(to: CGPoint(x: 12 * sx, y: 18 * sy))
            stand.addLine(to: CGPoint(x: 12 * sx, y: 21.5 * sy))
            stand.move(to: CGPoint(x: 8.5 * sx, y: 21.5 * sy))
            stand.addLine(to: CGPoint(x: 15.5 * sx, y: 21.5 * sy))
            ctx.stroke(stand, with: .color(PillTokens.contentPrimary), style: StrokeStyle(lineWidth: 2.1 * sx, lineCap: .round))
        }
        .frame(width: 14, height: 14)
    }
}

private struct ConcentricVectorIcon: View {
    var body: some View {
        Canvas { ctx, size in
            let sx = size.width / 24.0
            let outerRect = CGRect(x: 3.75 * sx, y: 3.75 * sx, width: 16.5 * sx, height: 16.5 * sx)
            ctx.stroke(Path(ellipseIn: outerRect), with: .color(PillTokens.contentPrimary), lineWidth: 2.2 * sx)
            let innerRect = CGRect(x: 8.5 * sx, y: 8.5 * sx, width: 7.0 * sx, height: 7.0 * sx)
            ctx.fill(Path(ellipseIn: innerRect), with: .color(PillTokens.contentPrimary))
        }
        .frame(width: 14, height: 14)
    }
}

private struct CancelXIcon: View {
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            let s = size.width / 16.0
            var path = Path()
            path.move(to: CGPoint(x: 4.25 * s, y: 4.25 * s))
            path.addLine(to: CGPoint(x: 11.75 * s, y: 11.75 * s))
            path.move(to: CGPoint(x: 11.75 * s, y: 4.25 * s))
            path.addLine(to: CGPoint(x: 4.25 * s, y: 11.75 * s))
            ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 2.0 * s, lineCap: .round))
        }
        .frame(width: 10, height: 10)
    }
}

private struct ConfirmCheckIcon: View {
    var body: some View {
        Canvas { ctx, size in
            let s = size.width / 16.0
            var path = Path()
            path.move(to: CGPoint(x: 3.25 * s, y: 8.5 * s))
            path.addLine(to: CGPoint(x: 6.5 * s, y: 11.75 * s))
            path.addLine(to: CGPoint(x: 12.75 * s, y: 4.75 * s))
            ctx.stroke(
                path,
                with: .color(PillTokens.contentInverse),
                style: StrokeStyle(lineWidth: 2.3 * s, lineCap: .round, lineJoin: .round)
            )
        }
        .frame(width: 11, height: 11)
    }
}

private struct RightArrowVectorIcon: View {
    var body: some View {
        Canvas { ctx, size in
            let s = size.width / 16.0
            var path = Path()
            path.move(to: CGPoint(x: 3.5 * s, y: 8.0 * s))
            path.addLine(to: CGPoint(x: 12.5 * s, y: 8.0 * s))
            path.move(to: CGPoint(x: 9.0 * s, y: 4.5 * s))
            path.addLine(to: CGPoint(x: 12.5 * s, y: 8.0 * s))
            path.addLine(to: CGPoint(x: 9.0 * s, y: 11.5 * s))
            ctx.stroke(
                path,
                with: .color(PillTokens.contentPrimary),
                style: StrokeStyle(lineWidth: 1.8 * s, lineCap: .round, lineJoin: .round)
            )
        }
        .frame(width: 11, height: 11)
    }
}

// MARK: - Animated 11-Bar Bell-Curve Waveform

private struct ObsidianWaveformView: View {
    let mode: PillMode
    let audioLevel: Float

    private static let bellWeights: [CGFloat] = [
        0.30, 0.45, 0.65, 0.80, 0.92, 1.0, 0.92, 0.80, 0.65, 0.45, 0.30,
    ]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2.5) {
                ForEach(0..<Self.bellWeights.count, id: \.self) { idx in
                    Capsule(style: .continuous)
                        .fill(PillTokens.contentPrimary)
                        .frame(width: 2.0, height: barHeight(for: idx, time: t))
                }
            }
            .frame(width: 47, height: 16)
        }
    }

    private func barHeight(for idx: Int, time: TimeInterval) -> CGFloat {
        let energyBase: CGFloat
        switch mode {
        case .pushToTalk, .handsFree:
            energyBase = min(1.0, max(0.14, CGFloat(audioLevel) * 1.45))
        default:
            energyBase = 0.14
        }

        let phase = sin(time * 8.2 - Double(idx) * 0.62)
        let harmonic = cos(time * 4.7 + Double(idx) * 0.41)
        let modulation = CGFloat(0.42 + 0.58 * (0.5 + 0.35 * phase + 0.15 * harmonic))
        return min(16.0, max(3.0, 3.0 + 13.0 * Self.bellWeights[idx] * energyBase * modulation))
    }
}

private struct ShakeEffect: GeometryEffect {
    var animatableData: CGFloat

    func effectValue(size: CGSize) -> ProjectionTransform {
        let translation = 4.0 * sin(animatableData * .pi * 6.0)
        return ProjectionTransform(CGAffineTransform(translationX: translation, y: 0))
    }
}

// MARK: - Root Pill Surface

private struct FloatingPillRootView: View {
    @ObservedObject var vm: PillViewModel

    @State private var micHovered = false
    @State private var circleHovered = false
    @State private var cancelHovered = false
    @State private var confirmHovered = false
    @State private var tooltipVisible = false

    private var activeTooltipPrefix: String {
        if circleHovered {
            return vm.alwaysAliveActive ? "Listening" : "Paused"
        }
        return "Dictate"
    }

    var body: some View {
        VStack(spacing: 6) {
            Spacer(minLength: 0)

            if let nudge = vm.proactiveNudge, vm.mode == .idle {
                proactiveNudgeCard(nudge)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            Group {
                switch vm.mode {
                case .idle:
                    idlePill
                case .hover:
                    hoverGroup
                        .padding(.bottom, 10)
                case .pushToTalk:
                    compactActiveCapsule(isError: false)
                        .padding(.bottom, 10)
                case .error:
                    compactActiveCapsule(isError: true)
                        .modifier(ShakeEffect(animatableData: vm.shakePhase))
                        .padding(.bottom, 10)
                case .handsFree:
                    handsFreeCapsule
                        .padding(.bottom, 10)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .onChange(of: vm.mode) { _, newMode in
            if newMode == .hover {
                tooltipVisible = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                    withAnimation(.easeOut(duration: 0.16)) {
                        tooltipVisible = true
                    }
                }
            } else {
                tooltipVisible = false
                micHovered = false
                circleHovered = false
                cancelHovered = false
                confirmHovered = false
            }
        }
    }

    private func proactiveNudgeCard(_ nudge: ProactiveDecision) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(nudge.category == "fact_check" ? Color.orange : Color.cyan)
                .frame(width: 7, height: 7)
            Text(nudge.message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(PillTokens.contentPrimary)
                .lineLimit(2)
            Button(action: { vm.dismissProactiveNudge() }) {
                CancelXIcon(color: PillTokens.contentSecondary)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: 320)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PillTokens.surfaceSolid.opacity(0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(PillTokens.borderHairline, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.32), radius: 10, y: 4)
    }

    private var idlePill: some View {
        Capsule(style: .continuous)
            .fill(PillTokens.surfaceGlassIdle)
            .background(
                DarkGlassBackground()
                    .clipShape(Capsule(style: .continuous))
            )
            .overlay(
                Capsule(style: .continuous)
                    .stroke(PillTokens.borderIdle, lineWidth: 1)
            )
            .frame(width: 44, height: 8)
            .shadow(color: Color.black.opacity(0.20), radius: 4, y: 2)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .onHover { hovering in
                vm.setHovering(hovering)
            }
    }

    private var hoverGroup: some View {
        VStack(spacing: 6) {
            // Top Row: Shortcut Tooltip Pill
            HStack(spacing: 5) {
                Text(activeTooltipPrefix)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundColor(PillTokens.contentSecondary)
                if !circleHovered {
                    Text("⌥ Opt")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(PillTokens.contentPrimary)
                    RightArrowVectorIcon()
                } else {
                    Text(vm.alwaysAliveActive ? "On" : "Off")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(PillTokens.contentPrimary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(height: 28)
            .background(
                Capsule(style: .continuous)
                    .fill(PillTokens.surfaceSolid)
            )
            .overlay(
                Capsule(style: .continuous)
                    .stroke(PillTokens.borderHairline, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.32), radius: 10, y: 6)
            .opacity(tooltipVisible ? 1 : 0)
            .offset(y: tooltipVisible ? 0 : 4)

            // Bottom Row: Dual Action Controls
            HStack(spacing: 6) {
                Button {
                    vm.onStartHandsFreeDictation?()
                } label: {
                    MicVectorIcon()
                        .scaleEffect(micHovered ? 1.06 : 1.0)
                        .frame(width: 46, height: 28)
                        .background(
                            Capsule(style: .continuous)
                                .fill(micHovered ? PillTokens.surfaceGlassHoverBright : PillTokens.surfaceGlassHover)
                                .background(
                                    DarkGlassBackground()
                                        .clipShape(Capsule(style: .continuous))
                                )
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .stroke(PillTokens.borderHairline, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .shadow(color: Color.black.opacity(0.32), radius: 10, y: 6)
                .onHover { hovering in
                    withAnimation(.easeOut(duration: 0.14)) {
                        micHovered = hovering
                    }
                }

                Button {
                    vm.onToggleAlwaysAlive?()
                } label: {
                    ZStack(alignment: .topTrailing) {
                        ConcentricVectorIcon()
                            .scaleEffect(circleHovered ? 1.06 : 1.0)
                            .frame(width: 28, height: 28)
                            .background(
                                Circle()
                                    .fill(circleHovered ? PillTokens.surfaceGlassHoverBright : PillTokens.surfaceGlassHover)
                                    .background(
                                        DarkGlassBackground()
                                            .clipShape(Circle())
                                    )
                            )
                            .overlay(
                                Circle()
                                    .stroke(PillTokens.borderHairline, lineWidth: 1)
                            )

                        Circle()
                            .fill(vm.alwaysAliveActive ? PillTokens.badgeDot : PillTokens.badgeDotMuted)
                            .frame(width: 6, height: 6)
                            .overlay(
                                Circle()
                                    .stroke(PillTokens.surfaceSolid, lineWidth: 1.5)
                            )
                            .offset(x: 1, y: -1)
                    }
                }
                .buttonStyle(.plain)
                .shadow(color: Color.black.opacity(0.32), radius: 10, y: 6)
                .onHover { hovering in
                    withAnimation(.easeOut(duration: 0.14)) {
                        circleHovered = hovering
                    }
                }
            }
            .frame(height: 28)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .contentShape(Rectangle())
        .onHover { hovering in
            vm.setHovering(hovering)
        }
    }

    private func compactActiveCapsule(isError: Bool) -> some View {
        ZStack {
            if isError {
                CancelXIcon(color: PillTokens.contentCancelHover)
                    .frame(width: 47, height: 16)
            } else {
                ObsidianWaveformView(mode: vm.mode, audioLevel: vm.audioLevel)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(width: 84, height: 32)
        .background(
            Capsule(style: .continuous)
                .fill(PillTokens.surfaceSolid)
        )
        .overlay(
            Capsule(style: .continuous)
                .stroke(isError ? PillTokens.borderError : PillTokens.borderHold, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.32), radius: 10, y: 6)
    }

    private var handsFreeCapsule: some View {
        HStack(spacing: 8) {
            Button {
                vm.onCancelHandsFreeDictation?()
            } label: {
                CancelXIcon(color: cancelHovered ? PillTokens.contentCancelHover : PillTokens.contentPrimary)
                    .frame(width: 22, height: 22)
                    .background(
                        Circle()
                            .fill(cancelHovered ? PillTokens.surfaceBtnCancelHover : PillTokens.surfaceBtnSecondary)
                    )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) {
                    cancelHovered = hovering
                }
            }

            if vm.animateRightOptionDictation {
                ObsidianWaveformView(mode: .handsFree, audioLevel: vm.audioLevel)
            } else {
                MicVectorIcon()
                    .frame(width: 47, height: 16)
            }

            Button {
                vm.onConfirmHandsFreeDictation?()
            } label: {
                ConfirmCheckIcon()
                    .frame(width: 22, height: 22)
                    .background(
                        Circle()
                            .fill(confirmHovered ? PillTokens.surfaceBtnPrimaryHover : PillTokens.surfaceBtnPrimary)
                    )
                    .scaleEffect(confirmHovered ? 1.06 : 1.0)
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) {
                    confirmHovered = hovering
                }
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 4)
        .frame(width: 118, height: 32)
        .background(
            Capsule(style: .continuous)
                .fill(PillTokens.surfaceSolid)
        )
        .overlay(
            Capsule(style: .continuous)
                .stroke(PillTokens.borderHairline, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.32), radius: 10, y: 6)
    }
}

// MARK: - Bottom-Center Anchored Floating NSPanel

@MainActor
final class FloatingPillPanel: NSPanel {
    let viewModel = PillViewModel()
    private var cancellables = Set<AnyCancellable>()

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 72, height: 28),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false

        contentView = NSHostingView(rootView: FloatingPillRootView(vm: viewModel))

        viewModel.$mode
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mode in
                self?.reposition(for: mode)
            }
            .store(in: &cancellables)

        viewModel.$proactiveNudge
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.reposition(for: self.viewModel.mode)
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.scheduleSettledReposition()
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.scheduleSettledReposition()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.scheduleSettledReposition()
            }
            .store(in: &cancellables)

        DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.dock.prefchanged"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.scheduleSettledReposition()
            }
            .store(in: &cancellables)
    }

    override var canBecomeKey: Bool {
        false
    }

    func showAboveDock() {
        reposition(for: viewModel.mode)
    }

    private func scheduleSettledReposition() {
        reposition(for: viewModel.mode)
        for delay in [0.15, 0.45, 0.85] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.reposition(for: self.viewModel.mode)
            }
        }
    }

    private func activeScreen() -> NSScreen? {
        let mouseLoc = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    static func computeOrigin(
        screenFrame: NSRect,
        visibleFrame: NSRect,
        targetSize: NSSize,
        dockVisibleAtBottom: Bool
    ) -> NSPoint {
        let x = round(visibleFrame.midX - (targetSize.width / 2))
        // Visual capsule sits 10pt above panel.minY; place at vf.minY when Dock is in sight, or full.minY when Dock is hidden.
        let y = dockVisibleAtBottom ? round(visibleFrame.minY) : round(screenFrame.minY)
        return NSPoint(x: x, y: y)
    }

    private func reposition(for mode: PillMode) {
        let baseSize: NSSize
        switch mode {
        case .idle:
            baseSize = NSSize(width: 72, height: 28)
        case .hover:
            baseSize = NSSize(width: 192, height: 92)
        case .pushToTalk, .error:
            baseSize = NSSize(width: 116, height: 56)
        case .handsFree:
            baseSize = NSSize(width: 150, height: 56)
        }

        let targetSize: NSSize
        if viewModel.proactiveNudge != nil && mode == .idle {
            targetSize = NSSize(width: max(baseSize.width, 336), height: baseSize.height + 54)
        } else {
            targetSize = baseSize
        }

        if let screen = activeScreen() {
            let origin = Self.computeOrigin(
                screenFrame: screen.frame,
                visibleFrame: screen.visibleFrame,
                targetSize: targetSize,
                dockVisibleAtBottom: isBottomDockVisible(on: screen)
            )
            let nextRect = NSRect(origin: origin, size: targetSize)
            if abs(frame.origin.x - nextRect.origin.x) > 0.5
                || abs(frame.origin.y - nextRect.origin.y) > 0.5
                || abs(frame.size.width - nextRect.size.width) > 0.5
                || abs(frame.size.height - nextRect.size.height) > 0.5 {
                setFrame(nextRect, display: true)
            }
        }
        orderFrontRegardless()
    }

    private func isBottomDockVisible(on screen: NSScreen) -> Bool {
        let bottomInset = screen.visibleFrame.minY - screen.frame.minY
        guard bottomInset > 20 else { return false }
        if UserDefaults(suiteName: "com.apple.dock")?.bool(forKey: "autohide") == true {
            return false
        }
        return !isFrontmostFullScreen(on: screen)
    }

    static func isFullScreenWindowRect(
        _ cocoaRect: NSRect,
        screenFrame full: NSRect,
        visibleFrame vf: NSRect
    ) -> Bool {
        cocoaRect.width >= full.width * 0.4
            && cocoaRect.minY <= full.minY + 2
            && cocoaRect.maxY >= vf.maxY - 2
    }

    private func isFrontmostFullScreen(on screen: NSScreen) -> Bool {
        guard let primaryHeight = NSScreen.screens.first?.frame.maxY,
              let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let full = screen.frame
        let vf = screen.visibleFrame
        for win in windowList {
            guard let pid = win[kCGWindowOwnerPID as String] as? pid_t,
                  pid == frontPID,
                  let owner = win[kCGWindowOwnerName as String] as? String,
                  owner != "Dock",
                  (win[kCGWindowLayer as String] as? Int ?? 0) == 0,
                  let boundsDict = win[kCGWindowBounds as String] as? NSDictionary,
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            let cocoaY = primaryHeight - (cgRect.origin.y + cgRect.size.height)
            let cocoaRect = NSRect(x: cgRect.origin.x, y: cocoaY, width: cgRect.size.width, height: cgRect.size.height)
            if Self.isFullScreenWindowRect(cocoaRect, screenFrame: full, visibleFrame: vf) {
                return true
            }
        }
        return false
    }
}
