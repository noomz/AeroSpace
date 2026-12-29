@testable import AppBundle
import AppKit
import Common
import Foundation
import Testing

private struct MockMonitorInfo: MonitorInfo {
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

@Suite(.serializedGlobally)
@MainActor
struct SessionRestoreTest {
    private static let testSession = "boot-restore-test/login-restore-test"

    init() {
        setUpWorkspacesForTests()
    }

    private func makeSavedWindow(
        id: UInt32,
        pid: Int32,
        appBundleId: String?,
        weight: Double = 1,
        lastFloatingSize: SavedSize? = nil,
        lastUnhiddenFrame: SavedRect? = nil,
        sourceMonitorRect: SavedRect? = nil,
        isSticky: Bool = false,
        isFullscreen: Bool = false,
        noOuterGapsInFullscreen: Bool = false,
        layoutReason: SavedLayoutReason = .standard,
    ) -> SavedWindow {
        SavedWindow(
            key: SavedWindowKey(nativeWindowId: id, pid: pid, appBundleId: appBundleId),
            weight: weight,
            lastFloatingSize: lastFloatingSize,
            lastUnhiddenFrame: lastUnhiddenFrame,
            sourceMonitorRect: sourceMonitorRect,
            isSticky: isSticky,
            isFullscreen: isFullscreen,
            noOuterGapsInFullscreen: noOuterGapsInFullscreen,
            layoutReason: layoutReason,
        )
    }

    private func writeTempSnapshot(_ snapshot: SessionSnapshot) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(component: "aerospace-session-restore-test-\(UUID().uuidString).json")
        assertTrue(snapshot.write(to: url))
        return url
    }

    // MARK: - V70: exact 3-tuple identity, strict validation & deletion fallback, windowIdsStable

    @Test func exactThreeTupleKeyMatchAndReadyCutoff() {
        let appA = TestApp.other("space.noomz.kitty")
        let appB = TestApp.other("com.google.Chrome")
        let ws = Workspace.getOrCreate(byName: "T")

        let winMatched = TestWindow.new(id: 101, parent: ws.rootTilingContainer, app: appA)
        let winWrongId = TestWindow.new(id: 102, parent: ws.rootTilingContainer, app: appA)
        let winWrongApp = TestWindow.new(id: 103, parent: ws.rootTilingContainer, app: appB)
        winWrongApp.nativeWindowIdForTest = 101 // same nativeWindowId, different pid & bundleId

        let savedWin = makeSavedWindow(id: 101, pid: appA.pid, appBundleId: appA.rawAppBundleId)
        let snapshot = SessionSnapshot(
            session: Self.testSession,
            serverInstance: "srv-1",
            checkpointGeneration: 5,
            sourceExperimentalNativeTabs: false,
            savedAt: 1_797_240_000,
            focusedWorkspace: "T",
            focusedWindow: savedWin.key,
            monitors: [
                SavedMonitor(
                    displayId: 1,
                    topLeftCorner: SavedPoint(x: 0, y: 0),
                    name: "Test Monitor",
                    isMain: true,
                    isBuiltIn: false,
                    visibleWorkspace: "T",
                    workspaces: [
                        SavedWorkspace(
                            name: "T",
                            rootTilingNode: SavedContainer(
                                orientation: .h,
                                layout: .tiles,
                                weight: 1,
                                childIndicesInMruOrder: [0],
                                children: [.window(savedWin)],
                            ),
                            mostRecentWindow: savedWin.key,
                        ),
                    ],
                ),
            ],
        )
        let url = writeTempSnapshot(snapshot)
        defer { SessionSnapshot.delete(at: url) }

        SessionRestore.beginLoading()
        assertTrue(SessionRestore.prepareFromDisk(url: url, expectedSession: Self.testSession))

        assertTrue(SessionRestore.isMatchedWindow(winMatched))
        assertEquals(SessionRestore.isMatchedWindow(winWrongId), false)
        assertEquals(SessionRestore.isMatchedWindow(winWrongApp), false)

        // Once startupPhase reaches .ready, isMatchedWindow is always false
        _ = SessionRestore.finishStartup()
        assertEquals(startupPhase, .ready)
        assertEquals(SessionRestore.isMatchedWindow(winMatched), false)
    }

