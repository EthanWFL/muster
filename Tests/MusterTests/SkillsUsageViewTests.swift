import AppKit
import SwiftUI
import Testing
import MusterCore
@testable import Muster

private struct ViewUsageClock: Clock {
    let date: Date
    func now() -> Date { date }
}

@Suite(.serialized) @MainActor struct SkillsUsageViewTests {
    init() { TestUIEnvironment.isolate() }

    @Test func skillsLibraryUsesUsageInOffscreenHostInOffAndOnStates() async throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("muster-usage-view-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let library = SkillLibrary(root: base.appendingPathComponent("library"))
        _ = try await library.create(name: "alpha", description: "Synthetic skill")
        let skill = try #require(try await library.load().skills.first)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let line: [String: Any] = ["type": "assistant", "timestamp": formatter.string(from: now.addingTimeInterval(-60)),
            "message": ["role": "assistant", "content": [[
                "type": "tool_use", "id": "view-call", "name": "Skill", "input": ["skill": skill.name]
            ]]]]
        let transcript = base.appendingPathComponent(".claude/projects/p/session.jsonl")
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])
        try (String(decoding: data, as: UTF8.self) + "\n").write(to: transcript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: transcript.path)

        let clock = ViewUsageClock(date: now)
        let model = SkillsModel(library: library, targets: [
            SkillTarget(id: "claude", name: "Claude Code", directory: base.appendingPathComponent("claude-skills").path),
            SkillTarget(id: "dsh", name: "DeepSeek Harness", directory: base.appendingPathComponent("dsh-skills").path)
        ], usageStore: SkillUsageStore(url: base.appendingPathComponent("cache/skill-usage.json")),
           usageScanner: SkillUsageScanner(home: base.path, environment: [:], clock: clock), clock: clock)
        model.restrictToManagedAgents(["claude", "dsh"])
        model.load(); while let task = model.operationTask { await task.value }
        let agents = [AgentRegistry.agent("claude")!, AgentRegistry.agent("dsh")!]
        let host = NSHostingView(rootView: SkillsView(model: model, agentID: "all", managedAgents: agents)
            .frame(width: 900, height: 600))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 900, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        #expect(!window.isVisible)
        TestUIEnvironment.expectNoVisibleWindow()
        host.layoutSubtreeIfNeeded()
        #expect(!model.usageEnabled)

        model.enableUsage()
        while let task = model.operationTask { await task.value }
        while let task = model.usageTask { await task.value }
        host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
        #expect(model.usageEnabled)
        #expect(model.usageSummary(for: skill)?.count == 1)
        #expect(model.usageReport.agentStates["dsh"] == .unsupported)
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            #expect(rep.pixelsWide > 0 && rep.pixelsHigh > 0)
        }
        TestUIEnvironment.expectNoVisibleWindow()
        model.disableUsage()
    }
}
