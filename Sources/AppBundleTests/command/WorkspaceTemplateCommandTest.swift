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
        let workspace = Workspace.get(byName: "C")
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
        let workspace = Workspace.get(byName: "C")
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
        let workspace = Workspace.get(byName: "C")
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
        let workspace = Workspace.get(byName: "C")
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
        let workspace = Workspace.get(byName: "C")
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
                let workspace = Workspace.get(byName: "C")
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
        let workspace = Workspace.get(byName: "C")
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
}
