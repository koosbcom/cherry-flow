import Foundation

// Attachments sent with a chat message: validated against per-file size and per-message count limits,
// copied into `<support>/chat/<session>/files/attachments/` without overwriting existing names,
// and listed by path in the prompt so the read-only agent opens them with Read.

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
            return coreText(
                "%@ is %@. Files can be up to %@; attach a smaller copy or the part that matters.",
                table: "AppMessages",
                name,
                fileSize(bytes),
                fileSize(limit)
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

    /// The first error message to show the user, or nil when all files were accepted.
    public var problem: String? {
        errors.first?.message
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
/// and collecting any refusals without discarding valid files or locking the composer.
public func stageChatAttachments(
    urls: [URL],
    existing: [ChatAttachment],
    maxFileBytes: Int64 = ChatAttachmentLimits.maxFileBytes,
    maxFilesPerMessage: Int = ChatAttachmentLimits.maxFilesPerMessage
) -> ChatAttachmentStageResult {
    var staged = existing
    var errors: [ChatAttachmentError] = []

    for url in urls {
        if staged.count >= maxFilesPerMessage {
            let limitError = ChatAttachmentError.tooMany(limit: maxFilesPerMessage)
            if !errors.contains(limitError) {
                errors.append(limitError)
            }
            continue
        }
        switch validateChatAttachment(url, maxFileBytes: maxFileBytes) {
        case .success(let attachment):
            staged.append(attachment)
        case .failure(let error):
            errors.append(error)
        }
    }

    return ChatAttachmentStageResult(attachments: staged, errors: errors)
}

/// Validates and copies `attachments` into `destination` (`<support>/chat/<session>/files/attachments`),
/// disambiguating duplicate names with `copyName(_:existing:)` so existing files are never overwritten.
public func copyChatAttachments(
    _ attachments: [ChatAttachment],
    to destination: URL,
    maxFileBytes: Int64 = ChatAttachmentLimits.maxFileBytes,
    maxFilesPerMessage: Int = ChatAttachmentLimits.maxFilesPerMessage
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

    let fm = FileManager.default
    do {
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
    } catch {
        return .failure(.copyFailed(name: validated[0].name, detail: error.localizedDescription))
    }

    var taken = Set((try? fm.contentsOfDirectory(atPath: destination.path)) ?? [])
    var copied: [ChatAttachment] = []
    copied.reserveCapacity(validated.count)

    for item in validated {
        let targetName = copyName(item.name, existing: taken)
        taken.insert(targetName)
        let targetURL = destination.appendingPathComponent(targetName, isDirectory: false)
        do {
            try fm.copyItem(at: URL(fileURLWithPath: item.path), to: targetURL)
            copied.append(ChatAttachment(id: item.id, name: item.name, path: targetURL.path, bytes: item.bytes))
        } catch {
            // Roll back partial copies from this batch so failed sends leave no orphan files.
            for written in copied {
                try? fm.removeItem(atPath: written.path)
            }
            return .failure(.copyFailed(name: item.name, detail: error.localizedDescription))
        }
    }

    return .success(copied)
}
