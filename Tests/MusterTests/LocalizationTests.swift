import Foundation
import Testing

/// `L10n.t` silently falls back to the English key when a translation is missing, so the
/// Chinese UI leaks English without any error. Scan the literal keys used by the source and
/// keep both string tables complete.
@Suite struct LocalizationTests {
    @Test func sourceKeysExistInBothLanguages() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let keys = try literalKeys(in: root.appendingPathComponent("Sources/Muster"))
        #expect(keys.count > 100, "The scanner found almost no keys; it is probably broken.")

        let en = try stringTable(at: root.appendingPathComponent("Sources/Muster/Resources/en.lproj/Localizable.strings"))
        let zh = try stringTable(at: root.appendingPathComponent("Sources/Muster/Resources/zh-Hans.lproj/Localizable.strings"))

        let missingEnglish = keys.subtracting(en.keys)
        let missingChinese = keys.subtracting(zh.keys)
        #expect(missingEnglish.isEmpty, "Keys missing from en: \(missingEnglish.sorted())")
        #expect(missingChinese.isEmpty, "Keys missing from zh-Hans: \(missingChinese.sorted())")
        #expect(en.keys.sorted() == zh.keys.sorted(),
                "Key sets differ — only en: \(Set(en.keys).subtracting(zh.keys).sorted()), only zh: \(Set(zh.keys).subtracting(en.keys).sorted())")
    }
}

// MARK: - Source scan

/// Collects the literal keys passed to `L10n.t` in every Swift file under `directory`.
/// `L10n.t("a", args)` yields "a"; `L10n.t(c ? "a" : "b")` yields both branches. Calls whose
/// key is only known at runtime (`L10n.t(variable)`) are skipped rather than failed.
private func literalKeys(in directory: URL) throws -> Set<String> {
    let files = try FileManager.default.subpathsOfDirectory(atPath: directory.path)
        .filter { $0.hasSuffix(".swift") }
        .sorted()
    var keys: Set<String> = []
    for path in files {
        let source = try String(contentsOf: directory.appendingPathComponent(path), encoding: .utf8)
        keys.formUnion(literalKeys(in: source))
    }
    return keys
}

private func literalKeys(in source: String) -> Set<String> {
    let chars = Array(source)
    let marker = Array("L10n.t(")
    var keys: Set<String> = []
    var index = 0
    while index + marker.count <= chars.count {
        guard Array(chars[index..<(index + marker.count)]) == marker else {
            index += 1
            continue
        }
        var cursor = index + marker.count
        var depth = 1
        while cursor < chars.count, depth > 0 {
            switch chars[cursor] {
            case "\"": cursor = endOfLiteral(chars, from: cursor)
            case "(", "[", "{": depth += 1
            case ")", "]", "}": depth -= 1
            default: break
            }
            cursor += 1
        }
        guard depth == 0 else { break }
        keys.formUnion(argumentKeys(Array(chars[(index + marker.count)..<(cursor - 1)])))
        index = cursor
    }
    return keys
}

/// Resolves a single argument expression as a ternary of string literals.
private func argumentKeys(_ argument: [Character]) -> Set<String> {
    var expression = trimming(argument)
    while expression.first == "(", expression.last == ")", wrapsEverything(expression) {
        expression = trimming(Array(expression.dropFirst().dropLast()))
    }
    guard !expression.isEmpty else { return [] }

    if expression.first == "\"", endOfLiteral(expression, from: 0) == expression.count - 1 {
        let value = String(expression[1..<(expression.count - 1)])
        return value.contains("\\(") ? [] : [value]
    }

    guard let question = topLevelQuestion(in: expression) else { return [] }
    var depth = 0
    var pendingTernaries = 0
    var cursor = question + 1
    while cursor < expression.count {
        switch expression[cursor] {
        case "\"": cursor = endOfLiteral(expression, from: cursor)
        case "(", "[", "{": depth += 1
        case ")", "]", "}": depth -= 1
        case "?" where depth == 0:
            if expression[safe: cursor + 1] != "?", expression[safe: cursor - 1] != "?" { pendingTernaries += 1 }
        case ":" where depth == 0:
            if pendingTernaries == 0 {
                return argumentKeys(Array(expression[(question + 1)..<cursor]))
                    .union(argumentKeys(Array(expression[(cursor + 1)...])))
            }
            pendingTernaries -= 1
        default: break
        }
        cursor += 1
    }
    return []
}

