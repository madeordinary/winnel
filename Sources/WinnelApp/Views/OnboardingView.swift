import SwiftUI
import WinnelCore

struct OnboardingView: View {
    @ObservedObject var model: AppModel
    @State private var capture = false
    @State private var directPaste = false
    @State private var launchAtLogin = false
    @State private var updates = false
    @State private var practiced = false
    var body: some View {
        VStack(spacing: 0) {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 16) { Image(systemName: "square.stack.3d.up.fill").font(.system(size: 42)).foregroundStyle(WinnelStyle.accent).accessibilityHidden(true); VStack(alignment: .leading, spacing: 4) { Text(String(localized: "Welcome to Winnel", bundle: L10n.bundle)).font(.largeTitle.bold()); Text(String(localized: "by Made Ordinary", bundle: L10n.bundle)).foregroundStyle(.secondary) } }
                Text(String(localized: "Copy freely. Bring back exactly what you need.", bundle: L10n.bundle)).font(.title2)
                HStack(alignment: .top, spacing: 20) {
                    benefit(String(localized: "Find a recent copy", bundle: L10n.bundle), symbol: "clock.arrow.circlepath")
                    benefit(String(localized: "Save an ordered stack", bundle: L10n.bundle), symbol: "square.stack")
                    benefit(String(localized: "Keep it on this Mac", bundle: L10n.bundle), symbol: "lock.shield")
                }.padding(16).frame(maxWidth: .infinity).background(WinnelStyle.surface, in: RoundedRectangle(cornerRadius: 14))
                Text(String(localized: "Winnel keeps a private library on this Mac. Recent copies expire after 24 hours or 200 unsaved items. Pins and saved stacks stay until you remove them. Captured content, previews and search data are encrypted at rest.", bundle: L10n.bundle))
                GroupBox(String(localized: "1. Choose capture", bundle: L10n.bundle)) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(String(localized: "Enable clipboard capture", bundle: L10n.bundle), isOn: Binding(get: { capture }, set: { enabled in
                            capture = enabled
                            if enabled { model.enableCapture() } else { model.disableCapture() }
                        }))
                        ClipboardAccessView(model: model)
                        Text(String(localized: "Capture starts only when you choose it. Pause any time. Exclusions help skip selected apps, but cannot guarantee every secret is detected. macOS may separately ask for clipboard access.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                    }.padding(6)
                }
                GroupBox(String(localized: "2. Try three examples", bundle: L10n.bundle)) {
                    VStack(alignment: .leading, spacing: 12) {
                        LabeledContent(String(localized: "Open palette", bundle: L10n.bundle), value: model.activePaletteShortcut ?? String(localized: "Use Open Winnel in the menu bar; the shortcut is unavailable.", bundle: L10n.bundle))
                        Text(String(localized: "Use this shortcut to find a copy, then press Return to Copy. You can select several items to create a saved stack.", bundle: L10n.bundle))
                        if model.fixtureMode {
                            Button(practiced ? String(localized: "Examples added", bundle: L10n.bundle) : String(localized: "Add synthetic practice examples", bundle: L10n.bundle)) { model.addPracticeExamples(); practiced = true }.disabled(practiced)
                        } else {
                            Text(model.captureState == .active ? String(localized: "Capture is ready. Select and copy each practice line with Command-C:", bundle: L10n.bundle) : String(localized: "Enable capture above and allow clipboard access before copying these lines with Command-C:", bundle: L10n.bundle)).font(.callout)
                            Text(String(localized: "First practice copy\nhttps://example.com\nThird practice copy", bundle: L10n.bundle)).textSelection(.enabled).font(.system(.body, design: .monospaced))
                        }
                        Text(String(localized: "Practice uses these examples. Your existing clipboard is not imported.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                    }.padding(6)
                }
                GroupBox(String(localized: "3. Optional conveniences", bundle: L10n.bundle)) {
                    VStack(alignment: .leading, spacing: 12) {
                        if model.directPasteAvailable {
                            Toggle(String(localized: "Use direct paste in supported apps", bundle: L10n.bundle), isOn: $directPaste)
                            Text(String(localized: "Direct paste needs Accessibility permission. Winnel validates the intended app and field before sending one paste request. Secure, terminal or uncertain targets use Copy and manual Command-V.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                            if directPaste { Button(String(localized: "Open Accessibility permission request", bundle: L10n.bundle)) { model.requestAccessibility() }; Text(model.accessibilityGranted ? String(localized: "Accessibility is available.", bundle: L10n.bundle) : String(localized: "You can continue without Accessibility.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary) }
                        } else {
                            Text(String(localized: "Return copies the item you choose; then press Command-V where you want it. Direct paste will appear here once an app has been verified for it, so Winnel does not ask for Accessibility permission.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                        }
                        Divider()
                        Toggle(String(localized: "Launch Winnel at login", bundle: L10n.bundle), isOn: $launchAtLogin)
                        Toggle(String(localized: "Check for updates", bundle: L10n.bundle), isOn: $updates)
                        Text(String(localized: "Update checks are separate from capture. Core features work offline. No analytics or automatic crash uploads.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                    }.padding(6)
                }
                if model.fixtureMode { Label(String(localized: "Fixture mode uses a named test clipboard and temporary storage.", bundle: L10n.bundle), systemImage: "testtube.2").font(.callout).foregroundStyle(.secondary) }

            }.padding(32).frame(maxWidth: 660, alignment: .leading).frame(maxWidth: .infinity)
        }
        Divider()
        HStack {
            Label(String(localized: "You control what stays.", bundle: L10n.bundle), systemImage: "hand.raised")
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
            Button(String(localized: "Get started", bundle: L10n.bundle)) { finish() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }.padding(.horizontal, 32).padding(.vertical, 20).background(WinnelStyle.surface)
        }.background(WinnelStyle.canvas).frame(minWidth: 600, minHeight: 600).tint(WinnelStyle.accent)
        .onAppear { capture = model.settings.captureEnabled; model.refreshClipboardAccessStatus() }
    }
    private func benefit(_ title: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: symbol).font(.title3).foregroundStyle(WinnelStyle.accent).accessibilityHidden(true)
            Text(title).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func finish() {
        model.finishOnboarding(capture: capture, directPaste: directPaste, launchAtLogin: launchAtLogin, updates: updates)
    }
}
