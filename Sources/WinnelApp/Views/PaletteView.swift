import SwiftUI
import WinnelCore
import WinnelPlatform

struct PaletteView: View {
    @ObservedObject var model: AppModel
    @State private var createStack = false
    @State private var combine = false
    @State private var orderSelection = false
    @State private var export = false
    @State private var deleteItems: [ClipboardItem] = []
    @State private var unpinItem: ClipboardItem?
    @FocusState private var searchFocused: Bool
    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                        TextField(String(localized: "Search clipboard…", bundle: L10n.bundle), text: $model.searchQuery)
                            .textFieldStyle(.plain).font(.title3).focused($searchFocused)
                            .onSubmit { if model.selectedItems.count == 1 { defaultAction() } }
                            .onKeyPress(.downArrow) { guard !isComposingText else { return .ignored }; model.moveVisibleSelection(by: 1); return .handled }
                            .onKeyPress(.upArrow) { guard !isComposingText else { return .ignored }; model.moveVisibleSelection(by: -1); return .handled }
                            .accessibilityLabel(String(localized: "Search clipboard library", bundle: L10n.bundle))
                            .accessibilityHint(String(localized: "Up and Down Arrow choose a result. Return uses the selected item.", bundle: L10n.bundle))
                        if !model.searchQuery.isEmpty {
                            Button { model.searchQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).accessibilityLabel(String(localized: "Clear search", bundle: L10n.bundle))
                        }
                    }.padding(10).background(WinnelStyle.surface, in: RoundedRectangle(cornerRadius: 9))
                        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(searchFocused ? WinnelStyle.accent : WinnelStyle.border, lineWidth: searchFocused ? 1 : 0.5))
                    Button { model.onShowLibrary?() } label: { Image(systemName: "square.grid.2x2") }
                        .buttonStyle(.plain).help(String(localized: "Open saved stacks", bundle: L10n.bundle)).accessibilityLabel(String(localized: "Saved stacks", bundle: L10n.bundle))
                    Menu {
                        Text(model.captureState.label)
                        Button(String(localized: "Saved stacks", bundle: L10n.bundle)) { model.onShowLibrary?() }
                        Button(String(localized: "Settings", bundle: L10n.bundle)) { model.onShowSettings?() }
                        Divider()
                        if model.lifecycleSuspended { Button(String(localized: "Resume after lock or sleep", bundle: L10n.bundle)) { model.endSuspensionFromUser() } }
                        if !model.state.settings.captureEnabled { Button(String(localized: "Turn on capture", bundle: L10n.bundle)) { model.enableCapture() } }
                        else if model.lifecycleSuspended { EmptyView() }
                        else if model.captureState == .paused { Button(String(localized: "Resume capture", bundle: L10n.bundle)) { model.resumeCaptureFromUser() } }
                        else { Button(String(localized: "Pause capture for 15 minutes", bundle: L10n.bundle)) { model.pause(until: Date().addingTimeInterval(900)) }; Button(String(localized: "Pause until I resume", bundle: L10n.bundle)) { model.pause(until: nil) } }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).fixedSize().accessibilityLabel(String(localized: "Capture, library and settings", bundle: L10n.bundle))
                }
                HStack(spacing: 12) {
                    Picker(String(localized: "Browse (search includes all items)", bundle: L10n.bundle), selection: $model.libraryScope) {
                        Text(String(localized: "Recent", bundle: L10n.bundle)).tag(LibraryScope.recent)
                        Text(String(localized: "Pinned", bundle: L10n.bundle)).tag(LibraryScope.pinned)
                        Text(String(localized: "All items", bundle: L10n.bundle)).tag(LibraryScope.all)
                    }.pickerStyle(.segmented).labelsHidden()
                        .accessibilityLabel(String(localized: "Browse recent, pinned, or all saved and recent items", bundle: L10n.bundle))
                        .help(String(localized: "Search always includes all saved and recent items.", bundle: L10n.bundle))
                    Picker(String(localized: "Content type", bundle: L10n.bundle), selection: $model.kindFilter) {
                        Text(String(localized: "All types", bundle: L10n.bundle)).tag(ClipKind?.none)
                        ForEach(ClipKind.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
                    }.labelsHidden().frame(width: 115).accessibilityLabel(String(localized: "Filter content type", bundle: L10n.bundle))
                    Label(model.captureState.label, systemImage: model.captureState == .active ? "circle.fill" : "pause.circle")
                        .font(.caption2).foregroundStyle(.secondary).fixedSize().accessibilityLabel(model.captureState.label)
                }
            }.padding(14)
            Divider()
            if model.recoveryMessage != nil {
                ScrollView { RecoveryView(model: model).frame(maxWidth: .infinity, alignment: .leading) }
            } else {
                if model.clipboardAccessStatus != .allowed { ClipboardAccessView(model: model, compact: true).padding(16); Divider() }
                HSplitView {
                    itemList.frame(minWidth: 240, idealWidth: 330)
                    detail.frame(minWidth: 230, idealWidth: 290)
                }
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    actions
                    if !model.selectedItems.isEmpty && !Combination.canCombine(model.selectedItems) {
                        Text(String(localized: "Combine supports text and links. Images and file references can be saved or exported.", bundle: L10n.bundle))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal, 14).padding(.vertical, 10)
                if model.queue != nil { Divider(); QueueStatusView(model: model).padding(12).background(WinnelStyle.accent.opacity(0.05)) }
            }
            if !model.status.isEmpty { Text(model.status).font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 10).accessibilityLabel(String(localized: "Status: \(model.status)", bundle: L10n.bundle)) }
        }
        .frame(minWidth: 620, minHeight: 420)
        .background(WinnelStyle.canvas)
        .tint(WinnelStyle.accent)
        .onAppear { model.refreshClipboardAccessStatus(); searchFocused = model.recoveryMessage == nil }
        // The panel and its view persist between openings, so each opening asks for focus again.
        .onChange(of: model.paletteOpenCount) { _, _ in model.refreshClipboardAccessStatus(); searchFocused = model.recoveryMessage == nil }
        .onChange(of: model.recoveryMessage) { _, message in
            if message != nil {
                createStack = false; combine = false; orderSelection = false; export = false; deleteItems = []; unpinItem = nil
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
            ScrollViewReader { proxy in
                List(model.visibleItems, selection: $model.selectedIDs) { item in
                    ItemRow(item: item, query: model.searchQuery, isSelected: model.selectedIDs.contains(item.id)).tag(item.id).id(item.id).listRowSeparator(.hidden).contextMenu {
                        Button(item.isPinned ? String(localized: "Unpin", bundle: L10n.bundle) : String(localized: "Pin", bundle: L10n.bundle)) { togglePin(item) }
                        Button(String(localized: "Delete everywhere…", bundle: L10n.bundle), role: .destructive) { deleteItems = [item] }
                    }
                }.listStyle(.plain).scrollContentBackground(.hidden).padding(.horizontal, 4)
                    .accessibilityLabel(String(localized: "Clipboard items. Hold Command to select several.", bundle: L10n.bundle))
                    .onChange(of: model.selectedItems.first?.id) { _, id in if let id { proxy.scrollTo(id) } }
            }
        }
    }
    @ViewBuilder private var detail: some View {
        if let item = model.selectedItems.first {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack {
                        Text(model.selectedItems.count > 1 ? String(localized: "\(model.selectedItems.count) selected", bundle: L10n.bundle) : String(localized: "Preview", bundle: L10n.bundle)).font(.headline)
                        Spacer()
                        Button { togglePin(item) } label: { Image(systemName: item.isPinned ? "pin.fill" : "pin") }
                            .buttonStyle(.borderless).accessibilityLabel(item.isPinned ? String(localized: "Unpin item", bundle: L10n.bundle) : String(localized: "Pin item", bundle: L10n.bundle))
                    }
                    WinnelCard {
                        Label(item.kind.label, systemImage: item.kind.symbol).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        PayloadPreviewView(item: item, payload: model.previewPayload, thumbnailData: model.previewThumbnailData, thumbnailFinished: model.previewThumbnailFinished)
                    }
                    Text(String(localized: "DETAILS", bundle: L10n.bundle)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ItemMetadataView(item: item)
                    if model.selectedItems.count > 1 { Text(String(localized: "Previewing the first selected item. Review the order before combining or starting a queue.", bundle: L10n.bundle)).font(.callout).foregroundStyle(.secondary) }
                }.padding(18)
            }
        } else { EmptyLibraryView(title: String(localized: "Choose a copy", bundle: L10n.bundle), description: String(localized: "Inspect it here, then bring it back. Command-click to collect several items.", bundle: L10n.bundle), symbol: "rectangle.and.hand.point.up.left") }
    }
    private func togglePin(_ item: ClipboardItem) {
        if item.isPinned && model.unpinWouldRemove(item.id) { unpinItem = item } else { model.togglePin(item.id) }
    }
    private var actions: some View {
        HStack(spacing: 10) {
            Text(model.selectedItems.isEmpty ? L10n.itemCount(model.visibleItems.count) : String(localized: "\(model.selectedItems.count) selected", bundle: L10n.bundle))
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            Button { createStack = true } label: { Label(String(localized: "Save stack", bundle: L10n.bundle), systemImage: "rectangle.stack.badge.plus") }
                .disabled(model.selectedItems.isEmpty).help(String(localized: "Save selected items as an ordered stack", bundle: L10n.bundle))
            Button(String(localized: "Combine…", bundle: L10n.bundle)) { model.prepareCombination(format: .newline); combine = true }
                .disabled(!Combination.canCombine(model.selectedItems))
            Menu(String(localized: "More", bundle: L10n.bundle)) {
                Button(String(localized: "Copy", bundle: L10n.bundle)) { model.copySelected() }.disabled(model.selectedItems.count != 1)
                Button(String(localized: "Copy as Plain Text", bundle: L10n.bundle)) { model.copySelected(asPlainText: true) }
                    .disabled(!model.canCopyPlainText) // Shift-Return belongs to the composition-aware key monitor alone.
                if model.directPasteAvailable { Button(String(localized: "Paste", bundle: L10n.bundle)) { model.pasteSelected() }.disabled(model.selectedItems.count != 1) }
                Divider()
                Button(String(localized: "Create stack…", bundle: L10n.bundle)) { createStack = true }
                Menu(String(localized: "Add to stack", bundle: L10n.bundle)) { ForEach(model.state.stacks) { stack in Button(stack.name) { model.addToStack(stack.id) } } }.disabled(model.state.stacks.isEmpty)
                Button(String(localized: "Combine…", bundle: L10n.bundle)) { model.prepareCombination(format: .newline); combine = true }
                    .disabled(!Combination.canCombine(model.selectedItems))
                Button(String(localized: "Review selection order…", bundle: L10n.bundle)) { orderSelection = true }
                Button(String(localized: "Export selected…", bundle: L10n.bundle)) { export = true }
                Divider()
                Button(String(localized: "Start Copy Next queue", bundle: L10n.bundle)) { model.startQueue(mode: .copy) }
                if model.directPasteAvailable { Button(String(localized: "Start Paste Next queue", bundle: L10n.bundle)) { model.startQueue(mode: .paste) } }
                Button(model.selectedItems.count > 1 ? String(localized: "Delete \(model.selectedItems.count) items everywhere…", bundle: L10n.bundle) : String(localized: "Delete everywhere…", bundle: L10n.bundle), role: .destructive) { deleteItems = model.selectedItems }
            }.fixedSize().disabled(model.selectedItems.isEmpty)
            Spacer(minLength: 4)
            Button { defaultAction() } label: {
                HStack(spacing: 8) {
                    Text(model.effectiveDefaultAction == .paste ? String(localized: "Paste", bundle: L10n.bundle) : String(localized: "Copy", bundle: L10n.bundle))
                    Text(verbatim: "↩").accessibilityHidden(true)
                }
            }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                .disabled(model.selectedItems.count != 1)
                .accessibilityLabel(model.effectiveDefaultAction == .paste ? String(localized: "Paste", bundle: L10n.bundle) : String(localized: "Copy", bundle: L10n.bundle))
        }.controlSize(.regular)
    }
    private var isComposingText: Bool { (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true }
    private func defaultAction() { guard !isComposingText else { return }; if model.effectiveDefaultAction == .paste { model.pasteSelected() } else { model.copySelected() } }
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
