import Foundation
import SwiftUI

enum KnotVisualState: String, Equatable, CaseIterable {
    case idle
    case listening
    case thinking
    case speaking
    case done
    case error

    var accentColor: Color {
        switch self {
        case .idle: return Color(red: 0.96, green: 0.96, blue: 0.97)
        case .listening: return Color(red: 0.77, green: 0.54, blue: 1.0)
        case .thinking: return Color(red: 1.0, green: 0.78, blue: 0.42)
        case .speaking: return Color(red: 0.35, green: 0.73, blue: 1.0)
        case .done: return Color(red: 0.45, green: 0.87, blue: 0.66)
        case .error: return Color(red: 1.0, green: 0.44, blue: 0.42)
        }
    }

    var label: String {
        switch self {
        case .idle: return "Ready"
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .speaking: return "Speaking"
        case .done: return "Done"
        case .error: return "Check Error"
        }
    }
}

enum AIProvider: String, CaseIterable, Identifiable, Codable {
    case local
    case gemini
    case openai
    case anthropic
    case nvidia

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .local: return "Local Qwen 3.5 4B (4-bit HTTPS)"
        case .gemini: return "Google Gemini"
        case .openai: return "OpenAI"
        case .anthropic: return "Claude (Anthropic)"
        case .nvidia: return "NVIDIA NIM (Free API)"
        }
    }

    var shortName: String {
        switch self {
        case .local: return "Local Qwen 3.5"
        case .gemini: return "Gemini"
        case .openai: return "OpenAI"
        case .anthropic: return "Claude"
        case .nvidia: return "NVIDIA"
        }
    }
}

struct ProactiveDecision: Codable, Equatable {
    var shouldSpeak: Bool
    var confidence: Double
    var message: String
    var category: String = "tip"

    enum CodingKeys: String, CodingKey {
        case shouldSpeak = "should_speak"
        case confidence
        case message
        case category
    }
}

struct ProviderModels: Codable, Equatable {
    var fast: String
    var smart: String
}

struct AppSettings: Codable, Equatable {
    var profileId: String
    var profileName: String
    var provider: String
    var smart: Bool
    var alwaysAlive: Bool
    var speakReplies: Bool
    var handsEnabled: Bool
    var islandMode: Bool
    var notchMode: Bool
    var hideFromCapture: Bool
    var hideDockIcon: Bool
    var sounds: Bool
    var proactive: Bool
    var proactiveIntervalSec: Int
    var diaryEnabled: Bool
    var localContextSize: Int
    var unloadLocalWhenCloud: Bool
    var knotCorner: String
    var voiceName: String
    var googleAccountEmail: String
    var keysSet: [String: Bool]
    var models: [String: ProviderModels]

    enum CodingKeys: String, CodingKey {
        case profileId = "profile_id"
        case profileName = "profile_name"
        case provider, smart
        case alwaysAlive = "always_alive"
        case speakReplies = "speak_replies"
        case handsEnabled = "hands_enabled"
        case islandMode = "island_mode"
        case notchMode = "notch_mode"
        case hideFromCapture = "hide_from_capture"
        case hideDockIcon = "hide_dock_icon"
        case sounds, proactive
        case proactiveIntervalSec = "proactive_interval_sec"
        case diaryEnabled = "diary_enabled"
        case localContextSize = "local_context_size"
        case unloadLocalWhenCloud = "unload_local_when_cloud"
        case knotCorner = "knot_corner"
        case voiceName = "voice_name"
        case googleAccountEmail = "google_account_email"
        case keysSet = "keys_set"
        case models
    }

