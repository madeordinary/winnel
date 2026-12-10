import AppKit
import Security
import SwiftUI
import WinnelStorage
import WinnelCore

/// App-owned rendering diagnostics, not OS screenshots or interactive/AX verification.
/// No repository, general pasteboard, capture monitor, privacy prompt or network is started.
@MainActor enum FixtureDiagnostics {
    enum Failure: Error { case unsafeOutput, renderingFailed }
    static func run(outputDirectory: URL) async throws {
        let directory = outputDirectory.standardizedFileURL
        guard directory.isFileURL, directory.path.hasPrefix(FileManager.default.currentDirectoryPath + "/build/"),
              directory.resolvingSymlinksInPath() == directory else { throw Failure.unsafeOutput }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let model = AppModel(fixtureMode: true)
        // Inject display labels only; these renders do not establish hotkey registration.
        model.activePaletteSpec = ShortcutSpec.palette
        model.activePaletteShortcut = ShortcutSpec.palette.displayName
        model.state = syntheticState()
        model.captureState = .disabled
        model.status = "Synthetic diagnostics: capture is off. No personal clipboard or stored library is loaded."
        model.usageBytes = model.state.managedPayloadBytes
        model.markLibraryReadyForDiagnostics()
        let item = model.state.recentItems.first(where: { $0.kind == .text })!
        model.selectedIDs = [item.id]; model.selectionOrder = [item.id]
        let samplePreview = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("A deliberately synthetic clipboard example.\nNo private data is used.".utf8))])
        model.injectFixturePreview(samplePreview, for: item.id)
        let combinationToken = model.injectFixtureCombination("Synthetic entry 1\nSynthetic entry 2")
        let synthThumb = syntheticThumbnailImage()
        for img in model.state.items.filter({ $0.kind == .image }).prefix(12) {
            model.injectFixtureThumbnail(synthThumb, for: img.id)
        }
        let previewModel = AppModel(fixtureMode: true)
        previewModel.state = model.state
        previewModel.markLibraryReadyForDiagnostics()
        previewModel.palettePreviewVisible = true
        if let colorItem = previewModel.state.recentItems.first(where: { ColorLiteral(hexLiteral: $0.textPreview) != nil }) {
            previewModel.selectedIDs = [colorItem.id]; previewModel.selectionOrder = [colorItem.id]
            previewModel.injectFixturePreview(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(colorItem.textPreview.utf8))]), for: colorItem.id)
        }
        for img in previewModel.state.items.filter({ $0.kind == .image }).prefix(12) {
            previewModel.injectFixtureThumbnail(synthThumb, for: img.id)
        }
        let libraryModel = AppModel(fixtureMode: true)
        libraryModel.state = model.state
        libraryModel.markLibraryReadyForDiagnostics()
        for img in libraryModel.state.items.filter({ $0.kind == .image }).prefix(20) {
            libraryModel.injectFixtureThumbnail(synthThumb, for: img.id)
        }
        let stack = libraryModel.state.stacks[0]
        let member = libraryModel.state.items.first { $0.id == stack.memberships[3].itemID }!
        libraryModel.selectedIDs = [member.id]; libraryModel.selectionOrder = [member.id]
        libraryModel.injectFixturePreview(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(member.textPreview.utf8))]), for: member.id)
        let queueModel = AppModel(fixtureMode: true)
        queueModel.state = model.state
        queueModel.markLibraryReadyForDiagnostics()
        queueModel.selectedIDs = [item.id]; queueModel.selectionOrder = [item.id]
        queueModel.injectFixturePreview(samplePreview, for: item.id)
        queueModel.queue = .init(entries: [.init(item: item, payload: samplePreview)], now: Date())
        queueModel.activeNextSpec = ShortcutSpec.next
        queueModel.activeNextShortcut = ShortcutSpec.next.displayName
        let filteredModel = AppModel(fixtureMode: true)
        filteredModel.state = model.state
        filteredModel.markLibraryReadyForDiagnostics()
        filteredModel.kindFilter = .richText
        let unsupportedModel = AppModel(fixtureMode: true)
        unsupportedModel.state = model.state
        unsupportedModel.markLibraryReadyForDiagnostics()
        let imageItem = unsupportedModel.state.items.first { $0.kind == .image }!
        unsupportedModel.selectedIDs = [imageItem.id]; unsupportedModel.selectionOrder = [imageItem.id]
        let emptyLibraryModel = AppModel(fixtureMode: true)
        emptyLibraryModel.state = model.state; emptyLibraryModel.state.stacks = []
        emptyLibraryModel.markLibraryReadyForDiagnostics()
        // A typed query selects its first match once results publish, as in the palette.
        let searchModel = AppModel(fixtureMode: true)
        searchModel.state = model.state
        searchModel.markLibraryReadyForDiagnostics()
        searchModel.searchQuery = "entry 1"
        if let first = searchModel.selectedItems.first { searchModel.injectFixturePreview(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(first.textPreview.utf8))]), for: first.id) }
        let libraryQueueModel = AppModel(fixtureMode: true)
        libraryQueueModel.state = model.state
        libraryQueueModel.markLibraryReadyForDiagnostics()
        let queued = stack.memberships.prefix(5).compactMap { membership in model.state.items.first { $0.id == membership.itemID } }
        libraryQueueModel.queue = .init(entries: queued.map { .init(item: $0, payload: ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data($0.textPreview.utf8))])) }, now: Date())
        libraryQueueModel.queue?.recordDispatch(success: true, now: Date())
        libraryQueueModel.activeNextSpec = ShortcutSpec.next
        libraryQueueModel.activeNextShortcut = ShortcutSpec.next.displayName
        // Legacy-fallback conflict state for Shortcuts settings diagnostics.
        let conflictModel = AppModel(fixtureMode: true)
        conflictModel.state = model.state
        conflictModel.state.settings.paletteShortcutKeyCode = ShortcutSpec.legacyPalette.keyCode
        conflictModel.state.settings.paletteShortcutModifiers = ShortcutSpec.legacyPalette.modifiers
        conflictModel.activePaletteSpec = ShortcutSpec.palette
        conflictModel.activePaletteShortcut = ShortcutSpec.palette.displayName
        conflictModel.paletteShortcutIssue = .fallbackActive(saved: .legacyPalette, active: .palette)
        conflictModel.systemHotKeys = [.legacyPalette]
        conflictModel.markLibraryReadyForDiagnostics()
        let snippetsModel = AppModel(fixtureMode: true)
        snippetsModel.state = model.state
        snippetsModel.markLibraryReadyForDiagnostics()
        snippetsModel.libraryScope = .snippets
        snippetsModel.selectedSnippetID = snippetsModel.state.effectiveSnippets.first?.id
        // A full library keeps its management tools; an unreadable one locks edits.
        let fullModel = AppModel(fixtureMode: true)
        fullModel.state = model.state
        fullModel.simulateFailure(VaultError.storageLimit)
        let unreadableModel = AppModel(fixtureMode: true)
        unreadableModel.state = model.state
        unreadableModel.simulateFailure(KeychainVaultError(operation: "read", status: errSecInteractionNotAllowed))
        var captures: [String] = []
        let previousAppearance = NSApp.appearance
        defer { NSApp.appearance = previousAppearance }
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            libraryModel.selectedIDs = [member.id]; libraryModel.selectionOrder = [member.id]
            libraryModel.injectFixturePreview(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(member.textPreview.utf8))]), for: member.id)
            let views: [(String, NSSize, AnyView)] = [
                ("palette", .init(width: 780, height: 540), AnyView(PaletteView(model: model, initialPresentation: .cards))),
                ("palette-preview", .init(width: 820, height: 540), AnyView(PaletteView(model: previewModel, initialPresentation: .cards))),
                ("palette-list", .init(width: 780, height: 540), AnyView(PaletteView(model: model, initialPresentation: .list))),
                ("palette-snippets", .init(width: 780, height: 540), AnyView(PaletteView(model: snippetsModel, initialPresentation: .cards))),
                ("annotation-editor", .init(width: 490, height: 480), AnyView(AnnotationEditorSheet(model: model, itemID: item.id))),
                ("snippet-editor", .init(width: 540, height: 500), AnyView(SnippetEditorSheet(model: snippetsModel, target: .create))),
                ("library", .init(width: 1080, height: 700), AnyView(LibraryView(model: libraryModel, initialStackID: stack.id, initialMemberID: member.id))),
                ("library-snippets", .init(width: 1080, height: 700), AnyView(LibraryView(model: snippetsModel, initialScope: .snippets))),
                ("library-cards", .init(width: 1080, height: 700), AnyView(LibraryView(model: libraryModel, initialStackID: stack.id))),
                ("library-list", .init(width: 900, height: 500), AnyView(LibraryView(model: libraryModel, initialStackID: stack.id, initialMemberID: member.id, initialPresentation: .list))),
                ("library-empty", .init(width: 900, height: 500), AnyView(LibraryView(model: emptyLibraryModel))),
                ("export", .init(width: 540, height: 760), AnyView(ExportOptionsSheet(model: model))),
                ("combination", .init(width: 560, height: 480), AnyView(CombinationSheet(model: model, initialToken: combinationToken))),
                ("queue", .init(width: 780, height: 600), AnyView(PaletteView(model: queueModel, initialPresentation: .cards))),
                ("settings", .init(width: 620, height: 560), AnyView(SettingsView(model: model))),
                ("settings-shortcuts", .init(width: 620, height: 560), AnyView(SettingsView(model: model, initialSection: .shortcuts))),
                ("settings-shortcuts-conflict", .init(width: 620, height: 560), AnyView(SettingsView(model: conflictModel, initialSection: .shortcuts))),
                ("onboarding", .init(width: 580, height: 680), AnyView(OnboardingView(model: model))),
                ("onboarding-shortcut", .init(width: 580, height: 680), AnyView(OnboardingView(model: model, initialStep: 2))),
                ("recovery", .init(width: 600, height: 340), AnyView(RecoveryView(model: unreadableModel)))
            ]
            for (viewName, size, view) in views {
                let filename = "\(viewName)-\(name).png"
                try await render(view, size: size, appearance: appearance, destination: directory.appendingPathComponent(filename))
                captures.append(filename)
            }
        }
        NSApp.appearance = NSAppearance(named: .aqua)
        let accessibilityPalette = AnyView(PaletteView(model: model)
            .environment(\.dynamicTypeSize, .accessibility1))
        let variants: [(String, NSSize, AnyView)] = [
            ("palette-light-accessibility", .init(width: 620, height: 420), accessibilityPalette),
            ("library-light-minimum", .init(width: 900, height: 500), AnyView(LibraryView(model: libraryModel, initialStackID: stack.id, initialMemberID: member.id))),
            ("library-cards-light-minimum", .init(width: 900, height: 500), AnyView(LibraryView(model: libraryModel, initialStackID: stack.id))),
            ("queue-light-minimum", .init(width: 620, height: 420), AnyView(PaletteView(model: queueModel))),
            ("palette-filter-empty", .init(width: 620, height: 420), AnyView(PaletteView(model: filteredModel))),
            ("palette-combine-unavailable", .init(width: 620, height: 420), AnyView(PaletteView(model: unsupportedModel))),
            ("palette-search", .init(width: 760, height: 660), AnyView(PaletteView(model: searchModel))),
            ("library-queue", .init(width: 1000, height: 720), AnyView(LibraryView(model: libraryQueueModel, initialStackID: stack.id))),
            ("export-light-minimum", .init(width: 500, height: 380), AnyView(ExportOptionsSheet(model: model))),
            ("settings-storage", .init(width: 680, height: 600), AnyView(SettingsView(model: model, initialSection: .storage))),
            ("settings-shortcuts", .init(width: 680, height: 600), AnyView(SettingsView(model: model, initialSection: .shortcuts))),
            ("settings-privacy", .init(width: 680, height: 600), AnyView(SettingsView(model: model, initialSection: .privacy))),
            ("settings-general", .init(width: 680, height: 600), AnyView(SettingsView(model: model, initialSection: .general))),
            ("selection-order", .init(width: 500, height: 400), AnyView(SelectionOrderSheet(model: model))),
            ("onboarding-capture", .init(width: 580, height: 680), AnyView(OnboardingView(model: model, initialStep: 1))),
            ("onboarding-shortcut", .init(width: 580, height: 680), AnyView(OnboardingView(model: model, initialStep: 2))),
            ("onboarding-light-minimum", .init(width: 540, height: 600), AnyView(OnboardingView(model: model))),
            ("recovery-full", .init(width: 600, height: 320), AnyView(RecoveryView(model: fullModel)))
        ]
        for (name, size, view) in variants {
            let filename = name + ".png"
            let appearance: NSAppearance.Name = name == "palette-light-accessibility" ? .accessibilityHighContrastAqua : .aqua
            NSApp.appearance = NSAppearance(named: appearance)
            try await render(view, size: size, appearance: appearance, destination: directory.appendingPathComponent(filename))
            captures.append(filename)
        }
        let host = NSHostingView(rootView: PaletteView(model: model))
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 660)
        host.layoutSubtreeIfNeeded()
        var layout: [Double] = []
        for _ in 0..<100 {
            let start = ProcessInfo.processInfo.systemUptime
            host.needsLayout = true; host.layoutSubtreeIfNeeded()
            layout.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        var search: [Double] = []; var matched = 0
        let queries = ["synthetic", "example.invalid", "Reference", "entry 199", "missing-query"]
        for index in 0..<100 {
            let start = ProcessInfo.processInfo.systemUptime
            matched += model.state.search(queries[index % queries.count]).count
            search.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        let report: [String: Any] = [
            "schemaVersion": 1, "generatedAt": ISO8601DateFormatter().string(from: Date()),
            "kind": "actual SwiftUI view raster rendering with synthetic in-memory AppModel state",
            "os": ProcessInfo.processInfo.operatingSystemVersionString, "processorCount": ProcessInfo.processInfo.processorCount,
            "dataset": ["total": model.state.items.count, "recent": 200, "saved": 1000, "description": "Synthetic text, URL, image and file-reference metadata; no repository or live capture is loaded."],
            "renderedViews": captures,
            "accessibilityVariant": "620×420 hosting viewport with dynamicTypeSize accessibility1 and high-contrast AppKit appearance; SwiftUI colorSchemeContrast and accessibilityReduceMotion are read-only on this SDK and were not injected. No OS preferences changed; no interaction verified.",
            "rendering": "Native window background drawn by the actual hosting root; explicit SwiftUI color scheme and AppKit appearance; sampled bitmap opacity verified before PNG encoding.",
            "measurements": ["samples": 100, "coreSearchP95Milliseconds": p95(search), "hostingLayoutP95Milliseconds": p95(layout), "searchResultChecksum": matched],
            "diagnosticThresholds": ["coreSearchP95AtMost100ms": p95(search) <= 100, "hostingLayoutP95AtMost100ms": p95(layout) <= 100],
            "unverified": ["Keyboard and VoiceOver interaction", "Arrow keys and Return from the search field", "Edit-menu key equivalents in the nonactivating palette", "Menu-bar status item, queue position and capture symbol", "Lock, sleep and wake suspension", "Real palette opening and shortcut latency", "Cold launch", "30-minute CPU/RSS", "Reference M1 hardware fixture", "Cross-app paste and AX notification behavior", "Encrypted repository search timing"],
            "privacy": "Named fixture pasteboard is configured; no clipboard payloads are read or written. No capture, Keychain, permission prompts or OS screenshot APIs are used."
        ]
        let bytes = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try bytes.write(to: directory.appendingPathComponent("diagnostics.json"), options: .atomic)
    }
    private static func render(_ view: AnyView, size: NSSize, appearance: NSAppearance.Name, destination: URL) async throws {
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: size.width, height: size.height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.isRestorable = false
        window.appearance = NSAppearance(named: appearance)
        let scheme: ColorScheme = appearance == .darkAqua ? .dark : .light
        let root = view.frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, scheme)
        let host = NSHostingView(rootView: root)
        host.appearance = window.appearance
        host.frame = NSRect(origin: .zero, size: size); window.contentView = host
        // Attach to the window server outside visible screens; never activate or make key.
        window.orderFront(nil)
        defer { window.orderOut(nil); window.close() }
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure.renderingFailed }
        host.effectiveAppearance.performAsCurrentDrawingAppearance {
            host.cacheDisplay(in: host.bounds, to: bitmap)
        }
        // A bitmap container may have an alpha channel. Verify that native drawing filled
        // the viewport; do not flatten/recolor pixels after rendering.
        let step = max(1, min(bitmap.pixelsWide, bitmap.pixelsHigh) / 32)
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: step) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: step) {
                guard let color = bitmap.colorAt(x: x, y: y), color.alphaComponent >= 0.99 else { throw Failure.renderingFailed }
            }
        }
        guard let png = bitmap.representation(using: .png, properties: [:]), !png.isEmpty else { throw Failure.renderingFailed }
        try png.write(to: destination, options: .atomic)
    }
    private static func p95(_ values: [Double]) -> Double { values.sorted()[Int(ceil(Double(values.count) * 0.95)) - 1] }
    private static func syntheticThumbnailImage() -> NSImage {
        let size = NSSize(width: 240, height: 160)
        let image = NSImage(size: size)
        image.lockFocus()
        let gradient = NSGradient(colors: [
            NSColor(srgbRed: 0.12, green: 0.45, blue: 0.88, alpha: 1),
            NSColor(srgbRed: 0.25, green: 0.68, blue: 0.92, alpha: 1),
            NSColor(srgbRed: 0.14, green: 0.22, blue: 0.42, alpha: 1)
        ])
        gradient?.draw(in: NSRect(origin: .zero, size: size), angle: -35)
        NSColor.white.withAlphaComponent(0.18).setFill()
        NSBezierPath(ovalIn: NSRect(x: 130, y: 55, width: 85, height: 85)).fill()
        image.unlockFocus()
        return image
    }
    private static func syntheticState() -> LibraryState {
        let now = Date()
        var settings = Settings(); settings.captureEnabled = false; settings.onboardingComplete = false
        let sampleColors = ["#0080FF", "#C19AFA", "#B7DE72", "#FF8F4A", "#DB4678"]
        var items: [ClipboardItem] = []
        for index in 0..<1200 {
            let kind: ClipKind = index % 12 == 0 ? .image : index % 12 == 1 ? .files : index % 12 == 2 ? .url : .text
            let text: String
            if kind == .url { text = "https://example.invalid/synthetic/\(index)" }
            else if kind == .files { text = "synthetic-\(index).txt" }
            else if kind == .image { text = "PNG image · 1600 × \(900 + index)" }
            else if index % 12 == 4 { text = sampleColors[(index / 12) % sampleColors.count] }
            else { text = "Synthetic entry \(index): A small example excerpt for local search and saved stacks." }
            let note: String? = index == 3 ? "Synthetic review note for Wave 1 diagnostics" : nil
            let tags: [String]? = index == 3 ? ["swift", "release"] : (index == 2 ? ["docs"] : nil)
            items.append(.init(copiedAt: now.addingTimeInterval(-Double(index) * 10), source: .init(bundleIdentifier: "org.madeordinary.winnel.fixture", name: "Winnel Synthetic Fixture", confidence: .inferred), kind: kind, textPreview: text, payloadByteCount: 256, fingerprint: "synthetic-\(index)", isRecent: index < 200, note: note, tags: tags))
        }
        let stacks = stride(from: 200, to: 1200, by: 50).map { start in SavedStack(name: "Synthetic collection \((start - 200) / 50 + 1)", memberships: items[start..<start + 50].map { .init(itemID: $0.id) }) }
        let snippets = [
            SavedSnippet(title: "Daily Standup Note", body: "## {{date}}\n- Yesterday:\n- Today:\n- Blockers:", createdAt: now.addingTimeInterval(-3600), updatedAt: now.addingTimeInterval(-600)),
            SavedSnippet(title: "Quote Clipboard", body: "> {{clipboard}}\n— Noted {{datetime}}", createdAt: now.addingTimeInterval(-7200), updatedAt: now.addingTimeInterval(-1200)),
            SavedSnippet(title: "Local Timestamp", body: "[{{date}} {{time}}]", createdAt: now.addingTimeInterval(-10800), updatedAt: now.addingTimeInterval(-1800))
        ]
        return LibraryState(items: items, stacks: stacks, settings: settings, snippets: snippets)
    }
}
