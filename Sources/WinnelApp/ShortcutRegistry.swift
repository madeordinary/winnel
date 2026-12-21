import AppKit
@preconcurrency import Carbon

struct ShortcutSpec: Codable, Equatable, Hashable, Sendable {
    var keyCode: UInt32
    var modifiers: UInt32
    /// Default Open shortcut: Option-Command-V (one-handed, avoids macOS Spotlight/system symbolic hotkeys).
    static let palette = ShortcutSpec(keyCode: 9, modifiers: UInt32(optionKey | cmdKey))
    /// Default Queue Next shortcut: Option-Command-N (active only while a queue has an item ready).
    static let next = ShortcutSpec(keyCode: 45, modifiers: UInt32(optionKey | cmdKey))
    /// Shipped v0.1.0–v0.1.2 default Open shortcut, which conflicts with macOS 26/27 symbolic hotkeys.
    static let legacyPalette = ShortcutSpec(keyCode: 49, modifiers: UInt32(cmdKey | shiftKey))
    static let controlCommandV = ShortcutSpec(keyCode: 9, modifiers: UInt32(controlKey | cmdKey))
    static let commandShiftV = ShortcutSpec(keyCode: 9, modifiers: UInt32(shiftKey | cmdKey))
    static let commandShiftC = ShortcutSpec(keyCode: 8, modifiers: UInt32(shiftKey | cmdKey))
    static let openPresets: [ShortcutSpec] = [.palette, .commandShiftV, .controlCommandV, .commandShiftC]
    static let supportedModifiers = UInt32(cmdKey | controlKey | optionKey | shiftKey)
    static let functionKeyCodes: Set<UInt32> = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
    static let keypadKeyCodes: Set<UInt32> = [65, 67, 69, 71, 75, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92, 95]

    init(keyCode: UInt32, modifiers: UInt32) { self.keyCode = keyCode; self.modifiers = modifiers }

    /// Rejects Globe/Fn chords on regular keys so a system chord such as 🌐⌃F is never recorded as ⌃F.
    init?(event: NSEvent) {
        let code = UInt32(event.keyCode)
        if event.modifierFlags.contains(.function), !Self.functionKeyCodes.contains(code) { return nil }
        keyCode = code
        modifiers = 0
        for (flag, carbon): (NSEvent.ModifierFlags, Int) in [(.command, cmdKey), (.control, controlKey), (.option, optionKey), (.shift, shiftKey)] {
            if event.modifierFlags.contains(flag) { modifiers |= UInt32(carbon) }
        }
    }

    @MainActor var displayName: String {
        displayName(unshiftedCharacter: Self.layoutCharacter(keyCode), commandCharacter: Self.commandLayoutCharacter(keyCode))
    }

    func displayName(unshiftedCharacter: String?, commandCharacter: String? = nil) -> String {
        let labels: [(Int, String)] = [
            (controlKey, String(localized: "Control", bundle: L10n.bundle)),
            (optionKey, String(localized: "Option", bundle: L10n.bundle)),
            (shiftKey, String(localized: "Shift", bundle: L10n.bundle)),
            (cmdKey, String(localized: "Command", bundle: L10n.bundle))
        ]
        let keys = labels.filter { modifiers & UInt32($0.0) != 0 }.map(\.1)
        return (keys + [keyLabel(unshiftedCharacter: unshiftedCharacter, commandCharacter: commandCharacter)]).joined(separator: "–")
    }

    /// Compact macOS glyph representation (e.g. "⌥⌘V", "⇧⌘Space") for visual UI; use `displayName` for VoiceOver.
    @MainActor var symbolDisplayName: String {
        keycapTokens.joined()
    }

    func symbolDisplayName(unshiftedCharacter: String?, commandCharacter: String? = nil) -> String {
        keycapTokens(unshiftedCharacter: unshiftedCharacter, commandCharacter: commandCharacter).joined()
    }

    @MainActor var keycapTokens: [String] {
        keycapTokens(unshiftedCharacter: Self.layoutCharacter(keyCode), commandCharacter: Self.commandLayoutCharacter(keyCode))
    }

    func keycapTokens(unshiftedCharacter: String?, commandCharacter: String? = nil) -> [String] {
        let symbols: [(Int, String)] = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
        let mods = symbols.filter { modifiers & UInt32($0.0) != 0 }.map(\.1)
        return mods + [keyLabel(unshiftedCharacter: unshiftedCharacter, commandCharacter: commandCharacter)]
    }

    func activeCharacter(unshiftedCharacter: String?, commandCharacter: String?) -> String? {
        modifiers & UInt32(cmdKey) != 0 ? (commandCharacter ?? unshiftedCharacter) : unshiftedCharacter
    }

    func keyLabel(unshiftedCharacter: String?, commandCharacter: String? = nil) -> String {
        Self.keyLabel(keyCode, character: activeCharacter(unshiftedCharacter: unshiftedCharacter, commandCharacter: commandCharacter))
    }

    /// Native NSMenuItem equivalent only when the currently selected keyboard layout unambiguously matches
    /// both the unshifted ASCII-capable label and the Command-modified layer (avoiding Dvorak–QWERTY ⌘ and
    /// non-ASCII divergence). Keypad and function keys always fall back to display-only suffixes.
    @MainActor var menuKeyEquivalent: (key: String, modifiers: NSEvent.ModifierFlags)? {
        let cmdShiftState = UInt32(cmdKey >> 8)
        return menuKeyEquivalent(
            currentUnshifted: Self.currentLayoutCharacter(keyCode),
            currentCommand: Self.currentLayoutCharacter(keyCode, modifierKeyState: cmdShiftState),
            asciiUnshifted: Self.layoutCharacter(keyCode)
        )
    }

    func menuKeyEquivalent(currentUnshifted: String?, currentCommand: String?, asciiUnshifted: String?) -> (key: String, modifiers: NSEvent.ModifierFlags)? {
        guard !Self.functionKeyCodes.contains(keyCode), !Self.keypadKeyCodes.contains(keyCode) else { return nil }
        let key: String
        if keyCode == 49 {
            key = " "
        } else if let current = currentUnshifted,
                  let ascii = asciiUnshifted,
                  current.lowercased() == ascii.lowercased(),
                  (modifiers & UInt32(cmdKey) == 0 || currentCommand?.lowercased() == current.lowercased()),
                  current.unicodeScalars.count == 1,
                  let scalar = current.unicodeScalars.first, scalar.value >= 0x21, scalar.value != 0x7F {
            key = current.lowercased()
        } else {
            return nil
        }
        var flags: NSEvent.ModifierFlags = []
        if modifiers & UInt32(controlKey) != 0 { flags.insert(.control) }
        if modifiers & UInt32(optionKey) != 0 { flags.insert(.option) }
        if modifiers & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        if modifiers & UInt32(cmdKey) != 0 { flags.insert(.command) }
        guard !flags.isEmpty else { return nil }
        return (key, flags)
    }

