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
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model: AppModel
    private var statusItem: NSStatusItem?
    private var panel: PalettePanel?
    private var library: NSWindow?
    private var settings: NSWindow?
    private var onboarding: NSWindow?
    private let shortcuts = ShortcutRegistry()
    private var observers: [NSObjectProtocol] = []
    private var localKeys: Any?
    private var quitting = false
    private var recoveryPresented = false
    private var placingPalette = false
    private var subscriptions = Set<AnyCancellable>()
    init(fixtureMode: Bool, fixtureRecovery: Bool = false) { model = AppModel(fixtureMode: fixtureMode || fixtureRecovery, fixtureRecovery: fixtureRecovery); super.init() }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = makeMainMenu()
        model.onDismissPalette = { [weak self] in self?.dismissPalette(cancelPendingCopy: false) }
        model.onDismissOnboarding = { [weak self] in self?.onboarding?.orderOut(nil); self?.showPalette() }
        model.onTestShortcuts = { [weak self] in self?.showPalette() }
        // @Published emits before the new value is stored; refresh on the next main-queue turn.
        model.$captureState.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refreshMenu() }.store(in: &subscriptions)
        model.$queue.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refreshMenu() }.store(in: &subscriptions)
        model.$lifecycleSuspended.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refreshMenu() }.store(in: &subscriptions)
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
                    guard let self, self.model.recoveryMessage == nil, !self.model.state.settings.onboardingComplete else { return }
                    self.dismissPalette(); self.showOnboarding()
                }
                return
            }
            self.recoveryPresented = true
            Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, self.model.recoveryMessage != nil else { return }
                self.onboarding?.orderOut(nil)
                self.showPalette()
            }
        }.store(in: &subscriptions)
        model.onShowLibrary = { [weak self] in self?.showLibrary() }
        model.onShowSettings = { [weak self] in self?.showSettings() }
        shortcuts.onPalette = { [weak self] in self?.showPalette() }
        shortcuts.onNext = { [weak self] in self?.model.nextInQueue() }
        shortcuts.onRecordedShortcut = { NotificationCenter.default.post(name: .winnelRecordedShortcut, object: $0) }
        model.onShortcutRecording = { [weak self] in self?.shortcuts.recording = $0 }
        model.onApplyShortcuts = { [weak self] palette, next in
            guard let self else { return false }
            let applied = self.shortcuts.configure(palette: palette, next: next)
            if let error = self.shortcuts.error { self.model.status = error }
            self.updateShortcutLabels()
            return applied
        }
        configureShortcuts()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.imagePosition = .imageLeading
        statusItem = item; refreshMenu()
        model.onSettingsChanged = { [weak self] _ in self?.configureShortcuts(); self?.refreshMenu() }
        setupLifecycle()
        observers.append(DistributedNotificationCenter.default.addObserver(forName: .init(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.shortcuts.removeDisallowedBindings(); self?.configureShortcuts() }
        })
        localKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let handled = MainActor.assumeIsolated {
                guard let self else { return false }
                if self.panel?.isKeyWindow == true, self.panel?.attachedSheet == nil,
                   PaletteKeyboard.copiesPlainText(keyCode: keyCode, modifiers: event.modifierFlags,
                       hasMarkedText: (self.panel?.firstResponder as? NSTextView)?.hasMarkedText() == true) {
                    self.model.copySelected(asPlainText: true)
                    return true
                }
                guard keyCode == 53 else { return false }
                if (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true { return false }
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
            else if !model.state.settings.onboardingComplete { showOnboarding() }
            configureShortcuts(); refreshMenu()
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
    private func configureShortcuts() {
        guard !quitting else { return }
        let configuration = model.state.settings
        let palette = ShortcutSpec(keyCode: configuration.paletteShortcutKeyCode, modifiers: configuration.paletteShortcutModifiers)
        let next = ShortcutSpec(keyCode: configuration.nextShortcutKeyCode, modifiers: configuration.nextShortcutModifiers)
        // Saved bindings restore per action; only an interactive edit validates the pair as a unit.
        if !shortcuts.restore(palette: palette, next: next), let error = shortcuts.error { model.status = error }
        updateQueueShortcut(); updateShortcutLabels(); refreshMenu()
    }
    private func updateShortcutLabels() {
        model.activePaletteShortcut = shortcuts.activePalette?.displayName
        model.activeNextShortcut = shortcuts.activeNext?.displayName
    }
    private func updateQueueShortcut() {
        guard !quitting else { return }
        if !shortcuts.setNextEnabled(model.queue?.current != nil && !model.lifecycleSuspended), let error = shortcuts.error { model.status = error }
        updateShortcutLabels()
    }
    func refreshMenu() {
        let menu = NSMenu()
        // Explicit isEnabled values below must not be overridden by automatic validation.
        menu.autoenablesItems = false
        let state = model.captureState
        if let queue = model.queue {
            let count = queue.entries.count, position = min(queue.position + 1, count)
            let next = model.activeNextShortcut.map { " (\($0))" } ?? ""
            info(queue.isComplete ? (queue.mode == .copy ? String(localized: "Queue complete: \(count) items copied", bundle: L10n.bundle) : String(localized: "Queue complete: \(count) paste requests sent", bundle: L10n.bundle)) : String(localized: "Queue \(position) of \(count): \(WinnelStyle.displayText(String((queue.current?.item.textPreview ?? "").prefix(40))))", bundle: L10n.bundle), to: menu)
            add(queue.mode == .copy ? String(localized: "Copy Next Item", bundle: L10n.bundle) + next : String(localized: "Paste Next Item", bundle: L10n.bundle) + next, action: #selector(queueNext), to: menu).isEnabled = queue.current != nil
            add(String(localized: "Back", bundle: L10n.bundle), action: #selector(queueBack), to: menu).isEnabled = queue.position > 0
            add(String(localized: "Cancel Queue", bundle: L10n.bundle), action: #selector(queueCancel), to: menu)
            menu.addItem(.separator())
        }
        add(String(localized: "Open Winnel", bundle: L10n.bundle), action: #selector(openPalette), to: menu)
        add(String(localized: "Saved Stacks", bundle: L10n.bundle), action: #selector(openLibrary), to: menu)
        menu.addItem(.separator())
        info(state.label, to: menu)
        if model.lifecycleSuspended { add(String(localized: "Resume After Lock or Sleep", bundle: L10n.bundle), action: #selector(resumeFromSuspension), to: menu) }
        if !model.state.settings.captureEnabled { add(String(localized: "Turn On Capture", bundle: L10n.bundle), action: #selector(toggleCapture), to: menu) }
        else if !model.lifecycleSuspended { add(state == .active ? String(localized: "Pause Capture", bundle: L10n.bundle) : String(localized: "Resume Capture", bundle: L10n.bundle), action: #selector(toggleCapture), to: menu) }
        add(String(localized: "Settings…", bundle: L10n.bundle), action: #selector(openSettings), to: menu)
        menu.addItem(.separator()); add(String(localized: "Quit Winnel", bundle: L10n.bundle), action: #selector(quit), to: menu)
        statusItem?.menu = menu
        // The symbol is slashed whenever new copies are not being recorded.
        let symbol = state == .active ? "square.stack.3d.up" : "square.stack.3d.up.slash"
        statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: String(localized: "Winnel, \(state.label)", bundle: L10n.bundle))
        statusItem?.button?.title = model.queue.map { $0.isComplete ? " ✓" : String(localized: " \(min($0.position + 1, $0.entries.count))/\($0.entries.count)", bundle: L10n.bundle) } ?? ""
        statusItem?.button?.toolTip = String(localized: "Winnel clipboard history — \(state.label)", bundle: L10n.bundle)
    }
    @discardableResult private func add(_ title: String, action: Selector, to menu: NSMenu) -> NSMenuItem { let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self; menu.addItem(item); return item }
    private func info(_ title: String, to menu: NSMenu) { let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""); item.isEnabled = false; menu.addItem(item) }
    @objc private func queueNext() { model.nextInQueue() }
    @objc private func resumeFromSuspension() { model.endSuspensionFromUser() }
    @objc private func queueBack() { model.backInQueue() }
    @objc private func queueCancel() { model.cancelQueue() }
    @objc private func openPalette() { showPalette() }
    @objc private func openLibrary() { showLibrary() }
    @objc private func openSettings() { showSettings() }
    @objc private func toggleCapture() { if !model.state.settings.captureEnabled { model.enableCapture() } else if model.captureState == .active { model.pause(until: nil) } else { model.resumeCaptureFromUser() } }
    @objc private func quit() { NSApp.terminate(nil) }
    func showPalette() {
        guard NSApp.modalWindow == nil else { return }
        model.capturePaletteTarget()
        // Only a fresh opening starts a new session. Re-focusing a visible palette, or opening it
        // while a sheet still depends on the shared selection, keeps the user's query and selection.
        let inFront = panel?.isVisible == true && panel?.isOnActiveSpace == true
        if !inFront, panel?.attachedSheet == nil, library?.attachedSheet == nil { model.prepareForPaletteOpen() }
        else { model.requestPaletteFocus() }
        let createdPanel = panel == nil
        if panel == nil {
            let storedSize = UserDefaults.standard.string(forKey: "paletteSize").map(NSSizeFromString) ?? NSSize(width: 760, height: 600)
            let size = NSSize(width: max(620, min(storedSize.width, 1000)), height: max(420, min(storedSize.height, 900)))
            let window = PalettePanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
            window.contentMinSize = NSSize(width: 620, height: 420)
            window.title = String(localized: "Winnel", bundle: L10n.bundle); window.level = .floating; window.isFloatingPanel = true
            window.hidesOnDeactivate = false; window.isReleasedWhenClosed = false; window.isRestorable = false
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            window.contentView = NSHostingView(rootView: PaletteView(model: model)); window.delegate = self; panel = window
        }
        // A newly created panel is always placed, even while a Library sheet keeps the selection.
        if let panel, !inFront, panel.attachedSheet == nil, library?.attachedSheet == nil || createdPanel {
            let saved = UserDefaults.standard.string(forKey: "paletteSize").map(NSSizeFromString) ?? NSSize(width: 760, height: 600)
            let content = NSRect(origin: .zero, size: NSSize(width: max(620, min(saved.width, 1000)), height: max(420, min(saved.height, 900))))
            let size = panel.frameRect(forContentRect: content).size
            if let frame = PalettePlacement.frame(size: size, pointer: NSEvent.mouseLocation,
                displays: NSScreen.screens.map { .init(frame: $0.frame, visibleFrame: $0.visibleFrame) }) {
                placingPalette = true
                panel.setFrame(frame, display: false)
                placingPalette = false
            }
        }
        panel?.makeKeyAndOrderFront(nil)
    }
    func dismissPalette(cancelPendingCopy: Bool = true) { if cancelPendingCopy { model.cancelPendingClipboardAction() }; panel?.orderOut(nil) }
    func showLibrary() { dismissPalette(); if library == nil { library = makeWindow(title: String(localized: "Saved Stacks", bundle: L10n.bundle), size: .init(width: 960, height: 680), view: LibraryView(model: model)) }; NSApp.activate(ignoringOtherApps: true); library?.makeKeyAndOrderFront(nil) }
    func showSettings() { dismissPalette(); if settings == nil { settings = makeWindow(title: String(localized: "Winnel Settings", bundle: L10n.bundle), size: .init(width: 720, height: 700), view: SettingsView(model: model)) }; NSApp.activate(ignoringOtherApps: true); settings?.makeKeyAndOrderFront(nil) }
    func showOnboarding() { if onboarding == nil { onboarding = makeWindow(title: String(localized: "Welcome to Winnel", bundle: L10n.bundle), size: .init(width: 680, height: 580), view: OnboardingView(model: model)) }; NSApp.activate(ignoringOtherApps: true); onboarding?.makeKeyAndOrderFront(nil) }
    private func makeWindow<V: View>(title: String, size: NSSize, view: V) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = title; window.contentView = NSHostingView(rootView: view); window.isReleasedWhenClosed = false; window.isRestorable = false; window.center(); return window
    }
    func windowDidResize(_ notification: Notification) { if !placingPalette, let window = notification.object as? NSWindow, window === panel { UserDefaults.standard.set(NSStringFromSize(window.contentLayoutRect.size), forKey: "paletteSize") } }
    func windowWillClose(_ notification: Notification) { if let window = notification.object as? NSWindow, window === panel { model.cancelPendingClipboardAction() } }
    private func setupLifecycle() {
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.model.handleLifecycleSuspension(); self?.dismissPalette(); self?.refreshMenu() } })
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.model.resumeAfterWake(); self?.refreshMenu() } })
        }
        observers.append(DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.model.handleLifecycleSuspension(screenLocked: true); self?.dismissPalette() } })
        observers.append(DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.model.handleScreenUnlocked(); self?.refreshMenu() } })
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitting else { return .terminateNow }; quitting = true; shortcuts.shutdown()
        Task { await model.shutdown(); NSApp.reply(toApplicationShouldTerminate: true) }; return .terminateLater
    }
}
