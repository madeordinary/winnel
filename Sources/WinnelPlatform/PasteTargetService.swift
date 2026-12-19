import AppKit
@preconcurrency import ApplicationServices
@preconcurrency import Carbon
import WinnelCore

public enum PasteDispatchResult: String, Sendable {
    case dispatched
    /// `AXPress` returned a timeout / `.cannotComplete` after invoking Paste; the destination may
    /// have already consumed the clipboard, so callers must NOT instruct the user to press ⌘V or
    /// auto-advance a queue without verification.
    case indeterminate
    case manualFallback
}

public struct PasteCompatibilityRule: Sendable {
    public var bundleIdentifier: String
    public var role: String
    public var testedAppVersion: String?
    public var testedAppBuild: String?
    public init(bundleIdentifier: String, role: String, testedAppVersion: String? = nil, testedAppBuild: String? = nil) {
        self.bundleIdentifier = bundleIdentifier; self.role = role
        self.testedAppVersion = testedAppVersion; self.testedAppBuild = testedAppBuild
    }
    public func matches(bundle: String, role: String, version: String?, build: String?) -> Bool {
        testedAppVersion != nil && testedAppBuild != nil && bundleIdentifier == bundle && self.role == role && testedAppVersion == version && testedAppBuild == build
    }
}

/// Resolves the physical virtual keycode that produces `'v'`/`'V'` on the Command layer of a
/// macOS keyboard layout (`UCKeyboardLayout`), rejecting input methods and ambiguous layouts.
public enum KeyboardLayoutCommandVResolver {
    public static func resolveCommandVKeyCode(layoutData: Data, keyboardType: UInt32) -> UInt16? {
        guard layoutData.count >= MemoryLayout<UCKeyboardLayout>.size else { return nil }
        let commandModifierState = UInt32(cmdKey >> 8) & 0xFF
        return layoutData.withUnsafeBytes { rawBuffer -> UInt16? in
            guard let baseAddress = rawBuffer.baseAddress else { return nil }
            let layoutPointer = baseAddress.assumingMemoryBound(to: UCKeyboardLayout.self)
            var matches: [UInt16] = []
            for keyCode in UInt16(0)..<UInt16(128) {
                var deadKeyState: UInt32 = 0
                var chars: [UniChar] = [0, 0, 0, 0]
                var actualLength: Int = 0
                let status = UCKeyTranslate(
                    layoutPointer,
                    keyCode,
                    UInt16(kUCKeyActionDown),
                    commandModifierState,
                    keyboardType,
                    OptionBits(kUCKeyTranslateNoDeadKeysMask),
                    &deadKeyState,
                    chars.count,
                    &actualLength,
                    &chars
                )
                guard status == noErr, deadKeyState == 0, actualLength == 1 else { continue }
                if chars[0] == 0x0076 || chars[0] == 0x0056 { // 'v' or 'V'
                    matches.append(keyCode)
                    if matches.count > 1 { return nil } // Reject ambiguous multi-key mappings.
                }
            }
            return matches.count == 1 ? matches[0] : nil
        }
    }

    /// Rejects active IMEs (`TISCopyCurrentKeyboardInputSource` whose type is not `kTISTypeKeyboardLayout`)
    /// so input methods never inherit an unrelated underlying ASCII keyboard layout.
    public static func currentCommandVKeyCode() -> UInt16? {
        guard let selected = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let typeRaw = TISGetInputSourceProperty(selected, kTISPropertyInputSourceType) else { return nil }
        let sourceType = Unmanaged<CFString>.fromOpaque(typeRaw).takeUnretainedValue() as String
        guard sourceType == (kTISTypeKeyboardLayout as String) else { return nil }
        guard let raw = TISGetInputSourceProperty(selected, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return resolveCommandVKeyCode(layoutData: data, keyboardType: UInt32(LMGetKbdType()))
    }
}

/// Any observed destination change is irreversible for this invocation, even if it returns.
@MainActor final class TargetObservationState {
    private(set) var changed = false
    var onInvalidated: (@MainActor () -> Void)?
    func invalidate() {
        let wasChanged = changed
        changed = true
        if !wasChanged {
            let callback = onInvalidated
            onInvalidated = nil
            callback?()
        }
    }
}

@MainActor private final class TargetAXObservation {
    let state = TargetObservationState()
    private var observer: AXObserver?
    private var registrations: [(AXUIElement, String)] = []
    init?(pid: pid_t, application: AXUIElement, deadline: ContinuousClock.Instant) {
        guard ContinuousClock.now < deadline else { return nil }
        var created: AXObserver?
        guard AXObserverCreate(pid, { _, _, _, context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<TargetAXObservation>.fromOpaque(context).takeUnretainedValue().state.invalidate()
            }
        }, &created) == .success, let created, ContinuousClock.now < deadline else { return nil }
        observer = created
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
        guard register(application, kAXFocusedUIElementChangedNotification, deadline: deadline),
              register(application, kAXFocusedWindowChangedNotification, deadline: deadline) else { return nil }
    }
    func register(_ element: AXUIElement, _ notification: String, deadline: ContinuousClock.Instant) -> Bool {
        let remaining = ContinuousClock.now.duration(to: deadline)
        let seconds = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
        guard seconds > 0, let observer else { return false }
        let clamped = max(Float(0.005), min(Float(0.2), Float(seconds)))
        guard AXUIElementSetMessagingTimeout(element, clamped) == .success else { return false }
        guard AXObserverAddNotification(observer, element, notification as CFString, Unmanaged.passUnretained(self).toOpaque()) == .success,
              ContinuousClock.now < deadline else { return false }
        registrations.append((element, notification)); return true
    }
    isolated deinit {
        if let observer {
            for (element, notification) in registrations { AXObserverRemoveNotification(observer, element, notification as CFString) }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
    }
}

@MainActor public final class PasteTarget {
    fileprivate var invalidated = false
    fileprivate var observation: TargetAXObservation?
    fileprivate let pid: pid_t
    fileprivate let launchDate: Date
    fileprivate var appVersion: String?
    fileprivate var appBuild: String?
    public let bundleID: String
    public let appName: String
    public let isExplicitTier2: Bool
    fileprivate let hasPasteMenuItem: Bool
    fileprivate let menuItemLookupUncertain: Bool
    fileprivate let cachedPostEventGranted: Bool
    fileprivate let cachedCommandVAvailable: Bool
    fileprivate let window: AXUIElement
    fileprivate let element: AXUIElement
    fileprivate let selectedRange: AXValue?
    fileprivate let capturedEvidence: PasteTargetEvidence
    public var onInvalidated: (@MainActor () -> Void)?
    public var isValid: Bool { !invalidated && (observation?.state.changed == false) }

