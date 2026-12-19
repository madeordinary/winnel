import AppKit
import SwiftUI

/// The palette's frame: one glass surface on macOS 26 and later, the system popover material
/// before that. Both follow Reduce Transparency and Increase Contrast automatically. Content
/// inside it stays on solid surfaces, so there is never glass on glass.
@MainActor enum PaletteChrome {
    static let cornerRadius: CGFloat = 24

    static func container(for content: NSView, cornerRadius: CGFloat = cornerRadius) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = cornerRadius
            glass.contentView = content
            return glass
        }
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        // A nonactivating panel would otherwise draw the inactive, washed-out material.
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        content.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: effect.leadingAnchor), content.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            content.topAnchor.constraint(equalTo: effect.topAnchor), content.bottomAnchor.constraint(equalTo: effect.bottomAnchor)
        ])
        return effect
    }

    /// Clear, shadowed and title-free, but still a titled, resizable panel so it keeps native
    /// resizing and focus behavior.
    static func configure(_ panel: NSPanel) {
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { panel.standardWindowButton(button)?.isHidden = true }
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
    }
}

extension NSScreen {
    /// The CoreGraphics display UUID, stable across launches, used to remember a moved palette.
    var winnelDisplayID: String? {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }
}

/// What a successful Winnel write reports. It never carries clipboard content, so nothing
/// copied appears outside the palette (for example during screen sharing).
enum CopyFeedback: Equatable {
    case copied, copiedPlain, pasteSent, pasteTimedOut, queueStep(Int, Int), queuePasteSent(Int, Int), queueFinished(Int)
}

/// A short "Copied" pop-up under the menu bar, where macOS shows its own status pop-ups. It never
/// takes focus or clicks, and VoiceOver hears the same words.
@MainActor final class FeedbackHUD {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }
    private var panel: Panel?
    private let hosting = NSHostingView(rootView: FeedbackPill(title: "", detail: "", symbol: "checkmark"))
    private var generation = 0

    func show(_ feedback: CopyFeedback) {
        let content = Self.content(feedback)
        hosting.rootView = FeedbackPill(title: content.title, detail: content.detail, symbol: content.symbol, isWarning: feedback == .pasteTimedOut)
        let size = hosting.fittingSize
        let panel = self.panel ?? makePanel()
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        if let bounds = screen?.visibleFrame {
            panel.setFrame(NSRect(x: bounds.maxX - size.width - 16, y: bounds.maxY - size.height - 10, width: size.width, height: size.height), display: false)
        }
        generation += 1
        let current = generation
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = reduceMotion ? 1 : 0
        panel.orderFrontRegardless()
        if !reduceMotion { NSAnimationContext.runAnimationGroup { $0.duration = 0.15; panel.animator().alphaValue = 1 } }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: [content.title, content.detail].filter { !$0.isEmpty }.joined(separator: ". "),
            .priority: NSAccessibilityPriorityLevel.high.rawValue
        ])
        let displayDuration: TimeInterval = feedback == .pasteTimedOut ? 2.5 : 1.5
        DispatchQueue.main.asyncAfter(deadline: .now() + displayDuration) { [weak self] in
            guard let self, self.generation == current, let panel = self.panel else { return }
            if reduceMotion { panel.orderOut(nil); return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; panel.animator().alphaValue = 0 }) { [weak self] in
                MainActor.assumeIsolated { if self?.generation == current { panel.orderOut(nil) } }
            }
        }
    }

    func hide() { generation += 1; panel?.orderOut(nil) }

    private func makePanel() -> Panel {
        let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 44), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.contentView = PaletteChrome.container(for: hosting, cornerRadius: 22)
        self.panel = panel
        return panel
    }

    static func content(_ feedback: CopyFeedback) -> (title: String, detail: String, symbol: String) {
        switch feedback {
        case .copied: (String(localized: "Copied", bundle: L10n.bundle), String(localized: "Paste with ⌘V", bundle: L10n.bundle), "checkmark")
        case .copiedPlain: (String(localized: "Copied as plain text", bundle: L10n.bundle), String(localized: "Formatting removed", bundle: L10n.bundle), "textformat")
        case .pasteSent: (String(localized: "Paste sent", bundle: L10n.bundle), "", "arrow.down.doc")
        case .pasteTimedOut: (String(localized: "Paste timed out", bundle: L10n.bundle), String(localized: "Check destination before pasting again", bundle: L10n.bundle), "exclamationmark.triangle.fill")
        case let .queueStep(position, count): (String(localized: "Copied \(position) of \(count)", bundle: L10n.bundle), String(localized: "Paste with ⌘V", bundle: L10n.bundle), "square.stack")
        case let .queuePasteSent(position, count): (String(localized: "Paste sent \(position) of \(count)", bundle: L10n.bundle), "", "square.stack")
        case let .queueFinished(count): (String(localized: "Queue finished", bundle: L10n.bundle), L10n.itemCount(count), "checkmark")
        }
    }
}

