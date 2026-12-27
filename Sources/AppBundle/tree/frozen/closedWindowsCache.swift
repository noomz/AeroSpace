import AppKit
import Common

/// #lockscreen
/// First line of defence against lock screen
///
/// When you lock the screen, all accessibility API becomes unobservable (all attributes become empty, window id
/// becomes nil, etc.) which tricks AeroSpace into thinking that all windows were closed.
/// That's why every time a window dies AeroSpace caches the "entire world" (unless window is already presented in the cache)
/// so that once the screen is unlocked, AeroSpace could restore windows to where they were
@MainActor private var closedWindowsCache = FrozenWorld(monitors: [], floatingLayouts: [:])

/// Whether the screen is locked right now. See: onScreenLocked, onScreenUnlocked
@MainActor private var isScreenLocked = false
/// Read-only view for the window-events diff, which freezes while the screen is locked
@MainActor var screenIsLocked: Bool { isScreenLocked }
/// Whether the screen was locked at any point since closedWindowsCache was captured.
///
/// The cache exists only to survive the lock screen. macOS reuses window IDs of closed windows for brand new windows,
/// so if the cache was never "tested" by a lock screen, a matching window ID means a new window that got a recycled ID,
/// not a window that came back from the lock screen. Restoring the cache in that case moves the new window (and
/// everything else in the cache) to wherever the dead window used to be. https://github.com/nikitabobko/AeroSpace/issues/2234
@MainActor private var screenWasLockedSinceCaching = false
/// Counts screen locks, so a snapshot can tell whether it was taken behind the latest one
@MainActor private var screenLockCount = 0
/// The screenLockCount when the snapshot was taken behind the lock screen, or nil when it was taken while unlocked
@MainActor private var snapshotScreenLockCount: Int? = nil
@MainActor private var lastScreenUnlock: ContinuousClock.Instant? = nil

struct FrozenMonitor: Sendable {
    let visibleWorkspace: String
    let topLeftCorner: Point
    let workspaces: [FrozenWorkspace]

    @MainActor init(_ monitor: Monitor) {
        self.topLeftCorner = monitor.info.rect.topLeftCorner
        self.workspaces = monitor.getWorkspacesContainerOrCreate().children.map { FrozenWorkspace($0 as! Workspace) }
        self.visibleWorkspace = monitor.getWorkspacesContainerOrCreate().getVisibleWorkspaceOrCreate(parent: monitor).name
    }
}

struct FrozenWorkspace: Sendable {
    let name: String
    let rootTilingNode: FrozenContainer
    let floatingWindows: [FrozenWindow]
    let macosUnconventionalWindows: [FrozenWindow]
    let mostRecentWindowId: OpaqueWindowId?

    @MainActor init(_ workspace: Workspace) {
        name = workspace.name
        mostRecentWindowId = workspace.mostRecentWindowRecursive?.windowId
        rootTilingNode = FrozenContainer(workspace.rootTilingContainer)
        floatingWindows = workspace.floatingWindows.map(FrozenWindow.init)
        macosUnconventionalWindows =
            workspace.macOsNativeHiddenAppsWindowsContainer.children.map { FrozenWindow($0 as! Window) } +
            workspace.macOsNativeFullscreenWindowsContainer.children.map { FrozenWindow($0 as! Window) }
    }
}

@MainActor func cacheClosedWindowIfNeeded() {
    let windows = Workspace.all.flatMap(\.allLeafWindowsRecursive)
    if windows.allSatisfy({ closedWindowsCache.floatingLayouts[$0.windowId] != nil }) {
        // Already cached. The snapshot also covers the windows dying behind this lock
        if isScreenLocked { snapshotScreenLockCount = screenLockCount }
        return
    }
    closedWindowsCache = FrozenWorld(
        monitors: Monitor.all.map(FrozenMonitor.init),
        floatingLayouts: Dictionary(uniqueKeysWithValues: windows.map { ($0.windowId, $0.initialFloatingLayout) }),
    )
    // If the screen is locked, the window died because of the lock screen (or at least it's indistinguishable from it)
    screenWasLockedSinceCaching = isScreenLocked
    snapshotScreenLockCount = isScreenLocked ? screenLockCount : nil
}

@MainActor func isInClosedWindowsCache(_ windowId: OpaqueWindowId) -> Bool {
    closedWindowsCache.floatingLayouts[windowId] != nil
}

@MainActor func onScreenLocked() {
    isScreenLocked = true
    screenLockCount += 1
    screenWasLockedSinceCaching = true
}

@MainActor func onScreenUnlocked(at now: ContinuousClock.Instant = .now) {
    isScreenLocked = false
    lastScreenUnlock = now
}

