import AppKit
import SwiftUI
import Testing
import MusterCore
@testable import Muster

@Suite @MainActor struct WheelConfigurationTests {
    init() { TestUIEnvironment.isolate() }

    @Test func clipboardOptInPrivacyDeduplicationLimitAndRestoration() throws {
        let board = NSPasteboard.withUniqueName()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); board.releaseGlobally() }
        let prefs = WheelPreferences(defaults: defaults, board: board)
        func copy(_ text: String) { board.clearContents(); board.setString(text, forType: .string); prefs.sample() }
        copy("before enabling")
        #expect(prefs.clips.isEmpty)
        prefs.setRecording(true)
        prefs.sample()
        #expect(prefs.clips.isEmpty)
        for i in 0..<12 { copy("\(i)\nfull original") }
        #expect(prefs.clips.count == 10 && prefs.clips.last == "2\nfull original")
        let last = try #require(prefs.clips.last)
        prefs.restore(last)
        prefs.sample()
        #expect(board.string(forType: .string) == last && prefs.clips.first == last && prefs.clips.count == 10)
        copy(last)
        #expect(prefs.clips.count == 10)
        board.clearContents(); board.setString("private", forType: .string)
        board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")); prefs.sample()
        #expect(!prefs.clips.contains("private"))
        prefs.clear(); prefs.sample(); #expect(prefs.clips.isEmpty)
        copy("last"); prefs.setRecording(false); copy("disabled"); #expect(prefs.clips.isEmpty)
    }

    @Test func clipboardSelectionStaysPutAndRevalidatesBeforeCopying() throws {
        let board = NSPasteboard.withUniqueName()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = PanelModel(projectDefaults: defaults)
        let wheel = ProjectWheelController(projects: model.projects, defaults: defaults, board: board)
        let recorder = TestUIEnvironment.configure(wheel)
        let prefs = wheel.preferences
        defer {
            if wheel.isVisible { wheel.toggle() }
            prefs.setRecording(false)
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
        }
        prefs.setRecording(true)
        let original = "let message = 42\nprint(message)\n"
        try #require(prefs.copy(original))
        wheel.toggle()
        wheel.toggleExpanded()
        wheel.activateModule(.clipboard)
        #expect(prefs.clipSnapshot == [original])
        try #require(prefs.copy("newer"))
        prefs.sample()
        #expect(prefs.clipSnapshot == [original] && prefs.clips == ["newer", original])
        wheel.restoreClip(original)
        #expect(board.string(forType: .string) == original)
        #expect(!wheel.expanded && prefs.clipSnapshot.isEmpty && prefs.clips.first == original)
        #expect(wheel.notice == L10n.t("Copied") && !wheel.noticeIsError && wheel.blinkRequest != nil)

        wheel.toggleExpanded()
        wheel.activateModule(.clipboard)
        #expect(prefs.clipSnapshot == [original, "newer"])
        for i in 0..<10 {
            try #require(prefs.copy("entry \(i)"))
            if i < 9 { prefs.sample() }
        }
        #expect(prefs.clipSnapshot.first == original)
        let generation = board.changeCount
        wheel.restoreClip(original)
        #expect(board.changeCount == generation && board.string(forType: .string) == "entry 9")
        #expect(wheel.noticeIsError && wheel.shakeRequest != nil && !wheel.expanded)
        wheel.toggleExpanded()
        wheel.activateModule(.clipboard)
        #expect(prefs.clipSnapshot.count == 10 && prefs.clipSnapshot.first == "entry 9")
        prefs.clear()
        #expect(prefs.clipSnapshot.isEmpty && prefs.clips.isEmpty)
        try #require(prefs.copy("fresh"))
        wheel.activateModule(.projects)
        wheel.activateModule(.clipboard)
        #expect(prefs.clipSnapshot == ["fresh"])
        prefs.setRecording(false)
        #expect(prefs.clips.isEmpty && prefs.clipSnapshot.isEmpty && !prefs.restore("fresh"))
        _ = recorder
    }

    @Test func clipboardPreviewClassifiesLocalSamplesWithoutExecutingThem() {
        let cases = [
            ("ordinary text", "doc.on.doc", "ordinary text"),
            ("https://guest@example.org/a?q=1", "link", "example.org/a?q=1"),
            ("~/My Files/report.pdf", "folder", "report.pdf"),
            ("/tmp/a", "folder", "a"),
            ("{\"a\": 1}", "curlybraces", "{\"a\": 1}"),
            ("[1,\n2]", "curlybraces", "[1, 2]"),
            ("{invalid}", "doc.on.doc", "{invalid}"),
            ("func start() {\n    run()\n}", "chevron.left.forwardslash.chevron.right", "func start() {"),
            ("first line\nsecond line", "doc.on.doc", "first line second line"),
            ("00123", "number", "00123")
        ]
        for (text, symbol, label) in cases {
            let preview = WheelFlyout.clipPreview(text)
            #expect(preview.symbol == symbol && preview.label == label)
            #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil)
        }
    }

    @Test func websiteAliasesAndDragOrderPreserveExistingURLs() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["https://example.org/docs", "https://swift.org/download"], forKey: "WheelWebsites")
        let prefs = WheelPreferences(defaults: defaults)
        let first = try #require(prefs.websites.first)
        let second = try #require(prefs.websites.last)
        #expect(prefs.websiteLabel(first) == "example.org")
        #expect(prefs.addWebsite("https://example.org/api", name: "  接口文档  "))
        let third = try #require(prefs.websites.last)
        #expect(prefs.websiteLabel(third) == "接口文档")
        #expect(prefs.websiteLabel(first) == "example.org")
        prefs.renameWebsite(third, to: "")
        #expect(prefs.websiteLabel(first) == "example.org/docs")
        prefs.renameWebsite(third, to: "接口文档")
        prefs.renameWebsite(first, to: "开发 文档")
        prefs.moveWebsite(first, to: third)
        #expect(prefs.websites == [second, third, first])
        prefs.moveWebsite(third, to: second)
        let loaded = WheelPreferences(defaults: defaults)
        #expect(loaded.websites == [third, second, first])
        #expect(loaded.websiteLabel(first) == "开发 文档" && loaded.websiteLabel(third) == "接口文档")
        loaded.renameWebsite(first, to: "")
        loaded.removeWebsite(third)
        #expect(loaded.websiteLabel(first) == "example.org")
        #expect(loaded.addWebsite(third.absoluteString))
        #expect(loaded.websiteLabel(third) == "example.org/api")
        #expect(loaded.addWebsite("https://example.org/api?id=2"))
        let query = try #require(loaded.websites.last)
        #expect(loaded.websiteLabel(third) != loaded.websiteLabel(query))
        #expect(!loaded.addWebsite("file:///etc/passwd", name: "bad"))
    }

    @Test func failedProjectOpenDoesNotBlinkOrClaimSuccess() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        TestUIEnvironment.configure(wheel)
        var opened: [String] = []
        wheel.opener = ExternalOpener(applicationURL: { _ in nil }, openURL: { opened.append($0.path); return true },
                                      openWithApplication: { _, _, _ in Issue.record("Unexpected application open") })
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(suite).path
        wheel.open(WheelProject(id: missing, name: "Missing"))
        #expect(wheel.noticeIsError && wheel.shakeRequest != nil && wheel.blinkRequest == nil)
        #expect(wheel.notice == L10n.t("Project folder unavailable: %@", missing))
        #expect(opened.isEmpty)
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func websiteAndModuleConfigurationSurviveRestart() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = WheelPreferences(defaults: defaults)
        #expect(!prefs.addWebsite("file:///tmp/test") && !prefs.addWebsite("https://u:p@example.org"))
        for i in 0..<6 { #expect(prefs.addWebsite("example.org/path/\(i)")) }
        #expect(!prefs.addWebsite("example.org/overflow"))
        prefs.removeWebsite(prefs.websites[0]); #expect(!prefs.addWebsite("example.org/path/1"))
        prefs.toggle(.clipboard)
        let next = WheelPreferences(defaults: defaults)
        #expect(next.websites == prefs.websites && next.modules == [.projects,.websites,.chat])
        #expect(WheelModule.chat.rawValue == "actions")
    }

    @Test func wheelProjectOrderIsManualAndPersists() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = WheelPreferences(defaults: defaults)
        prefs.reconcileProjects(["b", "a", "c"])
        #expect(prefs.projectOrder == ["b", "a", "c"])
        prefs.moveProject("c", by: -1)
        #expect(prefs.projectOrder == ["b", "c", "a"])
        prefs.moveProject("b", by: 1)
        #expect(prefs.projectOrder == ["c", "b", "a"])
        prefs.reconcileProjects(["a", "c"])
        #expect(prefs.projectOrder == ["c", "a"])
        #expect(WheelPreferences(defaults: defaults).projectOrder == ["c", "a"])
    }

    @Test func wheelOpenerPreferencesSurviveRestart() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = WheelPreferences(defaults: defaults)
        #expect(prefs.projectOpener.isEmpty && prefs.websiteOpener.isEmpty)
        prefs.setProjectOpener("com.apple.finder")
        prefs.setWebsiteOpener("com.apple.Safari")
        let next = WheelPreferences(defaults: defaults)
        #expect(next.projectOpener == "com.apple.finder")
        #expect(next.websiteOpener == "com.apple.Safari")
        #expect(WheelPreferences.installed(WheelPreferences.projectOpeners).first?.id == "")
    }

    @Test func flyoutsFollowSectorDirectionAndFitScreenCorners() {
        let area = CGRect(x: -800, y: 50, width: 800, height: 700)
        let disk = CGRect(x: -450, y: 300, width: 116, height: 116)
        let size = CGSize(width: 200, height: 238)
        func frame(_ angle: CGFloat, _ disk: CGRect) -> CGRect {
            ProjectWheelController.flyoutFrame(disk: disk, size: size, area: area, angle: angle)
        }
        #expect(frame(0, disk).minX == disk.maxX)
        #expect(frame(.pi / 2, disk).maxY == disk.minY)
        #expect(frame(.pi, disk).maxX == disk.minX)
        #expect(frame(-.pi / 2, disk).minY == disk.maxY)
        for x in [area.minX, area.maxX - disk.width] {
            for y in [area.minY, area.maxY - disk.height] {
                let corner = CGRect(origin: CGPoint(x: x, y: y), size: disk.size)
                for i in 0..<4 {
                    let popup = frame(CGFloat(i) * .pi / 2, corner)
                    #expect(area.contains(popup))
                    #expect(popup.intersection(corner).width * popup.intersection(corner).height == 0)
                }
            }
        }
    }

    @Test func clipboardURLPresentationKeepsEndOfLinkAndDistinguishesPlainText() {
        let preview = WheelFlyout.clipPreview("https://example.com:8443/projects/path/report?q=1#section")
        #expect(preview.isLink && preview.label == "example.com:8443/projects/path/report?q=1#section")
        let plain = WheelFlyout.clipPreview("https://example.com followed by text")
        #expect(!plain.isLink && plain.label.hasPrefix("https://"))
    }

    @Test func hoverExpansionKeepsHubCenteredAndCornersClear() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let area = try #require(NSScreen.main).visibleFrame
        let center = CGPoint(x: area.midX, y: area.midY + 100)
        defaults.set(NSStringFromPoint(center), forKey: "MusterProjectWheelCenter")
        let wheel = PanelModel(projectDefaults: defaults).projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        let existing = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        let window = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: existing))
        #expect(window.frame.width == ProjectWheelController.hubSize)
        TestUIEnvironment.expectShown(window, recorder: recorder)
        let layer = try #require(window.contentView?.layer)
        let side = Int(ProjectWheelController.diameter)
        let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
            bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { bytes[(y * side + x) * 4 + 3] }
        let inset = Int(ProjectWheelController.hubSize / 6)
        // 默认离屏模式关闭过渡动效，验证静态最终渲染；真窗口模式保留动画采样。
        let previousReduceMotion = SettingsStore.shared.reduceMotion
        if !TestUIEnvironment.allowsRealWindows { SettingsStore.shared.reduceMotion = .on }
        defer {
            if !TestUIEnvironment.allowsRealWindows { SettingsStore.shared.reduceMotion = previousReduceMotion }
        }
        wheel.hoverHub(true)
        if TestUIEnvironment.allowsRealWindows {
            try await waitUntil("the expanded wheel reaches the presentation layer", interval: .milliseconds(8)) {
                wheel.expanded && layer.presentation()?.bounds.width == ProjectWheelController.diameter
            }
            // The outgoing 48 pt stroke used to remain at the old origin during the fade.
            // Sample its diagonal intersection in every corner until the outer ring is visible.
            try await waitUntil("the outer ring appears with no displaced stroke", interval: .milliseconds(8)) {
                guard let frame = layer.presentation() else { return false }
                context.clear(frame.bounds)
                frame.render(in: context)
                for x in [inset, side - 1 - inset] {
                    for y in [inset, side - 1 - inset] { #expect(alpha(x, y) == 0) }
                }
                #expect(alpha(side / 2, side / 2) > 0)
                return alpha(side / 2, inset) > 240
            }
        } else {
            // 默认离屏模式不依赖窗口服务器动画，直接渲染最终视图验证无错位描边。
            try await waitUntil("the expanded wheel lays out offscreen") {
                wheel.expanded && window.frame.width == ProjectWheelController.diameter
            }
            let view = try #require(window.contentView)
            #expect(Int(view.bounds.width) == side && Int(view.bounds.height) == side)
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            func alphaAt(_ fx: CGFloat, _ fy: CGFloat) -> CGFloat {
                let x = min(rep.pixelsWide - 1, max(0, Int((fx * CGFloat(rep.pixelsWide - 1)).rounded())))
                let y = min(rep.pixelsHigh - 1, max(0, Int((fy * CGFloat(rep.pixelsHigh - 1)).rounded())))
                return rep.colorAt(x: x, y: y)?.alphaComponent ?? 0
            }
            let edge = CGFloat(inset) / CGFloat(side)
            for (fx, fy) in [(edge, edge), (1 - edge, edge), (edge, 1 - edge), (1 - edge, 1 - edge)] {
                #expect(alphaAt(fx, fy) == 0)
            }
            #expect(alphaAt(0.5, 0.5) > 0)
            for (fx, fy) in [(0.5, edge), (0.5, 1 - edge), (edge, 0.5), (1 - edge, 0.5)] {
                #expect(alphaAt(fx, fy) > 0.9)
            }
            TestUIEnvironment.expectNoVisibleWindow()
        }
    }

    @Test func emptyProjectSectorOpensConfigurationFlyoutWithoutGrowingWheel() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        let existing = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        wheel.enteredHub()
        let disk = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: existing))
        #expect(disk.frame.width == ProjectWheelController.diameter)
        let frame = disk.frame
        wheel.activateModule(.projects)
        let popup = try #require(TestUIEnvironment.window(MusterWindowID.wheelFlyout, since: existing))
        let host = try #require(popup.contentView as? NSHostingView<WheelFlyout>)
        #expect(host.rootView.wheel === wheel && host.rootView.module == .projects)
        #expect(disk.frame == frame)
        #expect(!popup.frame.intersects(frame.insetBy(dx: 1, dy: 1)))
        TestUIEnvironment.expectShown(popup, recorder: recorder)
        wheel.collapse()
        TestUIEnvironment.expectHidden(popup, recorder: recorder)
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func projectListFitsNearScreenEdgeWithoutGrowingWheel() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let store = ProjectStore(url: folder.appendingPathComponent("projects.json"))
        _ = try await store.add(folder.path)
        _ = try await store.setWheelMember(folder.path, true)
        let model = PanelModel(projectStore: store, projectDefaults: defaults)
        model.projects.load()
        await model.projects.operationTask?.value
        let area = try #require(NSScreen.main).visibleFrame
        defaults.set(NSStringFromPoint(CGPoint(x: area.maxX - 1, y: area.maxY - 1)), forKey: "MusterProjectWheelCenter")
        let wheel = model.projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        let existing = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        wheel.enteredHub()
        let disk = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: existing))
        wheel.activateModule(.projects)
        #expect(wheel.visibleEntries.map(\.id) == [folder.path])
        #expect(disk.frame.width == ProjectWheelController.diameter)
        let popup = try #require(TestUIEnvironment.window(MusterWindowID.wheelFlyout, since: existing))
        let host = try #require(popup.contentView as? NSHostingView<WheelFlyout>)
        #expect(host.rootView.wheel === wheel && host.rootView.module == .projects)
        #expect(area.contains(popup.frame))
        #expect(!popup.frame.intersects(disk.frame.insetBy(dx: 1, dy: 1)))
        TestUIEnvironment.expectShown(popup, recorder: recorder)
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func wheelAnchorsRememberTheirSectionIndependentlyOfSettings() {
        let model = PanelModel()
        model.showSettings(.interface)
        model.showWheelSection(.websites)
        let firstRequest = model.wheelScrollRequest
        model.showWheelSection(.websites)
        #expect(model.managementPage == .wheel && model.wheelScrollRequest == firstRequest + 1)
        model.wheelSection = .clipboard  // Manual scrolling only moves the sidebar highlight.
        #expect(model.wheelScrollRequest == firstRequest + 1)
        model.showSettings(.interface)
        #expect(model.wheelSection == .clipboard && model.settingsSection == .interface)
    }

    @Test func wheelConfigurationChatAndHideActions() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        TestUIEnvironment.configure(wheel)
        wheel.onOpenPage = { page, section in
            if let section { model.showWheelSection(section) } else { model.managementPage = page }
        }
        defer { wheel.onOpenPage = nil; if wheel.isVisible { wheel.toggle() } }
        wheel.toggle()
        wheel.enteredHub()
        wheel.openConfiguration()
        #expect(model.managementPage == .wheel && !model.showsSettings && !wheel.expanded)
        wheel.enteredHub(); wheel.activateModule(.chat)
        #expect(model.managementPage == .chat && !wheel.expanded && wheel.activeModule == nil)
        wheel.enteredHub(); wheel.toggle()
        #expect(!wheel.isVisible && wheel.activeModule == nil)
        model.showsSettings = false
        #expect(model.managementPage == .workspace)
    }

    @Test func projectStoreEnforcesSixMembers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(url: root.appendingPathComponent("p.json"))
        for i in 0..<6 { _ = try await store.setWheelMember("/project/\(i)", true) }
        await #expect(throws: ProjectStoreError.wheelLimit) { try await store.setWheelMember("/project/6", true) }
        _ = try await store.setWheelMember("/project/0", false)
        let snapshot = try await store.setWheelMember("/project/6", true)
        #expect(snapshot.records.filter { $0.wheelMember == true }.count == 6)
    }
}

