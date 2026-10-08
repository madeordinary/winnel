import SwiftUI
import AppKit

extension Notification.Name {
    static let winnelRecordedShortcut = Notification.Name("WinnelRecordedShortcut")
}

struct ShortcutSettingsView: View {
    @ObservedObject var model: AppModel
    @State private var palette = ShortcutSpec.palette
    @State private var next = ShortcutSpec.next
    @State private var recording: Field?
    @State private var monitor: Any?
    @State private var message = ""
    private enum Field { case palette, next }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            row(String(localized: "Open palette", bundle: L10n.bundle), field: .palette, shortcut: palette)
            row(String(localized: "Queue Next", bundle: L10n.bundle), field: .next, shortcut: next)
            if recording != nil {
                Text(String(localized: "Press a shortcut with Command or Control. Escape cancels.", bundle: L10n.bundle)).font(.callout)
                Button(String(localized: "Cancel recording", bundle: L10n.bundle)) { stopRecording() }
            }
            HStack {
                Button(String(localized: "Apply shortcuts", bundle: L10n.bundle)) {
                    stopRecording()
                    if model.applyShortcuts(palette: palette, next: next) { message = String(localized: "Shortcuts applied.", bundle: L10n.bundle) }
                    else { message = model.status }
                }.disabled(model.recoveryMessage != nil)
                Button(String(localized: "Reset to defaults", bundle: L10n.bundle)) { stopRecording(); palette = .palette; next = .next; message = String(localized: "Default shortcuts selected. Choose Apply shortcuts to save.", bundle: L10n.bundle) }
            }
            Text(String(localized: "Next is active only while a queue has an item ready. Normal Command-V stays unchanged. macOS cannot report every conflict; use Test shortcuts after applying.", bundle: L10n.bundle))
                .font(.caption).foregroundStyle(.secondary)
            if !message.isEmpty { Text(message).font(.callout).accessibilityLabel(String(localized: "Shortcut status: \(message)", bundle: L10n.bundle)) }
        }
        .onAppear {
            palette = .init(keyCode: model.settings.paletteShortcutKeyCode, modifiers: model.settings.paletteShortcutModifiers)
            next = .init(keyCode: model.settings.nextShortcutKeyCode, modifiers: model.settings.nextShortcutModifiers)
        }
        .onDisappear { stopRecording() }
        .onChange(of: model.lifecycleSuspended) { _, suspended in if suspended { stopRecording() } }
        .onChange(of: model.recoveryMessage) { _, message in if message != nil { stopRecording() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stopRecording() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in stopRecording() }
        .onReceive(NotificationCenter.default.publisher(for: .winnelRecordedShortcut)) { notification in
            if let spec = notification.object as? ShortcutSpec { accept(spec) }
        }
    }
    private func row(_ title: String, field: Field, shortcut: ShortcutSpec) -> some View {
        HStack {
            Text(title)
            Spacer()
            Button(recording == field ? String(localized: "Recording…", bundle: L10n.bundle) : shortcut.displayName) { startRecording(field) }
                .accessibilityLabel(String(localized: "Record \(title) shortcut", bundle: L10n.bundle))
                .accessibilityValue(shortcut.displayName)
                .accessibilityHint(String(localized: "Activate, then press a key combination. Escape cancels.", bundle: L10n.bundle))
        }
    }
    private func startRecording(_ field: Field) {
        stopRecording(); recording = field; message = ""; model.onShortcutRecording?(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let consume = MainActor.assumeIsolated {
                guard recording != nil, event.window === NSApp.keyWindow else { return false }
                if event.keyCode == 53 { stopRecording(); return true }
                if event.keyCode == 48 { stopRecording(); return false }
                let spec = ShortcutSpec(event: event)
                guard spec.isAllowed(character: event.charactersIgnoringModifiers), spec.isAllowed else {
                    message = String(localized: "Choose Command or Control with a non-navigation key. Common editing and system shortcuts are reserved.", bundle: L10n.bundle)
                    return true
                }
                accept(spec); return true
            }
            return consume ? nil : event
        }
    }
    private func accept(_ spec: ShortcutSpec) {
        guard let field = recording else { return }
        guard spec.isAllowed else { message = String(localized: "That shortcut is reserved.", bundle: L10n.bundle); return }
        if field == .palette { palette = spec } else { next = spec }
        stopRecording()
        message = palette == next ? String(localized: "Open and Next must use different shortcuts.", bundle: L10n.bundle) : String(localized: "Shortcut recorded. Choose Apply shortcuts to save.", bundle: L10n.bundle)
    }
    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        recording = nil; model.onShortcutRecording?(false)
    }
}