    @MainActor static func keyLabel(_ code: UInt32, modifiers: UInt32 = 0) -> String {
        let character = modifiers & UInt32(cmdKey) != 0
            ? (commandLayoutCharacter(code) ?? layoutCharacter(code))
            : layoutCharacter(code)
        return keyLabel(code, character: character)
    }

    static func keyLabel(_ code: UInt32, character: String?) -> String {
        let special: [UInt32: String] = [
            49: String(localized: "Space", bundle: L10n.bundle),
            36: String(localized: "Return", bundle: L10n.bundle),
            48: String(localized: "Tab", bundle: L10n.bundle),
            53: String(localized: "Escape", bundle: L10n.bundle),
            51: String(localized: "Delete", bundle: L10n.bundle),
            76: String(localized: "Enter", bundle: L10n.bundle),
            117: String(localized: "Forward Delete", bundle: L10n.bundle),
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10",
            103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
            65: String(localized: "Keypad Decimal", bundle: L10n.bundle),
            67: String(localized: "Keypad *", bundle: L10n.bundle),
            69: String(localized: "Keypad +", bundle: L10n.bundle),
            71: String(localized: "Keypad Clear", bundle: L10n.bundle),
            75: String(localized: "Keypad /", bundle: L10n.bundle),
            78: String(localized: "Keypad -", bundle: L10n.bundle),
            81: String(localized: "Keypad =", bundle: L10n.bundle),
            82: String(localized: "Keypad 0", bundle: L10n.bundle),
            83: String(localized: "Keypad 1", bundle: L10n.bundle),
            84: String(localized: "Keypad 2", bundle: L10n.bundle),
            85: String(localized: "Keypad 3", bundle: L10n.bundle),
            86: String(localized: "Keypad 4", bundle: L10n.bundle),
            87: String(localized: "Keypad 5", bundle: L10n.bundle),
            88: String(localized: "Keypad 6", bundle: L10n.bundle),
            89: String(localized: "Keypad 7", bundle: L10n.bundle),
            91: String(localized: "Keypad 8", bundle: L10n.bundle),
            92: String(localized: "Keypad 9", bundle: L10n.bundle),
            95: String(localized: "Keypad ,", bundle: L10n.bundle)
        ]
        if let label = special[code] { return label }
        return character?.uppercased() ?? String(localized: "Key \(code)", bundle: L10n.bundle)
    }

    @MainActor static func commandLayoutCharacter(_ code: UInt32) -> String? {
        let cmdShiftState = UInt32(cmdKey >> 8)
        return commandLayoutCharacter(
            currentCommand: currentLayoutCharacter(code, modifierKeyState: cmdShiftState),
            asciiCommand: layoutCharacter(code, modifierKeyState: cmdShiftState)
        )
    }

    @MainActor static func commandShiftLayoutCharacter(_ code: UInt32) -> String? {
        let shiftState = UInt32((cmdKey | shiftKey) >> 8)
        return commandLayoutCharacter(
            currentCommand: currentLayoutCharacter(code, modifierKeyState: shiftState),
            asciiCommand: layoutCharacter(code, modifierKeyState: shiftState)
        )
    }

    @MainActor static func controlLayoutCharacter(_ code: UInt32) -> String? {
        guard !Self.functionKeyCodes.contains(code), !Self.keypadKeyCodes.contains(code) else { return nil }
        let controlState = UInt32(controlKey >> 8)
        let raw = commandLayoutCharacter(
            currentCommand: currentLayoutCharacter(code, modifierKeyState: controlState),
            asciiCommand: layoutCharacter(code, modifierKeyState: controlState)
        )
        return decodedControlCharacter(raw)
    }

    static func decodedControlCharacter(_ value: String?) -> String? {
        guard let value, value.unicodeScalars.count == 1, let scalar = value.unicodeScalars.first else { return value }
        if scalar.value >= 1, scalar.value <= 26, let letter = UnicodeScalar(scalar.value + 96) {
            return String(letter)
        }
        return value
    }

    static func commandLayoutCharacter(currentCommand: String?, asciiCommand: String?) -> String? {
        currentCommand ?? asciiCommand
    }

