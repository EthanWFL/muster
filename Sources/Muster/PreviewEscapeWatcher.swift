import AppKit
import Carbon.HIToolbox

/// 预览展开且轮盘面板不是 key 时，用 Carbon 全局快捷键监听 Esc：
/// 不激活应用、不把面板设为 key，也不要求辅助功能权限。
@MainActor
final class EscapeKeyWatcher {
    private let startHandler: (@escaping @MainActor () -> Void) -> Bool
    private let stopHandler: () -> Void

    init(start: @escaping (@escaping @MainActor () -> Void) -> Bool, stop: @escaping () -> Void) {
        startHandler = start
        stopHandler = stop
    }

    @discardableResult
    func start(_ handler: @escaping @MainActor () -> Void) -> Bool { startHandler(handler) }
    func stop() { stopHandler() }

    static func carbon() -> EscapeKeyWatcher {
        var keyBox: GlobalHotKey?
        return EscapeKeyWatcher(start: { handler in
            let key = GlobalHotKey(shortcut: KeyShortcut(keyCode: UInt32(kVK_Escape), modifiers: 0),
                                   id: 3, allowBareKey: true)
            key.onTrigger = { handler() }
            key.onError = { _ in }
            guard key.setEnabled(true) else { return false }
            keyBox = key
            return true
        }, stop: {
            keyBox?.setEnabled(false)
            keyBox = nil
        })
    }

    static func disabled() -> EscapeKeyWatcher { EscapeKeyWatcher(start: { _ in false }, stop: {}) }
}
