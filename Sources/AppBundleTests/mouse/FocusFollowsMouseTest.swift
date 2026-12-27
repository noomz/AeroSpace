@testable import AppBundle
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct FocusFollowsMouseTest {
    init() { setUpWorkspacesForTests() }

    @Test func testSmallFloatingInsideBiggerTiled() async throws {
        let workspace = Workspace.getOrCreate(byName: "a")
        let bigTiled = TestWindow.new(
            id: 1,
            parent: workspace.rootTilingContainer,
            rect: Rect(topLeftX: 0, topLeftY: 0, width: 1000, height: 800),
        )
        let smallFloating = TestWindow.new(
            id: 2,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: 200, topLeftY: 200, width: 300, height: 200),
        )
        let hoverPoint = Point(x: 50, y: 50)

        let ignored = try await shouldFocusOnHover(
            target: bigTiled,
            focused: smallFloating,
            at: hoverPoint,
            settings: FocusFollowsMouse().with(\.ignoreEnclosingWindow, true),
        )
        assertEquals(ignored, false)

        let allowed = try await shouldFocusOnHover(
            target: bigTiled,
            focused: smallFloating,
            at: hoverPoint,
            settings: FocusFollowsMouse().with(\.ignoreEnclosingWindow, false),
        )
        assertEquals(allowed, true)
    }

    @Test func testSmallFloatingFlushWithCornerAndEdgeOfBiggerTiled() async throws {
        let workspace = Workspace.getOrCreate(byName: "a")
        let bigTiled = TestWindow.new(
            id: 1,
            parent: workspace.rootTilingContainer,
            rect: Rect(topLeftX: 100, topLeftY: 100, width: 800, height: 600),
        )
        let topLeftFlush = TestWindow.new(
            id: 2,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: 100, topLeftY: 100, width: 300, height: 200),
        )
        let bottomRightFlush = TestWindow.new(
            id: 3,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: 600, topLeftY: 500, width: 300, height: 200),
        )

        assertEquals(
            try await shouldFocusOnHover(
                target: bigTiled,
                focused: topLeftFlush,
                at: Point(x: 800, y: 600),
                settings: FocusFollowsMouse(),
            ),
            false,
        )
        assertEquals(
            try await shouldFocusOnHover(
                target: bigTiled,
                focused: bottomRightFlush,
                at: Point(x: 150, y: 150),
                settings: FocusFollowsMouse(),
            ),
            false,
        )
    }

    @Test func testSmallFloatingInsideBiggerFloating() async throws {
        let workspace = Workspace.getOrCreate(byName: "a")
        let bigFloating = TestWindow.new(
            id: 1,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: 0, topLeftY: 0, width: 1000, height: 800),
        )
        let smallFloating = TestWindow.new(
            id: 2,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: 200, topLeftY: 200, width: 300, height: 200),
        )

        assertEquals(
            try await shouldFocusOnHover(
                target: bigFloating,
                focused: smallFloating,
                at: Point(x: 50, y: 50),
                settings: FocusFollowsMouse(),
            ),
            false,
        )
    }

    @Test func testSmallTiledInsideBiggerFloating() async throws {
        let workspace = Workspace.getOrCreate(byName: "a")
        let bigFloating = TestWindow.new(
            id: 1,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: 0, topLeftY: 0, width: 1000, height: 800),
        )
        let smallTiled = TestWindow.new(
            id: 2,
            parent: workspace.rootTilingContainer,
            rect: Rect(topLeftX: 200, topLeftY: 200, width: 300, height: 200),
        )

        assertEquals(
            try await shouldFocusOnHover(
                target: bigFloating,
                focused: smallTiled,
                at: Point(x: 50, y: 50),
                settings: FocusFollowsMouse(),
            ),
            false,
        )
    }

    @Test func testSmallFloatingProtrudingWithinToleranceIsIgnored() async throws {
        let workspace = Workspace.getOrCreate(byName: "a")
        let bigTiled = TestWindow.new(
            id: 1,
            parent: workspace.rootTilingContainer,
            rect: Rect(topLeftX: 100, topLeftY: 100, width: 800, height: 600),
        )
        let protrudingFloating = TestWindow.new(
            id: 2,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: 96, topLeftY: 200, width: 300, height: 501),
        )

        assertEquals(
            try await shouldFocusOnHover(
                target: bigTiled,
                focused: protrudingFloating,
                at: Point(x: 700, y: 150),
                settings: FocusFollowsMouse(),
            ),
            false,
        )
    }

    @Test func testSmallFloatingProtrudingPastToleranceAllowsFocus() async throws {
        let workspace = Workspace.getOrCreate(byName: "a")
        let bigTiled = TestWindow.new(
            id: 1,
            parent: workspace.rootTilingContainer,
            rect: Rect(topLeftX: 100, topLeftY: 100, width: 800, height: 600),
        )
        let protrudingFloating = TestWindow.new(
            id: 2,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: 95, topLeftY: 200, width: 300, height: 200),
        )

        assertEquals(
            try await shouldFocusOnHover(
                target: bigTiled,
                focused: protrudingFloating,
                at: Point(x: 700, y: 500),
                settings: FocusFollowsMouse(),
            ),
            true,
        )
    }

    @Test func testPartOutsideSafeAreaDoesNotCount() async throws {
        let workspace = Workspace.getOrCreate(byName: "a")
        let safeArea = workspace.workspaceMonitorInfo.safeAreaRect
        let bigTiled = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, rect: safeArea)
        let hangingOffBottomRight = TestWindow.new(
            id: 2,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: safeArea.maxX - 300, topLeftY: safeArea.maxY - 200, width: 500, height: 400),
        )
        let smallerTiled = TestWindow.new(
            id: 4,
            parent: workspace.rootTilingContainer,
            rect: Rect(topLeftX: safeArea.minX, topLeftY: safeArea.minY, width: safeArea.width - 100, height: safeArea.height),
        )

        assertEquals(
            try await shouldFocusOnHover(
                target: bigTiled,
                focused: hangingOffBottomRight,
                at: Point(x: safeArea.minX + 50, y: safeArea.minY + 50),
                settings: FocusFollowsMouse(),
            ),
            false,
        )
        // Inside the safe area it still sticks out 100 points past the smaller target's right edge
        assertEquals(
            try await shouldFocusOnHover(
                target: smallerTiled,
                focused: hangingOffBottomRight,
                at: Point(x: safeArea.minX + 50, y: safeArea.minY + 50),
                settings: FocusFollowsMouse(),
            ),
            true,
        )
    }

    @Test func testDisjointSideBySideWindowsAllowFocus() async throws {
        let workspace = Workspace.getOrCreate(byName: "a")
        let leftTiled = TestWindow.new(
            id: 1,
            parent: workspace.rootTilingContainer,
            rect: Rect(topLeftX: 0, topLeftY: 0, width: 500, height: 800),
        )
        let rightFloating = TestWindow.new(
            id: 2,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: 600, topLeftY: 100, width: 300, height: 200),
        )

        assertEquals(
            try await shouldFocusOnHover(
                target: leftTiled,
                focused: rightFloating,
                at: Point(x: 100, y: 100),
                settings: FocusFollowsMouse(),
            ),
            true,
        )
    }

    @Test func testMovingFromBiggerFocusedToSmallerFloatingInsideAllowsFocus() async throws {
        let workspace = Workspace.getOrCreate(byName: "a")
        let bigTiled = TestWindow.new(
            id: 1,
            parent: workspace.rootTilingContainer,
            rect: Rect(topLeftX: 0, topLeftY: 0, width: 1000, height: 800),
        )
        let smallFloating = TestWindow.new(
            id: 2,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: 200, topLeftY: 200, width: 300, height: 200),
        )

        assertEquals(
            try await shouldFocusOnHover(
                target: smallFloating,
                focused: bigTiled,
                at: Point(x: 300, y: 300),
                settings: FocusFollowsMouse(),
            ),
            true,
        )
    }

    @Test func testSameWindowAllowsFocus() async throws {
        let workspace = Workspace.getOrCreate(byName: "a")
        let window = TestWindow.new(
            id: 1,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: 100, topLeftY: 100, width: 300, height: 200),
        )

        assertEquals(
            try await shouldFocusOnHover(
                target: window,
                focused: window,
                at: Point(x: 200, y: 200),
                settings: FocusFollowsMouse(),
            ),
            true,
        )
    }

    @Test func testOverlappingTiledWindowsAllowFocus() async throws {
        let workspace = Workspace.getOrCreate(byName: "a")
        workspace.rootTilingContainer.layout = .accordion
        let outerTiled = TestWindow.new(
            id: 1,
            parent: workspace.rootTilingContainer,
            rect: Rect(topLeftX: 0, topLeftY: 0, width: 1000, height: 800),
        )
        let middleTiled = TestWindow.new(
            id: 2,
            parent: workspace.rootTilingContainer,
            rect: Rect(topLeftX: 30, topLeftY: 0, width: 940, height: 800),
        )

        assertEquals(
            try await shouldFocusOnHover(
                target: outerTiled,
                focused: middleTiled,
                at: Point(x: 10, y: 400),
                settings: FocusFollowsMouse(),
            ),
            true,
        )
    }

    @Test func testTargetDrawnOnTopOfFocusedAllowsFocus() async throws {
        let workspace = Workspace.getOrCreate(byName: "a")
        let bigTiled = TestWindow.new(
            id: 1,
            parent: workspace.rootTilingContainer,
            rect: Rect(topLeftX: 0, topLeftY: 0, width: 1000, height: 800),
        )
        let smallFloating = TestWindow.new(
            id: 2,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: 200, topLeftY: 200, width: 300, height: 200),
        )

        assertEquals(
            try await shouldFocusOnHover(
                target: bigTiled,
                focused: smallFloating,
                at: Point(x: 250, y: 250),
                settings: FocusFollowsMouse(),
            ),
            true,
        )
    }

    @Test func testDifferentWorkspacesAllowFocus() async throws {
        let workspaceA = Workspace.getOrCreate(byName: "a")
        let workspaceB = Workspace.getOrCreate(byName: "b")
        let bigTiled = TestWindow.new(
            id: 1,
            parent: workspaceA.rootTilingContainer,
            rect: Rect(topLeftX: 0, topLeftY: 0, width: 1000, height: 800),
        )
        let smallFloating = TestWindow.new(
            id: 2,
            parent: workspaceB.floatingWindowsContainer,
            rect: Rect(topLeftX: 200, topLeftY: 200, width: 300, height: 200),
        )

        assertEquals(
            try await shouldFocusOnHover(
                target: bigTiled,
                focused: smallFloating,
                at: Point(x: 50, y: 50),
                settings: FocusFollowsMouse(),
            ),
            true,
        )
    }

    @Test func testNilAndZeroSizedRectsAllowFocus() async throws {
        let workspace = Workspace.getOrCreate(byName: "a")
        let bigRect = Rect(topLeftX: 0, topLeftY: 0, width: 1000, height: 800)
        let bigTiled = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, rect: bigRect)
        let nilTarget = TestWindow.new(id: 2, parent: workspace.rootTilingContainer, rect: nil)
        let validFloating = TestWindow.new(
            id: 3,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: 200, topLeftY: 200, width: 300, height: 200),
        )
        let nilFocused = TestWindow.new(id: 4, parent: workspace.floatingWindowsContainer, rect: nil)
        let zeroWidthFocused = TestWindow.new(
            id: 5,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: 200, topLeftY: 200, width: 0, height: 200),
        )
        let zeroHeightFocused = TestWindow.new(
            id: 6,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: 200, topLeftY: 200, width: 300, height: 0),
        )

        assertEquals(
            try await shouldFocusOnHover(target: bigTiled, focused: nilFocused, at: Point(x: 50, y: 50), settings: FocusFollowsMouse()),
            true,
        )
        assertEquals(
            try await shouldFocusOnHover(
                target: nilTarget,
                focused: validFloating,
                at: Point(x: 50, y: 50),
                settings: FocusFollowsMouse().with(\.edgeInset, 40),
            ),
            true,
        )
        assertEquals(
            try await shouldFocusOnHover(target: bigTiled, focused: zeroWidthFocused, at: Point(x: 50, y: 50), settings: FocusFollowsMouse()),
            true,
        )
        assertEquals(
            try await shouldFocusOnHover(target: bigTiled, focused: zeroHeightFocused, at: Point(x: 50, y: 50), settings: FocusFollowsMouse()),
            true,
        )
    }

    @Test func testEnclosingCheckCombinedWithEdgeInset() async throws {
        let workspace = Workspace.getOrCreate(byName: "a")
        let bigTiled = TestWindow.new(
            id: 1,
            parent: workspace.rootTilingContainer,
            rect: Rect(topLeftX: 100, topLeftY: 100, width: 800, height: 600),
        )
        let protrudingFloating = TestWindow.new(
            id: 2,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: 50, topLeftY: 200, width: 300, height: 200),
        )
        let settings = FocusFollowsMouse()
            .with(\.ignoreEnclosingWindow, true)
            .with(\.edgeInset, 40)

        assertEquals(
            try await shouldFocusOnHover(
                target: bigTiled,
                focused: protrudingFloating,
                at: Point(x: 110, y: 110),
                settings: settings,
            ),
            false,
        )

        assertEquals(
            try await shouldFocusOnHover(
                target: bigTiled,
                focused: protrudingFloating,
                at: Point(x: 500, y: 400),
                settings: settings,
            ),
            true,
        )
    }

    @Test func testFloatingCoverPercentStillBlocksAroundCoveringWindow() async throws {
        let workspace = Workspace.getOrCreate(byName: "a")
        let visible = workspace.workspaceMonitorInfo.visibleRect
        let targetTiled = TestWindow.new(
            id: 1,
            parent: workspace.rootTilingContainer,
            rect: visible,
        )
        let coveringFloating = TestWindow.new(
            id: 2,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(
                topLeftX: visible.minX + 10,
                topLeftY: visible.minY + 10,
                width: visible.width * 0.9,
                height: visible.height * 0.9,
            ),
        )
        let settings = FocusFollowsMouse()
            .with(\.ignoreEnclosingWindow, false)
            .with(\.floatingCoverPercent, 85)

        assertEquals(
            try await shouldFocusOnHover(
                target: targetTiled,
                focused: coveringFloating,
                at: Point(x: visible.minX + 2, y: visible.minY + 2),
                settings: settings,
            ),
            false,
        )
        assertEquals(
            try await shouldFocusOnHover(
                target: targetTiled,
                focused: coveringFloating,
                at: Point(x: visible.minX + 50, y: visible.minY + 50),
                settings: settings,
            ),
            true,
        )
    }
}
