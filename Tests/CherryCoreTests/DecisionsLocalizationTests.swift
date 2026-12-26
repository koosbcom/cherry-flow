import Foundation
import Testing

// CF-221: the Decisions screen reads its text from Decisions.xcstrings, in English and pt-BR.
// The helpers come from LocalizationCatalogTests.swift; they read the sources as text, so this runs on Linux too.

@Suite struct DecisionsLocalizationTests {
    static let view = "Sources/CherryFlow/DecisionsView.swift"
    /// The CherryCore files that build text this screen shows. Their shown text goes through coreText, table Decisions.
    static let core = ["Decisions", "Answering", "AnswerSender", "DecisionBrief", "FailedReview", "ReviewLoop", "DecisionTalk", "CredentialWaits", "SinglePRDecision"]
        .map { "Sources/CherryCore/\($0).swift" }
    /// Also builds text the screen shows (`talk.problem`), but is mostly prompts, so only its keys are checked here.
    static let helper = "Sources/CherryCore/Helper.swift"

    /// Counts CherryCore shows through `countText`: one key, English and pt-BR `one`/`other` forms.
    static let corePluralKeys = ["%lld reviews", "%lld asks to you", "%@ also came up in %lld earlier reviews"]

    /// Keys whose English was built by hand per count (`n == 1 ? "1 task" : …`) or whose Portuguese needs one/other forms.
    static let pluralKeys = [
        "%@: %lld tasks",
        "%lld tasks wait for checks that do not exist",
        "%@ on %lld tasks",
        "It failed %lld reviews so far. What you untick is dropped: it becomes a follow-up task and no review may fail because of it. Untick all to accept the commit that was reviewed.",
        "It failed %lld reviews so far. The builder gets one round. If that fails too, it comes straight back to you.",
        "Fix the %lld ticked ones",
        "Sending, %lld left",
        "Answer to %lld tasks: %@",
        "Undo all %lld answers",
    ] + corePluralKeys

    static func strings() throws -> [String: Any] {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Decisions.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return root?["strings"] as? [String: Any] ?? [:]
    }

    static func ptForms(_ key: String) throws -> [String: Any]? {
        let entry = try strings()[key] as? [String: Any]
        let pt = (entry?["localizations"] as? [String: Any])?["pt-BR"] as? [String: Any]
        return (pt?["variations"] as? [String: Any])?["plural"] as? [String: Any]
    }

    @Test("CF-221 every SwiftUI literal on the Decisions screen names the Decisions bundle") func noBareLiterals() throws {
        #expect(unlocalizedLiterals(in: try sourceLines(Self.view)) == [])
    }

    @Test("CF-221 every English sentence on the Decisions screen is translated or machine-read") func noBareSentences() throws {
        #expect(untranslatedSentences(in: try sourceLines(Self.view), allow: "Decisions") == [])
    }

    @Test("CF-221 every English sentence in the core files the screen reads is translated or machine-read", arguments: core)
    func noBareCoreSentences(_ file: String) throws {
        let found = untranslatedSentences(in: try sourceLines(file), allow: "Decisions")
        #expect(found == [], "\(file): \(found.joined(separator: "\n"))")
    }

