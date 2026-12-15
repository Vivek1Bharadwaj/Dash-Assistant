import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DashboardRootView: View {
    @ObservedObject var state: DashAppState

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    if !state.logoPath.isEmpty, let logo = NSImage(contentsOfFile: state.logoPath) {
                        Image(nsImage: logo)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 28, height: 28)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Dash")
                            .font(.system(size: 13.5, weight: .bold))
                        Text("Native Engine")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 6)

                List(DashboardTab.allCases, selection: $state.selectedTab) { tab in
                    Label(tab.rawValue, systemImage: tab.symbol)
                        .tag(tab)
                }
                .listStyle(.sidebar)
            }
            .safeAreaInset(edge: .bottom) {
                sidebarFooter
            }
            .navigationSplitViewColumnWidth(min: 185, ideal: 205)
        } detail: {
            Group {
                switch state.selectedTab {
                case .dashboard:
                    HomeTabView(state: state)
                case .myDash:
                    MyDashTabView(state: state)
                case .saved:
                    SavedTabView(state: state)
                case .folders:
                    MacFilesTabView(state: state)
                case .map:
                    SystemMapTabView(state: state)
                case .settings:
                    SettingsTabView(state: state)
                case .feedback:
                    FeedbackTabView(state: state)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                statusPill
                Button(action: { state.onRefreshAll?() }) {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh Services & Status")
            }
        }
    }

    private var statusPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(state.rustReady && state.pythonReady ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            Text(AIProvider(rawValue: state.settings.provider)?.shortName ?? state.settings.provider)
                .font(.system(size: 11.5, weight: .semibold))
            Text("•")
                .foregroundColor(.secondary)
            Text("\(state.totalMemoryMb) MB")
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(state.totalMemoryMb > 4200 ? .red : .secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.quaternary.opacity(0.6), in: Capsule())
    }

    private var sidebarFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider()
            HStack(spacing: 6) {
                Circle()
                    .fill(state.settings.alwaysAlive ? Color.green : Color.gray)
                    .frame(width: 7, height: 7)
                Text(state.settings.alwaysAlive ? "Always-Alive ON (Left ⌥×2)" : "Always-Alive OFF")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            Text("Hold Right ⌥ to Dictate")
                .font(.system(size: 10.5))
                .foregroundColor(.secondary)
            Button(role: .destructive, action: { NSApp.terminate(nil) }) {
                Label("Quit All & Stop Servers", systemImage: "power")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.bordered)
            .padding(.top, 4)
        }
        .padding(12)
    }
}

private struct DashboardKnotView: View {
    let state: KnotVisualState
    @ObservedObject var meter: AudioMeterState
    var paused: Bool = false

    var body: some View {
        KnotEngineView(
            state: state,
            audioLevel: meter.level,
            size: 132,
            islandMode: false,
            paused: paused
        )
    }
}

