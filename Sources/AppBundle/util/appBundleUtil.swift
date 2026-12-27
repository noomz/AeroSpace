import AppKit
import Common
import Foundation
import os

let signposter = OSSignposter(subsystem: aeroSpaceAppId, category: .pointsOfInterest)

let myPid = NSRunningApplication.current.processIdentifier
let lockScreenAppBundleId = "com.apple.loginwindow" // #lockscreen

@MainActor
func initTerminationHandler() {
    TerminationCoordinator.shared.flushSnapshotSync = {
        SnapshotCheckpointer.shared.flushSync()
    }
    TerminationCoordinator.shared.installHandlers()
    unsafe _terminationHandler = TerminationCoordinator.shared
}

@MainActor func restartApp() -> Never {
    let bundle = Bundle.main.bundleURL
    if bundle.pathExtension == "app" {
        // `open` merely activates the app if it's still running. Wait for this process to exit first
        let script = "while /bin/kill -0 \"$0\" 2> /dev/null; do /bin/sleep 0.1; done; exec /usr/bin/open \"$1\""
        _ = try? Process.run(URL(filePath: "/bin/sh"), arguments: ["-c", script, String(myPid), bundle.path])
    }
    quitApp()
}

@MainActor func quitApp() -> Never {
    terminationHandler?.beforeTermination(.cleanMenuQuit)
    NSApplication.shared.terminate(nil)
    die("Unreachable code")
}

extension String {
    func copyToClipboard() {
        let pasteboard = NSPasteboard.general
        pasteboard.declareTypes([.string], owner: nil)
        pasteboard.setString(self, forType: .string)
    }
}

func - (a: Point, b: Point) -> Point {
    Point(x: a.x - b.x, y: a.y - b.y)
}

func + (a: Point, b: Point) -> Point {
    Point(x: a.x + b.x, y: a.y + b.y)
}

extension Point {
    func distance(toOuterFrame rect: Rect) -> CGFloat {
        // Subtract 1 from maxX/maxY because the right/bottom bounds are
        // exclusive.
        let dx = max(rect.minX - x, 0, x - (rect.maxX - 1))
        let dy = max(rect.minY - y, 0, y - (rect.maxY - 1))
        return Point(x: dx, y: dy).vectorLength
    }

    func coerce(in rect: Rect) -> Point? {
        guard let xRange = rect.minX.until(incl: rect.maxX - 1) else { return nil }
        guard let yRange = rect.minY.until(incl: rect.maxY - 1) else { return nil }
        return Point(x: x.coerce(in: xRange), y: y.coerce(in: yRange))
    }

    func addingXOffset(_ offset: CGFloat) -> Point { Point(x: x + offset, y: y) }
    func addingYOffset(_ offset: CGFloat) -> Point { Point(x: x, y: y + offset) }
    func addingOffset(_ orientation: Orientation, _ offset: CGFloat) -> Point { orientation == .h ? addingXOffset(offset) : addingYOffset(offset) }

    func getProjection(_ orientation: Orientation) -> Double { orientation == .h ? x : y }

    var vectorLength: CGFloat { sqrt(x * x + y * y) }

    var monitorApproximation: MonitorInfo { globalUnsortedMonitorInfos.minByOrDie { distance(toOuterFrame: $0.rect) } }
}

extension CGFloat {
    func div(_ denominator: Int) -> CGFloat? {
        denominator == 0 ? nil : self / CGFloat(denominator)
    }

    func coerce(in range: ClosedRange<CGFloat>) -> CGFloat {
        switch true {
            case self > range.upperBound: range.upperBound
            case self < range.lowerBound: range.lowerBound
            default: self
        }
    }
}

#if DEBUG
    let isDebug = true
#else
    let isDebug = false
#endif
