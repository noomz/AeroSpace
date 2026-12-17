import AppKit
import Common

@MainActor private var focusFollowsMouseMonitor: Any? = nil
@MainActor private var focusFollowsTask: Task<(), any Error>? = nil
/// Where the mouse was when focus last moved by other means (a new window, a hotkey, a click).
/// While the mouse rests in the window under that point, it doesn't take focus back, so a new window that opened
/// away from the mouse isn't buried by a small mouse move. Cleared once the mouse rests on another window
@MainActor private var focusLatchPoint: Point? = nil

@MainActor func latchFocusFollowsMouse() {
    guard focusFollowsMouseMonitor != nil else { return }
    focusLatchPoint = NSEvent.mouseLocation.asMyPoint.withYAxisFlipped
}

@MainActor func syncFocusFollowsMouse() {
    if config.focusFollowsMouse.enabled == (focusFollowsMouseMonitor != nil) {
        return
    }

    if !config.focusFollowsMouse.enabled {
        NSEvent.removeMonitor(focusFollowsMouseMonitor.orDie())
        focusFollowsMouseMonitor = nil
        focusFollowsTask?.cancel()
        focusFollowsTask = nil
        focusLatchPoint = nil
        return
    }

    // Interestingly, this callback seems to not fire when the mouse is down which is good,
    // because this is how I want it to work for windows/tabs/files dragging
    focusFollowsMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { @MainActor event in
        let location = event.locationInWindow.asMyPoint.withYAxisFlipped
        focusFollowsTask?.cancel()
        guard let token: RunSessionGuard = .isServerEnabled else { return }
        focusFollowsTask = Task.startUnstructured { @MainActor in
            // The next mouse move cancels this task, so focus only moves once the mouse rests for delayMs.
            // A focus change made meanwhile (a keyboard command, a click) wins over the mouse
            let delayMs = config.focusFollowsMouse.delayMs
            if delayMs > 0 {
                let focusedBefore = globalFocus.windowOrNil
                try await Task.sleep(for: .milliseconds(delayMs))
                if globalFocus.windowOrNil != focusedBefore { return }
            }
            // Password and Touch ID prompts are accessory agents. They are frontmost, and they are not managed
            // windows, so globalFocus.windowOrNil still points at the tile underneath. Read frontmost after the delay:
            // the prompt can appear while the mouse is resting.
            if isFocusPinnedByFrontmostApp() { return }
            try checkCancellation(.cancellable)
            // Hit-test, so the window macOS draws on top wins, regardless of floating/tiling/sticky.
            // Menubar dropdowns and menu-like fake windows resolve to no managed window and are ignored.
            // Accessibility goes first, because it skips click-through overlays. When it doesn't resolve to a managed
            // window (it fails on some web content in WKWebView-based apps), the window server's z-order is the fallback
            guard let window = await windowUnder(location) else { return }
            try checkCancellation(.cancellable)
            if let latch = focusLatchPoint {
                let latched = await windowUnder(latch)
                try checkCancellation(.cancellable)
                if latched == window { return }
                if focusLatchPoint == latch { focusLatchPoint = nil }
            }
            if try await !shouldFocusOnHover(
                target: window,
                focused: globalFocus.windowOrNil,
                at: location,
                settings: config.focusFollowsMouse,
            ) { return }
            try checkCancellation(.cancellable)
            // Hidden workspaces park their windows in a monitor corner, so they can still be hit-tested.
            // Checked after the awaits above, because a workspace switch may have happened meanwhile
            guard window.nodeWorkspace == location.monitorApproximation.visibleWorkspace else { return }
            // The hit-test awaits above can outlive the moment the prompt appears.
            // focusWindow() is another await, so a prompt that appears inside that call is past this check
            if isFocusPinnedByFrontmostApp() { return }
            try await runLightSession(.focusFollowsMouse, token) {
                _ = window.focusWindow()
                window.nativeFocus()
            }
        }
    }
}

@MainActor
private func windowUnder(_ location: Point) async -> Window? {
    let axHit = await axWindowUnderMouse(location)
    return axHit.flatMap(Window.get(byNativeHit:)) ?? cgWindowUnderMouse(location).flatMap(Window.get(byNativeHit:))
}

/// Native window ids are mapped to `OpaqueWindowId` per app, so the hit-test reports the owning pid too
private struct NativeWindowHit: Sendable {
    let nativeWindowId: CGWindowID
    let pid: pid_t
}

extension Window {
    @MainActor fileprivate static func get(byNativeHit hit: NativeWindowHit) -> Window? {
        get(byNativeId: hit.nativeWindowId, pid: hit.pid)
    }
}

@MainActor
private func isFocusPinnedByFrontmostApp() -> Bool {
    guard let bundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
    return config.focusFollowsMouse.pinnedApps.contains(bundleId)
}

