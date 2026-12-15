import AppKit
import Combine
import SwiftUI

struct KnotLayoutMetrics: Equatable {
    let frame: NSRect
    let knotOnRight: Bool
    let cardsBelow: Bool
}

@MainActor
final class KnotPlacementModel: ObservableObject {
    @Published var knotOnRight: Bool = true
    @Published var cardsBelow: Bool = false

    var onResetPosition: (() -> Void)?
}

private struct LiveKnotEngineView: View {
    let state: KnotVisualState
    @ObservedObject var meter: AudioMeterState
    var size: CGFloat = 126
    var islandMode: Bool = false

    var body: some View {
        KnotEngineView(
            state: state,
            audioLevel: meter.level,
            size: size,
            islandMode: islandMode
        )
    }
}

struct KnotOverlayView: View {
    @ObservedObject var state: DashAppState
    @ObservedObject var placement: KnotPlacementModel
    @FocusState private var promptFocused: Bool

    private var hasCards: Bool {
        state.showAskField || state.showTour || state.pendingConfirmation != nil
    }

    var body: some View {
        Group {
            if state.settings.islandMode {
                islandLayout
            } else {
                floatingKnotLayout
            }
        }
        .padding(8)
    }

    private var islandLayout: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                LiveKnotEngineView(
                    state: state.knotState,
                    meter: state.audioMeter,
                    size: 32,
                    islandMode: true
                )
                .onTapGesture {
                    toggleAskField()
                }

