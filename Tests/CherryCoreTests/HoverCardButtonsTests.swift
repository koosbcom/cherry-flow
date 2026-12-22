import Foundation
import Testing
@testable import CherryCore
#if canImport(CoreText)
import CoreText
#endif

// CF-478, CF-480: the hover card's buttons draw the sidebar's SoftButton, and their text keeps WCAG AA on the dark card.
@Suite struct HoverCardButtonsTests {
    static let view = "Sources/CherryFlow/ProjectRulesSheet.swift"

    @Test("CF-478 contrast ratio matches the WCAG formula") func formula() {
        #expect(abs(contrastRatio(RGB(white: 0), RGB(white: 1)) - 21) < 0.001)
        #expect(abs(contrastRatio(RGB(white: 0.5), RGB(white: 0.5)) - 1) < 0.001)
    }

    @Test("CF-480 Rules… is primary, Delete… destructive in light pink, the rest secondary") func roles() {
        #expect(HoverCardButtonRole.of(.rules) == .primary)
        #expect(HoverCardButtonRole.of(.credentials) == .secondary)
        #expect(HoverCardButtonRole.of(.rename) == .secondary)
        #expect(HoverCardButtonRole.of(.addRepo) == .secondary)
        #expect(HoverCardButtonRole.of(.delete) == .destructive)
        #expect(HoverCardButtonPaint.of(.primary).semibold)
        #expect(HoverCardButtonPaint.of(.destructive).text == HoverCardButtonPaint.danger)
        let danger = HoverCardButtonPaint.danger
        #expect(danger.r == 1 && danger.g < 0.85 && danger.b < 0.85) // still red, not white
        // Delete… stays apart from the others.
        #expect(HoverCardButtonPaint.of(.destructive) != HoverCardButtonPaint.of(.secondary))
        #expect(HoverCardButtonPaint.of(.destructive) != HoverCardButtonPaint.of(.primary))
    }

    /// The dark popover's material sits somewhere from near black to a mid grey; the text must hold AA on all of it,
    /// at rest and under the pointer (a press keeps the pointer's plate).
    @Test("CF-480 button text keeps WCAG AA at rest, on hover and pressed", arguments: HoverCardButtonRole.allCases)
    func contrast(_ role: HoverCardButtonRole) {
        let paint = HoverCardButtonPaint.of(role)
        for grey in stride(from: 0.0, through: 0.30, by: 0.02) {
            for (hovered, pressed) in [(false, false), (true, false), (true, true), (false, true)] {
                let ratio = contrastRatio(paint.text, SoftButtonPaint.background(on: RGB(white: grey), hovered: hovered, pressed: pressed))
                #expect(ratio >= 4.5, "\(role) on grey \(grey) hovered \(hovered) pressed \(pressed): \(ratio)")
            }
        }
    }

    @Test("CF-480 hover changes the background, rest shows the card") func hover() {
        let card = RGB(white: 0.18)
        #expect(SoftButtonPaint.background(on: card, hovered: false) == card)
        #expect(SoftButtonPaint.background(on: card, hovered: true) != card)
    }

