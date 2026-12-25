import AppKit
import Combine
import MusterCore
import SwiftUI

struct ProjectWheelToggle: View {
    static let symbol = "circle.grid.cross"
    @ObservedObject var wheel: ProjectWheelController

    var body: some View {
        IconButton(symbol: wheel.isVisible ? Self.symbol + ".fill" : Self.symbol,
                   label: L10n.t(wheel.isVisible ? "Close wheel" : "Start wheel"),
                   tint: wheel.isVisible ? T.accent : T.muted) { wheel.toggle() }
            .accessibilityAddTraits(wheel.isVisible ? .isSelected : [])
    }
}

struct WheelProject: Equatable, Identifiable {
    let id: String
    let name: String
}

/// 贴边自动隐藏只区分左右屏幕边缘。
enum WheelEdgeSide { case left, right }

/// 非激活面板上的首次点击也应直接交给 SwiftUI 手势：菜单栏应用在点击熊猫时通常不是前台应用。
private final class WheelHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class WheelPanel: NSPanel {
    var onEscape: (() -> Void)?
    var onKeyDown: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { onEscape != nil }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            if event.keyCode == 53, let onEscape {
                onEscape()
                return
            }
            if let onKeyDown, onKeyDown(event) { return }
        }
        super.sendEvent(event)
    }
}

@MainActor
final class ProjectWheelController: NSObject, ObservableObject {
    @Published private(set) var isVisible = false
    @Published private(set) var pinned = false
    @Published private(set) var expanded = false
    @Published private(set) var entries: [WheelProject] = []
    @Published private(set) var activeModule: WheelModule?
    @Published private(set) var notice: String?
    let preferences: WheelPreferences
    var onOpenPage: ((PanelModel.ManagementPage, WheelSettingsSection?) -> Void)?
    @Published var pointerInFlyout = false
    /// 贴边且收起时只显示小入口；展开、固定、拖动和指向列表时不会隐藏。
    @Published private(set) var edgeHidden = false
    @Published private(set) var pointerInside = false
    @Published private(set) var screenActive = true
    @Published private(set) var panda = PandaPresence()
    @Published private(set) var liftRequest: UUID?
    private var lastModulePoint: CGPoint?
    private var flyout: NSPanel?
    private var noticePanel: NSPanel?
    private var noticeTask: Task<Void, Never>?
    private var allEntries: [WheelProject] = []
    private var selectionTask: Task<Void, Never>?
    @Published private(set) var hoveredModule: WheelModule?
    private var aimDeadline: ContinuousClock.Instant?
    private var closestDistance = CGFloat.infinity
    private var preferenceObservation: AnyCancellable?
    private var orderObservation: AnyCancellable?
    private var edgeObservation: AnyCancellable?
    private var presenceObservation: AnyCancellable?
    private weak var projects: ProjectsModel?
    private var edgeRevealTask: Task<Void, Never>?
    private var edgeHideTask: Task<Void, Never>?
    private var pandaTask: Task<Void, Never>?
    private var screenObservers: [NSObjectProtocol] = []
    /// 真实鼠标位置；测试可注入，避免依赖系统光标。
    var pointerLocation: () -> CGPoint = { NSEvent.mouseLocation }
    /// 弹出列表首次定位时使用的锚点；后续指针移动不重新选边，避免跳位。
    private var flyoutPlacementPointer: CGPoint?
    @Published var keyboardRow: Int?
    @Published private(set) var temporaryActive = false
    private(set) var menuTracking = false
    private(set) var keyboardModule: WheelModule?
    private var summonStartedAt: Date?
    private var summonStartPointer: CGPoint = .zero
    private var summonHeld = false
    private var summonCancelled = false
    private var summonExecuted = false
    private var temporaryOriginal: (anchor: CGPoint, visible: Bool, expanded: Bool, pinned: Bool)?
    private var suppressReopenUntilPointerExit = false
    private var edgeEntryLastPoint: CGPoint?
    private var edgeEntryLastTime: Date?
    private var edgeEntryInwardAccumulated: CGFloat = 0
    /// 界面时钟与鼠标按键读取；测试可注入以避免依赖真实输入。
    var now: () -> Date = { Date() }
    var pointerButtonsPressed: () -> Bool = { NSEvent.pressedMouseButtons != 0 }
    /// 悬停停留计时用的单调时钟与等待；测试注入虚拟时钟，避免真实的秒级等待受机器快慢影响。
    /// 默认值就是生产行为：直接读系统单调时钟并按真实时间睡眠。
    var hoverClock: @MainActor () -> ContinuousClock.Instant = { .now }
    var hoverSleep: @MainActor (ContinuousClock.Instant) async throws -> Void = { deadline in
        try await Task.sleep(until: deadline, clock: .continuous)
    }
    /// 通知中心；测试可注入独立实例，避免跨测试/系统通知干扰。
    private(set) var appNotifications: NotificationCenter = .default
    private(set) var workspaceNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter
    @Published var pointerRow: Int?
    /// 列表行高；与 WheelFlyout 共用同一来源。
    var rowHeight: () -> CGFloat = { SettingsStore.shared.comfortableLayout ? 32 : 28 }
    /// 预览非 key 时的 Esc 监听；测试注入替身，避免注册真实系统热键。
    var escapeWatcher: EscapeKeyWatcher = .carbon()
    private var activeEscapeWatcher: EscapeKeyWatcher?
    /// 窗口展示策略；测试默认注入离屏策略，不 orderFront / makeKey / 激活应用。
    var presentation: WindowPresentation = .desktop
    /// 外部打开器；测试注入模拟实现，不启动 Finder 或浏览器。
    var opener: ExternalOpener = .workspace
    private let defaults: UserDefaults
    private var panel: WheelPanel?
    private var anchor: CGPoint = .zero
    private var expandedCenter: CGPoint?
    private var hoverBeforeResize: CGPoint?
    private var observation: AnyCancellable?
    private var press: (mouse: CGPoint, center: CGPoint)?
    private var dragging = false
    private var pendingCollapse: Task<Void, Never>?
    private var expandTask: Task<Void, Never>?
    private static let positionKey = "MusterProjectWheelCenter"
    nonisolated static let hubSize: CGFloat = 48
    nonisolated static let ringWidth: CGFloat = 34
    nonisolated static let diameter = hubSize + 2 * ringWidth
    nonisolated static let edgeEntrySize = CGSize(width: 16, height: 32)
    @Published private(set) var shakeRequest: UUID?
    @Published private(set) var blinkRequest: UUID?
    private(set) var noticeIsError = false
    var visibleEntries: ArraySlice<WheelProject> { entries.prefix(6) }
    var showsPendingDot: Bool { panda.pending > 0 }
    var isAwake: Bool { pointerInside || expanded || pinned || pointerInFlyout }

    private func recomputeEntries(order: [String]? = nil) {
        let order = order ?? preferences.projectOrder
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        entries = allEntries.sorted {
            let lhs = rank[$0.id] ?? Int.max
            let rhs = rank[$1.id] ?? Int.max
            return lhs != rhs ? lhs < rhs : $0.id < $1.id
        }
    }

    init(projects: ProjectsModel, defaults: UserDefaults, board: NSPasteboard = .general) {
        self.defaults = defaults
        preferences = WheelPreferences(defaults: defaults, board: board)
        super.init()
        self.projects = projects
        preferenceObservation = preferences.$modules.dropFirst().sink { [weak self] _ in self?.collapse() }
        edgeObservation = preferences.$edgeAutoHide.dropFirst().sink { [weak self] enabled in
            guard let self else { return }
            if enabled {
                self.startEdgeHideWatcher()
            } else {
                self.edgeRevealTask?.cancel()
                self.edgeHideTask?.cancel()
                self.edgeHidden = false
                self.layout()
            }
        }
        presenceObservation = projects.library.$live
            .combineLatest(projects.library.$snapshot, projects.library.$managedAgentIDs)
            .sink { [weak self] live, snapshot, managed in
                let pending = SessionLibraryModel.pendingCount(in: snapshot, managedAgentIDs: managed)
                self?.refreshPanda(sessions: live, pending: pending)
            }
        observation = projects.$projects.map { projects in
            projects.filter { $0.record?.wheelMember == true }
                .map { WheelProject(id: $0.path, name: $0.name) }
        }.removeDuplicates().sink { [weak self] entries in
            guard let self else { return }
            self.allEntries = entries
            self.preferences.reconcileProjects(entries.map(\.id))
            self.recomputeEntries()
        }
        orderObservation = preferences.$projectOrder.sink { [weak self] order in
            self?.recomputeEntries(order: order)
        }
        registerObservers()
    }

    /// 仅在测试夹具里切到独立通知中心，避免影响其他用例或真实系统通知。
    func useIsolatedNotifications() {
        appNotifications.removeObserver(self)
        workspaceNotifications.removeObserver(self)
        appNotifications = NotificationCenter()
        workspaceNotifications = NotificationCenter()
        registerObservers()
    }

