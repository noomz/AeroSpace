@testable import AppBundle
import Common
import Foundation
import Testing

let textEdit = "com.apple.TextEdit"
let finder = "com.apple.finder"
let safari = "com.apple.Safari"

private func th(_ children: TemplateNode...) -> TemplateSplit { TemplateSplit(orientation: .h, layout: .tiles, children: children) }
private func tv(_ children: TemplateNode...) -> TemplateSplit { TemplateSplit(orientation: .v, layout: .tiles, children: children) }
private func slot(_ app: String) -> TemplateNode { .slot(appBundleId: app) }
extension TemplateSplit { fileprivate var asNode: TemplateNode { .split(self) } }

/// h[TextEdit | v(Finder | Safari)]
let threeAppTemplate = TemplateSplit(orientation: .h, layout: .tiles, children: [.slot(appBundleId: textEdit), .split(TemplateSplit(orientation: .v, layout: .tiles, children: [.slot(appBundleId: finder), .slot(appBundleId: safari)]))])

@MainActor
@discardableResult
func templateWindow(_ id: OpaqueWindowId, _ app: String, on workspace: Workspace) -> TestWindow {
    TestWindow.new(id: id, parent: workspace.rootTilingContainer, app: TestApp.other(app))
}

private struct PayloadForTest: Encodable {
    let version: Int
    let serverInstance: String
    let generation: UInt64
    let monitor: String?
    let root: TemplateSplit?

    enum CodingKeys: String, CodingKey {
        case version, generation, monitor, root
        case serverInstance = "server-instance"
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(serverInstance, forKey: .serverInstance)
        try c.encode(generation, forKey: .generation)
        try c.encodeIfPresent(monitor, forKey: .monitor)
        try c.encode(root, forKey: .root) // null clears
    }
}

@MainActor
func templatePayload(_ root: TemplateSplit?, generation: UInt64 = 1, monitor: String? = nil, serverInstance: String? = nil, version: Int = 1) -> String {
    let payload = PayloadForTest(version: version, serverInstance: serverInstance ?? serverInstanceId, generation: generation, monitor: monitor, root: root)
    return JSONEncoder.aeroSpaceDefault.encodeToString(payload).orDie()
}

@MainActor
@discardableResult
func setTemplate(_ workspace: String, _ root: TemplateSplit?, generation: UInt64 = 1, monitor: String? = nil, apply: Bool = false) async -> CmdResult {
    await parseCommand("set-workspace-template --workspace \(workspace) --stdin\(apply ? " --apply" : "")").cmdOrDie
        .run(.defaultEnv, CmdStdin(templatePayload(root, generation: generation, monitor: monitor)))
}

@MainActor
@discardableResult
func runCmd(_ command: String) async -> CmdResult {
    await parseCommand(command).cmdOrDie.run(.defaultEnv, .emptyStdin)
}

private let failExitCode = BinaryExitCode.fail.rawValue

@MainActor
@Suite(.serializedGlobally)
struct WorkspaceTemplateCommandTest {
    init() {
        setUpWorkspacesForTests()
        workspaceTemplates = [:]
    }

    @Test func storedTemplateIsListed() async throws {
        assertEquals(await setTemplate("C", threeAppTemplate, generation: 3).exitCode.rawValue, 0)
        assertEquals(await runCmd("list-workspace-templates").stdout,
                     ["C | generation 3 | not projected yet | monitor any | h_tiles[com.apple.TextEdit,v_tiles[com.apple.finder,com.apple.Safari]]"])
        let json = try #require(await runCmd("list-workspace-templates --json").stdout.singleOrNil())
        let parsed = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        assertEquals(parsed["server-instance"] as? String, serverInstanceId)
        let workspaces = try #require(parsed["workspaces"] as? [[String: Any]])
        assertEquals(workspaces.map { $0["workspace"] as? String }, ["C"])
        assertEquals(workspaces.first?["monitor"] as? String, "any")
        #expect(Workspace.all.allSatisfy { $0.name != "C" }, "setting a template must not create the workspace")
    }

