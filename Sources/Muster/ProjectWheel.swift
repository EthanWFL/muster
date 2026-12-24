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

private final class WheelPanel: NSPanel {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { onEscape != nil }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53, let onEscape {
            onEscape()
            return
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
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(applicationActivated(_:)),
                              name: NSWorkspace.didActivateApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screenChanged),
                              name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screenDidSleep),
                              name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screenDidSleep),
                              name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screenDidWake),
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
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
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
            noticePanel?.orderOut(nil)
            noticePanel = nil
            notice = nil
            resetModule()
            panel?.orderOut(nil)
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
            return
        }
        guard let screen = screen(at: NSEvent.mouseLocation) else { return }
        anchor = savedAnchor ?? CGPoint(x: screen.visibleFrame.maxX - 60, y: screen.visibleFrame.midY)
        let window = WheelPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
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
        let host = NSHostingView(rootView: ProjectWheelFace(wheel: self))
        host.sizingOptions = []
        window.contentView = host
        panel = window
        isVisible = true
        layout()
        window.orderFrontRegardless()
        refreshPanda(notify: false)
        syncEdgePresentation()
    }

    /// Keep the resting anchor independent from the temporary inward shift of the expanded disk.
    static func frame(center: CGPoint, diameter: CGFloat, within area: CGRect) -> CGRect {
        let x = min(max(center.x - diameter / 2, area.minX), area.maxX - diameter)
        let y = min(max(center.y - diameter / 2, area.minY), area.maxY - diameter)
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
        collapse()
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
        let y = min(max(anchor.y - size.height / 2, area.minY), area.maxY - size.height)
        let x = side == .left ? area.minX : area.maxX - size.width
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
        pointerInside = inside
        guard inside, isVisible, !expanded, press == nil else {
            if !inside { startEdgeHideWatcher() }
            return
        }
        hoverModule(nil)
        expandTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(135))
            guard !Task.isCancelled else { return }
            self?.enteredHub()
        }
    }

    func enteredHub(at point: CGPoint? = nil) {
        expandTask?.cancel()
        pendingCollapse?.cancel()
        edgeRevealTask?.cancel()
        edgeHideTask?.cancel()
        guard isVisible, !expanded, press == nil else { return }
        let pointer = point ?? pointerLocation()
        pointerInside = true
        expanded = true
        layout()
        // Prevent a stationary click from changing its target when the wheel shifts inward.
        if let center = expandedCenter,
           hypot(pointer.x - anchor.x, pointer.y - anchor.y) <= Self.hubSize / 2,
           hypot(pointer.x - center.x, pointer.y - center.y) > Self.hubSize / 2 {
            hoverBeforeResize = pointer
        }
    }

    func toggleExpanded() {
        if pinned { collapse(); return }
        guard isVisible, let panel else { return }
        enteredHub()
        pendingCollapse?.cancel()
        pinned = true
        panel.onEscape = { [weak self] in self?.collapse() }
        panel.makeKey()
    }

    private func releasePin() {
        guard pinned else { return }
        pinned = false
        panel?.onEscape = nil
        if let panel, panel.isKeyWindow {
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
    }

    func track(_ inside: Bool) {
        pendingCollapse?.cancel()
        pointerInside = inside
        if inside && flyout?.frame.contains(NSEvent.mouseLocation) == true { hoverModule(nil) }
        if !inside, panel?.frame.contains(NSEvent.mouseLocation) != true { hoverBeforeResize = nil }
        if !inside, !expanded, !pinned { startEdgeHideWatcher() }
        guard !inside, expanded, !pinned else { return }
        let towardList = flyout.flatMap { popup in lastModulePoint.map {
            Self.headsTowardFlyout(from: $0, to: NSEvent.mouseLocation, frame: popup.frame)
        } } ?? false
        pendingCollapse = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(towardList ? 400 : 200))
            guard !Task.isCancelled, let self, self.press == nil,
                  self.panel?.frame.contains(NSEvent.mouseLocation) == false,
                  self.flyout?.frame.contains(NSEvent.mouseLocation) != true else { return }
            self.collapse()
        }
    }

    func collapse() {
        releasePin()
        resetModule()
        expandTask?.cancel()
        pendingCollapse?.cancel()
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
            defaults.set(NSStringFromPoint(anchor), forKey: Self.positionKey)
            if !expanded { startEdgeHideWatcher() }
        } else {
            // A click is a deterministic expand/collapse, independent of hover.
            toggleExpanded()
        }
    }

    // MARK: 贴边自动隐藏

    /// 指针进入贴边入口后恢复熊猫，继续悬停沿用原来的展开逻辑。
    func hoverEdgeEntry(_ inside: Bool) {
        edgeRevealTask?.cancel()
        guard inside, isVisible, edgeHidden else { return }
        pointerInside = true
        edgeRevealTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(70))
            guard !Task.isCancelled else { return }
            self?.revealFromEdge()
        }
    }

    func revealFromEdge() {
        edgeRevealTask?.cancel()
        guard isVisible, edgeHidden, !expanded, press == nil else { return }
        pointerInside = true
        edgeHidden = false
        layout()
        startEdgeHideWatcher()
    }

    func edgeDragChanged() {
        edgeRevealTask?.cancel()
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
        guard let screen = screen(at: NSEvent.mouseLocation) else { return }
        anchor = CGPoint(x: screen.visibleFrame.maxX - 60, y: screen.visibleFrame.midY)
        collapse()
    }

    func open(_ entry: WheelProject) {
        collapse()
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: entry.id, isDirectory: &directory), directory.boolValue else {
            showNotice(L10n.t("Project folder unavailable: %@", entry.id)); return
        }
        openURL(URL(fileURLWithPath: entry.id, isDirectory: true),
                bundleID: preferences.projectOpener,
                missingApp: L10n.t("The selected project app is not installed. Opened with the system default."))
    }

    private func resetModule() {
        hoverModule(nil)
        activeModule = nil
        closeFlyout()
    }

    private func closeFlyout() {
        preferences.endClipSelection()
        pointerInFlyout = false
        lastModulePoint = nil
        flyout?.orderOut(nil)
        flyout?.contentView = nil
        flyout = nil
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
        guard let frame = panel?.frame else { return NSEvent.mouseLocation }
        return CGPoint(x: frame.minX + local.x, y: frame.maxY - local.y)
    }

    func tapRing(_ module: WheelModule?, at mouse: CGPoint) {
        guard expanded else { return }
        if stillOverOriginalHub(mouse) { toggleExpanded() }
        else if let module { activateModule(module, at: mouse) }
        else if preferences.modules.isEmpty { openConfiguration() }
    }

    func hoverModule(_ module: WheelModule?, at mouse: CGPoint = NSEvent.mouseLocation) {
        if module != nil && stillOverOriginalHub(mouse) { return }
        let previous = lastModulePoint
        if module != nil { lastModulePoint = mouse }
        if hoveredModule != module {
            hoveredModule = module
            closestDistance = .infinity
            aimDeadline = nil
            selectionTask?.cancel()
            selectionTask = nil
        }
        guard expanded, let module, module != .chat, module != activeModule else { return }
        // Extend only after a full point of net progress. A slow crossing can take much
        // longer than a dwell, but oscillating over the same spot cannot renew it.
        let now = ContinuousClock.now
        if let frame = flyout?.frame, let previous,
           Self.headsTowardFlyout(from: previous, to: mouse, frame: frame) {
            let distance = hypot(max(frame.minX - mouse.x, 0, mouse.x - frame.maxX),
                                 max(frame.minY - mouse.y, 0, mouse.y - frame.maxY))
            if distance <= closestDistance - 1 {
                closestDistance = distance
                aimDeadline = now + .milliseconds(210)
            }
        }
        guard selectionTask == nil else { return }
        let deadline = now + .milliseconds(activeModule == nil ? 90 : 140)
        selectionTask = Task { [weak self] in
            var next = deadline
            do {
                repeat {
                    try await Task.sleep(until: next, clock: .continuous)
                    guard let later = self?.aimDeadline, later > .now else { break }
                    next = later
                } while true
            } catch { return }
            guard !Task.isCancelled, let self, self.hoveredModule == module, self.expanded else { return }
            self.selectionTask = nil
            guard self.flyout?.frame.contains(NSEvent.mouseLocation) != true else { return }
            self.activateModule(module, at: self.lastModulePoint ?? mouse)
        }
    }

    func activateModule(_ module: WheelModule, at point: CGPoint = NSEvent.mouseLocation) {
        guard expanded, preferences.modules.contains(module), activeModule != module else { return }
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
        if hoveredModule != module { hoveredModule = module }
        activeModule = module
        let popup = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        popup.isReleasedWhenClosed = false
        popup.backgroundColor = .clear
        popup.isOpaque = false
        popup.hasShadow = true
        popup.level = .floating
        popup.acceptsMouseMovedEvents = true
        popup.hidesOnDeactivate = false
        popup.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: WheelFlyout(wheel: self, preferences: preferences, module: module))
        host.sizingOptions = []
        popup.contentView = host
        flyout = popup
        positionFlyout()
        popup.orderFrontRegardless()
    }

    func positionFlyout() {
        guard let flyout, let module = activeModule, let disk = panel?.frame,
              let area = screen(at: anchor)?.visibleFrame else { return }
        let size = WheelFlyout(wheel: self, preferences: preferences, module: module).popupSize
        guard size.width > 0, size.height > 0 else { return }
        let angle = module.sector.angle
        flyout.setFrame(Self.flyoutFrame(disk: disk, size: size, area: area, angle: angle), display: true)
    }

    static func flyoutFrame(disk: CGRect, size: CGSize, area: CGRect, angle: CGFloat) -> CGRect {
        // SwiftUI angles increase clockwise; screen coordinates increase upwards.
        let dx = cos(angle), dy = -sin(angle)
        let anchor = CGPoint(x: disk.midX + dx * disk.width / 2, y: disk.midY + dy * disk.height / 2)
        let x = max(area.minX, min(anchor.x - size.width / 2, area.maxX - size.width))
        let y = max(area.minY, min(anchor.y - size.height / 2, area.maxY - size.height))
        let options: [(CGFloat, CGPoint)] = [
            (dx, CGPoint(x: disk.maxX, y: y)), (-dx, CGPoint(x: disk.minX - size.width, y: y)),
            (dy, CGPoint(x: x, y: disk.maxY)), (-dy, CGPoint(x: x, y: disk.minY - size.height))
        ]
        let frames = options.sorted { $0.0 > $1.0 }.map { CGRect(origin: $0.1, size: size) }
        if let fit = frames.first(where: area.contains) { return fit }
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    func openConfiguration() {
        openPage(.wheel)
    }

    func openPage(_ page: PanelModel.ManagementPage, section: WheelSettingsSection? = nil) {
        collapse()
        onOpenPage?(page, section)
    }

    func openWebsite(_ url: URL) {
        collapse()
        openURL(url, bundleID: preferences.websiteOpener,
                missingApp: L10n.t("The selected browser is not installed. Opened with the system default."))
    }

    private func openURL(_ url: URL, bundleID: String, missingApp: String) {
        let workspace = NSWorkspace.shared
        let failure = url.isFileURL ? L10n.t("Could not open the project folder.") : L10n.t("Could not open the website.")
        guard !bundleID.isEmpty, let app = workspace.urlForApplication(withBundleIdentifier: bundleID) else {
            guard workspace.open(url) else { showNotice(failure); return }
            blinkRequest = UUID()
            if !bundleID.isEmpty { showNotice(missingApp, isError: false) }
            return
        }
        workspace.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { [weak self] app, error in
            Task { @MainActor in
                guard let self, self.isVisible else { return }
                if error == nil && app != nil { self.blinkRequest = UUID() }
                else { self.showNotice((error as NSError?)?.localizedFailureReason ?? failure) }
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
        } else {
            showNotice(L10n.t("Copy failed. Reopen the list and try again."))
        }
    }

    private func showNotice(_ message: String, isError: Bool = true) {
        noticeIsError = isError
        if isError { shakeRequest = UUID() }
        notice = message
        noticeTask?.cancel()
        noticePanel?.orderOut(nil)
        noticePanel = nil

        guard let disk = panel?.frame, let area = screen(at: anchor)?.visibleFrame else {
            scheduleNoticeClear(isError: isError)
            return
        }
        let width = min(max((message as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize)
        ]).width + 24, 160), 320)
        let size = CGSize(width: width, height: 44)
        let x = min(max(disk.midX - width / 2, area.minX), area.maxX - width)
        let y = disk.minY - size.height - 8 >= area.minY ? disk.minY - size.height - 8 : disk.maxY + 8

        let popup = NSPanel(contentRect: CGRect(origin: CGPoint(x: x, y: y), size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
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
        popup.orderFrontRegardless()
        scheduleNoticeClear(isError: isError)
    }

    private func scheduleNoticeClear(isError: Bool) {
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(isError ? 4 : 1))
            guard !Task.isCancelled else { return }
            self?.notice = nil
            self?.noticePanel?.orderOut(nil)
            self?.noticePanel = nil
        }
    }
}