    @Test func invalidAndStaleSnapshotsAreDeletedAndFallbackRunsCallbacks() async {
        let corruptUrl = FileManager.default.temporaryDirectory
            .appending(component: "aerospace-corrupt-\(UUID().uuidString).json")
        defer { SessionSnapshot.delete(at: corruptUrl) }
        try? Data("{bad json".utf8).write(to: corruptUrl, options: .atomic)

        SessionRestore.beginLoading()
        assertEquals(SessionRestore.prepareFromDisk(url: corruptUrl, expectedSession: Self.testSession), false)
        assertEquals(FileManager.default.fileExists(atPath: corruptUrl.path), false)

        // Stale session snapshot must be deleted too
        let app = TestApp.other("com.example.stale")
        let savedWin = makeSavedWindow(id: 50, pid: app.pid, appBundleId: app.rawAppBundleId)
        let stale = SessionSnapshot(
            session: "other-boot/other-login",
            serverInstance: "srv-old",
            checkpointGeneration: 1,
            sourceExperimentalNativeTabs: false,
            savedAt: 1_797_240_000,
            focusedWorkspace: "A",
            focusedWindow: savedWin.key,
            monitors: [
                SavedMonitor(
                    displayId: 1,
                    topLeftCorner: SavedPoint(x: 0, y: 0),
                    name: "Test Monitor",
                    isMain: true,
                    isBuiltIn: false,
                    visibleWorkspace: "A",
                    workspaces: [
                        SavedWorkspace(
                            name: "A",
                            rootTilingNode: SavedContainer(
                                orientation: .h,
                                layout: .tiles,
                                weight: 1,
                                childIndicesInMruOrder: [0],
                                children: [.window(savedWin)],
                            ),
                            mostRecentWindow: savedWin.key,
                        ),
                    ],
                ),
            ],
        )
        let staleUrl = writeTempSnapshot(stale)
        defer { SessionSnapshot.delete(at: staleUrl) }

        SessionRestore.beginLoading()
        assertEquals(SessionRestore.prepareFromDisk(url: staleUrl, expectedSession: Self.testSession), false)
        assertEquals(FileManager.default.fileExists(atPath: staleUrl.path), false)

        // Window is NOT suppressed, so on-window-detected runs cleanly
        config.onWindowDetected = [
            WindowDetectedCallback(
                matcher: .command(.empty),
                rawRun: parseCommand("move-node-to-workspace CB").cmdOrDie,
            ),
        ]
        let win = TestWindow.new(id: 50, parent: Workspace.getOrCreate(byName: "A").rootTilingContainer, app: app)
        assertEquals(SessionRestore.isMatchedWindow(win), false)
        await runOnWindowDetected(ifConventional: win)
        assertEquals(win.nodeWorkspace?.name, "CB")
    }

    @Test func windowIdsStableLatchedFromSourceAndCurrentExperimentalNativeTabs() {
        let prevTabs = unsafe _experimentalNativeTabs
        defer { unsafe _experimentalNativeTabs = prevTabs }

        func runCase(sourceTabs: Bool, currentTabs: Bool) -> StartupSessionInfo {
            setUpWorkspacesForTests()
            unsafe _experimentalNativeTabs = currentTabs
            let app = TestApp.other("space.noomz.kitty")
            let ws = Workspace.getOrCreate(byName: "T")
            let w = TestWindow.new(id: 10, parent: ws.rootTilingContainer, app: app)
            let sw = makeSavedWindow(id: 10, pid: app.pid, appBundleId: app.rawAppBundleId)
            let snap = SessionSnapshot(
                session: Self.testSession,
                serverInstance: "srv-tabs",
                checkpointGeneration: 9,
                sourceExperimentalNativeTabs: sourceTabs,
                savedAt: 1_797_240_000,
                focusedWorkspace: "T",
                focusedWindow: sw.key,
                monitors: [
                    SavedMonitor(
                        displayId: 1,
                        topLeftCorner: SavedPoint(x: 0, y: 0),
                        name: "Test Monitor",
                        isMain: true,
                        isBuiltIn: false,
                        visibleWorkspace: "T",
                        workspaces: [
                            SavedWorkspace(
                                name: "T",
                                rootTilingNode: SavedContainer(
                                    orientation: .h,
                                    layout: .tiles,
                                    weight: 1,
                                    childIndicesInMruOrder: [0],
                                    children: [.window(sw)],
                                ),
                                mostRecentWindow: sw.key,
                            ),
                        ],
                    ),
                ],
            )
            let url = writeTempSnapshot(snap)
            defer { SessionSnapshot.delete(at: url) }

            SessionRestore.beginLoading()
            assertTrue(SessionRestore.prepareFromDisk(url: url, expectedSession: Self.testSession))
            assertTrue(SessionRestore.applyPendingRestoreIfNeeded(liveWindows: [w]))
            let info = SessionRestore.finishStartup(liveWindows: [w])
            // Mutating _experimentalNativeTabs later must not change latched info
            unsafe _experimentalNativeTabs = !currentTabs
            assertEquals(SessionRestore.latchedSessionInfo, info)
            return info
        }

        let ff = runCase(sourceTabs: false, currentTabs: false)
        assertEquals(ff.restored, true)
        assertEquals(ff.windowIdsStable, true)
        assertEquals(ff.sourceInstance, "srv-tabs")
        assertEquals(ff.checkpointGeneration, 9)
        assertEquals(ff.restoredWindowIds, [10])
        assertEquals(ff.unmatchedWindowIds, [])

        assertEquals(runCase(sourceTabs: true, currentTabs: false).windowIdsStable, false)
        assertEquals(runCase(sourceTabs: false, currentTabs: true).windowIdsStable, false)
        assertEquals(runCase(sourceTabs: true, currentTabs: true).windowIdsStable, false)
    }

    // MARK: - V71 + C37: cold-start lock check, StartupPhase barrier & concurrent activation

    @Test func coldStartLockCheckFreezesWindowEvents() {
        assertEquals(readInitialScreenLockedState(sessionDictProvider: { nil }), false)
        assertEquals(readInitialScreenLockedState(sessionDictProvider: { [:] }), false)
        assertEquals(readInitialScreenLockedState(sessionDictProvider: { ["CGSSessionScreenIsLocked": false] }), false)
        assertEquals(readInitialScreenLockedState(sessionDictProvider: { ["CGSSessionScreenIsLocked": NSNumber(value: 1)] }), true)
        assertEquals(readInitialScreenLockedState(sessionDictProvider: { ["CGSSessionScreenIsLocked": true] }), true)

        initializeScreenLockState(isLocked: true)
        assertEquals(screenIsLocked, true)
        checkWindowEvents(endOfHeavySession: true)
        assertEquals(isWindowSnapshotSeededForTest, false)

        initializeScreenLockState(isLocked: false)
        assertEquals(screenIsLocked, false)
    }

