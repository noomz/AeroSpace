import AppKit
import Common

/// Per-element AX message timeout, in seconds (adapted from AeroSpork `axMessagingTimeout`).
/// The AX default is 6s; upstream already sets 1s on the system-wide element
/// (`initAppBundle.swift`), which is only a process-wide default, so apply it to each
/// app element and each window element we hold. 1s is ~100x a healthy AX round trip
/// (single-digit ms even for slow Electron apps), so it cannot fail a responsive app,
/// while bounding a wedged one to 1s instead of 6s.
private let axMessagingTimeout: Float = 1.0

// Potential alternative implementation
// https://github.com/swiftlang/swift-evolution/blob/main/proposals/0392-custom-actor-executors.md
// (only available since #macos14)
final class MacApp: AbstractApp {
    /*conforms*/ let pid: Int32
    /*conforms*/ let rawAppBundleId: String?
    let appId: KnownBundleId?
    let nsApp: NSRunningApplication
    private let axApp: ThreadGuardedValue<AXUIElement>
    private let appAxSubscriptions: ThreadGuardedValue<[AxSubscription]> // keep subscriptions in memory
    private let windows: ThreadGuardedValue<[UInt32: AxWindow]> = .init([:])
    private var windowsCount = 0
    var lastFocusedNativeWindowOpaqueId: OpaqueWindowId? = nil
    private var thread: Thread?
    private var setFrameJobs: [OpaqueWindowId: RunLoopJob] = [:]
    private var windowIdMapping = BiDictionary<OpaqueWindowId, UInt32>()
    @MainActor private static var focusJob: RunLoopJob? = nil

    /*conforms*/ var name: String? { nsApp.localizedName }
    /*conforms*/ var execPath: String? { nsApp.executableURL?.path }
    /*conforms*/ var bundlePath: String? { nsApp.bundleURL?.path }

    // todo think if it's possible to integrate this global mutable state to https://github.com/nikitabobko/AeroSpace/issues/1215
    //      and make deinitialization automatic in deinit
    @MainActor static var allAppsMap: [pid_t: MacApp] = [:]
    @MainActor private static var wipPids: [pid_t: AwaitableOneTimeBroadcastLatch] = [:]

    /// Negative cache for pids whose subscribe came back empty (adapted from AeroSpork).
    /// `refreshAllAndGetAliveWindowIds` calls `getOrRegister` for every app on every refresh,
    /// and a failed registration leaves nothing in `allAppsMap` -- so an unsubscribable app
    /// used to cost a fresh Thread + AXObserverCreate on every refresh, forever. Backoff:
    /// 1s, doubling to a 30s ceiling (~1 probe/30s instead of ~20/s). Keyed with launchDate
    /// so pid reuse cannot hide a brand-new process behind a stale backoff.
    @MainActor private static var failedPids: [pid_t: (nextAttempt: ContinuousClock.Instant, backoff: Duration, launchDate: Date?)] = [:]
    private static let registrationRetryMinDelay: Duration = .seconds(1)
    private static let registrationRetryMaxDelay: Duration = .seconds(30)

    private init(
        _ nsApp: NSRunningApplication,
        _ axApp: AXUIElement,
        _ axSubscriptions: [AxSubscription],
        _ thread: Thread,
    ) {
        self.nsApp = nsApp
        self.axApp = .init(axApp)
        self.pid = nsApp.processIdentifier
        self.rawAppBundleId = nsApp.bundleIdentifier
        self.appId = nsApp.bundleIdentifier.flatMap { KnownBundleId.init(rawValue: $0) }
        assert(!axSubscriptions.isEmpty)
        self.appAxSubscriptions = .init(axSubscriptions)
        self.thread = thread
    }

