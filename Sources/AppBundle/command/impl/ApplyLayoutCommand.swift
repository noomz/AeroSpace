import AppKit
import Common

struct ApplyLayoutCommand: Command {
    let args: ApplyLayoutCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false // Reset only after a mutation, see run

    func run(_ env: CmdEnv, _ io: CmdIo) -> BinaryExitCode {
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        switch applyLayout(io.readStdin(), to: target.workspace) {
            case .success(let changed):
                if changed { resetClosedWindowsCache() }
                return .succ
            case .failure(let msg):
                return .fail(io.err(msg))
        }
    }
}

private let maxLayoutDepth = 64

/// Validates the whole request before it changes anything, then rebuilds the workspace's tiling tree without suspending.
/// Returns whether the tree changed.
@MainActor
func applyLayout(_ json: String, to workspace: Workspace) -> Result<Bool, String> {
    let envelope: LayoutEnvelope
    do {
        envelope = try JSONDecoder().decode(LayoutEnvelope.self, from: Data(json.utf8))
    } catch {
        return .failure("Invalid layout JSON: \(error)")
    }
    if envelope.version != LayoutEnvelope.currentVersion {
        return .failure("Unsupported layout version \(envelope.version). Supported version: \(LayoutEnvelope.currentVersion)")
    }
    if envelope.serverInstance != serverInstanceId {
        return .failure("The layout was read from another AeroSpace server instance. Read the layout again")
    }
    if envelope.workspace != workspace.name {
        return .failure("The layout is for workspace '\(envelope.workspace)', but the target workspace is '\(workspace.name)'")
    }
    let oldRoot = workspace.rootTilingContainer
    let liveWindows = oldRoot.allLeafWindowsRecursive
    if liveWindows.contains(where: { $0.lifeStatus != .alive }) {
        return .failure("Workspace '\(workspace.name)' has dead or invisible tiling windows that apply-layout can't preserve")
    }
    let current = LayoutSplit(oldRoot)
    if envelope.token != current.token {
        return .failure("The tree of workspace '\(workspace.name)' changed since the layout was read (stale token). Read the layout again")
    }
    let tree = envelope.root
    if tree.depth > maxLayoutDepth {
        return .failure("The layout is deeper than \(maxLayoutDepth) levels")
    }
    let requested = tree.windowIds
    let duplicates = Dictionary(grouping: requested, by: { $0 }).filter { $0.value.count > 1 }.keys
    if !duplicates.isEmpty {
        return .failure("Windows appear more than once in the layout: \(idList(duplicates))")
    }
    let liveIds = liveWindows.map(\.windowId).toSet()
    let unknown = requested.filter { !liveIds.contains($0) }
    if !unknown.isEmpty {
        return .failure("Windows are not tiling windows of workspace '\(workspace.name)': \(idList(unknown))")
    }
    let missing = liveIds.subtracting(requested)
    if !missing.isEmpty {
        return .failure("Tiling windows of workspace '\(workspace.name)' are missing from the layout: \(idList(missing))")
    }
    if tree == current { return .success(false) }
    let canonical = tree.canonical(.current)
    if canonical != tree {
        return .failure("The layout is not canonical. Normalization would change \(tree) into \(canonical)")
    }

    // Commit. Everything below runs without suspension points
    let oldFrozen = FrozenContainer(oldRoot)
    let frozen = frozenContainer(tree, weightsFrom: current.hasSameShape(as: tree) ? oldFrozen : nil)
    let recency = windowsByRecency(oldRoot)
    let ancestorMru: [(TreeNode, [TreeNode])] = sequence(first: workspace as TreeNode, next: { $0.parent }).map { ($0, Array($0._mruChildren)) }
    let windowById = Dictionary(uniqueKeysWithValues: liveWindows.map { ($0.windowId, $0) })

    let rootIndex = oldRoot.unbindFromParent().index
    check(bindFrozenContainer(frozen, parent: workspace, index: rootIndex) { windowById[$0] })
    let newRoot = workspace.rootTilingContainer

    // Binding marks every node as the most recent child up to the monitor. Replay the old recency inside the tree,
    // then restore the order above it
    for window in recency.reversed() {
        window.markAsMostRecentChild()
    }
    for (node, order) in ancestorMru {
        for child in order.reversed() {
            node._mruChildren.pushOrRaise(child === oldRoot ? newRoot : child)
        }
    }
    return .success(true)
}

private func idList(_ ids: some Sequence<OpaqueWindowId>) -> String {
    ids.map(\.rawId).sorted().map(String.init).joined(separator: ", ")
}

/// Most recent first: a depth-first walk that visits each container's children in MRU order
@MainActor
private func windowsByRecency(_ container: TilingContainer) -> [Window] {
    Array(container._mruChildren).flatMap { child -> [Window] in
        switch child.tilingTreeNodeCasesOrDie() {
            case .window(let w): [w]
            case .tilingContainer(let c): windowsByRecency(c)
        }
    }
}

/// Weights come from `old` at the same positions when the shape is unchanged; otherwise every node gets weight 1
private func frozenContainer(_ split: LayoutSplit, weightsFrom old: FrozenContainer?) -> FrozenContainer {
    FrozenContainer(
        children: split.children.enumerated().map { i, child in
            let oldChild = old?.children[i]
            switch child {
                case .window(let id):
                    let weight: CGFloat = if case .window(let w)? = oldChild { w.weight } else { 1 }
                    return .window(FrozenWindow(id: id, weight: weight))
                case .split(let s):
                    let oldContainer: FrozenContainer? = if case .container(let c)? = oldChild { c } else { nil }
                    return .container(frozenContainer(s, weightsFrom: oldContainer))
            }
        },
        layout: split.layout,
        orientation: split.orientation,
        weight: old?.weight ?? 1,
    )
}

extension LayoutSplit {
    /// Same orientations, layouts, and child kinds at every position. Window ids may differ
    fileprivate func hasSameShape(as other: LayoutSplit) -> Bool {
        orientation == other.orientation && layout == other.layout && children.count == other.children.count &&
            zip(children, other.children).allSatisfy {
                switch ($0, $1) {
                    case (.window, .window): true
                    case (.split(let a), .split(let b)): a.hasSameShape(as: b)
                    default: false
                }
            }
    }
}
