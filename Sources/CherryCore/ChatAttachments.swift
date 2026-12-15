import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Attachments sent with a chat message: validated against per-file size and per-message count limits,
// streamed into `<support>/chat/<session>/files/attachments/` with strict copied-byte enforcement,
// atomic collision handling, unlocked regular copies, and symlink-safe destination checks.

/// Limits applied to files attached to a single chat message.
public enum ChatAttachmentLimits {
    /// Maximum size of one attached file (25 MB, counted in decimal thousands like Finder).
    public static let maxFileBytes: Int64 = 25_000_000
    /// Maximum number of files attached to a single chat message.
    public static let maxFilesPerMessage: Int = 10
}

/// One file attached to a chat message. Before send, `path` points to the original file;
/// once copied for a turn, `path` points to its copy inside `<support>/chat/<session>/files/attachments/`.
public struct ChatAttachment: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var path: String
    public var bytes: Int64

    public init(
        id: String = UUID().uuidString,
        name: String,
        path: String,
        bytes: Int64
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.bytes = bytes
    }
}

/// Reasons an attached file or batch is refused. Every message is plain, localized text suitable for the chat UI.
public enum ChatAttachmentError: Error, Equatable, Sendable, LocalizedError {
    case unreadable(name: String)
    case isDirectory(name: String)
    case tooLarge(name: String, bytes: Int64, limit: Int64)
    case tooMany(limit: Int)
    case copyFailed(name: String, detail: String)

    public var errorDescription: String? { message }

    public var message: String {
        switch self {
        case .unreadable(let name):
            return coreText("%@ could not be read.", table: "AppMessages", name)
        case .isDirectory(let name):
            return coreText("%@ is a folder. Attach the files in it instead.", table: "AppMessages", name)
        case .tooLarge(let name, let bytes, let limit):
            let formattedSize = fileSize(bytes)
            let formattedLimit = fileSize(limit)
            if formattedSize == formattedLimit {
                return coreText(
                    "%@ exceeds the %@ limit. Attach a smaller copy or the part that matters.",
                    table: "AppMessages",
                    name,
                    formattedLimit
                )
            }
            return coreText(
                "%@ (%@) exceeds the %@ limit. Attach a smaller copy or the part that matters.",
                table: "AppMessages",
                name,
                formattedSize,
                formattedLimit
            )
        case .tooMany(let limit):
            return coreText("You can attach up to %lld files per message.", table: "AppMessages", Int64(limit))
        case .copyFailed(let name, let detail):
            return coreText("%@ could not be copied: %@", table: "AppMessages", name, detail)
        }
    }
}

/// Outcome of staging one or more URLs into the composer's attachment list before sending.
public struct ChatAttachmentStageResult: Equatable, Sendable {
    public var attachments: [ChatAttachment]
    public var errors: [ChatAttachmentError]

    public init(attachments: [ChatAttachment], errors: [ChatAttachmentError] = []) {
        self.attachments = attachments
        self.errors = errors
    }

    /// Concise, height-bounded summary of distinct refusals in this batch, or nil when all files were accepted.
    /// Up to 4 distinct messages are listed verbatim; larger batches surface prioritized refusal categories plus a count.
    public var problem: String? {
        guard !errors.isEmpty else { return nil }
        // One entry per distinct message, with how many refused files share it.
        var indexByMessage: [String: Int] = [:]
        var distinct: [(error: ChatAttachmentError, message: String, count: Int)] = []
        for error in errors {
            let text = error.message
            if let index = indexByMessage[text] {
                distinct[index].count += 1
            } else {
                indexByMessage[text] = distinct.count
                distinct.append((error, text, 1))
            }
        }
        guard !distinct.isEmpty else { return nil }

        let maxDirectLines = 4
        if distinct.count <= maxDirectLines {
            return distinct.map(\.message).joined(separator: "\n")
        }

        // Prioritize size and count limits first, then one representative of each remaining refusal kind,
        // filling up to 3 concrete lines plus a localized "+N more" summary line.
        let maxFeatured = maxDirectLines - 1
        var chosenIndices: [Int] = []
        var usedIndices: Set<Int> = []

        func pickFirst(where predicate: (ChatAttachmentError) -> Bool) {
            guard chosenIndices.count < maxFeatured else { return }
            if let idx = distinct.indices.first(where: { !usedIndices.contains($0) && predicate(distinct[$0].error) }) {
                chosenIndices.append(idx)
                usedIndices.insert(idx)
            }
        }

        pickFirst { if case .tooLarge = $0 { return true }; return false }
        pickFirst { if case .tooMany = $0 { return true }; return false }
        pickFirst { if case .isDirectory = $0 { return true }; return false }
        pickFirst { if case .unreadable = $0 { return true }; return false }
        pickFirst { if case .copyFailed = $0 { return true }; return false }

        for idx in distinct.indices where chosenIndices.count < maxFeatured {
            if usedIndices.insert(idx).inserted {
                chosenIndices.append(idx)
            }
        }

        var lines = chosenIndices.map { distinct[$0].message }
        // Count every refused file left out, repeats of one message included.
        let remaining = errors.count - chosenIndices.reduce(0) { $0 + distinct[$1].count }
        if remaining == 1 {
            lines.append(coreText("And 1 more file could not be attached.", table: "AppMessages"))
        } else if remaining > 1 {
            lines.append(coreText("And %lld more files could not be attached.", table: "AppMessages", Int64(remaining)))
        }
        return lines.joined(separator: "\n")
    }
}

