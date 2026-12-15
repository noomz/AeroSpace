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
                session: WorkspaceTemplateListing.Session(SessionRestore.probeSessionInfo),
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
    let session: Session
    let workspaces: [Workspace]

    struct Session: Encodable {
        let restored: Bool
        let sourceInstance: String?
        let checkpointGeneration: UInt64?
        let windowIdsStable: Bool
        let restoredWindowIds: [UInt64]
        let unmatchedWindowIds: [UInt64]

        init(_ info: StartupSessionInfo) {
            self.restored = info.restored
            self.sourceInstance = info.sourceInstance
            self.checkpointGeneration = info.checkpointGeneration
            self.windowIdsStable = info.windowIdsStable
            self.restoredWindowIds = info.restoredWindowIds
            self.unmatchedWindowIds = info.unmatchedWindowIds
        }

        enum CodingKeys: String, CodingKey {
            case restored
            case sourceInstance = "source-instance"
            case checkpointGeneration = "checkpoint-generation"
            case windowIdsStable = "window-ids-stable"
            case restoredWindowIds = "restored-window-ids"
            case unmatchedWindowIds = "unmatched-window-ids"
        }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(restored, forKey: .restored)
            try c.encode(sourceInstance, forKey: .sourceInstance) // null when not restored
            try c.encode(checkpointGeneration, forKey: .checkpointGeneration) // null when not restored
            try c.encode(windowIdsStable, forKey: .windowIdsStable)
            try c.encode(restoredWindowIds, forKey: .restoredWindowIds)
            try c.encode(unmatchedWindowIds, forKey: .unmatchedWindowIds)
        }
    }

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
        case session
        case workspaces
    }
}
