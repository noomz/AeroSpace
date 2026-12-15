import AppKit
import Common

@MainActor
protocol PrivateSpaceSkyLight {
    func createSpace() -> UInt64?
    func moveWindows(_ windowIds: [UInt32], toSpace spaceId: UInt64)
    func destroySpace(_ spaceId: UInt64)
    func desktopSpace(ofDisplayAt point: CGPoint) -> UInt64
    func spaceIds(ofWindow windowId: UInt32) -> Set<UInt64>
    func userVisibleSpaceIds() -> Set<UInt64>
}

@MainActor
struct PrivateSpaceEnvironment {
    var skyLight: () -> (any PrivateSpaceSkyLight)?
    var sessionId: () -> String
    var windowCenter: (UInt32) -> CGPoint?
    var journalUrl: () -> URL

    static let live = PrivateSpaceEnvironment(
        skyLight: { AppBundle.skyLight },
        sessionId: { bootAndLoginSessionId() },
        windowCenter: { AppBundle.windowCenter($0) },
        journalUrl: { PrivateSpaceJournal.url },
    )
}

struct PrivateSpaceRecoveryResult: Equatable, Sendable {
    let restoredIds: Set<UInt32>
    let strandedIds: Set<UInt32>

    var hasStrandedWindows: Bool { !strandedIds.isEmpty }

    static let empty = PrivateSpaceRecoveryResult(restoredIds: [], strandedIds: [])
}

struct PrivateSpaceJournalEntry: Codable, Equatable, Sendable {
    let spaceId: UInt64
    var windowIds: Set<UInt32>
}

@MainActor
final class PrivateSpace {
    @MainActor static private(set) var current: PrivateSpace? = nil
    @MainActor private static var isUnsupported = false
    @MainActor static private(set) var lastRecoveryResult: PrivateSpaceRecoveryResult = .empty
    @MainActor static private(set) var preservedStrandedEntries: [PrivateSpaceJournalEntry] = []
    /// The environment that judged recovery, so V83 re-checks stranded windows against the same window server
    @MainActor private static var recoveryEnv: PrivateSpaceEnvironment? = nil

    /// True while `recoverFromJournal()` left windows stranded in a previous private Space (C37).
    @MainActor static var hasStrandedRecoveryWindows: Bool {
        lastRecoveryResult.hasStrandedWindows || !preservedStrandedEntries.isEmpty
    }

    private var journal: PrivateSpaceJournal
    private let env: PrivateSpaceEnvironment

    private init(_ journal: PrivateSpaceJournal, env: PrivateSpaceEnvironment) {
        self.journal = journal
        self.env = env
    }

    static func resetStateForTests() {
        current = nil
        isUnsupported = false
        lastRecoveryResult = .empty
        preservedStrandedEntries = []
        recoveryEnv = nil
    }

    static func getOrCreate(env: PrivateSpaceEnvironment = .live) -> PrivateSpace? {
        if let current { return current }
        if isUnsupported { return nil }
        guard let skyLight = env.skyLight(), let spaceId = skyLight.createSpace() else {
            isUnsupported = true
            eprint("Can't create a private Space. Falling back to hiding windows in the screen corner")
            return nil
        }
        let session = env.sessionId()
        let journalUrl = env.journalUrl()

        // Preserve any stranded entries from recovery AND defensively from any same-session journal
        // still on disk so getOrCreate() can never overwrite stranded window tracking (V71).
        var carriedEntries = preservedStrandedEntries
        if let existing = PrivateSpaceJournal.read(from: journalUrl), existing.session == session {
            carriedEntries.append(contentsOf: existing.allEntries.filter { !$0.windowIds.isEmpty })
        }
        let mergedCarried = PrivateSpaceJournal.mergeEntries(carriedEntries).filter { !$0.windowIds.isEmpty }
        preservedStrandedEntries = mergedCarried

        var initialWindowIds: Set<UInt32> = []
        var strandedEntries: [PrivateSpaceJournalEntry] = []
        for entry in mergedCarried {
            if entry.spaceId == spaceId {
                initialWindowIds.formUnion(entry.windowIds)
            } else {
                strandedEntries.append(entry)
            }
        }

        let journal = PrivateSpaceJournal(
            session: session,
            spaceId: spaceId,
            windowIds: initialWindowIds,
            strandedEntries: strandedEntries,
        )
        guard journal.write(to: journalUrl) else {
            skyLight.destroySpace(spaceId)
            isUnsupported = true
            eprint("Falling back to hiding windows in the screen corner")
            return nil
        }
        current = PrivateSpace(journal, env: env)
        return current
    }

