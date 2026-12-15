@testable import AppBundle
import Common
import CoreGraphics
import Foundation
import Testing

@MainActor
@Suite(.serializedGlobally)
struct PrivateSpaceRecoveryTest {
    @MainActor
    private final class MockSkyLight: PrivateSpaceSkyLight {
        var nextSpaceIds: [UInt64] = []
        var userVisibleSpaces: Set<UInt64> = [1, 2]
        var desktopSpaceForPoint: (CGPoint) -> UInt64 = { _ in 1 }
        /// Space IDs reported for each window AFTER `moveWindows` runs.
        var windowSpacesAfterMove: [UInt32: Set<UInt64>] = [:]
        /// Windows that refuse to leave the private Space on move.
        var stubbornWindowIds: Set<UInt32> = []

        private(set) var movedBatches: [(spaceId: UInt64, windowIds: Set<UInt32>)] = []
        private(set) var destroyedSpaceIds: [UInt64] = []
        private(set) var createdSpaceIds: [UInt64] = []

        func createSpace() -> UInt64? {
            guard !nextSpaceIds.isEmpty else { return nil }
            let id = nextSpaceIds.removeFirst()
            createdSpaceIds.append(id)
            return id
        }

        func moveWindows(_ windowIds: [UInt32], toSpace spaceId: UInt64) {
            movedBatches.append((spaceId: spaceId, windowIds: Set(windowIds)))
            for wid in windowIds {
                if stubbornWindowIds.contains(wid) {
                    // Window stays out of user-visible spaces
                    windowSpacesAfterMove[wid] = []
                } else {
                    windowSpacesAfterMove[wid] = [spaceId]
                }
            }
        }

        func destroySpace(_ spaceId: UInt64) {
            destroyedSpaceIds.append(spaceId)
        }

        func desktopSpace(ofDisplayAt point: CGPoint) -> UInt64 {
            desktopSpaceForPoint(point)
        }

        func spaceIds(ofWindow windowId: UInt32) -> Set<UInt64> {
            windowSpacesAfterMove[windowId] ?? []
        }

        func userVisibleSpaceIds() -> Set<UInt64> {
            userVisibleSpaces
        }
    }

