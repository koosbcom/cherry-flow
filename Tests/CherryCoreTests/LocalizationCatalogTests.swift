import CherryCore
import Foundation
import Testing

// Checks the app's string catalogs as plain JSON, so it runs on Linux where the SwiftUI app does not build.
// Screen cards reuse `unlocalizedLiterals` and `untranslatedSentences` on their own source files.

/// The package root, found from this file's path.
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// Every `*.xcstrings` file under `Sources/CherryFlow/Resources`, subfolders included, because SwiftPM compiles those too.
func catalogFiles(in dir: URL = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources")) -> [URL] {
    guard let walk = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return [] }
    return walk.compactMap { $0 as? URL }.filter { $0.pathExtension == "xcstrings" }.sorted { $0.path < $1.path }
}

/// The lines of a source file, for the two helpers below.
func sourceLines(_ relativePath: String) throws -> [String] {
    try String(contentsOf: packageRoot.appendingPathComponent(relativePath), encoding: .utf8)
        .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
}

// MARK: - Catalogs

/// What is wrong with one catalog: it must parse, have source language `en`, and give every key a pt-BR value in state
/// `translated` whose format arguments match English by position and type. Empty means it is fine.
///
/// Each pt-BR branch (plain, plural or device) is compared with the English branch at the same place, then with English's
/// `other` form there, then with the key. Every branch must use the same arguments as its English counterpart.
func catalogProblems(_ data: Data) -> [String] {
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return ["does not parse as JSON"] }
    var problems: [String] = []
    if root["sourceLanguage"] as? String != "en" { problems.append("sourceLanguage is not en") }
    guard let strings = root["strings"] as? [String: Any] else { return problems + ["has no strings"] }
    for key in strings.keys.sorted() {
        let localizations = (strings[key] as? [String: Any])?["localizations"] as? [String: Any] ?? [:]
        let english = Dictionary(stringUnits(localizations["en"]).map { ($0.path, $0.value) }, uniquingKeysWith: { a, _ in a })
        let portuguese = stringUnits(localizations["pt-BR"])
        if portuguese.isEmpty { problems.append("\(key): no pt-BR value"); continue }
        for unit in portuguese {
            let place = unit.path.isEmpty ? "" : " (\(unit.path.joined(separator: "/")))"
            if unit.state != "translated" { problems.append("\(key)\(place): pt-BR state is \(unit.state)") }
            if unit.value.isEmpty { problems.append("\(key)\(place): pt-BR value is empty") }
            let source = english[unit.path] ?? english[Array(unit.path.dropLast()) + ["other"]] ?? key
            guard let en = formatArguments(source) else { problems.append("\(key)\(place): English reads one argument as two types"); continue }
            guard let pt = formatArguments(unit.value) else { problems.append("\(key)\(place): pt-BR reads one argument as two types"); continue }
            // Only a Portuguese plural form English lacks (or that English leaves to the key) may drop arguments.
            if pt != en { problems.append("\(key)\(place): pt-BR arguments \(describe(pt)) differ from en \(describe(en))") }
        }
    }
    return problems
}

/// Every `stringUnit` under one localization, with its path through the variations (`["variations", "plural", "one"]`).
private func stringUnits(_ node: Any?, path: [String] = []) -> [(path: [String], state: String, value: String)] {
    guard let dict = node as? [String: Any] else { return [] }
    var units: [(path: [String], state: String, value: String)] = []
    if let unit = dict["stringUnit"] as? [String: Any] {
        units.append((path, unit["state"] as? String ?? "missing", unit["value"] as? String ?? ""))
    }
    for (name, child) in dict where name != "stringUnit" { units += stringUnits(child, path: path + [name]) }
    return units
}

