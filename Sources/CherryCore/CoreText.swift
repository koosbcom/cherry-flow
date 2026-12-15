import Foundation
import Synchronization

/// The language agents answer in. Prompts name it with a fixed English name rather than "the user's language".
public enum OutputLanguage: String, Codable, Sendable, CaseIterable {
    case en = "en"
    case ptBR = "pt-BR"

    /// The name written into prompts.
    public var promptName: String {
        switch self {
        case .en: "English"
        case .ptBR: "Brazilian Portuguese"
        }
    }

    /// `pt-BR`, `pt_BR` and `pt` give `.ptBR`; anything else gives `.en`.
    public init(localeIdentifier: String) {
        switch localeIdentifier {
        case "pt-BR", "pt_BR", "pt": self = .ptBR
        default: self = .en
        }
    }
}

/// Turns an English format key and its table name into the format string to use.
/// Return the key unchanged when there is no translation. Keys use `%@` and `%lld`.
public typealias CoreTextHook = @Sendable (_ key: String, _ table: String) -> String

/// Where CherryCore gets translations. CherryCore holds no bundles, so it builds and tests the same on Linux;
/// the app translates by installing a hook at launch.
///
/// Tests must not call `install`: Swift Testing runs suites in parallel and the installed hook is app-wide.
/// Tests use `withCoreText(_:_:)`, whose hook lives only in the calling task and ends with the scope.
public enum CoreText {
    /// Boxes `CoreTextHook` in a nominal type so generic containers (`Mutex`, `TaskLocal`) store the
    /// concrete closure value instead of wrapping it in reabstraction thunks on every read/writeback.
    struct Hook: Sendable {
        let call: CoreTextHook
    }

    /// Install-once hook storage behind a `Mutex`. Factored out so tests can exercise the same `Mutex`
    /// read path as `installed` without mutating the process-wide hook.
    struct Slot: ~Copyable, Sendable {
        private let stored = Mutex<Hook?>(nil)

        init() {}

        func install(_ hook: @escaping CoreTextHook) {
            stored.withLock { if $0 == nil { $0 = Hook(call: hook) } }
        }

        var current: CoreTextHook? {
            stored.withLock { $0 }?.call
        }
    }

    private static let installed = Slot()
    @TaskLocal static var override: Hook?

    /// Sets the app-wide hook. Call once at launch, from the app only; later calls are ignored so the first hook stays.
    public static func install(_ hook: @escaping CoreTextHook) {
        installed.install(hook)
    }

    /// The hook in effect: a `withCoreText` scope wins over the installed one.
    static var current: CoreTextHook? {
        override?.call ?? installed.current
    }
}

/// Builds a user-facing message from an English format key. With no hook the key is formatted as English;
/// with one, the translated format string is. Numbers are formatted with `en_US_POSIX` either way.
public func coreText(_ key: String, table: String, _ args: CVarArg...) -> String {
    let format = CoreText.current?(key, table) ?? key
    return String(format: format, locale: Locale(identifier: "en_US_POSIX"), arguments: args)
}

/// Runs `body` with `hook` translating `coreText` in this task and its child tasks only. For tests.
public func withCoreText<T>(_ hook: @escaping CoreTextHook, _ body: () throws -> T) rethrows -> T {
    try CoreText.$override.withValue(CoreText.Hook(call: hook), operation: body)
}

/// Async form of `withCoreText(_:_:)`.
public func withCoreText<T>(
    _ hook: @escaping CoreTextHook,
    isolation: isolated (any Actor)? = #isolation,
    _ body: () async throws -> T
) async rethrows -> T {
    try await CoreText.$override.withValue(CoreText.Hook(call: hook), operation: body)
}
