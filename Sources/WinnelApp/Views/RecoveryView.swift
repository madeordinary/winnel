import SwiftUI

/// Alert-style recovery that says what happened and what is safe. Only an unreadable library
/// locks edits; a full library keeps its management tools so space can be freed.
struct RecoveryView: View {
    @ObservedObject var model: AppModel
    var isPrimarySurface = true
    var embedded = false
    @State private var confirmReset = false

    private var kind: RecoveryKind { model.recoveryKind ?? .unreadable }
    private var title: String {
        switch kind {
        case .unreadable: String(localized: "Winnel can’t open your library", bundle: L10n.bundle)
        case .unsupportedVersion: String(localized: "Library requires a newer Winnel", bundle: L10n.bundle)
        case .storageFull: String(localized: "Your library is full", bundle: L10n.bundle)
        case .cleanupFailed: String(localized: "Cleanup didn’t finish", bundle: L10n.bundle)
        case .actionFailed: String(localized: "That didn’t finish", bundle: L10n.bundle)
        case .partialReset: String(localized: "Library reset didn’t finish", bundle: L10n.bundle)
        }
    }
    private var summary: String {
        switch kind {
        case .unreadable: String(localized: "Your saved items haven’t been changed. Capture, settings and edits are paused until the library opens, so nothing can overwrite it.", bundle: L10n.bundle)
        case .unsupportedVersion: String(localized: "This library was saved by a newer version of Winnel. Your saved items are intact—update Winnel to open them safely.", bundle: L10n.bundle)
        case .storageFull: String(localized: "Pins, stacks and saved snippets are safe. Capture is paused until there is room. Clear recent history or remove saved items you no longer need, then try again.", bundle: L10n.bundle)
        case .cleanupFailed, .actionFailed: model.recoveryMessage ?? String(localized: "Existing content is preserved. Try again.", bundle: L10n.bundle)
        case .partialReset: model.recoveryMessage ?? String(localized: "Some encrypted files may already have been deleted before reset stopped. Run Erase Library again to finish removing remaining files.", bundle: L10n.bundle)
        }
    }
    private var symbol: String {
        switch kind {
        case .unreadable: "lock.trianglebadge.exclamationmark"
        case .unsupportedVersion: "arrow.down.circle"
        case .storageFull: "externaldrive.badge.exclamationmark"
        case .cleanupFailed, .actionFailed: "exclamationmark.arrow.triangle.2.circlepath"
        case .partialReset: "exclamationmark.triangle"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: symbol).font(.system(size: 22, weight: .medium)).foregroundStyle(kind == .partialReset ? .red : .orange)
                    .frame(width: 44, height: 44).background((kind == .partialReset ? Color.red : Color.orange).opacity(0.14), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.system(size: 15, weight: .bold)).accessibilityAddTraits(.isHeader)
                    Text(summary).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if kind != .storageFull, (model.recoveryMessage != nil || model.recoveryDiagnostic != nil) {
                DisclosureGroup(String(localized: "Details", bundle: L10n.bundle)) {
                    VStack(alignment: .leading, spacing: 6) {
                        if let detail = model.recoveryMessage {
                            Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        if let diagnostic = model.recoveryDiagnostic {
                            Text(String(localized: "Diagnostic code: \(diagnostic)", bundle: L10n.bundle))
                                .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }.padding(.top, 4)
                }.font(.system(size: 12))
            }
            HStack(spacing: 8) {
                if kind == .partialReset {
                    Button(String(localized: "Finish Erasing Library…", bundle: L10n.bundle), role: .destructive) { confirmReset = true }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(isPrimarySurface ? .defaultAction : nil)
                    Button(String(localized: "Export Encrypted Copy…", bundle: L10n.bundle)) { model.exportRecovery() }
                } else if kind == .unsupportedVersion {
                    Button(String(localized: "Check for Updates…", bundle: L10n.bundle)) { model.checkForUpdates() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(isPrimarySurface ? .defaultAction : nil)
                        .disabled(model.fixtureMode)
                    Button(String(localized: "Export Encrypted Copy…", bundle: L10n.bundle)) { model.exportRecovery() }
                } else {
                    Button(String(localized: "Try Again", bundle: L10n.bundle)) { model.retryStorage() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(isPrimarySurface ? .defaultAction : nil)
                    if kind == .storageFull {
                        Button(String(localized: "Manage Storage…", bundle: L10n.bundle)) { if let show = model.onShowStorageSettings { show() } else { model.onShowSettings?() } }
                        Button(String(localized: "Open Saved Stacks", bundle: L10n.bundle)) { model.onShowLibrary?() }
                    } else {
                        Button(String(localized: "Export Encrypted Copy…", bundle: L10n.bundle)) { model.exportRecovery() }
                    }
                }
            }
            if kind == .unreadable || kind == .cleanupFailed {
                Button(String(localized: "Erase Library and Start Over…", bundle: L10n.bundle), role: .destructive) { confirmReset = true }
                    .buttonStyle(.borderless).font(.system(size: 12))
            }
            if !model.status.isEmpty {
                Label(model.status, systemImage: "info.circle").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(embedded ? 4 : 18)
        .frame(maxWidth: 560, alignment: .leading)
        .tint(WinnelStyle.accent)
        .alert(String(localized: "Erase the encrypted library?", bundle: L10n.bundle), isPresented: $confirmReset) {
            Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) {}
            Button(String(localized: "Erase Library", bundle: L10n.bundle), role: .destructive) { model.resetStorageAfterConfirmation() }
        } message: {
            Text(String(localized: "This removes existing app-managed data, including saved stacks, pins and saved snippets. Export an encrypted copy first if you might need it. No existing Keychain credentials are changed without this explicit reset.", bundle: L10n.bundle))
        }
    }
}
