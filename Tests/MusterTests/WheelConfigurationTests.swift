import AppKit
import SwiftUI
import Testing
import MusterCore
@testable import Muster

@Suite @MainActor struct WheelConfigurationTests {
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

    @Test func emptyProjectSectorOpensConfigurationFlyoutWithoutGrowingWheel() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = PanelModel(projectDefaults: defaults)
        let wheel = model.projects.wheel
        let existing = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        wheel.enteredHub()
        let disk = try #require(NSApplication.shared.windows.first { !existing.contains(ObjectIdentifier($0)) && $0.isVisible && $0.frame.width == ProjectWheelController.diameter })
        let frame = disk.frame
        wheel.activateModule(.projects)
        let popup = try #require(NSApplication.shared.windows.first {
            guard let host = $0.contentView as? NSHostingView<WheelFlyout> else { return false }
            return $0.isVisible && host.rootView.wheel === wheel && host.rootView.module == .projects
        })
        #expect(disk.frame == frame)
        #expect(!popup.frame.intersects(frame.insetBy(dx: 1, dy: 1)))
        wheel.collapse()
        #expect(!popup.isVisible)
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
        let existing = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        wheel.enteredHub()
        let disk = try #require(NSApplication.shared.windows.first { !existing.contains(ObjectIdentifier($0)) && $0.isVisible && $0.frame.width == ProjectWheelController.diameter })
        wheel.activateModule(.projects)
        #expect(wheel.visibleEntries.map(\.id) == [folder.path])
        #expect(disk.frame.width == ProjectWheelController.diameter)
        let popup = try #require(NSApplication.shared.windows.first {
            guard let host = $0.contentView as? NSHostingView<WheelFlyout> else { return false }
            return $0.isVisible && host.rootView.wheel === wheel && host.rootView.module == .projects
        })
        #expect(area.contains(popup.frame))
        #expect(!popup.frame.intersects(disk.frame.insetBy(dx: 1, dy: 1)))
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
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        wheel.enteredHub()
        let mouse = NSEvent.mouseLocation
        let point = CGPoint(x: mouse.x + 10, y: mouse.y)
        wheel.hoverModule(.projects, at: point)
        #expect(wheel.hoveredModule == .projects && wheel.activeModule == nil)
        wheel.hoverModule(nil)
        try await Task.sleep(for: .milliseconds(180))
        #expect(wheel.hoveredModule == nil && wheel.activeModule == nil)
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
        wheel.toggle()
        defer { if wheel.isVisible { wheel.toggle() } }
        wheel.enteredHub()
        #expect(wheel.expanded && !wheel.pinned)
        wheel.toggleExpanded()
        wheel.activateModule(.projects)
        wheel.hoverModule(.websites)
        #expect(wheel.hoveredModule == .websites)
        wheel.track(false)
        try await waitUntil("the hover dwell settles on the tracked module",
                            observing: { "activeModule: \(String(describing: wheel.activeModule))" }) {
            wheel.activeModule == .projects
        }
        #expect(wheel.activeModule == .projects)
        wheel.activateModule(.websites)
        #expect(wheel.activeModule == .websites)
        #expect(wheel.expanded && wheel.pinned)
        wheel.toggleExpanded()
        #expect(!wheel.expanded && !wheel.pinned)
        wheel.toggleExpanded()
        #expect(wheel.expanded && wheel.pinned)
        let panel = try #require(NSApp.windows.first { $0.isVisible && $0.canBecomeKey && $0.frame.width == ProjectWheelController.diameter && $0 is NSPanel })
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        panel.sendEvent(escape)
        #expect(!wheel.expanded && !wheel.pinned)
    }

    @Test func resettingWheelPositionClearsTheSavedAnchor() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(NSStringFromPoint(NSPoint(x: 10, y: 10)), forKey: "MusterProjectWheelCenter")
        let model = PanelModel(projectDefaults: defaults)
        model.projects.wheel.resetPosition()
        #expect(defaults.object(forKey: "MusterProjectWheelCenter") == nil)
    }
}
