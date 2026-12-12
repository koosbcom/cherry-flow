import Foundation
import Testing

// Checks the app's string catalogs as plain JSON, so it runs on Linux where the SwiftUI app does not build.
// Screen cards reuse `unlocalizedLiterals` and `untranslatedSentences` on their own source files.

/// The package root, found from this file's path.
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// Every `*.xcstrings` file under `Sources/CherryFlow/Resources`.
func catalogFiles() -> [URL] {
    let dir = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources")
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    return names.filter { $0.hasSuffix(".xcstrings") }.sorted().map { dir.appendingPathComponent($0) }
}

/// The lines of a source file, for the two helpers below.
func sourceLines(_ relativePath: String) throws -> [String] {
    try String(contentsOf: packageRoot.appendingPathComponent(relativePath), encoding: .utf8)
        .components(separatedBy: "\n")
}

/// What is wrong with one catalog: it must parse, have source language `en`, and give every key a pt-BR value
/// in state `translated` with the same format specifiers as English. Empty means it is fine.
func catalogProblems(_ data: Data) -> [String] {
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return ["does not parse as JSON"] }
    var problems: [String] = []
    if root["sourceLanguage"] as? String != "en" { problems.append("sourceLanguage is not en") }
    guard let strings = root["strings"] as? [String: Any] else { return problems + ["has no strings"] }
    for key in strings.keys.sorted() {
        let entry = strings[key] as? [String: Any] ?? [:]
        if entry["shouldTranslate"] as? Bool == false { continue }
        let localizations = entry["localizations"] as? [String: Any] ?? [:]
        let enUnits = stringUnits(localizations["en"])
        let english = enUnits.first?.value ?? key
        let enSpecs = formatSpecifiers(english)
        let ptUnits = stringUnits(localizations["pt-BR"])
        if ptUnits.isEmpty { problems.append("\(key): no pt-BR value"); continue }
        // Plural and device variations may drop a number in one form ("um cartão"), so they may use fewer specifiers.
        let varied = ptUnits.count > 1 || (localizations["pt-BR"] as? [String: Any])?["variations"] != nil
        for unit in ptUnits {
            if unit.state != "translated" { problems.append("\(key): pt-BR state is \(unit.state)") }
            if unit.value.isEmpty { problems.append("\(key): pt-BR value is empty") }
            let ptSpecs = formatSpecifiers(unit.value)
            let matches = varied ? Set(ptSpecs).isSubset(of: Set(enSpecs)) : ptSpecs == enSpecs
            if !matches { problems.append("\(key): pt-BR specifiers \(ptSpecs) differ from en \(enSpecs)") }
        }
    }
    return problems
}

/// Every `stringUnit` under one localization, plural and device variations included.
private func stringUnits(_ node: Any?) -> [(state: String, value: String)] {
    guard let dict = node as? [String: Any] else { return [] }
    var units: [(state: String, value: String)] = []
    if let unit = dict["stringUnit"] as? [String: Any] {
        units.append((unit["state"] as? String ?? "missing", unit["value"] as? String ?? ""))
    }
    for (name, child) in dict where name != "stringUnit" { units += stringUnits(child) }
    return units
}

