import Foundation
import Testing

// CF-224: New feature and the plan review read their text from Feature.xcstrings, in English and pt-BR.
// The helpers come from LocalizationCatalogTests.swift; they read the sources as text, so this runs on Linux too.

@Suite struct FeatureLocalizationTests {
    static let files = ["Sources/CherryFlow/FeatureFlowView.swift", "Sources/CherryFlow/PlanReviewView.swift"]

    /// Keys whose English was built by hand per count (`n == 1 ? "1 draft" : …`) or whose Portuguese needs one/other forms.
    static let pluralKeys = [
        "%lld drafts",
        "Plan a new feature (⌘N). Its menu has the %lld drafts in progress.",
        "%lld files for the helpers",
        "%lld files",
        "Take the %lld chosen",
        "from %lld past cards",
        "Research, %lld notes",
        "%lld cards in To Do",
        "%lld cards drafted",
        "%lld problems",
    ]

    static func feature() throws -> [String: Any] {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Feature.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return root?["strings"] as? [String: Any] ?? [:]
    }

    @Test("CF-224 every SwiftUI literal in the flow and the review names the Feature bundle") func noBareLiterals() throws {
        for file in Self.files {
            #expect(unlocalizedLiterals(in: try sourceLines(file)) == [], "\(file)")
        }
    }

    @Test("CF-224 every English sentence in the flow and the review is translated or machine-read") func noBareSentences() throws {
        for file in Self.files {
            #expect(untranslatedSentences(in: try sourceLines(file), allow: "Feature") == [], "\(file)")
        }
    }