private struct HomeTabView: View {
    @ObservedObject var state: DashAppState
    @State private var queryText = ""
    @State private var mode = "ask"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 20) {
                    DashboardKnotView(
                        state: state.knotState,
                        meter: state.audioMeter,
                        paused: !state.dashboardVisible
                    )
                    .onTapGesture {
                        if state.knotState == .speaking {
                            state.onInterruptSpeech?()
                        } else {
                            state.showTour.toggle()
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Good to see you\(activeProfileSuffix).")
                            .font(.title2.bold())
                        Text("Ask questions, search the web, inspect Mac files (read-only), read screen OCR, or run macOS actions locally or via cloud APIs.")
                            .foregroundColor(.secondary)
                            .font(.subheadline)

                        HStack(spacing: 10) {
                            Toggle(isOn: Binding(
                                get: { state.settings.alwaysAlive },
                                set: { _ in state.onToggleAlwaysAlive?() }
                            )) {
                                Label("Always-Alive Mic", systemImage: "mic.fill")
                            }
                            .toggleStyle(.button)

                            Button("Test Voice") {
                                state.onTestVoice?()
                            }
                            .buttonStyle(.bordered)

                            Button("Configure Keys") {
                                state.selectedTab = .settings
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    Spacer()
                }
                .padding(18)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 16))

                // Quick Prompt Box
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Ask Dash")
                            .font(.headline)
                        Spacer()
                        Picker("Mode", selection: $mode) {
                            Text("Ask").tag("ask")
                            Text("Guide").tag("guide")
                            Text("Hands").tag("hands")
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 210)
                    }

                    HStack(spacing: 8) {
                        TextField("Ask anything, check a file in ~/Documents, search the web...", text: $queryText)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { sendPrompt() }

                        Button("Send") { sendPrompt() }
                            .buttonStyle(.borderedProminent)
                            .disabled(queryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if !state.bubbleText.isEmpty {
                        Text(state.bubbleText)
                            .font(.body)
                            .textSelection(.enabled)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.background, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary, lineWidth: 1))
                    }
                }
                .padding(16)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 14))

                // Local Model & Memory Budget Cards
                HStack(spacing: 14) {
                    modelCard
                    hotkeysCard
                }

                // Recent Exchanges
                if !state.history.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Recent Conversations")
                            .font(.headline)
                        ForEach(state.history.prefix(4)) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(item.userText)
                                        .font(.subheadline.bold())
                                    Spacer()
                                    Text(item.provider)
                                        .font(.caption.monospaced())
                                        .foregroundColor(.secondary)
                                }
                                Text(item.assistantText)
                                    .font(.callout)
                                    .foregroundColor(.secondary)
                                    .lineLimit(3)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
            }
            .padding(22)
        }
    }

    private var activeProfileSuffix: String {
        guard let active = state.profiles.first(where: { $0.active }), !active.name.isEmpty else { return "" }
        return ", \(active.name)"
    }

    private var modelCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Engine & Memory Cap", systemImage: "cpu")
                .font(.headline)
            let st = state.modelStatus
            Text("Local 4-bit Model: Qwen 3.5 4B (Q4_K_M HTTPS)")
                .font(.subheadline)
            if let st {
                if st.downloading {
                    ProgressView(value: st.downloadProgress)
                    let doneMb = st.downloadedBytes / (1024 * 1024)
                    let totalMb = max(1, st.totalBytes / (1024 * 1024))
                    Text("Downloading Qwen 3.5 4B over HTTPS: \(Int(st.downloadProgress * 100))% (\(doneMb) / \(totalMb) MB)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Text(st.installed ? (st.running ? "Loaded via HTTPS (\(st.rssMb) MB RSS)" : "Installed locally (unloaded to save RAM)") : "Not downloaded yet (~2.7 GB GGUF)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if let err = st.lastError, !err.isEmpty {
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.red)
                }
                HStack {
                    Button(st.installed ? (st.running ? "Unload RAM" : "Warm Up Local") : (st.downloading ? "Downloading..." : "Download Model")) {
                        if st.running { state.onUnloadModel?() } else { state.onEnsureModel?() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(st.downloading)
                    if !st.installed {
                        Button("Use Cloud API") {
                            state.selectedTab = .settings
                        }
                        .buttonStyle(.bordered)
                    }
                    Text("App Total: \(state.totalMemoryMb) / 4500 MB")
                        .font(.caption.monospaced())
                        .foregroundColor(state.totalMemoryMb > 4200 ? .red : .secondary)
                }
            } else {
                Text("Waiting for rust-core HTTPS service...")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 14))
    }

    private var hotkeysCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Siya & Dash Key Commands", systemImage: "keyboard")
                .font(.headline)
            Group {
                Text("• Double-Press Left ⌥  → Toggle Always-Alive Mic")
                Text("• Hold Right ⌥         → Push-to-Talk Dictation at Cursor")
                Text("• Double-Press Right ⌥ → Hands-Free Locked Dictation")
                Text("• Spacebar             → Interrupt Speaking Immediately")
                Text("• Esc                  → Cancel Locked Dictation")
            }
            .font(.system(size: 12, design: .monospaced))
            .foregroundColor(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 14))
    }

    private func sendPrompt() {
        let q = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        queryText = ""
        state.showBubbleOnKnot = false
        state.onSubmitPrompt?(q, mode)
    }
}

