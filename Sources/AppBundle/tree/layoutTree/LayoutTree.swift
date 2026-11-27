import AppKit
import Common

/// A workspace tiling tree as the `read-layout` and `apply-layout` commands exchange it.
/// Windows are AeroSpace window ids. Weights are not part of it.
struct LayoutSplit: Equatable, Sendable {
    var orientation: Orientation
    var layout: Layout
    var children: [LayoutNode]
}

enum LayoutNode: Equatable, Sendable {
    case split(LayoutSplit)
    case window(OpaqueWindowId)
}

struct NormalizationFlags: Equatable, Sendable {
    let flatten: Bool
    let oppositeOrientation: Bool

    @MainActor static var current: NormalizationFlags {
        NormalizationFlags(
            flatten: config.enableNormalizationFlattenContainers,
            oppositeOrientation: config.enableNormalizationOppositeOrientationForNestedContainers,
        )
    }
}

extension LayoutSplit {
    @MainActor init(_ container: TilingContainer) {
        orientation = container.orientation
        layout = container.layout
        children = container.children.map {
            switch $0.tilingTreeNodeCasesOrDie() {
                case .window(let w): .window(w.windowId)
                case .tilingContainer(let c): .split(LayoutSplit(c))
            }
        }
    }

    var windowIds: [OpaqueWindowId] {
        children.flatMap {
            switch $0 {
                case .window(let id): [id]
                case .split(let s): s.windowIds
            }
        }
    }

    var depth: Int {
        1 + (children.compactMap { if case .split(let s) = $0 { s.depth } else { nil } }.max() ?? 0)
    }

    /// The fixed point of `Workspace.normalizeContainers` for this tree, assuming every window is alive.
    /// A single normalization pass doesn't always reach it: the root absorbs at most one single container child per pass.
    func canonical(_ flags: NormalizationFlags) -> LayoutSplit {
        var current = self
        while true {
            let next = current.normalizedOnce(flags)
            if next == current { return current }
            current = next
        }
    }

    /// Mirrors one `Workspace.normalizeContainers` pass (normalizeContainers.swift, TilingContainer.swift)
    private func normalizedOnce(_ flags: NormalizationFlags) -> LayoutSplit {
        var root = self
        if flags.flatten, let single = root.children.singleOrNil(), case .split(let child) = single {
            root = child
        }
        root.children = root.children.flatMap { $0.flattenedNonRoot(flags) }
        if flags.oppositeOrientation {
            root.children = root.children.map { $0.withNormalizedOrientation(parent: root.orientation, flags) }
        }
        return root
    }

    /// A deterministic digest of the tree's orientations, layouts, and window order.
    /// Weights and focus are not part of it, so a resize or a focus change keeps the token.
    var token: String {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325 // FNV-1a 64
        for byte in description.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return String(hash, radix: 16).leftPadded(to: 16, with: "0")
    }
}

extension LayoutSplit: CustomStringConvertible {
    /// For example: `h_tiles[1,v_accordion[2,3]]`
    var description: String {
        "\(orientation == .h ? "h" : "v")_\(layout.rawValue)[" + children.map {
            switch $0 {
                case .window(let id): id.description
                case .split(let s): s.description
            }
        }.joined(separator: ",") + "]"
    }
}

extension LayoutNode {
    fileprivate func flattenedNonRoot(_ flags: NormalizationFlags) -> [LayoutNode] {
        guard case .split(var split) = self else { return [self] }
        if flags.flatten, let child = split.children.singleOrNil() {
            return child.flattenedNonRoot(flags)
        }
        split.children = split.children.flatMap { $0.flattenedNonRoot(flags) }
        return split.children.isEmpty ? [] : [.split(split)]
    }

    /// A container left with one child by this pass is `mustBeFlattened`; it takes its parent's orientation
    fileprivate func withNormalizedOrientation(parent: Orientation, _ flags: NormalizationFlags) -> LayoutNode {
        guard case .split(var split) = self else { return self }
        split.orientation = flags.flatten && split.children.count == 1 ? parent : parent.opposite
        split.children = split.children.map { $0.withNormalizedOrientation(parent: split.orientation, flags) }
        return .split(split)
    }
}

extension String {
    fileprivate func leftPadded(to length: Int, with pad: Character) -> String {
        count >= length ? self : String(repeating: pad, count: length - count) + self
    }
}

/// The JSON envelope of `read-layout` output and `apply-layout` input
struct LayoutEnvelope: Codable, Equatable, Sendable {
    static let currentVersion = 1

    let version: Int
    let serverInstance: String
    let workspace: String
    let token: String
    let root: LayoutSplit

    enum CodingKeys: String, CodingKey {
        case version
        case serverInstance = "server-instance"
        case workspace
        case token
        case root
    }
}

private enum LayoutNodeCodingKeys: String, CodingKey {
    case type, orientation, layout, children
    case windowId = "window-id"
}

extension LayoutSplit: Codable {
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: LayoutNodeCodingKeys.self)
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
        children = try c.decode([LayoutNode].self, forKey: .children)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: LayoutNodeCodingKeys.self)
        try c.encode("split", forKey: .type)
        try c.encode(orientation == .h ? "h" : "v", forKey: .orientation)
        try c.encode(layout.rawValue, forKey: .layout)
        try c.encode(children, forKey: .children)
    }
}

extension LayoutNode: Codable {
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: LayoutNodeCodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
            case "split": self = .split(try LayoutSplit(from: decoder))
            case "window": self = .window(try c.decode(OpaqueWindowId.self, forKey: .windowId))
            case let other: throw DecodingError.dataCorruptedError(
                    forKey: .type, in: c, debugDescription: "Expected 'split' or 'window', got '\(other)'")
        }
    }

    func encode(to encoder: any Encoder) throws {
        switch self {
            case .split(let s): try s.encode(to: encoder)
            case .window(let id):
                var c = encoder.container(keyedBy: LayoutNodeCodingKeys.self)
                try c.encode("window", forKey: .type)
                try c.encode(id, forKey: .windowId)
        }
    }
}
