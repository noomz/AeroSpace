@testable import AppBundle
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct TilingLifeStatusLayoutTest {
    init() { setUpWorkspacesForTests() }

    /// After an unlock, refresh() marks the windows alive after the session's normalizeContainers ran, so the column
    /// still has the status it got behind the lock. Layout must not skip the column: layoutTiles would keep its space in
    /// the other window's weight, and the workspace would settle at 3:1 once the next session marks the column alive
    @Test func layoutReadsFreshContainerStatusAfterWindowsComeBack() async throws {
        let workspace = Workspace.getOrCreate(byName: name)
        let rect = Rect(topLeftX: 0, topLeftY: 0, width: 100, height: 100)
        var windows: [TestWindow] = []
        var column: TilingContainer!
        workspace.rootTilingContainer.apply {
            windows.append(TestWindow.new(id: 1, parent: $0, rect: rect))
            column = TilingContainer.newVTiles(parent: $0, adaptiveWeight: 1).apply {
                windows.append(TestWindow.new(id: 2, parent: $0, rect: rect))
                windows.append(TestWindow.new(id: 3, parent: $0, rect: rect))
            }
        }
        let first = windows[0]
        workspace.normalizeContainers()
        try await workspace.layoutWorkspace()
        assertEquals(first.getWeight(.h), column.getWeight(.h))

        // Lock: the windows become invisible, and the next session's normalization marks the column dead
        for window in windows { window.lifeStatus = .invisible }
        workspace.normalizeContainers()
        // Unlock: refresh() marks the windows alive after that session's normalization, then the session lays out
        for window in windows { window.lifeStatus = .alive }
        try await workspace.layoutWorkspace()
        assertEquals(first.getWeight(.h), column.getWeight(.h))

        workspace.normalizeContainers() // The next session
        try await workspace.layoutWorkspace()
        assertEquals(first.getWeight(.h), column.getWeight(.h))
    }
}
