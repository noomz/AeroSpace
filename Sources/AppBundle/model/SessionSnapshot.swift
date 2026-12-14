import AppKit
import Common
import Foundation

struct SavedPoint: Codable, Equatable, Hashable, Sendable {
    let x: Double
    let y: Double

    init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    init(_ point: Point) {
        self.x = Double(point.x)
        self.y = Double(point.y)
    }

    var asPoint: Point { Point(x: CGFloat(x), y: CGFloat(y)) }
    var isFinite: Bool { x.isFinite && y.isFinite }
}

struct SavedSize: Codable, Equatable, Hashable, Sendable {
    let width: Double
    let height: Double

    init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    init(_ size: CGSize) {
        self.width = Double(size.width)
        self.height = Double(size.height)
    }

    var asCGSize: CGSize { CGSize(width: CGFloat(width), height: CGFloat(height)) }
    var isValid: Bool { width.isFinite && height.isFinite && width >= 0 && height >= 0 }
}

struct SavedRect: Codable, Equatable, Hashable, Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    init(_ rect: Rect) {
        self.x = Double(rect.topLeftX)
        self.y = Double(rect.topLeftY)
        self.width = Double(rect.width)
        self.height = Double(rect.height)
    }

    var asRect: Rect {
        Rect(topLeftX: CGFloat(x), topLeftY: CGFloat(y), width: CGFloat(width), height: CGFloat(height))
    }

    var isValid: Bool {
        x.isFinite && y.isFinite && width.isFinite && height.isFinite && width >= 0 && height >= 0
    }
}

struct SavedWindowKey: Codable, Equatable, Hashable, Sendable {
    let nativeWindowId: UInt32
    let pid: Int32
    let appBundleId: String?

    enum CodingKeys: String, CodingKey {
        case nativeWindowId
        case pid
        case appBundleId
    }

    init(nativeWindowId: UInt32, pid: Int32, appBundleId: String?) {
        self.nativeWindowId = nativeWindowId
        self.pid = pid
        self.appBundleId = appBundleId
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nativeWindowId = try c.decode(UInt32.self, forKey: .nativeWindowId)
        pid = try c.decode(Int32.self, forKey: .pid)
        appBundleId = try c.decodeIfPresent(String.self, forKey: .appBundleId)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(nativeWindowId, forKey: .nativeWindowId)
        try c.encode(pid, forKey: .pid)
        try c.encode(appBundleId, forKey: .appBundleId)
    }
}

enum SavedLayoutReason: String, Codable, Equatable, Hashable, Sendable {
    case standard
    case macosTiling = "macos_tiling"
    case macosFloating = "macos_floating"

    init(_ reason: LayoutReason) {
        switch reason {
            case .standard: self = .standard
            case .macos(let prevParentKind):
                switch prevParentKind {
                    case .floatingWindowsContainer: self = .macosFloating
                    case .tilingContainer,
                         .macosMinimizedWindowsContainer,
                         .macosFullscreenWindowsContainer,
                         .macosHiddenAppsWindowsContainer,
                         .macosPopupWindowsContainer:
                        self = .macosTiling
                }
        }
    }

    var layoutReason: LayoutReason {
        switch self {
            case .standard: .standard
            case .macosTiling: .macos(prevParentKind: .tilingContainer)
            case .macosFloating: .macos(prevParentKind: .floatingWindowsContainer)
        }
    }
}

struct SavedWindow: Codable, Equatable, Sendable {
    let key: SavedWindowKey
    let weight: Double
    let lastFloatingSize: SavedSize?
    let lastUnhiddenFrame: SavedRect?
    let sourceMonitorRect: SavedRect?
    let isSticky: Bool
    let isFullscreen: Bool
    let noOuterGapsInFullscreen: Bool
    let layoutReason: SavedLayoutReason

    enum CodingKeys: String, CodingKey {
        case key
        case weight
        case lastFloatingSize
        case lastUnhiddenFrame
        case sourceMonitorRect
        case isSticky
        case isFullscreen
        case noOuterGapsInFullscreen
        case layoutReason
    }

