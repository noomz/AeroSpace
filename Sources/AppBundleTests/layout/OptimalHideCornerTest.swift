@testable import AppBundle
import AppKit
import Testing

struct OptimalHideCornerTest {
    private let middle = Rect(topLeftX: 0, topLeftY: 0, width: 2560, height: 1440)

    @Test(arguments: [1469, 1440, 1369])
    func prefersLessOverlapToThePortraitDisplay(leftBottom: CGFloat) {
        let left = Rect(topLeftX: -1728, topLeftY: leftBottom - 1117, width: 1728, height: 1117)
        let right = Rect(topLeftX: 2560, topLeftY: -158, width: 1440, height: 2560)
        let hiding = CornerHiding(visibleRect: middle, otherMonitorRects: [right, left], inset: 1)

        #expect(hiding.needsWindowSize)
        #expect(hiding.position(for: CGSize(width: 900, height: 600)) == Point(x: -899, y: 1439))
    }

    @Test func avoidsDisplayWithinTitleBarHeight() {
        let left = Rect(topLeftX: -1728, topLeftY: 252, width: 1728, height: 1117)
        let right = Rect(topLeftX: 2560, topLeftY: 0, width: 1440, height: 1400)
        let hiding = CornerHiding(visibleRect: middle, otherMonitorRects: [left, right], inset: 1)

        #expect(hiding.needsWindowSize)
        #expect(hiding.position(for: CGSize(width: 900, height: 600)) == Point(x: -899, y: 1439))
    }

    @Test func windowWidthChangesWhichSideExposesLessArea() {
        let left = Rect(topLeftX: -100, topLeftY: 0, width: 100, height: 1800)
        let right = Rect(topLeftX: 2560, topLeftY: 0, width: 1440, height: 1440)
        let hiding = CornerHiding(visibleRect: middle, otherMonitorRects: [left, right], inset: 1)

        #expect(hiding.position(for: CGSize(width: 300, height: 500)) == Point(x: 2559, y: 1439))
        #expect(hiding.position(for: CGSize(width: 900, height: 500)) == Point(x: -899, y: 1439))
    }

    @Test func keepsRightCornerForTiesAndMissingSize() {
        let neighbor = Rect(topLeftX: 2560, topLeftY: 0, width: 1440, height: 1369)
        let hiding = CornerHiding(visibleRect: middle, otherMonitorRects: [neighbor], inset: 0)

        #expect(!hiding.needsWindowSize)
        #expect(hiding.position(for: CGSize(width: 900, height: 600)) == Point(x: 2560, y: 1440))
        #expect(hiding.position(for: nil) == Point(x: 2560, y: 1440))
    }
}
