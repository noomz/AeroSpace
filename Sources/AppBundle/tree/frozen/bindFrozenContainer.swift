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
    let container = TilingContainer(
        parent: parent,
        adaptiveWeight: frozenContainer.weight,
        frozenContainer.orientation,
        frozenContainer.layout,
        index: index,
    )

    var allFound = true
    for child in frozenContainer.children {
        switch child {
            case .window(let w):
                if let window = windowById(w.id) {
                    window.bind(to: container, adaptiveWeight: w.weight, index: INDEX_BIND_LAST)
                } else {
                    allFound = false
                }
            case .container(let c):
                if !bindFrozenContainer(c, parent: container, index: INDEX_BIND_LAST, windowById: windowById) {
                    allFound = false
                }
        }
    }
    return allFound
}