    private func registerObservers() {
        appNotifications.addObserver(self, selector: #selector(screenChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        appNotifications.addObserver(self, selector: #selector(menuTrackingBegan),
            name: NSMenu.didBeginTrackingNotification, object: nil)
        appNotifications.addObserver(self, selector: #selector(menuTrackingEnded),
            name: NSMenu.didEndTrackingNotification, object: nil)
        workspaceNotifications.addObserver(self, selector: #selector(applicationActivated(_:)),
                              name: NSWorkspace.didActivateApplicationNotification, object: nil)
        workspaceNotifications.addObserver(self, selector: #selector(screenChanged),
                              name: NSWorkspace.didWakeNotification, object: nil)
        workspaceNotifications.addObserver(self, selector: #selector(screenDidSleep),
                              name: NSWorkspace.willSleepNotification, object: nil)
        workspaceNotifications.addObserver(self, selector: #selector(screenDidSleep),
                              name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspaceNotifications.addObserver(self, selector: #selector(screenDidWake),
                              name: NSWorkspace.screensDidWakeNotification, object: nil)
        let distributed = DistributedNotificationCenter.default()
        for (name, active) in [("com.apple.screenIsLocked", false), ("com.apple.screenIsUnlocked", true)] {
            let token = distributed.addObserver(forName: NSNotification.Name(name), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.setScreenActive(active) }
            }
            screenObservers.append(token)
        }
    }

    deinit {
        appNotifications.removeObserver(self)
        workspaceNotifications.removeObserver(self)
        for observer in screenObservers {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
    }

    func toggle() {
        if isVisible {
            releasePin()
            pendingCollapse?.cancel()
            expandTask?.cancel()
            noticeTask?.cancel()
            if let noticePanel { presentation.hide(noticePanel) }
            noticePanel = nil
            notice = nil
            resetModule()
            if let panel { presentation.hide(panel) }
            panel?.contentView = nil
            panel = nil
            isVisible = false
            expanded = false
            expandedCenter = nil
            press = nil
            dragging = false
            edgeRevealTask?.cancel()
            edgeHideTask?.cancel()
            pandaTask?.cancel()
            pandaTask = nil
            edgeHidden = false
            pointerInside = false
            suppressReopenUntilPointerExit = false
            keyboardRow = nil
            keyboardModule = nil
            pointerRow = nil
            stopPreviewEscapeWatcher()
            temporaryActive = false
            temporaryOriginal = nil
            summonHeld = false
            panel?.onEscape = nil
            panel?.onKeyDown = nil
            return
        }
        guard let screen = screen(at: pointerLocation()) else { return }
        anchor = savedAnchor ?? CGPoint(x: screen.visibleFrame.maxX - 60, y: screen.visibleFrame.midY)
        let window = WheelPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.identifier = MusterWindowID.wheelPanel
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        // A system shadow can briefly use the rectangular backing during resize.
        window.hasShadow = false
        window.level = .floating
        window.acceptsMouseMovedEvents = true
        window.hidesOnDeactivate = false
        window.isMovable = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = WheelHostingView(rootView: ProjectWheelFace(wheel: self))
        host.sizingOptions = []
        window.contentView = host
        window.onEscape = { [weak self] in self?.handleEscape() }
        window.onKeyDown = { [weak self] event in self?.handleKeyDown(event) ?? false }
        panel = window
        isVisible = true
        suppressReopenUntilPointerExit = false
        menuTracking = false
        keyboardRow = nil
        keyboardModule = nil
        layout()
        presentation.show(window)
        refreshPanda(notify: false)
        syncEdgePresentation()
    }

    /// Keep the resting anchor independent from the temporary inward shift of the expanded disk.
    /// Window frames are integral in points; snapping here keeps center/edge assertions stable
    /// on odd-height visible areas and 1x/2x displays instead of drifting by half a point.
    nonisolated static func alignedOrigin(_ value: CGFloat, lower: CGFloat, upper: CGFloat) -> CGFloat {
        let low = lower.rounded(.up)
        let high = upper.rounded(.down)
        guard low <= high else { return low }
        return min(max(value.rounded(), low), high)
    }

    nonisolated static func frame(center: CGPoint, diameter: CGFloat, within area: CGRect) -> CGRect {
        let x = alignedOrigin(center.x - diameter / 2, lower: area.minX, upper: area.maxX - diameter)
        let y = alignedOrigin(center.y - diameter / 2, lower: area.minY, upper: area.maxY - diameter)
        return CGRect(x: x, y: y, width: diameter, height: diameter)
    }

    private func screen(at point: CGPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
    }

    private var savedAnchor: CGPoint? {
        guard let raw = defaults.string(forKey: Self.positionKey) else { return nil }
        let point = NSPointFromString(raw)
        return NSScreen.screens.contains { $0.frame.contains(point) } ? point : nil
    }

    @objc private func screenChanged() {
        guard isVisible, !dragging else { return }
        // A fallback position on the remaining screen must not replace the user's anchor.
        if let savedAnchor { anchor = savedAnchor }
        expandedCenter = nil
        layout()
        if !expanded { startEdgeHideWatcher() }
    }

    /// Leaving Muster for another app should put the ring away; the hub stays.
    @objc private func applicationActivated(_ notification: Notification) {
        guard isVisible else { return }
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        handleOutsideDismiss()
    }

    @objc private func menuTrackingBegan() {
        menuTracking = true
        pendingCollapse?.cancel()
        selectionTask?.cancel()
        selectionTask = nil
        expandTask?.cancel()
    }

    @objc private func menuTrackingEnded() {
        menuTracking = false
        guard !pinned, expanded, !temporaryActive,
              panel?.frame.contains(pointerLocation()) != true,
              flyout?.frame.contains(pointerLocation()) != true else { return }
        pendingCollapse = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self, !self.menuTracking, !self.pinned,
                  self.panel?.frame.contains(self.pointerLocation()) != true,
                  self.flyout?.frame.contains(self.pointerLocation()) != true else { return }
            self.collapse()
        }
    }

    /// 只有熊猫紧贴左右屏幕边缘才算贴边；其余位置保持原样。
    nonisolated static func edge(anchor: CGPoint, hub: CGFloat = ProjectWheelController.hubSize,
                                 in area: CGRect, tolerance: CGFloat = 1) -> WheelEdgeSide? {
        if anchor.x - hub / 2 - area.minX <= tolerance { return .left }
        if area.maxX - (anchor.x + hub / 2) <= tolerance { return .right }
        return nil
    }

