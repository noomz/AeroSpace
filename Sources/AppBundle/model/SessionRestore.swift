import AppKit
import Common
import Foundation

/// Process-wide startup readiness barrier (V71, C37), independent of task-local `isStartup`.
/// Transitions once per process: `loading → restoring → ready`.
/// Defaults to `.ready` so unit tests that do not execute `initAppBundle()` run normally.
enum StartupPhase: Equatable, Sendable {
    case loading
    case restoring
    case ready
}

@MainActor var startupPhase: StartupPhase = .ready

/// Immutable startup provenance latched once `startupPhase` reaches `.ready` (V70, V71, I.rst.probe).
struct StartupSessionInfo: Equatable, Sendable {
    let restored: Bool
    let sourceInstance: String?
    let checkpointGeneration: UInt64?
    let windowIdsStable: Bool
    let restoredWindowIds: [UInt64]
    let unmatchedWindowIds: [UInt64]
}

/// Remaps a floating window's saved unhidden frame from `sourceMonitorRect` onto `targetMonitorRect`
/// (if monitor topology changed) and clamps it inside `targetSafeAreaRect` (V71).
func remappedUnhiddenFrame(
    lastUnhiddenFrame: Rect,
    sourceMonitorRect: Rect?,
    targetMonitorRect: Rect,
    targetSafeAreaRect: Rect,
) -> Rect {
    if let source = sourceMonitorRect,
       source.width > 0,
       source.height > 0,
       source != targetMonitorRect
    {
        let propX = (lastUnhiddenFrame.topLeftX - source.topLeftX) / source.width
        let propY = (lastUnhiddenFrame.topLeftY - source.topLeftY) / source.height
        let remapped = Rect(
            topLeftX: targetMonitorRect.topLeftX + targetMonitorRect.width * propX,
            topLeftY: targetMonitorRect.topLeftY + targetMonitorRect.height * propY,
            width: lastUnhiddenFrame.width,
            height: lastUnhiddenFrame.height,
        )
        return remapped.clamped(in: targetSafeAreaRect)
    }
    return lastUnhiddenFrame.clamped(in: targetSafeAreaRect)
}

func proportionalPosition(for frame: Rect, in monitorRect: Rect) -> Point? {
    guard monitorRect.width > 0, monitorRect.height > 0 else { return nil }
    return Point(
        x: (frame.topLeftX - monitorRect.topLeftX) / monitorRect.width,
        y: (frame.topLeftY - monitorRect.topLeftY) / monitorRect.height,
    )
}

@MainActor
enum SessionRestore {
    private struct AppliedRestoreOutcome: Sendable {
        let sourceInstance: String
        let checkpointGeneration: UInt64
        let sourceExperimentalNativeTabs: Bool
        let restoredWindowIds: [UInt64]
        let unmatchedWindowIds: [UInt64]
    }

    private(set) static var pendingSnapshot: SessionSnapshot? = nil
    private static var pendingSavedKeys: Set<SavedWindowKey> = []
    private(set) static var didRestoreAtStartup: Bool = false
    private(set) static var hasAppliedStartupRestore: Bool = false
    private(set) static var latchedSessionInfo: StartupSessionInfo? = nil
    private(set) static var pendingTemplateAdoptions: [String: SavedTemplateAdoption] = [:]
    private static var appliedRestoreOutcome: AppliedRestoreOutcome? = nil

    static func resetStateForTests() {
        startupPhase = .ready
        pendingSnapshot = nil
        pendingSavedKeys = []
        didRestoreAtStartup = false
        hasAppliedStartupRestore = false
        latchedSessionInfo = nil
        pendingTemplateAdoptions = [:]
        appliedRestoreOutcome = nil
    }

    /// Starts the single-use startup barrier (`startupPhase = .loading`).
    static func beginLoading() {
        startupPhase = .loading
        pendingSnapshot = nil
        pendingSavedKeys = []
        didRestoreAtStartup = false
        hasAppliedStartupRestore = false
        latchedSessionInfo = nil
        pendingTemplateAdoptions = [:]
        appliedRestoreOutcome = nil
    }

