import AppKit
import Common

enum FrozenTreeNode: Sendable {
    case container(FrozenContainer)
    case window(FrozenWindow)
}

struct FrozenContainer: Sendable {
    let children: [FrozenTreeNode]
    let childIndicesInMruOrder: [Int]
    let layout: Layout
    let orientation: Orientation
    let weight: CGFloat

    /// For constructed containers (apply-layout) there is no live MRU to replay; empty keeps the
    /// bind order as the MRU order, which is what this path did before d3baa2f8.
    init(children: [FrozenTreeNode], layout: Layout, orientation: Orientation, weight: CGFloat, childIndicesInMruOrder: [Int] = []) {
        self.children = children
        self.childIndicesInMruOrder = childIndicesInMruOrder
        self.layout = layout
        self.orientation = orientation
        self.weight = weight
    }

    @MainActor init(_ container: TilingContainer) {
        children = container.children.map {
            switch $0.nodeCases {
                case .window(let w): .window(FrozenWindow(w))
                case .tilingContainer(let c): .container(FrozenContainer(c))
                case .workspace,
                     .monitor,
                     .workspacesContainer,
                     .floatingWindowsContainer,
                     .macosMinimizedWindowsContainer,
                     .macosHiddenAppsWindowsContainer,
                     .macosFullscreenWindowsContainer,
                     .macosPopupWindowsContainer:
                    illegalChildParentRelation(child: $0, parent: container)
            }
        }
        childIndicesInMruOrder = container._mruChildren.compactMap { container.children.firstIndex(of: $0) }
        layout = container.layout
        orientation = container.orientation
        weight = getWeightOrNil(container) ?? 1
    }
}

struct FrozenWindow: Sendable {
    let id: OpaqueWindowId
    let weight: CGFloat

    init(id: OpaqueWindowId, weight: CGFloat) {
        self.id = id
        self.weight = weight
    }

    @MainActor init(_ window: Window) {
        id = window.windowId
        weight = getWeightOrNil(window) ?? 1
    }
}

@MainActor private func getWeightOrNil(_ node: TreeNode) -> CGFloat? {
    ((node.parent as? TilingContainer)?.orientation).map { node.getWeight($0) }
}
