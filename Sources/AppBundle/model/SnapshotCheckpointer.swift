import AppKit
import Common
import Foundation
import os

/// Reasons why Layer 1 checkpointing must not mutate persisted state (C37, V69).
enum SnapshotCheckpointBlockReason: Equatable, Sendable {
    case startupNotReady
    case screenLocked
    case waitingForWindowsToReturn
    case strandedPrivateSpaceWindows
    case pendingWindowRules
    case timedOutAppsInRefresh

    /// Whether the window tree in memory can't be trusted, so the last checkpoint is better even at quit.
    /// The other reasons can last for hours (e.g. a hung app), and only delay the background checkpoints
    var blocksQuitFlush: Bool {
        switch self {
            case .startupNotReady, .screenLocked, .waitingForWindowsToReturn, .strandedPrivateSpaceWindows: true
            case .pendingWindowRules, .timedOutAppsInRefresh: false
        }
    }
}

private let snapshotLogger = Logger(subsystem: aeroSpaceAppId, category: "session-snapshot")

@MainActor
struct SnapshotCheckpointGates {
    var isStartupReady: @MainActor () -> Bool
    var isScreenLocked: @MainActor () -> Bool
    var hasWorkspaceWaitingForWindowsToReturn: @MainActor () -> Bool
    var hasStrandedPrivateSpaceWindows: @MainActor () -> Bool
    var hasPendingWindowRules: @MainActor () -> Bool
    var hasTimedOutAppsInRefresh: @MainActor () -> Bool

    static let live = SnapshotCheckpointGates(
        isStartupReady: { startupPhase == .ready },
        isScreenLocked: { screenIsLocked },
        hasWorkspaceWaitingForWindowsToReturn: { Workspace.all.contains(where: { isWaitingForWindowsToReturn($0) }) },
        hasStrandedPrivateSpaceWindows: {
            PrivateSpace.reevaluateStrandedRecovery(boundWindowIds: Set(MacWindow.allWindowsMap.values.compactMap(\.nativeWindowId)))
        },
        hasPendingWindowRules: { hasAnyPendingRules },
        hasTimedOutAppsInRefresh: { lastRefreshHadTimedOutApps },
    )

    /// Reasons that also block the quit flush come first
    func firstBlockReason() -> SnapshotCheckpointBlockReason? {
        if !isStartupReady() { return .startupNotReady }
        if isScreenLocked() { return .screenLocked }
        if hasWorkspaceWaitingForWindowsToReturn() { return .waitingForWindowsToReturn }
        if hasStrandedPrivateSpaceWindows() { return .strandedPrivateSpaceWindows }
        if hasPendingWindowRules() { return .pendingWindowRules }
        if hasTimedOutAppsInRefresh() { return .timedOutAppsInRefresh }
        return nil
    }
}