    init(
        key: SavedWindowKey,
        weight: Double = 1,
        lastFloatingSize: SavedSize? = nil,
        lastUnhiddenFrame: SavedRect? = nil,
        sourceMonitorRect: SavedRect? = nil,
        isSticky: Bool = false,
        isFullscreen: Bool = false,
        noOuterGapsInFullscreen: Bool = false,
        layoutReason: SavedLayoutReason = .standard,
    ) {
        self.key = key
        self.weight = weight
        self.lastFloatingSize = lastFloatingSize
        self.lastUnhiddenFrame = lastUnhiddenFrame
        self.sourceMonitorRect = sourceMonitorRect
        self.isSticky = isSticky
        self.isFullscreen = isFullscreen
        self.noOuterGapsInFullscreen = noOuterGapsInFullscreen
        self.layoutReason = layoutReason
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(SavedWindowKey.self, forKey: .key)
        weight = try c.decode(Double.self, forKey: .weight)
        lastFloatingSize = try c.decodeIfPresent(SavedSize.self, forKey: .lastFloatingSize)
        lastUnhiddenFrame = try c.decodeIfPresent(SavedRect.self, forKey: .lastUnhiddenFrame)
        sourceMonitorRect = try c.decodeIfPresent(SavedRect.self, forKey: .sourceMonitorRect)
        isSticky = try c.decode(Bool.self, forKey: .isSticky)
        isFullscreen = try c.decode(Bool.self, forKey: .isFullscreen)
        noOuterGapsInFullscreen = try c.decode(Bool.self, forKey: .noOuterGapsInFullscreen)
        layoutReason = try c.decode(SavedLayoutReason.self, forKey: .layoutReason)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key, forKey: .key)
        try c.encode(weight, forKey: .weight)
        try c.encode(lastFloatingSize, forKey: .lastFloatingSize)
        try c.encode(lastUnhiddenFrame, forKey: .lastUnhiddenFrame)
        try c.encode(sourceMonitorRect, forKey: .sourceMonitorRect)
        try c.encode(isSticky, forKey: .isSticky)
        try c.encode(isFullscreen, forKey: .isFullscreen)
        try c.encode(noOuterGapsInFullscreen, forKey: .noOuterGapsInFullscreen)
        try c.encode(layoutReason, forKey: .layoutReason)
    }
}

private enum SavedTreeNodeCodingKeys: String, CodingKey {
    case type
    case orientation
    case layout
    case weight
    case childIndicesInMruOrder
    case children
    case window
}

struct SavedContainer: Codable, Equatable, Sendable {
    let orientation: Orientation
    let layout: Layout
    let weight: Double
    let childIndicesInMruOrder: [Int]
    let children: [SavedTreeNode]

    init(
        orientation: Orientation,
        layout: Layout,
        weight: Double = 1,
        childIndicesInMruOrder: [Int],
        children: [SavedTreeNode],
    ) {
        self.orientation = orientation
        self.layout = layout
        self.weight = weight
        self.childIndicesInMruOrder = childIndicesInMruOrder
        self.children = children
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: SavedTreeNodeCodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        guard type == "container" else {
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c, debugDescription: "Expected 'container', got '\(type)'")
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
        weight = try c.decode(Double.self, forKey: .weight)
        childIndicesInMruOrder = try c.decode([Int].self, forKey: .childIndicesInMruOrder)
        children = try c.decode([SavedTreeNode].self, forKey: .children)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: SavedTreeNodeCodingKeys.self)
        try c.encode("container", forKey: .type)
        try c.encode(orientation == .h ? "h" : "v", forKey: .orientation)
        try c.encode(layout.rawValue, forKey: .layout)
        try c.encode(weight, forKey: .weight)
        try c.encode(childIndicesInMruOrder, forKey: .childIndicesInMruOrder)
        try c.encode(children, forKey: .children)
    }
}

