import Foundation
import WinnelCore

/// Revision-bound derived lookup indexes rebuilt once per committed snapshot in `AppModel.apply`.
/// Eliminates repeated O(N) re-sorts in `visibleItems` and O(N·M) lookups across Palette, Library,
/// Stacks, and Search v2.
@MainActor struct LibraryIndexCache {
    var revision: Int = -1
    var itemsByID: [UUID: ClipboardItem] = [:]
    /// Authoritative insertion offsets in `LibraryState.items`, preserved so equal-timestamp
    /// search ties match repository ordering instead of reversing `allSorted`.
    var stateOffsetByID: [UUID: Int] = [:]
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
        cache.stateOffsetByID.reserveCapacity(state.items.count)
        var tagsSet = Set<String>()
        var appsByID: [String: String] = [:]

        for (offset, item) in state.items.enumerated() {
            cache.itemsByID[item.id] = item
            cache.stateOffsetByID[item.id] = offset
            if item.isPinned { cache.savedIDs.insert(item.id) }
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

        // Exclude expired queue-only retained items (`!isRecent && !saved`) from ordinary library
        // lists, filters, search candidates, and automation access.
        let eligibleEnumerated = state.items.enumerated().filter {
            state.isOrdinarilyEligible($0.element, savedIDs: cache.savedIDs)
        }
        for (_, item) in eligibleEnumerated {
            if let tags = item.tags {
                for tag in tags { tagsSet.insert(tag) }
            }
            if let bundleID = item.source.bundleIdentifier, !bundleID.isEmpty, appsByID[bundleID] == nil {
                appsByID[bundleID] = item.source.name ?? bundleID
            }
        }

        let sortedAll = eligibleEnumerated.sorted { lhs, rhs in
            LibraryState.isMoreRecent(lhs, than: rhs, lastUserCopyID: state.lastUserCopyID)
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
