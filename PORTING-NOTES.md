# AeroSpork perf port — notes (landed on local-use 2026-12-14, installed as 0.22.1-Beta-local d941c135)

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
| 5b | Negative-cache backoff for failed app registration: 1s → ×2 → 30s ceiling on `ContinuousClock`, keyed by `launchDate` (pid-reuse safe) | `Sources/AppBundle/tree/MacApp.swift` (`failedPids`) |
| 6 | `isFrameSatisfied` check-before-write guard, run before `disableAnimations` in `setAxFrame`/`setAxFrameForTermination` (batched `getMultiple` read; unreadable ⇒ write) | `Sources/AppBundle/tree/MacApp.swift` |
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

## Codex review (2026-12-14)

Codex reviewed the port commit and reported 7 findings. Fixed (one commit each):

| # | Finding | Fix |
|---|---|---|
| 1 | `debugLog` fails strict memory safety (`nonisolated(unsafe)` read, `os_log`) | Helper removed; nothing upstream calls it |
| 2 | Re-read in `_normalizeLayoutReason` awaits; a CLI command can cancel or detach the window meanwhile → undo a move, or `unbindFromParent()` trap | `checkCancellation` + `parent != nil` after the re-read |
| 3 | Frame guard ran inside `disableAnimations`, so a no-op still paid the `AXEnhancedUserInterface` read + 2 writes | Guard runs first in both setFrame paths |
| 7 | Registration backoff on `Date.now` follows wall-clock changes | `ContinuousClock` + `Duration` |

Open, for a follow-up branch:
- **4:** schedule a retry after a failed registration; on an idle desktop nothing else refreshes.
- **5:** keep an AX timeout as "unknown" instead of `.normal`, so a hung app doesn't pay a second timeout per window.
- **6:** prune `failedPids` entries for exited processes.

## Verification

- **Strict build:** `SWIFTPM_WARNINGS_AS_ERRORS=1 swift build --build-tests` passes in tart `mac_jr` (macOS 27.2, CLT Swift 6.4.2) on local-use `d941c135`.
- **Tests:** `swift test --skip-build --disable-xctest`: 573 tests in 60 suites pass.
- **Guest build flags:** the guest needs `-Xswiftc -plugin-path` for both `/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing` and `~/toolchains/plugins` (SwiftUIMacros).

## Benchmark (mac_jr VM, 2026-12-14)

- **Builds:** debug, plus temporary `AEROSPACE_BENCH` counters. These are kept on branch `bench/aerospork-instrumentation` and never merged.
- **Base and perf:** base = `b2c79a1f` + counters. Perf = the port + counters: round 1 `0492eb08`, round 2 `6f0cafd0` (after the review fixes).
- **Launch:** both bundles were launched with `open`, never directly over ssh.
- **Drive:** 10× workspace 1↔2, 5× focus left/right/down/up, then workspace 3→1. Base and perf alternate, 3 runs each.
- **Per-session ms** is derived from the running averages the counters print.

Round 1 (port as written):

| run | heavy median ms (base / perf) | heavy p90 ms | light median ms | AX single reads | AX writes | AX batched reads |
|---|---|---|---|---|---|---|
| 1 | 31.1 / 13 | 103.3 / 53.6 | 12.3 / 9.8 | 599 / 625 | 892 / 304 | 318 / 628 |
| 2 | 71.1 / 13.2 | 155.9 / 54.9 | 27 / 7.7 | 543 / 583 | 721 / 291 | 283 / 600 |
| 3 | 33.7 / 17.8 | 94.3 / 87.2 | 13.6 / 12.4 | 614 / 584 | 879 / 255 | 321 / 581 |

Round 2 (after review fixes):

| run | heavy median ms (base / perf) | heavy p90 ms | light median ms | AX single reads | AX writes | AX batched reads |
|---|---|---|---|---|---|---|
| 1 | 25.2 / 15.3 | 82.6 / 82.5 | 11.5 / 10.2 | 625 / 397 | 903 / 252 | 330 / 588 |
| 2 | 28.9 / 13.9 | 51 / 37.8 | 12.3 / 7.7 | 586 / 390 | 815 / 261 | 322 / 600 |
| 3 | 22.8 / 18.9 | 82.7 / 47 | 12 / 9.3 | 613 / 402 | 889 / 257 | 324 / 603 |

Summary (round 2): heavy session median 25.2 → 15.3 ms (−39%); AX writes ~890 → ~257 per run (−71%). Fix 3 cut single AX reads from ~600 to ~400 per run. Debug builds in a VM, n=3, so these figures show direction and size, not release timings. Earlier host-run numbers (202 ms vs 69 ms) were invalid and are discarded.
