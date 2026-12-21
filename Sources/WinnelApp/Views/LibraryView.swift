import SwiftUI
import WinnelCore

/// Unified Supaste-inspired Full Library window: browse Pinned, Recent History, All items, and
/// Saved Stacks through one clean top pill bar, with full-width visual cards, drag-to-reorder,
/// drag-onto-stack-pill filing, toolbar search/filters, and a collapsible right-hand inspector.
struct LibraryView: View {
    struct StackSheetTarget: Identifiable, Equatable { let id: UUID }
    struct AssociationTarget: Identifiable, Equatable {
        let stackID: UUID
        let itemID: UUID
        var id: String { "\(stackID.uuidString)-\(itemID.uuidString)" }
    }

    @ObservedObject var model: AppModel
    @State private var scope: LibraryScope
    @State private var memberID: UUID?
    @State private var kindFilter: ClipKind?
    @State private var appFilter: String?
    @State private var tagFilter: String?
    @State private var create = false
    @State private var renameTarget: StackSheetTarget?
    @State private var associationTarget: AssociationTarget?
    @State private var annotateTarget: ItemSheetTarget?
    @State private var snippetEditorTarget: SnippetSheetTarget?
    @State private var deleteSnippetTarget: SavedSnippet?
    @State private var deleteStackTarget: StackSheetTarget?
    @State private var deleteTargetItem: ClipboardItem?
    @State private var copyAndDeleteApproval: SavedDeletionApproval?
    @State private var unpinTargetItem: ClipboardItem?
    @State private var confirmRemoveMember = false
    @State private var combineTarget: CombineSheetTarget?
    @State private var exportTarget: StackSheetTarget?
    @State private var presentation: MemberPresentation
    @State private var inspectorVisible: Bool
    @State private var gridColumns = 3
    @FocusState private var gridFocused: Bool
    @Environment(\.colorScheme) private var scheme

    enum MemberPresentation: String, CaseIterable {
        case cards = "Cards", list = "List"
        var label: String { self == .cards ? String(localized: "Cards", bundle: L10n.bundle) : String(localized: "List", bundle: L10n.bundle) }
    }

    init(model: AppModel, initialScope: LibraryScope? = nil, initialStackID: UUID? = nil, initialMemberID: UUID? = nil, initialPresentation: MemberPresentation = .cards) {
        self.model = model
        if let initialScope {
            _scope = State(initialValue: initialScope)
        } else if let initialStackID {
            _scope = State(initialValue: .stack(initialStackID))
        } else if let firstStack = model.state.stacks.first?.id {
            _scope = State(initialValue: .stack(firstStack))
        } else {
            _scope = State(initialValue: .recent)
        }
        _memberID = State(initialValue: initialMemberID)
        _presentation = State(initialValue: initialPresentation)
        _inspectorVisible = State(initialValue: initialMemberID != nil)
    }

    private var activeStackID: UUID? {
        if case .stack(let id) = scope { return id }
        return nil
    }
    private var stack: SavedStack? {
        guard let id = activeStackID else { return nil }
        return model.indexCache.stacksByID[id]
    }
    private var baseItems: [ClipboardItem] {
        let now = model.nowProvider()
        let saved = model.indexCache.savedIDs
        switch scope {
        case .recent:
            return model.indexCache.recentSorted.filter { model.isOrdinarilyEligibleStrict($0, at: now, savedIDs: saved) }
        case .pinned:
            return model.indexCache.pinnedSorted
        case .all:
            return model.indexCache.allSorted.filter { model.isOrdinarilyEligibleStrict($0, at: now, savedIDs: saved) }
        case .snippets: return []
        case .stack(let id):
            return model.indexCache.stackItemsByStackID[id] ?? []
        case .smartCollection(let id):
            return model.itemsForSmartCollection(id).filter { model.isOrdinarilyEligibleStrict($0, at: now, savedIDs: saved) }
        }
    }
    private var displayedItems: [ClipboardItem] {
        var items: [ClipboardItem]
        if model.hasActiveLibrarySearchQuery {
            switch scope {
            case .stack(let id):
                let matched = model.librarySearchMatchIDs
                items = (model.indexCache.stackItemsByStackID[id] ?? []).filter { matched.contains($0.id) }
            case .smartCollection(let id):
                let matched = model.librarySearchMatchIDs
                items = model.itemsForSmartCollection(id).filter { matched.contains($0.id) }
            case .recent:
                items = model.librarySearchResults.filter(\.isRecent)
            case .pinned:
                items = model.librarySearchResults.filter(\.isPinned)
            case .all:
                items = model.librarySearchResults
            case .snippets:
                items = []
            }
        } else {
            items = baseItems
        }
        if let kindFilter { items = items.filter { $0.kind == kindFilter } }
        if let appFilter { items = items.filter { $0.source.bundleIdentifier == appFilter } }
        if let tagFilter { items = items.filter { $0.effectiveTags.contains(tagFilter) } }
        return items
    }
    private var allScopeSearchMatchCount: Int {
        guard scope != .all, scope != .snippets,
              model.hasActiveLibrarySearchQuery else { return 0 }
        var items = model.librarySearchResults
        if let kindFilter { items = items.filter { $0.kind == kindFilter } }
        if let appFilter { items = items.filter { $0.source.bundleIdentifier == appFilter } }
        if let tagFilter { items = items.filter { $0.effectiveTags.contains(tagFilter) } }
        return items.count
    }
    private var displayedSnippets: [SavedSnippet] {
        model.state.searchSnippets(model.librarySearchQuery, folder: model.librarySnippetFolderFilter)
    }
    private var textScale: CGFloat {
        model.state.settings.effectiveInterfaceTextSize.scale
    }
    private var selectedSnippet: SavedSnippet? {
        guard let id = model.librarySelectedSnippetID else { return nil }
        return displayedSnippets.first { $0.id == id }
    }
    private var stackCanCombine: Bool {
        guard let stack else { return false }
        let items = stack.memberships.compactMap { membership in model.state.items.first { $0.id == membership.itemID } }
        return items.count == stack.memberships.count && Combination.canCombine(items)
    }
    private var selectedMember: ClipboardItem? {
        guard let memberID, model.selectedIDs == [memberID] else { return nil }
        return displayedItems.first { $0.id == memberID }
    }
    private var headerTitle: String {
        switch scope {
        case .recent: String(localized: "History", bundle: L10n.bundle)
        case .pinned: String(localized: "Pinned", bundle: L10n.bundle)
        case .all: String(localized: "All Clips", bundle: L10n.bundle)
        case .snippets: String(localized: "Snippets", bundle: L10n.bundle)
        case .stack: stack?.name ?? String(localized: "Library", bundle: L10n.bundle)
        case .smartCollection(let id):
            model.state.effectiveSmartCollections.first(where: { $0.id == id })?.name ?? String(localized: "Smart Collection", bundle: L10n.bundle)
        }
    }

    var body: some View {
        libraryBase
            .modifier(libraryObservers)
            .modifier(librarySheets)
            .modifier(libraryAlerts)
    }

    private var isUnreadableRecovery: Bool {
        model.isHardRecovery || (model.editsLocked && model.recoveryMessage != nil)
    }

