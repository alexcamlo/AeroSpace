import AppKit
import Common

/// Skeleton with real windows substituted for the placeholder slots
struct ResolvedLayoutSkeleton {
    let orientation: Orientation
    let children: [ResolvedLayoutNode]
    let mainWindows: [Window] // The windows in placeholder slot `1`
}

struct ResolvedLayoutRect {
    let width: CGFloat
    let height: CGFloat
}

struct ResolvedLayoutNode {
    let kind: Kind
    let weight: CGFloat? // nil means "no explicit weight". Resolved siblings always get a concrete weight
    /// Position of the node in the skeleton (child indices from the root). nil for the windows swallowed by `others`
    let path: [Int]?

    enum Kind {
        case window(Window)
        case container(Orientation, Layout, children: [ResolvedLayoutNode])
    }
}

private let skeletonReferenceRectKey = TreeNodeUserDataKey<ResolvedLayoutRect>(key: "skeletonReferenceRectKey")
private let skeletonSourceKey = TreeNodeUserDataKey<LayoutSkeleton>(key: "skeletonSourceKey")
private let skeletonSlotMemoryKey = TreeNodeUserDataKey<[[Int]: SkeletonSlotMemory]>(key: "skeletonSlotMemoryKey")
private let skeletonMainWindowsKey = TreeNodeUserDataKey<Set<OpaqueWindowId>>(key: "skeletonMainWindowsKey")

/// What the user changed at runtime in a skeleton slot: the manually resized share of the parent's axis, and the
/// layout toggled with the `layout` command. Survives tree rebuilds, so opening or closing a window doesn't reset it
struct SkeletonSlotMemory: Equatable {
    var share: CGFloat
    var layout: Layout?
}

extension LayoutSkeleton {
    /// Substitute windows for the placeholder slots. Returns nil if the skeleton resolves to nothing.
    ///
    /// Windows fill the slots in the order the slots appear in the skeleton (the tree order), so the resolved tree
    /// preserves the visual order of the windows. The assignment is therefore a fixed point: it doesn't depend on
    /// the tree it produces, and repeated passes don't fight each other. `others` swallows the remaining windows.
    ///
    /// Placeholder slot `1` (the main slot) takes `mainCount` windows. With more than one window, the slot becomes an
    /// accordion container with the orientation opposite to its parent's.
    @MainActor func resolve(windows: [Window], mainCount: Int) -> ResolvedLayoutSkeleton? {
        let (node, placeholderToWindows) = resolveRoot(windows: windows, mainCount: mainCount)
        guard case .container(let orientation, _, let children)? = node?.kind else { return nil }
        return ResolvedLayoutSkeleton(orientation: orientation, children: children, mainWindows: placeholderToWindows[1] ?? [])
    }

    @MainActor private func resolveRoot(windows: [Window], mainCount: Int) -> (ResolvedLayoutNode?, [Int: [Window]]) {
        var index = 0
        var passedPlaceholders = 0
        return Self.resolveContainer(
            root,
            path: [],
            windows: windows,
            mainCount: mainCount,
            index: &index,
            passedPlaceholders: &passedPlaceholders,
            totalPlaceholders: totalSlots(mainCount: mainCount),
        )
    }

    /// The number of windows that the placeholder slots take
    private func totalSlots(mainCount: Int) -> Int {
        root.placeholderCount + (root.containsPlaceholder(1) ? mainCount - 1 : 0)
    }

    /// The window that the given placeholder slot receives for the given visual order of windows.
    /// Used by `promote` to find the current master (the window in slot `1`).
    @MainActor func windowInPlaceholder(_ number: Int, windows: [Window], mainCount: Int) -> Window? {
        resolveRoot(windows: windows, mainCount: mainCount).1[number]?.first
    }