    @MainActor static func layoutCharacter(_ code: UInt32, modifierKeyState: UInt32 = 0) -> String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() else { return nil }
        return character(for: code, source: source, modifierKeyState: modifierKeyState)
    }

    @MainActor static func currentLayoutCharacter(_ code: UInt32, modifierKeyState: UInt32 = 0) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { return nil }
        return character(for: code, source: source, modifierKeyState: modifierKeyState)
    }

    @MainActor private static func character(for code: UInt32, source: TISInputSource, modifierKeyState: UInt32 = 0) -> String? {
        guard code <= 127,
              let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue()
        // The layout bytes are borrowed from the input source; keep it alive through the call.
        return withExtendedLifetime(source) { () -> String? in
            guard let bytes = CFDataGetBytePtr(data) else { return nil }
            let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
            var dead: UInt32 = 0, length = 0
            var characters = [UniChar](repeating: 0, count: 8)
            let result = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), modifierKeyState, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, characters.count, &length, &characters)
            guard result == noErr, length > 0 else { return nil }
            return String(utf16CodeUnits: characters, count: length)
        }
    }

    /// Reject unmodified typing/navigation and common editing/application shortcuts.
    /// OS registration cannot detect every shortcut claimed by another app.
    @MainActor var isAllowed: Bool {
        isAllowed(
            character: Self.layoutCharacter(keyCode),
            commandCharacter: Self.commandLayoutCharacter(keyCode),
            commandShiftCharacter: Self.commandShiftLayoutCharacter(keyCode),
            controlCharacter: Self.controlLayoutCharacter(keyCode)
        )
    }

    func isAllowed(character: String?, commandCharacter: String? = nil, commandShiftCharacter: String? = nil, controlCharacter: String? = nil) -> Bool {
        guard keyCode <= 127, modifiers & ~Self.supportedModifiers == 0,
              modifiers & UInt32(cmdKey | controlKey) != 0,
              ![36, 48, 51, 53, 76, 115, 116, 117, 119, 121, 123, 124, 125, 126].contains(keyCode) else { return false }
        let lower = activeCharacter(unshiftedCharacter: character, commandCharacter: commandCharacter)?.lowercased()
        if modifiers == UInt32(cmdKey) {
            // Single-Command editing, app commands, and the palette's own shortcuts (⌘S, ⌘P, ⌘E, ⌘K, ⌘Y, ⌘[, ⌘], ⌘1–9).
            if [0, 6, 7, 8, 9, 12, 13, 46, 4, 43, 1, 35, 14, 40, 16, 33, 30, 18, 19, 20, 21, 23, 22, 26, 28, 25].contains(keyCode) { return false }
            if let lower, ["a", "z", "x", "c", "v", "q", "w", "m", "h", ",", "s", "p", "e", "k", "y", "[", "]", "1", "2", "3", "4", "5", "6", "7", "8", "9"].contains(lower) { return false }
        }
        if modifiers == UInt32(cmdKey | shiftKey) {
            // Universal Command-Shift editing, system, and tab-navigation commands (Redo, Log Out, Screenshots, Previous/Next Tab).
            // Familiar clipboard chords such as ⇧⌘V and ⇧⌘C remain selectable; live macOS claims like ⇧⌘Space are checked separately.
            if [6, 12, 20, 21, 23, 22, 33, 30].contains(keyCode) { return false }
            let reservedShiftCommand: Set<String> = ["z", "q", "3", "4", "5", "6", "[", "]"]
            if let lower, reservedShiftCommand.contains(lower) { return false }
            if let shiftLower = commandShiftCharacter?.lowercased(), reservedShiftCommand.contains(shiftLower) { return false }
        }
        if [UInt32(controlKey), UInt32(controlKey | shiftKey)].contains(modifiers) {
            // AppKit text movement/selection (including ^V / ^⇧V pageDownAndModifySelection:) and terminal control keys.
            if [0, 11, 8, 2, 14, 3, 4, 40, 37, 45, 31, 35, 17, 32, 9, 13, 16, 6].contains(keyCode) { return false }
            let reservedControl: Set<String> = ["a", "b", "c", "d", "e", "f", "h", "k", "l", "n", "o", "p", "t", "u", "v", "w", "y", "z"]
            if let lower, reservedControl.contains(lower) { return false }
            if !Self.functionKeyCodes.contains(keyCode), !Self.keypadKeyCodes.contains(keyCode),
               let controlLower = Self.decodedControlCharacter(controlCharacter)?.lowercased(),
               reservedControl.contains(controlLower) { return false }
        }
        if keyCode == 49 && [UInt32(cmdKey), UInt32(controlKey)].contains(modifiers) { return false }
        return true
    }

    /// Non-blocking heads-up for well-known app conventions on valid shortcuts.
    @MainActor var advisoryNote: String? {
        advisoryNote(
            unshiftedCharacter: Self.layoutCharacter(keyCode),
            commandCharacter: Self.commandLayoutCharacter(keyCode)
        )
    }

    func advisoryNote(unshiftedCharacter: String?, commandCharacter: String? = nil) -> String? {
        let lower = activeCharacter(unshiftedCharacter: unshiftedCharacter, commandCharacter: commandCharacter)?.lowercased()
        if modifiers == UInt32(cmdKey | shiftKey), (lower == "v" || (lower == nil && keyCode == 9)) {
            return String(localized: "Some apps use ⇧⌘V for Paste and Match Style.", bundle: L10n.bundle)
        }
        if modifiers == UInt32(cmdKey | optionKey), (lower == "v" || (lower == nil && keyCode == 9)) {
            return String(localized: "Finder uses ⌥⌘V for Move Item Here.", bundle: L10n.bundle)
        }
        if modifiers == UInt32(cmdKey | shiftKey), (lower == "c" || (lower == nil && keyCode == 8)) {
            return String(localized: "Finder uses ⇧⌘C for Computer, and some browsers use it for Developer Tools.", bundle: L10n.bundle)
        }
        if modifiers == UInt32(cmdKey | controlKey), (lower == "n" || (lower == nil && keyCode == 45)) {
            return String(localized: "Finder uses ⌃⌘N for New Folder with Selection.", bundle: L10n.bundle)
        }
        if modifiers == UInt32(cmdKey | optionKey), (lower == "n" || (lower == nil && keyCode == 45)) {
            return String(localized: "Finder uses ⌥⌘N for New Smart Folder.", bundle: L10n.bundle)
        }
        if modifiers == UInt32(cmdKey | shiftKey), (lower == "n" || (lower == nil && keyCode == 45)) {
            return String(localized: "Some apps use ⇧⌘N for New Folder or New Private Window.", bundle: L10n.bundle)
        }
        return nil
    }
}

enum SystemHotKeySnapshot: Equatable, Sendable {
    case available(Set<ShortcutSpec>)
    case unavailable(OSStatus)

    var hotKeys: Set<ShortcutSpec> {
        if case .available(let set) = self { return set }
        return []
    }
    var isUnavailable: Bool {
        if case .unavailable = self { return true }
        return false
    }
    func contains(_ spec: ShortcutSpec) -> Bool {
        if case .available(let set) = self { return set.contains(spec) }
        return false
    }
}

enum HotKeyRegistrationResult: Equatable, Sendable {
    case registered
    case alreadyRegistered
    case failed(OSStatus)

    var isRegistered: Bool { self == .registered }
}

@MainActor protocol HotKeyBackend {
    func register(_ shortcut: ShortcutSpec, id: UInt32) -> HotKeyRegistrationResult
    func unregister(id: UInt32)
    func systemHotKeys() -> SystemHotKeySnapshot
}

@MainActor private final class CarbonHotKeyBackend: HotKeyBackend {
    private var references: [UInt32: EventHotKeyRef] = [:]

    func register(_ shortcut: ShortcutSpec, id: UInt32) -> HotKeyRegistrationResult {
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(
            shortcut.keyCode,
            shortcut.modifiers,
            EventHotKeyID(signature: 0x57696e6e, id: id),
            GetApplicationEventTarget(),
            OptionBits(kEventHotKeyExclusive),
            &reference
        )
        if status == noErr, let reference {
            references[id] = reference
            return .registered
        }
        if status == OSStatus(eventHotKeyExistsErr) { return .alreadyRegistered }
        return .failed(status)
    }

