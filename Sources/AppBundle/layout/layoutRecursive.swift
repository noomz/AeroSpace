import AppKit
import Common

extension Workspace {
    @MainActor
    func layoutWorkspace() async throws { // todo revisit API
        try await layoutWorkspace(.tiling)
        try await layoutWorkspace(.floating)
    }

    @MainActor
    func layoutWorkspace(_ part: WorkspaceLayoutPart) async throws {
        if part == .tiling {
            rootTilingContainer.refreshLifeStatusRecursive() // Window statuses may have changed since normalizeContainers
        }
        if isEffectivelyEmpty { return }
        let rect = workspaceMonitorInfo.visibleRectPaddedByOuterGaps
        // If monitors are aligned vertically and the monitor below has smaller width, then macOS may not allow the
        // window on the upper monitor to take full width. rect.height - 1 resolves this problem
        // But I also faced this problem in monitors horizontal configuration. ¯\_(ツ)_/¯
        let context = LayoutContext(self)
        let container: TreeNode = switch part {
            case .tiling: rootTilingContainer
            case .floating: floatingWindowsContainer
        }
        lastAppliedLayoutPhysicalRect = Rect(topLeftX: rect.minX, topLeftY: rect.minY, width: rect.width, height: rect.height - 1)
        lastAppliedLayoutVirtualRect = rect
        try await container.layoutRecursive(rect.topLeftCorner, width: rect.width, height: rect.height - 1, virtual: rect, context)
    }
}

enum WorkspaceLayoutPart {
    /// Doesn't wait for the apps
    case tiling
    /// Waits until every app with a floating window on the workspace reports the window's rect
    case floating
}

extension TreeNode {
    @MainActor
    fileprivate func layoutRecursive(_ point: Point, width: CGFloat, height: CGFloat, virtual: Rect, _ context: LayoutContext) async throws {
        let physicalRect = Rect(topLeftX: point.x, topLeftY: point.y, width: width, height: height)
        switch nodeCases {
            case .monitor(let it):
                try await it.getWorkspacesContainerOrCreate().getVisibleWorkspaceOrCreate(parent: it)
                    .layoutRecursive(point, width: width, height: height, virtual: virtual, context)
            case .workspacesContainer: die()
            case .workspace(let workspace):
                lastAppliedLayoutPhysicalRect = physicalRect
                lastAppliedLayoutVirtualRect = virtual
                try await workspace.rootTilingContainer.layoutRecursive(point, width: width, height: height, virtual: virtual, context)
                try await workspace.floatingWindowsContainer.layoutRecursive(point, width: width, height: height, virtual: virtual, context)
            case .floatingWindowsContainer(let container):
                let windows = container.children.filterIsInstance(of: Window.self)
                // todo make it parallel among different workspaces. Get rid of 'try await'
                let cm = CancellationMode.cancellable
                let rects = try await windows.mapConcurrentlyOnMain(cm) { try await $0.getAxRect(cm) } // Probably not idempotent
                let cascade = config.defaultFloatingWindowPosition == .cascade
                var occupied: [Rect] = []
                var pending: [(Window, Rect?)] = []
                for (window, windowRect) in zip(windows, rects) {
                    window.lastAppliedLayoutPhysicalRect = nil
                    window.lastAppliedLayoutVirtualRect = nil
                    if cascade, window.initialFloatingLayout != .placed, !window.isFullscreen {
                        pending.append((window, windowRect))
                    } else if let frame = window.layoutFloatingWindow(context, windowRect), cascade {
                        occupied.append(frame)
                    }
                }
                for (window, windowRect) in pending {
                    if let frame = window.layoutFloatingWindow(context, windowRect, avoiding: occupied) {
                        occupied.append(frame)
                    }
                }
            case .window(let window):
                if window.windowId != currentlyManipulatedWithMouseWindowId {
                    lastAppliedLayoutVirtualRect = virtual
                    if window.isFullscreen && window == context.workspace.rootTilingContainer.mostRecentWindowRecursive {
                        lastAppliedLayoutPhysicalRect = nil
                        window.layoutFullscreen(context)
                    } else {
                        lastAppliedLayoutPhysicalRect = physicalRect
                        window.isFullscreen = false
                        window.setAxFrame(point, CGSize(width: width, height: height))
                    }
                }
            case .tilingContainer(let container):
                lastAppliedLayoutPhysicalRect = physicalRect
                lastAppliedLayoutVirtualRect = virtual
                switch container.layout {
                    case .tiles:
                        try await container.layoutTiles(point, width: width, height: height, virtual: virtual, context)
                    case .accordion:
                        try await container.layoutAccordion(point, width: width, height: height, virtual: virtual, context)
                }
            case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer,
                 .macosPopupWindowsContainer, .macosHiddenAppsWindowsContainer:
                return // Nothing to do for weirdos
        }
    }
}

