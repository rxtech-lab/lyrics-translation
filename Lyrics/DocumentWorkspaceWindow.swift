import SwiftUI

protocol DocumentWorkspaceContent: View {
    static var windowName: String { get }
    var title: String { get set }
}

/// Keep the source binding installed in the detached window's view graph so edits redraw it.
@MainActor @propertyWrapper struct WorkspaceDocumentBinding<Value>: DynamicProperty {
    @Binding var source: Value
    let didEdit: () -> Void

    var wrappedValue: Value {
        get { source }
        nonmutating set {
            source = newValue
            didEdit()
        }
    }

    var projectedValue: Binding<Value> {
        Binding(get: { wrappedValue }, set: { wrappedValue = $0 })
    }
}

/// Each document owns its auxiliary windows and their live bindings.
@MainActor @Observable final class DocumentWorkspaceWindow<Content: DocumentWorkspaceContent>: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow?
    @ObservationIgnored weak var documentWindow: NSWindow?

    func trackingDocumentChanges<Value>(to binding: Binding<Value>) -> WorkspaceDocumentBinding<Value> {
        WorkspaceDocumentBinding(source: binding) { [weak self] in
            // A detached hosting window can update the binding without marking the owner for autosave.
            let document = self?.documentWindow?.windowController?.document as? NSDocument
            document?.updateChangeCount(.changeDone)
        }
    }

    func show(title: String, size: NSSize, content: (NSWindow) -> Content) {
        if let window {
            updateTitle(title)
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        let host = NSHostingController(rootView: content(window))
        host.sceneBridgingOptions = [.toolbars]
        window.contentViewController = host
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.window = window
        updateTitle(title)
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func updateTitle(_ title: String) {
        guard let window else { return }
        window.title = title.isEmpty ? Content.windowName : "\(Content.windowName) — \(title)"
        if let host = window.contentViewController as? NSHostingController<Content>, host.rootView.title != title {
            host.rootView.title = title
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.standardWindowButton(.closeButton)?.isEnabled == true
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
        window = nil
    }
}