    @Test func startupPhaseBarrierBlocksConcurrentActivationAndStartsSocketAfterReady() async throws {
        let app = TestApp.other("space.noomz.kitty")
        let ws = Workspace.getOrCreate(byName: "T")
        let w1 = TestWindow.new(id: 1, parent: ws.rootTilingContainer, app: app)
        let w2 = TestWindow.new(id: 2, parent: ws.rootTilingContainer, app: app)
        let w3 = TestWindow.new(id: 3, parent: ws.rootTilingContainer, app: app)
        let w4 = TestWindow.new(id: 4, parent: ws.rootTilingContainer, app: app)

        let savedWindows = [w1, w2, w3, w4].map {
            makeSavedWindow(id: UInt32($0.windowId.rawId), pid: app.pid, appBundleId: app.rawAppBundleId)
        }
        let snap = SessionSnapshot(
            session: Self.testSession,
            serverInstance: "srv-lifecycle",
            checkpointGeneration: 12,
            sourceExperimentalNativeTabs: false,
            savedAt: 1_797_240_000,
            focusedWorkspace: "T",
            focusedWindow: savedWindows[1].key,
            monitors: [
                SavedMonitor(
                    displayId: 1,
                    topLeftCorner: SavedPoint(x: 0, y: 0),
                    name: "Test Monitor",
                    isMain: true,
                    isBuiltIn: false,
                    visibleWorkspace: "T",
                    workspaces: [
                        SavedWorkspace(
                            name: "T",
                            rootTilingNode: SavedContainer(
                                orientation: .h,
                                layout: .tiles,
                                weight: 1,
                                childIndicesInMruOrder: [1, 0, 2, 3],
                                children: savedWindows.map { .window($0) },
                            ),
                            mostRecentWindow: savedWindows[1].key,
                        ),
                    ],
                ),
            ],
        )
        let url = writeTempSnapshot(snap)
        defer { SessionSnapshot.delete(at: url) }

        var trace: [String] = []
        var phaseAtSocketStart: StartupPhase? = nil
        var activationBlockedDuringLoading = false
        var activationBlockedDuringRestoring = false
        var smartLayoutRan = false

        try await runStartupLifecycle(
            checkInitialLock: {
                trace.append("1:lock")
                assertEquals(startupPhase, .loading)
                return false
            },
            recoverPrivateSpace: {
                trace.append("2:privateSpace")
                assertEquals(startupPhase, .loading)
            },
            loadConfig: {
                trace.append("config")
                assertEquals(startupPhase, .loading)
            },
            prepareSnapshot: {
                trace.append("3:snapshot")
                assertTrue(SessionRestore.prepareFromDisk(url: url, expectedSession: Self.testSession))
            },
            initObservers: {
                trace.append("4:observers")
                // Simulate concurrent didActivateApplicationNotification while loading
                activationBlockedDuringLoading = !GlobalObserver.dispatchNotification(
                    notifName: NSWorkspace.didActivateApplicationNotification.rawValue,
                    bundleId: "com.apple.Safari",
                )
            },
            initWorkspaces: {
                trace.append("4:workspaces")
            },
            runRegistrationAndRestore: {
                trace.append("5:restore")
                assertTrue(SessionRestore.applyPendingRestoreIfNeeded(liveWindows: [w1, w2, w3, w4]))
                assertEquals(startupPhase, .restoring)
                // Simulate concurrent activation & updateFocusCache during .restoring
                activationBlockedDuringRestoring = !GlobalObserver.dispatchNotification(
                    notifName: NSWorkspace.didActivateApplicationNotification.rawValue,
                    bundleId: "com.apple.Safari",
                )
                updateFocusCache(w4) // Must not clobber restored focus (w2)
                assertEquals(globalFocus.windowOrNil?.windowId, w2.windowId)
                // Single-use: calling applyPendingRestoreIfNeeded again is a no-op
                assertEquals(SessionRestore.applyPendingRestoreIfNeeded(liveWindows: [w1, w2, w3, w4]), false)
            },
            runInitialLayout: { restored in
                trace.append("7:layout(restored=\(restored))")
                assertEquals(startupPhase, .restoring)
                if !restored {
                    smartLayoutRan = true
                    smartLayoutAtStartup()
                }
            },
            startSocketServer: {
                trace.append("9:socket")
                phaseAtSocketStart = startupPhase
            },
            runAfterStartupCommand: {
                trace.append("10:afterStartup")
                assertEquals(startupPhase, .ready)
            },
        )

        assertTrue(activationBlockedDuringLoading)
        assertTrue(activationBlockedDuringRestoring)
        assertEquals(phaseAtSocketStart, .ready)
        assertEquals(smartLayoutRan, false)
        // >3 windows kept saved .tiles because smartLayoutAtStartup() was skipped
        assertEquals(Workspace.getOrCreate(byName: "T").rootTilingContainer.layout, .tiles)
        assertEquals(globalFocus.windowOrNil?.windowId, w2.windowId)
        assertEquals(trace, [
            "1:lock",
            "2:privateSpace",
            "config",
            "3:snapshot",
            "4:observers",
            "4:workspaces",
            "5:restore",
            "7:layout(restored=true)",
            "9:socket",
            "10:afterStartup",
        ])

        // Static order check on initAppBundle.swift: startUnixSocketServer runs after SessionRestore.finishStartup()
        let initSource = try String(contentsOf: projectRoot.appending(path: "Sources/AppBundle/initAppBundle.swift"), encoding: .utf8)
        let finishIdx = try #require(initSource.range(of: "SessionRestore.finishStartup()"))
        let socketIdx = try #require(initSource.range(of: "startSocketServer()"))
        let afterIdx = try #require(initSource.range(of: "try await runAfterStartupCommand()"))
        #expect(finishIdx.lowerBound < socketIdx.lowerBound)
        #expect(socketIdx.lowerBound < afterIdx.lowerBound)
    }

