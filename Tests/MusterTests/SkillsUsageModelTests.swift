import Foundation
import Testing
import MusterCore
@testable import Muster

private struct ModelUsageClock: Clock {
    let date: Date
    func now() -> Date { date }
}

private final class ModelTempTree {
    let root: String

    init() throws {
        let base = NSTemporaryDirectory() + "muster-usage-model-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: base).resolvingSymlinksInPath().path
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }
    func path(_ relative: String) -> String { root + "/" + relative }
}

@Suite @MainActor struct SkillsUsageModelTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private func writeLines(_ lines: [[String: Any]], at path: String, root: URL, modified: Date) throws {
        let text = try lines.map { object in
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return String(decoding: data, as: UTF8.self)
        }.joined(separator: "\n") + "\n"
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    private func claudeCall(_ id: String, _ name: String, _ date: Date) -> [String: Any] {
        ["type": "assistant", "timestamp": iso(date), "message": [
            "role": "assistant", "content": [[
                "type": "tool_use", "id": id, "name": "Skill", "input": ["skill": name]
            ]]
        ]]
    }

    private func makeFixture(_ names: [String]) async throws -> (ModelTempTree, SkillLibrary, [SkillRecord], URL) {
        let temp = try ModelTempTree()
        let library = SkillLibrary(root: URL(fileURLWithPath: temp.path("library")))
        for name in names { _ = try await library.create(name: name, description: "Synthetic " + name) }
        let skills = try await library.load().skills
        return (temp, library, skills, URL(fileURLWithPath: temp.root))
    }

    private func makeModel(_ temp: ModelTempTree, _ library: SkillLibrary, clock: Clock) -> SkillsModel {
        let store = SkillUsageStore(url: URL(fileURLWithPath: temp.path("cache/skill-usage.json")))
        let scanner = SkillUsageScanner(home: temp.root, environment: [:], clock: clock)
        return SkillsModel(library: library, targets: [
            SkillTarget(id: "claude", name: "Claude Code", directory: temp.path("claude-skills")),
            SkillTarget(id: "pi", name: "Pi", directory: temp.path("pi-skills")),
            SkillTarget(id: "codex", name: "Codex", directory: temp.path("codex-skills"))
        ], usageStore: store, usageScanner: scanner, clock: clock)
    }

    private func waitForWork(_ model: SkillsModel) async {
        while let task = model.operationTask { await task.value }
        while let task = model.usageTask { await task.value }
    }

    @Test func usageIsOffByDefaultAndEnableDisableManageLocalCache() async throws {
        let (temp, library, skills, root) = try await makeFixture(["alpha"])
        let skill = try #require(skills.first)
        let callDate = now.addingTimeInterval(-600)
        try writeLines([claudeCall("call-1", "alpha", callDate)],
                       at: ".claude/projects/p/session.jsonl", root: root, modified: now)
        let model = makeModel(temp, library, clock: ModelUsageClock(date: now))
        model.restrictToManagedAgents(["claude"])
        model.load(); await waitForWork(model)
        #expect(!model.usageEnabled)
        #expect(model.usageReport == .empty)
        #expect(!FileManager.default.fileExists(atPath: temp.path("cache/skill-usage.json")))

        model.enableUsage()
        await waitForWork(model)
        #expect(model.usageEnabled)
        #expect(model.usageReport.status == .available)
        #expect(model.usageReport.agentStates["claude"] == .available)
        #expect(model.usageSummary(for: skill)?.count == 1)
        #expect(model.usageSummary(for: skill)?.lastUsed == callDate)
        #expect(FileManager.default.fileExists(atPath: temp.path("cache/skill-usage.json")))

        // A fresh model restores the opt-in and cached summary without reading prompts.
        let restored = makeModel(temp, library, clock: ModelUsageClock(date: now))
        restored.restrictToManagedAgents(["claude"])
        restored.load(); await waitForWork(restored)
        #expect(restored.usageEnabled)
        #expect(restored.usageSummary(for: skill)?.count == 1)

        model.disableUsage()
        #expect(!model.usageEnabled)
        #expect(model.usageReport == .empty)
        #expect(model.usageFilter == .sourceOrder)
        #expect(!FileManager.default.fileExists(atPath: temp.path("cache/skill-usage.json")))

        restored.disableUsage()
    }

