import XCTest
import AppKit
import Carbon
@testable import WinnelApp

@MainActor private final class FakeHotKeys: HotKeyBackend {
    var registered: [UInt32: ShortcutSpec] = [:]
    var reject: Set<ShortcutSpec> = []
    var failStatus: [ShortcutSpec: OSStatus] = [:]
    var systemHotKeysSnapshot: SystemHotKeySnapshot = .available([])
    var attempts: [ShortcutSpec] = []
    func register(_ shortcut: ShortcutSpec, id: UInt32) -> HotKeyRegistrationResult {
        attempts.append(shortcut)
        if let status = failStatus[shortcut] { return .failed(status) }
        guard !reject.contains(shortcut), !registered.values.contains(shortcut) else { return .alreadyRegistered }
        registered[id] = shortcut
        return .registered
    }
    func unregister(id: UInt32) { registered.removeValue(forKey: id) }
    func systemHotKeys() -> SystemHotKeySnapshot { systemHotKeysSnapshot }
}

final class ShortcutRegistryTests: XCTestCase {
    @MainActor func testNextRegistrationFollowsQueueAndCanRecoverFromActivationFailure() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        XCTAssertTrue(registry.configure(palette: .palette, next: .next))
        XCTAssertEqual(backend.registered.count, 1)
        XCTAssertEqual(registry.activePalette, .palette); XCTAssertNil(registry.activeNext)
        backend.reject = [.next]
        XCTAssertFalse(registry.setNextEnabled(true))
        XCTAssertEqual(registry.activePalette, .palette); XCTAssertNil(registry.activeNext)
        XCTAssertTrue(registry.error?.contains("Next shortcut unavailable") == true)
        backend.reject = []
        XCTAssertTrue(registry.setNextEnabled(true)); XCTAssertEqual(registry.activeNext, .next)
        XCTAssertTrue(registry.setNextEnabled(false)); XCTAssertNil(registry.activeNext)
        XCTAssertEqual(backend.registered.count, 1)
        registry.shutdown(); XCTAssertTrue(backend.registered.isEmpty)
    }

    @MainActor func testFailedReplacementAtEitherStepPreservesBothLiveBindings() {
        let newPalette = ShortcutSpec(keyCode: 40, modifiers: UInt32(cmdKey | controlKey))
        let newNext = ShortcutSpec(keyCode: 37, modifiers: UInt32(cmdKey | controlKey))
        for rejected in [newPalette, newNext] {
            let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
            XCTAssertTrue(registry.configure(palette: .palette, next: .next)); XCTAssertTrue(registry.setNextEnabled(true))
            let before = backend.registered
            backend.reject = [rejected]
            XCTAssertFalse(registry.configure(palette: newPalette, next: newNext))
            XCTAssertEqual(backend.registered, before)
            XCTAssertEqual(registry.activePalette, .palette); XCTAssertEqual(registry.activeNext, .next)
            registry.shutdown()
        }
    }

    @MainActor func testSwapReusesBindingsAndRecordingAndTestingDoNotFireActions() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        XCTAssertTrue(registry.configure(palette: .palette, next: .next)); XCTAssertTrue(registry.setNextEnabled(true))
        let attempts = backend.attempts.count
        XCTAssertTrue(registry.configure(palette: .next, next: .palette))
        XCTAssertEqual(backend.attempts.count, attempts)
        var opened = 0, advanced = 0
        var recorded: [ShortcutSpec] = []
        var tested: [(ShortcutRegistry.Action, ShortcutSpec)] = []
        registry.onPalette = { opened += 1 }
        registry.onNext = { advanced += 1 }
        registry.onRecordedShortcut = { recorded.append($0) }
        registry.onTestedShortcut = { tested.append(($0, $1)) }
        let openID = backend.registered.first { $0.value == .next }!.key
        let nextID = backend.registered.first { $0.value == .palette }!.key

        registry.mode = .recording
        registry.invoke(id: openID); registry.invoke(id: nextID)
        XCTAssertEqual(opened, 0); XCTAssertEqual(advanced, 0)
        XCTAssertEqual(recorded, [.next, .palette])
        XCTAssertTrue(tested.isEmpty)

        registry.mode = .testing
        registry.invoke(id: openID); registry.invoke(id: nextID)
        XCTAssertEqual(opened, 0); XCTAssertEqual(advanced, 0)
        XCTAssertEqual(tested.count, 2)
        XCTAssertEqual(tested[0].0, .palette); XCTAssertEqual(tested[0].1, .next)
        XCTAssertEqual(tested[1].0, .next); XCTAssertEqual(tested[1].1, .palette)

        registry.mode = .active
        registry.invoke(id: openID); registry.invoke(id: nextID); registry.invoke(id: 9999)
        XCTAssertEqual(opened, 1); XCTAssertEqual(advanced, 1)
        registry.shutdown()
    }

    @MainActor func testInactiveNextIsValidatedWithoutRemainingRegisteredAndOwnCollisionIsRejected() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        backend.reject = [.next]
        XCTAssertFalse(registry.configure(palette: .palette, next: .next))
        XCTAssertTrue(backend.registered.isEmpty)
        XCTAssertFalse(registry.configure(palette: .palette, next: .palette))
        XCTAssertTrue(backend.registered.isEmpty)
    }

    func testRecorderRejectsEditingAndAppKitControlShiftWhileAllowingFamiliarClipboardChords() {
        XCTAssertFalse(ShortcutSpec(keyCode: 9, modifiers: UInt32(cmdKey)).isAllowed(character: "x"))
        XCTAssertFalse(ShortcutSpec(keyCode: 40, modifiers: UInt32(cmdKey)).isAllowed(character: "v"))
        XCTAssertFalse(ShortcutSpec(keyCode: 31, modifiers: UInt32(optionKey)).isAllowed(character: "ø"))
        XCTAssertFalse(ShortcutSpec(keyCode: 0, modifiers: UInt32(controlKey)).isAllowed(character: "s"))
        XCTAssertFalse(ShortcutSpec(keyCode: 1, modifiers: UInt32(controlKey)).isAllowed(character: "k"))
        XCTAssertFalse(ShortcutSpec(keyCode: 40, modifiers: UInt32(controlKey | shiftKey)).isAllowed(character: "K"))
        // ^⇧V is AppKit pageDownAndModifySelection: and stays reserved.
        XCTAssertFalse(ShortcutSpec(keyCode: 9, modifiers: UInt32(controlKey | shiftKey)).isAllowed(character: "v"))
        // Universal Command-Shift shortcuts and tab navigation stay reserved.
        for (code, ch) in [(UInt32(6), "z"), (12, "q"), (20, "3"), (21, "4"), (23, "5"), (22, "6"), (33, "["), (30, "]")] {
            XCTAssertFalse(ShortcutSpec(keyCode: code, modifiers: UInt32(cmdKey | shiftKey)).isAllowed(character: ch), ch)
        }
        for code: UInt32 in [36, 48, 53, 123, 125] {
            XCTAssertFalse(ShortcutSpec(keyCode: code, modifiers: UInt32(cmdKey | controlKey)).isAllowed(character: nil))
        }
        // New defaults and familiar clipboard manager shortcuts are allowed.
        XCTAssertTrue(ShortcutSpec.palette.isAllowed(character: "v"))
        XCTAssertTrue(ShortcutSpec.next.isAllowed(character: "n"))
        XCTAssertTrue(ShortcutSpec.controlCommandV.isAllowed(character: "v"))
        XCTAssertTrue(ShortcutSpec.commandShiftV.isAllowed(character: "v"))
        XCTAssertTrue(ShortcutSpec.commandShiftC.isAllowed(character: "c"))
        XCTAssertTrue(ShortcutSpec.legacyPalette.isAllowed(character: " "))
    }

    @MainActor func testEventInitRejectsGlobeRegularKeysAndAllowsFunctionKeys() throws {
        let globeRegular = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control, .function],
            timestamp: 0, windowNumber: 0, context: nil, characters: "f", charactersIgnoringModifiers: "f",
            isARepeat: false, keyCode: 3
        ))
        XCTAssertNil(ShortcutSpec(event: globeRegular))

        let fnF3 = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .function],
            timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 99
        ))
        XCTAssertEqual(ShortcutSpec(event: fnF3), ShortcutSpec(keyCode: 99, modifiers: UInt32(cmdKey)))
    }

    @MainActor func testRestoreKeepsCustomOpenWhenInactiveNextIsTaken() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        XCTAssertTrue(registry.restore(palette: .palette, next: .next))
        let custom = ShortcutSpec(keyCode: 40, modifiers: UInt32(cmdKey | controlKey))
        let savedNext = ShortcutSpec(keyCode: 37, modifiers: UInt32(cmdKey | controlKey))
        backend.reject = [savedNext]
        XCTAssertTrue(registry.restore(palette: custom, next: savedNext))
        XCTAssertEqual(registry.activePalette, custom)
        XCTAssertFalse(registry.setNextEnabled(true))
        XCTAssertEqual(registry.activePalette, custom)
        XCTAssertNil(registry.activeNext)
    }

    @MainActor func testNextStillRegistersWhenOpenIsTaken() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        backend.reject = [.palette]
        XCTAssertFalse(registry.restore(palette: .palette, next: .next))
        XCTAssertNil(registry.activePalette)
        XCTAssertTrue(registry.setNextEnabled(true))
        XCTAssertEqual(registry.activeNext, .next)
    }

    @MainActor func testRestoreSwapsOpenAndNextWithoutLosingEither() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        XCTAssertTrue(registry.restore(palette: .palette, next: .next))
        XCTAssertTrue(registry.setNextEnabled(true))
        XCTAssertTrue(registry.restore(palette: .next, next: .palette))
        XCTAssertEqual(registry.activePalette, .next)
        XCTAssertEqual(registry.activeNext, .palette)
        XCTAssertEqual(backend.registered.count, 2)
    }

    @MainActor func testDocumentNavigationKeysAreReserved() {
        for code: UInt32 in [115, 116, 119, 121] {
            XCTAssertFalse(ShortcutSpec(keyCode: code, modifiers: UInt32(cmdKey)).isAllowed(character: nil), "key \(code)")
            XCTAssertFalse(ShortcutSpec(keyCode: code, modifiers: UInt32(cmdKey | shiftKey)).isAllowed(character: nil), "key \(code)")
        }
    }

    @MainActor func testNextNeverTakesTheWorkingOpenBinding() throws {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        XCTAssertTrue(registry.restore(palette: .palette, next: .next))
        let custom = ShortcutSpec(keyCode: 40, modifiers: UInt32(cmdKey | controlKey))
        backend.reject = [custom]
        // Saved custom Open is taken; saved Next equals the default Open that still works.
        XCTAssertFalse(registry.restore(palette: custom, next: .palette))
        XCTAssertEqual(registry.activePalette, .palette)
        XCTAssertFalse(registry.setNextEnabled(true))
        XCTAssertEqual(registry.activePalette, .palette)
        XCTAssertNil(registry.activeNext)
        // Both Settings rows display ⌥⌘V here, so Settings must not offer a doomed Swap action.
        let collidedDisplay = ShortcutSettingsView.DisplayState(
            savedOpen: custom,
            savedNext: .palette,
            activeOpen: registry.activePalette,
            activeNext: registry.activeNext
        )
        XCTAssertEqual(collidedDisplay.displayedOpen, .palette)
        XCTAssertEqual(collidedDisplay.displayedNext, .palette)
        XCTAssertFalse(collidedDisplay.canSwap)
        let distinctDisplay = ShortcutSettingsView.DisplayState(
            savedOpen: .palette,
            savedNext: .next,
            activeOpen: .palette,
            activeNext: nil
        )
        XCTAssertTrue(distinctDisplay.canSwap)

        // Choosing a different Open shortcut releases ⌥⌘V, so the ready queue immediately claims Next = ⌥⌘V.
        XCTAssertTrue(registry.configureOpen(.controlCommandV, savedNext: .palette))
        XCTAssertEqual(registry.activePalette, .controlCommandV)
        XCTAssertEqual(registry.activeNext, .palette)
        XCTAssertNil(registry.nextIssue)

        // Same when the queue was ALREADY ready before the failed restore (retaining old Next = ⌥⌘N):
        // moving Open off ⌥⌘V must move Next to ⌥⌘V and unregister the old ⌥⌘N binding.
        do {
            let readyBackend = FakeHotKeys(), readyRegistry = ShortcutRegistry(backend: readyBackend)
            XCTAssertTrue(readyRegistry.restore(palette: .palette, next: .next))
            XCTAssertTrue(readyRegistry.setNextEnabled(true))
            XCTAssertEqual(readyRegistry.activeNext, .next)
            readyBackend.reject = [custom]
            XCTAssertFalse(readyRegistry.restore(palette: custom, next: .palette))
            XCTAssertEqual(readyRegistry.activePalette, .palette)
            XCTAssertEqual(readyRegistry.activeNext, .next)

            XCTAssertTrue(readyRegistry.configureOpen(.controlCommandV, savedNext: .palette))
            XCTAssertEqual(readyRegistry.activePalette, .controlCommandV)
            XCTAssertEqual(readyRegistry.activeNext, .palette)
            XCTAssertNil(readyRegistry.nextIssue)
            XCTAssertFalse(readyBackend.registered.values.contains(.next), "Old Next binding must be unregistered")
        }

        // If Carbon rejects ⌥⌘V during that handoff after Open releases it, keep the working ⌥⌘N
        // binding live and report the Next error instead of leaving the ready queue with neither chord.
        do {
            let handoffBackend = FakeHotKeys(), handoffRegistry = ShortcutRegistry(backend: handoffBackend)
            var nextInvocations = 0
            handoffRegistry.onNext = { nextInvocations += 1 }
            XCTAssertTrue(handoffRegistry.restore(palette: .palette, next: .next))
            XCTAssertTrue(handoffRegistry.setNextEnabled(true))
            handoffBackend.reject = [custom]
            XCTAssertFalse(handoffRegistry.restore(palette: custom, next: .palette))
            XCTAssertEqual(handoffRegistry.activePalette, .palette)
            XCTAssertEqual(handoffRegistry.activeNext, .next)

            handoffBackend.reject = [custom, .palette]
            XCTAssertTrue(handoffRegistry.configureOpen(.controlCommandV, savedNext: .palette))
            XCTAssertEqual(handoffRegistry.activePalette, .controlCommandV)
            XCTAssertEqual(handoffRegistry.activeNext, .next, "Working Next binding must stay live on handoff failure")
            XCTAssertEqual(handoffRegistry.nextIssue, .alreadyRegistered)
            XCTAssertNotNil(handoffRegistry.error)
            let nextID = try XCTUnwrap(handoffBackend.registered.first { $0.value == .next }?.key)
            handoffRegistry.invoke(id: nextID)
            XCTAssertEqual(nextInvocations, 1)

            // If macOS later claims ⌥⌘V while ⌥⌘N remains free, restoring must preserve the live ⌥⌘N
            // binding rather than unregistering it, while still reporting .usedBySystem for ⌥⌘V.
            handoffBackend.reject = []
            handoffBackend.systemHotKeysSnapshot = .available([.palette])
            XCTAssertFalse(handoffRegistry.restore(palette: .controlCommandV, next: .palette, nextEnabled: true))
            XCTAssertEqual(handoffRegistry.activePalette, .controlCommandV)
            XCTAssertEqual(handoffRegistry.activeNext, .next, "Working Next binding must stay live when only saved Next is claimed by macOS")
            XCTAssertEqual(handoffRegistry.nextIssue, .usedBySystem)
            let retainedNextID = try XCTUnwrap(handoffBackend.registered.first { $0.value == .next }?.key)
            handoffRegistry.invoke(id: retainedNextID)
            XCTAssertEqual(nextInvocations, 2)
        }

        // Open retained ⌥⌘V because macOS claimed saved ⌃⌘K; when macOS later releases ⌃⌘K and claims
        // only ⌥⌘V, starting a queue drops ⌥⌘V and immediately reclaims ⌃⌘K once in the same snapshot.
        do {
            let reclaimBackend = FakeHotKeys(), reclaimRegistry = ShortcutRegistry(backend: reclaimBackend)
            var paletteInvocations = 0
            reclaimRegistry.onPalette = { paletteInvocations += 1 }
            XCTAssertTrue(reclaimRegistry.restore(palette: .palette, next: .next))
            reclaimBackend.systemHotKeysSnapshot = .available([custom])
            XCTAssertFalse(reclaimRegistry.restore(palette: custom, next: .next))
            XCTAssertEqual(reclaimRegistry.activePalette, .palette)
            XCTAssertEqual(reclaimRegistry.paletteIssue, .usedBySystem)

            reclaimBackend.systemHotKeysSnapshot = .available([.palette])
            reclaimBackend.attempts.removeAll()
            XCTAssertTrue(reclaimRegistry.setNextEnabled(true))
            XCTAssertEqual(reclaimRegistry.activePalette, custom)
            XCTAssertNil(reclaimRegistry.paletteIssue)
            XCTAssertEqual(reclaimBackend.attempts.filter { $0 == custom }.count, 1)
            let openID = try XCTUnwrap(reclaimBackend.registered.first { $0.value == custom }?.key)
            reclaimRegistry.invoke(id: openID)
            XCTAssertEqual(paletteInvocations, 1)
        }

        // Open retained ⌥⌘V while macOS claimed saved ⌃⌘K, and saved Next is also ⌥⌘V with queue ready.
        // When macOS releases ⌃⌘K, reselecting ⌃⌘K for Open reclaims ⌃⌘K during entry reconciliation,
        // releases ⌥⌘V, and immediately binds Next = ⌥⌘V without restarting the queue.
        do {
            let handoffBackend = FakeHotKeys(), handoffRegistry = ShortcutRegistry(backend: handoffBackend)
            var nextInvocations = 0
            handoffRegistry.onNext = { nextInvocations += 1 }
            XCTAssertTrue(handoffRegistry.restore(palette: .palette, next: .next))
            handoffBackend.systemHotKeysSnapshot = .available([custom])
            XCTAssertFalse(handoffRegistry.restore(palette: custom, next: .palette, nextEnabled: true))
            XCTAssertEqual(handoffRegistry.activePalette, .palette)
            XCTAssertNil(handoffRegistry.activeNext)
            XCTAssertEqual(handoffRegistry.paletteIssue, .usedBySystem)

            handoffBackend.systemHotKeysSnapshot = .available([])
            XCTAssertTrue(handoffRegistry.configureOpen(custom, savedNext: .palette))
            XCTAssertEqual(handoffRegistry.activePalette, custom)
            XCTAssertEqual(handoffRegistry.activeNext, .palette)
            XCTAssertNil(handoffRegistry.paletteIssue)
            XCTAssertNil(handoffRegistry.nextIssue)
            let nextID = try XCTUnwrap(handoffBackend.registered.first { $0.value == .palette }?.key)
            handoffRegistry.invoke(id: nextID)
            XCTAssertEqual(nextInvocations, 1)
        }

        // If macOS moves its claim from saved Open (⌃⌘K) to ⌥⌘V while Next is waiting for ⌥⌘V,
        // reselecting ⌃⌘K drops Open's ⌥⌘V and records .usedBySystem on Next so a later Open edit
        // reclaims Next = ⌥⌘V once macOS releases ⌥⌘V.
        do {
            let moveBackend = FakeHotKeys(), moveRegistry = ShortcutRegistry(backend: moveBackend)
            XCTAssertTrue(moveRegistry.restore(palette: .palette, next: .next))
            moveBackend.systemHotKeysSnapshot = .available([custom])
            XCTAssertFalse(moveRegistry.restore(palette: custom, next: .palette, nextEnabled: true))
            XCTAssertEqual(moveRegistry.activePalette, .palette)
            XCTAssertEqual(moveRegistry.nextIssue, .alreadyRegistered)

            moveBackend.systemHotKeysSnapshot = .available([.palette])
            XCTAssertTrue(moveRegistry.configureOpen(custom, savedNext: .palette))
            XCTAssertEqual(moveRegistry.activePalette, custom)
            XCTAssertNil(moveRegistry.activeNext)
            XCTAssertEqual(moveRegistry.nextIssue, .usedBySystem)

            moveBackend.systemHotKeysSnapshot = .available([])
            XCTAssertTrue(moveRegistry.configureOpen(.controlCommandV, savedNext: .palette))
            XCTAssertEqual(moveRegistry.activePalette, .controlCommandV)
            XCTAssertEqual(moveRegistry.activeNext, .palette)
            XCTAssertNil(moveRegistry.nextIssue)
        }

        // Reselecting a retained live Next (⌥⌘N) when saved Next was ⌥⌘V and macOS claims legacy ⇧⌘Space
        // must still activate the newly eligible ⌥⌘V fallback on the early-return path.
        do {
            let legacyBackend = FakeHotKeys(), legacyRegistry = ShortcutRegistry(backend: legacyBackend)
            XCTAssertTrue(legacyRegistry.restore(palette: .palette, next: .next, nextEnabled: true))
            legacyBackend.systemHotKeysSnapshot = .available([.legacyPalette])
            legacyBackend.reject = [.palette]
            XCTAssertFalse(legacyRegistry.restore(palette: .legacyPalette, next: .palette, nextEnabled: true))
            XCTAssertNil(legacyRegistry.activePalette)
            XCTAssertEqual(legacyRegistry.activeNext, .next)
            XCTAssertEqual(legacyRegistry.paletteIssue, .usedBySystem)

            legacyBackend.reject = []
            XCTAssertTrue(legacyRegistry.configureNext(.next, savedOpen: .legacyPalette))
            XCTAssertEqual(legacyRegistry.activeNext, .next)
            XCTAssertEqual(legacyRegistry.activePalette, .palette)
            XCTAssertEqual(legacyRegistry.paletteIssue, .fallbackActive(saved: .legacyPalette, active: .palette))
        }
    }

    @MainActor func testPaletteCommandsAreReservedFromGlobalShortcuts() {
        for (code, character) in [(UInt32(1), "s"), (35, "p"), (14, "e"), (40, "k"), (16, "y"), (33, "["), (30, "]"), (18, "1"), (25, "9")] {
            XCTAssertFalse(ShortcutSpec(keyCode: code, modifiers: UInt32(cmdKey)).isAllowed(character: character), character)
        }
    }

    @MainActor func testLegacyOpenClaimedByMacOSFallsBackSolelyToOptionCommandVAndPreservesLegacyNext() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        let legacyNext = ShortcutSpec(keyCode: 45, modifiers: UInt32(cmdKey | shiftKey))
        backend.systemHotKeysSnapshot = .available([.legacyPalette])
        XCTAssertTrue(registry.restore(palette: .legacyPalette, next: legacyNext))
        XCTAssertEqual(registry.activePalette, .palette)
        XCTAssertEqual(registry.paletteIssue, .fallbackActive(saved: .legacyPalette, active: .palette))
        XCTAssertFalse(backend.attempts.contains(.legacyPalette))
        XCTAssertTrue(registry.setNextEnabled(true))
        XCTAssertEqual(registry.activeNext, legacyNext)
        // Unregistering all bindings (e.g. vault becomes unreadable) clears active fallback state so Settings
        // never claims Winnel is still using the fallback binding.
        registry.unregister()
        XCTAssertNil(registry.activePalette)
        XCTAssertNil(registry.activeNext)
        XCTAssertNil(registry.paletteIssue)
    }

    @MainActor func testLegacyOpenStaysRegisteredWhenUnclaimedByMacOS() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        let legacyNext = ShortcutSpec(keyCode: 45, modifiers: UInt32(cmdKey | shiftKey))
        backend.systemHotKeysSnapshot = .available([])
        XCTAssertTrue(registry.restore(palette: .legacyPalette, next: legacyNext))
        XCTAssertEqual(registry.activePalette, .legacyPalette)
        XCTAssertNil(registry.paletteIssue)
    }

    @MainActor func testLegacyOpenStaysUnregisteredWhenSystemCheckUnavailableWhileNextStillWorks() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        let legacyNext = ShortcutSpec(keyCode: 45, modifiers: UInt32(cmdKey | shiftKey))
        backend.systemHotKeysSnapshot = .unavailable(-108)
        XCTAssertFalse(registry.restore(palette: .legacyPalette, next: legacyNext))
        XCTAssertNil(registry.activePalette)
        XCTAssertEqual(registry.paletteIssue, .systemCheckUnavailable(-108))
        XCTAssertFalse(backend.attempts.contains(.legacyPalette))
        XCTAssertTrue(registry.setNextEnabled(true))
        XCTAssertEqual(registry.activeNext, legacyNext)
    }

    @MainActor func testLegacyFallbackFailsCleanlyWhenFallbackTakenOrMatchesNext() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        backend.systemHotKeysSnapshot = .available([.legacyPalette])
        backend.reject = [.palette]
        XCTAssertFalse(registry.restore(palette: .legacyPalette, next: .next))
        XCTAssertNil(registry.activePalette)
        XCTAssertEqual(registry.paletteIssue, .usedBySystem)
        XCTAssertTrue(registry.setNextEnabled(true))
        XCTAssertEqual(registry.activeNext, .next)

        // When saved Next already equals the fallback ⌥⌘V, Open stays unregistered instead of colliding.
        backend.reject = []
        XCTAssertTrue(registry.setNextEnabled(false))
        XCTAssertFalse(registry.restore(palette: .legacyPalette, next: .palette))
        XCTAssertNil(registry.activePalette)
        XCTAssertEqual(registry.paletteIssue, .usedBySystem)
        XCTAssertTrue(registry.setNextEnabled(true))
        XCTAssertEqual(registry.activeNext, .palette)
    }

    @MainActor func testConfigureNextDuringLegacyFallbackPreservesOpenAndFallbackIssue() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        let legacyNext = ShortcutSpec(keyCode: 45, modifiers: UInt32(cmdKey | shiftKey))
        let newNext = ShortcutSpec(keyCode: 37, modifiers: UInt32(cmdKey | controlKey))
        backend.systemHotKeysSnapshot = .available([.legacyPalette])
        XCTAssertTrue(registry.restore(palette: .legacyPalette, next: legacyNext))
        XCTAssertEqual(registry.activePalette, .palette)
        XCTAssertEqual(registry.paletteIssue, .fallbackActive(saved: .legacyPalette, active: .palette))

        // Cannot set Next to either saved legacy Open or active fallback Open.
        XCTAssertFalse(registry.configureNext(.palette, savedOpen: .legacyPalette))
        XCTAssertFalse(registry.configureNext(.legacyPalette, savedOpen: .legacyPalette))

        // Valid Next saves cleanly without disturbing Open or clearing the fallback banner.
        XCTAssertTrue(registry.configureNext(newNext, savedOpen: .legacyPalette))
        XCTAssertEqual(registry.activePalette, .palette)
        XCTAssertEqual(registry.paletteIssue, .fallbackActive(saved: .legacyPalette, active: .palette))
        XCTAssertTrue(registry.setNextEnabled(true))
        XCTAssertEqual(registry.activeNext, newNext)
    }

    @MainActor func testConfigureOpenSucceedsEvenWhenInactiveNextIsTaken() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        let legacyNext = ShortcutSpec(keyCode: 45, modifiers: UInt32(cmdKey | shiftKey))
        backend.systemHotKeysSnapshot = .available([.legacyPalette])
        XCTAssertTrue(registry.restore(palette: .legacyPalette, next: legacyNext))
        backend.reject = [legacyNext]
        // Full-pair configure catches the taken inactive Next; single-action Open save still lets the user save ⌥⌘V.
        XCTAssertFalse(registry.configure(palette: .palette, next: legacyNext))
        XCTAssertTrue(registry.configureOpen(.palette, savedNext: legacyNext))
        XCTAssertEqual(registry.activePalette, .palette)
        XCTAssertNil(registry.paletteIssue)
    }

    @MainActor func testAlreadyRegisteredBindingDroppedWhenNewlyClaimedByMacOS() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        XCTAssertTrue(registry.restore(palette: .palette, next: .next))
        XCTAssertEqual(registry.activePalette, .palette)
        backend.systemHotKeysSnapshot = .available([.palette])
        XCTAssertFalse(registry.restore(palette: .palette, next: .next))
        XCTAssertNil(registry.activePalette)
        XCTAssertEqual(registry.paletteIssue, .usedBySystem)
        XCTAssertTrue(backend.registered.isEmpty)
    }

    @MainActor func testConfigureReprobesInactiveNextEvenWhenPairMatches() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        XCTAssertTrue(registry.configure(palette: .palette, next: .next))
        backend.reject = [.next]
        XCTAssertFalse(registry.configure(palette: .palette, next: .next))
        XCTAssertEqual(registry.activePalette, .palette)
    }

    @MainActor func testLegacyOpenUnclaimedByMacOSDoesNotFallbackWhenCarbonRejects() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        let legacyNext = ShortcutSpec(keyCode: 45, modifiers: UInt32(cmdKey | shiftKey))
        backend.systemHotKeysSnapshot = .available([])
        backend.reject = [.legacyPalette]
        XCTAssertFalse(registry.restore(palette: .legacyPalette, next: legacyNext))
        XCTAssertNil(registry.activePalette)
        XCTAssertEqual(registry.paletteIssue, .alreadyRegistered)
        XCTAssertFalse(backend.attempts.contains(.palette), "Unclaimed legacy chord must never silently try ⌥⌘V or blame macOS")
    }

    @MainActor func testAutomaticLegacyFallbackRetiresWhenMacOSReleasesLegacyAndCarbonRejects() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        let legacyNext = ShortcutSpec(keyCode: 45, modifiers: UInt32(cmdKey | shiftKey))
        // Step 1: macOS claims ⇧⌘Space -> automatic fallback activates ⌥⌘V.
        backend.systemHotKeysSnapshot = .available([.legacyPalette])
        XCTAssertTrue(registry.restore(palette: .legacyPalette, next: legacyNext))
        XCTAssertEqual(registry.activePalette, .palette)
        XCTAssertEqual(registry.paletteIssue, .fallbackActive(saved: .legacyPalette, active: .palette))

        // Step 2: macOS releases ⇧⌘Space, but another app owns ⇧⌘Space in Carbon -> automatic fallback must retire.
        backend.systemHotKeysSnapshot = .available([])
        backend.reject = [.legacyPalette]
        XCTAssertFalse(registry.restore(palette: .legacyPalette, next: legacyNext))
        XCTAssertNil(registry.activePalette)
        XCTAssertTrue(backend.registered.isEmpty)
        XCTAssertEqual(registry.paletteIssue, .alreadyRegistered)
    }

    @MainActor func testQueueTransitionRetiresAutomaticLegacyFallbackWhenMacOSReleasesLegacy() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        let legacyNext = ShortcutSpec(keyCode: 45, modifiers: UInt32(cmdKey | shiftKey))
        backend.systemHotKeysSnapshot = .available([.legacyPalette])
        XCTAssertTrue(registry.restore(palette: .legacyPalette, next: legacyNext))
        XCTAssertTrue(registry.setNextEnabled(true))
        XCTAssertEqual(registry.activePalette, .palette)
        XCTAssertEqual(registry.paletteIssue, .fallbackActive(saved: .legacyPalette, active: .palette))

        // While the queue finishes, macOS releases ⇧⌘Space and another app claims it in Carbon.
        backend.systemHotKeysSnapshot = .available([])
        backend.reject = [.legacyPalette]
        XCTAssertTrue(registry.setNextEnabled(false))
        XCTAssertNil(registry.activePalette)
        XCTAssertNil(registry.activeNext)
        XCTAssertTrue(backend.registered.isEmpty)
        XCTAssertEqual(registry.paletteIssue, .alreadyRegistered)

        // If ⇧⌘Space is instead free when the queue finishes, Open reclaims ⇧⌘Space cleanly.
        backend.systemHotKeysSnapshot = .available([.legacyPalette])
        backend.reject = []
        XCTAssertTrue(registry.restore(palette: .legacyPalette, next: legacyNext))
        XCTAssertTrue(registry.setNextEnabled(true))
        backend.systemHotKeysSnapshot = .available([])
        XCTAssertTrue(registry.setNextEnabled(false))
        XCTAssertEqual(registry.activePalette, .legacyPalette)
        XCTAssertNil(registry.paletteIssue)

        // If macOS moves its claim from ⇧⌘Space to ⌥⌘V, dropping ⌥⌘V still reclaims the now-free ⇧⌘Space.
        backend.systemHotKeysSnapshot = .available([.legacyPalette])
        XCTAssertTrue(registry.restore(palette: .legacyPalette, next: legacyNext))
        XCTAssertEqual(registry.activePalette, .palette)
        XCTAssertTrue(registry.setNextEnabled(true))
        backend.systemHotKeysSnapshot = .available([.palette])
        XCTAssertTrue(registry.setNextEnabled(false))
        XCTAssertEqual(registry.activePalette, .legacyPalette)
        XCTAssertNil(registry.paletteIssue)

        // Starting from directly registered ⇧⌘Space, if macOS claims it during a queue transition, fallback activates ⌥⌘V.
        backend.systemHotKeysSnapshot = .available([])
        XCTAssertTrue(registry.restore(palette: .legacyPalette, next: legacyNext))
        XCTAssertEqual(registry.activePalette, .legacyPalette)
        XCTAssertTrue(registry.setNextEnabled(true))
        backend.systemHotKeysSnapshot = .available([.legacyPalette])
        XCTAssertTrue(registry.setNextEnabled(false))
        XCTAssertEqual(registry.activePalette, .palette)
        XCTAssertEqual(registry.paletteIssue, .fallbackActive(saved: .legacyPalette, active: .palette))

        // Starting from directly registered ⇧⌘Space, if the system check becomes unavailable, ⇧⌘Space is unregistered;
        // when a later queue transition sees the system check recover as unclaimed, ⇧⌘Space reclaims without needing restore().
        backend.systemHotKeysSnapshot = .available([])
        XCTAssertTrue(registry.restore(palette: .legacyPalette, next: legacyNext))
        XCTAssertEqual(registry.activePalette, .legacyPalette)
        XCTAssertTrue(registry.setNextEnabled(true))
        backend.systemHotKeysSnapshot = .unavailable(-108)
        XCTAssertTrue(registry.setNextEnabled(false))
        XCTAssertNil(registry.activePalette)
        XCTAssertEqual(registry.paletteIssue, .systemCheckUnavailable(-108))
        backend.systemHotKeysSnapshot = .available([])
        XCTAssertTrue(registry.setNextEnabled(true))
        XCTAssertEqual(registry.activePalette, .legacyPalette)
        XCTAssertNil(registry.paletteIssue)
        XCTAssertEqual(registry.activeNext, legacyNext)

        // Reset to defaults while queue is active and fallback ⌥⌘V + Next ⌥⌘N match: must update savedPalette so
        // a later queue transition never reinstates ⇧⌘Space after macOS releases it.
        backend.systemHotKeysSnapshot = .available([.legacyPalette])
        XCTAssertTrue(registry.restore(palette: .legacyPalette, next: .next))
        XCTAssertTrue(registry.setNextEnabled(true))
        XCTAssertTrue(registry.configure(palette: .palette, next: .next))
        XCTAssertNil(registry.paletteIssue)
        backend.systemHotKeysSnapshot = .available([])
        XCTAssertTrue(registry.setNextEnabled(false))
        XCTAssertEqual(registry.activePalette, .palette)
        XCTAssertNil(registry.paletteIssue)

        // Non-legacy default/custom Open: claimed -> unavailable -> free must preserve .usedBySystem without
        // retrying during .unavailable (across both setNextEnabled and restore), retrying only once .available omits it.
        backend.systemHotKeysSnapshot = .available([.palette])
        XCTAssertTrue(registry.setNextEnabled(true))
        XCTAssertNil(registry.activePalette)
        XCTAssertEqual(registry.paletteIssue, .usedBySystem)

        let attemptsBeforeUnavailable = backend.attempts.count
        backend.systemHotKeysSnapshot = .unavailable(-108)
        XCTAssertTrue(registry.setNextEnabled(false))
        XCTAssertNil(registry.activePalette)
        XCTAssertEqual(registry.paletteIssue, .usedBySystem)
        XCTAssertEqual(backend.attempts.count, attemptsBeforeUnavailable)
        XCTAssertFalse(registry.restore(palette: .palette, next: .next))
        XCTAssertNil(registry.activePalette)
        XCTAssertEqual(registry.paletteIssue, .usedBySystem)
        XCTAssertEqual(backend.attempts.count, attemptsBeforeUnavailable)
        // Reset (configure) and reselecting preset (configureOpen) must also preserve the known claim without registering.
        XCTAssertFalse(registry.configure(palette: .palette, next: .next))
        XCTAssertEqual(backend.attempts.count, attemptsBeforeUnavailable)
        XCTAssertFalse(registry.configureOpen(.palette, savedNext: .next))
        XCTAssertEqual(backend.attempts.count, attemptsBeforeUnavailable)

        backend.systemHotKeysSnapshot = .available([])
        XCTAssertTrue(registry.setNextEnabled(false))
        XCTAssertEqual(registry.activePalette, .palette)
        XCTAssertNil(registry.paletteIssue)
        XCTAssertEqual(backend.attempts.count, attemptsBeforeUnavailable + 1)

        // Queue Next: claimed (inactive) -> unavailable (queue starts + restore) -> free (queue starts)
        // must preserve .usedBySystem with zero premature registration attempts and exactly one retry when free.
        backend.systemHotKeysSnapshot = .available([.next])
        XCTAssertTrue(registry.restore(palette: .palette, next: .next))
        XCTAssertEqual(registry.nextIssue, .usedBySystem)
        let nextAttemptsBeforeUnavailable = backend.attempts.count
        backend.systemHotKeysSnapshot = .unavailable(-108)
        XCTAssertFalse(registry.setNextEnabled(true))
        XCTAssertNil(registry.activeNext)
        XCTAssertEqual(registry.nextIssue, .usedBySystem)
        XCTAssertEqual(backend.attempts.count, nextAttemptsBeforeUnavailable)
        XCTAssertFalse(registry.restore(palette: .palette, next: .next))
        XCTAssertNil(registry.activeNext)
        XCTAssertEqual(registry.nextIssue, .usedBySystem)
        XCTAssertEqual(backend.attempts.count, nextAttemptsBeforeUnavailable)
        backend.systemHotKeysSnapshot = .available([])
        XCTAssertTrue(registry.setNextEnabled(true))
        XCTAssertEqual(registry.activeNext, .next)
        XCTAssertNil(registry.nextIssue)
        XCTAssertEqual(backend.attempts.count, nextAttemptsBeforeUnavailable + 1)

        // When macOS releases Open while another app still owns it in Carbon, Reset (configure) and
        // reselecting Open (configureOpen) each attempt Open only once (reusing the reclaim result).
        XCTAssertTrue(registry.setNextEnabled(false))
        backend.systemHotKeysSnapshot = .available([.palette])
        XCTAssertFalse(registry.restore(palette: .palette, next: .next))
        XCTAssertEqual(registry.paletteIssue, .usedBySystem)
        backend.systemHotKeysSnapshot = .available([])
        backend.reject = [.palette]
        let beforeReset = backend.attempts.count
        XCTAssertFalse(registry.configure(palette: .palette, next: .next))
        XCTAssertEqual(backend.attempts.count, beforeReset + 1)

        backend.reject = []
        backend.systemHotKeysSnapshot = .available([.palette])
        XCTAssertFalse(registry.restore(palette: .palette, next: .next))
        XCTAssertEqual(registry.paletteIssue, .usedBySystem)
        backend.systemHotKeysSnapshot = .available([])
        backend.reject = [.palette]
        let beforeReselect = backend.attempts.count
        XCTAssertFalse(registry.configureOpen(.palette, savedNext: .next))
        XCTAssertEqual(backend.attempts.count, beforeReselect + 1)
    }

    @MainActor func testRejectedSingleActionEditStillDropsNewlySystemClaimedOtherBinding() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        XCTAssertTrue(registry.restore(palette: .palette, next: .next))
        XCTAssertEqual(registry.activePalette, .palette)

        // macOS now claims Open (⌥⌘V), and a Next-only edit fails because the candidate Next is rejected.
        let candidateNext = ShortcutSpec(keyCode: 37, modifiers: UInt32(controlKey | cmdKey))
        backend.systemHotKeysSnapshot = .available([.palette])
        backend.reject = [candidateNext]
        XCTAssertFalse(registry.configureNext(candidateNext, savedOpen: .palette))
        XCTAssertNil(registry.activePalette)
        XCTAssertEqual(registry.paletteIssue, .usedBySystem)
        XCTAssertTrue(backend.registered.isEmpty)

        // Early duplicate rejection also drops a newly macOS-claimed active Next binding before returning.
        backend.reject = []
        backend.systemHotKeysSnapshot = .available([])
        XCTAssertTrue(registry.restore(palette: .palette, next: .next))
        XCTAssertTrue(registry.setNextEnabled(true))
        XCTAssertEqual(registry.activeNext, .next)
        backend.systemHotKeysSnapshot = .available([.next])
        XCTAssertFalse(registry.configureOpen(.next, savedNext: .next))
        XCTAssertNil(registry.activeNext)
        XCTAssertEqual(registry.nextIssue, .usedBySystem)
        XCTAssertEqual(registry.activePalette, .palette)
    }

    @MainActor func testRestoreRollbackRevokesProvisionalBindingWhenCommittedCannotRestore() {
        let committed = ShortcutSpec(keyCode: 40, modifiers: UInt32(controlKey | cmdKey))
        let provisional = ShortcutSpec.controlCommandV

        // Case 1: Committed Open is claimed by macOS; provisional replacement must be revoked on rollback.
        do {
            let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
            backend.systemHotKeysSnapshot = .available([committed])
            XCTAssertFalse(registry.restore(palette: committed, next: .next))
            XCTAssertNil(registry.activePalette)
            XCTAssertTrue(registry.configureOpen(provisional, savedNext: .next))
            XCTAssertEqual(registry.activePalette, provisional)
            XCTAssertFalse(registry.restore(palette: committed, next: .next, revokeProvisionalOnFailure: true))
            XCTAssertNil(registry.activePalette)
            XCTAssertTrue(backend.registered.isEmpty)
            XCTAssertEqual(registry.paletteIssue, .usedBySystem)
        }

        // Case 2: Committed Open is rejected by Carbon (already registered elsewhere); provisional must be revoked on rollback.
        do {
            let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
            backend.reject = [committed]
            XCTAssertTrue(registry.configureOpen(provisional, savedNext: .next))
            XCTAssertEqual(registry.activePalette, provisional)
            XCTAssertFalse(registry.restore(palette: committed, next: .next, revokeProvisionalOnFailure: true))
            XCTAssertNil(registry.activePalette)
            XCTAssertTrue(backend.registered.isEmpty)
            XCTAssertEqual(registry.paletteIssue, .alreadyRegistered)
        }
    }

    @MainActor func testKeypadKeysHaveDistinctLabelsAndMenuEquivalentChecksLayoutConsistency() {
        let numberRowOne = ShortcutSpec(keyCode: 18, modifiers: UInt32(controlKey | cmdKey))
        let keypadOne = ShortcutSpec(keyCode: 83, modifiers: UInt32(controlKey | cmdKey))
        XCTAssertNotEqual(numberRowOne.displayName, keypadOne.displayName)
        XCTAssertNotEqual(numberRowOne.symbolDisplayName, keypadOne.symbolDisplayName)
        XCTAssertNil(keypadOne.menuKeyEquivalent(currentUnshifted: "1", currentCommand: "1", asciiUnshifted: "1"))
        // Matching layout (e.g. U.S. number row) produces a native menu equivalent.
        XCTAssertEqual(numberRowOne.menuKeyEquivalent(currentUnshifted: "1", currentCommand: "1", asciiUnshifted: "1")?.key, "1")
        // Non-ASCII layout (e.g. Thai where key 18 produces "ๅ" vs ASCII "1") falls back to display-only suffix.
        XCTAssertNil(numberRowOne.menuKeyEquivalent(currentUnshifted: "ๅ", currentCommand: "1", asciiUnshifted: "1"))
        // Dvorak–QWERTY ⌘ (where key 9 produces "k" unshifted but "v" with Command) falls back to display-only suffix.
        XCTAssertNil(ShortcutSpec.palette.menuKeyEquivalent(currentUnshifted: "k", currentCommand: "v", asciiUnshifted: "k"))
        XCTAssertEqual(ShortcutSpec.palette.menuKeyEquivalent(currentUnshifted: "v", currentCommand: "v", asciiUnshifted: "v")?.key, "v")

        let regularComma = ShortcutSpec(keyCode: 43, modifiers: UInt32(controlKey | cmdKey))
        let jisKeypadComma = ShortcutSpec(keyCode: 95, modifiers: UInt32(controlKey | cmdKey))
        XCTAssertNotEqual(regularComma.displayName, jisKeypadComma.displayName)
        XCTAssertNotEqual(regularComma.symbolDisplayName, jisKeypadComma.symbolDisplayName)
        XCTAssertNil(jisKeypadComma.menuKeyEquivalent(currentUnshifted: ",", currentCommand: ",", asciiUnshifted: ","))
    }

    @MainActor func testChordAdvisoryNoteDoesNotAssumeQueueOnlyAction() {
        let note = ShortcutSpec.next.advisoryNote(unshiftedCharacter: "n", commandCharacter: "n")
        XCTAssertNotNil(note)
        XCTAssertFalse(note?.contains("queue") == true)

        // Dvorak–QWERTY ⌘ produces "k"/"b" unmodified for keys 9/45, but "v"/"n" on the Command layer;
        // both labels and Finder advisories must agree on the Command layer when Command is held.
        XCTAssertEqual(ShortcutSpec.palette.displayName(unshiftedCharacter: "k", commandCharacter: "v"), "Option–Command–V")
        XCTAssertEqual(ShortcutSpec.palette.symbolDisplayName(unshiftedCharacter: "k", commandCharacter: "v"), "⌥⌘V")
        XCTAssertEqual(ShortcutSpec.palette.keycapTokens(unshiftedCharacter: "k", commandCharacter: "v"), ["⌥", "⌘", "V"])
        XCTAssertNotNil(ShortcutSpec.palette.advisoryNote(unshiftedCharacter: "k", commandCharacter: "v"))

        XCTAssertEqual(ShortcutSpec.next.displayName(unshiftedCharacter: "b", commandCharacter: "n"), "Option–Command–N")
        XCTAssertEqual(ShortcutSpec.next.symbolDisplayName(unshiftedCharacter: "b", commandCharacter: "n"), "⌥⌘N")
        XCTAssertEqual(ShortcutSpec.next.keycapTokens(unshiftedCharacter: "b", commandCharacter: "n"), ["⌥", "⌘", "N"])
        XCTAssertNotNil(ShortcutSpec.next.advisoryNote(unshiftedCharacter: "b", commandCharacter: "n"))

        // Key 47 produces "v" unmodified on Dvorak–QWERTY ⌘, but "." on the Command layer (not Move Item Here).
        let optionCommandDot = ShortcutSpec(keyCode: 47, modifiers: UInt32(optionKey | cmdKey))
        XCTAssertEqual(optionCommandDot.symbolDisplayName(unshiftedCharacter: "v", commandCharacter: "."), "⌥⌘.")
        XCTAssertNil(optionCommandDot.advisoryNote(unshiftedCharacter: "v", commandCharacter: "."))

        // Without Command (e.g. Control–Option), labels keep the unshifted Dvorak character.
        let controlOptionK = ShortcutSpec(keyCode: 9, modifiers: UInt32(controlKey | optionKey))
        XCTAssertEqual(controlOptionK.displayName(unshiftedCharacter: "k", commandCharacter: "v"), "Control–Option–K")
        XCTAssertEqual(controlOptionK.symbolDisplayName(unshiftedCharacter: "k", commandCharacter: "v"), "⌃⌥K")

        // Russian active with plain Dvorak as the ASCII-capable fallback: active layout's Command layer
        // produces "v"/"n" and takes precedence over Dvorak's "k"/"b"; nil active falls back to ASCII.
        let russianCmdV = ShortcutSpec.commandLayoutCharacter(currentCommand: "v", asciiCommand: "k")
        let russianCmdN = ShortcutSpec.commandLayoutCharacter(currentCommand: "n", asciiCommand: "b")
        XCTAssertEqual(ShortcutSpec.palette.symbolDisplayName(unshiftedCharacter: "k", commandCharacter: russianCmdV), "⌥⌘V")
        XCTAssertNotNil(ShortcutSpec.palette.advisoryNote(unshiftedCharacter: "k", commandCharacter: russianCmdV))
        XCTAssertEqual(ShortcutSpec.next.symbolDisplayName(unshiftedCharacter: "b", commandCharacter: russianCmdN), "⌥⌘N")
        XCTAssertNotNil(ShortcutSpec.next.advisoryNote(unshiftedCharacter: "b", commandCharacter: russianCmdN))
        XCTAssertEqual(ShortcutSpec.commandLayoutCharacter(currentCommand: nil, asciiCommand: "v"), "v")

        // Tifinagh-AZERTY maps key 13 to "z" on the Command layer while ABC fallback maps it to "w":
        // validation must check the active Command-layer character and reject ⇧⌘Z (Redo).
        let shiftCommandKey13 = ShortcutSpec(keyCode: 13, modifiers: UInt32(cmdKey | shiftKey))
        XCTAssertTrue(shiftCommandKey13.isAllowed(character: "w", commandCharacter: "w"))
        XCTAssertFalse(shiftCommandKey13.isAllowed(character: "w", commandCharacter: "z"))
        // On Dvorak–QWERTY ⌘, key 41 produces "z" unmodified but ";" on the Command layer (not Redo).
        let shiftCommandKey41 = ShortcutSpec(keyCode: 41, modifiers: UInt32(cmdKey | shiftKey))
        XCTAssertTrue(shiftCommandKey41.isAllowed(character: "z", commandCharacter: ";"))
        XCTAssertFalse(shiftCommandKey41.isAllowed(character: "z", commandCharacter: "z"))

        // On Latin American, keys 39 and 42 produce "{" and "}" with Command, but "[" and "]" with Command–Shift:
        // shared validation must reject both reserved tab-navigation chords.
        let latinOpenBracket = ShortcutSpec(keyCode: 39, modifiers: UInt32(cmdKey | shiftKey))
        let latinCloseBracket = ShortcutSpec(keyCode: 42, modifiers: UInt32(cmdKey | shiftKey))
        XCTAssertFalse(latinOpenBracket.isAllowed(character: "{", commandCharacter: "{", commandShiftCharacter: "["))
        XCTAssertFalse(latinCloseBracket.isAllowed(character: "}", commandCharacter: "}", commandShiftCharacter: "]"))
        XCTAssertTrue(latinOpenBracket.isAllowed(character: "'", commandCharacter: "'", commandShiftCharacter: "\""))

        // On Turkish, key 5 produces "ü" unmodified but U+0015 (^U) with Control held: must be rejected.
        let controlKey5 = ShortcutSpec(keyCode: 5, modifiers: UInt32(controlKey))
        XCTAssertFalse(controlKey5.isAllowed(character: "ü", controlCharacter: "\u{15}"))
        XCTAssertTrue(controlKey5.isAllowed(character: "g", controlCharacter: "\u{07}"))

        // Function keys (e.g. F13, key 105) return U+0010 (kFunctionKeyCharCode) from UCKeyTranslate;
        // control-letter decoding must skip function keys so Control–F13 and Control–Shift–F13 stay allowed.
        let controlF13 = ShortcutSpec(keyCode: 105, modifiers: UInt32(controlKey))
        let controlShiftF13 = ShortcutSpec(keyCode: 105, modifiers: UInt32(controlKey | shiftKey))
        XCTAssertTrue(controlF13.isAllowed(character: "\u{10}", controlCharacter: "\u{10}"))
        XCTAssertTrue(controlShiftF13.isAllowed(character: "\u{10}", controlCharacter: "\u{10}"))
        XCTAssertTrue(controlF13.isAllowed)
        XCTAssertTrue(controlShiftF13.isAllowed)
        XCTAssertFalse(ShortcutRegistry.ActionIssue.fallbackActive(saved: .legacyPalette, active: .palette).isError)
        XCTAssertTrue(ShortcutRegistry.ActionIssue.systemCheckUnavailable(-108).isError)

        // Keypad decimal (key 65) uses a layout-independent label (decimal separator varies across locales).
        XCTAssertEqual(ShortcutSpec.keyLabel(65), "Keypad Decimal")

        // Test prompt distinguishes no-queue ("Start a queue") from a ready queue whose Next binding failed.
        let idlePrompt = ShortcutSettingsView.testingPrompt(activeOpen: .palette, activeNext: nil, queueReady: false)
        let unavailableNextPrompt = ShortcutSettingsView.testingPrompt(activeOpen: .palette, activeNext: nil, queueReady: true)
        XCTAssertTrue(idlePrompt.contains("Start a queue"))
        XCTAssertFalse(unavailableNextPrompt.contains("Start a queue"))
        XCTAssertTrue(unavailableNextPrompt.contains("unavailable"))

        // Recorder validation uses the same Command-layer check as restore: on Dvorak–QWERTY ⌘,
        // ⇧⌘X (key 7) reports "Q" in charactersIgnoringModifiers (Shift-without-Command) but "x" on the Command layer.
        if let shiftCommandXEvent = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
            timestamp: 0, windowNumber: 0, context: nil, characters: "x", charactersIgnoringModifiers: "Q",
            isARepeat: false, keyCode: 7
        ) {
            let expected = ShortcutSpec(keyCode: 7, modifiers: UInt32(cmdKey | shiftKey))
            XCTAssertEqual(
                ShortcutSettingsView.validateRecordedEvent(shiftCommandXEvent) { $0.isAllowed(character: "q", commandCharacter: "x") },
                .accepted(expected)
            )
            XCTAssertEqual(
                ShortcutSettingsView.validateRecordedEvent(shiftCommandXEvent) { $0.isAllowed(character: "q", commandCharacter: "q") },
                .disallowed
            )
        } else {
            XCTFail("Failed to construct synthetic NSEvent for recorder validation test")
        }

        // Inline Test mode hides a stale Queue Next result once the queue expires (activeNext == nil)
        // or the registered binding changes.
        let nextHit = ShortcutTestHit(action: .next, spec: .next)
        XCTAssertEqual(ShortcutSettingsView.visibleTestedHit(nextHit, activeOpen: .palette, activeNext: .next), nextHit)
        XCTAssertNil(ShortcutSettingsView.visibleTestedHit(nextHit, activeOpen: .palette, activeNext: nil))
        XCTAssertNil(ShortcutSettingsView.visibleTestedHit(nextHit, activeOpen: .palette, activeNext: .controlCommandV))
        let openHit = ShortcutTestHit(action: .palette, spec: .palette)
        XCTAssertEqual(ShortcutSettingsView.visibleTestedHit(openHit, activeOpen: .palette, activeNext: nil), openHit)
        XCTAssertNil(ShortcutSettingsView.visibleTestedHit(openHit, activeOpen: nil, activeNext: nil))
    }

    @MainActor func testConfigureOpenReclaimsNewlyAvailableNextForReadyQueueAndIdleClearsIssue() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        backend.systemHotKeysSnapshot = .available([.next])
        XCTAssertTrue(registry.restore(palette: .palette, next: .next))
        XCTAssertFalse(registry.setNextEnabled(true))
        XCTAssertNil(registry.activeNext)
        XCTAssertEqual(registry.nextIssue, .usedBySystem)

        // macOS releases Next (⌥⌘N); an Open edit observes the clean snapshot and reclaims Next once.
        backend.systemHotKeysSnapshot = .available([])
        backend.attempts.removeAll()
        XCTAssertTrue(registry.configureOpen(.controlCommandV, savedNext: .next))
        XCTAssertEqual(registry.activePalette, .controlCommandV)
        XCTAssertEqual(registry.activeNext, .next)
        XCTAssertNil(registry.nextIssue)
        XCTAssertEqual(backend.attempts.filter { $0 == .next }.count, 1)

        // When the queue is idle and macOS releases Next, an Open edit clears the stale .usedBySystem issue.
        backend.systemHotKeysSnapshot = .available([.next])
        XCTAssertTrue(registry.setNextEnabled(false))
        XCTAssertEqual(registry.nextIssue, .usedBySystem)
        backend.systemHotKeysSnapshot = .available([])
        XCTAssertTrue(registry.configureOpen(.palette, savedNext: .next))
        XCTAssertNil(registry.activeNext)
        XCTAssertNil(registry.nextIssue)
    }

    @MainActor func testConfigureOpenAndNextKeepDistinctRuntimePairWhenSavedOtherIsDisallowed() {
        let disallowed = ShortcutSpec(keyCode: 9, modifiers: UInt32(cmdKey)) // ⌘V is reserved
        XCTAssertFalse(disallowed.isAllowed)

        // Saved Next is disallowed; restore substitutes .next while queue is idle.
        // Changing Open to .next must normalize runtime Next to .palette so starting a queue succeeds,
        // and subsequently moving Open to ⌃⌘V while the queue is ready must move live Next to .next
        // (matching what restore() produces for the same saved pair).
        do {
            let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
            XCTAssertTrue(registry.restore(palette: .palette, next: disallowed))
            XCTAssertTrue(registry.configureOpen(.next, savedNext: disallowed))
            XCTAssertEqual(registry.activePalette, .next)
            XCTAssertTrue(registry.setNextEnabled(true))
            XCTAssertEqual(registry.activePalette, .next)
            XCTAssertEqual(registry.activeNext, .palette)

            XCTAssertTrue(registry.configureOpen(.controlCommandV, savedNext: disallowed))
            XCTAssertEqual(registry.activePalette, .controlCommandV)
            XCTAssertEqual(registry.activeNext, .next)
            XCTAssertNil(registry.nextIssue)

            XCTAssertTrue(registry.restore(palette: .controlCommandV, next: disallowed))
            XCTAssertEqual(registry.activePalette, .controlCommandV)
            XCTAssertEqual(registry.activeNext, .next)

            // Settings presentation must show the effective normalized Next binding and name the
            // attempted binding in conflict banners, never the disallowed saved chord (⌘V).
            let readyDisplay = ShortcutSettingsView.DisplayState(
                savedOpen: .controlCommandV,
                savedNext: disallowed,
                activeOpen: registry.activePalette,
                activeNext: registry.activeNext
            )
            XCTAssertEqual(readyDisplay.displayedNext, .next)
            XCTAssertEqual(readyDisplay.attemptedNext, .next)
            let nextConflict = ShortcutSettingsView.nextIssueMessage(for: .usedBySystem, display: readyDisplay)
            XCTAssertEqual(nextConflict?.contains("(\(ShortcutSpec.next.symbolDisplayName))"), true)
            XCTAssertEqual(nextConflict?.contains("(\(disallowed.symbolDisplayName))"), false)

            // When Open is ⌥⌘N and saved Next is disallowed (⌘V), normalized Next is ⌥⌘V.
            let swappedDisplay = ShortcutSettingsView.DisplayState(
                savedOpen: .next,
                savedNext: disallowed,
                activeOpen: .next,
                activeNext: nil
            )
            XCTAssertEqual(swappedDisplay.displayedNext, .palette)
            XCTAssertEqual(swappedDisplay.attemptedNext, .palette)
            let swappedConflict = ShortcutSettingsView.nextIssueMessage(for: .usedBySystem, display: swappedDisplay)
            XCTAssertEqual(swappedConflict?.contains("(\(ShortcutSpec.palette.symbolDisplayName))"), true)
            XCTAssertEqual(swappedConflict?.contains("(\(disallowed.symbolDisplayName))"), false)
        }

        // Saved Open is disallowed and its substituted .palette failed registration (activePalette == nil).
        // Assigning Next to .palette must be rejected rather than colliding with the substituted Open.
        do {
            let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
            backend.reject = [.palette]
            XCTAssertFalse(registry.restore(palette: disallowed, next: .next))
            XCTAssertNil(registry.activePalette)
            let openDisplay = ShortcutSettingsView.DisplayState(
                savedOpen: disallowed,
                savedNext: .next,
                activeOpen: registry.activePalette,
                activeNext: registry.activeNext
            )
            XCTAssertEqual(openDisplay.displayedOpen, .palette)
            XCTAssertEqual(openDisplay.attemptedOpen, .palette)
            let openConflict = ShortcutSettingsView.openIssueMessage(for: .alreadyRegistered, display: openDisplay)
            XCTAssertTrue(openConflict.contains("(\(ShortcutSpec.palette.symbolDisplayName))"))
            XCTAssertFalse(openConflict.contains("(\(disallowed.symbolDisplayName))"))
            backend.reject = []
            XCTAssertFalse(registry.configureNext(.palette, savedOpen: disallowed))
        }
    }

    @MainActor func testConfigureNextDoesNotRetryUnavailableLegacyFallbackTwice() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        let oldNext = ShortcutSpec(keyCode: 40, modifiers: UInt32(controlKey | cmdKey))
        let newNext = ShortcutSpec(keyCode: 37, modifiers: UInt32(controlKey | cmdKey))
        backend.systemHotKeysSnapshot = .available([.legacyPalette])
        backend.reject = [.palette]
        XCTAssertFalse(registry.restore(palette: .legacyPalette, next: oldNext))
        XCTAssertNil(registry.activePalette)
        XCTAssertEqual(registry.paletteIssue, .usedBySystem)

        // Neither oldNext nor newNext occupies ⌥⌘V; entry reconciliation already tried ⌥⌘V once.
        backend.attempts.removeAll()
        XCTAssertTrue(registry.configureNext(newNext, savedOpen: .legacyPalette))
        XCTAssertEqual(backend.attempts.filter { $0 == .palette }.count, 1)
        XCTAssertEqual(backend.attempts.filter { $0 == newNext }.count, 1)

        // Requesting ⌥⌘V as Next while it is also the rejected legacy Open fallback must reuse the entry attempt once.
        backend.attempts.removeAll()
        XCTAssertFalse(registry.configureNext(.palette, savedOpen: .legacyPalette))
        XCTAssertEqual(backend.attempts.filter { $0 == .palette }.count, 1)

        // Same for pair configure(palette: ⌃⌘V, next: ⌥⌘V): must not probe ⌥⌘V twice.
        backend.attempts.removeAll()
        XCTAssertFalse(registry.configure(palette: .controlCommandV, next: .palette))
        XCTAssertEqual(backend.attempts.filter { $0 == .palette }.count, 1)

        // One app refresh (restore with nextEnabled: false, matching AppDelegate.configureShortcuts)
        // must probe the rejected legacy fallback only once.
        backend.attempts.removeAll()
        XCTAssertFalse(registry.restore(palette: .legacyPalette, next: .next, nextEnabled: false))
        XCTAssertEqual(backend.attempts.filter { $0 == .palette }.count, 1)
    }
}
