import CherryCore
import Foundation

extension Bundle {
    /// The app's string catalogs. In `Cherry Flow.app`, scripts/build-app.sh copies them to
    /// `Contents/Resources/CherryFlow_CherryFlow.bundle`, where SwiftPM's `Bundle.module` does not look (it would stop the app).
    /// `swift run` has no app around the binary, so it falls back to `Bundle.module`.
    static let cherry: Bundle = {
        if let url = Bundle.main.resourceURL?.appendingPathComponent("CherryFlow_CherryFlow.bundle"),
           let bundle = Bundle(url: url) {
            return bundle
        }
        return .module
    }()
}

/// The language the app shows. It follows macOS only: the per-app setting in System Settings or `-AppleLanguages` at launch.
enum AppLanguage: String {
    case en = "en"
    case ptBR = "pt-BR"

    static var current: AppLanguage {
        AppLanguage(localeIdentifier: Bundle.main.preferredLocalizations.first ?? "en")
    }

    /// `pt-BR`, `pt_BR` and `pt` give `.ptBR`; anything else gives `.en`. Same rule as CherryCore's `OutputLanguage`.
    init(localeIdentifier: String) {
        self = OutputLanguage(localeIdentifier: localeIdentifier) == .ptBR ? .ptBR : .en
    }
}

enum Localization {
    /// Lets CherryCore's `coreText` read the app's catalogs. Call before anything shows text.
    static func installCoreText() {
        let bundle = Bundle.cherry
        CoreText.install { key, table in bundle.localizedString(forKey: key, value: key, table: table) }
    }

    /// `coreText` translations into one language, whatever the app shows now: the catalog's `<language>.lproj`. Nil when the
    /// bundle has none, so the caller falls back to the app's own language.
    static func coreTextHook(for language: OutputLanguage) -> CoreTextHook? {
        guard let path = Bundle.cherry.path(forResource: language.rawValue, ofType: "lproj"), let bundle = Bundle(path: path) else { return nil }
        return { key, table in bundle.localizedString(forKey: key, value: key, table: table) }
    }

    /// The tables compiled into `Bundle.cherry`, one per `.xcstrings` file, by name.
    static var tables: [String] {
        let files = ["strings", "stringsdict"].flatMap {
            Bundle.cherry.paths(forResourcesOfType: $0, inDirectory: nil, forLocalization: "en")
        }
        return Set(files.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }).sorted()
    }

    /// `--l10n-probe`: what a person running this app would read, without opening a window or reading data.
    static func probe() -> [String] {
        ["language=\(AppLanguage.current.rawValue)"]
            + tables.map { "\($0): \(Bundle.cherry.localizedString(forKey: "probe", value: nil, table: $0))" }
            + ["coreText: \(coreText("probe", table: "Common"))"]
    }
}
