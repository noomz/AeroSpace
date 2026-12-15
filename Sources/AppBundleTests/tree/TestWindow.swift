@testable import AppBundle
import AppKit
import Common

final class TestWindow: Window, CustomStringConvertible {
    private var _rect: Rect?
    var isMacosFullscreenForTest = false
    var isMacosMinimizedForTest = false
    var nativeWindowIdForTest: UInt32? = nil
    var restoredParkedProportionalPosition: Point? = nil
    var isParkedForTest = false
    var parkedUnhiddenGeometryForTest: (lastUnhiddenFrame: Rect, sourceMonitorRect: Rect)? = nil

    @MainActor
    private init(_ id: OpaqueWindowId, _ app: TestApp, _ parent: NonLeafTreeNodeObject, _ adaptiveWeight: CGFloat, _ rect: Rect?) {
        _rect = rect
        super.init(id: id, app, lastFloatingSize: nil, parent: parent, adaptiveWeight: adaptiveWeight, index: INDEX_BIND_LAST)
    }

    @discardableResult
    @MainActor
    static func new(id: OpaqueWindowId, parent: NonLeafTreeNodeObject, adaptiveWeight: CGFloat = 1, rect: Rect? = nil, app: TestApp = .shared) -> TestWindow {
        let wi = TestWindow(id, app, parent, adaptiveWeight, rect)
        TestApp.shared._windows.append(wi)
        return wi
    }

    nonisolated var description: String { "TestWindow(\(windowId))" }

    @MainActor
    override func nativeFocus() {
        appForTests = TestApp.shared
        TestApp.shared.focusedWindow = self
    }

    override func closeAxWindow() {
        unbindFromParent()
    }

    override func getTitle(_ cm: CancellationMode) async throws -> String { description }

    @MainActor override func getAxRect(_ cm: CancellationMode) async throws -> Rect? { // todo change to not Optional
        _rect
    }

    @MainActor override func getAxSize(_ cm: CancellationMode) async throws -> CGSize? {
        _rect.map { CGSize(width: $0.width, height: $0.height) }
    }

    override func setAxFrame(_ topLeft: Point?, _ size: CGSize?) {
        guard let frame = _rect else { return }
        _rect = Rect(
            topLeftX: topLeft?.x ?? frame.topLeftX,
            topLeftY: topLeft?.y ?? frame.topLeftY,
            width: size?.width ?? frame.width,
            height: size?.height ?? frame.height,
        )
    }

    override var savedWindowKey: SavedWindowKey? {
        let nativeId = nativeWindowIdForTest ?? UInt32(exactly: windowId.rawId)
        return nativeId.map { SavedWindowKey(nativeWindowId: $0, pid: app.pid, appBundleId: app.rawAppBundleId) }
    }

    @MainActor
    override var parkedUnhiddenGeometry: (lastUnhiddenFrame: Rect, sourceMonitorRect: Rect)? {
        parkedUnhiddenGeometryForTest
    }

    @MainActor
    override func applyRestoredParkedPosition(proportional: Point) {
        restoredParkedProportionalPosition = proportional
        isParkedForTest = true
    }

    override func isMacosFullscreen(_ cm: CancellationMode) async throws -> Bool { isMacosFullscreenForTest }
    override func isMacosMinimized(_ cm: CancellationMode) async throws -> Bool { isMacosMinimizedForTest }
}

extension OpaqueWindowId: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: UInt64) { self.init(value) }
}