/// Checks one file URL against readability, regular-file type (resolving symlinks), and `maxFileBytes`.
public func validateChatAttachment(
    _ url: URL,
    displayName: String? = nil,
    maxFileBytes: Int64 = ChatAttachmentLimits.maxFileBytes
) -> Result<ChatAttachment, ChatAttachmentError> {
    let rawName = displayName ?? (url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent)
    let name = rawName.isEmpty ? "file" : rawName
    guard url.isFileURL else {
        return .failure(.unreadable(name: name))
    }

    let resolved = url.resolvingSymlinksInPath()
    let fm = FileManager.default
    guard let info = try? fm.attributesOfItem(atPath: resolved.path),
          let type = info[.type] as? FileAttributeType
    else {
        return .failure(.unreadable(name: name))
    }
    if type == .typeDirectory {
        return .failure(.isDirectory(name: name))
    }
    guard type == .typeRegular, fm.isReadableFile(atPath: resolved.path) else {
        return .failure(.unreadable(name: name))
    }
    let bytes = (info[.size] as? NSNumber)?.int64Value ?? 0
    if bytes > maxFileBytes {
        return .failure(.tooLarge(name: name, bytes: bytes, limit: maxFileBytes))
    }
    return .success(ChatAttachment(name: name, path: resolved.path, bytes: bytes))
}

/// Validates a full batch of attachments before copying or sending.
public func validateChatAttachments(
    _ attachments: [ChatAttachment],
    maxFileBytes: Int64 = ChatAttachmentLimits.maxFileBytes,
    maxFilesPerMessage: Int = ChatAttachmentLimits.maxFilesPerMessage
) -> Result<[ChatAttachment], ChatAttachmentError> {
    guard attachments.count <= maxFilesPerMessage else {
        return .failure(.tooMany(limit: maxFilesPerMessage))
    }
    var validated: [ChatAttachment] = []
    validated.reserveCapacity(attachments.count)
    for item in attachments {
        let url = URL(fileURLWithPath: item.path)
        switch validateChatAttachment(url, displayName: item.name, maxFileBytes: maxFileBytes) {
        case .success(var checked):
            checked.id = item.id
            validated.append(checked)
        case .failure(let error):
            return .failure(error)
        }
    }
    return .success(validated)
}

/// Stages dropped or picked URLs onto `existing`, accepting valid files up to `maxFilesPerMessage`
/// and collecting every refusal without discarding valid files or locking the composer.
public func stageChatAttachments(
    urls: [URL],
    existing: [ChatAttachment],
    maxFileBytes: Int64 = ChatAttachmentLimits.maxFileBytes,
    maxFilesPerMessage: Int = ChatAttachmentLimits.maxFilesPerMessage
) -> ChatAttachmentStageResult {
    var staged = existing
    var errors: [ChatAttachmentError] = []

    for url in urls {
        switch validateChatAttachment(url, maxFileBytes: maxFileBytes) {
        case .success(let attachment):
            if staged.count >= maxFilesPerMessage {
                let limitError = ChatAttachmentError.tooMany(limit: maxFilesPerMessage)
                if !errors.contains(limitError) {
                    errors.append(limitError)
                }
            } else {
                staged.append(attachment)
            }
        case .failure(let error):
            errors.append(error)
        }
    }

    return ChatAttachmentStageResult(attachments: staged, errors: errors)
}