struct FeedbackPill: View {
    let title: String
    let detail: String
    let symbol: String
    var isWarning = false
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                .frame(width: 24, height: 24).background(isWarning ? Color.orange : Color.accentColor, in: Circle())
            Text(title).font(.system(size: 13, weight: .semibold))
            if !detail.isEmpty { Text(detail).font(.system(size: 13)).foregroundStyle(.secondary) }
        }
        .padding(.leading, 10).padding(.trailing, 16).frame(height: 44)
        .fixedSize()
        .accessibilityHidden(true)
    }
}

/// Supplemental floating queue strip under the menu bar. Never takes focus (`canBecomeKey = false`)
/// and never displays clipboard content (screen-share safe); keeps clickable Back / Next / Cancel
/// controls while in-window strips and the status menu remain the keyboard/VoiceOver surfaces.
@MainActor final class QueueHUD {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }
    private var panel: Panel?
    private let hosting: NSHostingView<QueueHUDContent>

    init(model: AppModel) {
        hosting = NSHostingView(rootView: QueueHUDContent(model: model))
    }

    func update(visible: Bool) {
        guard visible else { hide(); return }
        let size = hosting.fittingSize
        let wasVisible = panel?.isVisible == true
        let panel = self.panel ?? makePanel()
        let width = max(size.width, 260)
        let height = max(size.height, 46)
        if wasVisible {
            // Keep the HUD anchored on its current display/position while the queue advances so
            // cursor movement onto another monitor never teleports the strip away.
            var frame = panel.frame
            let deltaW = width - frame.width
            frame.origin.x -= deltaW
            frame.size = NSSize(width: width, height: height)
            if let bounds = panel.screen?.visibleFrame {
                frame.origin.x = min(max(frame.origin.x, bounds.minX + 8), bounds.maxX - width - 8)
                frame.origin.y = min(max(frame.origin.y, bounds.minY + 8), bounds.maxY - height - 8)
            }
            panel.setFrame(frame, display: false)
        } else {
            let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
            if let bounds = screen?.visibleFrame {
                // Sit cleanly beneath FeedbackHUD's top-right slot so the two never overlap.
                panel.setFrame(NSRect(x: bounds.maxX - width - 16, y: bounds.maxY - height - 62, width: width, height: height), display: false)
            }
        }
        panel.orderFrontRegardless()
    }

    func hide() { panel?.orderOut(nil) }

    private func makePanel() -> Panel {
        let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 280, height: 48), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = false
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.contentView = PaletteChrome.container(for: hosting, cornerRadius: 18)
        self.panel = panel
        return panel
    }
}

private struct QueueHUDContent: View {
    @ObservedObject var model: AppModel
    var body: some View {
        if let queue = model.queue {
            HStack(spacing: 10) {
                Image(systemName: queue.isComplete ? "checkmark.circle.fill" : "square.stack.3d.up.fill")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(queue.isComplete
                         ? String(localized: "Queue complete", bundle: L10n.bundle)
                         : String(localized: "Queue \(min(queue.position + 1, queue.entries.count)) of \(queue.entries.count)", bundle: L10n.bundle))
                        .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                    if let next = model.activeNextSpec, !queue.isComplete {
                        Text(String(localized: "Next: \(next.symbolDisplayName)", bundle: L10n.bundle))
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                            .accessibilityLabel(String(localized: "Next: \(next.displayName)", bundle: L10n.bundle))
                    } else if let next = model.activeNextShortcut, !queue.isComplete {
                        Text(String(localized: "Next: \(next)", bundle: L10n.bundle))
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    } else {
                        Text(queue.mode == .copy ? String(localized: "Copy mode", bundle: L10n.bundle) : String(localized: "Paste mode", bundle: L10n.bundle))
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 6)
                Button { model.backInQueue() } label: { Image(systemName: "backward.fill").font(.system(size: 11)) }
                    .buttonStyle(.bordered).controlSize(.small).disabled(queue.position == 0)
                    .help(String(localized: "Back", bundle: L10n.bundle))
                    .accessibilityLabel(String(localized: "Back", bundle: L10n.bundle))
                Button { model.nextInQueue() } label: {
                    Text(queue.mode == .copy ? String(localized: "Next", bundle: L10n.bundle) : String(localized: "Paste", bundle: L10n.bundle))
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .buttonStyle(.borderedProminent).controlSize(.small).disabled(queue.current == nil)
                Button { model.cancelQueue() } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                    .help(String(localized: "Cancel Queue", bundle: L10n.bundle))
                    .accessibilityLabel(String(localized: "Cancel Queue", bundle: L10n.bundle))
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .fixedSize()
        }
    }
}
