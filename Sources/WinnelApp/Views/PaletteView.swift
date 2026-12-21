import SwiftUI
import WinnelCore
import WinnelPlatform

/// Supaste-inspired card-first quick palette: quiet borderless search, unified collection pill tabs
/// (Pinned, Recent, All, and Saved Stacks), visual type-tailored cards (with optional List toggle),
/// and an on-demand preview panel (⌘Y / eye button).
struct PaletteView: View {
    @ObservedObject var model: AppModel
    private let forcedPresentation: PalettePresentation?
    @State private var createStack = false
    @State private var createSmartCollection = false
    @State private var manageTransformChains = false
    @State private var combineTarget: CombineSheetTarget?
    @State private var orderSelection = false
    @State private var export = false
    @State private var showActions = false
    @State private var deleteItems: [ClipboardItem] = []
    @State private var copyAndDeleteApproval: SavedDeletionApproval?
    @State private var unpinItem: ClipboardItem?
    @State private var annotateTarget: ItemSheetTarget?
    @State private var snippetEditorTarget: SnippetSheetTarget?
    @State private var deleteSnippetTarget: SavedSnippet?
    @State private var gridColumns = 3
    @FocusState private var searchFocused: Bool
    @FocusState private var gridFocused: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    enum Presentation: String, CaseIterable {
        case cards, list
    }
    private var presentation: PalettePresentation {
        forcedPresentation ?? model.state.settings.effectivePalettePresentation
    }
    private var textScale: CGFloat {
        model.state.settings.effectiveInterfaceTextSize.scale
    }

    init(model: AppModel, initialPresentation: Presentation? = nil) {
        self.model = model
        if let initialPresentation {
            self.forcedPresentation = initialPresentation == .list ? .list : .cards
        } else {
            self.forcedPresentation = nil
        }
    }

    struct DisplayedSnippetsSync: Equatable {
        let isSnippets: Bool
        let query: String
        let folder: String?
        let openCount: Int
        let revision: Int
        let selectedID: UUID?
        let snippets: [SavedSnippet]
    }
    static func displayedSnippetsSync(for model: AppModel) -> DisplayedSnippetsSync {
        let showingGrid = model.libraryScope == .snippets && !(model.editsLocked && model.recoveryMessage != nil)
        return DisplayedSnippetsSync(
            isSnippets: showingGrid,
            query: model.searchQuery,
            folder: model.snippetFolderFilter,
            openCount: model.paletteOpenCount,
            revision: model.displayedPaletteSnippetsRevision,
            selectedID: showingGrid ? model.selectedSnippetID : nil,
            snippets: showingGrid ? model.visibleSnippets : []
        )
    }
    private var displayedSnippetsSync: DisplayedSnippetsSync {
        Self.displayedSnippetsSync(for: model)
    }

    var body: some View {
        paletteContainer
            .onAppear {
                model.refreshClipboardAccessStatus()
                searchFocused = model.recoveryMessage == nil
            }
            .onChange(of: displayedSnippetsSync, initial: true) { _, sync in
                model.recordDisplayedPaletteSnippets(
                    sync.isSnippets ? sync.snippets : [],
                    selectedID: sync.isSnippets ? sync.selectedID : nil
                )
            }
            .onChange(of: model.paletteOpenCount) { _, _ in
                model.refreshClipboardAccessStatus()
                searchFocused = model.recoveryMessage == nil
            }
            .onChange(of: model.visibleItems.map(\.id)) { _, _ in
                model.reconcilePaletteSelectionToVisible()
            }
            .onChange(of: showActions) { _, open in model.palettePopoverActive = open }
            .onChange(of: model.editorInvalidationGeneration) { _, _ in
                annotateTarget = nil
                snippetEditorTarget = nil
                deleteSnippetTarget = nil
                showActions = false
                model.palettePopoverActive = false
            }
            .onChange(of: model.recoveryMessage) { _, message in
                if message != nil {
                    createStack = false; combineTarget = nil; orderSelection = false; export = false; showActions = false; deleteItems = []; copyAndDeleteApproval = nil; unpinItem = nil
                    annotateTarget = nil; snippetEditorTarget = nil; deleteSnippetTarget = nil
                    model.pendingRemoveLastCaptureApproval = nil
                    model.palettePopoverActive = false
                    model.palettePreviewVisible = false
                    searchFocused = false
                    gridFocused = false
                }
            }
            .onChange(of: model.selectedIDs) { old, new in
                let added = model.visibleItems.filter { new.contains($0.id) && !old.contains($0.id) && !model.selectionOrder.contains($0.id) }.map(\.id)
                model.selectionOrder = model.selectionOrder.filter { new.contains($0) } + added
                // Only native SwiftUI List mutates `selectedIDs` directly without calling `selectCard`
                // or `toggleFocusedCardSelection`; in card grid mode, preserve the focused grid cursor
                // across Space deselection.
                if presentation == .list {
                    if let newest = added.last {
                        model.syncSelectionCursor(newest)
                    } else if let current = model.selectionCursorID, !new.contains(current) {
                        model.syncSelectionCursor(model.selectedItems.last?.id)
                    } else if model.selectionCursorID == nil {
                        model.syncSelectionCursor(model.selectedItems.last?.id)
                    }
                }
            }
            .onChange(of: model.selectedItems.first?.id, initial: true) { _, id in
                if let id {
                    if model.palettePreviewVisible, id != model.previewTargetID { model.loadPreview(id) }
                } else {
                    model.clearPreviewIfNoSelection()
                }
            }
            .onExitCommand {
                if showActions { showActions = false; return }
                model.cancelPendingClipboardAction(); model.cancelQueue(); model.onDismissPalette?()
            }
            .modifier(paletteSheetsAndAlerts)
            .sheet(isPresented: $createSmartCollection) { SmartCollectionSheet(model: model) }
            .sheet(isPresented: $manageTransformChains) { TransformChainSheet(model: model) }
    }

    private var paletteContainer: some View {
        Group {
            if model.isHardRecovery {
                VStack(spacing: 0) {
                    ScrollView { RecoveryView(model: model).frame(maxWidth: .infinity, alignment: .leading) }
                    Divider().opacity(0.6)
                    HStack { closeButton; Spacer() }.padding(.leading, 16).padding(.trailing, 12).frame(minHeight: 44)
                }
                .frame(minWidth: 420, minHeight: 300)
                .background(WinnelStyle.panelSurface(for: scheme).opacity(0.95))
            } else if model.isLibraryLocked {
                LockedLibraryView(model: model)
                    .frame(minWidth: 420, minHeight: 300)
                    .background(WinnelStyle.panelSurface(for: scheme).opacity(0.95))
            } else {
                unlockedPaletteContainer
            }
        }
    }

    private var unlockedPaletteContainer: some View {
        VStack(spacing: 0) {
            searchBar
            collectionPillBar
            if model.libraryScope == .snippets {
                SnippetFolderPillBar(folders: model.availableSnippetFolders, selectedFolder: $model.snippetFolderFilter)
            } else {
                ActiveFilterChipsBar(
                    kindFilter: $model.kindFilter,
                    sourceAppFilter: $model.sourceAppFilter,
                    tagFilter: $model.tagFilter,
                    availableSourceApps: model.availableSourceApps
                )
            }
            Divider().opacity(0.6)
            if model.editsLocked && model.recoveryMessage != nil {
                ScrollView { RecoveryView(model: model).frame(maxWidth: .infinity, alignment: .leading) }
                Divider().opacity(0.6)
                HStack { closeButton; Spacer() }.padding(.leading, 16).padding(.trailing, 12).frame(minHeight: 44)
            } else {
                if model.recoveryMessage != nil { RecoveryView(model: model, isPrimarySurface: false).frame(maxWidth: .infinity, alignment: .leading); Divider() }
                if model.clipboardAccessStatus != .allowed { ClipboardAccessView(model: model, compact: true).padding(14); Divider() }
                HStack(spacing: 0) {
                    resultsArea.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if model.palettePreviewVisible && model.libraryScope != .snippets {
                        Divider().opacity(0.6)
                        detail.frame(minWidth: 230, idealWidth: 280, maxWidth: 320)
                    }
                }
                Divider().opacity(0.6)
                footer
                if model.queue != nil { Divider().opacity(0.6); QueueStatusView(model: model).padding(.horizontal, 16).padding(.vertical, 10) }
            }
        }
        .frame(minWidth: 420, minHeight: 300)
        .background(WinnelStyle.panelSurface(for: scheme).opacity(0.95))
        .tint(WinnelStyle.accent)
        .background(shortcutButtons)
    }

    private var paletteSheetsAndAlerts: some ViewModifier {
        PaletteSheetsModifier(
            model: model,
            createStack: $createStack,
            combineTarget: $combineTarget,
            orderSelection: $orderSelection,
            export: $export,
            annotateTarget: $annotateTarget,
            snippetEditorTarget: $snippetEditorTarget,
            deleteSnippetTarget: $deleteSnippetTarget,
            deleteItems: $deleteItems,
            copyAndDeleteApproval: $copyAndDeleteApproval,
            unpinItem: $unpinItem
        )
    }

    private var activeStackID: UUID? {
        if case .stack(let id) = model.libraryScope { return id }
        return nil
    }
    private var visibleSelectedItems: [ClipboardItem] {
        let visibleIDs = Set(model.visibleItems.map(\.id))
        return model.selectedItems.filter { visibleIDs.contains($0.id) }
    }
    private var hasModalSheetOpen: Bool {
        createStack || combineTarget != nil || orderSelection || export || !deleteItems.isEmpty || copyAndDeleteApproval != nil || model.pendingRemoveLastCaptureApproval != nil || unpinItem != nil || annotateTarget != nil || snippetEditorTarget != nil || deleteSnippetTarget != nil || model.pendingSnippetPrompt?.surface == .palette
    }
    private var canRunPaletteCommand: Bool {
        !isComposingText && !showActions && !model.editsLocked && !hasModalSheetOpen
    }

