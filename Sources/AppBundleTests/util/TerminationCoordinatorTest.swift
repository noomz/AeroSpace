@testable import AppBundle
import AppKit
import Common
import CoreGraphics
import Darwin
import Foundation
import os
import Testing

@Suite
@MainActor
struct TerminationCoordinatorTest {
    private struct MockMonitorInfo: MonitorInfo {
        let monitorAppKitNsScreenScreensId: Int
        let displayId: CGDirectDisplayID?
        let name: String
        let rect: Rect
        let visibleRect: Rect
        let isMain: Bool
        let isBuiltIn: Bool

        var width: CGFloat { rect.width }
        var height: CGFloat { rect.height }
    }

    private struct AxWrite: Equatable {
        let windowId: OpaqueWindowId
        let topLeft: Point?
        let size: CGSize?
    }

    private static let mainMonitor = MockMonitorInfo(
        monitorAppKitNsScreenScreensId: 1,
        displayId: 1,
        name: "Main",
        rect: Rect(topLeftX: 0, topLeftY: 0, width: 1920, height: 1080),
        visibleRect: Rect(topLeftX: 0, topLeftY: 25, width: 1920, height: 1055),
        isMain: true,
        isBuiltIn: false,
    )

    private static let rightMonitor = MockMonitorInfo(
        monitorAppKitNsScreenScreensId: 2,
        displayId: 2,
        name: "Right",
        rect: Rect(topLeftX: 1920, topLeftY: 0, width: 1440, height: 900),
        visibleRect: Rect(topLeftX: 1920, topLeftY: 32, width: 1440, height: 868),
        isMain: false,
        isBuiltIn: true,
    )

    private static let leftMonitor = MockMonitorInfo(
        monitorAppKitNsScreenScreensId: 3,
        displayId: 3,
        name: "Left",
        rect: Rect(topLeftX: -1440, topLeftY: 200, width: 1440, height: 900),
        visibleRect: Rect(topLeftX: -1440, topLeftY: 225, width: 1440, height: 875),
        isMain: false,
        isBuiltIn: false,
    )

    // MARK: - V68: Non-destructive filtering & position-only restore

    @Test func onlyParkedStandardNonStickyWindowsGetPositionOnlyRestore() {
        var writes: [AxWrite] = []
        var rectReads: [OpaqueWindowId] = []

        func candidate(
            id: UInt64,
            isParked: Bool,
            isSticky: Bool = false,
            layoutReason: LayoutReason = .standard,
            savedProp: Point? = nil,
            lastFloatingSize: CGSize? = CGSize(width: 600, height: 400),
            monitor: MonitorInfo? = Self.rightMonitor,
        ) -> TerminationWindowCandidate {
            let wid = OpaqueWindowId(id)
            return TerminationWindowCandidate(
                windowId: wid,
                isParked: isParked,
                isSticky: isSticky,
                layoutReason: layoutReason,
                savedProportionalPosition: savedProp,
                lastFloatingSize: lastFloatingSize,
                monitor: monitor,
                getAxRectForTermination: { _ in
                    rectReads.append(wid)
                    return nil
                },
                setAxFrameForTermination: { topLeft, size, _ in
                    writes.append(AxWrite(windowId: wid, topLeft: topLeft, size: size))
                    return true
                },
            )
        }

        let windows: [TerminationWindowCandidate] = [
            // Visible tiled/floating window: untouched
            candidate(id: 1, isParked: false),
            // PrivateSpace-restored window: untouched
            candidate(id: 2, isParked: false),
            // Window with saved floating position from entering macOS native state (not parked in corner): untouched
            candidate(id: 3, isParked: false, savedProp: Point(x: 0.2, y: 0.2)),
            // Sticky window: untouched
            candidate(id: 4, isParked: true, isSticky: true, savedProp: Point(x: 0.1, y: 0.1)),
            // macOS native fullscreen / minimized / hidden app: untouched
            candidate(id: 5, isParked: true, layoutReason: .macos(prevParentKind: .floatingWindowsContainer), savedProp: Point(x: 0.1, y: 0.1)),
            candidate(id: 6, isParked: true, layoutReason: .macos(prevParentKind: .tilingContainer), savedProp: Point(x: 0.1, y: 0.1)),
            // Genuinely corner-parked standard non-sticky window on secondary monitor: position-only restore
            candidate(id: 7, isParked: true, savedProp: Point(x: 0.1, y: 0.2), lastFloatingSize: CGSize(width: 600, height: 400), monitor: Self.rightMonitor),
        ]

        let coordinator = TerminationCoordinator(
            flushSnapshotSync: {},
            restorePrivateSpace: {},
            windowsProvider: { windows },
            fallbackMonitor: { Self.mainMonitor },
            debugPostTermination: { _ in },
            exitProcess: { _ in },
        )

        assertTrue(coordinator.terminate(.cleanMenuQuit))
        assertEquals(rectReads, [])
        assertEquals(writes, [
            AxWrite(
                windowId: OpaqueWindowId(7),
                topLeft: Point(x: 1920 + 1440 * 0.1, y: 0 + 900 * 0.2),
                size: nil,
            ),
        ])
    }