extension WheelConfigurationTests {
    @Test func wheelSectorsKeepFixedSlotsWhenModulesChange() {
        #expect(WheelModule.allCases == [.projects, .websites, .clipboard, .chat])
        let d = ProjectWheelController.diameter
        func slot(_ x: CGFloat, _ y: CGFloat) -> Int? {
            WheelSector.index(at: CGPoint(x: x, y: y), count: WheelModule.allCases.count)
        }
        #expect(WheelModule.websites.sector.angle == 0)
        #expect(WheelModule.chat.sector.angle == .pi)
        #expect(slot(d / 2, 1) == 0)
        #expect(slot(d - 1, d / 2) == 1)
        #expect(slot(d / 2, d - 1) == 2)
        #expect(slot(1, d / 2) == 3)
    }

    @Test func hoverHighlightsBeforeOpeningAndClearsOnExit() async throws {
        let model = PanelModel()
        let wheel = model.projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        wheel.pointerLocation = { CGPoint(x: -100_000, y: -100_000) }
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        wheel.enteredHub()
        let point = CGPoint(x: 10, y: 0)
        wheel.hoverModule(.projects, at: point)
        #expect(wheel.hoveredModule == .projects && wheel.activeModule == nil)
        wheel.hoverModule(nil)
        try await Task.sleep(for: .milliseconds(180))
        #expect(wheel.hoveredModule == nil && wheel.activeModule == nil)
        TestUIEnvironment.expectNoVisibleWindow()
        _ = recorder
    }