    func unregister(id: UInt32) {
        if let reference = references.removeValue(forKey: id) { UnregisterEventHotKey(reference) }
    }

    func systemHotKeys() -> SystemHotKeySnapshot {
        var array: Unmanaged<CFArray>?
        let status = CopySymbolicHotKeys(&array)
        guard status == noErr else { return .unavailable(status) }
        guard let list = array?.takeRetainedValue() as? [[String: Any]] else { return .unavailable(OSStatus(paramErr)) }
        var hotKeys: Set<ShortcutSpec> = []
        let fnMask = Int(kEventKeyModifierFnMask)
        let supported = Int(ShortcutSpec.supportedModifiers)
        for entry in list {
            guard (entry[kHISymbolicHotKeyEnabled as String] as? NSNumber)?.boolValue == true,
                  let code = (entry[kHISymbolicHotKeyCode as String] as? NSNumber)?.intValue,
                  code >= 0, code <= 127,
                  let rawModifiers = (entry[kHISymbolicHotKeyModifiers as String] as? NSNumber)?.intValue else { continue }
            let keyCode = UInt32(code)
            // macOS attaches kEventKeyModifierFnMask to F1–F20 automatically; for non-function keys it means Globe/Fn (e.g. Window Tiling).
            let normalized = ShortcutSpec.functionKeyCodes.contains(keyCode) ? (rawModifiers & ~fnMask) : rawModifiers
            guard normalized != 0, normalized & ~supported == 0 else { continue }
            hotKeys.insert(ShortcutSpec(keyCode: keyCode, modifiers: UInt32(normalized)))
        }
        return .available(hotKeys)
    }
}

@MainActor final class ShortcutRegistry {
    enum Action: Equatable, Hashable, Sendable { case palette, next }
    enum Mode: Equatable, Sendable { case active, recording, testing }
    enum ActionIssue: Equatable, Sendable {
        case usedBySystem
        case alreadyRegistered
        case systemCheckUnavailable(OSStatus)
        case deliveryUnavailable
        case registrationFailed(OSStatus)
        case fallbackActive(saved: ShortcutSpec, active: ShortcutSpec)

        var isError: Bool {
            if case .fallbackActive = self { return false }
            return true
        }
    }

