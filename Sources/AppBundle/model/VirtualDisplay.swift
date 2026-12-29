import AppKit
import Common
import os
import PrivateApi

/// Displays that nobody sees, to park hidden windows on. There is one for each scale that the monitors use, because an app
/// redraws, and can resize its window, when the window moves to a display with another scale
@MainActor
enum VirtualDisplay {
    private enum State {
        case idle
        case waiting(monitors: [CGDirectDisplayID: CGRect], DispatchTime)
        case active(monitors: Set<CGDirectDisplayID>)
        case unavailable
    }

    private static var state: State = .idle
    /// Windows can go to a display only after it is placed. Until then macOS can have it next to any monitor
    private static var placedScales: Set<DisplayScale> = []
    nonisolated private static let screenIds = OSAllocatedUnfairLock(initialState: [DisplayScale: CGDirectDisplayID]())

    nonisolated static func activeScreenIds() -> [DisplayScale: CGDirectDisplayID] {
        screenIds.withLock { $0 }.filter { isParkingDisplay($0.value) }
    }

    nonisolated static func shouldManageScreen(displayId: UInt32?, ownedDisplayIds: Set<UInt32>) -> Bool {
        displayId.map { !ownedDisplayIds.contains($0) } ?? true
    }

    static func parkingRects() -> [DisplayScale: Rect] {
        let screens = NSScreen.screens
        return activeScreenIds()
            .filter { placedScales.contains($0.key) }
            .compactMapValues { id in screens.first { $0.displayId == id }?.visibleRect }
    }

    /// Never removes the display of a scale that is no longer in use. macOS keeps display settings per set of displays, so
    /// adding a display can change the scale of a monitor, and removing it can change the scale back
    static func startIfNeeded(monitors: [MonitorInfo]) {
        guard !isUnitTest, !serverArgs.isReadOnly else { return }
        switch state {
            case .idle, .active: break
            case .waiting, .unavailable: return
        }
        let missing = monitors.map(\.scale).toSet().subtracting(activeScreenIds().keys)
        let ids = monitors.compactMap(\.displayId).toSet()
        guard !missing.isEmpty, !ids.isEmpty, ids.count == monitors.count else { return }
        let bounds = Dictionary(uniqueKeysWithValues: ids.map { ($0, CGDisplayBounds($0)) })
        for scale in missing {
            let id = startOwnedVirtualDisplay(scale == .x2)
            guard id != 0 else { return fail() }
            screenIds.withLock { $0[scale] = id }
        }
        state = .waiting(monitors: bounds, .now() + .seconds(2))
    }

    static func update(monitors: [MonitorInfo]) -> [DisplayScale: Rect] {
        let rects = parkingRects()
        let monitorIds = monitors.compactMap(\.displayId).toSet()
        switch state {
            case .idle, .unavailable: break
            case let .waiting(bounds, deadline):
                // WindowServer can assign an ID before CGConfigureDisplayOrigin accepts it.
                let ids = activeScreenIds()
                let online = NSScreen.screens.compactMap(\.displayId).toSet()
                if ids.isEmpty || !ids.values.allSatisfy(online.contains) {
                    if DispatchTime.now() >= deadline { fail() }
                } else if monitorIds == bounds.keys.toSet(), place(ids, alongside: bounds) {
                    placedScales = ids.keys.toSet()
                    state = .active(monitors: monitorIds)
                } else {
                    fail()
                }
            case .active:
                if rects.keys.toSet() != placedScales || !isClear(rects, of: monitors) { fail() }
        }
        return if case .unavailable = state { [:] } else { rects }
    }

    /// True if the monitors changed so that the parking displays must start over
    static func isOutdated(monitors: [MonitorInfo]) -> Bool {
        let monitorIds = monitors.compactMap(\.displayId).toSet()
        return switch state {
            case .idle, .unavailable: false
            case .waiting(let bounds, _): monitorIds != bounds.keys.toSet()
            case .active(let startedFor): monitorIds != startedFor && !isClear(parkingRects(), of: monitors)
        }
    }

    private static func isClear(_ rects: [DisplayScale: Rect], of monitors: [MonitorInfo]) -> Bool {
        rects.values.allSatisfy { rect in monitors.allSatisfy { $0.rect.maxX <= rect.minX } }
    }

    static func releaseForLayout() async throws {
        if case .idle = state { return }
        let ids = activeScreenIds().values.toSet()
        stop()
        let deadline = DispatchTime.now() + .milliseconds(250)
        while DispatchTime.now() < deadline, NSScreen.screens.contains(where: { $0.displayId.map(ids.contains) == true }) {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    static func stop() {
        stopOwnedVirtualDisplays()
        screenIds.withLock { $0 = [:] }
        placedScales = []
        state = .idle
    }

    private static func fail() {
        stop()
        state = .unavailable
        eprint("Virtual display unavailable. Using screen corners.")
    }

    nonisolated static func parkingOrigin(alongside displays: [CGRect]) -> CGPoint? {
        guard let rightmost = displays.max(by: { $0.maxX < $1.maxX }) else { return nil }
        // macOS requires displays to touch. Leave one point of shared edge for the pointer.
        return CGPoint(x: rightmost.maxX, y: rightmost.maxY - 1)
    }

    private static func place(_ ids: [DisplayScale: CGDirectDisplayID], alongside displays: [CGDirectDisplayID: CGRect]) -> Bool {
        var bounds = displays
        // A display that is already placed goes first, so it stays where it is and its windows don't move
        for (_, id) in ids.sorted(by: { placedScales.contains($0.key) && !placedScales.contains($1.key) }) {
            guard let origin = parkingOrigin(alongside: Array(bounds.values)) else { return false }
            bounds[id] = CGRect(origin: origin, size: CGDisplayBounds(id).size)
        }
        var config: CGDisplayConfigRef?
        guard unsafe CGBeginDisplayConfiguration(&config) == .success, let config = unsafe config else { return false }
        for (display, rect) in bounds {
            guard unsafe CGConfigureDisplayOrigin(config, display, Int32(rect.minX), Int32(rect.minY)) == .success else {
                unsafe CGCancelDisplayConfiguration(config)
                return false
            }
        }
        return unsafe CGCompleteDisplayConfiguration(config, .forAppOnly) == .success
    }
}
