import XCTest
import Carbon
@testable import WinnelApp

@MainActor private final class FakeHotKeys: HotKeyBackend {
    var registered: [UInt32: ShortcutSpec] = [:]
    var reject: Set<ShortcutSpec> = []
    var attempts: [ShortcutSpec] = []
    func register(_ shortcut: ShortcutSpec, id: UInt32) -> Bool {
        attempts.append(shortcut)
        guard !reject.contains(shortcut), !registered.values.contains(shortcut) else { return false }
        registered[id] = shortcut; return true
    }
    func unregister(id: UInt32) { registered.removeValue(forKey: id) }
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
    @MainActor func testSwapReusesBindingsAndRecordingDoesNotFireActions() {
        let backend = FakeHotKeys(), registry = ShortcutRegistry(backend: backend)
        XCTAssertTrue(registry.configure(palette: .palette, next: .next)); XCTAssertTrue(registry.setNextEnabled(true))
        let attempts = backend.attempts.count
        XCTAssertTrue(registry.configure(palette: .next, next: .palette))
        XCTAssertEqual(backend.attempts.count, attempts)
        var opened = 0, advanced = 0; var recorded: [ShortcutSpec] = []
        registry.onPalette = { opened += 1 }; registry.onNext = { advanced += 1 }; registry.onRecordedShortcut = { recorded.append($0) }
        let openID = backend.registered.first { $0.value == .next }!.key
        let nextID = backend.registered.first { $0.value == .palette }!.key
        registry.recording = true; registry.invoke(id: openID); registry.invoke(id: nextID)
        XCTAssertEqual(opened, 0); XCTAssertEqual(advanced, 0); XCTAssertEqual(recorded, [.next, .palette])
        registry.recording = false; registry.invoke(id: openID); registry.invoke(id: nextID); registry.invoke(id: 9999)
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
    func testRecorderRejectsEditingAcrossLayoutsAndOptionOnlyTyping() {
        XCTAssertFalse(ShortcutSpec(keyCode: 9, modifiers: UInt32(cmdKey)).isAllowed(character: "x"))
        XCTAssertFalse(ShortcutSpec(keyCode: 40, modifiers: UInt32(cmdKey)).isAllowed(character: "v"))
        XCTAssertFalse(ShortcutSpec(keyCode: 31, modifiers: UInt32(optionKey)).isAllowed(character: "ø"))
        XCTAssertFalse(ShortcutSpec(keyCode: 0, modifiers: UInt32(controlKey)).isAllowed(character: "s"))
        XCTAssertFalse(ShortcutSpec(keyCode: 1, modifiers: UInt32(controlKey)).isAllowed(character: "k"))
        XCTAssertFalse(ShortcutSpec(keyCode: 40, modifiers: UInt32(controlKey | shiftKey)).isAllowed(character: "K"))
        for code: UInt32 in [36, 48, 53, 123, 125] {
            XCTAssertFalse(ShortcutSpec(keyCode: code, modifiers: UInt32(cmdKey | controlKey)).isAllowed(character: nil))
        }
        XCTAssertTrue(ShortcutSpec.palette.isAllowed(character: " "))
        XCTAssertTrue(ShortcutSpec.next.isAllowed(character: "n"))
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
    @MainActor func testNextNeverTakesTheWorkingOpenBinding() {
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
    }
    @MainActor func testPaletteCommandsAreReservedFromGlobalShortcuts() {
        for (code, character) in [(UInt32(1), "s"), (35, "p"), (14, "e"), (40, "k"), (16, "y"), (33, "["), (30, "]"), (18, "1"), (25, "9")] {
            XCTAssertFalse(ShortcutSpec(keyCode: code, modifiers: UInt32(cmdKey)).isAllowed(character: character), character)
        }
    }
}