enum SavedTreeNode: Codable, Equatable, Sendable {
    case container(SavedContainer)
    case window(SavedWindow)

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: SavedTreeNodeCodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
            case "container": self = .container(try SavedContainer(from: decoder))
            case "window": self = .window(try c.decode(SavedWindow.self, forKey: .window))
            case let other: throw DecodingError.dataCorruptedError(
                    forKey: .type, in: c, debugDescription: "Expected 'container' or 'window', got '\(other)'")
        }
    }

    func encode(to encoder: any Encoder) throws {
        switch self {
            case .container(let container):
                try container.encode(to: encoder)
            case .window(let window):
                var c = encoder.container(keyedBy: SavedTreeNodeCodingKeys.self)
                try c.encode("window", forKey: .type)
                try c.encode(window, forKey: .window)
        }
    }
}

struct SavedTemplateAdoption: Codable, Equatable, Sendable {
    let monitor: TemplateMonitorCondition
    let root: TemplateSplit
    let memberKeys: [SavedWindowKey]
}

struct SavedWorkspace: Codable, Equatable, Sendable {
    let name: String
    let rootTilingNode: SavedContainer
    let floatingWindows: [SavedWindow]
    let macosUnconventionalWindows: [SavedWindow]
    let mostRecentWindow: SavedWindowKey?
    let templateAdoption: SavedTemplateAdoption?

    enum CodingKeys: String, CodingKey {
        case name
        case rootTilingNode
        case floatingWindows
        case macosUnconventionalWindows
        case mostRecentWindow
        case templateAdoption
    }

    init(
        name: String,
        rootTilingNode: SavedContainer,
        floatingWindows: [SavedWindow] = [],
        macosUnconventionalWindows: [SavedWindow] = [],
        mostRecentWindow: SavedWindowKey? = nil,
        templateAdoption: SavedTemplateAdoption? = nil,
    ) {
        self.name = name
        self.rootTilingNode = rootTilingNode
        self.floatingWindows = floatingWindows
        self.macosUnconventionalWindows = macosUnconventionalWindows
        self.mostRecentWindow = mostRecentWindow
        self.templateAdoption = templateAdoption
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        rootTilingNode = try c.decode(SavedContainer.self, forKey: .rootTilingNode)
        floatingWindows = try c.decode([SavedWindow].self, forKey: .floatingWindows)
        macosUnconventionalWindows = try c.decode([SavedWindow].self, forKey: .macosUnconventionalWindows)
        mostRecentWindow = try c.decodeIfPresent(SavedWindowKey.self, forKey: .mostRecentWindow)
        templateAdoption = try c.decodeIfPresent(SavedTemplateAdoption.self, forKey: .templateAdoption)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(rootTilingNode, forKey: .rootTilingNode)
        try c.encode(floatingWindows, forKey: .floatingWindows)
        try c.encode(macosUnconventionalWindows, forKey: .macosUnconventionalWindows)
        try c.encode(mostRecentWindow, forKey: .mostRecentWindow)
        try c.encode(templateAdoption, forKey: .templateAdoption)
    }
}

struct SavedMonitor: Codable, Equatable, Sendable {
    let displayId: UInt32?
    let topLeftCorner: SavedPoint
    let name: String
    let isMain: Bool
    let isBuiltIn: Bool
    let visibleWorkspace: String
    let workspaces: [SavedWorkspace]

    enum CodingKeys: String, CodingKey {
        case displayId
        case topLeftCorner
        case name
        case isMain
        case isBuiltIn
        case visibleWorkspace
        case workspaces
    }

    init(
        displayId: UInt32?,
        topLeftCorner: SavedPoint,
        name: String,
        isMain: Bool,
        isBuiltIn: Bool,
        visibleWorkspace: String,
        workspaces: [SavedWorkspace],
    ) {
        self.displayId = displayId
        self.topLeftCorner = topLeftCorner
        self.name = name
        self.isMain = isMain
        self.isBuiltIn = isBuiltIn
        self.visibleWorkspace = visibleWorkspace
        self.workspaces = workspaces
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        displayId = try c.decodeIfPresent(UInt32.self, forKey: .displayId)
        topLeftCorner = try c.decode(SavedPoint.self, forKey: .topLeftCorner)
        name = try c.decode(String.self, forKey: .name)
        isMain = try c.decode(Bool.self, forKey: .isMain)
        isBuiltIn = try c.decode(Bool.self, forKey: .isBuiltIn)
        visibleWorkspace = try c.decode(String.self, forKey: .visibleWorkspace)
        workspaces = try c.decode([SavedWorkspace].self, forKey: .workspaces)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(displayId, forKey: .displayId)
        try c.encode(topLeftCorner, forKey: .topLeftCorner)
        try c.encode(name, forKey: .name)
        try c.encode(isMain, forKey: .isMain)
        try c.encode(isBuiltIn, forKey: .isBuiltIn)
        try c.encode(visibleWorkspace, forKey: .visibleWorkspace)
        try c.encode(workspaces, forKey: .workspaces)
    }
}

