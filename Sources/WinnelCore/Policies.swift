import Foundation

public enum AXAttributeReadStatus: String, Equatable, Sendable {
    /// Attribute read returned `kAXErrorSuccess` with a valid value.
    case present
    /// Control explicitly reported `kAXErrorAttributeUnsupported` or `kAXErrorNoValue`.
    case unsupported
    /// AX query failed (timeout, IPC error, disabled API, permission error, unexpected type).
    case failed
}

public enum PasteDispatchMethod: String, Equatable, Sendable {
    /// Primary layout-independent dispatch: `AXPress` on the target app's enabled `Edit › Paste` (`⌘V`, no extra modifiers) menu item.
    case menuItemAXPress
    /// Secondary Tier 2 fallback when `Edit › Paste` menu item is confirmed absent: `CGEvent.postToPid` with a verified Command-layer `'v'` keycode.
    case cgEventCommandV
}

public enum PasteTargetLists {
    /// Standalone terminal emulators: ALWAYS blocked in every mode, even if added to a user allowlist.
    public static let hardTerminalDenylist: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "org.alacritty",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "dev.warp.Warp-Stable",
        "dev.warp.Warp-Preview",
        "co.zeit.hyper",
        "org.tabby",
        "com.raphaelamorim.rio",
        "com.termius-dmg.mac",
        "com.panic.Prompt3",
    ]

    /// Password managers, OS credential prompts, and Winnel itself: ALWAYS blocked in every mode.
    public static let hardCredentialAndSystemDenylist: Set<String> = [
        "com.apple.Passwords",
        "com.apple.keychainaccess",
        "com.apple.SecurityAgent",
        "com.apple.loginwindow",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "ch.protonmail.pass",
        "com.dashlane.Dashlane",
        "com.strongboxsafe.mac",
        "in.sinew.Enpass-Desktop",
        "com.lastpass.LastPass",
        "com.callpod.keeper.mac",
        "com.nordpass.macos.NordPass",
        "com.hicknhacksoftware.MacPass",
        "org.madeordinary.winnel",
        "org.madeordinary.winnel.dev",
    ]

    public static let hardDenylist: Set<String> = hardTerminalDenylist.union(hardCredentialAndSystemDenylist)

    /// IDEs and editors known to host integrated terminal panes or REPLs (xterm.js / PTY views that may
    /// report `AXTextArea`). Default-denied in Tier 1 (`.safeTargets`); permitted only via explicit
    /// Tier 2 user allowlist AND still subject to the AX ancestor terminal-marker walk.
    public static let terminalHostingIDEs: Set<String> = [
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.vscodium",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.exafunction.windsurf",
        "dev.zed.Zed",
        "dev.zed.Zed-Preview",
        "com.apple.dt.Xcode",
        "com.panic.Nova",
        "com.jetbrains.fleet",
        "com.google.android.studio",
        "org.gnu.Emacs",
        "org.vim.MacVim",
        "com.sublimetext.4",
        "com.sublimetext.3",
        "com.rstudio.desktop",
        "co.posit.positron",
    ]

    public static let terminalHostingIDEPrefixes: [String] = [
        "com.jetbrains.",
    ]

    /// Explicit editable text-input Accessibility roles. Bare `AXWebArea` and `AXGroup` are intentionally excluded.
    public static let safeEditableTextRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXComboBox",
        "AXSearchField",
    ]

    /// Tokenized markers checked on the focused control and up to 6 AX ancestors (`AXRole`,
    /// `AXSubrole`, `AXIdentifier`, `AXDOMClassList`, `AXDescription`, `AXTitle`).
    public static let terminalAncestorMarkerTokens: Set<String> = [
        "xterm",
        "hterm",
        "ttyd",
        "wetty",
        "terminal",
        "vt100",
        "vt102",
        "tmux",
        "pty",
        "tty",
        "shell",
        "console",
        "iterm",
        "ghostty",
        "alacritty",
        "wezterm",
        "kitty",
    ]

    public static func isHardTerminal(_ bundleIdentifier: String) -> Bool {
        hardTerminalDenylist.contains(bundleIdentifier)
    }

    public static func isHardCredentialOrSystem(_ bundleIdentifier: String) -> Bool {
        hardCredentialAndSystemDenylist.contains(bundleIdentifier)
    }

    public static func isHardDenied(_ bundleIdentifier: String) -> Bool {
        hardDenylist.contains(bundleIdentifier)
    }

    public static func isTerminalHostingIDE(_ bundleIdentifier: String) -> Bool {
        if terminalHostingIDEs.contains(bundleIdentifier) { return true }
        return terminalHostingIDEPrefixes.contains { bundleIdentifier.hasPrefix($0) }
    }

    /// Splits strings on non-alphanumeric separators, camelCase transitions, and acronym boundaries
    /// (`"PTYView"` -> `["pty", "view"]`, `"SSHTerminal"` -> `["ssh", "terminal"]`,
    /// `"xterm-helper-textarea"` -> `["xterm", ...]`) while avoiding substring false positives like `"nutshell"`.
    public static func containsTerminalMarker(_ values: [String]) -> Bool {
        for raw in values where !raw.isEmpty {
            let lower = raw.lowercased()
            if lower.contains("xterm") { return true }
            let scalars = Array(raw.unicodeScalars)
            var token = ""
            func isUpper(_ s: UnicodeScalar) -> Bool { s.value >= 0x41 && s.value <= 0x5A }
            func isLower(_ s: UnicodeScalar) -> Bool { s.value >= 0x61 && s.value <= 0x7A }
            func isDigit(_ s: UnicodeScalar) -> Bool { s.value >= 0x30 && s.value <= 0x39 }
            func flush() -> Bool {
                guard !token.isEmpty else { return false }
                let hit = terminalAncestorMarkerTokens.contains(token)
                token.removeAll(keepingCapacity: true)
                return hit
            }
            for i in scalars.indices {
                let s = scalars[i]
                let upper = isUpper(s)
                let lowerChar = isLower(s)
                let digit = isDigit(s)
                if upper || lowerChar || digit {
                    if upper && !token.isEmpty {
                        let prev = scalars[i - 1]
                        let nextIsLower = (i + 1 < scalars.count) && isLower(scalars[i + 1])
                        // Split camelCase (`integratedTerminal`) and acronym transitions (`PTYView`, `SSHTerminal`).
                        if isLower(prev) || isDigit(prev) || (isUpper(prev) && nextIsLower) {
                            if flush() { return true }
                        }
                    }
                    token.unicodeScalars.append(upper ? UnicodeScalar(s.value + 32)! : s)
                } else {
                    if flush() { return true }
                }
            }
            if flush() { return true }
        }
        return false
    }
}