/// Checks macOS session dictionary at cold start so `screenIsLocked` is accurate even if
/// AeroSpace launches while the screen is already locked (V71, C37).
func readInitialScreenLockedState(
    sessionDictProvider: () -> [String: Any]? = { CGSessionCopyCurrentDictionary() as? [String: Any] },
) -> Bool {
    (sessionDictProvider()?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true
}

@MainActor func initializeScreenLockState(isLocked: Bool) {
    if isLocked {
        onScreenLocked()
    } else {
        isScreenLocked = false
    }
}

/// The longest a workspace waits for its windows after an unlock. See: isWaitingForWindowsToReturn
let windowsReturnHoldCap: Duration = .seconds(5)

/// Whether `workspace` should not be unhidden or laid out yet, because windows that died behind the latest lock screen
/// are not back.
///
/// After an unlock, windows come back one by one: the focus lookup of any session registers the focused window first,
/// and its return restores the snapshot with only the windows that are back so far. A layout in between draws that
/// partial tree, for example the focused window alone at full size. The wait ends once every window of the
/// workspace's snapshot is bound again, or `windowsReturnHoldCap` after the unlock, for a window that really closed.
@MainActor func isWaitingForWindowsToReturn(_ workspace: Workspace, now: ContinuousClock.Instant = .now) -> Bool {
    guard !isScreenLocked,
          snapshotScreenLockCount == screenLockCount,
          let lastScreenUnlock, now - lastScreenUnlock < windowsReturnHoldCap,
          let frozen = closedWindowsCache.monitors.lazy.flatMap(\.workspaces).first(where: { $0.name == workspace.name })
    else { return false }
    let bound = workspace.allLeafWindowsRecursive.map(\.windowId).toSet()
    return frozen.windowIds.contains { !bound.contains($0) }
}

extension FrozenWorkspace {
    fileprivate var windowIds: [OpaqueWindowId] {
        rootTilingNode.windowIdsRecursive + floatingWindows.map(\.id) + macosUnconventionalWindows.map(\.id)
    }
}

extension FrozenContainer {
    fileprivate var windowIdsRecursive: [OpaqueWindowId] {
        children.flatMap {
            switch $0 {
                case .window(let window): [window.id]
                case .container(let container): container.windowIdsRecursive
            }
        }
    }
}

/// `windowById` resolves windows by id regardless of where they are bound. Unit tests pass their own
@MainActor func restoreClosedWindowsCacheIfNeeded(
    newlyDetectedWindow: Window,
    windowById: (OpaqueWindowId) -> Window? = { MacWindow.get(byId: $0) },
) async throws -> Bool {
    guard screenWasLockedSinceCaching,
          let floatingLayout = closedWindowsCache.floatingLayouts[newlyDetectedWindow.windowId] else { return false }
    newlyDetectedWindow.initialFloatingLayout = floatingLayout
    let monitors = globalUnsortedMonitorInfos
    let topLeftCornerToMonitorInfo = monitors.grouped { $0.rect.topLeftCorner }
    // Resolve the windows before the restore detaches any tree
    let windows: [OpaqueWindowId: Window] = closedWindowsCache.floatingLayouts.keys.reduce(into: [:]) { $0[$1] = windowById($1) }

    for monitor in closedWindowsCache.monitors {
        for frozenWorkspace in monitor.workspaces {
            let workspace = Workspace.getOrCreate(byName: frozenWorkspace.name)
            _ = topLeftCornerToMonitorInfo[monitor.topLeftCorner]?
                .singleOrNil()?
                .bindWorkspace(workspace)
            for frozenWindow in frozenWorkspace.floatingWindows {
                windows[frozenWindow.id]?.bindAsFloatingWindow(to: workspace)
            }
            for frozenWindow in frozenWorkspace.macosUnconventionalWindows { // Will get fixed by normalizations
                windows[frozenWindow.id]?.bindAsFloatingWindow(to: workspace)
            }
            let prevRoot = workspace.rootTilingContainer // Save prevRoot into a variable to avoid it being garbage collected earlier than needed
            let potentialOrphans = prevRoot.allLeafWindowsRecursive
            prevRoot.unbindFromParent()
            bindFrozenContainer(frozenWorkspace.rootTilingNode, parent: workspace, index: INDEX_BIND_LAST) { windows[$0] }
            adoptRestoredTemplateMembership(workspace) // Before the orphans below, which stay a change for the template
            for window in (potentialOrphans - workspace.rootTilingContainer.allLeafWindowsRecursive) {
                _ = try await window.relayoutWindow(on: workspace, .cancellable, forceTile: true)
            }
            if let mostRecentWindow = frozenWorkspace.mostRecentWindowId.flatMap({ MacWindow.get(byId: $0) }),
               mostRecentWindow.nodeWorkspace == workspace
            {
                mostRecentWindow.markAsMostRecentChild()
            }
        }

        _ = topLeftCornerToMonitorInfo[monitor.topLeftCorner]?
            .singleOrNil()?
            .setVisibleWorkspace(Workspace.getOrCreate(byName: monitor.visibleWorkspace))
    }
    return true
}

// Consider the following case:
// 1. Close window
// 2. The previous step lead to caching the whole world
// 3. Change something in the layout
// 4. Lock the screen
// 5. The cache won't be updated because all alive windows are already cached
// 6. Unlock the screen
// 7. The wrong cache is used
//
// That's why we have to reset the cache every time layout changes. The layout can only be changed by running commands
// and with mouse manipulations
@MainActor func resetClosedWindowsCache() {
    closedWindowsCache = FrozenWorld(monitors: [], floatingLayouts: [:])
    screenWasLockedSinceCaching = false
    snapshotScreenLockCount = nil
}