    /// 贴边入口贴着屏幕边缘，高度与锚点对齐并限制在可用区域内，不改写熊猫的锚点。
    nonisolated static func edgeEntryFrame(anchor: CGPoint, size: CGSize, side: WheelEdgeSide, within area: CGRect) -> CGRect {
        let y = alignedOrigin(anchor.y - size.height / 2, lower: area.minY, upper: area.maxY - size.height)
        let x = side == .left ? area.minX.rounded(.up) : (area.maxX - size.width).rounded(.down)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    private func edgeSide(in area: CGRect) -> WheelEdgeSide? {
        guard preferences.edgeAutoHide else { return nil }
        return Self.edge(anchor: anchor, in: area)
    }

    private var adjacentEdge: WheelEdgeSide? {
        guard preferences.edgeAutoHide, let area = screen(at: anchor)?.visibleFrame else { return nil }
        return Self.edge(anchor: anchor, in: area)
    }

    private func layout() {
        guard let screen = screen(at: anchor) else { return }
        let area = screen.visibleFrame
        let resting = Self.frame(center: anchor, diameter: Self.hubSize, within: area)
        anchor = CGPoint(x: resting.midX, y: resting.midY)
        let side = edgeSide(in: area)
        if side == nil || expanded || pinned || dragging || press != nil { edgeHidden = false }
        let frame: CGRect
        if expanded {
            let expandedFrame = Self.frame(center: expandedCenter ?? anchor, diameter: Self.diameter, within: area)
            expandedCenter = CGPoint(x: expandedFrame.midX, y: expandedFrame.midY)
            frame = expandedFrame
        } else {
            expandedCenter = nil
            hoverBeforeResize = nil
            frame = edgeHidden
                ? Self.edgeEntryFrame(anchor: anchor, size: Self.edgeEntrySize, side: side ?? .left, within: area)
                : resting
        }
        if let panel, panel.isVisible, panel.frame.size != frame.size {
            // Commit the new frame and the centered content together.
            panel.disableScreenUpdatesUntilFlush()
            panel.setFrame(frame, display: false, animate: false)
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.display()
        } else {
            panel?.setFrame(frame, display: true)
        }
        positionFlyout()
    }

    /// Hovering only expands after a short dwell, so passing over the hub is harmless.
    func hoverHub(_ inside: Bool) {
        expandTask?.cancel()
        expandTask = nil
        pointerInside = inside
        if suppressReopenUntilPointerExit {
            if !inside { checkSuppressionReleased() }
            return
        }
        guard inside, isVisible, !expanded, press == nil else {
            if !inside { startEdgeHideWatcher() }
            return
        }
        hoverModule(nil)
        expandTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(135))
            guard !Task.isCancelled, let self, !self.suppressReopenUntilPointerExit else { return }
            self.enteredHub()
        }
    }

    func enteredHub(at point: CGPoint? = nil, preview: Bool = true) {
        expandTask?.cancel()
        pendingCollapse?.cancel()
        cancelEdgeEntryHover()
        edgeHideTask?.cancel()
        guard isVisible, !expanded, press == nil else { return }
        suppressReopenUntilPointerExit = false
        let pointer = point ?? pointerLocation()
        pointerInside = true
        expanded = true
        layout()
        if preview { startPreviewEscapeWatcher() }
        // Prevent a stationary click from changing its target when the wheel shifts inward.
        if let center = expandedCenter,
           hypot(pointer.x - anchor.x, pointer.y - anchor.y) <= Self.hubSize / 2,
           hypot(pointer.x - center.x, pointer.y - center.y) > Self.hubSize / 2 {
            hoverBeforeResize = pointer
        }
    }

    private func startPreviewEscapeWatcher() {
        guard isVisible, expanded, !pinned, !temporaryActive, activeEscapeWatcher == nil else { return }
        let watcher = escapeWatcher
        if watcher.start({ [weak self] in self?.handleEscape() }) {
            activeEscapeWatcher = watcher
        }
    }

    private func stopPreviewEscapeWatcher() {
        activeEscapeWatcher?.stop()
        activeEscapeWatcher = nil
    }

    func toggleExpanded() {
        suppressReopenUntilPointerExit = false
        if pinned { collapse(); return }
        guard isVisible, let panel else { return }
        enteredHub(preview: false)
        pendingCollapse?.cancel()
        pinned = true
        stopPreviewEscapeWatcher()
        presentation.makeKey(panel)
    }

    private func releasePin() {
        guard pinned else { return }
        pinned = false
        if let panel, panel.isKeyWindow {
            presentation.hide(panel)
            presentation.show(panel)
        }
    }

    func track(_ inside: Bool) {
        pendingCollapse?.cancel()
        pointerInside = inside
        let mouse = pointerLocation()
        if suppressReopenUntilPointerExit, !inside { checkSuppressionReleased() }
        if inside && flyout?.frame.contains(mouse) == true { hoverModule(nil) }
        if !inside, panel?.frame.contains(mouse) != true { hoverBeforeResize = nil }
        if !inside, !expanded, !pinned { startEdgeHideWatcher() }
        guard !inside, expanded, !pinned, !menuTracking else { return }
        let towardList = flyout.flatMap { popup in lastModulePoint.map {
            Self.headsTowardFlyout(from: $0, to: mouse, frame: popup.frame)
        } } ?? false
        pendingCollapse = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(towardList ? 400 : 200))
            guard !Task.isCancelled, let self, self.press == nil,
                  self.panel?.frame.contains(self.pointerLocation()) == false,
                  self.flyout?.frame.contains(self.pointerLocation()) != true else { return }
            self.collapse()
        }
    }

    func collapse() {
        stopPreviewEscapeWatcher()
        releasePin()
        resetModule()
        expandTask?.cancel()
        pendingCollapse?.cancel()
        selectionTask?.cancel()
        selectionTask = nil
        hoverBeforeResize = nil
        aimDeadline = nil
        closestDistance = .infinity
        keyboardRow = nil
        keyboardModule = nil
        hoveredModule = nil
        expanded = false
        layout()
        startEdgeHideWatcher()
    }

    func dragChanged() {
        let mouse = pointerLocation()
        if press == nil, let frame = panel?.frame { press = (mouse, CGPoint(x: frame.midX, y: frame.midY)) }
        guard let press else { return }
        let dx = mouse.x - press.mouse.x, dy = mouse.y - press.mouse.y
        guard dragging || hypot(dx, dy) >= 4 else { return }
        if !dragging { releasePin(); resetModule(); expandTask?.cancel(); edgeHideTask?.cancel() }
        dragging = true
        expanded = false
        anchor = CGPoint(x: press.center.x + dx, y: press.center.y + dy)
        layout()
    }

    func dragEnded() {
        press = nil
        if dragging {
            dragging = false
            if !temporaryActive { defaults.set(NSStringFromPoint(anchor), forKey: Self.positionKey) }
            if !expanded { startEdgeHideWatcher() }
        } else {
            // A click is a deterministic expand/collapse, independent of hover.
            toggleExpanded()
        }
    }

    // MARK: 贴边自动隐藏

    /// 指针进入贴边入口：停留后才恢复熊猫；沿边快速掠过、双屏边界穿越或拖动其他对象经过不触发。
    func hoverEdgeEntry(_ inside: Bool, at local: CGPoint? = nil, now time: Date? = nil) {
        if !inside {
            cancelEdgeEntryHover()
            pointerInside = false
            return
        }
        guard isVisible, edgeHidden, !pointerButtonsPressed() else {
            cancelEdgeEntryHover()
            return
        }
        if suppressReopenUntilPointerExit {
            checkSuppressionReleased()
            if suppressReopenUntilPointerExit { return }
        }
        let timestamp = time ?? now()
        let point = local ?? CGPoint(x: ProjectWheelController.edgeEntrySize.width / 2,
                                     y: ProjectWheelController.edgeEntrySize.height / 2)
        if let last = edgeEntryLastTime, let lastPoint = edgeEntryLastPoint {
            let dt = timestamp.timeIntervalSince(last)
            let dx = point.x - lastPoint.x, dy = point.y - lastPoint.y
            if dt > 0.001, hypot(dx, dy) / dt > 600 {
                edgeRevealTask?.cancel()
                edgeRevealTask = nil
            }
            let inward = adjacentEdge == .right ? -dx : dx
            edgeEntryInwardAccumulated += inward
            if edgeEntryInwardAccumulated >= 5 {
                cancelEdgeEntryHover()
                revealFromEdge()
                if edgeHidden == false {
                    enteredHub(at: screenPoint(point))
                }
                return
            }
        } else {
            edgeEntryInwardAccumulated = 0
        }
        edgeEntryLastPoint = point
        edgeEntryLastTime = timestamp
        pointerInside = true
        edgeRevealTask?.cancel()
        edgeRevealTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.revealFromEdge()
        }
    }

    private func cancelEdgeEntryHover() {
        edgeRevealTask?.cancel()
        edgeRevealTask = nil
        edgeEntryLastPoint = nil
        edgeEntryLastTime = nil
        edgeEntryInwardAccumulated = 0
    }

    func revealFromEdge() {
        cancelEdgeEntryHover()
        guard isVisible, edgeHidden, !expanded, press == nil else { return }
        if suppressReopenUntilPointerExit {
            checkSuppressionReleased()
            if suppressReopenUntilPointerExit { return }
        }
        pointerInside = true
        edgeHidden = false
        layout()
        startEdgeHideWatcher()
    }

    func edgeDragChanged() {
        cancelEdgeEntryHover()
        suppressReopenUntilPointerExit = false
        if edgeHidden {
            edgeHidden = false
            layout()
        }
        dragChanged()
    }

    /// 只在贴边、收起、且指针离开后收起为入口；展开、固定、拖动和指向列表时不会隐藏。
    private func startEdgeHideWatcher() {
        edgeHideTask?.cancel()
        edgeHideTask = nil
        guard isVisible, !edgeHidden, preferences.edgeAutoHide, adjacentEdge != nil else { return }
        edgeHideTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, let self else { return }
                guard self.isVisible else { return }
                guard self.preferences.edgeAutoHide, self.adjacentEdge != nil else {
                    if self.edgeHidden { self.edgeHidden = false; self.layout() }
                    return
                }
                if self.expanded || self.pinned || self.dragging || self.press != nil
                    || self.pointerInFlyout || self.activeModule != nil { return }
                let mouse = self.pointerLocation()
                if self.panel?.frame.contains(mouse) == true || self.flyout?.frame.contains(mouse) == true { continue }
                self.pointerInside = false
                self.edgeHidden = true
                self.layout()
                return
            }
        }
    }

    private func syncEdgePresentation() {
        edgeRevealTask?.cancel()
        guard preferences.edgeAutoHide, adjacentEdge != nil, !expanded, !pinned, !dragging, press == nil else {
            startEdgeHideWatcher()
            return
        }
        if let frame = panel?.frame, frame.contains(pointerLocation()) {
            startEdgeHideWatcher()
        } else {
            pointerInside = false
            edgeHidden = true
            layout()
        }
    }

    // MARK: 取消、Esc 与键盘操作

    private func checkSuppressionReleased() {
        guard suppressReopenUntilPointerExit else { return }
        let mouse = pointerLocation()
        if panel?.frame.contains(mouse) != true && flyout?.frame.contains(mouse) != true {
            suppressReopenUntilPointerExit = false
        }
    }

    /// 取消所有待定的悬停切换、展开、收起与临时快捷键释放动作。
    func cancelPendingInteractions() {
        expandTask?.cancel(); expandTask = nil
        selectionTask?.cancel(); selectionTask = nil
        pendingCollapse?.cancel(); pendingCollapse = nil
        cancelEdgeEntryHover()
        edgeHideTask?.cancel(); edgeHideTask = nil
        hoverBeforeResize = nil
        aimDeadline = nil
        closestDistance = .infinity
        hoveredModule = nil
        keyboardRow = nil
        keyboardModule = nil
        summonCancelled = true
    }

    func handleEscape() {
        cancelPendingInteractions()
        if temporaryActive {
            dismissTemporary()
            return
        }
        let mouse = pointerLocation()
        let pointerOnPanel = panel?.frame.contains(mouse) == true
        if expanded || pinned || activeModule != nil { collapse() }
        suppressReopenUntilPointerExit = pointerOnPanel
    }

    func handleOutsideDismiss() {
        cancelPendingInteractions()
        if temporaryActive {
            dismissTemporary()
            return
        }
        let mouse = pointerLocation()
        let pointerOnPanel = panel?.frame.contains(mouse) == true
        if expanded || pinned || activeModule != nil { collapse() }
        suppressReopenUntilPointerExit = pointerOnPanel
    }

    /// 方向键对应四模块；进入列表后上下选项、Return 确认、Esc 取消。
    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard isVisible, event.type == .keyDown else { return false }
        if event.keyCode == 53 {
            handleEscape()
            return true
        }
        guard temporaryActive || pinned || activeModule != nil || keyboardModule != nil else { return false }
        switch event.keyCode {
        case 126, 124, 125, 123:
            if let active = activeModule, active != .chat {
                if event.keyCode == 126 || event.keyCode == 125 {
                    moveKeyboardRow(event.keyCode == 125 ? 1 : -1)
                    return true
                }
                switchKeyboardModule(step: event.keyCode == 124 ? 1 : -1)
                return true
            }
            let module: WheelModule = event.keyCode == 126 ? .projects
                : event.keyCode == 124 ? .websites
                : event.keyCode == 125 ? .clipboard : .chat
            selectKeyboardModule(module)
            return true
        case 36, 76:
            return confirmKeyboardSelection()
        default:
            return false
        }
    }

    func selectKeyboardModule(_ module: WheelModule) {
        guard isVisible, preferences.modules.contains(module) else { return }
        suppressReopenUntilPointerExit = false
        cancelPendingInteractions()
        keyboardModule = module
        if !expanded, press == nil { enteredHub(at: pointerLocation()) }
        hoveredModule = module
        if module == .chat {
            activeModule = nil
            closeFlyout()
            keyboardRow = nil
            return
        }
        activateModule(module, at: pointerLocation())
        keyboardRow = 0
        keyboardModule = module
        hoveredModule = module
    }

    private func switchKeyboardModule(step: Int) {
        let modules = WheelModule.allCases.filter { preferences.modules.contains($0) }
        guard !modules.isEmpty else { return }
        let current = activeModule.flatMap { modules.firstIndex(of: $0) } ?? 0
        let next = (current + step + modules.count) % modules.count
        selectKeyboardModule(modules[next])
    }

    func moveKeyboardRow(_ delta: Int) {
        guard let module = activeModule else { return }
        let rows = WheelFlyoutModel.rows(module: module, wheel: self, preferences: preferences)
        guard !rows.isEmpty else { keyboardRow = nil; return }
        let current = keyboardRow ?? (delta > 0 ? -1 : rows.count)
        keyboardRow = min(max(current + delta, 0), rows.count - 1)
    }

    @discardableResult
    func confirmKeyboardSelection() -> Bool {
        if let module = activeModule {
            let rows = WheelFlyoutModel.rows(module: module, wheel: self, preferences: preferences)
            guard !rows.isEmpty else { return true }
            let index = keyboardRow ?? 0
            guard rows.indices.contains(index), let action = rows[index].action else { return true }
            action()
            return true
        }
        if let module = keyboardModule ?? hoveredModule {
            if module == .chat {
                openPage(.chat)
                return true
            }
            selectKeyboardModule(module)
            return true
        }
        return false
    }

    // MARK: 临时唤起

    /// 临时唤起时把轮盘避边放在指针所在屏幕，不改写默认停靠位置。
    nonisolated static func temporaryAnchor(pointer: CGPoint, in area: CGRect,
                                            diameter: CGFloat = ProjectWheelController.diameter) -> CGPoint {
        let inset = diameter / 2 + 6
        let lowerX = area.minX + inset, upperX = area.maxX - inset
        let lowerY = area.minY + inset, upperY = area.maxY - inset
        let x = lowerX <= upperX ? min(max(pointer.x, lowerX), upperX) : area.midX
        let y = lowerY <= upperY ? min(max(pointer.y, lowerY), upperY) : area.midY
        return CGPoint(x: x, y: y)
    }

    func beginTemporarySummon(at pointer: CGPoint? = nil, now time: Date? = nil) {
        guard !temporaryActive else { return }
        let pointer = pointer ?? pointerLocation()
        let timestamp = time ?? now()
        guard let screen = screen(at: pointer) else { return }
        let tempAnchor = Self.temporaryAnchor(pointer: pointer, in: screen.visibleFrame)
        let original = (anchor, isVisible, expanded, pinned)
        suppressReopenUntilPointerExit = false
        stopPreviewEscapeWatcher()
        cancelPendingInteractions()
        keyboardRow = nil
        keyboardModule = nil
        if !isVisible { toggle() }
        guard isVisible, let panel else { return }
        temporaryOriginal = original
        temporaryActive = true
        summonHeld = true
        summonCancelled = false
        summonExecuted = false
        summonStartedAt = timestamp
        summonStartPointer = pointer
        anchor = tempAnchor
        expanded = true
        pinned = false
        edgeHidden = false
        layout()
        presentation.makeKey(panel)
        hoveredModule = nil
        updateTemporaryPointer(at: pointer)
    }

    /// 列表行在屏幕坐标中的实际矩形（与 WheelFlyout 的 4pt 内边距、23pt 标题、1pt 分隔线一致）。
    nonisolated static func flyoutRowFrame(in flyout: CGRect, index: Int, rowHeight: CGFloat) -> CGRect {
        let topOffset = 4 + 23 + 1 + CGFloat(index) * rowHeight
        return CGRect(x: flyout.minX + 4, y: flyout.maxY - topOffset - rowHeight,
                      width: max(0, flyout.width - 8), height: rowHeight)
    }

    /// 只有指针落在具体可执行行内才返回该行；标题、间隙、中心与空白返回 nil。
    func rowHit(at point: CGPoint, module: WheelModule) -> (index: Int, action: () -> Void)? {
        guard let frame = flyout?.frame else { return nil }
        let rows = WheelFlyoutModel.rows(module: module, wheel: self, preferences: preferences)
        guard !rows.isEmpty else { return nil }
        let height = rowHeight()
        for index in rows.indices {
            guard Self.flyoutRowFrame(in: frame, index: index, rowHeight: height).contains(point),
                  let action = rows[index].action else { continue }
            return (index, action)
        }
        return nil
    }

    private func updatePointerRow(at pointer: CGPoint, module: WheelModule) {
        if let hit = rowHit(at: pointer, module: module) {
            if pointerRow != hit.index { pointerRow = hit.index }
        } else if pointerRow != nil {
            pointerRow = nil
        }
    }

    func updateTemporaryPointer(at point: CGPoint? = nil) {
        guard temporaryActive else { return }
        let pointer = point ?? pointerLocation()
        lastModulePoint = pointer
        pointerInside = panel?.frame.contains(pointer) == true
        guard expanded, let disk = panel?.frame else { hoveredModule = nil; pointerRow = nil; return }
        // 已打开的列表（含标题/空隙）：保持列表，只有落在具体行才高亮对应行。
        if let module = activeModule, let frame = flyout?.frame, frame.insetBy(dx: -2, dy: -2).contains(pointer) {
            updatePointerRow(at: pointer, module: module)
            if hoveredModule != module { hoveredModule = module }
            return
        }
        // 指针在盘面或隐形通道内：保持当前列表，不清空、不默认执行。
        if let module = activeModule, module != .chat, let frame = flyout?.frame,
           disk.contains(pointer) || Self.corridorContains(pointer, anchor: CGPoint(x: disk.midX, y: disk.midY),
               angle: module.sector.angle, flyout: frame) {
            updatePointerRow(at: pointer, module: module)
            if hoveredModule != module { hoveredModule = module }
            return
        }
        let sector = module(atScreenPoint: pointer, includeTolerance: true)
        if let module = sector, preferences.modules.contains(module) {
            if module == .chat {
                if activeModule != nil {
                    closeFlyout()
                    activeModule = nil
                }
                pointerRow = nil
                hoveredModule = .chat
                return
            }
            if activeModule != module {
                closeFlyout()
                activeModule = nil
                activateModule(module, at: pointer)
            }
            hoveredModule = module
            updatePointerRow(at: pointer, module: module)
            return
        }
        // 中心、空白或扇区间隙：只取消高亮，不默认执行任何行。
        if hoveredModule != nil { hoveredModule = nil }
        if pointerRow != nil { pointerRow = nil }
    }

    func endTemporarySummon(pointer point: CGPoint? = nil, now time: Date? = nil) {
        guard temporaryActive, summonHeld else { return }
        summonHeld = false
        let pointer = point ?? pointerLocation()
        let timestamp = time ?? now()
        let started = summonStartedAt ?? timestamp
        let duration = timestamp.timeIntervalSince(started)
        let moved = hypot(pointer.x - summonStartPointer.x, pointer.y - summonStartPointer.y)
        if summonCancelled { return }
        if duration < 0.35 && moved < 8 {
            // 短按：保持展开等待点击或键盘选择。
            updateTemporaryPointer(at: pointer)
            return
        }
        updateTemporaryPointer(at: pointer)
        // 长按松开只执行指针落在的具体可执行行一次；扇区、标题、间隙、中心、空白都不默认执行首行。
        if let module = activeModule, let hit = rowHit(at: pointer, module: module), !summonExecuted {
            summonExecuted = true
            hit.action()
            return
        }
        if module(atScreenPoint: pointer, includeTolerance: false) == .chat, !summonExecuted {
            summonExecuted = true
            openPage(.chat)
            return
        }
    }

    /// 结束临时态，恢复唤起前的停靠位置、展开与固定状态；不改写偏好。
    func dismissTemporary() {
        guard temporaryActive else { return }
        let original = temporaryOriginal
        temporaryActive = false
        summonHeld = false
        summonCancelled = false
        summonStartedAt = nil
        temporaryOriginal = nil
        keyboardRow = nil
        keyboardModule = nil
        hoveredModule = nil
        suppressReopenUntilPointerExit = false
        expandTask?.cancel(); expandTask = nil
        selectionTask?.cancel(); selectionTask = nil
        pendingCollapse?.cancel(); pendingCollapse = nil
        guard let original else { return }
        if original.visible {
            anchor = original.anchor
            expanded = original.expanded
            pinned = original.pinned
            edgeHidden = false
            layout()
            if original.pinned, let panel {
                presentation.makeKey(panel)
            } else {
                startEdgeHideWatcher()
                if original.expanded { startPreviewEscapeWatcher() }
            }
        } else if isVisible {
            toggle()
        }
    }

    private func module(atScreenPoint point: CGPoint, includeTolerance: Bool) -> WheelModule? {
        guard expanded, let frame = panel?.frame else { return nil }
        let local = CGPoint(x: point.x - frame.minX, y: frame.maxY - point.y)
        let slots = WheelModule.allCases
        guard let slot = WheelSector.index(at: local, count: slots.count,
            outerTolerance: includeTolerance ? WheelSector.outerTolerance : 0,
            hysteresisDegrees: 0) else { return nil }
        guard slots.indices.contains(slot), preferences.modules.contains(slots[slot]) else { return nil }
        return slots[slot]
    }

    private func finishTemporarySuccess() {
        if temporaryActive && !summonHeld { dismissTemporary() }
    }

    // MARK: 熊猫状态反馈

    private func refreshPanda(sessions: [Session]? = nil, pending: Int? = nil, notify: Bool = true) {
        guard screenActive else { return }
        let live = sessions ?? projects?.library.live ?? []
        let count = pending ?? projects?.library.pendingCount ?? 0
        let transition = panda.update(sessions: live, pending: count, now: Date())
        if notify, isVisible {
            if transition.startedWork { liftRequest = UUID() }
            if transition.finishedWork { blinkRequest = UUID() }
        }
        schedulePandaDeadline()
    }

    /// shortcut: 受管会话没有可靠的执行失败信号（transcript 只解码 ID、目录和时间），
    /// 因此只有显式确证（或后续接入可靠信号）时才会摇头。
    func noteExecutionFailure() {
        guard screenActive else { return }
        let transition = panda.confirmFailure(now: Date())
        if transition.failed, isVisible { shakeRequest = UUID() }
        schedulePandaDeadline()
    }

    private func schedulePandaDeadline() {
        pandaTask?.cancel()
        pandaTask = nil
        guard isVisible, screenActive, let deadline = panda.nextDeadline else { return }
        let interval = max(0, deadline.timeIntervalSinceNow)
        pandaTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(interval * 1000)))
            guard !Task.isCancelled else { return }
            self?.refreshPanda(notify: false)
        }
    }

    func setScreenActive(_ active: Bool) {
        guard screenActive != active else { return }
        screenActive = active
        if active {
            refreshPanda(notify: true)
            if isVisible { layout(); startEdgeHideWatcher() }
        } else {
            pandaTask?.cancel(); pandaTask = nil
            edgeRevealTask?.cancel(); edgeHideTask?.cancel()
            expandTask?.cancel()
        }
    }

    @objc private func screenDidSleep() { setScreenActive(false) }
    @objc private func screenDidWake() { setScreenActive(true) }

    func resetPosition() {
        defaults.removeObject(forKey: Self.positionKey)
        guard let screen = screen(at: pointerLocation()) else { return }
        anchor = CGPoint(x: screen.visibleFrame.maxX - 60, y: screen.visibleFrame.midY)
        collapse()
    }

    func open(_ entry: WheelProject) {
        open(entry, bundleID: preferences.projectOpener)
    }

    /// 按指定应用打开项目（右键菜单）；应用缺失时沿用系统默认打开并提示。
    func open(_ entry: WheelProject, bundleID: String) {
        collapse()
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: entry.id, isDirectory: &directory), directory.boolValue else {
            showNotice(L10n.t("Project folder unavailable: %@", entry.id)); return
        }
        openURL(URL(fileURLWithPath: entry.id, isDirectory: true),
                bundleID: bundleID,
                missingApp: L10n.t("The selected project app is not installed. Opened with the system default."))
    }

    func removeQuickProject(_ entry: WheelProject) {
        projects?.removeFromWheel(entry.id)
    }

    /// 固定后在列表内拖动排序，沿用现有项目顺序与网站顺序存储，保留别名和项目数据。
    func moveEntry(module: WheelModule, from: Int, to: Int) {
        switch module {
        case .projects:
            let entries = Array(visibleEntries)
            guard entries.indices.contains(from), entries.indices.contains(to), from != to else { return }
            preferences.moveProject(entries[from].id, to: entries[to].id)
        case .websites:
            let urls = preferences.websites
            guard urls.indices.contains(from), urls.indices.contains(to), from != to else { return }
            preferences.moveWebsite(urls[from], to: urls[to])
        default:
            break
        }
    }

    private func resetModule() {
        hoverModule(nil)
        activeModule = nil
        keyboardRow = nil
        closeFlyout()
    }

    private func closeFlyout() {
        preferences.endClipSelection()
        pointerInFlyout = false
        lastModulePoint = nil
        flyoutPlacementPointer = nil
        if let flyout { presentation.hide(flyout) }
        flyout?.contentView = nil
        flyout = nil
        keyboardRow = nil
        pointerRow = nil
    }

    // Project the pointer's motion onto the near edge of the actual popup, including when it flips at a screen edge.
    static func headsTowardFlyout(from start: CGPoint, to end: CGPoint, frame: CGRect) -> Bool {
        let dx = end.x - start.x, dy = end.y - start.y
        if dx != 0 {
            let edge = dx > 0 ? frame.minX : frame.maxX
            let t = (edge - start.x) / dx
            if t > 0, (frame.minY...frame.maxY).contains(start.y + t * dy) { return true }
        }
        if dy != 0 {
            let edge = dy > 0 ? frame.minY : frame.maxY
            let t = (edge - start.y) / dy
            if t > 0, (frame.minX...frame.maxX).contains(start.x + t * dx) { return true }
        }
        return false
    }

    // Resizing a wheel at a screen edge can put a sector under a stationary pointer.
    private func stillOverOriginalHub(_ mouse: CGPoint) -> Bool {
        guard let point = hoverBeforeResize else { return false }
        if hypot(mouse.x - point.x, mouse.y - point.y) <= 4 { return true }
        hoverBeforeResize = nil
        return false
    }

    // SwiftUI's ring is flipped relative to the AppKit screen. Use the same event for
    // sector hit testing and the stationary pointer check, even if the cursor has moved.
    func screenPoint(_ local: CGPoint) -> CGPoint {
        guard let frame = panel?.frame else { return pointerLocation() }
        return CGPoint(x: frame.minX + local.x, y: frame.maxY - local.y)
    }

    func tapRing(_ module: WheelModule?, at mouse: CGPoint) {
        guard expanded else { return }
        suppressReopenUntilPointerExit = false
        if stillOverOriginalHub(mouse) { toggleExpanded() }
        else if let module { activateModule(module, at: mouse) }
        else if preferences.modules.isEmpty { openConfiguration() }
    }

    func hoverModule(_ module: WheelModule?, at point: CGPoint? = nil) {
        let mouse = point ?? pointerLocation()
        if module != nil && stillOverOriginalHub(mouse) { return }
        if hoveredModule != module {
            hoveredModule = module
            closestDistance = .infinity
            aimDeadline = nil
            selectionTask?.cancel()
            selectionTask = nil
        }
        if menuTracking { return }
        if temporaryActive && summonHeld {
            updateTemporaryPointer(at: mouse)
            return
        }
        if module == nil {
            keyboardRow = nil
            keyboardModule = nil
            return
        }
        // 鼠标移动接管高亮时，退出键盘行选择。
        keyboardRow = nil
        keyboardModule = nil
        let previous = lastModulePoint
        lastModulePoint = mouse
        guard expanded, let module, module != .chat, module != activeModule else { return }
        // Extend only on net progress toward the actual list frame; a corridor from the
        // active sector to the list keeps it across gaps, other sectors and slight backtracking.
        let clock = hoverClock()
        if let frame = flyout?.frame {
            let distance = Self.distanceToRect(mouse, frame)
            let diskCenter = panel.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) } ?? anchor
            let corridorAngle = (activeModule ?? module).sector.angle
            let corridor = Self.corridorContains(mouse, anchor: diskCenter, angle: corridorAngle, flyout: frame)
            let heading = previous.map { Self.headsTowardFlyout(from: $0, to: mouse, frame: frame) } ?? false
            if heading || corridor, distance <= closestDistance - 1 {
                closestDistance = distance
                aimDeadline = clock + .milliseconds(210)
            }
        }
        guard selectionTask == nil else { return }
        let deadline = clock + .milliseconds(activeModule == nil ? 90 : 140)
        let sleep = hoverSleep
        selectionTask = Task { [weak self] in
            var next = deadline
            do {
                repeat {
                    try await sleep(next)
                    guard let self, let later = self.aimDeadline, later > self.hoverClock() else { break }
                    next = later
                } while true
            } catch { return }
            guard !Task.isCancelled, let self, self.hoveredModule == module, self.expanded, !self.menuTracking else { return }
            self.selectionTask = nil
            guard self.flyout?.frame.contains(self.pointerLocation()) != true else { return }
            guard !(self.temporaryActive && self.summonHeld) else { return }
            self.activateModule(module, at: self.lastModulePoint ?? mouse)
        }
    }

    func activateModule(_ module: WheelModule, at point: CGPoint? = nil) {
        let point = point ?? pointerLocation()
        guard expanded, preferences.modules.contains(module), activeModule != module else { return }
        suppressReopenUntilPointerExit = false
        selectionTask?.cancel()
        selectionTask = nil
        hoverBeforeResize = nil
        if module == .chat {
            openPage(.chat)
            return
        }
        closeFlyout()
        if module == .clipboard { preferences.beginClipSelection() }
        lastModulePoint = point
        flyoutPlacementPointer = point
        if hoveredModule != module { hoveredModule = module }
        activeModule = module
        keyboardRow = nil
        let popup = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        popup.identifier = MusterWindowID.wheelFlyout
        popup.isReleasedWhenClosed = false
        popup.backgroundColor = .clear
        popup.isOpaque = false
        popup.hasShadow = true
        popup.level = .floating
        popup.acceptsMouseMovedEvents = true
        popup.hidesOnDeactivate = false
        popup.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = WheelHostingView(rootView: WheelFlyout(wheel: self, preferences: preferences, module: module))
        host.sizingOptions = []
        popup.contentView = host
        flyout = popup
        positionFlyout()
        presentation.show(popup)
    }

    func positionFlyout() {
        guard let flyout, let module = activeModule, let disk = panel?.frame,
              let area = screen(at: anchor)?.visibleFrame else { return }
        let size = WheelFlyout(wheel: self, preferences: preferences, module: module).popupSize
        guard size.width > 0, size.height > 0 else { return }
        let angle = module.sector.angle
        flyout.setFrame(Self.flyoutFrame(disk: disk, size: size, area: area, angle: angle,
                                        pointer: flyoutPlacementPointer), display: true)
    }

    /// 列表优先沿原方向；原方向放不下时在可用且不越界的候选中结合列表长度、
    /// 指针到列表首末行的距离和可用区域选择邻侧或反向；展示后锚点固定避免跳位。
    static func flyoutFrame(disk: CGRect, size: CGSize, area: CGRect, angle: CGFloat,
                            pointer: CGPoint? = nil) -> CGRect {
        // SwiftUI angles increase clockwise; screen coordinates increase upwards.
        let dx = cos(angle), dy = -sin(angle)
        let anchor = CGPoint(x: disk.midX + dx * disk.width / 2, y: disk.midY + dy * disk.height / 2)
        let x = max(area.minX, min(anchor.x - size.width / 2, area.maxX - size.width))
        let y = max(area.minY, min(anchor.y - size.height / 2, area.maxY - size.height))
        let sides: [(dot: CGFloat, order: Int, frame: CGRect)] = [
            (dx, 0, CGRect(origin: CGPoint(x: disk.maxX, y: y), size: size)),
            (-dx, 1, CGRect(origin: CGPoint(x: disk.minX - size.width, y: y), size: size)),
            (dy, 2, CGRect(origin: CGPoint(x: x, y: disk.maxY), size: size)),
            (-dy, 3, CGRect(origin: CGPoint(x: x, y: disk.minY - size.height), size: size))
        ]
        let ordered = sides.sorted { lhs, rhs in
            lhs.dot == rhs.dot ? lhs.order < rhs.order : lhs.dot > rhs.dot
        }
        if let primary = ordered.first, area.contains(primary.frame) { return primary.frame }
        let fitting = ordered.filter { area.contains($0.frame) }
        if let pointer, Self.distanceToRect(pointer, disk) <= 90,
           let best = fitting.min(by: { distanceToRect(pointer, $0.frame) < distanceToRect(pointer, $1.frame) }) {
            return best.frame
        }
        if let first = fitting.first { return first.frame }
        // 连完整列表都放不下时，优先保留可用面积最大的方向，再夹回可用区域。
        let fallback = ordered.max { lhs, rhs in
            let left = intersectionArea(lhs.frame, area), right = intersectionArea(rhs.frame, area)
            return left == right ? lhs.dot < rhs.dot : left < right
        }?.frame ?? CGRect(origin: CGPoint(x: x, y: y), size: size)
        let clamped = CGRect(x: max(area.minX, min(fallback.minX, area.maxX - size.width)),
                             y: max(area.minY, min(fallback.minY, area.maxY - size.height)),
                             width: size.width, height: size.height)
        let frame = CGRect(x: clamped.minX.rounded(), y: clamped.minY.rounded(), width: size.width, height: size.height)
        return frame
    }

    private static func intersectionArea(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let overlap = lhs.intersection(rhs)
        return overlap.isNull ? 0 : overlap.width * overlap.height
    }

    /// 成功/失败提示就近贴在轮盘旁，放不下时换到另一侧并夹回可用屏幕。
    nonisolated static func noticeFrame(disk: CGRect, size: CGSize, area: CGRect, gap: CGFloat = 8) -> CGRect {
        let candidates = [
            CGPoint(x: disk.midX - size.width / 2, y: disk.minY - size.height - gap),
            CGPoint(x: disk.midX - size.width / 2, y: disk.maxY + gap),
            CGPoint(x: disk.maxX + gap, y: disk.midY - size.height / 2),
            CGPoint(x: disk.minX - size.width - gap, y: disk.midY - size.height / 2)
        ]
        for origin in candidates {
            let frame = CGRect(origin: origin, size: size)
            if area.contains(frame) { return frame }
        }
        let x = min(max(disk.midX - size.width / 2, area.minX), max(area.minX, area.maxX - size.width))
        let y = disk.minY - size.height - gap >= area.minY ? disk.minY - size.height - gap : disk.maxY + gap
        let clamped = CGRect(x: min(max(x, area.minX), max(area.minX, area.maxX - size.width)),
                             y: min(max(y, area.minY), max(area.minY, area.maxY - size.height)),
                             width: size.width, height: size.height)
        return CGRect(x: clamped.minX.rounded(), y: clamped.minY.rounded(), width: size.width, height: size.height)
    }

    nonisolated static func distanceToRect(_ point: CGPoint, _ frame: CGRect) -> CGFloat {
        hypot(max(frame.minX - point.x, 0, point.x - frame.maxX),
              max(frame.minY - point.y, 0, point.y - frame.maxY))
    }

    /// 从当前扇区外缘到列表实际 frame 的隐形通道；穿过空隙、相邻扇区或轻微回摆时保持列表。
    nonisolated static func corridorContains(_ point: CGPoint, anchor: CGPoint, angle: CGFloat, flyout: CGRect,
                                             radius: CGFloat = ProjectWheelController.diameter / 2,
                                             tolerance: CGFloat = 12) -> Bool {
        let turn = 2 * Double.pi
        let angle = angle.truncatingRemainder(dividingBy: turn)
        let hull = convexHull(sectorArcPoints(center: anchor, angle: angle, radius: radius + tolerance)
            + expandedRectPoints(flyout, margin: tolerance))
        return pointInConvexPolygon(point, hull)
    }

    private nonisolated static func sectorArcPoints(center: CGPoint, angle: Double, radius: CGFloat) -> [CGPoint] {
        let half = Double.pi / 4
        return (-2...2).map { step in
            let value = angle + Double(step) * half / 2
            return CGPoint(x: center.x + cos(value) * radius, y: center.y - sin(value) * radius)
        }
    }

    private nonisolated static func expandedRectPoints(_ rect: CGRect, margin: CGFloat) -> [CGPoint] {
        let expanded = rect.insetBy(dx: -margin, dy: -margin)
        return [CGPoint(x: expanded.minX, y: expanded.minY), CGPoint(x: expanded.maxX, y: expanded.minY),
                CGPoint(x: expanded.maxX, y: expanded.maxY), CGPoint(x: expanded.minX, y: expanded.maxY)]
    }

    private nonisolated static func convexHull(_ input: [CGPoint]) -> [CGPoint] {
        let points = input.sorted { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }
        guard points.count > 2 else { return points }
        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        var lower: [CGPoint] = []
        for point in points {
            while lower.count >= 2, cross(lower[lower.count - 2], lower[lower.count - 1], point) <= 0 { lower.removeLast() }
            lower.append(point)
        }
        var upper: [CGPoint] = []
        for point in points.reversed() {
            while upper.count >= 2, cross(upper[upper.count - 2], upper[upper.count - 1], point) <= 0 { upper.removeLast() }
            upper.append(point)
        }
        lower.removeLast(); upper.removeLast()
        return lower + upper
    }

    private nonisolated static func pointInConvexPolygon(_ point: CGPoint, _ polygon: [CGPoint]) -> Bool {
        guard polygon.count >= 3 else { return false }
        var seenPositive = false, seenNegative = false
        for index in polygon.indices {
            let a = polygon[index], b = polygon[(index + 1) % polygon.count]
            let cross = (b.x - a.x) * (point.y - a.y) - (b.y - a.y) * (point.x - a.x)
            if cross > 0.0001 { seenPositive = true }
            if cross < -0.0001 { seenNegative = true }
            if seenPositive && seenNegative { return false }
        }
        return true
    }

    func openConfiguration() {
        openPage(.wheel)
    }

    func openPage(_ page: PanelModel.ManagementPage, section: WheelSettingsSection? = nil) {
        collapse()
        onOpenPage?(page, section)
        if temporaryActive { dismissTemporary() }
    }

    func openWebsite(_ url: URL) {
        collapse()
        openURL(url, bundleID: preferences.websiteOpener,
                missingApp: L10n.t("The selected browser is not installed. Opened with the system default."))
    }

    private func openURL(_ url: URL, bundleID: String, missingApp: String) {
        let failure = url.isFileURL ? L10n.t("Could not open the project folder.") : L10n.t("Could not open the website.")
        guard !bundleID.isEmpty, let app = opener.applicationURL(bundleID) else {
            guard opener.openURL(url) else { showNotice(failure); return }
            blinkRequest = UUID()
            if !bundleID.isEmpty { showNotice(missingApp, isError: false) }
            finishTemporarySuccess()
            return
        }
        opener.openWithApplication(url, app) { [weak self] opened, reason in
            guard let self, self.isVisible else { return }
            if opened {
                self.blinkRequest = UUID()
                self.finishTemporarySuccess()
            } else {
                self.showNotice(reason ?? failure)
            }
        }
    }

    func copy(_ text: String) {
        finishCopy(preferences.copy(text))
    }

    func restoreClip(_ text: String) {
        finishCopy(preferences.restore(text))
    }

    private func finishCopy(_ success: Bool) {
        collapse()
        if success {
            blinkRequest = UUID()
            showNotice(L10n.t("Copied"), isError: false)
            finishTemporarySuccess()
        } else {
            showNotice(L10n.t("Copy failed. Reopen the list and try again."))
        }
    }

    private func showNotice(_ message: String, isError: Bool = true) {
        noticeIsError = isError
        if isError { shakeRequest = UUID() }
        notice = message
        noticeTask?.cancel()
        if let noticePanel { presentation.hide(noticePanel) }
        noticePanel = nil

        guard let disk = panel?.frame, let area = screen(at: anchor)?.visibleFrame else {
            scheduleNoticeClear(isError: isError)
            return
        }
        let width = min(max((message as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize)
        ]).width + 24, 160), 320)
        let size = CGSize(width: width, height: 44)
        let noticeFrame = Self.noticeFrame(disk: disk, size: size, area: area)

        let popup = NSPanel(contentRect: noticeFrame,
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        popup.identifier = MusterWindowID.wheelNotice
        popup.isReleasedWhenClosed = false
        popup.isOpaque = false
        popup.backgroundColor = .clear
        popup.hasShadow = true
        popup.level = .floating
        popup.hidesOnDeactivate = false
        popup.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: WheelNotice(message: message, isError: isError).frame(width: size.width, height: size.height))
        host.sizingOptions = []
        popup.contentView = host
        noticePanel = popup
        presentation.show(popup)
        scheduleNoticeClear(isError: isError)
    }

    private func scheduleNoticeClear(isError: Bool) {
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(isError ? 4 : 1))
            guard !Task.isCancelled else { return }
            self?.notice = nil
            if let panel = self?.noticePanel { self?.presentation.hide(panel) }
            self?.noticePanel = nil
        }
    }
}