extension SessionSnapshot {
    /// Captures the live window/workspace/monitor tree into a `SessionSnapshot` conforming to `I.rst.snapshot`
    /// and passing `SessionSnapshot.validate()`.
    @MainActor
    static func capture(
        checkpointGeneration: UInt64,
        session: String = bootAndLoginSessionId(),
        serverInstance: String = serverInstanceId,
        savedAt: Double = Date().timeIntervalSince1970,
        monitors: [Monitor]? = nil,
        focusedWorkspace: Workspace? = nil,
        focusedWindow: Window? = nil,
    ) -> SessionSnapshot? {
        let liveMonitors = monitors ?? Monitor.all
        guard !liveMonitors.isEmpty, !session.isEmpty, savedAt.isFinite else { return nil }

        var seenWorkspaces: Set<String> = []
        var seenWindowKeys: Set<SavedWindowKey> = []
        var workspaceWindowKeys: [String: Set<SavedWindowKey>] = [:]

        func buildSavedWindow(_ window: Window, weight: Double = 1) -> SavedWindow? {
            // A window the snapshot knows doesn't run its rules on the next launch, so leave it out until they settle
            guard !window.hasPendingRules, let key = window.savedWindowKey else { return nil }
            guard seenWindowKeys.insert(key).inserted else { return nil }
            let safeWeight = (weight.isFinite && weight > 0) ? weight : 1
            let floatingSize: SavedSize? = window.lastFloatingSize.flatMap { size in
                let saved = SavedSize(size)
                return saved.isValid ? saved : nil
            }
            let parked = window.parkedUnhiddenGeometry
            let lastUnhiddenFrame: SavedRect? = parked.flatMap { geom in
                let saved = SavedRect(geom.lastUnhiddenFrame)
                return saved.isValid ? saved : nil
            }
            let sourceMonitorRect: SavedRect? = lastUnhiddenFrame != nil ? parked.flatMap { geom in
                let saved = SavedRect(geom.sourceMonitorRect)
                return saved.isValid ? saved : nil
            } : nil
            return SavedWindow(
                key: key,
                weight: safeWeight,
                lastFloatingSize: floatingSize,
                lastUnhiddenFrame: lastUnhiddenFrame,
                sourceMonitorRect: sourceMonitorRect,
                isSticky: window.isSticky,
                isFullscreen: window.isFullscreen,
                noOuterGapsInFullscreen: window.noOuterGapsInFullscreen,
                layoutReason: SavedLayoutReason(window.layoutReason),
            )
        }

        func buildSavedContainer(
            _ container: TilingContainer,
            depth: Int,
            wsKeys: inout Set<SavedWindowKey>,
        ) -> SavedContainer? {
            guard depth <= SessionSnapshot.maxContainerDepth else { return nil }
            var savedChildren: [SavedTreeNode] = []
            var nodeToSavedIndex: [ObjectIdentifier: Int] = [:]

            for child in container.children {
                switch child.nodeCases {
                    case .window(let win):
                        let weight = Double(((win.parent as? TilingContainer)?.orientation).map { win.getWeight($0) } ?? 1)
                        if let saved = buildSavedWindow(win, weight: weight) {
                            let idx = savedChildren.count
                            savedChildren.append(.window(saved))
                            nodeToSavedIndex[ObjectIdentifier(win)] = idx
                            wsKeys.insert(saved.key)
                        }
                    case .tilingContainer(let nested):
                        if let savedNested = buildSavedContainer(nested, depth: depth + 1, wsKeys: &wsKeys) {
                            let idx = savedChildren.count
                            savedChildren.append(.container(savedNested))
                            nodeToSavedIndex[ObjectIdentifier(nested)] = idx
                        }
                    case .workspace,
                         .monitor,
                         .workspacesContainer,
                         .floatingWindowsContainer,
                         .macosMinimizedWindowsContainer,
                         .macosHiddenAppsWindowsContainer,
                         .macosFullscreenWindowsContainer,
                         .macosPopupWindowsContainer:
                        continue
                }
            }

            var mruIndices: [Int] = []
            var included: Set<Int> = []
            for mruChild in container._mruChildren {
                if let idx = nodeToSavedIndex[ObjectIdentifier(mruChild)], included.insert(idx).inserted {
                    mruIndices.append(idx)
                }
            }
            for idx in savedChildren.indices where included.insert(idx).inserted {
                mruIndices.append(idx)
            }

            let rawWeight = Double(((container.parent as? TilingContainer)?.orientation).map { container.getWeight($0) } ?? 1)
            let safeWeight = (rawWeight.isFinite && rawWeight > 0) ? rawWeight : 1
            return SavedContainer(
                orientation: container.orientation,
                layout: container.layout,
                weight: safeWeight,
                childIndicesInMruOrder: mruIndices,
                children: savedChildren,
            )
        }

        func buildTemplateAdoption(for workspace: Workspace) -> SavedTemplateAdoption? {
            if let entry = workspaceTemplates[workspace.name],
               let template = entry.template,
               let membership = entry.membership,
               template.root.depth <= SessionSnapshot.maxContainerDepth
            {
                var uniqueKeys: Set<SavedWindowKey> = []
                for windowId in membership {
                    if let key = Window.get(byId: windowId)?.savedWindowKey {
                        uniqueKeys.insert(key)
                    }
                }
                let sortedKeys = uniqueKeys.sorted { lhs, rhs in
                    if lhs.nativeWindowId != rhs.nativeWindowId { return lhs.nativeWindowId < rhs.nativeWindowId }
                    if lhs.pid != rhs.pid { return lhs.pid < rhs.pid }
                    return (lhs.appBundleId ?? "") < (rhs.appBundleId ?? "")
                }
                return SavedTemplateAdoption(
                    monitor: template.monitor,
                    root: template.root,
                    memberKeys: sortedKeys,
                )
            }
            // Carry forward unconsumed adoption if AeroSpace restarts again before daemon sync pushes
            if workspaceTemplates[workspace.name] == nil,
               let pending = SessionRestore.pendingTemplateAdoptions[workspace.name],
               pending.root.depth <= SessionSnapshot.maxContainerDepth
            {
                return pending
            }
            return nil
        }

        var savedMonitors: [SavedMonitor] = []
        for monitor in liveMonitors {
            let info = monitor.info
            let topLeft = SavedPoint(info.rect.topLeftCorner)
            guard topLeft.isFinite else { continue }

            let wsContainer = monitor.getWorkspacesContainerOrCreate()
            let visibleWs = wsContainer.getVisibleWorkspaceOrCreate(parent: monitor)
            let workspaces = wsContainer.children.compactMap { $0 as? Workspace }

            var savedWorkspaces: [SavedWorkspace] = []
            for workspace in workspaces {
                guard !workspace.name.isEmpty, seenWorkspaces.insert(workspace.name).inserted else { continue }
                var wsKeys: Set<SavedWindowKey> = []
                guard let savedRoot = buildSavedContainer(workspace.rootTilingContainer, depth: 1, wsKeys: &wsKeys) else {
                    continue
                }
                let savedFloating = workspace.floatingWindows.compactMap { win -> SavedWindow? in
                    guard let saved = buildSavedWindow(win) else { return nil }
                    wsKeys.insert(saved.key)
                    return saved
                }
                let unconventionalWindows =
                    workspace.macOsNativeHiddenAppsWindowsContainer.children.compactMap { $0 as? Window } +
                    workspace.macOsNativeFullscreenWindowsContainer.children.compactMap { $0 as? Window }
                let savedUnconventional = unconventionalWindows.compactMap { win -> SavedWindow? in
                    guard let saved = buildSavedWindow(win) else { return nil }
                    wsKeys.insert(saved.key)
                    return saved
                }
                let mruKey: SavedWindowKey? = workspace.mostRecentWindowRecursive?.savedWindowKey.flatMap { key in
                    wsKeys.contains(key) ? key : nil
                }
                let adoption = buildTemplateAdoption(for: workspace)
                workspaceWindowKeys[workspace.name] = wsKeys
                savedWorkspaces.append(SavedWorkspace(
                    name: workspace.name,
                    rootTilingNode: savedRoot,
                    floatingWindows: savedFloating,
                    macosUnconventionalWindows: savedUnconventional,
                    mostRecentWindow: mruKey,
                    templateAdoption: adoption,
                ))
            }

            guard !savedWorkspaces.isEmpty else { continue }
            let visibleName = savedWorkspaces.contains(where: { $0.name == visibleWs.name })
                ? visibleWs.name
                : savedWorkspaces[0].name
            savedMonitors.append(SavedMonitor(
                displayId: info.displayId,
                topLeftCorner: topLeft,
                name: info.name,
                isMain: info.isMain,
                isBuiltIn: info.isBuiltIn,
                visibleWorkspace: visibleName,
                workspaces: savedWorkspaces,
            ))
        }

        guard !savedMonitors.isEmpty else { return nil }

        let targetFocusWs = (focusedWorkspace ?? globalFocus.workspace).name
        let resolvedFocusWs = seenWorkspaces.contains(targetFocusWs)
            ? targetFocusWs
            : savedMonitors[0].visibleWorkspace
        let resolvedFocusWin: SavedWindowKey? = (focusedWindow ?? globalFocus.windowOrNil)?.savedWindowKey.flatMap { key in
            workspaceWindowKeys[resolvedFocusWs]?.contains(key) == true ? key : nil
        }

        let savedMinimized: [SavedMinimizedWindow] = macosMinimizedWindowsContainer.children
            .compactMap { $0 as? Window }
            .compactMap { win in
                let wsName = (win.minimizedFromWorkspaceName?.isEmpty == false)
                    ? win.minimizedFromWorkspaceName!
                    : resolvedFocusWs
                guard !wsName.isEmpty, let saved = buildSavedWindow(win) else { return nil }
                return SavedMinimizedWindow(workspace: wsName, window: saved)
            }

        return SessionSnapshot(
            version: SessionSnapshot.currentVersion,
            session: session,
            serverInstance: serverInstance,
            checkpointGeneration: checkpointGeneration,
            sourceExperimentalNativeTabs: experimentalNativeTabs,
            savedAt: savedAt,
            focusedWorkspace: resolvedFocusWs,
            focusedWindow: resolvedFocusWin,
            monitors: savedMonitors,
            minimizedWindows: savedMinimized,
        )
    }
}

