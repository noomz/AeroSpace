@testable import AppBundle
import CoreGraphics
import Testing

@Suite
struct VirtualDisplayTest {
    @Test func parkingDisplayTouchesOnlyTheOutsideEdge() {
        let main = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let portrait = CGRect(x: 2560, y: -158, width: 1440, height: 2560)
        let left = CGRect(x: -1728, y: 352, width: 1728, height: 1117)
        #expect(VirtualDisplay.parkingOrigin(alongside: [portrait, main, left]) == CGPoint(x: 4000, y: 2401))
        #expect(VirtualDisplay.parkingOrigin(alongside: [main]) == CGPoint(x: 2560, y: 1439))
        #expect(VirtualDisplay.parkingOrigin(alongside: []) == nil)
    }

    @Test func testPrivateSpaceTakesPrecedenceOverVirtualDisplay() {
        assertEquals(HidingMethod.select(privateSpaceAvailable: true, virtualDisplayAvailable: true, requested: true), .privateSpace)
        assertEquals(HidingMethod.select(privateSpaceAvailable: true, virtualDisplayAvailable: false, requested: true), .privateSpace)
        assertEquals(HidingMethod.select(privateSpaceAvailable: false, virtualDisplayAvailable: true, requested: true), .virtualDisplay)
        assertEquals(HidingMethod.select(privateSpaceAvailable: false, virtualDisplayAvailable: false, requested: true), .corner)
        assertEquals(HidingMethod.select(privateSpaceAvailable: false, virtualDisplayAvailable: false, requested: false), .disabled)
    }

    @Test func testVirtualDisplayFilteringKeepsEveryOtherScreen() {
        #expect(VirtualDisplay.shouldManageScreen(displayId: 5, ownedDisplayIds: [8, 9]))
        #expect(VirtualDisplay.shouldManageScreen(displayId: nil, ownedDisplayIds: [8, 9]))
        #expect(!VirtualDisplay.shouldManageScreen(displayId: 8, ownedDisplayIds: [8, 9]))
        #expect(!VirtualDisplay.shouldManageScreen(displayId: 9, ownedDisplayIds: [8, 9]))
        #expect(VirtualDisplay.shouldManageScreen(displayId: 9, ownedDisplayIds: []))
    }

    @Test func testBackingScaleFactorMapsToAScaleThatAVirtualDisplayCanHave() {
        assertEquals([1, 2, 3].map { DisplayScale(backingScaleFactor: $0) }, [.x1, .x2, .x2])
    }
}