struct WheelSector: Shape {
    static let outerTolerance: CGFloat = 4
    static let hysteresisDegrees: Double = 8

    /// SwiftUI local coordinates start at the top left; sector zero is centered at twelve o'clock.
    /// Center is neutral, a small margin outside the outer edge still hits, and `preferred`
    /// keeps the current sector across small jitter around a boundary.
    static func index(at point: CGPoint, count: Int, diameter: CGFloat = ProjectWheelController.diameter,
                      innerDiameter: CGFloat = ProjectWheelController.hubSize,
                      outerTolerance: CGFloat = WheelSector.outerTolerance,
                      hysteresisDegrees: Double = WheelSector.hysteresisDegrees,
                      preferred: Int? = nil) -> Int? {
        let radius = diameter / 2
        let dx = point.x - radius, dy = point.y - radius
        let distance = hypot(dx, dy)
        guard count > 0, distance > innerDiameter / 2, distance <= radius + outerTolerance else { return nil }
        let turn = 2 * Double.pi
        let normalized = ((atan2(dy, dx) + Double.pi / 2 + turn).truncatingRemainder(dividingBy: turn) + turn)
            .truncatingRemainder(dividingBy: turn)
        if let preferred, (0..<count).contains(preferred), hysteresisDegrees > 0 {
            let step = turn / Double(count)
            let center = Double(preferred) * step
            let delta = abs(((normalized - center + turn + turn / 2).truncatingRemainder(dividingBy: turn)) - turn / 2)
            if delta <= step / 2 + hysteresisDegrees * Double.pi / 180 { return preferred }
        }
        return Int(floor(normalized * Double(count) / turn + 0.5)) % count
    }