/// Format specifiers such as `%lld`, `%@` and `%1$@`, sorted, so positional reordering in Portuguese still matches.
func formatSpecifiers(_ text: String) -> [String] {
    let pattern = #"%(?:\d+\$)?[-+ #0]*\d*(?:\.\d+)?(?:hh|h|ll|l|q|z|t|j)?[@dDiuUxXoOfFeEgGcCsSpaA%]"#
    let regex = try! NSRegularExpression(pattern: pattern)
    let range = NSRange(text.startIndex..., in: text)
    return regex.matches(in: text, range: range)
        .map { String(text[Range($0.range, in: text)!]) }
        .filter { $0 != "%%" }
        .map { $0.replacingOccurrences(of: #"\d+\$"#, with: "", options: .regularExpression) }
        .sorted()
}

/// SwiftUI views and modifiers whose first string literal is looked up as a localized key.
private let swiftUICalls = ["Text", "Button", "Label", "Toggle", "Section", "Picker", "TextField", "SecureField", "Menu",
                            "Link", "Tab", "ProgressView", "LabeledContent", "Stepper", "DisclosureGroup", "Gauge",
                            "navigationTitle", "help", "accessibilityLabel", "accessibilityHint", "alert", "confirmationDialog"]
private let swiftUICallPattern = #"(?:^|[^A-Za-z0-9_])(?:"# + swiftUICalls.joined(separator: "|") + #")\(\s*"((?:[^"\\]|\\.)*)""#

/// Lines with a SwiftUI call on a string literal that names no `bundle:`, so SwiftUI would look it up in the main bundle,
/// which has no catalogs. `verbatim:` calls and literals with no letters outside `\(…)` pass.
func unlocalizedLiterals(in lines: [String]) -> [String] {
    let regex = try! NSRegularExpression(pattern: swiftUICallPattern)
    return lines.filter { line in
        let code = line.trimmingCharacters(in: .whitespaces)
        if code.hasPrefix("//") || line.contains("bundle:") { return false }
        let range = NSRange(line.startIndex..., in: line)
        return regex.matches(in: line, range: range).contains { match in
            hasLetters(String(line[Range(match.range(at: 1), in: line)!]))
        }
    }.map { $0.trimmingCharacters(in: .whitespaces) }
}

/// English sentence literals (three or more words, starting with a capital) that nothing translates: not the key of
/// `String(localized:…)`, `coreText(` or a SwiftUI call with `bundle:`, and not listed in
/// `Tests/CherryCoreTests/Fixtures/machine-read/<allow>.txt` (text written to cards, threads, prompts, logs or the dispatcher).
func untranslatedSentences(in lines: [String], allow: String) -> [String] {
    let allowed = machineReadStrings(allow)
    let literal = try! NSRegularExpression(pattern: #""((?:[^"\\]|\\.)*)""#)
    let call = try! NSRegularExpression(pattern: swiftUICallPattern)
    var found: [String] = []
    for line in lines {
        let code = line.trimmingCharacters(in: .whitespaces)
        if code.hasPrefix("//") || code.contains("\"\"\"") { continue }
        let range = NSRange(line.startIndex..., in: line)
        let localizedCalls = line.contains("bundle:") ? Set(call.matches(in: line, range: range).map { $0.range(at: 1).location }) : []
        for match in literal.matches(in: line, range: range) {
            let text = String(line[Range(match.range(at: 1), in: line)!])
            guard isSentence(text), !allowed.contains(text) else { continue }
            let before = line[..<Range(match.range, in: line)!.lowerBound].replacingOccurrences(of: " ", with: "")
            if before.hasSuffix("localized:") || before.hasSuffix("coreText(") { continue }
            if localizedCalls.contains(match.range(at: 1).location) { continue }
            found.append(text)
        }
    }
    return found
}

/// The strings in one machine-read allowlist. Each line is `<string> # <reason>`; blank lines and lines starting with `#` are skipped.
func machineReadStrings(_ table: String) -> Set<String> {
    let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/\(table).txt")
    guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
    return Set(text.components(separatedBy: "\n").compactMap { line in
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.hasPrefix("#") { return nil }
        guard let cut = trimmed.range(of: " # ", options: .backwards) else { return trimmed }
        return String(trimmed[..<cut.lowerBound]).trimmingCharacters(in: .whitespaces)
    })
}

private func hasLetters(_ literal: String) -> Bool {
    literal.replacingOccurrences(of: #"\\\([^)]*\)"#, with: "", options: .regularExpression).contains { $0.isLetter }
}

private func isSentence(_ text: String) -> Bool {
    guard let first = text.first, first.isUppercase else { return false }
    let words = text.replacingOccurrences(of: #"\\\([^)]*\)"#, with: "x", options: .regularExpression)
        .split(separator: " ").filter { $0.contains { $0.isLetter } }
    return words.count >= 3
}

@Suite struct LocalizationCatalogTests {
    static func catalog(_ strings: String) -> Data {
        Data(#"{ "sourceLanguage" : "en", "version" : "1.0", "strings" : { \#(strings) } }"#.utf8)
    }

    @Test("CF-218 every catalog in Sources/CherryFlow/Resources is complete in pt-BR") func realCatalogsPass() throws {
        let files = catalogFiles()
        #expect(files.contains { $0.lastPathComponent == "Common.xcstrings" })
        for file in files {
            let problems = catalogProblems(try Data(contentsOf: file))
            #expect(problems.isEmpty, "\(file.lastPathComponent): \(problems)")
        }
    }

    @Test("CF-218 every table carries the probe key") func everyTableHasProbe() throws {
        for file in catalogFiles() {
            let root = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
            #expect((root?["strings"] as? [String: Any])?["probe"] != nil, "\(file.lastPathComponent) has no probe key")
        }
    }

    @Test("CF-218 a key with only English fails") func englishOnlyFails() {
        let data = Self.catalog(#""Hello there" : { "localizations" : { "en" : { "stringUnit" : { "state" : "translated", "value" : "Hello there" } } } }"#)
        #expect(catalogProblems(data) == ["Hello there: no pt-BR value"])
        #expect(catalogProblems(Self.catalog(#""Bare" : { }"#)) == ["Bare: no pt-BR value"])
    }

    @Test("CF-218 mismatched %lld and %@ fails") func mismatchedSpecifiersFail() {
        let data = Self.catalog(#""%lld cards in %@" : { "localizations" : { "pt-BR" : { "stringUnit" : { "state" : "translated", "value" : "%@ cartões em %@" } } } }"#)
        #expect(catalogProblems(data).count == 1)
        let reordered = Self.catalog(#""%1$lld cards in %2$@" : { "localizations" : { "pt-BR" : { "stringUnit" : { "state" : "translated", "value" : "Em %2$@: %1$lld cartões" } } } }"#)
        #expect(catalogProblems(reordered).isEmpty)
    }

    @Test("CF-218 states new, needs_review and stale fail") func untranslatedStatesFail() {
        for state in ["new", "needs_review", "stale"] {
            let data = Self.catalog(#""Save" : { "localizations" : { "pt-BR" : { "stringUnit" : { "state" : "\#(state)", "value" : "Salvar" } } } }"#)
            #expect(catalogProblems(data) == ["Save: pt-BR state is \(state)"])
        }
    }

    @Test("CF-218 a source language other than en fails") func wrongSourceFails() {
        let data = Data(#"{ "sourceLanguage" : "pt-BR", "strings" : { } }"#.utf8)
        #expect(catalogProblems(data) == ["sourceLanguage is not en"])
        #expect(catalogProblems(Data("not json".utf8)) == ["does not parse as JSON"])
    }

    @Test("CF-218 plural forms may drop the number but not add one") func pluralForms() {
        let ok = Self.catalog(#""%lld cards" : { "localizations" : { "pt-BR" : { "variations" : { "plural" : { "one" : { "stringUnit" : { "state" : "translated", "value" : "um cartão" } }, "other" : { "stringUnit" : { "state" : "translated", "value" : "%lld cartões" } } } } } } }"#)
        #expect(catalogProblems(ok).isEmpty)
        let bad = Self.catalog(#""%lld cards" : { "localizations" : { "pt-BR" : { "variations" : { "plural" : { "one" : { "stringUnit" : { "state" : "new", "value" : "%@ cartão" } }, "other" : { "stringUnit" : { "state" : "translated", "value" : "%lld cartões" } } } } } } }"#)
        #expect(catalogProblems(bad).count == 2)
    }

    @Test("CF-218 unlocalizedLiterals flags a bare Text") func unlocalizedLiteralsRule() {
        #expect(unlocalizedLiterals(in: [#"    Text("Hello")"#]) == [#"Text("Hello")"#])
        #expect(unlocalizedLiterals(in: [#"Text("Hello", tableName: "Common", bundle: .cherry)"#]).isEmpty)
        #expect(unlocalizedLiterals(in: [#"Text(verbatim: "·")"#]).isEmpty)
        #expect(unlocalizedLiterals(in: [#"Button("Save") { save() }"#, #".help("Opens the board")"#]).count == 2)
        #expect(unlocalizedLiterals(in: [#"Text("\(count)")"#, #"// Text("Hello")"#, #"Text(name)"#]).isEmpty)
    }

    @Test("CF-218 untranslatedSentences flags English sentences nothing translates") func untranslatedSentencesRule() {
        let bare = #"problems.append("The board could not be read")"#
        #expect(untranslatedSentences(in: [bare], allow: "None") == ["The board could not be read"])
        #expect(untranslatedSentences(in: [#"problems.append(String(localized: "The board could not be read", table: "Board", bundle: .cherry))"#], allow: "None").isEmpty)
        #expect(untranslatedSentences(in: [#"problems.append(coreText("The board could not be read", table: "Board"))"#], allow: "None").isEmpty)
        #expect(untranslatedSentences(in: [#"Text("The board could not be read", tableName: "Board", bundle: .cherry)"#], allow: "None").isEmpty)
        #expect(untranslatedSentences(in: [#"let id = "CF-12", kind = "Two words", lower = "the board is empty""#], allow: "None").isEmpty)
    }

    @Test("CF-218 untranslatedSentences skips strings in the machine-read allowlist") func allowlist() {
        let line = #"problems.append("The board could not be read")"#
        #expect(machineReadStrings("LocalizationFixture").contains("The board could not be read"))
        #expect(untranslatedSentences(in: [line], allow: "LocalizationFixture").isEmpty)
    }
}