    @Test func restoredPositionPreservesMonitorTopLeftCorner() {
        // Right monitor: proportional position preserved and clamped inside visibleRect
        let rightProp = terminationRestorePosition(
            savedProportionalPosition: Point(x: 0.0, y: 0.0),
            monitorRect: Self.rightMonitor.rect,
            monitorVisibleRect: Self.rightMonitor.visibleRect,
            windowSize: CGSize(width: 500, height: 300),
        )
        assertEquals(rightProp, Point(x: 1920, y: 32))

        // Right monitor: fallback without saved proportional position still preserves topLeftCorner
        let rightFallback = terminationRestorePosition(
            savedProportionalPosition: nil,
            monitorRect: Self.rightMonitor.rect,
            monitorVisibleRect: Self.rightMonitor.visibleRect,
            windowSize: CGSize(width: 640, height: 468),
        )
        assertEquals(rightFallback, Point(x: 1920 + 400, y: 32 + 200))

        // Negative-origin left monitor: both proportional and fallback stay on left monitor
        let leftProp = terminationRestorePosition(
            savedProportionalPosition: Point(x: 0.5, y: 0.5),
            monitorRect: Self.leftMonitor.rect,
            monitorVisibleRect: Self.leftMonitor.visibleRect,
            windowSize: CGSize(width: 400, height: 300),
        )
        assertEquals(leftProp, Point(x: -720, y: 650))

        let leftFallback = terminationRestorePosition(
            savedProportionalPosition: nil,
            monitorRect: Self.leftMonitor.rect,
            monitorVisibleRect: Self.leftMonitor.visibleRect,
            windowSize: CGSize(width: 440, height: 275),
        )
        assertEquals(leftFallback, Point(x: -1440 + 500, y: 225 + 300))

        // Oversized window clamps to monitorVisibleRect.topLeftCorner without resizing
        let oversized = terminationRestorePosition(
            savedProportionalPosition: Point(x: 0.9, y: 0.9),
            monitorRect: Self.rightMonitor.rect,
            monitorVisibleRect: Self.rightMonitor.visibleRect,
            windowSize: CGSize(width: 2000, height: 1200),
        )
        assertEquals(oversized, Self.rightMonitor.visibleRect.topLeftCorner)
    }

    @Test func quitRestoresAWindowAfterItLeavesTheVirtualDisplay() {
        var events: [String] = []
        var frames = [Self.rightMonitor.visibleRect, Self.mainMonitor.visibleRect]
        let window = TerminationWindowCandidate(
            windowId: OpaqueWindowId(10),
            isParked: true,
            isSticky: false,
            layoutReason: .standard,
            savedProportionalPosition: Point(x: 0.25, y: 0.25),
            lastFloatingSize: CGSize(width: 400, height: 300),
            monitor: Self.mainMonitor,
            getAxRectForTermination: { _ in
                events.append("read")
                return frames.removeFirst()
            },
            setAxFrameForTermination: { position, _, _ in
                events.append("restore")
                assertEquals(position, Point(x: 480, y: 270))
                return true
            },
        )
        let coordinator = TerminationCoordinator(
            releaseVirtualDisplay: {
                events.append("release")
                return Self.rightMonitor.rect
            },
            restorePrivateSpace: {},
            windowsProvider: { [window] },
            debugPostTermination: { _ in },
        )
        assertTrue(coordinator.terminate(.signal))
        assertEquals(events, ["release", "read", "read", "restore"])
    }

