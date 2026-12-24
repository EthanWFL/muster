import AppKit
import ApplicationServices
import Combine
import CoreGraphics

/// 按需启动的轮盘临时唤起：可配置全局快捷键（按下/松开）和可选鼠标中键/侧键。
/// 默认关闭；未授权鼠标监听时只提示并退回到快捷键，不弹系统授权。
@MainActor
final class WheelSummonCoordinator {
    static let middleButtonNumber = 2
    static let sideButtonNumbers: Set<Int> = [3, 4]

    static func matchesMouseButton(_ number: Int, middle: Bool, side: Bool) -> Bool {
        (middle && number == middleButtonNumber) || (side && sideButtonNumbers.contains(number))
    }

    static var mousePermissionGranted: Bool {
        CGPreflightListenEventAccess() || AXIsProcessTrusted()
    }

    private let wheel: ProjectWheelController
    private let settings: SettingsStore
    private let pointerLocation: () -> CGPoint
    private let permissionGranted: () -> Bool
    private var hotKey: GlobalHotKey?
    private var hotKeyShortcut: KeyShortcut?
    private var mouseMonitor: Any?
    private var activeButton: Int?
    private var subscriptions = Set<AnyCancellable>()
    private(set) var permissionNotice: String?
    private(set) var mouseMonitorInstalled = false

    init(wheel: ProjectWheelController, settings: SettingsStore,
         pointerLocation: @escaping () -> CGPoint = { NSEvent.mouseLocation },
         permissionGranted: (() -> Bool)? = nil) {
        self.wheel = wheel
        self.settings = settings
        self.pointerLocation = pointerLocation
        self.permissionGranted = permissionGranted ?? { WheelSummonCoordinator.mousePermissionGranted }
    }

    func start() {
        applyHotKey()
        applyMouseMonitor()
        let updates = Publishers.MergeMany(
            settings.$wheelSummonEnabled.map { _ in () }.eraseToAnyPublisher(),
            settings.$wheelSummonShortcut.map { _ in () }.eraseToAnyPublisher(),
            settings.$wheelSummonMiddleButtonEnabled.map { _ in () }.eraseToAnyPublisher(),
            settings.$wheelSummonSideButtonEnabled.map { _ in () }.eraseToAnyPublisher()
        ).receive(on: DispatchQueue.main).sink { [weak self] in
            self?.applyHotKey()
            self?.applyMouseMonitor()
        }
        subscriptions.insert(updates)
    }

    func stop() {
        subscriptions.removeAll()
        hotKey?.setEnabled(false)
        hotKey = nil
        hotKeyShortcut = nil
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        mouseMonitorInstalled = false
        activeButton = nil
    }

    private func applyHotKey() {
        let shortcut = settings.wheelSummonShortcut
        if settings.wheelSummonEnabled && shortcut.conflictsWithQuickPanel {
            settings.wheelSummonError = L10n.t("This shortcut is already used for the quick panel.")
            hotKey?.setEnabled(false)
            hotKey = nil
            hotKeyShortcut = nil
            return
        }
        let shouldEnable = settings.wheelSummonEnabled && shortcut.hasModifier
        guard shouldEnable else {
            hotKey?.setEnabled(false)
            hotKey = nil
            hotKeyShortcut = nil
            settings.wheelSummonError = nil
            return
        }
        if hotKeyShortcut != shortcut {
            hotKey?.setEnabled(false)
            let key = GlobalHotKey(shortcut: shortcut, id: 2)
            key.onTrigger = { [weak self] in self?.hotKeyPressed() }
            key.onRelease = { [weak self] in self?.hotKeyReleased() }
            key.onError = { [weak settings] message in settings?.wheelSummonError = message }
            hotKey = key
            hotKeyShortcut = shortcut
        }
        hotKey?.setEnabled(true)
    }

    private func applyMouseMonitor() {
        let middle = settings.wheelSummonMiddleButtonEnabled
        let side = settings.wheelSummonSideButtonEnabled
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        mouseMonitorInstalled = false
        activeButton = nil
        guard middle || side else {
            permissionNotice = nil
            return
        }
        guard permissionGranted() else {
            permissionNotice = L10n.t("Mouse buttons need Input Monitoring or Accessibility permission; until granted only the shortcut works.")
            return
        }
        permissionNotice = nil
        mouseMonitorInstalled = true
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.otherMouseDown, .otherMouseUp, .otherMouseDragged]) { [weak self] event in
            let type = event.type
            let number = Int(event.buttonNumber)
            Task { @MainActor in
                switch type {
                case .otherMouseDown: self?.mouseButtonDown(number)
                case .otherMouseUp: self?.mouseButtonUp(number)
                case .otherMouseDragged: self?.mouseButtonDragged(number)
                default: break
                }
            }
        }
    }

    func hotKeyPressed() {
        guard settings.wheelSummonEnabled, settings.wheelSummonShortcut.hasModifier,
              !settings.wheelSummonShortcut.conflictsWithQuickPanel else { return }
        wheel.beginTemporarySummon(at: pointerLocation())
    }

    func hotKeyReleased() { wheel.endTemporarySummon(pointer: pointerLocation()) }

    func mouseButtonDown(_ number: Int) {
        guard Self.matchesMouseButton(number, middle: settings.wheelSummonMiddleButtonEnabled,
                                     side: settings.wheelSummonSideButtonEnabled),
              activeButton == nil else { return }
        activeButton = number
        wheel.beginTemporarySummon(at: pointerLocation())
    }

    func mouseButtonDragged(_ number: Int) {
        guard activeButton == number else { return }
        wheel.updateTemporaryPointer(at: pointerLocation())
    }

    func mouseButtonUp(_ number: Int) {
        guard activeButton == number else { return }
        activeButton = nil
        wheel.endTemporarySummon(pointer: pointerLocation())
    }
}
