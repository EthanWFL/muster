import Foundation
import Testing
@testable import MusterCore

private struct UsageTestClock: Clock {
    let date: Date
    func now() -> Date { date }
}

@Suite struct SkillUsageTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private func writeLines(_ lines: [[String: Any]], at path: String, root: TempTree, modified: Date? = nil) throws {
        let text = try lines.map { object in
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return String(decoding: data, as: UTF8.self)
        }.joined(separator: "\n") + "\n"
        try root.write(path, text)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: root.path(path))
        }
    }

    private func makeSkills(_ root: TempTree, names: [String]) async throws -> (SkillLibrary, [SkillRecord]) {
        let library = SkillLibrary(root: URL(fileURLWithPath: root.path("library")))
        for name in names { _ = try await library.create(name: name, description: "Synthetic " + name) }
        return (library, try await library.load().skills)
    }

    private func claudeSkill(_ id: String, _ name: String, _ date: Date) -> [String: Any] {
        ["type": "assistant", "timestamp": iso(date), "message": [
            "role": "assistant", "content": [[
                "type": "tool_use", "id": id, "name": "Skill", "input": ["skill": name]
            ]]
        ]]
    }

    private func piExpansion(_ id: String, _ name: String, location: String, _ date: Date,
                             body: String = "SYNTHETIC_SKILL_BODY", suffix: String = "SYNTHETIC_PROMPT") -> [String: Any] {
        ["type": "message", "id": id, "timestamp": iso(date), "message": [
            "role": "user", "content": "<skill name=\"\(name)\" location=\"\(location)\">\n\(body)\n</skill>\n\n\(suffix)"
        ]]
    }

    private func codexCall(_ id: String, _ name: String, _ date: Date) -> [String: Any] {
        ["type": "response_item", "timestamp": iso(date), "payload": [
            "type": "function_call", "namespace": "skills", "name": "read", "call_id": id,
            "arguments": "{\"package\":\"\(name)\",\"resource\":\"SKILL.md\"}"
        ]]
    }

    @Test func claudeCountsOnlyCanonicalSkillCallsAndDeduplicatesRepeats() async throws {
        let root = try TempTree()
        let (_, skills) = try await makeSkills(root, names: ["alpha"])
        let skill = try #require(skills.first)
        let first = now.addingTimeInterval(-3600)
        let second = now.addingTimeInterval(-2 * 24 * 3600)
        let line1 = claudeSkill("call-1", "alpha", first)
        let duplicate = claudeSkill("call-1", "alpha", first)
        let line2 = claudeSkill("call-2", "alpha", second)
        let read = ["type": "assistant", "timestamp": iso(first), "message": [
            "role": "assistant", "content": [[
                "type": "tool_use", "id": "read-1", "name": "Read", "input": ["file_path": skill.sourcePath! + "/SKILL.md"]
            ]]
        ]] as [String: Any]
        let mention = ["type": "assistant", "timestamp": iso(first), "message": [
            "role": "assistant", "content": [["type": "text", "text": "Use alpha skill. TOP_SECRET_PROMPT"]]
        ]] as [String: Any]
        let userMention = ["type": "user", "timestamp": iso(first), "message": [
            "role": "user", "content": "please call alpha"]
        ] as [String: Any]
        let promptSnapshot = ["type": "attachment", "timestamp": iso(first), "attachment": [
            "type": "prompt_snapshot", "prompt": "<skill name=\"alpha\" location=\"\(skill.sourcePath!)/SKILL.md\">SECRET</skill>"
        ]] as [String: Any]
        let blob = ["type": "api-request-blob", "message": line1["message"]!] as [String: Any]
        try writeLines([line1, duplicate, blob, read, mention, userMention, promptSnapshot, line2],
                       at: ".claude/projects/p/session.jsonl", root: root, modified: now)

        var cache = SkillUsageCache(); cache.enabled = true
        let scanner = SkillUsageScanner(home: root.root, environment: [:], clock: UsageTestClock(date: now))
        cache = try scanner.scan(cache: cache, agentIDs: ["claude"])
        let report = SkillUsageBuilder.report(cache: cache, skills: skills, managedAgentIDs: ["claude"], now: now)
        #expect(report.status == .available)
        #expect(report.agentStates["claude"] == .available)
        #expect(report.unmatched == 0)
        let summary = try #require(report.summaries[skill.id])
        #expect(summary.count == 2)
        #expect(summary.lastUsed == first)
        #expect(summary.agents.map(\.agentID) == ["claude"])
        #expect(cache.events.count == 2)

        let store = SkillUsageStore(url: URL(fileURLWithPath: root.path("cache/usage.json")))
        try store.save(cache)
        let saved = try String(contentsOf: store.url, encoding: .utf8)
        #expect(!saved.contains("TOP_SECRET_PROMPT"))
        #expect(!saved.contains("SECRET"))
        #expect(!saved.contains(root.root))
        #expect(store.load() == cache)
        let permissions = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }

    @Test func piCountsExpansionEventsButNotListingsMentionsOrReads() async throws {
        let root = try TempTree()
        let (_, skills) = try await makeSkills(root, names: ["alpha"])
        let skill = try #require(skills.first)
        let location = skill.sourcePath! + "/SKILL.md"
        let when = now.addingTimeInterval(-600)
        let expansion = piExpansion("pi-1", "alpha", location: location, when, body: "SECRET_BODY", suffix: "SECRET_PROMPT")
        let arrayExpansion: [String: Any] = [
            "type": "message", "id": "pi-2", "timestamp": iso(when), "message": [
                "role": "user", "content": [["type": "text",
                    "text": "<skill name=\"alpha\" location=\"\(location)\">\nSECRET_BODY\n</skill>"]]
            ]
        ]
        let systemListing: [String: Any] = [
            "type": "message", "id": "sys-1", "timestamp": iso(when), "message": [
                "role": "system", "content": "Available: <skill name=\"alpha\" location=\"\(location)\">listing</skill>"
            ]
        ]
        let assistantRead: [String: Any] = [
            "type": "message", "id": "pi-3", "timestamp": iso(when), "message": [
                "role": "assistant", "content": [[
                    "type": "toolCall", "id": "read-1", "name": "read",
                    "arguments": ["path": location]
                ]]
            ]
        ]
        let userMention: [String: Any] = [
            "type": "message", "id": "pi-4", "timestamp": iso(when), "message": [
                "role": "user", "content": "Please use <skill name=\"alpha\" location=\"\(location)\"> later"
            ]
        ]
        let toolResult: [String: Any] = [
            "type": "message", "id": "pi-5", "timestamp": iso(when), "message": [
                "role": "toolResult", "content": [["type": "text",
                    "text": "<skill name=\"alpha\" location=\"\(location)\">SECRET_BODY</skill>"]]
            ]
        ]
        try writeLines([expansion, arrayExpansion, systemListing, assistantRead, userMention, toolResult],
                       at: ".pi/agent/sessions/p/session.jsonl", root: root, modified: now)

        var cache = SkillUsageCache(); cache.enabled = true
        let scanner = SkillUsageScanner(home: root.root, environment: [:], clock: UsageTestClock(date: now))
        cache = try scanner.scan(cache: cache, agentIDs: ["pi"])
        let report = SkillUsageBuilder.report(cache: cache, skills: skills, managedAgentIDs: ["pi"], now: now)
        #expect(report.status == .available)
        #expect(report.summaries[skill.id]?.count == 2)
        #expect(report.unmatched == 0)
        let store = SkillUsageStore(url: URL(fileURLWithPath: root.path("cache/usage.json")))
        try store.save(cache)
        let saved = try String(contentsOf: store.url, encoding: .utf8)
        #expect(!saved.contains("SECRET_BODY"))
        #expect(!saved.contains("SECRET_PROMPT"))
        #expect(!saved.contains(root.root))
    }

    @Test func codexCountsStructuredSkillReadsOnlyAndSkipsAliases() async throws {
        let root = try TempTree()
        let (_, skills) = try await makeSkills(root, names: ["alpha"])
        let skill = try #require(skills.first)
        let when = now.addingTimeInterval(-120)
        let first = codexCall("codex-1", "alpha", when)
        let duplicate = codexCall("codex-1", "alpha", when)
        let directName: [String: Any] = [
            "type": "response_item", "timestamp": iso(when), "payload": [
                "type": "function_call", "name": "skills.read", "call_id": "codex-2",
                "arguments": "{\"package\":\"alpha\"}"
            ]
        ]
        let alias = codexCall("codex-3", "r0", when)
        let exec = ["type": "response_item", "timestamp": iso(when), "payload": [
            "type": "function_call", "name": "exec_command", "call_id": "codex-4",
            "arguments": "{\"cmd\":\"cat \(skill.sourcePath!)/SKILL.md\"}"
        ]] as [String: Any]
        let instructions = ["type": "response_item", "timestamp": iso(when), "payload": [
            "type": "message", "role": "developer",
            "content": [["type": "input_text", "text": "<skills_instructions><skill>alpha</skill></skills_instructions>"]]
        ]] as [String: Any]
        let listing = ["type": "response_item", "timestamp": iso(when), "payload": [
            "type": "function_call", "namespace": "skills", "name": "list", "call_id": "codex-5", "arguments": "{}"
        ]] as [String: Any]
        try writeLines([first, duplicate, directName, alias, exec, instructions, listing],
                       at: ".codex/sessions/2026/12/23/rollout.jsonl", root: root, modified: now)

        var cache = SkillUsageCache(); cache.enabled = true
        let scanner = SkillUsageScanner(home: root.root, environment: [:], clock: UsageTestClock(date: now))
        cache = try scanner.scan(cache: cache, agentIDs: ["codex"])
        let report = SkillUsageBuilder.report(cache: cache, skills: skills, managedAgentIDs: ["codex"], now: now)
        // Codex 只认结构化的 skills.read，且只接受裸技能名，因此标注为有限覆盖。
        #expect(report.agentStates["codex"] == .limited)
        #expect(report.status == .limited)
        #expect(report.summaries[skill.id]?.count == 2)
        #expect(report.unmatched == 0)
    }

    @Test func thirtyDayBoundaryAndNoRecordsAreDistinct() async throws {
        let root = try TempTree()
        let (_, skills) = try await makeSkills(root, names: ["alpha", "beta"])
        let alpha = try #require(skills.first { $0.name == "alpha" })
        let beta = try #require(skills.first { $0.name == "beta" })
        let cutoff = now.addingTimeInterval(-SkillUsageScanner.retention)
        try writeLines([
            claudeSkill("at-cutoff", "alpha", cutoff),
            claudeSkill("before-cutoff", "alpha", cutoff.addingTimeInterval(-1)),
            claudeSkill("future", "alpha", now.addingTimeInterval(1))
        ], at: ".claude/projects/p/session.jsonl", root: root, modified: now)
        var cache = SkillUsageCache(); cache.enabled = true
        let scanner = SkillUsageScanner(home: root.root, environment: [:], clock: UsageTestClock(date: now))
        cache = try scanner.scan(cache: cache, agentIDs: ["claude"])
        let report = SkillUsageBuilder.report(cache: cache, skills: skills, managedAgentIDs: ["claude"], now: now)
        #expect(report.summaries[alpha.id]?.count == 1)
        #expect(report.summaries[alpha.id]?.lastUsed == cutoff)
        #expect(report.summaries[beta.id] == nil)
        #expect(report.status == .available)

        // An available root with no files means "no records", not "unavailable".
        let emptyRoot = try TempTree()
        try FileManager.default.createDirectory(atPath: emptyRoot.path(".pi/agent/sessions"), withIntermediateDirectories: true)
        var empty = SkillUsageCache(); empty.enabled = true
        let emptyScanner = SkillUsageScanner(home: emptyRoot.root, environment: [:], clock: UsageTestClock(date: now))
        empty = try emptyScanner.scan(cache: empty, agentIDs: ["pi"])
        let emptyReport = SkillUsageBuilder.report(cache: empty, skills: skills, managedAgentIDs: ["pi"], now: now)
        #expect(emptyReport.status == .available)
        #expect(emptyReport.summaries.isEmpty)
    }

    @Test func nestedTranscriptsCountAndCompressedRecordsStayIncomplete() async throws {
        let root = try TempTree()
        let (_, skills) = try await makeSkills(root, names: ["alpha"])
        let skill = try #require(skills.first)
        let when = now.addingTimeInterval(-60)
        // Claude 子代理 transcript 与 Pi 嵌套会话沿用同一格式，一并计入。
        try writeLines([claudeSkill("nested-1", "alpha", when)],
                       at: ".claude/projects/p/session/subagents/agent.jsonl", root: root, modified: now)
        try writeLines([piExpansion("pi-nested", "alpha", location: skill.sourcePath! + "/SKILL.md", when)],
                       at: ".pi/agent/sessions/p/session/sub/child.jsonl", root: root, modified: now)
        // Codex 的压缩记录无法解析，只能标为不完整，不能显示为完整零次。
        try root.write(".codex/sessions/2026/12/23/rollout.jsonl.zst", "synthetic compressed placeholder")
        try writeLines([], at: ".codex/sessions/2026/12/23/rollout.jsonl", root: root, modified: now)

        var cache = SkillUsageCache(); cache.enabled = true
        let scanner = SkillUsageScanner(home: root.root, environment: [:], clock: UsageTestClock(date: now))
        cache = try scanner.scan(cache: cache, agentIDs: ["claude", "pi", "codex"])
        let report = SkillUsageBuilder.report(cache: cache, skills: skills,
            managedAgentIDs: ["claude", "pi", "codex"], now: now)
        #expect(report.agentStates["claude"] == .available)
        #expect(report.agentStates["pi"] == .available)
        #expect(report.agentStates["codex"] == .partial)
        #expect(report.status == .partial)
        #expect(report.summaries[skill.id]?.count == 2)
        #expect(report.summaries[skill.id]?.agents.map(\.agentID).sorted() == ["claude", "pi"])

        // 只有压缩记录的 Codex 根也是不完整，而不是可用的零条记录。
        let compressedRoot = try TempTree()
        try compressedRoot.write(".codex/sessions/2026/12/23/rollout.jsonl.zst", "synthetic compressed placeholder")
        var only = SkillUsageCache(); only.enabled = true
        let compressed = try SkillUsageScanner(home: compressedRoot.root, environment: [:],
            clock: UsageTestClock(date: now)).scan(cache: only, agentIDs: ["codex"])
        let compressedReport = SkillUsageBuilder.report(cache: compressed, skills: skills,
            managedAgentIDs: ["codex"], now: now)
        #expect(compressedReport.agentStates["codex"] == .partial)
        #expect(compressedReport.status == .partial)
        #expect(compressedReport.summaries.isEmpty)
    }

    @Test func refreshReusesUnchangedFilesAndReplacesChangedFileEvents() async throws {
        let root = try TempTree()
        let (_, skills) = try await makeSkills(root, names: ["alpha"])
        let skill = try #require(skills.first)
        let firstDate = now.addingTimeInterval(-7200)
        let secondDate = now.addingTimeInterval(-60)
        let path = ".claude/projects/p/session.jsonl"
        try writeLines([claudeSkill("call-1", "alpha", firstDate)], at: path, root: root, modified: now)
        let scanner = SkillUsageScanner(home: root.root, environment: [:], clock: UsageTestClock(date: now))
        var cache = SkillUsageCache(); cache.enabled = true
        cache = try scanner.scan(cache: cache, agentIDs: ["claude"])
        #expect(cache.events.count == 1)
        let stateAfterFirst = cache.files

        let again = try scanner.scan(cache: cache, agentIDs: ["claude"])
        #expect(again.events == cache.events)
        #expect(again.files == stateAfterFirst)

        try writeLines([claudeSkill("call-1", "alpha", firstDate), claudeSkill("call-2", "alpha", secondDate)],
                       at: path, root: root, modified: now.addingTimeInterval(1))
        let appended = try scanner.scan(cache: again, agentIDs: ["claude"])
        #expect(appended.events.count == 2)
        #expect(Set(appended.events.map(\.key)).count == 2)
        let report = SkillUsageBuilder.report(cache: appended, skills: skills, managedAgentIDs: ["claude"], now: now)
        #expect(report.summaries[skill.id]?.count == 2)

        // Rewriting the file drops a call that is no longer present, even before the 30-day window expires.
        try writeLines([claudeSkill("call-2", "alpha", secondDate)], at: path, root: root, modified: now.addingTimeInterval(2))
        let rewritten = try scanner.scan(cache: appended, agentIDs: ["claude"])
        #expect(rewritten.events.count == 1)
        let rewrittenReport = SkillUsageBuilder.report(cache: rewritten, skills: skills, managedAgentIDs: ["claude"], now: now)
        #expect(rewrittenReport.summaries[skill.id]?.count == 1)
        #expect(rewrittenReport.summaries[skill.id]?.lastUsed == secondDate)
    }

    @Test func abnormalSourcesAreReportedAsPartialOrUnavailableWithoutCrashing() async throws {
        let root = try TempTree()
        let (_, skills) = try await makeSkills(root, names: ["alpha"])
        let skill = try #require(skills.first)
        let when = now.addingTimeInterval(-60)
        let good = try JSONSerialization.data(withJSONObject: claudeSkill("good", "alpha", when))
        var text = String(decoding: good, as: UTF8.self) + "\n{not-json\n"
        text += "{huge\n" // malformed line still leaves valid records readable
        try root.write(".claude/projects/p/session.jsonl", text)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: root.path(".claude/projects/p/session.jsonl"))

        var cache = SkillUsageCache(); cache.enabled = true
        let scanner = SkillUsageScanner(home: root.root, environment: [:], clock: UsageTestClock(date: now))
        cache = try scanner.scan(cache: cache, agentIDs: ["claude", "dsh"])
        var report = SkillUsageBuilder.report(cache: cache, skills: skills, managedAgentIDs: ["claude", "dsh"], now: now)
        #expect(report.agentStates["claude"] == .partial)
        #expect(report.agentStates["dsh"] == .unsupported)
        #expect(report.status == .partial)
        #expect(report.summaries[skill.id]?.count == 1)

        // Missing roots are unavailable, not "no records".
        let missing = try scanner.scan(cache: cache, agentIDs: ["codex"])
        report = SkillUsageBuilder.report(cache: missing, skills: skills, managedAgentIDs: ["codex"], now: now)
        #expect(report.agentStates["codex"] == .missing)
        #expect(report.status == .unavailable)

        // Unsupported-only scope is unavailable too.
        let unsupported = try scanner.scan(cache: cache, agentIDs: ["dsh"])
        report = SkillUsageBuilder.report(cache: unsupported, skills: skills, managedAgentIDs: ["dsh"], now: now)
        #expect(report.agentStates["dsh"] == .unsupported)
        #expect(report.status == .unavailable)
    }

    @Test func scopeChangesOnlyKeepManagedAgentRecordsAndSkipSymlinksOutsideScope() async throws {
        let root = try TempTree()
        let (_, skills) = try await makeSkills(root, names: ["alpha"])
        let skill = try #require(skills.first)
        let when = now.addingTimeInterval(-60)
        try writeLines([claudeSkill("claude-1", "alpha", when)],
                       at: ".claude/projects/p/session.jsonl", root: root, modified: now)
        try writeLines([piExpansion("pi-1", "alpha", location: skill.sourcePath! + "/SKILL.md", when)],
                       at: ".pi/agent/sessions/p/session.jsonl", root: root, modified: now)

        let outside = try TempTree()
        try writeLines([claudeSkill("outside-1", "alpha", when)],
                       at: "outside/session.jsonl", root: outside, modified: now)
        let link = root.path(".claude/projects/linked")
        try FileManager.default.createDirectory(atPath: root.path(".claude/projects"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: outside.path("outside"))

        let scanner = SkillUsageScanner(home: root.root, environment: [:], clock: UsageTestClock(date: now))
        var cache = SkillUsageCache(); cache.enabled = true
        cache = try scanner.scan(cache: cache, agentIDs: ["claude"])
        #expect(cache.events.allSatisfy { $0.agentID == "claude" })
        #expect(cache.events.count == 1)
        #expect(cache.events.first?.skillName == "alpha")

        // Narrowing scope drops the earlier Agent's records; only Pi is read afterwards.
        cache = try scanner.scan(cache: cache, agentIDs: ["pi"])
        #expect(cache.events.count == 1 && cache.events.first?.agentID == "pi")
        #expect(cache.files.values.allSatisfy { $0.agentID == "pi" })
        let report = SkillUsageBuilder.report(cache: cache, skills: skills, managedAgentIDs: ["pi"], now: now)
        #expect(report.summaries[skill.id]?.count == 1)
        #expect(report.summaries[skill.id]?.agents.map(\.agentID) == ["pi"])

        // Expanding scope marks the new Agent incomplete until a scan reads it.
        let pending = SkillUsageBuilder.report(cache: cache, skills: skills, managedAgentIDs: ["pi", "claude"], now: now)
        #expect(pending.status == .partial)
        #expect(pending.agentStates["claude"] == .partial)
    }

    @Test func sameNamedSkillsAreNotMisattributed() async throws {
        let root = try TempTree()
        for index in 0..<2 {
            try root.write("sources/dup\(index)/SKILL.md", try SkillDocument.template(name: "dup", description: "Duplicate \(index)"))
        }
        let library = SkillLibrary(root: URL(fileURLWithPath: root.path("library")))
        for index in 0..<2 {
            let directory = URL(fileURLWithPath: root.path("sources/dup\(index)"))
            let candidate = try #require(SkillScanner.candidates(at: directory,
                source: SkillSource(kind: .local, location: directory.path)).first)
            _ = try await library.importSkill(candidate)
        }
        let skills = try await library.load().skills.filter { $0.name == "dup" }
        #expect(skills.count == 2)
        let first = try #require(skills.first)
        let second = try #require(skills.last)
        let when = now.addingTimeInterval(-60)
        try writeLines([claudeSkill("claude-dup", "dup", when)],
                       at: ".claude/projects/p/session.jsonl", root: root, modified: now)
        let scanner = SkillUsageScanner(home: root.root, environment: [:], clock: UsageTestClock(date: now))
        var cache = SkillUsageCache(); cache.enabled = true
        cache = try scanner.scan(cache: cache, agentIDs: ["claude"])
        var report = SkillUsageBuilder.report(cache: cache, skills: skills, managedAgentIDs: ["claude"], now: now)
        // Claude's Skill tool carries only a name, so two library entries with that name stay unassigned.
        #expect(report.summaries.isEmpty)
        #expect(report.unmatched == 1)

        try writeLines([piExpansion("pi-first", "dup", location: first.sourcePath! + "/SKILL.md", when)],
                       at: ".pi/agent/sessions/p/session.jsonl", root: root, modified: now)
        cache = try scanner.scan(cache: cache, agentIDs: ["pi"])
        report = SkillUsageBuilder.report(cache: cache, skills: skills, managedAgentIDs: ["pi"], now: now)
        #expect(report.summaries[first.id]?.count == 1)
        #expect(report.summaries[second.id] == nil)
        #expect(report.unmatched == 0)
    }
}