private struct MyDashTabView: View {
    @ObservedObject var state: DashAppState
    @State private var newFact = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("My Dash — Memory & Preferences")
                .font(.title2.bold())
            Text("Facts stored explicitly by you (never silently harvested from background reading, and secrets/API keys are automatically blocked).")
                .font(.subheadline)
                .foregroundColor(.secondary)

            HStack {
                TextField("Teach Dash something to remember (e.g., I prefer concise Rust replies)...", text: $newFact)
                    .textFieldStyle(.roundedBorder)
                Button("Save Fact") {
                    let f = newFact.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !f.isEmpty else { return }
                    newFact = ""
                    state.onAddMemory?(f)
                }
                .buttonStyle(.borderedProminent)
            }

            List(state.memories) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.value)
                            .font(.body)
                        Text("Source: \(item.source)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive, action: { state.onDeleteMemory?(item.id) }) {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 4)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .padding(22)
    }
}

private struct SavedTabView: View {
    @ObservedObject var state: DashAppState
    @State private var section = 0
    @State private var reminderTitle = ""
    @State private var reminderDue = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Saved")
                    .font(.title2.bold())
                Spacer()
                Picker("", selection: $section) {
                    Text("History").tag(0)
                    Text("Reminders").tag(1)
                    Text("Diary").tag(2)
                    Text("Activity").tag(3)
                }
                .pickerStyle(.segmented)
                .frame(width: 360)
            }

            if section == 0 {
                List(state.history) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("[\(item.channel)] \(item.userText)").font(.headline)
                            Spacer()
                            Text(item.provider).font(.caption.monospaced()).foregroundColor(.secondary)
                        }
                        Text(item.assistantText).font(.body).foregroundColor(.secondary).textSelection(.enabled)
                    }
                    .padding(.vertical, 4)
                }
            } else if section == 1 {
                HStack {
                    TextField("Reminder title...", text: $reminderTitle).textFieldStyle(.roundedBorder)
                    TextField("Due (optional, e.g. Today 6 PM)", text: $reminderDue).textFieldStyle(.roundedBorder)
                    Button("Add") {
                        let t = reminderTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !t.isEmpty else { return }
                        let d = reminderDue.trimmingCharacters(in: .whitespacesAndNewlines)
                        reminderTitle = ""
                        reminderDue = ""
                        state.onAddReminder?(t, d)
                    }
                    .buttonStyle(.borderedProminent)
                }
                List(state.reminders) { r in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(r.title).font(.headline)
                            Text(r.createdAt).font(.caption).foregroundColor(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive, action: { state.onDeleteReminder?(r.id) }) {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else if section == 2 {
                HStack {
                    Text("Local Encrypted Diary Summaries").font(.headline)
                    Spacer()
                    Button("Clear Diary", role: .destructive) { state.onClearDiary?() }
                }
                List(state.diary) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(entry.kind) • \(entry.createdAt)").font(.caption.bold())
                        Text(entry.text).font(.body)
                    }
                }
            } else {
                List(state.activity) { act in
                    HStack {
                        Circle().fill(act.outcome == "ok" ? Color.green : Color.red).frame(width: 8, height: 8)
                        Text(act.feature).font(.headline)
                        Text(act.provider).font(.caption.monospaced()).foregroundColor(.secondary)
                        Spacer()
                        Text("\(act.latencyMs) ms").font(.caption.monospaced())
                    }
                }
            }
        }
        .padding(22)
    }
}

