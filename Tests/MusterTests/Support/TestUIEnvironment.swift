import AppKit
import Testing
@testable import Muster

/// 测试默认使用离屏展示并让测试宿主退出 Dock/切换器；
/// 只有 `MUSTER_UI_TESTS=1` 且由 `Scripts/test.sh --no-parallel` 显式设置
/// `MUSTER_UI_TESTS_ARMED=1` 时才切换到真实窗口交互验收。
@MainActor
enum TestUIEnvironment {
    static var allowsRealWindows: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["MUSTER_UI_TESTS"] == "1" && environment["MUSTER_UI_TESTS_ARMED"] == "1"
    }

    private static var isolated = false

    /// 默认模式让测试宿主采用 prohibited 激活策略，避免 Dock / Cmd+Tab 干扰。
    static func isolate() {
        guard !allowsRealWindows, !isolated else { return }
        isolated = true
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    static func makeRecorder() -> OffscreenWindowPresentation? {
        isolate()
        return allowsRealWindows ? nil : OffscreenWindowPresentation()
    }

    @discardableResult
    static func configure(_ wheel: ProjectWheelController) -> OffscreenWindowPresentation? {
        let recorder = makeRecorder()
        wheel.presentation = recorder?.presentation ?? .desktop
        wheel.pointerButtonsPressed = { false }
        wheel.rowHeight = { 28 }
        wheel.escapeWatcher = .disabled()
        wheel.useIsolatedNotifications()
        return recorder
    }

    @discardableResult
    static func configure(_ controller: ManagementWindowController) -> OffscreenWindowPresentation? {
        let recorder = makeRecorder()
        controller.presentation = recorder?.presentation ?? .desktop
        return recorder
    }

    static func window(_ id: NSUserInterfaceItemIdentifier, since previous: Set<ObjectIdentifier> = []) -> NSWindow? {
        NSApplication.shared.windows.first {
            $0.identifier == id && !previous.contains(ObjectIdentifier($0))
        }
    }

    static func windows(_ id: NSUserInterfaceItemIdentifier, since previous: Set<ObjectIdentifier>) -> [NSWindow] {
        NSApplication.shared.windows.filter {
            $0.identifier == id && !previous.contains(ObjectIdentifier($0))
        }
    }

    /// 默认模式断言逻辑上已展示但没有真实可见窗口或 key 状态；真窗口模式沿用原可见断言。
    static func expectShown(_ window: NSWindow, recorder: OffscreenWindowPresentation?,
                            sourceLocation: SourceLocation = #_sourceLocation) {
        if allowsRealWindows {
            #expect(window.isVisible, sourceLocation: sourceLocation)
        } else {
            #expect(recorder?.isPresented(window) == true, sourceLocation: sourceLocation)
            #expect(!window.isVisible && !window.isKeyWindow, sourceLocation: sourceLocation)
        }
    }

    static func expectHidden(_ window: NSWindow, recorder: OffscreenWindowPresentation?,
                             sourceLocation: SourceLocation = #_sourceLocation) {
        if allowsRealWindows {
            #expect(!window.isVisible, sourceLocation: sourceLocation)
        } else {
            #expect(recorder?.isPresented(window) == false, sourceLocation: sourceLocation)
            #expect(!window.isVisible, sourceLocation: sourceLocation)
        }
    }

    /// 默认模式下不存在可见窗口，也没有把测试宿主改成可激活的普通 App。
    static func expectNoVisibleWindow(sourceLocation: SourceLocation = #_sourceLocation) {
        guard !allowsRealWindows else { return }
        isolate()
        let visible = NSApplication.shared.windows.filter(\.isVisible).map {
            "\($0.identifier?.rawValue ?? "window") \($0.title)"
        }
        #expect(visible.isEmpty, "visible windows: \(visible)", sourceLocation: sourceLocation)
        #expect(NSApplication.shared.activationPolicy() == .prohibited, sourceLocation: sourceLocation)
    }
}

/// 离屏展示记录器：只记录展示、隐藏、取 key、激活请求，不调用任何 AppKit 展示或激活 API。
@MainActor
final class OffscreenWindowPresentation {
    enum Kind: Equatable { case show, hide, makeKey, activateAndShow }
    struct Event: Equatable {
        let kind: Kind
        let window: ObjectIdentifier
    }

    private(set) var events: [Event] = []
    private(set) var presented = Set<ObjectIdentifier>()
    private(set) var keyRequests = 0
    private(set) var activationRequests = 0

    lazy var presentation = WindowPresentation(
        show: { window in self.record(.show, window) },
        hide: { window in self.record(.hide, window) },
        makeKey: { window in self.record(.makeKey, window) },
        activateAndShow: { window in self.record(.activateAndShow, window) })

    func isPresented(_ window: NSWindow) -> Bool { presented.contains(ObjectIdentifier(window)) }

    func count(_ kind: Kind, for window: NSWindow? = nil) -> Int {
        events.filter { $0.kind == kind && (window == nil || $0.window == ObjectIdentifier(window!)) }.count
    }

    private func record(_ kind: Kind, _ window: NSWindow) {
        let id = ObjectIdentifier(window)
        events.append(Event(kind: kind, window: id))
        switch kind {
        case .show, .activateAndShow: presented.insert(id)
        case .hide: presented.remove(id)
        case .makeKey: keyRequests += 1
        }
        if kind == .activateAndShow { activationRequests += 1 }
    }
}


/// 预览 Esc 监听的测试替身：只记录 start/stop 并可模拟按下 Esc，不注册真实系统热键。
@MainActor
final class EscapeWatcherSpy {
    private(set) var starts = 0
    private(set) var stops = 0
    private var handler: (@MainActor () -> Void)?

    lazy var watcher = EscapeKeyWatcher(start: { [weak self] handler in
        self?.starts += 1
        self?.handler = handler
        return true
    }, stop: { [weak self] in self?.stops += 1 })

    func fire() { handler?() }
}
