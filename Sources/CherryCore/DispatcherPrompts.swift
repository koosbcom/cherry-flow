import Foundation

// CF-362: each dispatcher role reads `<data folder>/prompts/<role>.md` when the file exists, else the neutral default
// embedded from `Prompts/<role>.md`, so a new install gets prompts that name no person, business or client.

public enum DispatcherPromptError: Error, Equatable, CustomStringConvertible {
    case unknownRole(String)
    case missingVariables(role: String, names: [String])

    public var description: String {
        switch self {
        case .unknownRole(let role): "No prompt for the role \(role)"
        case .missingVariables(let role, let names): "The \(role) prompt needs \(names.map { "{{\($0)}}" }.joined(separator: ", "))"
        }
    }
}

public enum DispatcherPrompts {
    /// Every role with a default prompt, sorted; the same names as the Node dispatcher's `prompts/*.md`.
    public static let roles: [String] = dispatcherPromptDefaults.keys.sorted()

    /// Node's override files name the owner's answer `{{sergio}}`; it is filled from `owner_answer` when not given.
    static let aliases = ["sergio": "owner_answer"]

    /// `<home>/Library/Application Support/Cherry Flow/prompts`, where an owner's own prompts override the defaults.
    public static func overridesDir(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/Cherry Flow/prompts")
    }

    /// The embedded default, before any placeholder is filled.
    public static func defaultText(role: String) -> String? { dispatcherPromptDefaults[role] }

    /// The prompt for `role`: the override file when it exists, else the default, with every `{{name}}` replaced by
    /// `vars[name]`. Values are put in once and never scanned again, so a card text holding `{{D1}}` stays as it is.
    /// Throws naming every placeholder that has no value.
    public static func prompt(role: String, vars: [String: String], overridesDir: URL?) throws -> String {
        let file = overridesDir?.appendingPathComponent("\(role).md")
        let template: String
        if let file, let text = try? String(contentsOf: file, encoding: .utf8) {
            template = text
        } else if let text = dispatcherPromptDefaults[role] {
            template = text
        } else {
            throw DispatcherPromptError.unknownRole(role)
        }
        return try fill(template, role: role, vars: vars)
    }

    static func fill(_ template: String, role: String, vars: [String: String]) throws -> String {
        var out = ""
        var missing = Set<String>()
        var rest = template[...]
        while let open = rest.range(of: "{{") {
            out += rest[..<open.lowerBound]
            let after = rest[open.upperBound...]
            guard let close = after.range(of: "}}"), isName(after[..<close.lowerBound]) else {
                out += "{{"
                rest = after
                continue
            }
            let name = String(after[..<close.lowerBound])
            if let value = vars[name] ?? aliases[name].flatMap({ vars[$0] }) { out += value } else { missing.insert(name) }
            rest = after[close.upperBound...]
        }
        out += rest
        if !missing.isEmpty { throw DispatcherPromptError.missingVariables(role: role, names: missing.sorted()) }
        return out
    }

    private static func isName(_ s: Substring) -> Bool {
        !s.isEmpty && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }
}