private struct MacFilesTabView: View {
    @ObservedObject var state: DashAppState
    @State private var currentPath: String = FileManager.default.homeDirectoryForCurrentUser.path
    @State private var searchQuery: String = ""
    @State private var entries: [FsEntry] = []
    @State private var previewPath: String = ""
    @State private var previewText: String = ""
    @State private var statusMessage: String = "Read-only access enabled across your Mac (~, Documents, Projects, Downloads). Private keys & Keychains remain blocked."

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Mac Files & Indexed Folders (Read-Only)")
                    .font(.title2.bold())
                Spacer()
                Label("Read-Only Policy Active", systemImage: "lock.shield.fill")
                    .font(.caption.bold())
                    .foregroundColor(.green)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.green.opacity(0.14), in: Capsule())
            }

            Text(statusMessage)
                .font(.caption)
                .foregroundColor(.secondary)

            // Indexed Folders bar
            HStack(spacing: 8) {
                Button("+ Add Indexed Folder") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.allowsMultipleSelection = false
                    if panel.runModal() == .OK, let url = panel.url {
                        state.onAddFolder?(url.path)
                    }
                }
                .buttonStyle(.borderedProminent)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(state.folders) { folder in
                            HStack(spacing: 4) {
                                Button(folder.label.isEmpty ? folder.path : folder.label) {
                                    currentPath = folder.path
                                    loadDir(folder.path)
                                }
                                .buttonStyle(.plain)
                                Button(action: { state.onDeleteFolder?(folder.id) }) {
                                    Image(systemName: "xmark.circle.fill").font(.caption)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.quaternary.opacity(0.5), in: Capsule())
                        }
                    }
                }
            }

            // Navigation & Search bar
            HStack(spacing: 8) {
                Button("Home") { loadDir(NSHomeDirectory()) }
                Button("Documents") { loadDir(NSHomeDirectory() + "/Documents") }
                Button("Downloads") { loadDir(NSHomeDirectory() + "/Downloads") }
                TextField("Path...", text: $currentPath)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { loadDir(currentPath) }
                TextField("Search filenames...", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 190)
                    .onSubmit { runSearch() }
                Button("Find") { runSearch() }
            }

            HSplitView {
                List(entries) { entry in
                    HStack {
                        Image(systemName: entry.isDir ? "folder.fill" : "doc.text")
                            .foregroundColor(entry.isDir ? .accentColor : .secondary)
                        Text(entry.name)
                            .lineLimit(1)
                        Spacer()
                        if !entry.isDir {
                            Text(ByteCountFormatter.string(fromByteCount: Int64(entry.sizeBytes), countStyle: .file))
                                .font(.caption2.monospaced())
                                .foregroundColor(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if entry.isDir {
                            currentPath = entry.path
                            loadDir(entry.path)
                        } else {
                            readPreview(entry.path)
                        }
                    }
                }
                .frame(minWidth: 280)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(previewPath.isEmpty ? "Select a file to read preview" : previewPath)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                        Spacer()
                        if !previewPath.isEmpty {
                            Button("Open") { state.onOpenPath?(previewPath) }
                        }
                    }
                    ScrollView {
                        Text(previewText)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(8)
                    }
                    .background(.background, in: RoundedRectangle(cornerRadius: 8))
                }
                .padding(.leading, 8)
                .frame(minWidth: 320)
            }
        }
        .padding(22)
        .onAppear {
            if entries.isEmpty {
                loadDir(currentPath)
            }
        }
    }

    private func loadDir(_ path: String) {
        currentPath = path
        state.onListFiles?(path) { items, err in
            if let err {
                statusMessage = err
            } else {
                entries = items
                statusMessage = "Loaded \(items.count) items (read-only)."
            }
        }
    }

    private func runSearch() {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            loadDir(currentPath)
            return
        }
        state.onSearchFiles?(q, currentPath) { items, err in
            if let err {
                statusMessage = err
            } else {
                entries = items
                statusMessage = "Found \(items.count) matches under \(currentPath)."
            }
        }
    }

    private func readPreview(_ path: String) {
        previewPath = path
        previewText = "Reading..."
        state.onReadFile?(path) { content, err in
            if let err {
                previewText = "Blocked / Error: \(err)"
            } else {
                previewText = content
            }
        }
    }
}

