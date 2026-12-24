import AppKit
import Observation
import SwiftUI
import Testing
@testable import Muster

@Suite(.serialized) @MainActor struct AppearanceTests {
    init() { TestUIEnvironment.isolate() }

    @Test func menuBarUsesTheOpenEyedPandaFrame() {
        let frames = MenuBarIcon.frames
        #expect(frames.count == 7)
        #expect(frames.allSatisfy { $0.isTemplate && $0.size == NSSize(width: 18, height: 18) })
        #expect(frames.last === MenuBarIcon.image)
    }

    @Test func visibleBrandMarkMovesOnEachOpeningThenSettles() async throws {
        struct Header: View {
            @ObservedObject var surface: PanelSurfaceState
            var body: some View { BrandMark(isPanelOpen: surface.isVisible) }
        }
        let previous = SettingsStore.shared.reduceMotion
        defer { SettingsStore.shared.reduceMotion = previous }
        SettingsStore.shared.reduceMotion = .off
        let surface = PanelSurfaceState()
        surface.isVisible = false
        let host = NSHostingView(rootView: Header(surface: surface))
        // 默认离屏放置且不 orderFront；只有显式真窗口模式才在桌面显示。
        let origin = TestUIEnvironment.allowsRealWindows ? NSPoint(x: 80, y: 80) : NSPoint(x: -10_000, y: -10_000)
        let window = NSWindow(contentRect: NSRect(origin: origin, size: NSSize(width: 24, height: 24)),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        if TestUIEnvironment.allowsRealWindows { window.orderFront(nil) }
        defer { window.orderOut(nil) }
        if !TestUIEnvironment.allowsRealWindows { #expect(!window.isVisible) }
        TestUIEnvironment.expectNoVisibleWindow()
        func pixels() throws -> Data {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.coderInvalidValue) }
            host.cacheDisplay(in: host.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.coderInvalidValue) }
            return png
        }
        // Drawing before the hosting view finishes its first display pass freezes SwiftUI's
        // update scheduling on CI. There is no state to poll for a mounted view, so this one
        // stays a real wait.
        try await Task.sleep(for: .milliseconds(100))
        let settled = try pixels()
        for _ in 0..<2 {
            surface.isVisible = true
            var animatedFrames = Set<Data>()
            // The short poses last 55 ms. Sample more often so CI does not skip them.
            try await waitUntil("the brand mark animates through distinct poses",
                                timeout: .milliseconds(850),
                                interval: .milliseconds(20),
                                observing: { "distinct frames: \(animatedFrames.count)" }) {
                let frame = try pixels()
                if frame != settled { animatedFrames.insert(frame) }
                return animatedFrames.count >= 2
            }
            #expect(animatedFrames.count >= 2)
            try await waitUntil("the brand mark returns to its resting frame",
                                observing: { "matches resting frame: \((try? pixels()) == settled)" }) {
                try pixels() == settled
            }
            #expect(try pixels() == settled)
            surface.isVisible = false
            try await waitUntil("the brand mark returns to rest after closing",
                                observing: { "matches resting frame: \((try? pixels()) == settled)" }) {
                try pixels() == settled
            }
        }
        SettingsStore.shared.reduceMotion = .on
        surface.isVisible = true
        try await waitUntil("reduce motion keeps the resting frame",
                            observing: { "matches resting frame: \((try? pixels()) == settled)" }) {
            try pixels() == settled
        }
        #expect(try pixels() == settled)
    }

    @Test func appearanceDefaultsToSystemAndIgnoresUnknownSavedValues() throws {
        let suite = "MusterTests.Appearance." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(SettingsStore(defaults: defaults).appearance == .system)
        defaults.set("unknown", forKey: "MusterAppearance")
        #expect(SettingsStore(defaults: defaults).appearance == .system)
    }

    @Test func selectingAppearanceUpdatesNativeAndCustomColorsAndPersists() throws {
        let suite = "MusterTests.Appearance." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let app = NSApplication.shared
        let original = app.appearance
        defer {
            defaults.removePersistentDomain(forName: suite)
            app.appearance = original
            Theme.shared.refresh()
        }
        let store = SettingsStore(defaults: defaults)

        for choice in [AppAppearance.dark, .light, .system] {
            store.appearance = choice
            #expect(SettingsStore(defaults: defaults).appearance == choice)
            switch choice {
            case .dark:
                #expect(app.appearance?.name == .darkAqua)
                #expect(Theme.shared.isDark)
            case .light:
                #expect(app.appearance?.name == .aqua)
                #expect(!Theme.shared.isDark)
            case .system:
                #expect(app.appearance == nil)
                #expect(Theme.shared.isDark == (app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua))
            }
        }
    }

    @Test func savedAppearanceAppliesBeforeCreatingAWindow() throws {
        let suite = "MusterTests.Appearance." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let app = NSApplication.shared
        let original = app.appearance
        defer {
            defaults.removePersistentDomain(forName: suite)
            app.appearance = original
            Theme.shared.refresh()
        }
        defaults.set(AppAppearance.dark.rawValue, forKey: "MusterAppearance")
        app.appearance = NSAppearance(named: .aqua)

        Theme.shared.apply(SettingsStore(defaults: defaults).appearance)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 420, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        #expect(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        #expect(Theme.shared.isDark)
    }

    @Test func followsEffectiveAppearanceWithoutActivationOrDistributedNotification() async throws {
        let app = NSApplication.shared
        let original = app.appearance
        defer { app.appearance = original; Theme.shared.refresh() }
        app.appearance = NSAppearance(named: .aqua)
        Theme.shared.refresh()
        #expect(!Theme.shared.isDark)

        app.appearance = NSAppearance(named: .darkAqua)
        try await waitUntil("the dark appearance applies", observing: { "isDark: \(Theme.shared.isDark)" }) {
            Theme.shared.isDark
        }
        #expect(Theme.shared.isDark)
        app.appearance = NSAppearance(named: .aqua)
        try await waitUntil("the light appearance applies", observing: { "isDark: \(Theme.shared.isDark)" }) {
            !Theme.shared.isDark
        }
        #expect(!Theme.shared.isDark)
    }

    @Test func nestedViewsReadingTokensAreInvalidatedWhenAppearanceChanges() async {
        let app = NSApplication.shared
        let original = app.appearance
        defer { app.appearance = original; Theme.shared.refresh() }
        app.appearance = NSAppearance(named: .aqua)
        Theme.shared.refresh()

        await confirmation("A view that only reads color tokens must observe their appearance dependency") { changed in
            withObservationTracking {
                _ = T.card
                _ = T.fg
            } onChange: {
                changed()
            }
            app.appearance = NSAppearance(named: .darkAqua)
            Theme.shared.refresh()
        }
    }
}
