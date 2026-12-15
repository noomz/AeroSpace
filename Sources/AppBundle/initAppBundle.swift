import AppKit
import Common
import Foundation

@MainActor public func initAppBundle() {
    Task.startUnstructured {
        initTerminationHandler()
        unsafe _isCli = false
        unsafe _isUnitTest = false
        initServerArgs()
        await waitForAccessibilityPermission_nonCancellable()
        // The default is 6 seconds. Change it to 1 second
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1)
        if isDebug {
            await toggleReleaseServerIfDebug(.off)
        }

        try await runStartupLifecycle(
            checkInitialLock: { readInitialScreenLockedState() },
            recoverPrivateSpace: { _ = PrivateSpace.recoverFromJournal() },
            loadConfig: {
                await bootstrapConfig_nonCancellable()
                _ = await reloadConfig_nonCancellable()
                unsafe _experimentalNativeTabs = config.experimentalNativeTabs
            },
            prepareSnapshot: { _ = SessionRestore.prepareFromDisk() },
            initObservers: { GlobalObserver.initObserver() },
            initWorkspaces: {
                Workspace.garbageCollectUnusedWorkspaces() // init workspaces
                for monitor in Monitor.all {
                    _ = monitor.getWorkspacesContainerOrCreate().children.filterIsInstance(of: Workspace.self)
                        .min()?
                        .focusWorkspace()
                }
                SessionRestore.applySavedVisibilityBeforeRegistration()
            },
            runRegistrationAndRestore: {
                await runHeavyCompleteRefreshSession(
                    .startup,
                    // It's important for the first initialization to be non cancellable
                    // to make sure that isStartup propagates to all places
                    assumeCancellable: false,
                    layoutWorkspaces: false,
                )
            },
            runInitialLayout: { restored in
                try await runLightSession(.startup, .forceRun) {
                    if !restored {
                        smartLayoutAtStartup()
                    }
                }
                if restored, !screenIsLocked {
                    globalFocus.windowOrNil?.nativeFocus()
                }
            },
            startSocketServer: { startUnixSocketServer() },
            runAfterStartupCommand: {
                if case .empty = config.afterStartupCommand { return }
                try await runLightSession(.startup, .forceRun) {
                    _ = await config.afterStartupCommand.run(.defaultEnv, .emptyStdin)
                }
            },
        )
    }
}

/// Ordered V71 startup lifecycle (1)–(10). Factored for unit testing of the readiness barrier and step order.
@MainActor func runStartupLifecycle(
    checkInitialLock: () -> Bool,
    recoverPrivateSpace: () -> (),
    loadConfig: () async -> (),
    prepareSnapshot: () -> (),
    initObservers: () -> (),
    initWorkspaces: () -> (),
    runRegistrationAndRestore: () async -> (),
    runInitialLayout: (_ restored: Bool) async throws -> (),
    startSocketServer: () -> (),
    runAfterStartupCommand: () async throws -> (),
) async throws {
    SessionRestore.beginLoading()
    // (1) Check initial lock state (CGSSessionScreenIsLocked)
    initializeScreenLockState(isLocked: checkInitialLock())
    // (2) Recover private Space journal before getOrCreate() can run
    recoverPrivateSpace()
    // Load config and latch experimentalNativeTabs
    await loadConfig()
    // (3) Load & validate SessionSnapshot into pre-registration index
    prepareSnapshot()
    // (4)-(6) Observers + non-cancellable startup registration + synchronous restore + normalize + silent event seed
    initObservers()
    initWorkspaces()
    await runRegistrationAndRestore()
    // (7) Initial workspace layout (skipping smartLayoutAtStartup() when restored)
    try await runInitialLayout(SessionRestore.didRestoreAtStartup)
    // (8) Latch immutable StartupSessionInfo and open the readiness barrier
    SessionRestore.finishStartup()
    // (9) Start Unix socket server only after startupPhase == .ready
    startSocketServer()
    // (10) Run after-startup-command
    try await runAfterStartupCommand()
    SnapshotCheckpointer.shared.noteCommittedSessionBoundary()
}

@MainActor private func bootstrapConfig_nonCancellable() async {
    let result = await reloadConfig_nonCancellable(forceConfigUrl: defaultConfigUrl)
    let msg = """
        Can't load default config. Your installation is probably corrupted.
        Please don't modify \(defaultConfigUrl.description.singleQuoted)

        \(result.stdout)
        """
    check(result.isOk, msg)
}

@MainActor
func smartLayoutAtStartup() {
    let workspace = globalFocus.workspace
    let root = workspace.rootTilingContainer
    switch root.children.count <= 3 {
        case true: root.layout = .tiles
        case false: root.layout = .accordion
    }
}

var isStartup: Bool { refreshSessionEvent?.isStartup == true }

struct ServerArgs: Sendable {
    var configLocation: String? = nil
    var isReadOnly: Bool = false
}

private let serverHelp = """
    USAGE: \(CommandLine.arguments.first ?? "AeroSpace.app/Contents/MacOS/AeroSpace") [<options>]

    OPTIONS:
      -h, --help              Print help
      -v, --version           Print AeroSpace.app version
      --config-path <path>    Config path. It will take priority over ~/.aerospace.toml
                              and ${XDG_CONFIG_HOME}/aerospace/aerospace.toml
      --read-only             Disable window management.
                              Useful if you want to use only debug-windows or other query commands.
    """

nonisolated(unsafe) private var _serverArgs = ServerArgs()
var serverArgs: ServerArgs { unsafe _serverArgs }
private func initServerArgs() {
    let args = CommandLine.arguments.slice(1...) ?? []
    if args.contains(where: { $0 == "-h" || $0 == "--help" }) {
        exit(EXIT_CODE_ZERO, out: serverHelp)
    }
    var index = 0
    while index < args.count {
        let current = args[index]
        index += 1
        switch current {
            case "--version", "-v":
                exit(EXIT_CODE_ZERO, out: "\(aeroSpaceAppVersion) \(gitHash)")
            case "--config-path":
                switch args.getOrNil(atIndex: index) {
                    case let arg?: unsafe _serverArgs.configLocation = arg
                    case nil: exit(EXIT_CODE_TWO, err: "Missing <path> in --config-path flag")
                }
                index += 1
            case "--read-only": // todo rename to '--disabled' and unite with disabled feature
                unsafe _serverArgs.isReadOnly = true
            case "-NSDocumentRevisionsDebugMode" where isDebug:
                // Skip Xcode CLI args.
                // Usually it's '-NSDocumentRevisionsDebugMode NO'/'-NSDocumentRevisionsDebugMode YES'
                while args.getOrNil(atIndex: index)?.starts(with: "-") == false { index += 1 }
            default:
                exit(EXIT_CODE_TWO, err: "Unrecognized flag \(args.first.orDie().singleQuoted)")
        }
    }
    if let path = serverArgs.configLocation, !FileManager.default.fileExists(atPath: path) {
        exit(EXIT_CODE_TWO, err: "\(path) doesn't exist")
    }
}