public struct PasteTargetEvidence: Equatable, Sendable {
    public var bundleIdentifier: String
    public var processIdentifier: Int32
    public var launchTimestamp: TimeInterval?
    public var windowIdentifier: String?
    public var controlIdentifier: String?
    public var role: String?
    public var subrole: String?
    public var subroleStatus: AXAttributeReadStatus
    /// Affirmative content editability (`AXUIElementIsAttributeSettable` on `kAXValueAttribute`).
    /// Selection-only `AXSelectedTextRange` editability is NOT sufficient by itself because
    /// read-only selectable views and terminal emulators often report a settable selection range.
    public var isEditableSettable: Bool
    public var isSelectionRangeSettable: Bool
    public var hasSelectionRange: Bool
    public var hasTerminalAncestor: Bool
    public var isSecure: Bool
    public var isAmbiguous: Bool
    public var hasVerifiedCompatibilityRule: Bool

    public init(
        bundleIdentifier: String,
        processIdentifier: Int32,
        launchTimestamp: TimeInterval? = nil,
        windowIdentifier: String?,
        controlIdentifier: String?,
        role: String? = "AXTextArea",
        subrole: String? = nil,
        subroleStatus: AXAttributeReadStatus = .present,
        isEditableSettable: Bool = true,
        isSelectionRangeSettable: Bool = true,
        hasSelectionRange: Bool = true,
        hasTerminalAncestor: Bool = false,
        isSecure: Bool = false,
        isAmbiguous: Bool = false,
        hasVerifiedCompatibilityRule: Bool = false
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.processIdentifier = processIdentifier
        self.launchTimestamp = launchTimestamp
        self.windowIdentifier = windowIdentifier
        self.controlIdentifier = controlIdentifier
        self.role = role
        self.subrole = subrole
        self.subroleStatus = subroleStatus
        self.isEditableSettable = isEditableSettable
        self.isSelectionRangeSettable = isSelectionRangeSettable
        self.hasSelectionRange = hasSelectionRange
        self.hasTerminalAncestor = hasTerminalAncestor
        self.isSecure = isSecure
        self.isAmbiguous = isAmbiguous
        self.hasVerifiedCompatibilityRule = hasVerifiedCompatibilityRule
    }
}

