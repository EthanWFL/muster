import AppKit
import Carbon.HIToolbox
import Testing
import MusterCore
@testable import Muster

@Suite(.serialized) @MainActor struct WheelInteractionTests {
    init() { TestUIEnvironment.isolate() }

    private func keyEvent(_ keyCode: UInt16, windowNumber: Int = 0) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: keyCode))
    }

    private func makeProjectWheel(_ root: URL, _ defaults: UserDefaults, sites: [String] = []) async throws
        -> (PanelModel, ProjectWheelController, OffscreenWindowPresentation?, URL) {
        let folder = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = ProjectStore(url: root.appendingPathComponent("projects.json"))
        _ = try await store.add(folder.path)
        _ = try await store.setWheelMember(folder.path, true)
        let model = PanelModel(projectStore: store, projectDefaults: defaults)
        model.projects.load()
        await model.projects.operationTask?.value
        let wheel = model.projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        for (index, site) in sites.enumerated() {
            _ = wheel.preferences.addWebsite(site, name: "Site \(index)")
        }
        return (model, wheel, recorder, folder)
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func edgeEntryRequiresDwellIgnoresPassByAndExpandsOnInwardMove() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let area = try #require(NSScreen.main).visibleFrame
        defaults.set(NSStringFromPoint(CGPoint(x: area.minX + 2, y: area.midY)), forKey: "MusterProjectWheelCenter")
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        _ = TestUIEnvironment.configure(wheel)
        wheel.preferences.setEdgeAutoHide(true)
        wheel.pointerLocation = { CGPoint(x: area.midX, y: area.midY) }
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        #expect(wheel.edgeHidden)

        // 快速沿边掠过：连续移动重置停留计时，不恢复也不展开。
        let t0 = Date()
        wheel.hoverEdgeEntry(true, at: CGPoint(x: 8, y: 6), now: t0)
        wheel.hoverEdgeEntry(true, at: CGPoint(x: 8, y: 22), now: t0.addingTimeInterval(0.03))
        wheel.hoverEdgeEntry(true, at: CGPoint(x: 8, y: 8), now: t0.addingTimeInterval(0.06))
        try await Task.sleep(for: .milliseconds(90))
        #expect(wheel.edgeHidden)

        // 停顿后恢复熊猫。
        try await waitUntil("dwell restores the panda") { !wheel.edgeHidden && !wheel.expanded }

        // 拖动其他对象（鼠标按下）经过入口不恢复。
        wheel.toggle()  // 关闭再打开，回到贴边入口状态
        wheel.toggle()
        #expect(wheel.edgeHidden)
        wheel.pointerButtonsPressed = { true }
        wheel.hoverEdgeEntry(true, at: CGPoint(x: 8, y: 16), now: Date())
        try await Task.sleep(for: .milliseconds(200))
        #expect(wheel.edgeHidden)
        wheel.pointerButtonsPressed = { false }

        // 从小入口明确朝内移动：提前展开，不等待停留。
        wheel.toggle()
        wheel.toggle()
        #expect(wheel.edgeHidden)
        let t1 = Date()
        wheel.hoverEdgeEntry(true, at: CGPoint(x: 8, y: 16), now: t1)
        wheel.hoverEdgeEntry(true, at: CGPoint(x: 14, y: 16), now: t1.addingTimeInterval(0.05))
        #expect(wheel.expanded && !wheel.edgeHidden)

        // 点击入口立即固定。
        wheel.toggle()
        wheel.toggle()
        #expect(wheel.edgeHidden)
        wheel.pointerLocation = { CGPoint(x: area.minX + 8, y: area.midY) }
        wheel.edgeDragChanged()
        wheel.dragEnded()
        #expect(wheel.pinned && wheel.expanded && !wheel.edgeHidden)
    }

    @Test func sectorHitCoversWholeSectorOuterToleranceAndHysteresis() {
        let d = ProjectWheelController.diameter
        let center = CGPoint(x: d / 2, y: d / 2)
        #expect(WheelSector.index(at: center, count: 4) == nil)
        #expect(WheelSector.index(at: CGPoint(x: center.x, y: center.y - 50), count: 4) == 0)
        #expect(WheelSector.index(at: CGPoint(x: center.x + 50, y: center.y), count: 4) == 1)
        #expect(WheelSector.index(at: CGPoint(x: center.x, y: center.y + 50), count: 4) == 2)
        #expect(WheelSector.index(at: CGPoint(x: center.x - 50, y: center.y), count: 4) == 3)
        // 允许稍微越过外缘，但不能无限扩大。
        #expect(WheelSector.index(at: CGPoint(x: center.x + 61, y: center.y), count: 4) == 1)
        #expect(WheelSector.index(at: CGPoint(x: center.x + 64, y: center.y), count: 4) == nil)
        // 边界附近轻微抖动保持当前扇区；明显离开后切换。
        let angle = 52.0 * Double.pi / 180
        let nearBoundary = CGPoint(x: center.x + 50 * sin(angle), y: center.y - 50 * cos(angle))
        #expect(WheelSector.index(at: nearBoundary, count: 4, hysteresisDegrees: 0, preferred: nil) == 1)
        #expect(WheelSector.index(at: nearBoundary, count: 4, hysteresisDegrees: 8, preferred: 0) == 0)
        let clearlyOther = CGPoint(x: center.x + 50 * sin(1.2), y: center.y - 50 * cos(1.2))
        #expect(WheelSector.index(at: clearlyOther, count: 4, hysteresisDegrees: 8, preferred: 0) == 1)
    }

    @Test func flyoutRoutingPrefersDirectionThenNeighborAndKeepsPlacementStable() {
        let area = CGRect(x: 0, y: 0, width: 800, height: 700)
        let size = CGSize(width: 180, height: 200)
        let centerDisk = CGRect(x: 340, y: 300, width: 116, height: 116)
        // 原方向能放下时优先原方向。
        let right = ProjectWheelController.flyoutFrame(disk: centerDisk, size: size, area: area, angle: 0)
        #expect(right.minX == centerDisk.maxX)
        let top = ProjectWheelController.flyoutFrame(disk: centerDisk, size: size, area: area, angle: -.pi / 2)
        #expect(top.minY == centerDisk.maxY)
        // 右边缘原方向放不下时优先邻侧（上方），并保持不越界。
        let rightEdge = CGRect(x: 684, y: 300, width: 116, height: 116)
        let fallback = ProjectWheelController.flyoutFrame(disk: rightEdge, size: size, area: area, angle: 0)
        #expect(area.contains(fallback))
        #expect(!fallback.intersects(rightEdge))
        #expect(fallback.minY == rightEdge.maxY)
        // 指针靠近轮盘时优先更近的可行邻侧（首末行路径更短）。
        let pointer = CGPoint(x: 680, y: 358)
        let nearLeft = ProjectWheelController.flyoutFrame(disk: rightEdge, size: size, area: area, angle: 0, pointer: pointer)
        #expect(nearLeft.maxX == rightEdge.minX)
        // 同一锚点重复计算稳定，不跳位。
        #expect(nearLeft == ProjectWheelController.flyoutFrame(disk: rightEdge, size: size, area: area, angle: 0, pointer: pointer))
        // 四角与负坐标多屏区域都不越界，且不与轮盘相交。
        let multi = CGRect(x: -1440, y: 58, width: 1440, height: 870)
        let disk = CGRect(x: multi.minX, y: multi.minY, width: 116, height: 116)
        for angle in stride(from: 0.0, to: 2 * Double.pi, by: Double.pi / 2) {
            let frame = ProjectWheelController.flyoutFrame(disk: disk, size: size, area: multi, angle: angle)
            #expect(multi.contains(frame))
            #expect(!frame.intersects(disk))
        }
        // 接近屏幕高度的长列表也能选到完整可用的方向，且保持在可用区域内。
        let tall = CGSize(width: 180, height: 620)
        for angle in [0.0, Double.pi / 2, Double.pi, -Double.pi / 2] {
            let frame = ProjectWheelController.flyoutFrame(disk: centerDisk, size: tall, area: area, angle: angle)
            #expect(area.contains(frame))
            #expect(!frame.intersects(centerDisk))
        }
    }

    @Test func corridorKeepsListAcrossGapAndDirectClickSwitchesImmediately() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let area = try #require(NSScreen.main).visibleFrame
        defaults.set(NSStringFromPoint(CGPoint(x: area.midX, y: area.midY)), forKey: "MusterProjectWheelCenter")
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        let clock = VirtualHoverClock()
        clock.install(on: wheel)
        wheel.pointerLocation = { CGPoint(x: area.midX, y: area.midY) }
        for index in 0..<6 { _ = wheel.preferences.addWebsite("https://site\(index).example.org") }
        let previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        wheel.toggleExpanded()
        let disk = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous)).frame
        wheel.activateModule(.websites, at: CGPoint(x: disk.midX + 41, y: disk.midY))
        let flyout = try #require(TestUIEnvironment.window(MusterWindowID.wheelFlyout, since: previous)).frame
        // 静态隐形通道：空隙与相邻扇区路径在内，反方向在外。
        let gapPoint = CGPoint(x: (disk.maxX + flyout.minX) / 2, y: (disk.midY + flyout.midY) / 2)
        if flyout.minX >= disk.maxX {
            #expect(ProjectWheelController.corridorContains(gapPoint, anchor: CGPoint(x: disk.midX, y: disk.midY),
                angle: WheelModule.websites.sector.angle, flyout: flyout))
        }
        #expect(!ProjectWheelController.corridorContains(CGPoint(x: disk.midX - 40, y: disk.midY - 40),
            anchor: CGPoint(x: disk.midX, y: disk.midY), angle: WheelModule.websites.sector.angle, flyout: flyout))
        #expect(recorder?.isPresented(try #require(TestUIEnvironment.window(MusterWindowID.wheelFlyout, since: previous))) == true || TestUIEnvironment.allowsRealWindows)

        // 轻微回摆后继续靠近：列表保持；明显转向其他图标后切换。
        let near = CGPoint(x: disk.midX + 35, y: disk.midY)
        wheel.hoverModule(.projects, at: near)
        wheel.hoverModule(.projects, at: CGPoint(x: near.x - 2, y: near.y))
        wheel.hoverModule(.projects, at: CGPoint(x: near.x + 10, y: near.y))
        // 虚拟时钟只推进一个事件步，慢机器不会把它拉长到越过 210ms 保护窗口。
        await clock.advance(by: .milliseconds(60))
        #expect(wheel.activeModule == .websites)

        // 直接点击立即切换，不需要停留。
        let projectsPoint = CGPoint(x: disk.midX, y: disk.midY + 41)
        wheel.tapRing(.projects, at: projectsPoint)
        #expect(wheel.activeModule == .projects)

        // 明显转向另一图标并停留后切换；先回 websites 再转向 projects 外侧。
        wheel.activateModule(.websites, at: near)
        #expect(wheel.activeModule == .websites)
        let away = CGPoint(x: disk.midX, y: disk.midY + 50)
        wheel.hoverModule(.projects, at: away)
        await clock.advance(by: .milliseconds(300))
        #expect(wheel.activeModule == .projects)
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func escapeCancelsPendingHoverAndSuppressesReopenUntilPointerLeaves() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let area = try #require(NSScreen.main).visibleFrame
        let anchor = CGPoint(x: area.midX, y: area.midY)
        defaults.set(NSStringFromPoint(anchor), forKey: "MusterProjectWheelCenter")
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        wheel.pointerLocation = { anchor }
        let previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        let panel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        wheel.enteredHub(at: anchor)
        wheel.hoverModule(.projects, at: CGPoint(x: anchor.x, y: anchor.y + 41))
        let escape = try keyEvent(53, windowNumber: panel.windowNumber)
        panel.sendEvent(escape)
        #expect(!wheel.expanded && !wheel.pinned && wheel.activeModule == nil && wheel.hoveredModule == nil)
        try await Task.sleep(for: .milliseconds(180))
        #expect(wheel.activeModule == nil)

        // 指针未离开中心时不自动重开，离开后重新进入可唤起。
        wheel.pointerLocation = { anchor }
        wheel.hoverHub(true)
        try await Task.sleep(for: .milliseconds(220))
        #expect(!wheel.expanded)
        wheel.pointerLocation = { CGPoint(x: anchor.x + 300, y: anchor.y) }
        wheel.track(false)
        wheel.hoverHub(true)
        try await waitUntil("re-entering after leaving expands again") { wheel.expanded }

        // 显式点击/快捷键操作不受抑制影响；点外部/Esc 收起。
        wheel.handleOutsideDismiss()
        #expect(!wheel.expanded && !wheel.pinned)
        wheel.toggleExpanded()
        #expect(wheel.expanded && wheel.pinned)
        wheel.handleOutsideDismiss()
        #expect(!wheel.expanded && !wheel.pinned)
        _ = recorder
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func menuTrackingKeepsListOpenAndContextActionsUseInjectedOpener() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let (model, wheel, recorder, folder) = try await makeProjectWheel(root, defaults)
        defer { if wheel.isVisible { wheel.toggle() } }
        let area = try #require(NSScreen.main).visibleFrame
        let anchor = CGPoint(x: area.midX, y: area.midY)
        defaults.set(NSStringFromPoint(anchor), forKey: "MusterProjectWheelCenter")
        wheel.pointerLocation = { CGPoint(x: area.midX + 400, y: area.midY + 300) }
        wheel.toggle()
        wheel.enteredHub(at: anchor)
        wheel.activateModule(.projects, at: anchor)
        // 打开右键菜单期间不收起；菜单关闭且指针离开后才收起。
        wheel.appNotifications.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        wheel.track(false)
        try await Task.sleep(for: .milliseconds(260))
        #expect(wheel.expanded && wheel.activeModule == .projects)
        wheel.appNotifications.post(name: NSMenu.didEndTrackingNotification, object: nil)
        try await waitUntil("leaving after the menu closes collapses the preview") { !wheel.expanded }

        // 注入的打开器：缺失应用按原逻辑降级到系统默认并提示；存在时按指定应用打开。
        var directOpen: [String] = []
        var appOpens: [(String, String)] = []
        var pending: (@MainActor (Bool, String?) -> Void)?
        wheel.opener = ExternalOpener(
            applicationURL: { id in id == "com.apple.finder" ? URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app") : nil },
            openURL: { url in directOpen.append(url.path); return true },
            openWithApplication: { url, app, completion in
                appOpens.append((url.path, app.lastPathComponent)); pending = completion
            })
        let entry = WheelProject(id: folder.path, name: "Project")
        wheel.open(entry, bundleID: "com.microsoft.VSCode")
        #expect(directOpen == [folder.path])
        #expect(wheel.noticeIsError == false)
        #expect(appOpens.isEmpty)
        let blinkBefore = wheel.blinkRequest
        wheel.open(entry, bundleID: "com.apple.finder")
        #expect(appOpens.count == 1 && appOpens.first?.0 == folder.path && appOpens.first?.1 == "Finder.app")
        pending?(true, nil)
        try await waitUntil("async open success blinks") { wheel.blinkRequest != blinkBefore }

        // 移出快捷列表不删除项目记录和目录。
        #expect(wheel.visibleEntries.contains { $0.id == folder.path })
        wheel.removeQuickProject(entry)
        try await waitUntil("project leaves the quick list") {
            model.projects.projects.first { $0.path == folder.path }?.record?.wheelMember != true
        }
        #expect(FileManager.default.fileExists(atPath: folder.path))
        _ = recorder
    }

    @Test func pinnedListDragReorderPersistsProjectsAndWebsites() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        TestUIEnvironment.configure(wheel)
        let prefs = wheel.preferences
        prefs.reconcileProjects(["a", "b", "c"])
        // 项目排序沿用原 WheelProjectOrder 配置与持久化接口。
        prefs.moveProject("a", to: "c")
        #expect(prefs.projectOrder == ["b", "c", "a"])
        #expect(WheelPreferences(defaults: defaults).projectOrder == ["b", "c", "a"])
        prefs.moveProject("b", to: "b")
        prefs.moveProject("missing", to: "a")
        #expect(prefs.projectOrder == ["b", "c", "a"])

        for index in 0..<3 { #expect(prefs.addWebsite("example.org/path/\(index)", name: "Alias \(index)")) }
        let urls = prefs.websites
        wheel.moveEntry(module: .websites, from: 0, to: 2)
        let moved = prefs.websites
        #expect(moved == [urls[1], urls[2], urls[0]])
        #expect(moved.map { prefs.websiteLabel($0) } == ["Alias 1", "Alias 2", "Alias 0"])
        let reloaded = WheelPreferences(defaults: defaults)
        #expect(reloaded.websites == moved)
        #expect(reloaded.websiteLabel(urls[0]) == "Alias 0")
        // 无效拖动不改动数据。
        wheel.moveEntry(module: .websites, from: 0, to: 0)
        wheel.moveEntry(module: .websites, from: 8, to: 0)
        #expect(prefs.websites == moved)
    }

    @Test func temporarySummonRestoresDockAndNeverPersistsDuringDrag() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let (model, wheel, recorder, _) = try await makeProjectWheel(root, defaults, sites: ["https://one.example.org", "https://two.example.org"])
        defer { if wheel.isVisible { wheel.toggle() } }
        let area = try #require(NSScreen.main).visibleFrame
        let dock = CGPoint(x: area.midX, y: area.midY)
        defaults.set(NSStringFromPoint(dock), forKey: "MusterProjectWheelCenter")
        wheel.pointerLocation = { dock }
        let previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        // 从隐藏状态临时唤起：避边、不改偏好，短按保持展开等点击。
        let pointer = CGPoint(x: area.minX + 4, y: area.maxY - 4)
        let t0 = now
        wheel.beginTemporarySummon(at: pointer, now: t0)
        #expect(wheel.temporaryActive && wheel.expanded && !wheel.pinned)
        let panel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        #expect(area.contains(panel.frame))
        // 临时态把轮盘中心避边内缩（外围留 6pt），不贴边触发自动隐藏。
        #expect(panel.frame.midX >= area.minX + ProjectWheelController.diameter / 2 + 6 - 0.5)
        #expect(panel.frame.midY <= area.maxY - ProjectWheelController.diameter / 2 - 6 + 0.5)
        #expect(panel.frame.midY >= area.minY + ProjectWheelController.diameter / 2 + 6 - 0.5)
        #expect(defaults.string(forKey: "MusterProjectWheelCenter") == NSStringFromPoint(dock))
        wheel.beginTemporarySummon(at: CGPoint(x: area.midX, y: area.midY), now: t0)  // 重复按键忽略
        wheel.endTemporarySummon(pointer: pointer, now: t0.addingTimeInterval(0.1))
        #expect(wheel.temporaryActive && wheel.expanded && wheel.activeModule == nil)
        wheel.dismissTemporary()
        #expect(!wheel.temporaryActive && !wheel.isVisible)
        #expect(defaults.string(forKey: "MusterProjectWheelCenter") == NSStringFromPoint(dock))

        // 拖拽不写偏好，收起后恢复原停靠位置。
        let previous2 = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        let start = CGPoint(x: area.midX, y: area.midY)
        wheel.beginTemporarySummon(at: start, now: t0)
        let tempPanel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous2))
        let tempFrame = tempPanel.frame
        wheel.pointerLocation = { CGPoint(x: start.x + 40, y: start.y + 20) }
        wheel.beginTemporarySummon(at: start, now: t0)
        wheel.dragChanged()
        wheel.pointerLocation = { CGPoint(x: start.x + 10, y: start.y + 5) }
        wheel.dragChanged()
        wheel.dragEnded()
        #expect(defaults.string(forKey: "MusterProjectWheelCenter") == NSStringFromPoint(dock))
        wheel.dismissTemporary()
        #expect(!wheel.temporaryActive && !wheel.isVisible)
        _ = tempFrame

        // 原停靠可见：临时唤起后收起恢复原位与展开状态。
        defaults.set(NSStringFromPoint(dock), forKey: "MusterProjectWheelCenter")
        let homeModel = PanelModel(projectDefaults: defaults)
        let home = homeModel.projects.wheel
        let homeRecorder = TestUIEnvironment.configure(home)
        home.pointerLocation = { CGPoint(x: area.maxX - 20, y: area.maxY - 20) }
        let previous3 = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        home.toggle()
        defer { if home.isVisible { home.toggle() } }
        let homePanel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous3))
        let homeFrame = homePanel.frame
        home.beginTemporarySummon(at: CGPoint(x: area.minX + 40, y: area.maxY - 40), now: t0)
        #expect(home.temporaryActive && homePanel.frame != homeFrame)
        home.dismissTemporary()
        #expect(!home.temporaryActive && homePanel.frame == homeFrame)
        _ = recorder; _ = homeRecorder
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func temporaryHoldReleaseExecutesOnlySpecificHitRowOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let (model, wheel, recorder, _) = try await makeProjectWheel(root, defaults,
            sites: ["https://one.example.org", "https://two.example.org", "https://three.example.org"])
        defer { if wheel.isVisible { wheel.toggle() } }
        let area = try #require(NSScreen.main).visibleFrame
        let pointer = CGPoint(x: area.midX, y: area.midY)
        wheel.pointerLocation = { pointer }
        var opened: [String] = []
        wheel.opener = ExternalOpener(applicationURL: { _ in nil },
            openURL: { opened.append($0.absoluteString); return true },
            openWithApplication: { _, _, _ in Issue.record("unexpected app open") })
        let t0 = now

        func beginHold() throws -> (center: CGPoint, previous: Set<ObjectIdentifier>) {
            let previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
            wheel.beginTemporarySummon(at: pointer, now: t0)
            let panel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
            return (CGPoint(x: panel.frame.midX, y: panel.frame.midY), previous)
        }

        // 列表标题/扇区/中心松开都不得默认执行首行。
        var session = try beginHold()
        let rightSector = CGPoint(x: session.center.x + 50, y: session.center.y)
        wheel.updateTemporaryPointer(at: rightSector)
        #expect(wheel.activeModule == .websites)
        let flyout = try #require(TestUIEnvironment.window(MusterWindowID.wheelFlyout, since: session.previous))
        let titlePoint = CGPoint(x: flyout.frame.midX, y: flyout.frame.maxY - 14)
        wheel.updateTemporaryPointer(at: titlePoint)
        #expect(wheel.pointerRow == nil && wheel.hoveredModule == .websites)
        wheel.endTemporarySummon(pointer: titlePoint, now: t0.addingTimeInterval(0.6))
        #expect(opened.isEmpty)
        wheel.dismissTemporary()

        session = try beginHold()
        let sector2 = CGPoint(x: session.center.x + 50, y: session.center.y)
        wheel.updateTemporaryPointer(at: sector2)
        #expect(wheel.activeModule == .websites)
        wheel.endTemporarySummon(pointer: sector2, now: t0.addingTimeInterval(0.6))
        #expect(opened.isEmpty)
        wheel.dismissTemporary()

        session = try beginHold()
        wheel.endTemporarySummon(pointer: session.center, now: t0.addingTimeInterval(0.6))
        #expect(opened.isEmpty)
        wheel.dismissTemporary()

        // 滑到列表第二行（非首行）松开：只执行该行一次，不执行首行。
        session = try beginHold()
        let sector3 = CGPoint(x: session.center.x + 50, y: session.center.y)
        wheel.updateTemporaryPointer(at: sector3)
        let flyout3 = try #require(TestUIEnvironment.window(MusterWindowID.wheelFlyout, since: session.previous))
        let row1 = ProjectWheelController.flyoutRowFrame(in: flyout3.frame, index: 1, rowHeight: 28)
        let rowPoint = CGPoint(x: row1.midX, y: row1.midY)
        wheel.updateTemporaryPointer(at: rowPoint)
        #expect(wheel.pointerRow == 1 && wheel.hoveredModule == .websites)
        wheel.endTemporarySummon(pointer: rowPoint, now: t0.addingTimeInterval(0.6))
        #expect(opened == ["https://two.example.org"])
        wheel.endTemporarySummon(pointer: rowPoint, now: t0.addingTimeInterval(0.7))
        #expect(opened == ["https://two.example.org"])
        _ = recorder
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func temporaryHoldExecutesNonFirstProjectAndClipboardRow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        // 项目：两行中的第二行。
        let first = root.appendingPathComponent("one")
        let second = root.appendingPathComponent("two")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let store = ProjectStore(url: root.appendingPathComponent("projects.json"))
        _ = try await store.add(first.path)
        _ = try await store.add(second.path)
        _ = try await store.setWheelMember(first.path, true)
        _ = try await store.setWheelMember(second.path, true)
        defaults.set([first.path, second.path], forKey: "WheelProjectOrder")
        let model = PanelModel(projectStore: store, projectDefaults: defaults)
        model.projects.load()
        await model.projects.operationTask?.value
        let wheel = model.projects.wheel
        _ = TestUIEnvironment.configure(wheel)
        defer { if wheel.isVisible { wheel.toggle() } }
        let area = try #require(NSScreen.main).visibleFrame
        var pointer = CGPoint(x: area.midX, y: area.midY)
        wheel.pointerLocation = { pointer }
        var openedPaths: [String] = []
        wheel.opener = ExternalOpener(applicationURL: { _ in nil },
            openURL: { openedPaths.append($0.path); return true },
            openWithApplication: { _, _, _ in Issue.record("unexpected app open") })
        let t0 = now
        var previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.beginTemporarySummon(at: pointer, now: t0)
        let panel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        wheel.updateTemporaryPointer(at: CGPoint(x: center.x, y: center.y + 50))  // projects 扇区
        #expect(wheel.activeModule == .projects)
        let projectsFlyout = try #require(TestUIEnvironment.window(MusterWindowID.wheelFlyout, since: previous))
        let projectRow1 = ProjectWheelController.flyoutRowFrame(in: projectsFlyout.frame, index: 1, rowHeight: 28)
        pointer = CGPoint(x: projectRow1.midX, y: projectRow1.midY)
        wheel.updateTemporaryPointer(at: pointer)
        #expect(wheel.pointerRow == 1)
        wheel.endTemporarySummon(pointer: pointer, now: t0.addingTimeInterval(0.6))
        #expect(openedPaths == [second.path])
        wheel.endTemporarySummon(pointer: pointer, now: t0.addingTimeInterval(0.7))
        #expect(openedPaths == [second.path])

        // 剪贴板：独立 pasteboard 上的第二行。
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let suite2 = UUID().uuidString
        let defaults2 = try #require(UserDefaults(suiteName: suite2))
        defer { defaults2.removePersistentDomain(forName: suite2) }
        let model2 = PanelModel(projectDefaults: defaults2)
        let wheel2 = ProjectWheelController(projects: model2.projects, defaults: defaults2, board: board)
        _ = TestUIEnvironment.configure(wheel2)
        let prefs = wheel2.preferences
        defer {
            if wheel2.isVisible { wheel2.toggle() }
            prefs.setRecording(false)
        }
        prefs.setRecording(true)
        board.clearContents(); board.setString("clip-one", forType: .string); prefs.sample()
        board.clearContents(); board.setString("clip-two", forType: .string); prefs.sample()
        #expect(prefs.clips == ["clip-two", "clip-one"])
        var clipPointer = CGPoint(x: area.midX, y: area.midY)
        wheel2.pointerLocation = { clipPointer }
        previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel2.beginTemporarySummon(at: clipPointer, now: t0)
        let clipPanel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        let clipCenter = CGPoint(x: clipPanel.frame.midX, y: clipPanel.frame.midY)
        wheel2.updateTemporaryPointer(at: CGPoint(x: clipCenter.x, y: clipCenter.y - 50))  // clipboard 扇区
        #expect(wheel2.activeModule == .clipboard)
        let clipFlyout = try #require(TestUIEnvironment.window(MusterWindowID.wheelFlyout, since: previous))
        let clipRow1 = ProjectWheelController.flyoutRowFrame(in: clipFlyout.frame, index: 1, rowHeight: 28)
        clipPointer = CGPoint(x: clipRow1.midX, y: clipRow1.midY)
        wheel2.updateTemporaryPointer(at: clipPointer)
        #expect(wheel2.pointerRow == 1)
        let generations = board.changeCount
        wheel2.endTemporarySummon(pointer: clipPointer, now: t0.addingTimeInterval(0.6))
        #expect(board.string(forType: .string) == "clip-one")
        #expect(board.changeCount > generations)
        let after = board.changeCount
        wheel2.endTemporarySummon(pointer: clipPointer, now: t0.addingTimeInterval(0.7))
        #expect(board.changeCount == after)
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func temporaryHoldCancelledByEscapeAppSwitchOrNeedsHold() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let area = try #require(NSScreen.main).visibleFrame
        let pointer = CGPoint(x: area.midX, y: area.midY)
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        _ = TestUIEnvironment.configure(wheel)
        wheel.pointerLocation = { pointer }
        for index in 0..<3 { _ = wheel.preferences.addWebsite("https://site\(index).example.org") }
        defer { if wheel.isVisible { wheel.toggle() } }
        let t0 = now
        let previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.beginTemporarySummon(at: pointer, now: t0)
        let panel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        let rightSector = CGPoint(x: center.x + 50, y: center.y)
        wheel.updateTemporaryPointer(at: rightSector)
        wheel.handleEscape()
        #expect(!wheel.temporaryActive && !wheel.isVisible)
        wheel.endTemporarySummon(pointer: rightSector, now: t0.addingTimeInterval(0.8))
        #expect(wheel.activeModule == nil)

        // 切换应用到其他应用时取消临时态，松开不执行。
        wheel.beginTemporarySummon(at: pointer, now: t0)
        wheel.updateTemporaryPointer(at: rightSector)
        wheel.handleOutsideDismiss()
        #expect(!wheel.temporaryActive)
        wheel.endTemporarySummon(pointer: rightSector, now: t0.addingTimeInterval(0.9))
        #expect(wheel.activeModule == nil)

        // 短按（未达按住时长且移动很小）保持展开等点击，不执行。
        wheel.beginTemporarySummon(at: pointer, now: t0)
        wheel.endTemporarySummon(pointer: pointer, now: t0.addingTimeInterval(0.1))
        #expect(wheel.temporaryActive && wheel.expanded && wheel.activeModule == nil)
        wheel.dismissTemporary()
    }

    @Test func keyboardNavigationMapsFourModulesMovesRowsConfirmsAndCancels() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let (model, wheel, recorder, _) = try await makeProjectWheel(root, defaults,
            sites: ["https://one.example.org", "https://two.example.org", "https://three.example.org"])
        defer { if wheel.isVisible { wheel.toggle() } }
        let area = try #require(NSScreen.main).visibleFrame
        wheel.pointerLocation = { CGPoint(x: area.midX, y: area.midY) }
        var opened: [String] = []
        wheel.opener = ExternalOpener(applicationURL: { _ in nil },
            openURL: { opened.append($0.absoluteString); return true },
            openWithApplication: { _, _, _ in Issue.record("unexpected app open") })
        var openedPage: PanelModel.ManagementPage?
        wheel.onOpenPage = { page, _ in openedPage = page }
        defer { wheel.onOpenPage = nil }

        // 主动快捷键唤起后才能接管键盘；普通悬停不 makeKey。
        let previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        let t0 = now
        wheel.beginTemporarySummon(at: CGPoint(x: area.midX, y: area.midY), now: t0)
        wheel.endTemporarySummon(pointer: CGPoint(x: area.midX, y: area.midY), now: t0.addingTimeInterval(0.1))
        let panel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        #expect(recorder?.count(.makeKey, for: panel) == 1 || TestUIEnvironment.allowsRealWindows)
        #expect(wheel.temporaryActive && wheel.expanded)

        // 方向键对应四模块：右→网站列表第一行。
        #expect(wheel.handleKeyDown(try keyEvent(124, windowNumber: panel.windowNumber)))
        #expect(wheel.activeModule == .websites && wheel.keyboardRow == 0)
        // 列表内上下移动选项。
        _ = wheel.handleKeyDown(try keyEvent(125, windowNumber: panel.windowNumber))
        #expect(wheel.keyboardRow == 1)
        _ = wheel.handleKeyDown(try keyEvent(126, windowNumber: panel.windowNumber))
        #expect(wheel.keyboardRow == 0)
        _ = wheel.handleKeyDown(try keyEvent(125, windowNumber: panel.windowNumber))
        // Return 确认执行当前选项一次。
        _ = wheel.handleKeyDown(try keyEvent(36, windowNumber: panel.windowNumber))
        #expect(opened.count == 1 && opened.first == "https://two.example.org")
        wheel.dismissTemporary()

        // 左→聊天；Return 打开聊天页。
        wheel.beginTemporarySummon(at: CGPoint(x: area.midX, y: area.midY), now: t0)
        wheel.endTemporarySummon(pointer: CGPoint(x: area.midX, y: area.midY), now: t0.addingTimeInterval(0.1))
        _ = wheel.handleKeyDown(try keyEvent(123, windowNumber: panel.windowNumber))
        #expect(wheel.keyboardModule == .chat && wheel.activeModule == nil)
        _ = wheel.handleKeyDown(try keyEvent(36, windowNumber: panel.windowNumber))
        #expect(openedPage == .chat)
        wheel.dismissTemporary()

        // 上→项目列表；Esc 取消且不执行任何打开。
        wheel.onOpenPage = { page, _ in openedPage = page }
        let openedBefore = opened.count
        wheel.beginTemporarySummon(at: CGPoint(x: area.midX, y: area.midY), now: t0)
        wheel.endTemporarySummon(pointer: CGPoint(x: area.midX, y: area.midY), now: t0.addingTimeInterval(0.1))
        _ = wheel.handleKeyDown(try keyEvent(126, windowNumber: panel.windowNumber))
        #expect(wheel.activeModule == .projects && wheel.keyboardRow == 0)
        _ = wheel.handleKeyDown(try keyEvent(53, windowNumber: panel.windowNumber))
        #expect(!wheel.isVisible && wheel.activeModule == nil && opened.count == openedBefore)
        wheel.dismissTemporary()

        // 鼠标移动接管高亮，清除键盘行选择。
        wheel.beginTemporarySummon(at: CGPoint(x: area.midX, y: area.midY), now: t0)
        wheel.endTemporarySummon(pointer: CGPoint(x: area.midX, y: area.midY), now: t0.addingTimeInterval(0.1))
        _ = wheel.handleKeyDown(try keyEvent(124, windowNumber: panel.windowNumber))
        #expect(wheel.keyboardRow == 0)
        wheel.hoverModule(.projects, at: CGPoint(x: area.midX, y: area.midY + 40))
        #expect(wheel.keyboardRow == nil)

        // 普通悬停展开不申请键盘焦点。
        wheel.dismissTemporary()
        let previous2 = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.pointerLocation = { CGPoint(x: area.minX + 20, y: area.minY + 20) }
        wheel.toggle()
        wheel.enteredHub(at: CGPoint(x: area.midX, y: area.midY))
        let plainPanel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous2))
        #expect(recorder?.count(.makeKey, for: plainPanel) == 0 || TestUIEnvironment.allowsRealWindows)
        #expect(!plainPanel.isKeyWindow)
        _ = recorder
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func slowDiagonalTransitKeepsListBeyondFixedTimeScales() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let area = try #require(NSScreen.main).visibleFrame
        let anchor = CGPoint(x: area.midX, y: area.midY)
        defaults.set(NSStringFromPoint(anchor), forKey: "MusterProjectWheelCenter")
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        _ = TestUIEnvironment.configure(wheel)
        let clock = VirtualHoverClock()
        clock.install(on: wheel)
        wheel.pointerLocation = { CGPoint(x: area.minX + 10, y: area.maxY - 10) }
        let previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        wheel.toggleExpanded()
        let disk = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous)).frame
        wheel.activateModule(.projects, at: CGPoint(x: disk.midX, y: disk.midY + 41))
        let flyout = try #require(TestUIEnvironment.window(MusterWindowID.wheelFlyout, since: previous)).frame
        #expect(flyout.minY >= disk.maxY - 1)
        let center = CGPoint(x: disk.midX, y: disk.midY)
        let start = CGPoint(x: center.x, y: center.y + 25)
        wheel.hoverModule(.projects, at: start)
        // 约 4 秒的慢速斜移（覆盖 250/1200/3900ms 尺度）：虚拟时钟按 140ms 步进，
        // 每步只净接近约 1.1pt，因此每步都必须续期 210ms 保护窗口，否则会中途切走。
        let step = Duration.milliseconds(140)
        var point = start
        var steps = 0
        var elapsed = Duration.zero
        while elapsed < .milliseconds(3950) && point.y < flyout.minY - 2 {
            point = CGPoint(x: point.x + 0.2, y: point.y + 1.1)
            wheel.hoverModule(.websites, at: point)
            await clock.advance(by: step)
            elapsed += step
            #expect(wheel.activeModule == .projects)
            steps += 1
        }
        #expect(steps >= 25 && elapsed >= .milliseconds(3900), "expected a >3.9s transit")
        #expect(wheel.activeModule == .projects)
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func summonSettingsDefaultOffValidateShortcutPersistAndFallbackWithoutPermission() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)
        #expect(!store.wheelSummonEnabled && !store.wheelSummonMiddleButtonEnabled && !store.wheelSummonSideButtonEnabled)
        #expect(store.wheelSummonShortcut == .defaultSummon)
        #expect(KeyShortcut.quickPanel.conflictsWithQuickPanel)
        #expect(!KeyShortcut.defaultSummon.conflictsWithQuickPanel)
        #expect(KeyShortcut.defaultSummon.hasModifier && !KeyShortcut(keyCode: 13, modifiers: 0).hasModifier)
        #expect(KeyShortcut.defaultSummon.display.contains("⌃") && KeyShortcut.defaultSummon.display.contains("⌥"))
        #expect(KeyShortcut.defaultSummon.display.hasSuffix("W"))
        store.wheelSummonEnabled = true
        store.wheelSummonShortcut = KeyShortcut(keyCode: 2, modifiers: UInt32(cmdKey))
        store.wheelSummonMiddleButtonEnabled = true
        store.wheelSummonSideButtonEnabled = true
        let reloaded = SettingsStore(defaults: defaults)
        #expect(reloaded.wheelSummonEnabled && reloaded.wheelSummonMiddleButtonEnabled && reloaded.wheelSummonSideButtonEnabled)
        #expect(reloaded.wheelSummonShortcut == KeyShortcut(keyCode: 2, modifiers: UInt32(cmdKey)))

        #expect(WheelSummonCoordinator.matchesMouseButton(2, middle: true, side: false))
        #expect(!WheelSummonCoordinator.matchesMouseButton(2, middle: false, side: true))
        #expect(WheelSummonCoordinator.matchesMouseButton(3, middle: false, side: true))
        #expect(WheelSummonCoordinator.matchesMouseButton(4, middle: false, side: true))
        #expect(!WheelSummonCoordinator.matchesMouseButton(0, middle: true, side: true))

        // 冲突快捷键不注册并报错；鼠标按钮无权限时只提示、不安装监听（不弹系统授权）。
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        _ = TestUIEnvironment.configure(wheel)
        let conflicting = SettingsStore(defaults: defaults)
        conflicting.wheelSummonEnabled = true
        conflicting.wheelSummonShortcut = .quickPanel
        conflicting.wheelSummonMiddleButtonEnabled = true
        conflicting.wheelSummonSideButtonEnabled = false
        let coordinator = WheelSummonCoordinator(wheel: wheel, settings: conflicting,
            pointerLocation: { CGPoint(x: 10, y: 10) }, permissionGranted: { false })
        coordinator.start()
        defer { coordinator.stop() }
        #expect(conflicting.wheelSummonError != nil)
        #expect(!coordinator.mouseMonitorInstalled)
        #expect(coordinator.permissionNotice != nil)
    }

    @Test func previewEscapeWatcherCancelsWithoutFocusAndStopsOnPin() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let area = try #require(NSScreen.main).visibleFrame
        let anchor = CGPoint(x: area.midX, y: area.midY)
        defaults.set(NSStringFromPoint(anchor), forKey: "MusterProjectWheelCenter")
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        let spy = EscapeWatcherSpy()
        wheel.escapeWatcher = spy.watcher
        wheel.pointerLocation = { CGPoint(x: area.midX + 400, y: area.midY + 300) }
        let previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        let panel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        wheel.enteredHub(at: anchor)
        #expect(wheel.expanded && !wheel.pinned)
        #expect(spy.starts == 1 && spy.stops == 0)
        if !TestUIEnvironment.allowsRealWindows {
            #expect(recorder?.count(.makeKey, for: panel) == 0)
            #expect(!panel.isKeyWindow)
            #expect(NSApplication.shared.activationPolicy() == .prohibited)
            #expect(!NSApplication.shared.isActive)
        }
        spy.fire()
        #expect(!wheel.expanded && !wheel.pinned)
        #expect(spy.stops == 1)
        if !TestUIEnvironment.allowsRealWindows { #expect(recorder?.count(.makeKey, for: panel) == 0) }

        // 固定态停止预览监听，改由面板自身 Esc 关闭（面板保持 key 权限来自显式 makeKey）。
        wheel.enteredHub(at: anchor)
        #expect(spy.starts == 2)
        wheel.toggleExpanded()
        #expect(wheel.expanded && wheel.pinned && spy.stops == 2)
        let escape = try keyEvent(53, windowNumber: panel.windowNumber)
        panel.sendEvent(escape)
        #expect(!wheel.expanded && !wheel.pinned)
        if !TestUIEnvironment.allowsRealWindows { #expect(recorder?.count(.makeKey, for: panel) == 1) }
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func summonDefaultOffDoesNotInstallMonitorsOrInterceptInput() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)
        #expect(!store.wheelSummonEnabled && !store.wheelSummonMiddleButtonEnabled && !store.wheelSummonSideButtonEnabled)
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        _ = TestUIEnvironment.configure(wheel)
        let coordinator = WheelSummonCoordinator(wheel: wheel, settings: store,
            pointerLocation: { CGPoint(x: 10, y: 10) }, permissionGranted: { true })
        coordinator.start()
        defer { coordinator.stop() }
        #expect(!coordinator.mouseMonitorInstalled && coordinator.permissionNotice == nil && store.wheelSummonError == nil)
        coordinator.mouseButtonDown(2)
        coordinator.mouseButtonDown(3)
        coordinator.mouseButtonDragged(2)
        coordinator.mouseButtonUp(2)
        coordinator.mouseButtonUp(3)
        coordinator.hotKeyPressed()
        coordinator.hotKeyReleased()
        #expect(!wheel.temporaryActive && !wheel.isVisible)
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func summonMouseAndHotKeyChainsExecuteSpecificRowOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let (_, wheel, recorder, _) = try await makeProjectWheel(root, defaults,
            sites: ["https://one.example.org", "https://two.example.org", "https://three.example.org"])
        defer { if wheel.isVisible { wheel.toggle() } }
        let area = try #require(NSScreen.main).visibleFrame
        var opened: [String] = []
        wheel.opener = ExternalOpener(applicationURL: { _ in nil },
            openURL: { opened.append($0.absoluteString); return true },
            openWithApplication: { _, _, _ in Issue.record("unexpected app open") })
        var pointer = CGPoint(x: area.midX, y: area.midY)
        wheel.pointerLocation = { pointer }
        let t0 = now

        // 鼠标中键按下→拖动→松开：走 coordinator 生产入口，但不安装真实全局监听。
        let suite2 = UUID().uuidString
        let mouseDefaults = try #require(UserDefaults(suiteName: suite2))
        defer { mouseDefaults.removePersistentDomain(forName: suite2) }
        let mouseSettings = SettingsStore(defaults: mouseDefaults)
        mouseSettings.wheelSummonMiddleButtonEnabled = true
        let mouseCoordinator = WheelSummonCoordinator(wheel: wheel, settings: mouseSettings,
            pointerLocation: { pointer }, permissionGranted: { false })
        var previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        mouseCoordinator.mouseButtonDown(2)
        #expect(wheel.temporaryActive)
        let panel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        pointer = CGPoint(x: center.x + 50, y: center.y)
        mouseCoordinator.mouseButtonDragged(2)
        #expect(wheel.activeModule == .websites && wheel.temporaryActive)
        let flyout = try #require(TestUIEnvironment.window(MusterWindowID.wheelFlyout, since: previous))
        let row1 = ProjectWheelController.flyoutRowFrame(in: flyout.frame, index: 1, rowHeight: 28)
        pointer = CGPoint(x: row1.midX, y: row1.midY)
        mouseCoordinator.mouseButtonDragged(2)
        #expect(wheel.pointerRow == 1)
        mouseCoordinator.mouseButtonUp(2)
        #expect(opened == ["https://two.example.org"])
        mouseCoordinator.mouseButtonUp(2)
        #expect(opened == ["https://two.example.org"])

        // 全局快捷键按下→移动→松开：直接调用生产回调入口（不 register Carbon 热键）。
        let suite3 = UUID().uuidString
        let keyDefaults = try #require(UserDefaults(suiteName: suite3))
        defer { keyDefaults.removePersistentDomain(forName: suite3) }
        let keySettings = SettingsStore(defaults: keyDefaults)
        keySettings.wheelSummonEnabled = true
        let keyCoordinator = WheelSummonCoordinator(wheel: wheel, settings: keySettings,
            pointerLocation: { pointer }, permissionGranted: { false })
        pointer = CGPoint(x: area.midX, y: area.midY)
        previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        keyCoordinator.hotKeyPressed()
        #expect(wheel.temporaryActive)
        let keyPanel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        let keyCenter = CGPoint(x: keyPanel.frame.midX, y: keyPanel.frame.midY)
        pointer = CGPoint(x: keyCenter.x + 50, y: keyCenter.y)
        wheel.hoverModule(.websites, at: pointer)
        #expect(wheel.activeModule == .websites)
        let keyFlyout = try #require(TestUIEnvironment.window(MusterWindowID.wheelFlyout, since: previous))
        let keyRow1 = ProjectWheelController.flyoutRowFrame(in: keyFlyout.frame, index: 1, rowHeight: 28)
        pointer = CGPoint(x: keyRow1.midX, y: keyRow1.midY)
        wheel.updateTemporaryPointer(at: pointer)
        #expect(wheel.pointerRow == 1)
        keyCoordinator.hotKeyReleased()
        #expect(opened == ["https://two.example.org", "https://two.example.org"])
        keyCoordinator.hotKeyReleased()
        #expect(opened.count == 2)
        _ = recorder; _ = t0
        TestUIEnvironment.expectNoVisibleWindow()
    }

}
