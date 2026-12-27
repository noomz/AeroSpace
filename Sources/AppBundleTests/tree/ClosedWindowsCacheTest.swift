@testable import AppBundle
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct ClosedWindowsCacheTest {
    init() {
        setUpWorkspacesForTests()
        resetClosedWindowsCache()
        onScreenUnlocked()
    }

    // https://github.com/nikitabobko/AeroSpace/issues/2234
    @Test func testDontRestoreCacheIfScreenWasNeverLocked() async throws {
        let workspace = Workspace.getOrCreate(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        cacheClosedWindowIfNeeded() // The window is about to die
        window.unbindFromParent()

        // macOS reuses window IDs. A brand new window may get the ID of a previously closed window
        let newWindow = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        let restored = try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: newWindow)
        assertFalse(restored)
    }

    @Test func testRestoreCacheIfScreenWasLockedAfterCaching() async throws {
        let workspace = Workspace.getOrCreate(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        cacheClosedWindowIfNeeded()
        window.unbindFromParent()

        onScreenLocked()
        onScreenUnlocked()

        let reappeared = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        let restored = try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: reappeared)
        assertTrue(restored)
    }

    @Test func testRestoreCacheIfCachedWhileScreenIsLocked() async throws {
        let workspace = Workspace.getOrCreate(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)

        onScreenLocked()
        cacheClosedWindowIfNeeded() // Lock screen makes AeroSpace think that the window died
        window.unbindFromParent()
        onScreenUnlocked()

        let reappeared = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        let restored = try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: reappeared)
        assertTrue(restored)
    }

    @Test func testUnlockDoesNotApplyInitialFloatingPositionAgain() async throws {
        let workspace = globalFocus.workspace
        let bounds = workspace.workspaceMonitorInfo.safeAreaRect
        config.defaultFloatingWindowPosition = .percent(x: 50, y: 50)
        let frame = Rect(topLeftX: bounds.minX, topLeftY: bounds.minY, width: 200, height: 100)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: frame)
        try await workspace.layoutWorkspace()
        window.setAxFrame(frame.topLeftCorner, nil)

        onScreenLocked()
        cacheClosedWindowIfNeeded()
        window.unbindFromParent()
        onScreenUnlocked()

        let reappeared = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, rect: frame)
        let restored = try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: reappeared)
        assertTrue(restored)
        assertTrue(reappeared.isFloating)
        try await workspace.layoutWorkspace()
        let afterUnlock = try await reappeared.getAxRect(.nonCancellable)
        assertEquals(afterUnlock, frame)
    }

    @Test func testDontRestoreCacheCapturedAfterUnlock() async throws {
        let workspace = Workspace.getOrCreate(byName: name)
        onScreenLocked()
        onScreenUnlocked()

        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        cacheClosedWindowIfNeeded() // Genuine close after the unlock
        window.unbindFromParent()

        let newWindow = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        let restored = try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: newWindow)
        assertFalse(restored)
    }

    @Test func testResetCacheForgetsScreenLock() async throws {
        let workspace = Workspace.getOrCreate(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        cacheClosedWindowIfNeeded()
        window.unbindFromParent()
        onScreenLocked()
        onScreenUnlocked()

        resetClosedWindowsCache() // E.g. the user ran a command that changed the layout
        let window2 = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)
        cacheClosedWindowIfNeeded()
        window2.unbindFromParent()

        let newWindow = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)
        let restored = try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: newWindow)
        assertFalse(restored)
    }

    @Test func testRestoreWindowSavedAfterMissingSibling() async throws {
        let workspaceA = Workspace.getOrCreate(byName: "a")
        let workspaceB = globalFocus.workspace
        let window1 = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer)
        let window2 = TestWindow.new(id: 2, parent: workspaceA.rootTilingContainer)

        onScreenLocked()
        cacheClosedWindowIfNeeded()
        window1.unbindFromParent()
        window2.unbindFromParent()
        onScreenUnlocked()

        // Windows re-register one at a time, each one bound to the focused workspace first
        let reappeared2 = TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer)
        try await assertRestored(reappeared2)
        assertEquals(workspaceA.rootTilingContainer.layoutDescription, .h_tiles([.window(2)]))
        assertEquals(workspaceB.rootTilingContainer.layoutDescription, .h_tiles([]))

        let reappeared1 = TestWindow.new(id: 1, parent: workspaceB.rootTilingContainer)
        try await assertRestored(reappeared1)
        assertEquals(workspaceA.rootTilingContainer.layoutDescription, .h_tiles([.window(1), .window(2)]))
        assertEquals(workspaceB.rootTilingContainer.layoutDescription, .h_tiles([]))
    }

    @Test func testRestoreWindowInNestedContainerWithMissingSibling() async throws {
        let workspaceA = Workspace.getOrCreate(byName: "a")
        let workspaceB = globalFocus.workspace
        let window1 = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer)
        let nested = TilingContainer.newVTiles(
            parent: workspaceA.rootTilingContainer,
            adaptiveWeight: 1,
            index: INDEX_BIND_LAST,
        )
        let window2 = TestWindow.new(id: 2, parent: nested)
        let window3 = TestWindow.new(id: 3, parent: nested)

        onScreenLocked()
        cacheClosedWindowIfNeeded()
        window1.unbindFromParent()
        window2.unbindFromParent()
        window3.unbindFromParent()
        onScreenUnlocked()

        let reappeared3 = TestWindow.new(id: 3, parent: workspaceB.rootTilingContainer)
        try await assertRestored(reappeared3)
        assertEquals(workspaceA.rootTilingContainer.layoutDescription, .h_tiles([.v_tiles([.window(3)])]))
        assertEquals(workspaceB.rootTilingContainer.layoutDescription, .h_tiles([]))

        let reappeared1 = TestWindow.new(id: 1, parent: workspaceB.rootTilingContainer)
        try await assertRestored(reappeared1)
        assertEquals(
            workspaceA.rootTilingContainer.layoutDescription,
            .h_tiles([.window(1), .v_tiles([.window(3)])]),
        )

        let reappeared2 = TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer)
        try await assertRestored(reappeared2)
        assertEquals(
            workspaceA.rootTilingContainer.layoutDescription,
            .h_tiles([.window(1), .v_tiles([.window(2), .window(3)])]),
        )
        assertEquals(workspaceB.rootTilingContainer.layoutDescription, .h_tiles([]))
    }

    @Test func testEmptyNestedContainerOfMissingWindowsIsNormalizedAway() async throws {
        let workspaceA = Workspace.getOrCreate(byName: "a")
        let workspaceB = globalFocus.workspace
        let nested = TilingContainer.newVTiles(
            parent: workspaceA.rootTilingContainer,
            adaptiveWeight: 1,
            index: INDEX_BIND_LAST,
        )
        let window1 = TestWindow.new(id: 1, parent: nested)
        let window2 = TestWindow.new(id: 2, parent: workspaceA.rootTilingContainer)

        onScreenLocked()
        cacheClosedWindowIfNeeded()
        window1.unbindFromParent()
        window2.unbindFromParent()
        onScreenUnlocked()

        let reappeared2 = TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer)
        try await assertRestored(reappeared2)
        assertEquals(workspaceA.rootTilingContainer.layoutDescription, .h_tiles([.v_tiles([]), .window(2)]))
        workspaceA.normalizeContainers()
        assertEquals(workspaceA.rootTilingContainer.layoutDescription, .h_tiles([.window(2)]))
    }

    @Test func testRestoreFloatingWindowWhileTiledSiblingIsMissing() async throws {
        let workspaceA = Workspace.getOrCreate(byName: "a")
        let workspaceB = globalFocus.workspace
        let window1 = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer)
        let window2 = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer)

        onScreenLocked()
        cacheClosedWindowIfNeeded()
        window1.unbindFromParent()
        window2.unbindFromParent()
        onScreenUnlocked()

        let reappeared2 = TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer)
        try await assertRestored(reappeared2)
        assertEquals(workspaceA.floatingWindows.map(\.windowId), [2])
        assertEquals(workspaceB.rootTilingContainer.layoutDescription, .h_tiles([]))
    }

    private func assertRestored(_ window: Window, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let restored = try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: window)
        assertTrue(restored, sourceLocation: sourceLocation)
    }

    /// h[1, v(2, 3)] dies behind the lock screen, then the screen is unlocked
    private func lockWithNestedWorkspace() -> (Workspace, ContinuousClock.Instant) {
        let workspace = Workspace.getOrCreate(byName: name)
        workspace.rootTilingContainer.apply {
            TestWindow.new(id: 1, parent: $0)
            TilingContainer.newVTiles(parent: $0, adaptiveWeight: 1).apply {
                TestWindow.new(id: 2, parent: $0)
                TestWindow.new(id: 3, parent: $0)
            }
        }
        onScreenLocked()
        cacheClosedWindowIfNeeded() // The lock screen makes AeroSpace think that the windows died
        for window in workspace.allLeafWindowsRecursive { window.unbindFromParent() }
        let unlock = ContinuousClock.now
        onScreenUnlocked(at: unlock)
        return (workspace, unlock)
    }

    /// A window comes back after the unlock and restores the snapshot with the windows that are back so far
    private func windowReturns(_ id: OpaqueWindowId, to workspace: Workspace, _ returned: inout [OpaqueWindowId: Window]) async throws {
        let window = TestWindow.new(id: id, parent: workspace.rootTilingContainer)
        returned[id] = window
        let lookup = returned
        assertTrue(try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: window) { lookup[$0] })
    }

    /// The focused window comes back first. Laying out before the others are back draws it alone at full size
    @Test func workspaceWaitsUntilEveryWindowIsBackAfterUnlock() async throws {
        let (workspace, unlock) = lockWithNestedWorkspace()
        var returned: [OpaqueWindowId: Window] = [:]
        try await windowReturns(2, to: workspace, &returned)
        assertTrue(isWaitingForWindowsToReturn(workspace, now: unlock + .milliseconds(500)))
        try await windowReturns(1, to: workspace, &returned)
        try await windowReturns(3, to: workspace, &returned)
        assertFalse(isWaitingForWindowsToReturn(workspace, now: unlock + .milliseconds(500)))
        assertEquals(workspace.rootTilingContainer.layoutDescription, .h_tiles([.window(1), .v_tiles([.window(2), .window(3)])]))
    }

    /// A window that really closed behind the lock screen never comes back, so the wait is capped
    @Test func aWindowThatClosedBehindTheLockHoldsTheWorkspaceOnlyUntilTheCap() async throws {
        let (workspace, unlock) = lockWithNestedWorkspace()
        var returned: [OpaqueWindowId: Window] = [:]
        try await windowReturns(1, to: workspace, &returned)
        try await windowReturns(2, to: workspace, &returned)
        assertTrue(isWaitingForWindowsToReturn(workspace, now: unlock + .seconds(2)))
        assertFalse(isWaitingForWindowsToReturn(workspace, now: unlock + windowsReturnHoldCap))
    }

    /// The cache is kept after a restore. A window that closes later must not make the next unlock wait
    @Test func aSnapshotFromAnEarlierLockDoesNotHoldTheNextUnlock() async throws {
        let (workspace, _) = lockWithNestedWorkspace()
        var returned: [OpaqueWindowId: Window] = [:]
        for id: OpaqueWindowId in [1, 2, 3] { try await windowReturns(id, to: workspace, &returned) }
        cacheClosedWindowIfNeeded() // Window 3 closes normally
        returned[3]?.unbindFromParent()
        onScreenLocked()
        let unlock = ContinuousClock.now
        onScreenUnlocked(at: unlock)
        assertFalse(isWaitingForWindowsToReturn(workspace, now: unlock + .milliseconds(500)))
    }
}