    let index: Int
    let count: Int
    var angle: Double { 2 * .pi * Double(index) / Double(count) - .pi / 2 }

    func path(in rect: CGRect) -> Path {
        if count == 1 { return Path(ellipseIn: rect) }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        var path = Path()
        path.move(to: center)
        let half = Double.pi / Double(count)
        path.addArc(center: center, radius: rect.width / 2, startAngle: .radians(angle - half),
                    endAngle: .radians(angle + half), clockwise: false)
        path.closeSubpath()
        return path
    }
}

extension WheelModule {
    var sector: WheelSector {
        let slots = Self.allCases
        return WheelSector(index: slots.firstIndex(of: self)!, count: slots.count)
    }
}

private struct WheelModuleRing: View {
    @ObservedObject var wheel: ProjectWheelController
    @ObservedObject var preferences: WheelPreferences
    @ReducedMotion private var reduceMotion

    /// Angles follow the declaration order, so toggling a module never moves the others.
    private let slots = WheelModule.allCases

    var body: some View {
        let modules = preferences.modules
        ZStack {
            Circle().fill(T.card)
            ForEach(modules) { module in
                    let sector = module.sector
                    let selected = wheel.activeModule == module
                    let hovering = wheel.hoveredModule == module && !wheel.pointerInFlyout
                    sector.fill(hovering ? T.pill : T.card)
                        .contentShape(sector)
                        .help(module.title)
                        .pointerCursor()
                    sector.stroke(T.line, lineWidth: 0.5)
                    Circle().trim(from: 0.218, to: selected ? 0.282 : 0.218)
                        .stroke(T.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .padding(1.75).rotationEffect(.radians(sector.angle - .pi / 2))
                        .opacity(selected ? 1 : 0)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: selected)
                        .allowsHitTesting(false)
                    Image(systemName: module.symbol).font(.system(size: 15, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? T.accent : (hovering ? T.fg : T.ctlFg))
                        .scaleEffect(reduceMotion ? 1 : (hovering ? 1.08 : 1))
                        .animation(reduceMotion ? nil : InteractionMotion.hover, value: hovering)
                        .offset(x: 41 * cos(sector.angle), y: 41 * sin(sector.angle))
                        .help(module.title)
                        .accessibilityHidden(true)
            }
            if modules.isEmpty {
                Button(L10n.t("Wheel configuration"), action: wheel.openConfiguration).font(T.micro).offset(y: 38)
            }
        }.frame(width: ProjectWheelController.diameter, height: ProjectWheelController.diameter)
        .clipShape(Circle()).contentShape(Circle())
        .onContinuousHover { phase in
            if case .active(let point) = phase {
                wheel.hoverModule(module(at: point, modules: modules, hysteresis: true), at: wheel.screenPoint(point))
            } else { wheel.hoverModule(nil) }
        }
        .onTapGesture(coordinateSpace: .local) { point in
            wheel.tapRing(module(at: point, modules: modules, hysteresis: false), at: wheel.screenPoint(point))
        }
        .accessibilityRepresentation {
            ForEach(modules) { module in Button(module.title) { wheel.activateModule(module) } }
        }
    }

    private func module(at point: CGPoint, modules: [WheelModule], hysteresis: Bool) -> WheelModule? {
        let preferred = (wheel.hoveredModule ?? wheel.activeModule).flatMap { slots.firstIndex(of: $0) }
        guard let slot = WheelSector.index(at: point, count: slots.count,
            outerTolerance: WheelSector.outerTolerance,
            hysteresisDegrees: hysteresis ? WheelSector.hysteresisDegrees : 0,
            preferred: hysteresis ? preferred : nil),
              slots.indices.contains(slot), modules.contains(slots[slot]) else { return nil }
        return slots[slot]
    }
}

private struct ProjectWheelFace: View {
    @ObservedObject var wheel: ProjectWheelController
    @ReducedMotion private var reduceMotion
    @State private var blinkFrame: NSImage?
    @State private var overHub = false
    @State private var shake: CGFloat = 0
    @State private var lift: CGFloat = 0
    @State private var hubPressed = false

