import SwiftUI
import UniformTypeIdentifiers
import WinnelCore
import WinnelPlatform

enum SettingsSection: String, CaseIterable, Identifiable {
    case general = "General", capture = "Capture", shortcuts = "Shortcuts", storage = "Storage", privacy = "Privacy"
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
    var symbol: String {
        switch self { case .general: "gearshape"; case .capture: "record.circle"; case .shortcuts: "command"; case .storage: "internaldrive"; case .privacy: "hand.raised" }
    }
}

/// Draft form state for creating a Smart Auto-Stack rule in Settings.
/// Never silently redirects a deleted target stack to another stack: deleting the chosen stack
/// clears `targetStackID` to `nil`, sets `targetDeletedNotice = true`, and disables submission
/// until the user explicitly chooses a live stack.
struct AutoStackRuleDraftState: Equatable {
    var name: String = ""
    var targetStackID: UUID? = nil
    var kind: ClipKind? = nil
    var bundleID: String = ""
    var hostSuffix: String = ""
    var textContains: String = ""
    var tags: String = ""
    var targetDeletedNotice: Bool = false

    mutating func reconcileLiveStacks(_ liveStackIDs: [UUID]) {
        if let selected = targetStackID, !liveStackIDs.contains(selected) {
            targetStackID = nil
            targetDeletedNotice = true
        }
    }

    func resolvedTargetStackID(in liveStackIDs: [UUID]) -> UUID? {
        guard let selected = targetStackID, liveStackIDs.contains(selected) else { return nil }
        return selected
    }

    func canSubmit(liveStackIDs: [UUID], isSubmissionPending: Bool) -> Bool {
        !isSubmissionPending
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && resolvedTargetStackID(in: liveStackIDs) != nil
    }

    mutating func reset() {
        name = ""
        targetStackID = nil
        kind = nil
        bundleID = ""
        hostSuffix = ""
        textContains = ""
        tags = ""
        targetDeletedNotice = false
    }
}

