@testable import AppBundle
import Common
import Foundation
import Testing

private let failExitCode = BinaryExitCode.fail.rawValue

@MainActor
@Suite(.serializedGlobally)
struct ApplyLayoutCommandTest {
    init() { setUpWorkspacesForTests() }

    /// Everything a rejected or no-op apply-layout must leave as it was
    private struct Snapshot: Equatable {
        let tree: LayoutSplit
        let weights: [String]
        let focusedWindowId: OpaqueWindowId?
        let mostRecentWindowId: OpaqueWindowId?
    }

    private func snapshot(_ workspace: Workspace) -> Snapshot {
        Snapshot(
            tree: LayoutSplit(workspace.rootTilingContainer),
            weights: weights(workspace),
            focusedWindowId: globalFocus.windowOrNil?.windowId,
            mostRecentWindowId: workspace.mostRecentWindowRecursive?.windowId,
        )
    }

    private func weights(_ workspace: Workspace) -> [String] {
        func visit(_ node: TreeNode) -> [String] {
            let own = (node.parent as? TilingContainer).map { "\($0.orientation)=\(node.getWeight($0.orientation))" } ?? "root"
            return [own] + node.children.flatMap(visit)
        }
        return visit(workspace.rootTilingContainer)
    }

    /// h[1(w=2), v[2(w=3), 3]] with window 2 focused
    private func setUpThreeWindows() -> Workspace {
        let workspace = Workspace.getOrCreate(byName: "W")
        workspace.rootTilingContainer.apply {
            TestWindow.new(id: 1, parent: $0, adaptiveWeight: 2)
            TilingContainer.newVTiles(parent: $0, adaptiveWeight: 1).apply {
                assertEquals(TestWindow.new(id: 2, parent: $0, adaptiveWeight: 3).focusWindow(), true)
                TestWindow.new(id: 3, parent: $0)
            }
        }
        return workspace
    }

    private func readLayout(_ workspace: Workspace) async throws -> LayoutEnvelope {
        let result = await parseCommand("read-layout --workspace \(workspace.name)").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        let line = try #require(result.stdout.singleOrNil())
        #expect(!line.contains("\n"))
        return try JSONDecoder().decode(LayoutEnvelope.self, from: Data(line.utf8))
    }

    private func applyLayout(_ envelope: LayoutEnvelope, to workspace: Workspace) async -> CmdResult {
        let json = JSONEncoder.aeroSpaceDefault.encodeToString(envelope).orDie()
        return await parseCommand("apply-layout --stdin --workspace \(workspace.name)").cmdOrDie.run(.defaultEnv, CmdStdin(json))
    }

    private func with(_ envelope: LayoutEnvelope, root: LayoutSplit? = nil, token: String? = nil, serverInstance: String? = nil, workspace: String? = nil, version: Int? = nil) -> LayoutEnvelope {
        LayoutEnvelope(
            version: version ?? envelope.version,
            serverInstance: serverInstance ?? envelope.serverInstance,
            workspace: workspace ?? envelope.workspace,
            token: token ?? envelope.token,
            root: root ?? envelope.root,
        )
    }

    @Test func readOutputFedBackIsANoOp() async throws {
        let workspace = setUpThreeWindows()
        let before = snapshot(workspace)
        let root = workspace.rootTilingContainer
        let read = try await readLayout(workspace)
        assertEquals(read.root, h(w(1), v(w(2), w(3))).asSplit)
        assertEquals(read.workspace, workspace.name)
        assertEquals(read.serverInstance, serverInstanceId)

        let result = await applyLayout(read, to: workspace)
        assertEquals(result.exitCode.rawValue, 0)
        assertEquals(result.stderr, [])
        assertEquals(snapshot(workspace), before)
        #expect(workspace.rootTilingContainer === root, "identical tree must not rebind anything")
    }