    @MainActor private static func resolveContainer(
        _ container: Container,
        path: [Int],
        windows: [Window],
        mainCount: Int,
        index: inout Int,
        passedPlaceholders: inout Int,
        totalPlaceholders: Int,
    ) -> (ResolvedLayoutNode?, [Int: [Window]]) {
        var kinds: [ResolvedLayoutNode.Kind] = []
        var weights: [CGFloat?] = []
        var paths: [[Int]?] = []
        var placeholderToWindows: [Int: [Window]] = [:]
        for (childIndex, child) in container.children.enumerated() {
            switch child {
                case .placeholder(let number, let weight):
                    let slotSize = number == 1 ? mainCount : 1
                    let slotWindows = Array(windows[min(index, windows.count) ..< min(index + slotSize, windows.count)])
                    if !slotWindows.isEmpty {
                        kinds.append(slotWindows.count == 1
                            ? .window(slotWindows[0])
                            : .container(container.orientation.opposite, .accordion, children: slotWindows.map {
                                ResolvedLayoutNode(kind: .window($0), weight: 1.0 / CGFloat(slotWindows.count), path: nil)
                            }))
                        weights.append(weight.map { CGFloat($0) })
                        paths.append(path + [childIndex])
                        placeholderToWindows[number] = slotWindows
                    }
                    index += slotSize
                    passedPlaceholders += slotSize
                case .others(let weight):
                    // The windows that remain after every placeholder slot takes one window each
                    let count = max(0, windows.count - (totalPlaceholders - passedPlaceholders) - index)
                    for i in 0 ..< count {
                        kinds.append(.window(windows[index + i]))
                        weights.append(weight.map { CGFloat($0) })
                        paths.append(nil)
                    }
                    index += count
                case .container(let container):
                    let (node, innerPlaceholderToWindow) = Self.resolveContainer(
                        container,
                        path: path + [childIndex],
                        windows: windows,
                        mainCount: mainCount,
                        index: &index,
                        passedPlaceholders: &passedPlaceholders,
                        totalPlaceholders: totalPlaceholders,
                    )
                    placeholderToWindows.merge(innerPlaceholderToWindow) { _, new in new }
                    if let node {
                        kinds.append(node.kind)
                        weights.append(node.weight)
                        paths.append(node.path)
                    }
            }
        }
        let node: ResolvedLayoutNode? = switch kinds.count {
            case 0: nil
            // Collapse containers with a single child. The child takes the container's weight: the child's own
            // weight refers to the collapsed axis and is dropped
            // The collapsed child also takes the container's path: it occupies the container's slot
            case 1: ResolvedLayoutNode(kind: kinds[0], weight: container.weight.map { CGFloat($0) }, path: path)
            default: ResolvedLayoutNode(
                    kind: .container(container.orientation, container.layout, children: zip(kinds, zip(shareWeights(weights), paths))
                        .map { ResolvedLayoutNode(kind: $0.0, weight: $0.1.0, path: $0.1.1) }),
                    weight: container.weight.map { CGFloat($0) },
                    path: path,
                )
        }
        return (node, placeholderToWindows)
    }

    /// Explicit weights are the shares of the parent's axis. The rest of the axis is split equally among the siblings
    /// that don't have an explicit weight
    private static func shareWeights(_ weights: [CGFloat?]) -> [CGFloat] {
        switch weights.count {
            case 0: return []
            case 1: return [1]
            default: break
        }
        guard weights.contains(where: { $0 == nil }) else {
            // Every sibling has an explicit weight. Weights are relative, so normalize them to sum to 1:
            // layoutTiles adjusts the weights additively (equal delta per child), which would squash unequal
            // relative weights otherwise
            let sum = weights.compactMap { $0 }.reduce(0, +)
            return weights.map { ($0 ?? 1) / sum }
        }
        let unspecifiedCount = weights.count(where: { $0 == nil })
        let specifiedSum = weights.compactMap { $0 }.reduce(0, +)
        let share = (1 - specifiedSum) / CGFloat(unspecifiedCount)
        return weights.map { $0 ?? share }
    }
}