    // MARK: Header & Collection Pill Bar

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(model.libraryScope == .snippets ? String(localized: "Search snippets", bundle: L10n.bundle) : String(localized: "Search history, #tag, or app:", bundle: L10n.bundle), text: $model.searchQuery)
                .textFieldStyle(.plain).font(.system(size: 16)).focused($searchFocused)
                .onSubmit { submit() }
                .onKeyPress(.downArrow) {
                    guard !isComposingText, !showActions else { return .ignored }
                    let step = ((presentation == .cards || model.libraryScope == .snippets) && model.searchQuery.isEmpty) ? gridColumns : 1
                    model.moveVisibleSelection(by: step)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    guard !isComposingText, !showActions else { return .ignored }
                    let step = ((presentation == .cards || model.libraryScope == .snippets) && model.searchQuery.isEmpty) ? -gridColumns : -1
                    model.moveVisibleSelection(by: step)
                    return .handled
                }
                .onKeyPress(.rightArrow) {
                    guard !isComposingText, !showActions, model.searchQuery.isEmpty, (presentation == .cards || model.libraryScope == .snippets) else { return .ignored }
                    model.moveVisibleSelection(by: 1)
                    return .handled
                }
                .onKeyPress(.leftArrow) {
                    guard !isComposingText, !showActions, model.searchQuery.isEmpty, (presentation == .cards || model.libraryScope == .snippets) else { return .ignored }
                    model.moveVisibleSelection(by: -1)
                    return .handled
                }
                .accessibilityLabel(String(localized: "Search clipboard library", bundle: L10n.bundle))
                .accessibilityHint(String(localized: "Arrow keys choose a result. Return uses the selected item.", bundle: L10n.bundle))
            if !model.searchQuery.isEmpty {
                Button { model.searchQuery = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).accessibilityLabel(String(localized: "Clear search", bundle: L10n.bundle))
            }
            if model.ignoreNextCopyActive {
                Button { model.cancelIgnoreNextCopy() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "eye.slash.fill").font(.system(size: 10.5, weight: .semibold)).accessibilityHidden(true)
                        Text(String(localized: "Ignoring next", bundle: L10n.bundle)).font(.system(size: 11, weight: .semibold))
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).accessibilityHidden(true)
                    }
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8).frame(height: 26)
                    .background(Color.orange.opacity(0.16), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Ignoring your next copy. Click to cancel.", bundle: L10n.bundle))
                .accessibilityLabel(String(localized: "Ignoring next copy. Activate to cancel.", bundle: L10n.bundle))
            }
            if model.libraryScope != .snippets {
                FilterMenusBar(
                    kindFilter: $model.kindFilter,
                    sourceAppFilter: $model.sourceAppFilter,
                    tagFilter: $model.tagFilter,
                    availableSourceApps: model.availableSourceApps,
                    availableTags: model.availableTags
                )
                presentationToggle
            }
            captureMenu
            Button { model.onShowLibrary?() } label: {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 12.5, weight: .medium))
                    .frame(width: 28, height: 28)
                    .background(WinnelStyle.inactivePill(for: scheme), in: Circle())
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .help(String(localized: "Open full library", bundle: L10n.bundle))
            .accessibilityLabel(String(localized: "Open full library", bundle: L10n.bundle))
        }
        .padding(.leading, 18).padding(.trailing, 14).frame(height: 52)
    }

    private var presentationToggle: some View {
        Button {
            let next: PalettePresentation = presentation == .cards ? .list : .cards
            model.updateSettings { $0.palettePresentation = next }
        } label: {
            Image(systemName: presentation == .cards ? "list.bullet" : "rectangle.grid.2x2")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(WinnelStyle.inactivePill(for: scheme), in: Circle())
        }
        .buttonStyle(.plain)
        .help(presentation == .cards ? String(localized: "Switch to list view", bundle: L10n.bundle) : String(localized: "Switch to card grid", bundle: L10n.bundle))
        .accessibilityLabel(presentation == .cards ? String(localized: "Switch to list view", bundle: L10n.bundle) : String(localized: "Switch to card grid", bundle: L10n.bundle))
        .accessibilityValue(presentation.label)
    }

    /// Capture state stays always visible as a pill; its menu sits beside it.
    private var captureMenu: some View {
        HStack(spacing: 4) {
            HStack(spacing: 5) {
                CaptureStatusIndicator(captureState: model.captureState)
                Text(model.captureState.label).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 9).frame(height: 26)
            .background(WinnelStyle.inactivePill(for: scheme), in: Capsule())
            .accessibilityElement(children: .combine)
            Menu {
                Text(model.captureState.label)
                Divider()
                if model.lifecycleSuspended { Button(String(localized: "Resume after lock or sleep", bundle: L10n.bundle)) { model.endSuspensionFromUser() } }
                if !model.state.settings.captureEnabled { Button(String(localized: "Turn on capture", bundle: L10n.bundle)) { model.enableCapture() } }
                else if model.lifecycleSuspended { EmptyView() }
                else if model.captureState == .paused { Button(String(localized: "Resume capture", bundle: L10n.bundle)) { model.resumeCaptureFromUser() } }
                else {
                    Button(String(localized: "Pause for 15 minutes", bundle: L10n.bundle)) { model.pause(until: Date().addingTimeInterval(900)) }
                    Button(String(localized: "Pause for 1 hour", bundle: L10n.bundle)) { model.pause(until: Date().addingTimeInterval(3600)) }
                    Button(String(localized: "Pause until I resume", bundle: L10n.bundle)) { model.pause(until: nil) }
                    Divider()
                    Button(model.ignoreNextCopyActive ? String(localized: "Cancel Ignore Next Copy", bundle: L10n.bundle) : String(localized: "Ignore Next Copy (60s)", bundle: L10n.bundle)) {
                        model.toggleIgnoreNextCopy()
                    }
                    Button(String(localized: "Remove Last Capture", bundle: L10n.bundle)) {
                        _ = model.removeLastCapture()
                    }
                    .disabled(model.lastCapturedItem == nil)
                }
                Divider()
                Button(String(localized: "Saved stacks", bundle: L10n.bundle)) { model.onShowLibrary?() }
                Button(String(localized: "Settings", bundle: L10n.bundle)) { model.onShowSettings?() }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: 26, height: 26).background(WinnelStyle.inactivePill(for: scheme), in: Circle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .tint(.secondary)
            .accessibilityLabel(String(localized: "Capture, library and settings", bundle: L10n.bundle))
        }
    }

    private var collectionPillBar: some View {
        let pinnedCount = model.indexCache.pinnedSorted.count
        let recentCount = model.indexCache.recentSorted.count
        let allCount = model.indexCache.allSorted.count
        let snippetsCount = model.state.effectiveSnippets.count
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                CollectionPillButton(title: "", count: pinnedCount > 0 ? pinnedCount : nil, symbol: "star.fill", isSelected: model.libraryScope == .pinned) {
                    model.libraryScope = .pinned
                }
                .help(String(localized: "Pinned items", bundle: L10n.bundle))
                .accessibilityLabel(String(localized: "Pinned, \(pinnedCount) items", bundle: L10n.bundle))

                CollectionPillButton(title: String(localized: "History", bundle: L10n.bundle), count: recentCount, isSelected: model.libraryScope == .recent) {
                    model.libraryScope = .recent
                }
                CollectionPillButton(title: String(localized: "All", bundle: L10n.bundle), count: allCount, isSelected: model.libraryScope == .all) {
                    model.libraryScope = .all
                }
                CollectionPillButton(title: String(localized: "Snippets", bundle: L10n.bundle), count: snippetsCount > 0 ? snippetsCount : nil, symbol: "doc.text", isSelected: model.libraryScope == .snippets) {
                    model.libraryScope = .snippets
                }
                ForEach(model.state.stacks) { stack in
                    CollectionPillButton(
                        title: stack.name,
                        count: stack.memberships.count,
                        dotColor: stack.tint,
                        isSelected: model.libraryScope == .stack(stack.id)
                    ) {
                        model.libraryScope = .stack(stack.id)
                    }
                    .onDrop(of: ExternalDropPayloadLoader.acceptedDropTypes, isTargeted: nil) { providers in
                        model.handleStackDropProviders(providers, intoStackID: stack.id)
                    }
                }
                if model.isStackDropLoading {
                    Button(String(localized: "Cancel Drop", bundle: L10n.bundle)) {
                        model.cancelStackDropLoads()
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                }
                ForEach(model.state.effectiveSmartCollections) { collection in
                    CollectionPillButton(
                        title: collection.name,
                        count: model.smartCollectionCounts[collection.id],
                        symbol: "line.3.horizontal.decrease.circle",
                        isSelected: model.libraryScope == .smartCollection(collection.id)
                    ) {
                        model.libraryScope = .smartCollection(collection.id)
                    }
                    .contextMenu {
                        Button(String(localized: "Delete Smart Collection", bundle: L10n.bundle), role: .destructive) {
                            model.deleteSmartCollection(collection.id)
                        }
                    }
                }
                Menu {
                    Button(String(localized: "New Saved Stack…", bundle: L10n.bundle)) { createStack = true }
                    Button(String(localized: "New Snippet…", bundle: L10n.bundle)) { snippetEditorTarget = .create }
                    Button(String(localized: "New Smart Collection…", bundle: L10n.bundle)) { createSmartCollection = true }
                    Divider()
                    Button(String(localized: "Manage Transform Chains…", bundle: L10n.bundle)) { manageTransformChains = true }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(WinnelStyle.inactivePill(for: scheme), in: Circle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .tint(.secondary)
                .help(String(localized: "Create a saved stack or snippet", bundle: L10n.bundle))
                .accessibilityLabel(String(localized: "New stack or snippet", bundle: L10n.bundle))
            }
            .padding(.horizontal, 16)
        }
        .frame(height: 40)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Collections and saved stacks", bundle: L10n.bundle))
    }

    private var allScopes: [LibraryScope] {
        [.pinned, .recent, .all, .snippets]
            + model.state.stacks.map { .stack($0.id) }
            + model.state.effectiveSmartCollections.map { .smartCollection($0.id) }
    }
    private func cycleScope(by delta: Int) {
        let scopes = allScopes
        guard !scopes.isEmpty else { return }
        let idx = scopes.firstIndex(of: model.libraryScope) ?? 0
        let next = (idx + delta + scopes.count) % scopes.count
        model.libraryScope = scopes[next]
    }

    // MARK: Results (Cards Grid & Compact List)

    private struct DaySection: Identifiable { let title: String; let items: [ClipboardItem]; var id: String { title } }
    private var sections: [DaySection] {
        let hasQuery = model.hasActivePaletteSearchQuery
        if case .stack = model.libraryScope {
            return model.visibleItems.isEmpty ? [] : [DaySection(title: String(localized: "Stack order", bundle: L10n.bundle), items: model.visibleItems)]
        }
        if hasQuery {
            return model.visibleItems.isEmpty ? [] : [DaySection(title: String(localized: "Top matches", bundle: L10n.bundle), items: model.visibleItems)]
        }
        let calendar = Calendar.current
        var today: [ClipboardItem] = [], yesterday: [ClipboardItem] = [], earlier: [ClipboardItem] = []
        for item in model.visibleItems {
            if calendar.isDateInToday(item.copiedAt) || item.copiedAt > Date() { today.append(item) }
            else if calendar.isDateInYesterday(item.copiedAt) { yesterday.append(item) }
            else { earlier.append(item) }
        }
        return [DaySection(title: String(localized: "Today", bundle: L10n.bundle), items: today), DaySection(title: String(localized: "Yesterday", bundle: L10n.bundle), items: yesterday), DaySection(title: String(localized: "Earlier", bundle: L10n.bundle), items: earlier)].filter { !$0.items.isEmpty }
    }

    @ViewBuilder private var resultsArea: some View {
        let displayedForShortcuts: [ClipboardItem] = {
            guard model.libraryScope != .snippets, !model.visibleItems.isEmpty else { return [] }
            return presentation == .cards ? model.visibleItems : sections.flatMap(\.items)
        }()
        Group {
            if model.libraryScope == .snippets {
                snippetsArea
            } else if model.visibleItems.isEmpty {
                emptyState
            } else if presentation == .cards {
                cardGrid
            } else {
                itemList
            }
        }
        .onAppear { model.recordDisplayedPaletteItems(displayedForShortcuts) }
        .onChange(of: displayedForShortcuts.prefix(9).map(\.id)) { _, _ in
            model.recordDisplayedPaletteItems(displayedForShortcuts)
        }
    }

    @ViewBuilder private var snippetsArea: some View {
        let snippets = model.visibleSnippets
        if snippets.isEmpty {
            VStack {
                EmptyLibraryView(
                    title: model.searchQuery.isEmpty ? String(localized: "No snippets yet", bundle: L10n.bundle) : String(localized: "No matching snippets", bundle: L10n.bundle),
                    description: model.searchQuery.isEmpty
                        ? String(localized: "Save reusable local templates with {{date}}, {{time}}, {{datetime}} or {{clipboard}}. Snippets only expand when you explicitly copy them.", bundle: L10n.bundle)
                        : String(localized: "Try another title or body word.", bundle: L10n.bundle),
                    symbol: model.searchQuery.isEmpty ? "doc.text" : "magnifyingglass"
                )
                if model.searchQuery.isEmpty {
                    Button(String(localized: "New Snippet…", bundle: L10n.bundle)) {
                        snippetEditorTarget = .create
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.bottom, 22)
                }
            }
        } else {
            GeometryReader { geo in
                let cols = max(1, Int((geo.size.width - 28 + 12) / (196 + 12)))
                let gridItems = Array(repeating: GridItem(.flexible(), spacing: 12), count: cols)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: gridItems, spacing: 12) {
                            ForEach(Array(snippets.enumerated()), id: \.element.id) { index, snippet in
                                SnippetCardView(
                                    snippet: snippet,
                                    query: model.searchQuery,
                                    isSelected: model.selectedSnippetID == snippet.id,
                                    isRecentlyCopied: model.lastCopiedSnippetID == snippet.id,
                                    shortcutNumber: index < 9 ? index + 1 : nil,
                                    textScale: textScale,
                                    height: 132,
                                    onSelect: {
                                        model.selectedSnippetID = snippet.id
                                        gridFocused = true
                                    },
                                    onCopy: { model.copySnippet(snippet, surface: .palette) },
                                    onEdit: { snippetEditorTarget = .edit(snippet.id) },
                                    onDelete: { deleteSnippetTarget = snippet }
                                )
                                .id(snippet.id)
                            }
                        }
                        .padding(14)
                    }
                    .focusable()
                    .focused($gridFocused)
                    .focusEffectDisabled()
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(gridFocused ? WinnelStyle.accent.opacity(0.6) : Color.clear, lineWidth: 2)
                            .padding(3)
                            .allowsHitTesting(false)
                    )
                    .onKeyPress(.leftArrow) {
                        guard canRunPaletteCommand else { return .ignored }
                        model.moveVisibleSelection(by: -1); return .handled
                    }
                    .onKeyPress(.rightArrow) {
                        guard canRunPaletteCommand else { return .ignored }
                        model.moveVisibleSelection(by: 1); return .handled
                    }
                    .onKeyPress(.upArrow) {
                        guard canRunPaletteCommand else { return .ignored }
                        model.moveVisibleSelection(by: -gridColumns); return .handled
                    }
                    .onKeyPress(.downArrow) {
                        guard canRunPaletteCommand else { return .ignored }
                        model.moveVisibleSelection(by: gridColumns); return .handled
                    }
                    .onKeyPress(.return) {
                        guard canRunPaletteCommand else { return .ignored }
                        primaryAction(); return .handled
                    }
                    .onAppear { gridColumns = cols }
                    .onChange(of: cols) { _, newCols in gridColumns = newCols }
                    .onChange(of: model.selectedSnippetID) { _, id in
                        if let id {
                            if reduceMotion { proxy.scrollTo(id) }
                            else { withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(id) } }
                        }
                    }
                }
            }
            .accessibilityLabel(String(localized: "Saved local snippets", bundle: L10n.bundle))
        }
    }

    @ViewBuilder private var emptyState: some View {
        let hasQuery = model.hasActivePaletteSearchQuery
        if hasQuery && !model.paletteSearchComplete {
            EmptyLibraryView(
                title: String(localized: "Searching encrypted items…", bundle: L10n.bundle),
                description: String(localized: "Checking longer saved items in memory.", bundle: L10n.bundle),
                symbol: "magnifyingglass"
            )
        } else if model.kindFilter != nil || model.sourceAppFilter != nil || model.tagFilter != nil {
            let filterTitle: String = {
                if let tag = model.tagFilter { return String(localized: "No items tagged #\(tag)", bundle: L10n.bundle) }
                if let kind = model.kindFilter { return String(localized: "No \(kind.label.lowercased()) items", bundle: L10n.bundle) }
                return String(localized: "No matching items", bundle: L10n.bundle)
            }()
            let filterSymbol = model.tagFilter != nil ? "tag" : (model.kindFilter?.symbol ?? "line.3.horizontal.decrease.circle")
            VStack {
                EmptyLibraryView(
                    title: filterTitle,
                    description: String(localized: "No items match the active filters in this view. Clear filters to see everything again.", bundle: L10n.bundle),
                    symbol: filterSymbol
                )
                HStack(spacing: 10) {
                    if hasQuery && model.paletteSearchComplete && model.libraryScope != .all && model.paletteAllScopeMatchCount > 0 {
                        Button(String(localized: "Search All Items (\(model.paletteAllScopeMatchCount))", bundle: L10n.bundle)) {
                            model.libraryScope = .all
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button(String(localized: "Clear filters", bundle: L10n.bundle)) {
                        model.kindFilter = nil
                        model.sourceAppFilter = nil
                        model.tagFilter = nil
                    }
                }.padding(.bottom, 22)
            }
        } else {
            let allMatches = (hasQuery && model.paletteSearchComplete && model.libraryScope != .all) ? model.paletteAllScopeMatchCount : 0
            let emptyTitle = !hasQuery
                ? (model.libraryScope == .pinned ? String(localized: "No pins yet", bundle: L10n.bundle) : String(localized: "A little room for what you copy", bundle: L10n.bundle))
                : String(localized: "No matches", bundle: L10n.bundle)
            let emptyDescription = !hasQuery
                ? (model.libraryScope == .pinned ? String(localized: "Pin an item to keep it beyond recent retention. Your pins appear here.", bundle: L10n.bundle) : String(localized: "Enable capture in Settings, then copy something. Saved stacks stay until you remove them.", bundle: L10n.bundle))
                : String(localized: "Try a word, #tag, app:Name, type:link or stack:Name.", bundle: L10n.bundle)
            VStack {
                EmptyLibraryView(
                    title: emptyTitle,
                    description: emptyDescription,
                    symbol: !hasQuery ? "clipboard" : "magnifyingglass"
                )
                if allMatches > 0 {
                    Button(String(localized: "Search All Items (\(allMatches))", bundle: L10n.bundle)) {
                        model.libraryScope = .all
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.bottom, 22)
                }
            }
        }
    }

    private var cardGrid: some View {
        let items = model.visibleItems
        let selected = visibleSelectedItems
        let multi = selected.count > 1
        let order = multi ? Dictionary(uniqueKeysWithValues: selected.enumerated().map { ($1.id, $0 + 1) }) : [:]
        let isStack = activeStackID != nil
        let canLoadThumbnails = !model.isLifecycleSuspended && !model.editsLocked
        return GeometryReader { geo in
            let cols = max(1, Int((geo.size.width - 28 + 12) / (196 + 12)))
            let gridItems = Array(repeating: GridItem(.flexible(), spacing: 12), count: cols)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: gridItems, spacing: 12) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            paletteCard(item: item, index: index, order: order, isStack: isStack, canLoadThumbnails: canLoadThumbnails)
                        }
                    }
                    .padding(14)
                }
                .focusable()
                .focused($gridFocused)
                .focusEffectDisabled()
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(gridFocused ? WinnelStyle.accent.opacity(0.6) : Color.clear, lineWidth: 2)
                        .padding(3)
                        .allowsHitTesting(false)
                )
                .onKeyPress { press in
                    handleCardGridKeyPress(press)
                }
                .onAppear {
                    gridColumns = cols
                }
                .onChange(of: cols) { _, newCols in gridColumns = newCols }
                .onChange(of: model.selectionCursorID ?? visibleSelectedItems.first?.id) { _, id in
                    if let id {
                        if reduceMotion { proxy.scrollTo(id) }
                        else { withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(id) } }
                    }
                }
            }
        }
        .accessibilityLabel(String(localized: "Clipboard cards. Command-click to select several.", bundle: L10n.bundle))
    }

    private func handleCardGridKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard canRunPaletteCommand else { return .ignored }
        let extend = press.modifiers.contains(.shift)
        switch press.key {
        case .leftArrow:
            model.moveVisibleSelection(by: -1, extend: extend); return .handled
        case .rightArrow:
            model.moveVisibleSelection(by: 1, extend: extend); return .handled
        case .upArrow:
            model.moveVisibleSelection(by: -gridColumns, extend: extend); return .handled
        case .downArrow:
            model.moveVisibleSelection(by: gridColumns, extend: extend); return .handled
        case .space:
            model.toggleFocusedCardSelection(); return .handled
        case .home:
            model.jumpVisibleSelection(toEnd: false, extend: extend); return .handled
        case .end:
            model.jumpVisibleSelection(toEnd: true, extend: extend); return .handled
        case .return:
            guard !visibleSelectedItems.isEmpty else { return .ignored }
            primaryAction(); return .handled
        default:
            if press.modifiers == .command, press.characters.lowercased() == "c", !visibleSelectedItems.isEmpty {
                model.copySelected(); return .handled
            }
            return .ignored
        }
    }

    private var itemList: some View {
        let selected = visibleSelectedItems
        let multi = selected.count > 1
        let order = multi ? Dictionary(uniqueKeysWithValues: selected.enumerated().map { ($1.id, $0 + 1) }) : [:]
        let flatSections = sections
        var shortcutByID: [UUID: Int] = [:]
        for (idx, item) in flatSections.flatMap(\.items).prefix(9).enumerated() {
            shortcutByID[item.id] = idx + 1
        }
        return ScrollViewReader { proxy in
            List(selection: $model.selectedIDs) {
                ForEach(flatSections) { section in
                    Section {
                        ForEach(section.items) { item in
                            ItemRow(
                                item: item,
                                query: model.searchQuery,
                                isSelected: model.selectedIDs.contains(item.id),
                                order: order[item.id],
                                shortcutNumber: shortcutByID[item.id],
                                textScale: textScale,
                                thumbnail: model.cardThumbnails[item.id],
                                matchedInOCR: model.paletteOCRMatchedIDs.contains(item.id)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { activateCard(item.id) }
                            .draggable(model.dragPayload(for: item))
                            .tag(item.id).id(item.id).listRowSeparator(.hidden)
                            .onAppear { if item.kind == .image { model.requestCardThumbnail(item.id) } }
                            .contextMenu {
                                Button(model.willAutomaticallyCopyAsPlainText(item) ? String(localized: "Copy as Plain Text", bundle: L10n.bundle) : String(localized: "Copy", bundle: L10n.bundle)) { model.copyItem(item.id) }
                                if model.willAutomaticallyCopyAsPlainText(item) {
                                    Button(String(localized: "Copy Original Format", bundle: L10n.bundle)) { model.copyItem(item.id, asPlainText: false) }
                                }
                                Button(String(localized: "Copy & Pin", bundle: L10n.bundle)) { model.copyAndPinItem(item.id) }
                                Button(String(localized: "Copy & Delete", bundle: L10n.bundle)) { requestCopyAndDelete(item) }
                                if model.canCopyPlainText(item) {
                                    if !model.willAutomaticallyCopyAsPlainText(item) {
                                        Button(String(localized: "Copy as Plain Text", bundle: L10n.bundle)) { model.copyItem(item.id, asPlainText: true) }
                                    }
                                    if model.canCopyAsCodeBlock(item) {
                                        Button(String(localized: "Copy as Code Block", bundle: L10n.bundle)) { model.copyAsCodeBlock(item.id) }
                                    }
                                    Menu(String(localized: "Copy Transformed", bundle: L10n.bundle)) {
                                        GroupedTransformMenuItems { transform in model.copyItem(item.id, transform: transform) }
                                    }
                                }
                                Button(String(localized: "Preview", bundle: L10n.bundle)) {
                                    selectCard(item.id, extend: false)
                                    model.palettePreviewVisible = true
                                    model.loadPreview(item.id)
                                }
                                Divider()
                                Button(String(localized: "Edit Note & Tags…", bundle: L10n.bundle)) { annotateTarget = ItemSheetTarget(id: item.id) }
                                Button(item.isPinned ? String(localized: "Unpin", bundle: L10n.bundle) : String(localized: "Pin", bundle: L10n.bundle)) { togglePin(item) }
                                if model.effectiveDropShelfEnabled {
                                    Button(String(localized: "Add to Drop Shelf", bundle: L10n.bundle)) { model.stageLibraryItemsToDropShelf([item.id]) }
                                }
                                if !model.state.stacks.isEmpty {
                                    Menu(String(localized: "Add to Stack", bundle: L10n.bundle)) {
                                        ForEach(model.state.stacks) { stack in
                                            Button(stack.name) { model.addItems([item.id], toStack: stack.id) }
                                        }
                                    }
                                }
                                Divider()
                                Button(String(localized: "Delete everywhere…", bundle: L10n.bundle), role: .destructive) { deleteItems = [item] }
                            }
                        }
                    } header: {
                        Text(section.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.plain).scrollContentBackground(.hidden).padding(.horizontal, 6)
            .accessibilityLabel(String(localized: "Clipboard items. Hold Command to select several.", bundle: L10n.bundle))
            .onChange(of: visibleSelectedItems.first?.id) { _, id in
                if let id {
                    if reduceMotion { proxy.scrollTo(id) }
                    else { withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(id) } }
                }
            }
        }
    }

    private func paletteCard(item: ClipboardItem, index: Int, order: [UUID: Int], isStack: Bool, canLoadThumbnails: Bool) -> some View {
        ClipCardView(
            item: item,
            query: model.searchQuery,
            isSelected: model.selectedIDs.contains(item.id),
            isRecentlyCopied: model.lastCopiedItemID == item.id,
            selectionOrder: order[item.id],
            stackPosition: isStack ? index + 1 : nil,
            shortcutNumber: index < 9 ? index + 1 : nil,
            canLoadThumbnail: canLoadThumbnails,
            textScale: textScale,
            plainTextByDefault: model.effectivePlainTextByDefault,
            thumbnail: model.cardThumbnails[item.id],
            height: 132,
            onRequestThumbnail: { model.requestCardThumbnail(item.id) },
            onSelect: { extend in
                selectCard(item.id, extend: extend)
                gridFocused = true
            },
            onActivate: { activateCard(item.id) },
            onCopy: { model.copyItem(item.id) },
            onPreview: {
                selectCard(item.id, extend: false)
                model.palettePreviewVisible = true
                model.loadPreview(item.id)
            },
            onTogglePin: { togglePin(item) },
            onDelete: { deleteItems = [item] },
            onCopyPlainText: { model.copyItem(item.id, asPlainText: true) },
            onCopyOriginalFormat: { model.copyItem(item.id, asPlainText: false) },
            onCopyTransform: { transform in model.copyItem(item.id, transform: transform) },
            transformChains: model.state.effectiveTransformChains,
            onCopyTransformChain: { chainID in model.copyWithTransformChain(item.id, chainID: chainID) },
            matchedInOCR: model.paletteOCRMatchedIDs.contains(item.id),
            onExtractOCR: item.canRunOCR ? {
                selectCard(item.id, extend: false)
                model.palettePreviewVisible = true
                model.loadPreview(item.id)
                model.extractTextFromImage(item.id, copyToClipboard: false)
            } : nil,
            onCopyOCRText: item.canRunOCR ? { model.extractTextFromImage(item.id, copyToClipboard: true) } : nil,
            onCopyAndPin: { model.copyAndPinItem(item.id) },
            onCopyAndDelete: { requestCopyAndDelete(item) },
            onCopyAsCodeBlock: model.canCopyAsCodeBlock(item) ? { model.copyAsCodeBlock(item.id) } : nil,
            onAddToDropShelf: model.effectiveDropShelfEnabled ? { model.stageLibraryItemsToDropShelf([item.id]) } : nil,
            onEditAnnotations: { annotateTarget = ItemSheetTarget(id: item.id) },
            stacks: model.state.stacks,
            onAddToStack: { stackID in model.addItems([item.id], toStack: stackID) }
        )
        .draggable(model.dragPayload(for: item))
        .id(item.id)
    }

    private func requestCopyAndDelete(_ item: ClipboardItem) {
        if model.state.isSaved(item.id) {
            copyAndDeleteApproval = model.makeSavedDeletionApproval(for: item)
        } else {
            model.copyAndDeleteItem(item.id)
        }
    }

    private func selectCard(_ id: UUID, extend: Bool) {
        model.syncSelectionCursor(id)
        if extend {
            if model.selectedIDs.contains(id) {
                model.selectedIDs.remove(id)
                model.selectionOrder.removeAll { $0 == id }
            } else {
                model.selectedIDs.insert(id)
                if !model.selectionOrder.contains(id) { model.selectionOrder.append(id) }
            }
        } else {
            model.selectedIDs = [id]
            model.selectionOrder = [id]
        }
        if model.palettePreviewVisible, let first = model.selectedItems.first?.id {
            model.loadPreview(first)
        }
    }

    private func activateCard(_ id: UUID) {
        guard !isComposingText else { return }
        let item = model.indexCache.itemsByID[id] ?? model.state.items.first(where: { $0.id == id })
        if model.canDirectPasteItem(item) { model.pasteItem(id) } else { model.copyItem(id) }
    }

    // MARK: On-Demand Preview Inspector

    @ViewBuilder private var detail: some View {
        let selected = visibleSelectedItems
        if let item = selected.first {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(selected.count > 1 ? String(localized: "\(selected.count) selected", bundle: L10n.bundle) : item.kind.label).font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Button { togglePin(item) } label: { Image(systemName: item.isPinned ? "pin.fill" : "pin").font(.system(size: 11.5)) }
                        .buttonStyle(.borderless).accessibilityLabel(item.isPinned ? String(localized: "Unpin item", bundle: L10n.bundle) : String(localized: "Pin item", bundle: L10n.bundle))
                    Button { model.palettePreviewVisible = false } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)) }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                        .accessibilityLabel(String(localized: "Close preview", bundle: L10n.bundle))
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        PayloadPreviewView(
                            item: item,
                            payload: model.previewPayload,
                            thumbnailData: model.previewThumbnailData,
                            thumbnailImage: model.previewThumbnailImage,
                            thumbnailFinished: model.previewThumbnailFinished,
                            linkAction: model.previewLinkAction,
                            precomputedCodeHighlight: model.previewTargetID == item.id ? model.previewCodeHighlight : nil,
                            precomputedSafeHTML: model.previewTargetID == item.id ? model.previewSafeHTML : nil,
                            textScale: textScale,
                            recognizedOCRText: model.previewTargetID == item.id ? (model.previewOCRText ?? model.recognizedText(for: item)) : model.recognizedText(for: item),
                            isExtractingOCR: model.ocrExtractingItemID == item.id,
                            onExtractOCR: item.canRunOCR ? { model.extractTextFromImage(item.id, copyToClipboard: false) } : nil,
                            onCopyOCRText: item.canRunOCR ? { model.extractTextFromImage(item.id, copyToClipboard: true) } : nil,
                            onSaveOCRAsClip: item.canRunOCR ? { _ in model.saveExtractedOCRTextFromImage(item.id) } : nil,
                            onCopyColorFormat: { format in model.copyColorFormat(item.id, format: format) },
                            onCopyAsCodeBlock: model.canCopyAsCodeBlock(item) ? { model.copyAsCodeBlock(item.id) } : nil,
                            onOpenLink: { model.openLinkItem(item.id) }
                        )
                    }.font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }
                .background(WinnelStyle.cardSurface(for: scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(WinnelStyle.cardBorder(for: scheme), lineWidth: 0.75))

                if model.canCopyPlainText(item) {
                    HStack(spacing: 6) {
                        Button { model.copyItem(item.id, asPlainText: true) } label: {
                            Text(String(localized: "Plain Text", bundle: L10n.bundle)).font(.system(size: 11.5, weight: .medium)).frame(maxWidth: .infinity)
                        }.controlSize(.small)
                        Menu {
                            GroupedTransformMenuItems { transform in
                                model.copyItem(item.id, transform: transform)
                            }
                        } label: {
                            Text(String(localized: "Transform", bundle: L10n.bundle)).font(.system(size: 11.5, weight: .medium))
                        }.controlSize(.small).fixedSize()
                    }
                }
                HStack(spacing: 6) {
                    Button { model.copyAndPinItem(item.id) } label: {
                        Label(String(localized: "Copy & Pin", bundle: L10n.bundle), systemImage: "pin")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }.controlSize(.small)
                    Button { annotateTarget = ItemSheetTarget(id: item.id) } label: {
                        Label(String(localized: "Note & Tags", bundle: L10n.bundle), systemImage: "tag")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }.controlSize(.small)
                }

                ItemMetadataView(item: item, keptLabel: keptLabel(item))
                if selected.count > 1 { Text(String(localized: "Previewing the first selected item. Review the order before combining or starting a queue.", bundle: L10n.bundle)).font(.system(size: 11)).foregroundStyle(.secondary) }
            }.padding(12)
        } else {
            EmptyLibraryView(title: String(localized: "Choose a copy", bundle: L10n.bundle), description: String(localized: "Select a card to inspect it here.", bundle: L10n.bundle), symbol: "rectangle.and.hand.point.up.left")
        }
    }

    private func keptLabel(_ item: ClipboardItem) -> String {
        if model.state.isSaved(item.id) { return String(localized: "Until you remove it", bundle: L10n.bundle) }
        if model.state.settings.retention == .ramOnly { return String(localized: "Until Winnel quits", bundle: L10n.bundle) }
        return String(localized: "Up to \(model.state.settings.retention.label), or until \(model.state.settings.recentLimit) newer copies", bundle: L10n.bundle)
    }

    // MARK: Footer & Actions

    private var footer: some View {
        let isSnippets = model.libraryScope == .snippets
        let hasSelection = isSnippets ? (model.selectedSnippet != nil) : !visibleSelectedItems.isEmpty
        return HStack(spacing: 8) {
            closeButton
            Text(footerText).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).help(footerText)
                .accessibilityLabel(String(localized: "Status: \(footerText)", bundle: L10n.bundle))
            if let dropFeedback = model.stackDropFeedback, !dropFeedback.isEmpty {
                Button {
                    model.clearStackDropFeedback()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Dismiss notice", bundle: L10n.bundle))
                .accessibilityLabel(String(localized: "Dismiss stack drop notice", bundle: L10n.bundle))
            }
            Spacer(minLength: 8)
            if isSnippets {
                footerButton(String(localized: "New Snippet", bundle: L10n.bundle), key: "") {
                    snippetEditorTarget = .create
                }
            } else {
                footerButton(String(localized: "Preview", bundle: L10n.bundle), key: "⌘Y") {
                    model.reconcilePaletteSelectionToVisible()
                    guard !visibleSelectedItems.isEmpty else { return }
                    model.palettePreviewVisible.toggle()
                }
                .disabled(!hasSelection)
                .accessibilityValue(model.palettePreviewVisible ? String(localized: "Shown", bundle: L10n.bundle) : String(localized: "Hidden", bundle: L10n.bundle))
            }
            footerButton(String(localized: "Actions", bundle: L10n.bundle), key: "⌘K") {
                if !isSnippets {
                    model.reconcilePaletteSelectionToVisible()
                    guard !visibleSelectedItems.isEmpty else { return }
                }
                showActions = true
            }
                .disabled(!isSnippets && !hasSelection)
                .popover(isPresented: $showActions, arrowEdge: .top) { PaletteActionsList(actions: actions) { run($0) } }
            Button { primaryAction() } label: {
                HStack(spacing: 6) {
                    Text(primaryTitle)
                    Text(verbatim: "↩").foregroundStyle(.white.opacity(0.75)).accessibilityHidden(true)
                }.font(.system(size: 12, weight: .semibold)).padding(.horizontal, 4)
            }
            .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).controlSize(.regular)
            .disabled(!hasSelection)
            .accessibilityLabel(primaryTitle)
        }
        .padding(.leading, 16).padding(.trailing, 12).frame(minHeight: 44)
    }

    private var closeButton: some View {
        Button { model.cancelPendingClipboardAction(); model.onDismissPalette?() } label: {
            Text(String(localized: "Close", bundle: L10n.bundle)).font(.system(size: 12, weight: .medium)).padding(.horizontal, 2)
        }.controlSize(.regular).accessibilityLabel(String(localized: "Close Winnel", bundle: L10n.bundle))
    }

    private func footerButton(_ title: String, key: String, accessibility: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(verbatim: key).font(.system(size: 10.5)).foregroundStyle(.secondary).accessibilityHidden(true)
            }.padding(.horizontal, 2)
        }.controlSize(.regular).accessibilityLabel(accessibility ?? title)
    }

    private var footerText: String {
        if let dropFeedback = model.stackDropFeedback, !dropFeedback.isEmpty { return dropFeedback }
        if visibleSelectedItems.count > 1 { return String(localized: "\(visibleSelectedItems.count) selected", bundle: L10n.bundle) }
        if !model.status.isEmpty { return model.status }
        return String(localized: "Recent copies kept for \(model.state.settings.retention.label)", bundle: L10n.bundle)
    }

    private var primaryTitle: String {
        if model.libraryScope == .snippets { return String(localized: "Copy Snippet", bundle: L10n.bundle) }
        if visibleSelectedItems.count > 1 { return String(localized: "Start Queue", bundle: L10n.bundle) }
        let selected = visibleSelectedItems.first
        let plainDefault = selected.map { model.willAutomaticallyCopyAsPlainText($0) } ?? false
        if model.canDirectPasteItem(selected), let appName = model.activePasteTargetName {
            return plainDefault
                ? String(localized: "Paste Plain Text into \(appName)", bundle: L10n.bundle)
                : String(localized: "Paste into \(appName)", bundle: L10n.bundle)
        }
        return plainDefault ? String(localized: "Copy Plain Text", bundle: L10n.bundle) : String(localized: "Copy", bundle: L10n.bundle)
    }

    private func primaryAction() {
        guard canRunPaletteCommand else { return }
        if model.libraryScope == .snippets {
            model.invokePrimaryPaletteAction()
            return
        }
        model.reconcilePaletteSelectionToVisible()
        let items = visibleSelectedItems
        if items.isEmpty {
            if model.isAutoSelectPending, !model.visibleItems.isEmpty {
                model.invokePrimaryPaletteAction()
            }
            return
        }
        if items.count > 1 { model.startQueue(mode: .copy) } else { defaultAction() }
    }

    private func submit() {
        if model.libraryScope == .snippets {
            primaryAction()
        } else if !visibleSelectedItems.isEmpty || (model.isAutoSelectPending && !model.visibleItems.isEmpty) {
            primaryAction()
        }
    }

    private var actions: [PaletteAction] {
        if model.libraryScope == .snippets {
            var list: [PaletteAction] = []
            if let snippet = model.selectedSnippet {
                list.append(.init(id: "copy-snippet", title: String(localized: "Copy Snippet", bundle: L10n.bundle), symbol: "doc.on.doc", shortcut: "↩") { model.copySnippet(snippet) })
                list.append(.init(id: "edit-snippet", title: String(localized: "Edit Snippet…", bundle: L10n.bundle), symbol: "pencil") { present { snippetEditorTarget = .edit(snippet.id) } })
                list.append(.init(id: "delete-snippet", title: String(localized: "Delete Snippet…", bundle: L10n.bundle), symbol: "trash", destructive: true) { deleteSnippetTarget = snippet })
            }
            list.append(.init(id: "new-snippet", title: String(localized: "New Snippet…", bundle: L10n.bundle), symbol: "plus") { present { snippetEditorTarget = .create } })
            return list
        }
        let items = visibleSelectedItems, single = items.count == 1
        let canCombine = Combination.canCombine(items)
        let plainDefault = single && items.first.map { model.willAutomaticallyCopyAsPlainText($0) } == true
        var list: [PaletteAction] = [
            .init(id: "copy", title: plainDefault ? String(localized: "Copy as Plain Text", bundle: L10n.bundle) : String(localized: "Copy", bundle: L10n.bundle), symbol: plainDefault ? "textformat" : "doc.on.doc", shortcut: single && !model.canDirectPasteItem(items.first) ? "↩" : "", enabled: single) { model.copySelected() },
            .init(id: "copy-and-pin", title: String(localized: "Copy & Pin", bundle: L10n.bundle), symbol: "pin.fill", enabled: single) {
                if let item = items.first { model.copyAndPinItem(item.id) }
            },
            .init(id: "copy-and-delete", title: String(localized: "Copy & Delete", bundle: L10n.bundle), symbol: "trash.slash", enabled: single) {
                if let item = items.first { requestCopyAndDelete(item) }
            },
            .init(id: "plain", title: plainDefault ? String(localized: "Copy Original Format", bundle: L10n.bundle) : String(localized: "Copy as Plain Text", bundle: L10n.bundle), symbol: plainDefault ? "doc.richtext" : "textformat", shortcut: "⇧↩", enabled: single && model.canCopyPlainText) {
                model.copySelected(asPlainText: !plainDefault)
            }
        ]
        if single, let item = items.first, model.canCopyPlainText(item) {
            if model.canCopyAsCodeBlock(item) {
                list.append(.init(
                    id: "copy-code-block",
                    title: String(localized: "Copy as Code Block", bundle: L10n.bundle),
                    symbol: "curlybraces"
                ) {
                    model.copyAsCodeBlock(item.id)
                })
            }
            let transformRows: [PaletteAction] = TextTransformGroup.allCases.flatMap { group in
                TextTransform.transforms(in: group).map { transform in
                    PaletteAction(
                        id: "transform-\(transform.rawValue)",
                        title: transform.label,
                        symbol: "textformat.abc",
                        note: group.label
                    ) {
                        model.copyItem(item.id, transform: transform)
                    }
                }
            }
            list.append(.init(
                id: "transforms-group",
                title: String(localized: "Copy Transformed…", bundle: L10n.bundle),
                symbol: "wand.and.stars",
                shortcut: "›",
                submenu: transformRows
            ) {})
        }
        if model.directPasteAvailable {
            let canPaste = single && model.canExplicitlyPasteItem(items.first)
            let pasteTitle = canPaste ? (model.activePasteTargetName.map { String(localized: "Paste into \($0)", bundle: L10n.bundle) } ?? String(localized: "Paste", bundle: L10n.bundle)) : String(localized: "Paste", bundle: L10n.bundle)
            list.append(.init(id: "paste", title: pasteTitle, symbol: "arrow.down.doc", shortcut: canPaste && model.canDirectPasteItem(items.first) ? "↩" : "", enabled: canPaste) { model.pasteSelected() })
        }
        if single, let item = items.first {
            list.append(.init(id: "annotate", title: String(localized: "Edit Note & Tags…", bundle: L10n.bundle), symbol: "tag") { present { annotateTarget = ItemSheetTarget(id: item.id) } })
        }
        list.append(.init(id: "preview", title: model.palettePreviewVisible ? String(localized: "Hide Preview", bundle: L10n.bundle) : String(localized: "Show Preview", bundle: L10n.bundle), symbol: "eye", shortcut: "⌘Y", enabled: !items.isEmpty) { model.palettePreviewVisible.toggle() })
        list.append(.init(id: "queue", title: String(localized: "Start Copy Next Queue", bundle: L10n.bundle), symbol: "play.fill", shortcut: items.count > 1 ? "↩" : "") { model.startQueue(mode: .copy) })
        if model.directPasteAvailable { list.append(.init(id: "pasteQueue", title: String(localized: "Start Paste Next Queue", bundle: L10n.bundle), symbol: "play.rectangle") { model.startQueue(mode: .paste) }) }
        list.append(.init(id: "combine", title: String(localized: "Combine…", bundle: L10n.bundle), symbol: "text.badge.plus", shortcut: "⌘M", enabled: canCombine,
                          note: canCombine ? nil : String(localized: "Combine supports text and links. Images and file references can be saved or exported.", bundle: L10n.bundle)) {
            let token = model.prepareCombination(format: .newline)
            present { combineTarget = CombineSheetTarget(id: token, stackID: nil) }
        })
        list.append(.init(id: "order", title: String(localized: "Review Selection Order…", bundle: L10n.bundle), symbol: "list.number") { present { orderSelection = true } })
        list.append(.init(id: "save", title: String(localized: "Save as Stack…", bundle: L10n.bundle), symbol: "rectangle.stack.badge.plus", shortcut: "⌘S") { present { createStack = true } })
        if model.effectiveDropShelfEnabled && !items.isEmpty {
            let ids = items.map(\.id)
            list.append(.init(
                id: "add-drop-shelf",
                title: String(localized: "Add to Drop Shelf", bundle: L10n.bundle),
                symbol: "tray.and.arrow.down"
            ) {
                model.stageLibraryItemsToDropShelf(ids)
            })
        }
        for stack in model.state.stacks {
            list.append(.init(id: "add-\(stack.id)", title: String(localized: "Add to “\(stack.name)”", bundle: L10n.bundle), symbol: "plus.rectangle.on.rectangle") { model.addToStack(stack.id) })
        }
        if single, let item = items.first {
            list.append(.init(id: "pin", title: item.isPinned ? String(localized: "Unpin", bundle: L10n.bundle) : String(localized: "Pin", bundle: L10n.bundle), symbol: item.isPinned ? "pin.slash" : "pin", shortcut: "⌘P") { togglePin(item) })
        }
        list.append(.init(id: "export", title: String(localized: "Export…", bundle: L10n.bundle), symbol: "square.and.arrow.up", shortcut: "⌘E") { present { export = true } })
        list.append(.init(id: "delete", title: items.count > 1 ? String(localized: "Delete \(items.count) Items Everywhere…", bundle: L10n.bundle) : String(localized: "Delete Everywhere…", bundle: L10n.bundle), symbol: "trash", destructive: true) { deleteItems = items })
        return list
    }

    private func run(_ action: PaletteAction) {
        showActions = false
        guard action.enabled else { return }
        action.perform()
    }

    private func present(_ show: @escaping @MainActor () -> Void) { Task { @MainActor in show() } }

    /// Keyboard equivalents for palette commands; all route through the shared IME/popover/lock guard.
    private var shortcutButtons: some View {
        Group {
            Button {
                guard canRunPaletteCommand else { return }
                model.reconcilePaletteSelectionToVisible()
                if Combination.canCombine(visibleSelectedItems) {
                    let token = model.prepareCombination(format: .newline)
                    combineTarget = CombineSheetTarget(id: token, stackID: nil)
                }
            } label: { EmptyView() }.keyboardShortcut("m", modifiers: .command)
            Button {
                guard canRunPaletteCommand else { return }
                model.reconcilePaletteSelectionToVisible()
                if !visibleSelectedItems.isEmpty { createStack = true }
            } label: { EmptyView() }.keyboardShortcut("s", modifiers: .command)
            Button {
                guard canRunPaletteCommand else { return }
                model.reconcilePaletteSelectionToVisible()
                if visibleSelectedItems.count == 1, let item = visibleSelectedItems.first { togglePin(item) }
            } label: { EmptyView() }.keyboardShortcut("p", modifiers: .command)
            Button {
                guard canRunPaletteCommand else { return }
                model.reconcilePaletteSelectionToVisible()
                if !visibleSelectedItems.isEmpty { export = true }
            } label: { EmptyView() }.keyboardShortcut("e", modifiers: .command)
            Button {
                guard canRunPaletteCommand else { return }
                if model.libraryScope == .snippets {
                    showActions = true
                    return
                }
                model.reconcilePaletteSelectionToVisible()
                if !visibleSelectedItems.isEmpty { showActions = true }
            } label: { EmptyView() }.keyboardShortcut("k", modifiers: .command)
            Button {
                guard canRunPaletteCommand, model.libraryScope != .snippets else { return }
                model.reconcilePaletteSelectionToVisible()
                if !visibleSelectedItems.isEmpty { model.palettePreviewVisible.toggle() }
            } label: { EmptyView() }.keyboardShortcut("y", modifiers: .command)
            Button {
                guard canRunPaletteCommand else { return }
                cycleScope(by: -1)
            } label: { EmptyView() }.keyboardShortcut("[", modifiers: .command)
            Button {
                guard canRunPaletteCommand else { return }
                cycleScope(by: 1)
            } label: { EmptyView() }.keyboardShortcut("]", modifiers: .command)
            Button {
                guard canRunPaletteCommand else { return }
                if model.libraryScope == .snippets {
                    if let snippet = model.selectedSnippet { deleteSnippetTarget = snippet }
                    return
                }
                model.reconcilePaletteSelectionToVisible()
                if !visibleSelectedItems.isEmpty { deleteItems = visibleSelectedItems }
            } label: { EmptyView() }
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(!(canRunPaletteCommand && !searchFocused && (gridFocused || presentation == .list)))
        }
        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true).allowsHitTesting(false)
    }

    private func togglePin(_ item: ClipboardItem) {
        if item.isPinned && model.unpinWouldRemove(item.id) { unpinItem = item } else { model.togglePin(item.id) }
    }
    private var isComposingText: Bool { (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true }
    private func defaultAction() {
        guard !isComposingText else { return }
        if model.canDirectPasteItem(visibleSelectedItems.first) { model.pasteSelected() } else { model.copySelected() }
    }
}

