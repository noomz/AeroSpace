import AppKit
import Common

struct SetWorkspaceTemplateCommand: Command {
    let args: SetWorkspaceTemplateCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false // Reset only after --apply changes a tree, see run

    func run(_ env: CmdEnv, _ io: CmdIo) -> BinaryExitCode {
        let name = args.workspaceName.orDie().raw
        if args.commonState.explicitStdinFlag == true {
            if case .failure(let msg) = setWorkspaceTemplate(io.readStdin(), workspace: name) {
                return .fail(io.err(msg))
            }
            if workspaceTemplates[name]?.template == nil { return .succ } // A null root cleared it: nothing to apply
        }
        if !args.apply { return .succ }
        switch applyWorkspaceTemplate(Workspace.getOrCreate(byName: name)) {
            case nil:
                return .fail(io.err("Workspace '\(name)' has no template"))
            case .applied:
                resetClosedWindowsCache()
                return .succ
            case .unchanged:
                return .succ
            case .inactive(let reason):
                return .fail(io.err("The template of workspace '\(name)' is inactive: \(reason)"))
        }
    }
}
