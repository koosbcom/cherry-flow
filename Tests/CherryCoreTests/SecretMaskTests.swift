import Foundation
import Testing
@testable import CherryCore

// CF-300: the output filter hides each credential value as •••• in stdout and stderr.
@Suite struct SecretMaskTests {
    static func run(_ chunks: [Data], secrets: [String]) -> String {
        var masker = SecretMasker(secrets: secrets)
        var out = Data()
        for chunk in chunks { out.append(masker.feed(chunk)) }
        out.append(masker.finish())
        return String(decoding: out, as: UTF8.self)
    }

    static func run(_ text: String, secrets: [String]) -> String {
        run([Data(text.utf8)], secrets: secrets)
    }

    @Test("T1 valor puro") func plainValue() {
        #expect(Self.run("abc VALOR def", secrets: ["VALOR"]) == "abc •••• def")
        #expect(SecretMasker.mask("abc VALOR def", secrets: ["VALOR"]) == "abc •••• def")
    }

    @Test("T2 dentro de JSON e de linha de log") func jsonAndLogLine() {
        let json = Self.run(#"{"k":"VALOR"}"#, secrets: ["VALOR"])
        #expect(json == #"{"k":"••••"}"#)
        let log = Self.run("2026-12-15 INFO token=VALOR\n", secrets: ["VALOR"])
        #expect(log == "2026-12-15 INFO token=••••\n")
    }

    @Test("T3 valor com aspas e barra em JSON") func jsonEscapedValue() throws {
        let secret = #"a"b\c"#
        for options in [JSONEncoder.OutputFormatting(), .withoutEscapingSlashes, .prettyPrinted] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = options
            let printed = String(decoding: try encoder.encode(["k": secret]), as: UTF8.self)
            #expect(printed.contains(#"a\"b\\c"#))
            let masked = Self.run(printed, secrets: [secret])
            #expect(!masked.contains(#"a\"b\\c"#))
            #expect(!masked.contains(secret))
            #expect(masked.contains(secretMarker))
        }
        let slash = "x/y-token"
        let printed = String(decoding: try JSONEncoder().encode([slash]), as: UTF8.self)
        #expect(!Self.run(printed, secrets: [slash]).contains("token"))
    }

    @Test("T4 partido em duas escritas") func splitInTwoWrites() {
        let secret = "VALOR-secreto-123"
        let text = Array("antes \(secret) depois".utf8)
        let start = 6
        for cut in 0...secret.utf8.count {
            let first = Data(text[0..<(start + cut)])
            let second = Data(text[(start + cut)...])
            let out = Self.run([first, second], secrets: [secret])
            #expect(out == "antes •••• depois", "cut \(cut)")
        }
    }

    @Test("T5 uma escrita por byte") func oneWritePerByte() {
        let secret = "VALOR-secreto-123"
        let chunks = Array("a \(secret) b \(secret)".utf8).map { Data([$0]) }
        #expect(Self.run(chunks, secrets: [secret]) == "a •••• b ••••")
    }

    @Test("T6 várias linhas") func multiLine() {
        let secret = "l1-xxxx\nl2-yyyy"
        let whole = Self.run("x \(secret) y", secrets: [secret])
        #expect(whole == "x •••• y")
        #expect(Self.run("só l1-xxxx aqui", secrets: [secret]) == "só •••• aqui")
        #expect(Self.run("só l2-yyyy aqui", secrets: [secret]) == "só •••• aqui")
        #expect(Self.run(#"{"k":"l1-xxxx\nl2-yyyy"}"#, secrets: [secret]) == #"{"k":"••••"}"#)
        // Lines under 4 bytes are not masked on their own.
        #expect(Self.run("ab cd", secrets: ["ab\ncdefg"]) == "ab cd")
    }

    @Test("T7 duas credenciais sobrepostas") func overlapping() {
        let secrets = ["ABCD", "ABCDEF"]
        #expect(Self.run("x ABCDEF y ABCD z", secrets: secrets) == "x •••• y •••• z")
        #expect(Self.run("x ABCDEF y", secrets: secrets.reversed()) == "x •••• y")
        let out = Self.run("XYABCDEFG", secrets: ["XYABC", "ABCDEF"])
        #expect(out == "••••G")
        let bytes = Array("q ABCDEF w".utf8).map { Data([$0]) }
        #expect(Self.run(bytes, secrets: secrets) == "q •••• w")
    }