    // MARK: - V71 + C36: focused-window-first registration, bindFrozenContainer tree/weights/MRU, closedWindowsCache reset

    @Test func focusedWindowFirstSkipsCallbacksAndRestoresTreeWeightsAndMru() async {
        let appLine = TestApp.other("jp.naver.line.mac")
        let appIgcl = TestApp.other("com.igcl.app")
        let appMsg = TestApp.other("com.messenger.app")
        let appNew = TestApp.other("com.new.unmatched")

        // Callback that moves all windows to "BAD" — must run ONLY for unmatched window
        config.onWindowDetected = [
            WindowDetectedCallback(
                matcher: .command(.empty),
                rawRun: parseCommand("move-node-to-workspace NEW_WS").cmdOrDie,
            ),
        ]

        let savedLine = makeSavedWindow(id: 10, pid: appLine.pid, appBundleId: appLine.rawAppBundleId, weight: 2.0)
        let savedIgcl = makeSavedWindow(id: 20, pid: appIgcl.pid, appBundleId: appIgcl.rawAppBundleId, weight: 1.5)
        let savedMsg = makeSavedWindow(id: 30, pid: appMsg.pid, appBundleId: appMsg.rawAppBundleId, weight: 0.5)
        let adoption = SavedTemplateAdoption(
            monitor: .builtIn,
            root: TemplateSplit(orientation: .h, layout: .tiles, children: [.slot(appBundleId: "jp.naver.line.mac")]),
            memberKeys: [savedLine.key, savedIgcl.key, savedMsg.key],
        )

        let snap = SessionSnapshot(
            session: Self.testSession,
            serverInstance: "srv-tree",
            checkpointGeneration: 3,
            sourceExperimentalNativeTabs: false,
            savedAt: 1_797_240_000,
            focusedWorkspace: "C",
            focusedWindow: savedIgcl.key,
            monitors: [
                SavedMonitor(
                    displayId: 1,
                    topLeftCorner: SavedPoint(x: 0, y: 0),
                    name: "Test Monitor",
                    isMain: true,
                    isBuiltIn: false,
                    visibleWorkspace: "C",
                    workspaces: [
                        SavedWorkspace(
                            name: "C",
                            rootTilingNode: SavedContainer(
                                orientation: .h,
                                layout: .tiles,
                                weight: 1,
                                childIndicesInMruOrder: [1, 0],
                                children: [
                                    .window(savedLine),
                                    .container(SavedContainer(
                                        orientation: .v,
                                        layout: .accordion,
                                        weight: 3.0,
                                        childIndicesInMruOrder: [0, 1],
                                        children: [.window(savedIgcl), .window(savedMsg)],
                                    )),
                                ],
                            ),
                            mostRecentWindow: savedIgcl.key,
                            templateAdoption: adoption,
                        ),
                    ],
                ),
            ],
        )
        let url = writeTempSnapshot(snap)
        defer { SessionSnapshot.delete(at: url) }

        SessionRestore.beginLoading()
        assertTrue(SessionRestore.prepareFromDisk(url: url, expectedSession: Self.testSession))

        // Seed stale closedWindowsCache before restore to verify step (5) resets it
        let tempWs = Workspace.getOrCreate(byName: "TMP")
        let staleWin = TestWindow.new(id: 999, parent: tempWs.rootTilingContainer, app: appNew)
        cacheClosedWindowIfNeeded()
        assertTrue(isInClosedWindowsCache(staleWin.windowId))
        staleWin.unbindFromParent()

        // Step (4) focused-window-first: IGCL is registered first on a temporary workspace
        let liveIgcl = TestWindow.new(id: 20, parent: tempWs.rootTilingContainer, app: appIgcl)
        if !SessionRestore.isMatchedWindow(liveIgcl) {
            await runOnWindowDetected(ifConventional: liveIgcl)
        }
        assertEquals(liveIgcl.nodeWorkspace?.name, "TMP") // callback was skipped

        // Remaining live windows registered next: LINE, Messenger (matched), and Unmatched (new)
        let liveLine = TestWindow.new(id: 10, parent: tempWs.rootTilingContainer, app: appLine)
        if !SessionRestore.isMatchedWindow(liveLine) {
            await runOnWindowDetected(ifConventional: liveLine)
        }
        let liveMsg = TestWindow.new(id: 30, parent: tempWs.rootTilingContainer, app: appMsg)
        if !SessionRestore.isMatchedWindow(liveMsg) {
            await runOnWindowDetected(ifConventional: liveMsg)
        }
        let liveNew = TestWindow.new(id: 40, parent: tempWs.rootTilingContainer, app: appNew)
        if !SessionRestore.isMatchedWindow(liveNew) {
            await runOnWindowDetected(ifConventional: liveNew)
        }
        assertEquals(liveNew.nodeWorkspace?.name, "NEW_WS") // unmatched window ran callback!

        // Step (5) synchronous restore
        assertTrue(SessionRestore.applyPendingRestoreIfNeeded(liveWindows: [liveIgcl, liveLine, liveMsg, liveNew]))
        let info = SessionRestore.finishStartup(liveWindows: [liveIgcl, liveLine, liveMsg, liveNew])

        // Stale closedWindowsCache was reset
        assertEquals(isInClosedWindowsCache(staleWin.windowId), false)

        // Exact tree structure, layouts, weights, MRU restored via bindFrozenContainer
        let wsC = Workspace.getOrCreate(byName: "C")
        let root = wsC.rootTilingContainer
        assertEquals(root.orientation, .h)
        assertEquals(root.layout, .tiles)
        assertEquals(root.children.count, 2)
        assertEquals((root.children[0] as? Window)?.windowId, liveLine.windowId)
        assertEquals(liveLine.getWeight(.h), 2.0)

        let nested = root.children[1] as? TilingContainer
        assertNotEquals(nested, nil)
        assertEquals(nested?.orientation, .v)
        assertEquals(nested?.layout, .accordion)
        assertEquals(nested?.getWeight(.h), 3.0)
        assertEquals(nested?.children.compactMap { ($0 as? Window)?.windowId }, [liveIgcl.windowId, liveMsg.windowId])
        assertEquals(liveIgcl.getWeight(.v), 1.5)
        assertEquals(liveMsg.getWeight(.v), 0.5)
        assertEquals(nested?.mostRecentWindowRecursive?.windowId, liveIgcl.windowId)
        assertEquals(wsC.mostRecentWindowRecursive?.windowId, liveIgcl.windowId)
        assertEquals(globalFocus.workspace.name, "C")
        assertEquals(globalFocus.windowOrNil?.windowId, liveIgcl.windowId)

        // Unmatched window kept its callback workspace and is reported in unmatchedWindowIds
        assertEquals(liveNew.nodeWorkspace?.name, "NEW_WS")
        assertEquals(info.restoredWindowIds, [10, 20, 30])
        assertEquals(info.unmatchedWindowIds, [40])

        // Template adoption captured for T61
        assertEquals(SessionRestore.takePendingTemplateAdoption(for: "C"), adoption)
        assertEquals(SessionRestore.takePendingTemplateAdoption(for: "C"), nil)
    }

