@testable import AppBundle
import Common
import Foundation
import Testing

@Suite
struct SessionSnapshotTest {
    private static let testSession = "boot-uuid-1234/login-uuid-5678"

    private static func makeWindow(
        id: UInt32,
        pid: Int32 = 1000,
        appBundleId: String? = "space.noomz.kitty",
        weight: Double = 1,
        lastFloatingSize: SavedSize? = SavedSize(width: 1200, height: 800),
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

    private static func makeSimpleSnapshot(
        version: Int = SessionSnapshot.currentVersion,
        session: String = testSession,
        savedAt: Double = 1_797_240_000.0,
        sourceExperimentalNativeTabs: Bool = false,
        monitors: [SavedMonitor]? = nil,
        focusedWorkspace: String = "T",
        focusedWindow: SavedWindowKey? = SavedWindowKey(nativeWindowId: 272_991, pid: 1234, appBundleId: "space.noomz.kitty"),
        minimizedWindows: [SavedMinimizedWindow] = [],
    ) -> SessionSnapshot {
        let defaultWindow = makeWindow(id: 272_991, pid: 1234, appBundleId: "space.noomz.kitty")
        let defaultMonitor = SavedMonitor(
            displayId: 1,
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
                        childIndicesInMruOrder: [0],
                        children: [.window(defaultWindow)],
                    ),
                    mostRecentWindow: defaultWindow.key,
                ),
            ],
        )
        return SessionSnapshot(
            version: version,
            session: session,
            serverInstance: "instance-uuid-1",
            checkpointGeneration: 42,
            sourceExperimentalNativeTabs: sourceExperimentalNativeTabs,
            savedAt: savedAt,
            focusedWorkspace: focusedWorkspace,
            focusedWindow: focusedWindow,
            monitors: monitors ?? [defaultMonitor],
            minimizedWindows: minimizedWindows,
        )
    }

    // MARK: - I.rst.snapshot & V73 schema round-trip

    @Test func fullSchemaJsonRoundTripAndTaggedShape() throws {
        let tiledA = Self.makeWindow(id: 101, pid: 10, appBundleId: "jp.naver.line.mac", weight: 1.5)
        let tiledB = Self.makeWindow(id: 102, pid: 20, appBundleId: "com.igcl.app", weight: 0.75, isFullscreen: true, noOuterGapsInFullscreen: true)
        let tiledC = Self.makeWindow(id: 103, pid: 30, appBundleId: nil, weight: 1.25)
        let floating = Self.makeWindow(
            id: 201,
            pid: 40,
            appBundleId: "com.apple.Preview",
            lastFloatingSize: SavedSize(width: 900, height: 700),
            lastUnhiddenFrame: SavedRect(x: 100, y: 80, width: 900, height: 700),
            sourceMonitorRect: SavedRect(x: 0, y: 0, width: 2560, height: 1440),
            isSticky: true,
        )
        let unconventional = Self.makeWindow(
            id: 301,
            pid: 50,
            appBundleId: "com.google.Chrome",
            layoutReason: .macosFloating,
        )
        let minimized = Self.makeWindow(
            id: 401,
            pid: 60,
            appBundleId: "com.apple.finder",
            layoutReason: .macosTiling,
        )

        let adoption = SavedTemplateAdoption(
            monitor: .builtIn,
            root: TemplateSplit(
                orientation: .h,
                layout: .tiles,
                children: [
                    .slot(appBundleId: "jp.naver.line.mac"),
                    .split(TemplateSplit(
                        orientation: .v,
                        layout: .tiles,
                        children: [.slot(appBundleId: "com.igcl.app")],
                    )),
                ],
            ),
            memberKeys: [tiledA.key, tiledB.key],
        )

        let rootContainer = SavedContainer(
            orientation: .h,
            layout: .tiles,
            weight: 1,
            childIndicesInMruOrder: [1, 0],
            children: [
                .window(tiledA),
                .container(SavedContainer(
                    orientation: .v,
                    layout: .accordion,
                    weight: 2,
                    childIndicesInMruOrder: [0, 1],
                    children: [.window(tiledB), .window(tiledC)],
                )),
            ],
        )

        let snapshot = SessionSnapshot(
            version: 1,
            session: Self.testSession,
            serverInstance: "srv-uuid",
            checkpointGeneration: 7,
            sourceExperimentalNativeTabs: true,
            savedAt: 1_797_240_000.5,
            focusedWorkspace: "C",
            focusedWindow: tiledB.key,
            monitors: [
                SavedMonitor(
                    displayId: 69_733_248,
                    topLeftCorner: SavedPoint(x: -1512, y: 200),
                    name: "Built-in Retina Display",
                    isMain: false,
                    isBuiltIn: true,
                    visibleWorkspace: "C",
                    workspaces: [
                        SavedWorkspace(
                            name: "C",
                            rootTilingNode: rootContainer,
                            floatingWindows: [floating],
                            macosUnconventionalWindows: [unconventional],
                            mostRecentWindow: tiledB.key,
                            templateAdoption: adoption,
                        ),
                    ],
                ),
            ],
            minimizedWindows: [SavedMinimizedWindow(workspace: "4", window: minimized)],
        )

        try snapshot.validate(expectedSession: Self.testSession)

        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(SessionSnapshot.self, from: data)
        assertEquals(decoded, snapshot)

        // Verify exact tagged JSON shape per I.rst.snapshot
        let raw = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        assertEquals(raw["version"] as? Int, 1)
        assertEquals(raw["sourceExperimentalNativeTabs"] as? Bool, true)
        let monitors = try #require(raw["monitors"] as? [[String: Any]])
        let workspaces = try #require(monitors[0]["workspaces"] as? [[String: Any]])
        let root = try #require(workspaces[0]["rootTilingNode"] as? [String: Any])
        assertEquals(root["type"] as? String, "container")
        assertEquals(root["orientation"] as? String, "h")
        assertEquals(root["layout"] as? String, "tiles")
        let children = try #require(root["children"] as? [[String: Any]])
        assertEquals(children[0]["type"] as? String, "window")
        let firstWindow = try #require(children[0]["window"] as? [String: Any])
        assertEquals(firstWindow["layoutReason"] as? String, "standard")
        assertTrue(firstWindow["lastUnhiddenFrame"] is NSNull)
        assertEquals(children[1]["type"] as? String, "container")
        assertEquals(children[1]["orientation"] as? String, "v")
        assertEquals(children[1]["layout"] as? String, "accordion")
        let uncon = try #require(workspaces[0]["macosUnconventionalWindows"] as? [[String: Any]])
        assertEquals(uncon[0]["layoutReason"] as? String, "macos_floating")
        let mins = try #require(raw["minimizedWindows"] as? [[String: Any]])
        let minWin = try #require(mins[0]["window"] as? [String: Any])
        assertEquals(minWin["layoutReason"] as? String, "macos_tiling")
        let adoptJson = try #require(workspaces[0]["templateAdoption"] as? [String: Any])
        assertEquals(adoptJson["monitor"] as? String, "built-in")
    }

    @Test func layoutReasonConversionRoundTrips() {
        assertEquals(SavedLayoutReason(.standard), .standard)
        assertEquals(SavedLayoutReason.standard.layoutReason, .standard)
        assertEquals(SavedLayoutReason(.macos(prevParentKind: .tilingContainer)), .macosTiling)
        assertEquals(SavedLayoutReason.macosTiling.layoutReason, .macos(prevParentKind: .tilingContainer))
        assertEquals(SavedLayoutReason(.macos(prevParentKind: .floatingWindowsContainer)), .macosFloating)
        assertEquals(SavedLayoutReason.macosFloating.layoutReason, .macos(prevParentKind: .floatingWindowsContainer))
    }

    @Test func invalidTaggedTreeNodeThrowsOnDecode() {
        let badJson = #"{"type":"bogus","window":{}}"#
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(SavedTreeNode.self, from: Data(badJson.utf8))
        }
    }

    // MARK: - C35 atomic temp-dir read/write/delete

    @Test func atomicTempDirWriteReadDeleteAndDefaultUrl() {
        assertEquals(SessionSnapshot.defaultUrl.lastPathComponent, "\(aeroSpaceAppId).session-state.json")
        assertEquals(SessionSnapshot.defaultUrl.deletingLastPathComponent().standardizedFileURL, darwinUserTempDir().standardizedFileURL)

        let url = FileManager.default.temporaryDirectory
            .appending(component: "aerospace-session-snapshot-test-\(UUID().uuidString).json")
        defer { SessionSnapshot.delete(at: url) }

        assertEquals(SessionSnapshot.read(from: url), nil)

        let snapshot = Self.makeSimpleSnapshot()
        assertTrue(snapshot.write(to: url))
        assertEquals(SessionSnapshot.read(from: url), snapshot)

        SessionSnapshot.delete(at: url)
        assertEquals(SessionSnapshot.read(from: url), nil)
    }

    @Test func corruptFileReturnsNilOnRead() throws {
        let url = FileManager.default.temporaryDirectory
            .appending(component: "aerospace-session-snapshot-corrupt-\(UUID().uuidString).json")
        defer { SessionSnapshot.delete(at: url) }

        try Data("not valid json {{{".utf8).write(to: url, options: .atomic)
        assertEquals(SessionSnapshot.read(from: url), nil)
    }

    // MARK: - V70 exact identity & strict validation

    @Test func savedWindowKeyRequiresAllThreeFields() {
        let base = SavedWindowKey(nativeWindowId: 10, pid: 100, appBundleId: "com.example.app")
        assertEquals(base, SavedWindowKey(nativeWindowId: 10, pid: 100, appBundleId: "com.example.app"))
        #expect(base != SavedWindowKey(nativeWindowId: 11, pid: 100, appBundleId: "com.example.app"))
        #expect(base != SavedWindowKey(nativeWindowId: 10, pid: 101, appBundleId: "com.example.app"))
        #expect(base != SavedWindowKey(nativeWindowId: 10, pid: 100, appBundleId: "com.example.other"))
        #expect(base != SavedWindowKey(nativeWindowId: 10, pid: 100, appBundleId: nil))
    }

    @Test func validateAcceptsValidSnapshot() throws {
        let snapshot = Self.makeSimpleSnapshot()
        try snapshot.validate(expectedSession: Self.testSession)
    }

    @Test func validateRejectsWrongVersionAndSessionMismatch() {
        let wrongVersion = Self.makeSimpleSnapshot(version: 2)
        #expect(throws: SessionSnapshotValidationError.unsupportedVersion(2)) {
            try wrongVersion.validate(expectedSession: Self.testSession)
        }

        let staleSession = Self.makeSimpleSnapshot(session: "other-boot/other-login")
        #expect(throws: SessionSnapshotValidationError.sessionMismatch(expected: Self.testSession, actual: "other-boot/other-login")) {
            try staleSession.validate(expectedSession: Self.testSession)
        }

        let emptySession = Self.makeSimpleSnapshot(session: "")
        #expect(throws: SessionSnapshotValidationError.sessionMismatch(expected: "", actual: "")) {
            try emptySession.validate(expectedSession: "")
        }
    }

    @Test func validateContainerDepthBoundary64Vs65() throws {
        func makeNested(depth: Int) -> SavedContainer {
            var current = SavedContainer(
                orientation: .h,
                layout: .tiles,
                weight: 1,
                childIndicesInMruOrder: [0],
                children: [.window(Self.makeWindow(id: 1, pid: 1))],
            )
            for level in 2 ... depth {
                current = SavedContainer(
                    orientation: level.isMultiple(of: 2) ? .v : .h,
                    layout: .tiles,
                    weight: 1,
                    childIndicesInMruOrder: [0],
                    children: [.container(current)],
                )
            }
            return current
        }

        let okMonitor = SavedMonitor(
            displayId: 1,
            topLeftCorner: SavedPoint(x: 0, y: 0),
            name: "M1",
            isMain: true,
            isBuiltIn: false,
            visibleWorkspace: "1",
            workspaces: [SavedWorkspace(name: "1", rootTilingNode: makeNested(depth: 64))],
        )
        let okSnapshot = Self.makeSimpleSnapshot(monitors: [okMonitor], focusedWorkspace: "1", focusedWindow: nil)
        try okSnapshot.validate(expectedSession: Self.testSession)

        let tooDeepMonitor = SavedMonitor(
            displayId: 1,
            topLeftCorner: SavedPoint(x: 0, y: 0),
            name: "M1",
            isMain: true,
            isBuiltIn: false,
            visibleWorkspace: "1",
            workspaces: [SavedWorkspace(name: "1", rootTilingNode: makeNested(depth: 65))],
        )
        let tooDeepSnapshot = Self.makeSimpleSnapshot(monitors: [tooDeepMonitor], focusedWorkspace: "1", focusedWindow: nil)
        #expect(throws: SessionSnapshotValidationError.containerDepthExceeded(65)) {
            try tooDeepSnapshot.validate(expectedSession: Self.testSession)
        }
    }

    @Test func validateRejectsNonFiniteAndNonPositiveWeights() {
        for badWeight in [0.0, -1.0, .infinity, -.infinity] {
            let ws = SavedWorkspace(
                name: "1",
                rootTilingNode: SavedContainer(orientation: .h, layout: .tiles, weight: badWeight, childIndicesInMruOrder: [], children: []),
            )
            let snap = Self.makeSimpleSnapshot(
                monitors: [SavedMonitor(displayId: 1, topLeftCorner: SavedPoint(x: 0, y: 0), name: "M", isMain: true, isBuiltIn: false, visibleWorkspace: "1", workspaces: [ws])],
                focusedWorkspace: "1",
                focusedWindow: nil,
            )
            #expect(throws: SessionSnapshotValidationError.invalidWeight(badWeight)) {
                try snap.validate(expectedSession: Self.testSession)
            }
        }

        // NaN needs pattern check because NaN != NaN
        let nanWindow = Self.makeWindow(id: 5, pid: 5, weight: .nan)
        let ws = SavedWorkspace(
            name: "1",
            rootTilingNode: SavedContainer(orientation: .h, layout: .tiles, weight: 1, childIndicesInMruOrder: [0], children: [.window(nanWindow)]),
        )
        let nanSnap = Self.makeSimpleSnapshot(
            monitors: [SavedMonitor(displayId: 1, topLeftCorner: SavedPoint(x: 0, y: 0), name: "M", isMain: true, isBuiltIn: false, visibleWorkspace: "1", workspaces: [ws])],
            focusedWorkspace: "1",
            focusedWindow: nil,
        )
        #expect(throws: SessionSnapshotValidationError.self) {
            try nanSnap.validate(expectedSession: Self.testSession)
        }
    }

    @Test func validateRejectsDuplicateWindowKeysAndWorkspaceNames() {
        let dupWindow = Self.makeWindow(id: 99, pid: 10, appBundleId: "com.foo")

        // Duplicate within same workspace (tiling + floating)
        let wsSame = SavedWorkspace(
            name: "1",
            rootTilingNode: SavedContainer(orientation: .h, layout: .tiles, weight: 1, childIndicesInMruOrder: [0], children: [.window(dupWindow)]),
            floatingWindows: [dupWindow],
        )
        let snapSame = Self.makeSimpleSnapshot(
            monitors: [SavedMonitor(displayId: 1, topLeftCorner: SavedPoint(x: 0, y: 0), name: "M", isMain: true, isBuiltIn: false, visibleWorkspace: "1", workspaces: [wsSame])],
            focusedWorkspace: "1",
            focusedWindow: nil,
        )
        #expect(throws: SessionSnapshotValidationError.duplicateWindowKey(dupWindow.key)) {
            try snapSame.validate(expectedSession: Self.testSession)
        }

        // Duplicate across workspace and minimizedWindows
        let wsClean = SavedWorkspace(
            name: "1",
            rootTilingNode: SavedContainer(orientation: .h, layout: .tiles, weight: 1, childIndicesInMruOrder: [0], children: [.window(dupWindow)]),
        )
        let snapMinDup = Self.makeSimpleSnapshot(
            monitors: [SavedMonitor(displayId: 1, topLeftCorner: SavedPoint(x: 0, y: 0), name: "M", isMain: true, isBuiltIn: false, visibleWorkspace: "1", workspaces: [wsClean])],
            focusedWorkspace: "1",
            focusedWindow: nil,
            minimizedWindows: [SavedMinimizedWindow(workspace: "2", window: dupWindow)],
        )
        #expect(throws: SessionSnapshotValidationError.duplicateWindowKey(dupWindow.key)) {
            try snapMinDup.validate(expectedSession: Self.testSession)
        }

        // Duplicate workspace name across monitors
        let emptyRoot = SavedContainer(orientation: .h, layout: .tiles, weight: 1, childIndicesInMruOrder: [], children: [])
        let snapDupWs = Self.makeSimpleSnapshot(
            monitors: [
                SavedMonitor(displayId: 1, topLeftCorner: SavedPoint(x: 0, y: 0), name: "M1", isMain: true, isBuiltIn: false, visibleWorkspace: "1", workspaces: [SavedWorkspace(name: "1", rootTilingNode: emptyRoot)]),
                SavedMonitor(displayId: 2, topLeftCorner: SavedPoint(x: 1920, y: 0), name: "M2", isMain: false, isBuiltIn: false, visibleWorkspace: "1", workspaces: [SavedWorkspace(name: "1", rootTilingNode: emptyRoot)]),
            ],
            focusedWorkspace: "1",
            focusedWindow: nil,
        )
        #expect(throws: SessionSnapshotValidationError.duplicateWorkspaceName("1")) {
            try snapDupWs.validate(expectedSession: Self.testSession)
        }
    }

    @Test func validateRejectsInvalidMruPermutations() {
        let w1 = Self.makeWindow(id: 1, pid: 1)
        let w2 = Self.makeWindow(id: 2, pid: 1)

        for badMru in [[0], [0, 0], [0, 2], [-1, 0], [0, 1, 2]] {
            let ws = SavedWorkspace(
                name: "1",
                rootTilingNode: SavedContainer(
                    orientation: .h,
                    layout: .tiles,
                    weight: 1,
                    childIndicesInMruOrder: badMru,
                    children: [.window(w1), .window(w2)],
                ),
            )
            let snap = Self.makeSimpleSnapshot(
                monitors: [SavedMonitor(displayId: 1, topLeftCorner: SavedPoint(x: 0, y: 0), name: "M", isMain: true, isBuiltIn: false, visibleWorkspace: "1", workspaces: [ws])],
                focusedWorkspace: "1",
                focusedWindow: nil,
            )
            #expect(throws: SessionSnapshotValidationError.invalidMruOrder(workspace: "1")) {
                try snap.validate(expectedSession: Self.testSession)
            }
        }
    }

    @Test func validateRejectsInvalidFocusAndVisibleWorkspaceRefs() {
        let w1 = Self.makeWindow(id: 1, pid: 1)
        let w2 = Self.makeWindow(id: 2, pid: 1)
        let ghost = SavedWindowKey(nativeWindowId: 999, pid: 9, appBundleId: "com.ghost")

        let ws1 = SavedWorkspace(
            name: "1",
            rootTilingNode: SavedContainer(orientation: .h, layout: .tiles, weight: 1, childIndicesInMruOrder: [0], children: [.window(w1)]),
        )
        let ws2 = SavedWorkspace(
            name: "2",
            rootTilingNode: SavedContainer(orientation: .h, layout: .tiles, weight: 1, childIndicesInMruOrder: [0], children: [.window(w2)]),
        )
        let mon = SavedMonitor(displayId: 1, topLeftCorner: SavedPoint(x: 0, y: 0), name: "M", isMain: true, isBuiltIn: false, visibleWorkspace: "1", workspaces: [ws1, ws2])

        // Unknown focusedWorkspace
        let badFocusedWs = Self.makeSimpleSnapshot(monitors: [mon], focusedWorkspace: "Z", focusedWindow: nil)
        #expect(throws: SessionSnapshotValidationError.invalidFocusedWorkspace("Z")) {
            try badFocusedWs.validate(expectedSession: Self.testSession)
        }

        // focusedWindow on different workspace
        let wrongWsFocus = Self.makeSimpleSnapshot(monitors: [mon], focusedWorkspace: "1", focusedWindow: w2.key)
        #expect(throws: SessionSnapshotValidationError.invalidFocusedWindow(w2.key)) {
            try wrongWsFocus.validate(expectedSession: Self.testSession)
        }

        // Unknown focusedWindow
        let ghostFocus = Self.makeSimpleSnapshot(monitors: [mon], focusedWorkspace: "1", focusedWindow: ghost)
        #expect(throws: SessionSnapshotValidationError.invalidFocusedWindow(ghost)) {
            try ghostFocus.validate(expectedSession: Self.testSession)
        }

        // Unknown mostRecentWindow on workspace
        let badMruWs = SavedWorkspace(
            name: "1",
            rootTilingNode: SavedContainer(orientation: .h, layout: .tiles, weight: 1, childIndicesInMruOrder: [0], children: [.window(w1)]),
            mostRecentWindow: ghost,
        )
        let badMruMon = SavedMonitor(displayId: 1, topLeftCorner: SavedPoint(x: 0, y: 0), name: "M", isMain: true, isBuiltIn: false, visibleWorkspace: "1", workspaces: [badMruWs])
        let badMruSnap = Self.makeSimpleSnapshot(monitors: [badMruMon], focusedWorkspace: "1", focusedWindow: nil)
        #expect(throws: SessionSnapshotValidationError.invalidMostRecentWindow(workspace: "1", key: ghost)) {
            try badMruSnap.validate(expectedSession: Self.testSession)
        }

        // visibleWorkspace not in monitor.workspaces
        let badVisMon = SavedMonitor(displayId: 1, topLeftCorner: SavedPoint(x: 0, y: 0), name: "M", isMain: true, isBuiltIn: false, visibleWorkspace: "missing", workspaces: [ws1])
        let badVisSnap = Self.makeSimpleSnapshot(monitors: [badVisMon], focusedWorkspace: "1", focusedWindow: nil)
        #expect(throws: SessionSnapshotValidationError.invalidVisibleWorkspace("missing")) {
            try badVisSnap.validate(expectedSession: Self.testSession)
        }
    }

    // MARK: - V72 deterministic 1-to-1 monitor matching

    private static func makeSavedMonitor(
        displayId: UInt32?,
        x: Double,
        y: Double,
        name: String,
        isMain: Bool,
        isBuiltIn: Bool,
        visibleWorkspace: String,
        extraWorkspaces: [String] = [],
    ) -> SavedMonitor {
        let empty = SavedContainer(orientation: .h, layout: .tiles, weight: 1, childIndicesInMruOrder: [], children: [])
        let names = [visibleWorkspace] + extraWorkspaces
        return SavedMonitor(
            displayId: displayId,
            topLeftCorner: SavedPoint(x: x, y: y),
            name: name,
            isMain: isMain,
            isBuiltIn: isBuiltIn,
            visibleWorkspace: visibleWorkspace,
            workspaces: names.map { SavedWorkspace(name: $0, rootTilingNode: empty) },
        )
    }

    @Test func builtInMatchesBuiltInFirstDespiteOriginSwap() {
        // Before restart: built-in at (0,0) was main, external at (1512,0).
        // After restart: external became main at (0,0), built-in moved to (-1512,0) with a different displayId.
        let saved = [
            Self.makeSavedMonitor(displayId: 1, x: 0, y: 0, name: "Built-in Retina Display", isMain: true, isBuiltIn: true, visibleWorkspace: "C"),
            Self.makeSavedMonitor(displayId: 2, x: 1512, y: 0, name: "MateView", isMain: false, isBuiltIn: false, visibleWorkspace: "T"),
        ]
        let live = [
            LiveMonitorDescriptor(index: 0, displayId: 2, topLeftCorner: SavedPoint(x: 0, y: 0), name: "MateView", isMain: true, isBuiltIn: false),
            LiveMonitorDescriptor(index: 1, displayId: 99, topLeftCorner: SavedPoint(x: -1512, y: 0), name: "Built-in Retina Display", isMain: false, isBuiltIn: true),
        ]

        let result = matchSavedMonitors(saved: saved, live: live, focusedWorkspace: "T")
        assertEquals(result.assignments, [
            MonitorAssignment(savedIndex: 0, liveIndex: 1, kind: .builtIn),
            MonitorAssignment(savedIndex: 1, liveIndex: 0, kind: .displayId),
        ])
        assertEquals(result.visibleWorkspaceByLiveIndex, [0: "T", 1: "C"])
    }

    @Test func closedLidBuiltInDoesNotStealExternalAtOrigin() {
        // Built-in was at (0,0); lid is now closed so only external (displayId 2) is connected at (0,0).
        let saved = [
            Self.makeSavedMonitor(displayId: 1, x: 0, y: 0, name: "Built-in", isMain: true, isBuiltIn: true, visibleWorkspace: "C"),
            Self.makeSavedMonitor(displayId: 2, x: 1512, y: 0, name: "MateView", isMain: false, isBuiltIn: false, visibleWorkspace: "T"),
        ]
        let live = [
            LiveMonitorDescriptor(index: 0, displayId: 2, topLeftCorner: SavedPoint(x: 0, y: 0), name: "MateView", isMain: true, isBuiltIn: false),
        ]

        let result = matchSavedMonitors(saved: saved, live: live, focusedWorkspace: "T")
        assertEquals(result.assignments, [
            MonitorAssignment(savedIndex: 0, liveIndex: 0, kind: .fallbackMain),
            MonitorAssignment(savedIndex: 1, liveIndex: 0, kind: .displayId),
        ])
        // External was directly matched and focused -> "T" wins
        assertEquals(result.visibleWorkspaceByLiveIndex, [0: "T"])
    }

    @Test func displayIdWinsOverTopLeftAndContradictingDisplayIdBlocksCornerMatch() {
        // Saved S0 (displayId 10) was at (0,0), S1 (displayId 20) was at (1920,0).
        // Live L0 has displayId 20 at (0,0), L1 has displayId 30 (new screen) at (1920,0).
        let saved = [
            Self.makeSavedMonitor(displayId: 10, x: 0, y: 0, name: "OldDell", isMain: true, isBuiltIn: false, visibleWorkspace: "1"),
            Self.makeSavedMonitor(displayId: 20, x: 1920, y: 0, name: "LG", isMain: false, isBuiltIn: false, visibleWorkspace: "2"),
        ]
        let live = [
            LiveMonitorDescriptor(index: 0, displayId: 20, topLeftCorner: SavedPoint(x: 0, y: 0), name: "LG", isMain: true, isBuiltIn: false),
            LiveMonitorDescriptor(index: 1, displayId: 30, topLeftCorner: SavedPoint(x: 1920, y: 0), name: "NewScreen", isMain: false, isBuiltIn: false),
        ]

        let result = matchSavedMonitors(saved: saved, live: live, focusedWorkspace: "2")
        // S1 matches L0 by exact displayId 20; S0 does not match L1 because displayId 10 != 30 & different corner/name -> falls back to main L0
        assertEquals(result.assignments, [
            MonitorAssignment(savedIndex: 0, liveIndex: 0, kind: .fallbackMain),
            MonitorAssignment(savedIndex: 1, liveIndex: 0, kind: .displayId),
        ])

        // When displayIds do not contradict (nil), topLeftCorner matches cleanly
        let savedNilId = [
            Self.makeSavedMonitor(displayId: nil, x: 0, y: 0, name: "A", isMain: true, isBuiltIn: false, visibleWorkspace: "1"),
            Self.makeSavedMonitor(displayId: nil, x: 1920, y: 0, name: "B", isMain: false, isBuiltIn: false, visibleWorkspace: "2"),
        ]
        let liveNilId = [
            LiveMonitorDescriptor(index: 0, displayId: 40, topLeftCorner: SavedPoint(x: 1920, y: 0), name: "RenamedB", isMain: false, isBuiltIn: false),
            LiveMonitorDescriptor(index: 1, displayId: 50, topLeftCorner: SavedPoint(x: 0, y: 0), name: "RenamedA", isMain: true, isBuiltIn: false),
        ]
        let cornerResult = matchSavedMonitors(saved: savedNilId, live: liveNilId, focusedWorkspace: "1")
        assertEquals(cornerResult.assignments, [
            MonitorAssignment(savedIndex: 0, liveIndex: 1, kind: .topLeftCorner),
            MonitorAssignment(savedIndex: 1, liveIndex: 0, kind: .topLeftCorner),
        ])
    }

    @Test func uniqueNameMatchesRemainingButDuplicateOrEmptyNamesFallBack() {
        let saved = [
            Self.makeSavedMonitor(displayId: 10, x: 0, y: 0, name: "MateView", isMain: true, isBuiltIn: false, visibleWorkspace: "T"),
            Self.makeSavedMonitor(displayId: 11, x: 1920, y: 0, name: "DELL U2723QE", isMain: false, isBuiltIn: false, visibleWorkspace: "A"),
            Self.makeSavedMonitor(displayId: 12, x: 3840, y: 0, name: "DELL U2723QE", isMain: false, isBuiltIn: false, visibleWorkspace: "B"),
            Self.makeSavedMonitor(displayId: 13, x: 5760, y: 0, name: "", isMain: false, isBuiltIn: false, visibleWorkspace: "E"),
        ]
        let live = [
            LiveMonitorDescriptor(index: 0, displayId: 90, topLeftCorner: SavedPoint(x: 100, y: 100), name: "MateView", isMain: true, isBuiltIn: false),
            LiveMonitorDescriptor(index: 1, displayId: 91, topLeftCorner: SavedPoint(x: 2100, y: 100), name: "DELL U2723QE", isMain: false, isBuiltIn: false),
            LiveMonitorDescriptor(index: 2, displayId: 92, topLeftCorner: SavedPoint(x: 4100, y: 100), name: "", isMain: false, isBuiltIn: false),
        ]

        let result = matchSavedMonitors(saved: saved, live: live, focusedWorkspace: "T")
        assertEquals(result.assignments, [
            MonitorAssignment(savedIndex: 0, liveIndex: 0, kind: .uniqueName),
            MonitorAssignment(savedIndex: 1, liveIndex: 0, kind: .fallbackMain),
            MonitorAssignment(savedIndex: 2, liveIndex: 0, kind: .fallbackMain),
            MonitorAssignment(savedIndex: 3, liveIndex: 0, kind: .fallbackMain),
        ])
    }

    @Test func fallbackVisibleWorkspaceWinnerTieBreakingIsDeterministic() {
        // Three saved monitors all fall back to one unrelated live main monitor.
        let saved = [
            Self.makeSavedMonitor(displayId: 10, x: 0, y: 0, name: "S0", isMain: false, isBuiltIn: false, visibleWorkspace: "W0"),
            Self.makeSavedMonitor(displayId: 11, x: 1920, y: 0, name: "S1", isMain: true, isBuiltIn: false, visibleWorkspace: "W1"),
            Self.makeSavedMonitor(displayId: 12, x: 3840, y: 0, name: "S2", isMain: false, isBuiltIn: false, visibleWorkspace: "W2", extraWorkspaces: ["W2b"]),
        ]
        let live = [
            LiveMonitorDescriptor(index: 0, displayId: 99, topLeftCorner: SavedPoint(x: 500, y: 500), name: "BrandNew", isMain: true, isBuiltIn: false),
        ]

        // 1) Saved focused monitor wins (even when focused workspace is a non-visible workspace on S2)
        let focusedWins = matchSavedMonitors(saved: saved, live: live, focusedWorkspace: "W2b")
        assertEquals(focusedWins.visibleWorkspaceByLiveIndex, [0: "W2"])

        // 2) No focused monitor match -> saved main monitor (S1) wins over lower index (S0)
        let mainWins = matchSavedMonitors(saved: saved, live: live, focusedWorkspace: nil)
        assertEquals(mainWins.visibleWorkspaceByLiveIndex, [0: "W1"])

        // 3) Neither focused nor saved main -> lowest saved index (S0) wins
        let noMainSaved = [
            Self.makeSavedMonitor(displayId: 10, x: 0, y: 0, name: "S0", isMain: false, isBuiltIn: false, visibleWorkspace: "W0"),
            Self.makeSavedMonitor(displayId: 11, x: 1920, y: 0, name: "S1", isMain: false, isBuiltIn: false, visibleWorkspace: "W1"),
        ]
        let lowestIndexWins = matchSavedMonitors(saved: noMainSaved, live: live, focusedWorkspace: nil)
        assertEquals(lowestIndexWins.visibleWorkspaceByLiveIndex, [0: "W0"])
    }

    @Test func emptyLiveMonitorsReturnsEmptyMatchResult() {
        let saved = [
            Self.makeSavedMonitor(displayId: 1, x: 0, y: 0, name: "M1", isMain: true, isBuiltIn: false, visibleWorkspace: "1"),
        ]
        let result = matchSavedMonitors(saved: saved, live: [], focusedWorkspace: "1")
        assertEquals(result, MonitorMatchResult(assignments: [], visibleWorkspaceByLiveIndex: [:]))
    }
}