extension TilingContainer {
    /// Reshape the workspace into the requested skeleton. Idempotent: the tree is rebuilt only when the current shape
    /// doesn't match the skeleton, or when the monitor geometry changed since the last rebuild. That way manual
    /// window resizing isn't reset on every refresh.
    @MainActor func normalizeLayoutSkeleton(_ skeleton: LayoutSkeleton) {
        guard isRootContainer, layout == .tiles else { return }
        let windows = tilingWindowsInVisualOrder()
        let rect = nodeWorkspace.orDie().workspaceMonitorInfo.visibleRectPaddedByOuterGaps
        // Weights are pixels of the parent's axis (see bindResolved). The tree must be rebuilt when the skeleton
        // changed since the last rebuild (e.g. the config was reloaded with different weights), or when the monitor
        // geometry changed: the weights then still belong to the old monitor, and the additive normalization of
        // layoutTiles would distort the shares. Comparing the stored reference rect instead of the sum of the
        // weights keeps manual resizing intact: a resize changes the weights but neither the skeleton, the shape
        // nor the monitor, so the tree isn't rebuilt.
        let reference = getUserData(key: skeletonReferenceRectKey.self)
        let isSameSkeleton = getUserData(key: skeletonSourceKey.self) == skeleton
        let isUpToDate = isSameSkeleton && reference?.width == rect.width && reference?.height == rect.height
        // The slot memory belongs to the skeleton and the monitor it was recorded for. The main windows belong to the
        // skeleton only: they survive plugging or unplugging a display
        if !isSameSkeleton { _ = cleanUserData(key: skeletonMainWindowsKey.self) }
        // Returning from a native fullscreen Space, apps report their windows alive one by one. Wait for invisible
        // main windows, or their slot would go to another window.
        // shortcut: a main window that becomes a background native tab pauses the skeleton until it's back or closed
        let main = skeletonMainWindowIds
        if allLeafWindowsRecursive.contains(where: { main.contains($0.windowId) && !$0.lifeStatus.isInhabited }) { return }
        guard !windows.isEmpty,
              let resolved = skeleton.resolve(windows: windows, mainCount: skeletonMainCount(windows: windows)) else { return }
        forceOrientation(resolved.orientation)
        putUserData(key: skeletonMainWindowsKey.self, data: Set(resolved.mainWindows.map(\.windowId)))
        var memory = isUpToDate ? getUserData(key: skeletonSlotMemoryKey.self) ?? [:] : [:]
        if isUpToDate && matchesResolved(resolved.children) {
            // Record only while the tree matches the skeleton. A broken shape (e.g. right after the master window
            // closed) would record wrong shares
            recordSlotMemory(resolved.children, into: &memory)
            putUserData(key: skeletonSlotMemoryKey.self, data: memory)
            return
        }
        rebuildResolved(resolved.children, in: ResolvedLayoutRect(width: rect.width, height: rect.height), memory: memory)
        putUserData(key: skeletonSlotMemoryKey.self, data: memory)
        putUserData(key: skeletonReferenceRectKey.self, data: ResolvedLayoutRect(width: rect.width, height: rect.height))
        putUserData(key: skeletonSourceKey.self, data: skeleton)
    }

    /// The windows of placeholder slot `1` as of the last layout pass. Changed by `move` across the main slot boundary
    @MainActor var skeletonMainWindowIds: Set<OpaqueWindowId> {
        get { getUserData(key: skeletonMainWindowsKey.self) ?? [] }
        set { putUserData(key: skeletonMainWindowsKey.self, data: newValue) }
    }

    /// How many windows placeholder slot `1` takes. Shrinks when its windows close, so no other window is pulled in
    @MainActor func skeletonMainCount(windows: [Window]) -> Int {
        let main = skeletonMainWindowIds
        return max(1, windows.count(where: { main.contains($0.windowId) }))
    }

    @MainActor func tilingWindowsInVisualOrder() -> [Window] {
        var result: [Window] = []
        func visit(_ node: TreeNode) {
            switch node.tilingTreeNodeCasesOrDie() {
                case .window(let window): result.append(window)
                case .tilingContainer(let container): container.inhabitedChildren.forEach(visit)
            }
        }
        inhabitedChildren.forEach(visit)
        return result
    }

    @MainActor private func matchesResolved(_ nodes: [ResolvedLayoutNode]) -> Bool {
        // The root may have trailing preserved windows that are not part of the skeleton (invisible windows stay
        // bound and flip back to alive in place). They are ignored by the comparison
        guard children.count >= nodes.count else { return false }
        for (child, node) in zip(children.prefix(nodes.count), nodes) {
            switch node.kind {
                case .window(let window):
                    if child !== window { return false }
                case .container(let orientation, _, let nodes):
                    // The layout isn't part of the shape: the user may toggle it at runtime with the `layout` command
                    guard let container = child as? TilingContainer,
                          container.orientation == orientation,
                          container.matchesResolved(nodes) else { return false }
            }
        }
        return true
    }

    /// Must be called only when the tree matches `nodes`
    @MainActor private func recordSlotMemory(_ nodes: [ResolvedLayoutNode], into memory: inout [[Int]: SkeletonSlotMemory]) {
        let matched = children.prefix(nodes.count)
        let total = matched.reduce(0) { $0 + $1.getWeight(orientation) }
        for (child, node) in zip(matched, nodes) {
            let container = child as? TilingContainer
            if let path = node.path, total > 0 {
                // A collapsed slot (e.g. the stack with a single window) has no container: keep the remembered layout
                memory[path] = SkeletonSlotMemory(
                    share: child.getWeight(orientation) / total,
                    layout: container?.layout ?? memory[path]?.layout,
                )
            }
            if case .container(_, _, let children) = node.kind {
                container?.recordSlotMemory(children, into: &memory)
            }
        }
    }