/// The type each format argument is read as, by its 1-based position, `*` widths and precisions included.
/// `%1$lld … %2$@` and `%2$@ … %1$lld` give the same map; nil when one position is read as two types.
func formatArguments(_ text: String) -> [Int: String]? {
    let pattern = #"%(?:(\d+)\$)?[-+ #0']*(\*(?:\d+\$)?|\d+)?(?:\.(\*(?:\d+\$)?|\d+))?(hh|h|ll|l|q|z|t|j|L)?([@dDiuUxXoOfFeEgGaAcCsSp%])"#
    let regex = try! NSRegularExpression(pattern: pattern)
    var arguments: [Int: String] = [:]
    var next = 1
    var conflict = false
    func assign(_ position: Int, _ type: String) {
        if let old = arguments[position], old != type { conflict = true }
        arguments[position] = type
    }
    func star(_ field: String?) {
        guard let field, field.hasPrefix("*") else { return }
        if let n = Int(field.dropFirst().dropLast()) { assign(n, "int") } else { assign(next, "int"); next += 1 }
    }
    for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
        func group(_ i: Int) -> String? { Range(match.range(at: i), in: text).map { String(text[$0]) } }
        let conversion = group(5)!
        if conversion == "%" { continue }
        star(group(2))
        star(group(3))
        let length = group(4) ?? ""
        let type: String
        switch conversion {
        // Signedness matters: -1 read through %u prints 4294967295.
        case "d", "i": type = "int" + length
        case "u", "x", "X", "o": type = "uint" + length
        case "D": type = "intl"
        case "U", "O": type = "uintl"
        case "f", "F", "e", "E", "g", "G", "a", "A": type = length == "L" ? "longdouble" : "double"
        case "@": type = "object"
        default: type = conversion + length
        }
        if let n = group(1).flatMap(Int.init) { assign(n, type) } else { assign(next, type); next += 1 }
    }
    return conflict ? nil : arguments
}

private func describe(_ arguments: [Int: String]) -> String {
    "[" + arguments.keys.sorted().map { "\($0):\(arguments[$0]!)" }.joined(separator: " ") + "]"
}

// MARK: - Source checks

/// SwiftUI views, scenes and modifiers whose first unlabelled string literal is looked up as a localized key.
let swiftUIKeyCalls: Set<String> = [
    "Text", "Button", "Label", "Toggle", "Section", "Picker", "TextField", "SecureField", "Menu", "Link", "Tab",
    "ProgressView", "LabeledContent", "Stepper", "DisclosureGroup", "Gauge", "ContentUnavailableView",
    "Window", "WindowGroup", "CommandMenu", "MenuBarExtra",
    "navigationTitle", "help", "accessibilityLabel", "accessibilityHint", "alert", "confirmationDialog",
]

/// One string literal in Swift code, with the call whose own arguments hold it.
struct SourceLiteral {
    var text: String
    var call: String?       // nil when it is not an argument of a named call
    var argument: Int       // 0-based argument index in that call
    var label: String?      // the argument's label, such as `localized` or `verbatim`
    var whole: Bool         // the literal starts its argument
    var complete: Bool      // the literal is the whole argument, nothing before or after it
    var callHasBundle: Bool // that call itself passes `bundle:`
}