    @Test func privateSpaceRestoreRunsBeforeCornerUnhide() {
        var events: [String] = []
        let parked = TerminationWindowCandidate(
            windowId: OpaqueWindowId(10),
            isParked: true,
            isSticky: false,
            layoutReason: .standard,
            savedProportionalPosition: Point(x: 0.2, y: 0.2),
            lastFloatingSize: CGSize(width: 400, height: 300),
            monitor: Self.mainMonitor,
            getAxRectForTermination: { _ in nil },
            setAxFrameForTermination: { _, size, _ in
                assertNil(size)
                events.append("cornerUnhide")
                return true
            },
        )
        let coordinator = TerminationCoordinator(
            flushSnapshotSync: { events.append("flushSnapshot") },
            restorePrivateSpace: { events.append("restorePrivateSpace") },
            windowsProvider: { [parked] },
            fallbackMonitor: { Self.mainMonitor },
            debugPostTermination: { _ in events.append("debugPost") },
            exitProcess: { _ in },
        )

        assertTrue(coordinator.terminate(.cleanMenuQuit))
        assertEquals(events, ["flushSnapshot", "restorePrivateSpace", "cornerUnhide", "debugPost"])
    }

    // MARK: - V69: Exit paths, idempotency, signal source, and crash path

    @Test func overlappingCleanMenuQuitAndWillTerminateNeverDoubleRuns() {
        let center = NotificationCenter()
        var flushCount = 0
        var privateSpaceCount = 0
        var unhideCount = 0

        let parked = TerminationWindowCandidate(
            windowId: OpaqueWindowId(11),
            isParked: true,
            isSticky: false,
            layoutReason: .standard,
            savedProportionalPosition: Point(x: 0.1, y: 0.1),
            lastFloatingSize: CGSize(width: 300, height: 200),
            monitor: Self.mainMonitor,
            getAxRectForTermination: { _ in nil },
            setAxFrameForTermination: { _, _, _ in
                unhideCount += 1
                return true
            },
        )
        let coordinator = TerminationCoordinator(
            flushSnapshotSync: { flushCount += 1 },
            restorePrivateSpace: { privateSpaceCount += 1 },
            windowsProvider: { [parked] },
            fallbackMonitor: { Self.mainMonitor },
            debugPostTermination: { _ in },
            exitProcess: { _ in },
        )
        coordinator.installHandlers(notificationCenter: center, signals: [])
        defer { coordinator.tearDown(notificationCenter: center) }

        assertTrue(coordinator.terminate(.cleanMenuQuit))
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        assertEquals(coordinator.terminate(.willTerminate), false)

        assertEquals(coordinator.lastTerminationReason, .cleanMenuQuit)
        assertEquals(flushCount, 1)
        assertEquals(privateSpaceCount, 1)
        assertEquals(unhideCount, 1)
    }

    @Test func willTerminateNotificationRunsSynchronously() {
        let center = NotificationCenter()
        var flushCount = 0
        var privateSpaceCount = 0

        let coordinator = TerminationCoordinator(
            flushSnapshotSync: { flushCount += 1 },
            restorePrivateSpace: { privateSpaceCount += 1 },
            windowsProvider: { [] },
            fallbackMonitor: { Self.mainMonitor },
            debugPostTermination: { _ in },
            exitProcess: { _ in },
        )
        coordinator.installHandlers(notificationCenter: center, signals: [])
        defer { coordinator.tearDown(notificationCenter: center) }

        center.post(name: NSApplication.willTerminateNotification, object: nil)

        assertTrue(coordinator.hasTerminated)
        assertEquals(coordinator.lastTerminationReason, .willTerminate)
        assertEquals(flushCount, 1)
        assertEquals(privateSpaceCount, 1)
    }

    @Test func signalPathFlushesExitsZeroAndDeduplicatesRepeatedSigterm() {
        var flushCount = 0
        var privateSpaceCount = 0
        var exitCodes: [Int32] = []

        let coordinator = TerminationCoordinator(
            flushSnapshotSync: { flushCount += 1 },
            restorePrivateSpace: { privateSpaceCount += 1 },
            windowsProvider: { [] },
            fallbackMonitor: { Self.mainMonitor },
            debugPostTermination: { _ in },
            exitProcess: { exitCodes.append($0) },
        )

        coordinator.handleSignal(SIGTERM)
        coordinator.handleSignal(SIGTERM)

        assertEquals(coordinator.lastTerminationReason, .signal)
        assertEquals(flushCount, 1)
        assertEquals(privateSpaceCount, 1)
        assertEquals(exitCodes, [0])
    }