public struct PasteTarget: Equatable, Sendable {
    public var bundleIdentifier: String
    public var processIdentifier: Int32
    public var windowIdentifier: String?
    public var controlIdentifier: String?
    public var isSecure: Bool
    public var isTerminal: Bool
    public var isAmbiguous: Bool
    public init(bundleIdentifier: String, processIdentifier: Int32, windowIdentifier: String?, controlIdentifier: String?, isSecure: Bool = false, isTerminal: Bool = false, isAmbiguous: Bool = false) {
        self.bundleIdentifier = bundleIdentifier
        self.processIdentifier = processIdentifier
        self.windowIdentifier = windowIdentifier
        self.controlIdentifier = controlIdentifier
        self.isSecure = isSecure
        self.isTerminal = isTerminal
        self.isAmbiguous = isAmbiguous
    }

    public var asEvidence: PasteTargetEvidence {
        PasteTargetEvidence(
            bundleIdentifier: bundleIdentifier,
            processIdentifier: processIdentifier,
            windowIdentifier: windowIdentifier,
            controlIdentifier: controlIdentifier,
            role: "AXTextArea",
            subrole: isSecure ? "AXSecureTextField" : "AXStandardText",
            subroleStatus: .present,
            isEditableSettable: true,
            isSelectionRangeSettable: true,
            hasSelectionRange: true,
            hasTerminalAncestor: isTerminal,
            isSecure: isSecure,
            isAmbiguous: isAmbiguous,
            hasVerifiedCompatibilityRule: false
        )
    }
}

public enum PasteFallbackReason: String, Equatable, Sendable {
    case disabled
    case permissionDenied
    case missingTarget
    case unsupportedApp
    case denylisted
    case secure
    case terminal
    case ambiguous
    case changedTarget
    case multiLineRestricted
    case dispatchUnavailable
}

public enum PasteDecision: Equatable, Sendable {
    case dispatch
    case copy(PasteFallbackReason)
}

public enum PasteDispatchPlan: Equatable, Sendable {
    case dispatch(PasteDispatchMethod)
    case copy(PasteFallbackReason)
}

public enum PastePolicy {
    private static let singleLinePermittedTypes: Set<String> = ["public.utf8-plain-text", "public.text", "public.url"]

    /// Tier 1 (`.safeTargets`) allows ONLY pure single-line plain-text / URL payloads (no RTF,
    /// images, or file references, and no control characters other than U+0009 Tab, line breaks,
    /// or bidi overrides) so pasting cannot inject paragraph breaks via RTF or terminal control
    /// sequences (e.g. Ctrl-O / ESC bracketed-paste escapes).
    public static func isSingleLineTextPayload(_ payload: ClipPayload) -> Bool {
        guard payload.fileReferences.isEmpty, !payload.representations.isEmpty else { return false }
        // Reject mixed rich/image payloads (e.g. RTF containing paragraph breaks alongside single-line plain text).
        guard payload.representations.allSatisfy({ singleLinePermittedTypes.contains($0.type) }) else { return false }
        for rep in payload.representations {
            guard let text = String(data: rep.data, encoding: .utf8), isSingleLineText(text) else {
                return false
            }
        }
        return true
    }

