@testable import AppBundle
import AppKit
import Common
import Foundation
import os
import Testing

private struct CheckpointerMockMonitorInfo: MonitorInfo {
    let monitorAppKitNsScreenScreensId: Int
    let displayId: CGDirectDisplayID?
    let name: String
    let rect: Rect
    let visibleRect: Rect
    let isMain: Bool
    let isBuiltIn: Bool
    let scale = DisplayScale.x2

    var width: CGFloat { rect.width }
    var height: CGFloat { rect.height }
}

private final class StrandedSkyLightMock: PrivateSpaceSkyLight {
    func createSpace() -> UInt64? { 99 }
    func moveWindows(_ windowIds: [UInt32], toSpace spaceId: UInt64) {}
    func destroySpace(_ spaceId: UInt64) {}
    func desktopSpace(ofDisplayAt point: CGPoint) -> UInt64 { 1 }
    func spaceIds(ofWindow windowId: UInt32) -> Set<UInt64> { [] } // Disjoint from user spaces -> stranded
    func userVisibleSpaceIds() -> Set<UInt64> { [1] }
}

@MainActor
private final class ManualTimerDriver {
    struct Scheduled {
        let fireAt: ContinuousClock.Instant
        let delay: Duration
        let action: @MainActor () -> ()
        var cancelled: Bool = false
    }

    var now: ContinuousClock.Instant = .now
    var scheduled: [Scheduled] = []

    func scheduler(delay: Duration, fire: @escaping @MainActor () -> ()) -> SnapshotTimerCancel {
        let index = scheduled.count
        scheduled.append(Scheduled(fireAt: now + delay, delay: delay, action: fire))
        return { [weak self] in
            guard let self, index < self.scheduled.count else { return }
            self.scheduled[index].cancelled = true
        }
    }

    var activeDelay: Duration? {
        scheduled.last(where: { !$0.cancelled })?.delay
    }

    func advance(by delta: Duration) {
        now += delta
        while let idx = scheduled.firstIndex(where: { !$0.cancelled && $0.fireAt <= now }) {
            scheduled[idx].cancelled = true
            let action = scheduled[idx].action
            action()
        }
    }
}

@Suite(.serializedGlobally)
@MainActor
struct SnapshotCheckpointerTest {
    private static let testSession = "boot-checkpoint-test/login-checkpoint-test"

    init() {
        setUpWorkspacesForTests()
        PrivateSpace.resetStateForTests()
    }

    private func tempSnapshotUrl(_ suffix: String = UUID().uuidString) -> URL {
        FileManager.default.temporaryDirectory
            .appending(component: "aerospace-checkpointer-test-\(suffix).json")
    }

    private func makeBuiltInTestMonitor() -> CheckpointerMockMonitorInfo {
        CheckpointerMockMonitorInfo(
            monitorAppKitNsScreenScreensId: 1,
            displayId: 1,
            name: "Built-in Retina Display",
            rect: Rect(topLeftX: 0, topLeftY: 0, width: 1512, height: 982),
            visibleRect: Rect(topLeftX: 0, topLeftY: 32, width: 1512, height: 950),
            isMain: true,
            isBuiltIn: true,
        )
    }

    // MARK: - I.rst.snapshot: Live capture & restore round-trip

