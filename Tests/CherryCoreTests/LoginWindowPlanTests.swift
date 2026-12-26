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

    @Test("o web view só carrega hosts permitidos") func webViewHosts() throws {
        func url(_ text: String) throws -> URL { try #require(URL(string: text)) }
        #expect(loginWindowAllows(try url("https://claude.ai/login"), for: .agent(.claudeAgent)))
        #expect(loginWindowAllows(try url("https://www.claude.com/x"), for: .agent(.claudeAgent)))
        #expect(loginWindowAllows(try url("http://localhost:54321/callback?code=x"), for: .agent(.claudeAgent)))
        #expect(!loginWindowAllows(try url("http://claude.ai/login"), for: .agent(.claudeAgent)))
        #expect(!loginWindowAllows(try url("https://evil.example/claude.ai"), for: .agent(.claudeAgent)))
        #expect(!loginWindowAllows(try url("https://notclaude.ai/"), for: .agent(.claudeAgent)))
        #expect(!loginWindowAllows(try url("https://claude.ai/"), for: .github))
        #expect(loginWindowAllows(try url("https://github.com/login/device"), for: .github))
    }
}
