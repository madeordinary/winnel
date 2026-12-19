import Foundation
import WinnelCore

/// Revision-bound derived lookup indexes rebuilt once per committed snapshot in `AppModel.apply`.
/// Eliminates repeated O(N) re-sorts in `visibleItems` and O(N·M) lookups across Palette, Library,
/// Stacks, and Search v2.
@MainActor struct LibraryIndexCache {
    var revision: Int = -1
    var itemsByID: [UUID: ClipboardItem] = [:]
    var stacksByID: [UUID: SavedStack] = [:]
    var stackNamesByItemID: [UUID: [String]] = [:]
    var stackItemsByStackID: [UUID: [ClipboardItem]] = [:]
    var savedIDs: Set<UUID> = []
    var recentSorted: [ClipboardItem] = []
    var pinnedSorted: [ClipboardItem] = []
    var allSorted: [ClipboardItem] = []
    var allTags: [String] = []
    var availableSourceApps: [(id: String, name: String)] = []
    /// Item IDs whose inline `searchText` may be truncated, ordered newest-first for hydration.
    var truncatedItemIDs: [UUID] = []

    static func build(from state: LibraryState, revision: Int) -> LibraryIndexCache {
        var cache = LibraryIndexCache()
        cache.revision = revision

        cache.itemsByID.reserveCapacity(state.items.count)
        var tagsSet = Set<String>()
        var appsByID: [String: String] = [:]

        for item in state.items {
            cache.itemsByID[item.id] = item
            if item.isPinned { cache.savedIDs.insert(item.id) }
            if let tags = item.tags {
                for tag in tags { tagsSet.insert(tag) }
            }
            if let bundleID = item.source.bundleIdentifier, !bundleID.isEmpty, appsByID[bundleID] == nil {
                appsByID[bundleID] = item.source.name ?? bundleID
            }
        }

        cache.stacksByID.reserveCapacity(state.stacks.count)
        cache.stackItemsByStackID.reserveCapacity(state.stacks.count)
        for stack in state.stacks {
            cache.stacksByID[stack.id] = stack
            var members: [ClipboardItem] = []
            members.reserveCapacity(stack.memberships.count)
            for membership in stack.memberships {
                cache.savedIDs.insert(membership.itemID)
                cache.stackNamesByItemID[membership.itemID, default: []].append(stack.name)
                if let item = cache.itemsByID[membership.itemID] {
                    members.append(item)
                }
            }
            cache.stackItemsByStackID[stack.id] = members
        }

        let sortedAll = state.items.enumerated().sorted { lhs, rhs in
            if lhs.element.copiedAt != rhs.element.copiedAt { return lhs.element.copiedAt > rhs.element.copiedAt }
            let lhsLatest = lhs.element.id == state.lastUserCopyID
            let rhsLatest = rhs.element.id == state.lastUserCopyID
            if lhsLatest != rhsLatest { return lhsLatest }
            if lhs.element.effectiveOccurrenceRevision != rhs.element.effectiveOccurrenceRevision {
                return lhs.element.effectiveOccurrenceRevision > rhs.element.effectiveOccurrenceRevision
            }
            if lhs.offset != rhs.offset { return lhs.offset > rhs.offset }
            return lhs.element.id.uuidString < rhs.element.id.uuidString
        }.map(\.element)
        cache.allSorted = sortedAll
        cache.recentSorted = sortedAll.filter(\.isRecent)
        cache.pinnedSorted = sortedAll.filter(\.isPinned)
        cache.truncatedItemIDs = sortedAll.compactMap { $0.mayNeedFullPayloadSearch ? $0.id : nil }
        cache.allTags = tagsSet.sorted()
        cache.availableSourceApps = appsByID
            .map { (id: $0.key, name: $0.value) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return cache
    }
}