private struct LayoutContext {
    let workspace: Workspace
    let resolvedGaps: ResolvedGaps

    @MainActor
    init(_ workspace: Workspace) {
        self.workspace = workspace
        self.resolvedGaps = ResolvedGaps(gaps: config.gaps, monitor: workspace.workspaceMonitorInfo)
    }
}

extension Window {
    @MainActor
    fileprivate func layoutFloatingWindow(_ context: LayoutContext, _ windowRect: Rect?, avoiding occupied: [Rect] = []) -> Rect? {
        let monitor = context.workspace.workspaceMonitorInfo
        var target = windowRect.map {
            $0.movedToMonitor(from: $0.center.monitorApproximation.visibleRect, to: monitor.visibleRect, wall: monitor.safeAreaRect)
        }
        let restoreSize: CGSize? = if case .restoreSize(let size) = initialFloatingLayout { size } else { nil }
        if isFullscreen {
            target = fullscreenRect(context).intersection(monitor.safeAreaRect)
            isFullscreen = false
        } else if initialFloatingLayout != .placed,
                  windowId != currentlyManipulatedWithMouseWindowId,
                  let size = restoreSize ?? windowRect?.size,
                  let origin = config.defaultFloatingWindowPosition.origin(for: size, in: monitor.safeAreaRect, avoiding: occupied)
        {
            target = Rect(topLeftX: origin.x, topLeftY: origin.y, width: size.width, height: size.height)
        } else if let restoreSize {
            target?.width = restoreSize.width
            target?.height = restoreSize.height
        }
        guard var target else { return nil }
        initialFloatingLayout = .placed
        // The wall waits for the drop. During a drag it would fight the mouse and block crossing to another monitor
        if !isLeftMouseButtonDown {
            target = target.clamped(in: monitor.safeAreaRect)
        }
        let resized = windowRect.map { !$0.size.isClose(to: target.size) } ?? true
        let moved = windowRect.map { !$0.topLeftCorner.isClose(to: target.topLeftCorner) } ?? true
        if moved || resized {
            setAxFrame(target.topLeftCorner, resized ? target.size : nil)
        }
        return target
    }

    @MainActor
    fileprivate func layoutFullscreen(_ context: LayoutContext) {
        let rect = fullscreenRect(context)
        setAxFrame(rect.topLeftCorner, rect.size)
    }

    @MainActor
    private func fullscreenRect(_ context: LayoutContext) -> Rect {
        noOuterGapsInFullscreen
            ? context.workspace.workspaceMonitorInfo.visibleRect
            : context.workspace.workspaceMonitorInfo.visibleRectPaddedByOuterGaps
    }
}

enum FloatingWindowPosition: Equatable {
    case unchanged
    case percent(x: Int, y: Int)
    case cascade

    func origin(for size: CGSize, in bounds: Rect, avoiding occupied: [Rect] = []) -> Point? {
        let travelX = max(0, bounds.width - size.width)
        let travelY = max(0, bounds.height - size.height)
        switch self {
            case .unchanged:
                return nil
            case .percent(let x, let y):
                return Point(x: bounds.minX + travelX * CGFloat(x) / 100, y: bounds.minY + travelY * CGFloat(y) / 100)
            case .cascade:
                let center = Point(x: bounds.minX + travelX / 2, y: bounds.minY + travelY / 2)
                let limit = Point(x: bounds.minX + travelX, y: bounds.minY + travelY)
                return cascadeOrigin(for: size, from: center, to: limit, avoiding: occupied)
        }
    }

    private func cascadeOrigin(for size: CGSize, from center: Point, to limit: Point, avoiding occupied: [Rect]) -> Point {
        let step: CGFloat = 28
        let titleBars = occupied.map { frame in
            Rect(topLeftX: frame.minX, topLeftY: frame.minY, width: frame.width, height: min(frame.height, step))
        }
        var origin = center
        var best = center
        var leastCovered = CGFloat.infinity
        while true {
            let frame = Rect(topLeftX: origin.x, topLeftY: origin.y, width: size.width, height: size.height)
            let covered = titleBars.reduce(CGFloat.zero) { sum, titleBar in
                let overlap = frame.intersection(titleBar)
                return sum + overlap.width * overlap.height
            }
            if covered == 0 { return origin }
            if covered < leastCovered {
                best = origin
                leastCovered = covered
            }
            let next = Point(x: min(origin.x + step, limit.x), y: min(origin.y + step, limit.y))
            if next == origin { return best }
            origin = next
        }
    }
}

