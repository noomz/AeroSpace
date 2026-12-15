import AppKit
import Common

/// Which monitor a template applies on. Evaluated each time the template is projected, so a dock change or a workspace
/// moved to another monitor turns the template inactive without a new push
enum TemplateMonitorCondition: String, Codable, Sendable {
    case any
    case builtIn = "built-in"
    case portrait

    func isMet(isBuiltIn: Bool, width: CGFloat, height: CGFloat) -> Bool {
        switch self {
            case .any: true
            case .builtIn: isBuiltIn
            case .portrait: height > width
        }
    }
}

struct WorkspaceTemplate: Equatable, Sendable {
    var root: TemplateSplit
    var monitor: TemplateMonitorCondition
}

enum TemplateOutcome: Equatable, Sendable {
    case applied
    case unchanged
    case inactive(TemplateInactiveReason)
}

/// Why a workspace keeps normal placement although it has a template
enum TemplateInactiveReason: Error, Equatable, Sendable {
    case monitorConditionUnmet(TemplateMonitorCondition)
    /// A tiling window macOS reports as invisible (another macOS Space, a background native tab). The tree can't be
    /// rebuilt without losing it, so the workspace keeps normal placement
    case invisibleWindow(OpaqueWindowId)
    case rulesPending
    case commitRejected(String)
}

struct WorkspaceTemplateEntry: Equatable, Sendable {
    /// nil after a push with a null root. The entry stays, so its generation keeps rejecting older pushes
    var template: WorkspaceTemplate?
    var generation: UInt64
    var lastOutcome: TemplateOutcome?
    /// The tiling window ids the template last saw, active or inactive. Projection runs again only when they change, so a
    /// manual rearrangement of the same windows is kept
    var membership: Set<OpaqueWindowId>?
}

/// Workspace name -> template. In memory only: empty after a server restart, and the pusher pushes again
@MainActor var workspaceTemplates: [String: WorkspaceTemplateEntry] = [:]

/// The `set-workspace-template --stdin` payload
struct WorkspaceTemplatePayload: Decodable, Sendable {
    static let currentVersion = 1

    let version: Int
    let serverInstance: String
    let generation: UInt64
    let monitor: TemplateMonitorCondition
    /// nil clears the template
    let root: TemplateSplit?

    enum CodingKeys: String, CodingKey {
        case version
        case serverInstance = "server-instance"
        case generation
        case monitor
        case root
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        serverInstance = try c.decode(String.self, forKey: .serverInstance)
        generation = try c.decode(UInt64.self, forKey: .generation)
        monitor = try c.decodeIfPresent(TemplateMonitorCondition.self, forKey: .monitor) ?? .any
        if !c.contains(.root) {
            throw DecodingError.keyNotFound(CodingKeys.root, .init(codingPath: c.codingPath, debugDescription: "'root' is mandatory. Use null to clear the template"))
        }
        root = try c.decodeIfPresent(TemplateSplit.self, forKey: .root)
    }
}

private let maxTemplateDepth = 64

enum SetTemplateResult: Equatable {
    case stored
    case unchanged
}

/// Stores the template in `json` for `workspaceName`. Checks everything before it changes anything
@MainActor
func setWorkspaceTemplate(_ json: String, workspace workspaceName: String) -> Result<SetTemplateResult, String> {
    let payload: WorkspaceTemplatePayload
    do {
        payload = try JSONDecoder().decode(WorkspaceTemplatePayload.self, from: Data(json.utf8))
    } catch {
        return .failure("Invalid template JSON: \(error)")
    }
    if payload.version != WorkspaceTemplatePayload.currentVersion {
        return .failure("Unsupported template version \(payload.version). Supported version: \(WorkspaceTemplatePayload.currentVersion)")
    }
    if payload.serverInstance != serverInstanceId {
        return .failure("The template was made for another AeroSpace server instance. Read the server instance again")
    }
    if let root = payload.root, root.depth > maxTemplateDepth {
        return .failure("The template is deeper than \(maxTemplateDepth) levels")
    }
    let template = payload.root.map { WorkspaceTemplate(root: $0, monitor: payload.monitor) }
    let old = workspaceTemplates[workspaceName]
    if let old {
        if payload.generation < old.generation {
            return .failure("Stale template generation \(payload.generation). Workspace '\(workspaceName)' has generation \(old.generation)")
        }
        if payload.generation == old.generation {
            return old.template == template
                ? .success(.unchanged)
                : .failure("Workspace '\(workspaceName)' already has a different template at generation \(old.generation)")
        }
    }
    if let old, old.template == template {
        // A re-push of the same template must not undo a manual rearrangement
        workspaceTemplates[workspaceName]?.generation = payload.generation
        return .success(.unchanged)
    }
    let pendingAdoption = SessionRestore.takePendingTemplateAdoption(for: workspaceName)
    var entry = WorkspaceTemplateEntry(template: template, generation: payload.generation)
    if let template,
       let adoption = pendingAdoption,
       adoption.monitor == template.monitor,
       adoption.root == template.root,
       let adoptedMembership = resolveTemplateAdoptionMembership(adoption.memberKeys)
    {
        entry.membership = adoptedMembership
        entry.lastOutcome = .unchanged
    }
    workspaceTemplates[workspaceName] = entry
    return .success(.stored)
}