struct SavedMinimizedWindow: Codable, Equatable, Sendable {
    let workspace: String
    let window: SavedWindow
}

enum SessionSnapshotValidationError: Error, Equatable, Sendable {
    case unsupportedVersion(Int)
    case sessionMismatch(expected: String, actual: String)
    case nonFiniteNumber(String)
    case emptyMonitors
    case emptyWorkspaceName
    case duplicateWorkspaceName(String)
    case invalidVisibleWorkspace(String)
    case containerDepthExceeded(Int)
    case invalidWeight(Double)
    case invalidGeometry(String)
    case invalidMruOrder(workspace: String)
    case duplicateWindowKey(SavedWindowKey)
    case invalidMostRecentWindow(workspace: String, key: SavedWindowKey)
    case invalidFocusedWorkspace(String)
    case invalidFocusedWindow(SavedWindowKey)
    case templateDepthExceeded(Int)
    case duplicateTemplateMemberKey(workspace: String)
}

struct SessionSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1
    static let maxContainerDepth = 64

    let version: Int
    let session: String
    let serverInstance: String
    let checkpointGeneration: UInt64
    let sourceExperimentalNativeTabs: Bool
    let savedAt: Double
    let focusedWorkspace: String
    let focusedWindow: SavedWindowKey?
    let monitors: [SavedMonitor]
    let minimizedWindows: [SavedMinimizedWindow]

    enum CodingKeys: String, CodingKey {
        case version
        case session
        case serverInstance
        case checkpointGeneration
        case sourceExperimentalNativeTabs
        case savedAt
        case focusedWorkspace
        case focusedWindow
        case monitors
        case minimizedWindows
    }

    init(
        version: Int = SessionSnapshot.currentVersion,
        session: String,
        serverInstance: String,
        checkpointGeneration: UInt64,
        sourceExperimentalNativeTabs: Bool,
        savedAt: Double,
        focusedWorkspace: String,
        focusedWindow: SavedWindowKey?,
        monitors: [SavedMonitor],
        minimizedWindows: [SavedMinimizedWindow] = [],
    ) {
        self.version = version
        self.session = session
        self.serverInstance = serverInstance
        self.checkpointGeneration = checkpointGeneration
        self.sourceExperimentalNativeTabs = sourceExperimentalNativeTabs
        self.savedAt = savedAt
        self.focusedWorkspace = focusedWorkspace
        self.focusedWindow = focusedWindow
        self.monitors = monitors
        self.minimizedWindows = minimizedWindows
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        session = try c.decode(String.self, forKey: .session)
        serverInstance = try c.decode(String.self, forKey: .serverInstance)
        checkpointGeneration = try c.decode(UInt64.self, forKey: .checkpointGeneration)
        sourceExperimentalNativeTabs = try c.decode(Bool.self, forKey: .sourceExperimentalNativeTabs)
        savedAt = try c.decode(Double.self, forKey: .savedAt)
        focusedWorkspace = try c.decode(String.self, forKey: .focusedWorkspace)
        focusedWindow = try c.decodeIfPresent(SavedWindowKey.self, forKey: .focusedWindow)
        monitors = try c.decode([SavedMonitor].self, forKey: .monitors)
        minimizedWindows = try c.decode([SavedMinimizedWindow].self, forKey: .minimizedWindows)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(session, forKey: .session)
        try c.encode(serverInstance, forKey: .serverInstance)
        try c.encode(checkpointGeneration, forKey: .checkpointGeneration)
        try c.encode(sourceExperimentalNativeTabs, forKey: .sourceExperimentalNativeTabs)
        try c.encode(savedAt, forKey: .savedAt)
        try c.encode(focusedWorkspace, forKey: .focusedWorkspace)
        try c.encode(focusedWindow, forKey: .focusedWindow)
        try c.encode(monitors, forKey: .monitors)
        try c.encode(minimizedWindows, forKey: .minimizedWindows)
    }

    static var defaultUrl: URL {
        darwinUserTempDir().appending(component: "\(aeroSpaceAppId).session-state.json")
    }

    static func read(from url: URL = defaultUrl) -> SessionSnapshot? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(SessionSnapshot.self, from: $0) }
    }

    @discardableResult
    func write(to url: URL = defaultUrl) -> Bool {
        do {
            try JSONEncoder().encode(self).write(to: url, options: .atomic)
            return true
        } catch {
            eprint("Can't write the session snapshot: \(error)")
            return false
        }
    }

    static func delete(at url: URL = defaultUrl) {
        try? FileManager.default.removeItem(at: url)
    }

    func validate(expectedSession: String = bootAndLoginSessionId()) throws(SessionSnapshotValidationError) {
        guard version == Self.currentVersion else {
            throw .unsupportedVersion(version)
        }
        guard !session.isEmpty, session == expectedSession else {
            throw .sessionMismatch(expected: expectedSession, actual: session)
        }
        guard savedAt.isFinite else {
            throw .nonFiniteNumber("savedAt")
        }
        guard !monitors.isEmpty else {
            throw .emptyMonitors
        }

        var seenWorkspaces: Set<String> = []
        var seenWindowKeys: Set<SavedWindowKey> = []
        var workspaceWindowKeys: [String: Set<SavedWindowKey>] = [:]

        for monitor in monitors {
            guard monitor.topLeftCorner.isFinite else {
                throw .invalidGeometry("monitor.topLeftCorner")
            }
            var monitorWorkspaceNames: Set<String> = []
            for workspace in monitor.workspaces {
                guard !workspace.name.isEmpty else {
                    throw .emptyWorkspaceName
                }
                guard seenWorkspaces.insert(workspace.name).inserted else {
                    throw .duplicateWorkspaceName(workspace.name)
                }
                monitorWorkspaceNames.insert(workspace.name)

                var wsKeys: Set<SavedWindowKey> = []
                try validateContainer(
                    workspace.rootTilingNode,
                    depth: 1,
                    workspaceName: workspace.name,
                    seenWindowKeys: &seenWindowKeys,
                    workspaceWindowKeys: &wsKeys,
                )
                for window in workspace.floatingWindows {
                    try validateWindow(window, seenWindowKeys: &seenWindowKeys, workspaceWindowKeys: &wsKeys)
                }
                for window in workspace.macosUnconventionalWindows {
                    try validateWindow(window, seenWindowKeys: &seenWindowKeys, workspaceWindowKeys: &wsKeys)
                }
                if let mru = workspace.mostRecentWindow, !wsKeys.contains(mru) {
                    throw .invalidMostRecentWindow(workspace: workspace.name, key: mru)
                }
                if let adoption = workspace.templateAdoption {
                    let templateDepth = adoption.root.depth
                    guard templateDepth <= Self.maxContainerDepth else {
                        throw .templateDepthExceeded(templateDepth)
                    }
                    if Set(adoption.memberKeys).count != adoption.memberKeys.count {
                        throw .duplicateTemplateMemberKey(workspace: workspace.name)
                    }
                }
                workspaceWindowKeys[workspace.name] = wsKeys
            }
            guard monitorWorkspaceNames.contains(monitor.visibleWorkspace) else {
                throw .invalidVisibleWorkspace(monitor.visibleWorkspace)
            }
        }

        for minimized in minimizedWindows {
            guard !minimized.workspace.isEmpty else {
                throw .emptyWorkspaceName
            }
            var dummy: Set<SavedWindowKey> = []
            try validateWindow(minimized.window, seenWindowKeys: &seenWindowKeys, workspaceWindowKeys: &dummy)
        }

        guard seenWorkspaces.contains(focusedWorkspace) else {
            throw .invalidFocusedWorkspace(focusedWorkspace)
        }
        if let focusedWindow {
            guard workspaceWindowKeys[focusedWorkspace]?.contains(focusedWindow) == true else {
                throw .invalidFocusedWindow(focusedWindow)
            }
        }
    }

    private func validateContainer(
        _ container: SavedContainer,
        depth: Int,
        workspaceName: String,
        seenWindowKeys: inout Set<SavedWindowKey>,
        workspaceWindowKeys: inout Set<SavedWindowKey>,
    ) throws(SessionSnapshotValidationError) {
        guard depth <= Self.maxContainerDepth else {
            throw .containerDepthExceeded(depth)
        }
        guard container.weight.isFinite, container.weight > 0 else {
            throw .invalidWeight(container.weight)
        }
        guard isPermutation(container.childIndicesInMruOrder, count: container.children.count) else {
            throw .invalidMruOrder(workspace: workspaceName)
        }
        for child in container.children {
            switch child {
                case .container(let nested):
                    try validateContainer(
                        nested,
                        depth: depth + 1,
                        workspaceName: workspaceName,
                        seenWindowKeys: &seenWindowKeys,
                        workspaceWindowKeys: &workspaceWindowKeys,
                    )
                case .window(let window):
                    try validateWindow(window, seenWindowKeys: &seenWindowKeys, workspaceWindowKeys: &workspaceWindowKeys)
            }
        }
    }

    private func validateWindow(
        _ window: SavedWindow,
        seenWindowKeys: inout Set<SavedWindowKey>,
        workspaceWindowKeys: inout Set<SavedWindowKey>,
    ) throws(SessionSnapshotValidationError) {
        guard window.weight.isFinite, window.weight > 0 else {
            throw .invalidWeight(window.weight)
        }
        if let size = window.lastFloatingSize, !size.isValid {
            throw .invalidGeometry("lastFloatingSize")
        }
        if let rect = window.lastUnhiddenFrame, !rect.isValid {
            throw .invalidGeometry("lastUnhiddenFrame")
        }
        if let rect = window.sourceMonitorRect, !rect.isValid {
            throw .invalidGeometry("sourceMonitorRect")
        }
        guard seenWindowKeys.insert(window.key).inserted else {
            throw .duplicateWindowKey(window.key)
        }
        workspaceWindowKeys.insert(window.key)
    }

    private func isPermutation(_ indices: [Int], count: Int) -> Bool {
        guard indices.count == count else { return false }
        var seen = Array(repeating: false, count: count)
        for idx in indices {
            guard idx >= 0, idx < count, !seen[idx] else { return false }
            seen[idx] = true
        }
        return true
    }
}