@concurrent
private nonisolated func axWindowUnderMouse(_ location: Point) async -> NativeWindowHit? {
    let systemwide = AXUIElementCreateSystemWide()
    var element: AXUIElement?
    if unsafe AXUIElementCopyElementAtPosition(systemwide, Float(location.x), Float(location.y), &element) != .success {
        return nil
    }
    guard let element else { return nil }
    // Some elements (Electron, Qt, web content) lack kAXWindowAttribute; the private API resolves them directly
    let window = element.getIndividual(Ax.parentWindowRecursive).valueOrNil() ?? element
    var pid: pid_t = 0
    guard let nativeWindowId = window.containingNativeWindowId().valueOrNil(),
          unsafe AXUIElementGetPid(window, &pid) == .success
    else { return nil }
    return NativeWindowHit(nativeWindowId: nativeWindowId, pid: pid)
}

/// The frontmost on-screen window containing the location, in window server z-order
private func cgWindowUnderMouse(_ location: Point) -> NativeWindowHit? {
    let state = signposter.beginInterval(#function)
    defer { signposter.endInterval(#function, state) }
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
    for window in windows {
        guard let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
              bounds.contains(location.asCGPoint),
              (window[kCGWindowAlpha as String] as? Double ?? 1) > 0 // Fully transparent windows aren't seen
        else { continue }
        guard let nativeWindowId = window[kCGWindowNumber as String] as? CGWindowID,
              let pid = window[kCGWindowOwnerPID as String] as? pid_t
        else { return nil }
        return NativeWindowHit(nativeWindowId: nativeWindowId, pid: pid)
    }
    return nil
}

@MainActor
func shouldFocusOnHover(
    target: Window,
    focused: Window?,
    at point: Point,
    settings: FocusFollowsMouse,
) async throws -> Bool {
    var cachedTargetRect: Rect? = nil
    var fetchedTargetRect = false
    @MainActor func targetRect() async throws -> Rect? {
        if !fetchedTargetRect {
            cachedTargetRect = try await target.getAxRect(.cancellable)
            fetchedTargetRect = true
        }
        return cachedTargetRect
    }

    if let focused, focused != target, let workspace = focused.nodeWorkspace, workspace == target.nodeWorkspace {
        let checkFloatingCover = settings.floatingCoverPercent > 0 && focused.isFloating
        let checkEnclosing = settings.ignoreEnclosingWindow && (focused.isFloating || target.isFloating)
        if checkFloatingCover || checkEnclosing,
           let focusedRect = try await focused.getAxRect(.cancellable)
        {
            let targetIsDrawnOnTopOfFocused = focusedRect.contains(point)
            if !targetIsDrawnOnTopOfFocused {
                if checkFloatingCover,
                   let monitor = focused.nodeMonitorInfo,
                   coversMonitor(focusedRect, visible: monitor.visibleRect, percent: settings.floatingCoverPercent)
                {
                    return false
                }
                if checkEnclosing,
                   let rect = try await targetRect(),
                   encloses(rect, focusedRect, safeArea: workspace.workspaceMonitorInfo.safeAreaRect)
                {
                    return false
                }
            }
        }
    }

    if settings.edgeInset > 0,
       let rect = try await targetRect(),
       !isPastEdgeInset(rect, point, inset: settings.edgeInset)
    {
        return false
    }

    return true
}

/// Windows that size in whole text cells (kitty) can end a point past the window they sit in
private let enclosingTolerance: CGFloat = 4

/// Only the part of `inner` inside the safe area counts: the rest is off screen or under the bar,
/// so raising `outer` would leave nothing of `inner` to see or to point at
private func encloses(_ outer: Rect, _ inner: Rect, safeArea: Rect) -> Bool {
    let visible = inner.intersection(safeArea)
    let t = enclosingTolerance
    return Rect(topLeftX: outer.minX - t, topLeftY: outer.minY - t, width: outer.width + 2 * t, height: outer.height + 2 * t)
        .contains(visible)
}

private func isPastEdgeInset(_ rect: Rect, _ point: Point, inset: Int) -> Bool {
    let dx = min(CGFloat(inset), rect.width / 4)
    let dy = min(CGFloat(inset), rect.height / 4)
    return Rect(topLeftX: rect.minX + dx, topLeftY: rect.minY + dy, width: rect.width - 2 * dx, height: rect.height - 2 * dy)
        .contains(point)
}

private func coversMonitor(_ rect: Rect, visible: Rect, percent: Int) -> Bool {
    let covered = rect.intersection(visible)
    let ratio = CGFloat(percent) / 100
    return covered.width >= visible.width * ratio && covered.height >= visible.height * ratio
}