private struct PaletteSheetsModifier: ViewModifier {
    @ObservedObject var model: AppModel
    @Binding var createStack: Bool
    @Binding var combineTarget: CombineSheetTarget?
    @Binding var orderSelection: Bool
    @Binding var export: Bool
    @Binding var annotateTarget: ItemSheetTarget?
    @Binding var snippetEditorTarget: SnippetSheetTarget?
    @Binding var deleteSnippetTarget: SavedSnippet?
    @Binding var deleteItems: [ClipboardItem]
    @Binding var copyAndDeleteApproval: SavedDeletionApproval?
    @Binding var unpinItem: ClipboardItem?
    @State private var presentedSnippetPrompt: SnippetPromptRequest?
    @State private var presentedRemoveLastApproval: SavedDeletionApproval?

    func body(content: Content) -> some View {
        content
            .onChange(of: model.pendingSnippetPrompt, initial: true) { _, new in
                presentedSnippetPrompt = new?.surface == .palette ? new : nil
            }
            .onChange(of: model.pendingRemoveLastCaptureApproval, initial: true) { _, new in
                presentedRemoveLastApproval = new
            }
            .sheet(isPresented: $createStack) { NamedTextSheet(title: String(localized: "Create a saved stack", bundle: L10n.bundle), fieldLabel: String(localized: "Stack name", bundle: L10n.bundle), actionLabel: String(localized: "Create stack", bundle: L10n.bundle), initialValue: "") { model.createStack(name: $0) } }
            .sheet(item: $combineTarget) { target in CombinationSheet(model: model, initialToken: target.id, stackID: target.stackID) }
            .sheet(isPresented: $orderSelection) { SelectionOrderSheet(model: model) }
            .sheet(isPresented: $export) { ExportOptionsSheet(model: model) }
            .sheet(item: $annotateTarget) { target in AnnotationEditorSheet(model: model, itemID: target.id) }
            .sheet(item: $snippetEditorTarget) { target in SnippetEditorSheet(model: model, target: target) }
            .sheet(item: $presentedSnippetPrompt) { request in
                SnippetPromptSheet(model: model, request: request)
            }
            .alert(String(localized: "Remove last capture everywhere?", bundle: L10n.bundle), isPresented: Binding(
                get: { presentedRemoveLastApproval != nil },
                set: {
                    if !$0 {
                        if let dismissed = presentedRemoveLastApproval,
                           model.pendingRemoveLastCaptureApproval == dismissed {
                            model.pendingRemoveLastCaptureApproval = nil
                        }
                        presentedRemoveLastApproval = nil
                    }
                }
            )) {
                Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) {
                    if let dismissed = presentedRemoveLastApproval,
                       model.pendingRemoveLastCaptureApproval == dismissed {
                        model.pendingRemoveLastCaptureApproval = nil
                    }
                    presentedRemoveLastApproval = nil
                }
                Button(String(localized: "Remove Everywhere", bundle: L10n.bundle), role: .destructive) {
                    if let approval = presentedRemoveLastApproval { model.confirmRemoveLastCapture(approval) }
                    presentedRemoveLastApproval = nil
                }
            } message: {
                if let approval = presentedRemoveLastApproval {
                    let names = approval.affectedStackNames
                    Text(String(localized: "Your last capture is saved. Remove it from recent history, pins, and affected stacks: \(names.isEmpty ? String(localized: "None", bundle: L10n.bundle) : names.joined(separator: ", ")). Original files and the system clipboard remain.", bundle: L10n.bundle))
                }
            }
            .alert(String(localized: "Copy and delete this saved item?", bundle: L10n.bundle), isPresented: Binding(get: { copyAndDeleteApproval != nil }, set: { if !$0 { copyAndDeleteApproval = nil } })) {
                Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) { copyAndDeleteApproval = nil }
                Button(String(localized: "Copy & Delete Everywhere", bundle: L10n.bundle), role: .destructive) {
                    if let approval = copyAndDeleteApproval { model.copyAndDeleteItem(approval.id, savedApproval: approval) }
                    copyAndDeleteApproval = nil
                }
            } message: {
                if let approval = copyAndDeleteApproval {
                    let names = approval.affectedStackNames
                    Text(String(localized: "This copies the item to your clipboard first, then removes it from pins and affected stacks: \(names.isEmpty ? String(localized: "None", bundle: L10n.bundle) : names.joined(separator: ", ")).", bundle: L10n.bundle))
                }
            }
            .alert(String(localized: "Delete this snippet?", bundle: L10n.bundle), isPresented: Binding(get: { deleteSnippetTarget != nil }, set: { if !$0 { deleteSnippetTarget = nil } })) {
                Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) { deleteSnippetTarget = nil }
                Button(String(localized: "Delete Snippet", bundle: L10n.bundle), role: .destructive) {
                    if let snippet = deleteSnippetTarget { model.deleteSnippet(snippet.id, expectedUpdatedAt: snippet.updatedAt) }
                    deleteSnippetTarget = nil
                }
            } message: {
                if let snippet = deleteSnippetTarget {
                    Text(String(localized: "Remove “\(snippet.title)” from your saved local snippets.", bundle: L10n.bundle))
                }
            }
            .alert(deleteItems.count > 1 ? String(localized: "Delete \(deleteItems.count) items everywhere?", bundle: L10n.bundle) : String(localized: "Delete everywhere?", bundle: L10n.bundle), isPresented: Binding(get: { !deleteItems.isEmpty }, set: { if !$0 { deleteItems = [] } })) {
                Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) { deleteItems = [] }
                Button(deleteItems.count > 1 ? String(localized: "Delete \(deleteItems.count) items", bundle: L10n.bundle) : String(localized: "Delete everywhere", bundle: L10n.bundle), role: .destructive) { model.deleteEverywhere(deleteItems.map(\.id)); deleteItems = [] }
            } message: {
                let names = Array(Set(deleteItems.flatMap { model.state.affectedStacks(for: $0.id).map(\.name) })).sorted()
                Text(String(localized: "Remove the selection from recent history and pins. Items to remove: \(deleteItems.count). Affected stacks: \(names.isEmpty ? String(localized: "None", bundle: L10n.bundle) : names.joined(separator: ", ")). Original files and the system clipboard remain.", bundle: L10n.bundle))
            }
            .alert(String(localized: "Unpin and remove this item?", bundle: L10n.bundle), isPresented: Binding(get: { unpinItem != nil }, set: { if !$0 { unpinItem = nil } })) {
                Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) { unpinItem = nil }
                Button(String(localized: "Unpin and remove", bundle: L10n.bundle), role: .destructive) { if let item = unpinItem { model.setPinned(item.id, false, confirmedRemoval: true) }; unpinItem = nil }
            } message: { Text(String(localized: "It has no other saved reference and is no longer kept in recent history, so unpinning removes it from Winnel.", bundle: L10n.bundle)) }
    }
}

