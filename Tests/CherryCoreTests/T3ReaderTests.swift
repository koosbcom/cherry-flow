import Foundation
import Testing
@testable import CherryCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Suite struct T3ReaderTests {
    @Test("T29 builds the local address") func address() throws {
        #expect(try t3BaseURL(runtimeJSON: json(#"{"host":"0.0.0.0","port":4100}"#)).absoluteString == "http://127.0.0.1:4100")
        #expect(try t3BaseURL(runtimeJSON: json(#"{"host":"::","port":4100}"#)).absoluteString == "http://127.0.0.1:4100")
        #expect(try t3BaseURL(runtimeJSON: json(#"{"port":4100}"#)).absoluteString == "http://127.0.0.1:4100")
        #expect(try t3BaseURL(runtimeJSON: json(#"{"host":"::1","port":4100}"#)).absoluteString == "http://[::1]:4100")
    }

    @Test("T30 decodes threads and self-tests") func decodes() throws {
        let a = try decodeShell(json(#"{"projects":[],"threads":[{"id":"t1","updatedAt":"2026-12-08T11:30:00.000Z","activeRunId":"r","x":1},{"id":"t2","updatedAt":"2026-12-08T11:00:00Z","activeRunId":null}]}"#))
        #expect(a.threads["t1"] == T3Thread(id: "t1", updatedAt: ago(30), active: true))
        #expect(a.threads["t2"] == T3Thread(id: "t2", updatedAt: ago(60), active: false))
        #expect(throws: T3SelfTest.missing("threads")) { try decodeShell(json(#"{"projects":[]}"#)) }
        #expect(throws: T3SelfTest.missing("id")) { try decodeShell(json(#"{"threads":[{"updatedAt":"2026-12-08T11:00:00Z"}]}"#)) }
        #expect(throws: T3SelfTest.missing("updatedAt")) { try decodeShell(json(#"{"threads":[{"id":"t1"}]}"#)) }
    }

    @Test("T31 only builds the shell request") func request() {
        let r = t3ShellRequest(base: URL(string: "http://127.0.0.1:4100")!, token: "TOK")
        #expect(r.httpMethod == "GET" && r.url?.absoluteString == "http://127.0.0.1:4100/api/orchestration/shell")
        #expect(r.value(forHTTPHeaderField: "Authorization") == "Bearer TOK")
        #expect(r.value(forHTTPHeaderField: "x-t3-orchestration-protocol") == "2")
    }

    @Test("T32 names connection problems") func problems() {
        #expect(t3Problem(status: 401) == "Reconnect T3" && t3Problem(status: 403) == "Reconnect T3")
        #expect(t3Problem(status: nil) == "T3 is not running")
        #expect(t3Problem(status: 200) == nil)
    }
}
