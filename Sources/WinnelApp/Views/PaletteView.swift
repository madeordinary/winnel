import SwiftUI
import WinnelCore
import WinnelPlatform

/// The palette is one glass panel (drawn by its window) holding content on solid paper:
/// search, scopes and type filters, results grouped by day, a preview and a footer of next keys.
struct PaletteView: View {
    @ObservedObject var model: AppModel
    @State private var createStack = false
    @State private var combine = false
    @State private var orderSelection = false
    @State private var export = false
    @State private var showActions = false
    @State private var deleteItems: [ClipboardItem] = []
    @State private var unpinItem: ClipboardItem?
    @FocusState private var searchFocused: Bool
    var body: some View {
        VStack(spacing: 0) {
            searchBar
            filterBar
            Divider().opacity(0.7)
            if model.editsLocked && model.recoveryMessage != nil {
                ScrollView { RecoveryView(model: model).frame(maxWidth: .infinity, alignment: .leading) }
                Divider().opacity(0.7)
                HStack { closeButton; Spacer() }.padding(.leading, 18).padding(.trailing, 12).frame(minHeight: 46)
            } else {
                // A readable library in recovery (full, or cleanup unfinished) keeps its list so
                // pins and recent items can still be removed to free space.
                if model.recoveryMessage != nil { RecoveryView(model: model).frame(maxWidth: .infinity, alignment: .leading); Divider() }
                if model.clipboardAccessStatus != .allowed { ClipboardAccessView(model: model, compact: true).padding(16); Divider() }
                HStack(spacing: 0) {
                    itemList.frame(minWidth: 160, idealWidth: 320, maxWidth: 380)
                    Divider().opacity(0.7)
                    detail.frame(minWidth: 180, maxWidth: .infinity)
                }
                Divider().opacity(0.7)
                footer
                if model.queue != nil { Divider().opacity(0.7); QueueStatusView(model: model).padding(.horizontal, 16).padding(.vertical, 10) }
            }
        }
        .frame(minWidth: 380, minHeight: 280)
        .background(Color.clear)
        .tint(WinnelStyle.accent)
        .background(shortcutButtons)
        .onAppear { model.refreshClipboardAccessStatus(); searchFocused = model.recoveryMessage == nil }
        // The panel and its view persist between openings, so each opening asks for focus again.
        .onChange(of: model.paletteOpenCount) { _, _ in model.refreshClipboardAccessStatus(); searchFocused = model.recoveryMessage == nil }
        .onChange(of: model.recoveryMessage) { _, message in
            if message != nil {
                createStack = false; combine = false; orderSelection = false; export = false; showActions = false; deleteItems = []; unpinItem = nil
                searchFocused = false
            }
        }
        .onChange(of: model.selectedIDs) { old, new in
            model.selectionOrder = model.selectionOrder.filter { new.contains($0) } + model.visibleItems.filter { new.contains($0.id) && !old.contains($0.id) && !model.selectionOrder.contains($0.id) }.map(\.id)
        }
        // Initial as well, so a newly created palette shows the selection it inherits.
        .onChange(of: model.selectedItems.first?.id, initial: true) { _, id in
            if let id, id != model.previewTargetID { model.loadPreview(id) }
        }
        .onExitCommand { model.cancelPendingClipboardAction(); model.cancelQueue(); model.onDismissPalette?() }
        .sheet(isPresented: $createStack) { NamedTextSheet(title: String(localized: "Create a saved stack", bundle: L10n.bundle), fieldLabel: String(localized: "Stack name", bundle: L10n.bundle), actionLabel: String(localized: "Create stack", bundle: L10n.bundle), initialValue: "") { model.createStack(name: $0) } }
        .sheet(isPresented: $combine) { CombinationSheet(model: model) }
        .sheet(isPresented: $orderSelection) { SelectionOrderSheet(model: model) }
        .sheet(isPresented: $export) { ExportOptionsSheet(model: model) }
        .alert(deleteItems.count > 1 ? String(localized: "Delete \(deleteItems.count) items everywhere?", bundle: L10n.bundle) : String(localized: "Delete everywhere?", bundle: L10n.bundle), isPresented: Binding(get: { !deleteItems.isEmpty }, set: { if !$0 { deleteItems = [] } })) {
            Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) { deleteItems = [] }
            Button(deleteItems.count > 1 ? String(localized: "Delete \(deleteItems.count) items", bundle: L10n.bundle) : String(localized: "Delete everywhere", bundle: L10n.bundle), role: .destructive) { model.deleteEverywhere(deleteItems.map(\.id)); deleteItems = [] }
        } message: {
            let names = Array(Set(deleteItems.flatMap { model.state.affectedStacks(for: $0.id).map(\.name) })).sorted()
            Text(String(localized: "Remove the selection from recent history and pins. Items to remove: \(deleteItems.count). Affected stacks: \(names.isEmpty ? String(localized: "None", bundle: L10n.bundle) : names.joined(separator: ", ")). Original files and the system clipboard remain.", bundle: L10n.bundle))
        }
        .alert(String(localized: "Unpin and remove this item?", bundle: L10n.bundle), isPresented: Binding(get: { unpinItem != nil }, set: { if !$0 { unpinItem = nil } })) {
            Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) { unpinItem = nil }
            Button(String(localized: "Unpin and remove", bundle: L10n.bundle), role: .destructive) { if let item = unpinItem { model.togglePin(item.id) }; unpinItem = nil }
        } message: { Text(String(localized: "It has no other saved reference and is no longer kept in recent history, so unpinning removes it from Winnel.", bundle: L10n.bundle)) }
    }

    // MARK: Header

    private var searchBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass").font(.system(size: 17, weight: .medium)).foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(String(localized: "Search your clipboard", bundle: L10n.bundle), text: $model.searchQuery)
                .textFieldStyle(.plain).font(.system(size: 20)).focused($searchFocused)
                .onSubmit { submit() }
                .onKeyPress(.downArrow) { guard !isComposingText else { return .ignored }; model.moveVisibleSelection(by: 1); return .handled }
                .onKeyPress(.upArrow) { guard !isComposingText else { return .ignored }; model.moveVisibleSelection(by: -1); return .handled }
                .accessibilityLabel(String(localized: "Search clipboard library", bundle: L10n.bundle))
                .accessibilityHint(String(localized: "Up and Down Arrow choose a result. Return uses the selected item.", bundle: L10n.bundle))
            if !model.searchQuery.isEmpty {
                Button { model.searchQuery = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).accessibilityLabel(String(localized: "Clear search", bundle: L10n.bundle))
            }
            captureMenu
        }
        .padding(.leading, 20).padding(.trailing, 14).frame(height: 56)
    }

    /// Capture state is always visible as a pill; its menu sits beside it because macOS menus
    /// don't keep a custom label's background or colour.
    private var captureMenu: some View {
        HStack(spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(captureDot).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(model.captureState.label).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).frame(height: 26)
            .background(.quaternary.opacity(0.7), in: Capsule())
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
                }
                Divider()
                Button(String(localized: "Saved stacks", bundle: L10n.bundle)) { model.onShowLibrary?() }
                Button(String(localized: "Settings", bundle: L10n.bundle)) { model.onShowSettings?() }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(String(localized: "Capture, library and settings", bundle: L10n.bundle))
        }
    }

    private var captureDot: Color { model.captureState == .active ? .green : .secondary }

    private var filterBar: some View {
        HStack(spacing: 4) {
            scopeChip(String(localized: "Recent", bundle: L10n.bundle), scope: .recent, key: "1")
            scopeChip(String(localized: "Pinned", bundle: L10n.bundle), scope: .pinned, key: "2")
            scopeChip(String(localized: "All items", bundle: L10n.bundle), scope: .all, key: "3")
            Divider().frame(height: 16).padding(.horizontal, 6)
            ForEach(ClipKind.allCases, id: \.self) { kind in
                Button { model.kindFilter = model.kindFilter == kind ? nil : kind } label: {
                    Image(systemName: kind.symbol).font(.system(size: 13, weight: .medium)).frame(width: 28, height: 24)
                        .foregroundStyle(model.kindFilter == kind ? AnyShapeStyle(WinnelStyle.accent) : AnyShapeStyle(.secondary))
                        .background(model.kindFilter == kind ? AnyShapeStyle(WinnelStyle.accent.opacity(0.14)) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain).help(String(localized: "Show only \(kind.label.lowercased())", bundle: L10n.bundle))
                .accessibilityLabel(String(localized: "Show only \(kind.label.lowercased())", bundle: L10n.bundle))
                .accessibilityAddTraits(model.kindFilter == kind ? .isSelected : [])
            }
            Spacer(minLength: 8)
            Text(model.selectedItems.count > 1 ? String(localized: "\(model.selectedItems.count) selected", bundle: L10n.bundle) : L10n.itemCount(model.visibleItems.count))
                .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
            Button { model.onShowLibrary?() } label: { Image(systemName: "square.stack").font(.system(size: 13, weight: .medium)).frame(width: 28, height: 24) }
                .buttonStyle(.plain).foregroundStyle(.secondary).help(String(localized: "Open saved stacks", bundle: L10n.bundle))
                .accessibilityLabel(String(localized: "Saved stacks", bundle: L10n.bundle))
        }
        .padding(.horizontal, 14).frame(height: 38)
        .accessibilityElement(children: .contain).accessibilityLabel(String(localized: "Browse recent, pinned, or all saved and recent items", bundle: L10n.bundle))
    }

    private func scopeChip(_ title: String, scope: LibraryScope, key: KeyEquivalent) -> some View {
        Button { model.libraryScope = scope } label: {
            Text(title).font(.system(size: 12, weight: .semibold)).padding(.horizontal, 10).frame(height: 24)
                .foregroundStyle(model.libraryScope == scope ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .background(model.libraryScope == scope ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain).keyboardShortcut(key, modifiers: .command)
        .help(String(localized: "Search always includes all saved and recent items.", bundle: L10n.bundle))
        .accessibilityAddTraits(model.libraryScope == scope ? .isSelected : [])
    }

    // MARK: Results

    /// Same order as `visibleItems` (newest first), so arrow keys and grouping always agree.
    private struct DaySection: Identifiable { let title: String; let items: [ClipboardItem]; var id: String { title } }
    private var sections: [DaySection] {
        let calendar = Calendar.current
        var today: [ClipboardItem] = [], yesterday: [ClipboardItem] = [], earlier: [ClipboardItem] = []
        for item in model.visibleItems {
            // A copy dated after now (the clock moved back) still sorts first, so it belongs in Today.
            if calendar.isDateInToday(item.copiedAt) || item.copiedAt > Date() { today.append(item) }
            else if calendar.isDateInYesterday(item.copiedAt) { yesterday.append(item) }
            else { earlier.append(item) }
        }
        return [DaySection(title: String(localized: "Today", bundle: L10n.bundle), items: today), DaySection(title: String(localized: "Yesterday", bundle: L10n.bundle), items: yesterday), DaySection(title: String(localized: "Earlier", bundle: L10n.bundle), items: earlier)].filter { !$0.items.isEmpty }
    }

    @ViewBuilder private var itemList: some View {
        if model.visibleItems.isEmpty {
            if let kind = model.kindFilter {
                VStack {
                    EmptyLibraryView(title: String(localized: "No \(kind.label.lowercased()) items", bundle: L10n.bundle), description: String(localized: "No items of this type match the current view. Choose another type or clear the filter.", bundle: L10n.bundle), symbol: kind.symbol)
                    Button(String(localized: "Show all types", bundle: L10n.bundle)) { model.kindFilter = nil }.padding(.bottom, 24)
                }
            } else {
                EmptyLibraryView(title: model.searchQuery.isEmpty ? (model.libraryScope == .pinned ? String(localized: "No pins yet", bundle: L10n.bundle) : String(localized: "A little room for what you copy", bundle: L10n.bundle)) : String(localized: "No matches", bundle: L10n.bundle), description: model.searchQuery.isEmpty ? (model.libraryScope == .pinned ? String(localized: "Pin an item to keep it beyond recent retention. Your pins appear here.", bundle: L10n.bundle) : String(localized: "Enable capture in Settings, then copy something. Saved stacks stay until you remove them.", bundle: L10n.bundle)) : String(localized: "Try a word, app name or stack name.", bundle: L10n.bundle), symbol: model.searchQuery.isEmpty ? "clipboard" : "magnifyingglass")
            }
        } else {
            let multi = model.selectedItems.count > 1
            let order = multi ? Dictionary(uniqueKeysWithValues: model.selectedItems.enumerated().map { ($1.id, $0 + 1) }) : [:]
            ScrollViewReader { proxy in
                List(selection: $model.selectedIDs) {
                    ForEach(sections) { section in
                        Section {
                            ForEach(section.items) { item in
                                ItemRow(item: item, query: model.searchQuery, isSelected: model.selectedIDs.contains(item.id), order: order[item.id])
                                    .tag(item.id).id(item.id).listRowSeparator(.hidden)
                                    .contextMenu {
                                        Button(item.isPinned ? String(localized: "Unpin", bundle: L10n.bundle) : String(localized: "Pin", bundle: L10n.bundle)) { togglePin(item) }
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
                .onChange(of: model.selectedItems.first?.id) { _, id in if let id { proxy.scrollTo(id) } }
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let item = model.selectedItems.first {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(model.selectedItems.count > 1 ? String(localized: "\(model.selectedItems.count) selected", bundle: L10n.bundle) : item.kind.label).font(.system(size: 12, weight: .semibold))
                    Spacer()
                    TimelineView(.everyMinute) { context in Text(WinnelStyle.age(item.copiedAt, now: context.date)).font(.system(size: 11)).foregroundStyle(.secondary) }
                    Button { togglePin(item) } label: { Image(systemName: item.isPinned ? "pin.fill" : "pin") }
                        .buttonStyle(.borderless).accessibilityLabel(item.isPinned ? String(localized: "Unpin item", bundle: L10n.bundle) : String(localized: "Pin item", bundle: L10n.bundle))
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        PayloadPreviewView(item: item, payload: model.previewPayload, thumbnailData: model.previewThumbnailData, thumbnailFinished: model.previewThumbnailFinished)
                    }.font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading).padding(14)
                }
                .background(WinnelStyle.paper, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(WinnelStyle.paperEdge, lineWidth: 0.5))
                ItemMetadataView(item: item, keptLabel: keptLabel(item))
                if model.selectedItems.count > 1 { Text(String(localized: "Previewing the first selected item. Review the order before combining or starting a queue.", bundle: L10n.bundle)).font(.system(size: 11)).foregroundStyle(.secondary) }
            }.padding(14)
        } else { EmptyLibraryView(title: String(localized: "Choose a copy", bundle: L10n.bundle), description: String(localized: "Inspect it here, then bring it back. Command-click to collect several items.", bundle: L10n.bundle), symbol: "rectangle.and.hand.point.up.left") }
    }

    private func keptLabel(_ item: ClipboardItem) -> String {
        if model.state.isSaved(item.id) { return String(localized: "Until you remove it", bundle: L10n.bundle) }
        if model.state.settings.retention == .ramOnly { return String(localized: "Until Winnel quits", bundle: L10n.bundle) }
        return String(localized: "Up to \(model.state.settings.retention.label), or until \(model.state.settings.recentLimit) newer copies", bundle: L10n.bundle)
    }

    // MARK: Footer and actions

    private var footer: some View {
        HStack(spacing: 8) {
            closeButton
            Text(footerText).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2).help(footerText)
                .accessibilityLabel(String(localized: "Status: \(footerText)", bundle: L10n.bundle))
            Spacer(minLength: 8)
            if model.selectedItems.count == 1 && model.canCopyPlainText {
                footerButton(String(localized: "Plain Text", bundle: L10n.bundle), key: "⇧↩", accessibility: String(localized: "Copy as Plain Text", bundle: L10n.bundle)) { model.copySelected(asPlainText: true) }
            }
            footerButton(String(localized: "Actions", bundle: L10n.bundle), key: "⌘K") { showActions = true }
                .disabled(model.selectedItems.isEmpty)
                .popover(isPresented: $showActions, arrowEdge: .top) { PaletteActionsList(actions: actions) { run($0) } }
            Button { primaryAction() } label: {
                HStack(spacing: 7) {
                    Text(primaryTitle)
                    Text(verbatim: "↩").foregroundStyle(.white.opacity(0.75)).accessibilityHidden(true)
                }.font(.system(size: 12, weight: .semibold)).padding(.horizontal, 4)
            }
            .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).controlSize(.regular)
            .disabled(model.selectedItems.isEmpty)
            .accessibilityLabel(primaryTitle)
        }
        .padding(.leading, 18).padding(.trailing, 12).frame(minHeight: 46)
    }

    /// A visible way out for pointer and VoiceOver users. Unlike Escape it leaves a queue running,
    /// so it shows no Escape hint.
    private var closeButton: some View {
        Button { model.cancelPendingClipboardAction(); model.onDismissPalette?() } label: {
            Text(String(localized: "Close", bundle: L10n.bundle)).font(.system(size: 12, weight: .medium)).padding(.horizontal, 2)
        }.controlSize(.regular).accessibilityLabel(String(localized: "Close Winnel", bundle: L10n.bundle))
    }
    private func footerButton(_ title: String, key: String, accessibility: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(verbatim: key).font(.system(size: 11)).foregroundStyle(.secondary).accessibilityHidden(true)
            }.padding(.horizontal, 2)
        }.controlSize(.regular).accessibilityLabel(accessibility ?? title)
    }

    private var footerText: String {
        if !model.status.isEmpty { return model.status }
        return String(localized: "Recent copies are kept for \(model.state.settings.retention.label)", bundle: L10n.bundle)
    }

    /// One item: the effective Copy or Paste. Several: start a Copy Next queue in the shown order.
    private var primaryTitle: String {
        if model.selectedItems.count > 1 { return String(localized: "Start Queue", bundle: L10n.bundle) }
        return model.effectiveDefaultAction == .paste ? String(localized: "Paste", bundle: L10n.bundle) : String(localized: "Copy", bundle: L10n.bundle)
    }

    private func primaryAction() {
        guard !isComposingText else { return }
        if model.selectedItems.count > 1 { model.startQueue(mode: .copy) } else { defaultAction() }
    }

    private func submit() { if !model.selectedItems.isEmpty { primaryAction() } }

    private var actions: [PaletteAction] {
        let items = model.selectedItems, single = items.count == 1
        let canCombine = Combination.canCombine(items)
        var list: [PaletteAction] = [
            .init(id: "copy", title: String(localized: "Copy", bundle: L10n.bundle), symbol: "doc.on.doc", shortcut: single && model.effectiveDefaultAction == .copy ? "↩" : "", enabled: single) { model.copySelected() },
            .init(id: "plain", title: String(localized: "Copy as Plain Text", bundle: L10n.bundle), symbol: "textformat", shortcut: "⇧↩", enabled: single && model.canCopyPlainText) { model.copySelected(asPlainText: true) }
        ]
        if model.directPasteAvailable { list.append(.init(id: "paste", title: String(localized: "Paste", bundle: L10n.bundle), symbol: "arrow.down.doc", shortcut: single && model.effectiveDefaultAction == .paste ? "↩" : "", enabled: single) { model.pasteSelected() }) }
        list.append(.init(id: "queue", title: String(localized: "Start Copy Next Queue", bundle: L10n.bundle), symbol: "play.fill", shortcut: items.count > 1 ? "↩" : "") { model.startQueue(mode: .copy) })
        if model.directPasteAvailable { list.append(.init(id: "pasteQueue", title: String(localized: "Start Paste Next Queue", bundle: L10n.bundle), symbol: "play.rectangle") { model.startQueue(mode: .paste) }) }
        list.append(.init(id: "combine", title: String(localized: "Combine…", bundle: L10n.bundle), symbol: "text.badge.plus", shortcut: "⌘M", enabled: canCombine,
                          note: canCombine ? nil : String(localized: "Combine supports text and links. Images and file references can be saved or exported.", bundle: L10n.bundle)) { model.prepareCombination(format: .newline); present { combine = true } })
        list.append(.init(id: "order", title: String(localized: "Review Selection Order…", bundle: L10n.bundle), symbol: "list.number") { present { orderSelection = true } })
        list.append(.init(id: "save", title: String(localized: "Save as Stack…", bundle: L10n.bundle), symbol: "rectangle.stack.badge.plus", shortcut: "⌘S") { present { createStack = true } })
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

    /// Lets the Actions popover finish closing before a sheet attaches to the panel.
    private func present(_ show: @escaping () -> Void) { DispatchQueue.main.async(execute: show) }

    /// Keyboard equivalents for the listed actions; they act on the current selection. None
    /// collides with text editing in the search field (so no ⌘⌫ for Delete).
    private var shortcutButtons: some View {
        Group {
            Button { if Combination.canCombine(model.selectedItems) { model.prepareCombination(format: .newline); combine = true } } label: { EmptyView() }.keyboardShortcut("m", modifiers: .command)
            Button { if !model.selectedItems.isEmpty { createStack = true } } label: { EmptyView() }.keyboardShortcut("s", modifiers: .command)
            Button { if model.selectedItems.count == 1, let item = model.selectedItems.first { togglePin(item) } } label: { EmptyView() }.keyboardShortcut("p", modifiers: .command)
            Button { if !model.selectedItems.isEmpty { export = true } } label: { EmptyView() }.keyboardShortcut("e", modifiers: .command)
            Button { if !model.selectedItems.isEmpty { showActions = true } } label: { EmptyView() }.keyboardShortcut("k", modifiers: .command)
        }
        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true).allowsHitTesting(false)
    }

    private func togglePin(_ item: ClipboardItem) {
        if item.isPinned && model.unpinWouldRemove(item.id) { unpinItem = item } else { model.togglePin(item.id) }
    }
    private var isComposingText: Bool { (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true }
    private func defaultAction() { guard !isComposingText else { return }; if model.effectiveDefaultAction == .paste { model.pasteSelected() } else { model.copySelected() } }
}

struct PaletteAction: Identifiable {
    let id: String
    let title: String
    let symbol: String
    var shortcut = ""
    var enabled = true
    var note: String? = nil
    var destructive = false
    let perform: () -> Void
}

/// The ⌘K list. Each row is a button, so a click or VoiceOver runs it; with the list focused,
/// arrow keys move and Return runs the highlighted action. Unavailable actions stay visible with
/// their reason instead of disappearing.
struct PaletteActionsList: View {
    let actions: [PaletteAction]
    let run: (PaletteAction) -> Void
    @State private var selection: String?
    @FocusState private var focused: Bool
    var body: some View {
        List(actions, selection: $selection) { action in
            Button { run(action) } label: {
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
        .focused($focused)
        .onKeyPress(.return) {
            guard let action = actions.first(where: { $0.id == selection }), action.enabled else { return .ignored }
            run(action); return .handled
        }
        .frame(width: 320, height: min(CGFloat(actions.count) * 32 + 24, 440))
        .onAppear { selection = actions.first(where: \.enabled)?.id; focused = true }
    }
}

struct PayloadPreviewView: View {
    let item: ClipboardItem
    let payload: ClipPayload?
    let thumbnailData: Data?
    let thumbnailFinished: Bool
    var body: some View {
        if let payload {
            if item.kind == .image {
                Group {
                    if let thumbnailData, let image = NSImage(data: thumbnailData) { Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 260).accessibilityLabel(String(localized: "Bounded captured image preview", bundle: L10n.bundle)) }
                    else if thumbnailFinished { Label(String(localized: "Image preview unavailable", bundle: L10n.bundle), systemImage: "photo.badge.exclamationmark").foregroundStyle(.secondary) }
                    else { ProgressView(String(localized: "Preparing bounded image preview…", bundle: L10n.bundle)) }
                }
            } else if item.kind == .files {
                ForEach(Array(payload.fileReferences.enumerated()), id: \.offset) { _, file in
                    VStack(alignment: .leading, spacing: 4) { Label(file.displayName, systemImage: "doc"); Text(file.urlString).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true); Text(file.availability.label).font(.caption).foregroundStyle(.secondary) }
                }
                Text(String(localized: "File references only. Winnel does not copy the file contents.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
            } else {
                let excerpt = payload.boundedPlainText()
                if let text = excerpt?.text, excerpt?.isTruncated == false, let swatch = literalColor(text) {
                    HStack { RoundedRectangle(cornerRadius: 12).fill(swatch).frame(width: 64, height: 64).overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.5))).accessibilityLabel(String(localized: "Color swatch for \(text)", bundle: L10n.bundle)); Text(String(localized: "Recognized hex color", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary) }
                }
                Text(WinnelStyle.displayText(excerpt?.text ?? item.textPreview)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                if excerpt?.isTruncated == true { Text(String(localized: "Showing a bounded text excerpt. Copy and Export still use the complete captured content.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary) }
            }
        } else { ProgressView(String(localized: "Loading preview…", bundle: L10n.bundle)) }
    }
    private func literalColor(_ text: String) -> Color? {
        guard let color = ColorLiteral(hexLiteral: text) else { return nil }
        return Color(.sRGB, red: color.red, green: color.green, blue: color.blue, opacity: color.alpha)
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
                    Picker(String(localized: "Queue mode", bundle: L10n.bundle), selection: Binding(get: { queue.mode }, set: { model.queue?.mode = $0; model.queue?.interact(now: Date()) })) { Text(String(localized: "Copy", bundle: L10n.bundle)).tag(ItemAction.copy); Text(String(localized: "Paste", bundle: L10n.bundle)).tag(ItemAction.paste) }.labelsHidden().frame(maxWidth: 100).accessibilityLabel(String(localized: "Queue Copy or Paste mode", bundle: L10n.bundle))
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

struct CombinationSheet: View {
    @ObservedObject var model: AppModel
    var stackID: UUID? = nil
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WinnelSectionHeader(title: String(localized: "Combine selected items (\(model.selectedItems.count))", bundle: L10n.bundle), subtitle: String(localized: "One preview. Exactly what you will copy.", bundle: L10n.bundle), symbol: "text.badge.plus")
            Picker(String(localized: "Format", bundle: L10n.bundle), selection: Binding(get: { model.combinationFormat }, set: { model.prepareCombination(format: $0, stackID: stackID) })) { ForEach(CombinationFormat.allCases, id: \.self) { Text($0.label).tag($0) } }
            Text(model.directPasteAvailable ? String(localized: "Copy, Paste and Export use this exact preview. Original items stay unchanged.", bundle: L10n.bundle) : String(localized: "Copy and Export use this exact preview. Original items stay unchanged.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary)
            ScrollView {
                if model.combinationLoading && model.combinationPreview.isEmpty { ProgressView(String(localized: "Preparing preview…", bundle: L10n.bundle)).frame(maxWidth: .infinity).padding(24) }
                else { Text(model.combinationPreview.isEmpty ? String(localized: "No compatible preview. Select text or links; Markdown links need a copied URL or an explicit stack association.", bundle: L10n.bundle) : model.combinationPreview).font(.system(.body, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12) }
            }.background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            HStack { Button(String(localized: "Export preview…", bundle: L10n.bundle)) { model.exportCombination() }.disabled(model.combinationPreview.isEmpty); Spacer(); Button(String(localized: "Cancel", bundle: L10n.bundle)) { dismiss() }.keyboardShortcut(.cancelAction); if model.directPasteAvailable { Button(String(localized: "Paste preview", bundle: L10n.bundle)) { model.pasteCombination(); dismiss() }.disabled(model.combinationPreview.isEmpty) }; Button(String(localized: "Copy preview", bundle: L10n.bundle)) { model.copyCombination(); dismiss() }.keyboardShortcut(.defaultAction).disabled(model.combinationPreview.isEmpty) }
        }.padding(24).frame(minWidth: 520, minHeight: 420)
    }
}
