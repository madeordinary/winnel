import XCTest
@testable import WinnelCore

final class PolicyTests: XCTestCase {
    private func target() -> PasteTarget {
        .init(bundleIdentifier: "synthetic.editor", processIdentifier: 12, windowIdentifier: "window", controlIdentifier: "field")
    }

    private func decision(_ expected: PasteTarget?, _ current: PasteTarget?, permission: Bool = true, focusChanged: Bool = false) -> PasteDecision {
        PastePolicy.evaluate(enabled: true, accessibilityGranted: permission, expected: expected, current: current, supportedBundleIdentifiers: ["synthetic.editor"], competingFocusChange: focusChanged)
    }

    private func evidence(
        bundle: String = "com.apple.TextEdit",
        pid: Int32 = 42,
        launch: TimeInterval = 1_000,
        window: String? = "w1",
        control: String? = "c1",
        role: String? = "AXTextArea",
        subrole: String? = "AXStandardText",
        subroleStatus: AXAttributeReadStatus = .present,
        editable: Bool = true,
        hasSelectionRange: Bool = true,
        terminalAncestor: Bool = false,
        secure: Bool = false,
        ambiguous: Bool = false,
        verifiedRule: Bool = false
    ) -> PasteTargetEvidence {
        PasteTargetEvidence(
            bundleIdentifier: bundle,
            processIdentifier: pid,
            launchTimestamp: launch,
            windowIdentifier: window,
            controlIdentifier: control,
            role: role,
            subrole: subrole,
            subroleStatus: subroleStatus,
            isEditableSettable: editable,
            hasSelectionRange: hasSelectionRange,
            hasTerminalAncestor: terminalAncestor,
            isSecure: secure,
            isAmbiguous: ambiguous,
            hasVerifiedCompatibilityRule: verifiedRule
        )
    }

    func testChangedProcessControlAndCompetingFocusFailClosed() {
        let original = target(); var changed = original; changed.processIdentifier = 13; XCTAssertEqual(decision(original, changed), .copy(.changedTarget))
        changed = original; changed.controlIdentifier = "other"; XCTAssertEqual(decision(original, changed), .copy(.changedTarget))
        XCTAssertEqual(decision(original, original, focusChanged: true), .copy(.changedTarget)); XCTAssertEqual(decision(original, original), .dispatch)
    }

    func testSecureTerminalAmbiguousAndRevocationFailClosed() {
        let original = target(); var unsafe = original; unsafe.isSecure = true; XCTAssertEqual(decision(unsafe, unsafe), .copy(.secure))
        unsafe = original; unsafe.isTerminal = true; XCTAssertEqual(decision(unsafe, unsafe), .copy(.terminal))
        unsafe = original; unsafe.controlIdentifier = nil; XCTAssertEqual(decision(unsafe, unsafe), .copy(.ambiguous))
        XCTAssertEqual(decision(original, original, permission: false), .copy(.permissionDenied))
    }