    init(
        profileId: String,
        profileName: String,
        provider: String,
        smart: Bool,
        alwaysAlive: Bool,
        speakReplies: Bool,
        handsEnabled: Bool,
        islandMode: Bool,
        notchMode: Bool,
        hideFromCapture: Bool,
        hideDockIcon: Bool,
        sounds: Bool,
        proactive: Bool,
        proactiveIntervalSec: Int,
        diaryEnabled: Bool,
        localContextSize: Int,
        unloadLocalWhenCloud: Bool,
        knotCorner: String,
        voiceName: String,
        googleAccountEmail: String,
        keysSet: [String: Bool],
        models: [String: ProviderModels]
    ) {
        self.profileId = profileId
        self.profileName = profileName
        self.provider = provider
        self.smart = smart
        self.alwaysAlive = alwaysAlive
        self.speakReplies = speakReplies
        self.handsEnabled = handsEnabled
        self.islandMode = islandMode
        self.notchMode = notchMode
        self.hideFromCapture = hideFromCapture
        self.hideDockIcon = hideDockIcon
        self.sounds = sounds
        self.proactive = proactive
        self.proactiveIntervalSec = proactiveIntervalSec
        self.diaryEnabled = diaryEnabled
        self.localContextSize = localContextSize
        self.unloadLocalWhenCloud = unloadLocalWhenCloud
        self.knotCorner = knotCorner
        self.voiceName = voiceName
        self.googleAccountEmail = googleAccountEmail
        self.keysSet = keysSet
        self.models = models
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        profileId = try c.decodeIfPresent(String.self, forKey: .profileId) ?? "default"
        profileName = try c.decodeIfPresent(String.self, forKey: .profileName) ?? "Default"
        provider = try c.decodeIfPresent(String.self, forKey: .provider) ?? "local"
        smart = try c.decodeIfPresent(Bool.self, forKey: .smart) ?? false
        alwaysAlive = try c.decodeIfPresent(Bool.self, forKey: .alwaysAlive) ?? true
        speakReplies = try c.decodeIfPresent(Bool.self, forKey: .speakReplies) ?? true
        handsEnabled = try c.decodeIfPresent(Bool.self, forKey: .handsEnabled) ?? true
        islandMode = try c.decodeIfPresent(Bool.self, forKey: .islandMode) ?? false
        notchMode = try c.decodeIfPresent(Bool.self, forKey: .notchMode) ?? true
        hideFromCapture = try c.decodeIfPresent(Bool.self, forKey: .hideFromCapture) ?? false
        hideDockIcon = try c.decodeIfPresent(Bool.self, forKey: .hideDockIcon) ?? true
        sounds = try c.decodeIfPresent(Bool.self, forKey: .sounds) ?? true
        proactive = try c.decodeIfPresent(Bool.self, forKey: .proactive) ?? true
        proactiveIntervalSec = try c.decodeIfPresent(Int.self, forKey: .proactiveIntervalSec) ?? 40
        diaryEnabled = try c.decodeIfPresent(Bool.self, forKey: .diaryEnabled) ?? true
        localContextSize = try c.decodeIfPresent(Int.self, forKey: .localContextSize) ?? 4096
        unloadLocalWhenCloud = try c.decodeIfPresent(Bool.self, forKey: .unloadLocalWhenCloud) ?? true
        knotCorner = try c.decodeIfPresent(String.self, forKey: .knotCorner) ?? "br"
        voiceName = try c.decodeIfPresent(String.self, forKey: .voiceName) ?? "Tara"
        googleAccountEmail = try c.decodeIfPresent(String.self, forKey: .googleAccountEmail) ?? ""
        keysSet = try c.decodeIfPresent([String: Bool].self, forKey: .keysSet) ?? [:]
        models = try c.decodeIfPresent([String: ProviderModels].self, forKey: .models) ?? [:]
    }

    func modelName(for provider: String) -> String {
        let entry = models[provider]
        return smart ? (entry?.smart ?? "") : (entry?.fast ?? "")
    }

    mutating func setModel(_ value: String, for provider: String) {
        var entry = models[provider] ?? ProviderModels(fast: value, smart: value)
        if smart {
            entry.smart = value
        } else {
            entry.fast = value
        }
        models[provider] = entry
    }

