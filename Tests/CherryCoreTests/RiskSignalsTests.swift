import Foundation
import Testing
@testable import CherryCore

/// One file's section of a unified diff, with the given added and removed lines.
private func section(_ path: String, added: [String] = [], removed: [String] = [], deleted: Bool = false) -> String {
    var out = ["diff --git a/\(path) b/\(path)"]
    if deleted { out.append("deleted file mode 100644") }
    out.append("index 1111111..2222222 100644")
    out.append("--- a/\(path)")
    out.append(deleted ? "+++ /dev/null" : "+++ b/\(path)")
    out.append("@@ -1,\(removed.count) +1,\(added.count) @@")
    out += removed.map { "-" + $0 }
    out += added.map { "+" + $0 }
    return out.joined(separator: "\n")
}

private let tests = [#"(^|/)Tests/"#, #"\.test\.[jt]sx?$"#]

@Suite struct RiskSignalsTests {
    @Test("workflow file is ci and a hard block") func workflowIsCI() {
        let path = ".github/workflows/ci.yml"
        #expect(fileKind(path: path, testPaths: tests) == .ci)
        let s = riskSignals(files: [path], diff: section(path, added: ["  runs-on: macos-15"], removed: ["  runs-on: macos-14"]), testPaths: tests)
        #expect(s.kinds[path] == .ci)
        #expect(s.hardBlocks.contains("ci: .github/workflows/ci.yml"))
    }

    @Test("lockfile is deps") func lockfileIsDeps() {
        let path = "web/pnpm-lock.yaml"
        #expect(fileKind(path: path, testPaths: tests) == .deps)
        let s = riskSignals(files: [path], diff: section(path, added: ["  lodash: 4.17.21"]), testPaths: tests)
        #expect(s.kinds[path] == .deps)
        #expect(s.hardBlocks.contains("deps: web/pnpm-lock.yaml"))
    }

    @Test("DROP TABLE is destructive") func dropTable() {
        let path = "src/db/cleanup.ts"
        let s = riskSignals(files: [path], diff: section(path, added: ["await db.raw('DROP TABLE users;')"]), testPaths: tests)
        #expect(s.destructiveSql == ["src/db/cleanup.ts"])
        #expect(s.hardBlocks.contains("destructiveSql: src/db/cleanup.ts"))
        #expect(s.kinds[path] == .runtime)
    }

    @Test("it.skip weakens tests") func itSkip() {
        let path = "src/cart.test.ts"
        let s = riskSignals(files: [path], diff: section(path, added: ["it.skip('adds an item', () => {"], removed: ["it('adds an item', () => {"]), testPaths: tests)
        #expect(s.testWeakened == [path])
        #expect(s.hardBlocks.contains("testWeakened: src/cart.test.ts"))
    }

    @Test("eslint-disable is listed only") func eslintDisable() {
        let path = "src/app.ts"
        let s = riskSignals(files: [path], diff: section(path, added: ["// eslint-disable-next-line no-console", "console.log(x)"]), testPaths: tests)
        #expect(s.suppressionListed.count == 1)
        #expect(s.suppressionBlock.isEmpty)
        #expect(s.hardBlocks.isEmpty)
    }

    @Test("package.json script change is runtime") func packageScript() {
        let path = "package.json"
        let lines = [#"    "test": "vitest run --coverage","#]
        #expect(fileKind(path: path, testPaths: tests, addedRemoved: lines + [#"    "test": "vitest run","#]) == .runtime)
        let s = riskSignals(files: [path], diff: section(path, added: [#"    "test": "vitest run --coverage","#], removed: [#"    "test": "vitest run","#]), testPaths: tests)
        #expect(s.kinds[path] == .runtime)
        #expect(s.hardBlocks.isEmpty)
    }

    @Test("review effort counts non-test lines") func effort() {
        let code = section("src/a.ts", added: Array(repeating: "x()", count: 300), removed: Array(repeating: "y()", count: 120))
        let test = section("Tests/ATests.swift", added: Array(repeating: "#expect(true)", count: 80))
        let s = riskSignals(files: ["src/a.ts", "Tests/ATests.swift"], diff: code + "\n" + test, testPaths: tests)
        #expect(s.effort.nonTestLines == 420)
        #expect(s.effort.files == 2)
    }

    // Beyond the card's named tests: the other kinds and signals.

    @Test("kinds follow the first match") func kinds() {
        #expect(fileKind(path: ".github/CODEOWNERS", testPaths: tests) == .governance)
        #expect(fileKind(path: "AGENTS.md", testPaths: tests) == .governance)
        #expect(fileKind(path: ".env.example", testPaths: tests) == .secrets)
        #expect(fileKind(path: "src/auth/login.ts", testPaths: tests) == .secrets)
        #expect(fileKind(path: "Package.resolved", testPaths: tests) == .deps)
        #expect(fileKind(path: "requirements-dev.txt", testPaths: tests) == .deps)
        #expect(fileKind(path: "infra/main.tf", testPaths: tests) == .infra)
        #expect(fileKind(path: "Dockerfile", testPaths: tests) == .infra)
        #expect(fileKind(path: "db/migrate/001_init.rb", testPaths: tests) == .migration)
        #expect(fileKind(path: "scripts/release.sh", testPaths: tests) == .build)
        #expect(fileKind(path: "api/openapi.yaml", testPaths: tests) == .schema)
        #expect(fileKind(path: "Tests/CartTests.swift", testPaths: tests) == .test)
        #expect(fileKind(path: "docs/guide.txt", testPaths: tests) == .docs)
        #expect(fileKind(path: "README.MD", testPaths: tests) == .docs)
        #expect(fileKind(path: "Sources/App/Cart.swift", testPaths: tests) == .runtime)
    }

    @Test("a dependency line in package.json is deps") func packageDependency() {
        #expect(fileKind(path: "package.json", testPaths: tests, addedRemoved: [#"    "lodash": "^4.17.21","#]) == .deps)
        #expect(fileKind(path: "package.json", testPaths: tests, addedRemoved: [#"    "postinstall": "node setup.js","#]) == .deps)
        #expect(fileKind(path: "Package.swift", testPaths: tests, addedRemoved: [#"    .package(url: "https://example.com/x.git", from: "1.0.0"),"#]) == .deps)
        #expect(fileKind(path: "Package.swift", testPaths: tests, addedRemoved: [#"    .target(name: "App"),"#]) == .runtime)
    }

    @Test("sql signals") func sql() {
        let d = section("src/a.ts", added: ["DELETE FROM carts;", "DELETE FROM carts WHERE id = 1;"]) + "\n"
            + section("src/b.ts", added: ["ALTER TABLE carts RENAME TO baskets;"]) + "\n"
            + section("src/c.ts", added: ["DELETE FROM carts WHERE id = 1;"])
        let s = riskSignals(files: ["src/a.ts", "src/b.ts", "src/c.ts"], diff: d, testPaths: tests)
        #expect(s.destructiveSql == ["src/a.ts"])
        #expect(s.renameSql == ["src/b.ts"])
        #expect(s.hardBlocks.contains("renameSql: src/b.ts"))
    }

    @Test("deleted test and fewer assertions weaken tests") func weakened() {
        let d = section("Tests/OldTests.swift", removed: ["#expect(a == b)"], deleted: true) + "\n"
            + section("Tests/CartTests.swift", added: ["#expect(total > 0)"], removed: ["#expect(total == 3)", "#expect(items == 2)"])
        let s = riskSignals(files: ["Tests/OldTests.swift", "Tests/CartTests.swift"], diff: d, testPaths: tests)
        #expect(s.testWeakened == ["Tests/OldTests.swift", "Tests/CartTests.swift"])
    }

    @Test("blocking suppression and other findings") func others() {
        let d = section("src/a.py", added: ["x = eval(y)  # nosec"]) + "\n"
            + section("infra/main.tf", removed: [#"resource "aws_s3_bucket" "logs" {"#, "    prevent_destroy = true"]) + "\n"
            + section("package.json", added: [#"  "version": "1.3.0","#], removed: [#"  "version": "1.2.0","#]) + "\n"
            + section(".env.example", removed: ["STRIPE_KEY="]) + "\n"
            + section("api/schema.graphql", removed: ["  email: String"])
        let s = riskSignals(files: ["src/a.py", "infra/main.tf", "package.json", ".env.example", "api/schema.graphql"], diff: d, testPaths: tests)
        #expect(s.suppressionBlock.count == 1)
        #expect(s.hardBlocks.contains { $0.hasPrefix("suppression: ") })
        #expect(s.removedResource == ["infra/main.tf"])
        #expect(s.releaseVersion == ["package.json"])
        #expect(s.removedKey == [".env.example", "api/schema.graphql"])
        #expect(s.schemaRemovals == ["api/schema.graphql"])
    }
}