    @MainActor @discardableResult static func getOrRegister(_ nsApp: NSRunningApplication) async throws -> MacApp? {
        // Don't perceive any of the lock screen windows as real windows
        // Otherwise, false positive ax notifications might trigger that lead to gcWindows
        if nsApp.bundleIdentifier == lockScreenAppBundleId { return nil }
        let pid = nsApp.processIdentifier
        // AX requests crash if you send them to yourself
        if pid == myPid { return nil }

        if let existing = allAppsMap[pid] { return existing }
        try checkCancellation(.cancellable)
        if let wip = wipPids[pid] {
            try await wip.await(.cancellable)
            return allAppsMap[pid]
        }
        if let failure = failedPids[pid] {
            if failure.launchDate != nsApp.launchDate {
                failedPids.removeValue(forKey: pid) // pid reuse: discard the dead process's backoff
            } else if ContinuousClock.now < failure.nextAttempt {
                return nil
            }
        }
        let launchDate = nsApp.launchDate
        let wip = AwaitableOneTimeBroadcastLatch()
        wipPids[pid] = wip

        let thread = Thread {
            $axTaskLocalAppThreadToken.withValue(AxAppThreadToken(pid: pid, idForDebug: nsApp.idForDebug)) {
                let axApp = AXUIElementCreateApplication(nsApp.processIdentifier)
                _ = AXUIElementSetMessagingTimeout(axApp, axMessagingTimeout)
                let handlers: HandlerToNotifKeyMapping = unsafe [
                    (refreshObs, [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification] + (experimentalNativeTabs ? [kAXMainWindowChangedNotification] : [])),
                ]
                let job = RunLoopJob(.cancellable)
                let (app, isApiDisabled): (MacApp?, Bool) = switch try? unsafe AxSubscription.bulkSubscribe(nsApp, axApp, job, handlers) {
                    case .success(let subscriptions): (MacApp(nsApp, axApp, subscriptions, Thread.current), false)
                    // AXIsProcessTrusted() keeps returning true in this state. E.g. after the app bundle is replaced on disk
                    case .failure(let error): (nil, error == .apiDisabled)
                    case nil: (nil, false)
                }
                let isGood = app != nil

                let appAxSubscriptionsThreadGuarded = app?.appAxSubscriptions
                let windowsThreadGuarded = app?.windows
                let axAppThreadGuarded = app?.axApp

                Task.startUnstructured { @MainActor in
                    if isApiDisabled { TrayMenuModel.shared.isAxApiDisabled = true }
                    allAppsMap[pid] = app
                    if app != nil {
                        failedPids.removeValue(forKey: pid)
                    } else {
                        let backoff = failedPids[pid].map { min($0.backoff * 2, registrationRetryMaxDelay) } ?? registrationRetryMinDelay
                        failedPids[pid] = (nextAttempt: ContinuousClock.now + backoff, backoff: backoff, launchDate: launchDate)
                    }
                    wipPids[pid] = nil
                    await wip.signalToAll()
                }
                if isGood {
                    CFRunLoopRun()

                    // Destroy AX objects in reverse order of their creation
                    appAxSubscriptionsThreadGuarded?.destroy()
                    windowsThreadGuarded?.destroy()
                    axAppThreadGuarded?.destroy()
                }
            }
        }
        thread.name = "AxAppThread \(nsApp.idForDebug)"
        thread.start()

        try await wip.await(.cancellable)
        return allAppsMap[pid]
    }

    func nativeWindowId(of windowId: OpaqueWindowId) -> UInt32? { experimentalNativeTabs ? windowIdMapping.forward[windowId] : UInt32.init(windowId.rawId) }

    func opaqueWindowId(of nativeWindowId: UInt32) -> OpaqueWindowId? { experimentalNativeTabs ? windowIdMapping.backward[nativeWindowId] : OpaqueWindowId(UInt64(nativeWindowId)) }

    @MainActor private func getOrRegisterOpaqueWindowId(_ nativeWindowId: UInt32) -> OpaqueWindowId {
        if !experimentalNativeTabs { return OpaqueWindowId(UInt64(nativeWindowId)) }
        if let existing = windowIdMapping.backward[nativeWindowId] { return existing }
        let windowId = OpaqueWindowId.nextUniqId()
        windowIdMapping.put(windowId, nativeWindowId)
        return windowId
    }