struct PaletteAction: Identifiable {
    let id: String
    let title: String
    let symbol: String
    var shortcut = ""
    var enabled = true
    var note: String? = nil
    var destructive = false
    var submenu: [PaletteAction]? = nil
    let perform: () -> Void
}

/// The ⌘K list. Supports live typing filter, arrow navigation, submenus, and Return to run.
struct PaletteActionsList: View {
    let actions: [PaletteAction]
    let run: (PaletteAction) -> Void
    @State private var selection: String?
    @State private var filterText = ""
    @State private var activeSubmenu: (title: String, items: [PaletteAction])? = nil
    @FocusState private var filterFocused: Bool

    private var displayedActions: [PaletteAction] {
        let base: [PaletteAction]
        if let sub = activeSubmenu {
            let back = PaletteAction(
                id: "__back__",
                title: String(localized: "Back to Actions", bundle: L10n.bundle),
                symbol: "chevron.left"
            ) {}
            base = [back] + sub.items
        } else {
            base = actions
        }
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return base }
        return base.filter { action in
            action.id == "__back__"
                || action.title.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                || (action.note?.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil)
        }
    }

    var body: some View {
        let rows = displayedActions
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11.5)).foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(String(localized: "Filter actions…", bundle: L10n.bundle), text: $filterText)
                    .textFieldStyle(.plain).font(.system(size: 12.5))
                    .focused($filterFocused)
                    .onSubmit {
                        if let action = rows.first(where: { $0.id == selection && $0.enabled }) ?? rows.first(where: { $0.id != "__back__" && $0.enabled }) {
                            activate(action)
                        }
                    }
                    .onKeyPress(.downArrow) { moveSelection(in: rows, delta: 1); return .handled }
                    .onKeyPress(.upArrow) { moveSelection(in: rows, delta: -1); return .handled }
                    .onKeyPress(.leftArrow) {
                        guard activeSubmenu != nil, filterText.isEmpty else { return .ignored }
                        activeSubmenu = nil
                        selection = actions.first(where: \.enabled)?.id
                        return .handled
                    }
                    .accessibilityLabel(String(localized: "Filter actions", bundle: L10n.bundle))
                if !filterText.isEmpty {
                    Button { filterText = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(.secondary) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "Clear action filter", bundle: L10n.bundle))
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider().opacity(0.6)
            List(rows, selection: $selection) { action in
                Button { activate(action) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: action.symbol).frame(width: 18).foregroundStyle(action.destructive ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(action.title).foregroundStyle(action.destructive ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                            if let note = action.note { Text(note).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                        }
                        Spacer(minLength: 8)
                        if !action.shortcut.isEmpty { Text(verbatim: action.shortcut).font(.system(size: 12)).foregroundStyle(.secondary).accessibilityHidden(true) }
                    }
                    .font(.system(size: 13)).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(!action.enabled).tag(action.id)
                .accessibilityLabel(action.note.map { "\(action.title). \($0)" } ?? action.title)
            }
            .listStyle(.inset).scrollContentBackground(.hidden)
            .onKeyPress(.return) {
                guard (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return .ignored }
                if let action = rows.first(where: { $0.id == selection && $0.enabled }) ?? rows.first(where: { $0.id != "__back__" && $0.enabled }) {
                    activate(action); return .handled
                }
                return .ignored
            }
            .onKeyPress(.leftArrow) {
                guard activeSubmenu != nil, filterText.isEmpty else { return .ignored }
                activeSubmenu = nil
                selection = actions.first(where: \.enabled)?.id
                return .handled
            }
        }
        .frame(width: 330, height: min(CGFloat(max(rows.count, 2)) * 34 + 58, 460))
        .onAppear { selection = rows.first(where: \.enabled)?.id; filterFocused = true }
        .onChange(of: filterText) { _, _ in
            selection = displayedActions.first(where: { $0.id != "__back__" && $0.enabled })?.id ?? displayedActions.first(where: \.enabled)?.id
        }
    }

    private func moveSelection(in rows: [PaletteAction], delta: Int) {
        let enabled = rows.filter(\.enabled)
        guard !enabled.isEmpty else { return }
        if let current = selection, let idx = enabled.firstIndex(where: { $0.id == current }) {
            let next = min(max(idx + delta, 0), enabled.count - 1)
            selection = enabled[next].id
        } else {
            selection = delta >= 0 ? enabled.first?.id : enabled.last?.id
        }
    }

    private func activate(_ action: PaletteAction) {
        if action.id == "__back__" {
            activeSubmenu = nil
            filterText = ""
            selection = actions.first(where: \.enabled)?.id
            return
        }
        if let submenu = action.submenu {
            activeSubmenu = (action.title, submenu)
            filterText = ""
            selection = submenu.first(where: \.enabled)?.id
            return
        }
        run(action)
    }
}