/// Reads Swift source well enough for the checks below: comments are skipped; plain, raw (`#"…"#`) and multiline
/// (`"""`) strings are single tokens; each call's arguments are counted across lines.
func sourceLiterals(_ lines: [String]) -> [SourceLiteral] {
    let chars = Array(lines.joined(separator: "\n"))
    final class Frame {
        let call: String?
        var argument = 0, label: String?, tokens = 0, hasBundle = false
        var argumentTokens: [Int: Int] = [:]
        func bump() { tokens += 1; argumentTokens[argument, default: 0] += 1 }
        var literals: [(text: String, argument: Int, label: String?, whole: Bool)] = []
        init(_ call: String?) { self.call = call }
    }
    var stack = [Frame(nil)]
    var found: [SourceLiteral] = []
    var lastIdentifier: String?
    func close(_ frame: Frame) {
        found += frame.literals.map {
            SourceLiteral(text: $0.text, call: frame.call, argument: $0.argument, label: $0.label, whole: $0.whole,
                          complete: $0.whole && frame.argumentTokens[$0.argument] == 1, callHasBundle: frame.hasBundle)
        }
    }
    func isIdent(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }
    func at(_ i: Int) -> Character? { i < chars.count ? chars[i] : nil }
    func starts(_ s: String, _ i: Int) -> Bool {
        let s = Array(s)
        return i + s.count <= chars.count && Array(chars[i..<(i + s.count)]) == s
    }
    /// The index after a comment that starts at `i`, nested block comments included; nil when none starts there.
    func skipComment(_ i: Int) -> Int? {
        var i = i
        if starts("//", i) { while i < chars.count, !chars[i].isNewline { i += 1 }; return i }
        guard starts("/*", i) else { return nil }
        var depth = 0
        while i < chars.count {
            if starts("/*", i) { depth += 1; i += 2 } else if starts("*/", i) { depth -= 1; i += 2; if depth == 0 { break } } else { i += 1 }
        }
        return i
    }
    /// The index of the next character that is not whitespace or a comment.
    func skipTrivia(_ i: Int) -> Int {
        var i = i
        while i < chars.count {
            if chars[i].isWhitespace { i += 1 } else if let end = skipComment(i) { i = end } else { break }
        }
        return i
    }
    /// A quote, or a run of `#`s followed by one, opens a string; `##` alone (as in a regex literal) does not.
    func opensString(_ i: Int) -> Bool {
        var j = i
        while at(j) == "#" { j += 1 }
        return at(j) == "\""
    }
    /// Skips a string literal whose opening `#`s or quote start at `i`; returns its text and the index after it.
    func readString(_ start: Int) -> (String, Int) {
        var i = start, hashes = 0
        while at(i) == "#" { hashes += 1; i += 1 }
        let multiline = starts("\"\"\"", i)
        i += multiline ? 3 : 1
        let end = (multiline ? "\"\"\"" : "\"") + String(repeating: "#", count: hashes)
        let escape = "\\" + String(repeating: "#", count: hashes)
        var text = ""
        while i < chars.count {
            if starts(end, i) { i += end.count; break }
            if starts(escape, i) {
                let j = i + escape.count
                if at(j) == "(" { // interpolation: skip to its closing parenthesis, strings inside included
                    var depth = 0, k = j
                    while k < chars.count {
                        if let end = skipComment(k) { k = end; continue }
                        if opensString(k) { k = readString(k).1; continue }
                        if chars[k] == "(" { depth += 1 } else if chars[k] == ")" { depth -= 1; if depth == 0 { k += 1; break } }
                        k += 1
                    }
                    text += "\\(" + ")"
                    i = k
                    continue
                }
                text += String(chars[i..<min(j + 1, chars.count)])
                i = j + 1
                continue
            }
            text.append(chars[i]); i += 1
        }
        return (multiline ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text, i)
    }
    var i = 0
    while i < chars.count {
        let c = chars[i]
        let frame = stack.last!
        if c.isWhitespace { i += 1; continue }
        if let end = skipComment(i) { i = end; continue }
        if opensString(i) {
            let (text, after) = readString(i)
            frame.literals.append((text, frame.argument, frame.label, frame.tokens == 0))
            frame.bump(); lastIdentifier = nil; i = after
            continue
        }
        if isIdent(c) {
            var j = i
            while j < chars.count, isIdent(chars[j]) { j += 1 }
            let word = String(chars[i..<j])
            let k = skipTrivia(j)
            if frame.tokens == 0, at(k) == ":", at(k + 1) != ":" { // an argument label
                frame.label = word
                if word == "bundle" { frame.hasBundle = true }
                i = k + 1; lastIdentifier = nil
                continue
            }
            frame.bump(); lastIdentifier = word; i = j
            continue
        }
        switch c {
        case "(", "[", "{":
            frame.bump()
            stack.append(Frame(c == "(" ? lastIdentifier : nil))
        case ")", "]", "}":
            if stack.count > 1 { close(stack.removeLast()) }
        case ",":
            frame.argument += 1; frame.label = nil; frame.tokens = 0
        default:
            frame.bump()
        }
        lastIdentifier = nil
        i += 1
    }
    stack.reversed().forEach(close)
    return found
}

