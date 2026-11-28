import AppKit
import Common

struct ListWorkspaceTemplatesCommand: Command {
    let args: ListWorkspaceTemplatesCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    func run(_ env: CmdEnv, _ io: CmdIo) -> BinaryExitCode {
        let entries = workspaceTemplates.sorted { $0.key.toLogicalSegments() < $1.key.toLogicalSegments() }
        if args.json {
            let listing = WorkspaceTemplateListing(
                serverInstance: serverInstanceId,
                workspaces: entries.map { name, entry in
                    WorkspaceTemplateListing.Workspace(
                        workspace: name,
                        generation: entry.generation,
                        monitor: entry.template?.monitor,
                        root: entry.template?.root,
                        lastResult: entry.lastOutcome?.description,
                    )
                },
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return encoder.encodeToString(listing).map { .succ(io.out($0)) } ?? .fail(io.err("Failed to encode JSON"))
        }
        for (name, entry) in entries {
            let template = entry.template.map { "monitor \($0.monitor.rawValue) | \($0.root)" } ?? "no template"
            io.out("\(name) | generation \(entry.generation) | \(entry.lastOutcome?.description ?? "not projected yet") | \(template)")
        }
        return .succ
    }
}

private struct WorkspaceTemplateListing: Encodable {
    let serverInstance: String
    let workspaces: [Workspace]

    struct Workspace: Encodable {
        let workspace: String
        let generation: UInt64
        let monitor: TemplateMonitorCondition?
        let root: TemplateSplit?
        let lastResult: String?

        enum CodingKeys: String, CodingKey {
            case workspace, generation, monitor, root
            case lastResult = "last-result"
        }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(workspace, forKey: .workspace)
            try c.encode(generation, forKey: .generation)
            try c.encode(monitor, forKey: .monitor) // null after a clear
            try c.encode(root, forKey: .root)
            try c.encode(lastResult, forKey: .lastResult)
        }
    }

    enum CodingKeys: String, CodingKey {
        case serverInstance = "server-instance"
        case workspaces
    }
}