struct LiveMonitorDescriptor: Equatable, Sendable {
    let index: Int
    let displayId: UInt32?
    let topLeftCorner: SavedPoint
    let name: String
    let isMain: Bool
    let isBuiltIn: Bool

    init(
        index: Int,
        displayId: UInt32?,
        topLeftCorner: SavedPoint,
        name: String,
        isMain: Bool,
        isBuiltIn: Bool,
    ) {
        self.index = index
        self.displayId = displayId
        self.topLeftCorner = topLeftCorner
        self.name = name
        self.isMain = isMain
        self.isBuiltIn = isBuiltIn
    }

    init(index: Int, _ info: any MonitorInfo) {
        self.index = index
        self.displayId = info.displayId
        self.topLeftCorner = SavedPoint(info.rect.topLeftCorner)
        self.name = info.name
        self.isMain = info.isMain
        self.isBuiltIn = info.isBuiltIn
    }
}

enum MonitorMatchKind: Equatable, Sendable {
    case builtIn
    case displayId
    case topLeftCorner
    case uniqueName
    case fallbackMain
}

struct MonitorAssignment: Equatable, Sendable {
    let savedIndex: Int
    let liveIndex: Int
    let kind: MonitorMatchKind
}

struct MonitorMatchResult: Equatable, Sendable {
    let assignments: [MonitorAssignment]
    let visibleWorkspaceByLiveIndex: [Int: String]
}

