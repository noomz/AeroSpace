@testable import AppBundle
import Common
import Foundation
import Testing

@MainActor
@Suite(.serializedGlobally)
struct WorkspaceTemplateProjectionTest {
    init() {
        setUpWorkspacesForTests()
        workspaceTemplates = [:]
        resetClosedWindowsCache()
    }

    private func tree(_ workspace: Workspace) -> LayoutSplit { LayoutSplit(workspace.rootTilingContainer) }

    /// C has h[TextEdit | v(Finder | Safari)] with TextEdit (1) and Safari (3) already placed
    private func setUpC() async -> Workspace {
        let workspace = Workspace.getOrCreate(byName: "C")
        templateWindow(1, textEdit, on: workspace)
        templateWindow(3, safari, on: workspace)
        await setTemplate("C", threeAppTemplate)
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), w(3)).asSplit)
        return workspace
    }

    @Test func arrivalLandsInItsSlotBeforeTheFirstLayout() async throws {
        let workspace = await setUpC()
        // Normal placement binds the new window after the most recent one: h[1, 3, 2]
        // The fork's TestWindow ignores setAxFrame without a start rect
        let finderWindow = TestWindow.new(id: 2, parent: workspace.rootTilingContainer, rect: Rect(topLeftX: 0, topLeftY: 0, width: 1, height: 1), app: TestApp.other(finder))
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), v(w(2), w(3))).asSplit)
        try await workspace.layoutWorkspace()
        let rect = try #require(try await finderWindow.getAxRect(.cancellable))
        assertEquals(rect.topLeftX, 960) // the top of the right column, not a third column
        assertEquals(rect.topLeftY, 0)
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .applied)
    }

    @Test func departureReprojects() async {
        let workspace = await setUpC()
        templateWindow(2, finder, on: workspace)
        projectWorkspaceTemplates()
        Window.get(byId: 1)?.unbindFromParent()
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), v(w(2), w(3)).asSplit)
    }

    @Test func ruleMoveReprojectsBothWorkspaces() async {
        let c = await setUpC()
        let d = Workspace.getOrCreate(byName: "D")
        templateWindow(5, finder, on: d)
        await setTemplate("D", TemplateSplit(orientation: .v, layout: .tiles, children: [.slot(appBundleId: safari), .slot(appBundleId: finder)]))
        projectWorkspaceTemplates()
        // A rule moves Safari from C to D
        Window.get(byId: 3).orDie().bind(to: d.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: 0)
        projectWorkspaceTemplates()
        assertEquals(tree(c), h(w(1)).asSplit)
        assertEquals(tree(d), v(w(3), w(5)).asSplit)
    }

    @Test func floatingAndTilingAgainChangeTheWindows() async {
        let workspace = await setUpC()
        let finderWindow = templateWindow(2, finder, on: workspace)
        projectWorkspaceTemplates()
        finderWindow.bindAsFloatingWindow(to: workspace)
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), w(3)).asSplit)
        finderWindow.bind(to: workspace.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), v(w(2), w(3))).asSplit)
    }

    @Test func manualRearrangementIsKeptUntilTheWindowsChange() async {
        let workspace = await setUpC()
        swapWindows(mruDominant: Window.get(byId: 1).orDie(), Window.get(byId: 3).orDie())
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(3), w(1)).asSplit)
        templateWindow(2, finder, on: workspace)
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), v(w(2), w(3))).asSplit)
    }

    @Test func arrivalWhileAWindowIsInvisibleIsProjectedOnceAllAreVisible() async {
        let workspace = await setUpC()
        Window.get(byId: 3).orDie().lifeStatus = .invisible
        templateWindow(2, finder, on: workspace)
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), w(3), w(2)).asSplit)
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .inactive(.invisibleWindow(3)))
        Window.get(byId: 3).orDie().lifeStatus = .alive
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), v(w(2), w(3))).asSplit)
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .applied)
    }

    /// The lock screen makes every window invisible. A window that closes meanwhile leaves its split with one child,
    /// and the first pass after unlock projects the windows that are left
    @Test func departureWhileWindowsAreInvisibleIsProjectedOnceAllAreVisible() async {
        let workspace = await setUpC()
        templateWindow(2, finder, on: workspace)
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), v(w(2), w(3))).asSplit)
        Window.get(byId: 1).orDie().lifeStatus = .invisible
        Window.get(byId: 3).orDie().lifeStatus = .invisible
        Window.get(byId: 2).orDie().unbindFromParent()
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), v(w(3))).asSplit)
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .inactive(.invisibleWindow(1)))
        Window.get(byId: 1).orDie().lifeStatus = .alive
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), v(w(3))).asSplit, additionalMsg: "one window is still invisible")
        Window.get(byId: 3).orDie().lifeStatus = .alive
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), w(3)).asSplit)
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .applied)
    }

    @Test func templateSetWhileInactiveAppliesOnceActive() async {
        let workspace = Workspace.getOrCreate(byName: "C")
        templateWindow(3, safari, on: workspace).lifeStatus = .invisible
        templateWindow(1, textEdit, on: workspace)
        await setTemplate("C", threeAppTemplate)
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(3), w(1)).asSplit)
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .inactive(.invisibleWindow(3)))
        await setTemplate("C", threeAppTemplate, generation: 2) // a re-push while inactive
        projectWorkspaceTemplates()
        Window.get(byId: 3).orDie().lifeStatus = .alive
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), w(3)).asSplit)
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .applied)
    }

    @Test func aRejectedCommitIsReportedUntilTheWindowsChange() async {
        let workspace = await setUpC()
        workspaceTemplates["C"]?.lastOutcome = .inactive(.commitRejected("rejected"))
        projectWorkspaceTemplates()
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .inactive(.commitRejected("rejected")))
        templateWindow(2, finder, on: workspace)
        projectWorkspaceTemplates()
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .applied)
    }

    @Test func invisibleWindowAloneDoesNotUndoAManualLayout() async {
        let workspace = await setUpC()
        swapWindows(mruDominant: Window.get(byId: 1).orDie(), Window.get(byId: 3).orDie())
        Window.get(byId: 3).orDie().lifeStatus = .invisible
        projectWorkspaceTemplates()
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .inactive(.invisibleWindow(3)), additionalMsg: "the outcome follows each pass")
        Window.get(byId: 3).orDie().lifeStatus = .alive
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(3), w(1)).asSplit)
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .unchanged)
    }

    @Test func heldWorkspaceIsSkippedThenProjectedAfterItsRulesSettle() async {
        let workspace = await setUpC()
        let ruled = templateWindow(2, finder, on: workspace)
        await withRulesPending(ruled) {
            projectWorkspaceTemplates()
            assertEquals(tree(workspace), h(w(1), w(3), w(2)).asSplit)
            assertEquals(workspaceTemplates["C"]?.lastOutcome, .inactive(.rulesPending))
        }
        projectWorkspaceTemplates() // the settle refresh
        assertEquals(tree(workspace), h(w(1), v(w(2), w(3))).asSplit)
    }

    @Test func hiddenWorkspaceIsProjectedToo() async {
        let workspace = await setUpC()
        assertFalse(workspace.isVisible)
        templateWindow(2, finder, on: workspace)
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), v(w(2), w(3))).asSplit)
    }

    @Test func aCommandAfterAnArrivalIsNotReverted() async {
        let workspace = await setUpC()
        let finderWindow = templateWindow(2, finder, on: workspace)
        projectWorkspaceTemplates() // the session start, before the command
        assertTrue(finderWindow.focusWindow())
        assertEquals(await runCmd("move left").exitCode.rawValue, 0)
        let moved = tree(workspace)
        #expect(moved != h(w(1), v(w(2), w(3))).asSplit)
        projectWorkspaceTemplates() // the layout after the command
        assertEquals(tree(workspace), moved)
    }

    @Test func eachCommandOfAListActsOnTheTemplateTree() async {
        let workspace = await setUpC()
        let finderWindow = templateWindow(2, finder, on: workspace)
        finderWindow.bindAsFloatingWindow(to: workspace)
        projectWorkspaceTemplates() // the session start, before the list
        assertTrue(finderWindow.focusWindow())
        // One session runs the whole list, as for a binding's commands
        assertEquals(await runCmd("layout tiling; move left").exitCode.rawValue, 0)
        let moved = tree(workspace)
        #expect(moved != h(w(1), v(w(2), w(3))).asSplit)
        projectWorkspaceTemplates() // the layout after the list
        assertEquals(tree(workspace), moved)
    }

    @Test func storingATemplateAppliesItAtTheNextLayout() async {
        let workspace = Workspace.getOrCreate(byName: "C")
        templateWindow(1, safari, on: workspace)
        templateWindow(2, textEdit, on: workspace)
        projectWorkspaceTemplates() // the session start: no template yet
        assertEquals(await setTemplate("C", threeAppTemplate).exitCode.rawValue, 0) // parsed and run as the server does
        projectWorkspaceTemplates() // the layout that ends the command's session
        assertEquals(tree(workspace), h(w(2), w(1)).asSplit)
        let changed = TemplateSplit(orientation: .v, layout: .tiles, children: [.slot(appBundleId: safari), .slot(appBundleId: textEdit)])
        assertEquals(await setTemplate("C", changed, generation: 2).exitCode.rawValue, 0)
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), v(w(1), w(2)).asSplit)
    }

    /// The fork restores the cache only after a lock since caching
    private func lockScreen() {
        onScreenLocked()
        cacheClosedWindowIfNeeded()
        onScreenUnlocked()
    }

    /// Lock: every window dies, the first death caches the world. Unlock: each returning window restores it
    private func lockAndUnlock(_ windows: [Window], returnTo focused: Workspace) async throws {
        lockScreen()
        for window in windows { window.unbindFromParent() }
        projectWorkspaceTemplates()
        for window in windows {
            window.bind(to: focused.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST) // as a new window
            assertTrue(try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: window) { id in windows.first { $0.windowId == id } })
            projectWorkspaceTemplates()
        }
    }

    @Test func restoreWinsAndKeepsAManualLayout() async throws {
        let workspace = await setUpC()
        let focused = globalFocus.workspace
        swapWindows(mruDominant: Window.get(byId: 1).orDie(), Window.get(byId: 3).orDie())
        try await lockAndUnlock([Window.get(byId: 1).orDie(), Window.get(byId: 3).orDie()], returnTo: focused)
        assertEquals(tree(workspace), h(w(3), w(1)).asSplit)
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(3), w(1)).asSplit)
    }

    /// Close a window, the departure reshapes the tree, lock, unlock: the projection doesn't reset the closed windows cache,
    /// so the unlock restores the tree cached when the window closed, and the template keeps it
    @Test func closeThenLockRestoresTheTreeFromTheClose() async throws {
        let workspace = await setUpC()
        let focused = globalFocus.workspace
        templateWindow(2, finder, on: workspace)
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), v(w(2), w(3))).asSplit)

        cacheClosedWindowIfNeeded() // Safari closes
        Window.get(byId: 3).orDie().unbindFromParent()
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), w(2)).asSplit)

        try await lockAndUnlock([Window.get(byId: 1).orDie(), Window.get(byId: 2).orDie()], returnTo: focused)
        assertEquals(tree(workspace), h(w(1), v(w(2))).asSplit)
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), v(w(2))).asSplit)
    }

    @Test func restoreAdoptsOnlyTheWindowsItPutBack() async throws {
        let workspace = await setUpC()
        let focused = globalFocus.workspace
        let returning = [Window.get(byId: 1).orDie(), Window.get(byId: 3).orDie()]
        swapWindows(mruDominant: returning[0], returning[1])
        lockScreen()
        for window in returning { window.unbindFromParent() }
        templateWindow(2, finder, on: workspace) // opens before the unlock, and no layout runs in between
        for window in returning {
            window.bind(to: focused.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
            assertTrue(try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: window) { id in returning.first { $0.windowId == id } })
        }
        assertEquals(workspaceTemplates["C"]?.membership, [1, 3])
        projectWorkspaceTemplates()
        assertEquals(tree(workspace), h(w(1), v(w(2), w(3))).asSplit)
    }

    @Test func restoreIsNotReportedAsAProjection() async throws {
        let workspace = await setUpC()
        let focused = globalFocus.workspace
        templateWindow(2, finder, on: workspace)
        projectWorkspaceTemplates()
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .applied)
        let ids: [OpaqueWindowId] = [1, 2, 3]
        let returning = ids.map { Window.get(byId: $0).orDie() }
        lockScreen()
        for window in returning { window.unbindFromParent() }
        for window in returning {
            window.bind(to: focused.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
            assertTrue(try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: window) { id in returning.first { $0.windowId == id } })
        }
        assertEquals(workspaceTemplates["C"]?.lastOutcome, .unchanged)
    }

    @Test func aWorkspaceTheRestoreDidNotRebuildStillProjectsItsArrival() async throws {
        _ = await setUpC()
        let focused = globalFocus.workspace
        lockScreen()
        let d = Workspace.getOrCreate(byName: "D")
        templateWindow(5, finder, on: d)
        await setTemplate("D", TemplateSplit(orientation: .v, layout: .tiles, children: [.slot(appBundleId: safari), .slot(appBundleId: finder)]))
        projectWorkspaceTemplates()
        templateWindow(6, safari, on: d) // arrives, and the restore below runs before the next layout
        let returning = Window.get(byId: 1).orDie()
        returning.bind(to: focused.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        assertTrue(try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: returning) { Window.get(byId: $0) })
        projectWorkspaceTemplates()
        assertEquals(tree(d), v(w(6), w(5)).asSplit)
    }

    @Test func arrivalIsCanonicalUnderEveryNormalizationFlag() async {
        let template = TemplateSplit(orientation: .h, layout: .tiles, children: [
            .slot(appBundleId: textEdit),
            .split(TemplateSplit(orientation: .h, layout: .accordion, children: [.slot(appBundleId: finder), .slot(appBundleId: safari)])),
        ])
        for flatten in [false, true] {
            for opposite in [false, true] {
                setUpWorkspacesForTests()
                workspaceTemplates = [:]
                config.enableNormalizationFlattenContainers = flatten
                config.enableNormalizationOppositeOrientationForNestedContainers = opposite
                let workspace = Workspace.getOrCreate(byName: "C")
                templateWindow(1, textEdit, on: workspace)
                await setTemplate("C", template)
                projectWorkspaceTemplates()
                templateWindow(2, finder, on: workspace)
                templateWindow(3, safari, on: workspace)
                projectWorkspaceTemplates()
                let inner = LayoutSplit(orientation: opposite ? .v : .h, layout: .accordion, children: [.window(2), .window(3)])
                assertEquals(tree(workspace), LayoutSplit(orientation: .h, layout: .tiles, children: [.window(1), .split(inner)]))
                workspace.normalizeContainers()
                assertEquals(tree(workspace).description, "h_tiles[1,\(opposite ? "v" : "h")_accordion[2,3]]", additionalMsg: "flatten: \(flatten)")
                projectWorkspaceTemplates()
                assertEquals(workspaceTemplates["C"]?.lastOutcome, .applied, additionalMsg: "normalization must not trigger a reprojection")
            }
        }
    }
}