    @Test func reorderedTreeAppliesWithEqualWeightsAndKeepsFocus() async throws {
        let workspace = setUpThreeWindows()
        let read = try await readLayout(workspace)
        let mostRecentBefore = workspace.mostRecentWindowRecursive?.windowId
        assertEquals(mostRecentBefore, 3) // Window 3 was bound after window 2 was focused
        let wanted = h(v(w(3), w(2)), w(1)).asSplit

        let result = await applyLayout(with(read, root: wanted), to: workspace)
        assertEquals(result.stderr, [])
        assertEquals(result.exitCode.rawValue, 0)
        assertEquals(LayoutSplit(workspace.rootTilingContainer), wanted)
        assertEquals(weights(workspace), ["root", "h=1.0", "v=1.0", "v=1.0", "h=1.0"])
        assertEquals(globalFocus.windowOrNil?.windowId, 2)
        assertEquals(workspace.mostRecentWindowRecursive?.windowId, mostRecentBefore)
        // The new token is what read-layout reports now, and resending the old request is rejected as stale
        assertEquals(try await readLayout(workspace).token, wanted.token)
        assertEquals(await applyLayout(with(read, root: wanted), to: workspace).exitCode.rawValue, failExitCode)
    }

    @Test func swappingWindowsInTheSameShapeKeepsWeights() async throws {
        let workspace = setUpThreeWindows()
        let read = try await readLayout(workspace)
        let before = weights(workspace)
        let wanted = h(w(3), v(w(2), w(1))).asSplit
        assertEquals(await applyLayout(with(read, root: wanted), to: workspace).exitCode.rawValue, 0)
        assertEquals(LayoutSplit(workspace.rootTilingContainer), wanted)
        assertEquals(weights(workspace), before)
    }

    @Test func mruInsideTheTreeIsReplayed() async throws {
        let workspace = setUpThreeWindows()
        assertEquals(Window.get(byId: 3)?.focusWindow(), true)
        assertEquals(Window.get(byId: 1)?.focusWindow(), true)
        // Recency now: 1, 3, 2
        let read = try await readLayout(workspace)
        assertEquals(await applyLayout(with(read, root: v(w(2), h(w(3), w(1))).asSplit), to: workspace).exitCode.rawValue, 0)
        let inner = workspace.rootTilingContainer.children[1]
        assertEquals((inner.mostRecentChild as? Window)?.windowId, 1)
        assertEquals((workspace.rootTilingContainer.mostRecentChild as? TilingContainer) === inner, true)
        assertEquals(workspace.mostRecentWindowRecursive?.windowId, 1)
    }

    @Test func mostRecentFloatingWindowStaysMostRecent() async throws {
        let workspace = setUpThreeWindows()
        assertEquals(TestWindow.new(id: 4, parent: workspace.floatingWindowsContainer).focusWindow(), true)
        let before = snapshot(workspace)
        assertEquals(before.mostRecentWindowId, 4)
        let read = try await readLayout(workspace)
        assertEquals(await applyLayout(with(read, root: h(w(3), w(2), w(1)).asSplit), to: workspace).exitCode.rawValue, 0)
        assertEquals(workspace.mostRecentWindowRecursive?.windowId, 4)
        assertEquals(globalFocus.windowOrNil?.windowId, 4)
        #expect(workspace.floatingWindowsContainer.children.map { ($0 as! Window).windowId } == [4])
    }

    @Test func hiddenWorkspaceDoesNotBecomeTheMonitorsMostRecent() async throws {
        let hidden = setUpThreeWindows()
        let visible = Workspace.getOrCreate(byName: "V")
        assertEquals(visible.focusWorkspace(), true)
        let container = try #require(visible.parent)
        let mruBefore = container.mostRecentChild
        let read = try await readLayout(hidden)
        assertEquals(await applyLayout(with(read, root: h(w(3), w(2), w(1)).asSplit), to: hidden).exitCode.rawValue, 0)
        assertEquals(LayoutSplit(hidden.rootTilingContainer), h(w(3), w(2), w(1)).asSplit)
        #expect(container.mostRecentChild === mruBefore)
        #expect(mainMonitorInfo.visibleWorkspace === visible)
        #expect(globalFocus.workspace === visible)
    }

    private func assertRejected(_ envelope: LayoutEnvelope, _ workspace: Workspace, _ expectedErr: String, sourceLocation: SourceLocation = #_sourceLocation) async {
        let before = snapshot(workspace)
        let root = workspace.rootTilingContainer
        let result = await applyLayout(envelope, to: workspace)
        assertEquals(result.exitCode.rawValue, failExitCode, sourceLocation: sourceLocation)
        assertEquals(result.stderr.count, 1, sourceLocation: sourceLocation)
        #expect(result.stderr.first?.contains(expectedErr) == true, "\(result.stderr)", sourceLocation: sourceLocation)
        assertEquals(snapshot(workspace), before, sourceLocation: sourceLocation)
        #expect(workspace.rootTilingContainer === root, sourceLocation: sourceLocation)
    }

