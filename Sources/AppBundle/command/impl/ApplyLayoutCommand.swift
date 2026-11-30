import AppKit
import Common

struct ApplyLayoutCommand: Command {
    let args: ApplyLayoutCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false // Reset only after a mutation, see run

    func run(_ env: CmdEnv, _ io: CmdIo) -> BinaryExitCode {
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        switch applyLayout(io.readStdin(), to: target.workspace) {
            case .success(let changed):
                if changed { resetClosedWindowsCache() }
                return .succ
            case .failure(let msg):
                return .fail(io.err(msg))
        }
    }
}

private let maxLayoutDepth = 64

/// Validates the envelope, then commits its tree with `commitLayout`. Returns whether the tree changed.
@MainActor
func applyLayout(_ json: String, to workspace: Workspace) -> Result<Bool, String> {
    let envelope: LayoutEnvelope
    do {
        envelope = try JSONDecoder().decode(LayoutEnvelope.self, from: Data(json.utf8))
    } catch {
        return .failure("Invalid layout JSON: \(error)")
    }
    if envelope.version != LayoutEnvelope.currentVersion {
        return .failure("Unsupported layout version \(envelope.version). Supported version: \(LayoutEnvelope.currentVersion)")
    }
    if envelope.serverInstance != serverInstanceId {
        return .failure("The layout was read from another AeroSpace server instance. Read the layout again")
    }
    if envelope.workspace != workspace.name {
        return .failure("The layout is for workspace '\(envelope.workspace)', but the target workspace is '\(workspace.name)'")
    }
    let current = LayoutSplit(workspace.rootTilingContainer)
    if envelope.token != current.token {
        return .failure("The tree of workspace '\(workspace.name)' changed since the layout was read (stale token). Read the layout again")
    }
    if envelope.root.depth > maxLayoutDepth {
        return .failure("The layout is deeper than \(maxLayoutDepth) levels")
    }
    return commitLayout(envelope.root, to: workspace)
}