    @Test("CF-480 the hover card's buttons use the sidebar's SoftButton, no style of their own") func sidebarStyle() throws {
        let lines = try sourceLines(Self.view)
        let start = try #require(lines.firstIndex { $0.contains("struct ProjectHoverCardView") })
        let card = lines[start...].prefix { !$0.hasPrefix("}") }
        #expect(!card.contains { $0.contains(".bordered") || $0.contains(".borderedProminent") || $0.contains(".buttonStyle(.plain)") })
        #expect(card.filter { $0.contains(".buttonStyle(SoftButton(radius: CGFloat(SoftButtonPaint.radius)))") }.count == 2)
        #expect(card.filter { $0.contains(".hoverCardButtonLabel(.of(") }.count == 2)
        #expect(!lines.contains { $0.contains("ButtonStyle {") })
        // The sidebar rows use SoftButton with the same radius.
        let root = try sourceLines("Sources/CherryFlow/RootView.swift")
        #expect(root.filter { $0.contains(".buttonStyle(SoftButton(radius: 10))") }.count >= 2)
        #expect(SoftButtonPaint.radius == 10)
        // SoftButton reads the hover wash the tests check, and draws the focus ring, hover and Reduce Motion press.
        let style = try sourceLines("Sources/CherryFlow/Theme.swift").drop { !$0.contains("struct SoftButton: ButtonStyle") }.prefix { $0 != "}" }
        #expect(style.contains { $0.contains("SoftButtonPaint.hoverWash") })
        #expect(style.contains { $0.contains(".focusRing(") })
        #expect(style.contains { $0.contains(".onHover") })
        #expect(style.contains { $0.contains("isPressed && !still") })
        // Pressing never fades the label, so the text keeps the contrast checked above: the press only scales.
        #expect(!style.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix(".opacity(") })
        #expect(!style.contains { $0.contains(".opacity(") && $0.contains("isPressed") })
        #expect(style.filter { $0.contains("isPressed") }.allSatisfy { $0.contains(".scaleEffect(") || $0.contains(".animation(") })
        // At the accessibility sizes the buttons always stack.
        let stack = try #require(card.firstIndex { $0.contains("at the accessibility sizes the buttons always stack") })
        #expect(card[stack + 1].contains("if big {") && card[stack + 2].contains("VStack") && card[stack + 2].contains("commonButtons"))
        // The theme and the buttons read one cherry.
        let theme = try sourceLines("Sources/CherryFlow/Theme.swift")
        #expect(theme.contains { $0.contains("static let cherry = Color(Palette.cherry)") })
    }

    /// The three common hover button labels read from the app's catalogs for `language`.
    static func commonLabels(_ language: String) throws -> [(ProjectCardAction, String)] {
        func text(_ key: String, table: String) throws -> String {
            let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/\(table).xcstrings")
            let strings = try #require((try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["strings"] as? [String: Any])
            guard language != "en" else { return key }
            let entry = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
            return try #require(((entry?[language] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String)
        }
        return [
            (.rules, try text("Rules…", table: "ProjectRules")),
            (.credentials, try text("Credentials…", table: "Credentials")),
            (.rename, try text("Rename…", table: "ProjectRules")),
        ]
    }

    #if canImport(CoreText)
    /// The width of one hover card button at `step` (Dynamic Type index, 3 = default large), matching `ProjectHoverCardView`.
    static func hoverButtonWidth(_ label: String, semibold: Bool, step: Int = 3, boldText: Bool = false) -> Double {
        let size = (13.0 * hoverCardTextScale(step: step)).rounded()
        let base = CTFontCreateUIFontForLanguage(.system, size, nil)!
        let font: CTFont
        if boldText {
            font = CTFontCreateCopyWithSymbolicTraits(base, size, nil, .boldTrait, .boldTrait) ?? base
        } else if semibold {
            let desc = CTFontDescriptorCreateCopyWithAttributes(
                CTFontCopyFontDescriptor(base),
                [kCTFontTraitsAttribute: [kCTFontWeightTrait: 0.23]] as CFDictionary
            )
            font = CTFontCreateWithFontDescriptor(desc, size, nil)
        } else {
            font = base
        }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
        return ceil(CTLineGetTypographicBounds(line, nil, nil, nil)) + 2 * HoverCardLayout.buttonHorizontalPadding
    }

