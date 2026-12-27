import Common

@MainActor func normalizeLayoutReason() async throws {
    for workspace in Workspace.all {
        let windows: [Window] = workspace.allLeafWindowsRecursive
        try await _normalizeLayoutReason(workspace: workspace, windows: windows)
    }
    try await _normalizeLayoutReason(workspace: globalFocus.workspace, windows: macosMinimizedWindowsContainer.children.filterIsInstance(of: Window.self))
    try await validateStillPopups()
}

@MainActor private func validateStillPopups() async throws {
    for node in macosPopupWindowsContainer.children {
        let popup = (node as! MacWindow)
        let windowLevel = try await popup.getWindowLevel(.cancellable)
        if try await popup.isWindowHeuristic(windowLevel, .cancellable) == .res(true) {
            try await withRulesPending(popup) {
                if case .res = try await popup.relayoutWindow(on: globalFocus.workspace, .cancellable),
                   !SessionRestore.isMatchedWindow(popup)
                {
                    await runOnWindowDetected(ifConventional: popup)
                }
            }
        }
    }
}

@MainActor private func _normalizeLayoutReason(workspace: Workspace, windows: [Window]) async throws {
    let cm = CancellationMode.cancellable
    let states = try await windows.mapConcurrentlyOnMain(cm) { try await $0.getMacosWindowNativeState(cm) }
    for (window, state) in zip(windows, states) {
        // Adapted from AeroSpork: the `.standard` branch below is synchronous, so without this a
        // cancelled refresh rebinds the whole tree instead of stopping. Also skip windows a
        // concurrent session collected while the prefetch above was awaiting.
        try checkCancellation(cm)
        guard window.parent != nil else { continue }
        let isMacosFullscreen = state == .nativeFullscreen
        let isMacosMinimized = state == .nativeMinimized
        let isMacosWindowOfHiddenApp = !isMacosFullscreen && !isMacosMinimized &&
            !config.automaticallyUnhideMacosHiddenApps && (window as? MacWindow)?.macApp.nsApp.isHidden == true
        // Adapted from AeroSpork's `willMutate` re-read: the snapshot predates this loop, and the
        // `.macos` exit path awaits (relayout), so a window can be un-minimized/un-fullscreened
        // underneath us. In steady state nothing mutates, so the re-read below stays off the hot
        // path; only windows about to move pay for it.
        let willMutate = switch window.layoutReason {
            case .standard: isMacosFullscreen || isMacosMinimized || isMacosWindowOfHiddenApp
            case .macos: !isMacosFullscreen && !isMacosMinimized && !isMacosWindowOfHiddenApp
        }
        if !willMutate { continue }
        let fresh = try await window.getMacosWindowNativeState(cm)
        // The read above awaits, so a CLI command can cancel this session or detach the window meanwhile.
        try checkCancellation(cm)
        guard window.parent != nil else { continue }
        let freshIsMacosFullscreen = fresh == .nativeFullscreen
        let freshIsMacosMinimized = fresh == .nativeMinimized
        let freshIsMacosWindowOfHiddenApp = !freshIsMacosFullscreen && !freshIsMacosMinimized &&
            !config.automaticallyUnhideMacosHiddenApps && (window as? MacWindow)?.macApp.nsApp.isHidden == true
        switch window.layoutReason {
            case .standard:
                guard let parent = window.windowParentCases else { continue }
                switch true {
                    case freshIsMacosFullscreen:
                        if window.isFloating { try await window.asMacWindow().saveFloatingPositionIfNeeded() }
                        window.layoutReason = .macos(prevParentKind: parent.kind)
                        window.bind(to: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
                    case freshIsMacosMinimized:
                        if window.isFloating { try await window.asMacWindow().saveFloatingPositionIfNeeded() }
                        window.minimizedFromWorkspaceName = workspace.name
                        window.layoutReason = .macos(prevParentKind: parent.kind)
                        window.bind(to: macosMinimizedWindowsContainer, adaptiveWeight: 1, index: INDEX_BIND_LAST)
                    case freshIsMacosWindowOfHiddenApp:
                        if window.isFloating { try await window.asMacWindow().saveFloatingPositionIfNeeded() }
                        window.layoutReason = .macos(prevParentKind: parent.kind)
                        window.bind(to: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
                    default: break
                }
            case .macos(let prevParentKind):
                if !freshIsMacosFullscreen && !freshIsMacosMinimized && !freshIsMacosWindowOfHiddenApp {
                    let targetWorkspace = window.minimizedFromWorkspaceName.map { Workspace.getOrCreate(byName: $0) } ?? workspace
                    window.minimizedFromWorkspaceName = nil
                    try await exitMacOsNativeUnconventionalState(window: window, prevParentKind: prevParentKind, workspace: targetWorkspace, .cancellable)
                }
        }
    }
}

@MainActor func exitMacOsNativeUnconventionalState(
    window: Window,
    prevParentKind: WindowParentCases.Kind,
    workspace: Workspace,
    _ cm: CancellationMode,
) async throws {
    window.layoutReason = .standard
    var relayoutResult: ResOrTimeout<Void> = .res(())
    switch prevParentKind {
        case .floatingWindowsContainer:
            window.bindAsFloatingWindow(to: workspace)
        case .tilingContainer:
            relayoutResult = try await window.relayoutWindow(on: workspace, cm, forceTile: true)
        case .macosPopupWindowsContainer: // Since the window was minimized/fullscreened it was mistakenly detected as popup. Relayout the window
            relayoutResult = try await window.relayoutWindow(on: workspace, cm)
        case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer: // wtf case, should never be possible. But If encounter it, let's just re-layout window
            relayoutResult = try await window.relayoutWindow(on: workspace, cm)
    }
    if case .timeout = relayoutResult {
        window.layoutReason = .macos(prevParentKind: prevParentKind)
    }
}