    private struct Registration { var spec: ShortcutSpec; var action: Action }
    private let backend: any HotKeyBackend
    private var registrations: [UInt32: Registration] = [:]
    private var configuredPair: (ShortcutSpec, ShortcutSpec)?
    private var savedPalette: ShortcutSpec?
    /// Last authoritative macOS symbolic-hotkey set; preserved across transient `.unavailable` lookups
    /// so no path prematurely retries a binding already known to be claimed by macOS.
    private(set) var knownSystemHotKeys: Set<ShortcutSpec> = []
    private var nextID: UInt32 = 1
    private var handler: EventHandlerRef?
    /// False when the Carbon event handler could not be installed: registered keys would never fire.
    private(set) var deliveryAvailable = true
    private var nextEnabled = false
    var mode: Mode = .active
    var recording: Bool {
        get { mode == .recording }
        set { mode = newValue ? .recording : (mode == .recording ? .active : mode) }
    }
    var activePalette: ShortcutSpec? { registrations.values.first { $0.action == .palette }?.spec }
    var activeNext: ShortcutSpec? { registrations.values.first { $0.action == .next }?.spec }
    private(set) var paletteIssue: ActionIssue?
    private(set) var nextIssue: ActionIssue?
    private(set) var lastSystemHotKeys: SystemHotKeySnapshot = .available([])
    var onPalette: () -> Void = {}
    var onNext: () -> Void = {}
    var onRecordedShortcut: (ShortcutSpec) -> Void = { _ in }
    var onTestedShortcut: (Action, ShortcutSpec) -> Void = { _, _ in }
    private(set) var error: String?
    private(set) var errorAction: Action?
    private func setError(_ message: String?, action: Action? = nil) {
        error = message
        errorAction = message == nil ? nil : action
    }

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
        switch mode {
        case .recording:
            onRecordedShortcut(registration.spec)
        case .testing:
            onTestedShortcut(registration.action, registration.spec)
        case .active:
            if registration.action == .palette { onPalette() }
            else if nextEnabled { onNext() }
        }
    }

    /// Stage replacements while old bindings stay live. Reuse registrations by spec to
    /// support swapping Open/Next; a failed stage removes only its own new registrations.
    @discardableResult func configure(palette: ShortcutSpec, next: ShortcutSpec, validateInactiveNext: Bool = true) -> Bool {
        guard deliveryAvailable else {
            paletteIssue = .deliveryUnavailable
            setError(Self.deliveryError)
            return false
        }
        let snapshot = takeSystemSnapshot()
        let reconciled = reconcileLiveBindings(using: snapshot, reclaimNext: false)
        guard palette != next, palette.isAllowed, next.isAllowed else {
            reconcileNextBinding(using: snapshot, releasedOpen: reconciled.releasedOpen)
            setError(String(localized: "Choose distinct shortcuts with Command or Control. Editing and system navigation keys are reserved.", bundle: L10n.bundle))
            return false
        }
        if isSystemClaimed(palette, in: snapshot) || isSystemClaimed(next, in: snapshot) {
            reconcileNextBinding(using: snapshot, releasedOpen: reconciled.releasedOpen)
            setError(Self.systemConflictError)
            return false
        }
        if palette == .legacyPalette, case .unavailable(let status) = snapshot {
            reconcileNextBinding(using: snapshot, releasedOpen: reconciled.releasedOpen)
            setError(Self.systemCheckUnavailableError(status), action: .palette)
            return false
        }
        if configuredPair?.0 == palette, configuredPair?.1 == next, activePalette == palette,
           nextEnabled ? activeNext == next : (activeNext == nil && !validateInactiveNext) {
            savedPalette = palette
            paletteIssue = nil; nextIssue = nil; setError(nil)
            return true
        }
        var staged: [UInt32: Registration] = [:]
        var created: [UInt32] = []
        let requested: [(ShortcutSpec, Action)] = [(palette, .palette)] + ((nextEnabled || validateInactiveNext) ? [(next, .next)] : [])
        for (spec, action) in requested {
            if let existing = registrations.first(where: { $0.value.spec == spec }) {
                staged[existing.key] = .init(spec: spec, action: action)
            } else if let attemptedOpen = reconciled.attemptedOpen, attemptedOpen.spec == spec, !attemptedOpen.result.isRegistered {
                created.forEach { backend.unregister(id: $0) }
                if action == .next, spec == configuredPair?.1 {
                    nextIssue = Self.issue(from: attemptedOpen.result)
                } else {
                    reconcileNextBinding(using: snapshot, releasedOpen: reconciled.releasedOpen)
                }
                setError(Self.registrationError(for: attemptedOpen.result))
                return false
            } else {
                let id = nextID; nextID += 1
                let result = backend.register(spec, id: id)
                guard result.isRegistered else {
                    created.forEach { backend.unregister(id: $0) }
                    if action == .next, spec == configuredPair?.1 {
                        nextIssue = Self.issue(from: result)
                    } else {
                        reconcileNextBinding(using: snapshot, releasedOpen: reconciled.releasedOpen)
                    }
                    setError(Self.registrationError(for: result))
                    return false
                }
                created.append(id); staged[id] = .init(spec: spec, action: action)
            }
        }
        for id in registrations.keys where staged[id] == nil { backend.unregister(id: id) }
        if !nextEnabled {
            for (id, registration) in staged where registration.action == .next {
                backend.unregister(id: id); staged.removeValue(forKey: id)
            }
        }
        registrations = staged; configuredPair = (palette, next); savedPalette = palette
        paletteIssue = nil; nextIssue = nil; setError(nil)
        return true
    }

    /// Updates Open alone without requiring an inactive Next to be probed or rewritten.
    @discardableResult func configureOpen(_ palette: ShortcutSpec, savedNext: ShortcutSpec) -> Bool {
        guard deliveryAvailable else {
            paletteIssue = .deliveryUnavailable
            setError(Self.deliveryError, action: .palette)
            return false
        }
        let snapshot = takeSystemSnapshot()
        let previousNext = configuredPair?.1
        let reconciled = reconcileLiveBindings(using: snapshot, reclaimNext: true)
        guard palette.isAllowed, palette != savedNext, palette != activeNext else {
            setError(String(localized: "Choose an Open shortcut distinct from Queue Next with Command or Control. Editing and system navigation keys are reserved.", bundle: L10n.bundle), action: .palette)
            return false
        }
        if isSystemClaimed(palette, in: snapshot) {
            setError(Self.systemConflictError, action: .palette)
            return false
        }
        if palette == .legacyPalette, case .unavailable(let status) = snapshot {
            setError(Self.systemCheckUnavailableError(status), action: .palette)
            return false
        }
        let effectiveNext = Self.normalizedPair(palette: palette, next: savedNext).next
        if activePalette == palette {
            configuredPair = (palette, effectiveNext)
            savedPalette = palette
            paletteIssue = nil; setError(nil)
            syncNormalizedNextIfNeeded(effectiveNext, previousNext: previousNext, using: snapshot)
            return true
        }
        if let attemptedOpen = reconciled.attemptedOpen, attemptedOpen.spec == palette, !attemptedOpen.result.isRegistered {
            setError(Self.registrationError(for: attemptedOpen.result), action: .palette)
            return false
        }
        let existingOpen = registrations.first { $0.value.action == .palette }
        let id = nextID; nextID += 1
        let result = backend.register(palette, id: id)
        guard result.isRegistered else {
            setError(Self.registrationError(for: result), action: .palette)
            return false
        }
        let releasedOpen = existingOpen?.value.spec
        if let existingOpen { backend.unregister(id: existingOpen.key); registrations.removeValue(forKey: existingOpen.key) }
        registrations[id] = .init(spec: palette, action: .palette)
        configuredPair = (palette, effectiveNext)
        savedPalette = palette
        paletteIssue = nil; setError(nil)
        syncNormalizedNextIfNeeded(effectiveNext, previousNext: previousNext, releasedOpen: releasedOpen, using: snapshot)
        return true
    }

    /// Updates Queue Next alone without rewriting or re-registering Open (used when Open is in legacy fallback).
    @discardableResult func configureNext(_ next: ShortcutSpec, savedOpen: ShortcutSpec, validateInactiveNext: Bool = true) -> Bool {
        guard deliveryAvailable else {
            nextIssue = .deliveryUnavailable
            setError(Self.deliveryError, action: .next)
            return false
        }
        let snapshot = takeSystemSnapshot()
        let previousNext = configuredPair?.1
        let reconciled = reconcileLiveBindings(using: snapshot, reclaimNext: false)
        let effectiveSavedOpen = savedOpen.isAllowed ? savedOpen : (savedPalette ?? .palette)
        guard next.isAllowed, next != savedOpen, next != effectiveSavedOpen, next != activePalette else {
            reconcileNextBinding(using: snapshot, releasedOpen: reconciled.releasedOpen)
            setError(String(localized: "Choose a Queue Next shortcut distinct from Open with Command or Control. Editing and system navigation keys are reserved.", bundle: L10n.bundle), action: .next)
            return false
        }
        if isSystemClaimed(next, in: snapshot) {
            reconcileNextBinding(using: snapshot, releasedOpen: reconciled.releasedOpen)
            setError(Self.systemConflictError, action: .next)
            return false
        }
        let existingNext = registrations.first { $0.value.action == .next }
        if existingNext?.value.spec == next, (nextEnabled || !validateInactiveNext) {
            configuredPair = (configuredPair?.0 ?? activePalette ?? effectiveSavedOpen, next)
            nextIssue = nil; setError(nil)
            activateNewlyEligibleLegacyFallbackIfNeeded(previousNext: previousNext, newNext: next, using: snapshot)
            return true
        }
        if nextEnabled || validateInactiveNext {
            if let attemptedOpen = reconciled.attemptedOpen, attemptedOpen.spec == next, !attemptedOpen.result.isRegistered {
                if next == previousNext {
                    nextIssue = Self.issue(from: attemptedOpen.result)
                } else {
                    reconcileNextBinding(using: snapshot, releasedOpen: reconciled.releasedOpen)
                }
                setError(Self.registrationError(for: attemptedOpen.result), action: .next)
                return false
            }
            let id = nextID; nextID += 1
            let result = backend.register(next, id: id)
            guard result.isRegistered else {
                if next == previousNext {
                    nextIssue = Self.issue(from: result)
                } else {
                    reconcileNextBinding(using: snapshot, releasedOpen: reconciled.releasedOpen)
                }
                setError(Self.registrationError(for: result), action: .next)
                return false
            }
            if nextEnabled {
                if let existingNext { backend.unregister(id: existingNext.key); registrations.removeValue(forKey: existingNext.key) }
                registrations[id] = .init(spec: next, action: .next)
            } else {
                backend.unregister(id: id)
                if let existingNext { backend.unregister(id: existingNext.key); registrations.removeValue(forKey: existingNext.key) }
            }
        } else if let existingNext {
            backend.unregister(id: existingNext.key); registrations.removeValue(forKey: existingNext.key)
        }
        configuredPair = (configuredPair?.0 ?? activePalette ?? effectiveSavedOpen, next)
        nextIssue = nil; setError(nil)
        activateNewlyEligibleLegacyFallbackIfNeeded(previousNext: previousNext, newNext: next, using: snapshot)
        return true
    }

    /// If legacy ⇧⌘Space is claimed by macOS and Next just moved off ⌥⌘V, activate the newly eligible fallback now.
    private func activateNewlyEligibleLegacyFallbackIfNeeded(previousNext: ShortcutSpec?, newNext: ShortcutSpec, using snapshot: SystemHotKeySnapshot) {
        if previousNext == .palette,
           savedPalette == .legacyPalette, activePalette == nil, paletteIssue == .usedBySystem,
           case .available(let taken) = snapshot, taken.contains(.legacyPalette),
           ShortcutSpec.palette != newNext, !taken.contains(.palette) {
            reconcileLiveBindings(using: snapshot, reclaimNext: false)
        }
    }

    @discardableResult func setNextEnabled(_ enabled: Bool) -> Bool {
        let snapshot = takeSystemSnapshot()
        reconcileLiveBindings(using: snapshot, reclaimNext: false)
        if !enabled {
            nextEnabled = false
            for (id, registration) in registrations where registration.action == .next {
                backend.unregister(id: id); registrations.removeValue(forKey: id)
            }
            if let pair = configuredPair, isSystemClaimed(pair.1, in: snapshot) { nextIssue = .usedBySystem } else { nextIssue = nil }
            setError(nil)
            return true
        }
        nextEnabled = true
        guard let pair = configuredPair, deliveryAvailable else {
            nextIssue = deliveryAvailable ? nil : .deliveryUnavailable
            setError(deliveryAvailable ? nil : Self.deliveryError, action: .next)
            return false
        }
        if isSystemClaimed(pair.1, in: snapshot) {
            nextIssue = .usedBySystem
            setError(Self.nextSystemConflictError, action: .next)
            return false
        }
        if activeNext == pair.1 {
            nextIssue = nil; setError(nil)
            return true
        }
        // Next registers on its own, so a taken Open shortcut never blocks it.
        let result = replace(.next, with: pair.1)
        if result.isRegistered {
            nextIssue = nil; setError(nil)
            return true
        }
        nextIssue = Self.issue(from: result)
        setError(Self.nextUnavailableError, action: .next)
        return false
    }

    private func takeSystemSnapshot() -> SystemHotKeySnapshot {
        let snapshot = backend.systemHotKeys()
        lastSystemHotKeys = snapshot
        if case .available(let taken) = snapshot { knownSystemHotKeys = taken }
        return snapshot
    }

    private func isSystemClaimed(_ spec: ShortcutSpec, in snapshot: SystemHotKeySnapshot) -> Bool {
        switch snapshot {
        case .available(let taken): taken.contains(spec)
        case .unavailable: knownSystemHotKeys.contains(spec)
        }
    }

    static func normalizedPair(palette: ShortcutSpec, next: ShortcutSpec) -> (palette: ShortcutSpec, next: ShortcutSpec) {
        let open = palette.isAllowed ? palette : .palette
        var queueNext = next.isAllowed ? next : .next
        if open == queueNext { queueNext = open == .next ? .palette : .next }
        return (open, queueNext)
    }

    private struct ReconcileOutcome {
        var attemptedOpen: (spec: ShortcutSpec, result: HotKeyRegistrationResult)?
        var releasedOpen: ShortcutSpec?
    }

    private func reconcileNextBinding(using snapshot: SystemHotKeySnapshot, releasedOpen: ShortcutSpec? = nil) {
        guard let nextSpec = configuredPair?.1 else { return }
        let freedFromSystem: Bool = {
            guard nextIssue == .usedBySystem, case .available(let taken) = snapshot else { return false }
            return !taken.contains(nextSpec)
        }()
        let freedFromOpen = nextEnabled && releasedOpen == nextSpec && activeNext != nextSpec && !isSystemClaimed(nextSpec, in: snapshot)
        guard freedFromSystem || freedFromOpen else { return }
        if nextEnabled {
            let result = replace(.next, with: nextSpec)
            nextIssue = result.isRegistered ? nil : Self.issue(from: result)
        } else {
            nextIssue = nil
        }
    }

    private func syncNormalizedNextIfNeeded(_ effectiveNext: ShortcutSpec, previousNext: ShortcutSpec?, releasedOpen: ShortcutSpec? = nil, using snapshot: SystemHotKeySnapshot) {
        if nextEnabled {
            let needsSync = effectiveNext != previousNext || releasedOpen == effectiveNext
            guard needsSync, activeNext != effectiveNext else { return }
            if isSystemClaimed(effectiveNext, in: snapshot) {
                nextIssue = .usedBySystem
                setError(Self.nextSystemConflictError, action: .next)
            } else {
                let result = replace(.next, with: effectiveNext)
                if result.isRegistered {
                    nextIssue = nil
                } else {
                    nextIssue = Self.issue(from: result)
                    setError(Self.nextUnavailableError, action: .next)
                }
            }
        } else {
            nextIssue = isSystemClaimed(effectiveNext, in: snapshot) ? .usedBySystem : nil
        }
    }

    /// Applies a fresh system-hotkey snapshot to all live registrations and the legacy ⇧⌘Space Open policy.
    /// Returns any Open registration attempt and any Open chord released during reconciliation.
    @discardableResult
    private func reconcileLiveBindings(using snapshot: SystemHotKeySnapshot, reclaimNext: Bool = false) -> ReconcileOutcome {
        let dropped = dropSystemConflictingRegistrations(using: snapshot)
        if dropped.contains(.next) {
            nextIssue = .usedBySystem
        } else if let nextSpec = configuredPair?.1, isSystemClaimed(nextSpec, in: snapshot) {
            nextIssue = .usedBySystem
        }
        let previousOpen = activePalette
        var attemptedOpen: (spec: ShortcutSpec, result: HotKeyRegistrationResult)?

        if savedPalette == .legacyPalette {
            switch snapshot {
            case .unavailable(let status):
                unregister(action: .palette)
                paletteIssue = .systemCheckUnavailable(status)
                if let pair = configuredPair { configuredPair = (.legacyPalette, pair.1) }
            case .available(let taken) where !taken.contains(.legacyPalette):
                // Reclaim only when leaving a system-conflict/fallback/unavailable state (not when Carbon already rejected).
                let shouldReclaim: Bool = {
                    switch paletteIssue {
                    case .fallbackActive, .usedBySystem, .systemCheckUnavailable: return true
                    case .none, .alreadyRegistered, .deliveryUnavailable, .registrationFailed: return false
                    }
                }()
                if shouldReclaim {
                    attemptedOpen = reconcileLegacyReclaim(saved: .legacyPalette, using: snapshot)
                }
            case .available(let taken):
                let nextSpec = configuredPair?.1
                if ShortcutSpec.palette != nextSpec, !taken.contains(.palette) {
                    let result = replace(.palette, with: .palette)
                    if result.isRegistered {
                        paletteIssue = .fallbackActive(saved: .legacyPalette, active: .palette)
                        if let nextSpec { configuredPair = (.palette, nextSpec) }
                    } else {
                        unregister(action: .palette)
                        paletteIssue = .usedBySystem
                        if let nextSpec { configuredPair = (.legacyPalette, nextSpec) }
                    }
                    attemptedOpen = (.palette, result)
                } else {
                    unregister(action: .palette)
                    paletteIssue = .usedBySystem
                    if let nextSpec { configuredPair = (.legacyPalette, nextSpec) }
                }
            }
        } else {
            if dropped.contains(.palette) {
                paletteIssue = .usedBySystem
            } else if let open = savedPalette, isSystemClaimed(open, in: snapshot) {
                paletteIssue = .usedBySystem
            }
            if paletteIssue == .usedBySystem, let open = savedPalette,
               case .available(let taken) = snapshot, !taken.contains(open) {
                let result = replace(.palette, with: open)
                paletteIssue = result.isRegistered ? nil : Self.issue(from: result)
                attemptedOpen = (open, result)
            }
        }

        let releasedOpen = (previousOpen != nil && activePalette != previousOpen) ? previousOpen : nil
        if reclaimNext { reconcileNextBinding(using: snapshot, releasedOpen: releasedOpen) }
        return ReconcileOutcome(attemptedOpen: attemptedOpen, releasedOpen: releasedOpen)
    }

    @discardableResult
    private func reconcileLegacyReclaim(saved: ShortcutSpec, using snapshot: SystemHotKeySnapshot) -> (spec: ShortcutSpec, result: HotKeyRegistrationResult)? {
        switch snapshot {
        case .unavailable(let status):
            unregister(action: .palette)
            paletteIssue = .systemCheckUnavailable(status)
            if let pair = configuredPair { configuredPair = (saved, pair.1) }
            return nil
        case .available:
            let legacyResult = replace(.palette, with: saved)
            if legacyResult.isRegistered {
                paletteIssue = nil
            } else {
                if activePalette != saved { unregister(action: .palette) }
                paletteIssue = Self.issue(from: legacyResult)
            }
            if let pair = configuredPair { configuredPair = (saved, pair.1) }
            return (saved, legacyResult)
        }
    }

    /// Restores saved bindings at launch, after recovery, or when macOS hotkeys change.
    /// Each action succeeds or fails independently; legacy ⇧⌘Space falls back solely to ⌥⌘V when positively claimed by macOS.
    /// Pass `nextEnabled` to apply the current queue readiness within the same snapshot without a second refresh.
    /// Set `revokeProvisionalOnFailure` when rolling back a failed settings persistence so an unsaved binding never remains live.
    @discardableResult func restore(palette: ShortcutSpec, next: ShortcutSpec, nextEnabled: Bool? = nil, revokeProvisionalOnFailure: Bool = false) -> Bool {
        if let nextEnabled {
            self.nextEnabled = nextEnabled
            if !nextEnabled { unregister(action: .next) }
        }
        guard deliveryAvailable else {
            paletteIssue = .deliveryUnavailable
            nextIssue = self.nextEnabled ? .deliveryUnavailable : nil
            setError(Self.deliveryError)
            return false
        }
        let snapshot = takeSystemSnapshot()
        dropSystemConflictingRegistrations(using: snapshot)

        let (open, queueNext) = Self.normalizedPair(palette: palette, next: next)
        savedPalette = open

        var openSuccess = false
        var effectiveOpen = open
        let wasAutomaticFallback: Bool = {
            if case .fallbackActive = paletteIssue { return true }
            return false
        }()

        if open == .legacyPalette {
            switch snapshot {
            case .unavailable(let status):
                // Do not register legacy ⇧⌘Space blindly when macOS symbolic hotkeys cannot be checked.
                unregister(action: .palette)
                paletteIssue = .systemCheckUnavailable(status)
                openSuccess = false
            case .available(let taken) where !taken.contains(.legacyPalette):
                // macOS does not claim ⇧⌘Space: attempt it directly and surface any Carbon failure honestly without blaming macOS.
                let legacyResult = replace(.palette, with: .legacyPalette)
                if legacyResult.isRegistered {
                    paletteIssue = nil
                    openSuccess = true
                } else {
                    if revokeProvisionalOnFailure || wasAutomaticFallback, activePalette != .legacyPalette { unregister(action: .palette) }
                    paletteIssue = Self.issue(from: legacyResult)
                    openSuccess = false
                }
            case .available(let taken):
                // Positive symbolic-hotkey match for ⇧⌘Space: fall back solely to ⌥⌘V if distinct from Next and available.
                if ShortcutSpec.palette != queueNext, !taken.contains(.palette), replace(.palette, with: .palette).isRegistered {
                    effectiveOpen = .palette
                    paletteIssue = .fallbackActive(saved: .legacyPalette, active: .palette)
                    openSuccess = true
                } else {
                    unregister(action: .palette)
                    paletteIssue = .usedBySystem
                    openSuccess = false
                }
            }
        } else if isSystemClaimed(open, in: snapshot) {
            if revokeProvisionalOnFailure || wasAutomaticFallback, activePalette != open { unregister(action: .palette) }
            paletteIssue = .usedBySystem
            openSuccess = false
        } else {
            let result = replace(.palette, with: open)
            if result.isRegistered {
                paletteIssue = nil
                openSuccess = true
            } else {
                if revokeProvisionalOnFailure, activePalette != open { unregister(action: .palette) }
                paletteIssue = Self.issue(from: result)
                openSuccess = false
            }
        }

        configuredPair = (effectiveOpen, queueNext)

        var nextSuccess = true
        if self.nextEnabled {
            if isSystemClaimed(queueNext, in: snapshot) {
                if revokeProvisionalOnFailure, activeNext != queueNext { unregister(action: .next) }
                nextIssue = .usedBySystem
                nextSuccess = false
            } else {
                let result = replace(.next, with: queueNext)
                if result.isRegistered {
                    nextIssue = nil
                    nextSuccess = true
                } else {
                    if revokeProvisionalOnFailure, activeNext != queueNext { unregister(action: .next) }
                    nextIssue = Self.issue(from: result)
                    nextSuccess = false
                }
            }
        } else {
            nextIssue = isSystemClaimed(queueNext, in: snapshot) ? .usedBySystem : nil
        }

        if openSuccess && nextSuccess {
            setError(nil)
            return true
        }
        if !openSuccess, let paletteIssue {
            setError(Self.message(for: paletteIssue, action: .palette), action: .palette)
        } else if !nextSuccess, let nextIssue {
            setError(Self.message(for: nextIssue, action: .next), action: .next)
        } else {
            setError(Self.genericUnavailableError)
        }
        return false
    }

    /// Moves one action to a new combination, keeping its old registration until the new one works.
    private func replace(_ action: Action, with spec: ShortcutSpec) -> HotKeyRegistrationResult {
        let current = registrations.first { $0.value.action == action }
        if current?.value.spec == spec { return .registered }
        if let other = registrations.first(where: { $0.value.spec == spec }) {
            // Only Open may take over a combination, and only from Next (a swap). Next never takes
            // the working Open binding, which could otherwise leave neither action bound.
            guard action == .palette else { return .alreadyRegistered }
            registrations[other.key] = .init(spec: spec, action: action)
            if let current { backend.unregister(id: current.key); registrations.removeValue(forKey: current.key) }
            return .registered
        }
        let id = nextID; nextID += 1
        let result = backend.register(spec, id: id)
        guard result.isRegistered else { return result }
        if let current { backend.unregister(id: current.key); registrations.removeValue(forKey: current.key) }
        registrations[id] = .init(spec: spec, action: action)
        return .registered
    }

    @discardableResult private func dropSystemConflictingRegistrations(using snapshot: SystemHotKeySnapshot, matching action: Action? = nil) -> Set<Action> {
        guard case .available(let taken) = snapshot else { return [] }
        var dropped: Set<Action> = []
        for (id, registration) in registrations {
            if let action, registration.action != action { continue }
            if taken.contains(registration.spec) {
                backend.unregister(id: id)
                registrations.removeValue(forKey: id)
                dropped.insert(registration.action)
            }
        }
        return dropped
    }

    private func unregister(action: Action) {
        for (id, registration) in registrations where registration.action == action {
            backend.unregister(id: id)
            registrations.removeValue(forKey: id)
        }
    }

    private static func issue(from result: HotKeyRegistrationResult) -> ActionIssue {
        switch result {
        case .registered: .alreadyRegistered
        case .alreadyRegistered: .alreadyRegistered
        case .failed(let status): .registrationFailed(status)
        }
    }

    private static func registrationError(for result: HotKeyRegistrationResult) -> String {
        switch result {
        case .registered: ""
        case .alreadyRegistered:
            String(localized: "That shortcut is already registered. Existing working shortcuts remain unchanged. Try a different combination.", bundle: L10n.bundle)
        case .failed(let status):
            String(localized: "A shortcut could not be registered (error \(Int(status))). Existing working shortcuts remain unchanged. Try a different combination.", bundle: L10n.bundle)
        }
    }

    private static func message(for issue: ActionIssue, action: Action) -> String {
        switch issue {
        case .usedBySystem:
            return action == .next ? nextSystemConflictError : systemConflictError
        case .alreadyRegistered:
            return action == .next ? nextUnavailableError : String(localized: "That shortcut is already registered. Existing working shortcuts remain unchanged. Try a different combination.", bundle: L10n.bundle)
        case .systemCheckUnavailable(let status):
            return systemCheckUnavailableError(status)
        case .deliveryUnavailable:
            return deliveryError
        case .registrationFailed(let status):
            return action == .next ? nextUnavailableError : String(localized: "A shortcut could not be registered (error \(Int(status))). Existing working shortcuts remain unchanged. Try a different combination.", bundle: L10n.bundle)
        case .fallbackActive:
            return ""
        }
    }

    private static var deliveryError: String { String(localized: "Global shortcuts are unavailable. Open Winnel from its menu-bar icon instead.", bundle: L10n.bundle) }
    private static var systemConflictError: String { String(localized: "That shortcut is used by macOS (System Settings → Keyboard → Keyboard Shortcuts). Choose another combination, or change it in System Settings first.", bundle: L10n.bundle) }
    private static var nextSystemConflictError: String { String(localized: "Queue Next shortcut is used by macOS. Use Next in Winnel or its menu-bar menu, or choose another shortcut.", bundle: L10n.bundle) }
    private static var nextUnavailableError: String { String(localized: "Next shortcut unavailable. Use Next in Winnel or its menu-bar menu, or choose another shortcut.", bundle: L10n.bundle) }
    private static var genericUnavailableError: String { String(localized: "A shortcut is unavailable. Existing working shortcuts remain unchanged. Try a different combination.", bundle: L10n.bundle) }
    private static func systemCheckUnavailableError(_ status: OSStatus) -> String {
        String(localized: "macOS shortcut check was unavailable (error \(Int(status))), so Winnel left Shift–Command–Space unregistered. Open Winnel from the menu bar, or choose another shortcut in Settings.", bundle: L10n.bundle)
    }

    func unregister() {
        for id in registrations.keys { backend.unregister(id: id) }
        registrations.removeAll()
        if case .fallbackActive = paletteIssue { paletteIssue = nil }
    }

    func removeDisallowedBindings() {
        for (id, registration) in registrations where !registration.spec.isAllowed {
            backend.unregister(id: id); registrations.removeValue(forKey: id)
        }
    }

    var hasActiveEventHandlerForTesting: Bool { handler != nil }

    func shutdown() { unregister(); if let handler { RemoveEventHandler(handler); self.handler = nil } }
}