    @Test("CF-221 Decisions.xcstrings is complete in pt-BR and has the probe") func catalogComplete() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Decisions.xcstrings")
        #expect(catalogProblems(try Data(contentsOf: url)) == [])
        let probe = try Self.strings()["probe"] as? [String: Any]
        let pt = ((probe?["localizations"] as? [String: Any])?["pt-BR"] as? [String: Any])?["stringUnit"] as? [String: Any]
        #expect(pt?["value"] as? String == "Português (Brasil)")
    }

    @Test("CF-221 each plural key has one and other in pt-BR", arguments: pluralKeys) func plural(_ key: String) throws {
        let forms = try Self.ptForms(key)
        #expect(forms?["one"] != nil, "\(key) has no pt-BR one form")
        #expect(forms?["other"] != nil, "\(key) has no pt-BR other form")
    }

    static func enForms(_ key: String) throws -> [String: Any]? {
        let entry = try strings()[key] as? [String: Any]
        let en = (entry?["localizations"] as? [String: Any])?["en"] as? [String: Any]
        return (en?["variations"] as? [String: Any])?["plural"] as? [String: Any]
    }

    @Test("CF-221 each core count key has English one/other, and its English one is the fallback the source gives", arguments: corePluralKeys)
    func corePlural(_ key: String) throws {
        let forms = try Self.enForms(key)
        let other = (forms?["other"] as? [String: Any])?["stringUnit"] as? [String: Any]
        #expect(other?["value"] as? String == key)
        let one = ((forms?["one"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
        var fallbacks: [String] = []
        for file in Self.core {
            let literals = sourceLiterals(try sourceLines(file)).filter { $0.call == "countText" }
            for (i, l) in literals.enumerated() where l.argument == 0 && l.text == key {
                if let f = literals[(i + 1)...].first(where: { $0.label == "one" }) { fallbacks.append(f.text) }
            }
        }
        #expect(fallbacks.count == 1, "\(key)")
        #expect(one != nil && fallbacks.first == one, "\(key): catalog one \(one ?? "nil"), source \(fallbacks)")
    }

    @Test("CF-221 a count of 0 that the screen can show does not read as singular in pt-BR") func zero() throws {
        // pt-BR puts 0 in the one category; "Aprovar em 0 tarefa" would be wrong, so this key carries a zero form.
        let zero = (try Self.ptForms("%@ on %lld tasks")?["zero"] as? [String: Any])?["stringUnit"] as? [String: Any]
        #expect(zero?["value"] as? String == "%@ em %lld tarefas")
    }

    /// `\(…)` in a source key, as the catalog has it: `%@` or `%lld`; `\u{…}`, `\n` and `\"` as the characters they stand for.
    static func blank(_ s: String) -> String {
        var t = s
        for m in t.matches(of: /\\u\{([0-9A-Fa-f]+)\}/).reversed() {
            if let v = UInt32(m.1, radix: 16), let u = Unicode.Scalar(v) { t.replaceSubrange(m.range, with: String(Character(u))) }
        }
        return t.replacingOccurrences(of: #"%(?:\d+\$)?(?:lld|@)"#, with: "•", options: .regularExpression)
            .replacingOccurrences(of: #"\\\(\)"#, with: "•", options: .regularExpression)
            .replacingOccurrences(of: #"\n"#, with: "\n").replacingOccurrences(of: #"\""#, with: "\"")
    }

    @Test("CF-221 every key the screen and the core files use is in the catalog") func keysExist() throws {
        let keys = Set(try Self.strings().keys.map(Self.blank))
        var used: [String] = []
        for literal in sourceLiterals(try sourceLines(Self.view)) where literal.argument == 0 && literal.label == nil || literal.label == "localized" {
            guard literal.whole, literal.callHasBundle, let call = literal.call, call == "String" || swiftUIKeyCalls.contains(call) else { continue }
            used.append(literal.text)
        }
        for file in Self.core + [Self.helper] {
            for literal in sourceLiterals(try sourceLines(file)) where ["coreText", "countText"].contains(literal.call) && literal.argument == 0 { used.append(literal.text) }
        }
        #expect(used.count > 150)
        #expect(used.filter { !keys.contains(Self.blank($0)) } == [], "keys used but not in Decisions.xcstrings")
    }

    @Test("CF-221 every catalog key is used somewhere") func noStaleKeys() throws {
        var used: Set<String> = ["probe"]
        for file in [Self.view, Self.helper] + Self.core {
            for literal in sourceLiterals(try sourceLines(file)) { used.insert(Self.blank(literal.text)) }
        }
        #expect(try Self.strings().keys.filter { !used.contains(Self.blank($0)) } == [])
    }
}