    /// 长时间空闲闭眼休息；指针靠近、展开或固定时保持睁眼。
    private var sleeping: Bool {
        wheel.panda.resting && !overHub && !wheel.isAwake && !wheel.edgeHidden
    }

    private var direction: CGPoint {
        guard !reduceMotion, wheel.screenActive else { return .zero }
        guard wheel.expanded, let active = wheel.hoveredModule ?? wheel.activeModule else {
            return CGPoint(x: 0, y: overHub && !wheel.edgeHidden ? -0.55 : 0)
        }
        let angle = active.sector.angle
        return CGPoint(x: cos(angle), y: sin(angle))
    }

    private func mark(_ image: NSImage, tint: Color = T.fg) -> some View {
        Image(nsImage: image).renderingMode(.template).resizable().scaledToFit().foregroundStyle(tint)
    }

    @ViewBuilder private var panda: some View {
        let layers = MenuBarIcon.wheelLayers
        if reduceMotion || !wheel.screenActive || layers.count != 3 || blinkFrame != nil || sleeping {
            mark(sleeping ? MenuBarIcon.closedEyes : (blinkFrame ?? MenuBarIcon.image))
        } else {
            ZStack {
                mark(layers[0])
                ZStack {
                    mark(layers[1], tint: wheel.expanded ? T.card2 : T.card)
                    mark(layers[2])
                }
                .rotationEffect(.degrees(10 * direction.x - 3 * lift), anchor: UnitPoint(x: 0.5, y: 0.67))
                .offset(x: 1.6 * direction.x, y: 2.3 * direction.y - 2.4 * lift)
                .animation(.easeOut(duration: 0.12), value: direction)
                .animation(.easeOut(duration: 0.14), value: lift)
            }
        }
    }

