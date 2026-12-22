import AppKit
import Common
import Darwin
import Foundation

/// Bounded synchronous AX dispatch helpers used during termination.
/// Guarantees completion via `defer` on every path (missing window, dead AX objects, nil/finished thread)
/// and never blocks past `timeout`.
enum TerminationAxDispatch {
    @discardableResult
    static func wait(
        on thread: Thread?,
        timeout: DispatchTime,
        work: @Sendable @escaping (RunLoopJob) -> (),
    ) -> Bool {
        guard DispatchTime.now() < timeout else { return false }
        guard let thread, !thread.isFinished else { return true }
        let semaphore = DispatchSemaphore(value: 0)
        thread.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { job in
            defer { semaphore.signal() }
            work(job)
        }
        return semaphore.wait(timeout: timeout) == .success
    }

    static func get<T: Sendable>(
        on thread: Thread?,
        timeout: DispatchTime,
        work: @Sendable @escaping (RunLoopJob) -> T?,
    ) -> T? {
        guard DispatchTime.now() < timeout else { return nil }
        guard let thread, !thread.isFinished else { return nil }
        let future = CompletableFuture<T?>()
        thread.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { job in
            var result: T? = nil
            defer { future.complete(result) }
            result = work(job)
        }
        return future.blockingGet(timeout: timeout).flatMap { $0 }
    }
}

/// Computes the position-only (`size: nil`) restore point onto `monitorVisibleRect`
/// for a parked window, preserving `monitorVisibleRect.topLeftCorner`.
func terminationRestorePosition(
    savedProportionalPosition: Point?,
    monitorRect: Rect,
    monitorVisibleRect: Rect,
    windowSize: CGSize?,
) -> Point {
    let size = windowSize ?? .zero
    if let prop = savedProportionalPosition {
        let restored = Rect(
            topLeftX: monitorRect.topLeftX + monitorRect.width * prop.x,
            topLeftY: monitorRect.topLeftY + monitorRect.height * prop.y,
            width: size.width,
            height: size.height,
        ).clamped(in: monitorVisibleRect)
        return restored.topLeftCorner
    }
    let dx = max(0, (monitorVisibleRect.width - size.width) / 2)
    let dy = max(0, (monitorVisibleRect.height - size.height) / 2)
    return Point(
        x: monitorVisibleRect.topLeftX + dx,
        y: monitorVisibleRect.topLeftY + dy,
    )
}

struct TerminationWindowCandidate {
    let windowId: OpaqueWindowId
    let isParked: Bool
    let isSticky: Bool
    let layoutReason: LayoutReason
    let savedProportionalPosition: Point?
    let lastFloatingSize: CGSize?
    let monitor: MonitorInfo?
    let getAxRectForTermination: (_ timeout: DispatchTime) -> Rect?
    let setAxFrameForTermination: (_ topLeft: Point?, _ size: CGSize?, _ timeout: DispatchTime) -> Bool
}

@MainActor
final class TerminationCoordinator: TerminationHandler {
    nonisolated static let defaultShutdownBudget: DispatchTimeInterval = .milliseconds(500)
    static let shared = TerminationCoordinator()

    private(set) var hasTerminated = false
    private(set) var lastTerminationReason: TerminationReason? = nil
    private(set) var installedSignals: [Int32] = []

    /// Synchronous snapshot flush hook wired by `SnapshotCheckpointer` (T61).
    /// Invoked on `.cleanMenuQuit`, `.willTerminate`, and `.signal`; skipped on `.crash`.
    var flushSnapshotSync: () -> ()

    private let shutdownBudget: DispatchTimeInterval
    private let releaseVirtualDisplay: () -> Rect?
    private let restorePrivateSpace: () -> ()
    private let windowsProvider: () -> [TerminationWindowCandidate]
    private let fallbackMonitor: () -> MonitorInfo
    private let debugPostTermination: (_ deadline: DispatchTime) -> ()
    private let exitProcess: (Int32) -> ()

    private var signalSources: [DispatchSourceSignal] = []
    private var willTerminateObserver: (any NSObjectProtocol)? = nil
    private var handlersInstalled = false

    init(
        shutdownBudget: DispatchTimeInterval = TerminationCoordinator.defaultShutdownBudget,
        flushSnapshotSync: @escaping @MainActor () -> () = {},
        releaseVirtualDisplay: @escaping @MainActor () -> Rect? = {
            let rect = VirtualDisplay.parkingRect()
            VirtualDisplay.stop()
            return rect
        },
        restorePrivateSpace: @escaping @MainActor () -> () = { PrivateSpace.current?.restoreWindowsAndDestroy() },
        windowsProvider: @escaping @MainActor () -> [TerminationWindowCandidate] = TerminationCoordinator.liveWindowsProvider,
        fallbackMonitor: @escaping @MainActor () -> MonitorInfo = { mainMonitorInfo },
        debugPostTermination: @escaping @MainActor (_ deadline: DispatchTime) -> () = TerminationCoordinator.defaultDebugPostTermination,
        exitProcess: @escaping @MainActor (Int32) -> () = { Darwin.exit($0) },
    ) {
        self.shutdownBudget = shutdownBudget
        self.flushSnapshotSync = flushSnapshotSync
        self.releaseVirtualDisplay = releaseVirtualDisplay
        self.restorePrivateSpace = restorePrivateSpace
        self.windowsProvider = windowsProvider
        self.fallbackMonitor = fallbackMonitor
        self.debugPostTermination = debugPostTermination
        self.exitProcess = exitProcess
    }