    private func withTempJournalUrl(_ body: (URL) throws -> ()) rethrows {
        let dir = FileManager.default.temporaryDirectory
            .appending(component: "aerospace-privatespace-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(component: "private-space.json")
        PrivateSpace.resetStateForTests()
        defer {
            PrivateSpace.resetStateForTests()
            try? FileManager.default.removeItem(at: dir)
        }
        try body(url)
    }

    private func makeEnv(
        skyLight: MockSkyLight?,
        session: String = "boot-1/login-1",
        existingCenters: [UInt32: CGPoint] = [:],
        journalUrl: URL,
    ) -> PrivateSpaceEnvironment {
        PrivateSpaceEnvironment(
            skyLight: { skyLight },
            sessionId: { session },
            windowCenter: { existingCenters[$0] },
            journalUrl: { journalUrl },
        )
    }

    // MARK: - V71 & C37: Structured recovery results

    @Test func missingJournalReturnsEmptyAndClearsStrandedFlag() {
        withTempJournalUrl { url in
            let sky = MockSkyLight()
            let env = makeEnv(skyLight: sky, journalUrl: url)

            let result = PrivateSpace.recoverFromJournal(env: env)
            assertEquals(result, .empty)
            assertEquals(result.hasStrandedWindows, false)
            assertEquals(PrivateSpace.hasStrandedRecoveryWindows, false)
            assertEquals(sky.movedBatches.isEmpty, true)
            assertEquals(sky.destroyedSpaceIds, [])
        }
    }

    @Test func corruptJournalReturnsEmptyAndClearsStrandedFlag() throws {
        try withTempJournalUrl { url in
            try Data("not valid json".utf8).write(to: url)
            let sky = MockSkyLight()
            let env = makeEnv(skyLight: sky, journalUrl: url)

            let result = PrivateSpace.recoverFromJournal(env: env)
            assertEquals(result, .empty)
            assertEquals(PrivateSpace.hasStrandedRecoveryWindows, false)
            assertEquals(sky.movedBatches.isEmpty, true)
        }
    }

    @Test func differentSessionJournalIsDeletedWithoutMovingOrDestroying() {
        withTempJournalUrl { url in
            let stale = PrivateSpaceJournal(session: "boot-old/login-old", spaceId: 77, windowIds: [10, 20])
            assertEquals(stale.write(to: url), true)

            let sky = MockSkyLight()
            let env = makeEnv(
                skyLight: sky,
                session: "boot-new/login-new",
                existingCenters: [10: CGPoint(x: 100, y: 100), 20: CGPoint(x: 200, y: 200)],
                journalUrl: url,
            )

            let result = PrivateSpace.recoverFromJournal(env: env)
            assertEquals(result, .empty)
            assertEquals(PrivateSpace.hasStrandedRecoveryWindows, false)
            assertEquals(sky.movedBatches.isEmpty, true)
            assertEquals(sky.destroyedSpaceIds, [])
            assertEquals(PrivateSpaceJournal.read(from: url), nil)
        }
    }

    @Test func fullRecoveryReturnsRestoredIdsExcludesClosedWindowsAndDeletesJournal() {
        withTempJournalUrl { url in
            // Window 10 and 20 exist; window 30 was closed before recovery
            let journal = PrivateSpaceJournal(session: "boot-1/login-1", spaceId: 77, windowIds: [10, 20, 30])
            assertEquals(journal.write(to: url), true)

            let sky = MockSkyLight()
            let env = makeEnv(
                skyLight: sky,
                existingCenters: [10: CGPoint(x: 100, y: 100), 20: CGPoint(x: 200, y: 200)],
                journalUrl: url,
            )

            let result = PrivateSpace.recoverFromJournal(env: env)
            assertEquals(result, PrivateSpaceRecoveryResult(restoredIds: [10, 20], strandedIds: []))
            assertEquals(result.hasStrandedWindows, false)
            assertEquals(PrivateSpace.lastRecoveryResult, result)
            assertEquals(PrivateSpace.hasStrandedRecoveryWindows, false)
            assertEquals(sky.destroyedSpaceIds, [77])
            assertEquals(PrivateSpaceJournal.read(from: url), nil)
        }
    }

    @Test func partialRecoveryReportsRestoredAndStrandedIdsAndPreservesJournal() {
        withTempJournalUrl { url in
            let journal = PrivateSpaceJournal(session: "boot-1/login-1", spaceId: 77, windowIds: [10, 20, 30])
            assertEquals(journal.write(to: url), true)

            let sky = MockSkyLight()
            sky.stubbornWindowIds = [20]
            let env = makeEnv(
                skyLight: sky,
                existingCenters: [
                    10: CGPoint(x: 100, y: 100),
                    20: CGPoint(x: 200, y: 200),
                ],
                journalUrl: url,
            )

            let result = PrivateSpace.recoverFromJournal(env: env)
            assertEquals(result, PrivateSpaceRecoveryResult(restoredIds: [10], strandedIds: [20]))
            assertEquals(result.hasStrandedWindows, true)
            assertEquals(PrivateSpace.hasStrandedRecoveryWindows, true)
            // Space 77 still holds stranded window 20 -> must NOT be destroyed
            assertEquals(sky.destroyedSpaceIds, [])
            // Journal on disk keeps only stranded window 20
            assertEquals(
                PrivateSpaceJournal.read(from: url),
                PrivateSpaceJournal(session: "boot-1/login-1", spaceId: 77, windowIds: [20]),
            )
        }
    }

    // MARK: - V71: Preserving stranded entries ahead of getOrCreate()

    @Test func getOrCreatePreservesStrandedEntriesAcrossNewSpaceStashAndUnstash() {
        withTempJournalUrl { url in
            let initial = PrivateSpaceJournal(session: "boot-1/login-1", spaceId: 77, windowIds: [10, 20])
            assertEquals(initial.write(to: url), true)

            let sky = MockSkyLight()
            sky.stubbornWindowIds = [20]
            sky.nextSpaceIds = [88]
            let env = makeEnv(
                skyLight: sky,
                existingCenters: [
                    10: CGPoint(x: 100, y: 100),
                    20: CGPoint(x: 200, y: 200),
                ],
                journalUrl: url,
            )

            let recovered = PrivateSpace.recoverFromJournal(env: env)
            assertEquals(recovered, PrivateSpaceRecoveryResult(restoredIds: [10], strandedIds: [20]))
            assertEquals(PrivateSpace.hasStrandedRecoveryWindows, true)

            // Subsequent getOrCreate() must NOT overwrite stranded space 77 / window 20
            let space = PrivateSpace.getOrCreate(env: env)
            #expect(space != nil)
            assertEquals(sky.createdSpaceIds, [88])
            assertEquals(
                PrivateSpaceJournal.read(from: url),
                PrivateSpaceJournal(
                    session: "boot-1/login-1",
                    spaceId: 88,
                    windowIds: [],
                    strandedEntries: [PrivateSpaceJournalEntry(spaceId: 77, windowIds: [20])],
                ),
            )

            // Subsequent stash and unstash on space 88 also preserve stranded entry 77
            assertEquals(space?.stashWindowIds([30]), true)
            assertEquals(
                PrivateSpaceJournal.read(from: url),
                PrivateSpaceJournal(
                    session: "boot-1/login-1",
                    spaceId: 88,
                    windowIds: [30],
                    strandedEntries: [PrivateSpaceJournalEntry(spaceId: 77, windowIds: [20])],
                ),
            )

            space?.unstash([30], toDisplayAt: CGPoint(x: 50, y: 50))
            assertEquals(
                PrivateSpaceJournal.read(from: url),
                PrivateSpaceJournal(
                    session: "boot-1/login-1",
                    spaceId: 88,
                    windowIds: [],
                    strandedEntries: [PrivateSpaceJournalEntry(spaceId: 77, windowIds: [20])],
                ),
            )
            // C37 stranded recovery gate remains active
            assertEquals(PrivateSpace.hasStrandedRecoveryWindows, true)
        }
    }

    @Test func getOrCreateBeforeRecoverFromJournalDefensivelyPreservesOnDiskSameSessionEntries() {
        withTempJournalUrl { url in
            let existing = PrivateSpaceJournal(session: "boot-1/login-1", spaceId: 77, windowIds: [20])
            assertEquals(existing.write(to: url), true)

            let sky = MockSkyLight()
            sky.nextSpaceIds = [88]
            let env = makeEnv(skyLight: sky, journalUrl: url)

            // Even if getOrCreate() runs before recoverFromJournal(), disk entries are preserved
            let space = PrivateSpace.getOrCreate(env: env)
            #expect(space != nil)
            assertEquals(
                PrivateSpaceJournal.read(from: url),
                PrivateSpaceJournal(
                    session: "boot-1/login-1",
                    spaceId: 88,
                    windowIds: [],
                    strandedEntries: [PrivateSpaceJournalEntry(spaceId: 77, windowIds: [20])],
                ),
            )
            assertEquals(PrivateSpace.hasStrandedRecoveryWindows, true)
        }
    }

    @Test func multiSpaceRecoveryDestroysOnlyEmptiedSpacesAndClearsWhenAllReturn() {
        withTempJournalUrl { url in
            // Journal carrying active space 88 ([30]) + earlier stranded space 77 ([20])
            let journal = PrivateSpaceJournal(
                session: "boot-1/login-1",
                spaceId: 88,
                windowIds: [30],
                strandedEntries: [PrivateSpaceJournalEntry(spaceId: 77, windowIds: [20])],
            )
            assertEquals(journal.write(to: url), true)

            let sky = MockSkyLight()
            sky.stubbornWindowIds = [20] // 30 returns, 20 remains stranded
            let env = makeEnv(
                skyLight: sky,
                existingCenters: [
                    20: CGPoint(x: 200, y: 200),
                    30: CGPoint(x: 300, y: 300),
                ],
                journalUrl: url,
            )

            let firstPass = PrivateSpace.recoverFromJournal(env: env)
            assertEquals(firstPass, PrivateSpaceRecoveryResult(restoredIds: [30], strandedIds: [20]))
            // Space 88 emptied -> destroyed; space 77 still has 20 -> preserved
            assertEquals(sky.destroyedSpaceIds, [88])
            assertEquals(
                PrivateSpaceJournal.read(from: url),
                PrivateSpaceJournal(session: "boot-1/login-1", spaceId: 77, windowIds: [20]),
            )
            assertEquals(PrivateSpace.hasStrandedRecoveryWindows, true)

            // Next launch: window 20 finally returns
            sky.stubbornWindowIds = []
            let secondPass = PrivateSpace.recoverFromJournal(env: env)
            assertEquals(secondPass, PrivateSpaceRecoveryResult(restoredIds: [20], strandedIds: []))
            assertEquals(sky.destroyedSpaceIds, [88, 77])
            assertEquals(PrivateSpaceJournal.read(from: url), nil)
            assertEquals(PrivateSpace.hasStrandedRecoveryWindows, false)
        }
    }

    @Test func restoreWindowsAndDestroyRetriesStrandedEntriesAndPreservesStillStranded() {
        withTempJournalUrl { url in
            let initial = PrivateSpaceJournal(session: "boot-1/login-1", spaceId: 77, windowIds: [20])
            assertEquals(initial.write(to: url), true)

            let sky = MockSkyLight()
            sky.stubbornWindowIds = [20]
            sky.nextSpaceIds = [88]
            let env = makeEnv(
                skyLight: sky,
                existingCenters: [
                    20: CGPoint(x: 200, y: 200),
                    30: CGPoint(x: 300, y: 300),
                ],
                journalUrl: url,
            )

            _ = PrivateSpace.recoverFromJournal(env: env)
            let space = PrivateSpace.getOrCreate(env: env)
            assertEquals(space?.stashWindowIds([30]), true)

            // Quit: 30 returns, 20 still stranded -> 88 destroyed, 77 kept on disk
            space?.restoreWindowsAndDestroy()
            assertEquals(PrivateSpace.current == nil, true)
            assertEquals(sky.destroyedSpaceIds, [88])
            assertEquals(
                PrivateSpaceJournal.read(from: url),
                PrivateSpaceJournal(session: "boot-1/login-1", spaceId: 77, windowIds: [20]),
            )
            assertEquals(PrivateSpace.hasStrandedRecoveryWindows, true)
        }
    }

    @Test func unavailableSkyLightWithSameSessionJournalReportsStrandedAndPreservesFile() {
        withTempJournalUrl { url in
            let journal = PrivateSpaceJournal(session: "boot-1/login-1", spaceId: 77, windowIds: [10, 20])
            assertEquals(journal.write(to: url), true)

            let env = makeEnv(skyLight: nil, journalUrl: url)
            let result = PrivateSpace.recoverFromJournal(env: env)

            assertEquals(result, PrivateSpaceRecoveryResult(restoredIds: [], strandedIds: [10, 20]))
            assertEquals(PrivateSpace.hasStrandedRecoveryWindows, true)
            assertEquals(PrivateSpaceJournal.read(from: url), journal)
        }
    }

    @Test func legacySingleSpaceJournalJsonDecodesWithEmptyStrandedEntries() throws {
        let legacyJson = #"{"session":"boot-1/login-1","spaceId":77,"windowIds":[10,20]}"#
        let decoded = try JSONDecoder().decode(PrivateSpaceJournal.self, from: Data(legacyJson.utf8))
        assertEquals(
            decoded,
            PrivateSpaceJournal(session: "boot-1/login-1", spaceId: 77, windowIds: [10, 20], strandedEntries: []),
        )
    }

    // MARK: - V83 (B16): stranded gate is re-evaluated, never latched

    private func strandAfterRecovery(_ sky: MockSkyLight, ids: Set<UInt32>, url: URL, centers: [UInt32: CGPoint]) -> PrivateSpaceEnvironment {
        let journal = PrivateSpaceJournal(session: "boot-1/login-1", spaceId: 50, windowIds: ids)
        assertEquals(journal.write(to: url), true)
        sky.stubbornWindowIds = ids
        let env = makeEnv(skyLight: sky, existingCenters: centers, journalUrl: url)
        let result = PrivateSpace.recoverFromJournal(env: env)
        assertEquals(result.strandedIds, ids)
        assertEquals(PrivateSpace.hasStrandedRecoveryWindows, true)
        return env
    }

    @Test func testV83_strandedIdsHeldByCurrentPrivateSpaceClearGateAndJournal() {
        withTempJournalUrl { url in
            let sky = MockSkyLight()
            let centers: [UInt32: CGPoint] = [10: CGPoint(x: 1, y: 1), 20: CGPoint(x: 2, y: 2)]
            let env = strandAfterRecovery(sky, ids: [10, 20], url: url, centers: centers)
            sky.nextSpaceIds = [60]
            let current = PrivateSpace.getOrCreate(env: env)
            assertEquals(current != nil, true)
            assertEquals(current?.stashWindowIds([10, 20]), true)

            assertEquals(PrivateSpace.reevaluateStrandedRecovery(boundWindowIds: [], env: env), false)
            assertEquals(PrivateSpace.hasStrandedRecoveryWindows, false)
            let onDisk = PrivateSpaceJournal.read(from: url)
            assertEquals(onDisk?.spaceId, 60)
            assertEquals(onDisk?.windowIds, [10, 20])
            assertEquals(onDisk?.strandedEntries, [])
        }
    }

    @Test func testV83_boundClosedOrUserVisibleIdsClearGate() {
        withTempJournalUrl { url in
            let sky = MockSkyLight()
            let centers: [UInt32: CGPoint] = [10: CGPoint(x: 1, y: 1), 20: CGPoint(x: 2, y: 2), 30: CGPoint(x: 3, y: 3)]
            _ = strandAfterRecovery(sky, ids: [10, 20, 30], url: url, centers: centers)
            sky.windowSpacesAfterMove[30] = [1] // back in a user-visible Space
            // window 20 closed since recovery; window 10 is bound in the live tree
            let later = makeEnv(skyLight: sky, existingCenters: [10: centers[10]!, 30: centers[30]!], journalUrl: url)

            assertEquals(PrivateSpace.reevaluateStrandedRecovery(boundWindowIds: [10], env: later), false)
            assertEquals(PrivateSpace.hasStrandedRecoveryWindows, false)
            assertEquals(PrivateSpace.lastRecoveryResult.strandedIds, [])
        }
    }

    @Test func testV83_genuinelyStrandedIdKeepsGateUntilItReturns() {
        withTempJournalUrl { url in
            let sky = MockSkyLight()
            let centers: [UInt32: CGPoint] = [10: CGPoint(x: 1, y: 1), 20: CGPoint(x: 2, y: 2)]
            let env = strandAfterRecovery(sky, ids: [10, 20], url: url, centers: centers)
            sky.windowSpacesAfterMove[20] = [2]

            assertEquals(PrivateSpace.reevaluateStrandedRecovery(boundWindowIds: [], env: env), true)
            assertEquals(PrivateSpace.lastRecoveryResult.strandedIds, [10])
            assertEquals(PrivateSpace.preservedStrandedEntries.flatMap(\.windowIds), [10])

            sky.windowSpacesAfterMove[10] = [1]
            assertEquals(PrivateSpace.reevaluateStrandedRecovery(boundWindowIds: [], env: env), false)
            assertEquals(PrivateSpace.hasStrandedRecoveryWindows, false)
        }
    }
}