/// Every path that sets the frame of a tiling window goes through `layoutWorkspaces` in refresh.swift, which projects
/// templates before it unhides or lays out anything. If a new caller shows up here, check that it can't draw a window that
/// arrived since the last projection, then update the expected sets
@Suite
struct WorkspaceTemplateDrawPathTest {
    private func callers(of pattern: String) throws -> [String: Int] {
        let regex = try Regex(pattern)
        let root = projectRoot.appending(path: "Sources/AppBundle")
        var result: [String: Int] = [:]
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }
        for file in files where file.pathExtension == "swift" {
            let count = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                .count { line in !line.contains("func ") && line.contains(regex) }
            if count > 0 { result[file.lastPathComponent] = count }
        }
        return result
    }

    @Test func onlyLayoutWorkspacesDrawsTilingWindows() throws {
        // The disabled branch of layoutWorkspaces (AeroSpace turned off: no management)
        assertEquals(try callers(of: #"(^|[^A-Za-z])layoutWorkspace\(\)"#), ["refresh.swift": 1])
        // The whole-workspace layout and the rules barrier
        assertEquals(try callers(of: #"(^|[^A-Za-z])layoutWorkspace\([^)]"#), ["layoutRecursive.swift": 2, "MacWindow.swift": 1])
        assertEquals(try callers(of: #"layoutWorkspaceUnlessRulesPending\("#), ["refresh.swift": 2])
        // Heavy session (optimistic pre-layout and the final layout) and light session
        assertEquals(try callers(of: #"(^|[^A-Za-z])layoutWorkspaces\("#), ["refresh.swift": 3])
        // layoutRecursive stays private to its file, so nothing else can lay out a subtree
        let layoutFile = try String(contentsOf: projectRoot.appending(path: "Sources/AppBundle/layout/layoutRecursive.swift"), encoding: .utf8)
        #expect(layoutFile.contains("fileprivate func layoutRecursive("))
        // Tiling frames: layoutRecursive. Others: floating (unhideFromCorner, private Space monitor move, Window size restore),
        // corner hiding
        assertEquals(try callers(of: #"(^|[^A-Za-z])setAxFrame\("#), ["layoutRecursive.swift": 3, "MacWindow.swift": 4, "Window.swift": 1])
    }

    @Test func sessionsProjectBeforeTheCommandRuns() throws {
        let source = try String(contentsOf: projectRoot.appending(path: "Sources/AppBundle/layout/refresh.swift"), encoding: .utf8)
        let lightStart = try #require(source.range(of: "func runLightSession"))
        let light = String(source[lightStart.upperBound...])
        let heavy = String(source[..<lightStart.lowerBound])
        let refreshModel = try #require(light.range(of: "await refreshModel_nonCancellable()"))
        let lightProject = try #require(light.range(of: "projectWorkspaceTemplates()"))
        let body = try #require(light.range(of: "try await body()"))
        #expect(refreshModel.lowerBound < lightProject.lowerBound)
        #expect(lightProject.lowerBound < body.lowerBound)
        let registration = try #require(heavy.range(of: "try await refresh()"))
        let heavyProject = try #require(heavy.range(of: "projectWorkspaceTemplates()"))
        let layout = try #require(heavy.range(of: "if shouldLayoutWorkspaces { try await layoutWorkspaces() }"))
        #expect(registration.lowerBound < heavyProject.lowerBound)
        #expect(heavyProject.lowerBound < layout.lowerBound)
    }

    @Test func layoutWorkspacesProjectsBeforeItDraws() throws {
        let source = try String(contentsOf: projectRoot.appending(path: "Sources/AppBundle/layout/refresh.swift"), encoding: .utf8)
        let body = try #require(source.range(of: "private func layoutWorkspaces(").map { String(source[$0.upperBound...]) })
        // The fork projects above judgeExclusiveTilingBeforeDraw, so the exclusive tiling judgment sees the template tree
        let project = try #require(body.range(of: "projectWorkspaceTemplates()"))
        let judge = try #require(body.range(of: "await judgeExclusiveTilingBeforeDraw()"))
        let enabled = try #require(body.range(of: "        return\n    }\n").map { String(body[$0.upperBound...]) })
        let recheck = try #require(enabled.range(of: "projectWorkspaceTemplateIfWindowsChanged(workspace)"))
        let unhide = try #require(enabled.range(of: "try await unhide(workspace.allLeafWindowsRecursive"))
        let layout = try #require(enabled.range(of: "layoutWorkspaceUnlessRulesPending(.tiling)"))
        #expect(project.lowerBound < judge.lowerBound)
        #expect(recheck.lowerBound < unhide.lowerBound)
        #expect(unhide.lowerBound < layout.lowerBound)
        #expect(!body[..<project.lowerBound].contains("await"), "nothing may suspend before the projection")
    }

    @Test func focusedWindowIsRaisedBeforeWaitingForSlowApps() throws {
        let source = try String(contentsOf: projectRoot.appending(path: "Sources/AppBundle/layout/refresh.swift"), encoding: .utf8)
        let body = try #require(source.range(of: "private func layoutWorkspaces(").map { String(source[$0.upperBound...]) })
        let enabled = try #require(body.range(of: "        return\n    }\n").map { String(body[$0.upperBound...]) })
        let tiling = try #require(enabled.range(of: "layoutWorkspaceUnlessRulesPending(.tiling)"))
        let raise = try #require(enabled.range(of: "syncFocusToMacOs()"))
        let floating = try #require(enabled.range(of: "layoutWorkspaceUnlessRulesPending(.floating)"))
        let park = try #require(enabled.range(of: "window.park("))
        #expect(tiling.lowerBound < raise.lowerBound)
        #expect(raise.lowerBound < floating.lowerBound)
        #expect(raise.lowerBound < park.lowerBound)
    }
}