    @Test("T8 acento, espaço, emoji") func unicodeValue() {
        let secret = "senha ção 🍒"
        let text = "valor: \(secret)!"
        #expect(Self.run(text, secrets: [secret]) == "valor: ••••!")
        let bytes = Array(text.utf8)
        for cut in 0...bytes.count {
            let out = Self.run([Data(bytes[0..<cut]), Data(bytes[cut...])], secrets: [secret])
            #expect(out == "valor: ••••!", "cut \(cut)")
        }
    }

    @Test("T9 nada preso") func nothingHeldBack() {
        let text = "linha sem segredo ção 🍒\noutra linha\n"
        #expect(Self.run(text, secrets: ["VALOR-secreto"]) == text)
        #expect(Self.run(text, secrets: []) == text)
        #expect(Self.run(text, secrets: [""]) == text)
        #expect(Self.run("", secrets: ["VALOR"]) == "")
        #expect(Self.run([Data](), secrets: ["VALOR"]) == "")
        // A multibyte character cut across writes comes out whole.
        let bytes = Array(text.utf8).map { Data([$0]) }
        #expect(Self.run(bytes, secrets: ["VALOR-secreto"]) == text)
        // The tail holds at most the longest pattern minus one byte.
        var masker = SecretMasker(secrets: ["VALOR"])
        let released = masker.feed(Data("0123456789".utf8))
        #expect(released.count == 10 - 4)
        #expect(String(decoding: masker.finish(), as: UTF8.self) == "6789")
    }

    @Test("T10 stderr igual a stdout") func stderrLikeStdout() {
        let secrets = ["VALOR", "outro-segredo"]
        var stdout = SecretMasker(secrets: secrets)
        var stderr = SecretMasker(secrets: secrets)
        let text = Array("erro: VALOR e outro-segredo\n".utf8)
        var out = Data(), err = Data()
        for (index, byte) in text.enumerated() {
            out.append(stdout.feed(Data([byte])))
            if index % 3 == 0 { err.append(stderr.feed(Data(text[index..<min(index + 3, text.count)]))) }
        }
        out.append(stdout.finish())
        err.append(stderr.finish())
        #expect(out == err)
        #expect(String(decoding: err, as: UTF8.self) == "erro: •••• e ••••\n")
    }

    @Test("CF-300 F1 trailing line break and U+2028 still mask each line") func lineBreakEdges() {
        #expect(Self.run("x ABCD y", secrets: ["ABCD\n"]) == "x •••• y")
        #expect(Self.run("x ABCD y", secrets: ["\nABCD"]) == "x •••• y")
        #expect(Self.run("a line-one b line-two c", secrets: ["line-one\u{2028}line-two"]) == "a •••• b •••• c")
    }

    @Test("CF-300 F2 JSON form keeps every byte next to the quotes") func jsonCombiningMark() throws {
        let secret = "\u{0301}AB\"CD"
        let printed = String(decoding: try JSONEncoder().encode([secret]), as: UTF8.self)
        let masked = Self.run(printed, secrets: [secret])
        #expect(masked == "[\"••••\"]")
        #expect(!masked.utf8.contains(0xCC))
        #expect(Self.run("x ABCD y", secrets: ["\u{0301}ABCD"]) == "x ABCD y")
    }

    @Test("CF-300 F3 one marker per adjacent occurrence") func adjacentOccurrences() {
        #expect(Self.run("ABCDABCD", secrets: ["ABCD"]) == "••••••••")
        #expect(Self.run([Data("ABCD".utf8), Data("ABCD".utf8)], secrets: ["ABCD"]) == "••••••••")
        #expect(Self.run(Array("ABCDABCD".utf8).map { Data([$0]) }, secrets: ["ABCD"]) == "••••••••")
        // Overlapping occurrences still hide every byte they cover.
        #expect(Self.run("ABABAB!", secrets: ["ABAB"]) == "••••!")
    }

    @Test("CF-300 machine-read lines carry a reason") func allowlistHasReasons() throws {
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/SecretMask.txt")
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(parseMachineRead(text).missingReason == [])
        #expect(text.contains("•••• # "))
    }
}
