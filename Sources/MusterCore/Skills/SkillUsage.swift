import Foundation

/// Availability of local structured skill events for one managed Agent.
/// `limited`：能读取，但只识别一部分结构化调用（例如 Codex 的 skills.read 只接受属性明确的技能名）。
public enum SkillUsageAgentState: String, Codable, Sendable {
    case available, partial, limited, missing, unsupported
}

/// Overall answer shown above the library. Missing roots and unreadable records never become "no records";
/// `limited` 表示可读但只能识别部分 Agent 的结构化调用（如 Codex），不提示刷新重试。
public enum SkillUsageStatus: String, Codable, Sendable {
    case available, limited, partial, unavailable
}

/// One local structured skill call/expand record. Only names, timestamps and opaque hashes are kept;
/// transcript lines, prompts, tool bodies, credentials and raw paths are never persisted.
public struct SkillUsageEvent: Codable, Equatable, Sendable {
    public let key: String
    public let skillName: String
    public let locationKey: String?
    public let agentID: String
    public let date: Date
    let sourceID: String

    public init(key: String, skillName: String, locationKey: String? = nil, agentID: String, date: Date, sourceID: String) {
        self.key = key
        self.skillName = skillName
        self.locationKey = locationKey
        self.agentID = agentID
        self.date = date
        self.sourceID = sourceID
    }
}

public struct SkillUsageFileState: Codable, Equatable, Sendable {
    public let agentID: String
    public let size: Int64
    public let modified: Date

    public init(agentID: String, size: Int64, modified: Date) {
        self.agentID = agentID
        self.size = size
        self.modified = modified
    }
}

public struct SkillUsageCache: Codable, Equatable, Sendable {
    public var schema = 1
    public var enabled = false
    public var events: [SkillUsageEvent] = []
    /// Keyed by a hash of the transcript path; the path itself is not stored.
    public var files: [String: SkillUsageFileState] = [:]
    public var scannedAgentIDs: Set<String> = []
    public var agentStates: [String: SkillUsageAgentState] = [:]
    public var lastScan: Date?

    public init() {}
}

public struct SkillUsageStore: Sendable {
    public let url: URL

    public init(url: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Muster/skill-usage.json")) {
        self.url = url
    }

    public func load() -> SkillUsageCache? {
        guard let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(SkillUsageCache.self, from: data),
              cache.schema == 1 else { return nil }
        return cache
    }

    public func save(_ cache: SkillUsageCache) throws {
        var value = cache
        value.schema = 1
        let data = try JSONEncoder().encode(value)
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                              attributes: [.posixPermissions: 0o700])
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".muster-" + UUID().uuidString)
        defer { try? fm.removeItem(at: temporary) }
        guard fm.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]),
              Darwin.rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    public func clear() throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}

public struct SkillUsageAgentSummary: Equatable, Sendable {
    public let agentID: String
    public let count: Int
    public let lastUsed: Date
}

public struct SkillUsageSummary: Equatable, Sendable {
    public let count: Int
    public let lastUsed: Date
    public let agents: [SkillUsageAgentSummary]
}

public struct SkillUsageReport: Equatable, Sendable {
    public let status: SkillUsageStatus
    public let agentStates: [String: SkillUsageAgentState]
    public let summaries: [UUID: SkillUsageSummary]
    public let unmatched: Int
    public let lastScan: Date?

    public static let empty = Self(status: .unavailable, agentStates: [:], summaries: [:], unmatched: 0, lastScan: nil)
}

/// Reads only structured local skill call/expand records from Claude Code, Codex and Pi.
/// It never matches installs, deployments, plain mentions or ordinary document reads.
public struct SkillUsageScanner: Sendable {
    public static let supportedAgents: Set<String> = ["claude", "codex", "pi"]
    public static let retention: TimeInterval = 30 * 24 * 60 * 60
    /// One very large transcript line is skipped rather than held in memory indefinitely.
    public static let maxLineBytes = 8 * 1024 * 1024

    public let home: String
    public let environment: [String: String]
    public let clock: Clock

    public init(home: String = NSHomeDirectory(), environment: [String: String] = ProcessInfo.processInfo.environment,
                clock: Clock = SystemClock()) {
        self.home = home
        self.environment = environment
        self.clock = clock
    }

