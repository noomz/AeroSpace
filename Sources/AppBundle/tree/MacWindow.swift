import AppKit
import Common

final class MacWindow: Window {
    let macApp: MacApp
    private(set) var prevUnhiddenProportionalPositionInsideWorkspaceRect: Point?
    /// Explicit corner-parking state, separate from `prevUnhiddenProportionalPositionInsideWorkspaceRect`
    /// (which is also saved when entering macOS native fullscreen/minimize/hide without parking in a corner).
    private(set) var isParkedInCorner: Bool = false
    /// The monitor the window was on when it moved into the private Space; nil while it isn't there
    private var privateSpaceMonitorRect: Rect?

    @MainActor private init(
        _ id: OpaqueWindowId,
        _ actor: MacApp,
        lastFloatingSize: CGSize?,
        parent: NonLeafTreeNodeObject,
        adaptiveWeight: CGFloat,
        index: Int,
    ) {
        self.macApp = actor
        super.init(id: id, actor, lastFloatingSize: lastFloatingSize, parent: parent, adaptiveWeight: adaptiveWeight, index: index)
    }

    @MainActor static var allWindowsMap: [OpaqueWindowId: MacWindow] = [:]
    @MainActor static var allWindows: [MacWindow] { Array(allWindowsMap.values) }