    func testHardDenylistBlocksTerminalsAndPasswordManagersEvenWhenAllowlisted() {
        for terminal in ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "org.alacritty", "net.kovidgoyal.kitty", "com.github.wez.wezterm", "dev.warp.Warp-Stable"] {
            let ev = evidence(bundle: terminal)
            XCTAssertEqual(
                PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .strictAllowlist, expected: ev, current: ev, userAllowlist: [terminal]),
                .copy(.terminal),
                "Terminal \(terminal) must never paste even if allowlisted"
            )
            XCTAssertEqual(
                PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .safeTargets, expected: ev, current: ev, userAllowlist: [terminal]),
                .copy(.terminal)
            )
        }
        for credentialApp in ["com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password", "com.bitwarden.desktop", "com.apple.SecurityAgent", "org.madeordinary.winnel"] {
            let ev = evidence(bundle: credentialApp)
            XCTAssertEqual(
                PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .strictAllowlist, expected: ev, current: ev, userAllowlist: [credentialApp]),
                .copy(.secure),
                "Credential/system app \(credentialApp) must never paste even if allowlisted"
            )
        }
    }

    func testTerminalHostingIDEsBlockedInTier1AndIntegratedTerminalBlockedEvenInTier2() {
        for ide in ["com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.jetbrains.intellij", "com.apple.dt.Xcode", "dev.zed.Zed"] {
            let editor = evidence(bundle: ide, role: "AXTextArea", terminalAncestor: false)
            // Tier 1 blocks terminal-hosting IDEs by default.
            XCTAssertEqual(
                PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .safeTargets, expected: editor, current: editor),
                .copy(.terminal)
            )
            // Tier 2 allowlist allows ordinary editor pane.
            XCTAssertEqual(
                PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .strictAllowlist, expected: editor, current: editor, userAllowlist: [ide]),
                .dispatch(.menuItemAXPress)
            )
            // Even when allowlisted, an integrated terminal ancestor MUST be blocked!
            let xtermPane = evidence(bundle: ide, role: "AXTextArea", terminalAncestor: true)
            XCTAssertEqual(
                PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .strictAllowlist, expected: xtermPane, current: xtermPane, userAllowlist: [ide]),
                .copy(.terminal)
            )
        }
    }

    func testTerminalAncestorMarkerTokenizationAvoidsFalsePositives() {
        XCTAssertTrue(PasteTargetLists.containsTerminalMarker(["xterm-helper-textarea"]))
        XCTAssertTrue(PasteTargetLists.containsTerminalMarker(["integratedTerminalContainer"]))
        XCTAssertTrue(PasteTargetLists.containsTerminalMarker(["tmux-pane-0"]))
        XCTAssertTrue(PasteTargetLists.containsTerminalMarker(["vt100Screen"]))
        XCTAssertTrue(PasteTargetLists.containsTerminalMarker(["shellPrompt"]))
        XCTAssertTrue(PasteTargetLists.containsTerminalMarker(["console-input"]))
        XCTAssertTrue(PasteTargetLists.containsTerminalMarker(["PTYView"]))
        XCTAssertTrue(PasteTargetLists.containsTerminalMarker(["SSHTerminal"]))
        XCTAssertTrue(PasteTargetLists.containsTerminalMarker(["TTYSession"]))
        XCTAssertTrue(PasteTargetLists.containsTerminalMarker(["hterm-row"]))
        XCTAssertTrue(PasteTargetLists.containsTerminalMarker(["ttyd-container"]))
        XCTAssertTrue(PasteTargetLists.containsTerminalMarker(["wetty-term"]))
        XCTAssertFalse(PasteTargetLists.containsTerminalMarker(["nutshell", "MainDocumentEditor", "AXTextArea", "searchField"]))
        XCTAssertTrue(PasteTargetLists.isHardTerminal("dev.warp.Warp-Preview"))
        XCTAssertTrue(PasteTargetLists.isHardCredentialOrSystem("com.lastpass.LastPass"))
        XCTAssertTrue(PasteTargetLists.isTerminalHostingIDE("com.google.android.studio"))
        XCTAssertTrue(PasteTargetLists.isTerminalHostingIDE("org.gnu.Emacs"))
    }

    func testBareWebAreaGroupUneditableFailedAXAndDoubleMissingEvidenceReject() {
        let allow: Set<String> = ["com.apple.Safari", "com.apple.TextEdit"]
        // Bare AXWebArea and AXGroup are rejected even if marked settable and allowlisted.
        for badRole in ["AXWebArea", "AXGroup", "AXStaticText", "AXScrollArea"] {
            let ev = evidence(bundle: "com.apple.Safari", role: badRole, editable: true)
            XCTAssertEqual(
                PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .strictAllowlist, expected: ev, current: ev, userAllowlist: allow),
                .copy(.ambiguous),
                "Role \(badRole) must be rejected"
            )
        }
        // Uneditable AXTextArea (even with selectable range!) is rejected unless empirically verified.
        let readOnly = evidence(role: "AXTextArea", editable: false)
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .strictAllowlist, expected: readOnly, current: readOnly, userAllowlist: allow),
            .copy(.ambiguous)
        )
        let verifiedRangeOnly = evidence(role: "AXTextArea", editable: false, verifiedRule: true)
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .strictAllowlist, expected: verifiedRangeOnly, current: verifiedRangeOnly),
            .dispatch(.menuItemAXPress)
        )
        // AX timeout/IPC failure on subrole fails closed.
        let failedSubrole = evidence(subrole: nil, subroleStatus: .failed, hasSelectionRange: true)
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .strictAllowlist, expected: failedSubrole, current: failedSubrole, userAllowlist: allow),
            .copy(.ambiguous)
        )
        // Missing subrole (.unsupported) AND missing selection range together fails closed.
        let doubleMissing = evidence(subrole: nil, subroleStatus: .unsupported, hasSelectionRange: false)
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .strictAllowlist, expected: doubleMissing, current: doubleMissing, userAllowlist: allow),
            .copy(.ambiguous)
        )
        // Unsupported subrole WITH valid selection range succeeds (for editable AXTextField).
        let unsupportedSubroleWithRange = evidence(role: "AXTextField", subrole: nil, subroleStatus: .unsupported, hasSelectionRange: true)
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .safeTargets, expected: unsupportedSubroleWithRange, current: unsupportedSubroleWithRange),
            .dispatch(.menuItemAXPress)
        )
        // Secure event input or AXSecureTextField subrole fails closed.
        let normal = evidence()
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, secureEventInputEnabled: true, mode: .strictAllowlist, expected: normal, current: normal, userAllowlist: allow),
            .copy(.secure)
        )
        let secureField = evidence(subrole: "AXSecureTextField")
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .strictAllowlist, expected: secureField, current: secureField, userAllowlist: allow),
            .copy(.secure)
        )
    }

    func testTier1SingleLineRestrictionAndDispatchMethodSelection() {
        let ev = evidence(bundle: "com.example.Notes")
        // Tier 1 allows single-line text via Edit › Paste menu AXPress only.
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .safeTargets, expected: ev, current: ev, isSingleLineText: true, menuItemPasteAvailable: true),
            .dispatch(.menuItemAXPress)
        )
        // Tier 1 rejects multi-line / non-text payloads.
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .safeTargets, expected: ev, current: ev, isSingleLineText: false, menuItemPasteAvailable: true),
            .copy(.multiLineRestricted)
        )
        // Tier 1 NEVER falls back to CGEvent even if PostEvent and Command-V are available.
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .safeTargets, expected: ev, current: ev, isSingleLineText: true, menuItemPasteAvailable: false, postEventGranted: true, keyboardCommandVAvailable: true),
            .copy(.dispatchUnavailable)
        )
        // Tier 2 allows multi-line payloads, prefers menuItemAXPress, and falls back to CGEvent only when menu item is unavailable (never when explicitly disabled).
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .strictAllowlist, expected: ev, current: ev, userAllowlist: [ev.bundleIdentifier], isSingleLineText: false, menuItemPasteAvailable: true, postEventGranted: true, keyboardCommandVAvailable: true),
            .dispatch(.menuItemAXPress)
        )
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .strictAllowlist, expected: ev, current: ev, userAllowlist: [ev.bundleIdentifier], isSingleLineText: false, menuItemPasteAvailable: false, menuItemExplicitlyDisabled: true, postEventGranted: true, keyboardCommandVAvailable: true),
            .copy(.dispatchUnavailable)
        )
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .strictAllowlist, expected: ev, current: ev, userAllowlist: [ev.bundleIdentifier], isSingleLineText: false, menuItemPasteAvailable: false, menuItemExplicitlyDisabled: false, menuItemLookupUncertain: true, postEventGranted: true, keyboardCommandVAvailable: true),
            .copy(.dispatchUnavailable),
            "Uncertain/ambiguous menu lookup must fail closed even in Tier 2"
        )
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .strictAllowlist, expected: ev, current: ev, userAllowlist: [ev.bundleIdentifier], isSingleLineText: false, menuItemPasteAvailable: false, menuItemExplicitlyDisabled: false, postEventGranted: true, keyboardCommandVAvailable: true),
            .dispatch(.cgEventCommandV)
        )
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .strictAllowlist, expected: ev, current: ev, userAllowlist: [ev.bundleIdentifier], isSingleLineText: false, menuItemPasteAvailable: false, menuItemExplicitlyDisabled: false, postEventGranted: false, keyboardCommandVAvailable: true),
            .copy(.dispatchUnavailable)
        )
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .strictAllowlist, expected: ev, current: ev, userAllowlist: [ev.bundleIdentifier], isSingleLineText: false, menuItemPasteAvailable: false, menuItemExplicitlyDisabled: false, postEventGranted: true, keyboardCommandVAvailable: false),
            .copy(.dispatchUnavailable)
        )
        // User denylist blocks even in Tier 1.
        XCTAssertEqual(
            PastePolicy.evaluateDispatch(enabled: true, accessibilityGranted: true, mode: .safeTargets, expected: ev, current: ev, userDenylist: [ev.bundleIdentifier]),
            .copy(.denylisted)
        )
    }

    func testSingleLinePayloadClassifierRejectsControlCharsMixedRTFImagesAndFiles() {
        let single = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("hello\tworld".utf8))])
        XCTAssertTrue(PastePolicy.isSingleLineTextPayload(single))

        for unsafe in ["line1\nline2", "line1\rline2", "line1\r\nline2", "a\u{0085}b", "a\u{2028}b", "a\u{2029}b", "a\u{000B}b", "cmd\u{000F}", "\u{001B}[201~rm -rf", "ctrl\u{0003}c", "bidi\u{202E}txt"] {
            let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(unsafe.utf8))])
            XCTAssertFalse(PastePolicy.isSingleLineTextPayload(payload), "Must reject control/line-break/bidi payload")
        }
        // Mixed RTF + single-line plain text is rejected in Tier 1 because RTF may hold paragraph breaks.
        let mixedRTF = ClipPayload(representations: [
            .init(type: "public.utf8-plain-text", data: Data("single line".utf8)),
            .init(type: "public.rtf", data: Data("{\\rtf1 line1\\par line2}".utf8)),
        ])
        XCTAssertFalse(PastePolicy.isSingleLineTextPayload(mixedRTF))

        let imagePayload = ClipPayload(representations: [.init(type: "public.png", data: Data([0x89, 0x50, 0x4E, 0x47]))])
        XCTAssertFalse(PastePolicy.isSingleLineTextPayload(imagePayload))
        let filePayload = ClipPayload(fileReferences: [.init(urlString: "file:///tmp/example.txt", displayName: "example.txt")])
        XCTAssertFalse(PastePolicy.isSingleLineTextPayload(filePayload))
    }

    func testExcludedTransitionAndPauseNeverCapture() {
        XCTAssertFalse(CapturePolicy.permits(enabled: true, paused: false, lifecycleActive: true, source: .init(), foregroundBundleIdentifier: "safe", previousForegroundBundleIdentifier: "excluded", excluded: ["excluded"]))
        XCTAssertFalse(CapturePolicy.permits(enabled: true, paused: true, lifecycleActive: true, source: .init(), foregroundBundleIdentifier: nil, previousForegroundBundleIdentifier: nil, excluded: []))
    }
}
