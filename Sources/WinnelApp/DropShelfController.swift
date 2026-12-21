import AppKit
import SwiftUI

/// Manages the ephemeral, RAM-only floating Drop Shelf non-activating panel.
/// Automatically hides on lock, sleep, fast user switch, or whenever disabled in Settings.
@MainActor
final class DropShelfController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private let model: AppModel

    init(model: AppModel) {
        self.model = model
        super.init()
    }

    var isVisible: Bool { panel?.isVisible == true }
    var window: NSPanel? { panel }

    func show() {
        guard model.effectiveDropShelfEnabled,
              !model.isLibraryLocked,
              !model.isHardRecovery,
              !model.lifecycleSuspended,
              !model.isShuttingDown else {
            hide()
            return
        }
        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 320, height: 400),
                styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.title = String(localized: "Winnel Drop Shelf", bundle: L10n.bundle)
            p.minSize = NSSize(width: 280, height: 260)
            p.maxSize = NSSize(width: 520, height: 760)
            p.isFloatingPanel = true
            p.level = .floating
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            p.isRestorable = false
            p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            p.delegate = self
            p.contentView = NSHostingView(rootView: DropShelfView(model: model))
            if let screen = NSScreen.main ?? NSScreen.screens.first {
                let frame = screen.visibleFrame
                let origin = NSPoint(
                    x: frame.maxX - 344,
                    y: frame.midY - 200
                )
                p.setFrameOrigin(origin)
            }
            panel = p
        }
        panel?.orderFrontRegardless()
    }

    func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    func hide() {
        panel?.orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
        // Closing the floating window hides it without wiping explicitly staged RAM items;
        // sleep, screen lock, user switch, Library Lock, and confirmed quit wipe all entries.
    }
}