    @Test("CF-497 common hover buttons sit on one row in pt-BR and English at normal sizes, with no label cut")
    func commonButtonsOneRow() throws {
        let pt = try Self.commonLabels("pt-BR")
        #expect(pt.map(\.1) == ["Regras…", "Credenciais…", "Renomear…"])
        let en = try Self.commonLabels("en")
        #expect(en.map(\.1) == ["Rules…", "Credentials…", "Rename…"])

        let inner = HoverCardLayout.innerWidth
        let gap = HoverCardLayout.buttonSpacing
        for (lang, items) in [("pt-BR", pt), ("en", en)] {
            // Default size (large, step 3), xLarge (step 4), and default with Bold Text all fit on one row.
            for (label, step, bold) in [("large", 3, false), ("xLarge", 4, false), ("large+bold", 3, true)] {
                let widths = items.map { Self.hoverButtonWidth($0.1, semibold: HoverCardButtonPaint.of(.of($0.0)).semibold, step: step, boldText: bold) }
                #expect(widths.allSatisfy { $0 <= inner }, "\(lang) \(label): \(widths) vs \(inner)")
                #expect(FlowRows.arrange(widths, in: inner, spacing: gap) == [[0, 1, 2]], "\(lang) \(label): \(widths) in \(inner)")
            }
            // Even at the largest non-accessibility size (xxxLarge, step 6), no button is cut and FlowRows wraps rather than collapsing into a column.
            let maxNormal = items.map { Self.hoverButtonWidth($0.1, semibold: HoverCardButtonPaint.of(.of($0.0)).semibold, step: 6) }
            #expect(maxNormal.allSatisfy { $0 <= inner }, "\(lang) xxxLarge: \(maxNormal) vs \(inner)")
            #expect(FlowRows.arrange(maxNormal, in: inner, spacing: gap).count <= 2, "\(lang) xxxLarge: \(maxNormal) in \(inner)")
        }
    }
    #endif

    @Test("CF-497 hover card lays common buttons in FlowLayout at normal sizes, stacked at accessibility, Delete… apart")
    func commonButtonsFlowLayout() throws {
        #expect(HoverCardLayout.innerWidth == HoverCardLayout.width - 2 * HoverCardLayout.padding)
        let lines = try sourceLines(Self.view)
        let start = try #require(lines.firstIndex { $0.contains("struct ProjectHoverCardView") })
        let card = Array(lines[start...].prefix { !$0.hasPrefix("}") })
        // Uses HoverCardLayout and FlowLayout (no horizontal ViewThatFits fallback to VStack).
        #expect(card.contains { $0.contains("HoverCardLayout.width") })
        #expect(card.contains { $0.contains("HoverCardLayout.padding") })
        #expect(card.contains { $0.contains("FlowLayout(spacing: CGFloat(HoverCardLayout.buttonSpacing)) { commonButtons }") })
        #expect(!card.contains { $0.contains("ViewThatFits(in: .horizontal)") })
        // Delete… stays separate, below a divider, with destructive role.
        let flowIdx = try #require(card.firstIndex { $0.contains("FlowLayout(spacing:") })
        let deleteIdx = try #require(card.firstIndex { $0.contains("if let delete = card.destructiveAction") })
        #expect(deleteIdx > flowIdx)
        #expect(card[deleteIdx + 1].contains("Divider()"))
        #expect(card[deleteIdx + 2].contains("Button(role: .destructive)"))
        // Button label padding reads HoverCardLayout too.
        #expect(lines.contains { $0.contains("HoverCardLayout.buttonHorizontalPadding") })
    }

    #if canImport(CoreText)
    @Test("CF-500 Add repo… button fits hover card without clipping in pt-BR and English and wraps cleanly")
    func addRepoButtonFits() throws {
        func catalogValue(_ key: String, table: String, language: String) throws -> String {
            let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/\(table).xcstrings")
            let strings = try #require((try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["strings"] as? [String: Any])
            guard language != "en" else { return key }
            let entry = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
            return try #require(((entry?[language] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String)
        }

        let inner = HoverCardLayout.innerWidth
        let gap = HoverCardLayout.buttonSpacing
        for lang in ["pt-BR", "en"] {
            let addLabel = try catalogValue("Add repository…", table: "ProjectRepos", language: lang)
            let items = try Self.commonLabels(lang) + [(.addRepo, addLabel)]
            for (sizeName, step, bold) in [("large", 3, false), ("xLarge", 4, false), ("large+bold", 3, true)] {
                let widths = items.map { Self.hoverButtonWidth($0.1, semibold: HoverCardButtonPaint.of(.of($0.0)).semibold, step: step, boldText: bold) }
                #expect(widths.allSatisfy { $0 <= inner }, "\(lang) \(sizeName): \(widths) vs \(inner)")
                #expect(FlowRows.arrange(widths, in: inner, spacing: gap).count <= 2, "\(lang) \(sizeName): \(widths) in \(inner)")
            }
            let maxNormal = items.map { Self.hoverButtonWidth($0.1, semibold: HoverCardButtonPaint.of(.of($0.0)).semibold, step: 6) }
            #expect(maxNormal.allSatisfy { $0 <= inner }, "\(lang) xxxLarge: \(maxNormal) vs \(inner)")
        }
    }
    #endif

