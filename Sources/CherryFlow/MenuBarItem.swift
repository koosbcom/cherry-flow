import AppKit
import CherryCore
import Observation
import SwiftUI

/// The menu bar item and its panel. SwiftUI's `MenuBarExtra` hides its window on any click outside it, another
/// program included, and has no switch for that, so the app draws its own: the panel closes on a click outside it
/// inside Cherry Flow, on Escape, on the item, or from its buttons, and stays open while the user is elsewhere (CF-350).
@MainActor
final class MenuBarItem: NSObject {
    static let shared = MenuBarItem()

    private var item: NSStatusItem?
    private var panel: NSPanel?
    private var model: AppModel?

    var isOpen: Bool { panel?.isVisible == true }

    func install(model: AppModel) {
        guard item == nil else { return }
        self.model = model
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.imagePosition = .imageLeading
        self.item = item
        refreshLabel()
    }

    @objc func toggle() {
        if isOpen { close() } else { open() }
    }

    func close() {
        panel?.orderOut(nil)
    }

    private func open() {
        guard let model else { return }
        let panel = self.panel ?? makePanel(model: model)
        self.panel = panel
        place(panel)
        // Becomes key without bringing the main window forward, so Escape and the buttons work at once.
        panel.makeKeyAndOrderFront(nil)
    }

    /// Sizes the panel to its content and hangs it under the item. Runs on open and whenever the content changes size,
    /// for example when the board is read while the panel is open.
    private func place(_ panel: NSPanel) {
        guard let button = item?.button, let buttonWindow = button.window else { return }
        panel.contentView?.layoutSubtreeIfNeeded()
        let size = panel.contentView?.fittingSize ?? panel.frame.size
        let anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = (buttonWindow.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        var x = anchor.minX
        if x + size.width > screen.maxX - 8 { x = screen.maxX - 8 - size.width }
        let frame = NSRect(x: max(x, screen.minX + 8), y: anchor.minY - 6 - size.height, width: size.width, height: size.height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    private func contentChangedSize() {
        guard let panel, panel.isVisible else { return }
        place(panel)
    }

    private func makePanel(model: AppModel) -> NSPanel {
        let panel = MenuBarPanelWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 300), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .popUpMenu
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.appearance = NSAppearance(named: .darkAqua)

        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.state = .active
        effect.blendingMode = .behindWindow
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true

        let hosting = SizingHostingView(rootView: AnyView(MenuPanel(close: { [weak self] in self?.close() })
            .environment(model)
            .preferredColorScheme(.dark)))
        // Wait for SwiftUI to finish this layout pass before resizing the window around it.
        hosting.onResize = { [weak self] in DispatchQueue.main.async { self?.contentChangedSize() } }
        hosting.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
        hosting.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: effect.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        panel.contentView = effect
        return panel
    }

    /// The glyph, or a warning sign while something is wrong, and the number of decisions ("?" before the first read).
    private func refreshLabel() {
        guard let model, let button = item?.button else { return }
        withObservationTracking {
            button.image = model.warnings.isEmpty ? MenuGlyph.image : NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
            button.title = model.loaded ? model.menuDecisions.count.formatted() : "?"
        } onChange: { [weak self] in
            Task { @MainActor in self?.refreshLabel() }
        }
    }
}

/// Tells the item when SwiftUI's content wants a new size, so the open panel grows or shrinks with it.
private final class SizingHostingView: NSHostingView<AnyView> {
    var onResize: (() -> Void)?

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        onResize?()
    }
}

/// Borderless panels refuse key status by default; this one takes it so its buttons and Escape answer.
private final class MenuBarPanelWindow: NSPanel {
    override var canBecomeKey: Bool { true }
}