/// Validates and copies `attachments` into `destination` (`<support>/chat/<session>/files/attachments`),
/// enforcing `maxFileBytes` on the bytes actually copied, disambiguating filesystem collisions atomically,
/// refusing symbolic-link destinations, and producing unlocked removable copies.
public func copyChatAttachments(
    _ attachments: [ChatAttachment],
    to destination: URL,
    maxFileBytes: Int64 = ChatAttachmentLimits.maxFileBytes,
    maxFilesPerMessage: Int = ChatAttachmentLimits.maxFilesPerMessage
) -> Result<[ChatAttachment], ChatAttachmentError> {
    copyChatAttachments(
        attachments,
        to: destination,
        maxFileBytes: maxFileBytes,
        maxFilesPerMessage: maxFilesPerMessage,
        chunkSize: 65_536,
        onChunkCopied: nil
    )
}

/// Internal seam allowing tests to exercise mid-copy growth deterministically.
func copyChatAttachments(
    _ attachments: [ChatAttachment],
    to destination: URL,
    maxFileBytes: Int64 = ChatAttachmentLimits.maxFileBytes,
    maxFilesPerMessage: Int = ChatAttachmentLimits.maxFilesPerMessage,
    chunkSize: Int = 65_536,
    onChunkCopied: (@Sendable () -> Void)? = nil
) -> Result<[ChatAttachment], ChatAttachmentError> {
    guard !attachments.isEmpty else { return .success([]) }

    let validated: [ChatAttachment]
    switch validateChatAttachments(
        attachments,
        maxFileBytes: maxFileBytes,
        maxFilesPerMessage: maxFilesPerMessage
    ) {
    case .success(let items):
        validated = items
    case .failure(let error):
        return .failure(error)
    }

    if let dirError = ensureSafeAttachmentDestination(destination) {
        return .failure(.copyFailed(name: validated[0].name, detail: dirError))
    }

    let fm = FileManager.default
    var taken = Set((try? fm.contentsOfDirectory(atPath: destination.path)) ?? [])
    var copied: [ChatAttachment] = []
    copied.reserveCapacity(validated.count)

    func rollbackCopied() {
        for written in copied {
            try? fm.removeItem(atPath: written.path)
        }
    }

    for item in validated {
        switch streamCopyAttachment(
            item,
            into: destination,
            taken: &taken,
            maxFileBytes: maxFileBytes,
            chunkSize: max(1, chunkSize),
            onChunkCopied: onChunkCopied
        ) {
        case .success(let written):
            copied.append(written)
        case .failure(let error):
            rollbackCopied()
            return .failure(error)
        }
    }

    return .success(copied)
}

/// Verifies `destination` (and its immediate parent if `destination` does not yet exist) is not a symbolic link,
/// creating `destination` when absent. Returns an error description on refusal, or nil when safe.
private func ensureSafeAttachmentDestination(_ destination: URL) -> String? {
    let parent = destination.deletingLastPathComponent()
    var parentStat = stat()
    if lstat(parent.path, &parentStat) == 0 {
        let mode = parentStat.st_mode & S_IFMT
        if mode == S_IFLNK || mode != S_IFDIR {
            return coreText("Destination parent is not a real directory.", table: "AppMessages")
        }
    }

    var dstStat = stat()
    if lstat(destination.path, &dstStat) == 0 {
        let mode = dstStat.st_mode & S_IFMT
        if mode == S_IFLNK || mode != S_IFDIR {
            return coreText("Destination is not a real directory.", table: "AppMessages")
        }
        return nil
    }
    if errno != ENOENT {
        return String(cString: strerror(errno))
    }

    do {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    } catch {
        return error.localizedDescription
    }

    // Re-check with lstat after creation in case of a concurrent symlink swap.
    var createdStat = stat()
    if lstat(destination.path, &createdStat) != 0 {
        return String(cString: strerror(errno))
    }
    let createdMode = createdStat.st_mode & S_IFMT
    if createdMode == S_IFLNK || createdMode != S_IFDIR {
        return coreText("Destination is not a real directory.", table: "AppMessages")
    }
    return nil
}