    @Test func defaultSignalsInstallSigtermAndNeverSigkill() {
        let releaseSignals = TerminationCoordinator.defaultSignals(isDebug: false)
        assertEquals(releaseSignals, [SIGTERM])
        assertEquals(releaseSignals.contains(SIGKILL), false)

        let debugSignals = TerminationCoordinator.defaultSignals(isDebug: true)
        assertTrue(debugSignals.contains(SIGTERM))
        assertTrue(debugSignals.contains(SIGINT))
        assertEquals(debugSignals.contains(SIGKILL), false)
    }

    @Test func retainedDispatchSourceDeliversSignalOnMainActor() async {
        let previousDisposition = signal(SIGUSR1, SIG_IGN)
        defer { _ = signal(SIGUSR1, previousDisposition) }

        let center = NotificationCenter()
        var flushCount = 0
        var exitCodes: [Int32] = []

        let coordinator = TerminationCoordinator(
            flushSnapshotSync: { flushCount += 1 },
            restorePrivateSpace: {},
            windowsProvider: { [] },
            fallbackMonitor: { Self.mainMonitor },
            debugPostTermination: { _ in },
            exitProcess: { exitCodes.append($0) },
        )
        coordinator.installHandlers(notificationCenter: center, signals: [SIGUSR1])
        defer { coordinator.tearDown(notificationCenter: center) }

        assertEquals(coordinator.installedSignals, [SIGUSR1])
        kill(getpid(), SIGUSR1)

        // Yield to MainActor / main dispatch queue until the DispatchSource event fires.
        for _ in 0 ..< 50 where !coordinator.hasTerminated {
            try? await Task.sleep(for: .milliseconds(10))
        }

        assertTrue(coordinator.hasTerminated)
        assertEquals(coordinator.lastTerminationReason, .signal)
        assertEquals(flushCount, 1)
        assertEquals(exitCodes, [SIGUSR1])
    }

    @Test func crashPathSkipsSnapshotSaveAndSyncAxWaits() {
        var flushCount = 0
        var privateSpaceCount = 0
        var axReadCount = 0
        var axWriteCount = 0
        var debugPostCount = 0

        let parked = TerminationWindowCandidate(
            windowId: OpaqueWindowId(20),
            isParked: true,
            isSticky: false,
            layoutReason: .standard,
            savedProportionalPosition: Point(x: 0.2, y: 0.2),
            lastFloatingSize: CGSize(width: 500, height: 400),
            monitor: Self.mainMonitor,
            getAxRectForTermination: { _ in
                axReadCount += 1
                return nil
            },
            setAxFrameForTermination: { _, _, _ in
                axWriteCount += 1
                return true
            },
        )
        let coordinator = TerminationCoordinator(
            flushSnapshotSync: { flushCount += 1 },
            restorePrivateSpace: { privateSpaceCount += 1 },
            windowsProvider: { [parked] },
            fallbackMonitor: { Self.mainMonitor },
            debugPostTermination: { _ in debugPostCount += 1 },
            exitProcess: { _ in },
        )

        coordinator.beforeTermination(.crash)

        assertTrue(coordinator.hasTerminated)
        assertEquals(coordinator.lastTerminationReason, .crash)
        assertEquals(flushCount, 0)
        assertEquals(privateSpaceCount, 1)
        assertEquals(axReadCount, 0)
        assertEquals(axWriteCount, 0)
        assertEquals(debugPostCount, 0)
    }

    // MARK: - V68: Bounded total shutdown budget & defer-guaranteed AX completion

    @Test func sharedShutdownBudgetStopsRemainingWindowsAfterTimeout() {
        var attemptedIds: [OpaqueWindowId] = []
        let budgetMs = 80

        func slowOrFastWindow(id: UInt64, sleepMs: UInt32) -> TerminationWindowCandidate {
            let wid = OpaqueWindowId(id)
            return TerminationWindowCandidate(
                windowId: wid,
                isParked: true,
                isSticky: false,
                layoutReason: .standard,
                savedProportionalPosition: Point(x: 0.1, y: 0.1),
                lastFloatingSize: CGSize(width: 400, height: 300),
                monitor: Self.mainMonitor,
                getAxRectForTermination: { _ in nil },
                setAxFrameForTermination: { _, _, timeout in
                    attemptedIds.append(wid)
                    let sem = DispatchSemaphore(value: 0)
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(Int(sleepMs))) {
                        sem.signal()
                    }
                    return sem.wait(timeout: timeout) == .success
                },
            )
        }

