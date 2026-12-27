import AppKit
import Common

@MainActor var screenSleepWakeInProgress = false
@MainActor private var screenSleepWakeTask: Task<Void, any Error>? = nil
private let screenSleepWakeSettleDelay: Duration = .milliseconds(1000)

enum GlobalObserver {
    private static func onNotif(_ notification: Notification) {
        let bundleId = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier

        // #lockscreen
        // Third line of defence against lock screen window. See: closedWindowsCache
        // Second and third lines of defence are technically needed only to avoid potential flickering
        if bundleId == lockScreenAppBundleId {
            return
        }

        let notifName = notification.name.rawValue
        Task.startUnstructured { @MainActor in
            dispatchNotification(notifName: notifName, bundleId: bundleId)
        }
    }

    @MainActor
    @discardableResult
    static func dispatchNotification(notifName: String, bundleId: String?) -> Bool {
        if startupPhase != .ready { return false }
        if !TrayMenuModel.shared.isEnabled { return false }
        if notifName == NSWorkspace.didActivateApplicationNotification.rawValue,
           ignoreFocusFromAppIfNeeded(bundleId: bundleId)
        {
            return false
        }
        if notifName == NSWorkspace.didActivateApplicationNotification.rawValue {
            scheduleCancellableCompleteRefreshSession(.globalObserver(notifName), optimisticallyPreLayoutWorkspaces: true)
        } else {
            scheduleCancellableCompleteRefreshSession(.globalObserver(notifName))
        }
        return true
    }

    private static func onHideApp(_ notification: Notification) {
        let notifName = notification.name.rawValue
        Task.startUnstructured { @MainActor in
            if startupPhase != .ready { return }
            guard let token: RunSessionGuard = .isServerEnabled else { return }
            try await runLightSession(.globalObserver(notifName), token) {
                if config.automaticallyUnhideMacosHiddenApps {
                    if let w = prevFocus?.windowOrNil,
                       w.macAppUnsafe.nsApp.isHidden,
                       // "Hide others" (cmd-alt-h) -> don't force focus
                       // "Hide app" (cmd-h) -> force focus
                       MacApp.allAppsMap.values.count(where: { $0.nsApp.isHidden }) == 1
                    {
                        // Force focus
                        _ = w.focusWindow()
                        w.nativeFocus()
                    }
                    for app in MacApp.allAppsMap.values {
                        app.nsApp.unhide()
                    }
                }
            }
        }
    }

    private static func onScreenSleepWake(_ notification: Notification) {
        let notifName = notification.name.rawValue
        let isSleepNotification = notification.name == NSWorkspace.screensDidSleepNotification
        Task.startUnstructured { @MainActor in
            if startupPhase != .ready { return }
            screenSleepWakeInProgress = true
            cancelCancellableCompleteRefreshSession()
            screenSleepWakeTask?.cancel()
            if isSleepNotification { return }
            screenSleepWakeTask = Task.startUnstructured { @MainActor in
                try? await Task.sleep(for: screenSleepWakeSettleDelay)
                if Task.isCancelled { return }
                screenSleepWakeInProgress = false
                scheduleCancellableCompleteRefreshSession(.globalObserver(notifName))
            }
        }
    }

    @MainActor
    static func initObserver() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main, using: onNotif)
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main, using: onNotif)
        nc.addObserver(forName: NSWorkspace.didHideApplicationNotification, object: nil, queue: .main, using: onHideApp)
        nc.addObserver(forName: NSWorkspace.didUnhideApplicationNotification, object: nil, queue: .main, using: onNotif)
        nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: onNotif)
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main, using: onNotif)
        nc.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main,
            using: onScreenSleepWake,
        )
        nc.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main,
            using: onScreenSleepWake,
        )

        // A resolution, arrangement or Dock/menu-bar change can move no window, so no AX event would refresh
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main,
            using: onNotif,
        )

        // Lock screen makes all windows "die" from the accessibility API point of view. See: closedWindowsCache
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in
            Task.startUnstructured { @MainActor in onScreenLocked() }
        }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { _ in
            Task.startUnstructured { @MainActor in
                onScreenUnlocked()
                guard startupPhase == .ready, TrayMenuModel.shared.isEnabled else { return }
                scheduleCancellableCompleteRefreshSession(.globalObserver("com.apple.screenIsUnlocked"))
                // A workspace that still waits for a window that closed behind the lock is laid out once the wait ends
                try? await Task.sleep(for: windowsReturnHoldCap)
                guard startupPhase == .ready else { return }
                scheduleCancellableCompleteRefreshSession(.globalObserver("com.apple.screenIsUnlocked"))
            }
        }

        NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { _ in
            guard let token: RunSessionGuard = .isServerEnabled else { return }
            // todo reduce number of refreshSession in the callback
            //  resetManipulatedWithMouseIfPossible might call its own refreshSession
            //  The end of the callback calls refreshSession
            Task.startUnstructured { @MainActor in
                if startupPhase != .ready { return }
                try await resetManipulatedWithMouseIfPossible()
                let mouseLocation = mouseLocation
                let clickedMonitor = mouseLocation.monitorApproximation
                switch true {
                    // Detect clicks on desktop of different monitors
                    case clickedMonitor.visibleRect.contains(mouseLocation) && clickedMonitor.visibleWorkspace != globalFocus.workspace:
                        _ = try await runLightSession(.globalObserverLeftMouseUp, token) {
                            clickedMonitor.visibleWorkspace.focusWorkspace()
                        }
                    // Detect close button clicks for unfocused windows. Yes, kAXUIElementDestroyedNotification is that unreliable
                    //  And trigger new window detection that could be delayed due to mouseDown event
                    default:
                        scheduleCancellableCompleteRefreshSession(.globalObserverLeftMouseUp)
                }
            }
        }
    }
}
