import AppKit
import Common

/// Creates a TilingContainer for `frozenContainer` under `parent` and binds the frozen windows into it, recursively.
/// Closed windows cache restore and `apply-layout` both rebuild tiling trees through this function.
/// Windows that `windowById` can't resolve (not re-registered yet) are skipped. Present children are bound to the end in
/// frozen order, because a skipped sibling would make the frozen index point past the real children. Every re-registered
/// window reruns the restore, so the order becomes exact once all windows are back. Empty containers are removed by
/// normalizeContainers. Returns false if any window was skipped
@discardableResult
@MainActor
func bindFrozenContainer(
    _ frozenContainer: FrozenContainer,
    parent: NonLeafTreeNodeObject,
    index: Int,
    windowById: (OpaqueWindowId) -> Window?,
) -> Bool {
    let (_, allFound) = bindContainerReplayingMRU(frozenContainer, parent: parent, index: index, windowById: windowById)
    return allFound
}

/// Binds like `bindFrozenContainer`, but also replays the frozen MRU order of the container's children
/// (upstream d3baa2f8): every bind() marks the node as the most recent child, so without the replay the
/// MRU window of every workspace becomes the last restored window in tree order. Nodes are mapped by frozen
/// child index and only bound ones replay, because a skipped window would shift the bound positions.
@MainActor
private func bindContainerReplayingMRU(
    _ frozenContainer: FrozenContainer,
    parent: NonLeafTreeNodeObject,
    index: Int,
    windowById: (OpaqueWindowId) -> Window?,
) -> (TilingContainer, Bool) {
    let container = TilingContainer(
        parent: parent,
        adaptiveWeight: frozenContainer.weight,
        frozenContainer.orientation,
        frozenContainer.layout,
        index: index,
    )

    var boundByFrozenIndex: [Int: TreeNode] = [:]
    defer {
        for frozenIndex in frozenContainer.childIndicesInMruOrder.reversed() {
            boundByFrozenIndex[frozenIndex]?.markAsMostRecentChild()
        }
    }

    var allFound = true
    for (frozenIndex, child) in frozenContainer.children.enumerated() {
        switch child {
            case .window(let w):
                if let window = windowById(w.id) {
                    window.bind(to: container, adaptiveWeight: w.weight, index: INDEX_BIND_LAST)
                    boundByFrozenIndex[frozenIndex] = window
                } else {
                    allFound = false
                }
            case .container(let c):
                let (childContainer, childFound) = bindContainerReplayingMRU(c, parent: container, index: INDEX_BIND_LAST, windowById: windowById)
                boundByFrozenIndex[frozenIndex] = childContainer
                if !childFound {
                    allFound = false
                }
        }
    }
    return (container, allFound)
}