                Text(state.knotState == .idle ? "Dash Ready" : state.knotState.label)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)

                Spacer(minLength: 4)

                Button(action: { state.onToggleAlwaysAlive?() }) {
                    Image(systemName: state.settings.alwaysAlive ? "mic.fill" : "mic.slash.fill")
                        .font(.system(size: 11))
                        .foregroundColor(state.settings.alwaysAlive ? state.knotState.accentColor : .secondary)
                }
                .buttonStyle(.plain)
                .help("Toggle Always-Alive Mic (Double-Press Left ⌥)")

                Button(action: { toggleAskField() }) {
                    Image(systemName: "text.bubble.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.85))
                }
                .buttonStyle(.plain)

                Button(action: { state.onOpenSettingsWindow?() }) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.8))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(width: 280, height: 40)
            .background(
                Capsule()
                    .fill(Color(red: 0.08, green: 0.09, blue: 0.13).opacity(0.92))
                    .overlay(Capsule().stroke(state.knotState.accentColor.opacity(0.35), lineWidth: 1))
            )
            .shadow(color: .black.opacity(0.35), radius: 12, y: 4)

            if state.showAskField || state.pendingConfirmation != nil {
                cardsStack
                    .frame(width: 340)
            }
        }
    }

    private var floatingKnotLayout: some View {
        let hAlign: HorizontalAlignment = placement.knotOnRight ? .trailing : .leading
        let frameAlign = Alignment(
            horizontal: hAlign,
            vertical: placement.cardsBelow ? .top : .bottom
        )
        return VStack(alignment: hAlign, spacing: 10) {
            if !placement.cardsBelow {
                floatingCardsSection
            }

            knotControlRow

            if placement.cardsBelow {
                floatingCardsSection
            }
        }
        .frame(
            width: hasCards ? 340 : 236,
            height: hasCards ? 444 : 126,
            alignment: frameAlign
        )
    }

    @ViewBuilder
    private var floatingCardsSection: some View {
        if let req = state.pendingConfirmation {
            confirmationCard(req)
        }
        if state.showTour {
            tourCard
        }
        if state.showBubbleOnKnot && state.showAskField && !state.bubbleText.isEmpty {
            speechBubbleCard
        }
        if state.showAskField {
            quickAskBar
        }
    }

    private var knotControlRow: some View {
        HStack(spacing: 8) {
            if placement.knotOnRight {
                thinkingOrControlsCluster
                draggableKnotView
            } else {
                draggableKnotView
                thinkingOrControlsCluster
            }
        }
    }

    private var thinkingOrControlsCluster: some View {
        VStack(alignment: placement.knotOnRight ? .trailing : .leading, spacing: 6) {
            if state.knotState == .thinking {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(state.knotState.accentColor)
                    Text("Thinking…")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color(red: 0.08, green: 0.09, blue: 0.13).opacity(0.92), in: Capsule())
                .overlay(Capsule().stroke(state.knotState.accentColor.opacity(0.55), lineWidth: 1))
                .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
            }

            HStack(spacing: 6) {
                Button(action: { state.onToggleAlwaysAlive?() }) {
                    Image(systemName: state.settings.alwaysAlive ? "waveform.circle.fill" : "mic.slash.circle")
                        .font(.system(size: 15))
                        .foregroundColor(state.settings.alwaysAlive ? .green : .secondary)
                }
                .buttonStyle(.plain)
                .help("Always-Alive Mic (Double-Press Left ⌥)")

                Button(action: { toggleAskField() }) {
                    Image(systemName: "bubble.and.pencil")
                        .font(.system(size: 14))
                        .foregroundColor(.white.opacity(0.9))
                }
                .buttonStyle(.plain)
                .help("Ask Dash")

                Button(action: { state.onOpenSettingsWindow?() }) {
                    Image(systemName: "macwindow")
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.85))
                }
                .buttonStyle(.plain)
                .help("Open Dash Dashboard")
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.8))
        }
    }

    private var draggableKnotView: some View {
        LiveKnotEngineView(
            state: state.knotState,
            meter: state.audioMeter,
            size: 126,
            islandMode: false
        )
        .background(Circle().fill(Color.black.opacity(0.025)))
        .overlay(
            KnotDragHandle(
                state: state,
                placement: placement,
                onTap: { handleKnotTap() },
                onOpenAsk: {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
                        state.showBubbleOnKnot = false
                        state.showAskField = true
                    }
                    promptFocused = true
                    state.onFocusQuickAsk?()
                }
            )
            .clipShape(Circle())
        )
    }

    private func handleKnotTap() {
        if state.knotState == .speaking {
            state.onInterruptSpeech?()
        }
        // Only the explicit Chat button opens the Quick Ask box; tapping or dragging the Knot never auto-opens chat.
    }

    private func toggleAskField() {
        withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
            state.showAskField.toggle()
            state.showBubbleOnKnot = false
        }
        if state.showAskField {
            promptFocused = true
            state.onFocusQuickAsk?()
        }
    }

    private var quickAskBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Picker("", selection: $state.currentMode) {
                    Text("Ask").tag("ask")
                    Text("Guide").tag("guide")
                    Text("Hands").tag("hands")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 170)

                Spacer()

                Text(AIProvider(rawValue: state.settings.provider)?.shortName ?? state.settings.provider)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(state.knotState.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(state.knotState.accentColor.opacity(0.16), in: Capsule())
            }

            HStack(spacing: 6) {
                TextField("Ask Dash, search web, read a Mac file...", text: $state.promptDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundColor(.white)
                    .focused($promptFocused)
                    .onSubmit {
                        submitDraft()
                    }

                Button(action: submitDraft) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 19))
                        .foregroundColor(state.knotState.accentColor)
                }
                .buttonStyle(.plain)
                .disabled(state.promptDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(10)
        .background(Color(red: 0.08, green: 0.09, blue: 0.13).opacity(0.94), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(state.knotState.accentColor.opacity(0.35), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
    }

    private var speechBubbleCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Circle()
                    .fill(state.knotState.accentColor)
                    .frame(width: 7, height: 7)
                Text("Dash")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white.opacity(0.75))
                Spacer()
                Button(action: {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(state.bubbleText, forType: .string)
                }) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10.5))
                        .foregroundColor(.white.opacity(0.65))
                }
                .buttonStyle(.plain)

                Button(action: {
                    withAnimation {
                        state.showBubbleOnKnot = false
                        state.bubbleText = ""
                    }
                }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundColor(.white.opacity(0.65))
                }
                .buttonStyle(.plain)
            }

            ScrollView {
                Text(state.bubbleText)
                    .font(.system(size: 12.5))
                    .foregroundColor(.white)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 170)
        }
        .padding(11)
        .background(Color(red: 0.07, green: 0.08, blue: 0.12).opacity(0.95), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
    }

    private func confirmationCard(_ req: ConfirmationRequest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Confirmation Required (Tier \(req.tier))", systemImage: "shield.lefthalf.filled")
                .font(.system(size: 11.5, weight: .bold))
                .foregroundColor(.orange)

            Text(req.summary)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.white)

            if !req.reason.isEmpty {
                Text(req.reason)
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.72))
            }

            HStack {
                Button("Cancel") {
                    state.onResolveConfirmation?(req, false)
                }
                .buttonStyle(.bordered)
                Spacer()
                Button("Approve & Proceed") {
                    state.onResolveConfirmation?(req, true)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(11)
        .background(Color(red: 0.12, green: 0.09, blue: 0.08).opacity(0.96), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.orange.opacity(0.5), lineWidth: 1)
        )
    }

    private var tourCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Meet Dash")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(.white)
                Spacer()
                Button("Done") { state.showTour = false }
                    .font(.system(size: 11))
            }
            Text("• Double-Press Left ⌥ to toggle Always-Alive voice.")
                .font(.system(size: 11)).foregroundColor(.white.opacity(0.85))
            Text("• Hold or Double-Press Right ⌥ to dictate at any blinking cursor.")
                .font(.system(size: 11)).foregroundColor(.white.opacity(0.85))
            Text("• Drag the 3D Knot to move it anywhere on your screen.")
                .font(.system(size: 11)).foregroundColor(.white.opacity(0.85))
        }
        .padding(11)
        .background(Color(red: 0.08, green: 0.1, blue: 0.14).opacity(0.95), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.cyan.opacity(0.45), lineWidth: 1))
    }

    private var cardsStack: some View {
        VStack(spacing: 8) {
            if let req = state.pendingConfirmation { confirmationCard(req) }
            if state.showBubbleOnKnot && state.showAskField && !state.bubbleText.isEmpty { speechBubbleCard }
            if state.showAskField { quickAskBar }
        }
    }

    private func submitDraft() {
        let prompt = state.promptDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        state.promptDraft = ""
        state.showBubbleOnKnot = true
        state.onSubmitPrompt?(prompt, state.currentMode)
    }
}