    static let `default` = AppSettings(
        profileId: "default",
        profileName: "Default",
        provider: "local",
        smart: false,
        alwaysAlive: true,
        speakReplies: true,
        handsEnabled: true,
        islandMode: false,
        notchMode: true,
        hideFromCapture: false,
        hideDockIcon: true,
        sounds: true,
        proactive: true,
        proactiveIntervalSec: 40,
        diaryEnabled: true,
        localContextSize: 4096,
        unloadLocalWhenCloud: true,
        knotCorner: "br",
        voiceName: "Tara",
        googleAccountEmail: "",
        keysSet: ["gemini": false, "openai": false, "anthropic": false, "nvidia": false],
        models: [
            "local": ProviderModels(fast: "Qwen3.5-4B-Q4_K_M", smart: "Qwen3.5-4B-Q4_K_M"),
            "gemini": ProviderModels(fast: "gemini-3.5-flash", smart: "gemini-3.1-pro"),
            "openai": ProviderModels(fast: "gpt-4o-mini", smart: "gpt-4o"),
            "anthropic": ProviderModels(fast: "claude-haiku-4-5", smart: "claude-sonnet-4-5"),
            "nvidia": ProviderModels(fast: "nvidia/nemotron-3.5-super-vl-120b-a12b", smart: "nvidia/nemotron-3.5-super-vl-120b-a12b"),
        ]
    )
}

struct ModelStatus: Codable, Equatable {
    var modelName: String
    var modelPath: String
    var installed: Bool
    var running: Bool
    var localHttpsUrl: String?
    var contextSize: UInt32
    var downloading: Bool
    var downloadedBytes: UInt64
    var totalBytes: UInt64
    var lastError: String?
    var llamaRssMb: Double
    var coreRssMb: Double
    var llamaPid: UInt32? = nil

    enum CodingKeys: String, CodingKey {
        case modelName = "model_name"
        case modelPath = "model_path"
        case installed, running
        case localHttpsUrl = "local_https_url"
        case contextSize = "context_size"
        case downloading
        case downloadedBytes = "downloaded_bytes"
        case totalBytes = "total_bytes"
        case lastError = "last_error"
        case llamaRssMb = "llama_rss_mb"
        case coreRssMb = "core_rss_mb"
        case llamaPid = "llama_pid"
    }

    var downloadProgress: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(downloadedBytes) / Double(totalBytes))
    }

    var rssMb: UInt64 {
        UInt64(max(0, llamaRssMb + coreRssMb))
    }
}

struct ProfileRecord: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var email: String
    var active: Bool
    var createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, name, email, active
        case createdAt = "created_at"
    }
}

struct MemoryItem: Codable, Identifiable, Equatable {
    var id: String
    var key: String
    var value: String
    var sensitive: Bool
    var source: String
    var createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, key, value, sensitive, source
        case createdAt = "created_at"
    }
}

struct HistoryItem: Codable, Identifiable, Equatable {
    var id: String
    var channel: String
    var userText: String
    var assistantText: String
    var provider: String
    var createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, channel, provider
        case userText = "user_text"
        case assistantText = "assistant_text"
        case createdAt = "created_at"
    }
}

struct DiaryEntry: Codable, Identifiable, Equatable {
    var id: String
    var kind: String
    var text: String
    var app: String
    var createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, kind, text, app
        case createdAt = "created_at"
    }
}

struct ReminderItem: Codable, Identifiable, Equatable {
    var id: String
    var kind: String
    var title: String
    var dueEpochMs: Int64
    var createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, kind, title
        case dueEpochMs = "due_epoch_ms"
        case createdAt = "created_at"
    }
}

struct ActivityEntry: Codable, Identifiable, Equatable {
    var id: String
    var feature: String
    var provider: String
    var outcome: String
    var latencyMs: Int64
    var note: String
    var createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, feature, provider, outcome, note
        case latencyMs = "latency_ms"
        case createdAt = "created_at"
    }
}

struct FolderItem: Codable, Identifiable, Equatable {
    var id: String
    var path: String
    var label: String
    var enabled: Bool
    var createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, path, label, enabled
        case createdAt = "created_at"
    }
}

struct FsEntry: Codable, Identifiable, Equatable {
    var id: String { path }
    var name: String
    var path: String
    var isDir: Bool
    var sizeBytes: UInt64
    var modifiedEpoch: Int64

    enum CodingKeys: String, CodingKey {
        case name, path
        case isDir = "is_dir"
        case sizeBytes = "size_bytes"
        case modifiedEpoch = "modified_epoch"
    }
}

struct KeyTestResult: Codable {
    var ok: Bool
    var ms: Int
    var error: String
}

struct ConfirmationRequest: Identifiable, Equatable {
    var id: String { approvalToken }
    var approvalToken: String
    var turnId: String
    var toolName: String
    var tier: Int
    var summary: String
    var reason: String
}

