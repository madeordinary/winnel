import AppKit
@preconcurrency import Carbon

struct ShortcutSpec: Codable, Equatable, Hashable {
    var keyCode: UInt32
    var modifiers: UInt32
    static let palette = ShortcutSpec(keyCode: 49, modifiers: UInt32(cmdKey | shiftKey))
    static let next = ShortcutSpec(keyCode: 45, modifiers: UInt32(cmdKey | shiftKey))
    static let supportedModifiers = UInt32(cmdKey | controlKey | optionKey | shiftKey)
    init(keyCode: UInt32, modifiers: UInt32) { self.keyCode = keyCode; self.modifiers = modifiers }
    init(event: NSEvent) {
        keyCode = UInt32(event.keyCode)
        modifiers = 0
        for (flag, carbon): (NSEvent.ModifierFlags, Int) in [(.command, cmdKey), (.control, controlKey), (.option, optionKey), (.shift, shiftKey)] {
            if event.modifierFlags.contains(flag) { modifiers |= UInt32(carbon) }
        }
    }
    @MainActor var displayName: String {
        let labels: [(Int, String)] = [(controlKey, String(localized: "Control", bundle: L10n.bundle)), (optionKey, String(localized: "Option", bundle: L10n.bundle)), (shiftKey, String(localized: "Shift", bundle: L10n.bundle)), (cmdKey, String(localized: "Command", bundle: L10n.bundle))]
        let keys = labels.filter { modifiers & UInt32($0.0) != 0 }.map(\.1)
        return (keys + [Self.keyLabel(keyCode)]).joined(separator: "–")
    }
    @MainActor static func keyLabel(_ code: UInt32) -> String {
        let special: [UInt32: String] = [49: String(localized: "Space", bundle: L10n.bundle), 36: String(localized: "Return", bundle: L10n.bundle), 48: String(localized: "Tab", bundle: L10n.bundle), 53: String(localized: "Escape", bundle: L10n.bundle), 51: String(localized: "Delete", bundle: L10n.bundle), 76: String(localized: "Enter", bundle: L10n.bundle), 117: String(localized: "Forward Delete", bundle: L10n.bundle),
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20"]
        if let label = special[code] { return label }
        return layoutCharacter(code)?.uppercased() ?? String(localized: "Key \(code)", bundle: L10n.bundle)
    }
    @MainActor static func layoutCharacter(_ code: UInt32) -> String? {
        guard code <= 127, let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue()
        // The layout bytes are borrowed from the input source; keep it alive through the call.
        return withExtendedLifetime(source) { () -> String? in
            guard let bytes = CFDataGetBytePtr(data) else { return nil }
            let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
            var dead: UInt32 = 0, length = 0
            var characters = [UniChar](repeating: 0, count: 8)
            let result = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, characters.count, &length, &characters)
            guard result == noErr, length > 0 else { return nil }
            return String(utf16CodeUnits: characters, count: length)
        }
    }
    /// Reject unmodified typing/navigation and common editing/application shortcuts.
    /// OS registration cannot detect every shortcut claimed by another app.
    @MainActor var isAllowed: Bool {
        isAllowed(character: Self.layoutCharacter(keyCode))
    }
    func isAllowed(character: String?) -> Bool {
        guard keyCode <= 127, modifiers & ~Self.supportedModifiers == 0,
              modifiers & UInt32(cmdKey | controlKey) != 0,
              ![36, 48, 51, 53, 76, 115, 116, 117, 119, 121, 123, 124, 125, 126].contains(keyCode) else { return false }
        let editingModifiers = [UInt32(cmdKey), UInt32(cmdKey | shiftKey)]
        if editingModifiers.contains(modifiers) {
            // Editing commands, plus the palette's own (⌘S, ⌘P, ⌘E, ⌘K, ⌘Y, ⌘[, ⌘], ⌘1–9).
            if [0, 6, 7, 8, 9, 12, 13, 46, 4, 43, 1, 35, 14, 40, 16, 33, 30, 18, 19, 20, 21, 23, 22, 26, 28, 25].contains(keyCode) { return false }
            if let character, ["a", "z", "x", "c", "v", "q", "w", "m", "h", ",", "s", "p", "e", "k", "y", "[", "]", "1", "2", "3", "4", "5", "6", "7", "8", "9"].contains(character.lowercased()) { return false }
        }
        if [UInt32(controlKey), UInt32(controlKey | shiftKey)].contains(modifiers) {
            // AppKit text movement/editing and cancellation in terminal-style editors.
            if [0, 11, 8, 2, 14, 3, 4, 40, 37, 45, 31, 35, 17, 32, 9, 13, 16, 6].contains(keyCode) { return false }
            if let character, ["a", "b", "c", "d", "e", "f", "h", "k", "l", "n", "o", "p", "t", "u", "v", "w", "y", "z"].contains(character.lowercased()) { return false }
        }
        if keyCode == 49 && [UInt32(cmdKey), UInt32(controlKey)].contains(modifiers) { return false }
        return true
    }
}