    @Test func generationOrdersUpdates() async {
        assertEquals(await setTemplate("C", threeAppTemplate, generation: 2).exitCode.rawValue, 0)
        let older = await setTemplate("C", th(slot(safari)), generation: 1)
        assertEquals(older.exitCode.rawValue, failExitCode)
        #expect(older.stderr.joined().contains("Stale template generation 1"))
        assertEquals(await setTemplate("C", threeAppTemplate, generation: 2).exitCode.rawValue, 0) // same generation, same template
        let conflicting = await setTemplate("C", th(slot(safari)), generation: 2)
        assertEquals(conflicting.exitCode.rawValue, failExitCode)
        assertEquals(workspaceTemplates["C"]?.template?.root, threeAppTemplate)
        assertEquals(await setTemplate("C", th(slot(safari)), generation: 7).exitCode.rawValue, 0)
        assertEquals(workspaceTemplates["C"]?.template?.root, th(slot(safari)))
        assertEquals(workspaceTemplates["C"]?.generation, 7)
    }

    @Test func otherServerInstanceAndVersionAreRejected() async {
        let instance = await parseCommand("set-workspace-template --workspace C --stdin").cmdOrDie
            .run(.defaultEnv, CmdStdin(templatePayload(threeAppTemplate, serverInstance: "previous-server")))
        assertEquals(instance.exitCode.rawValue, failExitCode)
        let version = await parseCommand("set-workspace-template --workspace C --stdin").cmdOrDie
            .run(.defaultEnv, CmdStdin(templatePayload(threeAppTemplate, version: 2)))
        assertEquals(version.exitCode.rawValue, failExitCode)
        let noRoot = await parseCommand("set-workspace-template --workspace C --stdin").cmdOrDie
            .run(.defaultEnv, CmdStdin(#"{"version":1,"server-instance":"\#(serverInstanceId)","generation":1}"#))
        assertEquals(noRoot.exitCode.rawValue, failExitCode)
        assertNil(workspaceTemplates["C"])
    }

    @Test func clearKeepsTheGeneration() async {
        await setTemplate("C", threeAppTemplate, generation: 5)
        assertEquals(await setTemplate("C", nil, generation: 6).exitCode.rawValue, 0)
        assertEquals(await runCmd("list-workspace-templates").stdout, ["C | generation 6 | not projected yet | no template"])
        assertEquals(await setTemplate("C", threeAppTemplate, generation: 5).exitCode.rawValue, failExitCode)
        assertEquals(await setTemplate("C", threeAppTemplate, generation: 6).exitCode.rawValue, failExitCode)
        assertNil(workspaceTemplates["C"]?.template)
        assertEquals(await setTemplate("C", threeAppTemplate, generation: 7).exitCode.rawValue, 0)
        assertEquals(workspaceTemplates["C"]?.template?.root, threeAppTemplate)
    }

    @Test func nullRootClearsWithGenerationRules() async {
        await setTemplate("C", threeAppTemplate, generation: 1)
        assertEquals(await setTemplate("C", nil, generation: 1).exitCode.rawValue, failExitCode)
        assertEquals(await setTemplate("C", nil, generation: 2).exitCode.rawValue, 0)
        assertNil(workspaceTemplates["C"]?.template)
        assertEquals(workspaceTemplates["C"]?.generation, 2)
    }

    @Test func applyProjectsTheTemplateAndASecondApplyChangesNothing() async {
        let workspace = Workspace.getOrCreate(byName: "C")
        templateWindow(1, textEdit, on: workspace)
        assertTrue(templateWindow(2, finder, on: workspace).focusWindow())
        templateWindow(3, safari, on: workspace)
        await setTemplate("C", threeAppTemplate)

        assertEquals(await runCmd("set-workspace-template --workspace C --apply").exitCode.rawValue, 0)
        assertEquals(LayoutSplit(workspace.rootTilingContainer), h(w(1), v(w(2), w(3))).asSplit)
        assertEquals(globalFocus.windowOrNil?.windowId, 2)
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .applied)

        let root = workspace.rootTilingContainer
        assertEquals(await runCmd("set-workspace-template --workspace C --apply").exitCode.rawValue, 0)
        #expect(workspace.rootTilingContainer === root, "a correct tree must not be rebuilt")
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .unchanged)
        assertEquals(await runCmd("list-workspace-templates").stdout.first?.contains("| unchanged |"), true)
    }

