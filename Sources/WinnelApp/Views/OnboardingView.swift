import SwiftUI
import WinnelCore

/// First run in three short steps, after Apple's "Welcome to…" sheets: what Winnel is, an
/// explicit choice to capture (with practice copies), then the shortcut and optional settings.
/// Login and update choices are separate and start off.
struct OnboardingView: View {
    @ObservedObject var model: AppModel
    @State private var step: Int
    @State private var capture = false
    @State private var directPaste = false
    @State private var launchAtLogin = false
    @State private var updates = false
    @State private var practiced = false
    @State private var practiceSessionStartedAt = Date()
    @State private var shortcutFeedback = ""
    @State private var feedbackFromModelError: String?
    init(model: AppModel, initialStep: Int = 0) {
        self.model = model
        _step = State(initialValue: initialStep)
    }
    var body: some View {
        Group {
            if model.isLibraryLocked {
                LockedLibraryView(model: model)
                    .frame(minWidth: 540, minHeight: 600)
            } else {
                onboardingContent
            }
        }
    }

    private var onboardingContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                Group {
                    switch step {
                    case 0: welcome
                    case 1: captureStep
                    default: shortcutStep
                    }
                }.padding(.horizontal, 44).padding(.top, 40).padding(.bottom, 20).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    ForEach(0..<3) { index in Circle().fill(index == step ? WinnelStyle.accent : Color.secondary.opacity(0.3)).frame(width: 7, height: 7) }
                }.accessibilityElement().accessibilityLabel(String(localized: "Step \(step + 1) of 3", bundle: L10n.bundle))
                Spacer()
                if step > 0 { Button(String(localized: "Back", bundle: L10n.bundle)) { step -= 1 }.controlSize(.large) }
                Button(step == 2 ? String(localized: "Get Started", bundle: L10n.bundle) : String(localized: "Continue", bundle: L10n.bundle)) {
                    if step == 2 { finish() } else { step += 1 }
                }.buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
            }.padding(.horizontal, 44).padding(.vertical, 22)
        }
        .frame(minWidth: 540, minHeight: 600)
        .tint(WinnelStyle.accent)
        .onAppear {
            capture = model.settings.captureEnabled
            directPaste = model.settings.directPasteEnabled
            launchAtLogin = model.settings.launchAtLogin
            updates = model.settings.updateChecksEnabled
            practiceSessionStartedAt = Date()
            model.refreshClipboardAccessStatus()
        }
        .onChange(of: model.state.settings.captureEnabled) { _, enabled in capture = enabled }
        .onChange(of: model.state.settings.directPasteEnabled) { _, enabled in directPaste = enabled }
        .onChange(of: model.state.settings.launchAtLogin) { _, enabled in launchAtLogin = enabled }
        .onChange(of: model.state.settings.updateChecksEnabled) { _, enabled in updates = enabled }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 22) {
            Image(systemName: "square.stack.3d.up.fill").font(.system(size: 34, weight: .medium)).foregroundStyle(.white)
                .frame(width: 72, height: 72)
                .background(LinearGradient(colors: [Color(red: 0.23, green: 0.53, blue: 0.97), Color(red: 0.04, green: 0.32, blue: 0.82)], startPoint: .top, endPoint: .bottom), in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                .accessibilityHidden(true)
            Text(String(localized: "Welcome to Winnel", bundle: L10n.bundle)).font(.system(size: 30, weight: .bold)).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 18) {
                feature(String(localized: "Find anything you copied", bundle: L10n.bundle), String(localized: "Search your recent copies and bring any of them back in a keystroke.", bundle: L10n.bundle), symbol: "clock.arrow.circlepath", tint: .blue)
                feature(String(localized: "Keep what matters in stacks", bundle: L10n.bundle), String(localized: "Collect related text, links and images in order, then paste them one after another.", bundle: L10n.bundle), symbol: "square.stack", tint: .purple)
                feature(String(localized: "Private by design", bundle: L10n.bundle), String(localized: "Everything stays on this Mac, encrypted. No account, no cloud, nothing sent anywhere.", bundle: L10n.bundle), symbol: "lock", tint: .green)
            }
            Text(String(localized: "Recent copies are removed after 24 hours or 200 unsaved items. Pins and saved stacks stay until you remove them.", bundle: L10n.bundle))
                .font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.fixtureMode { Label(String(localized: "Fixture mode uses a named test clipboard and temporary storage.", bundle: L10n.bundle), systemImage: "testtube.2").font(.system(size: 12)).foregroundStyle(.secondary) }
        }
    }

    private var captureStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            Toggle(isOn: Binding(get: { capture }, set: { enabled in
                capture = enabled
                if enabled { model.enableCapture() } else { model.disableCapture() }
            })) { Text(String(localized: "Turn on clipboard history", bundle: L10n.bundle)) }
                .toggleStyle(.switch).controlSize(.large).labelsHidden()
                .accessibilityLabel(String(localized: "Turn on clipboard history", bundle: L10n.bundle))
            Text(String(localized: "Turn on clipboard history?", bundle: L10n.bundle)).font(.system(size: 30, weight: .bold)).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 14) {
                promise(String(localized: "Starts from now", bundle: L10n.bundle), String(localized: "Nothing you copied before is imported.", bundle: L10n.bundle))
                promise(String(localized: "Forgets by default", bundle: L10n.bundle), String(localized: "Recent copies are removed after 24 hours unless you pin them or save them to a stack.", bundle: L10n.bundle))
                promise(String(localized: "You stay in control", bundle: L10n.bundle), String(localized: "Pause any time from the menu bar. Ignore apps like your password manager in Settings. Winnel can’t promise to detect every secret.", bundle: L10n.bundle))
            }
            ClipboardAccessView(model: model)
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "Try three examples", bundle: L10n.bundle)).font(.system(size: 13, weight: .semibold))
                if model.fixtureMode {
                    Button(practiced ? String(localized: "Examples added", bundle: L10n.bundle) : String(localized: "Add synthetic practice examples", bundle: L10n.bundle)) { model.addPracticeExamples(); practiced = true }.disabled(practiced)
                } else {
                    Text(model.captureState == .active ? String(localized: "Capture is ready. Select and copy each practice line with Command-C:", bundle: L10n.bundle) : String(localized: "Turn on capture and allow clipboard access before copying these lines with Command-C:", bundle: L10n.bundle))
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    let practiceLines = [
                        String(localized: "First practice copy", bundle: L10n.bundle),
                        "https://example.com",
                        String(localized: "Third practice copy", bundle: L10n.bundle)
                    ]
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(practiceLines, id: \.self) { line in
                            let captured = model.state.items.contains {
                                $0.copiedAt >= practiceSessionStartedAt &&
                                ($0.textPreview.trimmingCharacters(in: .whitespacesAndNewlines) == line
                                    || $0.searchText.trimmingCharacters(in: .whitespacesAndNewlines) == line)
                            }
                            HStack(spacing: 8) {
                                Image(systemName: captured ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(captured ? Color.green : Color.secondary)
                                    .accessibilityHidden(true)
                                Text(line)
                                    .textSelection(.enabled)
                                    .font(.system(size: 12, design: .monospaced))
                                Spacer(minLength: 4)
                                if captured {
                                    Text(String(localized: "Captured", bundle: L10n.bundle))
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(.green)
                                }
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel(captured ? String(localized: "\(line), captured", bundle: L10n.bundle) : String(localized: "\(line), not yet copied", bundle: L10n.bundle))
                        }
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(WinnelStyle.paper, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                Text(String(localized: "Practice uses these examples. Your existing clipboard is not imported.", bundle: L10n.bundle)).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    private var shortcutStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let spec = model.activePaletteSpec {
                HStack(spacing: 8) {
                    ForEach(Array(spec.keycapTokens.enumerated()), id: \.offset) { _, key in
                        Text(key).font(.system(size: 18, weight: .medium)).padding(.horizontal, 14).frame(minWidth: 52, minHeight: 52)
                            .background(WinnelStyle.paper, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(WinnelStyle.paperEdge))
                            .shadow(color: .black.opacity(0.12), radius: 0, y: 2)
                    }
                }.accessibilityElement().accessibilityLabel(spec.displayName)
            }
            Text(String(localized: "Open Winnel from anywhere", bundle: L10n.bundle)).font(.system(size: 30, weight: .bold)).accessibilityAddTraits(.isHeader)
            Text(model.activePaletteSpec == nil
                 ? String(localized: "The shortcut is unavailable right now. Use Open Winnel in the menu bar, or choose another shortcut below.", bundle: L10n.bundle)
                 : String(localized: "Press the shortcut in any app. Type a few words, press Return to copy, then paste with Command-V as usual. Winnel never changes how Command-V works.", bundle: L10n.bundle))
                .font(.system(size: 14)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(ShortcutSpec.openPresets.prefix(3), id: \.self) { preset in
                        let taken = model.systemHotKeys.contains(preset)
                        let selected = model.activePaletteSpec == preset
                        Button(preset.symbolDisplayName) {
                            if model.applyOpenShortcut(preset) {
                                shortcutFeedback = ""
                                feedbackFromModelError = nil
                            } else {
                                shortcutFeedback = model.status
                                feedbackFromModelError = model.lastShortcutErrorMessage == model.status ? model.status : nil
                            }
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .tint(selected ? WinnelStyle.accent : nil)
                        .disabled(taken || !model.shortcutEditsAllowed)
                        .accessibilityLabel(preset.displayName)
                        .accessibilityHint(taken
                                           ? String(localized: "Unavailable because this shortcut is used by macOS.", bundle: L10n.bundle)
                                           : String(localized: "Use \(preset.displayName) to open Winnel.", bundle: L10n.bundle))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                    Spacer(minLength: 4)
                    Button(String(localized: "Customize…", bundle: L10n.bundle)) {
                        model.onShowShortcutsSettings?()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderless)
                    .disabled(model.editsLocked)
                }
                if let advisory = model.activePaletteSpec?.advisoryNote {
                    Text(advisory).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                if let displayedFeedback = model.shortcutValidationMessage ?? (shortcutFeedback.isEmpty ? nil : shortcutFeedback) {
                    Text(displayedFeedback).font(.system(size: 11)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            .onAppear { model.refreshSystemHotKeys() }
            .onChange(of: model.savedPaletteShortcut) { _, _ in
                shortcutFeedback = ""
                feedbackFromModelError = nil
            }
            .onChange(of: model.lastShortcutErrorMessage) { _, latest in
                if let tracked = feedbackFromModelError, shortcutFeedback == tracked, latest != tracked {
                    shortcutFeedback = ""
                    feedbackFromModelError = nil
                }
            }
            .onChange(of: model.recoveryMessage) { _, msg in
                if msg != nil {
                    shortcutFeedback = ""
                    feedbackFromModelError = nil
                }
            }
            // Natural height, so larger text never clips a choice.
            VStack(alignment: .leading, spacing: 12) {
                if model.directPasteAvailable {
                    switchRow(String(localized: "Use direct paste in supported apps", bundle: L10n.bundle), isOn: $directPaste)
                    Text(String(localized: "Direct paste needs Accessibility permission. Winnel validates the intended app and field before sending one paste request. Secure, terminal or uncertain targets use Copy and manual Command-V.", bundle: L10n.bundle))
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if directPaste { Button(String(localized: "Open Accessibility permission request", bundle: L10n.bundle)) { model.requestAccessibility() } }
                    Divider()
                }
                switchRow(String(localized: "Launch Winnel at login", bundle: L10n.bundle), isOn: $launchAtLogin)
                switchRow(String(localized: "Check for updates automatically", bundle: L10n.bundle), isOn: $updates)
                Text(String(localized: "Both start off and are separate from capture. Core features work offline. No analytics or automatic crash uploads.", bundle: L10n.bundle))
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(WinnelStyle.paper, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(WinnelStyle.paperEdge, lineWidth: 0.5))
        }
    }

    /// Label leading, switch trailing, as in System Settings.
    private func switchRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title).font(.system(size: 13)).accessibilityHidden(true)
            Spacer(minLength: 12)
            Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.switch)
        }
    }
    private func feature(_ title: String, _ body: String, symbol: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.system(size: 18, weight: .medium)).foregroundStyle(tint)
                .frame(width: 36, height: 36).background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 10, style: .continuous)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .bold))
                Text(body).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.accessibilityElement(children: .combine)
    }
    private func promise(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 14, weight: .bold))
            Text(body).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }
    private func finish() {
        // Passing nil for capture preserves the latest FIFO capture choice from Step 2, Settings, or the menu bar.
        model.finishOnboarding(capture: nil, directPaste: directPaste, launchAtLogin: launchAtLogin, updates: updates)
    }
}
