import AppKit
import Common

struct ReadLayoutCommand: Command {
    let args: ReadLayoutCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    func run(_ env: CmdEnv, _ io: CmdIo) -> BinaryExitCode {
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        // One line, so the output fits the CLI's stdin line limit when piped into apply-layout
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder.encodeToString(target.workspace.layoutEnvelope).map { .succ(io.out($0)) }
            ?? .fail(io.err("Failed to encode JSON"))
    }
}

/// Identifies this server process. A layout read from an earlier server process is rejected by apply-layout.
@MainActor var serverInstanceId: String = UUID().uuidString

extension Workspace {
    @MainActor var layoutEnvelope: LayoutEnvelope {
        let root = LayoutSplit(rootTilingContainer)
        return LayoutEnvelope(
            version: LayoutEnvelope.currentVersion,
            serverInstance: serverInstanceId,
            workspace: name,
            token: root.token,
            root: root,
        )
    }
}
