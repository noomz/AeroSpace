import AppKit
import Common
import os
import PrivateApi

@MainActor
enum VirtualDisplay {
    private enum State {
        case idle
        case waiting([CGDirectDisplayID: CGRect], DispatchTime)
        case active
        case unavailable
    }

    private static var state: State = .idle
    nonisolated private static let screenId = OSAllocatedUnfairLock(initialState: CGDirectDisplayID?.none)

    nonisolated static func activeScreenId() -> CGDirectDisplayID? {
        guard let id = screenId.withLock({ $0 }), isParkingDisplay(id) else { return nil }
        return id
    }

    nonisolated static func shouldManageScreen(displayId: UInt32?, ownedDisplayId: UInt32?) -> Bool {
        guard let ownedDisplayId else { return true }
        return displayId != ownedDisplayId
    }

    static func parkingRect() -> Rect? {
        guard case .active = state, let id = activeScreenId(),
              let screen = NSScreen.screens.first(where: { $0.displayId == id })
        else { return nil }
        return screen.visibleRect
    }

    static func startIfNeeded(monitors: [MonitorInfo]) {
        guard case .idle = state, !isUnitTest, !serverArgs.isReadOnly else { return }
        let ids = Set(monitors.compactMap(\.displayId))
        guard !ids.isEmpty, ids.count == monitors.count else { return }
        let original = Dictionary(uniqueKeysWithValues: ids.map { ($0, CGDisplayBounds($0)) })
        let id = startOwnedVirtualDisplay()
        guard id != 0 else {
            _ = fail()
            return
        }
        screenId.withLock { $0 = id }
        state = .waiting(original, .now() + .seconds(2))
    }

    static func update(monitors: [MonitorInfo]) -> Rect? {
        switch state {
            case .idle, .unavailable:
                return nil
            case let .waiting(original, deadline):
                // WindowServer can assign an ID before CGConfigureDisplayOrigin accepts it.
                guard let id = activeScreenId(), NSScreen.screens.contains(where: { $0.displayId == id }) else {
                    return DispatchTime.now() < deadline ? nil : fail()
                }
                guard Set(monitors.compactMap(\.displayId)) == Set(original.keys),
                      place(id, alongside: original)
                else { return fail() }
                state = .active
                return nil
            case .active:
                guard let rect = parkingRect(),
                      monitors.allSatisfy({ $0.rect.maxX <= rect.minX })
                else { return fail() }
                return rect
        }
    }

    static func releaseForLayout() async throws {
        if case .idle = state { return }
        let id = activeScreenId()
        stop()
        guard let id else { return }
        let deadline = DispatchTime.now() + .milliseconds(250)
        while DispatchTime.now() < deadline, NSScreen.screens.contains(where: { $0.displayId == id }) {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    static func stop() {
        if screenId.withLock({ $0 }) != nil {
            stopOwnedVirtualDisplay()
            screenId.withLock { $0 = nil }
        }
        state = .idle
    }

    private static func fail() -> Rect? {
        stop()
        state = .unavailable
        eprint("Virtual display unavailable. Using screen corners.")
        return nil
    }

    nonisolated static func parkingOrigin(alongside displays: [CGRect]) -> CGPoint? {
        guard let rightmost = displays.max(by: { $0.maxX < $1.maxX }) else { return nil }
        // macOS requires displays to touch. Leave one point of shared edge for the pointer.
        return CGPoint(x: rightmost.maxX, y: rightmost.maxY - 1)
    }

    private static func place(_ id: CGDirectDisplayID, alongside displays: [CGDirectDisplayID: CGRect]) -> Bool {
        var config: CGDisplayConfigRef?
        guard let origin = parkingOrigin(alongside: Array(displays.values)),
              unsafe CGBeginDisplayConfiguration(&config) == .success, let config = unsafe config
        else { return false }
        var origins = displays.mapValues(\.origin)
        origins[id] = origin
        for (display, point) in origins {
            guard unsafe CGConfigureDisplayOrigin(config, display, Int32(point.x), Int32(point.y)) == .success else {
                unsafe CGCancelDisplayConfiguration(config)
                return false
            }
        }
        return unsafe CGCompleteDisplayConfiguration(config, .forAppOnly) == .success
    }
}
