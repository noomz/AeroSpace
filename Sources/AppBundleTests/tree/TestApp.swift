@testable import AppBundle
import Common

final class TestApp: AbstractApp {
    let pid: Int32
    let rawAppBundleId: String?
    let name: String?
    let execPath: String? = nil
    let bundlePath: String? = nil
    @MainActor
    static let shared = TestApp()

    private init() {
        self.pid = 0
        self.rawAppBundleId = "bobko.AeroSpace.test-app"
        self.name = rawAppBundleId
    }

    @MainActor private static var otherApps: [String: TestApp] = [:]

    private init(pid: Int32, bundleId: String) {
        self.pid = pid
        self.rawAppBundleId = bundleId
        self.name = bundleId
    }

    /// Another app, for tests that tell apps apart by bundle id. Focus stays tracked by `shared`
    @MainActor static func other(_ bundleId: String) -> TestApp {
        if let existing = otherApps[bundleId] { return existing }
        let app = TestApp(pid: Int32(1000 + otherApps.count), bundleId: bundleId)
        otherApps[bundleId] = app
        return app
    }

    var _windows: [Window] = []
    var windows: [Window] {
        get { _windows }
        set {
            if let focusedWindow {
                check(newValue.contains(focusedWindow))
            }
            _windows = newValue
        }
    }

    private var _focusedWindow: Window? = nil
    var focusedWindow: Window? {
        get { _focusedWindow }
        set {
            if let window = newValue {
                check(windows.contains(window))
            }
            _focusedWindow = newValue
        }
    }
    @MainActor func getFocusedWindow(_ cm: CancellationMode) -> Window? { _focusedWindow }
}
