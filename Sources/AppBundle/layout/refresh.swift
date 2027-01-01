import AppKit
import Common

@MainActor
private var activeRefreshTask: Task<(), any Error>? = nil

/// True when the latest `refresh()` observed one or more timed-out apps (C37).
@MainActor var lastRefreshHadTimedOutApps: Bool = false

@MainActor
func scheduleCancellableCompleteRefreshSession(
    _ event: RefreshSessionEvent,
    optimisticallyPreLayoutWorkspaces: Bool = false,
) {
    if startupPhase != .ready || screenSleepWakeInProgress { return }
    activeRefreshTask?.cancel()
    let prev = activeRefreshTask
    activeRefreshTask = Task.startUnstructured { @MainActor in
        _ = await prev?.result
        try checkCancellation(.cancellable)
        await runHeavyCompleteRefreshSession(
            event,
            assumeCancellable: true,
            optimisticallyPreLayoutWorkspaces: optimisticallyPreLayoutWorkspaces,
        )
    }
}

@MainActor
func cancelCancellableCompleteRefreshSession() {
    activeRefreshTask?.cancel()
    activeRefreshTask = nil
}

@MainActor
func runHeavyCompleteRefreshSession(
    _ event: RefreshSessionEvent,
    assumeCancellable: Bool,
    layoutWorkspaces shouldLayoutWorkspaces: Bool = true,
    optimisticallyPreLayoutWorkspaces: Bool = false,
) async {
    let state = signposter.beginInterval(#function, "event: \(event) axTaskLocalAppThreadToken: \((axTaskLocalAppThreadToken?.idForDebug).prettyDescription)")
    defer { signposter.endInterval(#function, state) }
    if !TrayMenuModel.shared.isEnabled { return }
    if screenSleepWakeInProgress { return }
    let res = await Res {
        try await $refreshSessionEvent.withValue(event) {
            let nativeFocused = try await getNativeFocusedWindow(.cancellable)
            if let nativeFocused { try await debugWindowsIfRecording(nativeFocused, .cancellable) }
            updateFocusCache(nativeFocused)

            if shouldLayoutWorkspaces && optimisticallyPreLayoutWorkspaces { try await layoutWorkspaces() }

            await refreshModel_nonCancellable()
            try await refresh()
            if event.isStartup {
                gcMonitors()
                SessionRestore.applyPendingRestoreIfNeeded()
            }
            // After registration. On-window-detected rules run inside it, so a held workspace is projected by the settle refresh
            projectWorkspaceTemplates()
            gcMonitors()

            updateTrayText()
            SecureInputPanel.shared.refresh()
            try await normalizeLayoutReason()
            checkWindowEvents(endOfHeavySession: true)
            if shouldLayoutWorkspaces { try await layoutWorkspaces() } else { broadcastPendingWindowMoves() }
            SnapshotCheckpointer.shared.noteCommittedSessionBoundary()
        }
    }
    switch res {
        case .success(()): break
        case .failure(let err as CancellationError): check(assumeCancellable, "Non cancellable refresh session was canceled: \(err) (\(type(of: err)))")
        case .failure(let err): die("Illegal error: \(err)")
    }
}

@MainActor
func runLightSession<T>(
    _ event: RefreshSessionEvent,
    _: RunSessionGuard,
    body: @MainActor () async throws -> T,
) async throws -> T {
    let state = signposter.beginInterval(#function, "event: \(event) axTaskLocalAppThreadToken: \((axTaskLocalAppThreadToken?.idForDebug).prettyDescription)")
    defer { signposter.endInterval(#function, state) }
    activeRefreshTask?.cancel() // Give priority to runSession
    return try await $refreshSessionEvent.withValue(event) {
        let nativeFocused = try await getNativeFocusedWindow(.cancellable)
        if let nativeFocused { try await debugWindowsIfRecording(nativeFocused, .cancellable) }
        updateFocusCache(nativeFocused)
        let focusBefore = globalFocus.windowOrNil

        await refreshModel_nonCancellable()
        // So the command acts on the template tree, and the layout below doesn't project over the command's change
        if !event.isFocusFollowsMouse { projectWorkspaceTemplates() }
        let result = try await body()
        await refreshModel_nonCancellable()

        let focusAfter = globalFocus.windowOrNil

        updateTrayText()
        SecureInputPanel.shared.refresh()
        // A window in the private Space keeps the look it had when it was hidden, because its app doesn't redraw it there.
        // Focus it before showing it, or it shows that stale look and then redraws twice
        let focusBeforeShowing = focusBefore != focusAfter && (focusAfter as? MacWindow)?.isHiddenInPrivateSpace == true
        if focusBeforeShowing { try await (focusAfter as? MacWindow)?.nativeFocusAndWait() } // syncFocusToMacOs
        let toFocus = focusBefore != focusAfter && !focusBeforeShowing ? focusAfter : nil
        if !event.isFocusFollowsMouse {
            try await layoutWorkspaces(syncFocusToMacOs: { toFocus?.nativeFocus() })
        } else {
            broadcastPendingWindowMoves()
            toFocus?.nativeFocus() // syncFocusToMacOs
        }
        if !event.isFocusFollowsMouse { scheduleCancellableCompleteRefreshSession(event) }
        SnapshotCheckpointer.shared.noteCommittedSessionBoundary()
        return result
    }
}

enum RunSessionGuard: Sendable {
    case forceRun

    @MainActor
    static var isServerEnabled: Self? { TrayMenuModel.shared.isEnabled ? forceRun : nil }
    @MainActor
    static func isServerEnabled(orIsAllowedWhenDisabled command: (any Command)?) -> Self? {
        command is EnableCommand || command is QuitServerCommand ? .forceRun : .isServerEnabled
    }
    @MainActor
    static func checkServerIsEnabledOrDie(fileId: MyFileId = #myFileId) -> Self {
        .isServerEnabled ?? dieT("server is disabled", fileId: fileId)
    }
}

@MainActor
func refreshModel_nonCancellable() async {
    moveStickyWindowsToVisibleWorkspaces()
    if refreshSessionEvent?.isFocusFollowsMouse == true {
        await checkOnFocusChangedCallbacks_nonCancellable()
    } else {
        Workspace.garbageCollectUnusedWorkspaces()
        Workspace.forceAssignWorkspaces()
        await checkOnFocusChangedCallbacks_nonCancellable()
        normalizeContainers()
    }
    checkWindowEvents(endOfHeavySession: false)
}

@MainActor
private func refresh() async throws {
    // Garbage collect terminated apps and windows before working with all windows
    let mapping: [MacApp: ResOrTimeout<[OpaqueWindowId: WindowLifeStatus]>] = try await MacApp
        .refreshAllAndGetAliveWindowIds(frontmostAppBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    let aliveWindowIds = mapping.values.compactMap(\.valueOrNilIfTimeout).flatMap(\.keys).toSet()
    let timedOutApps = mapping.filter { $0.value == .timeout }.keys.toSet()
    lastRefreshHadTimedOutApps = !timedOutApps.isEmpty

    for window in MacWindow.allWindows {
        if !aliveWindowIds.contains(window.windowId) && !timedOutApps.contains(window.macApp) {
            window.lifeStatus = .dead
            window.garbageCollect(skipClosedWindowsCache: false)
        }
    }
    for (app, windows) in mapping {
        for (windowId, lifeStatus) in windows.valueOrNilIfTimeout ?? [:] {
            try await MacWindow.getOrRegister(windowId: windowId, macApp: app)?.lifeStatus = lifeStatus
        }
    }

    // Garbage collect workspaces after apps, because workspaces contain apps.
    Workspace.garbageCollectUnusedWorkspaces()
}

func refreshObs(_: AXObserver, _: AXUIElement, notif: CFString, _: UnsafeMutableRawPointer?) {
    let notif = notif as String
    Task.startUnstructured { @MainActor in
        if startupPhase != .ready || !TrayMenuModel.shared.isEnabled { return }
        scheduleCancellableCompleteRefreshSession(.ax(notif))
    }
}

struct CornerHiding {
    let visibleRect: Rect
    let otherMonitorRects: [Rect]
    let inset: CGFloat

    // macOS raises parked windows to keep their title bars on screen, by up to 52 pt on 27.3.
    private var estimatedTop: CGFloat { visibleRect.maxY - 52 }
    private var right: Point { visibleRect.bottomRightCorner - Point(x: inset, y: inset) }

    var needsWindowSize: Bool {
        otherMonitorRects.contains { $0.maxX > right.x && $0.maxY > estimatedTop }
    }

    func position(for size: CGSize?) -> Point {
        guard let size else { return right }
        let left = visibleRect.bottomLeftCorner + Point(x: inset - size.width, y: -inset)
        func overlap(at point: Point) -> CGFloat {
            let parked = Rect(topLeftX: point.x, topLeftY: estimatedTop, width: size.width, height: size.height)
            return otherMonitorRects.reduce(0) { total, monitor in
                let intersection = parked.intersection(monitor)
                return total + intersection.width * intersection.height
            }
        }
        return overlap(at: left) < overlap(at: right) ? left : right
    }
}

/// Calls `syncFocusToMacOs` once, as soon as the focused window is placed. The rest waits for replies from apps, and until the
/// focused window is raised, a sticky window or the old workspace covers it
@MainActor
private func layoutWorkspaces(syncFocusToMacOs: () -> () = {}) async throws {
    var isFocusSynced = false
    defer { if !isFocusSynced { syncFocusToMacOs() } }
    if startupPhase == .loading || (startupPhase == .restoring && !isStartup) { return }
    if screenSleepWakeInProgress { return }
    // Before anything is drawn, so no layout shows an arriving or departing window outside its template slot.
    // Before the exclusive tiling judgment too, so it judges the template tree
    if TrayMenuModel.shared.isEnabled { projectWorkspaceTemplates() }
    await judgeExclusiveTilingBeforeDraw()
    if !TrayMenuModel.shared.isEnabled {
        try await VirtualDisplay.releaseForLayout()
        for workspace in Workspace.all {
            try await unhide(workspace.allLeafWindowsRecursive as! [MacWindow], monitor: workspace.workspaceMonitorInfo) // todo as!
            try await workspace.layoutWorkspace() // Unhide tiling windows from corner
        }
        return
    }
    let privateSpace = config.hideWindowsInPrivateSpace ? PrivateSpace.getOrCreate() : nil
    let useVirtualDisplay = privateSpace == nil && config.hideWindowsInVirtualDisplay
    if !useVirtualDisplay || VirtualDisplay.isOutdated(monitors: globalUnsortedMonitorInfos) {
        try await VirtualDisplay.releaseForLayout()
    }
    let monitors = globalUnsortedMonitorInfos
    let monitorRects = monitors.map(\.rect)

    // to reduce flicker, first unhide visible workspaces, then hide invisible ones
    for monitor in monitors {
        let workspace = monitor.visibleWorkspace
        if isWaitingForWindowsToReturn(workspace) { continue } // Its windows stay where the lock screen left them
        projectWorkspaceTemplateIfWindowsChanged(workspace) // The previous monitor's layout awaits, and a window can bind meanwhile
        try await unhide(workspace.allLeafWindowsRecursive as! [MacWindow], monitor: monitor) // todo as!
        try await workspace.layoutWorkspaceUnlessRulesPending(.tiling)
    }
    syncFocusToMacOs()
    isFocusSynced = true
    for monitor in monitors {
        let workspace = monitor.visibleWorkspace
        if isWaitingForWindowsToReturn(workspace) { continue }
        try await workspace.layoutWorkspaceUnlessRulesPending(.floating)
    }
    let parkingRects = useVirtualDisplay ? VirtualDisplay.update(monitors: monitors) : [:]
    TrayMenuModel.shared.setIfChanged(\.hidingMethod, HidingMethod.select(
        privateSpaceAvailable: privateSpace != nil,
        virtualDisplayAvailable: !parkingRects.isEmpty,
        requested: config.hideWindowsInPrivateSpace || config.hideWindowsInVirtualDisplay,
    ))
    for workspace in Workspace.all where !workspace.isVisible {
        // hotfix: A concurrent refresh session may garbage collect the workspace while this loop is suspended
        // todo: drop this hotfix after we linearize all sessions
        guard let monitor = workspace.nodeMonitorInfo else { continue }
        let otherMonitorRects = monitorRects.filter { $0 != monitor.rect }
        // Skip windows in special macOS states - they're already invisible/handled by macOS
        // and their position was already saved when entering the macOS state
        let windows = (workspace.allLeafWindowsRecursive as! [MacWindow]).filter { // todo as!
            if case .macos = $0.layoutReason { false } else { true }
        }
        // Sticky windows should remain visible - don't hide them
        try await unhide(windows.filter(\.isSticky), monitor: monitor)
        let hideable = windows.filter { !$0.isSticky }
        let toStash = privateSpace == nil ? [] : hideable.filter(\.canHideInPrivateSpace)
        let toPark = privateSpace == nil ? hideable : hideable.filter { !$0.canHideInPrivateSpace }
        let hiddenByOtherMethod = toStash.filter { $0.isHidden && !$0.isHiddenInPrivateSpace } + toPark.filter(\.isHiddenInPrivateSpace)
        try await unhide(hiddenByOtherMethod, monitor: monitor)
        let toHide = toStash.filter { !$0.isHidden }
        let stashed = privateSpace?.stash(toHide, monitorRect: monitor.rect) ?? true
        for window in stashed ? toPark : toPark + toHide {
            try await window.park(otherMonitorRects: otherMonitorRects, parkingRect: parkingRects[monitor.scale])
        }
    }
    // Adding a display can move windows. Save their original positions in park() first.
    if useVirtualDisplay { VirtualDisplay.startIfNeeded(monitors: monitors) }
}

@MainActor
private func unhide(_ windows: [MacWindow], monitor: MonitorInfo) async throws {
    if let privateSpace = PrivateSpace.current {
        let hidden = windows.filter(\.isHiddenInPrivateSpace).compactMap(\.nativeWindowId)
        let shown = windows.filter { !$0.isHiddenInPrivateSpace && $0.canHideInPrivateSpace }.compactMap(\.nativeWindowId)
        privateSpace.unstash(hidden + privateSpace.stranded(shown), toDisplayAt: monitor.rect.center.asCGPoint)
    }
    for window in windows {
        try await window.unhide()
    }
}

@MainActor
private func normalizeContainers() {
    // Can't do it only for visible workspace because most of the commands support --window-id and --workspace flags
    for workspace in Workspace.all {
        workspace.normalizeContainers()
    }
}
