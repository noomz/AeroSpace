@testable import AppBundle
import Common
import Foundation
import Testing

func h(_ children: LayoutNode...) -> LayoutNode { .split(LayoutSplit(orientation: .h, layout: .tiles, children: children)) }
func v(_ children: LayoutNode...) -> LayoutNode { .split(LayoutSplit(orientation: .v, layout: .tiles, children: children)) }
func hAcc(_ children: LayoutNode...) -> LayoutNode { .split(LayoutSplit(orientation: .h, layout: .accordion, children: children)) }
func vAcc(_ children: LayoutNode...) -> LayoutNode { .split(LayoutSplit(orientation: .v, layout: .accordion, children: children)) }
func w(_ id: UInt64) -> LayoutNode { .window(OpaqueWindowId(id)) }

extension LayoutNode {
    var asSplit: LayoutSplit {
        guard case .split(let s) = self else { die("\(self) is not a split") }
        return s
    }
}

/// Builds `tree` as the live tiling tree of `workspace` with test windows, without normalizing it
@MainActor
func buildLiveTree(_ tree: LayoutSplit, on workspace: Workspace) {
    workspace.rootTilingContainer.unbindFromParent()
    func build(_ split: LayoutSplit, _ parent: NonLeafTreeNodeObject) {
        let container = TilingContainer(parent: parent, adaptiveWeight: 1, split.orientation, split.layout, index: INDEX_BIND_LAST)
        for child in split.children {
            switch child {
                case .window(let id): TestWindow.new(id: id, parent: container)
                case .split(let s): build(s, container)
            }
        }
    }
    build(tree, workspace)
}

let allNormalizationFlags: [NormalizationFlags] = [false, true].flatMap { flatten in
    [false, true].map { NormalizationFlags(flatten: flatten, oppositeOrientation: $0) }
}

@MainActor
@Suite(.serializedGlobally)
struct LayoutTreeTest {
    init() { setUpWorkspacesForTests() }

    /// Shapes that exercise every normalization branch: root absorption (twice in a row), non-root flattening,
    /// empty containers, containers left with one child, same-orientation nesting, and accordions.
    static let shapes: [LayoutSplit] = [
        h(w(1), w(2)),
        h(v(h(w(1), w(2)))),
        h(v(v(w(1), w(2)))),
        h(v(w(1))),
        h(w(1), v(w(2))),
        h(v(), w(1)),
        h(w(1), v(h(w(2), w(3)))),
        h(w(1), h(w(2), w(3))),
        hAcc(w(1), vAcc(w(2), h(w(3), w(4)))),
        h(v(v(), h(w(1), w(2)))),
        h(v(v(), w(1)), h()),
        h(v(v(), h(w(1), w(2))), v()),
        v(),
        h(w(1)),
        h(v(w(1), w(2)), v(w(3), v(w(4), w(5)))),
        h(v(h(v(w(1), w(2)))), w(3)),
        v(h(w(1), w(2)), h(w(3), vAcc(w(4)), w(5))),
    ].map(\.asSplit)

    @MainActor
    private func liveFixedPoint(_ tree: LayoutSplit, _ flags: NormalizationFlags) -> LayoutSplit {
        setUpWorkspacesForTests()
        config.enableNormalizationFlattenContainers = flags.flatten
        config.enableNormalizationOppositeOrientationForNestedContainers = flags.oppositeOrientation
        let workspace = Workspace.getOrCreate(byName: name)
        buildLiveTree(tree, on: workspace)
        var previous = LayoutSplit(workspace.rootTilingContainer)
        for _ in 0 ..< 20 {
            workspace.normalizeContainers()
            let next = LayoutSplit(workspace.rootTilingContainer)
            if next == previous { break }
            previous = next
        }
        return previous
    }

    @Test func canonicalMatchesRepeatedLiveNormalization() {
        for flags in allNormalizationFlags {
            for shape in Self.shapes {
                assertEquals(shape.canonical(flags), liveFixedPoint(shape, flags), additionalMsg: "\(shape) \(flags)")
            }
        }
    }

    @Test func oneLiveNormalizationPassKeepsACanonicalTree() {
        for flags in allNormalizationFlags {
            for shape in Self.shapes {
                let canonical = shape.canonical(flags)
                assertEquals(canonical.canonical(flags), canonical)
                setUpWorkspacesForTests()
                config.enableNormalizationFlattenContainers = flags.flatten
                config.enableNormalizationOppositeOrientationForNestedContainers = flags.oppositeOrientation
                let workspace = Workspace.getOrCreate(byName: name)
                buildLiveTree(canonical, on: workspace)
                workspace.normalizeContainers()
                assertEquals(LayoutSplit(workspace.rootTilingContainer), canonical, additionalMsg: "\(flags)")
            }
        }
    }

    @Test func rootAbsorbsOnlyOneContainerPerLivePass() {
        // The reason canonical() iterates: one normalizeContainers pass leaves h[v[h[1,2]]] as v[h[1,2]]
        config.enableNormalizationFlattenContainers = true
        let workspace = Workspace.getOrCreate(byName: name)
        buildLiveTree(h(v(h(w(1), w(2)))).asSplit, on: workspace)
        workspace.normalizeContainers()
        assertEquals(LayoutSplit(workspace.rootTilingContainer), v(h(w(1), w(2))).asSplit)
        assertEquals(h(v(h(w(1), w(2)))).asSplit.canonical(.init(flatten: true, oppositeOrientation: false)), h(w(1), w(2)).asSplit)
    }

    @Test func envelopeJsonRoundTrip() throws {
        let envelope = LayoutEnvelope(
            version: 1,
            serverInstance: "instance",
            workspace: "C",
            token: "0123",
            root: h(w(1), vAcc(w(2), w(3))).asSplit,
        )
        let json = try #require(JSONEncoder.aeroSpaceDefault.encodeToString(envelope))
        assertEquals(try JSONDecoder().decode(LayoutEnvelope.self, from: Data(json.utf8)), envelope)
        let wire = """
            {"version":1,"server-instance":"instance","workspace":"C","token":"0123","root":
            {"type":"split","orientation":"h","layout":"tiles","children":[{"type":"window","window-id":1},
            {"type":"split","orientation":"v","layout":"accordion","children":[{"type":"window","window-id":2},{"type":"window","window-id":3}]}]}}
            """
        assertEquals(try JSONDecoder().decode(LayoutEnvelope.self, from: Data(wire.utf8)), envelope)
    }

    @Test func invalidWireNodesAreRejected() {
        let badRoot = #"{"type":"window","window-id":1}"#
        let badOrientation = #"{"type":"split","orientation":"x","layout":"tiles","children":[]}"#
        let badLayout = #"{"type":"split","orientation":"h","layout":"list","children":[]}"#
        let badType = #"{"type":"split","orientation":"h","layout":"tiles","children":[{"type":"slot"}]}"#
        for json in [badRoot, badOrientation, badLayout, badType] {
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(LayoutSplit.self, from: Data(json.utf8)) }
        }
    }

    @Test func tokenTracksOrderGroupingAndLayout() {
        let tree = h(w(1), v(w(2), w(3))).asSplit
        assertEquals(tree.token, h(w(1), v(w(2), w(3))).asSplit.token)
        assertEquals(tree.token.count, 16)
        for other in [h(w(1), v(w(3), w(2))), h(v(w(2), w(3)), w(1)), h(w(1), vAcc(w(2), w(3))), v(w(1), v(w(2), w(3))), h(w(1), w(2), w(3))] {
            assertNotEquals(tree.token, other.asSplit.token)
        }
    }
}
