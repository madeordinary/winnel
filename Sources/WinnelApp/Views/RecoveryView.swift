import SwiftUI

struct RecoveryView: View {
    @ObservedObject var model: AppModel
    @State private var confirmReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            WinnelSectionHeader(title: String(localized: "Your library needs attention", bundle: L10n.bundle), subtitle: String(localized: "Capture and changes are paused", bundle: L10n.bundle), symbol: "lock.trianglebadge.exclamationmark")

            WinnelCard {
                VStack(alignment: .leading, spacing: 12) {
                    Text(model.recoveryMessage ?? String(localized: "Storage is unavailable. Capture and changes are paused while the existing library is protected.", bundle: L10n.bundle))
                        .font(.headline)
                    Text(String(localized: "Winnel keeps the existing encrypted data and key intact. It will not fall back to plaintext or replace the library automatically. If Keychain access is unavailable, unlock it through macOS and retry.", bundle: L10n.bundle))
                        .foregroundStyle(.secondary)
                    Button(String(localized: "Retry safely", bundle: L10n.bundle)) { model.retryStorage() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }

            VStack(alignment: .leading, spacing: 12) {
                WinnelSectionHeader(title: String(localized: "Preserve and inspect", bundle: L10n.bundle), subtitle: String(localized: "Save the encrypted files before making further changes.", bundle: L10n.bundle))
                Button(String(localized: "Export encrypted recovery copy…", bundle: L10n.bundle)) { model.exportRecovery() }
                HStack {
                    Button(String(localized: "Manage storage in Settings", bundle: L10n.bundle)) { model.onShowSettings?() }
                    Button(String(localized: "Open Saved Stacks", bundle: L10n.bundle)) { model.onShowLibrary?() }
                }
            }

            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "Reset data", bundle: L10n.bundle)).font(.headline)
                Text(String(localized: "Reset is a separate destructive choice. Save a recovery copy first if you want to preserve the existing encrypted files.", bundle: L10n.bundle))
                    .font(.callout).foregroundStyle(.secondary)
                Button(String(localized: "Reset Winnel data…", bundle: L10n.bundle), role: .destructive) { confirmReset = true }
            }
            if !model.status.isEmpty {
                Label(model.status, systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(30)
        .frame(minWidth: 520, idealWidth: 580)
        .background(WinnelStyle.canvas)
        .tint(WinnelStyle.accent)
        .alert(String(localized: "Reset the encrypted library?", bundle: L10n.bundle), isPresented: $confirmReset) {
            Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) {}
            Button(String(localized: "Reset data", bundle: L10n.bundle), role: .destructive) { model.resetStorageAfterConfirmation() }
        } message: {
            Text(String(localized: "This removes existing app-managed data, including saved stacks and pins. A recovery export remains outside Winnel. No existing Keychain credentials are changed without this explicit reset.", bundle: L10n.bundle))
        }
    }
}