/// SwiftUI calls whose key is a string literal and that name no `bundle:` of their own, so SwiftUI would look the key up
/// in the main bundle, which has no catalogs. `verbatim:` and literals with no letters outside `\(…)` pass.
/// Each finding reads `Call("key")`.
func unlocalizedLiterals(in lines: [String]) -> [String] {
    sourceLiterals(lines).filter {
        guard let call = $0.call, swiftUIKeyCalls.contains(call) else { return false }
        return $0.argument == 0 && $0.label == nil && $0.whole && !$0.callHasBundle && hasLetters($0.text)
    }.map { "\($0.call!)(\"\($0.text)\")" }
}

/// English sentence literals (three or more words, starting with a capital) that nothing translates. A literal passes only
/// as the key of its own enclosing `String(localized:…, bundle:)`, `coreText(` or SwiftUI call with `bundle:`, or when
/// `Tests/CherryCoreTests/Fixtures/machine-read/<allow>.txt` lists it with a reason (text written to cards, threads,
/// prompts, logs or the dispatcher). Comments are not code and are skipped.
func untranslatedSentences(in lines: [String], allow: String) -> [String] {
    let allowed = machineReadStrings(allow)
    return sourceLiterals(lines).filter { literal in
        let text = collapsed(literal.text)
        guard isSentence(text), !allowed.contains(text) else { return false }
        guard literal.complete, let call = literal.call else { return true }
        if call == "String", literal.label == "localized", literal.callHasBundle { return false }
        if call == "coreText", literal.argument == 0, literal.label == nil { return false }
        if swiftUIKeyCalls.contains(call), literal.argument == 0, literal.label == nil, literal.callHasBundle { return false }
        return true
    }.map { collapsed($0.text) }
}

/// The strings in one machine-read allowlist that carry a reason.
func machineReadStrings(_ table: String) -> Set<String> {
    let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/\(table).txt")
    return parseMachineRead((try? String(contentsOf: file, encoding: .utf8)) ?? "").allowed
}

/// Parses an allowlist. Each line is `<string> # <reason>`; blank lines and lines starting with `#` are skipped.
/// A line with no reason exempts nothing and is reported.
func parseMachineRead(_ text: String) -> (allowed: Set<String>, missingReason: [String]) {
    var allowed: Set<String> = [], missing: [String] = []
    for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
        guard let cut = trimmed.range(of: " # ", options: .backwards),
              !trimmed[cut.upperBound...].trimmingCharacters(in: .whitespaces).isEmpty else { missing.append(trimmed); continue }
        allowed.insert(collapsed(String(trimmed[..<cut.lowerBound])))
    }
    return (allowed, missing)
}

private func collapsed(_ text: String) -> String {
    text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}