private struct SystemMapTabView: View {
    @ObservedObject var state: DashAppState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Dash Native Architecture Map")
                    .font(.title2.bold())
                Text("Zero HTML/CSS/JS, zero Ollama, zero MLX. Every local hop uses HTTPS with pinned self-signed TLS & IPC token auth.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)

                HStack(spacing: 12) {
                    nodeCard(title: "Swift App + UI", detail: "Knot 3D Canvas • Dictation Pill • WhisperKit + SileroVAD • Native TTS", ok: true)
                    Image(systemName: "arrow.right")
                    nodeCard(title: "Rust Core (HTTPS :\(state.rustPort))", detail: "llama-server Qwen 3.5 4B Q4_K_M • Gemini/OpenAI/Claude/NVIDIA • SQLite • Mac FS", ok: state.rustReady)
                    Image(systemName: "arrow.right")
                    nodeCard(title: "Python Tools (HTTPS :\(state.pythonPort))", detail: "13 Tools • SecurityGate • ONNX RAG Memory • Vision OCR", ok: state.pythonReady)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Runtime Health")
                        .font(.headline)
                    Label(state.rustReady ? "Rust Core HTTPS Gateway: Healthy" : "Rust Core: Starting", systemImage: state.rustReady ? "checkmark.circle.fill" : "clock")
                        .foregroundColor(state.rustReady ? .green : .orange)
                    Label(state.pythonReady ? "Python FastAPI Tools & RAG: Healthy" : "Python Backend: Starting", systemImage: state.pythonReady ? "checkmark.circle.fill" : "clock")
                        .foregroundColor(state.pythonReady ? .green : .orange)
                    Label(state.handsReady ? "Dash Hands Accessibility Helper: Ready" : "Dash Hands: Unavailable", systemImage: state.handsReady ? "checkmark.circle.fill" : "exclamationmark.triangle")
                        .foregroundColor(state.handsReady ? .green : .orange)
                    Label(state.whisperReady ? "WhisperKit Voice Model: Loaded" : "WhisperKit: Lazy / Standby", systemImage: "waveform")
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 14))
            }
            .padding(22)
        }
    }

    private func nodeCard(title: String, detail: String, ok: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Circle().fill(ok ? Color.green : Color.orange).frame(width: 8, height: 8)
                Text(title).font(.headline)
            }
            Text(detail).font(.caption).foregroundColor(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct SettingsTabView: View {
    @ObservedObject var state: DashAppState
    @State private var draft: AppSettings = .default
    @State private var geminiKeyInput = ""
    @State private var openaiKeyInput = ""
    @State private var anthropicKeyInput = ""
    @State private var nvidiaKeyInput = ""
    @State private var newProfileName = ""
    @State private var newProfileEmail = ""
    @State private var testStatus: [String: String] = [:]
    @State private var savedBanner = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("Settings, Providers & Profiles")
                        .font(.title2.bold())
                    Spacer()
                    if savedBanner {
                        Text("Saved")
                            .font(.caption.bold())
                            .foregroundColor(.green)
                    }
                    Button("Save Changes") {
                        commitSettings(onSaved: nil)
                    }
                    .buttonStyle(.borderedProminent)
                }

                // Profiles / Account Sign-in
                GroupBox("Profiles & Sign-In") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            ForEach(state.profiles) { p in
                                Button(action: { state.onSelectProfile?(p.id) }) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(p.name).font(.subheadline.bold())
                                        if !p.email.isEmpty {
                                            Text(p.email).font(.caption2).foregroundColor(.secondary)
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(p.active ? Color.accentColor.opacity(0.2) : Color.gray.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(p.active ? Color.accentColor : Color.clear, lineWidth: 1.5))
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        TextField("Signed-in Google / Account Email", text: $draft.googleAccountEmail)
                            .textFieldStyle(.roundedBorder)

                        HStack {
                            TextField("New profile name", text: $newProfileName).textFieldStyle(.roundedBorder)
                            TextField("Account email (optional)", text: $newProfileEmail).textFieldStyle(.roundedBorder)
                            Button("Add Profile") {
                                let name = newProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !name.isEmpty else { return }
                                let email = newProfileEmail.trimmingCharacters(in: .whitespacesAndNewlines)
                                newProfileName = ""
                                newProfileEmail = ""
                                state.onCreateProfile?(name, email)
                            }
                        }
                    }
                    .padding(8)
                }

                // Active Engine & Cloud Keys
                GroupBox("AI Engine & API Keys (Local HTTPS + Cloud)") {
                    VStack(alignment: .leading, spacing: 12) {
                        Picker("Active Engine", selection: $draft.provider) {
                            ForEach(AIProvider.allCases) { p in
                                Text(p.displayName).tag(p.rawValue)
                            }
                        }

                        Toggle("Smart / Higher-Reasoning Cloud Mode (switches automatically when cloud active)", isOn: $draft.smart)

                        if draft.provider == "local" {
                            HStack {
                                Picker("Local Context Window", selection: $draft.localContextSize) {
                                    Text("2048 tokens").tag(2048)
                                    Text("4096 tokens (Recommended <4.5 GB)").tag(4096)
                                    Text("8192 tokens").tag(8192)
                                }
                                Spacer()
                                Button("Download / Start Qwen 3.5 4B HTTPS") {
                                    state.onEnsureModel?()
                                }
                            }
                        } else {
                            Text("Local Qwen 3.5 4B is automatically unloaded from RAM whenever a cloud provider is active.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Divider()
                        apiKeyRow(label: "Gemini API Key", keyBinding: $geminiKeyInput, provider: "gemini")
                        apiKeyRow(label: "OpenAI API Key", keyBinding: $openaiKeyInput, provider: "openai")
                        apiKeyRow(label: "Claude (Anthropic) Key", keyBinding: $anthropicKeyInput, provider: "anthropic")
                        apiKeyRow(label: "NVIDIA Free API Key", keyBinding: $nvidiaKeyInput, provider: "nvidia")
                    }
                    .padding(8)
                }

                // Voice, Hotkeys & Experience
                GroupBox("Voice, Dictation Pill & Dash Experience") {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Hide Dock Icon (Menu Bar & Background Only)", isOn: $draft.hideDockIcon)
                        Toggle("Always-Alive Microphone (Double-Press Left ⌥)", isOn: $draft.alwaysAlive)
                        Toggle("Speak Replies Aloud", isOn: $draft.speakReplies)
                        Toggle("Thinking Voice Phrases (\"Wait! Lemme think\" / \"Hmm, I'm working on it\" / Silence)", isOn: $draft.sounds)
                        Toggle("Talk-First Screen Agent (Proactive Voice Commentary)", isOn: $draft.proactive)
                        if draft.proactive {
                            HStack(spacing: 12) {
                                Text("Proactive Interval: \(draft.proactiveIntervalSec)s")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .frame(width: 155, alignment: .leading)
                                Slider(
                                    value: Binding(
                                        get: { Double(draft.proactiveIntervalSec) },
                                        set: { draft.proactiveIntervalSec = Int($0.rounded()) }
                                    ),
                                    in: 20...180,
                                    step: 5
                                )
                            }
                        }
                        Toggle("Enable Dash Hands Desktop Control", isOn: $draft.handsEnabled)
                        Toggle("Island / Top-Center Compact Bar Mode", isOn: $draft.islandMode)
                    }
                    .padding(8)
                }

                // macOS Permissions
                GroupBox("macOS System Permissions") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 12) {
                            permissionBadge(name: "Microphone", granted: state.micGranted, kind: "mic", url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
                            permissionBadge(name: "Accessibility", granted: state.accessibilityGranted, kind: "accessibility", url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                            permissionBadge(name: "Screen Recording", granted: state.screenRecordingGranted, kind: "screen", url: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                        }
                        if !state.screenRecordingGranted || !state.accessibilityGranted {
                            Text("After updating Dash.app, toggle Screen Recording or Accessibility OFF and back ON in System Settings if screen reading or shortcuts stay inactive.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(8)
                }
            }
            .padding(22)
        }
        .onAppear { draft = state.settings }
        .onChange(of: state.settings) { oldVal, updated in
            if draft.profileId != updated.profileId || oldVal == draft {
                draft = updated
            } else {
                draft.keysSet = updated.keysSet
                draft.alwaysAlive = updated.alwaysAlive
                draft.islandMode = updated.islandMode
                draft.hideDockIcon = updated.hideDockIcon
                draft.sounds = updated.sounds
                draft.proactive = updated.proactive
                draft.proactiveIntervalSec = updated.proactiveIntervalSec
            }
        }
    }

    private func commitSettings(onSaved: (() -> Void)? = nil) {
        var keyPatch: [String: String] = [:]
        if !geminiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { keyPatch["gemini"] = geminiKeyInput }
        if !openaiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { keyPatch["openai"] = openaiKeyInput }
        if !anthropicKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { keyPatch["anthropic"] = anthropicKeyInput }
        if !nvidiaKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { keyPatch["nvidia"] = nvidiaKeyInput }
        state.onSaveSettings?(draft, keyPatch.isEmpty ? nil : keyPatch, {
            savedBanner = true
            onSaved?()
        })
        geminiKeyInput = ""
        openaiKeyInput = ""
        anthropicKeyInput = ""
        nvidiaKeyInput = ""
    }

    private func apiKeyRow(
        label: String,
        keyBinding: Binding<String>,
        provider: String
    ) -> some View {
        let isStored = draft.keysSet[provider] ?? false
        let modelBinding = Binding<String>(
            get: { draft.modelName(for: provider) },
            set: { draft.setModel($0, for: provider) }
        )
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(label).frame(width: 150, alignment: .leading).font(.subheadline)
                SecureField(isStored ? "•••• Key saved (paste new key to replace)" : "Paste key...", text: keyBinding)
                    .textFieldStyle(.roundedBorder)
                TextField("Model", text: modelBinding)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 185)
                Button("Save & Test") {
                    testStatus[provider] = "Saving & Testing..."
                    commitSettings {
                        state.onTestKey?(provider) { res in
                            testStatus[provider] = res.ok ? "Connected (\(res.ms) ms)" : "Error: \(res.error)"
                        }
                    }
                }
                Button("Clear") {
                    keyBinding.wrappedValue = ""
                    testStatus[provider] = nil
                    state.onClearKey?(provider)
                }
            }
            if let st = testStatus[provider] {
                Text(st)
                    .font(.caption)
                    .foregroundColor(st.hasPrefix("Connected") ? .green : (st == "Testing..." ? .secondary : .red))
                    .padding(.leading, 158)
            }
        }
    }

    private func permissionBadge(name: String, granted: Bool, kind: String, url: String) -> some View {
        HStack {
            Circle().fill(granted ? Color.green : Color.orange).frame(width: 8, height: 8)
            Text(name).font(.subheadline)
            Spacer()
            Button(granted ? "OK" : "Grant") {
                if let onReq = state.onRequestPermission {
                    onReq(kind, url)
                } else if let u = URL(string: url) {
                    NSWorkspace.shared.open(u)
                }
            }
            .buttonStyle(.bordered)
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct FeedbackTabView: View {
    @ObservedObject var state: DashAppState
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Diagnostics & Feedback")
                .font(.title2.bold())
            Text("Dash stores all chats, keys, and models locally with secret scrubbing enabled. Use this scrubbed summary if troubleshooting:")
                .font(.subheadline)
                .foregroundColor(.secondary)

            let summary = """
            App: Dash (Native Swift + Rust + Python)
            Provider: \(state.settings.provider) (Smart=\(state.settings.smart))
            Rust HTTPS Core Ready: \(state.rustReady)
            Python Tools Ready: \(state.pythonReady)
            Hands Helper Ready: \(state.handsReady)
            Local Model Installed: \(state.modelStatus?.installed ?? false)
            Local Model Running: \(state.modelStatus?.running ?? false)
            Total RAM Footprint: \(state.totalMemoryMb) MB
            Permissions: Mic=\(state.micGranted), Accessibility=\(state.accessibilityGranted), Screen=\(state.screenRecordingGranted)
            """
            Text(summary)
                .font(.system(size: 12, design: .monospaced))
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
                .textSelection(.enabled)

            Button(copied ? "Copied!" : "Copy Scrubbed Diagnostics") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(summary, forType: .string)
                copied = true
            }
            .buttonStyle(.borderedProminent)
            Spacer()
        }
        .padding(22)
    }
}