    private var libraryBase: some View {
        Group {
            if model.isHardRecovery {
                ScrollView {
                    RecoveryView(model: model)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if model.isLibraryLocked {
                LockedLibraryView(model: model)
            } else if isUnreadableRecovery {
                ScrollView {
                    RecoveryView(model: model)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                VStack(spacing: 0) {
                    topCollectionBar
                    if scope == .snippets {
                        SnippetFolderPillBar(folders: model.availableSnippetFolders, selectedFolder: $model.librarySnippetFolderFilter)
                    } else {
                        ActiveFilterChipsBar(
                            kindFilter: $kindFilter,
                            sourceAppFilter: $appFilter,
                            tagFilter: $tagFilter,
                            availableSourceApps: model.availableSourceApps
                        )
                    }
                    Divider().opacity(0.6)
                    HStack(spacing: 0) {
                        detailContent
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        if inspectorVisible {
                            Divider().opacity(0.6)
                            if scope == .snippets {
                                snippetDetail
                                    .frame(width: 312)
                                    .frame(maxHeight: .infinity)
                            } else {
                                memberDetail
                                    .frame(width: 312)
                                    .frame(maxHeight: .infinity)
                            }
                        }
                    }
                }
                .disabled(model.editsLocked)
            }
        }
        .background(WinnelStyle.panelSurface(for: scheme))
        .navigationTitle(isUnreadableRecovery ? String(localized: "Recovery", bundle: L10n.bundle) : (model.isLibraryLocked ? String(localized: "Winnel", bundle: L10n.bundle) : headerTitle))
        .navigationSubtitle(isUnreadableRecovery || model.isLibraryLocked ? "" : (scope == .snippets ? String(localized: "\(displayedSnippets.count) snippets", bundle: L10n.bundle) : L10n.itemCount(displayedItems.count)))
        .toolbar {
            if !isUnreadableRecovery && !model.isLibraryLocked {
                toolbarContent
            }
        }
        .background(reorderShortcuts)
        .frame(minWidth: 780, minHeight: 500).tint(WinnelStyle.accent)
    }

    private var libraryObservers: some ViewModifier {
        LibraryObserversModifier(
            model: model,
            scope: $scope,
            memberID: $memberID,
            tagFilter: $tagFilter,
            inspectorVisible: $inspectorVisible,
            displayedItemIDs: displayedItems.map(\.id),
            displayedSnippetIDs: displayedSnippets.map(\.id),
            combineTarget: $combineTarget,
            exportTarget: $exportTarget,
            renameTarget: $renameTarget,
            associationTarget: $associationTarget,
            deleteStackTarget: $deleteStackTarget,
            annotateTarget: $annotateTarget,
            snippetEditorTarget: $snippetEditorTarget,
            deleteSnippetTarget: $deleteSnippetTarget,
            syncInspectedItem: syncInspectedItem
        )
    }

    private var librarySheets: some ViewModifier {
        LibrarySheetsModifier(
            model: model,
            create: $create,
            renameTarget: $renameTarget,
            associationTarget: $associationTarget,
            annotateTarget: $annotateTarget,
            snippetEditorTarget: $snippetEditorTarget,
            combineTarget: $combineTarget,
            exportTarget: $exportTarget
        )
    }

    private var libraryAlerts: some ViewModifier {
        LibraryAlertsModifier(
            model: model,
            scope: $scope,
            memberID: $memberID,
            deleteSnippetTarget: $deleteSnippetTarget,
            deleteStackTarget: $deleteStackTarget,
            unpinTargetItem: $unpinTargetItem,
            confirmRemoveMember: $confirmRemoveMember,
            deleteTargetItem: $deleteTargetItem,
            copyAndDeleteApproval: $copyAndDeleteApproval,
            removeSelectedMember: removeSelectedMember
        )
    }

    private func selectScope(_ next: LibraryScope) {
        guard scope != next else { return }
        if scope == .snippets {
            model.librarySelectedSnippetID = nil
            model.libraryViewingSnippets = false
            model.cancelPendingClipboardAction()
        } else if next == .snippets {
            model.libraryViewingSnippets = true
        }
        scope = next
    }

    // MARK: Top Pill Bar

    private var topCollectionBar: some View {
        let pinnedCount = model.indexCache.pinnedSorted.count
        let recentCount = model.indexCache.recentSorted.count
        let allCount = model.indexCache.allSorted.count
        let snippetsCount = model.state.effectiveSnippets.count
        return HStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    CollectionPillButton(title: "", count: pinnedCount > 0 ? pinnedCount : nil, symbol: "star.fill", isSelected: scope == .pinned) {
                        selectScope(.pinned)
                    }
                    .help(String(localized: "Pinned items", bundle: L10n.bundle))
                    .accessibilityLabel(String(localized: "Pinned, \(pinnedCount) items", bundle: L10n.bundle))

                    CollectionPillButton(title: String(localized: "History", bundle: L10n.bundle), count: recentCount, isSelected: scope == .recent) {
                        selectScope(.recent)
                    }
                    CollectionPillButton(title: String(localized: "All", bundle: L10n.bundle), count: allCount, isSelected: scope == .all) {
                        selectScope(.all)
                    }
                    CollectionPillButton(title: String(localized: "Snippets", bundle: L10n.bundle), count: snippetsCount > 0 ? snippetsCount : nil, symbol: "doc.text", isSelected: scope == .snippets) {
                        selectScope(.snippets)
                    }
                    ForEach(model.state.stacks) { saved in
                        CollectionPillButton(
                            title: saved.name,
                            count: saved.memberships.count,
                            dotColor: saved.tint,
                            isSelected: scope == .stack(saved.id)
                        ) {
                            selectScope(.stack(saved.id))
                        }
                        .contextMenu {
                            Button(String(localized: "Rename…", bundle: L10n.bundle)) { renameTarget = StackSheetTarget(id: saved.id) }
                            Button(String(localized: "Delete stack…", bundle: L10n.bundle), role: .destructive) { deleteStackTarget = StackSheetTarget(id: saved.id) }
                        }
                        .onDrop(of: ExternalDropPayloadLoader.acceptedDropTypes, isTargeted: nil) { providers in
                            model.handleStackDropProviders(providers, intoStackID: saved.id)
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
                            isSelected: scope == .smartCollection(collection.id)
                        ) {
                            selectScope(.smartCollection(collection.id))
                        }
                        .contextMenu {
                            Button(String(localized: "Delete Smart Collection", bundle: L10n.bundle), role: .destructive) {
                                model.deleteSmartCollection(collection.id)
                                if case .smartCollection(let cur) = scope, cur == collection.id { scope = .recent }
                            }
                        }
                    }
                    Menu {
                        Button(String(localized: "New Saved Stack…", bundle: L10n.bundle)) { create = true }
                        Button(String(localized: "New Snippet…", bundle: L10n.bundle)) { snippetEditorTarget = .create }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .background(WinnelStyle.inactivePill(for: scheme), in: Circle())
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .tint(.secondary)
                    .help(String(localized: "Create a saved stack or snippet", bundle: L10n.bundle))
                    .accessibilityLabel(String(localized: "New stack or snippet", bundle: L10n.bundle))
                }
                .padding(.vertical, 8)
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(scope == .snippets ? String(localized: "Filter snippets…", bundle: L10n.bundle) : String(localized: "Filter or #tag…", bundle: L10n.bundle), text: $model.librarySearchQuery)
                    .textFieldStyle(.plain).font(.system(size: 12.5)).frame(width: 150)
                    .accessibilityLabel(scope == .snippets ? String(localized: "Filter snippets", bundle: L10n.bundle) : String(localized: "Filter library items", bundle: L10n.bundle))
                if !model.librarySearchQuery.isEmpty {
                    Button { model.librarySearchQuery = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(.secondary) }
                        .buttonStyle(.plain).accessibilityLabel(String(localized: "Clear filter", bundle: L10n.bundle))
                }
            }
            .padding(.horizontal, 10).frame(height: 28)
            .background(WinnelStyle.inactivePill(for: scheme), in: Capsule())

            if scope != .snippets {
                FilterMenusBar(
                    kindFilter: $kindFilter,
                    sourceAppFilter: $appFilter,
                    tagFilter: $tagFilter,
                    availableSourceApps: model.availableSourceApps,
                    availableTags: model.availableTags
                )
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 46)
    }

    // MARK: Main Content Area

    @ViewBuilder private var detailContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let dropFeedback = model.stackDropFeedback, !dropFeedback.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(dropFeedback)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        model.clearStackDropFeedback()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(String(localized: "Dismiss notice", bundle: L10n.bundle))
                    .accessibilityLabel(String(localized: "Dismiss stack drop notice", bundle: L10n.bundle))
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(WinnelStyle.paper.opacity(0.8))
                .accessibilityElement(children: .contain)
                Divider().opacity(0.6)
            }
            if scope == .snippets {
                snippetsContent
            } else {
                if let stack, !stack.memberships.isEmpty && !stackCanCombine {
                    Text(String(localized: "Combine supports text and links. This stack includes an unsupported item; you can still export the stack.", bundle: L10n.bundle))
                        .font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 20).padding(.top, 10)
                }
                if displayedItems.isEmpty {
                    emptyContent
                } else if presentation == .cards {
                    cardGrid
                } else {
                    memberList
                }
            }
            if model.queue != nil { Divider().opacity(0.6); QueueStatusView(model: model).padding(12) }
        }
    }

    @ViewBuilder private var snippetsContent: some View {
        let snippets = displayedSnippets
        if snippets.isEmpty {
            VStack {
                EmptyLibraryView(
                    title: model.librarySearchQuery.isEmpty ? String(localized: "No snippets yet", bundle: L10n.bundle) : String(localized: "No matching snippets", bundle: L10n.bundle),
                    description: model.librarySearchQuery.isEmpty
                        ? String(localized: "Create reusable local templates with {{date}}, {{time}}, {{datetime}} or {{clipboard}}. Snippets stay encrypted on this Mac and expand only when copied.", bundle: L10n.bundle)
                        : String(localized: "Try another title or body word.", bundle: L10n.bundle),
                    symbol: model.librarySearchQuery.isEmpty ? "doc.text" : "magnifyingglass"
                )
                if model.librarySearchQuery.isEmpty {
                    Button(String(localized: "New Snippet…", bundle: L10n.bundle)) { snippetEditorTarget = .create }
                        .buttonStyle(.borderedProminent)
                        .padding(.bottom, 24)
                }
            }
        } else {
            GeometryReader { geo in
                let cols = max(1, Int((geo.size.width - 40 + 14) / (210 + 14)))
                let gridItems = Array(repeating: GridItem(.flexible(), spacing: 14), count: cols)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: gridItems, spacing: 14) {
                            ForEach(snippets) { snippet in
                                SnippetCardView(
                                    snippet: snippet,
                                    query: model.librarySearchQuery,
                                    isSelected: model.librarySelectedSnippetID == snippet.id,
                                    isRecentlyCopied: model.lastCopiedSnippetID == snippet.id,
                                    textScale: textScale,
                                    height: 148,
                                    onSelect: {
                                        model.librarySelectedSnippetID = snippet.id
                                        inspectorVisible = true
                                        gridFocused = true
                                    },
                                    onCopy: { model.copySnippet(snippet, surface: .library, dismissPalette: false) },
                                    onEdit: { snippetEditorTarget = .edit(snippet.id) },
                                    onDelete: { deleteSnippetTarget = snippet }
                                )
                                .id(snippet.id)
                            }
                        }
                        .padding(20)
                    }
                    .focusable()
                    .focused($gridFocused)
                    .focusEffectDisabled()
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(gridFocused ? WinnelStyle.accent.opacity(0.6) : Color.clear, lineWidth: 2)
                            .padding(4)
                            .allowsHitTesting(false)
                    )
                    .onKeyPress(.leftArrow) {
                        guard !model.editsLocked else { return .ignored }
                        moveLibrarySnippetSelection(by: -1); return .handled
                    }
                    .onKeyPress(.rightArrow) {
                        guard !model.editsLocked else { return .ignored }
                        moveLibrarySnippetSelection(by: 1); return .handled
                    }
                    .onKeyPress(.upArrow) {
                        guard !model.editsLocked else { return .ignored }
                        moveLibrarySnippetSelection(by: -gridColumns); return .handled
                    }
                    .onKeyPress(.downArrow) {
                        guard !model.editsLocked else { return .ignored }
                        moveLibrarySnippetSelection(by: gridColumns); return .handled
                    }
                    .onKeyPress(.space) {
                        guard !model.editsLocked, !snippets.isEmpty else { return .ignored }
                        if model.librarySelectedSnippetID == nil { model.librarySelectedSnippetID = snippets[0].id; inspectorVisible = true }
                        else { inspectorVisible.toggle() }
                        return .handled
                    }
                    .onKeyPress(.return) {
                        guard !model.editsLocked else { return .ignored }
                        if let current = model.librarySelectedSnippetID,
                           let snippet = snippets.first(where: { $0.id == current }) {
                            model.copySnippet(snippet, surface: .library, dismissPalette: false)
                        } else if let first = snippets.first {
                            model.librarySelectedSnippetID = first.id; inspectorVisible = true
                        } else { return .ignored }
                        return .handled
                    }
                    .accessibilityLabel(String(localized: "Saved local snippets", bundle: L10n.bundle))
                    .accessibilityHint(String(localized: "Use arrow keys to select a snippet, Space to toggle the inspector, or Return to copy.", bundle: L10n.bundle))
                    .onAppear {
                        gridColumns = cols
                        if let id = model.librarySelectedSnippetID { proxy.scrollTo(id, anchor: .center) }
                    }
                    .onChange(of: cols) { _, newCols in gridColumns = newCols }
                    .onChange(of: model.librarySelectedSnippetID) { _, id in if let id { proxy.scrollTo(id, anchor: .center) } }
                }
            }
        }
    }

    @ViewBuilder private var emptyContent: some View {
        let hasQuery = model.hasActiveLibrarySearchQuery
        if hasQuery && !model.librarySearchComplete {
            EmptyLibraryView(
                title: String(localized: "Searching encrypted items…", bundle: L10n.bundle),
                description: String(localized: "Checking longer saved items in memory.", bundle: L10n.bundle),
                symbol: "magnifyingglass"
            )
        } else if hasQuery || kindFilter != nil || appFilter != nil || tagFilter != nil {
            let allMatches = (hasQuery && model.librarySearchComplete && scope != .all) ? allScopeSearchMatchCount : 0
            VStack {
                EmptyLibraryView(
                    title: String(localized: "No matching items", bundle: L10n.bundle),
                    description: String(localized: "No items match your current filter. Clear filters to see everything in this collection.", bundle: L10n.bundle),
                    symbol: "magnifyingglass"
                )
                HStack(spacing: 10) {
                    if allMatches > 0 {
                        Button(String(localized: "Search All Items (\(allMatches))", bundle: L10n.bundle)) {
                            selectScope(.all)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button(String(localized: "Clear filters", bundle: L10n.bundle)) {
                        model.librarySearchQuery = ""; kindFilter = nil; appFilter = nil; tagFilter = nil
                    }
                }.padding(.bottom, 24)
            }
        } else if case .stack = scope {
            EmptyLibraryView(
                title: String(localized: "Ready to collect", bundle: L10n.bundle),
                description: String(localized: "Drag cards onto this stack tab, or select clipboard items in the palette and choose Add to stack.", bundle: L10n.bundle),
                symbol: "square.stack"
            )
        } else if scope == .pinned {
            EmptyLibraryView(
                title: String(localized: "No pins yet", bundle: L10n.bundle),
                description: String(localized: "Pin any copy to keep it beyond recent retention. Your pins appear here.", bundle: L10n.bundle),
                symbol: "pin"
            )
        } else {
            EmptyLibraryView(
                title: String(localized: "A little room for what you copy", bundle: L10n.bundle),
                description: String(localized: "Enable capture in Settings, then copy something. Drag cards onto a saved stack tab to collect them in order.", bundle: L10n.bundle),
                symbol: "clipboard"
            )
        }
    }

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        if scope == .snippets {
            ToolbarItem(placement: .primaryAction) {
                Button { snippetEditorTarget = .create } label: {
                    Label(String(localized: "New Snippet…", bundle: L10n.bundle), systemImage: "plus")
                }
                .help(String(localized: "Create a new local snippet template", bundle: L10n.bundle))
            }
        } else {
            ToolbarItem(placement: .primaryAction) {
                Picker(String(localized: "View", bundle: L10n.bundle), selection: $presentation) {
                    Label(MemberPresentation.cards.label, systemImage: "square.grid.2x2").tag(MemberPresentation.cards)
                    Label(MemberPresentation.list.label, systemImage: "list.bullet").tag(MemberPresentation.list)
                }.pickerStyle(.segmented).help(String(localized: "Show items as cards or a list", bundle: L10n.bundle))
            }
        }
        if let stack {
            ToolbarItem(placement: .primaryAction) {
                Button { selectWholeStack(); model.startQueue(mode: .copy, stackID: stack.id) } label: { Label(String(localized: "Start Queue", bundle: L10n.bundle), systemImage: "play.fill") }
                    .disabled(stack.memberships.isEmpty).help(String(localized: "Copy this stack's items one at a time with the Next shortcut", bundle: L10n.bundle))
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    selectWholeStack()
                    let token = model.prepareCombination(format: .newline, stackID: stack.id)
                    combineTarget = CombineSheetTarget(id: token, stackID: stack.id)
                } label: { Label(String(localized: "Combine…", bundle: L10n.bundle), systemImage: "text.badge.plus") }
                    .disabled(!stackCanCombine).help(String(localized: "Combine the stack's text and links into one block", bundle: L10n.bundle))
            }
            ToolbarItem(placement: .primaryAction) {
                Button { selectWholeStack(); exportTarget = StackSheetTarget(id: stack.id) } label: { Label(String(localized: "Export…", bundle: L10n.bundle), systemImage: "square.and.arrow.up") }
                    .disabled(stack.memberships.isEmpty).help(String(localized: "Export the stack", bundle: L10n.bundle))
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button(String(localized: "Rename…", bundle: L10n.bundle)) { renameTarget = StackSheetTarget(id: stack.id) }
                    Divider()
                    Button(String(localized: "Delete stack…", bundle: L10n.bundle), role: .destructive) { deleteStackTarget = StackSheetTarget(id: stack.id) }
                } label: { Label(String(localized: "Stack actions", bundle: L10n.bundle), systemImage: "ellipsis.circle") }
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Toggle(isOn: $inspectorVisible) { Label(String(localized: "Item inspector", bundle: L10n.bundle), systemImage: "sidebar.right") }
                .help(String(localized: "Show or hide item inspector", bundle: L10n.bundle))
        }
    }

    /// ⌥⌘↑ and ⌥⌘↓ move the selected item inside a stack even when the inspector is hidden.
    private var reorderShortcuts: some View {
        Group {
            Button { moveSelected(by: -1) } label: { EmptyView() }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Button { moveSelected(by: 1) } label: { EmptyView() }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
        }.opacity(0).frame(width: 0, height: 0).accessibilityHidden(true).allowsHitTesting(false)
    }
    private func moveSelected(by offset: Int) { if let stack, let memberID { move(stackID: stack.id, itemID: memberID, by: offset) } }

    private var cardGrid: some View {
        let items = displayedItems
        let activeStack = stack
        let canLoadThumbnails = !model.isLifecycleSuspended && !model.editsLocked
        return GeometryReader { geo in
            let cols = max(1, Int((geo.size.width - 40 + 14) / (186 + 14)))
            let gridItems = Array(repeating: GridItem(.flexible(), spacing: 14), count: cols)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: gridItems, spacing: 14) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { _, item in
                            let stackPos = activeStack?.memberships.firstIndex(where: { $0.itemID == item.id }).map { $0 + 1 }
                            let hasLink = activeStack?.memberships.first(where: { $0.itemID == item.id })?.associatedURL != nil
                            let card = ClipCardView(
                                item: item,
                                query: model.librarySearchQuery,
                                isSelected: memberID == item.id,
                                isRecentlyCopied: model.lastCopiedItemID == item.id,
                                stackPosition: stackPos,
                                hasAssociatedLink: hasLink,
                                allowsMultiSelection: false,
                                canLoadThumbnail: canLoadThumbnails,
                                textScale: textScale,
                                plainTextByDefault: model.effectivePlainTextByDefault,
                                thumbnail: model.cardThumbnails[item.id],
                                height: 148,
                                onRequestThumbnail: { model.requestCardThumbnail(item.id) },
                                onSelect: { _ in
                                    memberID = item.id
                                    inspectorVisible = true
                                    gridFocused = true
                                },
                                onActivate: {
                                    model.copyItem(item.id, dismissPalette: false)
                                },
                                onCopy: {
                                    model.copyItem(item.id, dismissPalette: false)
                                },
                                onPreview: {
                                    memberID = item.id
                                    inspectorVisible = true
                                    gridFocused = true
                                },
                                onTogglePin: { requestTogglePin(item) },
                                onDelete: { deleteTargetItem = item },
                                onCopyPlainText: { model.copyItem(item.id, asPlainText: true, dismissPalette: false) },
                                onCopyOriginalFormat: { model.copyItem(item.id, asPlainText: false, dismissPalette: false) },
                                onCopyTransform: { transform in model.copyItem(item.id, transform: transform, dismissPalette: false) },
                                transformChains: model.state.effectiveTransformChains,
                                onCopyTransformChain: { chainID in model.copyWithTransformChain(item.id, chainID: chainID, dismissPalette: false) },
                                matchedInOCR: model.libraryOCRMatchedIDs.contains(item.id),
                                onExtractOCR: item.canRunOCR ? {
                                    memberID = item.id
                                    inspectorVisible = true
                                    model.loadPreview(item.id)
                                    model.extractTextFromImage(item.id, copyToClipboard: false)
                                } : nil,
                                onCopyOCRText: item.canRunOCR ? { model.extractTextFromImage(item.id, copyToClipboard: true) } : nil,
                                onCopyAndPin: { model.copyAndPinItem(item.id, dismissPalette: false) },
                                onCopyAndDelete: { requestLibraryCopyAndDelete(item) },
                                onCopyAsCodeBlock: model.canCopyAsCodeBlock(item) ? { model.copyAsCodeBlock(item.id) } : nil,
                                onAddToDropShelf: model.effectiveDropShelfEnabled ? { model.stageLibraryItemsToDropShelf([item.id]) } : nil,
                                onEditAnnotations: { annotateTarget = ItemSheetTarget(id: item.id) },
                                stacks: model.state.stacks,
                                onAddToStack: { targetStackID in model.addItems([item.id], toStack: targetStackID) }
                            )
                            .draggable(model.dragPayload(for: item))
                            .id(item.id)

                            if let activeStack {
                                card.dropDestination(for: WinnelItemDragID.self) { dropped, _ in
                                    guard let dragged = dropped.first,
                                          dragged.isValidLocalDrag,
                                          dragged.itemID != item.id,
                                          activeStack.memberships.contains(where: { $0.itemID == dragged.itemID }) else { return false }
                                    model.moveStackItem(stackID: activeStack.id, itemID: dragged.itemID, toTargetID: item.id)
                                    return true
                                }
                            } else {
                                card
                            }
                        }
                    }
                    .padding(20)
                }
                .focusable()
                .focused($gridFocused)
                .focusEffectDisabled()
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(gridFocused ? WinnelStyle.accent.opacity(0.6) : Color.clear, lineWidth: 2)
                        .padding(4)
                        .allowsHitTesting(false)
                )
                .onKeyPress(.leftArrow) {
                    guard !model.editsLocked else { return .ignored }
                    moveLibrarySelection(by: -1); return .handled
                }
                .onKeyPress(.rightArrow) {
                    guard !model.editsLocked else { return .ignored }
                    moveLibrarySelection(by: 1); return .handled
                }
                .onKeyPress(.upArrow) {
                    guard !model.editsLocked else { return .ignored }
                    moveLibrarySelection(by: -gridColumns); return .handled
                }
                .onKeyPress(.downArrow) {
                    guard !model.editsLocked else { return .ignored }
                    moveLibrarySelection(by: gridColumns); return .handled
                }
                .onKeyPress(.space) {
                    guard !model.editsLocked, !items.isEmpty else { return .ignored }
                    if memberID == nil { memberID = items[0].id; inspectorVisible = true }
                    else { inspectorVisible.toggle() }
                    return .handled
                }
                .onKeyPress(.return) {
                    guard !model.editsLocked else { return .ignored }
                    if let current = memberID, items.contains(where: { $0.id == current }) {
                        model.copyItem(current, dismissPalette: false)
                    } else if let first = items.first {
                        memberID = first.id; inspectorVisible = true
                    } else { return .ignored }
                    return .handled
                }
                .accessibilityLabel(activeStack != nil ? String(localized: "Ordered stack cards", bundle: L10n.bundle) : String(localized: "Clipboard cards", bundle: L10n.bundle))
                .accessibilityHint(activeStack != nil ? String(localized: "Use arrow keys to select a card and open it in the inspector. Drag cards or use Option-Command-Up or Down Arrow to reorder.", bundle: L10n.bundle) : String(localized: "Use arrow keys to select a card, Space to toggle the inspector, or Return to copy.", bundle: L10n.bundle))
                .onAppear {
                    gridColumns = cols
                    if let memberID { proxy.scrollTo(memberID, anchor: .center) }
                }
                .onChange(of: cols) { _, newCols in gridColumns = newCols }
                .onChange(of: memberID) { _, id in if let id { proxy.scrollTo(id, anchor: .center) } }
                .onChange(of: inspectorVisible) { _, _ in if let memberID { proxy.scrollTo(memberID, anchor: .center) } }
            }
        }
    }
    private func moveLibrarySelection(by delta: Int) {
        let items = displayedItems
        guard !items.isEmpty else { return }
        if let current = memberID, let idx = items.firstIndex(where: { $0.id == current }) {
            let next = min(max(idx + delta, 0), items.count - 1)
            memberID = items[next].id
        } else {
            memberID = delta >= 0 ? items[0].id : items[items.count - 1].id
        }
        inspectorVisible = true
    }
    private func moveLibrarySnippetSelection(by delta: Int) {
        let snippets = displayedSnippets
        guard !snippets.isEmpty else { return }
        if let current = model.librarySelectedSnippetID, let idx = snippets.firstIndex(where: { $0.id == current }) {
            let next = min(max(idx + delta, 0), snippets.count - 1)
            model.librarySelectedSnippetID = snippets[next].id
        } else {
            model.librarySelectedSnippetID = delta >= 0 ? snippets[0].id : snippets[snippets.count - 1].id
        }
        inspectorVisible = true
    }

    private var memberList: some View {
        let items = displayedItems
        let activeStack = stack
        return List(selection: $memberID) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let stackIndex = activeStack?.memberships.firstIndex(where: { $0.itemID == item.id })
                let hasLink = activeStack?.memberships.first(where: { $0.itemID == item.id })?.associatedURL != nil
                HStack(alignment: .center, spacing: 10) {
                    if let stackIndex {
                        Text(String(localized: "\(stackIndex + 1)", bundle: L10n.bundle)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 22)
                    }
                    ItemRow(
                        item: item,
                        query: model.librarySearchQuery,
                        isSelected: memberID == item.id,
                        textScale: textScale,
                        thumbnail: model.cardThumbnails[item.id],
                        matchedInOCR: model.libraryOCRMatchedIDs.contains(item.id)
                    )
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { model.copyItem(item.id, dismissPalette: false) }
                        .draggable(model.dragPayload(for: item))
                        .onAppear { if item.kind == .image { model.requestCardThumbnail(item.id) } }
                    if hasLink { Image(systemName: "link").font(.caption).foregroundStyle(.secondary) }
                    if let stackID = activeStack?.id, let stackIndex, let total = activeStack?.memberships.count {
                        reorderButtons(stackID: stackID, itemID: item.id, index: stackIndex, count: total)
                    }
                }
                .tag(item.id)
                .padding(.vertical, 2)
                .listRowSeparator(.hidden)
                .contextMenu {
                    Button(model.willAutomaticallyCopyAsPlainText(item) ? String(localized: "Copy as Plain Text", bundle: L10n.bundle) : String(localized: "Copy", bundle: L10n.bundle)) { model.copyItem(item.id, dismissPalette: false) }
                    if model.willAutomaticallyCopyAsPlainText(item) {
                        Button(String(localized: "Copy Original Format", bundle: L10n.bundle)) { model.copyItem(item.id, asPlainText: false, dismissPalette: false) }
                    }
                    Button(String(localized: "Copy & Pin", bundle: L10n.bundle)) { model.copyAndPinItem(item.id, dismissPalette: false) }
                    Button(String(localized: "Copy & Delete", bundle: L10n.bundle)) { requestLibraryCopyAndDelete(item) }
                    if model.canCopyPlainText(item) {
                        if !model.willAutomaticallyCopyAsPlainText(item) {
                            Button(String(localized: "Copy as Plain Text", bundle: L10n.bundle)) { model.copyItem(item.id, asPlainText: true, dismissPalette: false) }
                        }
                        if model.canCopyAsCodeBlock(item) {
                            Button(String(localized: "Copy as Code Block", bundle: L10n.bundle)) { model.copyAsCodeBlock(item.id) }
                        }
                        Menu(String(localized: "Copy Transformed", bundle: L10n.bundle)) {
                            GroupedTransformMenuItems { transform in model.copyItem(item.id, transform: transform, dismissPalette: false) }
                        }
                    }
                    Divider()
                    Button(String(localized: "Edit Note & Tags…", bundle: L10n.bundle)) { annotateTarget = ItemSheetTarget(id: item.id) }
                    Button(item.isPinned ? String(localized: "Unpin", bundle: L10n.bundle) : String(localized: "Pin", bundle: L10n.bundle)) { requestTogglePin(item) }
                    if model.effectiveDropShelfEnabled {
                        Button(String(localized: "Add to Drop Shelf", bundle: L10n.bundle)) { model.stageLibraryItemsToDropShelf([item.id]) }
                    }
                    if !model.state.stacks.isEmpty {
                        Menu(String(localized: "Add to Stack", bundle: L10n.bundle)) {
                            ForEach(model.state.stacks) { saved in
                                Button(saved.name) { model.addItems([item.id], toStack: saved.id) }
                            }
                        }
                    }
                    Divider()
                    Button(String(localized: "Delete Everywhere…", bundle: L10n.bundle), role: .destructive) { deleteTargetItem = item }
                }
            }
        }
        .listStyle(.plain).scrollContentBackground(.hidden)
        .accessibilityLabel(activeStack != nil ? String(localized: "Ordered stack items", bundle: L10n.bundle) : String(localized: "Clipboard items", bundle: L10n.bundle))
    }

    private func requestLibraryCopyAndDelete(_ item: ClipboardItem) {
        if model.state.isSaved(item.id) {
            copyAndDeleteApproval = model.makeSavedDeletionApproval(for: item)
        } else {
            if memberID == item.id { memberID = nil }
            model.copyAndDeleteItem(item.id, dismissPalette: false)
        }
    }

    private func reorderButtons(stackID: UUID, itemID: UUID, index: Int, count: Int) -> some View {
        HStack(spacing: 6) {
            Button { move(stackID: stackID, itemID: itemID, by: -1) } label: { Image(systemName: "arrow.up") }
                .disabled(index == 0).accessibilityLabel(String(localized: "Move item \(index + 1) up", bundle: L10n.bundle))
            Button { move(stackID: stackID, itemID: itemID, by: 1) } label: { Image(systemName: "arrow.down") }
                .disabled(index + 1 == count).accessibilityLabel(String(localized: "Move item \(index + 1) down", bundle: L10n.bundle))
        }.buttonStyle(.borderless)
    }

    // MARK: Sleek Collapsible Inspector

    @ViewBuilder private var memberDetail: some View {
        if let item = selectedMember {
            let position = stack?.memberships.firstIndex { $0.itemID == item.id }
            let count = stack?.memberships.count ?? 0
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    ClipTypeBadge(kind: item.kind, size: 22)
                    Text(position.map { String(localized: "Item \($0 + 1) of \(count)", bundle: L10n.bundle) } ?? item.kind.label)
                        .font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    if !model.state.stacks.isEmpty {
                        Menu {
                            ForEach(model.state.stacks) { saved in
                                Button(saved.name) { model.addItems([item.id], toStack: saved.id) }
                            }
                        } label: {
                            Image(systemName: "plus.rectangle.on.rectangle").font(.system(size: 12))
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .tint(.secondary)
                        .help(String(localized: "Add to stack", bundle: L10n.bundle))
                        .accessibilityLabel(String(localized: "Add to stack", bundle: L10n.bundle))
                    }
                    Button { requestTogglePin(item) } label: {
                        Image(systemName: item.isPinned ? "pin.fill" : "pin").font(.system(size: 12))
                    }.buttonStyle(.borderless).accessibilityLabel(item.isPinned ? String(localized: "Unpin", bundle: L10n.bundle) : String(localized: "Pin", bundle: L10n.bundle))
                    Button { deleteTargetItem = item } label: {
                        Image(systemName: "trash").font(.system(size: 12))
                    }.buttonStyle(.borderless).accessibilityLabel(String(localized: "Delete Everywhere…", bundle: L10n.bundle))
                    Button { inspectorVisible = false } label: {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                    }.buttonStyle(.borderless).foregroundStyle(.secondary).accessibilityLabel(String(localized: "Close inspector", bundle: L10n.bundle))
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                Divider().opacity(0.6)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 10) {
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
                        }
                        .font(.system(size: 13))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(WinnelStyle.cardSurface(for: scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(WinnelStyle.cardBorder(for: scheme), lineWidth: 0.75))

                        ItemMetadataView(item: item, keptLabel: keptLabel(item))
                        HStack(spacing: 8) {
                            Button { annotateTarget = ItemSheetTarget(id: item.id) } label: {
                                Label(item.hasAnnotations ? String(localized: "Edit Note & Tags…", bundle: L10n.bundle) : String(localized: "Add Note or Tags…", bundle: L10n.bundle), systemImage: "tag")
                            }.controlSize(.small)
                        }
                        let others = model.state.affectedStacks(for: item.id).filter { $0.id != activeStackID }.map(\.name)
                        if !others.isEmpty {
                            Text(String(localized: "Also in \(others.joined(separator: ", "))", bundle: L10n.bundle))
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        if let activeStack = stack {
                            Divider().opacity(0.6)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(String(localized: "Source link", bundle: L10n.bundle)).font(.system(size: 12, weight: .semibold))
                                if let url = activeStack.memberships.first(where: { $0.itemID == item.id })?.associatedURL {
                                    Text(url).textSelection(.enabled).font(.system(size: 12))
                                }
                                Text(String(localized: "For citations. Winnel only uses links you add, and never looks one up.", bundle: L10n.bundle))
                                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                Button(activeStack.memberships.first(where: { $0.itemID == item.id })?.associatedURL == nil ? String(localized: "Add Link…", bundle: L10n.bundle) : String(localized: "Change Link…", bundle: L10n.bundle)) { associationTarget = AssociationTarget(stackID: activeStack.id, itemID: item.id) }
                            }
                            VStack(alignment: .leading, spacing: 6) {
                                Text(String(localized: "Order", bundle: L10n.bundle)).font(.system(size: 12, weight: .semibold))
                                HStack(spacing: 6) {
                                    Button(String(localized: "Move Up", bundle: L10n.bundle)) { moveSelected(by: -1) }.disabled(position == 0)
                                    Button(String(localized: "Move Down", bundle: L10n.bundle)) { moveSelected(by: 1) }.disabled(position.map { $0 + 1 >= count } ?? true)
                                }
                                Text(String(localized: "Drag cards or press Option-Command-Up or Down Arrow.", bundle: L10n.bundle)).font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            Divider().opacity(0.6)
                            VStack(alignment: .leading, spacing: 6) {
                                Button(String(localized: "Remove from This Stack", bundle: L10n.bundle)) {
                                    if model.stackRemovalWouldRemove(stackID: activeStack.id, itemID: item.id) { confirmRemoveMember = true }
                                    else { removeSelectedMember() }
                                }
                                Text(String(localized: "Other stack memberships and pins remain.", bundle: L10n.bundle)).font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                        }
                    }.padding(16)
                }

                Divider().opacity(0.6)
                HStack(spacing: 8) {
                    Button { model.copyItem(item.id, dismissPalette: false) } label: {
                        Label(String(localized: "Copy to Clipboard", bundle: L10n.bundle), systemImage: "doc.on.doc")
                            .font(.system(size: 12.5, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    if model.canCopyPlainText(item) {
                        Menu {
                            Button(String(localized: "Copy & Pin", bundle: L10n.bundle)) { model.copyAndPinItem(item.id, dismissPalette: false) }
                            Button(String(localized: "Copy as Plain Text", bundle: L10n.bundle)) { model.copyItem(item.id, asPlainText: true, dismissPalette: false) }
                            Divider()
                            GroupedTransformMenuItems { transform in
                                model.copyItem(item.id, transform: transform, dismissPalette: false)
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 30, height: 28)
                                .background(WinnelStyle.inactivePill(for: scheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .tint(.primary)
                        .help(String(localized: "Copy & Pin, plain text or transformed", bundle: L10n.bundle))
                        .accessibilityLabel(String(localized: "More copy options", bundle: L10n.bundle))
                    } else {
                        Button { model.copyAndPinItem(item.id, dismissPalette: false) } label: {
                            Image(systemName: "pin")
                                .font(.system(size: 11.5, weight: .semibold))
                                .frame(width: 30, height: 28)
                                .background(WinnelStyle.inactivePill(for: scheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Copy & Pin", bundle: L10n.bundle))
                        .accessibilityLabel(String(localized: "Copy & Pin", bundle: L10n.bundle))
                    }
                }
                .padding(14)
            }
        } else {
            EmptyLibraryView(
                title: String(localized: "Inspect an item", bundle: L10n.bundle),
                description: String(localized: "Select any card to preview it, copy formats, pin it or organize it into stacks.", bundle: L10n.bundle),
                symbol: "doc.text.magnifyingglass"
            )
        }
    }

    @ViewBuilder private var snippetDetail: some View {
        if let snippet = selectedSnippet {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text").font(.system(size: 13, weight: .semibold)).foregroundStyle(WinnelStyle.accent).accessibilityHidden(true)
                    Text(snippet.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                    Spacer()
                    Button { snippetEditorTarget = .edit(snippet.id) } label: {
                        Image(systemName: "pencil").font(.system(size: 12))
                    }.buttonStyle(.borderless).accessibilityLabel(String(localized: "Edit Snippet…", bundle: L10n.bundle))
                    Button { deleteSnippetTarget = snippet } label: {
                        Image(systemName: "trash").font(.system(size: 12))
                    }.buttonStyle(.borderless).accessibilityLabel(String(localized: "Delete Snippet…", bundle: L10n.bundle))
                    Button { inspectorVisible = false } label: {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                    }.buttonStyle(.borderless).foregroundStyle(.secondary).accessibilityLabel(String(localized: "Close inspector", bundle: L10n.bundle))
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                Divider().opacity(0.6)
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(WinnelStyle.displayText(snippet.body))
                            .font(.system(size: 12.5, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .background(WinnelStyle.cardSurface(for: scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(WinnelStyle.cardBorder(for: scheme), lineWidth: 0.75))

                        if let folder = snippet.folder, !folder.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(String(localized: "FOLDER", bundle: L10n.bundle)).font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(.secondary)
                                Label(folder, systemImage: "folder").font(.system(size: 12))
                            }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(String(localized: "UPDATED", bundle: L10n.bundle)).font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(.secondary)
                            Text(snippet.updatedAt.formatted(date: .abbreviated, time: .shortened)).font(.system(size: 12))
                        }
                        if SnippetRenderer.containsClipboardPlaceholder(snippet.body) {
                            Label(String(localized: "Uses {{clipboard}}: inserts plain text only and skips private or excluded copies.", bundle: L10n.bundle), systemImage: "shield")
                                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }.padding(16)
                }
                Divider().opacity(0.6)
                HStack(spacing: 8) {
                    Button { model.copySnippet(snippet, surface: .library, dismissPalette: false) } label: {
                        Label(String(localized: "Copy Snippet", bundle: L10n.bundle), systemImage: "doc.on.doc")
                            .font(.system(size: 12.5, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                }
                .padding(14)
            }
        } else {
            EmptyLibraryView(
                title: String(localized: "Inspect a snippet", bundle: L10n.bundle),
                description: String(localized: "Select a snippet to preview its template, edit it, or copy its rendered output.", bundle: L10n.bundle),
                symbol: "doc.text"
            )
        }
    }

    private func keptLabel(_ item: ClipboardItem) -> String {
        if model.state.isSaved(item.id) { return String(localized: "Until you remove it", bundle: L10n.bundle) }
        if model.state.settings.retention == .ramOnly { return String(localized: "Until Winnel quits", bundle: L10n.bundle) }
        return String(localized: "Up to \(model.state.settings.retention.label), or until \(model.state.settings.recentLimit) newer copies", bundle: L10n.bundle)
    }

    private func syncInspectedItem() {
        model.libraryInspectedItemID = inspectorVisible ? selectedMember?.id : nil
    }
    private func requestTogglePin(_ item: ClipboardItem) {
        if item.isPinned && model.unpinWouldRemove(item.id) { unpinTargetItem = item } else { model.togglePin(item.id) }
    }
    private func removeSelectedMember() { if let id = activeStackID, let itemID = memberID { model.removeFromStack(id, itemID: itemID) }; memberID = nil }
    private func selectWholeStack() { let ids = stack?.memberships.map(\.itemID) ?? []; model.selectedIDs = Set(ids); model.selectionOrder = ids }
    private func move(stackID: UUID, itemID: UUID, by offset: Int) {
        guard !model.editsLocked else { return }
        model.moveStackItem(stackID: stackID, itemID: itemID, by: offset)
    }
}

private struct LibraryObserversModifier: ViewModifier {
    @ObservedObject var model: AppModel
    @Binding var scope: LibraryScope
    @Binding var memberID: UUID?
    @Binding var tagFilter: String?
    @Binding var inspectorVisible: Bool
    let displayedItemIDs: [UUID]
    let displayedSnippetIDs: [UUID]
    @Binding var combineTarget: CombineSheetTarget?
    @Binding var exportTarget: LibraryView.StackSheetTarget?
    @Binding var renameTarget: LibraryView.StackSheetTarget?
    @Binding var associationTarget: LibraryView.AssociationTarget?
    @Binding var deleteStackTarget: LibraryView.StackSheetTarget?
    @Binding var annotateTarget: ItemSheetTarget?
    @Binding var snippetEditorTarget: SnippetSheetTarget?
    @Binding var deleteSnippetTarget: SavedSnippet?
    let syncInspectedItem: () -> Void

    func body(content: Content) -> some View {
        content
            .onAppear {
                model.libraryViewingSnippets = (scope == .snippets)
                syncInspectedItem()
            }
            .onChange(of: model.libraryOpenCount) { _, _ in
                model.libraryViewingSnippets = (scope == .snippets)
                syncInspectedItem()
            }
            .onDisappear {
                model.handleLibraryWindowClosed()
            }
            .onChange(of: inspectorVisible) { _, _ in syncInspectedItem() }
            .onChange(of: displayedItemIDs) { _, ids in
                if let current = memberID, !ids.contains(current) {
                    memberID = nil
                    model.clearSelectionIfMatching(current)
                }
                syncInspectedItem()
            }
            .onChange(of: displayedSnippetIDs) { _, ids in
                if let current = model.librarySelectedSnippetID, !ids.contains(current) {
                    model.librarySelectedSnippetID = nil
                }
            }
            .onChange(of: model.state.stacks.map(\.id)) { _, ids in
                if let target = combineTarget, let stackID = target.stackID, !ids.contains(stackID) { combineTarget = nil }
                if let target = exportTarget, !ids.contains(target.id) { exportTarget = nil }
                if let target = renameTarget, !ids.contains(target.id) { renameTarget = nil }
                if let target = associationTarget, !ids.contains(target.stackID) { associationTarget = nil }
                if let target = deleteStackTarget, !ids.contains(target.id) { deleteStackTarget = nil }
                if case .stack(let current) = scope, !ids.contains(current) {
                    scope = ids.first.map { .stack($0) } ?? .recent
                }
            }
            .onChange(of: model.state.effectiveSmartCollections.map(\.id)) { _, ids in
                if case .smartCollection(let current) = scope, !ids.contains(current) {
                    scope = .recent
                }
            }
            .onChange(of: memberID) { _, id in
                guard let id, displayedItemIDs.contains(id) else {
                    syncInspectedItem()
                    return
                }
                model.selectedIDs = [id]; model.selectionOrder = [id]
                inspectorVisible = true
                model.libraryInspectedItemID = id
            }
            .onChange(of: model.selectedIDs) { _, ids in
                if let memberID, ids != [memberID] { self.memberID = nil }
                syncInspectedItem()
            }
            .onChange(of: scope) { _, newScope in
                model.libraryViewingSnippets = (newScope == .snippets)
                if let current = memberID {
                    memberID = nil
                    model.clearSelectionIfMatching(current)
                }
                if newScope != .snippets { model.librarySelectedSnippetID = nil }
                syncInspectedItem()
            }
            .onChange(of: model.availableTags) { _, tags in
                if let current = tagFilter, !tags.contains(current) { tagFilter = nil }
            }
            .onChange(of: model.editorInvalidationGeneration) { _, _ in
                annotateTarget = nil
                snippetEditorTarget = nil
                deleteSnippetTarget = nil
            }
    }
}

private struct LibrarySheetsModifier: ViewModifier {
    @ObservedObject var model: AppModel
    @Binding var create: Bool
    @Binding var renameTarget: LibraryView.StackSheetTarget?
    @Binding var associationTarget: LibraryView.AssociationTarget?
    @Binding var annotateTarget: ItemSheetTarget?
    @Binding var snippetEditorTarget: SnippetSheetTarget?
    @Binding var combineTarget: CombineSheetTarget?
    @Binding var exportTarget: LibraryView.StackSheetTarget?
    @State private var presentedSnippetPrompt: SnippetPromptRequest?

    func body(content: Content) -> some View {
        content
            .onChange(of: model.pendingSnippetPrompt, initial: true) { _, new in
                presentedSnippetPrompt = new?.surface == .library ? new : nil
            }
            .sheet(isPresented: $create) {
                NamedTextSheet(title: String(localized: "New saved stack", bundle: L10n.bundle), fieldLabel: String(localized: "Stack name", bundle: L10n.bundle), actionLabel: String(localized: "Create stack", bundle: L10n.bundle), initialValue: "") { name in
                    model.selectedIDs = []; model.selectionOrder = []; model.createStack(name: name)
                }
            }
            .sheet(item: $renameTarget) { target in
                NamedTextSheet(title: String(localized: "Rename stack", bundle: L10n.bundle), fieldLabel: String(localized: "Stack name", bundle: L10n.bundle), actionLabel: String(localized: "Save", bundle: L10n.bundle), initialValue: model.state.stacks.first(where: { $0.id == target.id })?.name ?? "") {
                    model.renameStack(target.id, name: $0)
                }
            }
            .sheet(item: $associationTarget) { target in
                AssociationSheet(model: model, stackID: target.stackID, itemID: target.itemID)
            }
            .sheet(item: $annotateTarget) { target in
                AnnotationEditorSheet(model: model, itemID: target.id)
            }
            .sheet(item: $snippetEditorTarget) { target in
                SnippetEditorSheet(model: model, target: target)
            }
            .sheet(item: $combineTarget) { target in
                CombinationSheet(model: model, initialToken: target.id, stackID: target.stackID)
            }
            .sheet(item: $exportTarget) { target in
                ExportOptionsSheet(model: model, stackID: target.id)
            }
            .sheet(item: $presentedSnippetPrompt) { request in
                SnippetPromptSheet(model: model, request: request)
            }
    }
}

private struct LibraryAlertsModifier: ViewModifier {
    @ObservedObject var model: AppModel
    @Binding var scope: LibraryScope
    @Binding var memberID: UUID?
    @Binding var deleteSnippetTarget: SavedSnippet?
    @Binding var deleteStackTarget: LibraryView.StackSheetTarget?
    @Binding var unpinTargetItem: ClipboardItem?
    @Binding var confirmRemoveMember: Bool
    @Binding var deleteTargetItem: ClipboardItem?
    @Binding var copyAndDeleteApproval: SavedDeletionApproval?
    let removeSelectedMember: () -> Void

    func body(content: Content) -> some View {
        content
            .alert(String(localized: "Delete this snippet?", bundle: L10n.bundle), isPresented: Binding(get: { deleteSnippetTarget != nil }, set: { if !$0 { deleteSnippetTarget = nil } })) {
                Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) { deleteSnippetTarget = nil }
                Button(String(localized: "Delete Snippet", bundle: L10n.bundle), role: .destructive) {
                    if let snippet = deleteSnippetTarget {
                        if model.librarySelectedSnippetID == snippet.id { model.librarySelectedSnippetID = nil }
                        model.deleteSnippet(snippet.id, expectedUpdatedAt: snippet.updatedAt)
                    }
                    deleteSnippetTarget = nil
                }
            } message: {
                if let snippet = deleteSnippetTarget {
                    Text(String(localized: "Remove “\(snippet.title)” from your saved local snippets.", bundle: L10n.bundle))
                }
            }
            .alert(String(localized: "Delete this stack?", bundle: L10n.bundle), isPresented: Binding(get: { deleteStackTarget != nil }, set: { if !$0 { deleteStackTarget = nil } })) {
                Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) { deleteStackTarget = nil }
                Button(String(localized: "Delete stack", bundle: L10n.bundle), role: .destructive) {
                    if let target = deleteStackTarget {
                        model.deleteStack(target.id)
                        if case .stack(let current) = scope, current == target.id { scope = .recent }
                    }
                    deleteStackTarget = nil
                }
            } message: {
                let removed = deleteStackTarget.map { model.itemsRemovedByDeletingStack($0.id) } ?? 0
                let affectedRules = deleteStackTarget.map { target in
                    model.state.settings.effectiveAutoStackRules.filter { $0.targetStackID == target.id }.count
                } ?? 0
                let baseMessage = affectedRules > 0
                    ? String(localized: "This stack and \(affectedRules) auto-stack rule(s) targeting it will be removed. Pins, other stack memberships and eligible recent items remain.", bundle: L10n.bundle)
                    : String(localized: "Only this stack is removed. Pins, other stack memberships and eligible recent items remain.", bundle: L10n.bundle)
                Text(baseMessage + (removed > 0 ? String(localized: " Items with no remaining saved reference or eligible recent copy will also be removed from Winnel. Items to remove: \(removed).", bundle: L10n.bundle) : ""))
            }
            .alert(String(localized: "Unpin and remove this item?", bundle: L10n.bundle), isPresented: Binding(get: { unpinTargetItem != nil }, set: { if !$0 { unpinTargetItem = nil } })) {
                Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) { unpinTargetItem = nil }
                Button(String(localized: "Unpin and remove", bundle: L10n.bundle), role: .destructive) {
                    if let item = unpinTargetItem { model.setPinned(item.id, false, confirmedRemoval: true) }
                    unpinTargetItem = nil
                }
            } message: { Text(String(localized: "It has no other saved reference and is no longer kept in recent history, so unpinning removes it from Winnel.", bundle: L10n.bundle)) }
            .alert(String(localized: "Remove from stack and delete?", bundle: L10n.bundle), isPresented: $confirmRemoveMember) {
                Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) {}
                Button(String(localized: "Remove", bundle: L10n.bundle), role: .destructive) { removeSelectedMember() }
            } message: { Text(String(localized: "This is the item's last saved reference and it is no longer kept in recent history, so it will be removed from Winnel.", bundle: L10n.bundle)) }
            .alert(String(localized: "Delete this item everywhere?", bundle: L10n.bundle), isPresented: Binding(get: { deleteTargetItem != nil }, set: { if !$0 { deleteTargetItem = nil } })) {
                Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) { deleteTargetItem = nil }
                Button(String(localized: "Delete everywhere", bundle: L10n.bundle), role: .destructive) {
                    if let item = deleteTargetItem {
                        if memberID == item.id { memberID = nil }
                        model.deleteEverywhere(item.id)
                    }
                    deleteTargetItem = nil
                }
            } message: {
                let names = deleteTargetItem.map { model.state.affectedStacks(for: $0.id).map(\.name).joined(separator: ", ") } ?? ""
                Text(String(localized: "Remove from recent history, pins and all affected stacks: \(names.isEmpty ? String(localized: "None", bundle: L10n.bundle) : names). Original files and exports remain.", bundle: L10n.bundle))
            }
            .alert(String(localized: "Copy and delete this saved item?", bundle: L10n.bundle), isPresented: Binding(get: { copyAndDeleteApproval != nil }, set: { if !$0 { copyAndDeleteApproval = nil } })) {
                Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) { copyAndDeleteApproval = nil }
                Button(String(localized: "Copy & Delete Everywhere", bundle: L10n.bundle), role: .destructive) {
                    if let approval = copyAndDeleteApproval {
                        if memberID == approval.id { memberID = nil }
                        model.copyAndDeleteItem(approval.id, savedApproval: approval, dismissPalette: false)
                    }
                    copyAndDeleteApproval = nil
                }
            } message: {
                if let approval = copyAndDeleteApproval {
                    let names = approval.affectedStackNames
                    Text(String(localized: "This copies the item to your clipboard first, then removes it from pins and affected stacks: \(names.isEmpty ? String(localized: "None", bundle: L10n.bundle) : names.joined(separator: ", ")).", bundle: L10n.bundle))
                }
            }
    }
}

extension SavedStack {
    /// A stable colour per stack, derived from its identifier so nothing new is stored.
    var tint: Color {
        let palette: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .indigo, .red]
        let sum = withUnsafeBytes(of: id.uuid) { $0.reduce(0) { $0 &+ Int($1) } }
        return palette[sum % palette.count]
    }
}

struct AssociationSheet: View {
    @ObservedObject var model: AppModel
    let stackID: UUID?
    let itemID: UUID?
    @State private var url = ""
    @Environment(\.dismiss) private var dismiss
    private var valid: Bool { guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased() else { return false }; return ["http", "https", "mailto"].contains(scheme) }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            WinnelSectionHeader(title: String(localized: "Associate a URL", bundle: L10n.bundle), subtitle: String(localized: "Provide the source link yourself. This association belongs only to this stack membership.", bundle: L10n.bundle), symbol: "link")
            TextField(text: $url, prompt: Text(verbatim: "https://example.com/source")) { Text(String(localized: "Associated URL", bundle: L10n.bundle)) }.textFieldStyle(.roundedBorder).accessibilityLabel(String(localized: "Associated URL", bundle: L10n.bundle))
            if !url.isEmpty && !valid { Text(String(localized: "Enter an HTTP, HTTPS or mailto URL.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.red) }
            HStack { Button(String(localized: "Remove association", bundle: L10n.bundle)) { save(nil) }; Spacer(); Button(String(localized: "Cancel", bundle: L10n.bundle)) { dismiss() }.keyboardShortcut(.cancelAction); Button(String(localized: "Save link", bundle: L10n.bundle)) { save(url) }.keyboardShortcut(.defaultAction).disabled(!valid) }
        }.padding(24).frame(minWidth: 450).onAppear { url = model.state.stacks.first { $0.id == stackID }?.memberships.first { $0.itemID == itemID }?.associatedURL ?? "" }
    }
    private func save(_ value: String?) { if let stackID, let itemID { model.associateURL(stackID: stackID, itemID: itemID, url: value) }; dismiss() }
}