struct QueueStatusView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        if let queue = model.queue {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(queue.isComplete ? String(localized: "Queue complete", bundle: L10n.bundle) : String(localized: "Queue · \(min(queue.position + 1, queue.entries.count)) of \(queue.entries.count)", bundle: L10n.bundle)).font(.headline)
                    Text(queue.isComplete ? (queue.mode == .copy ? String(localized: "All \(queue.entries.count) items copied. Back lets you copy one again.", bundle: L10n.bundle) : String(localized: "All \(queue.entries.count) paste requests sent; delivery is unconfirmed. Back lets you retry.", bundle: L10n.bundle)) : WinnelStyle.displayText(queue.current?.item.textPreview ?? "")).font(.callout).lineLimit(1)
                    Text(queue.isComplete ? String(localized: "The Next shortcut is inactive. Back reopens the queue.", bundle: L10n.bundle) : model.activeNextShortcut.map { String(localized: "Next: \($0) works from any app. Escape here cancels the queue.", bundle: L10n.bundle) } ?? String(localized: "The Next shortcut is unavailable; use the button here or the menu bar. Escape here cancels the queue.", bundle: L10n.bundle)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.directPasteAvailable {
                    Picker(String(localized: "Queue mode", bundle: L10n.bundle), selection: Binding(get: { queue.mode }, set: { model.setQueueMode($0) })) { Text(String(localized: "Copy", bundle: L10n.bundle)).tag(ItemAction.copy); Text(String(localized: "Paste", bundle: L10n.bundle)).tag(ItemAction.paste) }.labelsHidden().frame(maxWidth: 100).accessibilityLabel(String(localized: "Queue Copy or Paste mode", bundle: L10n.bundle))
                }
                Button(String(localized: "Back", bundle: L10n.bundle)) { model.backInQueue() }.disabled(queue.position == 0)
                Button(queue.mode == .copy ? String(localized: "Copy Next Item", bundle: L10n.bundle) : String(localized: "Paste Next Item", bundle: L10n.bundle)) { model.nextInQueue() }.disabled(queue.current == nil)
                    .accessibilityHint(model.activeNextShortcut.map { String(localized: "Shortcut \($0)", bundle: L10n.bundle) } ?? "")
                Button(String(localized: "Cancel Queue", bundle: L10n.bundle)) { model.cancelQueue() }
            }.accessibilityElement(children: .contain).accessibilityLabel(String(localized: "Sequential queue", bundle: L10n.bundle))
        }
    }
}