    @Test("CF-500 hover card, context menu, main window and Settings wire Add repo… without clashing or stranding drafts")
    func addRepoHoverWiring() throws {
        let hover = try sourceLines("Sources/CherryFlow/ProjectRulesSheet.swift").joined(separator: "\n")
        #expect(hover.contains(#"case .addRepo: String(localized: "Add repository…", table: "ProjectRepos", bundle: .cherry)"#))
        #expect(hover.contains(#"case .folders: fact.count == 1 ? String(localized: "Folder", table: "ProjectRules", bundle: .cherry)"#))

        #expect(hover.contains("model.openGitHubRepoPicker(project: project, replacing: repo)"))
        #expect(hover.contains("model.requestGitHubRepoRemoval(repo, project: project)"))
        let sheet = try sourceLines("Sources/CherryFlow/AddRepoSheet.swift").joined(separator: "\n")
        #expect(sheet.contains("GitHubRepoPicker("))
        #expect(!sheet.contains("NSOpenPanel"))

        let rulesModel = try sourceLines("Sources/CherryFlow/AppModel+ProjectRules.swift").joined(separator: "\n")
        #expect(rulesModel.contains("canAddRepo: canAddRepo(project: project)"))
        #expect(rulesModel.contains("folders: hoverCardFolders(projectFolders(project))"))
        #expect(rulesModel.contains("case .addRepo(let p): openGitHubRepoPicker(project: p)"))

        let root = try sourceLines("Sources/CherryFlow/RootView.swift").joined(separator: "\n")
        #expect(root.contains("model.repoDraftHost == .main && model.repoDraft != nil"))
        #expect(root.contains("AddRepoSheet().environment(model).preferredColorScheme(.dark)"))

        // F3: AddRepoSheet is mounted on SettingsView itself (not per-project ReposSection) and cleans up on window close.
        let settings = try sourceLines("Sources/CherryFlow/SettingsView.swift").joined(separator: "\n")
        #expect(settings.contains("model.repoDraftHost == .settings && model.repoDraft != nil"))
        #expect(!settings.contains("model.repoDraft?.project == project"))
        #expect(settings.contains("if model.repoDraftHost == .settings { model.closeAddRepo() }"))

        // F2, F3 & F5: hover allows unregistered projects, notifies when busy/open, tracks renames, and refuses stale projects.
        let addRepoModel = try sourceLines("Sources/CherryFlow/AppModel+AddRepo.swift").joined(separator: "\n")
        #expect(addRepoModel.contains("addRepoGate(project, allowUnregistered: true)"))
        #expect(addRepoModel.contains(#"Finish adding items to \(open.project) first."#))
        #expect(addRepoModel.contains("repoReadingProject = project"))
        #expect(addRepoModel.contains("addRepoMissingProjectRefusal("))
        // F6: hover validates against sidebarProjects (keeps older Done-only projects, refuses deleted ones).
        #expect(addRepoModel.contains("var addRepoKnownProjects: [String] { repoDraftHost == .main ? sidebarProjects : knownProjects }"))
        #expect(addRepoModel.contains("knownProjects: addRepoKnownProjects)"))

        let appModel = try sourceLines("Sources/CherryFlow/AppModel.swift").joined(separator: "\n")
        #expect(appModel.contains("renameAddRepoProject(from: from, to: to)"))
        #expect(appModel.contains("self.closeAddRepoIfMatching(project: project)"))

        let menu = try sourceLines("Sources/CherryFlow/GroupEditSheet.swift").joined(separator: "\n")
        #expect(menu.contains("model.openAddRepoFromMain(project: project)"))
    }
}