    // MARK: - V71: metadata restoration (fullscreen+MRU, floating size, parked remap/clamp, minimized affinity, unconventional)

    @Test func metadataRestoreFullscreenSurvivesLayoutParkedRemapAndMinimizedAffinity() async throws {
        let app = TestApp.other("com.example.meta")
        let wsT = Workspace.getOrCreate(byName: "T")
        let wsFour = Workspace.getOrCreate(byName: "4")

        // Pre-bind an unmatched orphan on T to prove tiled fullscreen MRU still survives orphan rebinding
        let orphan = TestWindow.new(id: 500, parent: wsT.rootTilingContainer, rect: Rect(topLeftX: 0, topLeftY: 0, width: 500, height: 500), app: TestApp.other("com.orphan"))
        let fullWin = TestWindow.new(id: 101, parent: wsFour.rootTilingContainer, rect: Rect(topLeftX: 0, topLeftY: 0, width: 800, height: 600), app: app)
        let siblingWin = TestWindow.new(id: 102, parent: wsFour.rootTilingContainer, rect: Rect(topLeftX: 0, topLeftY: 0, width: 800, height: 600), app: app)
        let floatWin = TestWindow.new(id: 103, parent: wsFour.rootTilingContainer, rect: Rect(topLeftX: 1900, topLeftY: 1070, width: 600, height: 400), app: app)
        let minWin = TestWindow.new(id: 104, parent: wsFour.rootTilingContainer, rect: Rect(topLeftX: 0, topLeftY: 0, width: 600, height: 400), app: app)
        minWin.isMacosMinimizedForTest = true
        let unconWin = TestWindow.new(id: 105, parent: wsFour.rootTilingContainer, rect: Rect(topLeftX: 0, topLeftY: 0, width: 600, height: 400), app: app)
        unconWin.isMacosFullscreenForTest = false // Exited native fullscreen while AeroSpace was down

        let savedFull = makeSavedWindow(
            id: 101,
            pid: app.pid,
            appBundleId: app.rawAppBundleId,
            isFullscreen: true,
            noOuterGapsInFullscreen: true,
        )
        let savedSibling = makeSavedWindow(id: 102, pid: app.pid, appBundleId: app.rawAppBundleId)
        let savedFloat = makeSavedWindow(
            id: 103,
            pid: app.pid,
            appBundleId: app.rawAppBundleId,
            lastFloatingSize: SavedSize(width: 640, height: 480),
            // Was on an older 3840x2160 monitor at (1920, 1080) -> proportional (0.5, 0.5)
            // Remapped onto 1920x1080 Test Monitor -> (960, 540), clamped inside safeAreaRect
            lastUnhiddenFrame: SavedRect(x: 1920, y: 1080, width: 640, height: 480),
            sourceMonitorRect: SavedRect(x: 0, y: 0, width: 3840, height: 2160),
        )
        let savedMin = makeSavedWindow(
            id: 104,
            pid: app.pid,
            appBundleId: app.rawAppBundleId,
            layoutReason: .macosTiling,
        )
        let savedUncon = makeSavedWindow(
            id: 105,
            pid: app.pid,
            appBundleId: app.rawAppBundleId,
            layoutReason: .macosFloating,
        )

        let snap = SessionSnapshot(
            session: Self.testSession,
            serverInstance: "srv-meta",
            checkpointGeneration: 8,
            sourceExperimentalNativeTabs: false,
            savedAt: 1_797_240_000,
            focusedWorkspace: "T",
            focusedWindow: savedFloat.key, // Floating window was workspace MRU while fullWin was tiling fullscreen MRU
            monitors: [
                SavedMonitor(
                    displayId: 1,
                    topLeftCorner: SavedPoint(x: 0, y: 0),
                    name: "Test Monitor",
                    isMain: true,
                    isBuiltIn: false,
                    visibleWorkspace: "T",
                    workspaces: [
                        SavedWorkspace(
                            name: "T",
                            rootTilingNode: SavedContainer(
                                orientation: .h,
                                layout: .tiles,
                                weight: 1,
                                childIndicesInMruOrder: [0, 1],
                                children: [.window(savedFull), .window(savedSibling)],
                            ),
                            floatingWindows: [savedFloat],
                            macosUnconventionalWindows: [savedUncon],
                            mostRecentWindow: savedFloat.key,
                        ),
                        SavedWorkspace(
                            name: "4",
                            rootTilingNode: SavedContainer(
                                orientation: .h,
                                layout: .tiles,
                                weight: 1,
                                childIndicesInMruOrder: [],
                                children: [],
                            ),
                        ),
                    ],
                ),
            ],
            minimizedWindows: [SavedMinimizedWindow(workspace: "4", window: savedMin)],
        )
        let url = writeTempSnapshot(snap)
        defer { SessionSnapshot.delete(at: url) }

        SessionRestore.beginLoading()
        assertTrue(SessionRestore.prepareFromDisk(url: url, expectedSession: Self.testSession))
        let allLive: [Window] = [orphan, fullWin, siblingWin, floatWin, minWin, unconWin]
        assertTrue(SessionRestore.applyPendingRestoreIfNeeded(liveWindows: allLive))

        // Tiled fullscreen MRU preserved despite orphan rebinding AND floating workspace MRU
        assertEquals(wsT.rootTilingContainer.mostRecentWindowRecursive?.windowId, fullWin.windowId)
        assertEquals(wsT.mostRecentWindowRecursive?.windowId, floatWin.windowId)
        assertEquals(orphan.nodeWorkspace?.name, "T")

        // Step (6): normalizeLayoutReason keeps minimized window minimized and exits unconWin to floating on T
        try await normalizeLayoutReason()
        assertTrue(minWin.parent is MacosMinimizedWindowsContainer)
        assertEquals(minWin.minimizedFromWorkspaceName, "4")
        assertTrue(unconWin.isFloating)
        assertEquals(unconWin.nodeWorkspace?.name, "T")
        assertEquals(unconWin.layoutReason, .standard)

        // Step (7): layoutWorkspace keeps tiled fullscreen alive and applies noOuterGapsInFullscreen rect
        try await wsT.layoutWorkspace()
        assertEquals(fullWin.isFullscreen, true)
        assertEquals(fullWin.noOuterGapsInFullscreen, true)
        assertEquals(try await fullWin.getAxRect(.cancellable), mainMonitorInfo.visibleRect)

        // Floating metadata + SIGKILL parked remap/clamp applied
        assertEquals(floatWin.lastFloatingSize, CGSize(width: 640, height: 480))
        assertEquals(floatWin.initialFloatingLayout, .placed)
        assertEquals(floatWin.isParkedForTest, true)
        assertEquals(floatWin.restoredParkedProportionalPosition, Point(x: 0.5, y: 0.5))

        // Unminimizing later restores minWin to its saved workspace "4" (NOT focused workspace "T")
        minWin.isMacosMinimizedForTest = false
        try await normalizeLayoutReason()
        assertEquals(minWin.nodeWorkspace?.name, "4")
        assertEquals(minWin.layoutReason, .standard)
        assertEquals(minWin.minimizedFromWorkspaceName, nil)

        _ = SessionRestore.finishStartup(liveWindows: allLive)
    }