    public func scan(cache previous: SkillUsageCache, agentIDs: Set<String>) throws -> SkillUsageCache {
        let now = clock.now()
        let cutoff = now.addingTimeInterval(-Self.retention)
        var cache = previous
        cache.schema = 1
        cache.scannedAgentIDs = agentIDs
        cache.lastScan = now
        cache.events = Self.deduplicated(cache.events.filter {
            agentIDs.contains($0.agentID) && $0.date >= cutoff && $0.date <= now
        })
        cache.files = cache.files.filter { _, state in agentIDs.contains(state.agentID) }

        var states: [String: SkillUsageAgentState] = [:]
        for id in agentIDs.sorted() {
            try Task.checkCancellation()
            guard Self.supportedAgents.contains(id),
                  let location = AgentRegistry.agent(id)?.transcript else {
                states[id] = .unsupported
                continue
            }
            let root = URL(fileURLWithPath: location.resolve(home: home, environment: environment))
            var isDirectory: ObjCBool = false
            let readableRoot = FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory)
                && isDirectory.boolValue && FileManager.default.isReadableFile(atPath: root.path)
            var enumerationFailed = false
            guard readableRoot, let enumerator = FileManager.default.enumerator(at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey,
                                             .contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles],
                errorHandler: { _, _ in enumerationFailed = true; return true }) else {
                states[id] = .missing
                removeCachedFiles(agentID: id, keeping: [], cache: &cache)
                continue
            }
            var seen = Set<String>()
            var incomplete = false
            for case let url as URL in enumerator {
                try Task.checkCancellation()
                let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey,
                                                .contentModificationDateKey, .fileSizeKey]
                guard let values = try? url.resourceValues(forKeys: keys) else { incomplete = true; continue }
                // Never follow links into an Agent or directory outside the managed transcript root.
                if values.isSymbolicLink == true {
                    if values.isDirectory == true { enumerator.skipDescendants() }
                    continue
                }
                // Claude 子代理和 Pi 嵌套会话沿用同一格式，不再限制固定层级。
                let name = url.lastPathComponent
                if values.isRegularFile == true,
                   [".jsonl.zst", ".jsonl.gz", ".jsonl.zstd"].contains(where: { name.hasSuffix($0) }) {
                    // 压缩记录目前无法解析，只能把该 Agent 标为不完整，不能当成完整“无记录”。
                    incomplete = true
                    continue
                }
                guard url.pathExtension == "jsonl",
                      values.isRegularFile == true, let modified = values.contentModificationDate else { continue }
                let sourceID = Self.hash(id + "\n" + url.standardizedFileURL.path)
                seen.insert(sourceID)
                if modified < cutoff {
                    cache.files[sourceID] = nil
                    cache.events.removeAll { $0.sourceID == sourceID }
                    continue
                }
                let size = Int64(values.fileSize ?? 0)
                if let known = cache.files[sourceID], known.agentID == id, known.size == size,
                   abs(known.modified.timeIntervalSince(modified)) < 0.001 { continue }
                do {
                    let result = try readEvents(from: url, agentID: id, sourceID: sourceID,
                                                cutoff: cutoff, now: now)
                    cache.events.removeAll { $0.sourceID == sourceID }
                    cache.events.append(contentsOf: result.events)
                    cache.files[sourceID] = SkillUsageFileState(agentID: id, size: size, modified: modified)
                    if result.skipped > 0 { incomplete = true }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    incomplete = true
                }
            }
            removeCachedFiles(agentID: id, keeping: seen, cache: &cache)
            if incomplete || enumerationFailed {
                states[id] = .partial
            } else {
                // Codex 的 skills.read 只接受裸技能名（短别名、plugin:name、包 ID 和路径均不归属），
                // 且常见会话格式为无法解析的压缩记录，因此只能如实标为有限覆盖。
                states[id] = id == "codex" ? .limited : .available
            }
        }
        cache.events = Self.deduplicated(cache.events)
        cache.agentStates = states
        return cache
    }

    private func removeCachedFiles(agentID: String, keeping seen: Set<String>, cache: inout SkillUsageCache) {
        let stale = cache.files.filter { $0.value.agentID == agentID && !seen.contains($0.key) }.map(\.key)
        for sourceID in stale {
            cache.files[sourceID] = nil
            cache.events.removeAll { $0.sourceID == sourceID }
        }
    }

    private static func deduplicated(_ events: [SkillUsageEvent]) -> [SkillUsageEvent] {
        var byKey: [String: SkillUsageEvent] = [:]
        for event in events {
            if let existing = byKey[event.key] {
                // Keep the newest timestamp for the same structured call; never double count.
                if event.date > existing.date { byKey[event.key] = event }
            } else {
                byKey[event.key] = event
            }
        }
        return byKey.values.sorted { $0.date == $1.date ? $0.key < $1.key : $0.date < $1.date }
    }

    // MARK: - Bounded JSONL line reading

    private struct ReadResult {
        var events: [SkillUsageEvent] = []
        var skipped = 0
    }

    private func readEvents(from url: URL, agentID: String, sourceID: String,
                            cutoff: Date, now: Date) throws -> ReadResult {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let parser = TimestampParser()
        var result = ReadResult()
        var pending = Data()
        var oversized = false
        var lineNumber = 0

        func consume(_ line: Data) {
            lineNumber += 1
            guard !line.isEmpty else { return }
            let outcome = parseLine(line, agentID: agentID, sourceID: sourceID,
                                    lineNumber: lineNumber, parser: parser, cutoff: cutoff, now: now)
            switch outcome {
            case .events(let events): result.events.append(contentsOf: events)
            case .skipped: result.skipped += 1
            }
        }

        while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            var start = chunk.startIndex
            while start < chunk.endIndex {
                if oversized {
                    if let newline = chunk[start...].firstIndex(of: 0x0A) {
                        oversized = false
                        start = chunk.index(after: newline)
                        continue
                    }
                    break
                }
                if let newline = chunk[start...].firstIndex(of: 0x0A) {
                    let piece = chunk[start..<newline]
                    if pending.count + piece.count > Self.maxLineBytes {
                        result.skipped += 1
                        pending.removeAll(keepingCapacity: true)
                        lineNumber += 1
                    } else {
                        pending.append(contentsOf: piece)
                        consume(pending)
                        pending.removeAll(keepingCapacity: true)
                    }
                    start = chunk.index(after: newline)
                } else {
                    let piece = chunk[start...]
                    if pending.count + piece.count > Self.maxLineBytes {
                        result.skipped += 1
                        pending.removeAll(keepingCapacity: true)
                        oversized = true
                        lineNumber += 1
                    } else {
                        pending.append(contentsOf: piece)
                    }
                    break
                }
            }
        }
        if !oversized, !pending.isEmpty { consume(pending) }
        return result
    }

    private enum ParseOutcome { case events([SkillUsageEvent]), skipped }

    private func parseLine(_ data: Data, agentID: String, sourceID: String, lineNumber: Int,
                           parser: TimestampParser, cutoff: Date, now: Date) -> ParseOutcome {
        let decoder = JSONDecoder()
        switch agentID {
        case "claude": return parseClaude(data, decoder: decoder, sourceID: sourceID, lineNumber: lineNumber,
                                          parser: parser, cutoff: cutoff, now: now)
        case "pi": return parsePi(data, decoder: decoder, sourceID: sourceID, lineNumber: lineNumber,
                                  parser: parser, cutoff: cutoff, now: now)
        case "codex": return parseCodex(data, decoder: decoder, sourceID: sourceID, lineNumber: lineNumber,
                                        parser: parser, cutoff: cutoff, now: now)
        default: return .skipped
        }
    }

    // MARK: - Agent event shapes

    private struct ClaudeLine: Decodable {
        var type: String?
        var timestamp: String?
        var message: Message?

        enum CodingKeys: String, CodingKey { case type, timestamp, message }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try? c.decode(String.self, forKey: .type)
            timestamp = try? c.decode(String.self, forKey: .timestamp)
            if type == "assistant" { message = try? c.decode(Message.self, forKey: .message) }
        }
        struct Message: Decodable {
            var content: [Block]?
            enum CodingKeys: String, CodingKey { case content }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                content = try? c.decode([Block].self, forKey: .content)
            }
        }
        struct Block: Decodable {
            var type: String?
            var id: String?
            var name: String?
            var input: Input?
            enum CodingKeys: String, CodingKey { case type, id, name, input }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                type = try? c.decode(String.self, forKey: .type)
                id = try? c.decode(String.self, forKey: .id)
                name = try? c.decode(String.self, forKey: .name)
                input = try? c.decode(Input.self, forKey: .input)
            }
        }
        struct Input: Decodable {
            var skill: String?
            enum CodingKeys: String, CodingKey { case skill }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                skill = try? c.decode(String.self, forKey: .skill)
            }
        }
    }

    private func parseClaude(_ data: Data, decoder: JSONDecoder, sourceID: String, lineNumber: Int,
                             parser: TimestampParser, cutoff: Date, now: Date) -> ParseOutcome {
        guard let line = try? decoder.decode(ClaudeLine.self, from: data) else { return .skipped }
        // Canonical assistant rows only. api-request-blob repeats the same tool_use block.
        guard line.type == "assistant",
              let timestamp = line.timestamp.flatMap(parser.parse),
              timestamp >= cutoff, timestamp <= now else { return .events([]) }
        var events: [SkillUsageEvent] = []
        for block in line.message?.content ?? [] {
            guard block.type == "tool_use", block.name == "Skill",
                  let name = block.input?.skill?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { continue }
            let identity = block.id?.isEmpty == false ? block.id! : "\(sourceID):\(lineNumber):\(name)"
            events.append(SkillUsageEvent(key: Self.hash("claude\n" + identity), skillName: name,
                                          locationKey: nil, agentID: "claude", date: timestamp, sourceID: sourceID))
        }
        return .events(events)
    }

    private struct PiLine: Decodable {
        var type: String?
        var id: String?
        var timestamp: String?
        var message: PiMessage?

        enum CodingKeys: String, CodingKey { case type, id, timestamp, message }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try? c.decode(String.self, forKey: .type)
            id = try? c.decode(String.self, forKey: .id)
            timestamp = try? c.decode(String.self, forKey: .timestamp)
            if type == "message" { message = try? c.decode(PiMessage.self, forKey: .message) }
        }
        struct PiMessage: Decodable {
            var role: String?
            var texts: [String] = []
            enum CodingKeys: String, CodingKey { case role, content }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                role = try? c.decode(String.self, forKey: .role)
                if role != "user" { return }
                if let text = try? c.decode(String.self, forKey: .content) {
                    texts = [text]
                } else if let blocks = try? c.decode([PiBlock].self, forKey: .content) {
                    texts = blocks.compactMap(\.text)
                }
            }
        }
        struct PiBlock: Decodable {
            var text: String?
            enum CodingKeys: String, CodingKey { case type, text }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                let type = try? c.decode(String.self, forKey: .type)
                if type == "text" { text = try? c.decode(String.self, forKey: .text) }
            }
        }
    }

    private func parsePi(_ data: Data, decoder: JSONDecoder, sourceID: String, lineNumber: Int,
                         parser: TimestampParser, cutoff: Date, now: Date) -> ParseOutcome {
        // Most Pi lines contain no expansion; skip decoding them without touching their contents.
        guard data.range(of: Data("<skill name=".utf8)) != nil else { return .events([]) }
        guard let line = try? decoder.decode(PiLine.self, from: data) else { return .skipped }
        guard line.type == "message", line.message?.role == "user",
              let timestamp = line.timestamp.flatMap(parser.parse),
              timestamp >= cutoff, timestamp <= now else { return .events([]) }
        var events: [SkillUsageEvent] = []
        for text in line.message?.texts ?? [] {
            guard let block = Self.piSkillBlock(text) else { continue }
            let locationKey = block.location.map { location in
                let directory = URL(fileURLWithPath: location).deletingLastPathComponent()
                    .resolvingSymlinksInPath().path
                return Self.hash("path\n" + directory)
            }
            let identity = line.id?.isEmpty == false ? line.id! : "\(sourceID):\(lineNumber):\(block.name)"
            events.append(SkillUsageEvent(key: Self.hash("pi\n" + identity), skillName: block.name,
                                          locationKey: locationKey, agentID: "pi", date: timestamp, sourceID: sourceID))
        }
        return .events(events)
    }

    /// Pi expands `/skill:name` into a user message starting with `<skill name="..." location="...">`.
    /// The body is deliberately ignored; only that opening tag is read.
    static func piSkillBlock(_ text: String) -> (name: String, location: String?)? {
        let trimmed = text.drop(while: \.isWhitespace)
        guard trimmed.hasPrefix("<skill "), let end = trimmed.firstIndex(of: ">") else { return nil }
        let tag = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 7)..<end]
        let attributes = parseAttributes(tag)
        guard let name = attributes["name"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return nil }
        let location = attributes["location"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (name, location?.isEmpty == true ? nil : location)
    }

    private static func parseAttributes(_ text: Substring) -> [String: String] {
        var result: [String: String] = [:]
        var index = text.startIndex
        while index < text.endIndex {
            while index < text.endIndex, text[index].isWhitespace { index = text.index(after: index) }
            guard index < text.endIndex else { break }
            let keyStart = index
            while index < text.endIndex, text[index] != "=", !text[index].isWhitespace {
                index = text.index(after: index)
            }
            let key = String(text[keyStart..<index])
            while index < text.endIndex, text[index].isWhitespace { index = text.index(after: index) }
            guard !key.isEmpty, index < text.endIndex, text[index] == "=" else {
                if index < text.endIndex { index = text.index(after: index) }
                continue
            }
            index = text.index(after: index)
            while index < text.endIndex, text[index].isWhitespace { index = text.index(after: index) }
            guard index < text.endIndex else { break }
            let value: String
            if text[index] == "\"" {
                index = text.index(after: index)
                let start = index
                while index < text.endIndex, text[index] != "\"" { index = text.index(after: index) }
                value = String(text[start..<index])
                if index < text.endIndex { index = text.index(after: index) }
            } else if text[index] == "'" {
                index = text.index(after: index)
                let start = index
                while index < text.endIndex, text[index] != "'" { index = text.index(after: index) }
                value = String(text[start..<index])
                if index < text.endIndex { index = text.index(after: index) }
            } else {
                let start = index
                while index < text.endIndex, !text[index].isWhitespace { index = text.index(after: index) }
                value = String(text[start..<index])
            }
            result[key] = value
        }
        return result
    }

    private struct CodexLine: Decodable {
        var type: String?
        var timestamp: String?
        var payload: Payload?

        enum CodingKeys: String, CodingKey { case type, timestamp, payload }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try? c.decode(String.self, forKey: .type)
            timestamp = try? c.decode(String.self, forKey: .timestamp)
            if type == "response_item" { payload = try? c.decode(Payload.self, forKey: .payload) }
        }
        struct Payload: Decodable {
            var type: String?
            var name: String?
            var namespace: String?
            var callID: String?
            var arguments: String?

            enum CodingKeys: String, CodingKey { case type, name, namespace, callID = "call_id", arguments }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                type = try? c.decode(String.self, forKey: .type)
                name = try? c.decode(String.self, forKey: .name)
                namespace = try? c.decode(String.self, forKey: .namespace)
                callID = try? c.decode(String.self, forKey: .callID)
                arguments = try? c.decode(String.self, forKey: .arguments)
            }
        }
    }

    private struct CodexArguments: Decodable {
        var package: String?
        enum CodingKeys: String, CodingKey { case package }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            package = try? c.decode(String.self, forKey: .package)
        }
    }

    private func parseCodex(_ data: Data, decoder: JSONDecoder, sourceID: String, lineNumber: Int,
                            parser: TimestampParser, cutoff: Date, now: Date) -> ParseOutcome {
        guard let line = try? decoder.decode(CodexLine.self, from: data) else { return .skipped }
        guard line.type == "response_item", let payload = line.payload,
              payload.type == "function_call",
              (payload.namespace == "skills" && payload.name == "read")
                || (payload.namespace == nil && (payload.name == "skills.read" || payload.name == "skills__read")),
              let timestamp = line.timestamp.flatMap(parser.parse),
              timestamp >= cutoff, timestamp <= now else { return .events([]) }
        guard let arguments = payload.arguments.flatMap({ $0.data(using: .utf8) }),
              let parsed = try? decoder.decode(CodexArguments.self, from: arguments),
              let package = parsed.package?.trimmingCharacters(in: .whitespacesAndNewlines),
              !package.isEmpty, package.count <= 128 else { return .events([]) }
        // Short aliases (r0, r1...) and package IDs/paths cannot be mapped reliably without session state.
        // Ignoring them is better than attaching the record to a same-named library skill.
        if package.range(of: #"^r[0-9]+$"#, options: .regularExpression) != nil
            || package.contains("/") || package.contains("\\") || package.contains(":")
            || package.contains(where: \.isWhitespace) { return .events([]) }
        let identity = payload.callID?.isEmpty == false ? payload.callID! : "\(sourceID):\(lineNumber):\(package)"
        return .events([SkillUsageEvent(key: Self.hash("codex\n" + identity), skillName: package,
                                        locationKey: nil, agentID: "codex", date: timestamp, sourceID: sourceID)])
    }

    // MARK: - Stable opaque keys

    static func hash(_ value: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }
}