    @Test func stdinWithApplyStoresThenApplies() async {
        let workspace = Workspace.getOrCreate(byName: "C")
        templateWindow(1, safari, on: workspace)
        templateWindow(2, textEdit, on: workspace)
        assertEquals(await setTemplate("C", threeAppTemplate, apply: true).exitCode.rawValue, 0)
        assertEquals(LayoutSplit(workspace.rootTilingContainer), h(w(2), w(1)).asSplit)
    }

    @Test func applyWithoutATemplateFails() async {
        let result = await runCmd("set-workspace-template --workspace C --apply")
        assertEquals(result.exitCode.rawValue, failExitCode)
        assertEquals(result.stderr, ["Workspace 'C' has no template"])
    }

    @Test func clearingWithApplySucceeds() async {
        await setTemplate("C", threeAppTemplate)
        let result = await setTemplate("C", nil, generation: 2, apply: true)
        assertEquals(result.exitCode.rawValue, 0)
        assertEquals(result.stderr, [])
        assertNil(workspaceTemplates["C"]?.template)
    }

    @Test func invisibleWindowKeepsNormalPlacement() async {
        let workspace = Workspace.getOrCreate(byName: "C")
        templateWindow(1, safari, on: workspace)
        templateWindow(2, textEdit, on: workspace).lifeStatus = .invisible
        await setTemplate("C", threeAppTemplate)
        let before = LayoutSplit(workspace.rootTilingContainer)

        let result = await runCmd("set-workspace-template --workspace C --apply")
        assertEquals(result.exitCode.rawValue, failExitCode)
        #expect(result.stderr.joined().contains("window 2 is invisible"))
        assertEquals(LayoutSplit(workspace.rootTilingContainer), before)
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .inactive(.invisibleWindow(2)))
        #expect(await runCmd("list-workspace-templates").stdout.first?.contains("inactive: window 2 is invisible") == true)
    }

    @Test func monitorConditionIsCheckedAtProjection() async {
        let workspace = Workspace.getOrCreate(byName: "C")
        templateWindow(1, safari, on: workspace)
        templateWindow(2, textEdit, on: workspace)
        let before = LayoutSplit(workspace.rootTilingContainer)
        // The test monitor is a 1920x1080 external display
        for condition in ["built-in", "portrait"] {
            await setTemplate("C", threeAppTemplate, generation: condition == "built-in" ? 1 : 2, monitor: condition)
            assertEquals(await runCmd("set-workspace-template --workspace C --apply").exitCode.rawValue, failExitCode)
            assertEquals(LayoutSplit(workspace.rootTilingContainer), before)
        }
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .inactive(.monitorConditionUnmet(.portrait)))
        await setTemplate("C", threeAppTemplate, generation: 3, monitor: "any")
        assertEquals(await runCmd("set-workspace-template --workspace C --apply").exitCode.rawValue, 0)
        assertEquals(LayoutSplit(workspace.rootTilingContainer), h(w(2), w(1)).asSplit)
    }

    @Test func monitorConditions() {
        assertTrue(TemplateMonitorCondition.any.isMet(isBuiltIn: false, width: 1920, height: 1080))
        assertTrue(TemplateMonitorCondition.builtIn.isMet(isBuiltIn: true, width: 1512, height: 982))
        assertFalse(TemplateMonitorCondition.builtIn.isMet(isBuiltIn: false, width: 1512, height: 982))
        assertTrue(TemplateMonitorCondition.portrait.isMet(isBuiltIn: false, width: 1080, height: 1920))
        assertFalse(TemplateMonitorCondition.portrait.isMet(isBuiltIn: true, width: 1920, height: 1080))
    }

    @Test func pendingRulesKeepNormalPlacement() async {
        let workspace = Workspace.getOrCreate(byName: "C")
        templateWindow(1, safari, on: workspace)
        let ruled = templateWindow(2, textEdit, on: workspace)
        await setTemplate("C", threeAppTemplate)
        let before = LayoutSplit(workspace.rootTilingContainer)
        await withRulesPending(ruled) {
            assertEquals(await runCmd("set-workspace-template --workspace C --apply").exitCode.rawValue, failExitCode)
        }
        assertEquals(LayoutSplit(workspace.rootTilingContainer), before)
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .inactive(.rulesPending))
    }

    @Test func projectionIsCommittedInCanonicalFormUnderEveryNormalizationFlag() async {
        // The inner accordion doesn't merge into the root, so the opposite-orientation flag changes its orientation
        let template = th(slot(textEdit), TemplateSplit(orientation: .h, layout: .accordion, children: [slot(finder), slot(safari)]).asNode)
        for flatten in [false, true] {
            for opposite in [false, true] {
                setUpWorkspacesForTests()
                workspaceTemplates = [:]
                config.enableNormalizationFlattenContainers = flatten
                config.enableNormalizationOppositeOrientationForNestedContainers = opposite
                let workspace = Workspace.getOrCreate(byName: "C")
                templateWindow(1, safari, on: workspace)
                templateWindow(2, finder, on: workspace)
                templateWindow(3, textEdit, on: workspace)
                await setTemplate("C", template)
                assertEquals(await runCmd("set-workspace-template --workspace C --apply").exitCode.rawValue, 0)
                let committed = LayoutSplit(workspace.rootTilingContainer)
                let inner = LayoutSplit(orientation: opposite ? .v : .h, layout: .accordion, children: [.window(2), .window(1)])
                assertEquals(committed, LayoutSplit(orientation: .h, layout: .tiles, children: [.window(3), .split(inner)]))
                workspace.normalizeContainers()
                assertEquals(LayoutSplit(workspace.rootTilingContainer), committed, additionalMsg: "flatten: \(flatten), opposite: \(opposite)")
            }
        }
    }

    @Test func rePushOfTheSameTemplateKeepsTheProjectedMembership() async {
        let workspace = Workspace.getOrCreate(byName: "C")
        templateWindow(1, safari, on: workspace)
        templateWindow(2, textEdit, on: workspace)
        await setTemplate("C", threeAppTemplate, generation: 1, apply: true)
        assertEquals(workspaceTemplates["C"]?.membership, [1, 2])
        await setTemplate("C", threeAppTemplate, generation: 2)
        assertEquals(workspaceTemplates["C"]?.membership, [1, 2])
        assertEquals(workspaceTemplates["C"]?.generation, 2)
        await setTemplate("C", th(slot(safari)), generation: 3)
        assertNil(workspaceTemplates["C"]?.membership)
    }

    @Test func argumentErrors() {
        #expect(parseCommand("set-workspace-template --stdin").errorOrNil?.contains("--workspace is mandatory") == true)
        #expect(parseCommand("set-workspace-template --workspace C").errorOrNil?.contains("Specify --stdin or --apply") == true)
        #expect(parseCommand("set-workspace-template --workspace C --clear").errorOrNil != nil)
        assertNil(parseCommand("set-workspace-template --workspace C --stdin --apply").errorOrNil)
    }

    // MARK: - T62 (I.rst.probe, V70, V74, C39): immutable session provenance on list-workspace-templates --json

    private func listTemplatesJsonObject() async throws -> [String: Any] {
        let json = try #require(await runCmd("list-workspace-templates --json").stdout.singleOrNil())
        return try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private func makeRestoredSnapshot(
        session: String,
        serverInstance: String,
        checkpointGeneration: UInt64,
        sourceExperimentalNativeTabs: Bool,
        savedWindows: [SavedWindow],
    ) -> SessionSnapshot {
        SessionSnapshot(
            session: session,
            serverInstance: serverInstance,
            checkpointGeneration: checkpointGeneration,
            sourceExperimentalNativeTabs: sourceExperimentalNativeTabs,
            savedAt: 1_797_240_000,
            focusedWorkspace: "T",
            focusedWindow: savedWindows.first?.key,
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
                                childIndicesInMruOrder: Array(savedWindows.indices),
                                children: savedWindows.map { .window($0) },
                            ),
                            mostRecentWindow: savedWindows.first?.key,
                        ),
                    ],
                ),
            ],
        )
    }

    @Test func jsonIncludesUnrestoredSessionWithExplicitNullsAndLatchedTabsFallback() async throws {
        let prevTabs = unsafe _experimentalNativeTabs
        defer { unsafe _experimentalNativeTabs = prevTabs }

        unsafe _experimentalNativeTabs = false
        config.experimentalNativeTabs = true // unlatched fallback must read startup-latched _experimentalNativeTabs, not config

        let unlatched = try await listTemplatesJsonObject()
        let unlatchedSession = try #require(unlatched["session"] as? [String: Any])
        assertEquals(unlatchedSession["restored"] as? Bool, false)
        #expect(unlatchedSession["source-instance"] is NSNull)
        #expect(unlatchedSession["checkpoint-generation"] is NSNull)
        assertEquals(unlatchedSession["window-ids-stable"] as? Bool, true)
        assertEquals((unlatchedSession["restored-window-ids"] as? [NSNumber])?.map(\.uint64Value), [])
        assertEquals((unlatchedSession["unmatched-window-ids"] as? [NSNumber])?.map(\.uint64Value), [])

        let ws = Workspace.getOrCreate(byName: "T")
        let w20 = templateWindow(20, safari, on: ws)
        let w5 = templateWindow(5, textEdit, on: ws)
        SessionRestore.beginLoading()
        _ = SessionRestore.finishStartup(liveWindows: [w20, w5])

        let parsed = try await listTemplatesJsonObject()
        let session = try #require(parsed["session"] as? [String: Any])
        assertEquals(session["restored"] as? Bool, false)
        #expect(session["source-instance"] is NSNull)
        #expect(session["checkpoint-generation"] is NSNull)
        assertEquals(session["window-ids-stable"] as? Bool, true)
        assertEquals((session["restored-window-ids"] as? [NSNumber])?.map(\.uint64Value), [])
        assertEquals((session["unmatched-window-ids"] as? [NSNumber])?.map(\.uint64Value), [5, 20])
    }

    @Test func jsonIncludesRestoredSessionProvenanceAndStaysImmutableAfterReady() async throws {
        let prevTabs = unsafe _experimentalNativeTabs
        defer { unsafe _experimentalNativeTabs = prevTabs }
        unsafe _experimentalNativeTabs = false

        let ws = Workspace.getOrCreate(byName: "T")
        let kitty = TestApp.other("space.noomz.kitty")
        let chrome = TestApp.other("com.google.Chrome")
        let wRestoredB = TestWindow.new(id: 272991, parent: ws.rootTilingContainer, app: kitty)
        let wRestoredA = TestWindow.new(id: 267945, parent: ws.rootTilingContainer, app: chrome)
        let wUnmatched = TestWindow.new(id: 275001, parent: ws.rootTilingContainer, app: chrome)

        let saved = [
            SavedWindow(key: SavedWindowKey(nativeWindowId: 272991, pid: kitty.pid, appBundleId: kitty.rawAppBundleId)),
            SavedWindow(key: SavedWindowKey(nativeWindowId: 267945, pid: chrome.pid, appBundleId: chrome.rawAppBundleId)),
        ]
        let testSessionId = "boot-t62/login-t62"
        let snap = makeRestoredSnapshot(
            session: testSessionId,
            serverInstance: "prev-instance-uuid",
            checkpointGeneration: 42,
            sourceExperimentalNativeTabs: false,
            savedWindows: saved,
        )
        let url = FileManager.default.temporaryDirectory
            .appending(component: "aerospace-t62-test-\(UUID().uuidString).json")
        assertTrue(snap.write(to: url))
        defer { SessionSnapshot.delete(at: url) }

        SessionRestore.beginLoading()
        assertTrue(SessionRestore.prepareFromDisk(url: url, expectedSession: testSessionId))
        assertTrue(SessionRestore.applyPendingRestoreIfNeeded(liveWindows: [wRestoredB, wRestoredA, wUnmatched]))
        _ = SessionRestore.finishStartup(liveWindows: [wRestoredB, wRestoredA, wUnmatched])

        let before = try await listTemplatesJsonObject()
        let sessionBefore = try #require(before["session"] as? [String: Any])
        assertEquals(sessionBefore["restored"] as? Bool, true)
        assertEquals(sessionBefore["source-instance"] as? String, "prev-instance-uuid")
        assertEquals((sessionBefore["checkpoint-generation"] as? NSNumber)?.uint64Value, 42)
        assertEquals(sessionBefore["window-ids-stable"] as? Bool, true)
        assertEquals((sessionBefore["restored-window-ids"] as? [NSNumber])?.map(\.uint64Value), [267945, 272991])
        assertEquals((sessionBefore["unmatched-window-ids"] as? [NSNumber])?.map(\.uint64Value), [275001])

        // Post-ready mutations must not alter the emitted session provenance (I.rst.probe, V70, V74)
        config.experimentalNativeTabs = true
        unsafe _experimentalNativeTabs = true
        templateWindow(999999, safari, on: ws)
        wUnmatched.unbindFromParent()
        assertEquals(await setTemplate("C", threeAppTemplate, generation: 1).exitCode.rawValue, 0)

        let after = try await listTemplatesJsonObject()
        let sessionAfter = try #require(after["session"] as? [String: Any])
        let encBefore = try JSONSerialization.data(withJSONObject: sessionBefore, options: [.sortedKeys])
        let encAfter = try JSONSerialization.data(withJSONObject: sessionAfter, options: [.sortedKeys])
        assertEquals(String(decoding: encAfter, as: UTF8.self), String(decoding: encBefore, as: UTF8.self))
    }

    @Test func jsonWindowIdsStableReflectsSourceAndCurrentLatchedExperimentalNativeTabs() async throws {
        let prevTabs = unsafe _experimentalNativeTabs
        defer { unsafe _experimentalNativeTabs = prevTabs }

        func probeWindowIdsStable(sourceTabs: Bool, currentTabs: Bool) async throws -> Bool {
            setUpWorkspacesForTests()
            workspaceTemplates = [:]
            unsafe _experimentalNativeTabs = currentTabs
            config.experimentalNativeTabs = !currentTabs // config reload drift must be ignored; latched value governs

            let ws = Workspace.getOrCreate(byName: "T")
            let app = TestApp.other("space.noomz.kitty")
            let win = TestWindow.new(id: 101, parent: ws.rootTilingContainer, app: app)
            let saved = [SavedWindow(key: SavedWindowKey(nativeWindowId: 101, pid: app.pid, appBundleId: app.rawAppBundleId))]
            let testSessionId = "boot-t62-tabs/login-t62-tabs"
            let snap = makeRestoredSnapshot(
                session: testSessionId,
                serverInstance: "srv-tabs",
                checkpointGeneration: 7,
                sourceExperimentalNativeTabs: sourceTabs,
                savedWindows: saved,
            )
            let url = FileManager.default.temporaryDirectory
                .appending(component: "aerospace-t62-tabs-\(UUID().uuidString).json")
            assertTrue(snap.write(to: url))
            defer { SessionSnapshot.delete(at: url) }

            SessionRestore.beginLoading()
            assertTrue(SessionRestore.prepareFromDisk(url: url, expectedSession: testSessionId))
            assertTrue(SessionRestore.applyPendingRestoreIfNeeded(liveWindows: [win]))
            _ = SessionRestore.finishStartup(liveWindows: [win])

            let parsed = try await listTemplatesJsonObject()
            let session = try #require(parsed["session"] as? [String: Any])
            return try #require(session["window-ids-stable"] as? Bool)
        }

        assertEquals(try await probeWindowIdsStable(sourceTabs: false, currentTabs: false), true)
        assertEquals(try await probeWindowIdsStable(sourceTabs: true, currentTabs: false), false)
        assertEquals(try await probeWindowIdsStable(sourceTabs: false, currentTabs: true), false)
        assertEquals(try await probeWindowIdsStable(sourceTabs: true, currentTabs: true), false)
    }
}