    @ViewBuilder private var wheelMenu: some View {
        Button(L10n.t("Wheel configuration")) { wheel.openConfiguration() }
        Button(L10n.t(wheel.isVisible ? "Hide wheel" : "Start wheel")) { wheel.toggle() }
        Divider()
        Button(L10n.t("Reset position")) { wheel.resetPosition() }
    }

    private var hub: some View {
        ZStack {
            Circle().fill(wheel.expanded ? T.card2 : T.card)
            if !wheel.expanded {
                Circle().strokeBorder(AngularGradient(colors: [T.accent, T.accent.opacity(0.55), T.accent], center: .center), lineWidth: 3)
            }
            Circle().strokeBorder(T.line, lineWidth: 0.6)
            panda.frame(width: 28, height: 28).accessibilityHidden(true)
                .offset(x: reduceMotion || !wheel.screenActive ? 0 : shake)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.055), value: shake)
            if wheel.pinned {
                Image(systemName: "pin.fill").font(.system(size: 8, weight: .bold))
                    .foregroundStyle(T.card).frame(width: 15, height: 15)
                    .background(T.fg, in: Circle()).overlay(Circle().stroke(T.card, lineWidth: 1))
                    .offset(x: 13, y: 12).accessibilityHidden(true).allowsHitTesting(false)
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .scale.combined(with: .opacity).animation(.easeOut(duration: 0.12)),
                        removal: .identity))
            }
            if wheel.showsPendingDot {
                Circle().fill(T.accent).frame(width: 7, height: 7)
                    .overlay(Circle().stroke(T.card, lineWidth: 1.5))
                    .offset(x: 13, y: -12).accessibilityHidden(true).allowsHitTesting(false)
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .scale.combined(with: .opacity).animation(.easeOut(duration: 0.12)),
                        removal: .identity))
            }
        }.frame(width: ProjectWheelController.hubSize, height: ProjectWheelController.hubSize).contentShape(Circle())
        .scaleEffect(reduceMotion ? 1 : (hubPressed ? 0.95 : 1))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: hubPressed)
        .pointerCursor()
        .onHover { inside in
            guard !wheel.edgeHidden else { return }
            overHub = inside
            wheel.hoverHub(inside)
        }
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in hubPressed = true; wheel.dragChanged() }
            .onEnded { _ in hubPressed = false; wheel.dragEnded() })
        .contextMenu { wheelMenu }
        .accessibilityLabel(L10n.t("Project wheel"))
        .accessibilityAddTraits(wheel.pinned ? .isSelected : [])
        .accessibilityAction { wheel.toggleExpanded() }
        .help(L10n.t("Click to pin or close · Esc to close · Drag to move."))
    }

    /// 贴近屏幕边缘且收起时只保留这个易命中的小入口，面板窗口也随之缩到入口大小。
    private var edgeEntry: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(T.card)
            RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(T.line, lineWidth: 1)
            Capsule().fill(T.accent).frame(width: 3, height: 12)
            if wheel.showsPendingDot {
                Circle().fill(T.accent).frame(width: 5, height: 5).offset(y: -10)
            }
        }
        .frame(width: ProjectWheelController.edgeEntrySize.width, height: ProjectWheelController.edgeEntrySize.height)
        .contentShape(Rectangle())
        .pointerCursor()
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): wheel.hoverEdgeEntry(true, at: point)
            case .ended: wheel.hoverEdgeEntry(false)
            }
        }
        .gesture(DragGesture(minimumDistance: 0).onChanged { _ in wheel.edgeDragChanged() }.onEnded { _ in wheel.dragEnded() })
        .contextMenu { wheelMenu }
        .accessibilityLabel(L10n.t("Project wheel"))
        .accessibilityAction { wheel.toggleExpanded() }
        .help(L10n.t("Click to pin or close · Esc to close · Drag to move."))
    }

    var body: some View {
        ZStack {
            if wheel.expanded {
                // Keep the transition local. The hub must never fade out at its old origin.
                WheelModuleRing(wheel: wheel, preferences: wheel.preferences)
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .scale(scale: 0.93).combined(with: .opacity).animation(.easeOut(duration: 0.14)),
                        removal: .identity))
            }
            if wheel.edgeHidden {
                edgeEntry
            } else {
                hub
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .onHover { wheel.track($0) }
        .onChange(of: wheel.edgeHidden) { _, hidden in if hidden { overHub = false } }
        .onChange(of: wheel.screenActive) { _, active in
            if !active { blinkFrame = nil; shake = 0; lift = 0 }
        }
        .task(id: wheel.blinkRequest) {
            blinkFrame = nil
            guard wheel.blinkRequest != nil, !reduceMotion, wheel.screenActive else { return }
            for frame in MenuBarIcon.frames.dropLast() {
                blinkFrame = frame
                do { try await Task.sleep(for: .milliseconds(45)) } catch { return }
            }
            blinkFrame = nil
        }
        .task(id: wheel.liftRequest) {
            lift = 0
            guard wheel.liftRequest != nil, !reduceMotion, wheel.screenActive else { return }
            lift = 1
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            lift = 0
        }
        .task(id: wheel.shakeRequest) {
            guard wheel.shakeRequest != nil, !reduceMotion, wheel.screenActive else { return }
            defer { shake = 0 }
            for offset: CGFloat in [-2, 2, -1] {
                shake = offset
                do { try await Task.sleep(for: .milliseconds(55)) } catch { return }
            }
        }
    }
}

private struct WheelNotice: View {
    let message: String
    let isError: Bool

    var body: some View {
        Text(message)
            .font(T.micro)
            .foregroundStyle(isError ? T.red : T.fg)
            .multilineTextAlignment(.leading)
            .lineLimit(2)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: T.r).fill(T.card))
            .overlay(RoundedRectangle(cornerRadius: T.r).strokeBorder(T.line, lineWidth: 1))
    }
}
