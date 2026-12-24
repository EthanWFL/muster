import Carbon.HIToolbox
import Foundation

/// 用户可配置的全局快捷键；至少包含一个修饰键，避免劫持裸键。
struct KeyShortcut: Equatable, Codable, Sendable {
    var keyCode: UInt32
    var modifiers: UInt32

    static let quickPanel = KeyShortcut(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(controlKey | optionKey))
    static let defaultSummon = KeyShortcut(keyCode: UInt32(kVK_ANSI_W), modifiers: UInt32(controlKey | optionKey))
    static let modifierMask = UInt32(cmdKey | optionKey | controlKey | shiftKey)

    var hasModifier: Bool { modifiers & Self.modifierMask != 0 }
    var conflictsWithQuickPanel: Bool { self == .quickPanel }

    var display: String {
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        return text + Self.keyName(keyCode)
    }

    private static func keyName(_ code: UInt32) -> String {
        let names: [UInt32: String] = [
            UInt32(kVK_ANSI_A): "A", UInt32(kVK_ANSI_B): "B", UInt32(kVK_ANSI_C): "C", UInt32(kVK_ANSI_D): "D",
            UInt32(kVK_ANSI_E): "E", UInt32(kVK_ANSI_F): "F", UInt32(kVK_ANSI_G): "G", UInt32(kVK_ANSI_H): "H",
            UInt32(kVK_ANSI_I): "I", UInt32(kVK_ANSI_J): "J", UInt32(kVK_ANSI_K): "K", UInt32(kVK_ANSI_L): "L",
            UInt32(kVK_ANSI_M): "M", UInt32(kVK_ANSI_N): "N", UInt32(kVK_ANSI_O): "O", UInt32(kVK_ANSI_P): "P",
            UInt32(kVK_ANSI_Q): "Q", UInt32(kVK_ANSI_R): "R", UInt32(kVK_ANSI_S): "S", UInt32(kVK_ANSI_T): "T",
            UInt32(kVK_ANSI_U): "U", UInt32(kVK_ANSI_V): "V", UInt32(kVK_ANSI_W): "W", UInt32(kVK_ANSI_X): "X",
            UInt32(kVK_ANSI_Y): "Y", UInt32(kVK_ANSI_Z): "Z",
            UInt32(kVK_ANSI_0): "0", UInt32(kVK_ANSI_1): "1", UInt32(kVK_ANSI_2): "2", UInt32(kVK_ANSI_3): "3",
            UInt32(kVK_ANSI_4): "4", UInt32(kVK_ANSI_5): "5", UInt32(kVK_ANSI_6): "6", UInt32(kVK_ANSI_7): "7",
            UInt32(kVK_ANSI_8): "8", UInt32(kVK_ANSI_9): "9",
            UInt32(kVK_Space): "Space", UInt32(kVK_Return): "↩", UInt32(kVK_Tab): "⇥", UInt32(kVK_Escape): "Esc"
        ]
        return names[code] ?? "Key \(code)"
    }
}

/// Carbon hotkey instead of a global event monitor: no Accessibility permission needed.
@MainActor
final class GlobalHotKey {
    var onTrigger: (() -> Void)?
    var onRelease: (() -> Void)?
    var onError: ((String?) -> Void)?
    let shortcut: KeyShortcut

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let hotKeyID: EventHotKeyID
    private let allowBareKey: Bool

    init(shortcut: KeyShortcut = .quickPanel, id: UInt32 = 1, allowBareKey: Bool = false) {
        self.shortcut = shortcut
        self.hotKeyID = EventHotKeyID(signature: OSType(0x4D535452), id: id)
        self.allowBareKey = allowBareKey
    }

    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool {
        if enabled { return register() }
        unregister()
        return true
    }

    private func register() -> Bool {
        guard hotKeyRef == nil, shortcut.hasModifier || allowBareKey else { return false }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            shortcut.keyCode,
            shortcut.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        guard status == noErr, let ref else {
            reportError(L10n.t("Hotkey registration failed: %@", shortcut.display))
            return false
        }
        hotKeyRef = ref

        var events = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            Self.callback,
            events.count,
            &events,
            Unmanaged.passUnretained(self).toOpaque(),
            &handlerRef
        )
        if handlerStatus != noErr {
            unregister()
            reportError(L10n.t("Hotkey registration failed: %@", shortcut.display))
            return false
        }
        reportError(nil)
        return true
    }

    private func reportError(_ message: String?) {
        if let onError { onError(message) }
        else if hotKeyID.id == 1 { SettingsStore.shared.hotKeyError = message }
    }

    private func unregister() {
        if let handlerRef { RemoveEventHandler(handlerRef) }
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        handlerRef = nil
        hotKeyRef = nil
    }

    private static let callback: EventHandlerUPP = { _, event, userData in
        guard let userData, let event else { return noErr }
        let hotKey = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
        let kind = GetEventKind(event)
        DispatchQueue.main.async {
            if kind == UInt32(kEventHotKeyReleased) { hotKey.onRelease?() } else { hotKey.onTrigger?() }
        }
        return noErr
    }
}