@MainActor protocol HotKeyBackend {
    func register(_ shortcut: ShortcutSpec, id: UInt32) -> Bool
    func unregister(id: UInt32)
}
@MainActor private final class CarbonHotKeyBackend: HotKeyBackend {
    private var references: [UInt32: EventHotKeyRef] = [:]
    func register(_ shortcut: ShortcutSpec, id: UInt32) -> Bool {
        var reference: EventHotKeyRef?
        guard RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, EventHotKeyID(signature: 0x57696e6e, id: id), GetApplicationEventTarget(), 0, &reference) == noErr, let reference else { return false }
        references[id] = reference; return true
    }
    func unregister(id: UInt32) { if let reference = references.removeValue(forKey: id) { UnregisterEventHotKey(reference) } }
}

@MainActor final class ShortcutRegistry {
    private enum Action { case palette, next }
    private struct Registration { var spec: ShortcutSpec; var action: Action }
    private let backend: any HotKeyBackend
    private var registrations: [UInt32: Registration] = [:]
    private var configuredPair: (ShortcutSpec, ShortcutSpec)?
    private var nextID: UInt32 = 1
    private var handler: EventHandlerRef?
    /// False when the Carbon event handler could not be installed: registered keys would never fire.
    private(set) var deliveryAvailable = true
    private var nextEnabled = false
    var recording = false
    var activePalette: ShortcutSpec? { registrations.values.first { $0.action == .palette }?.spec }
    var activeNext: ShortcutSpec? { registrations.values.first { $0.action == .next }?.spec }
    var onPalette: () -> Void = {}
    var onNext: () -> Void = {}
    var onRecordedShortcut: (ShortcutSpec) -> Void = { _ in }
    private(set) var error: String?
    init(backend: (any HotKeyBackend)? = nil) {
        self.backend = backend ?? CarbonHotKeyBackend()
        if backend != nil { return }
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier) == noErr,
                  identifier.signature == 0x57696e6e else { return OSStatus(eventNotHandledErr) }
            let registry = Unmanaged<ShortcutRegistry>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { registry.invoke(id: identifier.id) }
            return noErr
        }, 1, &event, context, &handler)
        deliveryAvailable = status == noErr
    }
    func invoke(id: UInt32) {
        guard let registration = registrations[id] else { return }
        if recording { onRecordedShortcut(registration.spec); return }
        if registration.action == .palette { onPalette() } else if nextEnabled { onNext() }
    }
    /// Stage replacements while old bindings stay live. Reuse registrations by spec to
    /// support swapping Open/Next; a failed stage removes only its own new registrations.
    @discardableResult func configure(palette: ShortcutSpec, next: ShortcutSpec, validateInactiveNext: Bool = true) -> Bool {
        guard deliveryAvailable else { error = Self.deliveryError; return false }
        guard palette != next, palette.isAllowed, next.isAllowed else {
            error = String(localized: "Choose distinct shortcuts with Command or Control. Editing and system navigation keys are reserved.", bundle: L10n.bundle); return false
        }
        if configuredPair?.0 == palette, configuredPair?.1 == next, activePalette == palette,
           nextEnabled ? activeNext == next : activeNext == nil { error = nil; return true }
        var staged: [UInt32: Registration] = [:]
        var created: [UInt32] = []
        let requested: [(ShortcutSpec, Action)] = [(palette, .palette)] + ((nextEnabled || validateInactiveNext) ? [(next, .next)] : [])
        for (spec, action) in requested {
            if let existing = registrations.first(where: { $0.value.spec == spec }) {
                staged[existing.key] = .init(spec: spec, action: action)
            } else {
                let id = nextID; nextID += 1
                guard backend.register(spec, id: id) else {
                    created.forEach { backend.unregister(id: $0) }
                    error = String(localized: "A shortcut is unavailable. Existing working shortcuts remain unchanged. Try a different combination.", bundle: L10n.bundle)
                    return false
                }
                created.append(id); staged[id] = .init(spec: spec, action: action)
            }
        }
        for id in registrations.keys where staged[id] == nil { backend.unregister(id: id) }
        if !nextEnabled {
            for (id, registration) in staged where registration.action == .next { backend.unregister(id: id); staged.removeValue(forKey: id) }
        }
        registrations = staged; configuredPair = (palette, next); error = nil
        return true
    }
    @discardableResult func setNextEnabled(_ enabled: Bool) -> Bool {
        guard enabled != nextEnabled || (enabled && activeNext == nil) else { return true }
        nextEnabled = enabled
        if !enabled {
            for (id, registration) in registrations where registration.action == .next { backend.unregister(id: id); registrations.removeValue(forKey: id) }
            return true
        }
        // Next registers on its own, so a taken Open shortcut never blocks it.
        guard let pair = configuredPair, deliveryAvailable else { return false }
        let success = replace(.next, with: pair.1)
        error = success ? nil : String(localized: "Next shortcut unavailable. Use Next in Winnel or its menu-bar menu, or choose another shortcut.", bundle: L10n.bundle)
        return success
    }
    /// Restores saved bindings at launch or after recovery. Unlike an interactive edit, each
    /// action succeeds or fails on its own: a taken inactive Next never rolls back a valid Open.
    @discardableResult func restore(palette: ShortcutSpec, next: ShortcutSpec) -> Bool {
        guard deliveryAvailable else { error = Self.deliveryError; return false }
        let open = palette.isAllowed ? palette : .palette
        var queueNext = next.isAllowed ? next : .next
        if open == queueNext { queueNext = open == .next ? .palette : .next }
        configuredPair = (open, queueNext)
        var success = replace(.palette, with: open)
        if nextEnabled { success = replace(.next, with: queueNext) && success }
        error = success ? nil : String(localized: "A shortcut is unavailable. Existing working shortcuts remain unchanged. Try a different combination.", bundle: L10n.bundle)
        return success
    }
    /// Moves one action to a new combination, keeping its old registration until the new one works.
    private func replace(_ action: Action, with spec: ShortcutSpec) -> Bool {
        let current = registrations.first { $0.value.action == action }
        if current?.value.spec == spec { return true }
        if let other = registrations.first(where: { $0.value.spec == spec }) {
            // Only Open may take over a combination, and only from Next (a swap). Next never takes
            // the working Open binding, which could otherwise leave neither action bound.
            guard action == .palette else { return false }
            registrations[other.key] = .init(spec: spec, action: action)
            if let current { backend.unregister(id: current.key); registrations.removeValue(forKey: current.key) }
            return true
        }
        let id = nextID; nextID += 1
        guard backend.register(spec, id: id) else { return false }
        if let current { backend.unregister(id: current.key); registrations.removeValue(forKey: current.key) }
        registrations[id] = .init(spec: spec, action: action)
        return true
    }
    private static var deliveryError: String { String(localized: "Global shortcuts are unavailable. Open Winnel from its menu-bar icon instead.", bundle: L10n.bundle) }
    func unregister() { for id in registrations.keys { backend.unregister(id: id) }; registrations.removeAll() }
    func removeDisallowedBindings() {
        for (id, registration) in registrations where !registration.spec.isAllowed { backend.unregister(id: id); registrations.removeValue(forKey: id) }
    }
    func shutdown() { unregister(); if let handler { RemoveEventHandler(handler); self.handler = nil } }
}
