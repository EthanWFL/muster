import Foundation
import MusterCore
import ServiceManagement

@MainActor
final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()

    /// nil follows detected installations; an explicit empty set means manage none.
    @Published var managedAgentIDs: Set<String>? {
        didSet {
            if let managedAgentIDs { defaults.set(managedAgentIDs.sorted(), forKey: Self.managedAgentsKey) }
            else { defaults.removeObject(forKey: Self.managedAgentsKey) }
        }
    }

    @Published var appearance: AppAppearance {
        didSet {
            defaults.set(appearance.rawValue, forKey: Self.appearanceKey)
            Theme.shared.apply(appearance)
        }
    }

    @Published var reduceMotion: ReduceMotionPreference {
        didSet { defaults.set(reduceMotion.rawValue, forKey: Self.reduceMotionKey) }
    }

    @Published var language: L10n.Language {
        didSet {
            defaults.set(language.rawValue, forKey: L10n.languageKey)
            if language == .system {
                defaults.removeObject(forKey: "AppleLanguages")
            } else {
                defaults.set([language.rawValue], forKey: "AppleLanguages")
            }
        }
    }

    @Published var launchAtLogin: Bool {
        didSet { updateLoginItem() }
    }

    @Published var hotKeyEnabled: Bool {
        didSet { defaults.set(hotKeyEnabled, forKey: Self.hotKeyKey) }
    }

    /// 桌面轮盘临时唤起：默认全部关闭，避免默认劫持系统或已有快捷键。
    @Published var wheelSummonEnabled: Bool {
        didSet { defaults.set(wheelSummonEnabled, forKey: Self.wheelSummonEnabledKey) }
    }

    @Published var wheelSummonShortcut: KeyShortcut {
        didSet {
            defaults.set("\(wheelSummonShortcut.keyCode):\(wheelSummonShortcut.modifiers)", forKey: Self.wheelSummonShortcutKey)
        }
    }

    @Published var wheelSummonMiddleButtonEnabled: Bool {
        didSet { defaults.set(wheelSummonMiddleButtonEnabled, forKey: Self.wheelSummonMiddleKey) }
    }

    @Published var wheelSummonSideButtonEnabled: Bool {
        didSet { defaults.set(wheelSummonSideButtonEnabled, forKey: Self.wheelSummonSideKey) }
    }

    @Published var wheelSummonError: String?

    @Published var notificationsEnabled: Bool {
        didSet { defaults.set(notificationsEnabled, forKey: Self.notificationsKey) }
    }

    @Published var comfortableLayout: Bool {
        didSet { defaults.set(comfortableLayout, forKey: "MusterComfortableLayout") }
    }

    /// shortcut: 明文放 UserDefaults；webhook 只能发消息不能读，要更稳时再迁到 Keychain
    @Published var feishuWebhook: String {
        didSet { defaults.set(feishuWebhook, forKey: Self.feishuKey) }
    }

    @Published var chatModelID: String {
        didSet { defaults.set(chatModelID, forKey: Self.chatModelKey) }
    }

    @Published private(set) var loginItemError: String?
    @Published var hotKeyError: String?

    private static let hotKeyKey = "MusterHotKeyEnabled"
    private static let appearanceKey = "MusterAppearance"
    private static let reduceMotionKey = "MusterReduceMotion"
    private static let notificationsKey = "MusterNotificationsEnabled"
    private static let feishuKey = "MusterFeishuWebhook"
    private static let managedAgentsKey = "MusterManagedAgentIDs"
    private static let chatModelKey = "MusterChatModelID"
    private static let wheelSummonEnabledKey = "MusterWheelSummonEnabled"
    private static let wheelSummonShortcutKey = "MusterWheelSummonShortcut"
    private static let wheelSummonMiddleKey = "MusterWheelSummonMiddleButton"
    private static let wheelSummonSideKey = "MusterWheelSummonSideButton"
    private let defaults: UserDefaults
    private var applyingLoginStatus = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        managedAgentIDs = defaults.stringArray(forKey: Self.managedAgentsKey).map(Set.init)
        appearance = AppAppearance(rawValue: defaults.string(forKey: Self.appearanceKey) ?? "") ?? .system
        reduceMotion = ReduceMotionPreference(rawValue: defaults.string(forKey: Self.reduceMotionKey) ?? "") ?? .system
        language = L10n.Language(rawValue: defaults.string(forKey: L10n.languageKey) ?? "") ?? .system
        launchAtLogin = SMAppService.mainApp.status == .enabled
        hotKeyEnabled = defaults.object(forKey: Self.hotKeyKey) as? Bool ?? true
        wheelSummonEnabled = defaults.object(forKey: Self.wheelSummonEnabledKey) as? Bool ?? false
        if let raw = defaults.string(forKey: Self.wheelSummonShortcutKey) {
            let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count == 2, let key = UInt32(parts[0]), let modifiers = UInt32(parts[1]) {
                wheelSummonShortcut = KeyShortcut(keyCode: key, modifiers: modifiers)
            } else {
                wheelSummonShortcut = .defaultSummon
            }
        } else {
            wheelSummonShortcut = .defaultSummon
        }
        wheelSummonMiddleButtonEnabled = defaults.object(forKey: Self.wheelSummonMiddleKey) as? Bool ?? false
        wheelSummonSideButtonEnabled = defaults.object(forKey: Self.wheelSummonSideKey) as? Bool ?? false
        notificationsEnabled = defaults.object(forKey: Self.notificationsKey) as? Bool ?? true
        comfortableLayout = defaults.bool(forKey: "MusterComfortableLayout")
        feishuWebhook = defaults.string(forKey: Self.feishuKey) ?? ""
        chatModelID = defaults.string(forKey: Self.chatModelKey) ?? OpenAIResponsesClient.defaultModel
    }

    var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
    }

    private func updateLoginItem() {
        guard !applyingLoginStatus else { return }
        do {
            if launchAtLogin {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            loginItemError = nil
        } catch {
            loginItemError = L10n.t("Login item error: %@", error.localizedDescription)
            applyingLoginStatus = true
            launchAtLogin = SMAppService.mainApp.status == .enabled
            applyingLoginStatus = false
        }
    }
}