        let coordinator = TerminationCoordinator(
            shutdownBudget: .milliseconds(budgetMs),
            flushSnapshotSync: {},
            restorePrivateSpace: {},
            windowsProvider: {
                [
                    slowOrFastWindow(id: 1, sleepMs: 400),
                    slowOrFastWindow(id: 2, sleepMs: 400),
                    slowOrFastWindow(id: 3, sleepMs: 400),
                ]
            },
            fallbackMonitor: { Self.mainMonitor },
            debugPostTermination: { _ in },
            exitProcess: { _ in },
        )

        let start = ContinuousClock.now
        assertTrue(coordinator.terminate(.cleanMenuQuit))
        let elapsed = start.duration(to: .now)

        assertEquals(attemptedIds, [OpaqueWindowId(1)])
        assertTrue(elapsed < .milliseconds(300))
    }

    @Test func terminationAxDispatchCompletesViaDeferAndHandlesHungOrDeadThreads() {
        // 1. Nil thread returns immediately
        assertTrue(TerminationAxDispatch.wait(on: nil, timeout: .now() + .milliseconds(200)) { _ in })
        let nilThreadGet: Int? = TerminationAxDispatch.get(on: nil, timeout: .now() + .milliseconds(200)) { _ in 42 }
        assertNil(nilThreadGet)

        // 2. Expired deadline returns immediately without dispatching
        let ranAfterExpiry = OSAllocatedUnfairLock(initialState: false)
        let expired = DispatchTime.now() - .milliseconds(1)
        assertEquals(TerminationAxDispatch.wait(on: Thread.current, timeout: expired) { _ in ranAfterExpiry.withLock { $0 = true } }, false)
        assertEquals(ranAfterExpiry.withLock { $0 }, false)

        // 3. Live background thread with CFRunLoop: early-return (missing window) completes via defer immediately
        let ready = DispatchSemaphore(value: 0)
        let bgThread = Thread {
            let runLoop = CFRunLoopGetCurrent()
            // Keep run loop alive with a dummy timer until explicitly stopped
            let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 60, 0, 0, 0) { _ in }
            CFRunLoopAddTimer(runLoop, timer, .defaultMode)
            ready.signal()
            CFRunLoopRun()
        }
        bgThread.start()
        ready.wait()

        // Early return path (simulates missing window / dead ThreadGuardedValue)
        let earlyStart = ContinuousClock.now
        let completedEarly = TerminationAxDispatch.wait(on: bgThread, timeout: .now() + .milliseconds(500)) { _ in
            return
        }
        assertTrue(completedEarly)
        assertTrue(earlyStart.duration(to: .now) < .milliseconds(200))

        let earlyGet: Int? = TerminationAxDispatch.get(on: bgThread, timeout: .now() + .milliseconds(500)) { _ in
            return nil
        }
        assertNil(earlyGet)

        let valueGet: Int? = TerminationAxDispatch.get(on: bgThread, timeout: .now() + .milliseconds(500)) { _ in
            return 7
        }
        assertEquals(valueGet, 7)

        // Hung AX call is bounded by timeout
        let hangRelease = DispatchSemaphore(value: 0)
        let hangStart = ContinuousClock.now
        let completedHung = TerminationAxDispatch.wait(on: bgThread, timeout: .now() + .milliseconds(60)) { _ in
            _ = hangRelease.wait(timeout: .now() + .milliseconds(500))
        }
        let hangElapsed = hangStart.duration(to: .now)
        hangRelease.signal()
        assertEquals(completedHung, false)
        assertTrue(hangElapsed < .milliseconds(300))

        // Stop the thread and verify finished thread returns immediately without blocking
        bgThread.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { _ in
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
        let spinDeadline = ContinuousClock.now + .milliseconds(500)
        while !bgThread.isFinished && ContinuousClock.now < spinDeadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        assertTrue(bgThread.isFinished)

        let finishedStart = ContinuousClock.now
        assertTrue(TerminationAxDispatch.wait(on: bgThread, timeout: .now() + .milliseconds(500)) { _ in })
        let finishedGet: Int? = TerminationAxDispatch.get(on: bgThread, timeout: .now() + .milliseconds(500)) { _ in 99 }
        assertNil(finishedGet)
        assertTrue(finishedStart.duration(to: .now) < .milliseconds(100))
    }
}
