import AppKit
import Testing
import MusterCore
@testable import Muster

@Suite @MainActor struct WheelPandaTests {
    init() { TestUIEnvironment.isolate() }

    // MARK: 贴边自动隐藏

    @Test func edgeAutoHideIsOptionalAndPersists() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = WheelPreferences(defaults: defaults)
        #expect(!prefs.edgeAutoHide)
        prefs.setEdgeAutoHide(true)
        #expect(WheelPreferences(defaults: defaults).edgeAutoHide)
        prefs.setEdgeAutoHide(false)
        #expect(!WheelPreferences(defaults: defaults).edgeAutoHide)
    }

    @Test func edgeDetectionAndEntryFrameStayOnOuterEdges() {
        let area = CGRect(x: -800, y: 50, width: 800, height: 700)
        #expect(ProjectWheelController.edge(anchor: CGPoint(x: area.minX + 24, y: 400), in: area) == .left)
        #expect(ProjectWheelController.edge(anchor: CGPoint(x: area.maxX - 24, y: 400), in: area) == .right)
        #expect(ProjectWheelController.edge(anchor: CGPoint(x: area.midX, y: 400), in: area) == nil)
        #expect(ProjectWheelController.edge(anchor: CGPoint(x: area.minX + 40, y: 400), in: area) == nil)
        let size = ProjectWheelController.edgeEntrySize
        let left = ProjectWheelController.edgeEntryFrame(anchor: CGPoint(x: area.minX + 24, y: area.maxY),
                                                        size: size, side: .left, within: area)
        #expect(left.minX == area.minX && left.maxY == area.maxY && left.size == size)
        let right = ProjectWheelController.edgeEntryFrame(anchor: CGPoint(x: area.maxX - 24, y: area.minY),
                                                         size: size, side: .right, within: area)
        #expect(right.maxX == area.maxX && right.minY == area.minY)
        for y in [area.minY - 20, area.midY, area.maxY + 20] {
            let frame = ProjectWheelController.edgeEntryFrame(anchor: CGPoint(x: area.minX + 24, y: y),
                                                             size: size, side: .left, within: area)
            #expect(area.contains(frame))
        }
        // 入口整个落在恢复后的熊猫圆内，指针停在原处不会触发反复隐藏。
        let midEntry = ProjectWheelController.edgeEntryFrame(anchor: CGPoint(x: area.minX + 24, y: area.midY),
                                                             size: size, side: .left, within: area)
        let hub = CGRect(x: area.minX, y: area.midY - 24, width: 48, height: 48)
        for point in [CGPoint(x: midEntry.minX, y: midEntry.minY), CGPoint(x: midEntry.maxX, y: midEntry.maxY),
                      CGPoint(x: midEntry.minX, y: midEntry.maxY), CGPoint(x: midEntry.maxX, y: midEntry.minY)] {
            #expect(hub.contains(point))
        }
        // 奇高可见区域（CI 常见的 1055/1059 高度）与 1x 坐标：frame 必须整点且不越界。
        let odd = CGRect(x: 0, y: 62, width: 1920, height: 1059)
        let centered = ProjectWheelController.frame(center: CGPoint(x: odd.midX, y: odd.midY),
                                                    diameter: ProjectWheelController.hubSize, within: odd)
        #expect(centered.origin.x == centered.origin.x.rounded())
        #expect(centered.origin.y == centered.origin.y.rounded())
        #expect(odd.contains(centered))
        #expect(abs(centered.midY - odd.midY) <= 0.5)
        let entry = ProjectWheelController.edgeEntryFrame(anchor: CGPoint(x: odd.minX + 24, y: odd.midY),
                                                          size: size, side: .left, within: odd)
        #expect(entry.origin.y == entry.origin.y.rounded() && odd.contains(entry))
    }

    @Test func edgeAutoHideKeepsSmallEntryAndRevealsWithoutDrift() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let area = try #require(NSScreen.main).visibleFrame
        defaults.set(NSStringFromPoint(CGPoint(x: area.minX + 2, y: area.midY)), forKey: "MusterProjectWheelCenter")
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        wheel.preferences.setEdgeAutoHide(true)
        wheel.pointerLocation = { CGPoint(x: area.midX, y: area.midY) }
        let previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        let panel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        TestUIEnvironment.expectShown(panel, recorder: recorder)

        // 收起时只剩贴边的小入口，面板窗口本身也缩到入口大小，不留下透明区域挡点击。
        #expect(wheel.edgeHidden)
        #expect(panel.frame.size == ProjectWheelController.edgeEntrySize)
        #expect(panel.frame.minX == area.minX)
        #expect(area.contains(panel.frame))
        let entryFrame = panel.frame

        let approach = CGPoint(x: area.minX + 8, y: area.midY)
        wheel.pointerLocation = { approach }
        wheel.hoverEdgeEntry(true)
        try await waitUntil("靠近入口恢复熊猫") { !wheel.edgeHidden && panel.frame.width == ProjectWheelController.hubSize }
        let hubFrame = panel.frame
        // 窗口 frame 以整点对齐；奇高可见区域或 1x 屏上 midY 只能落在半像素内，
        // 这里用与控制器同一套夹取/整点规则精确断言，避免把坐标量化误判成漂移。
        let expectedHub = ProjectWheelController.frame(
            center: CGPoint(x: area.minX + ProjectWheelController.hubSize / 2, y: area.midY),
            diameter: ProjectWheelController.hubSize, within: area)
        #expect(hubFrame == expectedHub)
        #expect(hubFrame.minX == area.minX)
        #expect(abs(hubFrame.midY - area.midY) <= 0.5)
        if area.midY == area.midY.rounded() { #expect(hubFrame.midY == area.midY) }
        #expect(hubFrame.origin.x == hubFrame.origin.x.rounded() && hubFrame.origin.y == hubFrame.origin.y.rounded())
        #expect(hubFrame.width == ProjectWheelController.hubSize)

        wheel.hoverHub(true)
        try await waitUntil("恢复后继续悬停按原交互展开") { wheel.expanded && panel.frame.width == ProjectWheelController.diameter }
        #expect(!wheel.pinned)

        wheel.pointerLocation = { CGPoint(x: area.midX, y: area.midY) }
        wheel.collapse()
        wheel.hoverHub(false)
        try await waitUntil("移开后再次隐藏") { wheel.edgeHidden && panel.frame.size == ProjectWheelController.edgeEntrySize }
        #expect(panel.frame == entryFrame)

        wheel.pointerLocation = { CGPoint(x: area.minX + 24, y: area.midY) }
        wheel.revealFromEdge()
        try await waitUntil("再次靠近不漂移") { !wheel.edgeHidden && panel.frame == hubFrame }

        // 关闭设置后恢复常驻显示。
        wheel.preferences.setEdgeAutoHide(false)
        #expect(!wheel.edgeHidden && panel.frame.size.width == ProjectWheelController.hubSize)
    }

    @Test func pinnedExpandedDraggingAndFlyoutNeverHide() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let area = try #require(NSScreen.main).visibleFrame
        defaults.set(NSStringFromPoint(CGPoint(x: area.minX + 2, y: area.midY)), forKey: "MusterProjectWheelCenter")
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        wheel.preferences.setEdgeAutoHide(true)
        let far = CGPoint(x: area.midX, y: area.midY)
        wheel.pointerLocation = { far }
        let previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        let panel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        TestUIEnvironment.expectShown(panel, recorder: recorder)
        #expect(wheel.edgeHidden)

        // 固定展开：指针离开也不隐藏。
        let approach = CGPoint(x: area.minX + 8, y: area.midY)
        wheel.pointerLocation = { approach }
        wheel.revealFromEdge()
        try await waitUntil("恢复熊猫") { panel.frame.width == ProjectWheelController.hubSize }
        wheel.enteredHub(at: approach)
        wheel.toggleExpanded()
        #expect(wheel.expanded && wheel.pinned)
        if let recorder { #expect(recorder.count(.makeKey, for: panel) >= 1) }
        wheel.pointerLocation = { far }
        wheel.hoverHub(false)
        try await Task.sleep(for: .milliseconds(450))
        #expect(wheel.edgeHidden == false && panel.frame.width == ProjectWheelController.diameter)

        // 展开并指向列表：列表打开期间不隐藏。
        wheel.toggleExpanded()  // 解除固定并收起
        try await waitUntil("收起后指针离开再次隐藏") { wheel.edgeHidden }
        wheel.pointerLocation = { approach }
        wheel.revealFromEdge()
        try await waitUntil("再次恢复") { panel.frame.width == ProjectWheelController.hubSize }
        wheel.enteredHub(at: approach)
        wheel.activateModule(.projects)
        #expect(wheel.expanded && wheel.activeModule == .projects)
        try await Task.sleep(for: .milliseconds(450))
        #expect(wheel.expanded && !wheel.edgeHidden)
        wheel.pointerLocation = { far }
        wheel.collapse()
        try await waitUntil("列表收起后指针离开再隐藏") { wheel.edgeHidden }

        // 拖动中不隐藏，松手并离开后才收起。
        let grab = CGPoint(x: area.minX + 24, y: area.midY)
        wheel.pointerLocation = { grab }
        wheel.edgeDragChanged()
        try await waitUntil("拖动时恢复熊猫") { !wheel.edgeHidden && panel.frame.width == ProjectWheelController.hubSize }
        wheel.pointerLocation = { CGPoint(x: grab.x, y: grab.y + 30) }
        wheel.dragChanged()
        #expect(panel.frame.width == ProjectWheelController.hubSize)
        wheel.pointerLocation = { far }
        wheel.track(false)
        try await Task.sleep(for: .milliseconds(400))
        #expect(!wheel.edgeHidden && panel.frame.width == ProjectWheelController.hubSize)
        wheel.dragEnded()
        try await waitUntil("拖动结束并离开后隐藏") { wheel.edgeHidden }
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func edgeAutoHideLeavesNonEdgePandaAlone() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let area = try #require(NSScreen.main).visibleFrame
        defaults.set(NSStringFromPoint(CGPoint(x: area.midX, y: area.midY)), forKey: "MusterProjectWheelCenter")
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        wheel.preferences.setEdgeAutoHide(true)
        wheel.pointerLocation = { CGPoint(x: area.midX, y: area.maxY - 10) }
        let previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        let panel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        TestUIEnvironment.expectShown(panel, recorder: recorder)
        try await Task.sleep(for: .milliseconds(350))
        #expect(!wheel.edgeHidden && panel.frame.width == ProjectWheelController.hubSize)
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func hiddenEntryRepositionsOnWakeWithoutBeingLost() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let area = try #require(NSScreen.main).visibleFrame
        defaults.set(NSStringFromPoint(CGPoint(x: area.maxX - 2, y: area.midY)), forKey: "MusterProjectWheelCenter")
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        wheel.preferences.setEdgeAutoHide(true)
        wheel.pointerLocation = { CGPoint(x: area.midX, y: area.midY) }
        let previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        let panel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        #expect(wheel.edgeHidden && panel.frame.maxX == area.maxX)
        TestUIEnvironment.expectShown(panel, recorder: recorder)
        wheel.workspaceNotifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(wheel.edgeHidden && panel.frame.maxX == area.maxX)
        #expect(area.contains(panel.frame) && panel.frame.size == ProjectWheelController.edgeEntrySize)
        TestUIEnvironment.expectNoVisibleWindow()
    }

    // MARK: 熊猫 Agent 状态反馈

    private func makeWheelState(_ root: URL, _ defaults: UserDefaults) -> (PanelModel, ProjectWheelController) {
        let catalog = SessionCatalog(url: root.appendingPathComponent("session-library.json"))
        let library = SessionLibraryModel(catalog: catalog)
        let store = ProjectStore(url: root.appendingPathComponent("projects.json"))
        let model = PanelModel(library: library, projectStore: store, projectDefaults: defaults)
        // AppEnvironment 初始化时会按本机安装检测写入范围；测试固定为 Claude。
        library.managedAgentIDs = ["claude"]
        return (model, model.projects.wheel)
    }

    @Test func pandaFollowsManagedSessionsPendingAndConfirmedFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let (model, wheel) = makeWheelState(root, defaults)
        _ = TestUIEnvironment.configure(wheel)
        wheel.pointerLocation = { CGPoint(x: 0, y: 0) }
        defer { if wheel.isVisible { wheel.toggle() } }
        let now = Date()
        let idle = Session(id: "s1", agent: .claude, cwd: root.path, startedAt: now, lastActivityAt: now, state: .idle)
        model.library.observe(transcripts: [idle], live: [idle])
        try await waitUntil("会话库收到会话") { !model.library.live.isEmpty }
        wheel.toggle()
        #expect(wheel.panda.phase == .inactive && !wheel.showsPendingDot)
        #expect(wheel.shakeRequest == nil)

        // 开始工作：轻抬头一次，不重复触发。
        let beforeLift = wheel.liftRequest
        let running = Session(id: "s1", agent: .claude, cwd: root.path, startedAt: now, lastActivityAt: now, state: .running)
        model.library.observe(transcripts: [running], live: [running])
        try await waitUntil("开始工作时轻抬头一次") { wheel.panda.phase == .working && wheel.liftRequest != beforeLift }
        let lifted = wheel.liftRequest
        model.library.observe(transcripts: [running], live: [running])
        try await Task.sleep(for: .milliseconds(120))
        #expect(wheel.liftRequest == lifted && wheel.shakeRequest == nil)

        // 活动停下：眨一次眼，只算观察到的活动结束。
        let beforeBlink = wheel.blinkRequest
        let stopped = Session(id: "s1", agent: .claude, cwd: root.path, startedAt: now, lastActivityAt: now, state: .idle)
        model.library.observe(transcripts: [stopped], live: [stopped])
        try await waitUntil("活动停下时眨一次眼") { wheel.panda.phase == .completed && wheel.blinkRequest != beforeBlink }
        #expect(wheel.shakeRequest == nil)

        // 待处理：来自会话库标注，显示小圆点。
        try await waitUntil("会话记录写入会话库") { model.library.snapshot.sessions.contains { $0.sessionID == "s1" } }
        let entry = try #require(model.library.entries().first { $0.id == "claude:s1" })
        model.library.setAttention(entry, true)
        try await waitUntil("待处理显示小圆点") { wheel.showsPendingDot }
        #expect(wheel.panda.pending == 1)

        // 只有确证信号才摇头，普通数据变化不会触发。
        #expect(wheel.shakeRequest == nil)
        wheel.noteExecutionFailure()
        #expect(wheel.panda.phase == .failed && wheel.shakeRequest != nil)
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func longIdleRestsUntilPointerApproaches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let (model, wheel) = makeWheelState(root, defaults)
        _ = TestUIEnvironment.configure(wheel)
        wheel.pointerLocation = { CGPoint(x: 0, y: 0) }
        defer { if wheel.isVisible { wheel.toggle() } }
        let old = Date().addingTimeInterval(-600)
        let idle = Session(id: "s1", agent: .claude, cwd: root.path, startedAt: old, lastActivityAt: old, state: .idle)
        model.library.observe(transcripts: [idle], live: [idle])
        try await waitUntil("会话库收到会话") { !model.library.live.isEmpty }
        wheel.toggle()
        try await waitUntil("长时间空闲闭眼休息") { wheel.panda.resting }
        #expect(!wheel.isAwake && !wheel.showsPendingDot)

        wheel.track(true)   // 指针靠近唤醒
        #expect(wheel.isAwake)
        wheel.hoverHub(true)
        #expect(wheel.isAwake)
        wheel.track(false)
        wheel.hoverHub(false)
        #expect(!wheel.isAwake && wheel.panda.resting)
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func screenSleepStopsAnimationRequestsAndWakeRefreshes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let (model, wheel) = makeWheelState(root, defaults)
        _ = TestUIEnvironment.configure(wheel)
        wheel.pointerLocation = { CGPoint(x: 0, y: 0) }
        defer { if wheel.isVisible { wheel.toggle() } }
        let now = Date()
        let idle = Session(id: "s1", agent: .claude, cwd: root.path, startedAt: now, lastActivityAt: now, state: .idle)
        model.library.observe(transcripts: [idle], live: [idle])
        try await waitUntil("会话库收到会话") { !model.library.live.isEmpty }
        wheel.toggle()
        try await waitUntil("初始状态就绪") { wheel.panda.phase == .inactive }

        wheel.workspaceNotifications.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        try await waitUntil("屏幕休眠停止动画") { !wheel.screenActive }
        let lift = wheel.liftRequest
        let blink = wheel.blinkRequest
        let running = Session(id: "s1", agent: .claude, cwd: root.path, startedAt: now, lastActivityAt: now, state: .running)
        model.library.observe(transcripts: [running], live: [running])
        try await Task.sleep(for: .milliseconds(150))
        #expect(wheel.liftRequest == lift && wheel.blinkRequest == blink)

        wheel.workspaceNotifications.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        try await waitUntil("唤醒后正确刷新状态") { wheel.screenActive && wheel.panda.phase == .working }
        #expect(wheel.liftRequest != lift)
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func lockScreenStopsAnimationAndUnlockRefreshes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let (model, wheel) = makeWheelState(root, defaults)
        _ = TestUIEnvironment.configure(wheel)
        wheel.pointerLocation = { CGPoint(x: 0, y: 0) }
        defer { if wheel.isVisible { wheel.toggle() } }
        let now = Date()
        let idle = Session(id: "s1", agent: .claude, cwd: root.path, startedAt: now, lastActivityAt: now, state: .idle)
        model.library.observe(transcripts: [idle], live: [idle])
        try await waitUntil("会话库收到会话") { !model.library.live.isEmpty }
        wheel.toggle()
        try await waitUntil("初始状态就绪") { wheel.panda.phase == .inactive }

        // 锁屏通知与屏幕休眠走同一入口：进入不活跃期间不触发新的动效请求。
        wheel.setScreenActive(false)
        #expect(!wheel.screenActive)
        let lift = wheel.liftRequest
        let running = Session(id: "s1", agent: .claude, cwd: root.path, startedAt: now, lastActivityAt: now, state: .running)
        model.library.observe(transcripts: [running], live: [running])
        try await Task.sleep(for: .milliseconds(150))
        #expect(wheel.liftRequest == lift && wheel.panda.phase == .inactive)

        wheel.setScreenActive(true)
        try await waitUntil("解锁后刷新状态") { wheel.screenActive && wheel.panda.phase == .working }
        #expect(wheel.liftRequest != lift)
        TestUIEnvironment.expectNoVisibleWindow()
    }
}