    @Test func remappedUnhiddenFrameClampsToTargetSafeArea() {
        let source = Rect(topLeftX: 0, topLeftY: 0, width: 2560, height: 1440)
        let target = Rect(topLeftX: 0, topLeftY: 0, width: 1440, height: 900)
        let safeArea = Rect(topLeftX: 0, topLeftY: 32, width: 1440, height: 868)
        let savedFrame = Rect(topLeftX: 2400, topLeftY: 1350, width: 600, height: 400)

        let remapped = remappedUnhiddenFrame(
            lastUnhiddenFrame: savedFrame,
            sourceMonitorRect: source,
            targetMonitorRect: target,
            targetSafeAreaRect: safeArea,
        )
        assertTrue(remapped.topLeftX >= safeArea.minX)
        assertTrue(remapped.topLeftY >= safeArea.minY)
        assertTrue(remapped.maxX <= safeArea.maxX)
        assertTrue(remapped.maxY <= safeArea.maxY)
    }

    // MARK: - V72: multi-monitor 1-to-1 matching, closed windows skipped, forceAssignWorkspaces before visibility/focus/sticky

    @Test func multiMonitorRestoreForceAssignsBeforeVisibilityFocusAndSticky() {
        let builtIn = MockMonitorInfo(
            monitorAppKitNsScreenScreensId: 1,
            displayId: 100,
            name: "Built-in Retina Display",
            rect: Rect(topLeftX: -1512, topLeftY: 0, width: 1512, height: 982),
            visibleRect: Rect(topLeftX: -1512, topLeftY: 32, width: 1512, height: 950),
            isMain: false,
            isBuiltIn: true,
        )
        let external = MockMonitorInfo(
            monitorAppKitNsScreenScreensId: 2,
            displayId: 200,
            name: "MateView",
            rect: Rect(topLeftX: 0, topLeftY: 0, width: 2560, height: 1440),
            visibleRect: Rect(topLeftX: 0, topLeftY: 0, width: 2560, height: 1440),
            isMain: true,
            isBuiltIn: false,
        )
        unsafe testMonitorInfos = [builtIn, external]
        gcMonitors()

        // Force-assign workspace "F" onto main (external), even though snapshot had "F" on built-in
        config.workspaceToMonitorForceAssignment = ["F": [.main]]

        let app = TestApp.other("com.example.multi")
        let tmpWs = Workspace.getOrCreate(byName: "TMP")
        let liveBuiltInWin = TestWindow.new(id: 1, parent: tmpWs.rootTilingContainer, app: app)
        let liveStickyWin = TestWindow.new(id: 2, parent: tmpWs.rootTilingContainer, app: app)
        let liveForcedWin = TestWindow.new(id: 3, parent: tmpWs.rootTilingContainer, app: app)
        // Saved window id 999 is closed (not in liveWindows)

        let savedBuiltIn = makeSavedWindow(id: 1, pid: app.pid, appBundleId: app.rawAppBundleId)
        let savedClosed = makeSavedWindow(id: 999, pid: app.pid, appBundleId: app.rawAppBundleId)
        let savedSticky = makeSavedWindow(id: 2, pid: app.pid, appBundleId: app.rawAppBundleId, isSticky: true)
        let savedForced = makeSavedWindow(id: 3, pid: app.pid, appBundleId: app.rawAppBundleId)

        let snap = SessionSnapshot(
            session: Self.testSession,
            serverInstance: "srv-multi",
            checkpointGeneration: 4,
            sourceExperimentalNativeTabs: false,
            savedAt: 1_797_240_000,
            focusedWorkspace: "C",
            focusedWindow: savedBuiltIn.key,
            monitors: [
                SavedMonitor(
                    displayId: 100,
                    topLeftCorner: SavedPoint(x: -1512, y: 0),
                    name: "Built-in Retina Display",
                    isMain: false,
                    isBuiltIn: true,
                    visibleWorkspace: "C",
                    workspaces: [
                        SavedWorkspace(
                            name: "C",
                            rootTilingNode: SavedContainer(
                                orientation: .h,
                                layout: .tiles,
                                weight: 1,
                                childIndicesInMruOrder: [0, 1],
                                children: [
                                    .window(savedBuiltIn),
                                    .container(SavedContainer(
                                        orientation: .v,
                                        layout: .tiles,
                                        weight: 1,
                                        childIndicesInMruOrder: [0],
                                        children: [.window(savedClosed)],
                                    )),
                                ],
                            ),
                            mostRecentWindow: savedBuiltIn.key,
                        ),
                        SavedWorkspace(
                            name: "F",
                            rootTilingNode: SavedContainer(
                                orientation: .h,
                                layout: .tiles,
                                weight: 1,
                                childIndicesInMruOrder: [0],
                                children: [.window(savedForced)],
                            ),
                        ),
                        SavedWorkspace(
                            name: "HIDDEN_B",
                            rootTilingNode: SavedContainer(
                                orientation: .h,
                                layout: .tiles,
                                weight: 1,
                                childIndicesInMruOrder: [],
                                children: [],
                            ),
                            floatingWindows: [savedSticky],
                        ),
                    ],
                ),
                SavedMonitor(
                    displayId: 200,
                    topLeftCorner: SavedPoint(x: 0, y: 0),
                    name: "MateView",
                    isMain: true,
                    isBuiltIn: false,
                    visibleWorkspace: "T",
                    workspaces: [
                        SavedWorkspace(
                            name: "T",
                            rootTilingNode: SavedContainer(
                                orientation: .h,
                                layout: .tiles,
                                weight: 1,
                                childIndicesInMruOrder: [],
                                children: [],
                            ),
                        ),
                    ],
                ),
            ],
        )
        let url = writeTempSnapshot(snap)
        defer { SessionSnapshot.delete(at: url) }

        SessionRestore.beginLoading()
        assertTrue(SessionRestore.prepareFromDisk(url: url, expectedSession: Self.testSession))
        assertTrue(SessionRestore.applyPendingRestoreIfNeeded(
            liveWindows: [liveBuiltInWin, liveStickyWin, liveForcedWin],
            liveMonitors: [builtIn, external],
        ))
        _ = SessionRestore.finishStartup(liveWindows: [liveBuiltInWin, liveStickyWin, liveForcedWin])

        // Built-in matched built-in; empty nested container for closed window 999 cleaned up
        let wsC = Workspace.getOrCreate(byName: "C")
        assertEquals(wsC.workspaceMonitorInfo.displayId, 100)
        assertEquals(wsC.rootTilingContainer.children.count, 1)
        assertEquals((wsC.rootTilingContainer.children[0] as? Window)?.windowId, liveBuiltInWin.windowId)
        assertEquals(builtIn.visibleWorkspace.name, "C")

        // Force-assigned workspace "F" moved onto external monitor (displayId 200)
        let wsF = Workspace.getOrCreate(byName: "F")
        assertEquals(wsF.workspaceMonitorInfo.displayId, 200)

        // External visible workspace stayed "T"
        assertEquals(external.visibleWorkspace.name, "T")

        // Sticky window from HIDDEN_B on built-in moved onto built-in's visible workspace "C"
        assertEquals(liveStickyWin.isSticky, true)
        assertEquals(liveStickyWin.nodeWorkspace?.name, "C")

        // Focus restored to liveBuiltInWin on "C"
        assertEquals(globalFocus.workspace.name, "C")
        assertEquals(globalFocus.windowOrNil?.windowId, liveBuiltInWin.windowId)
    }

