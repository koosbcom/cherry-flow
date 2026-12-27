import CherryCore
import Foundation
import Testing

// CF-580: the onboarding screen reads every text from the Onboarding table, and no text in that table uses a word a person
// without technical background would not know. The Antigravity terms notice stays as it was and is left out of the check.
@Suite struct OnboardingViewLocalizationTests {
    static let file = "Sources/CherryFlow/OnboardingView.swift"
    static let catalog = "Sources/CherryFlow/Resources/Onboarding.xcstrings"
    /// The Antigravity terms notice, out of the feature's scope.
    static let termsKeys: Set<String> = [
        "Antigravity terms",
        "Antigravity is optional. Third-party use may be restricted by its terms. Cherry Flow uses the official CLI through ACP.",
        "Connect anyway",
        "Optional · Review terms",
    ]

    static func strings() throws -> [String: Any] {
        let url = packageRoot.appendingPathComponent(catalog)
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return root?["strings"] as? [String: Any] ?? [:]
    }

    @Test("tela sem literais") func noBareText() throws {
        let lines = try sourceLines(Self.file)
        let bare = unlocalizedLiterals(in: lines)
        #expect(bare == [], "\(bare.joined(separator: "\n"))")
        let english = untranslatedSentences(in: lines, allow: "Onboarding")
        #expect(english == [], "\(english.joined(separator: "\n"))")
    }

    @Test("catálogo sem palavras técnicas") func noTechnicalWords() throws {
        var found: [String] = []
        for (key, entry) in try Self.strings() where !Self.termsKeys.contains(key) {
            for language in ["en", "pt-BR"] {
                for value in allValues(entry, language) where !technicalWords(in: value).isEmpty {
                    found.append("\(language) \(key): \(technicalWords(in: value))")
                }
            }
        }
        #expect(found.sorted() == [])
    }

    @Test("os termos do Antigravity continuam no catálogo") func termsKept() throws {
        let keys = Set(try Self.strings().keys)
        #expect(Self.termsKeys.isSubset(of: keys))
    }

    @Test("cada texto da tela está no catálogo") func keysInCatalog() throws {
        let keys = Set(try Self.strings().keys)
        let text = try sourceLines(Self.file).joined(separator: "\n")
        var missing: [String] = []
        for m in text.matches(of: /Text\("((?:[^"\\]|\\.)*)",\s*tableName: "Onboarding"/) {
            // An interpolated key is looked up with `%@` in place of each `\(…)`.
            let key = String(m.1).replacing(/\\\([^)]*\)/, with: "%@")
            if !keys.contains(key) { missing.append(key) }
        }
        #expect(missing == [])
    }

    @Test("os passos aparecem em palavras simples em pt-BR") func statusInPortuguese() throws {
        let strings = try Self.strings()
        let expected = [
            "Installing…": "Instalando…",
            "Updating…": "Atualizando…",
            "Waiting for the Apple tools…": "Esperando as ferramentas da Apple…",
            "Waiting for you to sign in…": "Esperando você entrar…",
            "Connected": "Conectado",
            "Try again": "Tentar de novo",
            "Fix": "Corrigir",
            "Not now": "Agora não",
        ]
        for (key, pt) in expected { #expect(plainValue(strings[key], "pt-BR") == pt, "\(key)") }
    }

    @Test("a tela mostra GitHub e não fala de Terminal") func fourButtonsNoTerminal() throws {
        let lines = try sourceLines(Self.file)
        let text = lines.joined(separator: "\n")
        #expect(text.contains("ForEach(OnboardingTarget.all"))
        #expect(!text.contains("AgentProvider.allCases"))
        // The 1000-point window holds four buttons at the three-button size (236) and gap (16) in one row: 992 points.
        #expect(text.contains(".frame(width: 1000)"))
        #expect(text.contains("buttonWidth: CGFloat = 236") && text.contains("buttonSpacing: CGFloat = 16"))
        #expect(text.contains("HStack(alignment: .top, spacing: Self.buttonSpacing)"))
        #expect(text.contains(".padding(.horizontal, -Self.rowInset)"))
        #expect(!text.contains(".lineLimit(1)"))
        let terminal = lines.filter { $0.contains("Terminal") }
        #expect(terminal.allSatisfy { line in Self.termsKeys.contains { line.contains($0) } }, "\(terminal)")
        #expect(OnboardingTarget.all.count == 4 && OnboardingTarget.all.last == .github)
    }

    @Test("os textos sem uso saíram do catálogo") func noUnusedKeys() throws {
        let keys = Set(try Self.strings().keys)
        for gone in [
            "Sign out of Codex in Terminal, sign back in with ChatGPT, then retry.",
            "Remove the Gemini model provider from your Antigravity settings to use your subscription.",
            "Remove any API key or apiKeyHelper from your Claude Code configuration, sign in with your subscription, then retry.",
            "API key detected",
            "Waiting for browser sign-in…",
        ] { #expect(!keys.contains(gone), "\(gone)") }
    }
}