    /// Returns false when the windows weren't stashed, because a crash would strand windows the journal doesn't name
    func stash(_ windows: [MacWindow], monitorRect: Rect) -> Bool {
        guard let skyLight = env.skyLight() else { return false }
        if windows.isEmpty { return true }
        let state = signposter.beginInterval(#function, "windows: \(windows.count)")
        defer { signposter.endInterval(#function, state) }
        let windowIds = windows.compactMap(\.nativeWindowId)
        guard recordStashedWindowIds(windowIds, using: skyLight) else { return false }
        windows.forEach { $0.markHiddenInPrivateSpace(monitorRect: monitorRect) }
        return true
    }

    /// Internal helper to exercise journal-preserving stash writes in unit tests without live AX windows.
    func stashWindowIds(_ windowIds: [UInt32]) -> Bool {
        guard let skyLight = env.skyLight() else { return false }
        if windowIds.isEmpty { return true }
        return recordStashedWindowIds(windowIds, using: skyLight)
    }

    private func recordStashedWindowIds(_ windowIds: [UInt32], using skyLight: any PrivateSpaceSkyLight) -> Bool {
        var updated = journal
        updated.windowIds.formUnion(windowIds)
        guard updated.write(to: env.journalUrl()) else { return false }
        journal = updated
        skyLight.moveWindows(windowIds, toSpace: journal.spaceId)
        return true
    }

    /// The windows the window server keeps in the private Space although AeroSpace shows them.
    /// macOS 27.2 pulled windows back in after they had left it, and nothing else would bring them out.
    /// Even AeroSpace's own connection can't see the private Space, so such a window reports no user Space
    func stranded(_ windowIds: [UInt32]) -> [UInt32] {
        guard let skyLight = env.skyLight(), !windowIds.isEmpty else { return [] }
        let userSpaceIds = skyLight.userVisibleSpaceIds()
        if userSpaceIds.isEmpty { return [] }
        return windowIds.filter { skyLight.spaceIds(ofWindow: $0).isDisjoint(with: userSpaceIds) }
    }

    func unstash(_ windowIds: [UInt32], toDisplayAt point: CGPoint) {
        guard let skyLight = env.skyLight(), !windowIds.isEmpty else { return }
        let state = signposter.beginInterval(#function, "windows: \(windowIds.count)")
        defer { signposter.endInterval(#function, state) }
        skyLight.moveWindows(windowIds, toSpace: skyLight.desktopSpace(ofDisplayAt: point))
        journal.windowIds.subtract(windowIds)
        _ = journal.write(to: env.journalUrl()) // A stale entry only names a window that is already back
    }

    func restoreWindowsAndDestroy() {
        let userVisibleSpaceIds = env.skyLight()?.userVisibleSpaceIds() ?? []
        let recovery = PrivateSpaceRecovery(journal, session: journal.session, userVisibleSpaceIds: userVisibleSpaceIds)
        let result = PrivateSpace.restore(journal, recovery, env: env)
        PrivateSpace.lastRecoveryResult = result
        PrivateSpace.current = nil
    }

    /// V83: re-checks the windows recovery left stranded, so one false positive can't block checkpoints for the
    /// whole server lifetime. A window stops counting once it is gone, bound in the tree, held by the current
    /// private Space, or back in a user-visible Space. Returns whether any window is still stranded (C37 gate)
    @discardableResult
    static func reevaluateStrandedRecovery(
        boundWindowIds: @autoclosure () -> Set<UInt32>,
        env explicitEnv: PrivateSpaceEnvironment? = nil,
    ) -> Bool {
        guard hasStrandedRecoveryWindows else { return false }
        let env = explicitEnv ?? recoveryEnv ?? .live
        let candidates = preservedStrandedEntries.reduce(into: lastRecoveryResult.strandedIds) { $0.formUnion($1.windowIds) }
        let bound = boundWindowIds()
        let held = current?.journal.windowIds ?? []
        let skyLight = env.skyLight()
        let userSpaceIds = skyLight?.userVisibleSpaceIds() ?? []
        let stillStranded = candidates.filter { id in
            guard env.windowCenter(id) != nil, !bound.contains(id), !held.contains(id) else { return false }
            guard let skyLight, !userSpaceIds.isEmpty else { return true }
            return skyLight.spaceIds(ofWindow: id).isDisjoint(with: userSpaceIds)
        }
        if stillStranded == candidates { return true }
        preservedStrandedEntries = preservedStrandedEntries.keepingOnly(stillStranded)
        lastRecoveryResult = PrivateSpaceRecoveryResult(
            restoredIds: lastRecoveryResult.restoredIds.union(candidates.subtracting(stillStranded)),
            strandedIds: lastRecoveryResult.strandedIds.intersection(stillStranded),
        )
        current?.keepStrandedEntries(only: stillStranded)
        return hasStrandedRecoveryWindows
    }

    private func keepStrandedEntries(only ids: Set<UInt32>) {
        var updated = journal
        updated.strandedEntries = updated.strandedEntries.keepingOnly(ids)
        guard updated != journal, updated.write(to: env.journalUrl()) else { return }
        journal = updated
    }

    @discardableResult
    static func recoverFromJournal(env: PrivateSpaceEnvironment = .live) -> PrivateSpaceRecoveryResult {
        recoveryEnv = env
        let journalUrl = env.journalUrl()
        guard let journal = PrivateSpaceJournal.read(from: journalUrl) else {
            preservedStrandedEntries = []
            lastRecoveryResult = .empty
            return .empty
        }
        let currentSession = env.sessionId()
        guard journal.session == currentSession else {
            // Stale journal from another boot or login session: discard without touching current Spaces
            PrivateSpaceJournal.delete(at: journalUrl)
            preservedStrandedEntries = []
            lastRecoveryResult = .empty
            return .empty
        }
        guard let skyLight = env.skyLight() else {
            let nonEmpty = journal.allEntries.filter { !$0.windowIds.isEmpty }
            if nonEmpty.isEmpty {
                PrivateSpaceJournal.delete(at: journalUrl)
                preservedStrandedEntries = []
                lastRecoveryResult = .empty
                return .empty
            }
            let strandedIds = nonEmpty.reduce(into: Set<UInt32>()) { $0.formUnion($1.windowIds) }
            preservedStrandedEntries = nonEmpty
            let result = PrivateSpaceRecoveryResult(restoredIds: [], strandedIds: strandedIds)
            lastRecoveryResult = result
            return result
        }
        let recovery = PrivateSpaceRecovery(
            journal,
            session: currentSession,
            userVisibleSpaceIds: skyLight.userVisibleSpaceIds(),
        )
        let result = restore(journal, recovery, env: env)
        lastRecoveryResult = result
        return result
    }

    @discardableResult
    private static func restore(
        _ journal: PrivateSpaceJournal,
        _ recovery: PrivateSpaceRecovery,
        env: PrivateSpaceEnvironment,
    ) -> PrivateSpaceRecoveryResult {
        guard let skyLight = env.skyLight() else {
            let nonEmpty = journal.allEntries.filter { !$0.windowIds.isEmpty }
            preservedStrandedEntries = nonEmpty
            let strandedIds = nonEmpty.reduce(into: Set<UInt32>()) { $0.formUnion($1.windowIds) }
            return PrivateSpaceRecoveryResult(restoredIds: [], strandedIds: strandedIds)
        }
        if !recovery.windowIdsToRestore.isEmpty {
            Dictionary(grouping: recovery.windowIdsToRestore) { skyLight.desktopSpace(ofDisplayAt: env.windowCenter($0) ?? .zero) }
                .forEach { space, windowIds in skyLight.moveWindows(windowIds, toSpace: space) }
        }
        // Other connections can't see the private Space, so a stranded window may report no Space at all.
        // A window that no longer exists can't be brought back and doesn't count
        let userSpaceIds = skyLight.userVisibleSpaceIds()
        var restoredIds: Set<UInt32> = []
        var strandedIds: Set<UInt32> = []
        for windowId in recovery.windowIdsToRestore {
            guard env.windowCenter(windowId) != nil else { continue }
            if skyLight.spaceIds(ofWindow: windowId).isDisjoint(with: userSpaceIds) {
                strandedIds.insert(windowId)
            } else {
                restoredIds.insert(windowId)
            }
        }
        let remaining = journal.afterRestore(stranded: strandedIds)
        let spacesStillStranded = Set(remaining?.allEntries.map(\.spaceId) ?? [])
        for spaceId in recovery.spaceIdsToDestroy where !spacesStillStranded.contains(spaceId) {
            skyLight.destroySpace(spaceId)
        }
        let journalUrl = env.journalUrl()
        if let left = remaining {
            eprint("\(left.allWindowIds.count) windows are still in the private Space. AeroSpace retries on the next launch")
            _ = left.write(to: journalUrl)
            preservedStrandedEntries = left.allEntries.filter { !$0.windowIds.isEmpty }
        } else {
            PrivateSpaceJournal.delete(at: journalUrl)
            preservedStrandedEntries = []
        }
        return PrivateSpaceRecoveryResult(restoredIds: restoredIds, strandedIds: strandedIds)
    }
}

extension [PrivateSpaceJournalEntry] {
    fileprivate func keepingOnly(_ ids: Set<UInt32>) -> [PrivateSpaceJournalEntry] {
        map { PrivateSpaceJournalEntry(spaceId: $0.spaceId, windowIds: $0.windowIds.intersection(ids)) }
            .filter { !$0.windowIds.isEmpty }
    }
}

struct PrivateSpaceJournal: Codable, Equatable, Sendable {
    let session: String
    let spaceId: UInt64
    var windowIds: Set<UInt32>
    var strandedEntries: [PrivateSpaceJournalEntry]

    private enum CodingKeys: String, CodingKey {
        case session
        case spaceId
        case windowIds
        case strandedEntries
    }

    init(
        session: String,
        spaceId: UInt64,
        windowIds: Set<UInt32>,
        strandedEntries: [PrivateSpaceJournalEntry] = [],
    ) {
        self.session = session
        self.spaceId = spaceId
        self.windowIds = windowIds
        self.strandedEntries = strandedEntries
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        session = try c.decode(String.self, forKey: .session)
        spaceId = try c.decode(UInt64.self, forKey: .spaceId)
        windowIds = try c.decode(Set<UInt32>.self, forKey: .windowIds)
        strandedEntries = try c.decodeIfPresent([PrivateSpaceJournalEntry].self, forKey: .strandedEntries) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(session, forKey: .session)
        try c.encode(spaceId, forKey: .spaceId)
        try c.encode(windowIds, forKey: .windowIds)
        if !strandedEntries.isEmpty {
            try c.encode(strandedEntries, forKey: .strandedEntries)
        }
    }

    static var url: URL {
        darwinUserTempDir().appending(component: "\(aeroSpaceAppId).private-space.json")
    }

    static func read(from url: URL = PrivateSpaceJournal.url) -> PrivateSpaceJournal? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(PrivateSpaceJournal.self, from: $0) }
    }

    func write(to url: URL = PrivateSpaceJournal.url) -> Bool {
        do {
            try JSONEncoder().encode(self).write(to: url, options: .atomic)
            return true
        } catch {
            eprint("Can't write the private Space journal: \(error)")
            return false
        }
    }

    /// All tracked `(spaceId, windowIds)` entries in this journal: primary space first,
    /// followed by any preserved stranded spaces, deduplicated by `spaceId`.
    var allEntries: [PrivateSpaceJournalEntry] {
        PrivateSpaceJournal.mergeEntries(
            [PrivateSpaceJournalEntry(spaceId: spaceId, windowIds: windowIds)] + strandedEntries,
        )
    }

    var allWindowIds: Set<UInt32> {
        allEntries.reduce(into: Set<UInt32>()) { $0.formUnion($1.windowIds) }
    }

    static func mergeEntries(_ entries: [PrivateSpaceJournalEntry]) -> [PrivateSpaceJournalEntry] {
        var merged: [PrivateSpaceJournalEntry] = []
        for entry in entries {
            if let idx = merged.firstIndex(where: { $0.spaceId == entry.spaceId }) {
                merged[idx].windowIds.formUnion(entry.windowIds)
            } else {
                merged.append(entry)
            }
        }
        return merged
    }

    /// The journal to keep after a restore: the entries with windows that are still stranded, or nil once every window is back
    func afterRestore(stranded: Set<UInt32>) -> PrivateSpaceJournal? {
        let remaining = allEntries.compactMap { entry -> PrivateSpaceJournalEntry? in
            let left = entry.windowIds.intersection(stranded)
            return left.isEmpty ? nil : PrivateSpaceJournalEntry(spaceId: entry.spaceId, windowIds: left)
        }
        guard let first = remaining.first else { return nil }
        return PrivateSpaceJournal(
            session: session,
            spaceId: first.spaceId,
            windowIds: first.windowIds,
            strandedEntries: Array(remaining.dropFirst()),
        )
    }

    static func delete(at url: URL = PrivateSpaceJournal.url) {
        try? FileManager.default.removeItem(at: url)
    }
}

struct PrivateSpaceRecovery: Equatable {
    let windowIdsToRestore: [UInt32]
    let spaceIdToDestroy: UInt64?
    let additionalSpaceIdsToDestroy: [UInt64]

    var spaceIdsToDestroy: [UInt64] {
        (spaceIdToDestroy.map { [$0] } ?? []) + additionalSpaceIdsToDestroy
    }

    init(
        windowIdsToRestore: [UInt32],
        spaceIdToDestroy: UInt64?,
        additionalSpaceIdsToDestroy: [UInt64] = [],
    ) {
        self.windowIdsToRestore = windowIdsToRestore
        self.spaceIdToDestroy = spaceIdToDestroy
        self.additionalSpaceIdsToDestroy = additionalSpaceIdsToDestroy
    }

    init(_ journal: PrivateSpaceJournal, session: String, userVisibleSpaceIds: Set<UInt64>) {
        // Window and Space ids restart with WindowServer (reboot, logout).
        // A journal from another session names someone else's windows and Spaces
        let isSameSession = journal.session == session
        windowIdsToRestore = isSameSession ? journal.allWindowIds.sorted() : []
        let destroyable: [UInt64] = isSameSession
            ? journal.allEntries.map(\.spaceId).filter { !userVisibleSpaceIds.contains($0) }
            : []
        spaceIdToDestroy = destroyable.first
        additionalSpaceIdsToDestroy = Array(destroyable.dropFirst())
    }
}

func bootAndLoginSessionId() -> String {
    var boot = [CChar](repeating: 0, count: 64)
    var size = boot.count
    _ = unsafe sysctlbyname("kern.bootsessionuuid", &boot, &size, nil, 0)
    let login = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionUniqueSessionUUID"] as? String ?? ""
    return string(boot) + "/" + login
}

/// Not $TMPDIR, which differs between AeroSpace launched from a shell and from Finder
func darwinUserTempDir() -> URL {
    var dir = [CChar](repeating: 0, count: Int(PATH_MAX))
    _ = unsafe confstr(_CS_DARWIN_USER_TEMP_DIR, &dir, dir.count)
    return URL(fileURLWithPath: string(dir))
}

private func string(_ nullTerminated: [CChar]) -> String {
    String(decoding: nullTerminated.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

private func windowCenter(_ windowId: UInt32) -> CGPoint? {
    let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowId) as? [[String: Any]]
    guard let bounds = info?.first?[kCGWindowBounds as String] as? NSDictionary,
          let rect = CGRect(dictionaryRepresentation: bounds) else { return nil }
    return CGPoint(x: rect.midX, y: rect.midY)
}

@MainActor private let skyLight: SkyLight? = SkyLight()

@MainActor @safe private struct SkyLight: PrivateSpaceSkyLight {
    private typealias InitWithOptions = @convention(c) (AnyObject, Selector, UInt32, AnyObject?) -> Unmanaged<AnyObject>?
    private typealias InitWithSpaceId = @convention(c) (AnyObject, Selector, UInt64) -> Unmanaged<AnyObject>?
    private typealias InitWithSpaceIdWindowsOptions =
        @convention(c) (AnyObject, Selector, UInt64, NSArray, UInt32) -> Unmanaged<AnyObject>?

    // Without 0x8, macOS 27.2 keeps a window that has been in the private Space tied to it after it moves back.
    // The next context menu of its app pulls the window, and the menu, back into the private Space, out of sight
    private static let addToSpaceAndRemoveFromOthers: UInt32 = 7 | 0x8

    private let connection: Int32
    private let copyManagedDisplaySpaces: @convention(c) (Int32) -> Unmanaged<CFArray>?
    private let copySpacesForWindows: @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private let createOperation: AnyClass
    private let moveOperation: AnyClass
    private let destroyOperation: AnyClass

    init?() {
        guard let handle = unsafe dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW),
              let mainConnectionId = unsafe dlsym(handle, "SLSMainConnectionID"),
              let copySpaces = unsafe dlsym(handle, "SLSCopyManagedDisplaySpaces"),
              let copyWindowSpaces = unsafe dlsym(handle, "SLSCopySpacesForWindows"),
              let create = NSClassFromString("SLSBridgedSpaceCreateOperation"),
              let move = NSClassFromString("SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation"),
              let destroy = NSClassFromString("SLSBridgedSpaceDestroyOperation")
        else { return nil }
        connection = unsafe unsafeBitCast(mainConnectionId, to: (@convention(c) () -> Int32).self)()
        unsafe copyManagedDisplaySpaces = unsafeBitCast(copySpaces, to: (@convention(c) (Int32) -> Unmanaged<CFArray>?).self)
        unsafe copySpacesForWindows = unsafeBitCast(copyWindowSpaces, to: (@convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?).self)
        createOperation = create
        moveOperation = move
        destroyOperation = destroy
    }

    func createSpace() -> UInt64? {
        let selector = NSSelectorFromString("initWithOptions:values:")
        let op = unsafe initialize(createOperation, selector, as: InitWithOptions.self) { unsafe $0($1, selector, 1, nil) }
        let result = unsafe op?.perform(performSelector)?.takeUnretainedValue()
        let spaceId = (result?.value(forKey: "spaceID") as? NSNumber)?.uint64Value ?? 0
        return spaceId == 0 ? nil : spaceId
    }

    func moveWindows(_ windowIds: [UInt32], toSpace spaceId: UInt64) {
        let selector = NSSelectorFromString("initWithSpaceID:windows:options:")
        let windows = windowIds.map { NSNumber(value: $0) } as NSArray
        unsafe performReturningVoid(initialize(moveOperation, selector, as: InitWithSpaceIdWindowsOptions.self) {
            unsafe $0($1, selector, spaceId, windows, SkyLight.addToSpaceAndRemoveFromOthers)
        })
    }

    func destroySpace(_ spaceId: UInt64) {
        let selector = NSSelectorFromString("initWithSpaceID:")
        unsafe performReturningVoid(initialize(destroyOperation, selector, as: InitWithSpaceId.self) { unsafe $0($1, selector, spaceId) })
    }

    func desktopSpace(ofDisplayAt point: CGPoint) -> UInt64 {
        var displayId: CGDirectDisplayID = 0
        var count: UInt32 = 0
        if unsafe CGGetDisplaysWithPoint(point, 1, &displayId, &count) != .success || count == 0 {
            displayId = CGMainDisplayID()
        }
        let uuid = unsafe CGDisplayCreateUUIDFromDisplayID(displayId).flatMap { unsafe CFUUIDCreateString(nil, $0.takeRetainedValue()) as String? }
        let displays = managedDisplaySpaces()
        // "Main" is the only entry when "Displays have separate Spaces" is off
        guard let display = displays.first(where: { $0["Display Identifier"] as? String == uuid }) ?? displays.first else { return 0 }
        let isDesktop = { (space: [String: Any]) in (space["type"] as? NSNumber)?.intValue == 0 }
        if let current = display["Current Space"] as? [String: Any], isDesktop(current) {
            return spaceId(current)
        }
        return (display["Spaces"] as? [[String: Any]] ?? []).first(where: isDesktop).map(spaceId) ?? 0
    }

    func spaceIds(ofWindow windowId: UInt32) -> Set<UInt64> {
        let allSpaces: Int32 = 7
        let ids = unsafe copySpacesForWindows(connection, allSpaces, [NSNumber(value: windowId)] as CFArray)?.takeRetainedValue() as? [NSNumber]
        return (ids ?? []).map(\.uint64Value).toSet()
    }

    func userVisibleSpaceIds() -> Set<UInt64> {
        managedDisplaySpaces().flatMap { $0["Spaces"] as? [[String: Any]] ?? [] }.map(spaceId).filter { $0 != 0 }.toSet()
    }

    private func managedDisplaySpaces() -> [[String: Any]] {
        unsafe copyManagedDisplaySpaces(connection)?.takeRetainedValue() as? [[String: Any]] ?? []
    }

    private func spaceId(_ space: [String: Any]) -> UInt64 {
        (space["id64"] as? NSNumber)?.uint64Value ?? 0
    }

    private func initialize<F>(_ cls: AnyClass, _ selector: Selector, as _: F.Type, _ call: (F, AnyObject) -> Unmanaged<AnyObject>?) -> AnyObject? {
        // Unretained: `init…` consumes the +1 that `alloc` returns
        guard let allocated = unsafe (cls as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() else { return nil }
        return unsafe call(unsafeBitCast(allocated.method(for: selector), to: F.self), allocated)?.takeRetainedValue()
    }

    private func performReturningVoid(_ op: AnyObject?) {
        _ = unsafe op?.perform(performSelector)
    }

    private var performSelector: Selector { NSSelectorFromString("performWithWMBridgeDelegate") }
}