/// Resolves every saved `memberKey` from a restored snapshot to its live `OpaqueWindowId` (V73).
/// Returns nil if any saved member closed while AeroSpace was down, so changed membership triggers projection.
@MainActor
private func resolveTemplateAdoptionMembership(_ memberKeys: [SavedWindowKey]) -> Set<OpaqueWindowId>? {
    var liveByKey: [SavedWindowKey: OpaqueWindowId] = [:]
    for window in SessionRestore.currentLiveWindows() {
        guard let key = window.savedWindowKey else { continue }
        if liveByKey[key] == nil {
            liveByKey[key] = window.windowId
        }
    }
    var resolved: Set<OpaqueWindowId> = []
    for key in memberKeys {
        guard let windowId = liveByKey[key] else { return nil }
        resolved.insert(windowId)
    }
    return resolved
}

/// Why `template` can't be projected onto `workspace` now, or nil when it can
@MainActor
func templateInactiveReason(_ template: WorkspaceTemplate, on workspace: Workspace) -> TemplateInactiveReason? {
    let monitor = workspace.workspaceMonitorInfo
    if !template.monitor.isMet(isBuiltIn: monitor.isBuiltIn, width: monitor.width, height: monitor.height) {
        return .monitorConditionUnmet(template.monitor)
    }
    let windows = workspace.rootTilingContainer.allLeafWindowsRecursive
    if let invisible = windows.first(where: { $0.lifeStatus != .alive }) {
        return .invisibleWindow(invisible.windowId)
    }
    if windows.contains(where: \.hasPendingRules) {
        return .rulesPending
    }
    return nil
}

/// Projects the workspace's template and commits the result. Records the outcome and the tiling windows the template
/// saw. Returns nil when the workspace has no template
@MainActor
@discardableResult
func applyWorkspaceTemplate(_ workspace: Workspace) -> TemplateOutcome? {
    guard let template = workspaceTemplates[workspace.name]?.template else { return nil }
    let outcome: TemplateOutcome
    if let reason = templateInactiveReason(template, on: workspace) {
        outcome = .inactive(reason)
    } else {
        let windows = workspace.rootTilingContainer.allLeafWindowsRecursive
        let tree = project(template.root, windows.map { TemplateWindow(id: $0.windowId, appBundleId: $0.app.rawAppBundleId) })
        outcome = switch commitLayout(tree.canonical(.current), to: workspace) {
            case .success(true): .applied
            case .success(false): .unchanged
            case .failure(let msg): .inactive(.commitRejected(msg))
        }
    }
    workspaceTemplates[workspace.name]?.lastOutcome = outcome
    switch outcome {
        // Transient: pending rules are about to move or float the window, and the lock screen or a background tab hides
        // a window for a while. The windows stay unseen, so the first pass once they settle or show projects any
        // arrival or departure made meanwhile
        case .inactive(.rulesPending), .inactive(.invisibleWindow): break
        // An inactive template that was projected before takes the windows as seen too, so it reacts only to changes
        // made while it is active. One that never was applies once it is active
        case .inactive(.monitorConditionUnmet):
            if workspaceTemplates[workspace.name]?.membership != nil {
                workspaceTemplates[workspace.name]?.membership = workspace.tilingWindowIds
            }
        case .applied, .unchanged, .inactive(.commitRejected):
            workspaceTemplates[workspace.name]?.membership = workspace.tilingWindowIds
    }
    return outcome
}

/// Projects the template of every templated workspace whose tiling windows changed since its template last saw them,
/// visible or not. Sessions call it right after the model refresh, so a command acts on the template tree, and
/// `layoutWorkspaces` calls it before it unhides or lays out anything, so the first layout that includes an arriving
/// window already has the template shape. Synchronous: nothing can bind a window between the read and the commit
@MainActor
func projectWorkspaceTemplates() {
    for workspace in Workspace.all {
        projectWorkspaceTemplateIfWindowsChanged(workspace)
    }
}

