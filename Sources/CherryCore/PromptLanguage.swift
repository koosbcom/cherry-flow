import Foundation

// The output language of the feature flow, Add project and the helpers. Instructions and reply shapes stay in English, so every
// label the dispatcher, the card parser and the plan checks read stays English; only the values a person reads change language.

/// What every prompt in another language keeps in English, word for word.
let verbatimInEnglish = "JSON keys, `kind` values, the card contract labels (`Topic:`, `Type:`, `Repo:`, `Path:`, `Spec:`, `Depends on:`, `Needs access:`, `Base:`), the `##` section headings, `Locked test changes: none`, `[NEEDS CLARIFICATION: … — default: … — owner: …]`, size and type values"

/// The block that asks for Brazilian Portuguese values. Empty for English, so English prompts stay as they were.
/// `alsoVerbatim` names a prompt's own machine-read labels; `extra` is one more sentence for that prompt.
func languageBlock(_ language: OutputLanguage, alsoVerbatim: [String] = [], extra: String? = nil) -> String {
    guard language != .en else { return "" }
    let also = alsoVerbatim.isEmpty ? "" : " Also keep verbatim: \(alsoVerbatim.joined(separator: ", "))."
    return """
    Language
    Write every free-text value in \(language.promptName): questions, options, why, Check notes, the lock proposal, research notes, card titles after the `[<project>] ` prefix, and card text. Keep verbatim in English: \(verbatimInEnglish). The feature name on `Topic:` is the feature name as locked.\(also)\(extra.map { " " + $0 } ?? "")
    """
}

/// `prompt` unchanged in English. In another language the block goes last, where it is read just before the reply.
/// Lines that name the language are chosen where each prompt is written, so the material in it is never rewritten.
func inLanguage(_ prompt: String, _ language: OutputLanguage, alsoVerbatim: [String] = [], extra: String? = nil) -> String {
    guard language != .en else { return prompt }
    return prompt + "\n\n" + languageBlock(language, alsoVerbatim: alsoVerbatim, extra: extra)
}

extension OutputLanguage {
    /// The language the app shows now, from the per-app language setting. Read when a feature or the Add project sheet starts,
    /// and kept with it, so switching the language later does not change a feature midway.
    public static var app: OutputLanguage { OutputLanguage(localeIdentifier: Bundle.main.preferredLocalizations.first ?? "en") }
}

/// Runs `body` with `coreText` writing in a feature's language rather than the app's: English as keyed, another language
/// through `translations` (the app's catalog for that language). Text saved with a feature, such as its Check notes, stays
/// in the language the feature started in even when the app shows another one now.
public func inFeatureLanguage<T>(_ language: OutputLanguage, translations: CoreTextHook?, _ body: () throws -> T) rethrows -> T {
    switch language {
    case .en: try withCoreText({ key, _ in key }, body)
    case .ptBR: try translations.map { try withCoreText($0, body) } ?? body()
    }
}
