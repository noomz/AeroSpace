import Common

/// A workspace template: the tiling tree to build, with slots that windows fill by app bundle id
struct TemplateSplit: Equatable, Sendable {
    var orientation: Orientation
    var layout: Layout
    var children: [TemplateNode]
}

enum TemplateNode: Equatable, Sendable {
    case split(TemplateSplit)
    case slot(appBundleId: String)
}

struct TemplateWindow: Equatable, Sendable {
    let id: OpaqueWindowId
    let appBundleId: String?
}

/// Projects `windows`, the workspace's tiled windows in their current tree order, onto `template`.
///
/// Each window goes to the first slot, depth-first, whose app bundle id matches. A slot's windows are ordered by id.
/// Unmatched windows go to the end of the root in their given order. Then empty splits are dropped, single-child
/// splits collapse, a split nested in a split of the same orientation and layout merges into it, and a root whose
/// only child is a split takes that split's place.
// periphery:ignore - workspace templates will call it; until then only tests do
func project(_ template: TemplateSplit, _ windows: [TemplateWindow]) -> LayoutSplit {
    var slots: [String] = []
    func collectSlots(_ split: TemplateSplit) {
        for child in split.children {
            switch child {
                case .slot(let app): slots.append(app)
                case .split(let s): collectSlots(s)
            }
        }
    }
    collectSlots(template)

    var slotWindows = Array(repeating: [OpaqueWindowId](), count: slots.count)
    var rest: [OpaqueWindowId] = []
    for window in windows {
        if let i = slots.firstIndex(where: { $0 == window.appBundleId }) {
            slotWindows[i].append(window.id)
        } else {
            rest.append(window.id)
        }
    }

    var nextSlot = 0
    func fill(_ split: TemplateSplit) -> LayoutSplit {
        LayoutSplit(orientation: split.orientation, layout: split.layout, children: split.children.flatMap { child -> [LayoutNode] in
            switch child {
                case .split(let s): return [.split(fill(s))]
                case .slot:
                    defer { nextSlot += 1 }
                    return slotWindows[nextSlot].sorted { $0.rawId < $1.rawId }.map(LayoutNode.window)
            }
        })
    }
    var root = fill(template)
    root.children += rest.map(LayoutNode.window)
    root.children = collapsedChildren(of: root)
    while let single = root.children.singleOrNil(), case .split(let child) = single {
        root = child
    }
    return root
}

/// Bottom-up, so each child is already collapsed when its parent looks at it
private func collapsedChildren(of split: LayoutSplit) -> [LayoutNode] {
    split.children.flatMap { child -> [LayoutNode] in
        guard case .split(var sub) = child else { return [child] }
        sub.children = collapsedChildren(of: sub)
        let collapsed: LayoutNode
        switch sub.children.count {
            case 0: return []
            case 1: collapsed = sub.children[0]
            default: collapsed = .split(sub)
        }
        if case .split(let s) = collapsed, s.orientation == split.orientation, s.layout == split.layout {
            return s.children
        }
        return [collapsed]
    }
}