@MainActor
final class KnotOverlayWindow: NSPanel {
    private static let savedCenterXKey = "DashKnotCustomCenterX"
    private static let savedCenterYKey = "DashKnotCustomCenterY"
    private static let hasSavedCenterKey = "DashKnotHasCustomCenter"

    private let state: DashAppState
    private let placement = KnotPlacementModel()
    private var cancellables = Set<AnyCancellable>()
    private var customKnotCenter: NSPoint?
    private var dragStartMouse: NSPoint?
    private var dragStartCenter: NSPoint?

    override var canBecomeKey: Bool { state.showAskField }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // Allow free dragging across the full screen without AppKit forcing top/side card padding inside visibleFrame.
        frameRect
    }

    init(state: DashAppState) {
        self.state = state
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 252, height: 142),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        isMovableByWindowBackground = false
        becomesKeyOnlyIfNeeded = false

        loadSavedKnotCenter()
        wirePlacementCallbacks()

        let hosting = NSHostingView(rootView: KnotOverlayView(state: state, placement: placement))
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        contentView = hosting

        observeStateForReposition()
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.reposition()
            }
            .store(in: &cancellables)
        reposition()
    }

    func beginKnotDrag(startMouse: NSPoint) {
        dragStartMouse = startMouse
        dragStartCenter = customKnotCenter ?? currentKnotCenterFromFrame()
    }

    func dragKnot(to mouse: NSPoint) {
        guard let startMouse = dragStartMouse, let startCenter = dragStartCenter else { return }
        let raw = NSPoint(
            x: startCenter.x + (mouse.x - startMouse.x),
            y: startCenter.y + (mouse.y - startMouse.y)
        )
        customKnotCenter = clampKnotCenterToScreens(raw)
        reposition()
    }

    func endKnotDrag(didDrag: Bool) {
        dragStartMouse = nil
        dragStartCenter = nil
        if didDrag, let center = customKnotCenter {
            saveKnotCenter(center)
        }
    }

    private func loadSavedKnotCenter() {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: Self.hasSavedCenterKey) {
            let x = defaults.double(forKey: Self.savedCenterXKey)
            let y = defaults.double(forKey: Self.savedCenterYKey)
            customKnotCenter = NSPoint(x: x, y: y)
        }
    }

    private func saveKnotCenter(_ point: NSPoint) {
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: Self.hasSavedCenterKey)
        defaults.set(Double(point.x), forKey: Self.savedCenterXKey)
        defaults.set(Double(point.y), forKey: Self.savedCenterYKey)
    }

    private func clearSavedKnotCenter() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.hasSavedCenterKey)
        defaults.removeObject(forKey: Self.savedCenterXKey)
        defaults.removeObject(forKey: Self.savedCenterYKey)
        customKnotCenter = nil
    }

    private func wirePlacementCallbacks() {
        placement.onResetPosition = { [weak self] in
            guard let self else { return }
            self.clearSavedKnotCenter()
            self.reposition()
        }
    }

    private func observeStateForReposition() {
        state.$showAskField
            .combineLatest(state.$showBubbleOnKnot, state.$showTour, state.$pendingConfirmation)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _, _, _ in
                self?.reposition()
            }
            .store(in: &cancellables)
    }

    private var hasExpandedCards: Bool {
        state.showAskField || state.showTour || state.pendingConfirmation != nil
    }

    private func currentKnotCenterFromFrame() -> NSPoint {
        let x = placement.knotOnRight ? (frame.maxX - 71) : (frame.minX + 71)
        let y = placement.cardsBelow ? (frame.maxY - 71) : (frame.minY + 71)
        return NSPoint(x: x, y: y)
    }

    private func screenForPoint(_ point: NSPoint) -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.contains(point) })
            ?? NSScreen.screens.min(by: {
                hypot($0.frame.midX - point.x, $0.frame.midY - point.y)
                    < hypot($1.frame.midX - point.x, $1.frame.midY - point.y)
            })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private func clampKnotCenterToScreens(_ point: NSPoint) -> NSPoint {
        guard let screen = screenForPoint(point) else { return point }
        let vf = screen.visibleFrame
        let margin: CGFloat = 48
        let minX = vf.minX + margin
        let maxX = max(minX, vf.maxX - margin)
        let minY = vf.minY + margin
        let maxY = max(minY, vf.maxY - margin)
        return NSPoint(
            x: min(maxX, max(minX, point.x)),
            y: min(maxY, max(minY, point.y))
        )
    }

    static func computeFloatingLayout(
        knotCenter: NSPoint,
        visibleFrame vf: NSRect,
        hasCards: Bool
    ) -> KnotLayoutMetrics {
        let winW: CGFloat = hasCards ? 356 : 252
        let winH: CGFloat = hasCards ? 460 : 142
        let knotOnRight = knotCenter.x >= vf.minX + 300
        let cardsBelow = (knotCenter.y + 390) > vf.maxY
        let x = knotOnRight ? (knotCenter.x + 71 - winW) : (knotCenter.x - 71)
        let y = cardsBelow ? (knotCenter.y + 71 - winH) : (knotCenter.y - 71)
        return KnotLayoutMetrics(
            frame: NSRect(x: round(x), y: round(y), width: winW, height: winH),
            knotOnRight: knotOnRight,
            cardsBelow: cardsBelow
        )
    }

    func reposition() {
        if state.settings.islandMode {
            guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
            let vf = screen.visibleFrame
            let w: CGFloat = 356
            let h: CGFloat = hasExpandedCards ? 360 : 60
            let x = vf.midX - w * 0.5
            let y = screen.frame.maxY - h - 8
            setFrame(NSRect(x: round(x), y: round(y), width: w, height: h), display: true)
            return
        }

        let targetCenter: NSPoint
        if let saved = customKnotCenter {
            let clamped = clampKnotCenterToScreens(saved)
            customKnotCenter = clamped
            targetCenter = clamped
        } else {
            guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
            let vf = screen.visibleFrame
            targetCenter = NSPoint(x: vf.maxX - 91, y: vf.minY + 95)
        }

        guard let screen = screenForPoint(targetCenter) else { return }
        let layout = Self.computeFloatingLayout(
            knotCenter: targetCenter,
            visibleFrame: screen.visibleFrame,
            hasCards: hasExpandedCards
        )
        if placement.knotOnRight != layout.knotOnRight {
            placement.knotOnRight = layout.knotOnRight
        }
        if placement.cardsBelow != layout.cardsBelow {
            placement.cardsBelow = layout.cardsBelow
        }
        if abs(frame.origin.x - layout.frame.origin.x) > 0.5
            || abs(frame.origin.y - layout.frame.origin.y) > 0.5
            || abs(frame.size.width - layout.frame.size.width) > 0.5
            || abs(frame.size.height - layout.frame.size.height) > 0.5 {
            setFrame(layout.frame, display: true)
        }
    }

    func showOverlay() {
        reposition()
        orderFrontRegardless()
    }
}

