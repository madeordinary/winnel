import SwiftUI
import WinnelCore

struct LibraryView: View {
    @ObservedObject var model: AppModel
    @State private var stackID: UUID?
    @State private var memberID: UUID?
    @State private var create = false
    @State private var rename = false
    @State private var associate = false
    @State private var confirmDeleteStack = false
    @State private var confirmDeleteItem = false
    @State private var confirmUnpin = false
    @State private var confirmRemoveMember = false
    @State private var combine = false
    @State private var export = false
    @State private var presentation: MemberPresentation
    @State private var inspectorVisible: Bool
    enum MemberPresentation: String, CaseIterable {
        case cards = "Cards", list = "List"
        var label: String { self == .cards ? String(localized: "Cards", bundle: L10n.bundle) : String(localized: "List", bundle: L10n.bundle) }
    }
    init(model: AppModel, initialStackID: UUID? = nil, initialMemberID: UUID? = nil, initialPresentation: MemberPresentation = .cards) {
        self.model = model
        _stackID = State(initialValue: initialStackID)
        _memberID = State(initialValue: initialMemberID)
        _presentation = State(initialValue: initialPresentation)
        _inspectorVisible = State(initialValue: initialMemberID != nil)
    }
    private var stack: SavedStack? { model.state.stacks.first { $0.id == stackID } }
    private var stackCanCombine: Bool {
        guard let stack else { return false }
        let items = stack.memberships.compactMap { membership in model.state.items.first { $0.id == membership.itemID } }
        return items.count == stack.memberships.count && Combination.canCombine(items)
    }
    private var selectedMember: ClipboardItem? {
        guard let memberID, model.selectedIDs == [memberID] else { return nil }
        return model.state.items.first { $0.id == memberID }
    }
    var body: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 280)
        } detail: {
            detailContent
                .inspector(isPresented: $inspectorVisible) { memberDetail.inspectorColumnWidth(min: 260, ideal: 300, max: 380) }
        }
        .navigationTitle(stack?.name ?? String(localized: "Saved Stacks", bundle: L10n.bundle))
        .navigationSubtitle(stack.map { L10n.itemCount($0.memberships.count) } ?? "")
        .toolbar { if let stack { toolbarContent(stack) } }
        .background(reorderShortcuts)
        // An unreadable library can be viewed but never changed.
        .disabled(model.editsLocked)
        .frame(minWidth: 820, minHeight: 500).tint(WinnelStyle.accent)
        .onAppear { if stackID == nil { stackID = model.state.stacks.first?.id } }
        .onChange(of: model.state.stacks.map(\.id)) { _, ids in if stackID.map({ !ids.contains($0) }) ?? true { stackID = ids.first } }
        .onChange(of: memberID) { _, id in
            guard let item = model.state.items.first(where: { $0.id == id }) else { return }
            model.selectedIDs = [item.id]; model.selectionOrder = [item.id]; model.loadPreview(item.id)
            inspectorVisible = true
        }
        .onChange(of: model.selectedIDs) { _, ids in
            if let memberID, ids != [memberID] { self.memberID = nil }
        }
        .onChange(of: stackID) { _, _ in memberID = nil }
        .sheet(isPresented: $create) { NamedTextSheet(title: String(localized: "New saved stack", bundle: L10n.bundle), fieldLabel: String(localized: "Stack name", bundle: L10n.bundle), actionLabel: String(localized: "Create stack", bundle: L10n.bundle), initialValue: "") { name in model.selectedIDs = []; model.selectionOrder = []; model.createStack(name: name) } }
        .sheet(isPresented: $rename) { NamedTextSheet(title: String(localized: "Rename stack", bundle: L10n.bundle), fieldLabel: String(localized: "Stack name", bundle: L10n.bundle), actionLabel: String(localized: "Save", bundle: L10n.bundle), initialValue: stack?.name ?? "") { if let id = stackID { model.renameStack(id, name: $0) } } }
        .sheet(isPresented: $associate) { AssociationSheet(model: model, stackID: stackID, itemID: memberID) }
        .sheet(isPresented: $combine) { CombinationSheet(model: model, stackID: stackID) }
        .sheet(isPresented: $export) { ExportOptionsSheet(model: model, stackID: stackID) }
        .alert(String(localized: "Delete this stack?", bundle: L10n.bundle), isPresented: $confirmDeleteStack) { Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) {}; Button(String(localized: "Delete stack", bundle: L10n.bundle), role: .destructive) { if let id = stackID { model.deleteStack(id) }; stackID = nil } } message: {
            let removed = stackID.map(model.itemsRemovedByDeletingStack) ?? 0
            Text(String(localized: "Only this stack is removed. Pins, other stack memberships and eligible recent items remain.", bundle: L10n.bundle) + (removed > 0 ? String(localized: " Items with no remaining saved reference or eligible recent copy will also be removed from Winnel. Items to remove: \(removed).", bundle: L10n.bundle) : ""))
        }
        .alert(String(localized: "Unpin and remove this item?", bundle: L10n.bundle), isPresented: $confirmUnpin) { Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) {}; Button(String(localized: "Unpin and remove", bundle: L10n.bundle), role: .destructive) { if let id = memberID { model.togglePin(id) } } } message: { Text(String(localized: "It has no other saved reference and is no longer kept in recent history, so unpinning removes it from Winnel.", bundle: L10n.bundle)) }
        .alert(String(localized: "Remove from stack and delete?", bundle: L10n.bundle), isPresented: $confirmRemoveMember) { Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) {}; Button(String(localized: "Remove", bundle: L10n.bundle), role: .destructive) { removeSelectedMember() } } message: { Text(String(localized: "This is the item's last saved reference and it is no longer kept in recent history, so it will be removed from Winnel.", bundle: L10n.bundle)) }
        .alert(String(localized: "Delete this item everywhere?", bundle: L10n.bundle), isPresented: $confirmDeleteItem) { Button(String(localized: "Cancel", bundle: L10n.bundle), role: .cancel) {}; Button(String(localized: "Delete everywhere", bundle: L10n.bundle), role: .destructive) { if let id = memberID { model.deleteEverywhere(id) }; memberID = nil } } message: { Text(String(localized: "Remove from recent history, pins and all affected stacks: \(memberID.map { model.state.affectedStacks(for: $0).map(\.name).joined(separator: ", ") } ?? ""). Original files and exports remain.", bundle: L10n.bundle)) }
    }

    private var sidebar: some View {
        List(selection: $stackID) {
            Section(String(localized: "Stacks", bundle: L10n.bundle)) {
                ForEach(model.state.stacks) { stack in
                    Label {
                        Text(stack.name).lineLimit(1)
                    } icon: {
                        Image(systemName: "square.stack.3d.up.fill")
                    }
                    // Sidebars tint row icons themselves; this gives each stack its own colour.
                    .listItemTint(stack.tint)
                    .badge(stack.memberships.count)
                    .tag(stack.id)
                    .accessibilityLabel(String(localized: "\(stack.name), \(stack.memberships.count) items", bundle: L10n.bundle))
                    .contextMenu {
                        Button(String(localized: "Rename…", bundle: L10n.bundle)) { stackID = stack.id; rename = true }
                        Button(String(localized: "Delete stack…", bundle: L10n.bundle), role: .destructive) { stackID = stack.id; confirmDeleteStack = true }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel(String(localized: "Saved stacks", bundle: L10n.bundle))
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button { create = true } label: { Label(String(localized: "New Stack", bundle: L10n.bundle), systemImage: "plus") }
                    .buttonStyle(.borderless).help(String(localized: "Create an empty named stack", bundle: L10n.bundle))
                Spacer()
            }.padding(.horizontal, 14).padding(.vertical, 10)
        }
    }

    @ViewBuilder private var detailContent: some View {
        if let stack {
            VStack(alignment: .leading, spacing: 0) {
                if !stack.memberships.isEmpty && !stackCanCombine {
                    Text(String(localized: "Combine supports text and links. This stack includes an unsupported item; you can still export the stack.", bundle: L10n.bundle))
                        .font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 20).padding(.top, 10)
                }
                if stack.memberships.isEmpty { EmptyLibraryView(title: String(localized: "Ready to collect", bundle: L10n.bundle), description: String(localized: "Select clipboard items in the palette, then choose Add to stack. An item can belong to several stacks.", bundle: L10n.bundle), symbol: "square.stack") }
                else if presentation == .cards { memberCards(stack) }
                else { memberList(stack) }
                if model.queue != nil { Divider(); QueueStatusView(model: model).padding(12) }
            }
        } else if model.state.stacks.isEmpty { EmptyLibraryView(title: String(localized: "Gather what belongs together", bundle: L10n.bundle), description: String(localized: "Make a named stack of excerpts, links, images or file references. Items are shared, so removing one membership leaves other stacks intact.", bundle: L10n.bundle), symbol: "square.stack.3d.up") }
        else { EmptyLibraryView(title: String(localized: "Choose a stack", bundle: L10n.bundle), description: String(localized: "Select a saved stack on the left to see its items in order.", bundle: L10n.bundle), symbol: "sidebar.left") }
    }

    @ToolbarContentBuilder private func toolbarContent(_ stack: SavedStack) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Picker(String(localized: "View", bundle: L10n.bundle), selection: $presentation) {
                Label(MemberPresentation.cards.label, systemImage: "square.grid.2x2").tag(MemberPresentation.cards)
                Label(MemberPresentation.list.label, systemImage: "list.bullet").tag(MemberPresentation.list)
            }.pickerStyle(.segmented).help(String(localized: "Show the stack as cards or a list", bundle: L10n.bundle))
        }
        ToolbarItem(placement: .primaryAction) {
            Button { selectWholeStack(); model.startQueue(mode: .copy) } label: { Label(String(localized: "Start Queue", bundle: L10n.bundle), systemImage: "play.fill") }
                .disabled(stack.memberships.isEmpty).help(String(localized: "Copy this stack's items one at a time with the Next shortcut", bundle: L10n.bundle))
        }
        ToolbarItem(placement: .primaryAction) {
            Button { selectWholeStack(); model.prepareCombination(format: .newline, stackID: stack.id); combine = true } label: { Label(String(localized: "Combine…", bundle: L10n.bundle), systemImage: "text.badge.plus") }
                .disabled(!stackCanCombine).help(String(localized: "Combine the stack's text and links into one block", bundle: L10n.bundle))
        }
        ToolbarItem(placement: .primaryAction) {
            Button { selectWholeStack(); export = true } label: { Label(String(localized: "Export…", bundle: L10n.bundle), systemImage: "square.and.arrow.up") }
                .disabled(stack.memberships.isEmpty).help(String(localized: "Export the stack", bundle: L10n.bundle))
        }
        ToolbarItem(placement: .primaryAction) {
            Menu { Button(String(localized: "Rename…", bundle: L10n.bundle)) { rename = true }; Divider(); Button(String(localized: "Delete stack…", bundle: L10n.bundle), role: .destructive) { confirmDeleteStack = true } } label: { Label(String(localized: "Stack actions", bundle: L10n.bundle), systemImage: "ellipsis.circle") }
        }
        ToolbarItem(placement: .primaryAction) {
            Toggle(isOn: $inspectorVisible) { Label(String(localized: "Item inspector", bundle: L10n.bundle), systemImage: "sidebar.right") }
                .help(String(localized: "Show or hide item inspector", bundle: L10n.bundle))
        }
    }

    /// ⌥⌘↑ and ⌥⌘↓ move the selected item even when the inspector is hidden.
    private var reorderShortcuts: some View {
        Group {
            Button { moveSelected(by: -1) } label: { EmptyView() }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Button { moveSelected(by: 1) } label: { EmptyView() }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
        }.opacity(0).frame(width: 0, height: 0).accessibilityHidden(true).allowsHitTesting(false)
    }
    private func moveSelected(by offset: Int) { if let stack, let memberID { move(stackID: stack.id, itemID: memberID, by: offset) } }

    private func memberCards(_ stack: SavedStack) -> some View {
        ScrollViewReader { proxy in
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190, maximum: 280), spacing: 14)], spacing: 14) {
                ForEach(Array(stack.memberships.enumerated()), id: \.element.itemID) { index, membership in
                    if let item = model.state.items.first(where: { $0.id == membership.itemID }) {
                        let selected = memberID == item.id
                        VStack(alignment: .leading, spacing: 8) {
                            Button {
                                memberID = item.id
                                inspectorVisible = true
                            } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 8) {
                                        Text(verbatim: "\(index + 1)").font(.system(size: 11, weight: .bold)).monospacedDigit()
                                            .frame(minWidth: 18, minHeight: 18).padding(.horizontal, 3)
                                            .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                                            .background(selected ? AnyShapeStyle(WinnelStyle.accent) : AnyShapeStyle(.quaternary), in: Capsule())
                                        Label(item.kind.label, systemImage: item.kind.symbol).font(.system(size: 11)).foregroundStyle(.secondary)
                                        Spacer()
                                        if item.isPinned { Image(systemName: "pin.fill").font(.system(size: 10)).foregroundStyle(.secondary) }
                                    }
                                    Text(WinnelStyle.displayText(item.textPreview.isEmpty ? item.kind.label : item.textPreview))
                                        .font(.system(size: 13)).lineLimit(5).frame(maxWidth: .infinity, minHeight: 84, alignment: .topLeading)
                                    HStack(spacing: 4) {
                                        Text(item.source.name ?? String(localized: "Unknown source", bundle: L10n.bundle)).lineLimit(1)
                                        if item.source.confidence == .inferred { Text(String(localized: "(inferred)", bundle: L10n.bundle)) }
                                    }.font(.system(size: 11)).foregroundStyle(.secondary)
                                }.foregroundStyle(Color(nsColor: .labelColor))
                                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                                .accessibilityLabel(String(localized: "Item \(index + 1), \(item.kind.label): \(WinnelStyle.displayText(item.textPreview))", bundle: L10n.bundle))
                                .accessibilityHint(String(localized: "Select and open the item inspector. This does not copy the item.", bundle: L10n.bundle))
                                .accessibilityAddTraits(selected ? .isSelected : [])
                            HStack {
                                reorderButtons(stackID: stack.id, itemID: item.id, index: index, count: stack.memberships.count)
                                Spacer()
                                if membership.associatedURL != nil {
                                    Image(systemName: "link").font(.system(size: 11)).foregroundStyle(.secondary).accessibilityLabel(String(localized: "Associated link", bundle: L10n.bundle))
                                }
                            }
                        }.padding(14)
                            .background(selected ? AnyShapeStyle(WinnelStyle.accent.opacity(0.06)) : AnyShapeStyle(WinnelStyle.paper), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(selected ? WinnelStyle.accent : WinnelStyle.paperEdge, lineWidth: selected ? 2 : 0.5))
                            .shadow(color: .black.opacity(selected ? 0 : 0.04), radius: 1, y: 1)
                            .id(item.id)
                    }
                }
            }.padding(20)
        }.accessibilityLabel(String(localized: "Ordered stack cards", bundle: L10n.bundle))
            .accessibilityHint(String(localized: "Select a card to open it in the inspector. Option-Command-Up or Down Arrow moves it.", bundle: L10n.bundle))
            .onAppear { if let memberID { proxy.scrollTo(memberID, anchor: .center) } }
            .onChange(of: memberID) { _, id in if let id { proxy.scrollTo(id, anchor: .center) } }
            .onChange(of: inspectorVisible) { _, _ in if let memberID { proxy.scrollTo(memberID, anchor: .center) } }
        }
    }
    private func memberList(_ stack: SavedStack) -> some View {
        List(selection: $memberID) {
            ForEach(Array(stack.memberships.enumerated()), id: \.element.itemID) { index, membership in
                if let item = model.state.items.first(where: { $0.id == membership.itemID }) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top, spacing: 10) {
                            Text(String(localized: "\(index + 1)", bundle: L10n.bundle)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 20).padding(.top, 8)
                            ItemRow(item: item, isSelected: memberID == item.id)
                        }
                        HStack {
                            reorderButtons(stackID: stack.id, itemID: item.id, index: index, count: stack.memberships.count)
                            if membership.associatedURL != nil { Label(String(localized: "Associated link", bundle: L10n.bundle), systemImage: "link").font(.caption).foregroundStyle(.secondary) }
                        }
                    }.tag(item.id).padding(.vertical, 3).listRowSeparator(.hidden).listRowBackground(Color.clear)
                }
            }
        }.listStyle(.plain).scrollContentBackground(.hidden).accessibilityLabel(String(localized: "Ordered stack items", bundle: L10n.bundle))
    }
    private func reorderButtons(stackID: UUID, itemID: UUID, index: Int, count: Int) -> some View {
        HStack(spacing: 8) {
            Button { move(stackID: stackID, itemID: itemID, by: -1) } label: { Image(systemName: "arrow.up") }
                .disabled(index == 0).accessibilityLabel(String(localized: "Move item \(index + 1) up", bundle: L10n.bundle))
            Button { move(stackID: stackID, itemID: itemID, by: 1) } label: { Image(systemName: "arrow.down") }
                .disabled(index + 1 == count).accessibilityLabel(String(localized: "Move item \(index + 1) down", bundle: L10n.bundle))
        }.buttonStyle(.borderless)
    }
    @ViewBuilder private var memberDetail: some View {
        if let item = selectedMember {
            let position = stack?.memberships.firstIndex { $0.itemID == item.id }
            let count = stack?.memberships.count ?? 0
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(position.map { String(localized: "Item \($0 + 1) of \(count)", bundle: L10n.bundle) } ?? String(localized: "Saved item", bundle: L10n.bundle)).font(.system(size: 13, weight: .bold))
                        Text(item.kind.label).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    WinnelCard {
                        PayloadPreviewView(item: item, payload: model.previewPayload, thumbnailData: model.previewThumbnailData, thumbnailFinished: model.previewThumbnailFinished)
                    }.font(.system(size: 13))
                    HStack(spacing: 6) {
                        Button { model.copySelected() } label: { Text(String(localized: "Copy", bundle: L10n.bundle)).frame(maxWidth: .infinity) }
                            .buttonStyle(.borderedProminent)
                        Button { model.copySelected(asPlainText: true) } label: { Text(String(localized: "Plain Text", bundle: L10n.bundle)).frame(maxWidth: .infinity) }
                            .disabled(!model.canCopyPlainText).accessibilityLabel(String(localized: "Copy as Plain Text", bundle: L10n.bundle))
                        Button(item.isPinned ? String(localized: "Unpin", bundle: L10n.bundle) : String(localized: "Pin", bundle: L10n.bundle)) { if item.isPinned && model.unpinWouldRemove(item.id) { confirmUnpin = true } else { model.togglePin(item.id) } }
                    }.controlSize(.regular)
                    ItemMetadataView(item: item, keptLabel: String(localized: "Until you remove it", bundle: L10n.bundle))
                    let others = model.state.affectedStacks(for: item.id).filter { $0.id != stackID }.map(\.name)
                    if !others.isEmpty { Text(String(localized: "Also in \(others.joined(separator: ", "))", bundle: L10n.bundle)).font(.system(size: 11)).foregroundStyle(.secondary) }
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text(String(localized: "Source link", bundle: L10n.bundle)).font(.system(size: 12, weight: .semibold))
                        if let url = stack?.memberships.first(where: { $0.itemID == item.id })?.associatedURL {
                            Text(url).textSelection(.enabled).font(.system(size: 12))
                        }
                        Text(String(localized: "For citations. Winnel only uses links you add, and never looks one up.", bundle: L10n.bundle))
                            .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button(stack?.memberships.first(where: { $0.itemID == item.id })?.associatedURL == nil ? String(localized: "Add Link…", bundle: L10n.bundle) : String(localized: "Change Link…", bundle: L10n.bundle)) { associate = true }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(String(localized: "Order", bundle: L10n.bundle)).font(.system(size: 12, weight: .semibold))
                        HStack(spacing: 6) {
                            Button(String(localized: "Move Up", bundle: L10n.bundle)) { moveSelected(by: -1) }.disabled(position == 0)
                            Button(String(localized: "Move Down", bundle: L10n.bundle)) { moveSelected(by: 1) }.disabled(position.map { $0 + 1 >= count } ?? true)
                        }
                        Text(String(localized: "Option-Command-Up or Down Arrow also moves it.", bundle: L10n.bundle)).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Button(String(localized: "Remove from This Stack", bundle: L10n.bundle)) { if let id = stackID, model.stackRemovalWouldRemove(stackID: id, itemID: item.id) { confirmRemoveMember = true } else { removeSelectedMember() } }
                        Text(String(localized: "Other stack memberships and pins remain.", bundle: L10n.bundle)).font(.system(size: 11)).foregroundStyle(.secondary)
                        Button(String(localized: "Delete Everywhere…", bundle: L10n.bundle), role: .destructive) { confirmDeleteItem = true }
                    }
                }.padding(18)
            }
        } else { EmptyLibraryView(title: String(localized: "Inspect a saved item", bundle: L10n.bundle), description: String(localized: "Select an item to copy it, pin it or associate a URL.", bundle: L10n.bundle), symbol: "doc.text.magnifyingglass") }
    }
    private func removeSelectedMember() { if let id = stackID, let itemID = memberID { model.removeFromStack(id, itemID: itemID) }; memberID = nil }
    private func selectWholeStack() { let ids = stack?.memberships.map(\.itemID) ?? []; model.selectedIDs = Set(ids); model.selectionOrder = ids }
    private func move(stackID: UUID, itemID: UUID, by offset: Int) {
        guard let stack, stack.id == stackID else { return }
        var ids = stack.memberships.map(\.itemID)
        guard let index = ids.firstIndex(of: itemID), ids.indices.contains(index + offset) else { return }
        ids.swapAt(index, index + offset)
        model.reorderStack(stack.id, itemIDs: ids)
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