struct WheelSector: Shape {
    /// SwiftUI local coordinates start at the top left; sector zero is centered at twelve o'clock.
    static func index(at point: CGPoint, count: Int, diameter: CGFloat = ProjectWheelController.diameter,
                      innerDiameter: CGFloat = ProjectWheelController.hubSize) -> Int? {
        let radius = diameter / 2
        let dx = point.x - radius, dy = point.y - radius
        let distance = hypot(dx, dy)
        guard count > 0, distance > innerDiameter / 2, distance <= radius else { return nil }
        let turn = 2 * Double.pi
        let angle = atan2(dy, dx) + Double.pi / 2 + turn
        return Int(floor(angle * Double(count) / turn + 0.5)) % count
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
                    if selected {
                        Circle().trim(from: 0.218, to: 0.282)
                            .stroke(T.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .padding(1.75).rotationEffect(.radians(sector.angle - .pi / 2))
                            .allowsHitTesting(false)
                    }
                    Image(systemName: module.symbol).font(.system(size: 15, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? T.accent : (hovering ? T.fg : T.ctlFg))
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
                wheel.hoverModule(module(at: point, modules: modules), at: wheel.screenPoint(point))
            } else { wheel.hoverModule(nil) }
        }
        .onTapGesture(coordinateSpace: .local) { point in
            wheel.tapRing(module(at: point, modules: modules), at: wheel.screenPoint(point))
        }
        .accessibilityRepresentation {
            ForEach(modules) { module in Button(module.title) { wheel.activateModule(module) } }
        }
    }

    private func module(at point: CGPoint, modules: [WheelModule]) -> WheelModule? {
        guard let slot = WheelSector.index(at: point, count: slots.count),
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
        .pointerCursor()
        .onHover { inside in
            guard !wheel.edgeHidden else { return }
            overHub = inside
            wheel.hoverHub(inside)
        }
        .gesture(DragGesture(minimumDistance: 0).onChanged { _ in wheel.dragChanged() }.onEnded { _ in wheel.dragEnded() })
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
        .onHover { wheel.hoverEdgeEntry($0) }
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