    @Test func pointerTrajectoryFollowsListAfterScreenEdgePlacement() {
        let list = CGRect(x: 20, y: 30, width: 100, height: 160)
        for start in [CGPoint(x: 0, y: 10), CGPoint(x: 150, y: 10),
                      CGPoint(x: 0, y: 210), CGPoint(x: 150, y: 210)] {
            let target = CGPoint(x: list.midX, y: list.minY + 14)
            let step = CGPoint(x: (target.x - start.x) / 10, y: (target.y - start.y) / 10)
            #expect(ProjectWheelController.headsTowardFlyout(from: start, to: CGPoint(x: start.x + step.x, y: start.y + step.y), frame: list))
            #expect(!ProjectWheelController.headsTowardFlyout(from: start, to: CGPoint(x: start.x - step.x, y: start.y - step.y), frame: list))
        }
        // Getting closer to a corner alone does not mean the pointer is going into the list.
        #expect(!ProjectWheelController.headsTowardFlyout(from: .zero, to: CGPoint(x: 10, y: 1), frame: list))
    }

    @Test func clickPinsPreviewAndEscapeClosesPinnedWheel() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        let area = try #require(NSScreen.main).visibleFrame
        wheel.pointerLocation = { CGPoint(x: area.minX + 10, y: area.minY + 10) }
        let previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        wheel.enteredHub()
        #expect(wheel.expanded && !wheel.pinned)
        wheel.toggleExpanded()
        wheel.activateModule(.projects)
        wheel.hoverModule(.websites)
        #expect(wheel.hoveredModule == .websites)
        wheel.track(false)
        try await waitUntil("pinning keeps hover switching enabled",
                            observing: { "activeModule: \(String(describing: wheel.activeModule))" }) {
            wheel.activeModule == .websites
        }
        wheel.activateModule(.projects)
        #expect(wheel.activeModule == .projects)
        #expect(wheel.expanded && wheel.pinned)
        wheel.toggleExpanded()
        #expect(!wheel.expanded && !wheel.pinned)
        wheel.toggleExpanded()
        #expect(wheel.expanded && wheel.pinned)
        let panel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        #expect(panel.canBecomeKey && panel.frame.width == ProjectWheelController.diameter)
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        panel.sendEvent(escape)
        #expect(!wheel.expanded && !wheel.pinned)
        if let recorder { #expect(recorder.count(.makeKey, for: panel) >= 2) }
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func displacedHubKeepsOriginalClickUntilPointerMoves() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let area = try #require(NSScreen.main).visibleFrame
        let point = CGPoint(x: area.maxX - 24, y: area.midY)
        defaults.set(NSStringFromPoint(point), forKey: "MusterProjectWheelCenter")
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        wheel.pointerLocation = { point }
        let previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        wheel.enteredHub(at: point)
        wheel.hoverModule(.websites, at: point)
        #expect(wheel.hoveredModule == nil)
        let window = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        #expect(window.frame.width == ProjectWheelController.diameter)
        TestUIEnvironment.expectShown(window, recorder: recorder)
        if TestUIEnvironment.allowsRealWindows {
            // Deliver the actual click to SwiftUI without moving the system pointer.
            window.contentView?.layoutSubtreeIfNeeded()
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: type, location: window.convertPoint(fromScreen: point),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
        } else {
            // 默认离屏模式不向窗口服务器派发鼠标事件，直接验证同一套点击判定。
            window.contentView?.layoutSubtreeIfNeeded()
            wheel.dragChanged()
            wheel.dragEnded()
        }
        try await waitUntil("stationary click pins the resized wheel") { wheel.pinned }
        #expect(wheel.activeModule == nil)
        TestUIEnvironment.expectNoVisibleWindow()
        wheel.tapRing(.websites, at: CGPoint(x: point.x + 10, y: point.y))
        #expect(wheel.activeModule == .websites)
        wheel.collapse()
        wheel.enteredHub(at: point)
        wheel.hoverModule(.websites, at: CGPoint(x: point.x + 8, y: point.y))
        wheel.tapRing(.websites, at: point)
        #expect(!wheel.pinned && wheel.activeModule == .websites)
    }

