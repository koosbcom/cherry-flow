import CherryCore
import Foundation
import Testing

// CF-571: every onboarding failure outside the app's control has a plain sentence with Try again, in English and pt-BR.

private struct FakeProbe: ConnectivityProbe {
    let online: Bool
    func isOnline() async -> Bool { online }
}

@Suite struct OnboardingProblemTests {
    /// The Onboarding catalog's value for `key` in `language`, as the app's hook would return it.
    static func catalogHook(_ language: String) throws -> CoreTextHook {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Onboarding.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let strings = root?["strings"] as? [String: Any] ?? [:]
        var table: [String: String] = [:]
        for (key, value) in strings {
            let unit = (((value as? [String: Any])?["localizations"] as? [String: Any])?[language] as? [String: Any])?["stringUnit"] as? [String: Any]
            if let text = unit?["value"] as? String { table[key] = text }
        }
        let values = table
        return { key, name in name == "Onboarding" ? values[key] ?? "<missing \(language)> \(key)" : key }
    }

    @Test("CF-571 toda falha tem frase leiga", arguments: OnboardingProblem.allCases) func plainMessage(_ problem: OnboardingProblem) throws {
        for language in ["en", "pt-BR"] {
            let message = withCoreText(try Self.catalogHook(language)) { problem.message }
            #expect(!message.hasPrefix("<missing"), "\(problem) has no \(language) text")
            #expect(technicalWords(in: message) == [], "\(problem) \(language): \(message)")
            #expect(message.contains(language == "en" ? "Try again" : "Tentar de novo"), "\(problem) \(language): \(message)")
        }
        #expect(problem.logLine == "onboarding problem: \(problem.rawValue)")
        #expect(machineReadStrings("Onboarding").contains(problem.logLine))
    }

    @Test("CF-571 the pt-BR texts are the ones the card fixed") func cardTexts() throws {
        let expected: [OnboardingProblem: String] = [
            .offline: "Sem conexão com a internet. Confira o Wi‑Fi e clique em Tentar de novo.",
            .loginCancelled: "O login foi cancelado. Clique em Tentar de novo quando quiser entrar.",
            .loginTimedOut: "O login demorou demais. Clique em Tentar de novo e termine de entrar na janela.",
            .serviceBusy: "O serviço não respondeu agora. Espere um minuto e clique em Tentar de novo.",
            .noSpace: "Falta espaço no Mac. Libere espaço e clique em Tentar de novo.",
            .appleToolsNotInstalled: "A instalação das ferramentas da Apple não terminou. Clique em Tentar de novo e depois em Instalar na janela da Apple.",
        ]
        let hook = try Self.catalogHook("pt-BR")
        for (problem, text) in expected {
            #expect(withCoreText(hook) { problem.message } == text)
        }
    }

    @Test("CF-571 classifica curl") func curl() {
        #expect(OnboardingProblem.problem(curlExit: 6) == .offline)
        #expect(OnboardingProblem.problem(curlExit: 7) == .offline)
        #expect(OnboardingProblem.problem(curlExit: 28) == .offline)
        #expect(OnboardingProblem.problem(curlExit: 22) == .serviceBusy)
        #expect(OnboardingProblem.problem(curlExit: 23) == .noSpace)
        #expect(OnboardingProblem.problem(curlExit: 0) == nil)
        #expect(OnboardingProblem.problem(curlExit: 56) == nil) // the server can cut a transfer while the Mac is online
        #expect(OnboardingProblem.problem(posixErrno: ENOSPC) == .noSpace)
        #expect(OnboardingProblem.problem(posixErrno: EACCES) == nil)
    }

    @Test("CF-571 classifica URLError") func urlError() {
        #expect(OnboardingProblem.problem(urlErrorCode: NSURLErrorNotConnectedToInternet) == .offline)
        #expect(OnboardingProblem.problem(urlErrorCode: NSURLErrorNetworkConnectionLost) == .offline)
        #expect(OnboardingProblem.problem(urlErrorCode: NSURLErrorUserCancelledAuthentication) == .loginCancelled)
        #expect(OnboardingProblem.problem(urlErrorCode: NSURLErrorTimedOut) == .serviceBusy)
        #expect(OnboardingProblem.problem(urlErrorCode: NSURLErrorCancelled) == nil)
    }

    @Test("CF-571 classifica HTTP") func http() {
        #expect(OnboardingProblem.problem(httpStatus: 429) == .serviceBusy)
        #expect(OnboardingProblem.problem(httpStatus: 403) == .serviceBusy)
        #expect(OnboardingProblem.problem(httpStatus: 500) == .serviceBusy)
        #expect(OnboardingProblem.problem(httpStatus: 503) == .serviceBusy)
        #expect(OnboardingProblem.problem(httpStatus: 200) == nil)
        #expect(OnboardingProblem.problem(httpStatus: 404) == nil)
    }

    @Test("CF-571 a probe with no connection gives offline") func connectivity() async {
        #expect(await OnboardingProblem.problem(connectivity: FakeProbe(online: false)) == .offline)
        #expect(await OnboardingProblem.problem(connectivity: FakeProbe(online: true)) == nil)
    }

    @Test("CF-571 acha palavra técnica") func findsTechnicalWords() {
        #expect(technicalWords(in: "Abra o Terminal") == ["Terminal"])
        #expect(technicalWords(in: "Install npm or Homebrew in Terminal, then retry.") == ["Terminal", "npm", "Homebrew"])
        #expect(technicalWords(in: "Rode gh auth login e confira o código de saída") == ["gh", "código de saída"])
        #expect(technicalWords(in: "O login digital terminou; exits e paths não contam") == [])
        #expect(technicalWords(in: "Conecte o GitHub") == [])
        // The same phrase with its accents decomposed (a letter followed by a combining acute accent, as macOS file names give it).
        let decomposed = "Confira o co\u{301}digo de sai\u{301}da"
        #expect(decomposed == "Confira o código de saída")
        #expect(technicalWords(in: decomposed) == ["código de saída"])
    }

    @Test("CF-571 F1 a decomposed código de saída is a technical word, in any case and mixed with precomposed accents")
    func decomposedAccents() {
        let decomposed = "co\u{301}digo de sai\u{301}da"
        #expect(Array(decomposed.unicodeScalars).count == Array("código de saída".unicodeScalars).count + 2)
        #expect(technicalWords(in: "Veja o \(decomposed) no log") == ["código de saída"])
        #expect(technicalWords(in: "CO\u{301}DIGO DE SAI\u{301}DA") == ["código de saída"])
        #expect(technicalWords(in: "código de sai\u{301}da") == ["código de saída"])
        #expect(technicalWords(in: "Abra o Terminal e veja o \(decomposed)") == ["Terminal", "código de saída"])
    }

    @Test("CF-571 every English sentence in OnboardingProblem.swift is translated or machine-read") func machineRead() throws {
        let found = untranslatedSentences(in: try sourceLines("Sources/CherryCore/OnboardingProblem.swift"), allow: "Onboarding")
        #expect(found == [], "\(found.joined(separator: "\n"))")
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/Onboarding.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }
}