    @MainActor
    @discardableResult
    static func getOrRegister(windowId: OpaqueWindowId, macApp: MacApp) async throws -> MacWindow? {
        if let existing = allWindowsMap[windowId] { return existing }
        let rect = try await macApp.getAxRect(windowId, .cancellable)
        let data = try await unbindAndGetBindingDataForNewWindow(
            windowId,
            macApp,
            isStartup
                ? (rect?.center.monitorApproximation ?? mainMonitorInfo).visibleWorkspace
                : globalFocus.workspace,
            window: nil,
            .cancellable,
        )
        guard let data = data.valueOrNilIfTimeout else { return nil }

        // atomic synchronous section
        if let existing = allWindowsMap[windowId] { return existing }
        let window = MacWindow(windowId, macApp, lastFloatingSize: rect?.size, parent: data.parent, adaptiveWeight: data.adaptiveWeight, index: data.index)
        if window.isFloating, isStartup || config.defaultFloatingWindowPosition == .unchanged {
            window.initialFloatingLayout = .placed
        }
        allWindowsMap[windowId] = window

        try await withRulesPending(window) {
            try await debugWindowsIfRecording(window, .cancellable)
            if try await !restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: window),
               !SessionRestore.isMatchedWindow(window)
            {
                await runOnWindowDetected(ifConventional: window)
            }
        }
        return window
    }

    // var description: String {
    //     let description = [
    //         ("title", title),
    //         ("role", axWindow.get(Ax.roleAttr)),
    //         ("subrole", axWindow.get(Ax.subroleAttr)),
    //         ("identifier", axWindow.get(Ax.identifierAttr)),
    //         ("modal", axWindow.get(Ax.modalAttr).map { String($0) } ?? ""),
    //         ("windowId", String(windowId)),
    //     ].map { "\($0.0): '\(String(describing: $0.1))'" }.joined(separator: ", ")
    //     return "Window(\(description))"
    // }

    func isWindowHeuristic(_ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> ResOrTimeout<Bool> { // todo cache
        try await macApp.isWindowHeuristic(windowId, windowLevel, cm)
    }

    func isDialogHeuristic(_ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> ResOrTimeout<Bool> { // todo cache
        try await macApp.isDialogHeuristic(windowId, windowLevel, cm)
    }

    func dumpAxInfo(_ cm: CancellationMode) async throws -> [String: Json] {
        try await macApp.dumpWindowAxInfo(windowId: windowId, cm)
    }

    @MainActor func getWindowLevel(_ cm: CancellationMode) async throws -> MacOsWindowLevel? {
        try await macApp.getWindowLevel(windowId, cm)
    }

    func setNativeFullscreen(_ value: Bool) {
        macApp.setNativeFullscreen(windowId, value)
    }

    func setNativeMinimized(_ value: Bool) {
        macApp.setNativeMinimized(windowId, value)
    }

    // skipClosedWindowsCache is an optimization when it's definitely not necessary to cache closed window.
    //                        If you are unsure, it's better to pass `false`
    @MainActor
    func garbageCollect(skipClosedWindowsCache: Bool) {
        if MacWindow.allWindowsMap.removeValue(forKey: windowId) == nil {
            return
        }
        returnToScreenIfInPrivateSpace()
        if !skipClosedWindowsCache { cacheClosedWindowIfNeeded() }
        let parent = unbindFromParent().parent
        let deadWindowWorkspace = parent.nodeWorkspace
        let focus = globalFocus
        if let deadWindowWorkspace, deadWindowWorkspace == focus.workspace ||
            deadWindowWorkspace == prevFocusedWorkspace && prevFocusedWorkspaceDate.distance(to: .now) < 1
        {
            switch parent.cases {
                case .tilingContainer, .floatingWindowsContainer, .macosHiddenAppsWindowsContainer, .macosFullscreenWindowsContainer:
                    let deadWindowFocus = deadWindowWorkspace.toLiveFocus()
                    _ = setFocus(to: deadWindowFocus)
                    // Guard against "Apple Reminders popup" bug: https://github.com/nikitabobko/AeroSpace/issues/201
                    if focus.windowOrNil?.app.pid != app.pid {
                        // Force focus to fix macOS annoyance with focused apps without windows.
                        //   https://github.com/nikitabobko/AeroSpace/issues/65
                        deadWindowFocus.windowOrNil?.nativeFocus()
                    }
                case .macosPopupWindowsContainer, // Don't switch back on popup destruction
                     .workspace, // Workspace is invalid parent for windows
                     .monitor, // Monitor is invalid parent for windows
                     .workspacesContainer, // WorkspacesContainer is invalid parent for windows
                     .macosMinimizedWindowsContainer: // Don't switch back on minimized windows destruction
                    break
            }
        }
    }

    override func getTitle(_ cm: CancellationMode) async throws -> String { try await macApp.getAxTitle(windowId, cm) ?? "" }

    override func isMacosFullscreen(_ cm: CancellationMode) async throws -> Bool { try await macApp.isMacosNativeFullscreen(windowId, cm) == true }
    override func isMacosMinimized(_ cm: CancellationMode) async throws -> Bool { try await macApp.isMacosNativeMinimized(windowId, cm) == true }
    override func getMacosWindowNativeState(_ cm: CancellationMode) async throws -> MacosWindowNativeState {
        try await macApp.getMacosWindowNativeState(windowId, cm) ?? .normal
    }

    @MainActor override func nativeFocus() {
        macApp.nativeFocus(windowId)
    }

    @MainActor func nativeFocusAndWait() async throws {
        try await macApp.nativeFocusAndWait(windowId)
    }

    override func closeAxWindow() {
        garbageCollect(skipClosedWindowsCache: true)
        macApp.closeAndUnregisterAxWindow(windowId)
    }

    /// Save the current window position so it can be restored later by unhideFromCorner.
    @MainActor
    @discardableResult
    func saveFloatingPositionIfNeeded() async throws -> Bool {
        guard !screenSleepWakeInProgress else { return false }
        guard prevUnhiddenProportionalPositionInsideWorkspaceRect == nil else { return true }
        guard let workspace = nodeWorkspace else { return false }
        let workspaceRect = workspace.workspaceMonitorInfo.rect
        let visibleRect = workspace.workspaceMonitorInfo.visibleRect
        guard let windowRect = try await getAxRect(.cancellable) else { return false }
        // Check again after the suspension point above. Another hideInCorner/unhideFromCorner
        // cycle may have already saved the correct position while this AX read was awaiting.
        guard !screenSleepWakeInProgress else { return false }
        guard prevUnhiddenProportionalPositionInsideWorkspaceRect == nil else { return true }
        guard let snapshot = floatingPositionSnapshot(
            windowRect: windowRect,
            workspaceRect: workspaceRect,
            visibleRect: visibleRect,
        ) else { return false }
        prevUnhiddenProportionalPositionInsideWorkspaceRect = snapshot
        return true
    }

    private func floatingPositionSnapshot(windowRect: Rect, workspaceRect: Rect, visibleRect: Rect) -> Point? {
        if workspaceRect.width <= 0 || workspaceRect.height <= 0 { return nil }

        let topLeftCorner = windowRect.topLeftCorner
        let absolutePoint = topLeftCorner - workspaceRect.topLeftCorner
        let snapshot = Point(x: absolutePoint.x / workspaceRect.width, y: absolutePoint.y / workspaceRect.height)

        // Reject positions that look like AeroSpace hide corners.
        // Hide corners place window's top-left at visible monitor bottom edge, sometimes outside X bounds.
        // This protects against saving wrong positions after macOS wake from sleep.
        let tolerance: CGFloat = 5
        let isNearBottomEdge = topLeftCorner.y >= visibleRect.maxY - tolerance
        let isNearRightHideCorner = topLeftCorner.x >= visibleRect.maxX - tolerance
        let isNearLeftHideCorner = topLeftCorner.x + windowRect.width <= visibleRect.minX + tolerance
        let looksLikeHideCorner = isNearBottomEdge && (isNearLeftHideCorner || isNearRightHideCorner)
        return looksLikeHideCorner ? nil : snapshot
    }

    // todo it's part of the window layout and should be moved to layoutRecursive.swift
    @MainActor
    func hideInCorner(_ corner: OptimalHideCorner) async throws {
        guard !screenSleepWakeInProgress else { return }
        guard let nodeMonitorInfo else { return }
        // Don't move a floating window to a hide corner unless we know how to restore it.
        guard try await saveFloatingPositionIfNeeded() else { return }
        guard !screenSleepWakeInProgress else { return }
        let p: Point
        switch corner {
            case .bottomLeftCorner:
                guard let s = try await getAxSize(.cancellable) else { fallthrough }
                // Zoom will jump off if you do one pixel offset https://github.com/nikitabobko/AeroSpace/issues/527
                // todo this ad hoc won't be necessary once I implement optimization suggested by Zalim
                let onePixelOffset = macApp.appId == .zoom ? .zero : Point(x: 1, y: -1)
                p = nodeMonitorInfo.visibleRect.bottomLeftCorner + onePixelOffset + Point(x: -s.width, y: 0)
            case .bottomRightCorner:
                // Zoom will jump off if you do one pixel offset https://github.com/nikitabobko/AeroSpace/issues/527
                // todo this ad hoc won't be necessary once I implement optimization suggested by Zalim
                let onePixelOffset = macApp.appId == .zoom ? .zero : Point(x: 1, y: 1)
                p = nodeMonitorInfo.visibleRect.bottomRightCorner - onePixelOffset
        }
        setAxFrame(p, nil)
        isParkedInCorner = true
    }

    @MainActor
    func unhideFromCorner() {
        isParkedInCorner = false
        guard let prevUnhiddenProportionalPositionInsideWorkspaceRect else { return }
        guard let nodeWorkspace else { return } // hiding only makes sense for workspace windows
        guard let parent else { return }

        switch getChildParentRelation(child: self, parent: parent) {
            // Just a small optimization to avoid unnecessary AX calls for non floating windows
            // Tiling windows should be unhidden with layoutRecursive anyway
            case .floatingWindow:
                let monitor = nodeWorkspace.workspaceMonitorInfo
                let workspaceRect = monitor.rect
                // todo we probably should replace lastFloatingSize with proper floating window sizing
                // https://github.com/nikitabobko/AeroSpace/issues/1519
                let restored = Rect(
                    topLeftX: workspaceRect.topLeftX + workspaceRect.width * prevUnhiddenProportionalPositionInsideWorkspaceRect.x,
                    topLeftY: workspaceRect.topLeftY + workspaceRect.height * prevUnhiddenProportionalPositionInsideWorkspaceRect.y,
                    width: lastFloatingSize?.width ?? 0,
                    height: lastFloatingSize?.height ?? 0,
                ).clamped(in: monitor.safeAreaRect)

                setAxFrame(restored.topLeftCorner, nil)
                self.prevUnhiddenProportionalPositionInsideWorkspaceRect = nil
            case .tiling, .rootTilingContainer:
                // Tiling windows are positioned by layoutRecursive, safe to clear
                self.prevUnhiddenProportionalPositionInsideWorkspaceRect = nil
            case .macosNativeFullscreenWindow, .macosNativeHiddenAppWindow, .macosNativeMinimizedWindow,
                 .macosPopupWindow, .shimContainerRelation:
                // Preserve saved position — window is in a temporary macOS state and will
                // need the position when it returns to floating
                break
        }
    }

    @MainActor
    func markHiddenInPrivateSpace(monitorRect: Rect) {
        isParkedInCorner = false
        privateSpaceMonitorRect = monitorRect
    }

    var isHiddenInPrivateSpace: Bool { privateSpaceMonitorRect != nil }

    /// The window server's id. PrivateSpace needs it: SkyLight and the crash journal know only native ids
    var nativeWindowId: UInt32? { macApp.nativeWindowId(of: windowId) }

    override var savedWindowKey: SavedWindowKey? {
        nativeWindowId.map { SavedWindowKey(nativeWindowId: $0, pid: app.pid, appBundleId: app.rawAppBundleId) }
    }

    @MainActor
    override var parkedUnhiddenGeometry: (lastUnhiddenFrame: Rect, sourceMonitorRect: Rect)? {
        guard isParkedInCorner,
              let prop = prevUnhiddenProportionalPositionInsideWorkspaceRect,
              let monitorRect = nodeWorkspace?.workspaceMonitorInfo.rect
        else { return nil }
        let frame = Rect(
            topLeftX: monitorRect.topLeftX + monitorRect.width * prop.x,
            topLeftY: monitorRect.topLeftY + monitorRect.height * prop.y,
            width: lastFloatingSize?.width ?? 0,
            height: lastFloatingSize?.height ?? 0,
        )
        return (lastUnhiddenFrame: frame, sourceMonitorRect: monitorRect)
    }

    @MainActor
    override func applyRestoredParkedPosition(proportional: Point) {
        prevUnhiddenProportionalPositionInsideWorkspaceRect = proportional
        isParkedInCorner = true
    }

    var canHideInPrivateSpace: Bool {
        guard let parent else { return false }
        return switch getChildParentRelation(child: self, parent: parent) {
            case .tiling, .floatingWindow: true
            case .macosNativeFullscreenWindow, .macosNativeHiddenAppWindow, .macosNativeMinimizedWindow,
                 .macosPopupWindow, .rootTilingContainer, .shimContainerRelation: false
        }
    }

    @MainActor
    private func returnToScreenIfInPrivateSpace() {
        if let privateSpaceMonitorRect, let nativeWindowId {
            PrivateSpace.current?.unstash([nativeWindowId], toDisplayAt: privateSpaceMonitorRect.center.asCGPoint)
        }
    }

    /// The caller moves windows out of the private Space first, in one batch
    @MainActor
    func unhide() async throws {
        if let monitorRect = privateSpaceMonitorRect {
            privateSpaceMonitorRect = nil
            // The private Space keeps the frame, so a floating window whose workspace changed monitors needs a move
            if isFloating, let workspaceRect = nodeWorkspace?.workspaceMonitorInfo.rect, workspaceRect != monitorRect,
               let windowRect = try await getAxRect(.cancellable)
            {
                let proportional = windowRect.topLeftCorner - monitorRect.topLeftCorner
                setAxFrame(Point(
                    x: workspaceRect.topLeftX + workspaceRect.width * proportional.x / monitorRect.width,
                    y: workspaceRect.topLeftY + workspaceRect.height * proportional.y / monitorRect.height,
                ), nil)
            }
        }
        unhideFromCorner()
    }

    var isHiddenInCorner: Bool { isParkedInCorner }

    override var isHidden: Bool { isHiddenInCorner || isHiddenInPrivateSpace }

    override func getAxSize(_ cm: CancellationMode) async throws -> CGSize? {
        try await macApp.getAxSize(windowId, cm)
    }

    override func setAxFrame(_ topLeft: Point?, _ size: CGSize?) {
        macApp.setAxFrame(windowId, topLeft, size)
    }

    override func getAxRect(_ cm: CancellationMode) async throws -> Rect? {
        try await macApp.getAxRect(windowId, cm)
    }
}

extension Window {
    @MainActor
    func relayoutWindow(on workspace: Workspace, _ cm: CancellationMode, forceTile: Bool = false) async throws -> ResOrTimeout<Void> {
        let data: ResOrTimeout<BindingData> = forceTile
            ? .succ(unbindAndGetBindingDataForNewTilingWindow(workspace, window: self))
            : try await unbindAndGetBindingDataForNewWindow(self.asMacWindow().windowId, self.asMacWindow().macApp, workspace, window: self, cm)
        guard let data = data.valueOrNilIfTimeout else { return .timeout }
        bind(to: data.parent, adaptiveWeight: data.adaptiveWeight, index: data.index)
        return .succ(())
    }
}

// The function is private because it's unsafe. It leaves the window in unbound state
@MainActor
private func unbindAndGetBindingDataForNewWindow(_ windowId: OpaqueWindowId, _ macApp: MacApp, _ workspace: Workspace, window: Window?, _ cm: CancellationMode) async throws -> ResOrTimeout<BindingData> {
    let windowLevel = try await macApp.getWindowLevel(windowId, cm)
    return try await macApp.getAxUiElementWindowType(windowId, windowLevel, cm).map { windowType in
        switch windowType {
            case .popup: BindingData(parent: macosPopupWindowsContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
            case .dialog: BindingData(parent: workspace.floatingWindowsContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
            case .window: unbindAndGetBindingDataForNewTilingWindow(workspace, window: window)
        }
    }
}

@MainActor
func bindNewTilingWindowSynchronously(_ workspace: Workspace, window: Window) {
    let data = unbindAndGetBindingDataForNewTilingWindow(workspace, window: window)
    window.bind(to: data.parent, adaptiveWeight: data.adaptiveWeight, index: data.index)
}

// The function is private because it's unsafe. It leaves the window in unbound state
@MainActor
private func unbindAndGetBindingDataForNewTilingWindow(_ workspace: Workspace, window: Window?) -> BindingData {
    window?.unbindFromParent() // It's important to unbind to get correct data from below
    if let (tilingParent, index) = workspace.mostRecentWindowRecursive?.nearestAliveTilingParent() {
        return BindingData(parent: tilingParent, adaptiveWeight: WEIGHT_AUTO, index: index + 1)
    } else {
        return BindingData(
            parent: workspace.rootTilingContainer,
            adaptiveWeight: WEIGHT_AUTO,
            index: INDEX_BIND_LAST,
        )
    }
}

/// Windows whose on-window-detected rules are still running. Rules need the window bound in the tree, so it sits in its
/// pre-rule place meanwhile. The rules await (an AX title read per `%{window-title}`), and a session that runs in that gap
/// must not draw or announce that place: see `Workspace.isHeldByPendingRules` and `windowSnapshotEntry`
@MainActor private var windowsWithPendingRules: Set<OpaqueWindowId> = []
@MainActor var hasAnyPendingRules: Bool { !windowsWithPendingRules.isEmpty }
@MainActor private var layoutHeldByPendingRules = false

@MainActor
func withRulesPending(_ window: Window, _ body: () async throws -> ()) async rethrows {
    windowsWithPendingRules.insert(window.windowId)
    defer {
        windowsWithPendingRules.remove(window.windowId)
        // A cancelled session never reaches its own layout. The rules can also run in a focus-follows-mouse session,
        // which doesn't lay out at all
        if Task.isCancelled || layoutHeldByPendingRules {
            layoutHeldByPendingRules = false
            scheduleCancellableCompleteRefreshSession(.windowRulesSettled)
        }
    }
    try await body()
}

extension Window {
    @MainActor var hasPendingRules: Bool { windowsWithPendingRules.contains(windowId) }
}

extension Workspace {
    /// Re-tiling while a window on the workspace runs its rules would draw that window in its pre-rule place and push
    /// its siblings aside. The window that settles last schedules the skipped layout
    @MainActor func layoutWorkspaceUnlessRulesPending() async throws {
        if windowsWithPendingRules.contains(where: { Window.get(byId: $0)?.nodeWorkspace == self }) {
            layoutHeldByPendingRules = true
        } else {
            try await layoutWorkspace()
        }
    }
}

@MainActor
func runOnWindowDetected(ifConventional window: Window) async {
    switch window.windowParentCases {
        case .tilingContainer, .floatingWindowsContainer, .macosMinimizedWindowsContainer,
             .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer:
            let layout = global_layoutForNextDetectedWindow
            global_layoutForNextDetectedWindow = nil
            defer {
                if let layout {
                    await LayoutCommand(args: LayoutCmdArgs(rawArgs: [], toggleBetween: [layout]))
                        .run(.defaultEnv.withWindowId(window.windowId), .emptyStdin)
                }
            }
            if let layout {
                await LayoutCommand(args: LayoutCmdArgs(rawArgs: [], toggleBetween: [layout]))
                    .run(.defaultEnv.withWindowId(window.windowId), .emptyStdin)
            }
            _ = await onWindowDetected(.defaultEnv, CmdIoImpl.emptyStdinIgnoringOut, window)
        case .macosPopupWindowsContainer, nil:
            break
    }
}

@MainActor
func onWindowDetected(_ env: CmdEnv, _ io: CmdIo, _ window: Window) async -> Int32ExitCode {
    broadcastEvent(.windowDetected(
        windowId: window.windowId,
        workspace: window.nodeWorkspace?.name,
        appBundleId: window.app.rawAppBundleId,
        appName: window.app.name,
    ))
    var lastExitCode = Int32ExitCode.succ
    for callback in config.onWindowDetected where await callback.matches(window) {
        lastExitCode = await callback.run.run(env.withWindowId(window.windowId), io)
        if !callback.checkFurtherCallbacks {
            return lastExitCode
        }
    }
    return lastExitCode
}

extension WindowDetectedCallback {
    @MainActor
    func matches(_ window: Window) async -> Bool {
        switch self.matcher {
            case .legacy(let matcher):
                if let startupMatcher = matcher.duringAeroSpaceStartup, startupMatcher != isStartup {
                    return false
                }
                if let regex = matcher.windowTitleRegexSubstring, (try? await window.getTitle(.nonCancellable))?.contains(caseInsensitiveRegex: regex) != true {
                    return false
                }
                if let appId = matcher.appId, appId != window.app.rawAppBundleId {
                    return false
                }
                if let regex = matcher.appNameRegexSubstring, !(window.app.name ?? "").contains(caseInsensitiveRegex: regex) {
                    return false
                }
                if let workspace = matcher.workspace, workspace != window.nodeWorkspace?.name {
                    return false
                }
                return true
            case .command(let command):
                return await command.run(.defaultEnv.withWindowId(window.windowId), .emptyStdin).exitCode.rawValue == 0
        }
    }
}
