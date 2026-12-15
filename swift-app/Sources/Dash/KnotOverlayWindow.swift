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

    var onStartDrag: (() -> Void)?
    var onDragToScreenPoint: ((NSPoint) -> Void)?
    var onEndDrag: (() -> Void)?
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

    @State private var dragStartMouse: NSPoint?
    @State private var isDraggingKnot = false

    private var hasCards: Bool {
        state.showAskField || !state.bubbleText.isEmpty || state.showTour || state.pendingConfirmation != nil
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

            if state.showAskField || !state.bubbleText.isEmpty || state.pendingConfirmation != nil {
                cardsStack
                    .frame(width: 340)
            }
        }
    }

    private var floatingKnotLayout: some View {
        let align: HorizontalAlignment = placement.knotOnRight ? .trailing : .leading
        return VStack(alignment: align, spacing: 10) {
            if !placement.cardsBelow {
                floatingCardsSection
            }

            knotControlRow

            if placement.cardsBelow {
                floatingCardsSection
            }
        }
        .frame(width: hasCards ? 340 : 236, alignment: placement.knotOnRight ? .trailing : .leading)
    }

    @ViewBuilder
    private var floatingCardsSection: some View {
        if let req = state.pendingConfirmation {
            confirmationCard(req)
        }
        if state.showTour {
            tourCard
        }
        if !state.bubbleText.isEmpty {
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
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { _ in
                    let mouse = NSEvent.mouseLocation
                    if dragStartMouse == nil {
                        dragStartMouse = mouse
                        placement.onStartDrag?()
                    }
                    guard let start = dragStartMouse else { return }
                    let dist = hypot(mouse.x - start.x, mouse.y - start.y)
                    if !isDraggingKnot && dist >= 4.0 {
                        isDraggingKnot = true
                    }
                    if isDraggingKnot {
                        placement.onDragToScreenPoint?(mouse)
                    }
                }
                .onEnded { _ in
                    let wasDragging = isDraggingKnot
                    dragStartMouse = nil
                    isDraggingKnot = false
                    if wasDragging {
                        placement.onEndDrag?()
                    } else {
                        handleKnotTap()
                    }
                }
        )
        .contextMenu {
            Button("Ask Dash...") {
                state.showAskField = true
                promptFocused = true
                state.onFocusQuickAsk?()
            }
            Button("Open Dashboard") { state.onOpenSettingsWindow?() }
            Button("Interactive Tour") { state.showTour.toggle() }
            Divider()
            Button("Reset Knot Position") {
                placement.onResetPosition?()
            }
            Button(state.settings.islandMode ? "Floating Knot Mode" : "Top Island Mode") {
                var next = state.settings
                next.islandMode.toggle()
                state.onSaveSettings?(next, nil, nil)
            }
            if !state.bubbleText.isEmpty {
                Button("Clear Bubble") { state.bubbleText = "" }
            }
        }
    }

    private func handleKnotTap() {
        if state.knotState == .speaking {
            state.onInterruptSpeech?()
        } else {
            toggleAskField()
        }
    }

    private func toggleAskField() {
        withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
            state.showAskField.toggle()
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
                    withAnimation { state.bubbleText = "" }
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
            if !state.bubbleText.isEmpty { speechBubbleCard }
            if state.showAskField { quickAskBar }
        }
    }

    private func submitDraft() {
        let prompt = state.promptDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        state.promptDraft = ""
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
        reposition()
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
        placement.onStartDrag = { [weak self] in
            guard let self else { return }
            self.dragStartMouse = NSEvent.mouseLocation
            self.dragStartCenter = self.customKnotCenter ?? self.currentKnotCenterFromFrame()
        }
        placement.onDragToScreenPoint = { [weak self] mouse in
            guard let self, let startMouse = self.dragStartMouse, let startCenter = self.dragStartCenter else { return }
            let raw = NSPoint(
                x: startCenter.x + (mouse.x - startMouse.x),
                y: startCenter.y + (mouse.y - startMouse.y)
            )
            let clamped = self.clampKnotCenterToScreens(raw)
            self.customKnotCenter = clamped
            self.reposition()
        }
        placement.onEndDrag = { [weak self] in
            guard let self else { return }
            self.dragStartMouse = nil
            self.dragStartCenter = nil
            if let center = self.customKnotCenter {
                self.saveKnotCenter(center)
            }
        }
        placement.onResetPosition = { [weak self] in
            guard let self else { return }
            self.clearSavedKnotCenter()
            self.reposition()
        }
    }

    private func observeStateForReposition() {
        state.$showAskField
            .combineLatest(state.$bubbleText, state.$showTour, state.$pendingConfirmation)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _, _, _ in
                self?.reposition()
            }
            .store(in: &cancellables)
    }

    private var hasExpandedCards: Bool {
        state.showAskField || !state.bubbleText.isEmpty || state.showTour || state.pendingConfirmation != nil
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
        let margin: CGFloat = 68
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