/// Serialized writer queue ensuring monotonic generations on disk and letting a synchronous quit flush
/// supersede any queued async writes without racing or overwriting newer state (V69, C35).
private final class SnapshotWriteCoordinator: Sendable {
    private struct WriteState: Sendable {
        var latestRequestedGeneration: UInt64 = 0
        var lastWrittenGeneration: UInt64 = 0
        var cancelledThroughGeneration: UInt64 = 0
    }

    private let queue: DispatchQueue
    private let state = OSAllocatedUnfairLock(initialState: WriteState())
    private let writeFn: @Sendable (SessionSnapshot, URL) -> Bool

    init(
        label: String = "bobko.aerospace.snapshot-checkpointer",
        writeFn: @escaping @Sendable (SessionSnapshot, URL) -> Bool = { snapshot, url in
            snapshot.write(to: url)
        },
    ) {
        self.queue = DispatchQueue(label: label, qos: .utility)
        self.writeFn = writeFn
    }

    func enqueueAsync(snapshot: SessionSnapshot, to url: URL) {
        let gen = snapshot.checkpointGeneration
        state.withLock { s in
            if gen > s.latestRequestedGeneration {
                s.latestRequestedGeneration = gen
            }
        }
        queue.async { [self] in
            _ = performWriteIfCurrent(snapshot: snapshot, to: url)
        }
    }