struct SelectionOrderSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WinnelSectionHeader(title: String(localized: "Selection order", bundle: L10n.bundle), subtitle: String(localized: "Combinations and queues use this order.", bundle: L10n.bundle), symbol: "list.number")
            List { ForEach(Array(model.selectedItems.enumerated()), id: \.element.id) { index, item in
                HStack { Text(String(localized: "\(index + 1).", bundle: L10n.bundle)); Text(item.textPreview).lineLimit(2); Spacer(); Button { move(item.id, -1) } label: { Image(systemName: "arrow.up") }.disabled(index == 0).accessibilityLabel(String(localized: "Move item up", bundle: L10n.bundle)); Button { move(item.id, 1) } label: { Image(systemName: "arrow.down") }.disabled(index + 1 == model.selectedItems.count).accessibilityLabel(String(localized: "Move item down", bundle: L10n.bundle)) }
            } }
            HStack { Spacer(); Button(String(localized: "Done", bundle: L10n.bundle)) { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(24).frame(minWidth: 480, minHeight: 340)
    }
    private func move(_ itemID: UUID, _ offset: Int) {
        var ids = model.selectedItems.map(\.id)
        guard let index = ids.firstIndex(of: itemID), ids.indices.contains(index + offset) else { return }
        ids.swapAt(index, index + offset)
        model.selectionOrder = ids
    }
}