/// Streams a single file into a newly created unlocked regular file inside `destination`,
/// retrying with disambiguated names on `EEXIST` and aborting if copied bytes exceed `maxFileBytes`.
private func streamCopyAttachment(
    _ item: ChatAttachment,
    into destination: URL,
    taken: inout Set<String>,
    maxFileBytes: Int64,
    chunkSize: Int,
    onChunkCopied: (@Sendable () -> Void)?
) -> Result<ChatAttachment, ChatAttachmentError> {
    let resolved = URL(fileURLWithPath: item.path).resolvingSymlinksInPath()
    let srcFD = open(resolved.path, O_RDONLY)
    guard srcFD >= 0 else {
        return .failure(.unreadable(name: item.name))
    }
    defer { close(srcFD) }

    var srcStat = stat()
    guard fstat(srcFD, &srcStat) == 0 else {
        return .failure(.unreadable(name: item.name))
    }
    let srcType = srcStat.st_mode & S_IFMT
    if srcType == S_IFDIR {
        return .failure(.isDirectory(name: item.name))
    }
    guard srcType == S_IFREG else {
        return .failure(.unreadable(name: item.name))
    }
    let initialBytes = Int64(srcStat.st_size)
    if initialBytes > maxFileBytes {
        return .failure(.tooLarge(name: item.name, bytes: initialBytes, limit: maxFileBytes))
    }

    // Atomically claim a fresh destination filename, retrying on filesystem collisions (e.g. APFS ß/ss or NFD/NFC).
    let maxAttempts = 1_000
    var dstFD: Int32 = -1
    var targetURL: URL?

    for _ in 0..<maxAttempts {
        let candidateName = copyName(item.name, existing: taken)
        taken.insert(candidateName)
        let candidateURL = destination.appendingPathComponent(candidateName, isDirectory: false)
        let fd = open(candidateURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        if fd >= 0 {
            dstFD = fd
            targetURL = candidateURL
            break
        }
        let err = errno
        if err == EEXIST {
            continue
        }
        return .failure(.copyFailed(name: item.name, detail: String(cString: strerror(err))))
    }

    guard dstFD >= 0, let finalURL = targetURL else {
        return .failure(.copyFailed(name: item.name, detail: coreText("Could not find an unused file name.", table: "AppMessages")))
    }

    var succeeded = false
    defer {
        close(dstFD)
        if !succeeded {
            _ = unlink(finalURL.path)
        }
    }

    var buffer = [UInt8](repeating: 0, count: chunkSize)
    var totalCopied: Int64 = 0

    while true {
        let remaining = maxFileBytes - totalCopied
        let maxRead = Int(min(Int64(chunkSize), remaining + 1))
        let bytesRead: Int = buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            while true {
                let r = read(srcFD, base, maxRead)
                if r < 0 && errno == EINTR { continue }
                return r
            }
        }
        if bytesRead < 0 {
            let err = errno
            return .failure(.copyFailed(name: item.name, detail: String(cString: strerror(err))))
        }
        if bytesRead == 0 {
            break
        }

        let nextTotal = totalCopied + Int64(bytesRead)
        if nextTotal > maxFileBytes {
            var latestStat = stat()
            let reportedBytes: Int64
            if fstat(srcFD, &latestStat) == 0 {
                reportedBytes = max(nextTotal, Int64(latestStat.st_size))
            } else {
                reportedBytes = nextTotal
            }
            return .failure(.tooLarge(name: item.name, bytes: reportedBytes, limit: maxFileBytes))
        }

        var offset = 0
        while offset < bytesRead {
            let bytesWritten: Int = buffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return -1 }
                while true {
                    let w = write(dstFD, base.advanced(by: offset), bytesRead - offset)
                    if w < 0 && errno == EINTR { continue }
                    return w
                }
            }
            if bytesWritten < 0 {
                let err = errno
                return .failure(.copyFailed(name: item.name, detail: String(cString: strerror(err))))
            }
            offset += bytesWritten
        }

        totalCopied = nextTotal
        onChunkCopied?()
    }

    succeeded = true
    return .success(ChatAttachment(id: item.id, name: item.name, path: finalURL.path, bytes: totalCopied))
}
