import Foundation
import Testing
@testable import CherryCore

// CF-577: the in-app sign-in window, decided in CherryCore so it is tested on Linux.
@Suite struct LoginWindowPlanTests {
    @Test("janela por provedor") func windowPerProvider() {
        #expect(loginWindowKind(for: .agent(.antigravity)) == .authSession)
        #expect(loginWindowKind(for: .agent(.claudeAgent)) == .authSession)
        for target: LoginTarget in [.agent(.antigravity), .agent(.claudeAgent), .agent(.codex), .github] {
            #expect(loginWindowKind(for: target) == toolSource(target.tool).login?.window)
        }
    }

    @Test("fecha ao conectar") func closesOnConnected() {
        #expect(loginWindowStep(for: .connected) == .close(.connected))
    }

    @Test("fecha ao cancelar") func closesOnCancel() {
        #expect(loginWindowStep(for: .problem(.loginCancelled)) == .close(.problem(.loginCancelled)))
        #expect(loginWindowStep(for: .problem(.loginTimedOut)) == .close(.problem(.loginTimedOut)))
        #expect(loginStreamEndedOutcome == .problem(.loginFailed))
    }

    @Test("a página abre na janela e o código do GitHub vem com a instrução") func showsPageAndCode() throws {
        let page = try #require(URL(string: "https://claude.ai/oauth/authorize?x=1"))
        #expect(loginWindowStep(for: .open(page)) == .show(page))
        let device = try #require(URL(string: "https://github.com/login/device"))
        let lines = deviceCodeLines(code: " ABCD-1234\n")
        #expect(lines.code == "ABCD-1234")
        #expect(lines.instruction == "Type this code on the GitHub page")
        #expect(loginWindowStep(for: .deviceCode("ABCD-1234", device)) == .showCode(deviceCodeLines(code: "ABCD-1234"), device))
    }

    @Test("uma página num host que a tentativa não registrou é recusada") func rejectsUnregisteredHost() throws {
        let page = try #require(URL(string: "https://auth.openai.com/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback"))
        let elsewhere = try #require(URL(string: "https://accounts.google.com/signin"))
        #expect(!loginWindowAllows(elsewhere, for: .agent(.codex), page: page))
    }

    @Test("o web view só carrega as origens registradas e o callback da tentativa") func webViewHosts() throws {
        func url(_ text: String) throws -> URL { try #require(URL(string: text)) }
        let claudePage = try url("https://claude.ai/oauth/authorize?client_id=x&redirect_uri=http%3A%2F%2Flocalhost%3A54321%2Fcallback")
        func claude(_ text: String) throws -> Bool { loginWindowAllows(try url(text), for: .agent(.claudeAgent), page: claudePage) }
        #expect(try claude("https://claude.ai/login"))
        #expect(try claude("https://claude.com/x"))
        #expect(try claude("https://claude.ai:443/login"))
        #expect(try claude("http://localhost:54321/callback?code=x"))
        // Subdomains and ports D2 did not register stay out.
        #expect(!(try claude("https://www.claude.com/x")))
        #expect(!(try claude("https://claude.ai:8443/login")))
        #expect(!(try claude("http://claude.ai/login")))
        #expect(!(try claude("https://evil.example/claude.ai")))
        #expect(!(try claude("https://notclaude.ai/")))
        // Only this attempt's callback: same port and path.
        #expect(!(try claude("http://localhost:54322/callback")))
        #expect(!(try claude("http://localhost:54321/other")))
        #expect(!(try claude("http://localhost:54321/callback/")))
        #expect(!(try claude("http://localhost:54321/callback%2F")))
        #expect(!(try claude("http://localhost:54321/%63allback")))
        #expect(!(try claude("http://127.0.0.1:54321/callback")))
        #expect(!loginWindowAllows(try url("http://localhost:54321/callback"), for: .agent(.claudeAgent), page: try url("https://claude.ai/login")))

        // GitHub's device flow has no callback, so no loopback at all.
        let githubPage = try url("https://github.com/login/device?redirect_uri=http%3A%2F%2Flocalhost%3A1455%2F")
        #expect(loginWindowAllows(try url("https://github.com/login/device"), for: .github, page: githubPage))
        #expect(!loginWindowAllows(try url("http://localhost:1455/"), for: .github, page: githubPage))
        #expect(!loginWindowAllows(try url("https://claude.ai/"), for: .github, page: githubPage))

        // Codex takes only its fixed ports.
        let codexPage = try url("https://auth.openai.com/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A1457%2Fauth%2Fcallback")
        #expect(loginWindowAllows(try url("http://localhost:1457/auth/callback?code=x"), for: .agent(.codex), page: codexPage))
        let oddPort = try url("https://auth.openai.com/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A9999%2Fauth%2Fcallback")
        #expect(!loginWindowAllows(try url("http://localhost:9999/auth/callback"), for: .agent(.codex), page: oddPort))
    }

    // CF-580: what the onboarding shows once a step that ran a sign-in ends.
    @Test("o problema visto pela janela de login volta para a sessão") func windowProblemReachesSession() {
        #expect(onboardingState(after: .problem(.loginCancelled), windowProblem: .loginFailed) == .problem(.loginFailed))
        #expect(onboardingState(after: .problem(.offline), windowProblem: nil) == .problem(.offline))
        // Connected comes only from the provider's own check: a problem from the window never overrides it.
        #expect(onboardingState(after: .connected, windowProblem: .loginFailed) == .connected)
        #expect(onboardingState(after: .needsLogin, windowProblem: .loginCancelled) == .needsLogin)
    }
}
