# AeroSpork perf port — notes (feat/aerospork-perf-adapted)

Adapted port of AeroSpork's performance work (`dev-docs/performance.md`, 23 numbered items)
onto upstream AeroSpace v0.22.x + your `local-use` changes (135 local commits incl.
`tree/layoutTree/` workspace templates). Source commits consulted on `aerospork/main`:
`decb01b2` (refresh scheduler), `31633fd4` (slow-app focus), `a30e3bb8` (quicker switches),
`349950ee` (AX timeouts), `15040460` (test harness). AeroSpork's history is squashed and
diverged from upstream ~Jul 2025, so items were ported file-by-file, not cherry-picked.

## Already upstream in v0.22.0 — verified, no port needed

| AeroSpork item | Upstream equivalent |
|---|---|
| Concurrent per-app AX queries (`98b9b411`, `846f1a22`) | Shipped in v0.22.0; `mapConcurrentlyOnMain` in `normalizeLayoutReason` |
| 1s AX messaging timeout (system-wide) | `AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1)` in `initAppBundle.swift:13` |
| `aliveWindowIds` as `Set` (was O(W²)) | `refresh.swift:143` already `.toSet()` + `contains` |
| Lazy window titles | `63e0976b` / `25ccedf4` (v0.21–v0.22) |
| Avoid AX focus requests for slow apps | `85fb9779` (v0.20.0) |
| getWindowLevel caching | `windowLevelCache.swift`, `0d498deb` |

## Ported in this branch

| # | Item | Where |
|---|---|---|
| 2 | ~~`debugLog` `@autoclosure` + env gate~~ dropped after review 2026-12-14: nothing upstream calls it, and the `nonisolated(unsafe)` flag + `os_log` fail strict memory safety | — |
| 3 | Tray `@Published` writes only on change (`setIfChanged`) — stops `MenuBarExtra` re-rasterizing every refresh | `Sources/AppBundle/ui/TrayMenuModel.swift` (`updateTrayText`) |
| 5a | Per-app + per-window 1s AX timeout (`axMessagingTimeout`), complementing upstream's system-wide default | `Sources/AppBundle/tree/MacApp.swift` (registration thread, `AxWindow.new`) |
| 5b | Negative-cache backoff for failed app registration: 1s → ×2 → 30s ceiling, keyed by `launchDate` (pid-reuse safe) | `Sources/AppBundle/tree/MacApp.swift` (`failedPids`) |
| 6 | `isFrameSatisfied` check-before-write guard inside `setFrame` (batched `getMultiple` read; unreadable ⇒ write) | `Sources/AppBundle/tree/MacApp.swift` |
| 4 (partial) | `normalizeLayoutReason`: per-iteration `checkCancellation` + `parent != nil` guard + `willMutate` fresh re-read before acting on prefetched state | `Sources/AppBundle/normalizeLayoutReason.swift` |

## Deliberately skipped

| Item | Why |
|---|---|
| `RefreshScheduler` + `FifoGate` session linearization (`decb01b2`, `refresh.swift` rewrite) | Replaces upstream's cancellable-session model and is entangled with AeroSpork-only features (sticky, scratchpad, `WorkspaceMemory`, `EventBroadcaster` subscribe). High regression risk against `layoutTree`; needs its own branch + runtime trials. |
| Continuation-based `getOrRegister` waiters (item 5, full form) | Local code already uses `AwaitableOneTimeBroadcastLatch` (continuation-based, cancellable) instead of AeroSpork's old `Task.sleep(100ms)` poll — the poll being replaced upstream does not exist here. Only the negative-cache half (5b) was missing. |
| Parked-without-read parking (item 17) | AeroSpork hides via `hideAxWindow(at:)` closures; local `MacWindow.hideInCorner` still does one `getAxSize` read to compute the spot. Fixing properly needs the `ParkedSpot` machinery; the `isFrameSatisfied` guard (item 6) already removes the redundant *writes* on subsequent refreshes. |
| Items 9–16 (Settings/`RawTomlTab`/backup formatters), tray SwiftUI internals beyond #3 | AeroSpork's Settings GUI does not exist upstream; nothing to port. |
| Item 1 (unconditional `print` in `forceAssignedMonitor`) | Not present in local/upstream code. |
| Items 19–23 (monitor-once-per-pass, title/subrole trimming, drag refcon) | Partially upstream; remaining bits are entangled with AeroSpork's diverged `MacApp`/`refresh` and were left for a follow-up after Tart runtime trials. |

## Verification

- Host: `./build-debug.sh` clean; `./swift-test.sh` — 571 tests / 60 suites pass (same count as baseline `local-use` HEAD `b2c79a1f`).
- Tart `mac_jr` (macOS 27.2): full in-VM build blocked — CLT-only toolchain lacks the SwiftUI macro plugin (`SwiftUIMacros.StateMacro not found` in `ui/VolumeView.swift`), and the repo scripts require bash 5 + `swiftly`, neither installed in the VM. Runtime smoke test therefore needs either Xcode installed in the VM or a host-built `.app` pushed in.