struct CombineSheetTarget: Identifiable, Equatable {
    let id: UUID
    let stackID: UUID?
}

struct CombinationSheet: View {
    @ObservedObject var model: AppModel
    let stackID: UUID?
    @State private var token: UUID
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, initialToken: UUID, stackID: UUID? = nil) {
        self.model = model
        self.stackID = stackID
        _token = State(initialValue: initialToken)
    }

    private var isCurrent: Bool { model.combinationToken == token }
    private var currentPreview: String { isCurrent ? model.combinationPreview : "" }
    private var isLoading: Bool { isCurrent && model.combinationLoading }
    private var itemCount: Int {
        if let stackID { return model.state.stacks.first(where: { $0.id == stackID })?.memberships.count ?? 0 }
        return model.selectedItems.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WinnelSectionHeader(title: String(localized: "Combine selected items (\(itemCount))", bundle: L10n.bundle), subtitle: String(localized: "One preview. Exactly what you will copy.", bundle: L10n.bundle), symbol: "text.badge.plus")
            Picker(String(localized: "Format", bundle: L10n.bundle), selection: Binding(get: { model.combinationFormat }, set: {
                if let next = model.updateCombinationFormat($0, token: token) { token = next }
            })) { ForEach(CombinationFormat.allCases, id: \.self) { Text($0.label).tag($0) } }
                .disabled(!isCurrent)
            Text(model.directPasteAvailable ? String(localized: "Copy, Paste and Export use this exact preview. Original items stay unchanged.", bundle: L10n.bundle) : String(localized: "Copy and Export use this exact preview. Original items stay unchanged.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
            ScrollView {
                if isLoading && currentPreview.isEmpty { ProgressView(String(localized: "Preparing preview…", bundle: L10n.bundle)).frame(maxWidth: .infinity).padding(24) }
                else { Text(currentPreview.isEmpty ? String(localized: "No compatible preview. Select text or links; Markdown links need a copied URL or an explicit stack association.", bundle: L10n.bundle) : currentPreview).font(.system(.body, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12) }
            }.background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            HStack { Button(String(localized: "Export preview…", bundle: L10n.bundle)) { model.exportCombination(token: token) }.disabled(currentPreview.isEmpty); Spacer(); Button(String(localized: "Cancel", bundle: L10n.bundle)) { dismiss() }.keyboardShortcut(.cancelAction); if model.directPasteAvailable { Button(String(localized: "Paste preview", bundle: L10n.bundle)) { model.pasteCombination(token: token); dismiss() }.disabled(currentPreview.isEmpty) }; Button(String(localized: "Copy preview", bundle: L10n.bundle)) { if model.copyCombination(token: token) { dismiss() } }.keyboardShortcut(.defaultAction).disabled(currentPreview.isEmpty) }
        }.padding(24).frame(minWidth: 520, minHeight: 420)
    }
}