    @Test func duplicateProjectTitlesUseShortestDistinctDirectory() {
        let a = WheelProject(id: "/app/go/nebula", name: "nebula")
        let b = WheelProject(id: "/lab/go/nebula", name: "nebula")
        let c = WheelProject(id: "/lab/muster", name: "muster")
        #expect(WheelFlyout.projectDetail(a, among: [a,b,c]) == "app/go")
        #expect(WheelFlyout.projectDetail(b, among: [a,b,c]) == "lab/go")
        #expect(WheelFlyout.projectDetail(c, among: [a,b,c]) == nil)
    }

    @Test func slowTransitKeepsListAndStoppingSwitchesIt() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let screen = try #require(NSScreen.main).visibleFrame
        let anchor = CGPoint(x: screen.maxX - 60, y: screen.midY)
        defaults.set(NSStringFromPoint(anchor), forKey: "MusterProjectWheelCenter")
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        let clock = VirtualHoverClock()
        clock.install(on: wheel)
        wheel.pointerLocation = { CGPoint(x: screen.minX + 10, y: screen.minY + 10) }
        for i in 0..<6 { _ = wheel.preferences.addWebsite("https://site\(i).example.org") }
        let previous = Set(NSApp.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        wheel.toggleExpanded()
        wheel.activateModule(.websites)
        let popupWindow = try #require(TestUIEnvironment.window(MusterWindowID.wheelFlyout, since: previous))
        let popupHost = try #require(popupWindow.contentView as? NSHostingView<WheelFlyout>)
        #expect(popupHost.rootView.wheel === wheel && popupHost.rootView.module == .websites)
        let popup = popupWindow.frame
        TestUIEnvironment.expectShown(popupWindow, recorder: recorder)
        let disk = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous)).frame
        #expect(disk.width == ProjectWheelController.diameter)
        #expect(popup.minY >= disk.maxY - 1)
        let origin = CGPoint(x: disk.midX + 41, y: disk.midY)
        let end = CGPoint(x: popup.midX, y: popup.minY + 18)
        let points = (0...200).compactMap { index -> CGPoint? in
            let t = CGFloat(index) / 200
            let p = CGPoint(x: origin.x + t * (end.x - origin.x), y: origin.y + t * (end.y - origin.y))
            let local = CGPoint(x: p.x - disk.minX, y: disk.maxY - p.y)
            return WheelSector.index(at: local, count: 4) == 0 ? p : nil
        }
        try #require(points.count >= 17, "Expected the route from \(origin) to \(end) to cross projects in \(disk)")
        wheel.hoverModule(.websites, at: origin)
        // The last row crosses a large part of the adjacent sector. Progress must
        // still protect the visible list past the old 900 ms cutoff. The virtual clock
        // advances exactly one event step, so a slow machine cannot stretch a step past
        // the 210 ms protection window and switch the list mid-transit.
        for step in 0...16 {
            let point = points[step * (points.count - 1) / 16]
            wheel.hoverModule(.projects, at: point)
            await clock.advance(by: .milliseconds(60))
            #expect(wheel.activeModule == .websites)
        }
        wheel.hoverModule(nil, at: end)
        await clock.advance(by: .milliseconds(250))
        #expect(wheel.activeModule == .websites)
        for step in 0..<10 {
            let folder = CGPoint(x: disk.midX, y: disk.midY + 41 + CGFloat(step % 2) * 0.5)
            wheel.hoverModule(.projects, at: folder)
            await clock.advance(by: .milliseconds(40))
        }
        #expect(wheel.activeModule == .projects)
        #expect(wheel.pinned)
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func wakeRepositionsVisibleHubWithoutOverwritingItsSavedAnchor() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let area = try #require(NSScreen.main).visibleFrame
        let start = CGPoint(x: area.midX, y: area.midY)
        defaults.set(NSStringFromPoint(start), forKey: "MusterProjectWheelCenter")
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        wheel.pointerLocation = { CGPoint(x: area.maxX - 10, y: area.maxY - 10) }
        let previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        let panel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        #expect(panel.frame.width == ProjectWheelController.hubSize)
        TestUIEnvironment.expectShown(panel, recorder: recorder)
        let destination = CGPoint(x: area.minX + 2, y: area.midY)
        defaults.set(NSStringFromPoint(destination), forKey: "MusterProjectWheelCenter")
        wheel.workspaceNotifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(panel.frame.minX == area.minX && area.contains(panel.frame))
        #expect(defaults.string(forKey: "MusterProjectWheelCenter") == NSStringFromPoint(destination))
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func resettingWheelPositionClearsTheSavedAnchor() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(NSStringFromPoint(NSPoint(x: 10, y: 10)), forKey: "MusterProjectWheelCenter")
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        TestUIEnvironment.configure(wheel)
        let area = try #require(NSScreen.main).visibleFrame
        wheel.pointerLocation = { CGPoint(x: area.midX, y: area.midY) }
        wheel.resetPosition()
        #expect(defaults.object(forKey: "MusterProjectWheelCenter") == nil)
        TestUIEnvironment.expectNoVisibleWindow()
    }

    @Test func defaultOffscreenPresentationNeverShowsOrActivatesAndUsesInjectedOpener() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        TestUIEnvironment.expectNoVisibleWindow()
        let area = try #require(NSScreen.main).visibleFrame
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        let recorder = TestUIEnvironment.configure(wheel)
        wheel.pointerLocation = { CGPoint(x: area.minX + 20, y: area.minY + 20) }
        var opened: [String] = []
        wheel.opener = ExternalOpener(
            applicationURL: { _ in nil },
            openURL: { opened.append($0.path); return true },
            openWithApplication: { _, _, _ in Issue.record("Unexpected application open") })
        let previous = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        let panel = try #require(TestUIEnvironment.window(MusterWindowID.wheelPanel, since: previous))
        TestUIEnvironment.expectShown(panel, recorder: recorder)
        wheel.enteredHub(at: CGPoint(x: area.midX, y: area.midY))
        wheel.activateModule(.projects)
        let flyout = try #require(TestUIEnvironment.window(MusterWindowID.wheelFlyout, since: previous))
        TestUIEnvironment.expectShown(flyout, recorder: recorder)
        if !TestUIEnvironment.allowsRealWindows {
            #expect(recorder?.isPresented(flyout) == true && recorder?.activationRequests == 0)
            #expect(!flyout.isVisible)
        }
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(suite).path
        wheel.open(WheelProject(id: missing, name: "Missing"))
        TestUIEnvironment.expectHidden(flyout, recorder: recorder)
        let notice = try #require(TestUIEnvironment.window(MusterWindowID.wheelNotice, since: previous))
        TestUIEnvironment.expectShown(notice, recorder: recorder)
        if !TestUIEnvironment.allowsRealWindows {
            #expect(recorder?.isPresented(panel) == true && recorder?.isPresented(notice) == true)
            #expect(recorder?.count(.makeKey, for: panel) == 0)
            #expect(!panel.isVisible && !panel.isKeyWindow && !notice.isVisible)
        }
        #expect(opened.isEmpty)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite + "-project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        wheel.open(WheelProject(id: folder.path, name: "Project"))
        try await waitUntil("injected opener receives the project folder") { opened == [folder.path] }
        #expect(opened == [folder.path])
        TestUIEnvironment.expectNoVisibleWindow()
    }
}
