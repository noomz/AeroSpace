@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct InitialFloatingPositionTest {
    init() { setUpWorkspacesForTests() }

    @Test(arguments: [
        ("'top-left'", Point(x: -1000, y: 50)),
        ("'top-right'", Point(x: -200, y: 50)),
        ("'bottom-left'", Point(x: -1000, y: 650)),
        ("'bottom-right'", Point(x: -200, y: 650)),
        ("'center'", Point(x: -600, y: 350)),
        ("[25, 75]", Point(x: -800, y: 500)),
    ])
    func testPositionsOnOffsetMonitor(value: String, expected: Point) {
        let parsed = parseConfig("default-floating-window-position = \(value)")
        assertEquals(parsed.strErrors, [])
        let bounds = Rect(topLeftX: -1000, topLeftY: 50, width: 1000, height: 800)
        let origin = parsed.config.defaultFloatingWindowPosition.origin(for: CGSize(width: 200, height: 200), in: bounds)
        assertEquals(origin, expected)
    }

    @Test(arguments: ["'middle'", "[-1, 50]", "[50, 101]", "[25]", "[25, 50, 75]", "['25', 75]", "true"])
    func testRejectsInvalidPosition(value: String) {
        let parsed = parseConfig("default-floating-window-position = \(value)")
        assertEquals(parsed.errors.count, 1)
        assertTrue(parsed.strErrors.first?.contains("default-floating-window-position") == true)
    }

    @Test func testOversizedWindowUsesTopEdgeOnOversizedAxis() {
        let bounds = Rect(topLeftX: 100, topLeftY: 30, width: 800, height: 600)
        let position = FloatingWindowPosition.percent(x: 100, y: 100)
        assertEquals(position.origin(for: CGSize(width: 200, height: 700), in: bounds), Point(x: 700, y: 30))
    }

    @Test func testFirstExplicitFloatUsesRestoredSizeAndDoesNotReapply() async throws {
        let workspace = globalFocus.workspace
        let bounds = workspace.workspaceMonitorInfo.safeAreaRect
        let tiled = Rect(topLeftX: bounds.minX, topLeftY: bounds.minY, width: 400, height: 300)
        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, rect: tiled)
        let floatingSize = CGSize(width: 200, height: 100)
        window.lastFloatingSize = floatingSize
        config.defaultFloatingWindowPosition = .percent(x: 100, y: 100)

        let float = parseCommand("layout floating --window-id 1").cmdOrDie
        let tile = parseCommand("layout tiling --window-id 1").cmdOrDie
        let result = await float.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        try await workspace.layoutWorkspace()
        let first = try await window.getAxRect(.nonCancellable)
        assertEquals(first, Rect(topLeftX: bounds.maxX - 200, topLeftY: bounds.maxY - 100, width: 200, height: 100))

        let moved = Point(x: bounds.minX + 20, y: bounds.minY + 30)
        window.setAxFrame(moved, nil)
        try await workspace.layoutWorkspace()
        let afterDrag = try await window.getAxRect(.nonCancellable)
        assertEquals(afterDrag?.topLeftCorner, moved)

        await tile.run(.defaultEnv, .emptyStdin)
        try await workspace.layoutWorkspace()
        await float.run(.defaultEnv, .emptyStdin)
        try await workspace.layoutWorkspace()
        let floatedAgain = try await window.getAxRect(.nonCancellable)
        assertEquals(floatedAgain?.topLeftCorner, bounds.topLeftCorner)
        assertEquals(floatedAgain?.size, floatingSize)
    }

    @Test func testTilingLayoutLeavesFloatingWindowsForLater() async throws {
        let workspace = globalFocus.workspace
        let bounds = workspace.workspaceMonitorInfo.safeAreaRect
        config.defaultFloatingWindowPosition = .percent(x: 50, y: 50)
        let frame = Rect(topLeftX: bounds.minX, topLeftY: bounds.minY, width: 200, height: 100)
        let floating = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: frame)
        let tile = TestWindow.new(id: 2, parent: workspace.rootTilingContainer, rect: frame)

        try await workspace.layoutWorkspace(.tiling)
        let tileFrame = try await tile.getAxRect(.nonCancellable)
        let floatingBefore = try await floating.getAxRect(.nonCancellable)
        #expect(tileFrame != frame)
        assertEquals(floatingBefore, frame)

        try await workspace.layoutWorkspace(.floating)
        let floatingAfter = try await floating.getAxRect(.nonCancellable)
        let tileAfter = try await tile.getAxRect(.nonCancellable)
        assertEquals(floatingAfter?.topLeftCorner, Point(x: bounds.center.x - 100, y: bounds.center.y - 50))
        assertEquals(tileAfter, tileFrame)
    }

    @Test func testNewFloatingWindowCentersWithoutResizing() async throws {
        let workspace = globalFocus.workspace
        let bounds = workspace.workspaceMonitorInfo.safeAreaRect
        config.defaultFloatingWindowPosition = .percent(x: 50, y: 50)
        let frame = Rect(topLeftX: bounds.minX, topLeftY: bounds.minY, width: 200, height: 100)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: frame)
        try await workspace.layoutWorkspace()
        let actual = try await window.getAxRect(.nonCancellable)
        assertEquals(actual, Rect(topLeftX: bounds.center.x - 100, topLeftY: bounds.center.y - 50, width: 200, height: 100))
    }

    @Test(arguments: [("'center'", 0), ("'cascade'", 28)])
    func testOnlyCascadeOffsetsNewFloatsInTheSamePass(value: String, offset: Int) async throws {
        let workspace = globalFocus.workspace
        let bounds = workspace.workspaceMonitorInfo.safeAreaRect
        let parsed = parseConfig("default-floating-window-position = \(value)")
        assertEquals(parsed.errors, [])
        config.defaultFloatingWindowPosition = parsed.config.defaultFloatingWindowPosition
        let frame = Rect(topLeftX: bounds.minX, topLeftY: bounds.minY, width: 200, height: 100)
        let first = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: frame)
        let second = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, rect: frame)
        try await workspace.layoutWorkspace()

        let center = Point(x: bounds.center.x - 100, y: bounds.center.y - 50)
        let step = Point(x: CGFloat(offset), y: CGFloat(offset))
        let firstFrame = try await first.getAxRect(.nonCancellable)
        let secondFrame = try await second.getAxRect(.nonCancellable)
        assertEquals(firstFrame?.topLeftCorner, center)
        assertEquals(secondFrame?.topLeftCorner, center + step)

        let third = TestWindow.new(id: 3, parent: workspace.rootTilingContainer, rect: frame)
        let result = await parseCommand("layout floating --window-id 3").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        try await workspace.layoutWorkspace()
        let firstAfter = try await first.getAxRect(.nonCancellable)
        let secondAfter = try await second.getAxRect(.nonCancellable)
        let thirdFrame = try await third.getAxRect(.nonCancellable)
        assertEquals(firstAfter, firstFrame)
        assertEquals(secondAfter, secondFrame)
        assertEquals(thirdFrame?.topLeftCorner, center + step + step)
        assertEquals(thirdFrame?.size, frame.size)
    }

    @Test func testCrowdedCascadeUsesAvailableRoomWithoutLeavingBounds() {
        let bounds = Rect(topLeftX: -100, topLeftY: 30, width: 100, height: 100)
        let first = Rect(topLeftX: -95, topLeftY: 35, width: 90, height: 90)
        let next = FloatingWindowPosition.cascade.origin(for: first.size, in: bounds, avoiding: [first])
        assertEquals(next, Point(x: -90, y: 40))
    }

    @Test func testReloadDoesNotRepositionExistingFloatingWindow() async throws {
        let workspace = globalFocus.workspace
        let origin = workspace.workspaceMonitorInfo.safeAreaRect.topLeftCorner
        let frame = Rect(topLeftX: origin.x + 20, topLeftY: origin.y + 30, width: 200, height: 100)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: frame)
        try await workspace.layoutWorkspace()
        let beforeReload = try await window.getAxRect(.nonCancellable)
        assertEquals(beforeReload, frame)

        config.defaultFloatingWindowPosition = .percent(x: 50, y: 50)
        try await workspace.layoutWorkspace()
        let afterReload = try await window.getAxRect(.nonCancellable)
        assertEquals(afterReload, frame)
    }
}
