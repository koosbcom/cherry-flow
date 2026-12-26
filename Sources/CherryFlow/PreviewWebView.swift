import CherryCore
import SwiftUI
import WebKit

// CF-602: one preview screen in a WKWebView, loaded from its version folder with read access to that folder only.
// What it may open is decided by previewNavigationAllowed in CherryCore and nothing else.

struct PreviewWebView: NSViewRepresentable {
    /// The version folder; the only place the view may read.
    let folder: URL
    /// The screen to open first, inside `folder`.
    let file: URL
    /// Page zoom, so a shrunk phone frame keeps its 390-point-wide page.
    var zoom: CGFloat = 1

    func makeCoordinator() -> Coordinator { Coordinator(folder: folder) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent() // nothing the screens store outlives the view
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.pageZoom = zoom
        load(view, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        if view.pageZoom != zoom { view.pageZoom = zoom }
        if context.coordinator.folder != folder || context.coordinator.file != file { load(view, coordinator: context.coordinator) }
    }

    private func load(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.folder = folder
        coordinator.file = file
        view.loadFileURL(file, allowingReadAccessTo: folder)
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        var folder: URL
        var file: URL?

        init(folder: URL) { self.folder = folder }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            let allowed = navigationAction.request.url.map { previewNavigationAllowed($0, versionFolder: folder) } ?? false
            decisionHandler(allowed ? .allow : .cancel)
        }
    }
}
