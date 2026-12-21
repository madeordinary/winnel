import AppKit
import SwiftUI
import Combine
import WinnelPlatform
import WinnelCore
import Carbon

final class PalettePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    let model: AppModel
    private var statusItem: NSStatusItem?
    private var panel: PalettePanel?
    private var library: NSWindow?
    private var settings: NSWindow?
    private var onboarding: NSWindow?
    private let shortcuts = ShortcutRegistry()
    private let feedback = FeedbackHUD()
    private lazy var queueHUD = QueueHUD(model: model)
    private lazy var dropShelfController = DropShelfController(model: model)
    /// Unavailable in fixture modes, which run the real bundle with synthetic data: there the Sparkle
    /// controller is never created.
    private lazy var updater: Updater = {
        let updater = Updater(available: !model.fixtureMode)
        updater.onWillShowWindow = { [weak self] in self?.dismissPaletteUnlessBusy() }
        return updater
    }()
    private var observers: [NSObjectProtocol] = []
    private var localKeys: Any?
    private var localActivityMonitor: Any?
    private var quitting = false
    private var terminationConfirmed = false
    private var recoveryPresented = false
    private var placingPalette = false
    private var pendingShortcutReconcile = false
    private var subscriptions = Set<AnyCancellable>()
    init(fixtureMode: Bool, fixtureRecovery: Bool = false) { model = AppModel(fixtureMode: fixtureMode || fixtureRecovery, fixtureRecovery: fixtureRecovery); super.init() }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = makeMainMenu()
        WinnelAutomationBridge.shared.model = model
        model.onShowDropShelf = { [weak self] in self?.dropShelfController.show() }
        model.onHideDropShelf = { [weak self] in self?.dropShelfController.hide() }
        model.onObscureForShutdown = { [weak self] in
            guard let self else { return }
            self.dismissPalette(cancelPendingCopy: false)
            self.library?.orderOut(nil)
            self.settings?.orderOut(nil)
            self.onboarding?.orderOut(nil)
            self.feedback.hide()
            self.queueHUD.hide()
            self.dropShelfController.hide()
        }
        model.onDismissPalette = { [weak self] in self?.dismissPalette(cancelPendingCopy: false) }
        // The palette opens before setup hides, so Winnel is never left without a visible window.
        model.onDismissOnboarding = { [weak self] in self?.showPalette(); self?.onboarding?.orderOut(nil) }
        // @Published emits before the new value is stored; refresh on the next main-queue turn.
        model.$captureState.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refreshMenu() }.store(in: &subscriptions)
        model.$ignoreNextCopyActive.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refreshMenu() }.store(in: &subscriptions)
        model.$queue.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refreshMenu(); self?.refreshQueueHUD() }.store(in: &subscriptions)
        model.$lifecycleSuspended.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refreshMenu(); self?.refreshQueueHUD() }.store(in: &subscriptions)
        model.$isLibraryLocked.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] locked in
            guard let self else { return }
            // `onLockStateChanged` already dismisses sheets synchronously on every real lock.
            // Skip the delayed Combine tick while `quitting == true` so locking immediately before
            // showing the unpersisted-opt-out quit alert cannot asynchronously abort that alert.
            if locked && !self.quitting {
                self.feedback.hide()
                self.queueHUD.hide()
                self.dropShelfController.hide()
                self.onboarding?.orderOut(nil)
                self.dismissAttachedSheetsOnLock()
            }
            self.refreshMenu()
            self.refreshQueueHUD()
        }.store(in: &subscriptions)
        model.onLockStateChanged = { [weak self] locked in
            guard let self else { return }
            if locked {
                self.feedback.hide()
                self.queueHUD.hide()
                self.dropShelfController.hide()
                self.onboarding?.orderOut(nil)
                self.dismissAttachedSheetsOnLock()
                self.shortcuts.mode = .active
                self.pendingShortcutReconcile = false
                if !self.quitting {
                    self.configureShortcuts(revokeProvisionalOnFailure: true)
                }
            } else if !self.quitting {
                self.configureShortcuts(revokeProvisionalOnFailure: true)
            }
            self.refreshMenu()
            self.refreshQueueHUD()
        }
        // Next registers only on ready/not-ready transitions, so a taken Next shortcut doesn't
        // overwrite the status of every queue step with the same registration error.
        Publishers.CombineLatest(model.$queue.map { $0?.current != nil }, model.$lifecycleSuspended)
            .map { ready, suspended in ready && !suspended }.removeDuplicates()
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.updateQueueShortcut() }.store(in: &subscriptions)
        // Turning capture off changes the saved setting after the monitor state has already published.
        model.$state.map(\.settings.captureEnabled).removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refreshMenu() }.store(in: &subscriptions)
        model.$recoveryMessage.sink { [weak self] message in
            guard let self else { return }
            if message == nil {
                guard self.recoveryPresented else { return }
                self.recoveryPresented = false
                Task { @MainActor [weak self] in
                    await Task.yield()
                    guard let self, !self.quitting, !self.model.isShuttingDown, self.model.recoveryMessage == nil, !self.model.state.settings.onboardingComplete else { return }
                    self.dismissPalette(); self.showOnboarding()
                }
                return
            }
            self.recoveryPresented = true
            Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, !self.quitting, !self.model.isShuttingDown, self.model.recoveryMessage != nil else { return }
                self.showPalette()
                self.onboarding?.orderOut(nil)
            }
        }.store(in: &subscriptions)
        model.onShowLibrary = { [weak self] in self?.showLibrary() }
        model.onShowSettings = { [weak self] in self?.showSettings() }
        model.onShowStorageSettings = { [weak self] in self?.showSettings(.storage) }
        model.onShowShortcutsSettings = { [weak self] in self?.showSettings(.shortcuts) }
        shortcuts.onPalette = { [weak self] in self?.togglePalette() }
        shortcuts.onNext = { [weak self] in self?.model.nextInQueue() }
        shortcuts.onRecordedShortcut = { NotificationCenter.default.post(name: .winnelRecordedShortcut, object: $0) }
        shortcuts.onTestedShortcut = { action, spec in
            NotificationCenter.default.post(name: .winnelTestedShortcut, object: ShortcutTestHit(action: action, spec: spec))
        }
        model.onShortcutModeChanged = { [weak self] mode in
            guard let self else { return }
            self.shortcuts.mode = mode
            if mode == .active, self.pendingShortcutReconcile {
                self.pendingShortcutReconcile = false
                self.shortcuts.removeDisallowedBindings()
                self.configureShortcuts()
            }
        }
        model.onApplyShortcuts = { [weak self] palette, next in
            guard let self else { return false }
            let applied = self.shortcuts.configure(palette: palette, next: next)
            if let error = self.shortcuts.error { self.model.recordShortcutStatus(error, action: self.shortcuts.errorAction) }
            self.updateShortcutLabels(); self.refreshMenu()
            return applied
        }
        model.onApplyOpenShortcut = { [weak self] palette in
            guard let self else { return false }
            let applied = self.shortcuts.configureOpen(palette, savedNext: self.model.savedNextShortcut)
            if self.shortcuts.nextIssue == nil { self.model.clearShortcutStatusIfMatching(action: .next) }
            if let error = self.shortcuts.error { self.model.recordShortcutStatus(error, action: self.shortcuts.errorAction) }
            self.updateShortcutLabels(); self.refreshMenu()
            return applied
        }
        model.onApplyNextShortcut = { [weak self] next in
            guard let self else { return false }
            let applied = self.shortcuts.configureNext(next, savedOpen: self.model.savedPaletteShortcut)
            if self.shortcuts.paletteIssue?.isError != true {
                self.model.clearShortcutStatusIfMatching(action: .palette)
            }
            if let error = self.shortcuts.error { self.model.recordShortcutStatus(error, action: self.shortcuts.errorAction) }
            self.updateShortcutLabels(); self.refreshMenu()
            return applied
        }
        model.onRefreshSystemHotKeys = { [weak self] in
            guard let self, self.shortcuts.mode == .active else { return }
            self.configureShortcuts()
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.imagePosition = .imageLeading
        statusItem = item; refreshMenu()
        model.onSettingsChanged = { [weak self] _ in
            guard let self else { return }
            Self.handleSettingsChange(
                model: self.model,
                reconcileShortcuts: { self.configureShortcuts(revokeProvisionalOnFailure: $0) },
                refreshHUD: { self.refreshQueueHUD() }
            )
        }
        model.onSettingsRollback = { [weak self] settings in
            _ = settings
            self?.configureShortcuts(revokeProvisionalOnFailure: true)
            self?.refreshQueueHUD()
        }
        model.onUpdatePreference = { [weak self] in self?.updater.apply(automaticChecks: $0) }
        model.onCheckForUpdates = { [weak self] in self?.updater.checkNow() }
        model.onFeedback = { [weak self] in self?.feedback.show($0) }
        setupLifecycle()
        observers.append(DistributedNotificationCenter.default.addObserver(forName: .init(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.shortcuts.mode == .recording {
                    self.pendingShortcutReconcile = true
                    return
                }
                self.shortcuts.removeDisallowedBindings(); self.configureShortcuts()
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.model.libraryReady else { return }
                if self.shortcuts.mode != .active {
                    self.pendingShortcutReconcile = true
                    return
                }
                self.configureShortcuts()
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.scheduleBackgroundOCRIfNeeded() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.scheduleBackgroundOCRIfNeeded() }
        })
        localActivityMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, !self.model.isLibraryLocked else { return }
                self.model.recordUserActivity()
            }
            return event
        }
        localKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags
            let chars = event.charactersIgnoringModifiers
            let handled = MainActor.assumeIsolated {
                guard let self else { return false }
                let hasMarkedText = (self.panel?.firstResponder as? NSTextView)?.hasMarkedText() == true
                if self.panel?.isKeyWindow == true, self.panel?.attachedSheet == nil,
                   !self.model.palettePopoverActive, self.shortcuts.mode == .active, !self.model.editsLocked {
                    if PaletteKeyboard.copiesPlainText(keyCode: keyCode, modifiers: modifiers, hasMarkedText: hasMarkedText) {
                        self.model.copyVisibleSelectedInvertedPlainText()
                        return true
                    }
                    if let index = PaletteKeyboard.quickCopyIndex(keyCode: keyCode, modifiers: modifiers, hasMarkedText: hasMarkedText) {
                        self.model.quickInvokeVisibleItem(at: index)
                        return true
                    }
                    if let delta = PaletteKeyboard.controlNavigationDelta(charactersIgnoringModifiers: chars, keyCode: keyCode, modifiers: modifiers, hasMarkedText: hasMarkedText) {
                        self.model.moveVisibleSelection(by: delta)
                        return true
                    }
                    if PaletteKeyboard.focusesSearch(charactersIgnoringModifiers: chars, keyCode: keyCode, modifiers: modifiers, hasMarkedText: hasMarkedText) {
                        self.model.requestPaletteFocus()
                        return true
                    }
                }
                guard keyCode == 53 else { return false }
                if (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true { return false }
                // When the Actions popover is open, let Escape dismiss only the popover without
                // canceling an active queue or closing the palette.
                if self.panel?.isKeyWindow == true, self.model.palettePopoverActive { return false }
                // Escape cancels the queue only from a surface that shows it; sheets and
                // Settings keep their own Escape behavior.
                let key = NSApp.keyWindow
                if let key, key === self.panel || key === self.library, key.attachedSheet == nil { self.model.cancelQueue() }
                if self.panel?.isKeyWindow == true, self.panel?.attachedSheet == nil { self.dismissPalette(); return true }
                return false
            }
            return handled ? nil : event
        }
        Task {
            await model.start()
            if model.recoveryMessage != nil { showPalette() }
            else if model.needsSetup { showOnboarding() }
            else if reopenWhenReady { handleReopen() }
            reopenWhenReady = false
        }
    }
    /// The menu bar stays hidden for this accessory app, but text fields rely on these
    /// key equivalents for standard editing. Quit remains in the status menu only.
    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let menu = NSMenu(title: title); items.forEach(menu.addItem)
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""); item.submenu = menu; main.addItem(item)
        }
        func item(_ title: String, _ action: Selector, _ key: String, _ modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key); item.keyEquivalentModifierMask = modifiers; item.target = target; return item
        }
        submenu(String(localized: "Winnel", bundle: L10n.bundle), [item(String(localized: "Settings…", bundle: L10n.bundle), #selector(openSettings), ",", target: self)])
        submenu(String(localized: "Edit", bundle: L10n.bundle), [
            item(String(localized: "Undo", bundle: L10n.bundle), Selector(("undo:")), "z"), item(String(localized: "Redo", bundle: L10n.bundle), Selector(("redo:")), "z", [.command, .shift]), .separator(),
            item(String(localized: "Cut", bundle: L10n.bundle), #selector(NSText.cut(_:)), "x"), item(String(localized: "Copy", bundle: L10n.bundle), #selector(NSText.copy(_:)), "c"),
            item(String(localized: "Paste", bundle: L10n.bundle), #selector(NSText.paste(_:)), "v"), item(String(localized: "Select All", bundle: L10n.bundle), #selector(NSText.selectAll(_:)), "a"),
        ])
        submenu(String(localized: "Window", bundle: L10n.bundle), [item(String(localized: "Close", bundle: L10n.bundle), #selector(NSWindow.performClose(_:)), "w")])
        return main
    }
    /// Shared settings-change handler used by production wiring and tests.
    static func handleSettingsChange(model: AppModel, reconcileShortcuts: (_ revokeProvisionalOnFailure: Bool) -> Void, refreshHUD: () -> Void) {
        if !model.lastSettingsChangeWasShortcutEdit {
            reconcileShortcuts(model.lastSettingsChangeShouldRevokeProvisionalShortcuts)
        }
        refreshHUD()
    }

    private func configureShortcuts(revokeProvisionalOnFailure: Bool = false) {
        guard !quitting else { return }
        guard model.libraryReady else {
            if revokeProvisionalOnFailure { shortcuts.unregister() }
            updateShortcutLabels(); refreshMenu(); return
        }
        let configuration = model.state.settings
        let palette = ShortcutSpec(keyCode: configuration.paletteShortcutKeyCode, modifiers: configuration.paletteShortcutModifiers)
        let next = ShortcutSpec(keyCode: configuration.nextShortcutKeyCode, modifiers: configuration.nextShortcutModifiers)
        let nextActive = model.queue?.current != nil && !model.lifecycleSuspended
        // Saved bindings restore per action; only an interactive pair edit validates both as a unit.
        // A shortcut message never replaces a recovery explanation.
        if shortcuts.restore(palette: palette, next: next, nextEnabled: nextActive, revokeProvisionalOnFailure: revokeProvisionalOnFailure) {
            model.clearShortcutStatusIfMatching()
        } else if let error = shortcuts.error, model.recoveryMessage == nil {
            model.recordShortcutStatus(error, action: shortcuts.errorAction)
        }
        updateShortcutLabels(); refreshMenu()
    }
    private func updateShortcutLabels() {
        model.activePaletteSpec = shortcuts.activePalette
        model.activeNextSpec = shortcuts.activeNext
        model.activePaletteShortcut = shortcuts.activePalette?.displayName
        model.activeNextShortcut = shortcuts.activeNext?.displayName
        model.paletteShortcutIssue = shortcuts.paletteIssue
        model.nextShortcutIssue = shortcuts.nextIssue
        model.systemHotKeys = shortcuts.knownSystemHotKeys
        model.systemHotKeyCheckUnavailable = shortcuts.lastSystemHotKeys.isUnavailable
    }
    private func updateQueueShortcut() {
        guard !quitting else { return }
        guard model.libraryReady else {
            shortcuts.unregister()
            updateShortcutLabels(); refreshMenu(); return
        }
        let ok = shortcuts.setNextEnabled(model.queue?.current != nil && !model.lifecycleSuspended)
        if shortcuts.paletteIssue?.isError != true { model.clearShortcutStatusIfMatching(action: .palette) }
        if ok {
            model.clearShortcutStatusIfMatching(action: .next)
        } else if let error = shortcuts.error, model.recoveryMessage == nil {
            model.recordShortcutStatus(error, action: shortcuts.errorAction)
        }
        updateShortcutLabels(); refreshMenu()
    }
    func refreshMenu() {
        let menu = statusItem?.menu ?? NSMenu()
        menu.delegate = self
        buildMenu(menu)
        statusItem?.menu = menu
        let state = model.captureState
        if model.isLibraryLocked {
            statusItem?.button?.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: String(localized: "Winnel, Locked", bundle: L10n.bundle))
            statusItem?.button?.title = ""
            statusItem?.button?.toolTip = String(localized: "Winnel clipboard history — Locked", bundle: L10n.bundle)
            return
        }
        // The symbol is slashed whenever new copies are not being recorded.
        let symbol = state == .active ? "square.stack.3d.up" : "square.stack.3d.up.slash"
        statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: String(localized: "Winnel, \(state.label)", bundle: L10n.bundle))
        statusItem?.button?.title = model.queue.map { $0.isComplete ? " ✓" : String(localized: " \(min($0.position + 1, $0.entries.count))/\($0.entries.count)", bundle: L10n.bundle) } ?? ""
        statusItem?.button?.toolTip = String(localized: "Winnel clipboard history — \(state.label)", bundle: L10n.bundle)
    }
    /// Dismisses open attached sheets and application-modal export previews when Full Library Lock engages.
    private func dismissAttachedSheetsOnLock() {
        model.dismissActiveExportModal(includeAnyActiveModal: true)
        for window in [panel, library, settings, onboarding, dropShelfController.window].compactMap({ $0 }) {
            if let sheet = window.attachedSheet {
                window.endSheet(sheet, returnCode: .cancel)
            }
        }
    }
    /// Rebuilt each time the menu opens so pause end times are current.
    func menuNeedsUpdate(_ menu: NSMenu) { if menu === statusItem?.menu { buildMenu(menu) } }
    private func buildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        // Explicit isEnabled values below must not be overridden by automatic validation.
        menu.autoenablesItems = false
        if model.isLibraryLocked {
            if model.isHardRecovery {
                info(String(localized: "Winnel — Storage recovery needed", bundle: L10n.bundle), to: menu)
                menu.addItem(.separator())
                add(String(localized: "Open Recovery…", bundle: L10n.bundle), action: #selector(openRecoveryFromMenu), to: menu, symbol: "exclamationmark.triangle")
            } else {
                info(String(localized: "Winnel is locked", bundle: L10n.bundle), to: menu)
                if model.hasUnpersistedAutomationOptOut {
                    info(String(localized: "Automation opt-out pending disk save — unlock to finish", bundle: L10n.bundle), to: menu)
                }
                menu.addItem(.separator())
                let unlockItem = add(String(localized: "Unlock Winnel…", bundle: L10n.bundle), action: #selector(unlockFromMenu), to: menu, symbol: "lock.open")
                unlockItem.isEnabled = model.libraryReady && model.accessState != .authenticating
            }
            menu.addItem(.separator())
            add(String(localized: "Quit Winnel", bundle: L10n.bundle), action: #selector(quit), to: menu)
            return
        }
        let state = model.captureState
        let today = model.state.items.filter { Calendar.current.isDateInToday($0.copiedAt) }.count
        info(String(localized: "\(state.label) · \(L10n.itemCount(today)) today", bundle: L10n.bundle), to: menu)
        menu.addItem(.separator())
        // Setup stays reachable here, so a welcome window that was closed or hidden is never lost.
        if model.needsSetup {
            add(String(localized: "Finish Setting Up Winnel…", bundle: L10n.bundle), action: #selector(openSetup), to: menu, symbol: "checklist")
            menu.addItem(.separator())
        }
        if let queue = model.queue {
            let count = queue.entries.count, position = min(queue.position + 1, count)
            // Position only: the menu bar never shows clipboard content (it can be visible while sharing).
            info(queue.isComplete ? (queue.mode == .copy ? String(localized: "Queue complete: \(count) items copied", bundle: L10n.bundle) : String(localized: "Queue complete: \(count) paste requests sent", bundle: L10n.bundle)) : String(localized: "Queue \(position) of \(count)", bundle: L10n.bundle), to: menu)
            let nextTitle = queue.mode == .copy ? String(localized: "Copy Next Item", bundle: L10n.bundle) : String(localized: "Paste Next Item", bundle: L10n.bundle)
            let nextItem = addShortcutItem(nextTitle, spec: model.activeNextSpec, action: #selector(queueNext), to: menu, symbol: "forward.fill")
            nextItem.isEnabled = queue.current != nil
            add(String(localized: "Back", bundle: L10n.bundle), action: #selector(queueBack), to: menu, symbol: "backward.fill").isEnabled = queue.position > 0
            add(String(localized: "Cancel Queue", bundle: L10n.bundle), action: #selector(queueCancel), to: menu, symbol: "xmark")
            menu.addItem(.separator())
        }
        // Status-bar menu equivalents apply only while the status menu itself is open, never during Settings test mode.
        _ = addShortcutItem(String(localized: "Open Winnel", bundle: L10n.bundle), spec: model.activePaletteSpec, action: #selector(openPalette), to: menu, symbol: "magnifyingglass")
        add(String(localized: "Saved Stacks…", bundle: L10n.bundle), action: #selector(openLibrary), to: menu, symbol: "square.stack")
        if model.effectiveDropShelfEnabled && !model.isShuttingDown {
            let shelfTitle = model.dropShelf.isEmpty
                ? String(localized: "Drop Shelf…", bundle: L10n.bundle)
                : String(localized: "Drop Shelf (\(model.dropShelf.entries.count))…", bundle: L10n.bundle)
            add(shelfTitle, action: #selector(toggleDropShelfFromMenu), to: menu, symbol: "tray.and.arrow.down")
        }
        menu.addItem(.separator())
        if model.lifecycleSuspended { add(String(localized: "Resume After Lock or Sleep", bundle: L10n.bundle), action: #selector(resumeFromSuspension), to: menu, symbol: "play.fill") }
        if !model.state.settings.captureEnabled {
            add(String(localized: "Turn On Capture", bundle: L10n.bundle), action: #selector(toggleCapture), to: menu, symbol: "record.circle")
        } else if !model.lifecycleSuspended {
            if state == .active {
                let pause = add(String(localized: "Pause Capture", bundle: L10n.bundle), action: nil, to: menu, symbol: "pause.fill")
                let submenu = NSMenu(); submenu.autoenablesItems = false
                let now = Date()
                let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: now)) ?? now.addingTimeInterval(86_400)
                for (title, until) in [(String(localized: "For 15 Minutes", bundle: L10n.bundle), Optional(now.addingTimeInterval(900))),
                                       (String(localized: "For 1 Hour", bundle: L10n.bundle), Optional(now.addingTimeInterval(3600))),
                                       (String(localized: "Until Tomorrow", bundle: L10n.bundle), Optional(tomorrow)),
                                       (String(localized: "Until I Resume", bundle: L10n.bundle), Optional<Date>.none)] {
                    let label = until.map { String(localized: "\(title) (until \($0.formatted(date: .omitted, time: .shortened)))", bundle: L10n.bundle) } ?? title
                    let item = add(label, action: #selector(pauseFromMenu(_:)), to: submenu)
                    item.representedObject = until
                }
                pause.submenu = submenu
                let ignoreTitle = model.ignoreNextCopyActive
                    ? String(localized: "Cancel Ignore Next Copy", bundle: L10n.bundle)
                    : String(localized: "Ignore Next Copy (60s)", bundle: L10n.bundle)
                add(ignoreTitle, action: #selector(toggleIgnoreNextCopy), to: menu, symbol: model.ignoreNextCopyActive ? "eye.slash.fill" : "eye.slash")
                let removeLast = add(String(localized: "Remove Last Capture", bundle: L10n.bundle), action: #selector(removeLastCapture), to: menu, symbol: "trash")
                removeLast.isEnabled = model.lastCapturedItem != nil
            } else {
                add(String(localized: "Resume Capture", bundle: L10n.bundle), action: #selector(toggleCapture), to: menu, symbol: "play.fill")
            }
            add(String(localized: "Turn Off Capture", bundle: L10n.bundle), action: #selector(turnOffCapture), to: menu, symbol: "power")
        }
        menu.addItem(.separator())
        if model.state.settings.effectiveVaultLockEnabled {
            add(String(localized: "Lock Winnel", bundle: L10n.bundle), action: #selector(lockFromMenu), to: menu, symbol: "lock")
        }
        if updater.isAvailable { add(String(localized: "Check for Updates…", bundle: L10n.bundle), action: #selector(checkForUpdates), to: menu, symbol: "arrow.down.circle").isEnabled = updater.canCheck }
        add(String(localized: "Settings…", bundle: L10n.bundle), action: #selector(openSettings), to: menu, symbol: "gearshape")
        menu.addItem(.separator()); add(String(localized: "Quit Winnel", bundle: L10n.bundle), action: #selector(quit), to: menu)
    }
    @objc private func lockFromMenu() { model.lockLibrary() }
    @objc private func unlockFromMenu() {
        guard !quitting, !model.isShuttingDown else { return }
        showPalette()
        Task { await model.unlockLibrary() }
    }
    @objc private func pauseFromMenu(_ sender: NSMenuItem) { model.pause(until: sender.representedObject as? Date) }
    @objc private func toggleIgnoreNextCopy() { model.toggleIgnoreNextCopy() }
    @objc private func removeLastCapture() {
        if let approval = model.removeLastCapture() {
            if panel?.attachedSheet != nil || !showPalette() {
                if model.pendingRemoveLastCaptureApproval?.id == approval.id {
                    model.pendingRemoveLastCaptureApproval = nil
                }
                model.status = String(localized: "Close the open dialog before removing the last capture.", bundle: L10n.bundle)
            }
        }
    }
    @objc private func turnOffCapture() { model.disableCapture() }
    @discardableResult private func add(_ title: String, action: Selector?, to menu: NSMenu, symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        menu.addItem(item); return item
    }
    @discardableResult private func addShortcutItem(_ title: String, spec: ShortcutSpec?, action: Selector, to menu: NSMenu, symbol: String) -> NSMenuItem {
        if let spec, let equiv = spec.menuKeyEquivalent {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: equiv.key)
            item.keyEquivalentModifierMask = equiv.modifiers
            item.target = self
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            menu.addItem(item)
            return item
        }
        let suffix = spec.map { " (\($0.symbolDisplayName))" } ?? ""
        return add(title + suffix, action: action, to: menu, symbol: symbol)
    }
    private func info(_ title: String, to menu: NSMenu) { let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""); item.isEnabled = false; menu.addItem(item) }
    @objc private func queueNext() { model.nextInQueue() }
    @objc private func resumeFromSuspension() { model.endSuspensionFromUser() }
    @objc private func queueBack() { model.backInQueue() }
    @objc private func queueCancel() { model.cancelQueue() }
    @objc private func openPalette() { showPalette() }
    @objc private func openRecoveryFromMenu() { showPalette() }
    @objc private func toggleDropShelfFromMenu() { dropShelfController.toggle() }
    @objc private func openSetup() { showOnboarding() }
    @objc private func openLibrary() { showLibrary() }
    @objc private func openSettings() { showSettings() }
    @objc private func checkForUpdates() { dismissPaletteUnlessBusy(); model.checkForUpdates() }
    @objc private func toggleCapture() { if !model.state.settings.captureEnabled { model.enableCapture() } else if model.captureState == .active { model.pause(until: nil) } else { model.resumeCaptureFromUser() } }
    @objc private func quit() { NSApp.terminate(nil) }
    /// The Open shortcut closes a palette the user is looking at, like Spotlight.
    private func togglePalette() {
        guard !quitting, !model.isShuttingDown else { return }
        if let panel, panel.isVisible, panel.isOnActiveSpace, panel.isKeyWindow, panel.attachedSheet == nil { dismissPalette() } else { showPalette() }
    }
    @discardableResult func showPalette() -> Bool {
        guard !quitting, !model.isShuttingDown, NSApp.modalWindow == nil else { return false }
        model.monitor.pollNow()
        // Only a fresh opening captures a paste target and starts a new session. Re-focusing an
        // already-visible palette keeps the original captured target, query and selection intact.
        let inFront = panel?.isVisible == true && panel?.isOnActiveSpace == true
        if !inFront { model.capturePaletteTarget() }
        if !inFront, panel?.attachedSheet == nil, library?.attachedSheet == nil { model.prepareForPaletteOpen() }
        else { model.requestPaletteFocus() }
        let createdPanel = panel == nil
        if panel == nil {
            let window = PalettePanel(contentRect: NSRect(origin: .zero, size: Self.defaultPaletteSize), styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
            window.contentMinSize = Self.minimumPaletteSize
            window.title = String(localized: "Winnel", bundle: L10n.bundle); window.level = .floating; window.isFloatingPanel = true
            window.hidesOnDeactivate = false; window.isReleasedWhenClosed = false; window.isRestorable = false
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            PaletteChrome.configure(window)
            window.contentView = PaletteChrome.container(for: NSHostingView(rootView: PaletteView(model: model)))
            window.delegate = self; panel = window
        }
        // A newly created panel is always placed, even while a Library sheet keeps the selection.
        if let panel, !inFront, panel.attachedSheet == nil, library?.attachedSheet == nil || createdPanel {
            // Remembered frame size and (per display) position, clamped to the display it opens on.
            // The frame size is stored directly: with a full-size content view the content layout
            // rect excludes the hidden title bar, so converting would shrink it on every opening.
            let saved = UserDefaults.standard.string(forKey: "paletteFrameSize").map(NSSizeFromString) ?? Self.defaultPaletteSize
            let size = NSSize(width: max(Self.minimumPaletteSize.width, saved.width), height: max(Self.minimumPaletteSize.height, saved.height))
            let displays = NSScreen.screens.map { PalettePlacement.Display(frame: $0.frame, visibleFrame: $0.visibleFrame, id: $0.winnelDisplayID) }
            let mode: PalettePlacement.Mode = model.state.settings.effectiveOpenPaletteAtPointer ? .nearPointer : .highCenter
            if let frame = PalettePlacement.frame(size: size, pointer: NSEvent.mouseLocation, displays: displays, remembered: rememberedPaletteOrigins, mode: mode) {
                placingPalette = true
                panel.contentMinSize = NSSize(width: min(Self.minimumPaletteSize.width, frame.width), height: min(Self.minimumPaletteSize.height, frame.height))
                panel.setFrame(frame, display: false)
                panel.invalidateShadow()
                placingPalette = false
            }
        }
        guard let panel else { return false }
        // The panel is key before anything animates: typing works from the first frame.
        // Opening is a brief fade (none with Reduce Motion); closing is always immediate.
        if !inFront && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.alphaValue = 0
            panel.makeKeyAndOrderFront(nil)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.08
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        } else {
            panel.alphaValue = 1
            panel.makeKeyAndOrderFront(nil)
        }
        watchForClickAway()
        return true
    }
    static let defaultPaletteSize = NSSize(width: 780, height: 540)
    static let minimumPaletteSize = NSSize(width: 440, height: 320)
    private func refreshQueueHUD() {
        let shouldShow = !quitting && !model.isLibraryLocked && !model.isLifecycleSuspended && model.queue != nil && model.state.settings.effectiveShowFloatingQueueCard
        queueHUD.update(visible: shouldShow)
    }
    private var rememberedPaletteOrigins: [String: NSPoint] {
        (UserDefaults.standard.dictionary(forKey: "paletteOrigins") as? [String: String] ?? [:]).mapValues(NSPointFromString)
    }
    /// Focus must return to the destination at once (a fast Return then ⌘V must reach the
    /// other app), so dismissal never waits for an animation.
    func dismissPalette(cancelPendingCopy: Bool = true) {
        stopWatchingForClickAway()
        model.clearDisplayedPaletteSnippets()
        model.clearDisplayedPaletteItems()
        model.clearPaletteTarget(invalidate: cancelPendingCopy)
        if model.pendingSnippetPrompt?.surface == .palette { model.pendingSnippetPrompt = nil }
        if cancelPendingCopy { model.cancelPendingClipboardAction() }
        model.palettePopoverActive = false
        model.palettePreviewVisible = false
        panel?.orderOut(nil); panel?.alphaValue = 1
    }
    /// While the palette is open, a click in another app closes it, like Spotlight. A global monitor
    /// sees only events sent to other apps, so clicks in the palette, its popover, sheets, alerts and
    /// menus, or any other Winnel window, never close it. Mouse events need no permission.
    private var clickAwayMonitor: Any?
    private func watchForClickAway() {
        guard clickAwayMonitor == nil else { return }
        clickAwayMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissPaletteUnlessBusy() }
        }
    }
    /// A sheet or alert in progress (naming a stack, an export, a confirmation) keeps the palette
    /// open, as with Escape; the next outside click after it closes dismisses the palette.
    private func dismissPaletteUnlessBusy() {
        guard let panel, panel.isVisible, panel.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        dismissPalette()
    }
    private func stopWatchingForClickAway() {
        if let monitor = clickAwayMonitor { NSEvent.removeMonitor(monitor); clickAwayMonitor = nil }
    }
    func showLibrary() {
        guard !quitting, !model.isShuttingDown else { return }
        dismissPalette()
        if library == nil {
            let window = makeWindow(title: String(localized: "Saved Stacks", bundle: L10n.bundle), size: .init(width: 1100, height: 700), view: LibraryView(model: model), bridgesToolbar: true)
            window.delegate = self
            library = window
        }
        model.prepareLibraryPresentation()
        present(library)
    }
    func showSettings(_ section: SettingsSection? = nil) {
        guard !quitting, !model.isShuttingDown else { return }
        dismissPalette()
        if settings == nil { settings = makeSettingsWindow() }
        if let section, let tabs = settings?.contentViewController as? NSTabViewController, let index = SettingsSection.allCases.firstIndex(of: section) { tabs.selectedTabViewItemIndex = index }
        present(settings)
    }
    /// Winnel has no Dock icon, and macOS may decline to make it the active app (right after launch,
    /// or after another app's prompt). The window is ordered to the front regardless, so it is
    /// always visible; a click on it gives it focus.
    private func present(_ window: NSWindow?) {
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }
    /// Opening Winnel again, from Applications, Spotlight or Launchpad, brings back what needs the
    /// user: storage recovery, unfinished setup, an open window, or else the palette.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if model.recoveryMessage == nil, !model.libraryReady { reopenWhenReady = true } // Startup applies it once the library loads.
        else { handleReopen() }
        return false
    }
    private func handleReopen() {
        guard !quitting, !model.isShuttingDown else { return }
        // A sheet or dialog in progress in the palette comes first and stays in front.
        if let panel, panel.isVisible, panel.attachedSheet != nil || NSApp.modalWindow != nil { showPalette(); return }
        if model.recoveryMessage != nil { showPalette() }
        else if model.needsSetup { showOnboarding() }
        else if let window = [library, settings].compactMap({ $0 }).first(where: \.isVisible) ?? [library, settings].compactMap({ $0 }).first(where: \.isMiniaturized) { dismissPaletteUnlessBusy(); present(window) }
        else { showPalette() }
    }
    private var reopenWhenReady = false
    /// Standard Mac settings: toolbar tabs from NSTabViewController, which works the same from
    /// macOS 14 on (SwiftUI's TabView only gets toolbar tabs inside a Settings scene).
    private func makeSettingsWindow() -> NSWindow {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        for section in SettingsSection.allCases {
            let controller = NSHostingController(rootView: SettingsView(model: model, initialSection: section))
            controller.title = section.label
            controller.sizingOptions = [.minSize]
            let item = NSTabViewItem(viewController: controller)
            item.label = section.label
            item.image = NSImage(systemSymbolName: section.symbol, accessibilityDescription: section.label)
            tabs.addTabViewItem(item)
        }
        tabs.selectedTabViewItemIndex = SettingsSection.allCases.firstIndex(of: .capture) ?? 0
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.contentMinSize = NSSize(width: 580, height: 480)
        window.setContentSize(NSSize(width: 640, height: 580))
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false; window.isRestorable = false; window.center()
        window.collectionBehavior.insert(.moveToActiveSpace)
        return window
    }
    func showOnboarding() {
        guard !quitting, !model.isShuttingDown else { return }
        guard !model.isLibraryLocked else { showPalette(); return }
        dismissPaletteUnlessBusy()
        if onboarding == nil { onboarding = makeWindow(title: String(localized: "Welcome to Winnel", bundle: L10n.bundle), size: .init(width: 580, height: 680), view: OnboardingView(model: model)) }
        present(onboarding)
    }
    private func makeWindow<V: View>(title: String, size: NSSize, view: V, bridgesToolbar: Bool = false) -> NSWindow {
        let mask: NSWindow.StyleMask = bridgesToolbar ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView] : [.titled, .closable, .resizable]
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: mask, backing: .buffered, defer: false)
        window.title = title
        if bridgesToolbar {
            // A hosting controller bridges SwiftUI's toolbar and title into a real NSToolbar,
            // so macOS draws the standard (Liquid Glass on 26+) toolbar, sidebar and inspector.
            let controller = NSHostingController(rootView: view)
            controller.sceneBridgingOptions = [.toolbars, .title]
            window.contentViewController = controller
            window.toolbarStyle = .unified
            window.setContentSize(size)
        } else {
            window.contentView = NSHostingView(rootView: view)
        }
        // Opened from the menu bar, a window comes to the Space the user is on.
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.isReleasedWhenClosed = false; window.isRestorable = false; window.center(); return window
    }
    func windowDidResize(_ notification: Notification) {
        guard !placingPalette, let window = notification.object as? NSWindow, window === panel else { return }
        UserDefaults.standard.set(NSStringFromSize(window.frame.size), forKey: "paletteFrameSize")
        window.invalidateShadow()
    }
    /// Only a move the user makes is remembered, and only for the display it ends on.
    func windowDidMove(_ notification: Notification) {
        guard !placingPalette, let window = notification.object as? NSWindow, window === panel, window.isVisible, let id = window.screen?.winnelDisplayID else { return }
        var origins = UserDefaults.standard.dictionary(forKey: "paletteOrigins") as? [String: String] ?? [:]
        origins[id] = NSStringFromPoint(window.frame.origin)
        UserDefaults.standard.set(origins, forKey: "paletteOrigins")
    }
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === panel {
            stopWatchingForClickAway()
            model.clearDisplayedPaletteSnippets()
            model.cancelPendingClipboardAction()
        } else if window === library {
            model.handleLibraryWindowClosed()
        }
    }
    private func setupLifecycle() {
        // Focus moving to another titled Winnel window (Saved Stacks, Settings, setup, Sparkle's update
        // window) or one of their sheets closes the floating palette. The palette's own sheets and
        // untitled popover don't count.
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            // Delivered on the main queue; the window is only read there.
            nonisolated(unsafe) let object = note.object
            MainActor.assumeIsolated {
                guard let self, let window = object as? NSWindow else { return }
                let root = window.sheetParent ?? window
                if root !== self.panel, root.styleMask.contains(.titled) { self.dismissPaletteUnlessBusy() }
            }
        })
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.model.handleLifecycleSuspension(); self?.dismissPalette(); self?.feedback.hide(); self?.queueHUD.hide(); self?.dropShelfController.hide(); self?.refreshMenu() } })
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.model.resumeAfterWake(); self?.refreshMenu(); self?.refreshQueueHUD() } })
        }
        observers.append(DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.model.handleLifecycleSuspension(screenLocked: true); self?.dismissPalette(); self?.feedback.hide(); self?.queueHUD.hide(); self?.dropShelfController.hide() } })
        observers.append(DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.model.handleScreenUnlocked(); self?.refreshMenu(); self?.refreshQueueHUD() } })
    }
    /// Explicitly requires `.alertSecondButtonReturn` ("Quit Anyway") to finalize quit when an
    /// automation opt-out could not be persisted; Cancel, Escape, and `NSApp.abortModal()` (for
    /// example if Library Lock engages while the alert is up) all cancel termination safely.
    static func shouldFinalizeQuitAfterUnpersistedOptOut(response: NSApplication.ModalResponse) -> Bool {
        response == .alertSecondButtonReturn
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationConfirmed { return .terminateNow }
        // Reject duplicate termination requests cleanly while the active shutdown/confirmation cycle
        // owns the single `.terminateLater` reply (avoiding unmatched nested `.terminateLater` replies).
        if quitting { return .terminateCancel }
        quitting = true
        stopWatchingForClickAway()
        // Unregister active hot keys while keeping the Carbon event handler intact so Cancel Quit
        // can cleanly restore working global shortcuts without losing event delivery.
        shortcuts.unregister(); feedback.hide(); queueHUD.hide(); dropShelfController.hide()
        Task {
            await model.shutdown()
            if model.shutdownNeedsQuitConfirmation {
                if model.fixtureMode {
                    await model.finalizeShutdownAfterUserConfirmedQuit()
                } else {
                    // Hide content-bearing windows while the quit confirmation alert is modal so
                    // expired clips cannot remain visible behind the alert when Library Lock is off.
                    dismissPalette(cancelPendingCopy: false)
                    library?.orderOut(nil)
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    if model.hasUnpersistedAutomationOptOut {
                        alert.messageText = String(localized: "Automation opt-out was not saved to disk", bundle: L10n.bundle)
                        alert.informativeText = String(localized: "Winnel could not persist an automation privacy opt-out to the vault or journal. Cancel quit and unlock Winnel (resolving any storage recovery first) to retry saving, or quit anyway.", bundle: L10n.bundle)
                    } else if model.hasUnpersistedPauseRestoration {
                        alert.messageText = String(localized: "Capture pause could not be saved to disk", bundle: L10n.bundle)
                        alert.informativeText = String(localized: "Winnel could not persist your restored capture pause after a failed automation resume. Cancel quit and resolve storage recovery to retry saving, or quit anyway.", bundle: L10n.bundle)
                    } else {
                        alert.messageText = String(localized: "Temporary export staging file could not be removed", bundle: L10n.bundle)
                        alert.informativeText = String(localized: "Winnel could not remove a temporary export staging artifact from its destination folder. Cancel quit after restoring folder permissions to retry cleanup automatically, or quit anyway.", bundle: L10n.bundle)
                    }
                    alert.addButton(withTitle: String(localized: "Cancel Quit", bundle: L10n.bundle))
                    alert.addButton(withTitle: String(localized: "Quit Anyway", bundle: L10n.bundle))
                    let response = alert.runModal()
                    guard Self.shouldFinalizeQuitAfterUnpersistedOptOut(response: response) else {
                        quitting = false
                        model.cancelIncompleteShutdownForUserRetry()
                        configureShortcuts()
                        refreshMenu()
                        refreshQueueHUD()
                        if panel?.isVisible == true { watchForClickAway() }
                        NSApp.reply(toApplicationShouldTerminate: false)
                        return
                    }
                    await model.finalizeShutdownAfterUserConfirmedQuit()
                }
            }
            terminationConfirmed = true
            shortcuts.shutdown()
            if let localKeys { NSEvent.removeMonitor(localKeys); self.localKeys = nil }
            if let localActivityMonitor { NSEvent.removeMonitor(localActivityMonitor); self.localActivityMonitor = nil }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
