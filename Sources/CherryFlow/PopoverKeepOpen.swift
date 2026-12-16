import AppKit
import CherryCore
import ObjectiveC
import SwiftUI

extension View {
    /// Put on a `.popover`'s content: the popover stays open while the user is in another program, and closes as before
    /// on a click outside it in Cherry Flow, on Escape, or when its binding turns false (CF-350).
    func keepsOpenAcrossApps() -> some View {
        background(PopoverKeepOpenAnchor().allowsHitTesting(false))
    }
}

/// AppKit closes every popover when its window loses key, which is what happens when another program is clicked.
/// SwiftUI gives no switch for that, so this view finds its `NSPopover` and puts a delegate in front of SwiftUI's
/// that turns those closes down while Cherry Flow is not the active app. Everything else goes to SwiftUI's delegate.
private struct PopoverKeepOpenAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> AnchorView { AnchorView() }
    func updateNSView(_ view: AnchorView, context: Context) { view.install() }

    final class AnchorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            install()
        }

        func install() {
            guard let window, let popover = Self.popover(of: window) else { return }
            if popover.delegate is KeepOpenPopoverDelegate { return }
            let proxy = KeepOpenPopoverDelegate(inner: popover.delegate)
            // `delegate` is weak: the popover keeps the proxy alive for as long as it lives.
            objc_setAssociatedObject(popover, &KeepOpenPopoverDelegate.key, proxy, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            popover.delegate = proxy
        }

        /// The popover that owns a popover window. AppKit has no public way back from the window, so read its ivar,
        /// checking first that it exists so a future macOS without it leaves the popover as it is instead of crashing.
        private static func popover(of window: NSWindow) -> NSPopover? {
            guard class_getInstanceVariable(type(of: window), "_popover") != nil else { return nil }
            return window.value(forKey: "_popover") as? NSPopover
        }
    }
}

/// Answers `popoverShouldClose` itself while the app is inactive and passes every other message to SwiftUI's delegate.
private final class KeepOpenPopoverDelegate: NSObject, NSPopoverDelegate {
    nonisolated(unsafe) static var key: UInt8 = 0
    weak var inner: NSPopoverDelegate?

    init(inner: NSPopoverDelegate?) { self.inner = inner }

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        guard popoverMayClose(appIsActive: NSApp.isActive) else { return false }
        return inner?.popoverShouldClose?(popover) ?? true
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (inner?.responds(to: selector) ?? false)
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        inner?.responds(to: selector) == true ? inner : super.forwardingTarget(for: selector)
    }
}