    /// Rejects every Unicode control character (`Cc`) except U+0009 (Tab), as well as Unicode
    /// line/paragraph separators (U+2028, U+2029) and bidirectional override/isolate controls
    /// (U+202A–202E, U+2066–2069).
    public static func isSingleLineText(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0x09 { continue } // Horizontal tab is permitted.
            if scalar.properties.generalCategory == .control { return false } // All Cc: 0x00–0x1F, 0x7F–0x9F (CR, LF, VT, FF, ESC, Ctrl-O, Ctrl-C/D, NEL, etc.)
            if v == 0x2028 || v == 0x2029 { return false }
            if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) { return false }
        }
        return true
    }

    /// Unified table-driven decision engine shared by unit tests and `PasteTargetService`.
    public static func evaluateDispatch(
        enabled: Bool,
        accessibilityGranted: Bool,
        secureEventInputEnabled: Bool = false,
        mode: DirectPasteMode = .strictAllowlist,
        expected: PasteTargetEvidence?,
        current: PasteTargetEvidence?,
        userAllowlist: Set<String> = [],
        userDenylist: Set<String> = [],
        competingFocusChange: Bool = false,
        isSingleLineText: Bool = true,
        menuItemPasteAvailable: Bool = true,
        menuItemExplicitlyDisabled: Bool = false,
        menuItemLookupUncertain: Bool = false,
        postEventGranted: Bool = false,
        keyboardCommandVAvailable: Bool = false
    ) -> PasteDispatchPlan {
        guard enabled else { return .copy(.disabled) }
        guard accessibilityGranted else { return .copy(.permissionDenied) }
        guard let expected, let current else { return .copy(.missingTarget) }
        guard !secureEventInputEnabled, !current.isSecure, !expected.isSecure,
              current.subrole != "AXSecureTextField", expected.subrole != "AXSecureTextField" else {
            return .copy(.secure)
        }
        if PasteTargetLists.isHardTerminal(current.bundleIdentifier) || PasteTargetLists.isHardTerminal(expected.bundleIdentifier) {
            return .copy(.terminal)
        }
        if PasteTargetLists.isHardCredentialOrSystem(current.bundleIdentifier) || PasteTargetLists.isHardCredentialOrSystem(expected.bundleIdentifier) {
            return .copy(.secure)
        }
        if userDenylist.contains(current.bundleIdentifier) || userDenylist.contains(expected.bundleIdentifier) {
            return .copy(.denylisted)
        }
        if current.hasTerminalAncestor || expected.hasTerminalAncestor {
            return .copy(.terminal)
        }
        guard !competingFocusChange,
              expected.bundleIdentifier == current.bundleIdentifier,
              expected.processIdentifier == current.processIdentifier,
              expected.launchTimestamp == current.launchTimestamp,
              expected.windowIdentifier == current.windowIdentifier,
              expected.controlIdentifier == current.controlIdentifier else {
            return .copy(.changedTarget)
        }
        let verifiedRuleMatch = expected.hasVerifiedCompatibilityRule && current.hasVerifiedCompatibilityRule
        let contentEditableOK = (current.isEditableSettable && expected.isEditableSettable)
            || (verifiedRuleMatch && current.isSelectionRangeSettable && expected.isSelectionRangeSettable)
        guard !current.isAmbiguous, !expected.isAmbiguous,
              current.windowIdentifier != nil, current.controlIdentifier != nil,
              current.subroleStatus != .failed, expected.subroleStatus != .failed,
              let role = current.role, PasteTargetLists.safeEditableTextRoles.contains(role), expected.role == role,
              contentEditableOK,
              (current.subroleStatus == .present || current.hasSelectionRange),
              (expected.subroleStatus == .present || expected.hasSelectionRange) else {
            return .copy(.ambiguous)
        }

        let isExplicitTier2 = userAllowlist.contains(current.bundleIdentifier) || verifiedRuleMatch
        switch mode {
        case .strictAllowlist:
            guard isExplicitTier2 else { return .copy(.unsupportedApp) }
        case .safeTargets:
            if !isExplicitTier2 {
                if PasteTargetLists.isTerminalHostingIDE(current.bundleIdentifier) {
                    return .copy(.terminal)
                }
                guard isSingleLineText else { return .copy(.multiLineRestricted) }
            }
        }

        if menuItemPasteAvailable {
            return .dispatch(.menuItemAXPress)
        }
        // Fail closed when Edit › Paste is explicitly disabled OR menu discovery was ambiguous/failed.
        if menuItemExplicitlyDisabled || menuItemLookupUncertain {
            return .copy(.dispatchUnavailable)
        }
        if isExplicitTier2, postEventGranted, keyboardCommandVAvailable {
            return .dispatch(.cgEventCommandV)
        }
        return .copy(.dispatchUnavailable)
    }

    /// Backwards-compatible wrapper over `evaluateDispatch` for callers using the compact `PasteTarget` struct.
    public static func evaluate(
        enabled: Bool,
        accessibilityGranted: Bool,
        expected: PasteTarget?,
        current: PasteTarget?,
        supportedBundleIdentifiers: Set<String>,
        competingFocusChange: Bool = false
    ) -> PasteDecision {
        let plan = evaluateDispatch(
            enabled: enabled,
            accessibilityGranted: accessibilityGranted,
            secureEventInputEnabled: false,
            mode: .strictAllowlist,
            expected: expected?.asEvidence,
            current: current?.asEvidence,
            userAllowlist: supportedBundleIdentifiers,
            userDenylist: [],
            competingFocusChange: competingFocusChange,
            isSingleLineText: true,
            menuItemPasteAvailable: true,
            menuItemExplicitlyDisabled: false,
            menuItemLookupUncertain: false,
            postEventGranted: false,
            keyboardCommandVAvailable: false
        )
        switch plan {
        case .dispatch: return .dispatch
        case .copy(let reason): return .copy(reason)
        }
    }
}

public enum CapturePolicy {
    public static func permits(enabled: Bool, paused: Bool, lifecycleActive: Bool, source: SourceApplication, foregroundBundleIdentifier: String?, previousForegroundBundleIdentifier: String?, excluded: Set<String>) -> Bool {
        guard enabled, !paused, lifecycleActive else { return false }
        let evidence = [source.bundleIdentifier, foregroundBundleIdentifier, previousForegroundBundleIdentifier].compactMap { $0 }
        guard !evidence.contains(where: { excluded.contains($0) }) else { return false }
        return true
    }
}
