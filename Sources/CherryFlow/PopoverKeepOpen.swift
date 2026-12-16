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
/// After a refused close it watches Cherry Flow's own clicks, because AppKit does not ask again on the first click back.
private final class KeepOpenPopoverDelegate: NSObject, NSPopoverDelegate {
    nonisolated(unsafe) static var key: UInt8 = 0
    weak var inner: NSPopoverDelegate?
    private var hold = PopoverHold()
    private var monitor: Any?
    private var activation: NSObjectProtocol?

    init(inner: NSPopoverDelegate?) { self.inner = inner }

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        guard hold.shouldClose(appIsActive: NSApp.isActive) else {
            watchClicks(popover)
            return false
        }
        return inner?.popoverShouldClose?(popover) ?? true
    }

    func popoverDidClose(_ notification: Notification) {
        hold.closed()
        stopWatching()
        inner?.popoverDidClose?(notification)
    }

    private func watchClicks(_ popover: NSPopover) {
        guard monitor == nil else { return }
        // The click that brings the app back only activates it and never reaches the monitor below.
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self, weak popover] _ in
            MainActor.assumeIsolated {
                guard let self, let popover, popover.isShown else { return }
                let point = NSEvent.mouseLocation
                let popoverWindow = popover.contentViewController?.view.window
                let overOwn = NSApp.windows.contains { $0.isVisible && $0.frame.contains(point) }
                let inside = popoverWindow?.frame.contains(point) == true
                let sinceClick = [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown]
                    .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
                // ⌘Tab produces both a key press and a modifier change.
                let sinceKey = [CGEventType.keyDown, .flagsChanged]
                    .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
                if self.hold.appBecameActive(secondsSinceMouseDown: sinceClick, secondsSinceKeyDown: sinceKey, overOwnWindow: overOwn, insidePopover: inside) {
                    self.stopWatching()
                    popover.performClose(nil)
                }
            }
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self, weak popover] event in
            MainActor.assumeIsolated {
                guard let self, let popover, popover.isShown else {
                    self?.stopWatching()
                    return event
                }
                let inside = event.window != nil && event.window === popover.contentViewController?.view.window
                if self.hold.localMouseDown(insidePopover: inside) {
                    self.stopWatching()
                    // After the click is delivered, as AppKit's own close would be.
                    DispatchQueue.main.async { popover.performClose(nil) }
                }
                return event
            }
        }
    }

    private func stopWatching() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let activation { NotificationCenter.default.removeObserver(activation) }
        activation = nil
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (inner?.responds(to: selector) ?? false)
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        inner?.responds(to: selector) == true ? inner : super.forwardingTarget(for: selector)
    }
}