    @discardableResult
    func writeSync(snapshot: SessionSnapshot, to url: URL) -> Bool {
        let gen = snapshot.checkpointGeneration
        state.withLock { s in
            if gen > s.latestRequestedGeneration {
                s.latestRequestedGeneration = gen
            }
        }
        return queue.sync {
            performWriteIfCurrent(snapshot: snapshot, to: url)
        }
    }

    func cancelPendingAsyncAndDrain() {
        state.withLock { s in
            s.cancelledThroughGeneration = max(s.cancelledThroughGeneration, s.latestRequestedGeneration)
        }
        queue.sync {}
    }

    func waitUntilIdle() {
        queue.sync {}
    }

    func resetState() {
        queue.sync {
            state.withLock { s in
                s = WriteState()
            }
        }
    }

    @discardableResult
    private func performWriteIfCurrent(snapshot: SessionSnapshot, to url: URL) -> Bool {
        let gen = snapshot.checkpointGeneration
        let shouldWrite = state.withLock { s -> Bool in
            guard gen > s.cancelledThroughGeneration else { return false }
            guard gen >= s.latestRequestedGeneration else { return false }
            guard gen > s.lastWrittenGeneration else { return false }
            return true
        }
        guard shouldWrite else { return false }
        let ok = writeFn(snapshot, url)
        if ok {
            state.withLock { s in
                if gen > s.lastWrittenGeneration {
                    s.lastWrittenGeneration = gen
                }
            }
        }
        return ok
    }
}

