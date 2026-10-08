import SwiftUI
import UniformTypeIdentifiers
import WinnelCore
import WinnelPlatform

enum SettingsSection: String, CaseIterable, Identifiable {
    case capture = "Capture", storage = "Storage", shortcuts = "Shortcuts", privacy = "Privacy", general = "General"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .capture: String(localized: "Capture", bundle: L10n.bundle)
        case .storage: String(localized: "Storage", bundle: L10n.bundle)
        case .shortcuts: String(localized: "Shortcuts", bundle: L10n.bundle)
        case .privacy: String(localized: "Privacy", bundle: L10n.bundle)
        case .general: String(localized: "General", bundle: L10n.bundle)
        }
    }
    var subtitle: String {
        switch self {
        case .capture: String(localized: "Choose when copies become history.", bundle: L10n.bundle)
        case .storage: String(localized: "Manage what stays on this Mac.", bundle: L10n.bundle)
        case .shortcuts: String(localized: "Choose how to bring your copies back.", bundle: L10n.bundle)
        case .privacy: String(localized: "Understand and control your local library.", bundle: L10n.bundle)
        case .general: String(localized: "Set your startup and update preferences.", bundle: L10n.bundle)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var section: SettingsSection
    @State private var exclusion = ""
    init(model: AppModel, initialSection: SettingsSection = .capture) {
        self.model = model
        _section = State(initialValue: initialSection)
    }
    @State private var clearing: ClearAction?
    @State private var pendingRetention: Retention?
    private enum ClearAction: String, Identifiable { case recent, all, clipboard; var id: String { rawValue } }
    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                WinnelSectionHeader(title: String(localized: "Settings", bundle: L10n.bundle), subtitle: String(localized: "Make Winnel fit your workflow.", bundle: L10n.bundle), symbol: "slider.horizontal.3")
                Picker(String(localized: "Settings category", bundle: L10n.bundle), selection: $section) {
                    ForEach(SettingsSection.allCases) { Text($0.label).tag($0) }
                }.pickerStyle(.segmented)
            }.padding(24)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if model.recoveryMessage != nil { GroupBox(String(localized: "Storage recovery", bundle: L10n.bundle)) { RecoveryView(model: model) } }
                    WinnelSectionHeader(title: section.label, subtitle: section.subtitle)
                    sectionContent
                    if model.fixtureMode { Label(String(localized: "Fixture mode: named synthetic clipboard and temporary storage.", bundle: L10n.bundle), systemImage: "testtube.2").foregroundStyle(.secondary) }
                    if !model.status.isEmpty { Text(model.status).font(.callout).foregroundStyle(.secondary) }
                }.padding(24).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
            }.id(section)
        }.background(WinnelStyle.canvas).frame(minWidth: 680, minHeight: 600).tint(WinnelStyle.accent)
        .onAppear { model.refreshClipboardAccessStatus() }
        .alert(clearTitle, isPresented: Binding(get: { clearing != nil }, set: { if !$0 { clearing = nil } })) {
            Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) { clearing = nil }
            Button(clearButton, role: .destructive) { switch clearing { case .recent: model.clearRecent(); case .all: model.deleteAllData(); case .clipboard: model.clearSystemClipboardIfUnchanged(); case nil: break }; clearing = nil }
        } message: { Text(clearMessage) }
        .alert(String(localized: "Shorten recent history?", bundle: L10n.bundle), isPresented: Binding(get: { pendingRetention != nil }, set: { if !$0 { pendingRetention = nil } })) {
            Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) { pendingRetention = nil }
            Button(String(localized: "Remove items", bundle: L10n.bundle), role: .destructive) { if let retention = pendingRetention { applyRetention(retention) }; pendingRetention = nil }
        } message: {
            if let retention = pendingRetention { let count = model.itemsRemovedByRetention(retention); Text(String(localized: "Switching to \(retention.label) removes unsaved recent items now. Items to remove: \(count). Pins and saved stacks stay.", bundle: L10n.bundle)) }
        }
    }
    @ViewBuilder private var sectionContent: some View {
        switch section {
        case .capture:
                GroupBox(String(localized: "Capture", bundle: L10n.bundle)) {
                    VStack(alignment: .leading, spacing: 12) {
                        ClipboardAccessView(model: model)
                        Toggle(String(localized: "Capture clipboard history", bundle: L10n.bundle), isOn: Binding(get: { model.state.settings.captureEnabled }, set: { if $0 { model.enableCapture() } else { model.disableCapture() } }))
                        Text(model.captureState.label).font(.callout).foregroundStyle(.secondary).accessibilityLabel(String(localized: "Capture status: \(model.captureState.label)", bundle: L10n.bundle))
                        HStack {
                            Menu(String(localized: "Pause capture", bundle: L10n.bundle)) { Button(String(localized: "15 minutes", bundle: L10n.bundle)) { model.pause(until: Date().addingTimeInterval(15 * 60)) }; Button(String(localized: "1 hour", bundle: L10n.bundle)) { model.pause(until: Date().addingTimeInterval(60 * 60)) }; Button(String(localized: "Until tomorrow", bundle: L10n.bundle)) { model.pause(until: Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: Date())) ?? Date().addingTimeInterval(86_400)) }; Button(String(localized: "Until I resume", bundle: L10n.bundle)) { model.pause(until: nil) } }
                                .fixedSize().disabled(!model.state.settings.captureEnabled || model.captureState == .disabled)
                            Button(String(localized: "Resume", bundle: L10n.bundle)) { if model.lifecycleSuspended { model.endSuspensionFromUser() } else { model.resumeCaptureFromUser() } }
                                .disabled(!model.lifecycleSuspended && (!model.state.settings.captureEnabled || model.captureState != .paused))
                        }
                        if let until = model.state.settings.pauseUntil { Text(String(localized: "Scheduled resume: \(until.formatted(date: .abbreviated, time: .shortened))", bundle: L10n.bundle)).font(.callout) }
                        Text(String(localized: "Resume starts with the current clipboard counter and does not import copies made during the pause. Capture also stops on lock, sleep and user switch.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                    }.padding(8)
                }
                GroupBox(String(localized: "App exclusions", bundle: L10n.bundle)) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(String(localized: "Copies made while an excluded app is in front are skipped. Source attribution is best effort; Pause stops all capture.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                        HStack { Button(String(localized: "Add App…", bundle: L10n.bundle), action: chooseExcludedApp); TextField(String(localized: "Or type a bundle identifier, e.g. com.example.app", bundle: L10n.bundle), text: $exclusion).textFieldStyle(.roundedBorder).onSubmit(addExclusion); Button(String(localized: "Add", bundle: L10n.bundle), action: addExclusion).disabled(exclusion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
                        ForEach(model.state.settings.excludedBundleIdentifiers.sorted(), id: \.self) { identifier in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(appName(identifier) ?? identifier)
                                    if appName(identifier) != nil { Text(identifier).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                                }
                                Spacer()
                                Button { var settings = model.state.settings; settings.excludedBundleIdentifiers.remove(identifier); model.updateSettings(settings) } label: { Image(systemName: "minus.circle") }.accessibilityLabel(String(localized: "Remove exclusion for \(appName(identifier) ?? identifier)", bundle: L10n.bundle))
                            }
                        }
                        if model.state.settings.excludedBundleIdentifiers.isEmpty { Text(String(localized: "No excluded apps.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary) }
                    }.padding(8)
                }
        case .storage:
                GroupBox(String(localized: "Retention and storage", bundle: L10n.bundle)) {
                    VStack(alignment: .leading, spacing: 12) {
                        Picker(String(localized: "Recent retention", bundle: L10n.bundle), selection: Binding(get: { model.state.settings.retention }, set: requestRetention)) { ForEach(Retention.allCases, id: \.self) { Text($0.label).tag($0) } }
                        Text(String(localized: "Up to \(model.state.settings.recentLimit) unsaved recent items. Pins and saved stacks are persistent exceptions. Removing a final saved reference keeps an item only while its actual copy time is eligible.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                        LabeledContent(String(localized: "Managed storage", bundle: L10n.bundle), value: WinnelStyle.bytes(model.usageBytes))
                        LabeledContent(String(localized: "Storage budget", bundle: L10n.bundle), value: WinnelStyle.bytes(model.state.settings.storageByteLimit))
                        LabeledContent(String(localized: "Capture limit per copy", bundle: L10n.bundle), value: String(localized: "About \(WinnelStyle.bytes(model.state.settings.captureByteLimit / 4 * 3))", bundle: L10n.bundle))
                        Text(String(localized: "All formats of one copy count together, measured after encoding (\(WinnelStyle.bytes(model.state.settings.captureByteLimit))). An app that offers the same content in several formats uses more of the limit.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                        Text(String(localized: "Saved content is never silently evicted. If it fills the budget, capture pauses so you can manage it.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                    }.padding(8)
                }
                GroupBox(String(localized: "Clear controls", bundle: L10n.bundle)) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack { Button(String(localized: "Clear Recent…", bundle: L10n.bundle)) { clearing = .recent }; Button(String(localized: "Delete All Data…", bundle: L10n.bundle), role: .destructive) { clearing = .all }; Button(String(localized: "Clear System Clipboard…", bundle: L10n.bundle)) { model.requestClearSystemClipboardApproval(); clearing = .clipboard } }
                        Text(String(localized: "History deletion removes active app-managed content and caches. It does not erase the system clipboard, exports, backups, snapshots or original files. No forensic erasure guarantee is made.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                    }.padding(8)
                }
        case .shortcuts:
                GroupBox(String(localized: "Copy and paste", bundle: L10n.bundle)) {
                    VStack(alignment: .leading, spacing: 12) {
                        if model.directPasteAvailable {
                            Picker(String(localized: "Return action", bundle: L10n.bundle), selection: setting(\.defaultAction)) { Text(String(localized: "Copy", bundle: L10n.bundle)).tag(ItemAction.copy); Text(String(localized: "Paste", bundle: L10n.bundle)).tag(ItemAction.paste) }
                            Toggle(String(localized: "Enable direct paste in compatible apps", bundle: L10n.bundle), isOn: setting(\.directPasteEnabled))
                            HStack { Text(model.accessibilityGranted ? String(localized: "Accessibility available", bundle: L10n.bundle) : String(localized: "Accessibility unavailable — Copy still works", bundle: L10n.bundle)).font(.callout); Spacer(); Button(String(localized: "Accessibility settings…", bundle: L10n.bundle)) { model.requestAccessibility() } }
                            Text(String(localized: "Winnel revalidates the app, process, window and focused control. Secure fields, terminals and uncertain targets use manual Copy. Queue Next validates your current target each time and sends no Tab or Return. Ordinary Command-V is unchanged.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                        } else {
                            LabeledContent(String(localized: "Return action", bundle: L10n.bundle), value: String(localized: "Copy", bundle: L10n.bundle))
                            Text(String(localized: "Direct paste is not available yet: no app has been verified for it. Return copies the selected item; then press Command-V where you want it. Winnel does not ask for Accessibility permission until direct paste can work.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                        }
                    }.padding(8)
                }
                GroupBox(String(localized: "Keyboard shortcuts", bundle: L10n.bundle)) { VStack(alignment: .leading, spacing: 12) { ShortcutSettingsView(model: model); Button(String(localized: "Test shortcuts", bundle: L10n.bundle)) { model.testShortcuts() } }.padding(8) }
        case .privacy:
                GroupBox(String(localized: "Privacy", bundle: L10n.bundle)) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(String(localized: "Your library stays on this Mac. Winnel has no account, cloud sync, analytics, AI or automatic crash uploads. Captured payloads, paths, stack names, metadata, search indexes and previews are encrypted at rest with a Keychain key.", bundle: L10n.bundle))
                        Text(String(localized: "Copy and Paste deliberately replace the system clipboard. Other local apps can observe it. Winnel does not restore an older clipboard later, scrape source pages, fetch remote previews or read arbitrary referenced files. File exports contain references only.", bundle: L10n.bundle))
                        Text(String(localized: "Copies that macOS marks as arriving through Universal Clipboard from your iPhone, iPad or another Mac are not recorded. Winnel asks macOS to keep items it copies for you on this Mac rather than offering them to your other devices.", bundle: L10n.bundle))
                        Text(String(localized: "Unavailable keys or storage failures pause affected work. Winnel never silently stores plaintext or replaces an existing key or library.", bundle: L10n.bundle))
                    }.font(.callout).padding(8)
                }
        case .general:
                GroupBox(String(localized: "Startup and updates", bundle: L10n.bundle)) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(String(localized: "Launch at login", bundle: L10n.bundle), isOn: setting(\.launchAtLogin))
                        Toggle(String(localized: "Check for updates", bundle: L10n.bundle), isOn: setting(\.updateChecksEnabled))
                        Button(String(localized: "Check now", bundle: L10n.bundle)) { model.checkForUpdates() }
                        Text(String(localized: "Both choices are off initially. Core features work offline. Update availability and network behavior are documented before public beta.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                    }.padding(8)
                }
        }
    }
    private func setting<Value>(_ keyPath: WritableKeyPath<WinnelCore.Settings, Value>) -> Binding<Value> { Binding(get: { model.state.settings[keyPath: keyPath] }, set: { value in var settings = model.state.settings; settings[keyPath: keyPath] = value; model.updateSettings(settings) }) }
    private func requestRetention(_ retention: Retention) {
        guard retention != model.state.settings.retention else { return }
        if model.itemsRemovedByRetention(retention) > 0 { pendingRetention = retention } else { applyRetention(retention) }
    }
    private func applyRetention(_ retention: Retention) { var settings = model.state.settings; settings.retention = retention; model.updateSettings(settings) }
    private func appName(_ identifier: String) -> String? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier).map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
    }
    private func chooseExcludedApp() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.application]; panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true); panel.prompt = String(localized: "Exclude", bundle: L10n.bundle); panel.message = String(localized: "Choose apps whose copies Winnel should skip.", bundle: L10n.bundle)
        guard panel.runModal() == .OK else { return }
        let identifiers = panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
        guard !identifiers.isEmpty else { model.status = String(localized: "That app has no bundle identifier to exclude.", bundle: L10n.bundle); return }
        var settings = model.state.settings; settings.excludedBundleIdentifiers.formUnion(identifiers); model.updateSettings(settings)
    }
    private func addExclusion() { let identifier = exclusion.trimmingCharacters(in: .whitespacesAndNewlines); guard !identifier.isEmpty else { return }; var settings = model.state.settings; settings.excludedBundleIdentifiers.insert(identifier); model.updateSettings(settings); exclusion = "" }
    private var clearTitle: String { switch clearing { case .recent: String(localized: "Clear Recent?", bundle: L10n.bundle); case .all: String(localized: "Delete all Winnel data?", bundle: L10n.bundle); case .clipboard: String(localized: "Clear the current system clipboard?", bundle: L10n.bundle); case nil: "" } }
    private var clearButton: String { switch clearing { case .recent: String(localized: "Clear Recent", bundle: L10n.bundle); case .all: String(localized: "Delete All Data", bundle: L10n.bundle); case .clipboard: String(localized: "Clear clipboard", bundle: L10n.bundle); case nil: "" } }
    private var clearMessage: String { switch clearing { case .recent: String(localized: "Clear the recent view and release unsaved content. Pins and saved stacks remain intact.", bundle: L10n.bundle); case .all: String(localized: "Delete all items, stacks, indexes, previews and pending queues from Winnel. Settings may remain. Exports, backups, original files and the system clipboard remain.", bundle: L10n.bundle); case .clipboard: String(localized: "Clear only the clipboard version present when you opened this confirmation. A newer copy will remain untouched.", bundle: L10n.bundle); case nil: "" } }
}


/// Reading permission status never requests access; only these explicit buttons can act.
struct ClipboardAccessView: View {
    @ObservedObject var model: AppModel
    var compact = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch model.clipboardAccessStatus {
            case .allowed:
                if !compact { Label(String(localized: "Clipboard access available", bundle: L10n.bundle), systemImage: "checkmark.shield").font(.callout) }
            case .required:
                Label(String(localized: "Clipboard access needs your permission", bundle: L10n.bundle), systemImage: "hand.raised").font(.headline)
                Text(String(localized: "macOS requires a separate clipboard choice. Capture stays paused until access is available; Winnel does not import copies made while paused.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                Button(String(localized: "Request clipboard access", bundle: L10n.bundle)) { model.requestClipboardAccess() }
            case .denied:
                Label(String(localized: "Clipboard access denied — capture paused", bundle: L10n.bundle), systemImage: "hand.raised.slash").font(.headline)
                Text(String(localized: "Review Winnel’s clipboard permission in System Settings if you want to capture new copies. Existing saved content remains available. Winnel cannot grant permission for you.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button(String(localized: "Open System Settings", bundle: L10n.bundle)) {
                        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") { NSWorkspace.shared.open(url) }
                    }
                    Button(String(localized: "Recheck access", bundle: L10n.bundle)) { model.refreshClipboardAccessStatus() }
                }
            }
        }.accessibilityElement(children: .contain).accessibilityLabel(String(localized: "Clipboard permission", bundle: L10n.bundle))
    }
}