private struct KnotDragHandle: NSViewRepresentable {
    let state: DashAppState
    let placement: KnotPlacementModel
    let onTap: () -> Void
    let onOpenAsk: () -> Void

    func makeNSView(context: Context) -> KnotDragHandleNSView {
        let view = KnotDragHandleNSView()
        view.state = state
        view.placement = placement
        view.onTap = onTap
        view.onOpenAsk = onOpenAsk
        return view
    }

    func updateNSView(_ nsView: KnotDragHandleNSView, context: Context) {
        nsView.state = state
        nsView.placement = placement
        nsView.onTap = onTap
        nsView.onOpenAsk = onOpenAsk
    }
}

@MainActor
private final class KnotDragHandleNSView: NSView {
    weak var state: DashAppState?
    weak var placement: KnotPlacementModel?
    var onTap: (() -> Void)?
    var onOpenAsk: (() -> Void)?

    private var activeStartMouse: NSPoint?
    private var activeDidDrag = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // Keep >= 0.025 alpha across the knot circle so macOS WindowServer always delivers mouse clicks and drags.
        layer?.backgroundColor = NSColor(white: 0, alpha: 0.025).cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        let r = min(bounds.width, bounds.height) * 0.5
        guard r > 0 else { return nil }
        let dist = hypot(local.x - bounds.midX, local.y - bounds.midY)
        return dist <= r ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard let panel = window as? KnotOverlayWindow else {
            super.mouseDown(with: event)
            return
        }
        let startMouse = NSEvent.mouseLocation
        activeStartMouse = startMouse
        activeDidDrag = false
        panel.beginKnotDrag(startMouse: startMouse)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let panel = window as? KnotOverlayWindow, let startMouse = activeStartMouse else {
            super.mouseDragged(with: event)
            return
        }
        let current = NSEvent.mouseLocation
        if !activeDidDrag && hypot(current.x - startMouse.x, current.y - startMouse.y) >= 4.0 {
            activeDidDrag = true
        }
        if activeDidDrag {
            panel.dragKnot(to: current)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let panel = window as? KnotOverlayWindow, let startMouse = activeStartMouse else {
            super.mouseUp(with: event)
            return
        }
        let current = NSEvent.mouseLocation
        if !activeDidDrag && hypot(current.x - startMouse.x, current.y - startMouse.y) >= 4.0 {
            activeDidDrag = true
            panel.dragKnot(to: current)
        }
        let dragged = activeDidDrag
        activeStartMouse = nil
        activeDidDrag = false
        panel.endKnotDrag(didDrag: dragged)
        if !dragged {
            onTap?()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let askItem = NSMenuItem(title: "Ask Dash...", action: #selector(menuAsk), keyEquivalent: "")
        askItem.target = self
        menu.addItem(askItem)

        let dashItem = NSMenuItem(title: "Open Dashboard", action: #selector(menuDashboard), keyEquivalent: "")
        dashItem.target = self
        menu.addItem(dashItem)

        let tourItem = NSMenuItem(title: "Interactive Tour", action: #selector(menuTour), keyEquivalent: "")
        tourItem.target = self
        menu.addItem(tourItem)

        menu.addItem(.separator())

        let resetItem = NSMenuItem(title: "Reset Knot Position", action: #selector(menuResetPosition), keyEquivalent: "")
        resetItem.target = self
        menu.addItem(resetItem)

        let islandTitle = (state?.settings.islandMode == true) ? "Floating Knot Mode" : "Top Island Mode"
        let islandItem = NSMenuItem(title: islandTitle, action: #selector(menuToggleIsland), keyEquivalent: "")
        islandItem.target = self
        menu.addItem(islandItem)

        if let bubble = state?.bubbleText, !bubble.isEmpty {
            let clearItem = NSMenuItem(title: "Clear Bubble", action: #selector(menuClearBubble), keyEquivalent: "")
            clearItem.target = self
            menu.addItem(clearItem)
        }
        return menu
    }

    @objc private func menuAsk() { onOpenAsk?() }
    @objc private func menuDashboard() { state?.onOpenSettingsWindow?() }
    @objc private func menuTour() { state?.showTour.toggle() }
    @objc private func menuResetPosition() { placement?.onResetPosition?() }
    @objc private func menuToggleIsland() {
        guard var next = state?.settings else { return }
        next.islandMode.toggle()
        state?.onSaveSettings?(next, nil, nil)
    }
    @objc private func menuClearBubble() { state?.bubbleText = "" }
}