typealias SnapshotTimerCancel = @MainActor () -> ()
typealias SnapshotTimerScheduler = @MainActor (_ delay: Duration, _ fire: @escaping @MainActor () -> ()) -> SnapshotTimerCancel

/// Layer 1 session snapshot checkpointer (V69, C37).
/// Schedules debounced atomic writes at committed session boundaries (1 s trailing debounce, 5 s max-wait ceiling)
/// with strictly monotonic `checkpointGeneration` and synchronous quit flush that cancels/supersedes pending async writes.
@MainActor
final class SnapshotCheckpointer {
    nonisolated static let defaultDebounceInterval: Duration = .seconds(1)
    nonisolated static let defaultMaxWaitInterval: Duration = .seconds(5)

    static let shared = SnapshotCheckpointer(allowInUnitTests: false)

    private(set) var checkpointGeneration: UInt64 = 0
    private(set) var lastBlockReason: SnapshotCheckpointBlockReason? = nil {
        didSet {
            guard lastBlockReason != oldValue else { return }
            if let lastBlockReason {
                snapshotLogger.notice("Checkpoints are blocked: \(String(describing: lastBlockReason), privacy: .public)")
            } else {
                snapshotLogger.notice("Checkpoints are allowed again")
            }
        }
    }
    private var firstPendingTriggerAt: ContinuousClock.Instant? = nil
    private var pendingTimerCancel: SnapshotTimerCancel? = nil
    private var timerToken: UInt64 = 0

    var allowInUnitTests: Bool
    var urlProvider: @MainActor () -> URL
    var gates: SnapshotCheckpointGates

    private let debounceInterval: Duration
    private let maxWaitInterval: Duration
    private let clock: @MainActor () -> ContinuousClock.Instant
    private let scheduler: SnapshotTimerScheduler
    private let captureSnapshot: @MainActor (_ generation: UInt64) -> SessionSnapshot?
    private let writer: SnapshotWriteCoordinator

    init(
        debounceInterval: Duration = SnapshotCheckpointer.defaultDebounceInterval,
        maxWaitInterval: Duration = SnapshotCheckpointer.defaultMaxWaitInterval,
        allowInUnitTests: Bool = true,
        urlProvider: @escaping @MainActor () -> URL = { SessionSnapshot.defaultUrl },
        gates: SnapshotCheckpointGates = .live,
        clock: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
        scheduler: @escaping SnapshotTimerScheduler = SnapshotCheckpointer.defaultTimerScheduler,
        captureSnapshot: @escaping @MainActor (_ generation: UInt64) -> SessionSnapshot? = { gen in
            SessionSnapshot.capture(checkpointGeneration: gen)
        },
        writeSnapshot: @escaping @Sendable (SessionSnapshot, URL) -> Bool = { snapshot, url in
            snapshot.write(to: url)
        },
    ) {
        self.debounceInterval = debounceInterval
        self.maxWaitInterval = maxWaitInterval
        self.allowInUnitTests = allowInUnitTests
        self.urlProvider = urlProvider
        self.gates = gates
        self.clock = clock
        self.scheduler = scheduler
        self.captureSnapshot = captureSnapshot
        self.writer = SnapshotWriteCoordinator(writeFn: writeSnapshot)
    }

    var hasPendingScheduledWrite: Bool { pendingTimerCancel != nil }