    public func invalidate() {
        let wasInvalidated = invalidated
        invalidated = true
        observation?.state.invalidate()
        if !wasInvalidated {
            let callback = onInvalidated
            onInvalidated = nil
            callback?()
        }
    }

    fileprivate init(
        pid: pid_t,
        launchDate: Date,
        bundleID: String,
        appName: String,
        isExplicitTier2: Bool,
        hasPasteMenuItem: Bool,
        menuItemLookupUncertain: Bool,
        cachedPostEventGranted: Bool,
        cachedCommandVAvailable: Bool,
        window: AXUIElement,
        element: AXUIElement,
        selectedRange: AXValue?,
        capturedEvidence: PasteTargetEvidence
    ) {
        self.pid = pid
        self.launchDate = launchDate
        self.bundleID = bundleID
        self.appName = appName
        self.isExplicitTier2 = isExplicitTier2
        self.hasPasteMenuItem = hasPasteMenuItem
        self.menuItemLookupUncertain = menuItemLookupUncertain
        self.cachedPostEventGranted = cachedPostEventGranted
        self.cachedCommandVAvailable = cachedCommandVAvailable
        self.window = window
        self.element = element
        self.selectedRange = selectedRange
        self.capturedEvidence = capturedEvidence
    }
}

/// Injectable AX menu-bar query surface so unit tests can deterministically exercise every
/// truncation, AX error, ambiguity, and deadline overrun edge case without TCC consent.
public enum PasteMenuItemLookup<Element> {
    /// Unique leaf `Edit › Paste` (`⌘V`, Command-only) menu item found (and enabled if required).
    case enabled(Element)
    /// Unique leaf `⌘V` menu item exists, and the app explicitly disabled it (`kAXEnabled == false`).
    case disabled
    /// Full menu bar scanned cleanly with zero AX errors, zero truncation, and confirmed zero `⌘V` items exist.
    case confirmedAbsent
    /// Menu scan hit an AX error, timeout, deadline, truncation, or ambiguous duplicate `⌘V` items — must fail closed to Copy.
    case indeterminate
}

@MainActor public protocol PasteMenuAXReader {
    associatedtype Element
    func elementAttribute(_ element: Element, _ name: String, deadline: ContinuousClock.Instant) -> (status: AXError, element: Element?)
    func childElements(_ element: Element, deadline: ContinuousClock.Instant) -> (status: AXError, elements: [Element]?)
    func readStringAttribute(_ element: Element, _ name: String, deadline: ContinuousClock.Instant) -> (status: AXAttributeReadStatus, value: String?)
    func readIntAttribute(_ element: Element, _ name: String, deadline: ContinuousClock.Instant) -> (status: AXError, value: Int?)
    func readBoolAttribute(_ element: Element, _ name: String, deadline: ContinuousClock.Instant) -> (status: AXError, value: Bool?)
    func prepareMatchedElement(_ element: Element) -> Element
}

@MainActor public final class PasteTargetService {
    private static let axMessagingTimeout: Float = 0.2
    private static let captureBudget = Duration.milliseconds(90)
    private static let dispatchMenuBudget = Duration.milliseconds(120)
    private static let maxAncestorDepth = 6
    private static let maxTopLevelMenus = 24
    private static let maxMenuItemsPerMenu = 80
    private static let capturedWindowToken = "captured-window"
    private static let capturedControlToken = "captured-control"

    private struct MenuProbeCacheKey: Hashable {
        let pid: pid_t
        let launchTimestamp: TimeInterval
    }
    private enum MenuProbeSummary {
        case present
        case confirmedAbsent
        case uncertain
    }

    private struct MenuProbeCacheEntry {
        let summary: MenuProbeSummary
        let expiresAt: ContinuousClock.Instant?
    }
    private static let uncertainMenuProbeTTL = Duration.seconds(15)

    private weak var pending: PasteTarget?
    private var activationObserver: NSObjectProtocol?
    private var activationGeneration = 0
    private var menuProbeCache: [MenuProbeCacheKey: MenuProbeCacheEntry] = [:]
    private var menuProbeCacheOrder: [MenuProbeCacheKey] = []

    public var directPasteEnabled = false
    public var mode: DirectPasteMode = .strictAllowlist
    public var userAllowlist: Set<String> = []
    public var userDenylist: Set<String> = []
    /// Empirical compatibility rules remain empty until an app/version/build has observed integration evidence.
    public var compatibilityRules: [PasteCompatibilityRule]