    @MainActor private func rebuildResolved(_ nodes: [ResolvedLayoutNode], in rect: ResolvedLayoutRect, memory: [[Int]: SkeletonSlotMemory]) {
        let mostRecentWindow = mostRecentWindowRecursive
        // Invisible windows (e.g. windows of background macOS Spaces) are not part of the skeleton resolution,
        // but they must stay bound: they flip back to alive in place. Dead windows are unbound by the refresh
        // garbage collection, so detaching them here would make that crash
        let preservedWindows = allLeafWindowsRecursive.filter { !$0.lifeStatus.isInhabited }
        let oldChildren = children
        for child in oldChildren {
            child.unbindFromParent()
        }
        bindResolved(nodes, in: rect, memory: memory)
        for window in preservedWindows {
            window.bind(to: self, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
        }
        mostRecentWindow?.markAsMostRecentChild()
    }

    /// Weights are pixels of the parent's axis, not fractions. `layoutTiles` normalizes the weights by adding an equal
    /// delta to each child, so fractions would be flattened to an equal split on the first layout pass
    @MainActor private func bindResolved(_ nodes: [ResolvedLayoutNode], in rect: ResolvedLayoutRect, memory: [[Int]: SkeletonSlotMemory]) {
        let axisLength = orientation == .h ? rect.width : rect.height
        for (node, share) in zip(nodes, rememberedShares(nodes, memory)) {
            let weight = share * axisLength
            switch node.kind {
                case .window(let window):
                    window.bind(to: self, adaptiveWeight: weight, index: INDEX_BIND_LAST)
                case .container(let orientation, let layout, let children):
                    let layout = node.path.flatMap { memory[$0]?.layout } ?? layout
                    let container = TilingContainer(parent: self, adaptiveWeight: weight, orientation, layout, index: INDEX_BIND_LAST)
                    let childRect = self.orientation == .h
                        ? ResolvedLayoutRect(width: rect.width * share, height: rect.height)
                        : ResolvedLayoutRect(width: rect.width, height: rect.height * share)
                    container.bindResolved(children, in: childRect, memory: memory)
            }
        }
    }

    /// Remembered siblings get their remembered share. The rest of the axis is split among the other siblings in
    /// proportion to their skeleton weights. The other siblings together get at least the share they'd get if the
    /// remembered shares and their skeleton weights were normalized together; the remembered shares are then scaled
    /// down, keeping their proportions. Otherwise remembered shares that fill the axis (e.g. recorded before a new
    /// window appeared in an empty slot) would leave no room for the other siblings
    private func rememberedShares(_ nodes: [ResolvedLayoutNode], _ memory: [[Int]: SkeletonSlotMemory]) -> [CGFloat] {
        let resolved = nodes.map { $0.weight ?? 1 }
        let remembered = nodes.map { $0.path.flatMap { memory[$0]?.share } }
        let rememberedSum = remembered.compactMap { $0 }.reduce(0, +)
        let restSum = zip(resolved, remembered).filter { $0.1 == nil }.reduce(0) { $0 + $1.0 }
        if rememberedSum == 0 { return resolved }
        if restSum == 0 { return remembered.map { ($0 ?? 0) / rememberedSum } }
        let restShare = max(1 - rememberedSum, restSum / (rememberedSum + restSum))
        let rememberedScale = (1 - restShare) / rememberedSum
        return zip(resolved, remembered).map { $0.1.map { $0 * rememberedScale } ?? $0.0 / restSum * restShare }
    }
}

extension Workspace {
    /// A new window opened next to a window of placeholder slot `1` must not join the main windows: bind it right
    /// outside of them, on the side where the rest of the windows are
    @MainActor func skeletonBindingDataForNewWindow(nextTo mru: Window) -> BindingData? {
        let root = rootTilingContainer
        let main = root.skeletonMainWindowIds
        guard let skeleton = activeLayoutSkeleton, main.contains(mru.windowId) else { return nil }
        var mainNode: TreeNode = mru
        while let parent = mainNode.parent as? TilingContainer, parent !== root,
              parent.allLeafWindowsRecursive.allSatisfy({ main.contains($0.windowId) })
        {
            mainNode = parent
        }
        guard let parent = mainNode.parent as? TilingContainer, let index = mainNode.ownIndex(in: .all) else { return nil }
        return BindingData(parent: parent, adaptiveWeight: WEIGHT_AUTO, index: index + (skeleton.root.othersFollowsMainSlot ? 1 : 0))
    }
}