extension Rect {
    /// A floating window that sits on monitor `from` but belongs to monitor `to` moves to the same relative spot on `to`.
    /// The window counts as already on `to` when its top-left is on `to` or inside its `wall`, even if its center is not.
    /// A window bigger than its monitor has its top-left pinned to the wall, and its center can land on a neighbor monitor.
    /// The wall can reach past `to` when the safe area has negative insets
    func movedToMonitor(from: Rect, to: Rect, wall: Rect) -> Rect {
        if from == to || to.contains(topLeftCorner) || wall.contains(topLeftCorner) { return self }
        return Rect(
            topLeftX: to.topLeftX + (topLeftX - from.topLeftX) / from.width * to.width,
            topLeftY: to.topLeftY + (topLeftY - from.topLeftY) / from.height * to.height,
            width: width,
            height: height,
        )
    }
}

extension Point {
    fileprivate func isClose(to other: Point) -> Bool { abs(x - other.x) <= 1 && abs(y - other.y) <= 1 }
}

extension CGSize {
    fileprivate func isClose(to other: CGSize) -> Bool { abs(width - other.width) <= 1 && abs(height - other.height) <= 1 }
}

extension TilingContainer {
    @MainActor
    fileprivate func layoutTiles(_ point: Point, width: CGFloat, height: CGFloat, virtual: Rect, _ context: LayoutContext) async throws {
        var point = point
        var virtualPoint = virtual.topLeftCorner

        let inhabitedChildren = inhabitedChildren

        guard let delta = ((orientation == .h ? width : height) - CGFloat(inhabitedChildren.sumOfDouble { $0.getWeight(orientation) }))
            .div(inhabitedChildren.count) else { return }

        let lastIndex = inhabitedChildren.indices.last
        for (i, child) in inhabitedChildren.enumerated() {
            child.setWeight(orientation, child.getWeight(orientation) + delta)
            let rawGap = context.resolvedGaps.inner.get(orientation).toDouble()
            // Gaps. Consider 4 cases:
            // 1. Multiple children. Layout first child
            // 2. Multiple children. Layout last child
            // 3. Multiple children. Layout child in the middle
            // 4. Single child   let rawGap = gaps.inner.get(orientation).toDouble()
            let gap = rawGap - (i == 0 ? rawGap / 2 : 0) - (i == lastIndex ? rawGap / 2 : 0)
            try await child.layoutRecursive(
                i == 0 ? point : point.addingOffset(orientation, rawGap / 2),
                width: orientation == .h ? child.hWeight - gap : width,
                height: orientation == .v ? child.vWeight - gap : height,
                virtual: Rect(
                    topLeftX: virtualPoint.x,
                    topLeftY: virtualPoint.y,
                    width: orientation == .h ? child.hWeight : width,
                    height: orientation == .v ? child.vWeight : height,
                ),
                context,
            )
            virtualPoint = orientation == .h ? virtualPoint.addingXOffset(child.hWeight) : virtualPoint.addingYOffset(child.vWeight)
            point = orientation == .h ? point.addingXOffset(child.hWeight) : point.addingYOffset(child.vWeight)
        }
    }

    @MainActor
    fileprivate func layoutAccordion(_ point: Point, width: CGFloat, height: CGFloat, virtual: Rect, _ context: LayoutContext) async throws {
        let inhabitedChildren = inhabitedChildren

        guard let mruIndex: Int = mostRecentInhabitedChild?.ownIndex(in: .inhabitedOnly) else { return }
        for (index, child) in inhabitedChildren.enumerated() {
            let padding = CGFloat(config.accordionPadding)
            let (lPadding, rPadding): (CGFloat, CGFloat) = switch index {
                case 0 where inhabitedChildren.count == 1: (0, 0)
                case 0:                                    (0, padding)
                case inhabitedChildren.indices.last:       (padding, 0)
                case mruIndex - 1:                         (0, 2 * padding)
                case mruIndex + 1:                         (2 * padding, 0)
                default:                                   (padding, padding)
            }
            switch orientation {
                case .h:
                    try await child.layoutRecursive(
                        point + Point(x: lPadding, y: 0),
                        width: width - rPadding - lPadding,
                        height: height,
                        virtual: virtual,
                        context,
                    )
                case .v:
                    try await child.layoutRecursive(
                        point + Point(x: 0, y: lPadding),
                        width: width,
                        height: height - lPadding - rPadding,
                        virtual: virtual,
                        context,
                    )
            }
        }
    }
}