private func topLevelQuestion(in expression: [Character]) -> Int? {
    var depth = 0
    var cursor = 0
    while cursor < expression.count {
        switch expression[cursor] {
        case "\"": cursor = endOfLiteral(expression, from: cursor)
        case "(", "[", "{": depth += 1
        case ")", "]", "}": depth -= 1
        case "?" where depth == 0:
            // `??` is nil coalescing and `?.` is optional chaining, neither starts a ternary.
            if expression[safe: cursor + 1] != "?", expression[safe: cursor + 1] != ".",
               expression[safe: cursor - 1] != "?" {
                return cursor
            }
        default: break
        }
        cursor += 1
    }
    return nil
}

/// Index of the closing quote of the literal starting at `start`.
private func endOfLiteral(_ chars: [Character], from start: Int) -> Int {
    var cursor = start + 1
    while cursor < chars.count {
        switch chars[cursor] {
        case "\\":
            cursor += chars[safe: cursor + 1] == "(" ? endOfInterpolation(chars, from: cursor + 1) - cursor : 2
        case "\"": return cursor
        default: cursor += 1
        }
    }
    return chars.count - 1
}

/// Index just past the `)` closing a `\(` interpolation that starts at `start`.
private func endOfInterpolation(_ chars: [Character], from start: Int) -> Int {
    var cursor = start + 1
    var depth = 1
    while cursor < chars.count {
        switch chars[cursor] {
        case "\"": cursor = endOfLiteral(chars, from: cursor)
        case "(": depth += 1
        case ")":
            depth -= 1
            if depth == 0 { return cursor + 1 }
        default: break
        }
        cursor += 1
    }
    return chars.count
}

private func wrapsEverything(_ expression: [Character]) -> Bool {
    var depth = 0
    for (index, char) in expression.enumerated() {
        switch char {
        case "\"": return false
        case "(", "[", "{": depth += 1
        case ")", "]", "}":
            depth -= 1
            if depth == 0 { return index == expression.count - 1 }
        default: break
        }
    }
    return false
}

private func trimming(_ chars: [Character]) -> [Character] {
    var start = 0
    var end = chars.count
    while start < end, chars[start].isWhitespace { start += 1 }
    while end > start, chars[end - 1].isWhitespace { end -= 1 }
    return Array(chars[start..<end])
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

// MARK: - String tables

/// Parses `"key" = "value";` lines, including escaped quotes inside either side.
private func stringTable(at url: URL) throws -> [String: String] {
    let chars = Array(try String(contentsOf: url, encoding: .utf8))
    var table: [String: String] = [:]
    var cursor = 0
    while cursor < chars.count {
        guard chars[cursor] == "\"" else {
            cursor += 1
            continue
        }
        let keyEnd = endOfLiteral(chars, from: cursor)
        let key = unescape(String(chars[(cursor + 1)..<keyEnd]))
        cursor = keyEnd + 1
        while cursor < chars.count, chars[cursor].isWhitespace { cursor += 1 }
        if cursor < chars.count, chars[cursor] == ";" {
            // `"key";` is a valid entry whose value is the key itself.
            table[key] = key
            cursor += 1
            continue
        }
        while cursor < chars.count, chars[cursor] != "\"" { cursor += 1 }
        guard cursor < chars.count else { break }
        let valueEnd = endOfLiteral(chars, from: cursor)
        table[key] = unescape(String(chars[(cursor + 1)..<valueEnd]))
        cursor = valueEnd + 1
    }
    return table
}

private func unescape(_ text: String) -> String {
    var result = ""
    var iterator = text.makeIterator()
    while let char = iterator.next() {
        guard char == "\\", let escaped = iterator.next() else {
            result.append(char)
            continue
        }
        switch escaped {
        case "n": result.append("\n")
        case "t": result.append("\t")
        default: result.append(escaped)
        }
    }
    return result
}