    /// Called at committed session boundaries (end of heavy/light session and startup `.ready`).
    func noteCommittedSessionBoundary() {
        guard allowInUnitTests || !isUnitTest else { return }
        if let reason = gates.firstBlockReason() {
            lastBlockReason = reason
            return
        }
        lastBlockReason = nil

        let now = clock()
        let firstTrigger = firstPendingTriggerAt ?? now
        firstPendingTriggerAt = firstTrigger

        let elapsed = now - firstTrigger
        let ceilingRemaining = elapsed >= maxWaitInterval ? .zero : (maxWaitInterval - elapsed)
        let delay = min(debounceInterval, ceilingRemaining)

        cancelPendingTimerOnly()
        if delay <= .zero {
            firstPendingTriggerAt = nil
            enqueueAsyncCheckpoint()
        } else {
            timerToken &+= 1
            let expectedToken = timerToken
            pendingTimerCancel = scheduler(delay) { [weak self] in
                guard let self, self.timerToken == expectedToken else { return }
                self.pendingTimerCancel = nil
                self.firstPendingTriggerAt = nil
                self.enqueueAsyncCheckpoint()
            }
        }
    }

    /// Synchronous quit flush invoked by `TerminationCoordinator` on `.cleanMenuQuit`, `.willTerminate`, and `.signal`.
    /// Cancels any pending debounce timer and supersedes any queued async write.
    @discardableResult
    func flushSync() -> Bool {
        guard allowInUnitTests || !isUnitTest else { return false }
        cancelPendingTimerOnly()
        firstPendingTriggerAt = nil

        lastBlockReason = gates.firstBlockReason()
        if let lastBlockReason, lastBlockReason.blocksQuitFlush {
            writer.cancelPendingAsyncAndDrain()
            return false
        }

        let nextGen = checkpointGeneration + 1
        guard let snapshot = captureSnapshot(nextGen) else {
            writer.cancelPendingAsyncAndDrain()
            return false
        }
        checkpointGeneration = nextGen
        return writer.writeSync(snapshot: snapshot, to: urlProvider())
    }

    func waitForPendingWritesForTests() {
        writer.waitUntilIdle()
    }

    func resetForTests() {
        cancelPendingTimerOnly()
        firstPendingTriggerAt = nil
        checkpointGeneration = 0
        lastBlockReason = nil
        writer.cancelPendingAsyncAndDrain()
        writer.resetState()
        if self === SnapshotCheckpointer.shared {
            allowInUnitTests = false
            urlProvider = { SessionSnapshot.defaultUrl }
            gates = .live
        }
    }

    private func enqueueAsyncCheckpoint() {
        if let reason = gates.firstBlockReason() {
            lastBlockReason = reason
            return
        }
        lastBlockReason = nil
        let nextGen = checkpointGeneration + 1
        guard let snapshot = captureSnapshot(nextGen) else { return }
        checkpointGeneration = nextGen
        writer.enqueueAsync(snapshot: snapshot, to: urlProvider())
    }

    private func cancelPendingTimerOnly() {
        timerToken &+= 1
        pendingTimerCancel?()
        pendingTimerCancel = nil
    }

    static func defaultTimerScheduler(delay: Duration, fire: @escaping @MainActor () -> ()) -> SnapshotTimerCancel {
        let workItem = DispatchWorkItem {
            MainActor.assumeIsolated {
                fire()
            }
        }
        let components = delay.components
        let secsNanos = components.seconds.multipliedReportingOverflow(by: 1_000_000_000)
        let attoNanos = components.attoseconds / 1_000_000_000
        let totalNanos: Int
        if secsNanos.overflow {
            totalNanos = Int.max
        } else {
            let sum = secsNanos.partialValue.addingReportingOverflow(attoNanos)
            totalNanos = sum.overflow ? Int.max : Int(max(0, min(sum.partialValue, Int64(Int.max))))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(totalNanos), execute: workItem)
        return { workItem.cancel() }
    }
}