    // MARK: - V84 (B18): restored visibility before startup registration

    @Test func testV84_unmatchedStartupWindowLandsOnSavedVisibleWorkspaceOfItsMonitor() {
        let builtIn = MockMonitorInfo(
            monitorAppKitNsScreenScreensId: 1,
            displayId: 100,
            name: "Built-in Retina Display",
            rect: Rect(topLeftX: -1512, topLeftY: 0, width: 1512, height: 982),
            visibleRect: Rect(topLeftX: -1512, topLeftY: 32, width: 1512, height: 950),
            isMain: false,
            isBuiltIn: true,
        )
        let external = MockMonitorInfo(
            monitorAppKitNsScreenScreensId: 2,
            displayId: 200,
            name: "Studio Display",
            rect: Rect(topLeftX: 0, topLeftY: 0, width: 2560, height: 1440),
            visibleRect: Rect(topLeftX: 0, topLeftY: 0, width: 2560, height: 1440),
            isMain: true,
            isBuiltIn: false,
        )
        unsafe testMonitorInfos = [builtIn, external]
        gcMonitors()
        // Fresh start: each monitor shows some other workspace than the snapshot did
        _ = external.setVisibleWorkspace(Workspace.getOrCreate(byName: "FRESH_EXT"))
        _ = builtIn.setVisibleWorkspace(Workspace.getOrCreate(byName: "FRESH_BUILTIN"))

        let app = TestApp.other("com.example.v84")
        let savedC = makeSavedWindow(id: 1, pid: app.pid, appBundleId: app.rawAppBundleId)
        let snap = SessionSnapshot(
            session: Self.testSession,
            serverInstance: "srv-v84",
            checkpointGeneration: 1,
            sourceExperimentalNativeTabs: false,
            savedAt: 1_797_240_000,
            focusedWorkspace: "T",
            focusedWindow: nil,
            monitors: [
                SavedMonitor(
                    displayId: 100, topLeftCorner: SavedPoint(x: -1512, y: 0), name: "Built-in Retina Display",
                    isMain: false, isBuiltIn: true, visibleWorkspace: "C",
                    workspaces: [SavedWorkspace(
                        name: "C",
                        rootTilingNode: SavedContainer(orientation: .h, layout: .tiles, weight: 1, childIndicesInMruOrder: [0], children: [.window(savedC)]),
                    )],
                ),
                SavedMonitor(
                    displayId: 200, topLeftCorner: SavedPoint(x: 0, y: 0), name: "Studio Display",
                    isMain: true, isBuiltIn: false, visibleWorkspace: "T",
                    workspaces: [SavedWorkspace(
                        name: "T",
                        rootTilingNode: SavedContainer(orientation: .h, layout: .tiles, weight: 1, childIndicesInMruOrder: [], children: []),
                    )],
                ),
            ],
        )
        let url = writeTempSnapshot(snap)
        defer { SessionSnapshot.delete(at: url) }

        SessionRestore.beginLoading()
        assertTrue(SessionRestore.prepareFromDisk(url: url, expectedSession: Self.testSession))
        SessionRestore.applySavedVisibilityBeforeRegistration(liveMonitors: [builtIn, external])
        assertEquals(external.visibleWorkspace.name, "T")
        assertEquals(builtIn.visibleWorkspace.name, "C")

        // Startup registration's default placement for a window opened on the Studio while AeroSpace was down
        let defaultWs = Point(x: 900, y: 600).monitorApproximation.visibleWorkspace
        assertEquals(defaultWs.name, "T")
        let liveC = TestWindow.new(id: 1, parent: Workspace.getOrCreate(byName: "TMP").rootTilingContainer, app: app)
        let arrival = TestWindow.new(id: 50, parent: defaultWs.rootTilingContainer, app: app)
        // A window an on-window-detected rule already moved elsewhere keeps that workspace
        let ruled = TestWindow.new(id: 51, parent: Workspace.getOrCreate(byName: "E").rootTilingContainer, app: app)

        assertTrue(SessionRestore.applyPendingRestoreIfNeeded(liveWindows: [liveC, arrival, ruled], liveMonitors: [builtIn, external]))
        _ = SessionRestore.finishStartup(liveWindows: [liveC, arrival, ruled])

        assertEquals(arrival.nodeWorkspace?.name, "T")
        assertEquals(arrival.nodeWorkspace?.workspaceMonitorInfo.displayId, 200)
        assertEquals(ruled.nodeWorkspace?.name, "E")
        assertEquals(liveC.nodeWorkspace?.name, "C")
    }
}
