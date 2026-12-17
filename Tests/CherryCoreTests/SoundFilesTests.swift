import Foundation
import Testing

/// CF-398: the four attention sounds ship as short, quiet PCM files, each unlike the others and the chat's two.
@Suite struct SoundFilesTests {
    static let attention = ["attention-decision", "attention-approval", "attention-done", "attention-error"]
    static let chat = ["chat-send", "chat-receive"]

    private var folder: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CherryFlow/Resources/Sounds", isDirectory: true)
    }

    /// Reads a canonical 16-bit PCM wav: format fields, duration in seconds and peak as a share of full scale.
    private func read(_ data: Data) -> (format: UInt16, channels: UInt16, bits: UInt16, rate: UInt32, seconds: Double, peak: Double)? {
        let bytes = [UInt8](data)
        func u16(_ at: Int) -> UInt16 { UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> UInt32 { UInt32(u16(at)) | UInt32(u16(at + 2)) << 16 }
        guard bytes.count >= 12, String(decoding: bytes[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: bytes[8..<12], as: UTF8.self) == "WAVE" else { return nil }
        // The RIFF size must cover exactly the rest of the file, so every chunk read below lies inside it.
        let end = 8 + Int(u32(4))
        guard end == bytes.count else { return nil }
        var at = 12
        var fmt: (UInt16, UInt16, UInt32, UInt16)?
        while at + 8 <= end {
            let id = String(decoding: bytes[at..<at + 4], as: UTF8.self)
            let size = Int(u32(at + 4))
            let body = at + 8
            guard body + size <= end else { return nil }
            if id == "fmt " {
                // A PCM format block holds at least 16 bytes; a shorter one is not a valid wav.
                guard size >= 16 else { return nil }
                fmt = (u16(body), u16(body + 2), u32(body + 4), u16(body + 14))
            }
            if id == "data", let (format, channels, rate, bits) = fmt, channels > 0, bits > 0, rate > 0 {
                var peak = 0
                var i = body
                while i + 1 < body + size {
                    peak = max(peak, abs(Int(Int16(bitPattern: u16(i)))))
                    i += 2
                }
                let frames = Double(size) / Double(Int(channels) * Int(bits) / 8)
                return (format, channels, bits, rate, frames / Double(rate), Double(peak) / 32767)
            }
            at = body + size + (size % 2)
        }
        return nil
    }

    @Test("S1 os quatro sons novos existem, curtos e diferentes") func attentionSounds() throws {
        var seen: [Data] = []
        for name in Self.attention + Self.chat {
            let data = try Data(contentsOf: folder.appendingPathComponent("\(name).wav"))
            #expect(!seen.contains(data), "\(name).wav repeats another sound")
            seen.append(data)
            guard Self.attention.contains(name) else { continue }
            let wav = try #require(read(data), "\(name).wav is not a readable wav")
            #expect(wav.format == 1 && wav.bits == 16 && wav.channels == 1, "\(name).wav is not 16-bit mono PCM")
            #expect(wav.rate == 44_100, "\(name).wav is not 44.1 kHz")
            #expect(wav.seconds > 0 && wav.seconds < 0.6, "\(name).wav lasts \(wav.seconds) s")
            #expect(wav.peak > 0 && wav.peak <= 0.3, "\(name).wav peaks at \(wav.peak)")
        }
    }
}