/// One Settings tab: a native grouped form. The window hosts one per toolbar tab.
struct SettingsView: View {
    @ObservedObject var model: AppModel
    let section: SettingsSection
    @State private var exclusion = ""
    @State private var directPasteAllowEntry = ""
    @State private var directPasteDenyEntry = ""
    @State private var customRuleName = ""
    @State private var customRulePattern = ""
    @State private var revealCustomRulePatterns = false
    @State private var secretTestInput = ""
    @State private var autoRuleDraft = AutoStackRuleDraftState()
    @State private var autoRuleDraftRevision: UInt64 = 0
    @State private var pendingAutoRuleSubmissionID: UUID? = nil
    @State private var clearing: ClearAction?
    @State private var pendingClearWindow: ClearRecentWindow?
    @State private var pendingRetention: Retention?
    @State private var pendingRecentLimit: Int?
    private enum ClearAction: String, Identifiable { case recent, all, clipboard; var id: String { rawValue } }
    private static let captureLimitChoices: [Int] = [1 * 1024 * 1024, 5 * 1024 * 1024, 10 * 1024 * 1024, 20 * 1024 * 1024]
    private static let alwaysSuggestedPrivacyApps: [(id: String, name: String)] = [
        ("com.apple.Passwords", "Passwords"),
        ("com.apple.keychainaccess", "Keychain Access")
    ]
    private static let optionalInstalledPrivacyApps: [(id: String, name: String)] = [
        ("com.1password.1password", "1Password"),
        ("com.agilebits.onepassword7", "1Password 7"),
        ("com.bitwarden.desktop", "Bitwarden"),
        ("org.keepassxc.keepassxc", "KeePassXC"),
        ("ch.protonmail.pass", "Proton Pass"),
        ("com.dashlane.Dashlane", "Dashlane"),
        ("com.strongboxsafe.mac", "Strongbox"),
        ("in.sinew.Enpass-Desktop", "Enpass")
    ]
    private var suggestedPrivacyApps: [(id: String, name: String)] {
        let installedOptional = Self.optionalInstalledPrivacyApps.filter {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.id) != nil
        }
        return Self.alwaysSuggestedPrivacyApps + installedOptional
    }
    init(model: AppModel, initialSection: SettingsSection = .capture) {
        self.model = model
        section = initialSection
    }
    var body: some View {
        Group {
            if model.isHardRecovery {
                ScrollView {
                    RecoveryView(model: model)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minWidth: 580, idealWidth: 640, minHeight: 480, idealHeight: 580)
            } else if model.isLibraryLocked {
                LockedLibraryView(model: model)
                    .frame(minWidth: 580, idealWidth: 640, minHeight: 480, idealHeight: 580)
            } else {
                settingsForm
            }
        }
        .onChange(of: model.editorInvalidationGeneration) { _, _ in
            resetAutoRuleDraft()
        }
        .onAppear {
            autoRuleDraft.reconcileLiveStacks(model.state.stacks.map(\.id))
        }
        .onChange(of: model.state.stacks.map(\.id)) { _, updatedIDs in
            autoRuleDraft.reconcileLiveStacks(updatedIDs)
        }
    }
    private var settingsForm: some View {
        Form {
            if model.recoveryMessage != nil {
                Section { RecoveryView(model: model, isPrimarySurface: false, embedded: true) } header: { Text(String(localized: "Storage recovery", bundle: L10n.bundle)) }
            }
            Group { sectionContent }
                // An unreadable library locks edits; a full one stays editable so space can be freed.
                .disabled(model.editsLocked)
            if model.fixtureMode || !model.status.isEmpty {
                Section {
                    if model.fixtureMode { Label(String(localized: "Fixture mode: named synthetic clipboard and temporary storage.", bundle: L10n.bundle), systemImage: "testtube.2").foregroundStyle(.secondary) }
                    if !model.status.isEmpty { Text(model.status).foregroundStyle(.secondary) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 580, idealWidth: 640, minHeight: 480, idealHeight: 580)
        .tint(WinnelStyle.accent)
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
        .alert(String(localized: "Lower recent history limit?", bundle: L10n.bundle), isPresented: Binding(get: { pendingRecentLimit != nil }, set: { if !$0 { pendingRecentLimit = nil } })) {
            Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) { pendingRecentLimit = nil }
            Button(String(localized: "Remove items", bundle: L10n.bundle), role: .destructive) { if let limit = pendingRecentLimit { applyRecentLimit(limit) }; pendingRecentLimit = nil }
        } message: {
            if let limit = pendingRecentLimit { let count = model.itemsRemovedByRecentLimit(limit); Text(String(localized: "Lowering the recent limit to \(limit) removes unsaved recent items now. Items to remove: \(count). Pins and saved stacks stay.", bundle: L10n.bundle)) }
        }
        .alert(pendingClearWindow?.title ?? String(localized: "Clear recent copies?", bundle: L10n.bundle), isPresented: Binding(get: { pendingClearWindow != nil }, set: { if !$0 { pendingClearWindow = nil } })) {
            Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) { pendingClearWindow = nil }
            Button(String(localized: "Clear", bundle: L10n.bundle), role: .destructive) { if let window = pendingClearWindow { model.clearRecent(window) }; pendingClearWindow = nil }
        } message: {
            if let window = pendingClearWindow {
                let removed = model.itemsRemovedByClearRecent(window)
                Text(String(localized: "Matching items leave the History view; unsaved copies are deleted now (items to remove: \(removed)). Pins, saved stacks and any newer copy remain.", bundle: L10n.bundle))
            }
        }
    }
    @ViewBuilder private var sectionContent: some View {
        switch section {
        case .capture:
            Section {
                if model.clipboardAccessStatus != .allowed { ClipboardAccessView(model: model) }
                Toggle(isOn: Binding(get: { model.state.settings.captureEnabled }, set: { if $0 { model.enableCapture() } else { model.disableCapture() } })) {
                    Text(String(localized: "Save what you copy", bundle: L10n.bundle))
                    Text(String(localized: "Winnel keeps a private, encrypted history on this Mac.", bundle: L10n.bundle))
                }
                LabeledContent(String(localized: "Status", bundle: L10n.bundle)) {
                    HStack(spacing: 10) {
                        HStack(spacing: 6) {
                            CaptureStatusIndicator(captureState: model.captureState)
                            Text(model.captureState.label)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(String(localized: "Capture status: \(model.captureState.label)", bundle: L10n.bundle))
                        if model.lifecycleSuspended || model.captureState == .paused {
                            Button(String(localized: "Resume", bundle: L10n.bundle)) { if model.lifecycleSuspended { model.endSuspensionFromUser() } else { model.resumeCaptureFromUser() } }
                        } else {
                            Menu(String(localized: "Pause", bundle: L10n.bundle)) {
                                Button(String(localized: "For 15 minutes", bundle: L10n.bundle)) { model.pause(until: Date().addingTimeInterval(15 * 60)) }
                                Button(String(localized: "For 1 hour", bundle: L10n.bundle)) { model.pause(until: Date().addingTimeInterval(60 * 60)) }
                                Button(String(localized: "Until tomorrow", bundle: L10n.bundle)) { model.pause(until: Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: Date())) ?? Date().addingTimeInterval(86_400)) }
                                Button(String(localized: "Until I resume", bundle: L10n.bundle)) { model.pause(until: nil) }
                            }.fixedSize().disabled(!model.state.settings.captureEnabled || model.captureState == .disabled)
                        }
                    }
                }
                if let until = model.state.settings.pauseUntil { LabeledContent(String(localized: "Scheduled resume", bundle: L10n.bundle), value: until.formatted(date: .abbreviated, time: .shortened)) }
            } footer: {
                Text(String(localized: "Resume starts with the current clipboard counter and does not import copies made during the pause. Capture also stops on lock, sleep and user switch.", bundle: L10n.bundle))
            }
            Section {
                ForEach(model.state.settings.excludedBundleIdentifiers.sorted(), id: \.self) { identifier in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(appName(identifier) ?? identifier)
                            if appName(identifier) != nil { Text(identifier).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                        }
                        Spacer()
                        Button { model.updateSettings { $0.excludedBundleIdentifiers.remove(identifier) } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).accessibilityLabel(String(localized: "Remove exclusion for \(appName(identifier) ?? identifier)", bundle: L10n.bundle))
                    }
                }
                if model.state.settings.excludedBundleIdentifiers.isEmpty { Text(String(localized: "No excluded apps.", bundle: L10n.bundle)).foregroundStyle(.secondary) }
                HStack {
                    Button(String(localized: "Add App…", bundle: L10n.bundle), action: chooseExcludedApp)
                    TextField(String(localized: "Or type a bundle identifier, e.g. com.example.app", bundle: L10n.bundle), text: $exclusion)
                        .labelsHidden()
                        .accessibilityLabel(String(localized: "Excluded app bundle identifier", bundle: L10n.bundle))
                        .onSubmit(addExclusion)
                    Button(String(localized: "Add", bundle: L10n.bundle), action: addExclusion).disabled(exclusion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                let missingSuggested = suggestedPrivacyApps.filter { !model.state.settings.excludedBundleIdentifiers.contains($0.id) }
                if !missingSuggested.isEmpty {
                    HStack(spacing: 8) {
                        Text(String(localized: "Quick exclude:", bundle: L10n.bundle)).font(.caption).foregroundStyle(.secondary)
                        ForEach(missingSuggested, id: \.id) { suggested in
                            Button(suggested.name) {
                                model.updateSettings { $0.excludedBundleIdentifiers.insert(suggested.id) }
                            }.controlSize(.small)
                        }
                    }
                }
            } header: {
                Text(String(localized: "Ignore copies from", bundle: L10n.bundle))
            } footer: {
                Text(String(localized: "Copies made while an excluded app is in front are skipped. Winnel also skips copies apps mark as private or temporary, and copies from your other devices. It can’t promise to catch every secret.", bundle: L10n.bundle))
            }
            Section {
                Toggle(String(localized: "Text and rich text", bundle: L10n.bundle), isOn: captureKindBinding([.text, .richText]))
                Toggle(String(localized: "Links", bundle: L10n.bundle), isOn: captureKindBinding([.url]))
                Toggle(String(localized: "Images", bundle: L10n.bundle), isOn: captureKindBinding([.image]))
                Toggle(String(localized: "File references", bundle: L10n.bundle), isOn: captureKindBinding([.files]))
                Picker(String(localized: "Maximum size per copy", bundle: L10n.bundle), selection: Binding(
                    get: { Self.captureLimitChoices.contains(model.state.settings.captureByteLimit) ? model.state.settings.captureByteLimit : CapturePolicy.maxByteLimit },
                    set: { limit in model.updateSettings { $0.captureByteLimit = min(max(1, limit), CapturePolicy.maxByteLimit) } }
                )) {
                    ForEach(Self.captureLimitChoices, id: \.self) { limit in
                        Text(WinnelStyle.bytes(limit)).tag(limit)
                    }
                }
            } header: {
                Text(String(localized: "Capture rules", bundle: L10n.bundle))
            } footer: {
                Text(String(localized: "Disabled content types are never requested from the clipboard or saved. Lowering the per-copy size limit applies only to new copies; existing saved items can still be copied.", bundle: L10n.bundle))
            }
            Section {
                Toggle(isOn: Binding(
                    get: { model.state.settings.effectiveAllowAutoStackInRAMOnly },
                    set: { allow in model.updateSettings { $0.allowAutoStackInRAMOnly = allow ? true : nil } }
                )) {
                    Text(String(localized: "Allow auto-stack rules in RAM-only mode", bundle: L10n.bundle))
                    Text(String(localized: "Off by default. When enabled in RAM-only mode, copies matching a rule are saved encrypted into their target stack.", bundle: L10n.bundle))
                }
                let autoRules = model.state.settings.effectiveAutoStackRules
                if !autoRules.isEmpty {
                    ForEach(Array(autoRules.enumerated()), id: \.element.id) { index, rule in
                        HStack(spacing: 8) {
                            let safeRuleName = WinnelStyle.displayText(rule.name)
                            Toggle("", isOn: Binding(
                                get: { rule.isEnabled },
                                set: { model.toggleAutoStackRule(rule.id, enabled: $0) }
                            ))
                            .labelsHidden()
                            .accessibilityLabel(String(localized: "Enable auto-stack rule \(safeRuleName)", bundle: L10n.bundle))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(safeRuleName).font(.callout.weight(.medium))
                                Text(autoRuleSummary(rule))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Spacer()
                            Button { model.moveAutoStackRule(rule.id, by: -1) } label: { Image(systemName: "arrow.up") }
                                .buttonStyle(.borderless)
                                .disabled(index == 0)
                                .accessibilityLabel(String(localized: "Move \(safeRuleName) up", bundle: L10n.bundle))
                            Button { model.moveAutoStackRule(rule.id, by: 1) } label: { Image(systemName: "arrow.down") }
                                .buttonStyle(.borderless)
                                .disabled(index == autoRules.count - 1)
                                .accessibilityLabel(String(localized: "Move \(safeRuleName) down", bundle: L10n.bundle))
                            Button { model.deleteAutoStackRule(rule.id) } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(String(localized: "Remove auto-stack rule \(safeRuleName)", bundle: L10n.bundle))
                        }
                    }
                } else {
                    Text(String(localized: "No smart auto-stack rules configured.", bundle: L10n.bundle))
                        .foregroundStyle(.secondary)
                }
                if model.state.stacks.isEmpty {
                    Text(String(localized: "Create a saved stack first to route matching copies automatically.", bundle: L10n.bundle))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    let liveStackIDs = model.state.stacks.map(\.id)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            TextField(String(localized: "Rule name", bundle: L10n.bundle), text: $autoRuleDraft.name)
                            Picker(String(localized: "Target stack", bundle: L10n.bundle), selection: $autoRuleDraft.targetStackID) {
                                Text(String(localized: "Choose a stack…", bundle: L10n.bundle)).tag(Optional<UUID>.none)
                                ForEach(model.state.stacks) { stack in
                                    Text(WinnelStyle.displayText(stack.name)).tag(Optional(stack.id))
                                }
                            }
                            .frame(maxWidth: 180)
                        }
                        if autoRuleDraft.targetDeletedNotice {
                            Text(String(localized: "The previously selected stack was deleted. Choose another stack before adding this rule.", bundle: L10n.bundle))
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        HStack(spacing: 8) {
                            Picker(String(localized: "Type", bundle: L10n.bundle), selection: $autoRuleDraft.kind) {
                                Text(String(localized: "Any type", bundle: L10n.bundle)).tag(Optional<ClipKind>.none)
                                ForEach(ClipKind.allCases, id: \.self) { kind in
                                    Text(kind.label).tag(Optional(kind))
                                }
                            }
                            .frame(maxWidth: 150)
                            TextField(String(localized: "Source bundle ID (optional)", bundle: L10n.bundle), text: $autoRuleDraft.bundleID)
                        }
                        HStack(spacing: 8) {
                            TextField(String(localized: "URL domain suffix, e.g. github.com", bundle: L10n.bundle), text: $autoRuleDraft.hostSuffix)
                            TextField(String(localized: "Contains text (optional)", bundle: L10n.bundle), text: $autoRuleDraft.textContains)
                        }
                        HStack(spacing: 8) {
                            TextField(String(localized: "Auto-tags (comma-separated, up to 4)", bundle: L10n.bundle), text: $autoRuleDraft.tags)
                            Button(String(localized: "Add Auto-Stack Rule", bundle: L10n.bundle)) {
                                addAutoStackRuleFromForm()
                            }
                            .disabled(!autoRuleDraft.canSubmit(liveStackIDs: liveStackIDs, isSubmissionPending: pendingAutoRuleSubmissionID != nil))
                        }
                        .onChange(of: autoRuleDraft.name) { _, _ in autoRuleDraftRevision &+= 1 }
                        .onChange(of: autoRuleDraft.targetStackID) { _, newValue in
                            if newValue != nil { autoRuleDraft.targetDeletedNotice = false }
                            autoRuleDraftRevision &+= 1
                        }
                        .onChange(of: autoRuleDraft.kind) { _, _ in autoRuleDraftRevision &+= 1 }
                        .onChange(of: autoRuleDraft.bundleID) { _, _ in autoRuleDraftRevision &+= 1 }
                        .onChange(of: autoRuleDraft.hostSuffix) { _, _ in autoRuleDraftRevision &+= 1 }
                        .onChange(of: autoRuleDraft.textContains) { _, _ in autoRuleDraftRevision &+= 1 }
                        .onChange(of: autoRuleDraft.tags) { _, _ in autoRuleDraftRevision &+= 1 }
                    }
                }
            } header: {
                Text(String(localized: "Smart Auto-Stack Rules", bundle: L10n.bundle))
            } footer: {
                Text(String(localized: "Rules run deterministically on new copies in order from top to bottom. The first matching rule selects the stack; up to 4 auto-tags are combined across matching rules.", bundle: L10n.bundle))
            }
        case .storage:
            Section {
                Picker(String(localized: "Recent copies", bundle: L10n.bundle), selection: Binding(get: { model.state.settings.retention }, set: requestRetention)) { ForEach(Retention.allCases, id: \.self) { Text($0.label).tag($0) } }
                Picker(String(localized: "Most recent copies kept", bundle: L10n.bundle), selection: Binding(
                    get: {
                        Settings.allowedRecentLimits.contains(model.state.settings.recentLimit) ? model.state.settings.recentLimit : 200
                    },
                    set: requestRecentLimit
                )) {
                    ForEach(Settings.allowedRecentLimits, id: \.self) { limit in
                        Text("\(limit)").tag(limit)
                    }
                }
                Picker(String(localized: "Duplicate copies", bundle: L10n.bundle), selection: Binding(
                    get: { model.state.settings.effectiveDeduplicationMode },
                    set: { mode in model.updateSettings { $0.deduplicationMode = mode } }
                )) {
                    ForEach(DeduplicationMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
            } header: {
                Text(String(localized: "Keep", bundle: L10n.bundle))
            } footer: {
                Text(String(localized: "Pins, saved stacks and saved snippets stay until you remove them. Adding a title, note or tag does not pin a recent item. Moving existing duplicates to top applies only to unsaved recent history and never alters pins or saved stacks.", bundle: L10n.bundle))
            }
            Section {
                LabeledContent(String(localized: "Managed storage", bundle: L10n.bundle), value: WinnelStyle.bytes(model.usageBytes))
                LabeledContent(String(localized: "Storage budget", bundle: L10n.bundle), value: WinnelStyle.bytes(model.state.settings.storageByteLimit))
                LabeledContent(String(localized: "Capture limit per copy", bundle: L10n.bundle), value: String(localized: "About \(WinnelStyle.bytes(model.state.settings.captureByteLimit / 4 * 3))", bundle: L10n.bundle))
            } header: {
                Text(String(localized: "Storage", bundle: L10n.bundle))
            } footer: {
                Text(String(localized: "All formats of one copy count together, measured after encoding (\(WinnelStyle.bytes(model.state.settings.captureByteLimit))). Saved content is never silently evicted; if it fills the budget, capture pauses so you can manage it.", bundle: L10n.bundle))
            }
            Section {
                HStack(spacing: 8) {
                    Button(String(localized: "Clear Last 15 Min…", bundle: L10n.bundle)) {
                        pendingClearWindow = model.makeClearRecentWindow(since: Date().addingTimeInterval(-15 * 60), title: String(localized: "Clear copies from the last 15 minutes?", bundle: L10n.bundle))
                    }
                    Button(String(localized: "Clear Last Hour…", bundle: L10n.bundle)) {
                        pendingClearWindow = model.makeClearRecentWindow(since: Date().addingTimeInterval(-60 * 60), title: String(localized: "Clear copies from the last hour?", bundle: L10n.bundle))
                    }
                    Button(String(localized: "Clear Recent…", bundle: L10n.bundle)) { clearing = .recent }
                }
                HStack {
                    Button(String(localized: "Clear System Clipboard…", bundle: L10n.bundle)) { model.requestClearSystemClipboardApproval(); clearing = .clipboard }
                    Spacer()
                    Button(String(localized: "Delete All Data…", bundle: L10n.bundle), role: .destructive) { clearing = .all }
                }
            } header: {
                Text(String(localized: "Clear", bundle: L10n.bundle))
            } footer: {
                Text(String(localized: "History deletion removes active app-managed content and caches. It does not erase the system clipboard, exports, backups, snapshots or original files. No forensic erasure guarantee is made.", bundle: L10n.bundle))
            }
        case .shortcuts:
            Section {
                Toggle(isOn: Binding(
                    get: { model.state.settings.effectivePlainTextByDefault },
                    set: { enabled in model.updateSettings { $0.plainTextByDefault = enabled } }
                )) {
                    Text(String(localized: "Copy and paste as plain text by default", bundle: L10n.bundle))
                    Text(String(localized: "Applies to text, rich text and links. Images and file references keep their original format. Press Shift-Return to copy the original format.", bundle: L10n.bundle))
                }
                Toggle(isOn: setting(\.directPasteEnabled)) {
                    Text(String(localized: "Enable direct paste (opt-in)", bundle: L10n.bundle))
                    Text(String(localized: "Off by default. When disabled or when a target isn’t verified, Winnel copies safely for manual Command-V.", bundle: L10n.bundle))
                }
                Picker(String(localized: "Return action", bundle: L10n.bundle), selection: setting(\.defaultAction)) {
                    Text(String(localized: "Copy", bundle: L10n.bundle)).tag(ItemAction.copy)
                    Text(String(localized: "Paste", bundle: L10n.bundle)).tag(ItemAction.paste)
                }
                .disabled(!model.directPasteAvailable)
                if model.state.settings.directPasteEnabled {
                    Picker(String(localized: "Direct paste mode", bundle: L10n.bundle), selection: Binding(
                        get: { model.state.settings.effectiveDirectPasteMode },
                        set: { mode in model.updateSettings { $0.directPasteMode = mode } }
                    )) {
                        ForEach(DirectPasteMode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    LabeledContent(model.accessibilityGranted
                                   ? String(localized: "Accessibility available", bundle: L10n.bundle)
                                   : String(localized: "Accessibility unavailable — Copy still works", bundle: L10n.bundle)) {
                        HStack(spacing: 8) {
                            Button(String(localized: "Request Access…", bundle: L10n.bundle)) { model.requestAccessibility() }
                            Button(String(localized: "Open Settings…", bundle: L10n.bundle)) { openAccessibilitySettings() }
                        }
                    }
                    if model.state.settings.effectiveDirectPasteMode == .strictAllowlist, !model.postEventAccessGranted {
                        Text(String(localized: "Winnel prefers each app’s Edit › Paste menu item. Allowlisted apps without a standard Paste menu item also require macOS Post Event access.", bundle: L10n.bundle))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text(String(localized: "Copy and paste", bundle: L10n.bundle))
            } footer: {
                Text(String(localized: "Strict allowlist only pastes into apps you explicitly allow below. Safe text fields (opt-in) also allows single-line editable text controls in non-terminal apps via Edit › Paste only. Terminals, password managers, secure fields, integrated terminals and focus changes always fall back to manual Copy. No third-party app is pre-declared compatible without live trials; test each allowlisted app carefully.", bundle: L10n.bundle))
            }
            if model.state.settings.directPasteEnabled {
                Section {
                    ForEach(model.effectiveDirectPasteAllowlist.sorted(), id: \.self) { identifier in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(appName(identifier) ?? identifier)
                                if appName(identifier) != nil { Text(identifier).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                            }
                            Spacer()
                            Button { model.removeDirectPasteAllowlistBundle(identifier) } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(String(localized: "Remove \(appName(identifier) ?? identifier) from direct paste allowlist", bundle: L10n.bundle))
                        }
                    }
                    if model.effectiveDirectPasteAllowlist.isEmpty {
                        Text(String(localized: "No allowlisted apps yet.", bundle: L10n.bundle)).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button(String(localized: "Add App…", bundle: L10n.bundle), action: chooseDirectPasteAllowApp)
                        TextField(String(localized: "Or type a bundle identifier, e.g. com.apple.TextEdit", bundle: L10n.bundle), text: $directPasteAllowEntry)
                            .labelsHidden()
                            .accessibilityLabel(String(localized: "Direct paste allowlist bundle identifier", bundle: L10n.bundle))
                            .onSubmit(addDirectPasteAllowEntry)
                        Button(String(localized: "Add", bundle: L10n.bundle), action: addDirectPasteAllowEntry)
                            .disabled(directPasteAllowEntry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } header: {
                    Text(String(localized: "Direct paste allowlist", bundle: L10n.bundle))
                } footer: {
                    Text(String(localized: "Allowlisted apps support single-line, multi-line and media direct paste after AX verification. Terminals, password managers and Winnel can never be allowlisted.", bundle: L10n.bundle))
                }
                Section {
                    ForEach(model.state.settings.effectiveDirectPasteDenylist.sorted(), id: \.self) { identifier in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(appName(identifier) ?? identifier)
                                if appName(identifier) != nil { Text(identifier).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                            }
                            Spacer()
                            Button { model.removeDirectPasteDenylistBundle(identifier) } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(String(localized: "Remove \(appName(identifier) ?? identifier) from direct paste denylist", bundle: L10n.bundle))
                        }
                    }
                    if model.state.settings.effectiveDirectPasteDenylist.isEmpty {
                        Text(String(localized: "No custom direct paste exclusions.", bundle: L10n.bundle)).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button(String(localized: "Add App…", bundle: L10n.bundle), action: chooseDirectPasteDenyApp)
                        TextField(String(localized: "Or type a bundle identifier, e.g. com.example.app", bundle: L10n.bundle), text: $directPasteDenyEntry)
                            .labelsHidden()
                            .accessibilityLabel(String(localized: "Direct paste denylist bundle identifier", bundle: L10n.bundle))
                            .onSubmit(addDirectPasteDenyEntry)
                        Button(String(localized: "Add", bundle: L10n.bundle), action: addDirectPasteDenyEntry)
                            .disabled(directPasteDenyEntry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } header: {
                    Text(String(localized: "Never direct paste into", bundle: L10n.bundle))
                } footer: {
                    Text(String(localized: "Separate from Capture privacy exclusions. Apps listed here always fall back to manual Copy even in Safe text fields mode.", bundle: L10n.bundle))
                }
            }
            Section {
                ShortcutSettingsView(model: model)
            } header: {
                Text(String(localized: "Keyboard shortcuts", bundle: L10n.bundle))
            }
        case .privacy:
            Section {
                Toggle(isOn: Binding(
                    get: { model.state.settings.effectiveVaultLockEnabled },
                    set: { enabled in Task { _ = await model.setVaultLockEnabled(enabled) } }
                )) {
                    Text(String(localized: "Require Touch ID or Mac password to view library", bundle: L10n.bundle))
                    Text(String(localized: "Hides all clipboard history, previews and rules behind macOS authentication.", bundle: L10n.bundle))
                }
                .disabled(!model.canAuthenticateWithDevice && !model.state.settings.effectiveVaultLockEnabled)
                if model.state.settings.effectiveVaultLockEnabled {
                    Picker(String(localized: "Auto-lock after inactivity", bundle: L10n.bundle), selection: Binding(
                        get: { model.state.settings.effectiveVaultLockTimeoutMinutes },
                        set: { minutes in model.updateSettings { $0.vaultLockTimeoutMinutes = minutes } }
                    )) {
                        Text(String(localized: "On screen lock, sleep or manual lock only", bundle: L10n.bundle)).tag(0)
                        Text(String(localized: "5 minutes", bundle: L10n.bundle)).tag(5)
                        Text(String(localized: "15 minutes", bundle: L10n.bundle)).tag(15)
                        Text(String(localized: "30 minutes", bundle: L10n.bundle)).tag(30)
                    }
                    Toggle(isOn: Binding(
                        get: { model.state.settings.effectivePauseCaptureWhileLocked },
                        set: { pause in model.updateSettings { $0.pauseCaptureWhileLocked = pause ? true : nil } }
                    )) {
                        Text(String(localized: "Pause capture while locked", bundle: L10n.bundle))
                        Text(String(localized: "Off by default so copies you make while Winnel is locked are still encrypted into your vault. Screen lock and sleep always pause capture.", bundle: L10n.bundle))
                    }
                    Button(String(localized: "Lock Winnel Now", bundle: L10n.bundle)) { model.lockLibrary() }
                }
            } header: {
                Text(String(localized: "Library Lock", bundle: L10n.bundle))
            } footer: {
                Text(String(localized: "Library Lock is an app-level privacy screen against casual access to an unlocked Mac. It does not isolate the Keychain key from other software running under your macOS user account.", bundle: L10n.bundle))
            }
            Section {
                Toggle(isOn: Binding(
                    get: { model.state.settings.effectiveAutomaticImageOCREnabled },
                    set: { enabled in model.updateSettings { $0.automaticImageOCREnabled = enabled ? true : nil } }
                )) {
                    Text(String(localized: "Automatically recognize text in captured images", bundle: L10n.bundle))
                    Text(String(localized: "Off by default. Uses Apple Vision strictly on this Mac so screenshots become searchable. You can always extract text on demand from any image preview.", bundle: L10n.bundle))
                }
            } header: {
                Text(String(localized: "On-Device Image OCR", bundle: L10n.bundle))
            } footer: {
                Text(String(localized: "Recognized text stays encrypted inside Winnel’s local vault and is deleted atomically when its image expires or is deleted.", bundle: L10n.bundle))
            }
            Section {
                ForEach(SecretIgnorePreset.allCases, id: \.self) { preset in
                    Toggle(preset.label, isOn: Binding(
                        get: { model.state.settings.effectiveEnabledSecretIgnorePresetIDs.contains(preset.rawValue) },
                        set: { enabled in model.toggleSecretIgnorePreset(preset, enabled: enabled) }
                    ))
                }
                if !model.state.settings.effectiveCustomIgnoreRules.isEmpty {
                    Toggle(String(localized: "Reveal custom rule patterns", bundle: L10n.bundle), isOn: $revealCustomRulePatterns)
                    ForEach(model.state.settings.effectiveCustomIgnoreRules) { rule in
                        HStack(spacing: 8) {
                            Toggle("", isOn: Binding(
                                get: { rule.isEnabled },
                                set: { model.toggleCustomIgnoreRule(rule.id, isEnabled: $0) }
                            ))
                            .labelsHidden()
                            .accessibilityLabel(String(localized: "Enable privacy rule \(rule.name)", bundle: L10n.bundle))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.name).font(.callout.weight(.medium))
                                Text(revealCustomRulePatterns ? rule.pattern : String(repeating: "•", count: min(12, max(4, rule.pattern.count))))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button { model.deleteCustomIgnoreRule(rule.id) } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(String(localized: "Remove privacy rule \(rule.name)", bundle: L10n.bundle))
                        }
                    }
                }
                HStack(spacing: 8) {
                    TextField(String(localized: "Rule name", bundle: L10n.bundle), text: $customRuleName)
                        .frame(width: 130)
                    TextField(String(localized: "Text to skip (case-insensitive)", bundle: L10n.bundle), text: $customRulePattern)
                        .onSubmit {
                            if model.addCustomIgnoreRule(name: customRuleName, pattern: customRulePattern) {
                                customRuleName = ""; customRulePattern = ""
                            }
                        }
                    Button(String(localized: "Add Rule", bundle: L10n.bundle)) {
                        if model.addCustomIgnoreRule(name: customRuleName, pattern: customRulePattern) {
                            customRuleName = ""; customRulePattern = ""
                        }
                    }
                    .disabled(customRulePattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                VStack(alignment: .leading, spacing: 4) {
                    TextField(String(localized: "Test rules against sample text (never saved)", bundle: L10n.bundle), text: $secretTestInput)
                    if !secretTestInput.isEmpty {
                        let hits = model.testSecretIgnoreRules(sampleText: secretTestInput)
                        Text(hits.isEmpty
                             ? String(localized: "No active privacy rules matched.", bundle: L10n.bundle)
                             : String(localized: "Would skip copy (matched \(hits.count) active rule(s)).", bundle: L10n.bundle))
                            .font(.caption)
                            .foregroundStyle(hits.isEmpty ? Color.secondary : Color.orange)
                    }
                }
            } header: {
                Text(String(localized: "Best-effort privacy ignore rules", bundle: L10n.bundle))
            } footer: {
                Text(String(localized: "Best-effort linear-time pattern filters; use Pause or Ignore Next Copy when handling sensitive secrets. Matched copies are skipped before saving and blocked from {{clipboard}} snippets.", bundle: L10n.bundle))
            }
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: Binding(
                        get: { model.automationControlDisplayEnabled },
                        set: { enabled in model.updateSettings { $0.automationControlEnabled = enabled ? true : nil } }
                    )) {
                        Text(String(localized: "Allow capture control (pause & resume)", bundle: L10n.bundle))
                        Text(String(localized: "Lets local AppleScript or Shortcuts pause or resume capture. Pausing is allowed even while Winnel is locked.", bundle: L10n.bundle))
                    }
                    if model.automationControlPendingJournalCleanup {
                        HStack(spacing: 8) {
                            Text(String(localized: "Saved on, but stays disabled until the opt-out journal updates. Turn off to cancel.", bundle: L10n.bundle))
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Button(String(localized: "Retry", bundle: L10n.bundle)) {
                                model.retryAutomationJournalReconciliation(for: AutomationRevocationJournal.control)
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                            .accessibilityLabel(String(localized: "Retry updating capture control opt-out journal", bundle: L10n.bundle))
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: Binding(
                        get: { model.automationWriteDisplayEnabled },
                        set: { enabled in model.updateSettings { $0.automationWriteEnabled = enabled ? true : nil } }
                    )) {
                        Text(String(localized: "Allow saving text clips (rate-limited)", bundle: L10n.bundle))
                        Text(String(localized: "Lets local scripts save text clips (max 30/min). Privacy ignore rules are enforced; blocked while locked.", bundle: L10n.bundle))
                    }
                    if model.automationWritePendingJournalCleanup {
                        HStack(spacing: 8) {
                            Text(String(localized: "Saved on, but stays disabled until the opt-out journal updates. Turn off to cancel.", bundle: L10n.bundle))
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Button(String(localized: "Retry", bundle: L10n.bundle)) {
                                model.retryAutomationJournalReconciliation(for: AutomationRevocationJournal.write)
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                            .accessibilityLabel(String(localized: "Retry updating clip saving opt-out journal", bundle: L10n.bundle))
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: Binding(
                        get: { model.automationClipboardDisplayEnabled },
                        set: { enabled in model.updateSettings { $0.automationClipboardEnabled = enabled ? true : nil } }
                    )) {
                        Text(String(localized: "Allow clipboard actions (copy latest & run snippet)", bundle: L10n.bundle))
                        Text(String(localized: "Lets local scripts replace the system clipboard with your latest clip or run a non-interactive snippet (snippets using {{clipboard}} also read eligible plain-text clipboard content under active privacy rules). Blocked while locked.", bundle: L10n.bundle))
                    }
                    if model.automationClipboardPendingJournalCleanup {
                        HStack(spacing: 8) {
                            Text(String(localized: "Saved on, but stays disabled until the opt-out journal updates. Turn off to cancel.", bundle: L10n.bundle))
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Button(String(localized: "Retry", bundle: L10n.bundle)) {
                                model.retryAutomationJournalReconciliation(for: AutomationRevocationJournal.clipboard)
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                            .accessibilityLabel(String(localized: "Retry updating clipboard actions opt-out journal", bundle: L10n.bundle))
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: Binding(
                        get: { model.automationReadDisplayEnabled },
                        set: { enabled in model.updateSettings { $0.automationReadEnabled = enabled ? true : nil } }
                    )) {
                        Text(String(localized: "Allow searching clipboard history", bundle: L10n.bundle))
                        Text(String(localized: "Lets local scripts query clip metadata and previews. Only enable if you trust local AppleScript callers. Blocked while locked.", bundle: L10n.bundle))
                    }
                    if model.automationReadPendingJournalCleanup {
                        HStack(spacing: 8) {
                            Text(String(localized: "Saved on, but stays disabled until the opt-out journal updates. Turn off to cancel.", bundle: L10n.bundle))
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Button(String(localized: "Retry", bundle: L10n.bundle)) {
                                model.retryAutomationJournalReconciliation(for: AutomationRevocationJournal.read)
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                            .accessibilityLabel(String(localized: "Retry updating history search opt-out journal", bundle: L10n.bundle))
                        }
                    }
                }
            } header: {
                Text(String(localized: "Local Automation (AppleScript / Shortcuts)", bundle: L10n.bundle))
            } footer: {
                Text(String(localized: "All automation commands are off by default, run 100% locally via macOS Apple Events, and activate only after settings save. Every content command fails closed while locked, asleep, or in recovery.", bundle: L10n.bundle))
            }
            Section {
                Text(String(localized: "Your library stays on this Mac. Winnel has no account, cloud sync, analytics, AI or automatic crash uploads. Captured payloads, paths, stack names, item notes, tags, local snippets, metadata, search indexes and previews are encrypted at rest with a Keychain key.", bundle: L10n.bundle))
                Text(String(localized: "Local snippets expand only when you explicitly copy them from Winnel or run a non-interactive snippet through opt-in local automation—never by watching your typing in other apps. When a snippet uses {{clipboard}}, it reads plain text only, skips private markers, and requires verified non-excluded capture whenever app exclusions are configured.", bundle: L10n.bundle))
                Text(String(localized: "Copy and Paste deliberately replace the system clipboard. Other local apps can observe it. Winnel does not restore an older clipboard later, scrape source pages, fetch remote previews or read arbitrary referenced files. File exports contain references only.", bundle: L10n.bundle))
                Text(String(localized: "Copies that macOS marks as arriving through Universal Clipboard from your iPhone, iPad or another Mac are not recorded. Winnel asks macOS to keep items it copies for you on this Mac rather than offering them to your other devices.", bundle: L10n.bundle))
                Text(String(localized: "Unavailable keys or storage failures pause affected work. Winnel never silently stores plaintext or replaces an existing key or library.", bundle: L10n.bundle))
            }
        case .general:
            Section {
                Toggle(String(localized: "Launch at login", bundle: L10n.bundle), isOn: setting(\.launchAtLogin))
                Picker(String(localized: "Palette position", bundle: L10n.bundle), selection: Binding(
                    get: { model.state.settings.effectiveOpenPaletteAtPointer },
                    set: { atPointer in model.updateSettings { $0.openPaletteAtPointer = atPointer } }
                )) {
                    Text(String(localized: "High center (remembered per display)", bundle: L10n.bundle)).tag(false)
                    Text(String(localized: "Near pointer", bundle: L10n.bundle)).tag(true)
                }
                Picker(String(localized: "Interface text size", bundle: L10n.bundle), selection: Binding(
                    get: { model.state.settings.effectiveInterfaceTextSize },
                    set: { size in model.updateSettings { $0.interfaceTextSize = size } }
                )) {
                    ForEach(InterfaceTextSize.allCases, id: \.self) { size in
                        Text(size.label).tag(size)
                    }
                }
                Toggle(String(localized: "Show floating queue card", bundle: L10n.bundle), isOn: Binding(
                    get: { model.state.settings.effectiveShowFloatingQueueCard },
                    set: { show in model.updateSettings { $0.showFloatingQueueCard = show } }
                ))
                HStack {
                    Toggle(String(localized: "Enable ephemeral floating Drop Shelf", bundle: L10n.bundle), isOn: Binding(
                        get: { model.state.settings.effectiveDropShelfEnabled },
                        set: { enabled in model.updateSettings { $0.dropShelfEnabled = enabled ? nil : false } }
                    ))
                    Spacer()
                    Button(String(localized: "Open Drop Shelf", bundle: L10n.bundle)) {
                        model.showDropShelf()
                    }
                    .disabled(!model.effectiveDropShelfEnabled)
                }
            } header: {
                Text(String(localized: "Startup & Interface", bundle: L10n.bundle))
            } footer: {
                Text(String(localized: "The floating queue card shows only queue position and controls—never clipboard content—and never steals focus.", bundle: L10n.bundle))
            }
            Section {
                Toggle(String(localized: "Check for updates automatically", bundle: L10n.bundle), isOn: setting(\.updateChecksEnabled))
                LabeledContent(String(localized: "Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.2.1")", bundle: L10n.bundle)) {
                    Button(String(localized: "Check Now…", bundle: L10n.bundle)) { model.checkForUpdates() }.disabled(model.fixtureMode)
                }
            } header: {
                Text(String(localized: "Updates", bundle: L10n.bundle))
            } footer: {
                Text(String(localized: "Off until you turn it on. A check reads Winnel’s signed update feed from GitHub; nothing is downloaded or installed until you confirm, and no clipboard content or personal data is sent.", bundle: L10n.bundle))
            }
        }
    }
    private func setting<Value>(_ keyPath: WritableKeyPath<WinnelCore.Settings, Value>) -> Binding<Value> {
        Binding(
            get: { model.state.settings[keyPath: keyPath] },
            set: { value in model.updateSettings { $0[keyPath: keyPath] = value } }
        )
    }
    private func captureKindBinding(_ kinds: [ClipKind]) -> Binding<Bool> {
        Binding(
            get: {
                let skipped = model.state.settings.effectiveSkippedCaptureKinds
                return !kinds.allSatisfy { skipped.contains($0) }
            },
            set: { enabled in
                model.updateSettings { settings in
                    var skipped = settings.effectiveSkippedCaptureKinds
                    if enabled {
                        for k in kinds { skipped.remove(k) }
                    } else {
                        for k in kinds { skipped.insert(k) }
                    }
                    settings.skippedCaptureKinds = skipped.isEmpty ? nil : skipped
                }
            }
        )
    }
    private func requestRetention(_ retention: Retention) {
        guard retention != model.state.settings.retention else { return }
        if model.itemsRemovedByRetention(retention) > 0 { pendingRetention = retention } else { applyRetention(retention) }
    }
    private func applyRetention(_ retention: Retention) { model.updateSettings { $0.retention = retention } }
    private func requestRecentLimit(_ limit: Int) {
        guard limit != model.state.settings.recentLimit else { return }
        if model.itemsRemovedByRecentLimit(limit) > 0 { pendingRecentLimit = limit } else { applyRecentLimit(limit) }
    }
    private func applyRecentLimit(_ limit: Int) {
        model.updateSettings { $0.recentLimit = min(max(1, limit), Settings.maxRecentLimit) }
    }
    private func appName(_ identifier: String) -> String? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier).map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
    }
    private func chooseExcludedApp() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.application]; panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true); panel.prompt = String(localized: "Exclude", bundle: L10n.bundle); panel.message = String(localized: "Choose apps whose copies Winnel should skip.", bundle: L10n.bundle)
        guard panel.runModal() == .OK else { return }
        let identifiers = panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
        guard !identifiers.isEmpty else { model.status = String(localized: "That app has no bundle identifier to exclude.", bundle: L10n.bundle); return }
        model.updateSettings { $0.excludedBundleIdentifiers.formUnion(identifiers) }
    }
    private func addExclusion() {
        let identifier = exclusion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty else { return }
        model.updateSettings { $0.excludedBundleIdentifiers.insert(identifier) }
        exclusion = ""
    }
    private func resetAutoRuleDraft() {
        pendingAutoRuleSubmissionID = nil
        autoRuleDraft.reset()
    }
    private func addAutoStackRuleFromForm() {
        guard pendingAutoRuleSubmissionID == nil else { return }
        let liveIDs = model.state.stacks.map(\.id)
        guard let targetStack = autoRuleDraft.resolvedTargetStackID(in: liveIDs) else {
            autoRuleDraft.reconcileLiveStacks(liveIDs)
            return
        }
        let tags = autoRuleDraft.tags
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let rule = AutoStackRule(
            name: autoRuleDraft.name,
            isEnabled: true,
            sourceBundleID: autoRuleDraft.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : autoRuleDraft.bundleID,
            kind: autoRuleDraft.kind,
            urlHostSuffix: autoRuleDraft.hostSuffix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : autoRuleDraft.hostSuffix,
            textContains: autoRuleDraft.textContains.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : autoRuleDraft.textContains,
            targetStackID: targetStack,
            autoTags: tags
        )
        let submittedRuleID = rule.id
        let submittedDraftRev = autoRuleDraftRevision
        pendingAutoRuleSubmissionID = submittedRuleID
        let queued = model.addAutoStackRule(rule) { committed in
            if pendingAutoRuleSubmissionID == submittedRuleID {
                pendingAutoRuleSubmissionID = nil
            }
            if committed && autoRuleDraftRevision == submittedDraftRev {
                autoRuleDraft.reset()
            }
        }
        if !queued {
            pendingAutoRuleSubmissionID = nil
        }
    }
    private func autoRuleSummary(_ rule: AutoStackRule) -> String {
        var parts: [String] = []
        if let kind = rule.kind { parts.append(kind.label) }
        if let bundle = rule.sourceBundleID {
            parts.append(WinnelStyle.displayText(appName(bundle) ?? bundle))
        }
        if let host = rule.urlHostSuffix {
            let safeHost = WinnelStyle.displayText(host)
            parts.append(String(localized: "host: \(safeHost)", bundle: L10n.bundle))
        }
        if let text = rule.textContains {
            let safeText = WinnelStyle.displayText(text)
            parts.append(String(localized: "contains \"\(safeText)\"", bundle: L10n.bundle))
        }
        let stackName = WinnelStyle.displayText(
            model.state.stacks.first(where: { $0.id == rule.targetStackID })?.name
                ?? String(localized: "Missing stack", bundle: L10n.bundle)
        )
        let criteria = parts.joined(separator: " · ")
        var line = String(localized: "\(criteria) → \(stackName)", bundle: L10n.bundle)
        if !rule.autoTags.isEmpty {
            let tags = rule.autoTags.map { "#\(WinnelStyle.displayText($0))" }.joined(separator: " ")
            line += " (\(tags))"
        }
        return line
    }
    private func chooseDirectPasteAllowApp() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.application]; panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true); panel.prompt = String(localized: "Allow", bundle: L10n.bundle); panel.message = String(localized: "Choose apps to allow for Direct Paste.", bundle: L10n.bundle)
        guard panel.runModal() == .OK else { return }
        let identifiers = panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
        guard !identifiers.isEmpty else { model.status = String(localized: "That app has no bundle identifier.", bundle: L10n.bundle); return }
        for id in identifiers { _ = model.addDirectPasteAllowlistBundle(id) }
    }
    private func addDirectPasteAllowEntry() {
        if model.addDirectPasteAllowlistBundle(directPasteAllowEntry) { directPasteAllowEntry = "" }
    }
    private func chooseDirectPasteDenyApp() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.application]; panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true); panel.prompt = String(localized: "Block", bundle: L10n.bundle); panel.message = String(localized: "Choose apps that should never receive Direct Paste.", bundle: L10n.bundle)
        guard panel.runModal() == .OK else { return }
        let identifiers = panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
        guard !identifiers.isEmpty else { model.status = String(localized: "That app has no bundle identifier.", bundle: L10n.bundle); return }
        for id in identifiers { _ = model.addDirectPasteDenylistBundle(id) }
    }
    private func addDirectPasteDenyEntry() {
        if model.addDirectPasteDenylistBundle(directPasteDenyEntry) { directPasteDenyEntry = "" }
    }
    private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"),
           NSWorkspace.shared.open(url) {
            return
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            NSWorkspace.shared.open(url)
        }
    }
    private var clearTitle: String { switch clearing { case .recent: String(localized: "Clear Recent?", bundle: L10n.bundle); case .all: String(localized: "Delete all Winnel data?", bundle: L10n.bundle); case .clipboard: String(localized: "Clear the current system clipboard?", bundle: L10n.bundle); case nil: "" } }
    private var clearButton: String { switch clearing { case .recent: String(localized: "Clear Recent", bundle: L10n.bundle); case .all: String(localized: "Delete All Data", bundle: L10n.bundle); case .clipboard: String(localized: "Clear clipboard", bundle: L10n.bundle); case nil: "" } }
    private var clearMessage: String { switch clearing { case .recent: String(localized: "Clear the recent view and release unsaved content. Pins, saved stacks and saved snippets remain intact.", bundle: L10n.bundle); case .all: String(localized: "Delete all items, notes, tags, stacks, saved snippets, transform chains, smart collections, custom privacy rules, auto-stack rules, indexes, previews and pending queues from Winnel. Other settings may remain. Exports, backups, original files and the system clipboard remain.", bundle: L10n.bundle); case .clipboard: String(localized: "Clear only the clipboard version present when you opened this confirmation. A newer copy will remain untouched.", bundle: L10n.bundle); case nil: "" } }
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
                Text(String(localized: "macOS requires a separate clipboard choice. Choose Always Allow in Privacy & Security if automatic capture stays paused; Winnel does not import copies made while paused.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button(String(localized: "Request clipboard access", bundle: L10n.bundle)) { model.requestClipboardAccess() }
                    Button(String(localized: "Open System Settings", bundle: L10n.bundle)) { openPrivacySettings() }
                    Button(String(localized: "Recheck access", bundle: L10n.bundle)) { model.refreshClipboardAccessStatus() }
                }
            case .denied:
                Label(String(localized: "Clipboard access denied — capture paused", bundle: L10n.bundle), systemImage: "hand.raised.slash").font(.headline)
                Text(String(localized: "Review Winnel’s clipboard permission in System Settings if you want to capture new copies. Existing saved content remains available. Winnel cannot grant permission for you.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button(String(localized: "Open System Settings", bundle: L10n.bundle)) { openPrivacySettings() }
                    Button(String(localized: "Recheck access", bundle: L10n.bundle)) { model.refreshClipboardAccessStatus() }
                }
            }
        }.accessibilityElement(children: .contain).accessibilityLabel(String(localized: "Clipboard permission", bundle: L10n.bundle))
    }
    private func openPrivacySettings() {
        if let privacyURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy"),
           NSWorkspace.shared.open(privacyURL) {
            return
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            NSWorkspace.shared.open(url)
        }
    }
}
