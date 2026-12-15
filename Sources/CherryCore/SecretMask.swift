import Foundation

/// What replaces a credential value in command output, threads and logs.
public let secretMarker = "••••"

/// Output filter for a command that was given credentials: every occurrence of a
/// credential value in stdout or stderr comes out as `••••`.
///
/// Guaranteed: direct, ordinary printing of the value, on its own, inside JSON
/// (including its JSON-escaped form) or inside a log line, even when the value is
/// split across two reads. Each line (4 bytes or more) of a multi-line value is
/// masked on its own too.
///
/// Not guaranteed: a value the command or agent encodes or transforms before
/// printing it, such as base64, URL encoding (percent-encoding), hex, the value
/// reversed, or split letter by letter. Matching is exact, byte for byte.
///
/// Use one masker per stream (one for stdout, one for stderr): call `feed` for
/// each chunk read and `finish` once the stream ends.
public struct SecretMasker {
    /// Byte patterns to hide, longest first.
    let patterns: [[UInt8]]
    /// Length of the longest pattern; at most `maxLength - 1` bytes are held back.
    let maxLength: Int
    /// Bytes not yet released, because a pattern may still complete in them.
    private var tail: [UInt8] = []
    /// How many leading bytes of `tail` an earlier match already covers.
    private var coveredInTail = 0
    /// The last byte released was masked, so a run that goes on adds no second marker.
    private var inMaskedRun = false

    private static let marker = Array(secretMarker.utf8)

    public init(secrets: [String]) {
        var found = Set<[UInt8]>()
        for secret in secrets {
            found.insert(Array(secret.utf8))
            let lines = secret.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" })
            if lines.count > 1 {
                for line in lines where line.utf8.count >= 4 { found.insert(Array(line.utf8)) }
            }
            for escaped in Self.jsonEscaped(secret) where escaped != secret {
                found.insert(Array(escaped.utf8))
            }
        }
        found.remove([])
        patterns = found.sorted { $0.count != $1.count ? $0.count > $1.count : $0.lexicographicallyPrecedes($1) }
        maxLength = patterns.first?.count ?? 0
    }

    /// The value as it sits between the quotes of a JSON string, with and without `\/`.
    static func jsonEscaped(_ secret: String) -> [String] {
        var forms: [String] = []
        for options in [JSONEncoder.OutputFormatting(), .withoutEscapingSlashes] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = options
            guard let data = try? encoder.encode(secret),
                  let quoted = String(data: data, encoding: .utf8),
                  quoted.count >= 2 else { continue }
            forms.append(String(quoted.dropFirst().dropLast()))
        }
        return forms
    }

    /// Masks `chunk` and returns what is already safe to show; keeps a short tail
    /// in case a value continues in the next chunk.
    public mutating func feed(_ chunk: Data) -> Data {
        tail.append(contentsOf: chunk)
        let ready = maxLength > 0 ? max(0, tail.count - maxLength + 1) : tail.count
        return release(ready)
    }

    /// Releases the held-back tail, masked. The masker is empty afterwards.
    public mutating func finish() -> Data {
        let out = release(tail.count)
        inMaskedRun = false
        return out
    }

    /// Masks a whole text at once, such as an error message.
    public static func mask(_ text: String, secrets: [String]) -> String {
        var masker = SecretMasker(secrets: secrets)
        var out = masker.feed(Data(text.utf8))
        out.append(masker.finish())
        return String(decoding: out, as: UTF8.self)
    }

    /// Emits the first `count` bytes of `tail`, each covered run as one marker.
    /// A byte is final once every pattern that could start at or before it fits in `tail`.
    private mutating func release(_ count: Int) -> Data {
        var out = Data()
        out.reserveCapacity(count)
        var coveredUntil = coveredInTail
        for position in 0..<count {
            for pattern in patterns where position + pattern.count <= tail.count && position + pattern.count > coveredUntil {
                if matches(pattern, at: position) {
                    coveredUntil = position + pattern.count
                    break
                }
            }
            if position < coveredUntil {
                if !inMaskedRun { out.append(contentsOf: Self.marker) }
                inMaskedRun = true
            } else {
                out.append(tail[position])
                inMaskedRun = false
            }
        }
        tail.removeFirst(count)
        coveredInTail = max(0, coveredUntil - count)
        return out
    }

    private func matches(_ pattern: [UInt8], at position: Int) -> Bool {
        var index = 0
        while index < pattern.count {
            if tail[position + index] != pattern[index] { return false }
            index += 1
        }
        return true
    }
}
