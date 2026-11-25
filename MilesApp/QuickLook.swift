import AppKit
@preconcurrency import Quartz

/// Quick Look for the grid's selection. Only files that are already on disk are handed to it (ADR 0011).
@MainActor
final class QuickLook: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private var urls: [URL] = []
    /// The window the preview was opened from. It keeps keyboard focus, so arrow keys keep moving its selection.
    private weak var sourceWindow: NSWindow?

    var isShowing: Bool { QLPreviewPanel.sharedPreviewPanelExists() && (QLPreviewPanel.shared()?.isVisible ?? false) && QLPreviewPanel.shared()?.dataSource === self }

    func show(_ urls: [URL]) {
        self.urls = urls
        guard let panel = QLPreviewPanel.shared() else { return }
        if !isShowing { sourceWindow = NSApp.keyWindow }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        // Not made key: the list or grid stays focused, so the arrow keys move its selection and the preview follows.
        panel.orderFront(nil)
    }

    /// If the panel does get focus (clicked), send arrows and Space back to the window that opened it.
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        nonisolated(unsafe) let event = event!
        return MainActor.assumeIsolated {
            guard event.type == .keyDown, [49, 123, 124, 125, 126].contains(event.keyCode), let window = sourceWindow else { return false }
            window.makeKeyAndOrderFront(nil)
            window.sendEvent(event)
            return true
        }
    }

    func close() {
        guard isShowing else { return }
        QLPreviewPanel.shared()?.orderOut(nil)
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { urls.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { urls.indices.contains(index) ? urls[index] as NSURL : nil }
    }
}