    public init(compatibilityRules: [PasteCompatibilityRule] = []) {
        self.compatibilityRules = compatibilityRules
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            let activatedPID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                self?.activationGeneration += 1
                guard let target = self?.pending, let pid = activatedPID else { return }
                if pid != target.pid { target.invalidate() }
            }
        }
    }

    isolated deinit {
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
    }

    public func configure(enabled: Bool, mode: DirectPasteMode, allowlist: Set<String>, denylist: Set<String>) {
        let changed = directPasteEnabled != enabled || self.mode != mode || userAllowlist != allowlist || userDenylist != denylist
        directPasteEnabled = enabled
        self.mode = mode
        userAllowlist = allowlist
        userDenylist = denylist
        if changed, !enabled {
            invalidatePendingTarget()
            menuProbeCache.removeAll()
            menuProbeCacheOrder.removeAll()
        }
    }

    public func invalidatePendingTarget() {
        pending?.invalidate()
        pending = nil
    }

    public var hasPermission: Bool { AXIsProcessTrusted() }
    public var hasPostEventPermission: Bool { CGPreflightPostEventAccess() }

    /// Call only in response to the user's explicit Enable Direct Paste / Accessibility settings action.
    public func requestPermissionFromUserAction() -> Bool {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    // MARK: - Low-level AX attribute helpers (timeout & deadline applied to EVERY element)

    private static let minAXTimeoutSeconds: Float = 0.005
    private static let finalMicroCheckBudget = Duration.milliseconds(40)

    private func remainingTimeout(until deadline: ContinuousClock.Instant?) -> Float? {
        guard let deadline else { return Self.axMessagingTimeout }
        let remaining = ContinuousClock.now.duration(to: deadline)
        let seconds = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
        guard seconds > 0 else { return nil }
        return max(Self.minAXTimeoutSeconds, min(Self.axMessagingTimeout, Float(seconds)))
    }

    private func withTimeout(_ element: AXUIElement, seconds: Float = axMessagingTimeout) -> AXUIElement {
        AXUIElementSetMessagingTimeout(element, seconds)
        return element
    }

    private func copyAttribute(_ element: AXUIElement, _ name: String, deadline: ContinuousClock.Instant? = nil) -> (status: AXError, value: CFTypeRef?) {
        guard let timeout = remainingTimeout(until: deadline) else { return (.cannotComplete, nil) }
        guard AXUIElementSetMessagingTimeout(element, timeout) == .success else { return (.cannotComplete, nil) }
        var result: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, name as CFString, &result)
        if let deadline, ContinuousClock.now >= deadline { return (.cannotComplete, nil) }
        return (status, status == .success ? result : nil)
    }

    private func elementAttribute(_ element: AXUIElement, _ name: String, deadline: ContinuousClock.Instant? = nil) -> (status: AXError, element: AXUIElement?) {
        let (status, value) = copyAttribute(element, name, deadline: deadline)
        guard status == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return (status, nil)
        }
        return (.success, withTimeout(unsafeDowncast(value, to: AXUIElement.self)))
    }

    private func readStringAttribute(_ element: AXUIElement, _ name: String, deadline: ContinuousClock.Instant? = nil) -> (status: AXAttributeReadStatus, value: String?) {
        let (status, value) = copyAttribute(element, name, deadline: deadline)
        switch status {
        case .success:
            if let string = value as? String { return (.present, string) }
            return (.failed, nil)
        case .attributeUnsupported, .noValue:
            return (.unsupported, nil)
        default:
            return (.failed, nil)
        }
    }

    private func readStringListAttribute(_ element: AXUIElement, _ name: String, deadline: ContinuousClock.Instant? = nil) -> (status: AXAttributeReadStatus, values: [String]) {
        let (status, value) = copyAttribute(element, name, deadline: deadline)
        switch status {
        case .success:
            if let list = value as? [String] { return (.present, list) }
            if let single = value as? String { return (.present, [single]) }
            return (.failed, [])
        case .attributeUnsupported, .noValue:
            return (.unsupported, [])
        default:
            return (.failed, [])
        }
    }

    private func rangeAttribute(_ element: AXUIElement, deadline: ContinuousClock.Instant? = nil) -> (status: AXAttributeReadStatus, range: AXValue?) {
        let (status, value) = copyAttribute(element, kAXSelectedTextRangeAttribute, deadline: deadline)
        switch status {
        case .success:
            guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return (.failed, nil) }
            let axVal = unsafeDowncast(value, to: AXValue.self)
            guard AXValueGetType(axVal) == .cfRange else { return (.failed, nil) }
            return (.present, axVal)
        case .attributeUnsupported, .noValue:
            return (.unsupported, nil)
        default:
            return (.failed, nil)
        }
    }

    private func isAttributeSettable(_ element: AXUIElement, _ name: String, deadline: ContinuousClock.Instant? = nil) -> (status: AXAttributeReadStatus, settable: Bool) {
        guard let timeout = remainingTimeout(until: deadline) else { return (.failed, false) }
        guard AXUIElementSetMessagingTimeout(element, timeout) == .success else { return (.failed, false) }
        var flag = DarwinBoolean(false)
        let status = AXUIElementIsAttributeSettable(element, name as CFString, &flag)
        if let deadline, ContinuousClock.now >= deadline { return (.failed, false) }
        switch status {
        case .success:
            return (.present, flag.boolValue)
        case .attributeUnsupported, .noValue:
            return (.unsupported, false)
        default:
            return (.failed, false)
        }
    }

    private struct EditabilityInspection {
        var valueSettable: Bool
        var selectionRangeSettable: Bool
        var hadError: Bool
    }

    private func inspectEditability(_ element: AXUIElement, deadline: ContinuousClock.Instant) -> EditabilityInspection {
        let valueRes = isAttributeSettable(element, kAXValueAttribute, deadline: deadline)
        let rangeRes = isAttributeSettable(element, kAXSelectedTextRangeAttribute, deadline: deadline)
        return EditabilityInspection(
            valueSettable: valueRes.settable,
            selectionRangeSettable: rangeRes.settable,
            hadError: valueRes.status == .failed || rangeRes.status == .failed || ContinuousClock.now >= deadline
        )
    }

    private struct AncestorInspection {
        var hasTerminalMarker = false
        var hasSecureAncestor = false
        var hadError = false
    }

    /// Walks the focused control and up to `maxAncestorDepth` AX parents inspecting role, subrole,
    /// identifier, DOM class list, description and title for terminal/xterm markers.
    private func inspectAncestors(startingAt focused: AXUIElement, application: AXUIElement, deadline: ContinuousClock.Instant) -> AncestorInspection {
        var inspection = AncestorInspection()
        var current: AXUIElement = withTimeout(focused)
        for depth in 0...Self.maxAncestorDepth {
            if ContinuousClock.now >= deadline {
                inspection.hadError = true
                return inspection
            }
            var markers: [String] = []
            for attr in [kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute, kAXDescriptionAttribute, kAXTitleAttribute] {
                let res = readStringAttribute(current, attr, deadline: deadline)
                if res.status == .failed {
                    inspection.hadError = true
                } else if let text = res.value, !text.isEmpty {
                    if attr == kAXSubroleAttribute, text == kAXSecureTextFieldSubrole {
                        inspection.hasSecureAncestor = true
                    }
                    markers.append(text)
                }
            }
            let domClasses = readStringListAttribute(current, "AXDOMClassList", deadline: deadline)
            if domClasses.status == .failed {
                inspection.hadError = true
            } else if !domClasses.values.isEmpty {
                markers.append(contentsOf: domClasses.values)
            }
            if PasteTargetLists.containsTerminalMarker(markers) {
                inspection.hasTerminalMarker = true
                return inspection
            }
            guard depth < Self.maxAncestorDepth else { break }
            let parentRes = elementAttribute(current, kAXParentAttribute, deadline: deadline)
            switch parentRes.status {
            case .success:
                guard let parent = parentRes.element else {
                    inspection.hadError = true
                    return inspection
                }
                if CFEqual(parent, application) || CFEqual(parent, current) {
                    return inspection
                }
                current = parent
            case .attributeUnsupported, .noValue:
                return inspection
            default:
                inspection.hadError = true
                return inspection
            }
        }
        return inspection
    }

    private struct LivePasteMenuAXReader: PasteMenuAXReader {
        let service: PasteTargetService
        func elementAttribute(_ element: AXUIElement, _ name: String, deadline: ContinuousClock.Instant) -> (status: AXError, element: AXUIElement?) {
            service.elementAttribute(element, name, deadline: deadline)
        }
        func childElements(_ element: AXUIElement, deadline: ContinuousClock.Instant) -> (status: AXError, elements: [AXUIElement]?) {
            let res = service.copyAttribute(element, kAXChildrenAttribute, deadline: deadline)
            if res.status == .success {
                if let list = res.value as? [AXUIElement] { return (.success, list) }
                return (.failure, nil)
            }
            return (res.status, nil)
        }
        func readStringAttribute(_ element: AXUIElement, _ name: String, deadline: ContinuousClock.Instant) -> (status: AXAttributeReadStatus, value: String?) {
            service.readStringAttribute(element, name, deadline: deadline)
        }
        func readIntAttribute(_ element: AXUIElement, _ name: String, deadline: ContinuousClock.Instant) -> (status: AXError, value: Int?) {
            let res = service.copyAttribute(element, name, deadline: deadline)
            if res.status == .success {
                if let num = (res.value as? NSNumber)?.intValue { return (.success, num) }
                return (.failure, nil)
            }
            return (res.status, nil)
        }
        func readBoolAttribute(_ element: AXUIElement, _ name: String, deadline: ContinuousClock.Instant) -> (status: AXError, value: Bool?) {
            let res = service.copyAttribute(element, name, deadline: deadline)
            if res.status == .success {
                if let flag = (res.value as? NSNumber)?.boolValue { return (.success, flag) }
                return (.failure, nil)
            }
            return (res.status, nil)
        }
        func prepareMatchedElement(_ element: AXUIElement) -> AXUIElement {
            service.withTimeout(element)
        }
    }

    /// Locates the target app's unique `Edit › Paste` menu item strictly by `kAXMenuItemCmdChar == "V"`,
    /// `kAXMenuItemCmdModifiers == 0` (`kAXMenuItemModifierNone`, Command-only), leaf item, and no
    /// virtual-key override. Requires successful container reads at every menu level, inspects nested
    /// submenus within bounded depth and item limits, and returns `.indeterminate` on ANY AX error,
    /// unavailable container, cap/depth overrun, deadline overrun, or duplicate match — even after
    /// finding a candidate.
    public static func scanPasteMenuItem<Reader: PasteMenuAXReader>(
        in application: Reader.Element,
        reader: Reader,
        requireEnabled: Bool,
        deadline: ContinuousClock.Instant,
        commandVKeyCode: Int? = 9,
        maxTopLevelMenus: Int = 24,
        maxSubmenusPerBarItem: Int = 4,
        maxMenuItemsPerMenu: Int = 80,
        maxSubmenuDepth: Int = 4,
        maxTotalMenuItems: Int = 400
    ) -> PasteMenuItemLookup<Reader.Element> {
        guard ContinuousClock.now < deadline else { return .indeterminate }
        let menuBarRes = reader.elementAttribute(application, kAXMenuBarAttribute, deadline: deadline)
        guard ContinuousClock.now < deadline, menuBarRes.status == .success, let menuBar = menuBarRes.element else {
            return .indeterminate
        }
        let topBarRes = reader.childElements(menuBar, deadline: deadline)
        guard ContinuousClock.now < deadline, topBarRes.status == .success, let topBarItems = topBarRes.elements else {
            return .indeterminate
        }

        // Scan EVERY top-level menu (including index 0 so a non-Apple first menu carrying a disabled
        // ⌘V cannot be skipped; Apple's own menu has ~8 items with no ⌘V) plus bounded nested submenus.
        if topBarItems.count > maxTopLevelMenus + 1 { return .indeterminate }

        var matches: [Reader.Element] = []
        var totalScannedItems = 0

        func scanMenuItems(_ items: [Reader.Element], depth: Int) -> Bool {
            guard items.count <= maxMenuItemsPerMenu else { return false }
            for menuItem in items {
                if ContinuousClock.now >= deadline { return false }
                totalScannedItems += 1
                if totalScannedItems > maxTotalMenuItems { return false }

                let childRes = reader.childElements(menuItem, deadline: deadline)
                if ContinuousClock.now >= deadline { return false }
                switch childRes.status {
                case .success:
                    guard let nested = childRes.elements else { return false }
                    if !nested.isEmpty {
                        guard depth < maxSubmenuDepth, nested.count <= maxSubmenusPerBarItem else { return false }
                        for nestedContainer in nested {
                            if ContinuousClock.now >= deadline { return false }
                            let nestedItemsRes = reader.childElements(nestedContainer, deadline: deadline)
                            guard ContinuousClock.now < deadline,
                                  nestedItemsRes.status == .success,
                                  let nestedItems = nestedItemsRes.elements else { return false }
                            guard scanMenuItems(nestedItems, depth: depth + 1) else { return false }
                        }
                        continue
                    }
                case .attributeUnsupported, .noValue:
                    break
                default:
                    return false
                }

                let charRes = reader.readStringAttribute(menuItem, kAXMenuItemCmdCharAttribute, deadline: deadline)
                if ContinuousClock.now >= deadline { return false }
                if charRes.status == .failed { return false }
                let normalizedChar = (charRes.status == .present ? charRes.value : nil)?.uppercased() ?? ""
                if normalizedChar != "V" {
                    // Before skipping an item with absent/empty CmdChar, check whether it binds a
                    // virtual-key-only Command+V shortcut (ANSI V = 9 or the active keyboard layout's
                    // Command+V keyCode, including keyCode 0 when a custom layout maps 0 to V); ignore
                    // unrelated special-key shortcuts like ⌘⌫ (51) or ⌘↩ (36).
                    if normalizedChar.isEmpty {
                        let vkRes = reader.readIntAttribute(menuItem, kAXMenuItemCmdVirtualKeyAttribute, deadline: deadline)
                        if ContinuousClock.now >= deadline { return false }
                        switch vkRes.status {
                        case .success:
                            guard let vk = vkRes.value else { return false }
                            let couldBePasteKey = (vk == 9) || (commandVKeyCode.map { vk == $0 } ?? false)
                            if couldBePasteKey {
                                let modRes = reader.readIntAttribute(menuItem, kAXMenuItemCmdModifiersAttribute, deadline: deadline)
                                if ContinuousClock.now >= deadline { return false }
                                guard modRes.status == .success, let modifiers = modRes.value else { return false }
                                if modifiers == 0 { return false }
                            }
                        case .attributeUnsupported, .noValue:
                            break
                        default:
                            return false
                        }
                    }
                    continue
                }

                let modRes = reader.readIntAttribute(menuItem, kAXMenuItemCmdModifiersAttribute, deadline: deadline)
                if ContinuousClock.now >= deadline { return false }
                guard modRes.status == .success, let modifiers = modRes.value else {
                    return false
                }
                guard modifiers == 0 else { continue }

                let vkRes = reader.readIntAttribute(menuItem, kAXMenuItemCmdVirtualKeyAttribute, deadline: deadline)
                if ContinuousClock.now >= deadline { return false }
                switch vkRes.status {
                case .success:
                    guard let vk = vkRes.value else { return false }
                    // A Command+"V" menu item that also specifies a non-zero virtual key (e.g. ANSI V = 9)
                    // may still be Paste (including disabled Paste); fail closed rather than reporting absent.
                    if vk != 0 { return false }
                case .attributeUnsupported, .noValue:
                    break
                default:
                    return false
                }

                matches.append(reader.prepareMatchedElement(menuItem))
                if matches.count > 1 { return false } // Duplicate ⌘V menu items — fail closed.
            }
            return true
        }

        for menuBarItem in topBarItems {
            if ContinuousClock.now >= deadline { return .indeterminate }
            let subRes = reader.childElements(menuBarItem, deadline: deadline)
            guard ContinuousClock.now < deadline, subRes.status == .success, let submenus = subRes.elements else {
                return .indeterminate
            }
            if submenus.count > maxSubmenusPerBarItem { return .indeterminate }
            for submenu in submenus {
                if ContinuousClock.now >= deadline { return .indeterminate }
                let itemsRes = reader.childElements(submenu, deadline: deadline)
                guard ContinuousClock.now < deadline, itemsRes.status == .success, let menuItems = itemsRes.elements else {
                    return .indeterminate
                }
                guard scanMenuItems(menuItems, depth: 0) else { return .indeterminate }
            }
        }
        guard ContinuousClock.now < deadline else { return .indeterminate }
        if matches.isEmpty {
            return .confirmedAbsent
        }
        guard matches.count == 1, let candidate = matches.first else { return .indeterminate }
        if requireEnabled {
            let enabledRes = reader.readBoolAttribute(candidate, kAXEnabledAttribute, deadline: deadline)
            guard ContinuousClock.now < deadline, enabledRes.status == .success, let enabled = enabledRes.value else {
                return .indeterminate
            }
            return enabled ? .enabled(candidate) : .disabled
        }
        return .enabled(candidate)
    }

    private func findPasteMenuItem(
        in application: AXUIElement,
        requireEnabled: Bool,
        deadline: ContinuousClock.Instant,
        commandVKeyCode: Int?
    ) -> PasteMenuItemLookup<AXUIElement> {
        Self.scanPasteMenuItem(
            in: application,
            reader: LivePasteMenuAXReader(service: self),
            requireEnabled: requireEnabled,
            deadline: deadline,
            commandVKeyCode: commandVKeyCode,
            maxTopLevelMenus: Self.maxTopLevelMenus,
            maxSubmenusPerBarItem: 4,
            maxMenuItemsPerMenu: Self.maxMenuItemsPerMenu
        )
    }

    private func cachedMenuProbeSummary(for pid: pid_t, launchDate: Date, application: AXUIElement, deadline: ContinuousClock.Instant) -> MenuProbeSummary {
        let key = MenuProbeCacheKey(pid: pid, launchTimestamp: launchDate.timeIntervalSinceReferenceDate)
        if let cached = menuProbeCache[key] {
            if let expiresAt = cached.expiresAt, ContinuousClock.now >= expiresAt {
                menuProbeCache.removeValue(forKey: key)
                menuProbeCacheOrder.removeAll { $0 == key }
            } else {
                return cached.summary
            }
        }
        let lookup = findPasteMenuItem(
            in: application,
            requireEnabled: false,
            deadline: deadline,
            commandVKeyCode: KeyboardLayoutCommandVResolver.currentCommandVKeyCode().map(Int.init)
        )
        let summary: MenuProbeSummary
        switch lookup {
        case .enabled, .disabled: summary = .present
        case .confirmedAbsent: summary = .confirmedAbsent
        case .indeterminate: summary = .uncertain
        }
        // Cache `.present`/`.confirmedAbsent` for the process lifetime, and cache `.uncertain`
        // for a short bounded cooldown so one cold scan does not permanently disable Direct Paste
        // while avoiding repeated 90 ms stalls on consecutive palette openings.
        let expiry: ContinuousClock.Instant? = (summary == .uncertain)
            ? ContinuousClock.now.advanced(by: Self.uncertainMenuProbeTTL)
            : nil
        menuProbeCache[key] = MenuProbeCacheEntry(summary: summary, expiresAt: expiry)
        menuProbeCacheOrder.removeAll { $0 == key }
        menuProbeCacheOrder.append(key)
        while menuProbeCacheOrder.count > 8 {
            let evicted = menuProbeCacheOrder.removeFirst()
            menuProbeCache.removeValue(forKey: evicted)
        }
        return summary
    }

    // MARK: - Capture & Live Validity

    public func captureTarget() -> PasteTarget? {
        invalidatePendingTarget()
        let deadline = ContinuousClock.now.advanced(by: Self.captureBudget)
        let activationEpoch = activationGeneration
        guard directPasteEnabled, hasPermission, !IsSecureEventInputEnabled(),
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let bundle = app.bundleIdentifier,
              let launch = app.launchDate else { return nil }

        // Fail closed early before touching AX on hard-denied, user-denied, or unapproved apps.
        guard !PasteTargetLists.isHardDenied(bundle), !userDenylist.contains(bundle) else { return nil }
        let matchesAnyCompatibilityBundle = compatibilityRules.contains(where: { $0.bundleIdentifier == bundle })
        let inAllowlist = userAllowlist.contains(bundle)
        switch mode {
        case .strictAllowlist:
            guard inAllowlist || matchesAnyCompatibilityBundle else { return nil }
        case .safeTargets:
            if !inAllowlist && !matchesAnyCompatibilityBundle && PasteTargetLists.isTerminalHostingIDE(bundle) {
                return nil
            }
        }

        let appBundle = app.bundleURL.flatMap(Bundle.init(url:))
        let version = appBundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = appBundle?.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let appName = app.localizedName ?? bundle

        let application = withTimeout(AXUIElementCreateApplication(app.processIdentifier))
        guard let observation = TargetAXObservation(pid: app.processIdentifier, application: application, deadline: deadline) else { return nil }

        let focusedRes = elementAttribute(application, kAXFocusedUIElementAttribute, deadline: deadline)
        let windowRes = elementAttribute(application, kAXFocusedWindowAttribute, deadline: deadline)
        guard focusedRes.status == .success, let focused = focusedRes.element,
              windowRes.status == .success, let window = windowRes.element else { return nil }

        let roleRes = readStringAttribute(focused, kAXRoleAttribute, deadline: deadline)
        let subroleRes = readStringAttribute(focused, kAXSubroleAttribute, deadline: deadline)
        guard roleRes.status == .present, let role = roleRes.value else { return nil }

        let editability = inspectEditability(focused, deadline: deadline)
        let ancestors = inspectAncestors(startingAt: focused, application: application, deadline: deadline)
        let rangeRes = rangeAttribute(focused, deadline: deadline)
        if rangeRes.status == .present {
            guard observation.register(focused, kAXSelectedTextChangedNotification, deadline: deadline) else { return nil }
        }
        let hasVerifiedRule = compatibilityRules.contains(where: { $0.matches(bundle: bundle, role: role, version: version, build: build) })
        let isExplicitTier2 = inAllowlist || hasVerifiedRule

        // Bounded & cached menu probe so palette opening stays fast; dispatch always re-probes live enablement.
        let menuSummary = cachedMenuProbeSummary(for: app.processIdentifier, launchDate: launch, application: application, deadline: deadline)
        guard ContinuousClock.now < deadline else { return nil }
        let hasPasteMenuItem = (menuSummary == .present)
        let menuUncertain = (menuSummary == .uncertain)
        let postEventGranted = isExplicitTier2 && !hasPasteMenuItem ? hasPostEventPermission : false
        let commandVAvailable = postEventGranted ? (KeyboardLayoutCommandVResolver.currentCommandVKeyCode() != nil) : false

        let evidence = PasteTargetEvidence(
            bundleIdentifier: bundle,
            processIdentifier: app.processIdentifier,
            launchTimestamp: launch.timeIntervalSinceReferenceDate,
            windowIdentifier: Self.capturedWindowToken,
            controlIdentifier: Self.capturedControlToken,
            role: role,
            subrole: subroleRes.value,
            subroleStatus: subroleRes.status,
            isEditableSettable: editability.valueSettable,
            isSelectionRangeSettable: editability.selectionRangeSettable,
            hasSelectionRange: rangeRes.range != nil,
            hasTerminalAncestor: ancestors.hasTerminalMarker,
            isSecure: subroleRes.value == kAXSecureTextFieldSubrole || ancestors.hasSecureAncestor,
            isAmbiguous: editability.hadError || ancestors.hadError || rangeRes.status == .failed || ContinuousClock.now >= deadline,
            hasVerifiedCompatibilityRule: hasVerifiedRule
        )

        let capturePlan = PastePolicy.evaluateDispatch(
            enabled: directPasteEnabled,
            accessibilityGranted: hasPermission,
            secureEventInputEnabled: IsSecureEventInputEnabled(),
            mode: mode,
            expected: evidence,
            current: evidence,
            userAllowlist: userAllowlist,
            userDenylist: userDenylist,
            competingFocusChange: observation.state.changed || activationGeneration != activationEpoch,
            isSingleLineText: true,
            menuItemPasteAvailable: hasPasteMenuItem,
            menuItemExplicitlyDisabled: false,
            menuItemLookupUncertain: menuUncertain,
            postEventGranted: postEventGranted,
            keyboardCommandVAvailable: commandVAvailable
        )
        guard case .dispatch = capturePlan else { return nil }

        // Settled re-read: focus, window and selection must not have moved while reading AX attributes.
        let settledFocus = elementAttribute(application, kAXFocusedUIElementAttribute, deadline: deadline)
        let settledWindow = elementAttribute(application, kAXFocusedWindowAttribute, deadline: deadline)
        guard settledFocus.status == .success, let sf = settledFocus.element, CFEqual(sf, focused),
              settledWindow.status == .success, let sw = settledWindow.element, CFEqual(sw, window) else { return nil }
        if let originalRange = rangeRes.range {
            let settledRange = rangeAttribute(focused, deadline: deadline)
            guard settledRange.status == .present, let sr = settledRange.range, CFEqual(sr, originalRange) else { return nil }
        }
        guard ContinuousClock.now < deadline,
              !observation.state.changed,
              activationGeneration == activationEpoch,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return nil }

        let target = PasteTarget(
            pid: app.processIdentifier,
            launchDate: launch,
            bundleID: bundle,
            appName: appName,
            isExplicitTier2: isExplicitTier2,
            hasPasteMenuItem: hasPasteMenuItem,
            menuItemLookupUncertain: menuUncertain,
            cachedPostEventGranted: postEventGranted,
            cachedCommandVAvailable: commandVAvailable,
            window: window,
            element: focused,
            selectedRange: rangeRes.range,
            capturedEvidence: evidence
        )
        target.appVersion = version
        target.appBuild = build
        target.observation = observation
        observation.state.onInvalidated = { [weak target] in target?.invalidate() }
        pending = target
        return target
    }

    /// Evaluates whether a captured target is currently eligible for Direct Paste of a given payload
    /// shape for honest dynamic UI labeling without performing synchronous TCC or TIS calls per render.
    public func canDispatch(to target: PasteTarget, isSingleLineText: Bool) -> Bool {
        guard target.isValid else { return false }
        let plan = PastePolicy.evaluateDispatch(
            enabled: directPasteEnabled,
            accessibilityGranted: true,
            secureEventInputEnabled: false,
            mode: mode,
            expected: target.capturedEvidence,
            current: target.capturedEvidence,
            userAllowlist: userAllowlist,
            userDenylist: userDenylist,
            competingFocusChange: !target.isValid,
            isSingleLineText: isSingleLineText,
            menuItemPasteAvailable: target.hasPasteMenuItem,
            menuItemExplicitlyDisabled: false,
            menuItemLookupUncertain: target.menuItemLookupUncertain,
            postEventGranted: target.cachedPostEventGranted,
            keyboardCommandVAvailable: target.cachedCommandVAvailable
        )
        if case .dispatch = plan { return true }
        return false
    }

    // MARK: - Modifier Wait & Dispatch

    /// Waits briefly for the invoking shortcut to be released without changing the saved
    /// destination. The caller's action/queue token must remain current throughout the wait.
    public func waitForModifiersThenDispatch(
        to target: PasteTarget,
        isSingleLineText: Bool = true,
        isCurrent: @MainActor () -> Bool
    ) async -> PasteDispatchResult {
        guard await Self.waitUntilReady(isCurrent: isCurrent, isReady: { Self.modifiersReleased() }) else { return .manualFallback }
        // Give already queued AX notifications and target menu validation a main-run-loop turn before final checks.
        do { try await Task.sleep(for: .milliseconds(20)) } catch { return .manualFallback }
        guard !Task.isCancelled, isCurrent(), target.isValid else { return .manualFallback }
        return dispatchPaste(to: target, isSingleLineText: isSingleLineText, isCurrent: isCurrent)
    }

    /// Injectable readiness keeps synthetic tests independent of AX consent and real input.
    public static func waitUntilReady(isCurrent: @MainActor () -> Bool, isReady: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while true {
            guard !Task.isCancelled, isCurrent(), ContinuousClock.now < deadline else { return false }
            if isReady() { return !Task.isCancelled && isCurrent() }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return false }
        }
    }

    private static func modifiersReleased() -> Bool {
        CGEventSource.flagsState(.combinedSessionState).intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
    }

    private func inspectCurrentEvidence(for target: PasteTarget, application: AXUIElement, deadline: ContinuousClock.Instant) -> PasteTargetEvidence? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier == target.pid,
              app.launchDate == target.launchDate,
              app.bundleIdentifier == target.bundleID else { return nil }
        let appBundle = app.bundleURL.flatMap(Bundle.init(url:))
        let version = appBundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = appBundle?.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        guard version == target.appVersion, build == target.appBuild else { return nil }

        let focusedRes = elementAttribute(application, kAXFocusedUIElementAttribute, deadline: deadline)
        let windowRes = elementAttribute(application, kAXFocusedWindowAttribute, deadline: deadline)
        guard focusedRes.status == .success, let focused = focusedRes.element,
              windowRes.status == .success, let window = windowRes.element else { return nil }

        let sameWindow = CFEqual(window, target.window)
        let sameElement = CFEqual(focused, target.element)
        let rangeRes = rangeAttribute(focused, deadline: deadline)
        let sameRange: Bool
        if let capturedRange = target.selectedRange {
            sameRange = rangeRes.status == .present && rangeRes.range.map { CFEqual($0, capturedRange) } == true
        } else {
            sameRange = rangeRes.status != .failed
        }

        let roleRes = readStringAttribute(focused, kAXRoleAttribute, deadline: deadline)
        let subroleRes = readStringAttribute(focused, kAXSubroleAttribute, deadline: deadline)
        let editability = inspectEditability(focused, deadline: deadline)
        let ancestors = inspectAncestors(startingAt: focused, application: application, deadline: deadline)
        guard ContinuousClock.now < deadline else { return nil }
        let hasVerifiedRule = roleRes.value.map { role in
            compatibilityRules.contains(where: { $0.matches(bundle: target.bundleID, role: role, version: version, build: build) })
        } ?? false

        return PasteTargetEvidence(
            bundleIdentifier: target.bundleID,
            processIdentifier: app.processIdentifier,
            launchTimestamp: app.launchDate?.timeIntervalSinceReferenceDate,
            windowIdentifier: sameWindow ? Self.capturedWindowToken : "changed-window",
            controlIdentifier: (sameElement && sameRange) ? Self.capturedControlToken : "changed-control",
            role: roleRes.value,
            subrole: subroleRes.value,
            subroleStatus: subroleRes.status,
            isEditableSettable: editability.valueSettable,
            isSelectionRangeSettable: editability.selectionRangeSettable,
            hasSelectionRange: rangeRes.range != nil,
            hasTerminalAncestor: ancestors.hasTerminalMarker,
            isSecure: subroleRes.value == kAXSecureTextFieldSubrole || ancestors.hasSecureAncestor,
            isAmbiguous: roleRes.status != .present || editability.hadError || ancestors.hadError || rangeRes.status == .failed || ContinuousClock.now >= deadline,
            hasVerifiedCompatibilityRule: hasVerifiedRule
        )
    }

    /// Cheap final focus/selection verification immediately before triggering AXPress or CGEvent
    /// to close any window between menu inspection and dispatch.
    private func verifyFocusUnchangedImmediatelyBeforeAction(target: PasteTarget, application: AXUIElement, deadline: ContinuousClock.Instant) -> Bool {
        guard ContinuousClock.now < deadline,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid else { return false }
        let focusedRes = elementAttribute(application, kAXFocusedUIElementAttribute, deadline: deadline)
        guard focusedRes.status == .success, let focused = focusedRes.element, CFEqual(focused, target.element) else { return false }
        if let capturedRange = target.selectedRange {
            let rangeRes = rangeAttribute(focused, deadline: deadline)
            guard rangeRes.status == .present, let currentRange = rangeRes.range, CFEqual(currentRange, capturedRange) else { return false }
        }
        return ContinuousClock.now < deadline && !IsSecureEventInputEnabled() && target.isValid
    }

    /// Focus restoration is owned by the panel. This method never activates or chases a target,
    /// discovers the Paste menu BEFORE final target inspection, re-verifies focus right before
    /// firing, and never auto-retries a second dispatch method after attempting one.
    private func dispatchPaste(
        to target: PasteTarget,
        isSingleLineText: Bool,
        isCurrent: @MainActor () -> Bool
    ) -> PasteDispatchResult {
        guard Self.modifiersReleased(), target.isValid, isCurrent() else { return .manualFallback }
        let application = withTimeout(AXUIElementCreateApplication(target.pid))

        // 1. Discover Edit › Paste FIRST so menu-bar traversal cannot open a stale focus window
        //    after target revalidation. Capture the Command+V keyCode used by the menu scan so a
        //    mid-dispatch keyboard-layout switch cannot authorize a virtual key the scan skipped.
        let scannedCommandVKeyCode = KeyboardLayoutCommandVResolver.currentCommandVKeyCode()
        let menuDeadline = ContinuousClock.now.advanced(by: Self.dispatchMenuBudget)
        let menuLookup = findPasteMenuItem(
            in: application,
            requireEnabled: true,
            deadline: menuDeadline,
            commandVKeyCode: scannedCommandVKeyCode.map(Int.init)
        )
        let pasteMenuItem: AXUIElement?
        let menuItemExplicitlyDisabled: Bool
        let menuItemLookupUncertain: Bool
        switch menuLookup {
        case .enabled(let item):
            pasteMenuItem = item
            menuItemExplicitlyDisabled = false
            menuItemLookupUncertain = false
        case .disabled:
            pasteMenuItem = nil
            menuItemExplicitlyDisabled = true
            menuItemLookupUncertain = false
        case .confirmedAbsent:
            pasteMenuItem = nil
            menuItemExplicitlyDisabled = false
            menuItemLookupUncertain = false
        case .indeterminate:
            pasteMenuItem = nil
            menuItemExplicitlyDisabled = false
            menuItemLookupUncertain = true
        }

        // 2. Re-inspect live focus, window, selection, editability, and ancestors AFTER menu scan.
        let inspectDeadline = ContinuousClock.now.advanced(by: Self.captureBudget)
        let currentEvidence = inspectCurrentEvidence(for: target, application: application, deadline: inspectDeadline)
        let postEventGranted = (!menuItemExplicitlyDisabled && !menuItemLookupUncertain && pasteMenuItem == nil) ? hasPostEventPermission : false
        let currentCommandVKeyCode = postEventGranted ? KeyboardLayoutCommandVResolver.currentCommandVKeyCode() : nil
        // Only authorize CGEvent Command+V if the keyboard layout mapping stayed identical to what
        // the menu scan checked.
        let commandVKeyCode: CGKeyCode? = (currentCommandVKeyCode != nil && currentCommandVKeyCode == scannedCommandVKeyCode) ? currentCommandVKeyCode : nil

        let plan = PastePolicy.evaluateDispatch(
            enabled: directPasteEnabled,
            accessibilityGranted: hasPermission,
            secureEventInputEnabled: IsSecureEventInputEnabled(),
            mode: mode,
            expected: target.capturedEvidence,
            current: currentEvidence,
            userAllowlist: userAllowlist,
            userDenylist: userDenylist,
            competingFocusChange: !target.isValid,
            isSingleLineText: isSingleLineText,
            menuItemPasteAvailable: pasteMenuItem != nil,
            menuItemExplicitlyDisabled: menuItemExplicitlyDisabled,
            menuItemLookupUncertain: menuItemLookupUncertain,
            postEventGranted: postEventGranted,
            keyboardCommandVAvailable: commandVKeyCode != nil
        )

        guard target.isValid, isCurrent(), Self.modifiersReleased() else { return .manualFallback }

        // 3. Prepare the chosen dispatch payload first, then run the final focus, ownership,
        //    modifier, and clock checks LAST immediately before firing so no synchronous work
        //    runs between the final deadline check and the action.
        let finalCheckDeadline = ContinuousClock.now.advanced(by: Self.finalMicroCheckBudget)
        switch plan {
        case .copy:
            return .manualFallback
        case .dispatch(.menuItemAXPress):
            guard let pasteMenuItem else { return .manualFallback }
            let actionDeadline = ContinuousClock.now.advanced(by: .milliseconds(200))
            guard let actionTimeout = remainingTimeout(until: actionDeadline),
                  AXUIElementSetMessagingTimeout(pasteMenuItem, actionTimeout) == .success,
                  verifyFocusUnchangedImmediatelyBeforeAction(target: target, application: application, deadline: finalCheckDeadline),
                  isCurrent(), target.isValid, Self.modifiersReleased(),
                  ContinuousClock.now < finalCheckDeadline else { return .manualFallback }
            // Single attempt only — never auto-retry with CGEvent after calling AXPress.
            // Apple docs note `.cannotComplete` may still have executed Paste; return `.indeterminate`.
            let result = AXUIElementPerformAction(pasteMenuItem, kAXPressAction as CFString)
            switch result {
            case .success: return .dispatched
            case .cannotComplete: return .indeterminate
            default: return .manualFallback
            }
        case .dispatch(.cgEventCommandV):
            guard let keyCode = commandVKeyCode,
                  let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else {
                return .manualFallback
            }
            var vChar: UniChar = 0x0076 // 'v'
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &vChar)
            up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &vChar)
            guard verifyFocusUnchangedImmediatelyBeforeAction(target: target, application: application, deadline: finalCheckDeadline),
                  isCurrent(), target.isValid, Self.modifiersReleased(),
                  ContinuousClock.now < finalCheckDeadline else {
                return .manualFallback
            }
            down.postToPid(target.pid)
            up.postToPid(target.pid)
            // Event dispatch does not establish that the destination consumed the clipboard.
            return .dispatched
        }
    }
}
