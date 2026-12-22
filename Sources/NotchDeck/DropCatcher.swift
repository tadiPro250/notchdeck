import AppKit

/// Takes the files dropped on the open notch. The notch's own panel lives in a private space (to
/// show over full-screen apps) and lets the mouse through until it opens, and drops didn't reach
/// it. So while a file is dragged from another app, this plain, see-through window lies over it.
final class DropCatcher {
    var onTarget: ((Bool) -> Void)?
    var onDrop: (([URL]) -> Void)?

    private let window: NSPanel
    private(set) var isActive = false

    init() {
        window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        // Not quite clear: the system looks straight through a window with nothing in it.
        window.backgroundColor = NSColor.black.withAlphaComponent(0.02)
        window.hasShadow = false
        window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 4)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = false
        let view = DropView()
        view.registerForDraggedTypes([.fileURL])
        view.onTarget = { [weak self] in self?.onTarget?($0) }
        view.onDrop = { [weak self] in self?.onDrop?($0) }
        window.contentView = view
    }

    func show(over frame: CGRect) {
        isActive = true
        window.setFrame(frame, display: true)
        window.orderFrontRegardless()
    }

    func hide() {
        guard isActive else { return }
        isActive = false
        window.orderOut(nil)
    }

    static func files(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    private final class DropView: NSView {
        var onTarget: ((Bool) -> Void)?
        var onDrop: (([URL]) -> Void)?

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            onTarget?(true)
            return operation(sender)
        }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { operation(sender) }
        override func draggingExited(_ sender: NSDraggingInfo?) { onTarget?(false) }
        override func draggingEnded(_ sender: NSDraggingInfo) { onTarget?(false) }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            let files = DropCatcher.files(on: sender.draggingPasteboard)
            guard !files.isEmpty else { return false }
            onDrop?(files)
            return true
        }

        /// The tray never moves the original, so anything but a move will do.
        private func operation(_ sender: NSDraggingInfo) -> NSDragOperation {
            [.copy, .link, .generic].first { sender.draggingSourceOperationMask.contains($0) } ?? []
        }
    }
}