    static func defaultSignals(isDebug: Bool) -> [Int32] {
        isDebug ? [SIGTERM, SIGINT] : [SIGTERM]
    }

    func installHandlers(
        notificationCenter: NotificationCenter = .default,
        signals: [Int32]? = nil,
    ) {
        guard !handlersInstalled else { return }
        handlersInstalled = true

        willTerminateObserver = notificationCenter.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil,
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.terminate(.willTerminate)
            }
        }

        let targetSignals = signals ?? TerminationCoordinator.defaultSignals(isDebug: isDebug)
        for sig in targetSignals {
            installSignalSource(sig)
        }
    }

    func installSignalSource(_ sig: Int32) {
        precondition(sig != SIGKILL, "SIGKILL cannot be intercepted")
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.handleSignal(sig)
            }
        }
        source.resume()
        signalSources.append(source)
        installedSignals.append(sig)
    }

    func handleSignal(_ sig: Int32) {
        guard terminate(.signal) else { return }
        exitProcess(sig == SIGTERM ? 0 : sig)
    }

    func beforeTermination(_ reason: TerminationReason) {
        _ = terminate(reason)
    }

    @discardableResult
    func terminate(_ reason: TerminationReason) -> Bool {
        guard !hasTerminated else { return false }
        hasTerminated = true
        lastTerminationReason = reason

        switch reason {
            case .cleanMenuQuit, .willTerminate, .signal:
                flushSnapshotSync()
                let parkingRect = releaseVirtualDisplay()
                restorePrivateSpace()
                let deadline = DispatchTime.now() + shutdownBudget
                restoreParkedWindows(parkingRect: parkingRect, deadline: deadline)
                debugPostTermination(deadline)
            case .crash:
                // Crash skips snapshot save so broken state never overwrites the last good checkpoint,
                // and skips synchronous AX waits to prevent AX-thread deadlock.
                _ = releaseVirtualDisplay()
                restorePrivateSpace()
        }
        return true
    }

    func tearDown(notificationCenter: NotificationCenter = .default) {
        if let observer = willTerminateObserver {
            notificationCenter.removeObserver(observer)
            willTerminateObserver = nil
        }
        for source in signalSources {
            source.cancel()
        }
        signalSources.removeAll()
        installedSignals.removeAll()
        handlersInstalled = false
    }

    private func restoreParkedWindows(parkingRect: Rect?, deadline: DispatchTime) {
        let migrationDeadline = min(deadline, DispatchTime.now() + .milliseconds(250))
        for candidate in windowsProvider() {
            guard candidate.isParked, !candidate.isSticky, candidate.layoutReason == .standard else {
                continue
            }
            guard DispatchTime.now() < deadline else { break }
            // WindowServer can overwrite an AX move while returning windows from a removed display.
            if let parkingRect {
                while DispatchTime.now() < migrationDeadline,
                      let frame = candidate.getAxRectForTermination(migrationDeadline),
                      parkingRect.contains(frame.topLeftCorner),
                      DispatchTime.now() + .milliseconds(10) < migrationDeadline
                {
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
            let monitor: MonitorInfo
            let windowSize: CGSize?
            if let knownMonitor = candidate.monitor {
                monitor = knownMonitor
                if candidate.savedProportionalPosition != nil || candidate.lastFloatingSize != nil {
                    windowSize = candidate.lastFloatingSize
                } else {
                    windowSize = candidate.getAxRectForTermination(deadline)?.size
                }
            } else {
                let axRect = candidate.getAxRectForTermination(deadline)
                monitor = axRect?.center.monitorApproximation ?? fallbackMonitor()
                windowSize = candidate.lastFloatingSize ?? axRect?.size
            }
            guard DispatchTime.now() < deadline else { break }
            let target = terminationRestorePosition(
                savedProportionalPosition: candidate.savedProportionalPosition,
                monitorRect: monitor.rect,
                monitorVisibleRect: monitor.visibleRect,
                windowSize: windowSize,
            )
            let completed = candidate.setAxFrameForTermination(target, nil, deadline)
            if !completed { break }
        }
    }

    static func liveWindowsProvider() -> [TerminationWindowCandidate] {
        MacWindow.allWindowsMap.values.map { window in
            TerminationWindowCandidate(
                windowId: window.windowId,
                isParked: window.isParked,
                isSticky: window.isSticky,
                layoutReason: window.layoutReason,
                savedProportionalPosition: window.prevUnhiddenProportionalPositionInsideWorkspaceRect,
                lastFloatingSize: window.lastFloatingSize,
                monitor: window.nodeMonitorInfo,
                getAxRectForTermination: { timeout in window.macApp.getAxRectForTermination(window.windowId, timeout: timeout) },
                setAxFrameForTermination: { topLeft, size, timeout in
                    window.macApp.setAxFrameForTermination(window.windowId, topLeft, size, timeout: timeout)
                },
            )
        }
    }

    private static func defaultDebugPostTermination(_ deadline: DispatchTime) {
        guard isDebug else { return }
        let semaphore = DispatchSemaphore(value: 0)
        // Use Task.detached to avoid inheriting @MainActor.
        // If @MainActor was inherited, it would cause a deadlock
        Task.detached {
            await toggleReleaseServerIfDebug(.on)
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: max(deadline, .now() + .milliseconds(100)))
    }
}