/// A manual rearrangement keeps the same tiling windows, so it is kept until a window arrives or leaves. Never resets
/// the closed windows cache: like upstream's own automatic placement, a projection is not a user's layout change
@MainActor
func projectWorkspaceTemplateIfWindowsChanged(_ workspace: Workspace) {
    guard let entry = workspaceTemplates[workspace.name], let template = entry.template else { return }
    if entry.membership != workspace.tilingWindowIds {
        applyWorkspaceTemplate(workspace)
        return
    }
    // Same windows: nothing to project, but the outcome follows the monitor and the windows' visibility. A rejected
    // commit stays reported until the windows or the template change
    if case .inactive(.commitRejected) = entry.lastOutcome { return }
    if let reason = templateInactiveReason(template, on: workspace) {
        workspaceTemplates[workspace.name]?.lastOutcome = .inactive(reason)
    } else if case .inactive = entry.lastOutcome {
        workspaceTemplates[workspace.name]?.lastOutcome = .unchanged
    }
}

/// The closed windows cache restore just rebuilt `workspace` from its snapshot. Its template takes the windows the
/// snapshot put back as seen, so the restored layout is kept. Any other window, such as one that arrived while the
/// screen was locked, stays a change, and the next pass projects it
@MainActor
func adoptRestoredTemplateMembership(_ workspace: Workspace) {
    guard workspaceTemplates[workspace.name]?.template != nil else { return }
    workspaceTemplates[workspace.name]?.membership = workspace.tilingWindowIds
    workspaceTemplates[workspace.name]?.lastOutcome = .unchanged // The restore, not the template, built the tree
}

extension Workspace {
    @MainActor var tilingWindowIds: Set<OpaqueWindowId> { rootTilingContainer.allLeafWindowsRecursive.map(\.windowId).toSet() }
}

extension TemplateSplit {
    var depth: Int {
        1 + (children.compactMap { if case .split(let s) = $0 { s.depth } else { nil } }.max() ?? 0)
    }
}

extension TemplateSplit: CustomStringConvertible {
    /// For example: `h_tiles[com.apple.TextEdit,v_tiles[com.apple.finder,com.apple.Safari]]`
    var description: String {
        "\(orientation == .h ? "h" : "v")_\(layout.rawValue)[" + children.map {
            switch $0 {
                case .slot(let app): app
                case .split(let s): s.description
            }
        }.joined(separator: ",") + "]"
    }
}

extension TemplateInactiveReason: CustomStringConvertible {
    var description: String {
        switch self {
            case .monitorConditionUnmet(let condition): "the monitor of the workspace is not '\(condition.rawValue)'"
            case .invisibleWindow(let id): "window \(id) is invisible (another macOS Space or a background tab)"
            case .rulesPending: "on-window-detected rules are running"
            case .commitRejected(let msg): msg
        }
    }
}

extension TemplateOutcome: CustomStringConvertible {
    var description: String {
        switch self {
            case .applied: "applied"
            case .unchanged: "unchanged"
            case .inactive(let reason): "inactive: \(reason)"
        }
    }
}

private enum TemplateNodeCodingKeys: String, CodingKey {
    case type, orientation, layout, children
    case appBundleId = "app-bundle-id"
}

extension TemplateSplit: Codable {
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: TemplateNodeCodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        guard type == "split" else {
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Expected 'split', got '\(type)'")
        }
        orientation = switch try c.decode(String.self, forKey: .orientation) {
            case "h": .h
            case "v": .v
            case let other: throw DecodingError.dataCorruptedError(
                    forKey: .orientation, in: c, debugDescription: "Expected 'h' or 'v', got '\(other)'")
        }
        let rawLayout = try c.decode(String.self, forKey: .layout)
        guard let layout = Layout(rawValue: rawLayout) else {
            throw DecodingError.dataCorruptedError(
                forKey: .layout, in: c, debugDescription: "Expected 'tiles' or 'accordion', got '\(rawLayout)'")
        }
        self.layout = layout
        children = try c.decode([TemplateNode].self, forKey: .children)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: TemplateNodeCodingKeys.self)
        try c.encode("split", forKey: .type)
        try c.encode(orientation == .h ? "h" : "v", forKey: .orientation)
        try c.encode(layout.rawValue, forKey: .layout)
        try c.encode(children, forKey: .children)
    }
}

extension TemplateNode: Codable {
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: TemplateNodeCodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
            case "split": self = .split(try TemplateSplit(from: decoder))
            case "slot": self = .slot(appBundleId: try c.decode(String.self, forKey: .appBundleId))
            case let other: throw DecodingError.dataCorruptedError(
                    forKey: .type, in: c, debugDescription: "Expected 'split' or 'slot', got '\(other)'")
        }
    }

    func encode(to encoder: any Encoder) throws {
        switch self {
            case .split(let s): try s.encode(to: encoder)
            case .slot(let app):
                var c = encoder.container(keyedBy: TemplateNodeCodingKeys.self)
                try c.encode("slot", forKey: .type)
                try c.encode(app, forKey: .appBundleId)
        }
    }
}
