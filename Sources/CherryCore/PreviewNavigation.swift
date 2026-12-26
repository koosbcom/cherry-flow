import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// CF-602: the rules behind the clickable preview screen. What the preview may open (only its own version folder, never the
// web), where the preview step picks up when the app opens again (S2, S3), and the words the AI gets for the answers.

// MARK: Navigation

/// True when the preview may open `url`: `about:blank`, or a `file` URL whose real path, with `..` and symbolic links
/// resolved, is an existing item inside `versionFolder`. Every other scheme (`http`, `https`, `data`, `javascript`…) is refused.
public func previewNavigationAllowed(_ url: URL, versionFolder: URL) -> Bool {
    if url.absoluteString == "about:blank" { return true }
    guard url.scheme?.lowercased() == "file", url.host.map({ $0.isEmpty || $0 == "localhost" }) ?? true,
          let folder = realPath(versionFolder.path), let target = realPath(url.path) else { return false }
    return target.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
}

/// The canonical path of an existing item, or nil when it does not exist.
private func realPath(_ path: String) -> String? {
    guard !path.isEmpty, let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}

// MARK: Resume

/// What the preview step does when it opens.
public enum PreviewResume: Equatable, Sendable {
    /// Nothing generated yet: make the first version.
    case startGeneration
    /// A generation was left half done in `version`: retry it there, keeping `readyScreens`.
    case retryGeneration(version: String, readyScreens: [PreviewScreen])
    /// Show `version`, the current one, as it was.
    case showPreview(version: String)
}

/// Where the preview step picks up (S2, S3). With no current version it starts; in `.generating` it retries the current
/// version with the screens already valid there; in `.preview` it shows the current version.
public func previewResume(state: FirstRunState?, history: PreviewHistory?) -> PreviewResume {
    guard let state, let history, let current = history.current else { return .startGeneration }
    switch state.step {
    case .preview: return .showPreview(version: current)
    case .generating: return .retryGeneration(version: current, readyScreens: previewScreens(in: history.folder(of: current)))
    case .idea, .kind, .look, .ai: return .startGeneration
    }
}

// MARK: Prompt words

/// The kind of product, as the AI reads it.
public func previewKindText(_ kind: FirstRunKind?) -> String {
    switch kind {
    case .phone: "phone app"
    case .web: "website"
    case nil: "phone app or website"
    }
}

/// One of the four looks (`light`, `dark`, `colorful`, `nature`), as the AI reads it.
public func previewLookText(_ look: String?) -> String {
    switch look {
    case "light": "light and clean: white backgrounds, soft grays, one blue accent"
    case "dark": "dark and elegant: near-black backgrounds, deep grays, gold accents"
    case "colorful": "colorful and fun: pink, yellow and turquoise, rounded shapes"
    case "nature": "nature: warm off-white, leaf and forest greens"
    default: "simple and friendly"
    }
}

/// The model passed to the chosen AI: each provider's own default.
public func previewModel(for provider: AgentProvider) -> String {
    switch provider {
    case .codex: "default" // Codex sends no model for "default"; an empty name would be sent as is
    case .claudeAgent, .antigravity: "" // no --model, and no model option set
    }
}