    @Test func usageFiltersFindMostUsedRecentAndNoRecordSkillsWithoutChangingDefaultOrder() async throws {
        let (temp, library, skills, root) = try await makeFixture(["alpha", "beta", "gamma"])
        let alpha = try #require(skills.first { $0.name == "alpha" })
        let beta = try #require(skills.first { $0.name == "beta" })
        #expect(alpha.id != beta.id)
        try writeLines([
            claudeCall("a-1", "alpha", now.addingTimeInterval(-3 * 3600)),
            claudeCall("a-2", "alpha", now.addingTimeInterval(-3600)),
            claudeCall("b-1", "beta", now.addingTimeInterval(-600))
        ], at: ".claude/projects/p/session.jsonl", root: root, modified: now)
        let model = makeModel(temp, library, clock: ModelUsageClock(date: now))
        model.restrictToManagedAgents(["claude"])
        model.load(); await waitForWork(model)
        model.enableUsage(); await waitForWork(model)

        #expect(model.usageFilter == .sourceOrder)
        #expect(model.visibleSkills.map(\.name) == ["alpha", "beta", "gamma"])
        model.usageFilter = .mostUsed
        #expect(model.visibleSkills.map(\.name) == ["alpha", "beta", "gamma"])
        model.usageFilter = .recent
        #expect(model.visibleSkills.map(\.name) == ["beta", "alpha", "gamma"])
        model.usageFilter = .noRecords
        #expect(model.visibleSkills.map(\.name) == ["gamma"])
        model.usageFilter = .sourceOrder
        #expect(model.visibleSkills.map(\.name) == ["alpha", "beta", "gamma"])
        model.disableUsage()
    }

    @Test func managedScopeChangesOnlyExposeThatAgentsRecords() async throws {
        let (temp, library, skills, root) = try await makeFixture(["alpha"])
        let skill = try #require(skills.first)
        let when = now.addingTimeInterval(-300)
        try writeLines([claudeCall("c-1", "alpha", when)],
                       at: ".claude/projects/p/session.jsonl", root: root, modified: now)
        let piLines: [[String: Any]] = [[
            "type": "message", "id": "p-1", "timestamp": iso(when), "message": [
                "role": "user",
                "content": "<skill name=\"alpha\" location=\"\(skill.sourcePath!)/SKILL.md\">\nbody\n</skill>"
            ]
        ]]
        try writeLines(piLines, at: ".pi/agent/sessions/p/session.jsonl", root: root, modified: now)

        let model = makeModel(temp, library, clock: ModelUsageClock(date: now))
        model.restrictToManagedAgents(["claude"])
        model.load(); await waitForWork(model)
        model.enableUsage(); await waitForWork(model)
        #expect(model.usageSummary(for: skill)?.count == 1)
        #expect(model.usageSummary(for: skill)?.agents.map(\.agentID) == ["claude"])

        model.restrictToManagedAgents(["pi"])
        await waitForWork(model)
        #expect(model.usageSummary(for: skill)?.count == 1)
        #expect(model.usageSummary(for: skill)?.agents.map(\.agentID) == ["pi"])
        let cache = try #require(SkillUsageStore(url: URL(fileURLWithPath: temp.path("cache/skill-usage.json"))).load())
        #expect(cache.events.allSatisfy { $0.agentID == "pi" })

        model.restrictToManagedAgents([])
        await waitForWork(model)
        #expect(model.usageReport.status == .unavailable)
        #expect(model.usageSummary(for: skill) == nil)
        model.disableUsage()
    }
}