enum DashboardTab: String, CaseIterable, Identifiable {
    case dashboard = "Dashboard"
    case myDash = "My Dash"
    case saved = "Saved"
    case folders = "Mac Files"
    case map = "System Map"
    case settings = "Settings"
    case feedback = "Feedback"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .dashboard: return "sparkles"
        case .myDash: return "brain.head.profile"
        case .saved: return "bookmark.fill"
        case .folders: return "folder.fill"
        case .map: return "point.3.connected.trianglepath.dotted"
        case .settings: return "slider.horizontal.3"
        case .feedback: return "bubble.left.and.exclamationmark.bubble.right"
        }
    }
}

@MainActor
final class AudioMeterState: ObservableObject {
    @Published var level: Float = 0.0
}

@MainActor
final class DashAppState: ObservableObject {
    @Published var settings: AppSettings = .default
    @Published var modelStatus: ModelStatus?
    @Published var profiles: [ProfileRecord] = []
    @Published var memories: [MemoryItem] = []
    @Published var history: [HistoryItem] = []
    @Published var diary: [DiaryEntry] = []
    @Published var reminders: [ReminderItem] = []
    @Published var activity: [ActivityEntry] = []
    @Published var folders: [FolderItem] = []

    @Published var knotState: KnotVisualState = .idle
    @Published var bubbleText: String = ""
    @Published var showBubbleOnKnot: Bool = false
    @Published var promptDraft: String = ""
    let audioMeter = AudioMeterState()
    @Published var showAskField: Bool = false
    @Published var showTour: Bool = false
    @Published var currentMode: String = "ask"
    @Published var pendingConfirmation: ConfirmationRequest?

    @Published var rustReady: Bool = false
    @Published var pythonReady: Bool = false
    @Published var handsReady: Bool = false
    @Published var whisperReady: Bool = false

    @Published var accessibilityGranted: Bool = false
    @Published var micGranted: Bool = false
    @Published var screenRecordingGranted: Bool = false

    @Published var selectedTab: DashboardTab = .dashboard
    @Published var dashboardVisible: Bool = true
    @Published var knotAutoRoamEnabled: Bool = {
        let d = UserDefaults.standard
        return d.object(forKey: "DashKnotAutoRoamEnabled") as? Bool ?? true
    }()
    @Published var totalMemoryMb: UInt64 = 0
    @Published var logoPath: String = ""
    @Published var rustPort: Int = 18422
    @Published var pythonPort: Int = 18421

    var onSubmitPrompt: ((String, String) -> Void)?
    var onSaveSettings: ((AppSettings, [String: String]?, (() -> Void)?) -> Void)?
    var onTestKey: ((String, @escaping (KeyTestResult) -> Void) -> Void)?
    var onClearKey: ((String) -> Void)?
    var onEnsureModel: (() -> Void)?
    var onUnloadModel: (() -> Void)?
    var onSelectProfile: ((String) -> Void)?
    var onCreateProfile: ((String, String) -> Void)?
    var onResolveConfirmation: ((ConfirmationRequest, Bool) -> Void)?
    var onAddMemory: ((String) -> Void)?
    var onDeleteMemory: ((String) -> Void)?
    var onAddReminder: ((String, String) -> Void)?
    var onDeleteReminder: ((String) -> Void)?
    var onClearDiary: (() -> Void)?
    var onAddFolder: ((String) -> Void)?
    var onDeleteFolder: ((String) -> Void)?
    var onListFiles: ((String, @escaping ([FsEntry], String?) -> Void) -> Void)?
    var onSearchFiles: ((String, String, @escaping ([FsEntry], String?) -> Void) -> Void)?
    var onReadFile: ((String, @escaping (String, String?) -> Void) -> Void)?
    var onOpenPath: ((String) -> Void)?
    var onInterruptSpeech: (() -> Void)?
    var onTestVoice: (() -> Void)?
    var onToggleAlwaysAlive: (() -> Void)?
    var onOpenSettingsWindow: (() -> Void)?
    var onFocusQuickAsk: (() -> Void)?
    var onRefreshAll: (() -> Void)?
    var onRequestPermission: ((String, String) -> Void)?
}