public enum SkillUsageBuilder {
    public static func report(cache: SkillUsageCache?, skills: [SkillRecord], managedAgentIDs: Set<String>,
                              now: Date) -> SkillUsageReport {
        guard let cache, cache.enabled else { return .empty }
        let cutoff = now.addingTimeInterval(-SkillUsageScanner.retention)
        let states = agentStates(cache: cache, managedAgentIDs: managedAgentIDs)
        let supported = managedAgentIDs.filter { SkillUsageScanner.supportedAgents.contains($0) }
        let readable = supported.filter {
            [.available, .partial, .limited].contains(states[$0])
        }
        let status: SkillUsageStatus
        if supported.isEmpty || readable.isEmpty {
            status = .unavailable
        } else if supported.contains(where: { states[$0] == .partial || states[$0] == .missing || states[$0] == .unsupported }) {
            status = .partial
        } else if supported.contains(where: { states[$0] == .limited }) {
            status = .limited
        } else {
            status = .available
        }

        let sourcePaths: [(UUID, String)] = skills.compactMap { skill in
            guard let path = skill.sourcePath else { return nil }
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            return (skill.id, SkillUsageScanner.hash("path\n" + resolved))
        }
        let names = Dictionary(grouping: skills, by: \.name)

        var eventsByKey: [String: SkillUsageEvent] = [:]
        for event in cache.events where managedAgentIDs.contains(event.agentID)
            && event.date >= cutoff && event.date <= now {
            eventsByKey[event.key] = event
        }

        struct Accumulator {
            var count = 0
            var lastUsed: Date
            var agents: [String: (count: Int, lastUsed: Date)] = [:]
        }
        var totals: [UUID: Accumulator] = [:]
        var unmatched = 0
        for event in eventsByKey.values {
            let target: UUID?
            if let locationKey = event.locationKey {
                let matches = sourcePaths.filter { $0.1 == locationKey }.map(\.0)
                target = matches.count == 1 ? matches[0] : nil
            } else if let candidates = names[event.skillName], candidates.count == 1 {
                target = candidates[0].id
            } else {
                target = nil
            }
            guard let id = target else { unmatched += 1; continue }
            var entry = totals[id] ?? Accumulator(count: 0, lastUsed: event.date)
            entry.count += 1
            entry.lastUsed = max(entry.lastUsed, event.date)
            var agent = entry.agents[event.agentID] ?? (0, event.date)
            agent.count += 1
            agent.lastUsed = max(agent.lastUsed, event.date)
            entry.agents[event.agentID] = agent
            totals[id] = entry
        }
        let summaries = totals.mapValues { entry in
            SkillUsageSummary(count: entry.count, lastUsed: entry.lastUsed,
                agents: entry.agents.map { SkillUsageAgentSummary(agentID: $0.key, count: $0.value.count,
                                                                  lastUsed: $0.value.lastUsed) }
                    .sorted { $0.lastUsed == $1.lastUsed ? $0.agentID < $1.agentID : $0.lastUsed > $1.lastUsed })
        }
        return SkillUsageReport(status: status, agentStates: states, summaries: summaries,
                                unmatched: unmatched, lastScan: cache.lastScan)
    }

    private static func agentStates(cache: SkillUsageCache, managedAgentIDs: Set<String>) -> [String: SkillUsageAgentState] {
        var states: [String: SkillUsageAgentState] = [:]
        for id in managedAgentIDs {
            if !SkillUsageScanner.supportedAgents.contains(id) {
                states[id] = .unsupported
            } else if !cache.scannedAgentIDs.contains(id) {
                states[id] = .partial
            } else {
                states[id] = cache.agentStates[id] ?? .missing
            }
        }
        return states
    }
}