    @Test func captureProducesValidSnapshotAndRoundTripsThroughRestore() throws {
        let appKitty = TestApp.other("space.noomz.kitty")
        let appChrome = TestApp.other("com.google.Chrome")
        let appNotes = TestApp.other("com.apple.Notes")

        let wsT = Workspace.getOrCreate(byName: "T")
        wsT.rootTilingContainer.changeOrientation(.h)
        wsT.rootTilingContainer.layout = .tiles
        let w1 = TestWindow.new(id: 101, parent: wsT.rootTilingContainer, adaptiveWeight: 2, app: appKitty)
        let nestedV = TilingContainer(
            parent: wsT.rootTilingContainer,
            adaptiveWeight: 3,
            .v,
            .tiles,
            index: INDEX_BIND_LAST,
        )
        let w2 = TestWindow.new(id: 102, parent: nestedV, adaptiveWeight: 1, app: appChrome)
        let w3 = TestWindow.new(id: 103, parent: nestedV, adaptiveWeight: 2, app: appNotes)
        w2.markAsMostRecentChild()
        w1.markAsMostRecentChild()

        let floating = TestWindow.new(id: 104, parent: wsT.floatingWindowsContainer, app: appChrome)
        floating.lastFloatingSize = CGSize(width: 900, height: 600)
        floating.isSticky = true
        floating.parkedUnhiddenGeometryForTest = (
            lastUnhiddenFrame: Rect(topLeftX: 120, topLeftY: 80, width: 900, height: 600),
            sourceMonitorRect: mainMonitorInfo.rect,
        )

        let fullWin = TestWindow.new(id: 105, parent: wsT.rootTilingContainer, adaptiveWeight: 1, app: appKitty)
        fullWin.isFullscreen = true
        fullWin.noOuterGapsInFullscreen = true

        let minimized = TestWindow.new(id: 106, parent: macosMinimizedWindowsContainer, app: appNotes)
        minimized.minimizedFromWorkspaceName = "T"
        minimized.layoutReason = .macos(prevParentKind: .tilingContainer)

        let wsC = Workspace.getOrCreate(byName: "C")
        let wc1 = TestWindow.new(id: 201, parent: wsC.rootTilingContainer, app: TestApp.other(textEdit))
        let wc2 = TestWindow.new(id: 202, parent: wsC.rootTilingContainer, app: TestApp.other(finder))
        workspaceTemplates["C"] = WorkspaceTemplateEntry(
            template: WorkspaceTemplate(root: threeAppTemplate, monitor: .builtIn),
            generation: 4,
            lastOutcome: .applied,
            membership: [wc1.windowId, wc2.windowId],
        )

        _ = w1.focusWindow()

        let snapshot = try #require(SessionSnapshot.capture(
            checkpointGeneration: 7,
            session: Self.testSession,
            serverInstance: "srv-capture-1",
            savedAt: 1_797_240_123.0,
        ))
        try snapshot.validate(expectedSession: Self.testSession)

        assertEquals(snapshot.checkpointGeneration, 7)
        assertEquals(snapshot.serverInstance, "srv-capture-1")
        assertEquals(snapshot.focusedWorkspace, "T")
        assertEquals(snapshot.focusedWindow, w1.savedWindowKey)
        assertEquals(snapshot.minimizedWindows.count, 1)
        assertEquals(snapshot.minimizedWindows[0].workspace, "T")
        assertEquals(snapshot.minimizedWindows[0].window.key, minimized.savedWindowKey)
        assertEquals(snapshot.minimizedWindows[0].window.layoutReason, .macosTiling)

        let savedWsT = try #require(snapshot.monitors.flatMap(\.workspaces).first(where: { $0.name == "T" }))
        assertEquals(savedWsT.floatingWindows.count, 1)
        assertEquals(savedWsT.floatingWindows[0].lastFloatingSize, SavedSize(width: 900, height: 600))
        assertEquals(savedWsT.floatingWindows[0].isSticky, true)
        assertEquals(savedWsT.floatingWindows[0].lastUnhiddenFrame, SavedRect(x: 120, y: 80, width: 900, height: 600))

        let savedWsC = try #require(snapshot.monitors.flatMap(\.workspaces).first(where: { $0.name == "C" }))
        let adoption = try #require(savedWsC.templateAdoption)
        assertEquals(adoption.monitor, .builtIn)
        assertEquals(adoption.root, threeAppTemplate)
        assertEquals(Set(adoption.memberKeys), Set([wc1.savedWindowKey!, wc2.savedWindowKey!]))

        // Persist and restore through SessionRestore to verify end-to-end compatibility
        let url = tempSnapshotUrl("roundtrip")
        defer { SessionSnapshot.delete(at: url) }
        assertTrue(snapshot.write(to: url))

        // Scramble live placement before restoring
        let scratch = Workspace.getOrCreate(byName: "SCRATCH")
        for w in [w1, w2, w3, floating, fullWin, minimized, wc1, wc2] {
            w.bind(to: scratch.rootTilingContainer, adaptiveWeight: 1, index: INDEX_BIND_LAST)
            w.isSticky = false
            w.isFullscreen = false
            w.minimizedFromWorkspaceName = nil
        }

        SessionRestore.beginLoading()
        assertTrue(SessionRestore.prepareFromDisk(url: url, expectedSession: Self.testSession))
        assertTrue(SessionRestore.applyPendingRestoreIfNeeded(
            liveWindows: [w1, w2, w3, floating, fullWin, minimized, wc1, wc2],
        ))

        assertEquals(w1.nodeWorkspace?.name, "T")
        assertEquals(w2.nodeWorkspace?.name, "T")
        assertEquals(w3.nodeWorkspace?.name, "T")
        assertEquals(floating.isFloating, true)
        assertEquals(floating.isSticky, true)
        assertEquals(floating.isParkedForTest, true)
        assertEquals(fullWin.isFullscreen, true)
        assertEquals(fullWin.noOuterGapsInFullscreen, true)
        assertEquals(minimized.parent === macosMinimizedWindowsContainer, true)
        assertEquals(minimized.minimizedFromWorkspaceName, "T")
        assertEquals(SessionRestore.pendingTemplateAdoptions["C"]?.root, threeAppTemplate)
    }

    // MARK: - V69: 1 s trailing debounce & 5 s max-wait ceiling

    @Test func trailingDebounceAndFiveSecondMaxWaitCeiling() {
        let driver = ManualTimerDriver()
        let recorded = OSAllocatedUnfairLock(initialState: [UInt64]())
        let url = tempSnapshotUrl("debounce")

        let checkpointer = SnapshotCheckpointer(
            debounceInterval: .seconds(1),
            maxWaitInterval: .seconds(5),
            urlProvider: { url },
            gates: .live,
            clock: { driver.now },
            scheduler: driver.scheduler,
            captureSnapshot: { gen in
                SessionSnapshot.capture(checkpointGeneration: gen, session: Self.testSession, serverInstance: "srv-1")
            },
            writeSnapshot: { snapshot, _ in
                recorded.withLock { $0.append(snapshot.checkpointGeneration) }
                return true
            },
        )

        // Single trigger -> 1 s trailing debounce
        checkpointer.noteCommittedSessionBoundary()
        assertEquals(driver.activeDelay, .seconds(1))
        driver.advance(by: .milliseconds(900))
        checkpointer.waitForPendingWritesForTests()
        assertEquals(recorded.withLock { $0 }, [])

        driver.advance(by: .milliseconds(100))
        checkpointer.waitForPendingWritesForTests()
        assertEquals(recorded.withLock { $0 }, [1])

        // Repeated triggers within 1 s defer until 1 s of quiet
        checkpointer.noteCommittedSessionBoundary() // t = 1.0
        driver.advance(by: .milliseconds(600)) // t = 1.6
        checkpointer.noteCommittedSessionBoundary() // resets to t = 2.6
        driver.advance(by: .milliseconds(900)) // t = 2.5
        checkpointer.waitForPendingWritesForTests()
        assertEquals(recorded.withLock { $0 }, [1])
        driver.advance(by: .milliseconds(100)) // t = 2.6
        checkpointer.waitForPendingWritesForTests()
        assertEquals(recorded.withLock { $0 }, [1, 2])

        // Continuous chatter every 600 ms must hit the 5 s max-wait ceiling
        checkpointer.noteCommittedSessionBoundary() // ceiling starts here (offset 0.0 s)
        for _ in 0 ..< 8 { // 8 * 0.6 s = 4.8 s
            driver.advance(by: .milliseconds(600))
            checkpointer.noteCommittedSessionBoundary()
        }
        checkpointer.waitForPendingWritesForTests()
        assertEquals(recorded.withLock { $0 }, [1, 2])
        assertEquals(driver.activeDelay, .milliseconds(200))

        driver.advance(by: .milliseconds(200)) // hits exact 5.0 s ceiling
        checkpointer.waitForPendingWritesForTests()
        assertEquals(recorded.withLock { $0 }, [1, 2, 3])
        assertEquals(checkpointer.checkpointGeneration, 3)

        // Fresh window after ceiling fire gets full 1 s trailing debounce again
        driver.advance(by: .milliseconds(400))
        checkpointer.noteCommittedSessionBoundary()
        assertEquals(driver.activeDelay, .seconds(1))
    }

    // MARK: - V69: Monotonic generation, serialized writer superseding, and quit vs crash

    @Test func flushSyncCancelsTimerSupersedesQueuedAsyncWritesAndWritesSynchronously() {
        let driver = ManualTimerDriver()
        let url = tempSnapshotUrl("supersede")
        defer { SessionSnapshot.delete(at: url) }

        let gen1Started = DispatchSemaphore(value: 0)
        let allowGen1Finish = DispatchSemaphore(value: 0)
        let writtenGenerations = OSAllocatedUnfairLock(initialState: [UInt64]())

        let checkpointer = SnapshotCheckpointer(
            debounceInterval: .seconds(1),
            maxWaitInterval: .seconds(5),
            urlProvider: { url },
            gates: .live,
            clock: { driver.now },
            scheduler: driver.scheduler,
            captureSnapshot: { gen in
                SessionSnapshot.capture(checkpointGeneration: gen, session: Self.testSession, serverInstance: "srv-sync")
            },
            writeSnapshot: { snapshot, dest in
                if snapshot.checkpointGeneration == 1 {
                    gen1Started.signal()
                    _ = allowGen1Finish.wait(timeout: .now() + .seconds(5))
                }
                let ok = snapshot.write(to: dest)
                if ok {
                    writtenGenerations.withLock { $0.append(snapshot.checkpointGeneration) }
                }
                return ok
            },
        )

        // Fire gen 1 async (blocks inside writer on serial queue)
        checkpointer.noteCommittedSessionBoundary()
        driver.advance(by: .seconds(1))
        assertEquals(gen1Started.wait(timeout: .now() + .seconds(5)), .success)

        // Fire gen 2 async (queued behind gen 1 on serial queue)
        checkpointer.noteCommittedSessionBoundary()
        driver.advance(by: .seconds(1))

        // Arm another pending debounce timer (not fired yet)
        checkpointer.noteCommittedSessionBoundary()
        assertTrue(checkpointer.hasPendingScheduledWrite)

        // Release gen 1 from a background queue shortly after flushSync starts waiting
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) {
            allowGen1Finish.signal()
        }

        // Synchronous quit flush assigns gen 3, cancels pending timer, supersedes queued gen 2
        assertTrue(checkpointer.flushSync())
        assertEquals(checkpointer.hasPendingScheduledWrite, false)
        assertEquals(checkpointer.checkpointGeneration, 3)

        // Gen 2 must have been skipped; disk must hold gen 3 strictly monotonically
        assertEquals(writtenGenerations.withLock { $0 }, [1, 3])
        let onDisk = SessionSnapshot.read(from: url)
        assertEquals(onDisk?.checkpointGeneration, 3)
    }

    @Test func terminationCoordinatorFlushesOnCleanAndSignalQuitButSkipsOnCrash() {
        let url = tempSnapshotUrl("termination")
        defer { SessionSnapshot.delete(at: url) }

        let checkpointer = SnapshotCheckpointer(
            urlProvider: { url },
            gates: .live,
            captureSnapshot: { gen in
                SessionSnapshot.capture(checkpointGeneration: gen, session: Self.testSession, serverInstance: "srv-term")
            },
        )

        // Seed gen 1 as last good checkpoint
        assertTrue(checkpointer.flushSync())
        assertEquals(SessionSnapshot.read(from: url)?.checkpointGeneration, 1)

        // Crash must NOT invoke flushSnapshotSync or overwrite gen 1
        let crashCoord = TerminationCoordinator(
            flushSnapshotSync: { checkpointer.flushSync() },
            restorePrivateSpace: {},
            windowsProvider: { [] },
            debugPostTermination: { _ in },
            exitProcess: { _ in },
        )
        assertTrue(crashCoord.terminate(.crash))
        assertEquals(checkpointer.checkpointGeneration, 1)
        assertEquals(SessionSnapshot.read(from: url)?.checkpointGeneration, 1)

        // Clean menu quit MUST flush synchronously (gen 2)
        let cleanCoord = TerminationCoordinator(
            flushSnapshotSync: { checkpointer.flushSync() },
            restorePrivateSpace: {},
            windowsProvider: { [] },
            debugPostTermination: { _ in },
            exitProcess: { _ in },
        )
        assertTrue(cleanCoord.terminate(.cleanMenuQuit))
        assertEquals(checkpointer.checkpointGeneration, 2)
        assertEquals(SessionSnapshot.read(from: url)?.checkpointGeneration, 2)

        // Signal quit MUST flush synchronously (gen 3)
        var exitCode: Int32? = nil
        let sigCoord = TerminationCoordinator(
            flushSnapshotSync: { checkpointer.flushSync() },
            restorePrivateSpace: {},
            windowsProvider: { [] },
            debugPostTermination: { _ in },
            exitProcess: { exitCode = $0 },
        )
        sigCoord.handleSignal(SIGTERM)
        assertEquals(exitCode, 0)
        assertEquals(checkpointer.checkpointGeneration, 3)
        assertEquals(SessionSnapshot.read(from: url)?.checkpointGeneration, 3)
    }

    // MARK: - C37: All 6 safety gates block checkpoint writes

    @Test func c37GatesBlockAsyncWritesAndUnsafeOnesAlsoBlockQuitFlush() async {
        let driver = ManualTimerDriver()
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let url = tempSnapshotUrl("c37-gates")
        defer { SessionSnapshot.delete(at: url) }

        let checkpointer = SnapshotCheckpointer(
            urlProvider: { url },
            gates: .live,
            clock: { driver.now },
            scheduler: driver.scheduler,
            captureSnapshot: { gen in
                SessionSnapshot.capture(checkpointGeneration: gen, session: Self.testSession, serverInstance: "srv-c37")
            },
            writeSnapshot: { _, _ in
                writes.withLock { $0 += 1 }
                return true
            },
        )

        func assertBlocked(expectedReason: SnapshotCheckpointBlockReason) {
            let before = writes.withLock { $0 }
            checkpointer.noteCommittedSessionBoundary()
            assertEquals(checkpointer.lastBlockReason, expectedReason)
            assertEquals(checkpointer.hasPendingScheduledWrite, false)
            assertEquals(checkpointer.flushSync(), false)
            assertEquals(checkpointer.lastBlockReason, expectedReason)
            checkpointer.waitForPendingWritesForTests()
            assertEquals(writes.withLock { $0 }, before)
        }

        // The tree in memory is still right, and a skipped quit flush would restore an arbitrarily old checkpoint
        func assertOnlyQuitFlushWrites(expectedReason: SnapshotCheckpointBlockReason) {
            let before = writes.withLock { $0 }
            checkpointer.noteCommittedSessionBoundary()
            assertEquals(checkpointer.lastBlockReason, expectedReason)
            assertEquals(checkpointer.hasPendingScheduledWrite, false)
            checkpointer.waitForPendingWritesForTests()
            assertEquals(writes.withLock { $0 }, before)
            assertEquals(checkpointer.flushSync(), true)
            assertEquals(writes.withLock { $0 }, before + 1)
        }

        // Gate 1: startupPhase != .ready
        startupPhase = .loading
        assertBlocked(expectedReason: .startupNotReady)
        startupPhase = .restoring
        assertBlocked(expectedReason: .startupNotReady)
        startupPhase = .ready

        // Gate 2: screenIsLocked
        initializeScreenLockState(isLocked: true)
        assertBlocked(expectedReason: .screenLocked)
        initializeScreenLockState(isLocked: false)

        // Gate 3: any workspace has isWaitingForWindowsToReturn
        let ws = Workspace.getOrCreate(byName: "T")
        let w = TestWindow.new(id: 301, parent: ws.rootTilingContainer)
        onScreenLocked()
        cacheClosedWindowIfNeeded()
        w.unbindFromParent()
        onScreenUnlocked(at: .now)
        assertTrue(isWaitingForWindowsToReturn(ws))
        assertBlocked(expectedReason: .waitingForWindowsToReturn)
        resetClosedWindowsCache()

        // Gate 4: PrivateSpace recovery has stranded windows
        let journalUrl = FileManager.default.temporaryDirectory
            .appending(component: "aerospace-c37-ps-\(UUID().uuidString).json")
        defer { PrivateSpaceJournal.delete(at: journalUrl) }
        let strandedJournal = PrivateSpaceJournal(session: Self.testSession, spaceId: 50, windowIds: [777])
        assertTrue(strandedJournal.write(to: journalUrl))
        let psEnv = PrivateSpaceEnvironment(
            skyLight: { StrandedSkyLightMock() },
            sessionId: { Self.testSession },
            windowCenter: { _ in CGPoint(x: 100, y: 100) },
            journalUrl: { journalUrl },
        )
        let recovery = PrivateSpace.recoverFromJournal(env: psEnv)
        assertTrue(recovery.hasStrandedWindows)
        assertTrue(PrivateSpace.hasStrandedRecoveryWindows)
        assertBlocked(expectedReason: .strandedPrivateSpaceWindows)
        PrivateSpace.resetStateForTests()

        // Gate 5: windowsWithPendingRules is non-empty
        let pendingWin = TestWindow.new(id: 302, parent: ws.rootTilingContainer)
        await withRulesPending(pendingWin) {
            assertTrue(hasAnyPendingRules)
            assertOnlyQuitFlushWrites(expectedReason: .pendingWindowRules)
        }
        assertEquals(hasAnyPendingRules, false)

        // Gate 6: any app timed out in refresh()
        lastRefreshHadTimedOutApps = true
        assertOnlyQuitFlushWrites(expectedReason: .timedOutAppsInRefresh)
        // An unsafe gate wins over a harmless one
        initializeScreenLockState(isLocked: true)
        assertBlocked(expectedReason: .screenLocked)
        initializeScreenLockState(isLocked: false)
        lastRefreshHadTimedOutApps = false
        let writesBeforeGateFlip = writes.withLock { $0 }

        // Gate flipping ON between schedule and timer fire must also block at fire time
        checkpointer.noteCommittedSessionBoundary()
        assertTrue(checkpointer.hasPendingScheduledWrite)
        initializeScreenLockState(isLocked: true)
        driver.advance(by: .seconds(1))
        checkpointer.waitForPendingWritesForTests()
        assertEquals(writes.withLock { $0 }, writesBeforeGateFlip)
        assertEquals(checkpointer.lastBlockReason, .screenLocked)

        // Once all C37 gates are clear, writes proceed normally
        initializeScreenLockState(isLocked: false)
        checkpointer.noteCommittedSessionBoundary()
        driver.advance(by: .seconds(1))
        checkpointer.waitForPendingWritesForTests()
        assertEquals(writes.withLock { $0 }, writesBeforeGateFlip + 1)
        assertEquals(checkpointer.lastBlockReason, nil)
    }

    /// Its rules must run again on the next launch, and they only run for a window the snapshot doesn't know
    @Test func quitFlushLeavesOutWindowsWithPendingRules() async {
        unsafe testMonitorInfos = [makeBuiltInTestMonitor()]
        gcMonitors()
        let root = Workspace.getOrCreate(byName: "T").rootTilingContainer
        let settled = TestWindow.new(id: 401, parent: root)
        let pending = TestWindow.new(id: 402, parent: root)
        await withRulesPending(pending) {
            let snapshot = SessionSnapshot.capture(checkpointGeneration: 1, session: Self.testSession, serverInstance: "srv-pending")
            let children = snapshot?.monitors.flatMap(\.workspaces).first { $0.name == "T" }?.rootTilingNode.children ?? []
            let keys = children.compactMap { if case .window(let win) = $0 { win.key } else { nil } }
            assertEquals(keys, [settled.savedWindowKey].compactMap { $0 })
            #expect(throws: Never.self) { try snapshot?.validate(expectedSession: Self.testSession) }
        }
    }

    // MARK: - V73: Native templateAdoption across restart

    @Test func templateAdoptionPreservesManualRearrangementOnFirstMatchingPush() async throws {
        unsafe testMonitorInfos = [makeBuiltInTestMonitor()]
        gcMonitors()

        let wsC = Workspace.getOrCreate(byName: "C")
        // Build a manually rearranged tree different from threeAppTemplate h[TextEdit, v[Finder, Safari]]:
        // Put v[Safari, h[TextEdit, Finder]]
        wsC.rootTilingContainer.changeOrientation(.v)
        wsC.rootTilingContainer.layout = .tiles
        let wSafari = templateWindow(401, safari, on: wsC)
        let innerH = TilingContainer(parent: wsC.rootTilingContainer, adaptiveWeight: 1, .h, .tiles, index: INDEX_BIND_LAST)
        let wTextEdit = TestWindow.new(id: 402, parent: innerH, app: TestApp.other(textEdit))
        let wFinder = TestWindow.new(id: 403, parent: innerH, app: TestApp.other(finder))

        // Record template as already having seen these three windows (as after prior projection + manual move)
        workspaceTemplates["C"] = WorkspaceTemplateEntry(
            template: WorkspaceTemplate(root: threeAppTemplate, monitor: .builtIn),
            generation: 2,
            lastOutcome: .applied,
            membership: [wSafari.windowId, wTextEdit.windowId, wFinder.windowId],
        )

        // Checkpoint & simulate server restart
        let snapshot = try #require(SessionSnapshot.capture(
            checkpointGeneration: 10,
            session: Self.testSession,
            serverInstance: "srv-old",
        ))
        let url = tempSnapshotUrl("tpl-adopt")
        defer { SessionSnapshot.delete(at: url) }
        assertTrue(snapshot.write(to: url))

        // Wipe in-memory template table as a new server process does
        workspaceTemplates = [:]
        // Scramble windows into a temporary workspace before restore
        let scratch = Workspace.getOrCreate(byName: "SCRATCH")
        for w in [wSafari, wTextEdit, wFinder] {
            w.bind(to: scratch.rootTilingContainer, adaptiveWeight: 1, index: INDEX_BIND_LAST)
        }

        SessionRestore.beginLoading()
        assertTrue(SessionRestore.prepareFromDisk(url: url, expectedSession: Self.testSession))
        assertTrue(SessionRestore.applyPendingRestoreIfNeeded(liveWindows: [wSafari, wTextEdit, wFinder]))
        _ = SessionRestore.finishStartup(liveWindows: [wSafari, wTextEdit, wFinder])

        // Manual tree restored intact
        assertEquals(wsC.rootTilingContainer.orientation, .v)
        assertEquals(wsC.rootTilingContainer.children.count, 2)

        // Rejected push (wrong server-instance) must NOT consume pending adoption
        let badPush = await parseCommand("set-workspace-template --workspace C --stdin").cmdOrDie
            .run(.defaultEnv, CmdStdin(templatePayload(threeAppTemplate, generation: 1, monitor: "built-in", serverInstance: "wrong-instance")))
        assertEquals(badPush.exitCode.rawValue, BinaryExitCode.fail.rawValue)
        assertTrue(SessionRestore.pendingTemplateAdoptions["C"] != nil)

        // First valid matching push adopts membership -> projectWorkspaceTemplates keeps manual tree!
        let push = await setTemplate("C", threeAppTemplate, generation: 1, monitor: "built-in")
        assertEquals(push.exitCode.rawValue, 0)
        assertEquals(SessionRestore.pendingTemplateAdoptions["C"], nil)
        assertEquals(workspaceTemplates["C"]?.membership, [wSafari.windowId, wTextEdit.windowId, wFinder.windowId])
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .unchanged)

        projectWorkspaceTemplates()
        assertEquals(wsC.rootTilingContainer.orientation, .v)
        assertEquals(wsC.rootTilingContainer.children.first === wSafari, true)
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .unchanged)

        // Explicit --apply (arrange) MUST project normally and overwrite the manual rearrangement
        let applyRes = await runCmd("set-workspace-template --workspace C --apply")
        assertEquals(applyRes.exitCode.rawValue, 0)
        assertEquals(wsC.rootTilingContainer.orientation, .h)
        assertEquals(wsC.rootTilingContainer.children.first === wTextEdit, true)
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .applied)
    }

    @Test func templateAdoptionProjectsOnChangedTemplateAddedWindowClosedWindowOrAfterClear() async throws {
        unsafe testMonitorInfos = [makeBuiltInTestMonitor()]
        gcMonitors()

        // Helper that sets up a restored workspace C with manual v[Safari, TextEdit, Finder] and pending adoption
        func prepareRestoredManualC() throws -> (ws: Workspace, safari: TestWindow, textEdit: TestWindow, finder: TestWindow) {
            setUpWorkspacesForTests()
            unsafe testMonitorInfos = [makeBuiltInTestMonitor()]
            gcMonitors()
            let wsC = Workspace.getOrCreate(byName: "C")
            wsC.rootTilingContainer.changeOrientation(.v)
            let wS = templateWindow(501, safari, on: wsC)
            let wT = templateWindow(502, textEdit, on: wsC)
            let wF = templateWindow(503, finder, on: wsC)
            workspaceTemplates["C"] = WorkspaceTemplateEntry(
                template: WorkspaceTemplate(root: threeAppTemplate, monitor: .builtIn),
                generation: 1,
                lastOutcome: .applied,
                membership: [wS.windowId, wT.windowId, wF.windowId],
            )
            let snap = try #require(SessionSnapshot.capture(
                checkpointGeneration: 1,
                session: Self.testSession,
                serverInstance: "srv-prev",
            ))
            let url = tempSnapshotUrl()
            defer { SessionSnapshot.delete(at: url) }
            assertTrue(snap.write(to: url))
            workspaceTemplates = [:]
            SessionRestore.beginLoading()
            assertTrue(SessionRestore.prepareFromDisk(url: url, expectedSession: Self.testSession))
            assertTrue(SessionRestore.applyPendingRestoreIfNeeded(liveWindows: [wS, wT, wF]))
            _ = SessionRestore.finishStartup(liveWindows: [wS, wT, wF])
            return (wsC, wS, wT, wF)
        }

        // Case 1: Changed monitor condition -> does not adopt -> projects
        do {
            let (wsC, _, wT, _) = try prepareRestoredManualC()
            assertEquals(await setTemplate("C", threeAppTemplate, generation: 1, monitor: "any").exitCode.rawValue, 0)
            assertEquals(workspaceTemplates["C"]?.membership, nil)
            projectWorkspaceTemplates()
            assertEquals(wsC.rootTilingContainer.orientation, .h)
            assertEquals(wsC.rootTilingContainer.children.first === wT, true)
        }

        // Case 2: Changed root template -> does not adopt -> projects
        do {
            let (wsC, wS, _, _) = try prepareRestoredManualC()
            let differentRoot = TemplateSplit(
                orientation: .h,
                layout: .tiles,
                children: [.slot(appBundleId: safari), .slot(appBundleId: textEdit), .slot(appBundleId: finder)],
            )
            assertEquals(await setTemplate("C", differentRoot, generation: 1, monitor: "built-in").exitCode.rawValue, 0)
            assertEquals(workspaceTemplates["C"]?.membership, nil)
            projectWorkspaceTemplates()
            assertEquals(wsC.rootTilingContainer.orientation, .h)
            assertEquals(wsC.rootTilingContainer.children.first === wS, true)
        }

        // Case 3: New window arrived while down -> membership differs -> projects
        do {
            let (wsC, _, wT, _) = try prepareRestoredManualC()
            _ = templateWindow(504, "com.apple.Notes", on: wsC)
            assertEquals(await setTemplate("C", threeAppTemplate, generation: 1, monitor: "built-in").exitCode.rawValue, 0)
            projectWorkspaceTemplates()
            assertEquals(wsC.rootTilingContainer.orientation, .h)
            assertEquals(wsC.rootTilingContainer.children.first === wT, true)
            assertEquals(workspaceTemplates["C"]?.lastOutcome, .applied)
        }

        // Case 4: Saved member closed while down -> unresolved memberKey -> does not adopt -> projects
        do {
            let (wsC, wS, wT, _) = try prepareRestoredManualC()
            wS.unbindFromParent()
            assertEquals(await setTemplate("C", threeAppTemplate, generation: 1, monitor: "built-in").exitCode.rawValue, 0)
            assertEquals(workspaceTemplates["C"]?.membership, nil)
            projectWorkspaceTemplates()
            assertEquals(wsC.rootTilingContainer.orientation, .h)
            assertEquals(wsC.rootTilingContainer.children.first === wT, true)
        }

        // Case 5: First push clears template (null root) -> consumes adoption -> second push projects
        do {
            let (wsC, _, wT, _) = try prepareRestoredManualC()
            assertEquals(await setTemplate("C", nil, generation: 1, monitor: "built-in").exitCode.rawValue, 0)
            assertEquals(SessionRestore.pendingTemplateAdoptions["C"], nil)
            assertEquals(await setTemplate("C", threeAppTemplate, generation: 2, monitor: "built-in").exitCode.rawValue, 0)
            assertEquals(workspaceTemplates["C"]?.membership, nil)
            projectWorkspaceTemplates()
            assertEquals(wsC.rootTilingContainer.orientation, .h)
            assertEquals(wsC.rootTilingContainer.children.first === wT, true)
        }

        // Case 6: Quick double-restart before daemon push carries forward unconsumed pendingTemplateAdoption
        do {
            _ = try prepareRestoredManualC()
            assertTrue(SessionRestore.pendingTemplateAdoptions["C"] != nil)
            let snap2 = try #require(SessionSnapshot.capture(
                checkpointGeneration: 2,
                session: Self.testSession,
                serverInstance: "srv-second",
            ))
            let savedWsC = try #require(snap2.monitors.flatMap(\.workspaces).first(where: { $0.name == "C" }))
            assertEquals(savedWsC.templateAdoption?.root, threeAppTemplate)
            assertEquals(savedWsC.templateAdoption?.monitor, .builtIn)
            assertEquals(savedWsC.templateAdoption?.memberKeys.count, 3)
        }
    }

    // MARK: - Real scheduler + atomic file smoke test

    @Test func realSchedulerWritesValidSnapshotAtomicallyToDisk() async throws {
        let url = tempSnapshotUrl("real-timer")
        defer { SessionSnapshot.delete(at: url) }

        let checkpointer = SnapshotCheckpointer(
            debounceInterval: .milliseconds(30),
            maxWaitInterval: .milliseconds(200),
            urlProvider: { url },
            gates: .live,
            captureSnapshot: { gen in
                SessionSnapshot.capture(checkpointGeneration: gen, session: Self.testSession, serverInstance: "srv-real")
            },
        )

        checkpointer.noteCommittedSessionBoundary()
        try await Task.sleep(for: .milliseconds(120))
        checkpointer.waitForPendingWritesForTests()

        let readBack = try #require(SessionSnapshot.read(from: url))
        try readBack.validate(expectedSession: Self.testSession)
        assertEquals(readBack.checkpointGeneration, 1)
        assertEquals(readBack.serverInstance, "srv-real")
    }
}