    /// Step (3): Load and strictly validate `SessionSnapshot` into the pre-registration index (V70, V71).
    /// Invalid, corrupt, or stale-session snapshots are deleted from disk so startup falls back cleanly
    /// to normal registration with callbacks.
    @discardableResult
    static func prepareFromDisk(
        url: URL = SessionSnapshot.defaultUrl,
        expectedSession: String = bootAndLoginSessionId(),
    ) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else {
            pendingSnapshot = nil
            pendingSavedKeys = []
            return false
        }
        guard let snapshot = SessionSnapshot.read(from: url) else {
            eprint("Session snapshot at \(url.path) could not be decoded; deleting and falling back to normal startup")
            SessionSnapshot.delete(at: url)
            pendingSnapshot = nil
            pendingSavedKeys = []
            return false
        }
        do {
            try snapshot.validate(expectedSession: expectedSession)
        } catch {
            eprint("Session snapshot at \(url.path) failed validation (\(error)); deleting and falling back to normal startup")
            SessionSnapshot.delete(at: url)
            pendingSnapshot = nil
            pendingSavedKeys = []
            return false
        }
        pendingSnapshot = snapshot
        pendingSavedKeys = collectSavedKeys(in: snapshot)
        return true
    }

    /// V84 (B18): before startup registration, show on each live monitor the workspace the snapshot showed there, so an
    /// unmatched window's default startup placement (`monitorApproximation.visibleWorkspace`) lands on the restored
    /// workspace instead of a fresh-start one. Explicit `on-window-detected` moves run later and still win
    static func applySavedVisibilityBeforeRegistration(liveMonitors: [MonitorInfo]? = nil) {
        guard let snapshot = pendingSnapshot else { return }
        let monitors = liveMonitors ?? globalUnsortedMonitorInfos
        let live = monitors.enumerated().map { LiveMonitorDescriptor(index: $0.offset, $0.element) }
        let match = matchSavedMonitors(saved: snapshot.monitors, live: live, focusedWorkspace: snapshot.focusedWorkspace)
        for (liveIdx, wsName) in match.visibleWorkspaceByLiveIndex.sorted(by: { $0.key < $1.key }) {
            _ = monitors[liveIdx].setVisibleWorkspace(Workspace.getOrCreate(byName: wsName))
        }
    }

    /// Exact 3-tuple match `(nativeWindowId, pid, appBundleId)` against the validated startup snapshot (V70).
    /// Returns true only while startup restore is still pending so callbacks are suppressed for matched windows
    /// during step (4) registration and never after `startupPhase == .ready`.
    static func isMatchedWindow(_ window: Window) -> Bool {
        guard startupPhase != .ready, pendingSnapshot != nil, let key = window.savedWindowKey else {
            return false
        }
        return pendingSavedKeys.contains(key)
    }

    /// Step (5): Synchronously resolve all matched keys to live windows and restore the snapshot via
    /// `bindFrozenContainer`, preserving unmatched windows' placement, running `Workspace.forceAssignWorkspaces()`
    /// before final visibility/focus/sticky binding, and resetting stale `closedWindowsCache` (V70, V71, V72, C36).
    @discardableResult
    static func applyPendingRestoreIfNeeded(
        liveWindows: [Window]? = nil,
        liveMonitors: [MonitorInfo]? = nil,
    ) -> Bool {
        guard !hasAppliedStartupRestore else { return false }
        hasAppliedStartupRestore = true
        startupPhase = .restoring

        guard let snapshot = pendingSnapshot else {
            return false
        }

        let windows = liveWindows ?? defaultLiveWindows()
        let monitors = liveMonitors ?? globalUnsortedMonitorInfos
        guard !monitors.isEmpty else {
            pendingSnapshot = nil
            pendingSavedKeys = []
            return false
        }

        var matchedByKey: [SavedWindowKey: Window] = [:]
        var matchedByOpaqueId: [OpaqueWindowId: Window] = [:]
        for window in windows {
            guard let key = window.savedWindowKey, pendingSavedKeys.contains(key) else { continue }
            // Keep first exact match if duplicate live entries ever appear
            if matchedByKey[key] == nil {
                matchedByKey[key] = window
                matchedByOpaqueId[window.windowId] = window
            }
        }

        let restoredWindowIds = matchedByOpaqueId.keys.map(\.rawId).sorted()
        let unmatchedWindowIds = windows
            .filter { matchedByOpaqueId[$0.windowId] == nil && !($0.parent is MacosPopupWindowsContainer) }
            .map(\.windowId.rawId)
            .sorted()

        let liveDescriptors = monitors.enumerated().map { LiveMonitorDescriptor(index: $0.offset, $0.element) }
        let monitorMatch = matchSavedMonitors(
            saved: snapshot.monitors,
            live: liveDescriptors,
            focusedWorkspace: snapshot.focusedWorkspace,
        )

        var parkedRestores: [(window: Window, lastUnhiddenFrame: Rect, sourceMonitorRect: Rect?)] = []
        var restoredStickyWindows: [Window] = []
        var nextMissingId: UInt64 = UInt64.max

        func nextSentinelMissingId() -> OpaqueWindowId {
            while matchedByOpaqueId[OpaqueWindowId(nextMissingId)] != nil {
                nextMissingId &-= 1
            }
            let id = OpaqueWindowId(nextMissingId)
            nextMissingId &-= 1
            return id
        }

        func applyMetadata(_ saved: SavedWindow, to window: Window, isFloatingContainer: Bool) {
            if let size = saved.lastFloatingSize {
                window.lastFloatingSize = size.asCGSize
            }
            window.isSticky = saved.isSticky
            if saved.isSticky {
                restoredStickyWindows.append(window)
            }
            window.isFullscreen = saved.isFullscreen
            window.noOuterGapsInFullscreen = saved.noOuterGapsInFullscreen
            window.layoutReason = saved.layoutReason.layoutReason
            if isFloatingContainer {
                window.initialFloatingLayout = .placed
            }
            if let lastUnhiddenFrame = saved.lastUnhiddenFrame {
                parkedRestores.append((window, lastUnhiddenFrame.asRect, saved.sourceMonitorRect?.asRect))
            }
        }

        func buildFrozenContainer(_ saved: SavedContainer) -> FrozenContainer {
            let children: [FrozenTreeNode] = saved.children.map { child in
                switch child {
                    case .container(let nested):
                        return .container(buildFrozenContainer(nested))
                    case .window(let savedWin):
                        if let liveWin = matchedByKey[savedWin.key] {
                            applyMetadata(savedWin, to: liveWin, isFloatingContainer: false)
                            return .window(FrozenWindow(id: liveWin.windowId, weight: CGFloat(savedWin.weight)))
                        } else {
                            return .window(FrozenWindow(id: nextSentinelMissingId(), weight: CGFloat(savedWin.weight)))
                        }
                }
            }
            return FrozenContainer(
                children: children,
                layout: saved.layout,
                orientation: saved.orientation,
                weight: CGFloat(saved.weight),
                childIndicesInMruOrder: saved.childIndicesInMruOrder,
            )
        }

        for assignment in monitorMatch.assignments {
            let savedMonitor = snapshot.monitors[assignment.savedIndex]
            let liveMonitor = monitors[assignment.liveIndex]
            for savedWorkspace in savedMonitor.workspaces {
                let workspace = Workspace.getOrCreate(byName: savedWorkspace.name)
                _ = liveMonitor.bindWorkspace(workspace)

                let prevRoot = workspace.rootTilingContainer
                let unmatchedOrphans = prevRoot.allLeafWindowsRecursive.filter { matchedByOpaqueId[$0.windowId] == nil }

                let frozenRoot = buildFrozenContainer(savedWorkspace.rootTilingNode)
                prevRoot.unbindFromParent()
                bindFrozenContainer(frozenRoot, parent: workspace, index: INDEX_BIND_LAST) { matchedByOpaqueId[$0] }
                let restoredTilingMru = workspace.rootTilingContainer.mostRecentWindowRecursive

                for savedWin in savedWorkspace.floatingWindows {
                    guard let win = matchedByKey[savedWin.key] else { continue }
                    applyMetadata(savedWin, to: win, isFloatingContainer: true)
                    win.bindAsFloatingWindow(to: workspace)
                }

                for savedWin in savedWorkspace.macosUnconventionalWindows {
                    guard let win = matchedByKey[savedWin.key] else { continue }
                    applyMetadata(savedWin, to: win, isFloatingContainer: false)
                    let isHiddenApp = (win as? MacWindow)?.macApp.nsApp.isHidden == true &&
                        !config.automaticallyUnhideMacosHiddenApps
                    let container: NonLeafTreeNodeObject = isHiddenApp
                        ? workspace.macOsNativeHiddenAppsWindowsContainer
                        : workspace.macOsNativeFullscreenWindowsContainer
                    win.bind(to: container, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
                }

                // Keep unmatched live windows that landed on this workspace via on-window-detected / default placement (V72)
                for orphan in unmatchedOrphans {
                    bindNewTilingWindowSynchronously(workspace, window: orphan)
                }

                workspace.normalizeContainers()

                // Preserve restored tiling MRU (critical so tiled `isFullscreen` survives `layoutRecursive`, V71)
                if let restoredTilingMru, restoredTilingMru.nodeWorkspace == workspace {
                    restoredTilingMru.markAsMostRecentChild()
                }
                if let mruKey = savedWorkspace.mostRecentWindow,
                   let mruWin = matchedByKey[mruKey],
                   mruWin.nodeWorkspace == workspace
                {
                    mruWin.markAsMostRecentChild()
                }

                if let adoption = savedWorkspace.templateAdoption {
                    pendingTemplateAdoptions[savedWorkspace.name] = adoption
                }
            }
        }

        // Restore minimized windows with workspace affinity (V71)
        for savedMin in snapshot.minimizedWindows {
            guard let win = matchedByKey[savedMin.window.key] else { continue }
            applyMetadata(savedMin.window, to: win, isFloatingContainer: false)
            win.minimizedFromWorkspaceName = savedMin.workspace
            win.bind(to: macosMinimizedWindowsContainer, adaptiveWeight: 1, index: INDEX_BIND_LAST)
        }

        // V72: Workspace.forceAssignWorkspaces() runs before final visibility, focus, and sticky binding
        Workspace.forceAssignWorkspaces()

        // Final visibility per live monitor
        for (liveIdx, wsName) in monitorMatch.visibleWorkspaceByLiveIndex.sorted(by: { $0.key < $1.key }) {
            let ws = Workspace.getOrCreate(byName: wsName)
            let liveMonitor = monitors[liveIdx]
            if ws.nodeMonitorInfo?.rect.topLeftCorner == liveMonitor.rect.topLeftCorner {
                _ = liveMonitor.setVisibleWorkspace(ws)
            }
        }

        // Final focus
        if let focusedKey = snapshot.focusedWindow,
           let focusedWin = matchedByKey[focusedKey],
           focusedWin.nodeWorkspace?.name == snapshot.focusedWorkspace
        {
            _ = focusedWin.focusWindow()
        } else {
            _ = Workspace.getOrCreate(byName: snapshot.focusedWorkspace).focusWorkspace()
        }

        // Final sticky binding onto each sticky window's monitor's visible workspace
        for win in restoredStickyWindows where win.isSticky {
            win.bindStickyWindowToVisibleWorkspace()
        }
        moveStickyWindowsToVisibleWorkspaces()

        // Remap & clamp saved lastUnhiddenFrame against each window's final monitor (post force-assign & sticky)
        for item in parkedRestores {
            guard let targetMonitor = item.window.nodeWorkspace?.workspaceMonitorInfo else { continue }
            let remapped = remappedUnhiddenFrame(
                lastUnhiddenFrame: item.lastUnhiddenFrame,
                sourceMonitorRect: item.sourceMonitorRect,
                targetMonitorRect: targetMonitor.rect,
                targetSafeAreaRect: targetMonitor.safeAreaRect,
            )
            if let prop = proportionalPosition(for: remapped, in: targetMonitor.rect) {
                item.window.applyRestoredParkedPosition(proportional: prop)
            }
        }

        // V71: reset stale closedWindowsCache
        resetClosedWindowsCache()

        didRestoreAtStartup = true
        appliedRestoreOutcome = AppliedRestoreOutcome(
            sourceInstance: snapshot.serverInstance,
            checkpointGeneration: snapshot.checkpointGeneration,
            sourceExperimentalNativeTabs: snapshot.sourceExperimentalNativeTabs,
            restoredWindowIds: restoredWindowIds,
            unmatchedWindowIds: unmatchedWindowIds,
        )
        // Single-use: clear pending index once applied
        pendingSnapshot = nil
        pendingSavedKeys = []
        return true
    }

    /// Step (8): Latch immutable `StartupSessionInfo` and transition `startupPhase = .ready` (V70, V71).
    @discardableResult
    static func finishStartup(liveWindows: [Window]? = nil) -> StartupSessionInfo {
        if let existing = latchedSessionInfo {
            startupPhase = .ready
            return existing
        }
        let info: StartupSessionInfo
        if let outcome = appliedRestoreOutcome {
            info = StartupSessionInfo(
                restored: true,
                sourceInstance: outcome.sourceInstance,
                checkpointGeneration: outcome.checkpointGeneration,
                windowIdsStable: !outcome.sourceExperimentalNativeTabs && !experimentalNativeTabs,
                restoredWindowIds: outcome.restoredWindowIds,
                unmatchedWindowIds: outcome.unmatchedWindowIds,
            )
        } else {
            let windows = liveWindows ?? defaultLiveWindows()
            let unmatched = windows
                .filter { !($0.parent is MacosPopupWindowsContainer) }
                .map(\.windowId.rawId)
                .sorted()
            info = StartupSessionInfo(
                restored: false,
                sourceInstance: nil,
                checkpointGeneration: nil,
                windowIdsStable: !experimentalNativeTabs,
                restoredWindowIds: [],
                unmatchedWindowIds: unmatched,
            )
        }
        latchedSessionInfo = info
        pendingSnapshot = nil
        pendingSavedKeys = []
        startupPhase = .ready
        return info
    }

    /// Returns the immutable startup provenance once latched, or an un-restored fallback
    /// backed by startup-latched `experimentalNativeTabs` in unit tests that skip `initAppBundle()`.
    static var probeSessionInfo: StartupSessionInfo {
        latchedSessionInfo ?? StartupSessionInfo(
            restored: false,
            sourceInstance: nil,
            checkpointGeneration: nil,
            windowIdsStable: !experimentalNativeTabs,
            restoredWindowIds: [],
            unmatchedWindowIds: [],
        )
    }

    static func takePendingTemplateAdoption(for workspaceName: String) -> SavedTemplateAdoption? {
        pendingTemplateAdoptions.removeValue(forKey: workspaceName)
    }

    static func currentLiveWindows() -> [Window] {
        defaultLiveWindows()
    }

    private static func defaultLiveWindows() -> [Window] {
        if isUnitTest {
            return Workspace.all.flatMap(\.allLeafWindowsRecursive) +
                macosMinimizedWindowsContainer.children.filterIsInstance(of: Window.self) +
                macosPopupWindowsContainer.children.filterIsInstance(of: Window.self)
        } else {
            return MacWindow.allWindows
        }
    }

    private static func collectSavedKeys(in snapshot: SessionSnapshot) -> Set<SavedWindowKey> {
        var keys: Set<SavedWindowKey> = []
        func collect(_ container: SavedContainer) {
            for child in container.children {
                switch child {
                    case .container(let nested): collect(nested)
                    case .window(let win): keys.insert(win.key)
                }
            }
        }
        for monitor in snapshot.monitors {
            for workspace in monitor.workspaces {
                collect(workspace.rootTilingNode)
                for win in workspace.floatingWindows { keys.insert(win.key) }
                for win in workspace.macosUnconventionalWindows { keys.insert(win.key) }
            }
        }
        for min in snapshot.minimizedWindows {
            keys.insert(min.window.key)
        }
        return keys
    }
}