    @Test func everyRejectionChangesNothing() async throws {
        let workspace = setUpThreeWindows()
        let read = try await readLayout(workspace)
        let reordered = h(w(3), w(2), w(1)).asSplit
        await assertRejected(with(read, root: reordered, version: 2), workspace, "Unsupported layout version 2")
        await assertRejected(with(read, root: reordered, serverInstance: "previous-server"), workspace, "another AeroSpace server instance")
        await assertRejected(with(read, root: reordered, workspace: "other"), workspace, "The layout is for workspace 'other'")
        await assertRejected(with(read, root: reordered, token: "0000000000000000"), workspace, "stale token")
        await assertRejected(with(read, root: h(w(1), w(2), w(3), w(3)).asSplit), workspace, "more than once in the layout: 3")
        await assertRejected(with(read, root: h(w(1), w(2), w(3), w(9)).asSplit), workspace, "not tiling windows of workspace 'W': 9")
        await assertRejected(with(read, root: h(w(1), w(2)).asSplit), workspace, "missing from the layout: 3")
        await assertRejected(with(read, root: h(w(1), w(2), w(3), v()).asSplit), workspace, "The layout is not canonical")

        let before = snapshot(workspace)
        let garbage = await parseCommand("apply-layout --stdin").cmdOrDie.run(.defaultEnv, CmdStdin("{"))
        assertEquals(garbage.exitCode.rawValue, failExitCode)
        #expect(garbage.stderr.first?.hasPrefix("Invalid layout JSON") == true)
        assertEquals(snapshot(workspace), before)
    }

    @Test func nonCanonicalTreesFollowTheNormalizationFlags() async throws {
        let workspace = setUpThreeWindows()
        let singleChild = h(v(w(1)), w(2), w(3)).asSplit
        let sameOrientation = h(w(1), h(w(2), w(3))).asSplit

        config.enableNormalizationFlattenContainers = true
        await assertRejected(with(try await readLayout(workspace), root: singleChild), workspace, "The layout is not canonical")
        config.enableNormalizationFlattenContainers = false
        config.enableNormalizationOppositeOrientationForNestedContainers = true
        await assertRejected(with(try await readLayout(workspace), root: sameOrientation), workspace, "The layout is not canonical")

        config.enableNormalizationOppositeOrientationForNestedContainers = false
        assertEquals(await applyLayout(with(try await readLayout(workspace), root: singleChild), to: workspace).exitCode.rawValue, 0)
        assertEquals(LayoutSplit(workspace.rootTilingContainer), singleChild)
    }

    @Test func treeWithAnInvisibleWindowIsRejected() async throws {
        let workspace = setUpThreeWindows()
        let read = try await readLayout(workspace)
        Window.get(byId: 3)?.lifeStatus = .invisible
        await assertRejected(with(read, root: h(w(3), w(2), w(1)).asSplit), workspace, "dead or invisible tiling windows")
    }

    @Test func serverRestartBetweenReadAndApplyIsRejected() async throws {
        let workspace = setUpThreeWindows()
        let read = try await readLayout(workspace)
        let original = serverInstanceId
        serverInstanceId = UUID().uuidString
        defer { serverInstanceId = original }
        await assertRejected(read, workspace, "another AeroSpace server instance")
    }

    @Test func floatingWindowsAreNotPartOfTheTree() async throws {
        let workspace = setUpThreeWindows()
        TestWindow.new(id: 4, parent: workspace.floatingWindowsContainer)
        let read = try await readLayout(workspace)
        assertEquals(read.root.windowIds, [1, 2, 3])
        await assertRejected(with(read, root: h(w(1), w(2), w(3), w(4)).asSplit), workspace, "not tiling windows of workspace 'W': 4")
    }

    @Test func stdinFlagIsMandatory() {
        testParseCommandFail("apply-layout", msg: "--stdin is mandatory. apply-layout reads the layout JSON from stdin", exitCode: 2)
    }
}