    @Test("CF-224 Feature.xcstrings is complete in pt-BR and has the probe") func catalogComplete() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Feature.xcstrings")
        #expect(catalogProblems(try Data(contentsOf: url)) == [])
        let probe = try Self.feature()["probe"] as? [String: Any]
        let pt = ((probe?["localizations"] as? [String: Any])?["pt-BR"] as? [String: Any])?["stringUnit"] as? [String: Any]
        #expect(pt?["value"] as? String == "Português (Brasil)")
    }

    @Test("CF-224 each plural key has one and other in en and pt-BR", arguments: pluralKeys) func plural(_ key: String) throws {
        let entry = try Self.feature()[key] as? [String: Any]
        for language in ["en", "pt-BR"] {
            let loc = (entry?["localizations"] as? [String: Any])?[language] as? [String: Any]
            let forms = (loc?["variations"] as? [String: Any])?["plural"] as? [String: Any]
            #expect(forms?["one"] != nil, "\(key) has no \(language) one form")
            #expect(forms?["other"] != nil, "\(key) has no \(language) other form")
        }
    }

    @Test("CF-224 the files help keeps its old English at 0 as a zero form") func filesZero() throws {
        let entry = try Self.feature()["%lld files for the helpers"] as? [String: Any]
        func zero(_ language: String) -> String? {
            let loc = (entry?["localizations"] as? [String: Any])?[language] as? [String: Any]
            let forms = (loc?["variations"] as? [String: Any])?["plural"] as? [String: Any]
            return ((forms?["zero"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        #expect(zero("en") == "Files for the helpers")
        #expect(zero("pt-BR") == "Arquivos para os ajudantes")
    }

    @Test("CF-224 every key the sources use is in the catalog") func keysExist() throws {
        let keys = Set(try Self.feature().keys)
        var used: [String] = []
        for file in Self.files {
            for literal in sourceLiterals(try sourceLines(file)) where literal.argument == 0 && literal.label == nil || literal.label == "localized" {
                guard literal.whole, literal.callHasBundle, let call = literal.call,
                      call == "String" || swiftUIKeyCalls.contains(call) else { continue }
                used.append(literal.text)
            }
        }
        // Interpolations are `\(…)` in the source; the catalog holds them as %@ or %lld, so compare with both blanked.
        func blank(_ s: String) -> String {
            s.replacingOccurrences(of: #"%(?:\d+\$)?(?:lld|@)"#, with: "•", options: .regularExpression)
                .replacingOccurrences(of: #"\\\(\)"#, with: "•", options: .regularExpression)
                .replacingOccurrences(of: "%%", with: "%").replacingOccurrences(of: #"\""#, with: "\"")
        }
        let blanked = Set(keys.map(blank))
        let missing = used.filter { !blanked.contains(blank($0)) && !Self.commonKeys.contains($0) && !Self.singlePRKeys.contains($0) }
        #expect(missing == [], "keys used but not in Feature.xcstrings")
        // CF-276: the exempted keys are looked up in SinglePR, and that catalog has them.
        let flow = try sourceLines("Sources/CherryFlow/FeatureFlowView.swift").joined(separator: "\n")
        let singlePR = try catalogStrings()["SinglePR"] ?? [:]
        for key in Self.singlePRKeys {
            #expect(flow.contains("Text(\"\(key)\", tableName: \"SinglePR\", bundle: .cherry)"), "\(key) is not read from SinglePR")
            #expect(singlePR[key] != nil, "\(key) is not in SinglePR.xcstrings")
        }
    }

    /// Tokenizes Swift source (skipping comments and string literals) and reports any `creatingCards`, `sample`, or `groupBusy`
    /// appearing in a condition, including conditions split across multiple lines.
    static func forbiddenConditions(in lines: [String]) -> [String] {
        enum Token: Equatable { case ident(String), op(String) }
        let chars = Array(lines.joined(separator: "\n"))
        var tokens: [(token: Token, line: Int)] = []
        var i = 0, line = 1
        func at(_ k: Int) -> Character? { k < chars.count ? chars[k] : nil }
        func starts(_ s: String, _ k: Int) -> Bool {
            let s = Array(s)
            return k + s.count <= chars.count && Array(chars[k..<(k + s.count)]) == s
        }
        func isIdentStart(_ c: Character) -> Bool { c.isLetter || c == "_" }
        func isIdent(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }
        while i < chars.count {
            let c = chars[i]
            if c == "\n" { line += 1; i += 1; continue }
            if c.isWhitespace { i += 1; continue }
            if starts("//", i) { while i < chars.count, chars[i] != "\n" { i += 1 }; continue }
            if starts("/*", i) {
                var depth = 0
                while i < chars.count {
                    if chars[i] == "\n" { line += 1; i += 1 }
                    else if starts("/*", i) { depth += 1; i += 2 }
                    else if starts("*/", i) { depth -= 1; i += 2; if depth == 0 { break } }
                    else { i += 1 }
                }
                continue
            }
            var hashes = 0
            while at(i + hashes) == "#" { hashes += 1 }
            if at(i + hashes) == "\"" {
                i += hashes
                let multiline = starts("\"\"\"", i)
                i += multiline ? 3 : 1
                let closing = (multiline ? "\"\"\"" : "\"") + String(repeating: "#", count: hashes)
                let escape = "\\" + String(repeating: "#", count: hashes)
                while i < chars.count {
                    if starts(closing, i) { i += closing.count; break }
                    if starts(escape, i) {
                        i += escape.count
                        if i < chars.count { if chars[i] == "\n" { line += 1 }; i += 1 }
                        continue
                    }
                    if chars[i] == "\n" { line += 1 }
                    i += 1
                }
                continue
            }
            if isIdentStart(c) {
                var j = i
                while j < chars.count, isIdent(chars[j]) { j += 1 }
                tokens.append((.ident(String(chars[i..<j])), line))
                i = j
                continue
            }
            if let op = ["==", "!=", "&&", "||", "??", "?.", "->"].first(where: { starts($0, i) }) {
                tokens.append((.op(op), line))
                i += op.count
                continue
            }
            tokens.append((.op(String(c)), line))
            i += 1
        }

        let forbidden: Set<String> = ["creatingCards", "sample", "groupBusy"]
        let condKeywords: Set<String> = ["if", "guard", "while", "switch", "where", "case"]
        let boolOps: Set<String> = ["==", "!=", "&&", "||"]
        var findings: [String] = []

        for idx in tokens.indices {
            guard case .ident(let kw) = tokens[idx].token, condKeywords.contains(kw) else { continue }
            if kw == "where", idx + 1 < tokens.count, tokens[idx + 1].token == .op(":") { continue }
            var paren = 0, bracket = 0
            var j = idx + 1
            while j < tokens.count {
                let tok = tokens[j].token
                if tok == .op("(") { paren += 1 }
                else if tok == .op(")") { if paren == 0 && kw == "where" { break }; paren = max(0, paren - 1) }
                else if tok == .op("[") { bracket += 1 }
                else if tok == .op("]") { bracket = max(0, bracket - 1) }
                else if paren == 0 && bracket == 0 {
                    if kw == "guard" || kw == "case", tok == .ident("else") { break }
                    if kw == "case", tok == .op(":") || tok == .op("}") || tok == .op(";") { break }
                    if tok == .op("{") { break }
                    if kw == "where", tok == .op(",") { break }
                }
                if case .ident(let name) = tok, forbidden.contains(name) {
                    findings.append("line \(tokens[j].line): \(name) in \(kw) condition")
                }
                j += 1
            }
        }

        for idx in tokens.indices {
            guard case .ident(let name) = tokens[idx].token, forbidden.contains(name) else { continue }
            var left = idx
            while left >= 2, tokens[left - 1].token == .op("."), case .ident = tokens[left - 2].token { left -= 2 }
            var before = left - 1
            while before >= 0, tokens[before].token == .op("(") { before -= 1 }
            if before >= 0, case .op(let op) = tokens[before].token, op == "!" || boolOps.contains(op) {
                findings.append("line \(tokens[idx].line): \(name) in boolean/comparison expression")
                continue
            }
            var after = idx + 1
            while after < tokens.count, tokens[after].token == .op(")") { after += 1 }
            if after < tokens.count, case .op(let op) = tokens[after].token, op == "?" || boolOps.contains(op) {
                findings.append("line \(tokens[idx].line): \(name) in ternary/comparison expression")
            }
        }
        return findings
    }

    @Test("S3 delete draft glue is localized and holds no own decisions") func deleteDraftGlue() throws {
        let lines = try sourceLines("Sources/CherryFlow/AppModel.swift")
        let from = try #require(lines.firstIndex { $0.contains("func deleteFeatureDraft") }, "AppModel.swift should define func deleteFeatureDraft")
        let structLine = try #require(lines[from...].firstIndex { $0.contains(": DraftDeletionEffects") }, "Expected a DraftDeletionEffects struct after deleteFeatureDraft")
        var depth = 0, opened = false, end = structLine
        for i in structLine..<lines.count {
            for c in lines[i] {
                if c == "{" { depth += 1; opened = true }
                else if c == "}" { depth -= 1 }
            }
            end = i
            if opened && depth == 0 { break }
        }
        #expect(opened && depth == 0, "Expected matching closing brace for DraftDeletionEffects struct")
        let glue = Array(lines[from...end])
        #expect(unlocalizedLiterals(in: glue) == [])
        #expect(untranslatedSentences(in: glue, allow: "Feature") == [])
        #expect(!Self.forbiddenConditions(in: ["if ready,", "    ctx.sample {"]).isEmpty)
        #expect(!Self.forbiddenConditions(in: ["guard", "    !groupBusy", "else { return nil }"]).isEmpty)
        #expect(!Self.forbiddenConditions(in: ["let creating = work", "    == Self.creatingCards"]).isEmpty)
        #expect(!Self.forbiddenConditions(in: ["switch work {", "case Self.creatingCards:", "    return nil", "}"]).isEmpty)
        #expect(Self.forbiddenConditions(in: glue) == [], "AppModel delete-draft glue must leave creatingCards/sample/groupBusy decisions to CherryCore")
    }

    @Test("S1 S2 delete buttons are localized") func deleteButtonsLocalized() throws {
        let strings = try Self.feature()
        let required: [String: String?] = [
            "Delete": "Apagar",
            "Delete draft": "Apagar rascunho",
            "Delete this draft?": "Apagar este rascunho?",
            "Wait until the cards are created": nil,
        ]
        for (key, expected) in required {
            let entry = try #require(strings[key] as? [String: Any], "Missing key in Feature.xcstrings: \(key)")
            let pt = ((entry["localizations"] as? [String: Any])?["pt-BR"] as? [String: Any])?["stringUnit"] as? [String: Any]
            #expect(pt?["state"] as? String == "translated", "\(key) pt-BR should be translated")
            let en = ((entry["localizations"] as? [String: Any])?["en"] as? [String: Any])?["stringUnit"] as? [String: Any]
            #expect(en?["state"] as? String == "translated", "\(key) en should be translated")
            #expect(en?["value"] as? String == key, "\(key) en value should be the English text")
            let value = try #require(pt?["value"] as? String, "\(key) pt-BR value missing")
            #expect(!value.isEmpty, "\(key) pt-BR value should be non-empty")
            if let expected { #expect(value == expected) }
        }

        let lines = try sourceLines("Sources/CherryFlow/FeatureFlowView.swift")
        let tokens = ["draftToDelete", "askToDeleteDraft", "trash"]
        for token in tokens {
            #expect(lines.contains { $0.contains(token) }, "FeatureFlowView.swift should reference \(token)")
        }
        let matching = lines.filter { line in tokens.contains { line.contains($0) } }
        #expect(unlocalizedLiterals(in: matching) == [])
        #expect(untranslatedSentences(in: matching, allow: "Feature") == [])
    }

    @Test("S4 one shared delete dialog") func oneSharedDeleteDialog() throws {
        let lines = try sourceLines("Sources/CherryFlow/FeatureFlowView.swift")
        let dialogStarts = lines.indices.filter { lines[$0].contains("confirmationDialog(") }
        let draftDialogs = dialogStarts.filter { start in
            let end = min(start + 3, lines.count - 1)
            return lines[start...end].contains { $0.contains("draftToDelete") }
        }
        #expect(draftDialogs.count == 1, "Expected exactly 1 confirmationDialog bound to draftToDelete, found \(draftDialogs.count)")
        #expect(!lines.contains { $0.contains("@State private var removing") }, "@State private var removing should be removed")
    }

    @Test("S3 old no-cards text is gone") func oldNoCardsTextGone() throws {
        let lines = try sourceLines("Sources/CherryFlow/FeatureFlowView.swift")
        #expect(!lines.contains { $0.contains("Nothing was created yet") })
    }
    /// CF-276: the single PR toggle's label, looked up in SinglePR.xcstrings, not Feature.
    static let singlePRKeys: Set<String> = ["Single PR"]

    /// Shared words looked up in Common.xcstrings, not Feature.
    static let commonKeys: Set<String> = ["Close"]
}