    func closeAndUnregisterAxWindow(_ windowId: OpaqueWindowId) {
        if serverArgs.isReadOnly { return }
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        guard let nativeWindowId = nativeWindowId(of: windowId) else { return }
        _ = withWindowAsync(windowId, .cancellable) { [windows] window, job in
            guard let closeButton = window.getIndividual(Ax.closeButtonAttr).valueOrNil() else { return }
            if AXUIElementPerformAction(closeButton.cast, kAXPressAction as CFString) == .success {
                windows.threadGuarded.removeValue(forKey: nativeWindowId)
            }
        }
    }

    func getAxSize(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> CGSize? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.sizeAttr).valueOrNil()
        }
    }

    // todo merge together with detectNewWindows
    func getFocusedWindow(_ cm: CancellationMode) async throws -> Window? {
        let nativeWindowId = try await thread?.runInLoop(cm) { [nsApp, axApp, windows] (job) -> UInt32? in
            guard let axApp = axApp.threadGuardedIfAlive else { return nil }
            guard var windowsValue = windows.threadGuardedIfAlive else { return nil }
            let window = try axApp.getIndividual(Ax.focusedWindowAttr).valueOrNil()
                .flatMap { try windowsValue.getOrRegisterAxWindow(windowId: $0.windowId, $0.ax.cast, nsApp, job) }
            windows.threadGuarded = windowsValue
            return window?.windowId
        }
        guard let nativeWindowId else { return nil }
        return try await MacWindow.getOrRegister(windowId: getOrRegisterOpaqueWindowId(nativeWindowId), macApp: self)
    }

    @MainActor func nativeFocus(_ windowId: OpaqueWindowId) {
        if serverArgs.isReadOnly { return }
        MacApp.focusJob?.cancel()
        // Performance optimization. If possible avoid doing AX requests
        // (important for apps which are slow at responding even such basic AX requests. E.g. Godot)
        // Beware of the macOS bug: https://github.com/nikitabobko/AeroSpace/issues/101
        if (!NSScreen.screensHaveSeparateSpaces || globalUnsortedMonitorInfos.count == 1) &&
            (lastFocusedNativeWindowOpaqueId == windowId || windowsCount == 1)
        {
            if #available(macOS 14, *) {
                nsApp.activate()
            } else {
                // Deprecated since #macos14
                nsApp.activate(options: .activateIgnoringOtherApps)
            }
            // The macOS bug needs two displays, and a parking display counts: another window of the app can come back from it
            // above this one. Still activate first, or macOS keeps the old app's window on top until the raise
            if !VirtualDisplay.activeScreenIds().isEmpty { raiseAsync() }
        } else {
            raiseAsync()
        }
        func raiseAsync() {
            MacApp.focusJob = withWindowAsync(windowId, .cancellable) { [nsApp] window, _ in raiseAndActivate(window, nsApp) }
        }
    }

    /// Returns once the window is raised and the app is asked to activate
    @MainActor func nativeFocusAndWait(_ windowId: OpaqueWindowId) async throws {
        if serverArgs.isReadOnly { return }
        MacApp.focusJob?.cancel()
        try await withWindow(windowId, .cancellable) { [nsApp] window, _ in raiseAndActivate(window, nsApp) }
    }

    func setAxFrame(_ windowId: OpaqueWindowId, _ topLeft: Point?, _ size: CGSize?) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId, .cancellable) { [axApp] window, job in
            try setFrame(app: axApp.threadGuarded, window: window, topLeft, size, job)
        }
    }

    @discardableResult
    func setAxFrameForTermination(
        _ windowId: OpaqueWindowId,
        _ topLeft: Point?,
        _ size: CGSize?,
        timeout: DispatchTime = .now() + TerminationCoordinator.defaultShutdownBudget,
    ) -> Bool {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        guard let nativeWindowId = nativeWindowId(of: windowId) else { return true }
        return TerminationAxDispatch.wait(on: thread, timeout: timeout) { [windows, axApp] job in
            guard let windows = windows.threadGuardedIfAlive,
                  let axApp = axApp.threadGuardedIfAlive,
                  let window = windows[nativeWindowId]
            else { return }
            try? setFrame(app: axApp, window: window.ax, topLeft, size, job)
        }
    }

    func getAxWindowsCount(_ cm: CancellationMode) async throws -> Int? {
        try await thread?.runInLoop(cm) { [axApp] job in
            axApp.threadGuardedIfAlive?.getIndividual(Ax.windowsAttr).valueOrNil()?.count
        }
    }

    func getAxRect(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> Rect? {
        try await withWindow(windowId, cm) { window, _ in
            AppBundle::getAxRect(window: window)
        }
    }

    func getAxRectForTermination(
        _ windowId: OpaqueWindowId,
        timeout: DispatchTime = .now() + TerminationCoordinator.defaultShutdownBudget,
    ) -> Rect? {
        guard let nativeWindowId = nativeWindowId(of: windowId) else { return nil }
        return TerminationAxDispatch.get(on: thread, timeout: timeout) { [windows] _ in
            guard let windows = windows.threadGuardedIfAlive,
                  let window = windows[nativeWindowId]
            else { return nil }
            return AppBundle::getAxRect(window: window.ax)
        }
    }

    func isWindowHeuristic(_ windowId: OpaqueWindowId, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> ResOrTimeout<Bool> {
        return try await withWindow(windowId, cm) { [nsApp, axApp, appId] window, job in
            window.isWindowHeuristic(axApp: axApp.threadGuarded, appId, nsApp.activationPolicy, windowLevel)
        } ?? .res(false)
    }

    func getAxUiElementWindowType(_ windowId: OpaqueWindowId, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> ResOrTimeout<AxUiElementWindowType> {
        return try await withWindow(windowId, cm) { [nsApp, axApp, appId] window, job in
            window.getWindowType(axApp: axApp.threadGuarded, appId, nsApp.activationPolicy, windowLevel)
        } ?? .res(.window)
    }

    func isDialogHeuristic(_ windowId: OpaqueWindowId, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> ResOrTimeout<Bool> {
        try await withWindow(windowId, cm) { [appId] window, job in
            window.isDialogHeuristic(appId, windowLevel)
        } ?? .res(false)
    }

    func setNativeFullscreen(_ windowId: OpaqueWindowId, _ value: Bool) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId, .cancellable) { window, job in
            window.set(Ax.isFullscreenAttr, value)
        }
    }

    func setNativeMinimized(_ windowId: OpaqueWindowId, _ value: Bool) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId, .cancellable) { window, job in
            window.set(Ax.minimizedAttr, value)
        }
    }

    func dumpWindowAxInfo(windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> [String: Json] {
        try await withWindow(windowId, cm) { window, job in
            dumpAxRecursive(window, .window)
        } ?? [:]
    }

    func dumpAppAxInfo(_ cm: CancellationMode) async throws -> [String: Json] {
        try await thread?.runInLoop(cm) { [axApp] job in
            guard let axApp = axApp.threadGuardedIfAlive else { return [:] }
            return dumpAxRecursive(axApp, .app)
        } ?? [:]
    }

    func getAxTitle(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> String? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.titleAttr).valueOrNil()
        }
    }

    func isMacosNativeFullscreen(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> Bool? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.isFullscreenAttr).valueOrNil()
        }
    }

    func isMacosNativeMinimized(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> Bool? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.minimizedAttr).valueOrNil()
        }
    }

    func getMacosWindowNativeState(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> MacosWindowNativeState? {
        try await withWindow(windowId, cm) { window, job in
            let (isFullscreen, isMinimized) = window.getMultiple(Ax.isFullscreenAttr, Ax.minimizedAttr, stopOnError: false)
            if isFullscreen.valueOrNil() == true { return .nativeFullscreen }
            if isMinimized.valueOrNil() == true { return .nativeMinimized }
            return .normal
        }
    }

    @MainActor func getWindowLevel(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> MacOsWindowLevel? {
        guard let nativeWindowId = nativeWindowId(of: windowId) else { return nil }
        return try await AppBundle::getWindowLevel(forNativeId: nativeWindowId, cm)
    }

    @MainActor static func refreshAllAndGetAliveWindowIds(
        frontmostAppBundleId: String?,
    ) async throws -> [MacApp: ResOrTimeout<[OpaqueWindowId: WindowLifeStatus]>] {
        let state = signposter.beginInterval(#function)
        defer { signposter.endInterval(#function, state) }
        for app in MacApp.allAppsMap.values { // gc dead apps
            try checkCancellation(.cancellable)
            if app.nsApp.isTerminated {
                await app.destroy()
            }
        }
        return try await withThrowingTaskGroup(
            of: (MainActorRef<MacApp>, ResOrTimeout<[OpaqueWindowId: WindowLifeStatus]>).self,
            returning: [MacApp: ResOrTimeout<[OpaqueWindowId: WindowLifeStatus]>].self,
        ) { group in
            @MainActor func refreshTheApp(_ app: MacApp) {
                group.addTask { @Sendable @MainActor in
                    return (MainActorRef.init(app), try await app.refreshAndGetAliveWindowIds(frontmostAppBundleId: frontmostAppBundleId))
                }
            }
            // Register new apps
            for nsApp in NSWorkspace.shared.runningApplications {
                try checkCancellation(.cancellable)
                if nsApp.activationPolicy == .regular, let app = try await MacApp.getOrRegister(nsApp) {
                    refreshTheApp(app)
                }
            }
            for app in MacApp.allAppsMap.values {
                try checkCancellation(.cancellable)
                // "About this Mac" window, TouchID, and a lot of other utility windows
                // We don't monitor them actively as we do for regular apps, but if a window of one of those utility
                // apps got focused it will end up in allAppsMap
                if app.nsApp.activationPolicy != .regular {
                    refreshTheApp(app)
                }
            }
            var result: [MacApp: ResOrTimeout<[OpaqueWindowId: WindowLifeStatus]>] = [:]
            for try await (macAppRef, windowIds) in group {
                result[macAppRef.value] = windowIds
            }
            return result
        }
    }

    @MainActor private func refreshAndGetAliveWindowIds(frontmostAppBundleId: String?) async throws -> ResOrTimeout<[OpaqueWindowId: WindowLifeStatus]> {
        if nsApp.isTerminated {
            await destroy()
            return .res([:])
        }
        guard let thread else { return .res([:]) }
        let refreshed = try await thread
            .runInLoop(.cancellable) { [nsApp, windows, axApp, bgTabsScheduledForPrune] (job) -> ResOrTimeout<([UInt32: WindowLifeStatus], [UInt32: AxNativeTabGroupFingerprint])> in
                guard let windowsValue = windows.threadGuardedIfAlive else { return .res(([:], [:])) }
                guard let axApp = axApp.threadGuardedIfAlive else { return .res(([:], [:])) }
                let axWindows: [WindowIdAndAxUiElement]
                switch axApp.getIndividual(Ax.windowsAttr) {
                    case .res(let it): axWindows = it ?? []
                    case .timeout: return .timeout
                }
                var aliveOrInvisible: [UInt32: AxWindow] = windowsValue.filter { !bgTabsScheduledForPrune.contains($0.key) }
                var aliveWindowIds: Set<UInt32> = []
                // #lockscreen
                // Second line of defence against lock screen. See the first line of defence: closedWindowsCache
                // Second and third lines of defence are technically needed only to avoid potential flickering
                if frontmostAppBundleId != lockScreenAppBundleId {
                    aliveOrInvisible = try aliveOrInvisible.filter {
                        try job.checkCancellation()
                        return switch $0.value.ax.containingNativeWindowId() {
                            case .res(_?), .timeout: true
                            case .res(nil): false
                        }
                    }
                }

                for (id, window) in axWindows {
                    try job.checkCancellation()
                    try aliveOrInvisible.getOrRegisterAxWindow(windowId: id, window, nsApp, job)
                    aliveWindowIds.insert(id)
                }

                windows.threadGuarded = aliveOrInvisible
                return .res((
                    aliveOrInvisible.keys.associate(with: { it in !experimentalNativeTabs || aliveWindowIds.contains(it) ? .alive : .invisible }),
                    aliveOrInvisible.mapValues(\.fingerprint),
                ))
            }
        guard case .res((var aliveOrInvisible, let fingerprints)) = refreshed else { return .timeout }
        bgTabsScheduledForPrune = []
        windowsCount = aliveOrInvisible.count

        nonidempotentNativeTabSwapHeuristic(&aliveOrInvisible, fingerprints)

        var aliveOrInvisibleMap: [OpaqueWindowId: WindowLifeStatus] = [:]
        for (id, lifeStatus) in aliveOrInvisible {
            aliveOrInvisibleMap[getOrRegisterOpaqueWindowId(id)] = lifeStatus
        }
        for windowId in setFrameJobs.keys {
            if !aliveOrInvisibleMap.keys.contains(windowId) {
                setFrameJobs.removeValue(forKey: windowId)?.cancel()
            }
        }
        windowIdMapping.removeAll { windowId, _ in
            aliveOrInvisibleMap[windowId] == nil && MacWindow.allWindowsMap[windowId] == nil && !isInClosedWindowsCache(windowId)
        }
        return .res(aliveOrInvisibleMap)
    }

    private var bgTabsScheduledForPrune: Set<UInt32> = []
    private var lifeStatusesOfLastRefresh: [UInt32: WindowLifeStatus] = [:]
    private var fingerprintsOfLastRefresh: [UInt32: AxNativeTabGroupFingerprint] = [:]
    @MainActor private func nonidempotentNativeTabSwapHeuristic(
        _ aliveOrInvisible: inout [UInt32: WindowLifeStatus],
        _ fingerprints: [UInt32: AxNativeTabGroupFingerprint],
    ) {
        if !experimentalNativeTabs { return }
        let noLongerAlive = lifeStatusesOfLastRefresh.filter { (id, lifeStatus) in lifeStatus == .alive && aliveOrInvisible[id] != .alive }
        let becameAlive = aliveOrInvisible.filter { (id, lifeStatus) in lifeStatus == .alive && lifeStatusesOfLastRefresh[id] != .alive }
        if let backgroundTabId = noLongerAlive.singleOrNil()?.key,
           let frontmostTabId = becameAlive.singleOrNil()?.key,
           let backgroundTabFingerprint = fingerprintsOfLastRefresh[backgroundTabId],
           backgroundTabFingerprint == fingerprints[frontmostTabId]
        {
            let tabGroupWindowId = getOrRegisterOpaqueWindowId(backgroundTabId)
            windowIdMapping.put(tabGroupWindowId, frontmostTabId)
            aliveOrInvisible[backgroundTabId] = nil
            bgTabsScheduledForPrune.insert(backgroundTabId)
        }

        lifeStatusesOfLastRefresh = aliveOrInvisible
        fingerprintsOfLastRefresh = fingerprints
    }

    private func destroy() async {
        _ = await Task.startUnstructured { @MainActor [pid] in _ = MacApp.allAppsMap.removeValue(forKey: pid) }.result
        for (_, job) in setFrameJobs {
            job.cancel()
        }
        setFrameJobs = [:]
        thread?.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { job in CFRunLoopStop(CFRunLoopGetCurrent()) }
        thread = nil // Disallow all future job submissions
    }

    private func withWindow<T>(
        _ windowId: OpaqueWindowId,
        _ cm: CancellationMode,
        _ body: @Sendable @escaping (AXUIElement, RunLoopJob) throws -> T?,
    ) async throws -> T? {
        guard let nativeWindowId = nativeWindowId(of: windowId) else { return nil }
        return try await thread?.runInLoop(cm) { [windows] job in
            guard let windows = windows.threadGuardedIfAlive else { return nil }
            guard let window = windows[nativeWindowId] else { return nil }
            return try body(window.ax, job)
        }
    }

    private func withWindowAsync(_ windowId: OpaqueWindowId, _ cm: CancellationMode, _ body: @Sendable @escaping (AXUIElement, RunLoopJob) throws -> ()) -> RunLoopJob {
        guard let nativeWindowId = nativeWindowId(of: windowId) else { return .cancelled }
        return thread?.runInLoopAsync(job: RunLoopJob(cm)) { [windows] job in
            guard let windows = windows.threadGuardedIfAlive else { return }
            guard let window = windows[nativeWindowId] else { return }
            try? body(window.ax, job)
        } ?? .cancelled
    }
}

// Raise firstly to make sure that by the time we activate the app, the window would be already on top
private func raiseAndActivate(_ window: AXUIElement, _ nsApp: NSRunningApplication) {
    window.set(Ax.isMainAttr, true)
    AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    if #available(macOS 14, *) {
        nsApp.activate()
    } else {
        // Deprecated since #macos14
        nsApp.activate(options: .activateIgnoringOtherApps)
    }
}

// periphery:ignore - Equatable
private struct AxNativeTabGroupFingerprint: Equatable, Sendable {
    var axSubrole: String
    var hasCloseButton: Bool
    var hasFullscreenButton: Bool
    var hasMinimizeButton: Bool
}

private final class AxWindow {
    let windowId: UInt32
    let ax: AXUIElement
    let fingerprint: AxNativeTabGroupFingerprint
    // periphery:ignore
    private let axSubscriptions: [AxSubscription] // keep subscriptions in memory

    private init(windowId: UInt32, _ ax: AXUIElement, _ fingerprint: AxNativeTabGroupFingerprint, _ axSubscriptions: [AxSubscription]) {
        self.windowId = windowId
        self.ax = ax
        self.fingerprint = fingerprint
        assert(!axSubscriptions.isEmpty)
        self.axSubscriptions = axSubscriptions
    }

    static func new(windowId: UInt32, _ ax: AXUIElement, _ nsApp: NSRunningApplication, _ job: RunLoopJob) throws -> AxWindow? {
        _ = AXUIElementSetMessagingTimeout(ax, axMessagingTimeout)
        let (subrole, closeButton, fullscreenButton, minimizeButton) = ax.getMultiple(
            Ax.subroleAttr,
            Ax.closeButtonAttr,
            Ax.fullscreenButtonAttr,
            Ax.minimizeButtonAttr,
            stopOnError: false,
        )
        guard case .res(let subrole) = subrole,
              case .res(let closeButton) = closeButton,
              case .res(let fullscreenButton) = fullscreenButton,
              case .res(let minimizeButton) = minimizeButton
        else { return nil }
        let fingerprint = AxNativeTabGroupFingerprint(
            axSubrole: subrole ?? "",
            hasCloseButton: closeButton != nil,
            hasFullscreenButton: fullscreenButton != nil,
            hasMinimizeButton: minimizeButton != nil,
        )
        let handlers: HandlerToNotifKeyMapping = unsafe [
            (refreshObs, [kAXUIElementDestroyedNotification, kAXWindowDeminiaturizedNotification, kAXWindowMiniaturizedNotification]),
            (movedObs, [kAXMovedNotification]),
            (resizedObs, [kAXResizedNotification]),
        ]
        return switch try unsafe AxSubscription.bulkSubscribe(nsApp, ax, job, handlers) {
            case .success(let subscriptions): AxWindow(windowId: windowId, ax, fingerprint, subscriptions)
            case .failure: nil
        }
    }
}

extension [UInt32: AxWindow] {
    @discardableResult fileprivate mutating func getOrRegisterAxWindow(
        windowId id: UInt32,
        _ axWindow: AXUIElement,
        _ nsApp: NSRunningApplication,
        _ job: RunLoopJob,
    ) throws -> AxWindow? {
        if let existing = self[id] { return existing }
        // Delay new window detection if mouse is down
        // It helps with apps that allow dragging their tabs out to create new windows
        // https://github.com/nikitabobko/AeroSpace/issues/1001
        if isLeftMouseButtonDown { return nil }

        if let window = try AxWindow.new(windowId: id, axWindow, nsApp, job) {
            self[id] = window
            return window
        } else {
            return nil
        }
    }
}

private func getAxRect(window: AXUIElement) -> Rect? {
    let (topLeftCorner, size) = window.getMultiple(Ax.topLeftCornerAttr, Ax.sizeAttr, stopOnError: true)
    guard let topLeftCorner = topLeftCorner.valueOrNil(), let size = size.valueOrNil() else { return nil }
    return Rect(topLeftX: topLeftCorner.x, topLeftY: topLeftCorner.y, width: size.width, height: size.height)
}

protocol AxFrameWindowIO {
    func getTopLeftCorner() -> Point?
    func getSize() -> CGSize?
    func getTopLeftAndSize() -> (Point?, CGSize?)
    func setTopLeftCorner(_ point: Point)
    func setSize(_ size: CGSize)
}

protocol AxAppAnimationIO {
    func isEnhancedUserInterfaceEnabled() -> Bool
    func setEnhancedUserInterface(_ enabled: Bool)
}

extension AXUIElement: AxFrameWindowIO {
    func getTopLeftCorner() -> Point? { getIndividual(Ax.topLeftCornerAttr).valueOrNil() }
    func getSize() -> CGSize? { getIndividual(Ax.sizeAttr).valueOrNil() }
    func getTopLeftAndSize() -> (Point?, CGSize?) {
        let (pos, sz) = getMultiple(Ax.topLeftCornerAttr, Ax.sizeAttr, stopOnError: false)
        return (pos.valueOrNil(), sz.valueOrNil())
    }
    func setTopLeftCorner(_ point: Point) { set(Ax.topLeftCornerAttr, point) }
    func setSize(_ size: CGSize) { set(Ax.sizeAttr, size) }
}

extension AXUIElement: AxAppAnimationIO {
    func isEnhancedUserInterfaceEnabled() -> Bool {
        getIndividual(Ax.enhancedUserInterfaceAttr).valueOrNil() == true
    }
    func setEnhancedUserInterface(_ enabled: Bool) {
        set(Ax.enhancedUserInterfaceAttr, enabled)
    }
}

/// True when the window already sits at the requested frame (within < 1 pt per requested
/// component), so `setFrame` can return before `disableAnimations` and perform zero AX writes.
func isFrameSatisfied<W: AxFrameWindowIO>(_ window: W, _ topLeft: Point?, _ size: CGSize?) -> Bool {
    switch (topLeft, size) {
        case (nil, nil): return true
        case (let topLeft?, nil):
            guard let actual = window.getTopLeftCorner() else { return false }
            return abs(actual.x - topLeft.x) < 1 && abs(actual.y - topLeft.y) < 1
        case (nil, let size?):
            guard let actual = window.getSize() else { return false }
            return abs(actual.width - size.width) < 1 && abs(actual.height - size.height) < 1
        case (let topLeft?, let size?):
            let (pos, sz) = window.getTopLeftAndSize()
            guard let pos, let sz else { return false }
            return abs(pos.x - topLeft.x) < 1 && abs(pos.y - topLeft.y) < 1 && abs(sz.width - size.width) < 1 && abs(sz.height - size.height) < 1
    }
}

func setFrame<A: AxAppAnimationIO, W: AxFrameWindowIO>(
    app: A,
    window: W,
    _ topLeft: Point?,
    _ size: CGSize?,
    _ job: RunLoopJob,
) throws {
    try job.checkCancellation()
    if isFrameSatisfied(window, topLeft, size) { return }
    try disableAnimations(app: app, job) {
        // Set size and then the position. The order is important https://github.com/nikitabobko/AeroSpace/issues/143
        //                                                        https://github.com/nikitabobko/AeroSpace/issues/335
        if let size { window.setSize(size) }
        try job.checkCancellation()
        if let topLeft { window.setTopLeftCorner(topLeft) } else { return }
        try job.checkCancellation()
        if let size { window.setSize(size) }
    }
}

// Some undocumented magic
// References: https://github.com/koekeishiya/yabai/commit/3fe4c77b001e1a4f613c26f01ea68c0f09327f3a
//             https://github.com/rxhanson/Rectangle/pull/285
private func disableAnimations<A: AxAppAnimationIO, T>(app: A, _ job: RunLoopJob, _ body: () throws -> T) throws -> T {
    let wasEnabled = app.isEnhancedUserInterfaceEnabled()
    if wasEnabled {
        app.setEnhancedUserInterface(false)
    }
    defer {
        if wasEnabled {
            app.setEnhancedUserInterface(true)
        }
    }
    try job.checkCancellation()
    return try body()
}