private func withoutInterpolations(_ text: String, _ replacement: String) -> String {
    text.replacingOccurrences(of: ##"\\#*\([^)]*\)"##, with: replacement, options: .regularExpression)
}

private func hasLetters(_ literal: String) -> Bool { withoutInterpolations(literal, "").contains { $0.isLetter } }

private func isSentence(_ text: String) -> Bool {
    guard let first = text.first, first.isUppercase else { return false }
    return withoutInterpolations(text, "x").split(separator: " ").filter { $0.contains { $0.isLetter } }.count >= 3
}

// MARK: - Tests

@Suite struct LocalizationCatalogTests {
    static func catalog(_ strings: String) -> Data {
        Data(#"{ "sourceLanguage" : "en", "version" : "1.0", "strings" : { \#(strings) } }"#.utf8)
    }
    static func pt(_ key: String, _ value: String, state: String = "translated") -> Data {
        catalog(#""\#(key)" : { "localizations" : { "pt-BR" : { "stringUnit" : { "state" : "\#(state)", "value" : "\#(value)" } } } }"#)
    }

    @Test("CF-218 every catalog in Sources/CherryFlow/Resources is complete in pt-BR") func realCatalogsPass() throws {
        let files = catalogFiles()
        #expect(files.contains { $0.lastPathComponent == "Common.xcstrings" })
        for file in files {
            let problems = catalogProblems(try Data(contentsOf: file))
            #expect(problems.isEmpty, "\(file.lastPathComponent): \(problems)")
        }
    }

    @Test("CF-325 the expected tables are all there") func expectedTables() {
        let names = Set(catalogFiles().map { $0.deletingPathExtension().lastPathComponent })
        let expected: Set<String> = ["AddProject", "Alerts", "AppMessages", "AutoMerge", "Common", "Decisions", "Deliverables", "Feature",
                                     "ScenarioCards", "SendBack", "Settings", "Shell", "SinglePR", "SinglePRRollout", "SinglePRSync"]
        #expect(expected.subtracting(names).isEmpty, "missing tables: \(expected.subtracting(names).sorted())")
    }

    @Test("CF-218 every table carries the probe key") func everyTableHasProbe() throws {
        for file in catalogFiles() {
            let root = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
            #expect((root?["strings"] as? [String: Any])?["probe"] != nil, "\(file.lastPathComponent) has no probe key")
        }
    }

    @Test("CF-218 catalogs in subfolders are found") func nestedCatalogs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cf218-\(UUID().uuidString)")
        let nested = root.appendingPathComponent("Screens/Board")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("{}".utf8).write(to: root.appendingPathComponent("Top.xcstrings"))
        try Data("{}".utf8).write(to: nested.appendingPathComponent("Nested.xcstrings"))
        try Data("{}".utf8).write(to: nested.appendingPathComponent("notes.txt"))
        #expect(catalogFiles(in: root).map(\.lastPathComponent).sorted() == ["Nested.xcstrings", "Top.xcstrings"])
    }

    @Test("CF-218 a key with only English fails") func englishOnlyFails() {
        let data = Self.catalog(#""Hello there" : { "localizations" : { "en" : { "stringUnit" : { "state" : "translated", "value" : "Hello there" } } } }"#)
        #expect(catalogProblems(data) == ["Hello there: no pt-BR value"])
        #expect(catalogProblems(Self.catalog(#""Bare" : { }"#)) == ["Bare: no pt-BR value"])
        #expect(catalogProblems(Self.catalog(#""Skip me" : { "shouldTranslate" : false }"#)) == ["Skip me: no pt-BR value"])
    }

    @Test("CF-218 mismatched %lld and %@ fails") func mismatchedSpecifiersFail() {
        #expect(catalogProblems(Self.pt("%lld cards in %@", "%@ cartões em %@")).count == 1)
        #expect(catalogProblems(Self.pt("%1$lld cards in %2$@", "Em %2$@: %1$lld cartões")).isEmpty)
        #expect(catalogProblems(Self.pt("%lld cards in %@", "Em %2$@: %1$lld cartões")).isEmpty)
        #expect(catalogProblems(Self.pt("%1$lld cards in %2$@", "%2$lld cartões em %1$@")).count == 1)
        #expect(catalogProblems(Self.pt("%*d wide", "%*f largo")).count == 1)
        #expect(catalogProblems(Self.pt("%.*f done", "%.*f feito")).isEmpty)
        #expect(catalogProblems(Self.pt("%@ and %@", "%@")).count == 1)
        #expect(catalogProblems(Self.pt("%d left", "%u restantes")).count == 1)
        #expect(catalogProblems(Self.pt("%lld left", "%ld restantes")).count == 1)
        #expect(catalogProblems(Self.pt("%u left", "%x restantes")).isEmpty)
        #expect(catalogProblems(Self.pt("100%% done", "100%% feito")).isEmpty)
    }

    @Test("CF-218 states new, needs_review and stale fail") func untranslatedStatesFail() {
        for state in ["new", "needs_review", "stale"] {
            #expect(catalogProblems(Self.pt("Save", "Salvar", state: state)) == ["Save: pt-BR state is \(state)"])
        }
    }

    @Test("CF-218 a source language other than en fails") func wrongSourceFails() {
        #expect(catalogProblems(Data(#"{ "sourceLanguage" : "pt-BR", "strings" : { } }"#.utf8)) == ["sourceLanguage is not en"])
        #expect(catalogProblems(Data("not json".utf8)) == ["does not parse as JSON"])
    }

    @Test("CF-218 each variant is checked against its own English branch") func variants() {
        func plural(_ one: String, _ other: String, state: String = "translated") -> String {
            #"{ "variations" : { "plural" : { "one" : { "stringUnit" : { "state" : "\#(state)", "value" : "\#(one)" } }, "other" : { "stringUnit" : { "state" : "translated", "value" : "\#(other)" } } } } }"#
        }
        // English (the key) has the count in every form, so pt-BR one may not drop it.
        let dropped = Self.catalog(#""%lld cards" : { "localizations" : { "pt-BR" : \#(plural("um cartão", "%lld cartões")) } }"#)
        #expect(catalogProblems(dropped).count == 1)
        let bad = Self.catalog(#""%lld cards" : { "localizations" : { "pt-BR" : \#(plural("%@ cartão", "%lld cartões", state: "new")) } }"#)
        #expect(catalogProblems(bad).count == 2)
        // English and pt-BR plurals whose branches use different arguments, matched branch by branch.
        let paired = Self.catalog(#""cards" : { "localizations" : { "en" : \#(plural("one card in %@", "%lld cards")), "pt-BR" : \#(plural("um cartão em %@", "%lld cartões")) } }"#)
        #expect(catalogProblems(paired).isEmpty)
        // A Portuguese-only plural form falls back to English's other form.
        let many = Self.catalog(#""%lld cards" : { "localizations" : { "pt-BR" : { "variations" : { "plural" : { "many" : { "stringUnit" : { "state" : "translated", "value" : "%lld cartões" } }, "other" : { "stringUnit" : { "state" : "translated", "value" : "%lld cartões" } } } } } } }"#)
        #expect(catalogProblems(many).isEmpty)
        // A branch both languages define keeps every argument, even in a plural form.
        let both = Self.catalog(#""cards" : { "localizations" : { "en" : \#(plural("%1$lld card in %2$@", "%1$lld cards in %2$@")), "pt-BR" : \#(plural("%1$lld cartão", "%1$lld cartões em %2$@")) } }"#)
        #expect(catalogProblems(both).count == 1)
        // A pt-BR-only plural form is held to English's other form and may not drop an argument.
        let manyDrops = Self.catalog(#""cards" : { "localizations" : { "en" : \#(plural("%1$lld card in %2$@", "%1$lld cards in %2$@")), "pt-BR" : { "variations" : { "plural" : { "one" : { "stringUnit" : { "state" : "translated", "value" : "%1$lld cartão em %2$@" } }, "many" : { "stringUnit" : { "state" : "translated", "value" : "%1$lld cartões" } }, "other" : { "stringUnit" : { "state" : "translated", "value" : "%1$lld cartões em %2$@" } } } } } } }"#)
        #expect(catalogProblems(manyDrops).count == 1)
        // A device variant may not drop an argument.
        let device = Self.catalog(#""Open %@" : { "localizations" : { "pt-BR" : { "variations" : { "device" : { "mac" : { "stringUnit" : { "state" : "translated", "value" : "Abrir" } }, "other" : { "stringUnit" : { "state" : "translated", "value" : "Abrir %@" } } } } } } }"#)
        #expect(catalogProblems(device).count == 1)
    }

    @Test("CF-218 unlocalizedLiterals flags a bare Text") func unlocalizedLiteralsRule() {
        #expect(unlocalizedLiterals(in: [#"    Text("Hello")"#]) == [#"Text("Hello")"#])
        #expect(unlocalizedLiterals(in: [#"Text("Hello", tableName: "Common", bundle: .cherry)"#]).isEmpty)
        #expect(unlocalizedLiterals(in: [#"Text(verbatim: "·")"#]).isEmpty)
        #expect(unlocalizedLiterals(in: [#"Button("Save") { save() }"#, #".help("Opens the board")"#]).count == 2)
        #expect(unlocalizedLiterals(in: [#"Text("\(count)")"#, #"// Text("Hello")"#, #"Text(name)"#, #"/* Text("Hi") */"#]).isEmpty)
    }

    @Test("CF-218 unlocalizedLiterals reads each call's own arguments across lines") func unlocalizedLiteralsCalls() {
        #expect(unlocalizedLiterals(in: ["Text(", #"    "Hello""#, ")"]) == [#"Text("Hello")"#])
        #expect(unlocalizedLiterals(in: [#"Text("Hello","#, #"     tableName: "Common","#, #"     bundle: .cherry)"#]).isEmpty)
        #expect(unlocalizedLiterals(in: [##"Text(#"Raw "quoted""#)"##]) == [##"Text("Raw "quoted"")"##])
        #expect(unlocalizedLiterals(in: [#"Window("Cherry Flow", id: "main") {"#, #"CommandMenu("Go") {"#]) == [#"Window("Cherry Flow")"#, #"CommandMenu("Go")"#])
        // A bundle on a neighbouring call or in a comment does not count.
        #expect(unlocalizedLiterals(in: [#"HStack { Text("Hello"); Text("Bye", bundle: .cherry) }"#]) == [#"Text("Hello")"#])
        #expect(unlocalizedLiterals(in: [#"Text("Hello") // bundle: .cherry"#]) == [#"Text("Hello")"#])
        #expect(unlocalizedLiterals(in: [#"Text(String(localized: "Hello", bundle: .cherry))"#]).isEmpty)
        // A label may be split from its colon by a newline or a comment.
        #expect(unlocalizedLiterals(in: [#"Text("Hello", bundle"#, "    : .cherry)"]).isEmpty)
        #expect(unlocalizedLiterals(in: [#"Text("Hello", bundle /* the app's */ : .cherry)"#]).isEmpty)
        // A comment inside an interpolation does not hide the next call.
        #expect(unlocalizedLiterals(in: [#"Text(verbatim: "Count: \(count /* ) " */)")"#, #"Text("Hello")"#]) == [#"Text("Hello")"#])
    }

    @Test("CF-218 untranslatedSentences flags English sentences nothing translates") func untranslatedSentencesRule() {
        let bare = #"problems.append("The board could not be read")"#
        #expect(untranslatedSentences(in: [bare], allow: "None") == ["The board could not be read"])
        #expect(untranslatedSentences(in: [#"problems.append(String(localized: "The board could not be read", table: "Board", bundle: .cherry))"#], allow: "None").isEmpty)
        #expect(untranslatedSentences(in: [#"problems.append(coreText("The board could not be read", table: "Board"))"#], allow: "None").isEmpty)
        #expect(untranslatedSentences(in: [#"Text("The board could not be read", tableName: "Board", bundle: .cherry)"#], allow: "None").isEmpty)
        #expect(untranslatedSentences(in: [#"let id = "CF-12", kind = "Two words", lower = "the board is empty""#], allow: "None").isEmpty)
    }

    @Test("CF-218 untranslatedSentences checks each literal's own call across lines") func untranslatedSentencesCalls() {
        #expect(untranslatedSentences(in: ["problems.append(coreText(", #"    "The board could not be read","#, #"    table: "Board""#, "))"], allow: "None").isEmpty)
        #expect(untranslatedSentences(in: ["Text(", #"    "The board could not be read","#, "    bundle: .cherry", ")"], allow: "None").isEmpty)
        #expect(untranslatedSentences(in: ["let text = \"\"\"", "    The board could not be read", "    \"\"\""], allow: "None") == ["The board could not be read"])
        #expect(untranslatedSentences(in: [#"x = 1 // "The board could not be read""#], allow: "None").isEmpty)
        // Any other `localized:` label, a String(localized:) with no bundle, or a non-key argument does not count.
        #expect(untranslatedSentences(in: [#"log(localized: "The board could not be read")"#], allow: "None").count == 1)
        #expect(untranslatedSentences(in: [#"String(localized: "The board could not be read")"#], allow: "None").count == 1)
        #expect(untranslatedSentences(in: [#"coreText("Key", table: "Board", "The board could not be read")"#], allow: "None").count == 1)
        // The literal must be the whole key, not the start of a longer expression.
        #expect(untranslatedSentences(in: [#"coreText("The board could not be read".lowercased(), table: "Common")"#], allow: "None").count == 1)
        #expect(untranslatedSentences(in: [#"Text("The board could not be read" + suffix, bundle: .cherry)"#], allow: "None").count == 1)
    }

    @Test("CF-229 a regex literal with ## does not open a raw string") func regexHashes() {
        let line = #"if s.firstMatch(of: /(?m)^## Acceptance criteria\s*$/) == nil { out.append(coreText("It needs an Acceptance criteria section.", table: "Feature")) }"#
        #expect(untranslatedSentences(in: [line], allow: "None").isEmpty)
        #expect(untranslatedSentences(in: [#"let r = /## Goal/; problems.append("The board could not be read")"#], allow: "None") == ["The board could not be read"])
        #expect(unlocalizedLiterals(in: [##"Text(#"Raw "quoted""#)"##]) == [##"Text("Raw "quoted"")"##])
    }

    @Test("CF-218 a // comment ends at a CRLF line end") func crlfLineEnds() {
        let source = [
            "let prompt = \"\"\"",
            #"    Count: \(count // a comment"#,
            "    )",
            "    \"\"\"",
            #"Text("Hello")"#,
            #"problems.append("The board could not be read")"#,
        ].joined(separator: "\r\n")
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        #expect(unlocalizedLiterals(in: [source]) == [#"Text("Hello")"#])
        #expect(untranslatedSentences(in: [source], allow: "None") == ["The board could not be read"])
        #expect(unlocalizedLiterals(in: lines) == [#"Text("Hello")"#])
    }

    @Test("CF-218 untranslatedSentences skips strings in the machine-read allowlist") func allowlist() {
        let line = #"problems.append("The board could not be read")"#
        #expect(machineReadStrings("LocalizationFixture").contains("The board could not be read"))
        #expect(untranslatedSentences(in: [line], allow: "LocalizationFixture").isEmpty)
    }

    @Test("CF-574 a missing gh points to Provider setup in Alerts, in plain pt-BR") func ghMissingAlert() throws {
        let alerts = try #require(try catalogStrings()["Alerts"])
        let key = "Not installed. Open Provider setup to install it."
        let ptBR = try #require(plainValue(alerts[key], "pt-BR"))
        #expect(!ptBR.isEmpty)
        #expect(technicalWords(in: ptBR) == [])
        let catalog = try String(contentsOf: packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Alerts.xcstrings"), encoding: .utf8)
        #expect(!catalog.contains("brew install gh"))
        #expect(try !sourceLines("Sources/CherryFlow/AppModel+Nudges9.swift").contains { $0.contains("brew install gh") })
    }

    @Test("CF-574 the GitHub repository picker names its bundle for every text") func gitHubRepoPickerLiterals() throws {
        let lines = try sourceLines("Sources/CherryFlow/GitHubRepoPicker.swift")
        #expect(unlocalizedLiterals(in: lines) == [])
        #expect(untranslatedSentences(in: lines, allow: "GitHubRepos") == [])
    }

    @Test("CF-218 an allowlist entry needs a reason") func allowlistNeedsReason() throws {
        let parsed = parseMachineRead("The board could not be read\nA line with a hash # \nThe log line here # written to the log\n# a comment")
        #expect(parsed.allowed == ["The log line here"])
        #expect(parsed.missingReason == ["The board could not be read", "A line with a hash #"])
        let dir = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read")
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where name.hasSuffix(".txt") {
            let text = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
            #expect(parseMachineRead(text).missingReason.isEmpty, "\(name) has entries without a reason")
        }
    }
}