private struct NameBuiltInKey: Hashable {
    let isBuiltIn: Bool
    let name: String
}

/// Maps saved monitors to live monitors globally 1-to-1 per V72:
/// (1) `isBuiltIn == true` matches live `isBuiltIn == true` first (preventing `(0,0)` swap from stealing built-in identity),
/// (2) exact `displayId`, then exact `topLeftCorner` among non-contradicting pairs,
/// (3) unique non-empty `name` among remaining,
/// (4) fallback to live main monitor with deterministic visible-workspace winner.
func matchSavedMonitors(
    saved: [SavedMonitor],
    live: [LiveMonitorDescriptor],
    focusedWorkspace: String?,
) -> MonitorMatchResult {
    guard !live.isEmpty else {
        return MonitorMatchResult(assignments: [], visibleWorkspaceByLiveIndex: [:])
    }

    let mainLiveIdx = live.firstIndex(where: \.isMain) ?? 0
    var matchedSaved: [Int: (liveIndex: Int, kind: MonitorMatchKind)] = [:]
    var usedLive: Set<Int> = []

    func displayIdsContradict(_ s: SavedMonitor, _ l: LiveMonitorDescriptor) -> Bool {
        if let sd = s.displayId, let ld = l.displayId { return sd != ld }
        return false
    }

    func pair(_ sIdx: Int, _ lIdx: Int, _ kind: MonitorMatchKind) {
        matchedSaved[sIdx] = (lIdx, kind)
        usedLive.insert(lIdx)
    }

    // Step 1: Match saved isBuiltIn == true to live isBuiltIn == true first
    let savedBuiltIns = saved.indices.filter { saved[$0].isBuiltIn }
    let liveBuiltIns = live.indices.filter { live[$0].isBuiltIn }
    if !savedBuiltIns.isEmpty && !liveBuiltIns.isEmpty {
        // 1a: exact displayId among built-ins
        for sIdx in savedBuiltIns where matchedSaved[sIdx] == nil {
            guard let sd = saved[sIdx].displayId else { continue }
            let candidates = liveBuiltIns.filter { !usedLive.contains($0) && live[$0].displayId == sd }
            if candidates.count == 1 {
                pair(sIdx, candidates[0], .builtIn)
            }
        }
        // 1b: exact topLeftCorner among remaining built-ins (non-contradicting displayId)
        for sIdx in savedBuiltIns where matchedSaved[sIdx] == nil {
            let candidates = liveBuiltIns.filter { lIdx in
                !usedLive.contains(lIdx) &&
                    !displayIdsContradict(saved[sIdx], live[lIdx]) &&
                    saved[sIdx].topLeftCorner == live[lIdx].topLeftCorner
            }
            if candidates.count == 1 {
                pair(sIdx, candidates[0], .builtIn)
            }
        }
        // 1c: pair remaining built-ins 1-to-1 in order (unconditionally handles the standard 1 built-in case)
        let remSavedBuiltIns = savedBuiltIns.filter { matchedSaved[$0] == nil }
        let remLiveBuiltIns = liveBuiltIns.filter { !usedLive.contains($0) }
        for (sIdx, lIdx) in zip(remSavedBuiltIns, remLiveBuiltIns) {
            pair(sIdx, lIdx, .builtIn)
        }
    }

    // Step 2a: exact displayId among remaining non-contradicting pairs (matching isBuiltIn)
    for sIdx in saved.indices where matchedSaved[sIdx] == nil {
        guard let sd = saved[sIdx].displayId else { continue }
        let s = saved[sIdx]
        let candidates = live.indices.filter { lIdx in
            !usedLive.contains(lIdx) &&
                live[lIdx].isBuiltIn == s.isBuiltIn &&
                live[lIdx].displayId == sd
        }
        if candidates.count == 1 {
            pair(sIdx, candidates[0], .displayId)
        }
    }

    // Step 2b: exact topLeftCorner among remaining non-contradicting pairs (matching isBuiltIn & displayId non-contradiction)
    let remSavedForCorner = saved.indices.filter { matchedSaved[$0] == nil }
    let remLiveForCorner = live.indices.filter { !usedLive.contains($0) }
    var cornerPairs: [(Int, Int)] = []
    for sIdx in remSavedForCorner {
        let s = saved[sIdx]
        let liveCandidates = remLiveForCorner.filter { lIdx in
            let l = live[lIdx]
            return l.isBuiltIn == s.isBuiltIn &&
                !displayIdsContradict(s, l) &&
                l.topLeftCorner == s.topLeftCorner
        }
        guard liveCandidates.count == 1 else { continue }
        let lIdx = liveCandidates[0]
        let l = live[lIdx]
        let savedCandidates = remSavedForCorner.filter { otherSIdx in
            let otherS = saved[otherSIdx]
            return otherS.isBuiltIn == l.isBuiltIn &&
                !displayIdsContradict(otherS, l) &&
                otherS.topLeftCorner == l.topLeftCorner
        }
        if savedCandidates.count == 1 {
            cornerPairs.append((sIdx, lIdx))
        }
    }
    for (sIdx, lIdx) in cornerPairs where matchedSaved[sIdx] == nil && !usedLive.contains(lIdx) {
        pair(sIdx, lIdx, .topLeftCorner)
    }

    // Step 3: unique non-empty name among remaining (matching isBuiltIn)
    var savedByName: [NameBuiltInKey: [Int]] = [:]
    for sIdx in saved.indices where matchedSaved[sIdx] == nil && !saved[sIdx].name.isEmpty {
        let key = NameBuiltInKey(isBuiltIn: saved[sIdx].isBuiltIn, name: saved[sIdx].name)
        savedByName[key, default: []].append(sIdx)
    }
    var liveByName: [NameBuiltInKey: [Int]] = [:]
    for lIdx in live.indices where !usedLive.contains(lIdx) && !live[lIdx].name.isEmpty {
        let key = NameBuiltInKey(isBuiltIn: live[lIdx].isBuiltIn, name: live[lIdx].name)
        liveByName[key, default: []].append(lIdx)
    }
    for sIdx in saved.indices where matchedSaved[sIdx] == nil && !saved[sIdx].name.isEmpty {
        let key = NameBuiltInKey(isBuiltIn: saved[sIdx].isBuiltIn, name: saved[sIdx].name)
        if let sGroup = savedByName[key], sGroup.count == 1,
           let lGroup = liveByName[key], lGroup.count == 1,
           !usedLive.contains(lGroup[0])
        {
            pair(sIdx, lGroup[0], .uniqueName)
        }
    }

    // Step 4: fallback to live main monitor
    let assignments: [MonitorAssignment] = saved.indices.map { sIdx in
        if let match = matchedSaved[sIdx] {
            return MonitorAssignment(savedIndex: sIdx, liveIndex: match.liveIndex, kind: match.kind)
        } else {
            return MonitorAssignment(savedIndex: sIdx, liveIndex: mainLiveIdx, kind: .fallbackMain)
        }
    }

    func isFocusedMonitor(_ monitor: SavedMonitor) -> Bool {
        guard let focusedWorkspace else { return false }
        return monitor.visibleWorkspace == focusedWorkspace ||
            monitor.workspaces.contains(where: { $0.name == focusedWorkspace })
    }

    let groupedByLive = Dictionary(grouping: assignments, by: \.liveIndex)
    var visibleWorkspaceByLiveIndex: [Int: String] = [:]
    for (liveIdx, group) in groupedByLive {
        let winner = group.min { lhs, rhs in
            let sL = saved[lhs.savedIndex]
            let sR = saved[rhs.savedIndex]
            let focusedL = isFocusedMonitor(sL)
            let focusedR = isFocusedMonitor(sR)
            if focusedL != focusedR { return focusedL }
            let directL = lhs.kind != .fallbackMain
            let directR = rhs.kind != .fallbackMain
            if directL != directR { return directL }
            if sL.isMain != sR.isMain { return sL.isMain }
            return lhs.savedIndex < rhs.savedIndex
        }!
        visibleWorkspaceByLiveIndex[liveIdx] = saved[winner.savedIndex].visibleWorkspace
    }

    return MonitorMatchResult(assignments: assignments, visibleWorkspaceByLiveIndex: visibleWorkspaceByLiveIndex)
}
