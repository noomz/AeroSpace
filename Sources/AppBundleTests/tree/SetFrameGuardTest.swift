@testable import AppBundle
import Common
import CoreGraphics
import Testing

@Suite
struct SetFrameGuardTest {
    private enum Op: Equatable {
        case getTopLeft
        case getSize
        case getTopLeftAndSize
        case setTopLeft(Point)
        case setSize(CGSize)
        case getEnhancedUI
        case setEnhancedUI(Bool)
    }

    private final class MockAxBoundary: AxFrameWindowIO, AxAppAnimationIO {
        var topLeft: Point?
        var size: CGSize?
        var enhancedUI: Bool
        var ops: [Op] = []

        init(topLeft: Point?, size: CGSize?, enhancedUI: Bool = true) {
            self.topLeft = topLeft
            self.size = size
            self.enhancedUI = enhancedUI
        }

        func getTopLeftCorner() -> Point? {
            ops.append(.getTopLeft)
            return topLeft
        }

        func getSize() -> CGSize? {
            ops.append(.getSize)
            return size
        }

        func getTopLeftAndSize() -> (Point?, CGSize?) {
            ops.append(.getTopLeftAndSize)
            return (topLeft, size)
        }

        func setTopLeftCorner(_ point: Point) {
            ops.append(.setTopLeft(point))
            topLeft = point
        }

        func setSize(_ size: CGSize) {
            ops.append(.setSize(size))
            self.size = size
        }

        func isEnhancedUserInterfaceEnabled() -> Bool {
            ops.append(.getEnhancedUI)
            return enhancedUI
        }

        func setEnhancedUserInterface(_ enabled: Bool) {
            ops.append(.setEnhancedUI(enabled))
            enhancedUI = enabled
        }
    }

    @Test func satisfiedPositionAndSizePerformsZeroWrites() throws {
        let ax = MockAxBoundary(topLeft: Point(x: 100.4, y: 200.6), size: CGSize(width: 800.2, height: 600.8), enhancedUI: true)
        try setFrame(app: ax, window: ax, Point(x: 100, y: 201), CGSize(width: 800, height: 601), RunLoopJob(.cancellable))
        assertEquals(ax.ops, [.getTopLeftAndSize])
        assertTrue(ax.enhancedUI)
    }

    @Test func satisfiedPositionOnlyPerformsZeroWrites() throws {
        let ax = MockAxBoundary(topLeft: Point(x: 50.9, y: 60.0), size: CGSize(width: 400, height: 300), enhancedUI: true)
        try setFrame(app: ax, window: ax, Point(x: 50, y: 60), nil, RunLoopJob(.cancellable))
        assertEquals(ax.ops, [.getTopLeft])
    }

    @Test func satisfiedSizeOnlyPerformsZeroWrites() throws {
        let ax = MockAxBoundary(topLeft: Point(x: 50, y: 60), size: CGSize(width: 400.5, height: 300.5), enhancedUI: true)
        try setFrame(app: ax, window: ax, nil, CGSize(width: 400, height: 300), RunLoopJob(.cancellable))
        assertEquals(ax.ops, [.getSize])
    }

    @Test func nilFramePerformsZeroReadsAndZeroWrites() throws {
        let ax = MockAxBoundary(topLeft: nil, size: nil, enhancedUI: true)
        try setFrame(app: ax, window: ax, nil, nil, RunLoopJob(.cancellable))
        assertEquals(ax.ops, [])
    }

    @Test func unsatisfiedFrameDisablesAnimationsAndWritesSizePosSize() throws {
        let targetPos = Point(x: 101, y: 200)
        let targetSize = CGSize(width: 800, height: 600)
        let ax = MockAxBoundary(topLeft: Point(x: 100, y: 200), size: targetSize, enhancedUI: true)
        try setFrame(app: ax, window: ax, targetPos, targetSize, RunLoopJob(.cancellable))
        assertEquals(ax.ops, [
            .getTopLeftAndSize,
            .getEnhancedUI,
            .setEnhancedUI(false),
            .setSize(targetSize),
            .setTopLeft(targetPos),
            .setSize(targetSize),
            .setEnhancedUI(true),
        ])
        assertTrue(ax.enhancedUI)
    }

    @Test func unsatisfiedPositionOnlyDoesNotWriteSize() throws {
        let targetPos = Point(x: 120, y: 80)
        let ax = MockAxBoundary(topLeft: Point(x: 0, y: 0), size: CGSize(width: 500, height: 400), enhancedUI: false)
        try setFrame(app: ax, window: ax, targetPos, nil, RunLoopJob(.cancellable))
        assertEquals(ax.ops, [
            .getTopLeft,
            .getEnhancedUI,
            .setTopLeft(targetPos),
        ])
    }

    @Test func unsatisfiedSizeOnlyWritesSizeOnce() throws {
        let targetSize = CGSize(width: 900, height: 700)
        let ax = MockAxBoundary(topLeft: Point(x: 10, y: 20), size: CGSize(width: 500, height: 400), enhancedUI: true)
        try setFrame(app: ax, window: ax, nil, targetSize, RunLoopJob(.cancellable))
        assertEquals(ax.ops, [
            .getSize,
            .getEnhancedUI,
            .setEnhancedUI(false),
            .setSize(targetSize),
            .setEnhancedUI(true),
        ])
    }

    @Test func unreadableCurrentFrameIsNotSatisfiedAndWrites() throws {
        let targetPos = Point(x: 10, y: 20)
        let targetSize = CGSize(width: 500, height: 400)
        let ax = MockAxBoundary(topLeft: nil, size: nil, enhancedUI: true)
        try setFrame(app: ax, window: ax, targetPos, targetSize, RunLoopJob(.cancellable))
        assertEquals(ax.ops, [
            .getTopLeftAndSize,
            .getEnhancedUI,
            .setEnhancedUI(false),
            .setSize(targetSize),
            .setTopLeft(targetPos),
            .setSize(targetSize),
            .setEnhancedUI(true),
        ])
    }

    @Test func cancelledJobBeforeSetFramePerformsZeroAxCalls() {
        let ax = MockAxBoundary(topLeft: Point(x: 0, y: 0), size: CGSize(width: 100, height: 100), enhancedUI: true)
        #expect(throws: CancellationError.self) {
            try setFrame(app: ax, window: ax, Point(x: 500, y: 500), CGSize(width: 800, height: 600), .cancelled)
        }
        assertEquals(ax.ops, [])
    }
}
