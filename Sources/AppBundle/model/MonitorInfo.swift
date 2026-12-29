import AppKit
import Common

/// macOS draws every display at 1x or 2x, and a virtual display can't have another scale either
enum DisplayScale {
    case x1, x2

    init(backingScaleFactor: CGFloat) { self = backingScaleFactor > 1 ? .x2 : .x1 }
}

private struct MonitorInfoImpl {
    let monitorAppKitNsScreenScreensId: Int
    let displayId: CGDirectDisplayID?
    let name: String
    let rect: Rect
    let visibleRect: Rect
    let isMain: Bool
    let isBuiltIn: Bool
    let scale: DisplayScale
}

extension MonitorInfoImpl: MonitorInfo {
    var height: CGFloat { rect.height }
    var width: CGFloat { rect.width }
}

/// Use it instead of NSScreen because it can be mocked in tests
protocol MonitorInfo: AeroAny {
    /// The index in NSScreen.screens array. 1-based index
    var monitorAppKitNsScreenScreensId: Int { get }
    var displayId: CGDirectDisplayID? { get }
    var name: String { get }
    var rect: Rect { get }
    var visibleRect: Rect { get }
    var width: CGFloat { get }
    var height: CGFloat { get }
    var isMain: Bool { get }
    /// The laptop's own display
    var isBuiltIn: Bool { get }
    var scale: DisplayScale { get }
}

final class LazyMonitorInfo: MonitorInfo {
    private let screen: NSScreen
    let monitorAppKitNsScreenScreensId: Int
    let name: String
    let width: CGFloat
    let height: CGFloat
    let isMain: Bool
    private var _rect: Rect?
    private var _visibleRect: Rect?

    init(monitorAppKitNsScreenScreensId: Int, isMain: Bool, _ screen: NSScreen) {
        self.monitorAppKitNsScreenScreensId = monitorAppKitNsScreenScreensId
        self.name = screen.localizedName
        self.width = screen.frame.width // Don't call rect because it would cause recursion during mainMonitor init
        self.height = screen.frame.height // Don't call rect because it would cause recursion during mainMonitor init
        self.screen = screen
        self.isMain = isMain
    }

    var rect: Rect {
        _rect ?? screen.rect.also { _rect = $0 }
    }

    var visibleRect: Rect {
        _visibleRect ?? screen.visibleRect.also { _visibleRect = $0 }
    }

    var displayId: CGDirectDisplayID? { screen.displayId }
    var isBuiltIn: Bool { screen.isBuiltInDisplay }
    var scale: DisplayScale { screen.scale }
}

// Note to myself: Don't use NSScreen.main, it's garbage
// 1. The name is misleading, it's supposed to be called "focusedScreen"
// 2. It's inaccurate because NSScreen.main doesn't work correctly from NSWorkspace.didActivateApplicationNotification &
//    kAXFocusedWindowChangedNotification callbacks.
extension NSScreen {
    fileprivate func toMonitorInfo(monitorAppKitNsScreenScreensId: Int) -> MonitorInfo {
        MonitorInfoImpl(
            monitorAppKitNsScreenScreensId: monitorAppKitNsScreenScreensId,
            displayId: displayId,
            name: localizedName,
            rect: rect,
            visibleRect: visibleRect,
            isMain: isMainScreen,
            isBuiltIn: isBuiltInDisplay,
            scale: scale,
        )
    }

    fileprivate var isMainScreen: Bool {
        frame.minX == 0 && frame.minY == 0
    }

    var displayId: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    fileprivate var isBuiltInDisplay: Bool {
        displayId.map { CGDisplayIsBuiltin($0) != 0 } ?? false
    }

    fileprivate var scale: DisplayScale { DisplayScale(backingScaleFactor: backingScaleFactor) }

    /// The property is a replacement for Apple's crazy ``frame``
    ///
    /// - For ``MacWindow.topLeftCorner``, (0, 0) is main screen top left corner, and positive y-axis goes down.
    /// - For ``frame``, (0, 0) is main screen bottom left corner, and positive y-axis goes up (which is crazy).
    ///
    /// The property "normalizes" ``frame``
    fileprivate var rect: Rect { frame.withYAxisFlipped }

    /// Same as ``rect`` but for ``visibleFrame``
    var visibleRect: Rect { visibleFrame.withYAxisFlipped }
}

private let testMonitorInfoRect = Rect(topLeftX: 0, topLeftY: 0, width: 1920, height: 1080)
private let testMonitorInfo = MonitorInfoImpl(
    monitorAppKitNsScreenScreensId: 1,
    displayId: 1,
    name: "Test Monitor",
    rect: testMonitorInfoRect,
    visibleRect: testMonitorInfoRect,
    isMain: true,
    isBuiltIn: false,
    scale: .x2,
)

nonisolated(unsafe) var testMonitorInfos: [MonitorInfo]? = nil

var mainMonitorInfo: MonitorInfo {
    if isUnitTest {
        if let custom = unsafe testMonitorInfos, !custom.isEmpty {
            return custom.first(where: \.isMain) ?? custom[0]
        }
        return testMonitorInfo
    }
    let screens = managedScreens
    // Fallback: If main screen can't be found (e.g., during display reconfiguration),
    // return screens.first or testMonitor to avoid crash
    let screen = screens.singleOrNil(where: \.value.isMainScreen) ?? screens.first
    guard let screen else { return testMonitorInfo }
    return LazyMonitorInfo(monitorAppKitNsScreenScreensId: screen.index + 1, isMain: true, screen.value)
}

var globalUnsortedMonitorInfos: [MonitorInfo] {
    if isUnitTest {
        return unsafe testMonitorInfos ?? [testMonitorInfo]
    }
    return managedScreens.map { $0.value.toMonitorInfo(monitorAppKitNsScreenScreensId: $0.index + 1) }
}

private var managedScreens: [(index: Int, value: NSScreen)] {
    let screens = NSScreen.screens.withIndex
    let ownedIds = VirtualDisplay.activeScreenIds().values.toSet()
    return screens.filter { VirtualDisplay.shouldManageScreen(displayId: $0.value.displayId, ownedDisplayIds: ownedIds) }
}

var globalSortedMonitorInfos: [MonitorInfo] {
    globalUnsortedMonitorInfos.sortedBy([\.rect.minX, \.rect.minY])
}
